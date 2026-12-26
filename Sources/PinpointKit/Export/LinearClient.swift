import Foundation

/// Files pins as Linear issues with their screenshots hosted on Linear.
public struct LinearClient: LinearShipping {
    private static let endpoint = URL(string: "https://api.linear.app/graphql")!
    private static let maxConcurrentUploads = 4
    private let urlSession: URLSession

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    /// Uploads every screenshot not already hosted before creating any issue, so a failed upload files nothing.
    /// Each upload and each issue is reported through `onProgress` as it happens; if a later issue fails, the error
    /// names the issues that were already created.
    public func shipSession(
        _ session: QASession,
        directory: URL,
        apiKey: String,
        teamKey: String,
        grouped: Bool,
        onProgress: @escaping @Sendable (LinearShipEvent) async throws -> Void = { _ in }
    ) async throws -> [LinearIssueResult] {
        let pins = session.pins.filter(\.isSelectedForExport)
        guard !pins.isEmpty else { return [] }
        let authorization = try Self.authorization(for: apiKey)
        let team = try await findTeam(key: teamKey, authorization: authorization)
        var assetURLs = pins.reduce(into: [String: String]()) { $0.merge($1.uploadedAssetURLs) { kept, _ in kept } }
        let missing = pins.flatMap { [$0.annotatedImagePath, $0.croppedImagePath] }.compactMap(\.self)
            .filter { assetURLs[$0] == nil }
        try await uploadScreenshots(missing, in: directory, authorization: authorization) { path, url in
            assetURLs[path] = url
            try await onProgress(.uploaded(relativePath: path, assetURL: url))
        }
        let sections = pins.map { Self.description(of: $0, directory: directory, assetURLs: assetURLs) }

        if grouped {
            let issue = try await createIssue(
                title: Self.groupedTitle(for: pins),
                description: Self.groupedDescription(of: session, sections: sections),
                teamID: team.id,
                authorization: authorization
            )
            try await onProgress(.created(pinIDs: pins.map(\.id), issue: issue))
            return [issue]
        }

        var created: [LinearIssueResult] = []
        for (pin, description) in zip(pins, sections) {
            do {
                let issue = try await createIssue(
                    title: SecretRedactor.redact(pin.displayTitle),
                    description: description,
                    teamID: team.id,
                    authorization: authorization
                )
                created.append(issue)
                try await onProgress(.created(pinIDs: [pin.id], issue: issue))
            } catch where !created.isEmpty {
                let identifiers = created.map(\.identifier).joined(separator: ", ")
                throw PinpointError.linearRequestFailed(
                    "Created \(identifiers), then pin #\(pin.index) failed. \(error.localizedDescription)"
                )
            }
        }
        return created
    }

    /// The session cut down to the requested pins that have no issue yet, so shipping twice never files duplicates.
    static func unshipped(_ session: QASession, pinIDs: [PinItem.ID]) -> QASession {
        var session = session
        session.pins = session.pins.filter { pinIDs.contains($0.id) && $0.linearIssueIdentifier == nil }
        for index in session.pins.indices { session.pins[index].isSelectedForExport = true }
        return session
    }

    // MARK: Steps

    private func findTeam(key: String, authorization: String) async throws -> Team {
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        let data: TeamsData = try await send(
            Self.request(Self.teamQuery, variables: ["key": key], authorization: authorization)
        )
        guard let team = data.teams.nodes.first else { throw PinpointError.linearTeamNotFound(key) }
        return team
    }

    /// A few at a time, handing each hosted URL to `onUploaded` as it lands. Files missing from disk, or outside the
    /// session folder, are skipped.
    private func uploadScreenshots(
        _ paths: [String],
        in directory: URL,
        authorization: String,
        onUploaded: (_ path: String, _ assetURL: String) async throws -> Void
    ) async throws {
        let files = paths.compactMap { path -> (String, URL, Int)? in
            guard let file = SessionStore.safeAssetURL(relativePath: path, in: directory),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            else { return nil }
            return (path, file, size)
        }
        try await withThrowingTaskGroup(of: (String, String).self) { group in
            var pending = files.makeIterator()
            func startNext() {
                guard let (path, file, size) = pending.next() else { return }
                group.addTask { (path, try await upload(file, size: size, authorization: authorization)) }
            }
            for _ in 0..<Self.maxConcurrentUploads { startNext() }
            while let (path, assetURL) = try await group.next() {
                try await onUploaded(path, assetURL)
                startNext()
            }
        }
    }

    private func upload(_ file: URL, size: Int, authorization: String) async throws -> String {
        let name = file.lastPathComponent
        let data: FileUploadData = try await send(Self.request(
            Self.fileUploadMutation,
            variables: ["contentType": "image/png", "filename": name, "size": size],
            authorization: authorization
        ))
        guard data.fileUpload.success, let target = data.fileUpload.uploadFile else {
            throw PinpointError.linearRequestFailed("No upload URL was returned for \(name).")
        }
        // Streams from disk, so full-resolution PNGs never sit in memory.
        let (_, response) = try await transport {
            try await urlSession.upload(for: Self.uploadRequest(for: target), fromFile: file)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, 200..<300 ~= status else {
            throw PinpointError.linearRequestFailed("Uploading \(name) failed (HTTP \(Self.status(of: response))).")
        }
        return target.assetUrl
    }

    private func createIssue(
        title: String,
        description: String,
        teamID: String,
        authorization: String
    ) async throws -> LinearIssueResult {
        let data: IssueCreateData = try await send(Self.request(
            Self.issueCreateMutation,
            variables: ["input": ["teamId": teamID, "title": title, "description": description]],
            authorization: authorization
        ))
        guard data.issueCreate.success, let issue = data.issueCreate.issue else {
            throw PinpointError.linearRequestFailed("Linear did not create “\(title)”.")
        }
        return issue
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await transport { try await urlSession.data(for: request) }
        return try Self.parse(data, status: Self.status(of: response))
    }

    /// Reports network failures as `PinpointError` while letting cancellation through.
    private func transport<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError where error.code != .cancelled {
            throw PinpointError.linearRequestFailed(error.localizedDescription)
        }
    }

