import AppKit
import Carbon.HIToolbox
import Combine

/// What the controller needs from the Mac itself, so tests can run it without permissions or the user's clipboard.
struct SessionEnvironment {
    var pasteboard = NSPasteboard.general
    /// Nil asks macOS, prompting if needed.
    var hasScreenRecording: Bool?
    var captureDisplay: @Sendable (CGDirectDisplayID?) async throws -> FreezeFrame = {
        try await ScreenCapturer().captureActiveDisplay(preferring: $0)
    }
    var renderBrief: @Sendable (QASession, URL) async -> String = {
        MarkdownExporter.renderSession($0, sessionDirectory: $1)
    }
}

/// Runs a QA session end to end. Everything the user can do from a hotkey, the HUD, the menubar or a window goes
/// through here; `SessionStore` stays the only source of truth for what was captured.
@MainActor
public final class SessionController: ObservableObject {
    private static let narrationLeadIn: TimeInterval = 15
    private static let reproStepLimit = 15
    private static let recentSessionLimit = 10

    /// Nil when idle.
    @Published public private(set) var liveSession: LiveSessionStatus?
    /// Finished sessions, newest first.
    @Published public private(set) var recentSessions: [SessionSummary] = []
    @Published public private(set) var errorMessage: String?
    /// The user's shortcuts, for showing next to what they do.
    @Published public private(set) var shortcuts: HotKeyBindings

    public let permissions = PermissionsManager()

    private let store: SessionStore
    private let settingsStore: SettingsStore
    private let environment: SessionEnvironment
    private let capturer = ScreenCapturer()
    private let tracker = EventTracker()
    private let webBridge = TelemetryBridge()
    private let hotKeys = HotKeyManager()
    private let whisperModel: WhisperModelManager
    private let voice: VoiceTranscriber
    private let overlay: PinOverlayController<VoiceTranscriber>
    private let review = SessionReviewWindowController()
    private let settingsWindow = SettingsWindowController()
    private lazy var hud = FloatingHUDController(
        onPinIssue: { [weak self] in self?.pinIssue(fromHUD: true) },
        onEndSession: { [weak self] in self?.endSession() },
        onToggleVoice: { [weak self] in self?.toggleVoice() }
    )

    private var liveSessionID: String?
    /// True while a session is starting or ending, so a second key press can't start or end it twice.
    private var isTransitioning = false
    /// Bumped when a session starts or starts ending. A pin flow from an older generation never presents or discards.
    private var sessionGeneration = 0
    private var isQuitting = false
    /// Ending and quitting share one finalization, so Quit waits for an End already under way.
    private let finalization = FinalizationGate()
    /// Capturing and composing a pin; cancelled by End or Quit until the user saves it.
    private(set) var captureTask: Task<Void, Never>?
    /// Pins the user already saved that are still being written. Ending and quitting wait for these, and only these.
    private var activeSaveTasks: [UUID: Task<Bool, Never>] = [:]
    private var keyframeTask: Task<Void, Never>?
    private var lastKeyframeAt = Date.distantPast
    private var isShipping = false
    /// Bumped by every copy request. Only the newest may write the clipboard, however long older ones take to render.
    private var copyGeneration = 0
    /// Hotkeys that apply right now: only the start shortcut while idle, so the rest stay free for other apps.
    private var activeHotKeys: Set<HotKeyAction> = [.toggleSession]
    /// Hotkeys are off meanwhile, so pressing a current shortcut records it instead of running it.
    private var isRecordingShortcut = false
    private var subscriptions: Set<AnyCancellable> = []

    public convenience init(store: SessionStore = SessionStore(), settingsStore: SettingsStore = SettingsStore()) {
        self.init(store: store, settingsStore: settingsStore, environment: SessionEnvironment())
    }

    init(store: SessionStore, settingsStore: SettingsStore, environment: SessionEnvironment) {
        self.environment = environment
        self.store = store
        self.settingsStore = settingsStore
        let settings = settingsStore.load()
        shortcuts = settings.hotKeys
        whisperModel = WhisperModelManager(
            variant: settings.whisperModel,
            baseURL: store.baseURL,
            removedByUser: settings.whisperModelRemoved
        )
        voice = VoiceTranscriber(localModel: whisperModel)
        overlay = PinOverlayController(voice: voice)
    }

