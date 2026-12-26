import AVFoundation
import Foundation
import Testing
@testable import PinpointKit

// MARK: - Fakes

/// Records what the overlay asks of the microphone.
@MainActor
private final class FakeVoice: VoiceTranscribing {
    @Published var isRecording = false
    var isContinuous = false
    @Published var transcript = ""
    @Published var errorMessage: String?
    let levelMeter = AudioLevelMeter()
    var localModel: WhisperModelManager? { nil }
    private(set) var startCount = 0
    private(set) var stopRequests: [UUID?] = []
    private var current: UUID?

    func start() async throws -> UUID {
        if isRecording, let current { return current }
        startCount += 1
        let token = UUID()
        current = token
        isRecording = true
        return token
    }

    func narrate() {
        current = UUID()
        isRecording = true
        isContinuous = true
    }

    func stop(token: UUID?) {
        stopRequests.append(token)
        guard token == nil || token == current else { return }
        current = nil
        isRecording = false
        isContinuous = false
    }

    func finishPendingSpeech() async {}
    func recentTranscript(within seconds: TimeInterval) -> String { transcript }
    func clearTranscript() { transcript = "" }
    func discardTranscript() { transcript = "" }
}

private func tone(seconds: Double, amplitude: Float, sampleRate: Int = AudioBufferStore.sampleRate) -> [Float] {
    (0..<Int(seconds * Double(sampleRate))).map { amplitude * sin(Float($0) * 2 * .pi * 220 / Float(sampleRate)) }
}

// MARK: - Audio buffer and level

@Suite struct AudioCaptureTests {
    @Test func keepsTheNewestTwoMinutesWithStableIndices() {
        let store = AudioBufferStore(maxSeconds: 2)
        let second = AudioBufferStore.sampleRate
        store.append([Float](repeating: 0.1, count: second * 2))
        store.append([Float](repeating: 0.2, count: second * 2))

        #expect(store.endIndex == second * 4)
        #expect(store.startIndex == second * 2)
        // Asking for audio that was dropped starts at the oldest sample still kept.
        let (start, samples) = store.samples(from: 0)
        #expect(start == second * 2)
        #expect(samples.count == second * 2)
        #expect(samples.allSatisfy { $0 == 0.2 })
        #expect(store.samples(from: second * 3, to: second * 3 + 10).samples.count == 10)
    }

    @Test func twoMinutesStayUnderEightMegabytes() {
        let store = AudioBufferStore()
        #expect(store.capacity * MemoryLayout<Float>.size < 8_000_000)
    }

    @Test func levelFollowsLoudnessOnADecibelScale() {
        #expect(AudioLevel.normalized(rms: 0) == 0)
        #expect(AudioLevel.normalized(rms: 0.0005) == 0)
        #expect(AudioLevel.normalized(rms: 1) == 1)
        let quiet = AudioLevel.normalized(rms: 0.01)
        let loud = AudioLevel.normalized(rms: 0.1)
        #expect(quiet > 0 && quiet < loud && loud < 1)
        #expect(abs(AudioLevel.rms(tone(seconds: 0.1, amplitude: 0.5)[...]) - 0.5 / Float(2).squareRoot()) < 0.01)
    }

    @Test func tellsSpeechFromSilence() {
        let silence = [Float](repeating: 0.0005, count: AudioBufferStore.sampleRate)
        let speech = tone(seconds: 0.2, amplitude: 0.1)
        #expect(!AudioLevel.containsSpeech(silence[...]))
        // One short word in a long pause still counts.
        #expect(AudioLevel.containsSpeech((silence + speech + silence)[...]))
        #expect(AudioLevel.endsInSilence(speech + silence, seconds: 0.9))
        #expect(!AudioLevel.endsInSilence(silence + speech, seconds: 0.9))
    }

