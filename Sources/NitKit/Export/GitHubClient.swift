import Foundation
import OSLog

/// `owner/repo`, checked, so it can't lead a request anywhere else.
struct GitHubRepository: Equatable, Sendable {
    let name: String

    init?(_ name: String) {
        guard name.wholeMatch(of: /[A-Za-z0-9_.-]+\/[A-Za-z0-9_.-]+/) != nil, !name.contains(".."),
              !name.split(separator: "/").contains(".")
        else { return nil }
        self.name = name
    }
}

/// Files pins, or a whole walkthrough, as GitHub issues that say what a Linear issue would. GitHub has no way to attach
/// files, so screenshots are committed to a branch of their own that shares no history with the code. Recordings stay on
/// this Mac.
struct GitHubClient: Sendable {
    static let assetsBranch = "renn-assets"
    /// GitHub refuses more than 65,536 and 256.
    static let maxBodyLength = 60_000, maxTitleLength = 250
    private static let logger = Logger(subsystem: "com.renn", category: "github")
    /// Keeps nothing on disk.
    var urlSession = URLSession(configuration: .ephemeral)

    private typealias Problem = (identifier: String, reason: String)

    // MARK: Shipping

    /// Follows the rules of `LinearShipping.shipSession`. A context comment that fails doesn't stop the rest and is
    /// reported at the end, once every issue is filed.
    /// - Parameter onProgress: Its events belong into the session with `record(_:in:)`, for `.github`.
    func shipSession(
        _ session: QASession,
        directory: URL,
        token: String,
        repo: String,
        label: String = "",
        grouped: Bool,
        onProgress: @Sendable (LinearShipEvent) async throws -> Void = { _ in }
    ) async throws -> [LinearIssueResult] {
        var session = session.linked(to: .github)
        if !session.exportsWalkthrough { session = session.withoutWalkthrough() }
        var pins = session.pins.filter(\.isSelectedForExport)
        guard !pins.isEmpty || session.canShipWalkthrough else { return [] }
        guard let repo = GitHubRepository(repo) else { throw NitError.githubRepoInvalid }
        let api = API(repo: repo, token: token, urlSession: urlSession)

        var filed: [LinearIssueResult] = []
        var uncommented: [Problem] = []
        /// The link is saved first, so a slow comment can't lose it, and the comment is posted even if saving fails.
        /// - Parameter isNew: One found again may have its comment already.
        func finish(_ issue: API.Issue, _ pins: [PinItem], context: String?, key: String, isNew: Bool) async throws {
            let (result, ids) = (issue.result(in: repo), pins.map(\.id))
            filed.append(result)
            var failure: (any Error)?
            do { try await onProgress(.created(pinIDs: ids, issue: result)) } catch { failure = error }
            do {
                var comment = isNew ? nil : try await api.contextComment(of: issue, key: key)
                if comment == nil, let context {
                    comment = try await api.comment(Self.body(context, LinearClient.contextMarker(key)), on: issue)
                }
                if let comment { try await onProgress(.commented(pinIDs: ids, commentID: comment.id)) }
            } catch {
                let reason = try Self.reason(of: error)
                Self.logger.error("The context comment on \(result.identifier) failed: \(reason)")
                uncommented.append((result.identifier, reason))
            }
            if let failure { throw failure }
        }

        let submitted = pins.isEmpty ? [session.walkthroughLinearSubmissionKey] : pins.map(\.linearSubmissionKey)
        for (key, issue) in try await api.issues(withKeys: Set(submitted.compactMap(\.self)), since: session.startedAt) {
            var own = pins.filter { $0.linearSubmissionKey == key }
            // Filed without the story, it stays without, even if what it left out is deleted since.
            let isPartial = own.contains { $0.linearIncludesWalkthrough == false }
            if isPartial { own = own.map { $0.inOwnText() } }
            let context = Self.content(
                of: isPartial ? session.withoutWalkthrough() : session, pins: own, grouped: Self.isGrouped(own, key),
                images: Self.hosted(own, of: session.id, in: repo)
            ).context
            try await finish(issue, own, context: context, key: key, isNew: false)
            pins.removeAll { pin in own.contains { $0.id == pin.id } }
        }
        if !filed.isEmpty {
            guard !pins.isEmpty else {
                try Self.report(uncommented, of: filed)
                return filed
            }
            session = session.withoutWalkthrough()
            pins = pins.map { $0.inOwnText() }
        }
        if pins.isEmpty, session.transcriptSegments.allSatisfy({ $0.text.allSatisfy(\.isWhitespace) }) {
            throw NitError.nothingToExport("There is nothing to ship: nothing was said, and recordings stay on this Mac.")
        }

        let images = try await upload(pins, of: session.id, in: directory, to: api, known: [:], onProgress: onProgress)
        for group in grouped || pins.isEmpty ? [pins] : pins.map({ [$0] }) {
            do {
                let key = Self.newKey(for: group, of: session, grouped: grouped)
                try await onProgress(.submitting(
                    pinIDs: group.map(\.id), key: key, grouped: grouped,
                    includesWalkthrough: grouped && session.exportsWalkthrough && session.hasWalkthroughContent
                ))
                let content = Self.content(of: session, pins: group, grouped: grouped || group.isEmpty, images: images)
                var fields = Self.fields(content, key: key)
                let label = label.trimmingCharacters(in: .whitespacesAndNewlines)
                if !label.isEmpty { fields["labels"] = [label] }
                let issue: API.Issue = try await api.send("POST", "issues", fields)
                try await finish(issue, group, context: content.context, key: key, isNew: true)
            } catch where !filed.isEmpty {
                let failed = group.count == 1 ? "Highlight #\(group[0].index)" : "The rest"
                try Self.report(uncommented, of: filed, failure: "\(failed) failed: \(try Self.reason(of: error))")
            }
        }
        try Self.report(uncommented, of: filed)
        return filed
    }

