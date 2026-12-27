import AVFoundation
import Foundation
import Testing
@testable import PinpointKit

// MARK: - Browser address through Accessibility

/// One accessibility element, recording what is read from it.
private final class FakeNode: AddressNode {
    let attributes: [String: Any]
    let kids: [FakeNode]
    private(set) var reads: Set<String> = []
    private(set) var childLimits: [Int] = []

    init(_ role: String, _ attributes: [String: Any] = [:], _ kids: [FakeNode] = []) {
        self.attributes = attributes.merging(["AXRole": role]) { given, _ in given }
        self.kids = kids
    }

    func values(_ names: [String]) -> [String: Any] {
        reads.formUnion(names)
        return attributes.filter { names.contains($0.key) }
    }

    func children(limit: Int) -> [FakeNode] {
        childLimits.append(limit)
        return Array(kids.prefix(limit))
    }
}

private func address(_ window: FakeNode, secureInput: Bool = false, expiresAfter checks: Int = .max) -> String? {
    var remaining = checks
    return AccessibilityURLReader.address(
        in: window,
        isExpired: {
            remaining -= 1
            return remaining < 0
        },
        isSecureInput: { secureInput }
    )
}

@Suite struct BrowserAddressSafetyTests {
    @Test func neverReadsFormFieldsInsideAPage() {
        let secret = FakeNode("AXTextField", ["AXValue": "bank.example.com/pin-4321", "AXTitle": "Search address"])
        let page = FakeNode("AXWebArea", [:], [FakeNode("AXGroup", [:], [secret])])
        let window = FakeNode("AXWindow", [:], [FakeNode("AXGroup", [:], [page])])
        #expect(address(window) == nil)
        #expect(secret.reads.isEmpty)
        #expect(page.childLimits.isEmpty)
    }

    @Test func secureInputBlocksEverything() {
        let window = FakeNode("AXWindow", ["AXDocument": "https://a.com"], [FakeNode("AXWebArea", ["AXURL": "https://a.com"])])
        #expect(address(window, secureInput: true) == nil)
        #expect(window.reads.isEmpty)
        #expect(address(window) == "https://a.com")
    }

