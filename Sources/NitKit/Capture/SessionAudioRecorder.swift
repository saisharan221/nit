import AVFoundation
import Speech

/// Records what is said during a session, straight to disk. Nothing is transcribed until the session ends, and no sound
/// is taken in while muted: the audio engine is gone and macOS shows no microphone in use.
@MainActor
public final class SessionAudioRecorder: VoiceRecording {
    @Published public private(set) var isRecording = false
    public private(set) var isContinuous = false
    @Published public private(set) var errorMessage: String?
    public let levelMeter = AudioLevelMeter()

    /// The live session's narration. Nil outside a session.
    private var writer: AudioClipWriter?
    private var engine: AVAudioEngine?
    private var engineObservation: MainActorCleanup?
    private var ownership = RecordingOwnership()
    /// Bumped by `start()` and `stop()`, so a start that was waiting on a permission prompt can tell it was superseded.
    private var attempt = 0
    private var recordingStartedAt = Date.distantPast

    public init() {}

    /// Call when a session starts.
    func beginSession(writingTo url: @escaping @Sendable (_ number: Int) -> URL) {
        writer = AudioClipWriter(url: url, onFailure: Self.onMain { [weak self] generation in
            // Not about a microphone that is off by now.
            guard let self, isRecording, writer?.isOpen(generation) == true else { return }
            stop()
            errorMessage = "Your voice couldn’t be saved, so the microphone is off. Check that your disk has space."
        })
    }

    /// Stops recording at once, and hands over everything the session recorded as soon as it is on disk, and whether
    /// some of it never got there.
    func endSession() async -> (clips: [AudioClip], isMissingAudio: Bool) {
        stop()
        // The next session may start before this one is on disk.
        guard let ended = writer.take() else { return ([], false) }
        return (await ended.finish(), await ended.lostAudio())
    }

    /// Asks for the microphone on first use. On failure, sets `errorMessage` and throws the same error.
    @discardableResult
    public func start(continuous: Bool) async throws -> UUID {
        if isRecording { return ownership.current ?? ownership.begin() }
        let token = ownership.begin()
        attempt += 1
        let current = attempt
        errorMessage = nil
        do {
            try await VoicePermissions.requestMicrophone()
            // Without a writer the session ended while macOS was asking.
            guard current == attempt, let writer else { return token }
            try startEngine(feeding: writer)
            beginClip(continuous: continuous)
        } catch {
            guard current == attempt else { return token }
            ownership.end()
            releaseAudio()
            errorMessage = error.localizedDescription
            throw error
        }
        return token
    }

    public func stop(token: UUID?) {
        guard ownership.allowsStop(by: token) else { return }
        ownership.end()
        attempt += 1
        guard isRecording else { return }
        releaseAudio()
        isRecording = false
        isContinuous = false
        levelMeter.reset()
    }

    /// The microphone is running; what it hears next opens a new clip.
    func beginClip(continuous: Bool) {
        writer?.open()
        recordingStartedAt = Date()
        isContinuous = continuous
        isRecording = true
    }

    /// Writes audio that is already in Whisper's format, as the microphone tap does.
    func append(_ buffer: AVAudioPCMBuffer, startingAt start: Date) {
        writer?.append(buffer, startingAt: start)
    }

    // MARK: Engine

    private func startEngine(feeding writer: AudioClipWriter) throws {
        // A new engine each time: a reused one keeps the format of a microphone that may since have been unplugged.
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw NitError.voiceUnavailable("no microphone was found.")
        }
        let current = attempt
        let sink = AudioTapSink(
            inputFormat: format,
            writer: writer,
            // Before the engine runs, so its first buffer isn't lost.
            generation: writer.open(),
            onLevel: Self.onMain { [weak self] level in
                guard let self, attempt == current, isRecording else { return }
                levelMeter.receive(level)
            }
        )
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(feeding: sink))
        self.engine = engine
        engine.prepare()
        do { try engine.start() } catch {
            throw NitError.voiceUnavailable("the microphone couldn't be started.")
        }
        observeInterruptions(of: engine)
    }

    /// The engine stops itself when the audio device changes, e.g. when headphones disconnect. Tearing an engine
    /// down while it is still delivering this notification can deadlock, so the stop happens on a later turn.
    private func observeInterruptions(of engine: AVAudioEngine) {
        let id = ObjectIdentifier(engine)
        nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, let engine = self.engine, ObjectIdentifier(engine) == id, self.isRecording, !engine.isRunning
                else { return }
                let narrates = self.isContinuous
                let ranBriefly = Date().timeIntervalSince(self.recordingStartedAt) < 1
                self.stop()
                // Narration outlives a headset being plugged in, unless the new microphone keeps dropping out.
                if narrates, !ranBriefly {
                    _ = try? await self.start(continuous: true)
                } else {
                    self.errorMessage = "The microphone changed. Turn it on again to keep talking."
                }
            }
        }
        engineObservation = MainActorCleanup { NotificationCenter.default.removeObserver(observer) }
    }

    private func releaseAudio() {
        engineObservation = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        writer?.close()
    }

    // Built outside the main actor because audio frameworks call these on their own threads, where a main-actor
    // closure would trap.

    private nonisolated static func tap(feeding sink: AudioTapSink) -> AVAudioNodeTapBlock {
        { buffer, time in sink.receive(buffer, at: time) }
    }

    private nonisolated static func onMain<Value: Sendable>(
        _ deliver: @escaping @MainActor @Sendable (Value) -> Void
    ) -> @Sendable (Value) -> Void {
        { value in DispatchQueue.main.async { deliver(value) } }
    }
}

/// Whose recording is running. A caller stops only the recording its token names, so a late dismissal can't cut off
/// a newer one.
struct RecordingOwnership {
    private(set) var current: UUID?

    mutating func begin() -> UUID {
        let token = UUID()
        current = token
        return token
    }

    /// Nil is an explicit "stop whatever is recording", e.g. the user pressing the mic button.
    func allowsStop(by token: UUID?) -> Bool {
        token == nil || token == current
    }

    mutating func end() {
        current = nil
    }
}

/// Asks for what narration needs. Recording takes only the microphone; Speech Recognition is for `AppleSpeech`.
enum VoicePermissions {
    static func requestMicrophone() async throws {
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            try requireUsageDescription("NSMicrophoneUsageDescription")
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw NitError.permissionDenied(.microphone)
        }
    }

    static func requestSpeechRecognition() async throws {
        if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
            try requireUsageDescription("NSSpeechRecognitionUsageDescription")
            await withCheckedContinuation { continuation in
                SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
            }
        }
        guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
            throw NitError.permissionDenied(.speechRecognition)
        }
    }

    /// macOS kills a process that asks for these permissions without the matching Info.plist text.
    private static func requireUsageDescription(_ key: String) throws {
        guard Bundle.main.object(forInfoDictionaryKey: key) != nil else {
            throw NitError.voiceUnavailable("run Renn from its app bundle to use the microphone.")
        }
    }
}
