import AppKit
import Carbon.HIToolbox
import Testing
@testable import NitKit

/// Holds a render, or a ship, until the test lets it finish.
actor RenderGate {
    private var hasStarted = false
    private var isOpen = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    func pass() async {
        hasStarted = true
        resumeAll()
        while !isOpen { await wait() }
    }

    func waitUntilStarted() async {
        while !hasStarted { await wait() }
    }

    func open() {
        isOpen = true
        resumeAll()
    }

    private func wait() async { await withCheckedContinuation { waiters.append($0) } }

    private func resumeAll() {
        waiters.forEach { $0.resume() }
        waiters.removeAll()
    }
}

/// A controller on a temporary folder, its own settings, its own clipboard and, unless given others, its own shortcuts.
@MainActor
func withController(
    _ environment: SessionEnvironment,
    recordsVideo: Bool = false,
    claimHotKey: @escaping HotKeyManager.Claim = { _, _ in MainActorCleanup {} },
    configure: (inout NitSettings) -> Void = { _ in },
    _ body: @MainActor (SessionController, SessionStore, NSPasteboard) async throws -> Void
) async throws {
    let name = "nit.tests.\(UUID().uuidString)"
    let defaults = try #require(UserDefaults(suiteName: name))
    let base = FileManager.default.temporaryDirectory.appending(path: name)
    let pasteboard = NSPasteboard(name: NSPasteboard.Name(name))
    defer {
        defaults.removePersistentDomain(forName: name)
        try? FileManager.default.removeItem(at: base)
        pasteboard.releaseGlobally()
    }
    let settingsStore = SettingsStore(defaults: defaults)
    var settings = NitSettings()
    settings.webBridgeEnabled = false
    // Never this Mac's microphone or screen. Set `startNarration` before turning narration on.
    settings.autoNarrateOnStart = false
    settings.recordSessionVideo = recordsVideo
    // Never this Mac's language model. Set a fake `polisher` before turning it on.
    settings.structureTicketsOnDevice = false
    // No background screenshots, and no shortcut anyone uses.
    settings.keyframeMinIntervalSeconds = .greatestFiniteMagnitude
    for (action, keyCode) in zip(HotKeyAction.allCases, [kVK_F13, kVK_F14, kVK_F15, kVK_F16]) {
        let modifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        settings.hotKeys[action] = HotKeyBinding(keyCode: UInt32(keyCode), modifiers: modifiers, key: action.label)
    }
    configure(&settings)
    try settingsStore.save(settings)
    let store = SessionStore(baseURL: base)
    var environment = environment
    environment.pasteboard = pasteboard
    environment.claimHotKey = claimHotKey
    // Never this Mac's Keychain.
    environment.legacyKeychain = FakeKeychain().legacy
    // Never this Mac's AI apps.
    environment.agentConnector = AgentConnector(
        homeURL: base.appending(path: "home"), executablePath: "/nowhere/Renn", applicationDirectories: []
    )
    try await body(SessionController(store: store, settingsStore: settingsStore, environment: environment), store, pasteboard)
}

// MARK: - Clipboard

@MainActor
@Suite struct CopyOrderTests {
    @Test func aSlowBulkCopyNeverReplacesANewerSinglePin() async throws {
        let gate = RenderGate()
        let environment = SessionEnvironment(renderBrief: { _, _ in
            await gate.pass()
            return "bulk"
        })
        try await withController(environment) { controller, store, pasteboard in
            let id = try await store.createSession().id
            for title in ["First", "Second"] {
                try await store.addPin(PinItem(title: title, appName: "Chrome"), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            }
            let actions = controller.reviewActions(for: id)
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id),
                totalBytes: 0, groupIssues: false, actions: actions
            )

            // From the review window, and from the menubar.
            let bulkCopies = [model.copyBrief(), controller.copyBrief(id)]
            await gate.waitUntilStarted()
            #expect(await model.copyPin(model.session.pins[1].id).value)
            let copied = try #require(pasteboard.string(forType: .string))
            #expect(copied.contains("Second") && !copied.contains("First"))

            await gate.open()
            for bulk in bulkCopies { #expect(await bulk.value == false) }
            #expect(pasteboard.string(forType: .string) == copied)
            #expect(model.errorMessage == nil && controller.errorMessage == nil)

            // The next one works as usual.
            #expect(await controller.copyBrief(id).value)
            #expect(pasteboard.string(forType: .string) == "bulk")
        }
    }
}