    @Test func prefersTheDocumentThenThePageThenTheAddressBar() throws {
        let bar = FakeNode("AXTextField", ["AXDescription": "Address and search bar", "AXValue": "typed.example.com/x"])
        let page = FakeNode("AXWebArea", ["AXURL": try #require(URL(string: "https://page.example.com/a"))])
        #expect(address(FakeNode("AXWindow", ["AXDocument": "https://doc.example.com"], [bar, page])) == "https://doc.example.com")
        let toolbar = FakeNode("AXToolbar", [:], [FakeNode("AXGroup", [:], [bar])])
        #expect(address(FakeNode("AXWindow", [:], [toolbar, page])) == "https://page.example.com/a")
        #expect(address(FakeNode("AXWindow", [:], [toolbar, FakeNode("AXWebArea")])) == "https://typed.example.com/x")
    }

    @Test func addressBarIsSanitizedBeforeItIsStored() throws {
        let bar = FakeNode("AXComboBox", ["AXIdentifier": "urlbar-input", "AXValue": "app.example.com/cases?id=7&token=hunter2"])
        let raw = try #require(address(FakeNode("AXWindow", [:], [FakeNode("AXToolbar", [:], [bar])])))
        #expect(BrowserURLReader.sanitized(raw) == "https://app.example.com/cases?id=7")
    }

    @Test func ignoresFieldsThatAreNotClearlyTheAddressBar() {
        let fields = [
            FakeNode("AXTextField", ["AXValue": "a.example.com"]),
            FakeNode("AXTextField", ["AXValue": "b.example.com", "AXTitle": "Notes"]),
            FakeNode("AXTextField", ["AXValue": "c.example.com", "AXTitle": "URL", "AXSubrole": "AXSecureTextField"]),
            FakeNode("AXTextField", ["AXValue": "d.example.com", "AXTitle": "Search password"]),
            FakeNode("AXTextArea", ["AXValue": "e.example.com", "AXTitle": "Address"]),
        ]
        #expect(address(FakeNode("AXWindow", [:], [FakeNode("AXToolbar", [:], fields)])) == nil)
        #expect(fields.allSatisfy { !$0.reads.contains("AXValue") })
    }

    /// Someone looking for `private.example.com` in their history isn't on that page.
    @Test(arguments: ["Search bookmarks", "Search history", "Search tabs", "Find", "Search", ""])
    func ignoresTheBrowsersOwnSearchFields(_ label: String) {
        for container in ["AXGroup", "AXToolbar"] {
            for name in ["AXTitle", "AXDescription", "AXIdentifier"] {
                let field = FakeNode("AXTextField", [name: label, "AXValue": "private.example.com", "AXSubrole": "AXSearchField"])
                #expect(address(FakeNode("AXWindow", [:], [FakeNode(container, [:], [field])])) == nil)
                #expect(!field.reads.contains("AXValue"))
            }
        }
    }

    @Test func acceptsAnAddressBarByItsToolbarOrItsIdentifier() {
        let labelled = FakeNode("AXTextField", ["AXDescription": "Address and search bar", "AXValue": "a.example.com"])
        #expect(address(FakeNode("AXWindow", [:], [FakeNode("AXToolbar", [:], [labelled])])) == "https://a.example.com")
        // The same label elsewhere, say in a contact form of the browser's own, proves nothing.
        #expect(address(FakeNode("AXWindow", [:], [FakeNode("AXGroup", [:], [labelled])])) == nil)
        let known = FakeNode("AXTextField", ["AXIdentifier": "WEB_BROWSER_ADDRESS_AND_SEARCH_FIELD", "AXValue": "b.example.com"])
        #expect(address(FakeNode("AXWindow", [:], [known])) == "https://b.example.com")
    }

    @Test func boundsChildrenAndStopsWhenTimeIsUp() {
        let page = FakeNode("AXWebArea", ["AXURL": "https://late.example.com"])
        let window = FakeNode("AXWindow", [:], (0..<40).map { _ in FakeNode("AXButton") } + [page])
        #expect(address(window) == nil)
        #expect(window.childLimits == [40])
        let near = FakeNode("AXWindow", [:], [page])
        #expect(address(near, expiresAfter: 0) == nil)
        #expect(address(near, expiresAfter: 2) == nil)
        #expect(address(near) == "https://late.example.com")
    }
}

@MainActor
@Suite struct ClickTargetTests {
    private let app = EventTracker.TrackedApp(pid: 100, name: "Chrome", bundleID: "com.google.Chrome")
    private let other = EventTracker.TrackedApp(pid: 200, name: "Dock", bundleID: "com.apple.dock")

    @Test(arguments: ["com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent", "com.apple.SecurityAgent"])
    func answeringASystemDialogIsNotAClickInTheApp(_ dialog: String) {
        #expect(EventTracker.clickTarget(clicked: nil, active: app, frontmostBundleID: dialog) == nil)
    }

    @Test func otherClicksKeepTheirApp() {
        #expect(EventTracker.clickTarget(clicked: nil, active: app, frontmostBundleID: "com.google.Chrome") == app)
        #expect(EventTracker.clickTarget(clicked: nil, active: app, frontmostBundleID: nil) == app)
        #expect(EventTracker.clickTarget(clicked: other, active: app, frontmostBundleID: "com.google.Chrome") == other)
    }
}

// MARK: - Dictation

/// A microphone whose start waits until the test lets it through, like a permission prompt.
@MainActor
private final class SlowVoice: VoiceTranscribing {
    @Published var isRecording = false
    var isContinuous = false
    @Published var transcript = ""
    @Published var errorMessage: String?
    let levelMeter = AudioLevelMeter()
    var localModel: WhisperModelManager? { nil }
    private var current: UUID?
    private var gate: CheckedContinuation<Void, Never>?

    var isWaiting: Bool { gate != nil }

    func start() async throws -> UUID {
        await withCheckedContinuation { gate = $0 }
        let token = UUID()
        current = token
        isRecording = true
        return token
    }

    func open() {
        gate?.resume()
        gate = nil
    }

    func stop(token: UUID?) {
        guard token == nil || token == current else { return }
        current = nil
        isRecording = false
    }

    func finishPendingSpeech() async {}
    func recentTranscript(within seconds: TimeInterval) -> String { transcript }
    func clearTranscript() { transcript = "" }
    func discardTranscript() { transcript = "" }
}

@MainActor
private func waitUntil(_ condition: () -> Bool) async {
    for _ in 0..<2000 where !condition() { try? await Task.sleep(for: .milliseconds(2)) }
}

@MainActor
@Suite struct TypingTakesOverTests {
    @Test func typingWhileTheMicrophoneStartsStopsTheLateStart() async throws {
        let voice = SlowVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        let start = Task { try await listening.listen() }
        await waitUntil { voice.isWaiting }
        #expect(listening.isStarting)
        listening.stopOwn()
        #expect(!listening.isStarting)
        voice.open()
        _ = try await start.value
        #expect(!voice.isRecording)
        #expect(listening.token == nil)
    }

    @Test func composerIgnoresAStartItHasMovedPast() {
        var speech = ComposerSpeech()
        let first = speech.beginDictation(after: "")
        #expect(speech.isCurrent(first))
        let mustStop = speech.edited(from: "", to: "T")
        #expect(mustStop)
        #expect(!speech.isCurrent(first))
        let second = speech.beginDictation(after: "T")
        #expect(speech.isCurrent(second) && !speech.isCurrent(first))
    }

    /// Words the user deleted can't come back through the raw transcript, even if dictation then fails to restart.
    @Test func editingAfterAFailedRestartDropsTheRawVoice() {
        var speech = ComposerSpeech(listening: true, transcript: "The secret modal is broken")
        let kept = speech.voiceFields(for: "The secret modal is broken")
        #expect(kept.rawTranscript == "The secret modal is broken")
        _ = speech.beginDictation(after: "The secret modal is broken")
        speech.dictationFailed()
        let mustStop = speech.edited(from: "The secret modal is broken", to: "The modal is broken")
        #expect(!mustStop)
        let edited = speech.voiceFields(for: "The modal is broken")
        #expect(edited.isDictated)
        #expect(edited.rawTranscript == nil)
    }
}

@MainActor
@Suite struct FinalWordsTests {
    @Test func savingWaitsForTheFinalResult() async {
        let waiter = FinalResultWaiter()
        var transcript = "the sidebar"
        var didEndAudio = false
        let arrived = await waiter.wait(upTo: .seconds(5)) {
            didEndAudio = true
            Task {
                try? await Task.sleep(for: .milliseconds(30))
                transcript += " is broken"
                waiter.resolve()
            }
        }
        #expect(didEndAudio && arrived)
        #expect(transcript == "the sidebar is broken")
        #expect(!waiter.isWaiting)
    }

    @Test func savingGivesUpWhenNothingComes() async {
        let waiter = FinalResultWaiter()
        let arrived = await waiter.wait(upTo: .milliseconds(20)) {}
        #expect(!arrived)
        #expect(!waiter.isWaiting)
    }

    @Test func withoutARecordingThereIsNothingToWaitFor() async {
        let start = ContinuousClock.now
        await VoiceTranscriber().finishPendingSpeech()
        #expect(start.duration(to: .now) < .milliseconds(500))
    }
}

/// A decoder that answers when the test says so.
private final class SlowDecoder: WhisperTranscribing, @unchecked Sendable {
    private let lock = NSLock()
    private var gate: CheckedContinuation<Void, Never>?
    private var decoded = 0
    private var cancelled = 0

    /// Decodes that were told to stop before they answered.
    var cancelledCount: Int { lock.withLock { cancelled } }
    var isDecoding: Bool { lock.withLock { gate != nil } }
    var count: Int { lock.withLock { decoded } }

    func transcribe(_ samples: [Float], isCurrent: @escaping @Sendable () -> Bool) async -> WhisperDecode? {
        lock.withLock { decoded += 1 }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in lock.withLock { gate = continuation } }
        } onCancel: {
            lock.withLock { cancelled += 1 }
        }
        return WhisperDecode(segments: [.init(start: 0, text: " Old words.")])
    }