    @MainActor
    @Test func meterRisesFastAndSettlesToZero() {
        let meter = AudioLevelMeter()
        meter.receive(1)
        #expect(meter.level > 0.6)
        for _ in 0..<40 { meter.receive(0) }
        #expect(meter.level == 0)
        meter.receive(0.8)
        meter.reset()
        #expect(meter.level == 0)
    }

    @Test func resamplesTheMicrophoneTo16kMono() throws {
        let input = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4800))
        buffer.frameLength = 4800
        for channel in 0..<2 {
            for frame in 0..<4800 { buffer.floatChannelData![channel][frame] = 0.2 }
        }
        let store = AudioBufferStore()
        let levels = LevelLog()
        let sink = AudioTapSink(inputFormat: input, store: store) { levels.append($0) }
        for _ in 0..<10 { sink.receive(buffer) }

        // One second of audio, less the converter's filter delay of a few milliseconds.
        #expect(abs(store.endIndex - 16_000) < 320)
        // Ten buffers in a burst are reported once, not ten times.
        #expect(levels.values.count == 1)
        #expect((levels.values.first ?? 0) > 0.5)
    }
}

private final class LevelLog: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [Float] = []
    var values: [Float] { lock.withLock { stored } }
    func append(_ value: Float) { lock.withLock { stored.append(value) } }
}

// MARK: - Whisper text

@Suite struct WhisperTextTests {
    @Test func dropsSilenceMarkersAndHallucinations() {
        #expect(WhisperTextFilter.clean("[BLANK_AUDIO]", hadSpeech: false).isEmpty)
        #expect(WhisperTextFilter.clean(" (silence) ", hadSpeech: false).isEmpty)
        #expect(WhisperTextFilter.clean("♪ [MUSIC] ♪", hadSpeech: true).isEmpty)
        #expect(WhisperTextFilter.clean("Thank you.", hadSpeech: false).isEmpty)
        // Said out loud, it stays.
        #expect(WhisperTextFilter.clean("Thank you.", hadSpeech: true) == "Thank you.")
        #expect(WhisperTextFilter.clean(" The modal  [BLANK_AUDIO] is broken. ", hadSpeech: true) == "The modal is broken.")
        // The vocabulary prompt echoed back on its own is not speech.
        #expect(WhisperTextFilter.clean(WhisperRunner.vocabulary, hadSpeech: true).isEmpty)
    }

    @Test func commitsAtAPause() {
        let decode = WhisperDecode(segments: [.init(start: 0, text: " The sidebar is broken.")])
        let plan = LiveSegmentPlanner.plan(decode, hadSpeech: true, start: 1000, end: 33_000, endsInPause: true)
        #expect(plan == .init(committed: "The sidebar is broken.", open: "", nextStart: 33_000))
    }

    @Test func keepsShortSpeechOpen() {
        let decode = WhisperDecode(segments: [.init(start: 0, text: " The sidebar")])
        let plan = LiveSegmentPlanner.plan(decode, hadSpeech: true, start: 0, end: 32_000, endsInPause: false)
        #expect(plan == .init(committed: nil, open: "The sidebar", nextStart: 0))
    }

    @Test func splitsALongSegmentBeforeItsLastSentence() {
        let rate = AudioBufferStore.sampleRate
        let decode = WhisperDecode(segments: [
            .init(start: 0, text: " First point."),
            .init(start: 9, text: " Second point."),
            .init(start: 18.5, text: " And then"),
        ])
        let plan = LiveSegmentPlanner.plan(decode, hadSpeech: true, start: rate, end: rate * 22, endsInPause: false)
        #expect(plan.committed == "First point. Second point.")
        #expect(plan.open == "And then")
        #expect(plan.nextStart == rate + Int(18.5 * Double(rate)))
    }

