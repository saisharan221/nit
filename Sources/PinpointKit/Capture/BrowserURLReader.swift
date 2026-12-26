import AppKit

/// Reads the active tab's URL from the browsers Pinpoint knows, already sanitized.
/// Returns nil on any failure (Automation not granted, no window, slow browser) and never waits past `deadline`.
/// The first read of each browser triggers macOS's one-time Automation prompt.
public actor BrowserURLReader {
    private static let cacheLifetime: TimeInterval = 0.5
    private static let deadline: Duration = .milliseconds(400)

    private var cache: [String: (url: String?, readAt: Date)] = [:]
    private var inFlight: [String: Task<String?, Never>] = [:]
    private let runner = ScriptRunner()

    public init() {}

    public static func isSupported(bundleID: String?) -> Bool {
        bundleID.map { !scripts(for: $0).isEmpty } ?? false
    }

    /// - Parameter fresh: Skips the cache, for a pin taken right after navigating. A read already under way still
    ///   counts, since it started after the click that led here.
    public func url(forBundleID bundleID: String, fresh: Bool = false) async -> String? {
        if !fresh, let cached = cache[bundleID], Date().timeIntervalSince(cached.readAt) < Self.cacheLifetime {
            return cached.url
        }
        // Joining a pending read keeps an unanswered Automation prompt from stacking up requests.
        let read = inFlight[bundleID] ?? startRead(bundleID)
        return await Self.value(of: read, within: Self.deadline)
    }

    private func startRead(_ bundleID: String) -> Task<String?, Never> {
        let runner = runner
        let task = Task {
            let raw = await runner.run(Self.scripts(for: bundleID), targeting: bundleID)
            let url = raw.flatMap(Self.sanitized)
            cache[bundleID] = (url, Date())
            inFlight[bundleID] = nil
            return url
        }
        inFlight[bundleID] = task
        return task
    }

    /// Unlike a task group, this doesn't wait for the losing side.
    private static func value(of read: Task<String?, Never>, within deadline: Duration) async -> String? {
        let (results, continuation) = AsyncStream.makeStream(of: String?.self)
        Task {
            continuation.yield(await read.value)
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: deadline)
            continuation.yield(nil)
            continuation.finish()
        }
        defer { timer.cancel() }
        for await result in results { return result }
        return nil
    }

    static func sanitized(_ raw: String) -> String? {
        // `data:` URLs embed whole documents.
        guard !raw.isEmpty, !raw.lowercased().hasPrefix("data:") else { return nil }
        return SecretRedactor.sanitizeURL(raw)
    }

    private static let chromiumBundleIDs: Set = [
        "com.google.Chrome", "com.google.Chrome.beta", "com.google.Chrome.canary", "com.google.Chrome.dev",
        "company.thebrowser.Browser", "com.brave.Browser", "com.microsoft.edgemac", "org.chromium.Chromium",
    ]

    /// Expressions to try in order.
    private static func scripts(for bundleID: String) -> [String] {
        let activeTab = "URL of active tab of front window"
        return switch bundleID {
        case "com.apple.Safari", "com.apple.SafariTechnologyPreview": ["URL of current tab of front window"]
        case "company.thebrowser.dia": ["URL of (first tab of front window whose isFocused is true)", activeTab]
        case _ where chromiumBundleIDs.contains(bundleID): [activeTab]
        default: []
        }
    }
}

/// Confines `NSAppleScript`, which isn't thread-safe, to one background queue. Scripts are compiled once.
private final class ScriptRunner: @unchecked Sendable {
    private let queue = DispatchQueue(label: "com.pinpoint.browser-url", qos: .userInitiated)
    private var compiled: [String: NSAppleScript] = [:]

    func run(_ expressions: [String], targeting bundleID: String) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: autoreleasepool {
                    // `tell application` would launch a browser that isn't running.
                    guard !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty else {
                        return nil
                    }
                    return expressions.lazy.compactMap { self.evaluate($0, bundleID: bundleID) }.first
                })
            }
        }
    }

    private func evaluate(_ expression: String, bundleID: String) -> String? {
        let source = """
            with timeout of 1 second
            tell application id "\(bundleID)" to get \(expression)
            end timeout
            """
        guard let script = compiled[source] ?? NSAppleScript(source: source) else { return nil }
        compiled[source] = script
        var error: NSDictionary?
        let result = script.executeAndReturnError(&error)
        return error == nil ? result.stringValue : nil
    }
}