    // MARK: App lifecycle

    /// Call once the app has launched. Shows no windows.
    public func activate() {
        hotKeys.onAction = { [weak self] action in
            switch action {
            case .toggleSession: self?.toggleSession()
            case .pinIssue: self?.pinIssue()
            case .endSession: self?.endSession()
            case .toggleVoice: self?.toggleVoiceFromHotKey()
            }
        }
        registerHotKeys([.toggleSession])
        whisperModel.onRemovedByUserChange = { [settingsStore] removed in
            var settings = settingsStore.load()
            settings.whisperModelRemoved = removed
            try? settingsStore.save(settings)
        }
        tracker.onSignificantAction = { [weak self] event in
            // `EventTracker` is main-actor bound and calls this synchronously.
            MainActor.assumeIsolated { self?.captureKeyframe(after: event) }
        }
        hud.levelMeter = voice.levelMeter
        hud.shortcuts = shortcuts
        // Loaded ahead of the first dictation, at low priority, if it's already on disk.
        whisperModel.prepare()
        voice.$isRecording.sink { [weak self] isRecording in
            guard let self else { return }
            hud.isVoiceActive = isRecording && voice.isContinuous
        }.store(in: &subscriptions)
        voice.$errorMessage.compactMap(\.self).sink { [weak self] message in
            // The composer shows its own dictation errors.
            guard let self, !overlay.isPresented else { return }
            hud.showMessage(message)
        }.store(in: &subscriptions)
        review.onClose = { [weak self] in
            Task { await self?.refreshRecentSessions() }
        }

        let keyframeLimit = settingsStore.load().maxUnpinnedKeyframes
        Task {
            await store.setMaxUnpinnedKeyframes(keyframeLimit)
            await recoverInterruptedSessions()
            await refreshRecentSessions()
        }
    }

    /// Finishes whatever is in progress. A pin still being captured or composed is dropped; saved pins are kept.
    public func prepareToQuit() async {
        isQuitting = true
        invalidatePinFlows()
        overlay.cancel()
        await review.model?.saveEdits()
        await review.waitForPendingSaves()
        await finishSession(endedAt: Date(), opensReview: false)
        hotKeys.unregisterAll()
    }

    /// Stops any pin that is still being captured from ever covering the screen or discarding its session.
    private func invalidatePinFlows() {
        sessionGeneration += 1
        captureTask?.cancel()
    }

    /// Finalizes sessions a crash or force-quit left open, so their pins can still be reviewed and shipped.
    private func recoverInterruptedSessions() async {
        for summary in await store.listSessions(limit: Self.recentSessionLimit)
        where summary.endedAt == nil && summary.pinCount > 0 && summary.id != liveSessionID {
            let lastPin = try? await store.loadSession(id: summary.id).pins.last?.createdAt
            _ = try? await store.finalizeSession(
                id: summary.id,
                endedAt: lastPin ?? summary.startedAt,
                markdown: Self.markdown
            )
        }
    }

    // MARK: Session

    public func toggleSession() {
        if liveSession == nil { startSession() } else { endSession() }
    }

    public func startSession() {
        Task { await beginSession(capturingWarmup: true) }
    }

    /// Returns whether a session is live afterwards.
    @discardableResult
    private func beginSession(capturingWarmup: Bool) async -> Bool {
        guard liveSession == nil else { return true }
        guard !isTransitioning, ensureScreenRecording() else { return false }
        isTransitioning = true
        defer { isTransitioning = false }
        do {
            let session = try await store.createSession()
            let status = LiveSessionStatus(startedAt: session.startedAt)
            liveSessionID = session.id
            liveSession = status
            sessionGeneration += 1
            lastKeyframeAt = .distantPast
            tracker.start()
            hud.show(status)
            errorMessage = nil
            applyWebBridge(settingsStore.load())
            registerHotKeys(Set(HotKeyAction.allCases))
            // The first capture is several times slower than the rest, so get it over with before the first pin.
            if capturingWarmup { captureKeyframe(appName: NSWorkspace.shared.frontmostApplication?.localizedName) }
            return true
        } catch {
            report(error)
            return false
        }
    }

