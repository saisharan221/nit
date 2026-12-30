import AppKit
import ApplicationServices
import Carbon.HIToolbox

/// Records a privacy-safe repro trail: clicks, app switches and browser navigations. Never keystrokes and never
/// `AXValue`, so typed text can't end up in it. Clicks have no element label until Accessibility is granted.
@MainActor
public final class EventTracker: EventTracking {
    public var onSignificantAction: (@Sendable (ActionEvent) -> Void)?

    static let capacity = 60
    typealias URLLookup = @Sendable (_ bundleID: String, _ fresh: Bool) async -> String?

    private static let journeyCapacity = 1000

    private var events: [ActionEvent] = []
    /// Navigations and app switches, kept long after `events` has moved on, since they tell the session's story.
    private var journey: [ActionEvent] = []
    private var observations: [MainActorCleanup] = []
    private(set) var settleTask: Task<Void, Never>?
    private let lookUpURL: URLLookup
    private let navigationSettleDelay: Duration
    private let findFrontmostApp: @MainActor () -> TrackedApp?
    private let findTopVisibleApp: @MainActor () -> TrackedApp?
    private let isOnScreen: @MainActor (TrackedApp) -> Bool
    /// Signals queued or being processed, so a pin can wait briefly for the click right before it.
    private var pendingSignals = 0
    private var idleWaiters: [AsyncStream<Void>.Continuation] = []

    /// The app under test: the last active app that isn't Renn.
    private var currentApp: TrackedApp?
    private var lastURLs: [String: String] = [:]

    public convenience init(urlReader: BrowserURLReader = BrowserURLReader()) {
        self.init(lookUpURL: { await urlReader.url(forBundleID: $0, fresh: $1) })
    }

    init(
        lookUpURL: @escaping URLLookup,
        navigationSettleDelay: Duration = .seconds(1),
        frontmostApp: @escaping @MainActor () -> TrackedApp? = {
            NSWorkspace.shared.frontmostApplication.flatMap(TrackedApp.init)
        },
        topVisibleApp: @escaping @MainActor () -> TrackedApp? = { EventTracker.topVisibleApp(in: EventTracker.onScreenWindows()) },
        isOnScreen: @escaping @MainActor (TrackedApp) -> Bool = { app in
            guard let running = NSRunningApplication(processIdentifier: app.pid), !running.isTerminated,
                  running.bundleIdentifier == app.bundleID
            else { return false }
            return EventTracker.hasWindow(app.pid, in: EventTracker.onScreenWindows())
        }
    ) {
        self.lookUpURL = lookUpURL
        self.navigationSettleDelay = navigationSettleDelay
        findFrontmostApp = frontmostApp
        findTopVisibleApp = topVisibleApp
        self.isOnScreen = isOnScreen
    }

    // MARK: Lifecycle

    /// Starts a fresh trail.
    public func start() {
        stop()
        events.removeAll()
        journey.removeAll()
        lastURLs.removeAll()
        // Started from the menubar, Renn itself is in front of the app under test.
        currentApp = findFrontmostApp() ?? findTopVisibleApp()

        let (signals, continuation) = AsyncStream.makeStream(of: Signal.self, bufferingPolicy: .bufferingNewest(Self.capacity))
        if let currentApp {
            pendingSignals += 1
            continuation.yield(.started(currentApp))
        }

        // One consumer, so events are recorded in the order they happened even when a lookup is slow.
        let consumer = Task { [weak self] in
            for await signal in signals {
                guard !Task.isCancelled else { return }
                await self?.process(signal)
                self?.signalProcessed()
            }
        }
        observations.append(MainActorCleanup {
            continuation.finish()
            consumer.cancel()
        })

        let center = NSWorkspace.shared.notificationCenter
        nonisolated(unsafe) let observer = center.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let key = NSWorkspace.applicationUserInfoKey
            guard let app = (notification.userInfo?[key] as? NSRunningApplication).flatMap(TrackedApp.init) else { return }
            MainActor.assumeIsolated {
                // Returning from Renn's own windows isn't a switch.
                guard let self, app != self.currentApp else { return }
                self.currentApp = app
                self.pendingSignals += 1
                continuation.yield(.activated(app, Date()))
            }
        }
        observations.append(MainActorCleanup {
            NSWorkspace.shared.notificationCenter.removeObserver(observer)
        })