    @Test func revisedTextReplacesRatherThanRepeats() {
        var buffer = DictationBuffer()
        buffer.replaceUtterance("The side")
        buffer.replaceUtterance("The sidebar is")
        #expect(buffer.text == "The sidebar is")
        // Whisper may reword the start of a segment; nothing is duplicated.
        buffer.replaceUtterance("This sidebar is broken")
        #expect(buffer.text == "This sidebar is broken")
        buffer.endUtterance()
        buffer.replaceUtterance("On staging")
        #expect(buffer.text == "This sidebar is broken On staging")
        buffer.endUtterance()
        buffer.clear()
        #expect(buffer.text.isEmpty)
    }
}

// MARK: - Overlay auto-listen

@MainActor
@Suite struct OverlayAutoListenTests {
    private func drag(_ selection: SelectionModel, from start: CGPoint, to end: CGPoint) {
        selection.began(at: start)
        selection.moved(to: CGPoint(x: (start.x + end.x) / 2, y: (start.y + end.y) / 2))
        selection.ended(at: end)
    }

    @Test func dictationKeepsRunningAcrossBoxDrags() async throws {
        let voice = FakeVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        let selection = SelectionModel(bounds: CGSize(width: 1000, height: 800))

        let token = try await listening.listen()
        #expect(voice.isRecording && voice.startCount == 1)
        voice.transcript = "The sidebar"

        drag(selection, from: CGPoint(x: 10, y: 10), to: CGPoint(x: 200, y: 120))
        #expect(selection.isComposing)
        // The composer asks to listen again for #2; the running recording carries on.
        _ = try await listening.listen()
        drag(selection, from: CGPoint(x: 300, y: 300), to: CGPoint(x: 500, y: 420))

        #expect(selection.rects.count == 2)
        #expect(voice.isRecording)
        #expect(voice.startCount == 1)
        #expect(voice.stopRequests.isEmpty)
        #expect(voice.transcript == "The sidebar")

        listening.end()
        #expect(voice.stopRequests == [token])
        #expect(!voice.isRecording)
    }

    @Test func neverStopsNarrationFromTheHUD() async throws {
        let voice = FakeVoice()
        voice.narrate()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        listening.listenNow()
        _ = try await listening.listen()
        listening.stopOwn()
        listening.end()
        #expect(voice.startCount == 0)
        #expect(voice.isRecording && voice.isContinuous)
    }

    @Test func respectsARefusedMicrophone() async {
        let voice = FakeVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { false }, willPrompt: { false })
        listening.listenNow()
        await Task.yield()
        #expect(voice.startCount == 0)
    }

    @Test func makesRoomForAPermissionPromptAndRestores() async throws {
        let voice = FakeVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { true })
        var calls: [Bool] = []
        listening.makeRoomForPrompt = { calls.append($0) }
        _ = try await listening.listen()
        #expect(calls == [true, false])
    }

    @Test func closingDuringThePromptReleasesTheMicrophone() async throws {
        let voice = FakeVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        listening.end()
        _ = try await listening.listen()
        #expect(voice.startCount == 0)
    }

    @Test func autoListenIsOnByDefaultAndSurvivesOlderSettings() throws {
        let defaults = try #require(UserDefaults(suiteName: "pinpoint.tests.\(UUID().uuidString)"))
        // Saved by a version without the voice settings.
        defaults.set(["linearTeamKey": "ENG"], forKey: "pinpoint.settings")
        let settings = SettingsStore(defaults: defaults).load()
        #expect(settings.linearTeamKey == "ENG")
        #expect(settings.autoListenOnPin)
        #expect(settings.whisperModel == .accurate)
    }
}

// MARK: - Local model files

@MainActor
@Suite struct WhisperModelFileTests {
    @Test func keepsEverythingUnderPinpointModels() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let folder = WhisperModelManager.modelFolder(.accurate, in: base)
        #expect(folder.path.hasPrefix(base.appendingPathComponent("models").path))
        #expect(folder.lastPathComponent == "openai_whisper-small.en_217MB")
        #expect(WhisperModelManager.tokenizerFolder(.fast, in: base).path.hasSuffix("models/openai/whisper-base.en"))