    public func endSession() {
        // Ending now would throw away the pin being written; Esc or Save first.
        guard !overlay.isPresented else { return NSSound.beep() }
        let endedAt = Date()
        Task { await finishSession(endedAt: endedAt, opensReview: true) }
    }

    /// Joins a finalization already under way instead of returning before it is saved.
    private func finishSession(endedAt: Date, opensReview: Bool) async {
        await finalization.run { [weak self] in await self?.finalize(endedAt: endedAt, opensReview: opensReview) }
    }

    private func finalize(endedAt: Date, opensReview: Bool) async {
        guard liveSession != nil, !isTransitioning else { return }
        isTransitioning = true
        defer { isTransitioning = false }
        // A pin still being captured is dropped; one the user already saved is waited for.
        invalidatePinFlows()
        for save in activeSaveTasks.values { _ = await save.value }
        guard let id = liveSessionID else { return }
        let events = stopCapturing()
        do {
            try await store.updateSession(id) { $0.recentEvents = events }
            try await store.finalizeSession(id: id, endedAt: endedAt, markdown: Self.markdown)
            await refreshRecentSessions()
            if opensReview { try await showReview(of: id) }
        } catch {
            report(error)
        }
    }

    /// Back to idle. Returns the session's repro trail.
    private func stopCapturing() -> [ActionEvent] {
        sessionGeneration += 1
        keyframeTask?.cancel()
        tracker.stop()
        webBridge.stop()
        voice.stop()
        voice.discardTranscript()
        hud.hide()
        registerHotKeys([.toggleSession])
        liveSession = nil
        liveSessionID = nil
        return tracker.snapshotRecentEvents(limit: .max)
    }

    private func toggleVoice() {
        if voice.isRecording { return voice.stop() }
        // Failures arrive through `voice.errorMessage`.
        Task { try? await voice.start(continuous: true) }
    }

    /// While a pin is open its own microphone button decides where speech goes, so the hotkey only mutes there.
    private func toggleVoiceFromHotKey() {
        guard overlay.isPresented, !voice.isRecording else { return toggleVoice() }
        NSSound.beep()
    }

    // MARK: Web bridge

    /// Listens only while a session is live, so there is no open port the rest of the time.
    private func applyWebBridge(_ settings: PinpointSettings) {
        guard liveSession != nil, settings.webBridgeEnabled else { return webBridge.stop() }
        webBridge.start(port: settings.webBridgePort) { [weak self] result in
            guard case .failure(let error) = result else { return }
            Task { @MainActor in self?.report(error) }
        }
    }

    // MARK: Keyframes

    private func captureKeyframe(after event: ActionEvent) {
        guard event.kind != .pin else { return }
        captureKeyframe(appName: event.appName, url: event.url)
    }

    /// Best effort: a failed background capture only costs a pin its "before" image. Never while Secure Input is on,
    /// since a password or one-time code may be on screen.
    private func captureKeyframe(appName: String?, url: String? = nil) {
        let settings = settingsStore.load()
        // Nothing is learned from the frozen screen, and overlapping captures would only queue up.
        guard let id = liveSessionID, keyframeTask == nil, !overlay.isPresented, !IsSecureEventInputEnabled(),
              Date().timeIntervalSince(lastKeyframeAt) >= settings.keyframeMinIntervalSeconds
        else { return }
        lastKeyframeAt = Date()
        keyframeTask = Task { [capturer, store] in
            defer { keyframeTask = nil }
            // Captured and encoded off the main actor; only the JPEG comes back.
            guard let data = try? await capturer.captureKeyframeData(
                maxWidth: settings.maxKeyframeWidth,
                quality: settings.jpegQuality
            ), !Task.isCancelled, !IsSecureEventInputEnabled() else { return }
            let frame = CapturedFrame(jpegData: data, appName: appName ?? "Unknown", url: url)
            _ = try? await store.saveKeyframe(frame, sessionID: id)
        }
    }

    // MARK: Pinning

    /// When idle this is a Quick Pin: it starts a session first, and a cancelled or failed pin discards that session.
    public func pinIssue() {
        pinIssue(fromHUD: false)
    }

