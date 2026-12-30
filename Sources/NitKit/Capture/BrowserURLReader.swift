import AppKit
import Carbon.HIToolbox

/// Reads the active tab's URL from the browsers Renn knows, already sanitized.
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

    /// Runs each script at most once, and none after the browser quit: `tell application` would launch it again.
    static func firstResult(of expressions: [String], isRunning: () -> Bool, evaluate: (String) -> String?) -> String? {
        for expression in expressions {
            guard isRunning() else { return nil }
            if let result = evaluate(expression) { return result }
        }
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
    private let queue = DispatchQueue(label: "com.renn.browser-url", qos: .userInitiated)
    private var compiled: [String: NSAppleScript] = [:]

    func run(_ expressions: [String], targeting bundleID: String) async -> String? {
        await withCheckedContinuation { continuation in
            queue.async {
                continuation.resume(returning: autoreleasepool {
                    BrowserURLReader.firstResult(
                        of: expressions,
                        isRunning: { !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty },
                        evaluate: { self.evaluate($0, bundleID: bundleID) }
                    )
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

/// What the address search needs from an accessibility element; faked in tests.
protocol AddressNode {
    /// Reads everything asked for in one round trip to the browser.
    func values(_ attributes: [String]) -> [String: Any]
    func children(limit: Int) -> [Self]
}

/// Finds the page address in a browser's focused window through Accessibility: the window's `AXDocument`, the web
/// area's `AXURL`, or else the address bar. Page content is never read, so text typed into a web form can't be
/// mistaken for an address. Does nothing during Secure Input. Bounded by node count and time so a busy browser
/// can't stall it.
enum AccessibilityURLReader {
    private static let budget: TimeInterval = 0.05
    private static let maxNodes = 250
    private static let maxDepth = 14
    static let maxChildren = 40
    private static let queue = DispatchQueue(label: "com.renn.browser-url.ax", qos: .userInitiated)

    static func url(of bundleID: String) async -> String? {
        guard !IsSecureEventInputEnabled(), AXIsProcessTrusted(),
              let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).first
        else { return nil }
        let pid = app.processIdentifier
        return await withCheckedContinuation { continuation in
            queue.async {
                let deadline = Date().addingTimeInterval(budget)
                let app = AXAddressNode(element: AXUIElementCreateApplication(pid), deadline: deadline)
                let window = app.focusedWindow
                continuation.resume(returning: window.flatMap {
                    address(in: $0, isExpired: { Date() >= deadline }, isSecureInput: { IsSecureEventInputEnabled() })
                })
            }
        }
    }

    /// Breadth-first: the address bar is near the top, the web area a little deeper.
    static func address<Node: AddressNode>(
        in window: Node,
        isExpired: () -> Bool,
        isSecureInput: () -> Bool
    ) -> String? {
        guard !isSecureInput(), !isExpired() else { return nil }
        if let url = window.values(["AXDocument"])["AXDocument"].flatMap(addressURL(fromValue:)) { return url }

        var queue: [(node: Node, depth: Int, isInToolbar: Bool)] = [(window, 0, false)]
        var next = 0
        var addressBar: String?
        while next < queue.count, next < maxNodes, !isExpired() {
            let (node, depth, isInToolbar) = queue[next]
            next += 1
            let values = node.values(BrowserField.attributes)
            let field = BrowserField(values)
            if field.role == "AXWebArea" {
                guard !isExpired() else { break }
                if let url = node.values(["AXURL"])["AXURL"].flatMap(addressURL(fromValue:)) {
                    return isSecureInput() ? nil : url
                }
                continue
            }
            if field.isTextInput {
                guard addressBar == nil, field.isAddressBar(inToolbar: isInToolbar), !isExpired() else { continue }
                addressBar = node.values([kAXValueAttribute])[kAXValueAttribute].flatMap(addressURL(fromValue:))
                continue
            }
            guard depth < maxDepth, !isExpired() else { continue }
            let holdsToolbarItems = isInToolbar || field.role == "AXToolbar"
            queue.append(contentsOf: node.children(limit: maxChildren).map { ($0, depth + 1, holdsToolbarItems) })
        }
        return isSecureInput() ? nil : addressBar
    }

    /// What identifies a text field, without reading what is typed in it.
    struct BrowserField {
        static let attributes = [
            kAXRoleAttribute, kAXSubroleAttribute, kAXTitleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute,
        ]
        private static let addressBarIdentifiers: Set = [
            "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", "OmniboxViewViews", "urlbar-input",
        ]
        /// Whole labels, since "Search bookmarks" and "Search history" are fields too.
        private static let addressBarLabels: Set = [
            "address and search bar", "address", "address bar", "location", "smart search field", "url",
        ]

        let role: String?
        let subrole: String?
        let labels: [String]
        let identifier: String?

        init(_ values: [String: Any]) {
            role = values[kAXRoleAttribute] as? String
            subrole = values[kAXSubroleAttribute] as? String
            labels = [kAXTitleAttribute, kAXDescriptionAttribute].compactMap { values[$0] as? String }
            identifier = values[kAXIdentifierAttribute] as? String
        }

        var isTextInput: Bool { ["AXTextField", "AXComboBox", "AXSecureTextField", "AXTextArea"].contains(role ?? "") }

        /// Only a field known to be the address bar, never one that might hold a secret. When in doubt, it isn't.
        func isAddressBar(inToolbar: Bool) -> Bool {
            guard role == "AXTextField" || role == "AXComboBox",
                  !SecretRedactor.isSensitiveField(
                      role: role, subrole: subrole, title: (labels + [identifier ?? ""]).joined(separator: " ")
                  )
            else { return false }
            if let identifier, Self.addressBarIdentifiers.contains(identifier) { return true }
            return inToolbar && labels.contains {
                Self.addressBarLabels.contains($0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
            }
        }
    }

    private static func addressURL(fromValue value: Any) -> String? {
        ((value as? URL)?.absoluteString ?? value as? String).flatMap(addressURL(from:))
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
}

/// A live accessibility element that never waits past `deadline`.
private struct AXAddressNode: AddressNode {
    let element: AXUIElement
    let deadline: Date

    var focusedWindow: AXAddressNode? {
        for attribute in [kAXFocusedWindowAttribute, kAXMainWindowAttribute] {
            guard let value = values([attribute])[attribute] as CFTypeRef?,
                  CFGetTypeID(value) == AXUIElementGetTypeID()
            else { continue }
            return AXAddressNode(element: value as! AXUIElement, deadline: deadline)
        }
        return nil
    }

    func values(_ attributes: [String]) -> [String: Any] {
        guard limitWait() else { return [:] }
        var result: CFArray?
        guard AXUIElementCopyMultipleAttributeValues(element, attributes as CFArray, [], &result) == .success,
              let values = result as? [AnyObject], values.count == attributes.count
        else { return [:] }
        // A missing attribute comes back as an AXValue holding its error.
        let found = zip(attributes, values).filter { CFGetTypeID($1) != AXValueGetTypeID() }
        return Dictionary(uniqueKeysWithValues: found.map { ($0, $1 as Any) })
    }

    func children(limit: Int) -> [AXAddressNode] {
        guard limitWait() else { return [] }
        var result: CFArray?
        guard AXUIElementCopyAttributeValues(element, kAXChildrenAttribute as CFString, 0, limit, &result) == .success,
              let children = result as? [AXUIElement]
        else { return [] }
        return children.map { AXAddressNode(element: $0, deadline: deadline) }
    }

    /// Caps the next call at the time left. Returns false when there is none.
    private func limitWait() -> Bool {
        let remaining = deadline.timeIntervalSinceNow
        guard remaining > 0.001 else { return false }
        AXUIElementSetMessagingTimeout(element, Float(remaining))
        return true
    }
}