        // Global monitors only see other apps' events, so clicks on Renn's HUD are never recorded.
        let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] event in
            guard let location = event.cgEvent?.location ?? CGEvent(source: nil)?.location else { return }
            let isSecureInput = IsSecureEventInputEnabled()
            self?.pendingSignals += 1
            continuation.yield(.clicked(
                app: self?.currentApp,
                location: location,
                kind: event.type == .rightMouseDown ? .rightClick : .click,
                canInspect: AXIsProcessTrusted() && !isSecureInput,
                isSecureInput: isSecureInput,
                frontmostBundleID: NSWorkspace.shared.frontmostApplication?.bundleIdentifier,
                at: Date()
            ))
        }
        if let monitor {
            nonisolated(unsafe) let monitor = monitor
            observations.append(MainActorCleanup { NSEvent.removeMonitor(monitor) })
        }
    }

    /// Stops observing. The trail stays readable until the next `start()`.
    public func stop() {
        observations.removeAll()
        settleTask?.cancel()
        settleTask = nil
        pendingSignals = 0
        releaseIdleWaiters()
    }

    // MARK: Reading

    public func snapshotRecentEvents(limit: Int) -> [ActionEvent] {
        Array(events.suffix(max(0, limit)))
    }

    /// The latest events plus every page and app visited since `start()`, however long ago. Oldest first.
    func sessionEvents() -> [ActionEvent] {
        let recent = Set(events.map(\.id))
        return (journey.filter { !recent.contains($0.id) } + events).sorted { $0.timestamp < $1.timestamp }
    }

    /// The trail up to `date`, after giving a click that is still being inspected up to `timeout` to land.
    public func settledEvents(before date: Date, limit: Int, timeout: Duration = .milliseconds(150)) async -> [ActionEvent] {
        if pendingSignals > 0 {
            let (idle, continuation) = AsyncStream.makeStream(of: Void.self)
            idleWaiters.append(continuation)
            let timer = Task {
                try? await Task.sleep(for: timeout)
                continuation.finish()
            }
            for await _ in idle {}
            timer.cancel()
        }
        return Array(events.filter { $0.timestamp <= date }.suffix(max(0, limit)))
    }

    /// For a pin: reads the browser URL fresh instead of trusting a lookup from up to half a second ago.
    public func currentContext() async -> (appName: String, windowTitle: String?, url: String?) {
        // The app under test may have quit or been hidden since it was last active.
        let lastActive = currentApp.flatMap { isOnScreen($0) ? $0 : nil }
        guard let app = findFrontmostApp() ?? lastActive ?? findTopVisibleApp() else { return ("Unknown", nil, nil) }
        async let title = Self.windowTitle(pid: app.pid)
        async let url = readURL(of: app, fresh: true)
        return await (Self.cleaned(app.name), title.map(Self.cleaned), url)
    }

    private func signalProcessed() {
        pendingSignals = max(0, pendingSignals - 1)
        if pendingSignals == 0 { releaseIdleWaiters() }
    }

    private func releaseIdleWaiters() {
        idleWaiters.forEach { $0.finish() }
        idleWaiters.removeAll()
    }

    // MARK: Recording

    /// The only way into the buffer: everything is scrubbed here, before it is stored or handed to
    /// `onSignificantAction`. Public so the session controller can add its own steps, e.g. `.pin`.
    /// - Parameter capturesKeyframe: False during Secure Input. A click on a sensitive field never triggers a
    ///   background screenshot either way.
    @discardableResult
    public func record(
        _ kind: ActionKind,
        appName: String,
        windowTitle: String? = nil,
        url: String? = nil,
        elementRole: String? = nil,
        elementTitle: String? = nil,
        at timestamp: Date = Date(),
        capturesKeyframe: Bool = true
    ) -> ActionEvent {
        let title = elementTitle.flatMap { title in
            SecretRedactor.isSensitiveField(role: elementRole, subrole: nil, title: title)
                ? ElementInspector.sensitiveLabel
                : Self.cleaned(title)
        }.flatMap { $0.isEmpty ? nil : $0 }
        let appName = Self.cleaned(appName)
        let url = url.map(SecretRedactor.sanitizeURL)
        let event = ActionEvent(
            timestamp: timestamp,
            kind: kind,
            appName: appName,
            windowTitle: windowTitle.map(Self.cleaned),
            url: url,
            elementRole: elementRole,
            elementTitle: title,
            summary: Self.summary(kind, appName: appName, url: url, role: elementRole, title: title)
        )
        if kind == .navigation || kind == .appSwitch {
            journey.append(event)
            if journey.count > Self.journeyCapacity { journey.removeFirst(journey.count - Self.journeyCapacity) }
        }
        events.append(event)
        if events.count > Self.capacity { events.removeFirst(events.count - Self.capacity) }
        if capturesKeyframe, title != ElementInspector.sensitiveLabel { onSignificantAction?(event) }
        return event
    }

    private static func summary(_ kind: ActionKind, appName: String, url: String?, role: String?, title: String?) -> String {
        let roleName = role.flatMap { ElementInspector.roleNames[$0] }
        let target = switch (title, roleName) {
        case (ElementInspector.sensitiveLabel?, _): "a sensitive field in \(appName)"
        case (let title?, let roleName?): "“\(title)” \(roleName) in \(appName)"
        case (let title?, nil): "“\(title)” in \(appName)"
        case (nil, let roleName?): "a \(roleName) in \(appName)"
        case (nil, nil): "in \(appName)"
        }
        return switch kind {
        case .click: "Clicked \(target)"
        case .rightClick: "Right-clicked \(target)"
        case .appSwitch: "Switched to \(appName)"
        case .navigation: "Navigated to \(url ?? "a new page")"
        case .textEdit: "Edited \(target)"
        case .pin: "Pinned an issue in \(appName)"
        }
    }

    /// One line, secrets removed before truncating so a cut can't hide one from the redactor.
    nonisolated static func cleaned(_ text: String) -> String {
        let line = SecretRedactor.redactLabelled(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
        return line.count > 120 ? line.prefix(119) + "…" : line
    }

    // MARK: Processing

    struct TrackedApp: Equatable, Sendable {
        let pid: pid_t
        let name: String
        let bundleID: String?

        init(pid: pid_t, name: String, bundleID: String?) {
            self.pid = pid
            self.name = name
            self.bundleID = bundleID
        }

        /// Nil for Renn itself and for macOS's permission dialogs.
        init?(_ app: NSRunningApplication) {
            guard Self.isTracked(pid: app.processIdentifier, bundleID: app.bundleIdentifier) else { return nil }
            pid = app.processIdentifier
            name = app.localizedName ?? app.bundleIdentifier ?? "Unknown"
            bundleID = app.bundleIdentifier
        }

        /// Permission and security prompts aren't part of the app under test; recording them would turn every
        /// "Allow" into a repro step.
        static let systemDialogBundleIDs: Set = [
            "com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent", "com.apple.SecurityAgent",
            "com.apple.accessibility.universalAccessAuthWarn", "com.apple.CoreLocationAgent",
            "com.apple.ScreenContinuity", "com.apple.tccd",
        ]

        static func isTracked(pid: pid_t, bundleID: String?) -> Bool {
            pid != ProcessInfo.processInfo.processIdentifier && !systemDialogBundleIDs.contains(bundleID ?? "")
        }
    }

    private enum Signal: Sendable {
        case started(TrackedApp)
        case activated(TrackedApp, Date)
        case clicked(
            app: TrackedApp?, location: CGPoint, kind: ActionKind, canInspect: Bool, isSecureInput: Bool,
            frontmostBundleID: String?, at: Date
        )
    }

    private func process(_ signal: Signal) async {
        switch signal {
        case .started(let app):
            // Baseline for navigation detection; also raises the Automation prompt now rather than mid-pin.
            let url = await readURL(of: app)
            guard !Task.isCancelled else { return }
            noteURL(url, of: app, windowTitle: nil, at: Date())

        case .activated(let app, let date):
            async let title = Self.windowTitle(pid: app.pid)
            async let url = readURL(of: app)
            let (windowTitle, currentURL) = await (title, url)
            guard !Task.isCancelled else { return }
            if let bundleID = app.bundleID, let currentURL { lastURLs[bundleID] = currentURL }
            record(.appSwitch, appName: app.name, windowTitle: windowTitle, url: currentURL, at: date)

        case .clicked(let activeApp, let location, let kind, let canInspect, let isSecureInput, let frontmost, let date):
            async let activeURL = readURL(of: activeApp)
            let element = canInspect ? await ElementInspector.element(at: location) : nil
            // The Dock, menu bar extras and background windows take clicks without being the active app.
            let clickedProcess = element.flatMap { NSRunningApplication(processIdentifier: $0.pid) }
            if let clickedProcess, !TrackedApp.isTracked(pid: clickedProcess.processIdentifier, bundleID: clickedProcess.bundleIdentifier) {
                return
            }
            let clickedApp = clickedProcess.flatMap(TrackedApp.init)
            guard let app = Self.clickTarget(clicked: clickedApp, active: activeApp, frontmostBundleID: frontmost) else { return }
            let title = await Self.windowTitle(pid: app.pid)
            let url = await app == activeApp ? activeURL : readURL(of: app)
            guard !Task.isCancelled else { return }
            recordClick(kind, in: app, windowTitle: title, url: url, element: element, at: date, isSecureInput: isSecureInput)
        }
    }

    /// The app a click belongs to. When the clicked element is unknown, as it always is during Secure Input, a system
    /// dialog in front means the click answered that dialog, not the app under test.
    static func clickTarget(clicked: TrackedApp?, active: TrackedApp?, frontmostBundleID: String?) -> TrackedApp? {
        if let clicked { return clicked }
        return TrackedApp.systemDialogBundleIDs.contains(frontmostBundleID ?? "") ? nil : active
    }

    /// A click on a sensitive field or during Secure Input triggers no background screenshot, not even through a
    /// navigation it causes.
    func recordClick(
        _ kind: ActionKind,
        in app: TrackedApp,
        windowTitle: String?,
        url: String?,
        element: ElementInspector.Element?,
        at date: Date,
        isSecureInput: Bool
    ) {
        let isSensitive = isSecureInput || element?.title == ElementInspector.sensitiveLabel
            || SecretRedactor.isSensitiveField(role: element?.role, subrole: nil, title: element?.title)
        noteURL(url, of: app, windowTitle: windowTitle, at: date, capturesKeyframe: !isSensitive)
        record(
            kind,
            appName: app.name,
            windowTitle: windowTitle,
            url: url,
            elementRole: element?.role,
            elementTitle: element?.title,
            at: date,
            capturesKeyframe: !isSensitive
        )
        scheduleNavigationCheck(app, capturesKeyframe: !isSensitive)
    }

    /// Records a navigation if the browser moved since its URL was last seen.
    private func noteURL(_ url: String?, of app: TrackedApp, windowTitle: String?, at date: Date, capturesKeyframe: Bool = true) {
        guard let url, let bundleID = app.bundleID, let previous = lastURLs.updateValue(url, forKey: bundleID),
              previous != url
        else { return }
        record(.navigation, appName: app.name, windowTitle: windowTitle, url: url, at: date, capturesKeyframe: capturesKeyframe)
    }

    /// One look after the page a click opened has had time to load, instead of polling.
    private func scheduleNavigationCheck(_ app: TrackedApp, capturesKeyframe: Bool) {
        guard BrowserURLReader.isSupported(bundleID: app.bundleID) else { return }
        settleTask?.cancel()
        settleTask = Task { [weak self, navigationSettleDelay] in
            try? await Task.sleep(for: navigationSettleDelay)
            guard !Task.isCancelled, let url = await self?.readURL(of: app) else { return }
            let title = await Self.windowTitle(pid: app.pid)
            guard !Task.isCancelled else { return }
            self?.noteURL(url, of: app, windowTitle: title, at: Date(), capturesKeyframe: capturesKeyframe)
        }
    }

    private func readURL(of app: TrackedApp?, fresh: Bool = false) async -> String? {
        guard let bundleID = app?.bundleID, BrowserURLReader.isSupported(bundleID: bundleID) else { return nil }
        return await lookUpURL(bundleID, fresh)
    }

    /// Title of the app's frontmost window. Uses the window server, which needs only the Screen Recording permission
    /// Renn already requires and can't be stalled by a hung app.
    private nonisolated static func windowTitle(pid: pid_t) async -> String? {
        onScreenWindows().lazy
            .filter { $0[kCGWindowOwnerPID] as? pid_t == pid && $0[kCGWindowLayer] as? Int == 0 }
            .compactMap { $0[kCGWindowName] as? String }
            .first { !$0.isEmpty }
    }

    /// Front to back.
    private nonisolated static func onScreenWindows() -> [[CFString: Any]] {
        let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
        return CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[CFString: Any]] ?? []
    }

    /// The app whose ordinary window is in front of all others, passing over the ones `TrackedApp` leaves out. Resolves
    /// each window once, since the app may quit at any time.
    static func topVisibleApp(
        in windows: [[CFString: Any]],
        resolve: (pid_t) -> TrackedApp? = { NSRunningApplication(processIdentifier: $0).flatMap(TrackedApp.init) }
    ) -> TrackedApp? {
        for window in windows where isVisible(window) {
            if let pid = window[kCGWindowOwnerPID] as? pid_t, let app = resolve(pid) { return app }
        }
        return nil
    }

    static func hasWindow(_ pid: pid_t, in windows: [[CFString: Any]]) -> Bool {
        windows.contains { $0[kCGWindowOwnerPID] as? pid_t == pid && isVisible($0) }
    }

    private static func isVisible(_ window: [CFString: Any]) -> Bool {
        window[kCGWindowLayer] as? Int == 0 && window[kCGWindowAlpha] as? Double != 0
    }
}