        let model = WhisperModelManager(variant: .accurate, baseURL: base)
        #expect(model.status == .notDownloaded)
        // A half-finished download, without the completion marker, doesn't count.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        #expect(!model.isDownloaded)
        try Data().write(to: folder.appendingPathComponent(".pinpoint-complete"))
        #expect(model.isDownloaded)

        await model.remove()
        #expect(!FileManager.default.fileExists(atPath: folder.path))
        #expect(model.status == .notDownloaded)
    }
}

// MARK: - Repro trail and browser URLs

@MainActor
@Suite struct ReproTrailCleanupTests {
    @Test func ignoresPermissionDialogs() {
        for bundleID in ["com.apple.UserNotificationCenter", "com.apple.coreservices.uiagent", "com.apple.SecurityAgent"] {
            #expect(!EventTracker.TrackedApp.isTracked(pid: 4242, bundleID: bundleID))
        }
        #expect(EventTracker.TrackedApp.isTracked(pid: 4242, bundleID: "com.mirror-browser"))
        #expect(!EventTracker.TrackedApp.isTracked(pid: ProcessInfo.processInfo.processIdentifier, bundleID: "x"))
    }

    @Test func dropsGiantContainerLabels() {
        let header = "Skip to content Navigation Menu Toggle navigation Sign in Product GitHub Copilot Write better code"
        #expect(ElementInspector.safeLabel(role: "AXGroup", subrole: nil, labels: [header]) == nil)
        #expect(ElementInspector.safeLabel(role: "AXWebArea", subrole: nil, labels: [header]) == nil)
        #expect(ElementInspector.safeLabel(role: "AXButton", subrole: nil, labels: [String(repeating: "a", count: 150)]) == nil)
        // A short label further down the list still names it.
        #expect(ElementInspector.safeLabel(role: "AXGroup", subrole: nil, labels: [header, "Repository tabs"]) == "Repository tabs")
        #expect(ElementInspector.safeLabel(role: "AXButton", subrole: nil, labels: ["Code"]) == "Code")

        let tracker = EventTracker()
        let event = tracker.record(.click, appName: "Strawberry", elementRole: "AXGroup", elementTitle: nil)
        #expect(event.summary == "Clicked in Strawberry")
    }

    @Test func readsAddressBarTextAsAURL() {
        #expect(AccessibilityURLReader.addressURL(from: "github.com/argmaxinc/WhisperKit") == "https://github.com/argmaxinc/WhisperKit")
        #expect(AccessibilityURLReader.addressURL(from: "localhost:3000/app") == "http://localhost:3000/app")
        #expect(AccessibilityURLReader.addressURL(from: "https://staging.videntic.com/a?b=1") == "https://staging.videntic.com/a?b=1")
        // What someone is typing to search isn't a page address.
        #expect(AccessibilityURLReader.addressURL(from: "how to fix modal") == nil)
        #expect(AccessibilityURLReader.addressURL(from: "Search or enter address") == nil)
        #expect(AccessibilityURLReader.addressURL(from: "notes") == nil)
        #expect(AccessibilityURLReader.addressURL(from: "") == nil)
    }

    @Test func accessibilityURLsAreSanitized() throws {
        let raw = try #require(AccessibilityURLReader.addressURL(from: "app.videntic.com/cases?id=7&token=hunter2"))
        #expect(BrowserURLReader.sanitized(raw) == "https://app.videntic.com/cases?id=7")
        #expect(BrowserURLReader.isSupported(bundleID: "com.mirror-browser"))
        #expect(BrowserURLReader.isSupported(bundleID: "org.mozilla.firefox"))
    }
}

// MARK: - Live Whisper, end to end