    /// - Parameter fromHUD: The pointer is on the pill, so freeze the display of the app under test instead.
    private func pinIssue(fromHUD: Bool) {
        guard captureTask == nil, !isTransitioning, !isQuitting else { return }
        let preferredDisplay = fromHUD
            ? NSWorkspace.shared.frontmostApplication.flatMap { ScreenCapturer.display(ofFrontWindowOf: $0.processIdentifier) }
            : nil
        captureTask = Task {
            defer { captureTask = nil }
            let isQuickPin = liveSession == nil
            guard await beginSession(capturingWarmup: false), let id = liveSessionID else { return }
            let generation = sessionGeneration
            var isSaved = false
            do {
                isSaved = try await capturePin(sessionID: id, generation: generation, display: preferredDisplay)
            } catch {
                report(error)
            }
            // Cancelled or failed, the session started just for this pin has nothing in it.
            if isQuickPin, !isSaved, generation == sessionGeneration { await discardSession(id) }
        }
    }

    /// Returns whether a pin was saved; false when the user cancelled, the session ended or quit first, or saving failed.
    private func capturePin(sessionID: String, generation: Int, display: CGDirectDisplayID?) async throws -> Bool {
        let pinTime = Date()
        // Reading the browser URL can take longer than the freeze, so the overlay doesn't wait for it.
        let context = Task { await tracker.currentContext() }

        // The only reference to the full-resolution frame outside the overlay. Cleared on every way out.
        var capturedImage: CGImage?
        let screen: NSScreen
        do {
            let freeze = try await environment.captureDisplay(display)
            guard let display = freeze.screen else {
                throw PinpointError.captureFailed("The display was disconnected.")
            }
            capturedImage = freeze.image
            screen = display
        }
        // Taken now, so what led up to the pin doesn't expire during a long dictation.
        let telemetry = await webBridge.snapshot(before: pinTime)
        // Checked right before covering the screen: never for a session that ended, or while quitting.
        guard !Task.isCancelled, !isQuitting, generation == sessionGeneration, liveSessionID == sessionID else {
            return false
        }

        let draft = await present(capturedImage, on: screen)
        guard let draft else {
            capturedImage = nil
            return false
        }
        let rendering = Task.detached(priority: .userInitiated) { [capturedImage, capturer] in
            try capturedImage.map { try capturer.renderPinAssets(from: $0, selectionRects: draft.selectionRects) }
        }
        capturedImage = nil

        // Saved from here on, even if the session ends meanwhile; End and Quit wait for it.
        let saveID = UUID()
        let save = Task { () -> Bool in
            defer { activeSaveTasks[saveID] = nil }
            let (appName, windowTitle, url) = await context.value
            let pin = Self.makePin(
                from: draft,
                createdAt: pinTime,
                appName: appName,
                windowTitle: windowTitle,
                url: url,
                reproSteps: await tracker.settledEvents(before: pinTime, limit: Self.reproStepLimit),
                telemetry: telemetry.telemetry(forPage: url, at: pinTime)
            )
            // A failed render mustn't lose what the user wrote.
            let assets = await rendering.result
            do {
                try await store.addPin(
                    pin,
                    annotatedPNG: try? assets.get()?.annotatedPNG,
                    croppedPNG: try? assets.get()?.croppedPNG,
                    sessionID: sessionID
                )
            } catch {
                report(error)
                return false
            }
            tracker.record(.pin, appName: appName, windowTitle: windowTitle, url: url, at: pinTime)
            let pinCount = (liveSession?.pinCount ?? 0) + 1
            liveSession?.pinCount = pinCount
            hud.updatePinCount(pinCount)
            errorMessage = nil
            if case .failure(let error) = assets { report(error) }
            return true
        }
        activeSaveTasks[saveID] = save
        return await save.value
    }

    /// Nil when cancelled. Live narration keeps running: its last few seconds start the note, the rest flows in.
    private func present(_ image: CGImage?, on screen: NSScreen) async -> PinDraft? {
        guard let image else { return nil }
        let leadIn = voice.isContinuous ? voice.recentTranscript(within: Self.narrationLeadIn) : ""
        // Narration not read yet still belongs to this pin; leftovers of an earlier dictation don't.
        if voice.isContinuous { voice.clearTranscript() } else { voice.discardTranscript() }
        let listens = settingsStore.load().autoListenOnPin
        let draft = await withCheckedContinuation { continuation in
            overlay.present(
                image: image,
                on: screen,
                initialVoiceText: leadIn,
                listensImmediately: listens,
                onSubmit: { continuation.resume(returning: $0) },
                onCancel: { continuation.resume(returning: nil) }
            )
        }
        // What was said for this pin, read or not, shouldn't also start the next one.
        voice.discardTranscript()
        return draft
    }

