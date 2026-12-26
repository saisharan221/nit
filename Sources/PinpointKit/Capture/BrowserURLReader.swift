import AppKit

/// Reads the active tab's URL from the browsers Pinpoint knows, already sanitized.
/// Returns nil on any failure (Automation not granted, no window, slow browser) and never waits past `deadline`.
/// The first read of each browser triggers macOS's one-time Automation prompt. Browsers without AppleScript, like
/// Strawberry and Firefox, are read through Accessibility instead.
public actor BrowserURLReader {
    private static let cacheLifetime: TimeInterval = 0.5
    private static let deadline: Duration = .milliseconds(400)

    private var cache: [String: (url: String?, readAt: Date)] = [:]
    private var inFlight: [String: Task<String?, Never>] = [:]
    private let runner = ScriptRunner()

    public init() {}

    public static func isSupported(bundleID: String?) -> Bool {
        bundleID.map { !scripts(for: $0).isEmpty || accessibilityBrowsers.contains($0) } ?? false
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
            var raw = await runner.run(Self.scripts(for: bundleID), targeting: bundleID)
            if raw == nil { raw = await AccessibilityURLReader.url(of: bundleID) }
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

    /// No AppleScript dictionary, or one without the URL. Dia and Arc fall back here when their script fails.
    static let accessibilityBrowsers: Set = [
        "com.mirror-browser", "org.mozilla.firefox", "org.mozilla.firefoxdeveloperedition", "org.mozilla.nightly",
        "app.zen-browser.zen", "net.waterfox.waterfox", "com.kagi.kagimacOS", "com.vivaldi.Vivaldi",
        "com.operasoftware.Opera", "company.thebrowser.dia", "company.thebrowser.Browser", "ai.perplexity.comet",
    ]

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

/// Finds the page address in a browser's focused window through Accessibility: the web area's `AXURL`, the window's
/// `AXDocument`, or else the address field. Bounded by node count and time so a busy browser can't stall it.
enum AccessibilityURLReader {
    private static let budget: TimeInterval = 0.05
    private static let maxNodes = 250
    private static let maxDepth = 14
    private static let queue = DispatchQueue(label: "com.pinpoint.browser-url.ax", qos: .userInitiated)

    static func url(of bundleID: String) async -> String? {
        guard AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        else { return nil }
        let pid = app.processIdentifier
        return await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: read(pid: pid)) }
        }
    }

    private static func read(pid: pid_t) -> String? {
        let deadline = Date().addingTimeInterval(budget)
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, Float(budget))
        guard let window = element(kAXFocusedWindowAttribute, of: app) ?? element(kAXMainWindowAttribute, of: app)
        else { return nil }
        if let document = value("AXDocument", of: window) as? String, let url = addressURL(from: document) { return url }

        // Breadth-first: the address field is near the top, the web area a little deeper.
        var queue: [(AXUIElement, Int)] = [(window, 0)]
        var addressField: String?
        var visited = 0
        while !queue.isEmpty, visited < maxNodes, Date() < deadline {
            let (node, depth) = queue.removeFirst()
            visited += 1
            AXUIElementSetMessagingTimeout(node, Float(budget))
            let role = value(kAXRoleAttribute, of: node) as? String
            if role == "AXWebArea", let url = value("AXURL", of: node).flatMap(urlString), let address = addressURL(from: url) {
                return address
            }
            if addressField == nil, role == "AXTextField" || role == "AXComboBox",
               let text = value(kAXValueAttribute, of: node) as? String {
                addressField = addressURL(from: text)
            }
            guard depth < maxDepth, let children = value(kAXChildrenAttribute, of: node) as? [AXUIElement] else { continue }
            queue.append(contentsOf: children.map { ($0, depth + 1) })
        }
        return addressField
    }

    /// A full URL, or what an address bar shows (`github.com/org/repo`) made into one. Nil for search text.
    static func addressURL(from text: String) -> String? {
        let text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !text.contains(where: \.isWhitespace) else { return nil }
        let lowered = text.lowercased()
        if lowered.hasPrefix("http://") || lowered.hasPrefix("https://") || lowered.hasPrefix("file://") {
            return URL(string: text)?.host != nil || lowered.hasPrefix("file://") ? text : nil
        }
        let host = text.prefix { $0 != "/" && $0 != "?" && $0 != "#" }
        let isLocal = host.hasPrefix("localhost") || host.hasPrefix("127.0.0.1")
        guard isLocal || host.contains("."),
              host.allSatisfy({ $0.isLetter || $0.isNumber || ".-:".contains($0) }),
              host.last?.isLetter == true || host.last?.isNumber == true,
              let url = URL(string: (isLocal ? "http://" : "https://") + text), url.host != nil
        else { return nil }
        return url.absoluteString
    }

    private static func urlString(_ value: CFTypeRef) -> String? {
        if CFGetTypeID(value) == CFURLGetTypeID() { return (value as! URL).absoluteString }
        return value as? String
    }

    private static func element(_ attribute: String, of element: AXUIElement) -> AXUIElement? {
        guard let value = value(attribute, of: element), CFGetTypeID(value) == AXUIElementGetTypeID() else { return nil }
        return (value as! AXUIElement)
    }

    private static func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }
}
