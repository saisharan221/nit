import Foundation

/// A pin, or everything said in a session, as `memory.sqlite` remembers it.
struct MemoryEntry: Equatable, Sendable {
    /// Enough to find a session by anything said in it, without keeping an hour of speech twice.
    static let maxBodyLength = 20_000

    let sessionID: String
    /// Nil for the session itself.
    var highlightID: String?
    var place: MemoryPlace
    var componentName: String?
    var title: String
    var body: String
    /// Like `VID-4011, owner/repo#42`.
    var linkedIssues: String
    /// Relative to the session's folder.
    var screenshotPath: String?
    var createdAt: Date

    /// Only what an export of the session would show, since agents read these: no unchecked highlight, and as soon as there
    /// is one, nothing said about the session as a whole.
    static func entries(of session: QASession) -> [MemoryEntry] {
        let exported = session.exportsWalkthrough ? session : session.withoutWalkthrough()
        var entries = exported.pins.filter(\.isSelectedForExport).map { pin in
            let body = [
                pin.note,
                pin.expectedBehavior.isEmpty ? "" : "Expected: \(pin.expectedBehavior)",
                MarkdownExporter.exportedRawVoice(of: pin) ?? "",
            ]
            return MemoryEntry(
                sessionID: session.id,
                highlightID: pin.id.uuidString,
                place: MemoryPlace(appName: pin.appName, windowTitle: pin.windowTitle, url: pin.url),
                componentName: pin.componentHint,
                title: pin.displayTitle,
                body: body.filter { !$0.isEmpty }.joined(separator: "\n"),
                linkedIssues: issues(pin.linearIssueIdentifier, pin.githubIssueRepo, pin.githubIssueNumber),
                screenshotPath: pin.annotatedImagePath,
                createdAt: pin.createdAt
            )
        }
        let speech = exported.transcriptSegments.map(\.text).joined(separator: " ")
        let body = [exported.exportedSummary ?? "", speech].filter { !$0.isEmpty }.joined(separator: "\n")
        let links = issues(session.walkthroughIssueIdentifier, session.githubIssueRepo, session.githubIssueNumber)
        if session.exportsWalkthrough, !body.isEmpty || !links.isEmpty {
            entries.append(MemoryEntry(
                sessionID: session.id,
                place: MemoryPlace.main(of: session),
                title: session.exportedTitle ?? "Walkthrough",
                body: body,
                linkedIssues: links,
                createdAt: session.startedAt
            ))
        }
        return entries.map { $0.redacted() }
    }

    private static func issues(_ linear: String?, _ repo: String?, _ number: Int?) -> String {
        [linear, number.map { "\(repo ?? "")#\($0)" }].compactMap(\.self).joined(separator: ", ")
    }

    /// Whole texts first, then cut, so a cut can't hide part of a secret.
    private func redacted() -> MemoryEntry {
        var entry = self
        entry.componentName = componentName.map(SecretRedactor.redactLabelled)
        entry.title = SecretRedactor.redactLabelled(title)
        entry.body = String(SecretRedactor.redactLabelled(body).prefix(Self.maxBodyLength))
        entry.linkedIssues = SecretRedactor.redactLabelled(linkedIssues)
        entry.screenshotPath = screenshotPath.map(SecretRedactor.redactLabelled)
        // As precise as it is stored, so what comes back is the same.
        entry.createdAt = Date(timeIntervalSince1970: (createdAt.timeIntervalSince1970 * 1000).rounded() / 1000)
        return entry
    }
}

/// Where something was seen. Always redacted.
struct MemoryPlace: Equatable, Sendable {
    /// The site's host, like `localhost:3000` or `tryrenn.dev`, or for a native app its name.
    let projectKey: String
    let appName: String
    var url: String?
    var routePath: String?

    /// As stored.
    init(projectKey: String, appName: String, url: String?, routePath: String?) {
        (self.projectKey, self.appName, self.url, self.routePath) = (projectKey, appName, url, routePath)
    }