    nonisolated static func makePin(
        from draft: PinDraft,
        createdAt: Date,
        appName: String,
        windowTitle: String?,
        url: String?,
        reproSteps: [ActionEvent],
        telemetry: PinTelemetry = PinTelemetry()
    ) -> PinItem {
        var pin = PinItem(
            createdAt: createdAt,
            type: draft.type,
            note: draft.note,
            appName: appName,
            windowTitle: windowTitle,
            url: url,
            selectionRects: draft.selectionRects,
            rawVoiceTranscript: draft.rawVoiceTranscript,
            reproSteps: reproSteps,
            consoleErrors: telemetry.consoleErrors,
            failedRequests: telemetry.failedRequests,
            componentHint: telemetry.componentHint
        )
        if draft.usedVoice {
            // From the note rather than the raw transcript, so corrections made in the composer count.
            let feedback = VoiceFeedbackStructurer.structure(draft.note)
            pin.title = feedback.title
            pin.isAutoGeneratedTitle = true
            pin.note = feedback.note
        }
        return pin
    }

    private func discardSession(_ id: String) async {
        _ = stopCapturing()
        await keyframeTask?.value
        do { try await store.deleteSession(id: id) } catch { report(error) }
    }

    // MARK: Review

    public func openReview(_ id: String) {
        attempt { try await self.showReview(of: id) }
    }

    /// Reuses the window if it already shows `id`, so its unsaved edits stay; otherwise reads the session only after
    /// a previous window's edits are saved.
    private func showReview(of id: String) async throws {
        if review.reveal(sessionID: id) { return }
        await review.waitForPendingSaves()
        let session = try await store.loadSession(id: id)
        review.show(
            session: session,
            directory: store.directory(for: id),
            totalBytes: recentSessions.first { $0.id == id }?.totalBytes ?? session.totalBytes,
            groupIssues: settingsStore.load().groupLinearIssues,
            pinShortcut: shortcuts.pinIssue.displayString,
            actions: reviewActions(for: id)
        )
    }

    func reviewActions(for id: String) -> SessionReviewActions {
        SessionReviewActions(
            onUpdatePin: { [store] in try await store.updatePin($0, sessionID: id) },
            onDeletePin: { [store] in try await store.removePin(id: $0, sessionID: id) },
            onBeginCopy: { [weak self] in self?.beginCopy() ?? 0 },
            onCopyBrief: { [weak self] in try await self?.writeBrief(of: id, copyGeneration: $0) ?? false },
            onCopyPin: { [weak self] in try await self?.writePin($0, of: id, copyGeneration: $1) ?? false },
            onShipToLinear: { [weak self] pinIDs, grouped in
                guard let self else { throw CancellationError() }
                return try await ship(pinIDs, of: id, grouped: grouped)
            },
            onOpenFolder: { [store] in _ = NSWorkspace.shared.open(store.directory(for: id)) },
            // The window calls this after every saved edit or deletion, which keeps `bundle.md` and `latest.md`
            // in step without rendering twice.
            onReexportBundle: { [weak self] in
                guard let self else { return }
                try await store.finalizeSession(id: id, markdown: Self.markdown)
                await refreshRecentSessions()
            }
        )
    }

    /// Returns whether the brief reached the clipboard; false too when a newer copy replaced this one. Unsaved edits in a
    /// review of the same session go first.
    public func copyBrief(_ id: String) async -> Bool {
        if let model = review.model, model.session.id == id {
            let copied = await model.copyBrief()
            if !copied, let message = model.errorMessage { report(message) }
            return copied
        }
        let copyGeneration = beginCopy()
        do {
            await review.waitForPendingSaves()
            guard try await writeBrief(of: id, copyGeneration: copyGeneration) else { return false }
            errorMessage = nil
            return true
        } catch {
            report(error)
            return false
        }
    }

    private func beginCopy() -> Int {
        copyGeneration += 1
        return copyGeneration
    }