    /// Throws if anything went wrong, naming the issues that were filed all the same.
    private static func report(_ uncommented: [Problem], of filed: [LinearIssueResult], failure: String? = nil) throws {
        let comments = uncommented.first.map {
            "Couldn’t add the context comment to \(uncommented.map(\.identifier).joined(separator: ", ")): \($0.reason)"
        }
        let problems = [failure, comments].compactMap(\.self)
        guard !problems.isEmpty else { return }
        throw NitError.githubShipIncomplete(filed.map(\.identifier), reason: problems.joined(separator: " "))
    }

    // MARK: Updating

    /// Follows the rules of `LinearShipping.updateShippedIssues`. Each issue is updated in the repository it is in.
    func updateShippedIssues(
        in session: QASession,
        pinIDs: [PinItem.ID]?,
        directory: URL,
        token: String,
        onProgress: @Sendable (LinearShipEvent) async throws -> Void = { _ in }
    ) async throws -> [LinearIssueResult] {
        let session = session.linked(to: .github)
        let issues = session.filedIssues(covering: pinIDs)
        var updated: [LinearIssueResult] = []
        var failures: [Problem] = []
        var outdated: [Problem] = []
        // By repository, so a file that several issues show is uploaded once.
        var images: [String: [String: String]] = [:]
        for (issue, name) in zip(issues, QASession.names(of: issues.map { ($0.identifier, $0.id) })) {
            do {
                try Task.checkCancellation()
                guard let repo = GitHubRepository(issue.id ?? "") else { throw NitError.githubRepoInvalid }
                let api = API(repo: repo, token: token, urlSession: urlSession)
                let pins = issue.pins
                let keys = pins.isEmpty ? LinearClient.walkthroughKeys(of: session) : [pins[0].linearSubmissionKey ?? ""]
                guard let number = Int(issue.identifier.dropFirst()), pins.allSatisfy({ $0.linearSubmissionKey == keys[0] }) else {
                    throw API.unmarked(name)
                }
                let key = try await api.issue(number, markedWith: keys, name: name).key
                let grouped = Self.isGrouped(pins, key)
                let scoped = LinearClient.scoped(
                    session, to: pins, grouped: grouped,
                    includesWalkthrough: pins.isEmpty || grouped && pins.allSatisfy { $0.linearIncludesWalkthrough == true },
                    repo: repo.name
                )
                let shown = try await upload(
                    pins, of: session.id, in: directory, to: api, known: images[repo.name] ?? [:], onProgress: onProgress
                )
                images[repo.name] = shown
                let content = Self.content(of: scoped, pins: scoped.pins, grouped: grouped, images: shown)
                // Someone may have changed or moved it during the uploads.
                let filed = try await api.issue(number, markedWith: [key], name: name).issue
                let _: API.Issue = try await api.send("PATCH", "issues/\(number)", Self.fields(content, key: key))
                updated.append(LinearIssueResult(id: repo.name, identifier: name, url: filed.htmlUrl, title: content.title))
                do {
                    let ids = pins.map(\.id)
                    let known = pins.isEmpty ? session.githubCommentID : pins.compactMap(\.githubCommentID).first
                    if let comment = try await updateContext(content.context, on: filed, known: known, key: key, api), comment != known {
                        try await onProgress(.commented(pinIDs: ids, commentID: comment))
                    }
                } catch { outdated.append((name, try Self.reason(of: error))) }
            } catch {
                failures.append((name, try Self.reason(of: error)))
            }
        }
        try LinearClient.report(failures, outdated: outdated, updated: updated)
        return updated
    }