    init(appName: String, windowTitle: String? = nil, url: String? = nil) {
        let app = MarkdownExporter.nonEmpty(MarkdownExporter.singleLine(appName)) ?? "Unknown"
        let address = url.flatMap { $0.contains("://") ? MemoryAddress($0) : nil }
        let named = AppContextNaming.productNames(in: [.init(appName: app, windowTitle: windowTitle, url: url)]).first
        self.init(
            projectKey: address?.host ?? Self.withoutChannel(named ?? app),
            appName: app,
            url: url.map(MemoryAddress.normalized),
            routePath: address?.route
        )
    }

    /// Whether the key says no more than which browser it was.
    var isJustABrowser: Bool { AppContextNaming.isBrowser(appName: projectKey) }

    /// Where most of the session took place, as a whole, so without a page.
    static func main(of session: QASession) -> MemoryPlace {
        var counts: [String: (count: Int, place: MemoryPlace)] = [:]
        let places = session.pins.map { MemoryPlace(appName: $0.appName, windowTitle: $0.windowTitle, url: $0.url) }
            + session.recentEvents.map { MemoryPlace(appName: $0.appName, windowTitle: $0.windowTitle, url: $0.url) }
        for place in places { counts[place.projectKey, default: (0, place)].count += 1 }
        let main = counts.values.max { ($0.count, $1.place.projectKey) < ($1.count, $0.place.projectKey) }?.place
        return MemoryPlace(projectKey: main?.projectKey ?? "Unknown", appName: main?.appName ?? "Unknown", url: nil, routePath: nil)
    }

    /// What someone calls a project, as a key: the host if it is an address, else the name as it is.
    static func projectKey(named name: String) -> String {
        let name = MarkdownExporter.singleLine(name)
        let isAddress = name.contains("://") || (!name.contains(" ") && name.contains { $0 == "." || $0 == ":" })
        return (isAddress ? MemoryAddress(name)?.host : nil) ?? withoutChannel(name)
    }

    /// "T3 Code" for `T3 Code (Nightly)`, since all of its builds are the same project.
    private static func withoutChannel(_ name: String) -> String {
        name.replacing(/\ \((?:alpha|beta|canary|dev|nightly|preview)\)$/.ignoresCase(), with: "")
    }
}

/// The parts of a web address that places are compared by.
struct MemoryAddress {
    /// Lowercased, without `www.`, with any unusual port.
    let host: String?
    /// Nil for the front page.
    let route: String?

    /// Also takes `localhost:3000/billing` and `/billing`. Nil for anything that is no web address.
    init?(_ text: String) {
        let text = SecretRedactor.sanitizeURL(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let isRoute = text.hasPrefix("/")
        guard !text.isEmpty,
              let address = URLComponents(string: isRoute ? "http://-" + text : text.contains("://") ? text : "http://" + text),
              let scheme = address.scheme?.lowercased(), ["http", "https"].contains(scheme),
              let name = address.host?.lowercased().replacing(/\.$/, with: ""), !name.isEmpty
        else { return nil }
        let port = address.port.flatMap { $0 == (scheme == "http" ? 80 : 443) ? nil : ":\($0)" } ?? ""
        host = isRoute ? nil : (name.hasPrefix("www.") ? String(name.dropFirst(4)) : name) + port
        let path = address.path.split(separator: "/").joined(separator: "/")
        route = path.isEmpty ? nil : SecretRedactor.redactLabelled("/" + path)
    }

    /// The address without secrets, and with the part in lowercase that ignores case.
    static func normalized(_ text: String) -> String {
        let text = SecretRedactor.sanitizeURL(text.trimmingCharacters(in: .whitespacesAndNewlines))
        let start = text.range(of: "://")?.upperBound ?? text.startIndex
        let end = text[start...].firstIndex { "/?#".contains($0) } ?? text.endIndex
        return text[..<end].lowercased() + text[end...]
    }
}

/// Something about a project that should hold from now on: a rule, a preference or a decision.
struct ProjectNote: Equatable, Sendable {
    static let maxLength = 2_000
    static let maxNameLength = 200

    let id: String
    let projectKey: String
    let appName: String?
    let url: String?
    let note: String
    let updatedAt: Date
}