@MainActor
@Suite struct CopyIssueLinksTests {
    @Test func listsOneIssuePerLine() throws {
        let first = (identifier: "ACME-3950", url: try #require(URL(string: "https://linear.app/x/issue/ACME-3950")))
        let second = (identifier: "ACME-3951", url: try #require(URL(string: "https://linear.app/x/issue/ACME-3951")))
        #expect(SessionReviewModel.linkText(for: [first]) == "ACME-3950 https://linear.app/x/issue/ACME-3950")
        #expect(SessionReviewModel.linkText(for: [first, second]) == """
            ACME-3950 https://linear.app/x/issue/ACME-3950
            ACME-3951 https://linear.app/x/issue/ACME-3951
            """)
    }

    @Test func aSlowBulkCopyNeverReplacesCopiedLinks() async throws {
        let gate = RenderGate()
        let environment = SessionEnvironment(renderBrief: { _, _ in
            await gate.pass()
            return "bulk"
        })
        try await withController(environment) { controller, store, pasteboard in
            let id = try await store.createSession().id
            try await store.addPin(PinItem(title: "First", appName: "Chrome"), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id),
                totalBytes: 0, groupIssues: false, actions: controller.reviewActions(for: id)
            )
            let bulk = model.copyBrief()
            await gate.waitUntilStarted()
            #expect(model.copyText("ACME-1 https://linear.app/x/issue/ACME-1"))
            await gate.open()
            #expect(await bulk.value == false)
            #expect(pasteboard.string(forType: .string) == "ACME-1 https://linear.app/x/issue/ACME-1")
        }
    }

    /// Both clicks land before either copy gets to run.
    @Test(arguments: ["window", "menubar"])
    func linksCopiedInTheSameTurnWin(over origin: String) async throws {
        try await withController(SessionEnvironment(renderBrief: { _, _ in "bulk" })) { controller, store, pasteboard in
            let id = try await store.createSession().id
            try await store.addPin(PinItem(title: "First", appName: "Chrome"), annotatedPNG: nil, croppedPNG: nil, sessionID: id)
            let model = SessionReviewModel(
                session: try await store.loadSession(id: id), directory: store.directory(for: id),
                totalBytes: 0, groupIssues: false, actions: controller.reviewActions(for: id)
            )
            let bulk = origin == "window" ? model.copyBrief() : controller.copyBrief(id)
            #expect(model.copyText("ACME-1"))
            #expect(await bulk.value == false)
            #expect(pasteboard.string(forType: .string) == "ACME-1")
        }
    }
}

// MARK: - Quick Pin

/// One at a time: each live session shows its pill and watches this Mac's events.
@Suite(.serialized) enum LiveSessionTests {}

extension LiveSessionTests {
@MainActor
@Suite struct QuickPinTests {
    @Test func aFailedCaptureLeavesNoSessionBehind() async throws {
        let environment = SessionEnvironment(
            hasScreenRecording: true,
            captureDisplay: { _ in throw NitError.captureFailed("No display is available.") }
        )
        try await withController(environment) { controller, store, _ in
            controller.pinIssue()
            await controller.captureTask?.value
            #expect(controller.liveSession == nil)
            #expect(await store.listSessions().isEmpty)
            #expect(controller.errorMessage?.contains("No display is available.") == true)
        }
    }

    /// The start shortcut is still held elsewhere, as by another app. That was reported when the session
    /// started, and mustn't take the place of what went wrong since.
    @Test func aRefusedShortcutNeverHidesAFailedCapture() async throws {
        let environment = SessionEnvironment(
            hasScreenRecording: true,
            captureDisplay: { _ in throw NitError.captureFailed("No display is available.") }
        )
        // No other test uses it, so only `other` can hold it.
        let modifiers = UInt32(controlKey | optionKey | shiftKey | cmdKey)
        let taken = HotKeyBinding(keyCode: UInt32(kVK_F11), modifiers: modifiers, key: "F11")
        try await withController(environment, claimHotKey: HotKeyManager.claimFromMacOS, configure: { $0.hotKeys.toggleSession = taken }) { controller, _, _ in
            let other = HotKeyManager()
            defer { other.unregisterAll() }
            try #require(other.register([.toggleSession: taken]).isEmpty)
            controller.pinIssue()
            await controller.captureTask?.value
            #expect(controller.liveSession == nil && controller.activeHotKeys == [.toggleSession])
            #expect(controller.errorMessage?.contains("No display is available.") == true)
        }
    }

    /// Suites run side by side, so one test's shortcuts must never be another app's to the next.
    @Test func controllersInTestsNeverCompeteForShortcuts() async throws {
        let environment = SessionEnvironment(hasScreenRecording: true)
        try await withController(environment) { first, _, _ in
            try await withController(environment) { second, _, _ in
                for controller in [first, second] {
                    controller.startSession()
                    while controller.liveSession == nil { await Task.yield() }
                    #expect(controller.activeHotKeys.count == 4 && controller.errorMessage == nil)
                }
                for controller in [first, second] { await controller.prepareToQuit() }
            }
        }
    }

    @Test func aFailedCaptureKeepsASessionTheUserStarted() async throws {
        let environment = SessionEnvironment(
            hasScreenRecording: true,
            captureDisplay: { _ in throw NitError.captureFailed("No display is available.") }
        )
        try await withController(environment) { controller, store, _ in
            controller.startSession()
            while controller.liveSession == nil { await Task.yield() }
            controller.pinIssue()
            await controller.captureTask?.value
            #expect(controller.liveSession != nil)
            #expect(await store.listSessions().count == 1)
            await controller.prepareToQuit()
        }
    }
}
}