    private func writeBrief(of id: String, copyGeneration: Int) async throws -> Bool {
        let session = try await store.loadSession(id: id)
        let directory = store.directory(for: id)
        let markdown = await Task.detached { [render = environment.renderBrief] in await render(session, directory) }.value
        return try copyToClipboard(markdown, copyGeneration: copyGeneration)
    }

    private func writePin(_ pinID: PinItem.ID, of id: String, copyGeneration: Int) async throws -> Bool {
        guard let pin = try await store.loadSession(id: id).pins.first(where: { $0.id == pinID }) else {
            throw PinpointError.storageFailed("this pin no longer exists.")
        }
        let markdown = MarkdownExporter.renderPin(pin, sessionDirectory: store.directory(for: id)) + "\n"
        return try copyToClipboard(markdown, copyGeneration: copyGeneration)
    }

    /// Returns false, leaving the clipboard alone, when a newer copy was requested meanwhile.
    private func copyToClipboard(_ markdown: String, copyGeneration: Int) throws -> Bool {
        guard copyGeneration == self.copyGeneration else { return false }
        environment.pasteboard.clearContents()
        guard environment.pasteboard.setString(markdown, forType: .string) else {
            throw PinpointError.storageFailed("the clipboard didn't accept the brief.")
        }
        return true
    }

    public func deleteSession(_ id: String) {
        if review.model?.session.id == id { review.close() }
        attempt {
            try await self.store.deleteSession(id: id)
            await self.refreshRecentSessions()
        }
    }

    /// Every upload and every issue is saved the moment it lands, so a failure partway neither orphans uploads nor
    /// files duplicates on the next try.
    private func ship(_ pinIDs: [PinItem.ID], of id: String, grouped: Bool) async throws -> QASession {
        guard !isShipping else { throw PinpointError.linearRequestFailed("Pins are already being shipped.") }
        isShipping = true
        defer { isShipping = false }
        // The Keychain can block on a prompt.
        let resolved = await Task.detached { KeychainHelper.resolveLinearAPIKey() }.value
        guard let apiKey = resolved.key else {
            throw resolved == .denied ? PinpointError.linearAPIKeyDenied : PinpointError.linearAPIKeyMissing
        }
        let teamKey = settingsStore.load().linearTeamKey

        // Read from disk rather than trusting the window's copy.
        let pending = LinearClient.unshipped(try await store.loadSession(id: id), pinIDs: pinIDs)
        do {
            _ = try await LinearClient().shipSession(
                pending,
                directory: store.directory(for: id),
                apiKey: apiKey,
                teamKey: teamKey,
                grouped: grouped
            ) { [store] event in
                _ = try await store.updateSession(id) { $0.record(event) }
            }
        } catch {
            let partial = try? await store.finalizeSession(id: id, markdown: Self.markdown)
            if let partial, review.model?.session.id == id { review.model?.applyLinearLinks(from: partial) }
            throw error
        }
        return try await store.finalizeSession(id: id, markdown: Self.markdown)
    }

    // MARK: Settings

    public func openSettings() {
        settingsWindow.show(
            settings: settingsStore.load(),
            permissions: permissions,
            voiceModel: whisperModel,
            actions: SettingsActions(
                onSaveSettings: { [weak self] in try self?.applySettings($0) },
                onRecordingShortcut: { [weak self] isRecording in
                    self?.isRecordingShortcut = isRecording
                    self?.applyHotKeys()
                },
                onSaveLinearKey: { key in
                    try await Task.detached { try KeychainHelper.saveLinearAPIKey(key) }.value
                },
                onClearLinearKey: {
                    try await Task.detached { try KeychainHelper.deleteLinearAPIKey() }.value
                },
                onResolveKeyStatus: {
                    await Task.detached { LinearKeyStatus(KeychainHelper.resolveLinearAPIKey()) }.value
                },
                onMeasureDiskUsage: { [store] in await store.totalDiskUsage() },
                onPruneSessions: { [weak self] cutoff in
                    guard let self else { return 0 }
                    let count = try await store.pruneSessions(olderThan: cutoff, activeSessionID: liveSessionID)
                    await refreshRecentSessions()
                    return count
                },
                onOpenDataFolder: { [store] in
                    // Missing until the first session is recorded.
                    try? FileManager.default.createDirectory(at: store.baseURL, withIntermediateDirectories: true)
                    NSWorkspace.shared.open(store.baseURL)
                }
            )
        )
    }