/// Finds a safe, human-readable label for the element under a click. Reads titles and descriptions, never `AXValue`.
enum ElementInspector {
    struct Element: Sendable {
        let pid: pid_t
        let role: String?
        let title: String?
    }

    static let sensitiveLabel = "Sensitive field"

    static let roleNames = [
        "AXButton": "button", "AXLink": "link", "AXMenuItem": "menu item", "AXMenuBarItem": "menu",
        "AXMenuButton": "menu button", "AXPopUpButton": "pop-up button", "AXCheckBox": "checkbox",
        "AXRadioButton": "radio button", "AXTab": "tab", "AXDisclosureTriangle": "disclosure triangle",
        "AXSwitch": "switch", "AXSlider": "slider", "AXTextField": "text field", "AXTextArea": "text area",
        "AXComboBox": "combo box", "AXSecureTextField": "secure field", "AXImage": "image", "AXDockItem": "Dock item",
    ]

    private static let textInputRoles: Set = ["AXTextField", "AXTextArea", "AXComboBox", "AXSecureTextField"]
    /// Clicks usually land on text or an icon inside a control; this many ancestors are checked to find it.
    private static let maxDepth = 6
    private static let queue = DispatchQueue(label: "com.renn.accessibility", qos: .userInitiated)

    /// Accessibility calls block on the target app, so they run off the main thread with a short timeout.
    static func element(at location: CGPoint) async -> Element? {
        await withCheckedContinuation { continuation in
            queue.async { continuation.resume(returning: inspect(location)) }
        }
    }