    // MARK: Requests

    static let teamQuery = """
        query Team($key: String!) { teams(filter: { key: { eq: $key } }) { nodes { id key name } } }
        """
    static let fileUploadMutation = """
        mutation FileUpload($contentType: String!, $filename: String!, $size: Int!) { \
        fileUpload(contentType: $contentType, filename: $filename, size: $size) { \
        success uploadFile { uploadUrl assetUrl headers { key value } } } }
        """
    static let issueCreateMutation = """
        mutation IssueCreate($input: IssueCreateInput!) { \
        issueCreate(input: $input) { success issue { id identifier url title } } }
        """

    /// Personal keys (`lin_api_…`) go in raw; OAuth tokens need the `Bearer` prefix.
    static func authorization(for apiKey: String) throws -> String {
        var parts = apiKey.split(whereSeparator: \.isWhitespace)
        let hadPrefix = parts.first?.lowercased() == "bearer"
        if hadPrefix { parts.removeFirst() }
        let token = parts.joined()
        guard !token.isEmpty else { throw PinpointError.linearAPIKeyMissing }
        if token.hasPrefix("lin_api_") { return token }
        return hadPrefix || token.hasPrefix("lin_oauth_") ? "Bearer \(token)" : token
    }

    static func request(_ query: String, variables: [String: Any], authorization: String) throws -> URLRequest {
        var request = URLRequest(url: endpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue(authorization, forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["query": query, "variables": variables])
        return request
    }

    /// The signed URL rejects the upload (403) unless every header Linear returned is present.
    /// It carries its own signature, so the API key is deliberately not sent to the storage host.
    static func uploadRequest(for target: UploadTarget) throws -> URLRequest {
        guard let url = URL(string: target.uploadUrl) else {
            throw PinpointError.linearRequestFailed("Linear returned an invalid upload URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "PUT"
        request.setValue("image/png", forHTTPHeaderField: "Content-Type")
        request.setValue("public, max-age=31536000", forHTTPHeaderField: "Cache-Control")
        for header in target.headers { request.setValue(header.value, forHTTPHeaderField: header.key) }
        return request
    }

    // MARK: Responses

    /// Unwraps `data`, preferring Linear's own error message over a bare status code.
    static func parse<T: Decodable>(_ data: Data, status: Int) throws -> T {
        if status == 401 { throw PinpointError.linearRequestFailed("Linear rejected the API key.") }
        // Decoded on its own because a failed mutation returns `data` in a shape `T` can't represent.
        if let error = try? JSONDecoder().decode(GraphQLErrors.self, from: data).errors.first {
            let message = error.extensions?.userPresentableMessage ?? error.message
            throw PinpointError.linearRequestFailed(SecretRedactor.redact(message))
        }
        guard 200..<300 ~= status, let response = try? JSONDecoder().decode(GraphQLData<T>.self, from: data) else {
            throw PinpointError.linearRequestFailed("Unexpected response (HTTP \(status)).")
        }
        return response.data
    }

    private static func status(of response: URLResponse) -> Int {
        (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    // MARK: Content

    /// Drops assets that weren't uploaded: local paths are dead links in Linear and expose the reporter's username.
    static func description(of pin: PinItem, directory: URL, assetURLs: [String: String]) -> String {
        var pin = pin
        let hadScreenshot = pin.annotatedImagePath != nil
        pin.annotatedImagePath = pin.annotatedImagePath.flatMap { assetURLs[$0] == nil ? nil : $0 }
        pin.croppedImagePath = pin.croppedImagePath.flatMap { assetURLs[$0] == nil ? nil : $0 }
        pin.beforeKeyframePath = nil
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: directory, assetURLOverrides: assetURLs)
        guard hadScreenshot, pin.annotatedImagePath == nil else { return markdown }
        return markdown + "\n\n_The screenshot file was missing when this issue was filed._"
    }

    static func groupedTitle(for pins: [PinItem]) -> String {
        let first = SecretRedactor.redact(pins[0].displayTitle)
        return pins.count == 1 ? first : "QA session: \(first) (+\(pins.count - 1) more)"
    }

    static func groupedDescription(of session: QASession, sections: [String]) -> String {
        let intro = "Pinpoint session `\(session.id)` • \(sections.count) \(sections.count == 1 ? "pin" : "pins")"
        return ([intro] + sections).joined(separator: "\n\n---\n\n")
    }

    // MARK: Payloads

    struct GraphQLData<T: Decodable>: Decodable { let data: T }

    struct GraphQLErrors: Decodable {
        struct Failure: Decodable {
            struct Extensions: Decodable { let userPresentableMessage: String? }
            let message: String
            let extensions: Extensions?
        }
        let errors: [Failure]
    }

    struct Team: Decodable { let id, key, name: String }

    struct TeamsData: Decodable {
        struct Connection: Decodable { let nodes: [Team] }
        let teams: Connection
    }

    struct UploadTarget: Decodable {
        struct Header: Decodable { let key, value: String }
        let uploadUrl, assetUrl: String
        let headers: [Header]
    }

    struct FileUploadData: Decodable {
        struct Payload: Decodable { let success: Bool; let uploadFile: UploadTarget? }
        let fileUpload: Payload
    }

    struct IssueCreateData: Decodable {
        struct Payload: Decodable { let success: Bool; let issue: LinearIssueResult? }
        let issueCreate: Payload
    }
}
