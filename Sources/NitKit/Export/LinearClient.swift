import Foundation
import OSLog
import UniformTypeIdentifiers

/// Files pins, or a whole walkthrough, as Linear issues with their screenshots and recording hosted on Linear. Each issue
/// gets a short description and, when there is more to know, a first comment with the technical context.
public struct LinearClient: LinearShipping {
    private static let endpoint = URL(string: "https://api.linear.app/graphql")!
    private static let maxConcurrentUploads = 4
    static let maxVideoBytes = 45_000_000
    private static let logger = Logger(subsystem: "com.renn", category: "linear")
    private let urlSession: URLSession

    public init(urlSession: URLSession = .shared) {
        self.urlSession = urlSession
    }

    /// Uploads every file not already hosted before creating any issue, so a failed upload files nothing.
    /// Each upload and each issue is reported through `onProgress` as it happens; if a later issue fails, the error
    /// names the issues that were already created. Pins whose earlier attempt may have filed an issue that was never
    /// saved are matched to it by their submission key instead of being filed again.
    public func shipSession(
        _ session: QASession,
        directory: URL,
        apiKey: String,
        teamKey: String,
        grouped: Bool,
        defaultStateName: String = "",
        defaultLabelName: String = "",
        onProgress: @escaping @Sendable (LinearShipEvent) async throws -> Void = { _ in }
    ) async throws -> [LinearIssueResult] {
        var session = session.exportsWalkthrough ? session : session.withoutWalkthrough()
        var pins = session.pins.filter(\.isSelectedForExport)
        guard !pins.isEmpty || session.canShipWalkthrough else { return [] }
        let authorization = try Self.authorization(for: apiKey)
        let team = try await findTeam(key: teamKey, stateName: defaultStateName, authorization: authorization)
        let destination = Destination(
            teamID: team.id,
            stateID: team.states?.nodes.first?.id,
            labelID: await findLabelID(named: defaultLabelName, teamID: team.id, authorization: authorization)
        )
        if pins.isEmpty {
            return [try await shipWalkthrough(session, directory: directory, destination: destination, authorization: authorization, onProgress: onProgress)]
        }
        let found = try await reconcile(pins, of: session, teamID: team.id, authorization: authorization, onProgress: onProgress)
        let foundPinIDs = Set(found.flatMap(\.pinIDs))
        pins.removeAll { foundPinIDs.contains($0.id) }
        guard !pins.isEmpty else { return found.map(\.issue) }
        if !found.isEmpty {
            session = session.withoutWalkthrough()
            pins = pins.map { $0.inOwnText() }
        }
        var assetURLs = Self.uploadedURLs(session, pins)
        let video = grouped ? Self.recording(of: session, in: directory) : .none
        let missing = (pins.flatMap { [$0.annotatedImagePath, $0.croppedImagePath] } + [video.path]).compactMap(\.self)
            .filter { assetURLs[$0] == nil }
        try await uploadAssets(missing, in: directory, authorization: authorization) { path, url in
            assetURLs[path] = url
            try await onProgress(.uploaded(relativePath: path, assetURL: url))
        }

        if grouped {
            let pinIDs = pins.map(\.id)
            let key = "\(Self.sessionKeyPrefix)\(session.id)-\(Self.keyPart(pinIDs[0]))"
            try await onProgress(.submitting(
                pinIDs: pinIDs, key: key, grouped: true,
                includesWalkthrough: session.exportsWalkthrough && session.hasWalkthroughContent
            ))
            let content = Self.content(of: session, pins: pins, grouped: true, video: video, assetURLs: assetURLs)
            let issue = try await createIssue(content, key: key, destination: destination, authorization: authorization)
            try await finish(issue, pinIDs: pinIDs, context: content.context, key: key, authorization: authorization, onProgress: onProgress)
            return found.map(\.issue) + [issue]
        }

        var created = found.map(\.issue)
        for pin in pins {
            do {
                let key = "\(Self.pinKeyPrefix)\(session.id)-\(Self.keyPart(pin.id))"
                if pin.linearSubmissionKey != key {
                    try await onProgress(.submitting(pinIDs: [pin.id], key: key, grouped: false))
                }
                let content = Self.content(of: session, pins: [pin], grouped: false, video: video, assetURLs: assetURLs)
                let issue = try await createIssue(content, key: key, destination: destination, authorization: authorization)
                created.append(issue)
                try await finish(issue, pinIDs: [pin.id], context: content.context, key: key, authorization: authorization, onProgress: onProgress)
            } catch where !created.isEmpty {
                let identifiers = created.map(\.identifier).joined(separator: ", ")
                throw NitError.linearRequestFailed(
                    "Created \(identifiers), then pin #\(pin.index) failed. \(error.localizedDescription)"
                )
            }
        }
        return created
    }