    private static func inspect(_ location: CGPoint) -> Element? {
        let systemWide = AXUIElementCreateSystemWide()
        // Set on the system-wide element, this applies to every call this process makes.
        AXUIElementSetMessagingTimeout(systemWide, 0.2)
        var hit: AXUIElement?
        guard AXUIElementCopyElementAtPosition(systemWide, Float(location.x), Float(location.y), &hit) == .success,
              let hit
        else { return nil }
        var pid: pid_t = 0
        AXUIElementGetPid(hit, &pid)

        var candidates: [(role: String?, title: String?)] = []
        var next: AXUIElement? = hit
        while let element = next, candidates.count < maxDepth {
            let role = string(kAXRoleAttribute, of: element)
            let labels = [kAXTitleAttribute, kAXDescriptionAttribute, kAXPlaceholderValueAttribute]
                .compactMap { string($0, of: element) }
            let title = safeLabel(role: role, subrole: string(kAXSubroleAttribute, of: element), labels: labels)
            if title == sensitiveLabel { return Element(pid: pid, role: role, title: title) }
            candidates.append((role, title))
            // Labels above a text input describe the page, not the field.
            if textInputRoles.contains(role ?? "") || role == "AXWindow" || role == "AXWebArea" { break }
            next = parent(of: element)
        }
        let best = candidates.first { $0.title != nil && roleNames[$0.role ?? ""] != nil }
            ?? candidates.first { roleNames[$0.role ?? ""] != nil }
            ?? candidates.first
        return Element(pid: pid, role: best?.role, title: best?.title)
    }