    /// Rewrites the context comment Renn wrote, or adds one when there is none. Returns its ID.
    private func updateContext(_ context: String?, on issue: API.Issue, known: Int?, key: String, _ api: API) async throws -> Int? {
        let marker = LinearClient.contextMarker(key)
        guard let comment = try await api.contextComment(of: issue, key: key, id: known) else {
            guard let context else { return nil }
            return try await api.comment(Self.body(context, marker), on: issue).id
        }
        let body = Self.body(context ?? LinearClient.emptyContext, marker)
        let _: API.Comment = try await api.send("PATCH", "issues/comments/\(comment.id)", ["body": body])
        return comment.id
    }

    // MARK: Screenshots

    /// Commits the screenshots of `pins` that aren't in the repository yet, all at once. Returns where every one is, by
    /// its path in the session. Skips what is missing, isn't an image, or is a link to another file.
    private func upload(
        _ pins: [PinItem], of sessionID: String, in directory: URL, to api: API, known: [String: String],
        onProgress: @Sendable (LinearShipEvent) async throws -> Void
    ) async throws -> [String: String] {
        var urls = Self.hosted(pins, of: sessionID, in: api.repo).merging(known) { $1 }
        var uploaded: [String] = []
        var tree: [[String: String]] = []
        var head: API.Head?
        for path in Self.screenshots(of: pins) where urls[path] == nil && !uploaded.contains(path) {
            guard let data = SessionStore.readAsset(relativePath: path, in: directory), Self.isImage(data) else { continue }
            if uploaded.isEmpty { head = try await api.assetsHead() }
            let blob: API.Object = try await api.send(
                "POST", "git/blobs", ["content": data.base64EncodedString(), "encoding": "base64"]
            )
            uploaded.append(path)
            tree.append(["path": Self.target(path, sessionID), "mode": "100644", "type": "blob", "sha": blob.sha])
        }
        guard !uploaded.isEmpty else { return urls }
        let commit: String
        do {
            commit = try await api.commit(tree, on: head)
        } catch NitError.githubRequestFailed(_, status: 409), NitError.githubRequestFailed(_, status: 422) {
            // Someone else's screenshots got there first, so these go on top of them.
            commit = try await api.commit(tree, on: try await api.assetsHead())
        }
        for path in uploaded {
            let url = Self.filesURL(in: api.repo) + commit + Self.suffix(path, sessionID)
            urls[path] = url
            try await onProgress(.uploaded(relativePath: path, assetURL: url))
        }
        return urls
    }

    private static func screenshots(of pins: [PinItem]) -> [String] {
        pins.flatMap { [$0.annotatedImagePath, $0.croppedImagePath] }.compactMap(\.self)
    }