    /// Files the narration and recording of a session as one issue, for when no highlight is shipped with them.
    private func shipWalkthrough(
        _ session: QASession,
        directory: URL,
        destination: Destination,
        authorization: String,
        onProgress: @Sendable (LinearShipEvent) async throws -> Void
    ) async throws -> LinearIssueResult {
        let current = Self.walkthroughKey(of: session)
        let key = session.walkthroughLinearSubmissionKey.flatMap { Self.currentForm(of: $0) == current ? $0 : nil } ?? current
        if session.walkthroughLinearSubmissionKey == key,
           let found = try await findIssue(key: key, teamID: destination.teamID, authorization: authorization) {
            let context = found.lacksContext
                ? LinearTicket.context(of: session, pins: [], trails: [], isWhole: true, assetURLs: Self.uploadedURLs(session, []))
                : nil
            try await finish(found.issue, pinIDs: [], context: context, key: key, authorization: authorization, onProgress: onProgress)
            return found.issue
        }
        let video = Self.recording(of: session, in: directory)
        if video.path == nil, session.transcriptSegments.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }) {
            throw NitError.nothingToExport(
                video == .none
                    ? "There is nothing to ship: nothing was said and the recording is missing."
                    : "There is nothing to ship: nothing was said and the recording is too large for Linear."
            )
        }
        var assetURLs = Self.uploadedURLs(session, [])
        try await uploadAssets([video.path].compactMap(\.self).filter { assetURLs[$0] == nil }, in: directory, authorization: authorization) { path, url in
            assetURLs[path] = url
            try await onProgress(.uploaded(relativePath: path, assetURL: url))
        }
        try await onProgress(.submitting(pinIDs: [], key: key, grouped: false))
        let content = Self.content(of: session, pins: [], grouped: true, video: video, assetURLs: assetURLs)
        let issue = try await createIssue(content, key: key, destination: destination, authorization: authorization)
        try await finish(issue, pinIDs: [], context: content.context, key: key, authorization: authorization, onProgress: onProgress)
        return issue
    }

    // MARK: Updating

    /// An issue that fails doesn't keep the others from being updated: it may simply be gone from Linear.
    public func updateShippedIssues(
        in session: QASession,
        pinIDs: [PinItem.ID]?,
        directory: URL,
        apiKey: String,
        onProgress: @escaping @Sendable (LinearShipEvent) async throws -> Void = { _ in }
    ) async throws -> [LinearIssueResult] {
        let issues = session.filedIssues(covering: pinIDs)
        guard !issues.isEmpty else { return [] }
        let authorization = try Self.authorization(for: apiKey)
        // Shared, so a file that several issues show is uploaded once.
        var assetURLs = Self.uploadedURLs(session, issues.flatMap(\.pins))
        var updated: [LinearIssueResult] = []
        var failures: [(identifier: String, reason: String)] = []
        var outdated: [(identifier: String, reason: String)] = []
        for issue in issues {
            do {
                try Task.checkCancellation()
                let (result, commentFailure) = try await updateIssue(
                    issue, of: session, directory: directory, assetURLs: &assetURLs, authorization: authorization, onProgress: onProgress
                )
                updated.append(result)
                if let commentFailure { outdated.append((result.identifier, commentFailure)) }
            } catch {
                failures.append((issue.identifier, try Self.reason(of: error)))
            }
        }
        try Self.report(failures, outdated: outdated, updated: updated)
        return updated
    }

    /// Throws if any issue failed or kept an outdated comment, naming those and the ones that are up to date.
    static func report(
        _ failures: [(identifier: String, reason: String)], outdated: [(identifier: String, reason: String)], updated: [LinearIssueResult]
    ) throws {
        if let first = failures.first {
            let comments = outdated.first.map {
                " Couldn’t update the context comment of \(outdated.map(\.identifier).joined(separator: ", ")): \($0.reason)"
            }
            throw NitError.linearUpdateFailed(
                failures.map(\.identifier), updated: updated.map(\.identifier), reason: first.reason + (comments ?? "")
            )
        }
        if let first = outdated.first {
            throw NitError.linearCommentsOutdated(
                outdated.map(\.identifier), updated: updated.map(\.identifier), reason: first.reason
            )
        }
    }

    /// Why something failed, to show after what failed. Throws when it was only cancelled.
    private static func reason(of error: any Error) throws -> String {
        if Task.isCancelled || error is CancellationError { throw CancellationError() }
        return if case .linearRequestFailed(let reason) = error as? NitError { reason } else { error.localizedDescription }
    }

    /// Returns the issue, and why its context comment is outdated if it is.
    private func updateIssue(
        _ issue: QASession.FiledIssue,
        of session: QASession,
        directory: URL,
        assetURLs: inout [String: String],
        authorization: String,
        onProgress: @Sendable (LinearShipEvent) async throws -> Void
    ) async throws -> (issue: LinearIssueResult, commentFailure: String?) {
        let data: IssueForUpdateData = try await send(Self.request(
            Self.issueForUpdateQuery, variables: ["id": issue.id ?? issue.identifier], authorization: authorization
        ))
        let filed = data.issue
        let pins = issue.pins
        guard let key = Self.key(in: filed.description ?? ""), Self.isKey(key, of: pins, in: session) else {
            throw NitError.linearRequestFailed(
                "\(issue.identifier) doesn’t carry this session’s Renn marker, so it was left unchanged. It may belong to another session or Linear workspace."
            )
        }
        let comments = filed.comments.nodes.filter { Self.isContext($0.body, of: key) }
        let grouped = pins.count != 1 || Self.isSessionKey(key)
        let known = pins.map(\.linearIncludesWalkthrough)
        let includesWalkthrough = pins.isEmpty || grouped && !known.contains(false)
            && (!known.contains(nil) || Self.tellsWalkthrough(filed.description ?? "", comments: comments, of: session))
        if issue.id == nil || known.contains(nil) {
            // Unchecked highlights are in the same issue too.
            let all = session.pins.filter { $0.linearIssueIdentifier == issue.identifier && $0.linearIssueID == issue.id }
            try await onProgress(.identified(pinIDs: all.map(\.id), issueID: filed.id, includesWalkthrough: includesWalkthrough))
        }
        let scoped = Self.scoped(session, to: pins, grouped: grouped, includesWalkthrough: includesWalkthrough)

        // Already hosted, it stays in the issue even if the file is gone from this Mac.
        let video: Recording = if !grouped { .none } else if let path = scoped.videoPath, assetURLs[path] != nil {
            .file(path)
        } else { Self.recording(of: scoped, in: directory) }
        let missing = (pins.flatMap { [$0.annotatedImagePath, $0.croppedImagePath] } + [video.path]).compactMap(\.self)
            .filter { assetURLs[$0] == nil }
        try Task.checkCancellation()
        try await uploadAssets(missing, in: directory, authorization: authorization) { path, url in
            assetURLs[path] = url
            try await onProgress(.uploaded(relativePath: path, assetURL: url))
        }

        let content = Self.content(of: scoped, pins: scoped.pins, grouped: grouped, video: video, assetURLs: assetURLs)
        try Task.checkCancellation()
        let result: IssueUpdateData = try await send(Self.request(
            Self.issueUpdateMutation,
            variables: ["id": filed.id, "input": ["title": content.title, "description": Self.marked(content.description, key: key)]],
            authorization: authorization
        ))
        guard result.issueUpdate.success, let updated = result.issueUpdate.issue else {
            throw NitError.linearRequestFailed("Linear did not update the issue.")
        }
        do {
            try await updateContext(content.context, on: updated, comments: comments, key: key, authorization: authorization)
            return (updated, nil)
        } catch {
            let reason = try Self.reason(of: error)
            Self.logger.error("Updating the context comment on \(updated.identifier) failed: \(reason)")
            return (updated, reason)
        }
    }

    /// Rewrites every context comment that is there, and only adds one when there is none. With nothing left to say, what
    /// was removed from the session must not stay behind in any of them.
    /// - Parameter comments: Those with the marker of `key`. A retry can have left more than one.
    private func updateContext(
        _ context: String?, on issue: LinearIssueResult, comments: [IssueForUpdateData.Comment], key: String, authorization: String
    ) async throws {
        try Task.checkCancellation()
        guard !comments.isEmpty else {
            if let context { try await createComment(context + "\n\n" + Self.contextMarker(key), on: issue, authorization: authorization) }
            return
        }
        let body = (context ?? Self.emptyContext) + "\n\n" + Self.contextMarker(key)
        var failure: (any Error)?
        for comment in comments {
            try Task.checkCancellation()
            do {
                let data: CommentUpdateData = try await send(Self.request(
                    Self.commentUpdateMutation, variables: ["id": comment.id, "input": ["body": body]], authorization: authorization
                ))
                guard data.commentUpdate.success else {
                    throw NitError.linearRequestFailed("Linear did not update the comment.")
                }
            } catch { failure = failure ?? error }
        }
        if let failure { throw failure }
    }

    /// What of `session` belongs in the issue of `pins`, by the rules of shipping: its story only with every highlight
    /// and only if it was filed with it, and text that may repeat what was said about other highlights only once those
    /// are in Linear too.
    /// - Parameter repo: Where the issue is in GitHub. Highlights in another repository, which others can read, don't count
    ///   as shipped.
    static func scoped(
        _ session: QASession, to pins: [PinItem], grouped: Bool, includesWalkthrough: Bool, repo: String? = nil
    ) -> QASession {
        let coversEverything = grouped && pins.count == session.pins.count
        if coversEverything, includesWalkthrough, session.exportsWalkthrough { return session }
        // An issue filed without the story that now covers everything left out a highlight that is deleted since.
        let isEverythingShipped = !coversEverything && session.exportsWalkthrough
            && session.pins.allSatisfy { $0.linearIssueIdentifier != nil && (repo == nil || $0.linearIssueID == repo) }
        var scoped = session.withoutWalkthrough()
        scoped.pins = isEverythingShipped ? pins : pins.map { $0.inOwnText() }
        return scoped
    }

    /// Whether an issue filed by an older version tells the story of the session, going by what only then is in it.
    private static func tellsWalkthrough(_ description: String, comments: [IssueForUpdateData.Comment], of session: QASession) -> Bool {
        if let url = session.uploadedVideoURL, description.contains(url) { return true }
        let headings = Set((description + "\n" + comments.map(\.body).joined(separator: "\n")).split(whereSeparator: \.isNewline).map(String.init))
        return !headings.isDisjoint(with: ["## Recording", "## Summary", "### Walkthrough Timeline"])
    }

    /// The submission key an issue was filed with. The last one, since the marker ends the description.
    private static func key(in description: String) -> String? {
        description.matches(of: /(?:<!--\s*pinpoint-id:\s*|Tracked by (?:Renn|Nit|Pinpoint) ·[\s*_]*`)((?:renn|nit|pinpoint)-[^\s`]+)/).last.map { String($0.output.1) }
    }

    private static func isContext(_ comment: String, of key: String) -> Bool {
        comment.matches(of: /(?:<!--\s*pinpoint-context:\s*|(?:Renn|Nit|Pinpoint) context ·[\s*_]*`)((?:renn|nit|pinpoint)-[^\s`]+)/).contains { $0.output.1 == key }
    }

    /// Whether an issue with this key was filed for these highlights, or without any, for the walkthrough of `session`.
    /// Another workspace can have an issue with the same identifier.
    private static func isKey(_ key: String, of pins: [PinItem], in session: QASession) -> Bool {
        let key = currentForm(of: key)
        guard !pins.isEmpty else { return key == walkthroughKey(of: session) }
        return [sessionKeyPrefix, pinKeyPrefix].contains { key.hasPrefix("\($0)\(session.id)-") }
            && pins.allSatisfy { $0.linearSubmissionKey.map { currentForm(of: $0) == key } ?? true }
    }

    /// The session cut down to the requested pins that have no issue yet, so shipping twice never files duplicates.
    /// Shipping only some of the highlights leaves out the narration and recording, as every export does.
    static func unshipped(_ session: QASession, pinIDs: [PinItem.ID]) -> QASession {
        let pending = Set(session.pins.filter { pinIDs.contains($0.id) && $0.linearIssueIdentifier == nil }.map(\.id))
        let isStoryTold = session.exportsWalkthrough && pending == Set(session.pins.map(\.id))
        var session = isStoryTold ? session : session.withoutWalkthrough()
        session.pins.removeAll { !pending.contains($0.id) }
        for index in session.pins.indices { session.pins[index].isSelectedForExport = true }
        return session
    }

    // MARK: Steps

    /// Looks up every submission key a pending pin carries and links the pins to issues that already exist, adding the
    /// context comment to any that was filed without it.
    private func reconcile(
        _ pins: [PinItem],
        of session: QASession,
        teamID: String,
        authorization: String,
        onProgress: @Sendable (LinearShipEvent) async throws -> Void
    ) async throws -> [(pinIDs: [PinItem.ID], issue: LinearIssueResult)] {
        var found: [(pinIDs: [PinItem.ID], issue: LinearIssueResult)] = []
        var seen: Set<String> = []
        for key in pins.compactMap(\.linearSubmissionKey) where seen.insert(key).inserted {
            guard let match = try await findIssue(key: key, teamID: teamID, authorization: authorization) else { continue }
            var pins = pins.filter { $0.linearSubmissionKey == key }
            let isWhole = Self.isSessionKey(key)
            // Filed without the story, it stays without, even if what it left out is deleted since.
            let isPartial = isWhole && pins.contains { $0.linearIncludesWalkthrough == false }
            let session = isPartial ? session.withoutWalkthrough() : session
            if isPartial { pins = pins.map { $0.inOwnText() } }
            let trails = isWhole ? MarkdownExporter.deltaTrails(of: pins) : pins.map { [MarkdownExporter.fullTrail(of: $0)] }
            let context = match.lacksContext
                ? LinearTicket.context(
                    of: session, pins: pins, trails: trails, isWhole: isWhole, assetURLs: Self.uploadedURLs(session, pins)
                )
                : nil
            let pinIDs = pins.map(\.id)
            try await finish(match.issue, pinIDs: pinIDs, context: context, key: key, authorization: authorization, onProgress: onProgress)
            found.append((pinIDs, match.issue))
        }
        return found
    }

    private func findIssue(key: String, teamID: String, authorization: String) async throws -> FoundIssue? {
        let data: IssuesData = try await send(Self.request(
            Self.issueLookupQuery,
            variables: ["teamId": teamID, "key": key],
            authorization: authorization
        ))
        return data.issues.nodes.first
    }

    /// Without a key, a workspace's only team is the obvious choice; several need the user to pick. The team comes with
    /// its status called `stateName`, if it has one.
    private func findTeam(key: String, stateName: String, authorization: String) async throws -> Team {
        let stateName = stateName.trimmingCharacters(in: .whitespacesAndNewlines)
        let key = key.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        if key.isEmpty {
            let data: TeamsData = try await send(Self.request(
                Self.allTeamsQuery, variables: ["stateName": stateName], authorization: authorization
            ))
            guard data.teams.nodes.count == 1 else {
                throw NitError.linearTeamKeyRequired(data.teams.nodes.map(\.key))
            }
            return data.teams.nodes[0]
        }
        let data: TeamsData = try await send(Self.request(
            Self.teamQuery, variables: ["key": key, "stateName": stateName], authorization: authorization
        ))
        guard let team = data.teams.nodes.first else { throw NitError.linearTeamNotFound(key) }
        return team
    }

    /// Nil when there is no such label or the lookup fails: a label is never worth failing a ship for.
    private func findLabelID(named name: String, teamID: String, authorization: String) async -> String? {
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !name.isEmpty else { return nil }
        let data: LabelsData? = try? await send(Self.request(
            Self.labelQuery, variables: ["labelName": name, "teamId": teamID], authorization: authorization
        ))
        // Linear rejects the issue over a label group or a retired label.
        return data.flatMap { $0.team.labels.nodes + $0.issueLabels.nodes }?
            .first { !$0.isGroup && $0.retiredBy == nil }?.id
    }

    /// Each path once, a few at a time, handing each hosted URL to `onUploaded` as it lands. Files missing from disk, or outside the
    /// session folder, are skipped.
    private func uploadAssets(
        _ paths: [String],
        in directory: URL,
        authorization: String,
        onUploaded: (_ path: String, _ assetURL: String) async throws -> Void
    ) async throws {
        var seen: Set<String> = []
        let files = paths.compactMap { path -> (String, URL, Int)? in
            guard seen.insert(path).inserted, let file = SessionStore.safeAssetURL(relativePath: path, in: directory),
                  let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
            else { return nil }
            return (path, file, size)
        }
        try await withThrowingTaskGroup(of: (String, String).self) { group in
            var pending = files.makeIterator()
            func startNext() {
                guard let (path, file, size) = pending.next() else { return }
                group.addTask {
                    try Task.checkCancellation()
                    return (path, try await upload(file, size: size, authorization: authorization))
                }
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
        let contentType = UTType(filenameExtension: file.pathExtension)?.preferredMIMEType ?? "application/octet-stream"
        let data: FileUploadData = try await send(Self.request(
            Self.fileUploadMutation,
            variables: ["contentType": contentType, "filename": name, "size": size],
            authorization: authorization
        ))
        guard data.fileUpload.success, let target = data.fileUpload.uploadFile else {
            throw NitError.linearRequestFailed("No upload URL was returned for \(name).")
        }
        // Streams from disk, so neither recordings nor full-resolution PNGs sit in memory.
        let (_, response) = try await transport {
            try await urlSession.upload(for: Self.uploadRequest(for: target, contentType: contentType), fromFile: file)
        }
        guard let status = (response as? HTTPURLResponse)?.statusCode, 200..<300 ~= status else {
            throw NitError.linearRequestFailed("Uploading \(name) failed (HTTP \(Self.status(of: response))).")
        }
        return target.assetUrl
    }

    private func createIssue(
        _ content: Content,
        key: String,
        destination: Destination,
        authorization: String
    ) async throws -> LinearIssueResult {
        var input: [String: Any] = [
            "teamId": destination.teamID, "title": content.title, "description": Self.marked(content.description, key: key),
        ]
        if let stateID = destination.stateID { input["stateId"] = stateID }
        if let labelID = destination.labelID { input["labelIds"] = [labelID] }
        let data: IssueCreateData = try await send(Self.request(
            Self.issueCreateMutation,
            variables: ["input": input],
            authorization: authorization
        ))
        guard data.issueCreate.success, let issue = data.issueCreate.issue else {
            throw NitError.linearRequestFailed("Linear did not create “\(content.title)”.")
        }
        return issue
    }

    /// Reports the issue, then adds its context as a comment. The link is saved first, so a slow comment can't lose it,
    /// and the comment is posted even if saving fails, since a retry only finds the issue. The issue stands without its
    /// comment, so a failed one is only logged.
    private func finish(
        _ issue: LinearIssueResult,
        pinIDs: [PinItem.ID],
        context: String?,
        key: String,
        authorization: String,
        onProgress: @Sendable (LinearShipEvent) async throws -> Void
    ) async throws {
        var failure: (any Error)?
        do { try await onProgress(.created(pinIDs: pinIDs, issue: issue)) } catch { failure = error }
        if let context {
            do {
                try await createComment(context + "\n\n" + Self.contextMarker(key), on: issue, authorization: authorization)
            } catch {
                Self.logger.error("The context comment on \(issue.identifier) failed: \(error.localizedDescription)")
            }
        }
        if let failure { throw failure }
    }

    private func createComment(_ body: String, on issue: LinearIssueResult, authorization: String) async throws {
        let data: CommentCreateData = try await send(Self.request(
            Self.commentCreateMutation,
            variables: ["input": ["issueId": issue.id, "body": body]],
            authorization: authorization
        ))
        guard data.commentCreate.success else {
            throw NitError.linearRequestFailed("Linear did not add the comment.")
        }
    }

    private func send<T: Decodable>(_ request: URLRequest) async throws -> T {
        let (data, response) = try await transport { try await urlSession.data(for: request) }
        return try Self.parse(data, status: Self.status(of: response))
    }

    /// Reports network failures as `NitError` while letting cancellation through.
    private func transport<T>(_ body: () async throws -> T) async throws -> T {
        do {
            return try await body()
        } catch let error as URLError where error.code != .cancelled {
            throw NitError.linearRequestFailed(error.localizedDescription)
        }
    }

    // MARK: Requests

    static let teamQuery = """
        query Team($key: String!, $stateName: String!) { teams(filter: { key: { eq: $key } }) { \
        nodes { id key name states(filter: { name: { eqIgnoreCase: $stateName } }) { nodes { id name } } } } }
        """
    static let allTeamsQuery = """
        query AllTeams($stateName: String!) { teams(first: 50) { \
        nodes { id key name states(filter: { name: { eqIgnoreCase: $stateName } }) { nodes { id name } } } } }
        """
    /// Only labels an issue in this team can carry: its own, those of its parent teams, and the workspace's.
    static let labelQuery = """
        query Label($teamId: String!, $labelName: String!) { \
        team(id: $teamId) { labels(filter: { name: { eqIgnoreCase: $labelName } }) { \
        nodes { id name isGroup retiredBy { id } } } } \
        issueLabels(filter: { name: { eqIgnoreCase: $labelName }, team: { null: true } }) { \
        nodes { id name isGroup retiredBy { id } } } }
        """
    static let fileUploadMutation = """
        mutation FileUpload($contentType: String!, $filename: String!, $size: Int!) { \
        fileUpload(contentType: $contentType, filename: $filename, size: $size) { \
        success uploadFile { uploadUrl assetUrl headers { key value } } } }
        """
    /// By the key alone, which is the same in every form of the markers.
    static let issueLookupQuery = """
        query IssueLookup($teamId: ID!, $key: String!) { \
        issues(filter: { team: { id: { eq: $teamId } }, description: { contains: $key } }, first: 1) { \
        nodes { id identifier url title \
        comments(filter: { body: { contains: $key } }, first: 1) { nodes { id } } } } }
        """
    static let issueCreateMutation = """
        mutation IssueCreate($input: IssueCreateInput!) { \
        issueCreate(input: $input) { success issue { id identifier url title } } }
        """
    static let commentCreateMutation = """
        mutation CommentCreate($input: CommentCreateInput!) { \
        commentCreate(input: $input) { success comment { id } } }
        """
    /// Linear takes an identifier like `ACME-1` for the ID. Only comments that can hold a key are asked
    /// for, which leaves out most of a long discussion.
    static let issueForUpdateQuery = """
        query IssueForUpdate($id: String!) { issue(id: $id) { id identifier url title description \
        comments(filter: { or: [{ body: { contains: "renn-session-" } }, { body: { contains: "renn-pin-" } }, \
        { body: { contains: "renn-walkthrough-" } }, { body: { contains: "nit-session-" } }, { body: { contains: "nit-pin-" } }, \
        { body: { contains: "nit-walkthrough-" } }, { body: { contains: "pinpoint-" } }] }, first: 50) { nodes { id body } } } }
        """
    static let issueUpdateMutation = """
        mutation IssueUpdate($id: String!, $input: IssueUpdateInput!) { \
        issueUpdate(id: $id, input: $input) { success issue { id identifier url title } } }
        """
    static let commentUpdateMutation = """
        mutation CommentUpdate($id: String!, $input: CommentUpdateInput!) { \
        commentUpdate(id: $id, input: $input) { success } }
        """

    /// Personal keys (`lin_api_…`) go in raw; OAuth tokens need the `Bearer` prefix.
    static func authorization(for apiKey: String) throws -> String {
        var parts = apiKey.split(whereSeparator: \.isWhitespace)
        let hadPrefix = parts.first?.lowercased() == "bearer"
        if hadPrefix { parts.removeFirst() }
        let token = parts.joined()
        guard !token.isEmpty else { throw NitError.linearAPIKeyMissing }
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
    static func uploadRequest(for target: UploadTarget, contentType: String) throws -> URLRequest {
        guard let url = URL(string: target.uploadUrl) else {
            throw NitError.linearRequestFailed("Linear returned an invalid upload URL.")
        }
        var request = URLRequest(url: url, timeoutInterval: 60)
        request.httpMethod = "PUT"
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.setValue("public, max-age=31536000", forHTTPHeaderField: "Cache-Control")
        for header in target.headers { request.setValue(header.value, forHTTPHeaderField: header.key) }
        return request
    }

    // MARK: Responses

    /// Unwraps `data`, preferring Linear's own error message over a bare status code.
    static func parse<T: Decodable>(_ data: Data, status: Int) throws -> T {
        if status == 401 { throw NitError.linearRequestFailed("Linear rejected the API key.") }
        // Decoded on its own because a failed mutation returns `data` in a shape `T` can't represent.
        if let error = try? JSONDecoder().decode(GraphQLErrors.self, from: data).errors.first {
            let message = error.extensions?.userPresentableMessage ?? error.message
            throw NitError.linearRequestFailed(SecretRedactor.redact(message))
        }
        guard 200..<300 ~= status, let response = try? JSONDecoder().decode(GraphQLData<T>.self, from: data) else {
            throw NitError.linearRequestFailed("Unexpected response (HTTP \(status)).")
        }
        return response.data
    }

    private static func status(of response: URLResponse) -> Int {
        (response as? HTTPURLResponse)?.statusCode ?? 0
    }

    // MARK: Content

    /// What an issue says, before its markers.
    struct Content {
        let title, description: String
        /// For the first comment. Nil when the description says it all.
        let context: String?
    }

    /// - Parameter grouped: The issue is about the session, or this part of it, rather than about a single highlight.
    static func content(
        of session: QASession, pins: [PinItem], grouped: Bool, video: Recording, assetURLs: [String: String]
    ) -> Content {
        let title = if pins.isEmpty { walkthroughTitle(of: session) } else if grouped {
            session.exportedTitle ?? groupedTitle(for: pins)
        } else { SecretRedactor.redactLabelled(pins[0].displayTitle) }
        return Content(
            title: title,
            description: grouped
                ? LinearTicket.description(of: session, pins: pins, video: video, assetURLs: assetURLs)
                : LinearTicket.description(of: pins[0], assetURLs: assetURLs),
            // Read together, later highlights only need the steps no earlier one showed.
            context: LinearTicket.context(
                of: session, pins: pins, trails: MarkdownExporter.deltaTrails(of: pins), isWhole: grouped, assetURLs: assetURLs
            )
        )
    }

    /// Of issues that hold several highlights.
    static let sessionKeyPrefix = "renn-session-"
    static let pinKeyPrefix = "renn-pin-"

    /// Renn was called Pinpoint, then Nit, and issues filed back then keep their keys.
    private static let formerKeyPrefixes = ["nit-", "pinpoint-"]

    /// What the key would be if it was made today, to compare it with others.
    private static func currentForm(of key: String) -> String {
        formerKeyPrefixes.first(where: key.hasPrefix).map { "renn-" + key.dropFirst($0.count) } ?? key
    }

    static func isSessionKey(_ key: String) -> Bool { currentForm(of: key).hasPrefix(sessionKeyPrefix) }

    static func walkthroughKey(of session: QASession) -> String { "renn-walkthrough-\(session.id)" }

    /// Also as Nit filed it, since a session forgets the key once its issue is there.
    static func walkthroughKeys(of session: QASession) -> [String] { [walkthroughKey(of: session), "nit-walkthrough-\(session.id)"] }

    /// A visible footer, since Linear shows HTML comments, which older versions used, as text. Linear also takes the
    /// italics off the key, so what it returns must never be compared with this exactly.
    static func marker(_ key: String) -> String { "_Tracked by Renn · `\(key)`_" }

    static func contextMarker(_ key: String) -> String { "_Renn context · `\(key)`_" }

    /// Whether `line` is `marker`, or the same from when Renn was called Nit.
    static func isMarker(_ line: String?, _ marker: String) -> Bool {
        line == marker || line == marker.replacing("Renn ", with: "Nit ")
    }

    /// Replaces a context comment there is nothing left to say in.
    static let emptyContext = "_The description says it all._"

    private static func uploadedURLs(_ session: QASession, _ pins: [PinItem]) -> [String: String] {
        var urls = pins.reduce(into: [String: String]()) { $0.merge($1.uploadedAssetURLs) { kept, _ in kept } }
        if let path = session.videoPath { urls[path] = session.uploadedVideoURL }
        return urls
    }

    static func marked(_ description: String, key: String) -> String { description + "\n\n" + marker(key) }

    static func keyPart(_ id: PinItem.ID) -> String { id.uuidString.lowercased() }

    static func groupedTitle(for pins: [PinItem]) -> String {
        let first = SecretRedactor.redactLabelled(pins[0].displayTitle)
        return pins.count == 1 ? first : "Session: \(first) (+\(pins.count - 1) more)"
    }

    static func walkthroughTitle(of session: QASession) -> String {
        if let title = session.exportedTitle { return title }
        let opening = session.transcriptSegments.map { WhisperTextFilter.removingBrackets(from: $0.text) }
            .filter { !$0.isEmpty }.prefix(3).joined(separator: " ")
        let title = VoiceFeedbackStructurer.structure(opening).title
        return title.isEmpty ? "Walkthrough" : "Walkthrough: \(SecretRedactor.redactLabelled(title))"
    }

    /// The session's video, as far as Linear can take it.
    enum Recording: Equatable {
        case none
        case file(String)
        case tooLarge(Int)

        var path: String? { if case .file(let path) = self { path } else { nil } }
    }

    static func recording(of session: QASession, in directory: URL) -> Recording {
        guard let path = session.videoPath, let file = MarkdownExporter.recording(of: session, in: directory),
              let size = try? file.resourceValues(forKeys: [.fileSizeKey]).fileSize
        else { return .none }
        return size <= maxVideoBytes ? .file(path) : .tooLarge(size)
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

    /// Where a new issue goes, and the status and label it starts with.
    struct Destination {
        let teamID: String
        let stateID, labelID: String?
    }

    struct Team: Decodable {
        struct State: Decodable { let id, name: String }
        struct States: Decodable { let nodes: [State] }
        let id, key, name: String
        let states: States?
    }

    struct TeamsData: Decodable {
        struct Connection: Decodable { let nodes: [Team] }
        let teams: Connection
    }

    struct LabelsData: Decodable {
        struct Label: Decodable {
            struct User: Decodable { let id: String }
            let id: String
            let isGroup: Bool
            let retiredBy: User?
        }
        struct Connection: Decodable { let nodes: [Label] }
        struct Team: Decodable { let labels: Connection }
        let team: Team
        let issueLabels: Connection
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

    /// An issue from an earlier attempt.
    struct FoundIssue: Decodable {
        private struct Comments: Decodable {
            struct Comment: Decodable { let id: String }
            let nodes: [Comment]
        }
        private enum CodingKeys: CodingKey { case comments }

        let issue: LinearIssueResult
        /// Linear said there is no context comment. False when it said nothing, so none is ever posted twice.
        let lacksContext: Bool

        init(from decoder: any Decoder) throws {
            issue = try LinearIssueResult(from: decoder)
            let comments = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(Comments.self, forKey: .comments)
            lacksContext = comments?.nodes.isEmpty == true
        }
    }

    struct IssuesData: Decodable {
        struct Connection: Decodable { let nodes: [FoundIssue] }
        let issues: Connection
    }

    struct IssueCreateData: Decodable {
        struct Payload: Decodable { let success: Bool; let issue: LinearIssueResult? }
        let issueCreate: Payload
    }

    struct IssueForUpdateData: Decodable {
        struct Comment: Decodable { let id, body: String }
        struct Comments: Decodable { let nodes: [Comment] }
        struct Issue: Decodable {
            let id: String
            let description: String?
            let comments: Comments
        }
        let issue: Issue
    }

    struct IssueUpdateData: Decodable {
        struct Payload: Decodable { let success: Bool; let issue: LinearIssueResult? }
        let issueUpdate: Payload
    }

    struct CommentUpdateData: Decodable {
        struct Payload: Decodable { let success: Bool }
        let commentUpdate: Payload
    }

    struct CommentCreateData: Decodable {
        struct Payload: Decodable { let success: Bool }
        let commentCreate: Payload
    }
}