    /// Roles that wrap a whole region; their labels are often the page's entire header text.
    private static let containerRoles: Set = [
        "AXWebArea", "AXGroup", "AXScrollArea", "AXSplitGroup", "AXWindow", "AXUnknown", "AXLayoutArea", "AXList",
    ]
    /// A control's name is a few words. Longer text is a container reading out its contents.
    static let maxLabelLength = 120
    private static let maxContainerLabelLength = 60

    /// The first usable label, or `sensitiveLabel` if any of them suggests the field holds a secret. Labels too long
    /// to name a control are skipped, so the step reads "Clicked in Chrome" instead of a page of navigation text.
    static func safeLabel(role: String?, subrole: String?, labels: [String]) -> String? {
        if SecretRedactor.isSensitiveField(role: role, subrole: subrole, title: labels.joined(separator: " ")) {
            return sensitiveLabel
        }
        let limit = containerRoles.contains(role ?? "") ? maxContainerLabelLength : maxLabelLength
        return labels.lazy
            .map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && $0.count <= limit }
            .map(EventTracker.cleaned)
            .first { !$0.isEmpty }
    }

    private static func string(_ attribute: String, of element: AXUIElement) -> String? {
        value(attribute, of: element) as? String
    }

    private static func parent(of element: AXUIElement) -> AXUIElement? {
        guard let parent = value(kAXParentAttribute, of: element), CFGetTypeID(parent) == AXUIElementGetTypeID() else {
            return nil
        }
        return (parent as! AXUIElement)
    }

    private static func value(_ attribute: String, of element: AXUIElement) -> CFTypeRef? {
        var value: CFTypeRef?
        return AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success ? value : nil
    }
}

/// Runs `cleanup` on the main thread when released, so owners tear down in `deinit` without touching main-actor state.
final class MainActorCleanup: Sendable {
    private let cleanup: @MainActor @Sendable () -> Void

    init(_ cleanup: @escaping @MainActor @Sendable () -> Void) {
        self.cleanup = cleanup
    }

    deinit {
        if Thread.isMainThread {
            MainActor.assumeIsolated { cleanup() }
        } else {
            DispatchQueue.main.async(execute: cleanup)
        }
    }
}