    /// Whether this is a PNG or JPEG, whatever the file is called.
    private static func isImage(_ data: Data) -> Bool {
        data.starts(with: [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) || data.starts(with: [0xFF, 0xD8, 0xFF])
    }

    private static func target(_ path: String, _ sessionID: String, folder: String = "renn") -> String {
        "\(folder)/\(sessionID)/\((path as NSString).lastPathComponent)"
    }

    private static func filesURL(in repo: GitHubRepository) -> String { "https://github.com/\(repo.name)/blob/" }

    /// What follows the commit. This address shows for everyone who can see the repository, also a private one.
    private static func suffix(_ path: String, _ sessionID: String, folder: String = "renn") -> String {
        let target = target(path, sessionID, folder: folder)
        return "/\(target.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? target)?raw=true"
    }

    /// Where earlier uploads are, also those from when Renn was called Nit. Leaves out any address that isn't exactly
    /// that of this file of this session in `repo`.
    private static func hosted(_ pins: [PinItem], of sessionID: String, in repo: GitHubRepository) -> [String: String] {
        let start = filesURL(in: repo)
        return pins.reduce(into: [:]) { urls, pin in
            for path in screenshots(of: [pin]) {
                guard let url = pin.uploadedAssetURLs[path], url.hasPrefix(start),
                      let suffix = ["renn", "nit"].map({ suffix(path, sessionID, folder: $0) }).first(where: url.hasSuffix),
                      url.dropFirst(start.count).dropLast(suffix.count).wholeMatch(of: /[0-9a-f]{40}/) != nil
                else { continue }
                urls[path] = url
            }
        }
    }

    // MARK: Content

    private static func content(
        of session: QASession, pins: [PinItem], grouped: Bool, images: [String: String]
    ) -> LinearClient.Content {
        LinearClient.content(of: session, pins: pins, grouped: grouped, video: .none, assetURLs: images)
    }

    private static func fields(_ content: LinearClient.Content, key: String) -> [String: Any] {
        [
            "title": String(content.title.prefix(maxTitleLength)),
            "body": body(content.description, LinearClient.marker(key)),
        ]
    }

    /// Text that is too long ends after a line, never without its marker.
    static func body(_ text: String, _ marker: String) -> String {
        guard text.utf16.count > maxBodyLength else { return text + "\n\n" + marker }
        let start = text[..<String.Index(utf16Offset: maxBodyLength, in: text)]
        let end = start.lastIndex(of: "\n") ?? start.endIndex
        return start[..<end] + "\n\n_The rest was too long for GitHub._\n\n" + marker
    }

    private static func isGrouped(_ pins: [PinItem], _ key: String) -> Bool { pins.count != 1 || LinearClient.isSessionKey(key) }

    private static func newKey(for pins: [PinItem], of session: QASession, grouped: Bool) -> String {
        guard let first = pins.first else { return LinearClient.walkthroughKey(of: session) }
        return "\(grouped ? LinearClient.sessionKeyPrefix : LinearClient.pinKeyPrefix)\(session.id)-\(LinearClient.keyPart(first.id))"
    }

    /// Why something failed, to show after what failed. Throws when it was only cancelled.
    private static func reason(of error: any Error) throws -> String {
        if Task.isCancelled || error is CancellationError { throw CancellationError() }
        return if case .githubRequestFailed(let reason, _) = error as? NitError { reason } else { SecretRedactor.redactLabelled(error.localizedDescription) }
    }
}

// MARK: - Requests

/// What Renn asks of one repository.
private struct API {
    static let pageSize = 100

    let repo: GitHubRepository
    let token: String
    let urlSession: URLSession

    typealias Head = (commit: String, tree: String)

    struct Object: Decodable { let sha: String }
    struct Reference: Decodable { let object: Object }
    struct Commit: Decodable {
        let message: String
        let tree: Object
    }
    struct Tree: Decodable {
        struct Entry: Decodable { let path, type: String }
        let tree: [Entry]
    }
    struct Failure: Decodable { let message: String }
    struct User: Decodable, Equatable { let id: Int }

    struct Comment: Decodable {
        let id: Int
        let body, issueUrl: String?
        let user: User?
    }

    struct Issue: Decodable {
        struct PullRequest: Decodable {}
        let number: Int
        let title, htmlUrl, repositoryUrl: String
        let body: String?
        let createdAt: Date
        let user: User?
        let pullRequest: PullRequest?

        func result(in repo: GitHubRepository) -> LinearIssueResult {
            LinearIssueResult(id: repo.name, identifier: "#\(number)", url: htmlUrl, title: title)
        }