    func answer() {
        lock.withLock {
            defer { gate = nil }
            return gate
        }?.resume()
    }
}

private let speech = (0..<AudioBufferStore.sampleRate).map { 0.2 * sin(Float($0) * 0.09) }

@MainActor
@Suite struct WhisperIsolationTests {
    private final class Heard { var texts: [String] = [] }

    private func make(_ decoder: SlowDecoder, _ heard: Heard) -> WhisperLiveTranscription {
        WhisperLiveTranscription(store: AudioBufferStore(maxSeconds: 10), runner: decoder) { update in
            switch update {
            case .open(let text), .committed(let text): if !text.isEmpty { heard.texts.append(text) }
            }
        }
    }

    @Test func discardSkipsEverythingRecordedSoFar() async {
        let (decoder, heard) = (SlowDecoder(), Heard())
        let live = make(decoder, heard)
        live.store.append(speech)
        let flush = Task { _ = await live.flush(timeout: .seconds(5)) }
        await waitUntil { decoder.isDecoding }
        live.store.append(speech)
        live.discard()
        #expect(live.segmentStart == live.store.endIndex)
        #expect(live.decodedEnd == live.store.endIndex)
        decoder.answer()
        await flush.value
        #expect(heard.texts.isEmpty)
        // With nothing new recorded, there is nothing to decode.
        await live.flush(timeout: .seconds(5))
        #expect(decoder.count == 1)
    }

