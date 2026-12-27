import AVFoundation
import Foundation
import Testing
@testable import PinpointKit

// MARK: - Fakes

/// Records what the overlay asks of the microphone.
@MainActor
private final class FakeVoice: VoiceRecording {
    @Published var isRecording = false
    var isContinuous = false
    @Published var errorMessage: String?
    let levelMeter = AudioLevelMeter()
    private(set) var startCount = 0
    private(set) var stopRequests: [UUID?] = []
    private var current: UUID?

    func start(continuous: Bool) async throws -> UUID {
        if isRecording, let current { return current }
        startCount += 1
        let token = UUID()
        current = token
        isRecording = true
        isContinuous = continuous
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
}

private func tone(seconds: Double, amplitude: Float, sampleRate: Int = PCMResampler.sampleRate) -> [Float] {
    (0..<Int(seconds * Double(sampleRate))).map { amplitude * sin(Float($0) * 2 * .pi * 220 / Float(sampleRate)) }
}

// MARK: - Audio level

@Suite struct AudioCaptureTests {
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
        let silence = [Float](repeating: 0.0005, count: PCMResampler.sampleRate)
        let speech = tone(seconds: 0.2, amplitude: 0.1)
        #expect(!AudioLevel.containsSpeech(silence[...]))
        // One short word in a long pause still counts.
        #expect(AudioLevel.containsSpeech((silence + speech + silence)[...]))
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

    @Test func resamplesTheMicrophoneTo16kMono() async throws {
        let input = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 2))
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: input, frameCapacity: 4800))
        buffer.frameLength = 4800
        for channel in 0..<2 {
            for frame in 0..<4800 { buffer.floatChannelData![channel][frame] = 0.2 }
        }
        let folder = FileManager.default.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let writer = AudioClipWriter { folder.appending(path: "audio.tmp-\($0).wav") }
        let generation = writer.open()
        let levels = LevelLog()
        let sink = AudioTapSink(inputFormat: input, writer: writer, generation: generation, onLevel: { levels.append($0) })
        for index in 0..<10 {
            sink.receive(buffer, at: AVAudioTime(hostTime: mach_absolute_time() + AVAudioTime.hostTime(forSeconds: Double(index) / 10)))
        }

        // One second of audio, less the converter's filter delay of a few milliseconds.
        let clips = await writer.finish()
        #expect(clips.count == 1)
        #expect(try abs(clips[0].samples().count - 16_000) < 320)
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

}

// MARK: - Overlay auto-listen

@MainActor
@Suite struct OverlayAutoListenTests {
    @Test func stopsOnlyItsOwnRecordingWhenItCloses() async throws {
        let voice = FakeVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        try await listening.listen()
        // Asked again while it is already listening.
        try await listening.listen()
        #expect(voice.isRecording && !voice.isContinuous)
        #expect(voice.startCount == 1 && voice.stopRequests.isEmpty)
        let token = try #require(listening.token)

        listening.end()
        #expect(voice.stopRequests == [token])
        #expect(!voice.isRecording)
    }

    @Test func neverStopsNarrationFromTheHUD() async throws {
        let voice = FakeVoice()
        voice.narrate()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        listening.listenNow()
        try await listening.listen()
        listening.end()
        #expect(voice.startCount == 0)
        #expect(voice.isRecording && voice.isContinuous)
    }

    @Test func unmutingNarrationResumesItForTheRestOfTheSession() async {
        let voice = FakeVoice()
        voice.narrate()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        listening.toggle()
        #expect(!voice.isRecording)
        listening.toggle()
        while !voice.isRecording { await Task.yield() }
        listening.end()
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
        try await listening.listen()
        #expect(calls == [true, false])
    }

    @Test func closingDuringThePromptReleasesTheMicrophone() async throws {
        let voice = FakeVoice()
        let listening = OverlayVoiceSession(voice: voice, microphoneAllowed: { true }, willPrompt: { false })
        listening.end()
        try await listening.listen()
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

// MARK: - Whisper, end to end

/// Opt-in: set `PINPOINT_WHISPER_BASE` to a folder holding `models/…` as Pinpoint lays it out, and
/// `PINPOINT_WHISPER_AUDIO` to a speech recording longer than 30 seconds.
@MainActor
@Suite struct WhisperIntegrationTests {
    private nonisolated static let environment = ProcessInfo.processInfo.environment

    @Test(.enabled(if: environment["PINPOINT_WHISPER_BASE"] != nil && environment["PINPOINT_WHISPER_AUDIO"] != nil))
    func readsALongRecordingInOnePass() async throws {
        let base = URL(fileURLWithPath: try #require(Self.environment["PINPOINT_WHISPER_BASE"]))
        let clip = AudioClip(
            startedAt: Date(timeIntervalSince1970: 0), url: URL(fileURLWithPath: try #require(Self.environment["PINPOINT_WHISPER_AUDIO"]))
        )
        let model = WhisperModelManager(variant: .accurate, baseURL: base)
        let began = Date()
        let runner = try await model.loadedRunner()
        let loaded = Date()
        var speech: [TimedSpeech] = []
        var windows = try clip.windows()
        while let window = try windows.next() {
            speech += try await runner.transcribe(window.samples).map {
                TimedSpeech(start: window.start + $0.start, end: window.start + $0.end, text: $0.text)
            }
        }
        print("whisper: load \(loaded.timeIntervalSince(began)) s, read \(Date().timeIntervalSince(loaded)) s")
        for line in speech { print("whisper: [\(line.start)–\(line.end)] \(line.text)") }
        #expect(speech.contains { $0.start > 30 })
        #expect(zip(speech, speech.dropFirst()).allSatisfy { $0.start <= $1.start })
        #expect(speech.allSatisfy { !$0.text.isEmpty || $0.end >= $0.start })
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
