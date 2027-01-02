import AppKit
import SwiftUI
import Testing
@testable import NitKit

@Suite struct OnboardingTests {
    @Test func opensItselfOnlyForPeopleNewToNit() {
        var settings = NitSettings()
        #expect(SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: false))
        #expect(!SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: true))
        settings.hasCompletedOnboarding = true
        #expect(!SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: false))
        #expect(!SessionController.shouldShowOnboardingOnLaunch(settings: settings, hasExistingSessions: true))
    }

    @Test func settingsFromBeforeTheGuideHaveNotCompletedIt() throws {
        #expect(!NitSettings().hasCompletedOnboarding)
        let older = try JSONDecoder().decode(NitSettings.self, from: Data(#"{"linearTeamKey":"ENG"}"#.utf8))
        #expect(!older.hasCompletedOnboarding && older.linearTeamKey == "ENG")

        var settings = older
        settings.hasCompletedOnboarding = true
        let saved = try JSONDecoder().decode(NitSettings.self, from: JSONEncoder().encode(settings))
        #expect(saved == settings)
    }

    /// Settings saves its own copy, which can be older than the finished guide.
    @MainActor
    @Test func finishingPersistsAndSurvivesAnOpenSettingsWindow() throws {
        let suite = "nit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: base) }
        let settingsStore = SettingsStore(defaults: defaults)
        var settings = NitSettings()
        settings.webBridgeEnabled = false
        try settingsStore.save(settings)
        let controller = SessionController(store: SessionStore(baseURL: base), settingsStore: settingsStore)

        controller.completeOnboarding()
        #expect(settingsStore.load().hasCompletedOnboarding)

        settings.linearTeamKey = "ENG"
        try controller.applySettings(settings)
        #expect(settingsStore.load().linearTeamKey == "ENG")
        #expect(settingsStore.load().hasCompletedOnboarding)
    }
}

@Suite struct OnboardingFlowTests {
    @Test func walksThroughEveryStep() {
        var flow = OnboardingFlow()
        #expect(flow.steps == [.howItWorks, .permissions, .aiApps, .firstPin])
        #expect(flow.current == .howItWorks && flow.number == 1 && flow.previous == nil)
        for step in flow.steps.dropFirst() {
            #expect(flow.next == step)
            flow.advance()
            #expect(flow.current == step && flow.isForward)
        }
        #expect(flow.next == nil)
        flow.advance()
        #expect(flow.current == .firstPin && flow.number == 4)
        flow.goBack()
        #expect(flow.current == .aiApps && !flow.isForward)
    }

    @Test func jumpsOnlyToWhereTheUserHasBeen() {
        var flow = OnboardingFlow()
        flow.jump(to: .aiApps)
        #expect(flow.current == .howItWorks)
        flow.advance()
        flow.advance()
        #expect(!flow.canJump(to: .aiApps) && !flow.canJump(to: .firstPin) && !flow.canJump(to: .moveToApplications))
        flow.jump(to: .howItWorks)
        #expect(flow.current == .howItWorks && !flow.isForward)
        // And forward again, but no further than before.
        #expect(flow.canJump(to: .permissions) && flow.canJump(to: .aiApps) && !flow.canJump(to: .firstPin))
        flow.jump(to: .aiApps)
        #expect(flow.current == .aiApps && flow.isForward)
    }

    /// macOS reopened Renn after Screen Recording was granted.
    @Test func carriesOnAtThePermissions() {
        let flow = OnboardingFlow(startingAt: .permissions)
        #expect(flow.current == .permissions && flow.number == 2)
        #expect(flow.canJump(to: .howItWorks) && !flow.canJump(to: .aiApps))
    }

    @Test(arguments: [OnboardingStep.howItWorks, .permissions])
    func settlesWhereRennStaysFirst(start: OnboardingStep) {
        var flow = OnboardingFlow(startingAt: start, needsMove: true)
        #expect(flow.steps == OnboardingStep.allCases)
        #expect(flow.current == .moveToApplications && flow.previous == nil)
        // "Keep Here".
        flow.advance()
        #expect(flow.current == start)
    }
}

@MainActor
@Suite struct FirstPinSandboxTests {
    @MainActor private final class Clipboard {
        var copies: [String] = []
        var isRefusing = false
    }

    private let clipboard = Clipboard()
    private let sandbox: FirstPinSandbox

    init() {
        sandbox = FirstPinSandbox { [clipboard] in
            if !clipboard.isRefusing { clipboard.copies.append($0) }
            return !clipboard.isRefusing
        }
    }

    private func drag(on canvas: AnnotationCanvas, from start: CGPoint, to end: CGPoint) {
        canvas.began(at: start)
        canvas.moved(to: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2))
        canvas.ended(at: end)
    }

    @Test func leavesTheClipboardAloneUntilThereIsAPin() {
        sandbox.note = "  "
        sandbox.copy()
        #expect(!sandbox.canCopy && sandbox.copiedBrief == nil && clipboard.copies.isEmpty)
    }

    @Test(arguments: [AnnotationTool.sketch, .box])
    func drawingIsEnough(tool: AnnotationTool) throws {
        sandbox.canvas.tool = tool
        drag(on: sandbox.canvas, from: CGPoint(x: 150, y: 60), to: CGPoint(x: 260, y: 110))
        #expect(sandbox.canvas.marks.count == 1 && sandbox.canCopy)
        sandbox.copy()
        let brief = try #require(sandbox.copiedBrief)
        #expect(clipboard.copies == [brief])
        #expect(brief.hasPrefix("## Highlight #1 [UX Polish] — ") && brief.contains(FirstPinSandbox.suggestion))
        // Whoever pastes it into an agent doesn't send it looking for a bug.
        #expect(brief.contains("- App: Renn welcome guide") && brief.contains("- Window: Sample billing page"))
    }

    @Test func copiesTheUsersWordsOnceAndStartsOver() throws {
        sandbox.note = " Move Upgrade to the right \n"
        sandbox.copy()
        sandbox.copy()
        #expect(clipboard.copies.count == 1)
        #expect(clipboard.copies.first?.contains("**Note / Observed:** Move Upgrade to the right\n") == true)

        drag(on: sandbox.canvas, from: .zero, to: CGPoint(x: 50, y: 50))
        sandbox.startOver()
        #expect(sandbox.copiedBrief == nil && sandbox.note.isEmpty && sandbox.canvas.marks.isEmpty && !sandbox.canCopy)
    }

    @Test func neverClaimsACopyThatFailed() {
        clipboard.isRefusing = true
        drag(on: sandbox.canvas, from: .zero, to: CGPoint(x: 50, y: 50))
        sandbox.copy()
        #expect(sandbox.isCopyRefused && sandbox.copiedBrief == nil)
        // Nothing is lost, so Return tries again.
        #expect(sandbox.canCopy && sandbox.canvas.marks.count == 1)
        clipboard.isRefusing = false
        sandbox.copy()
        #expect(!sandbox.isCopyRefused && clipboard.copies == [sandbox.copiedBrief])
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0
    var value: Int { lock.withLock { count } }
    func increment() { lock.withLock { count += 1 } }
}

/// The guide itself, in a window off screen.
@MainActor
@Suite struct OnboardingViewTests {
    private struct Silent: WhisperTranscribing {
        func transcribe(_ samples: [Float]) async throws -> [TimedSpeech] { [] }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<600 where !condition() { try await Task.sleep(for: .milliseconds(5)) }
    }

    private func speechModel(_ base: URL, fetches: Counter, removedByUser: Bool = false) -> WhisperModelManager {
        WhisperModelManager(variant: .accurate, baseURL: base, removedByUser: removedByUser, backend: backend(fetches))
    }

    /// Fetching `stuck` takes until it is cancelled.
    private func backend(_ fetches: Counter, stuck: WhisperModelVariant? = nil) -> WhisperModelManager.Backend {
        .init(fetch: { variant, base, _ in
            fetches.increment()
            if variant == stuck { try await Task.sleep(for: .seconds(60)) }
            let folder = WhisperModelManager.modelFolder(variant, in: base)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data().write(to: folder.appending(path: ".renn-complete"))
        }, load: { _, _ in Silent() })
    }

    private func withGuide(
        _ flow: OnboardingFlow,
        permissions: PermissionsManager = PermissionsManager(hasScreenRecording: { false }, hasAccessibility: { false }),
        speechModel: ((URL) -> WhisperModelManager)? = nil,
        onCopy: @escaping @MainActor (String) -> Bool = { _ in true },
        onFinish: @escaping @MainActor () -> Void = {},
        _ body: @MainActor (NSWindow, OnboardingHost) async throws -> Void
    ) async throws {
        _ = NSApplication.shared
        let base = FileManager.default.temporaryDirectory.appending(path: "renn-guide-\(UUID().uuidString)")
        let defaults = try #require(UserDefaults(suiteName: base.lastPathComponent))
        defer {
            defaults.removePersistentDomain(forName: base.lastPathComponent)
            try? FileManager.default.removeItem(at: base)
        }
        let host = OnboardingHost(
            shortcuts: HotKeyBindings(), permissions: permissions,
            connections: AgentConnections(
                connector: AgentConnector(homeURL: base, executablePath: "/nowhere/Renn", applicationDirectories: []),
                settingsStore: SettingsStore(defaults: defaults)
            ),
            speechModel: speechModel?(base) ?? self.speechModel(base, fetches: Counter()), onCopy: onCopy, onMove: {}, onFinish: onFinish
        )
        try await withWindow(flow, host) { try await body($0, host) }
    }

    private func withWindow(_ flow: OnboardingFlow, _ host: OnboardingHost, _ body: @MainActor (NSWindow) async throws -> Void) async throws {
        let window = EditableWindow.onCanvas(title: "", size: OnboardingView.size, minSize: OnboardingView.size, styleMask: [])
        window.setFrameOrigin(NSPoint(x: -30000, y: -21000))
        window.isMovableByWindowBackground = true
        window.contentView = NSHostingView(rootView: OnboardingView(flow: flow, host: host))
        window.orderFrontRegardless()
        defer { window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        try await body(window)
    }

    @Test func fetchesTheSpeechModelWhileTheAIAppsShow() async throws {
        let fetches = Counter()
        try await withGuide(OnboardingFlow(startingAt: .aiApps), speechModel: { speechModel($0, fetches: fetches) }) { _, host in
            try await waitUntil { host.speechModel.status == .ready }
            #expect(host.speechModel.status == .ready && fetches.value == 1)
        }
    }

    @Test func neverFetchesAModelTheUserRemovedOrBeforeItsStep() async throws {
        let fetches = Counter()
        try await withGuide(OnboardingFlow(startingAt: .aiApps), speechModel: { speechModel($0, fetches: fetches, removedByUser: true) }) { _, _ in
            try await Task.sleep(for: .milliseconds(150))
        }
        try await withGuide(OnboardingFlow(startingAt: .permissions), speechModel: { speechModel($0, fetches: fetches) }) { _, _ in
            try await Task.sleep(for: .milliseconds(150))
        }
        #expect(fetches.value == 0)
    }

    /// The speech engine is changed in Settings while the guide is open.
    @Test func fetchesOnlyForTheEngineChosenByThen() async throws {
        let fetches = Counter()
        var environment = SessionEnvironment()
        environment.whisper = backend(fetches)
        try await withController(environment, configure: { $0.transcriptionProvider = .local }) { controller, _, _ in
            let host = controller.onboardingHost()
            @MainActor func choose(_ provider: TranscriptionProvider) throws {
                var settings = controller.settingsStore.load()
                settings.transcriptionProvider = provider
                try controller.applySettings(settings)
            }
            #expect(host.speechModel.isOffered)
            try choose(.openai)
            try await withWindow(OnboardingFlow(startingAt: .aiApps), host) { _ in
                try await Task.sleep(for: .milliseconds(150))
                #expect(!host.speechModel.isOffered && fetches.value == 0)
                try choose(.local)
                try await waitUntil { host.speechModel.status == .ready }
                #expect(host.speechModel.status == .ready && fetches.value == 1)
            }
        }
        try await withController(environment, configure: { $0.transcriptionProvider = .groq }) { controller, _, _ in
            #expect(!controller.whisperModel.isOffered)
        }
    }

    /// Another model is chosen in Settings while the first is on its way. Off and on again at once stops it just the same.
    @Test func fetchesTheModelChosenWhileTheAIAppsShow() async throws {
        let fetches = Counter()
        try await withGuide(OnboardingFlow(startingAt: .aiApps), speechModel: {
            WhisperModelManager(variant: .accurate, baseURL: $0, backend: backend(fetches, stuck: .accurate))
        }) { _, host in
            let model = host.speechModel
            try await waitUntil { fetches.value == 1 }
            model.isChosen = false
            model.isChosen = true
            #expect(model.status == .notDownloaded)
            try await waitUntil { fetches.value == 2 }
            #expect(fetches.value == 2 && model.status == .downloading(0))

            model.select(.fast)
            #expect(model.status == .notDownloaded)
            try await waitUntil { model.status == .ready }
            #expect(model.status == .ready && model.isDownloaded && fetches.value == 3)

            // Back to the one that is still missing, after one that was all there.
            model.select(.accurate)
            try await waitUntil { fetches.value == 4 }
            #expect(fetches.value == 4 && model.status == .downloading(0))
        }
    }

    /// The pointer goes to the view under it, not through the window, which would take the focus from panels in other tests.
    @Test func aPinIsDrawnAndCopiedWithReturn() async throws {
        var isFinished = false
        var copies: [String] = []
        try await withGuide(
            OnboardingFlow(startingAt: .firstPin), onCopy: { copies.append($0); return true }, onFinish: { isFinished = true }
        ) { window, _ in
            try await Task.sleep(for: .milliseconds(100))
            let content = try #require(window.contentView)
            let (number, height) = (window.windowNumber, content.bounds.height)
            func event(_ type: NSEvent.EventType, _ x: CGFloat, _ y: CGFloat) throws -> NSEvent {
                return try #require(NSEvent.mouseEvent(
                    with: type, location: NSPoint(x: x, y: height - y), modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: number, context: nil, eventNumber: 0, clickCount: 1, pressure: 1
                ))
            }
            let hit = content.hitTest(try event(.leftMouseDown, 200, 200).locationInWindow)
            let surface = try #require(hit as? DrawingSurface.SurfaceView)
            // The window is dragged by its background everywhere else.
            #expect(!surface.mouseDownCanMoveWindow)
            surface.mouseDown(with: try event(.leftMouseDown, 200, 200))
            for step in stride(from: 10, through: 120, by: 10) {
                surface.mouseDragged(with: try event(.leftMouseDragged, 200 + CGFloat(step), 200 + CGFloat(step) / 3))
            }
            surface.mouseUp(with: try event(.leftMouseUp, 320, 240))
            // The note takes the keyboard by itself.
            try await waitUntil { window.firstResponder is NSTextView }
            #expect(window.firstResponder is NSTextView)

            window.sendEvent(try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                windowNumber: window.windowNumber, context: nil, characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36
            )))
            try await waitUntil { !copies.isEmpty }
            #expect(copies.count == 1 && copies.first?.contains(FirstPinSandbox.suggestion) == true)
            // The same key press doesn't also press the button that only now appeared.
            try await Task.sleep(for: .milliseconds(150))
            #expect(!isFinished)
        }
    }

    @Test func closingStopsThePollingAndFreesEverything() async throws {
        let checks = Counter()
        weak var permissions: PermissionsManager?
        weak var connections: AgentConnections?
        weak var model: WhisperModelManager?
        for step in [OnboardingStep.aiApps, .firstPin, .permissions] {
            try await withGuide(
                OnboardingFlow(startingAt: step),
                permissions: PermissionsManager(hasScreenRecording: { checks.increment(); return false }, hasAccessibility: { false }),
                speechModel: { speechModel($0, fetches: Counter(), removedByUser: true) }
            ) { window, host in
                permissions = host.permissions
                connections = host.connections
                model = host.speechModel
                let before = checks.value
                if step == .permissions { try await waitUntil { checks.value > before } }
                window.contentView = nil
            }
        }
        try await waitUntil { permissions == nil && connections == nil && model == nil }
        #expect(permissions == nil && connections == nil && model == nil)
        let after = checks.value
        try await Task.sleep(for: .milliseconds(1200))
        #expect(checks.value == after)
    }
}