    @Test func cancelDropsTheDecodeUnderWay() async {
        let (decoder, heard) = (SlowDecoder(), Heard())
        let live = make(decoder, heard)
        live.store.append(speech)
        let flush = Task { _ = await live.flush(timeout: .seconds(5)) }
        await waitUntil { decoder.isDecoding }
        live.cancel()
        decoder.answer()
        await flush.value
        #expect(heard.texts.isEmpty)
    }

    @Test func finishingCancelsADecodeThatTakesTooLong() async {
        let (decoder, heard) = (SlowDecoder(), Heard())
        let live = make(decoder, heard)
        live.store.append(speech)
        await live.finish(timeout: .milliseconds(25))
        await waitUntil { decoder.isDecoding }
        #expect(decoder.cancelledCount == 1)
        // Answers anyway, as a decode that ignores cancellation would.
        decoder.answer()
        try? await Task.sleep(for: .milliseconds(50))
        #expect(heard.texts.isEmpty)
    }

    /// Only the last read of a recording is given up; a save during narration keeps listening.
    @Test func aSlowSaveDoesNotCancelNarration() async {
        let (decoder, heard) = (SlowDecoder(), Heard())
        let live = make(decoder, heard)
        live.store.append(speech)
        #expect(await !live.flush(timeout: .milliseconds(25)))
        await waitUntil { decoder.isDecoding }
        decoder.answer()
        await waitUntil { !heard.texts.isEmpty }
        #expect(decoder.cancelledCount == 0)
        #expect(heard.texts == ["Old words."])
    }

    @Test func wordsReachTheTranscriptOtherwise() async {
        let (decoder, heard) = (SlowDecoder(), Heard())
        let live = make(decoder, heard)
        live.store.append(speech)
        let flush = Task { _ = await live.flush(timeout: .seconds(5)) }
        await waitUntil { decoder.isDecoding }
        decoder.answer()
        await flush.value
        #expect(heard.texts == ["Old words."])
    }
}

/// Runs jobs only when told to, and remembers which ones ran.
private final class JobLog: @unchecked Sendable {
    private let lock = NSLock()
    private var started: [Float] = []
    private var gate: CheckedContinuation<Void, Never>?

    var ran: [Float] { lock.withLock { started } }

    func run(_ samples: [Float]) async -> Float? {
        lock.withLock { started.append(samples[0]) }
        if samples[0] == 1 { await withCheckedContinuation { continuation in lock.withLock { gate = continuation } } }
        return samples[0]
    }

    var isBlocked: Bool { lock.withLock { gate != nil } }

    func release() {
        lock.withLock {
            defer { gate = nil }
            return gate
        }?.resume()
    }
}

@MainActor
@Suite struct DecodeQueueTests {
    @Test func keepsOneWaitingAndSkipsStaleOnes() async {
        let log = JobLog()
        let scheduler = DecodeScheduler<Float> { await log.run($0) }
        let first = Task { await scheduler.run([1], isCurrent: { true }) }
        await waitUntil { log.isBlocked }
        let second = Task { await scheduler.run([2], isCurrent: { true }) }
        try? await Task.sleep(for: .milliseconds(20))
        let third = Task { await scheduler.run([3], isCurrent: { true }) }
        // Replaced by the third before it ever ran.
        #expect(await second.value == nil)
        log.release()
        #expect(await first.value == 1)
        #expect(await third.value == 3)
        #expect(await scheduler.run([4], isCurrent: { false }) == nil)
        #expect(log.ran == [1, 3])
    }

    @Test func cancellingARunningJobFreesItsCallerAtOnce() async {
        let log = JobLog()
        let scheduler = DecodeScheduler<Float> { await log.run($0) }
        let first = Task { await scheduler.run([1], isCurrent: { true }) }
        await waitUntil { log.isBlocked }
        first.cancel()
        #expect(await first.value == nil)
        #expect(log.isBlocked)
        let next = Task { await scheduler.run([2], isCurrent: { true }) }
        log.release()
        #expect(await next.value == 2)
    }
}