        /// Whether this is the issue filed with `key`: its footer must be the very last line.
        func isMarked(_ key: String) -> Bool { pullRequest == nil && LinearClient.isMarker(lastLine(of: body), LinearClient.marker(key)) }
    }

    static func unmarked(_ name: String) -> NitError {
        .githubRequestFailed("\(name) doesn’t end with this session’s Renn marker, so it was left unchanged.")
    }

    private var root: String { "https://api.github.com/repos/\(repo.name)" }

    /// The issue with this number and its key, if it is still the one filed with any of `keys`. One that was transferred can come back with
    /// the number it has elsewhere, which means a different issue here.
    func issue(_ number: Int, markedWith keys: [String], name: String) async throws -> (issue: Issue, key: String) {
        let issue: Issue = try await send("GET", "issues/\(number)")
        guard issue.number == number, Self.isSame(issue.repositoryUrl, root),
              Self.isSame(issue.htmlUrl, "https://github.com/\(repo.name)/issues/\(number)")
        else { throw NitError.githubRequestFailed("\(name) was moved to another repository, so it was left unchanged.") }
        guard let key = keys.first(where: issue.isMarked) else { throw Self.unmarked(name) }
        return (issue, key)
    }

    /// GitHub ignores case in names.
    private static func isSame(_ url: String?, _ other: String) -> Bool { url?.lowercased() == other.lowercased() }

    /// The issues filed with these keys. Goes through the list, since GitHub's search takes a while to know new ones.
    func issues(withKeys keys: Set<String>, since start: Date) async throws -> [(key: String, issue: Issue)] {
        guard !keys.isEmpty else { return [] }
        var found: [(key: String, issue: Issue)] = []
        // This Mac's clock may be ahead.
        let start = start.addingTimeInterval(-86_400)
        try await forEachPage(of: "issues?state=all&sort=created&direction=desc") { (page: [Issue]) in
            for issue in page where Self.isSame(issue.repositoryUrl, root) {
                // A new issue shifts the pages, so one can come twice.
                guard let key = keys.first(where: issue.isMarked), !found.contains(where: { $0.issue.number == issue.number }) else { continue }
                found.append((key, issue))
            }
            return page.allSatisfy { $0.createdAt >= start }
        }
        found.sort { $0.issue.number < $1.issue.number }
        guard Set(found.map(\.key)).count == found.count else {
            throw NitError.githubRequestFailed(
                "\(found.map { "#\($0.issue.number)" }.joined(separator: ", ")) end with the same Renn marker, so it isn’t clear which one is yours. Remove it from the copy."
            )
        }
        return found
    }

    /// The context comment of `issue`, which must end with its marker. Nil when there is none.
    /// - Parameter id: The one Renn wrote. If that wasn't saved, it is the only one with the marker, by whoever filed the
    ///   issue; anything else may be someone's copy.
    func contextComment(of issue: Issue, key: String, id: Int? = nil) async throws -> Comment? {
        let marker = LinearClient.contextMarker(key)
        if let id {
            let comment: Comment
            do { comment = try await send("GET", "issues/comments/\(id)") } catch NitError.githubRequestFailed(_, status: 404) { return nil }
            guard comment.id == id, Self.isSame(comment.issueUrl, "\(root)/issues/\(issue.number)"),
                  LinearClient.isMarker(lastLine(of: comment.body), marker) else {
                throw NitError.githubRequestFailed("Someone changed it, so it was left unchanged.")
            }
            return comment
        }
        var found: [Comment] = []
        try await forEachPage(of: "issues/\(issue.number)/comments?") { (page: [Comment]) in
            found += page.filter { LinearClient.isMarker(lastLine(of: $0.body), marker) }
            return true
        }
        guard found.count <= 1, found.allSatisfy({ $0.user != nil && $0.user == issue.user }) else {
            throw NitError.githubRequestFailed("It isn’t clear which comment is Renn’s, so all were left unchanged.")
        }
        return found.first
    }

    func comment(_ body: String, on issue: Issue) async throws -> Comment {
        try await send("POST", "issues/\(issue.number)/comments", ["body": body])
    }