    /// A shortcut macOS refuses is never saved: the previous ones stay, everything else is kept, and this throws.
    func applySettings(_ settings: PinpointSettings) throws {
        var settings = settings
        let refused = refusedShortcuts(in: settings.hotKeys)
        if !refused.isEmpty { settings.hotKeys = shortcuts }
        // Changed by the model's own Download and Remove, which the window's copy doesn't see.
        settings.whisperModelRemoved = whisperModel.isRemovedByUser
        try settingsStore.save(settings)
        whisperModel.select(settings.whisperModel)
        Task { await store.setMaxUnpinnedKeyframes(settings.maxUnpinnedKeyframes) }
        applyWebBridge(settings)
        guard refused.isEmpty else { throw PinpointError.shortcutsTaken(refused) }
        guard settings.hotKeys != shortcuts else { return }
        shortcuts = settings.hotKeys
        hud.shortcuts = shortcuts
        applyHotKeys()
    }

    /// Registers changed shortcuts for a moment to learn which ones macOS refuses, for display. Includes those that
    /// only apply during a session, which would otherwise fail once it starts.
    private func refusedShortcuts(in bindings: HotKeyBindings) -> [String] {
        let changed = HotKeyAction.allCases.filter { !bindings[$0].matches(shortcuts[$0]) }
        guard !changed.isEmpty else { return [] }
        let wanted = activeHotKeys.union(changed).map { ($0, bindings[$0]) }
        let refused = hotKeys.register(Dictionary(uniqueKeysWithValues: wanted)).intersection(changed)
        applyHotKeys()
        return refused.map { bindings[$0].displayString }.sorted()
    }

    // MARK: Helpers

    private nonisolated static let markdown: @Sendable (QASession, URL) throws -> String = {
        MarkdownExporter.renderSession($0, sessionDirectory: $1)
    }

    private func refreshRecentSessions() async {
        recentSessions = await store.listSessions(limit: Self.recentSessionLimit).filter { $0.endedAt != nil }
    }

    private func registerHotKeys(_ actions: Set<HotKeyAction>) {
        activeHotKeys = actions
        let refused = applyHotKeys()
        if !refused.isEmpty { report(PinpointError.shortcutsTaken(refused)) }
    }

    /// Returns the shortcuts macOS refused, for display.
    @discardableResult
    private func applyHotKeys() -> [String] {
        guard !isRecordingShortcut else {
            hotKeys.unregisterAll()
            return []
        }
        let wanted = Dictionary(uniqueKeysWithValues: activeHotKeys.map { ($0, shortcuts[$0]) })
        return hotKeys.register(wanted).map { shortcuts[$0].displayString }.sorted()
    }

    /// Pinpoint can do nothing without it, so ask right away instead of failing on the first pin.
    private func ensureScreenRecording() -> Bool {
        if let hasScreenRecording = environment.hasScreenRecording { return hasScreenRecording }
        permissions.refresh()
        guard permissions.screenRecording != .granted else { return true }
        permissions.requestScreenRecording()
        guard permissions.screenRecording != .granted else { return true }
        report(PinpointError.permissionDenied(.screenRecording))
        return false
    }

    private func attempt(_ work: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await work()
                errorMessage = nil
            } catch {
                report(error)
            }
        }
    }

    private func report(_ error: any Error) {
        report(error.localizedDescription)
    }

    private func report(_ message: String) {
        errorMessage = message
        if hud.isVisible { hud.showMessage(message) }
    }
}

/// Runs one piece of work at a time. A caller arriving while it runs waits for it to finish instead of returning early
/// or starting a second one.
@MainActor
final class FinalizationGate {
    private var activeFinalizationTask: Task<Void, Never>?

    var isRunning: Bool { activeFinalizationTask != nil }

    func run(_ work: @escaping @MainActor () async -> Void) async {
        if let activeFinalizationTask { return await activeFinalizationTask.value }
        let task = Task { await work() }
        activeFinalizationTask = task
        await task.value
        activeFinalizationTask = nil
    }
}