@Suite struct AudioRingTests {
    @Test func readsAcrossTheWrapInOrder() {
        let store = AudioBufferStore(capacity: 8)
        store.append([0, 1, 2, 3, 4, 5])
        store.append([6, 7, 8, 9, 10])
        #expect(store.endIndex == 11 && store.startIndex == 3)
        #expect(store.samples(from: 0).samples == [3, 4, 5, 6, 7, 8, 9, 10])
        #expect(store.samples(from: 6, to: 9).samples == [6, 7, 8])
        // One append larger than the ring keeps its end.
        store.append((11..<40).map(Float.init))
        #expect(store.samples(from: 0) == (32, (32..<40).map(Float.init)))
        #expect(store.samples(from: 40).samples.isEmpty)
    }
}

// MARK: - Whisper model recovery

private enum ModelFailure: Error { case broken }

private final class Attempts: @unchecked Sendable {
    private let lock = NSLock()
    private var fetched = 0
    private var fetchedWeights = 0
    var count: Int { lock.withLock { fetched } }
    var weightsCount: Int { lock.withLock { fetchedWeights } }
    func add() { lock.withLock { fetched += 1 } }
    func addWeights() { lock.withLock { fetchedWeights += 1 } }
}

@MainActor
@Suite struct WhisperModelRecoveryTests {
    private func base() -> URL { FileManager.default.temporaryDirectory.appending(path: "pinpoint-model-\(UUID().uuidString)") }

    private func isFailed(_ model: WhisperModelManager) -> Bool {
        if case .failed = model.status { true } else { false }
    }

    /// Fetches put the files in place; loading them always fails.
    private func brokenModel(_ base: URL, _ attempts: Attempts, removedByUser: Bool = false) -> WhisperModelManager {
        WhisperModelManager(variant: .fast, baseURL: base, removedByUser: removedByUser, backend: .init(
            fetch: { variant, base, _ in
                attempts.add()
                let folder = WhisperModelManager.modelFolder(variant, in: base)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
                // Like the Hub client, keeps files that are already there.
                let weights = folder.appending(path: "weights.bin")
                if !FileManager.default.fileExists(atPath: weights.path) { attempts.addWeights() }
                try Data().write(to: weights)
                let cache = WhisperModelManager.downloadCacheFolder(variant, in: base)
                try FileManager.default.createDirectory(at: cache, withIntermediateDirectories: true)
                try Data().write(to: folder.appending(path: ".pinpoint-complete"))
            },
            load: { _, _ in throw ModelFailure.broken }
        ))
    }

    @Test func retryFetchesADamagedModelAgain() async {
        let (base, attempts) = (base(), Attempts())
        defer { try? FileManager.default.removeItem(at: base) }
        let model = brokenModel(base, attempts)
        model.download()
        await waitUntil { isFailed(model) }
        #expect(isFailed(model))
        // Nothing damaged is left for Retry to pick up again.
        #expect(!model.isDownloaded && !model.hasFilesOnDisk)
        #expect(!FileManager.default.fileExists(atPath: WhisperModelManager.downloadCacheFolder(.fast, in: base).path))
        model.download()
        await waitUntil { attempts.count == 2 && isFailed(model) }
        #expect(attempts.count == 2 && attempts.weightsCount == 2)
    }

    @Test func removingAFailedModelIsRememberedUntilTheNextDownload() async {
        let (base, attempts) = (base(), Attempts())
        defer { try? FileManager.default.removeItem(at: base) }
        let model = brokenModel(base, attempts)
        var saved: [Bool] = []
        model.onRemovedByUserChange = { saved.append($0) }
        model.download()
        await waitUntil { isFailed(model) }
        await model.remove()
        #expect(model.status == .notDownloaded && !model.hasFilesOnDisk)
        #expect(saved == [true])
        // Dictation doesn't bring it back; the user can.
        model.downloadIfWanted()
        #expect(model.status == .notDownloaded)
        #expect(attempts.count == 1)
        model.download()
        #expect(saved == [true, false])
        await waitUntil { isFailed(model) }

        let relaunched = brokenModel(base, attempts, removedByUser: true)
        relaunched.downloadIfWanted()
        #expect(attempts.count == 2)
    }

    @Test func switchingModelsDuringARemovalKeepsTheNewOnesStatus() async throws {
        let base = base()
        defer { try? FileManager.default.removeItem(at: base) }
        let model = brokenModel(base, Attempts())
        let other = WhisperModelManager.modelFolder(.accurate, in: base)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try Data().write(to: other.appending(path: ".pinpoint-complete"))
        let removal = Task { await model.remove() }
        await waitUntil { model.isRemoving }
        model.select(.accurate)
        await removal.value
        #expect(model.variant == .accurate)
        #expect(model.status != .notDownloaded)
    }
}