/// Opt-in: set `PINPOINT_WHISPER_BASE` to a folder holding `models/…` as Pinpoint lays it out, and
/// `PINPOINT_WHISPER_AUDIO` to a 16 kHz speech recording.
@MainActor
@Suite struct LiveWhisperIntegrationTests {
    private nonisolated static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["PINPOINT_WHISPER_BASE"] != nil && environment["PINPOINT_WHISPER_AUDIO"] != nil))
    func streamsWordsWhileSpeakingAndKeepsTheLastOnes() async throws {
        let base = URL(fileURLWithPath: try #require(Self.environment["PINPOINT_WHISPER_BASE"]))
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: try #require(Self.environment["PINPOINT_WHISPER_AUDIO"])))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: AVAudioFrameCount(file.length)))
        try file.read(into: buffer)

        let model = WhisperModelManager(variant: .accurate, baseURL: base)
        model.prepare()
        let loadStart = Date()
        while !model.isReady, Date().timeIntervalSince(loadStart) < 120 {
            if case .failed(let message) = model.status { Issue.record("\(message)"); return }
            try await Task.sleep(for: .milliseconds(100))
        }
        let runner = try #require(model.runner)

        let store = AudioBufferStore()
        var dictation = DictationBuffer()
        var updates = 0
        let live = WhisperLiveTranscription(store: store, runner: runner) { update in
            updates += 1
            switch update {
            case .open(let text): dictation.replaceUtterance(text)
            case .committed(let text):
                dictation.replaceUtterance(text)
                dictation.endUtterance()
            }
        }
        live.start()

        // Played in at real time, 100 ms at a time, like the microphone tap.
        let sink = AudioTapSink(inputFormat: file.processingFormat, store: store) { _ in }
        let chunk = AVAudioFrameCount(file.processingFormat.sampleRate / 10)
        var heardWhileSpeaking = ""
        var offset: AVAudioFrameCount = 0
        while offset < buffer.frameLength {
            let length = min(chunk, buffer.frameLength - offset)
            let piece = try #require(AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: length))
            piece.frameLength = length
            for channel in 0..<Int(file.processingFormat.channelCount) {
                piece.floatChannelData![channel].update(from: buffer.floatChannelData![channel] + Int(offset), count: Int(length))
            }
            sink.receive(piece)
            offset += length
            try await Task.sleep(for: .milliseconds(100))
            if offset > buffer.frameLength / 2, heardWhileSpeaking.isEmpty { heardWhileSpeaking = dictation.text }
        }
        // Stop right after the last word: the tail decode must still catch it.
        let finishStart = Date()
        await live.finish(timeout: .seconds(2))
        let finishTime = Date().timeIntervalSince(finishStart)
        let text = dictation.text.lowercased()
        print("live whisper: load \(loadStart.distance(to: finishStart)) s, tail \(finishTime) s, \(updates) updates")
        print("live whisper mid-speech: \(heardWhileSpeaking)")
        print("live whisper final: \(dictation.text)")

        #expect(!heardWhileSpeaking.isEmpty)
        #expect(text.contains("sidebar"))
        #expect(text.contains("github"))
        #expect(text.contains("linear"))
        #expect(!text.contains("blank_audio"))
        #expect(finishTime < 2.5)
    }
}

/// Opt-in: set `PINPOINT_AX_BROWSER` to the bundle ID of a running browser with a web page open.
@Suite struct AccessibilityURLIntegrationTests {
    private static let browser = ProcessInfo.processInfo.environment["PINPOINT_AX_BROWSER"]

    @Test(.enabled(if: browser != nil))
    func readsTheOpenPageQuickly() async throws {
        let bundleID = try #require(Self.browser)
        let start = Date()
        let url = await BrowserURLReader().url(forBundleID: bundleID, fresh: true)
        let elapsed = Date().timeIntervalSince(start)
        print("ax url: \(url ?? "nil") in \(Int(elapsed * 1000)) ms")
        let page = try #require(url)
        #expect(page.hasPrefix("https://") || page.hasPrefix("http://"))
        #expect(elapsed < 0.4)
    }
}