    /// The latest commit on the branch for screenshots, and its tree. Nil when there is no such branch. Throws when it
    /// holds anything but Renn's screenshots.
    func assetsHead() async throws -> Head? {
        let reference: Reference
        do { reference = try await send("GET", "git/ref/\(Self.branch)") } catch NitError.githubRequestFailed(_, status: 404) { return nil }
        let head = reference.object.sha
        let latest: Commit = try await send("GET", "git/commits/\(head)")
        let tree: Tree = try await send("GET", "git/trees/\(latest.tree.sha)")
        guard latest.message.hasPrefix(Self.commitPrefix), tree.tree.map(\.path) == ["renn"], tree.tree[0].type == "tree" else {
            throw NitError.githubRequestFailed(
                "\(repo.name) has a \(GitHubClient.assetsBranch) branch that Renn didn’t make, so nothing was uploaded. Rename that branch first."
            )
        }
        return (head, latest.tree.sha)
    }

    private static let branch = "heads/\(GitHubClient.assetsBranch)", commitPrefix = "Renn: upload "

    /// Adds files to the branch for screenshots, or starts it with them, without any history. Returns the commit.
    func commit(_ files: [[String: String]], on head: Head?) async throws -> String {
        var tree: [String: Any] = ["tree": files]
        if let head { tree["base_tree"] = head.tree }
        let written: Object = try await send("POST", "git/trees", tree)
        let commit: Object = try await send("POST", "git/commits", [
            "message": Self.commitPrefix + "screenshots", "tree": written.sha, "parents": [head?.commit].compactMap(\.self),
        ])
        let _: Reference = if head == nil {
            try await send("POST", "git/refs", ["ref": "refs/\(Self.branch)", "sha": commit.sha])
        } else {
            try await send("PATCH", "git/refs/\(Self.branch)", ["sha": commit.sha, "force": false])
        }
        return commit.sha
    }

    /// - Parameter read: Returns whether to go on.
    private func forEachPage<Item: Decodable>(of path: String, _ read: ([Item]) -> Bool) async throws {
        for number in 1... {
            let page: [Item] = try await send("GET", "\(path)&per_page=\(Self.pageSize)&page=\(number)")
            guard read(page), page.count == Self.pageSize else { return }
        }
    }

    /// Every request goes through here, so none starts once the task is cancelled, and no answer is shown with a secret.
    func send<T: Decodable>(_ method: String, _ path: String, _ body: [String: Any]? = nil) async throws -> T {
        try Task.checkCancellation()
        // GitHub lets answers be reused for a minute, in which a branch or an issue can change.
        var request = URLRequest(
            url: URL(string: "\(root)/\(path)")!,
            cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 60
        )
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        request.setValue("2022-11-28", forHTTPHeaderField: "X-GitHub-Api-Version")
        if let body {
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
            request.setValue("application/json; charset=utf-8", forHTTPHeaderField: "Content-Type")
        }
        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await urlSession.data(for: request, delegate: RedirectRefusal())
        } catch {
            if Task.isCancelled || (error as? URLError)?.code == .cancelled { throw CancellationError() }
            throw NitError.githubRequestFailed(redacted(error.localizedDescription))
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        if 200..<300 ~= status, let value = try? decoder.decode(T.self, from: data) { return value }
        let message = switch status {
        case 300..<400: "It was moved, or \(repo.name) was renamed. Check the repository in Settings."
        case 401: "GitHub rejected the login. Check it in Settings."
        case 404: "Not found in \(repo.name), or this login may not see it."
        default:
            (try? decoder.decode(Failure.self, from: data)).map(\.message)
                ?? "Unexpected response (HTTP \(status))."
        }
        throw NitError.githubRequestFailed(redacted(message), status: status)
    }

    private func redacted(_ message: String) -> String {
        SecretRedactor.redactLabelled(message.replacing(token, with: "[REDACTED]"))
    }
}

/// An issue that was transferred, or a repository that was renamed, must not lead a request somewhere else.
private final class RedirectRefusal: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest
    ) async -> URLRequest? { nil }
}

/// The last one with anything in it, without the space after it. The web editor ends lines with a carriage return, too.
private func lastLine(of text: String?) -> String? {
    (text ?? "").split(whereSeparator: \.isNewline).last { !$0.allSatisfy(\.isWhitespace) }
        .map { String($0.replacing(/\s+$/, with: "")) }
}
