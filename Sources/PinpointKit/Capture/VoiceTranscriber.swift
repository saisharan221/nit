import AVFoundation
import Speech

/// Dictation that never leaves this Mac. Local Whisper transcribes once its model is ready; until then Apple's
/// recognizer does, strictly on-device (a language without an on-device model is refused rather than sent to Apple).
///
/// Every recording keeps going through silences, pauses and recognizer time limits until it is stopped, and keeps
/// only the latest words. `transcript` can still receive its last words shortly after `stop()`.
@MainActor
public final class VoiceTranscriber: VoiceTranscribing {
    @Published public private(set) var isRecording = false
    public private(set) var isContinuous = false
    @Published public private(set) var transcript = ""
    @Published public private(set) var errorMessage: String?
    /// The current recording is transcribed by local Whisper rather than Apple's recognizer.
    @Published public private(set) var usesLocalWhisper = false
    public let levelMeter = AudioLevelMeter()
    public let localModel: WhisperModelManager?

    private var engine: AVAudioEngine?
    private var sink: AudioTapSink?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    /// Kept after `stop()` until it has read the last words.
    private var whisper: WhisperLiveTranscription?
    private var engineObservation: MainActorCleanup?
    private var dictation = DictationBuffer()
    private var ownership = RecordingOwnership()

    /// Bumped by `start()` and `stop()`, so a start that was waiting on a permission prompt can tell it was superseded.
    private var attempt = 0
    /// The attempt whose recognizer results may update `transcript`.
    private var activeAttempt = 0
    /// Bumped only by `start()`: the last words Whisper reads after `stop()` still belong to that recording.
    private var recording = 0
    private var recognitionStartedAt = Date.distantPast
    private var quickFailures = 0

    /// About four minutes of nonstop speech, more than one pin ever needs.
    private static let wordLimit = 600
    private static let maxQuickFailures = 3
    private static let tailTimeout: Duration = .seconds(2)
    nonisolated static let onDeviceUnavailable = "On-device speech recognition isn't available for this language in macOS Settings."
    static let contextualStrings = [
        "Videntic", "Sira", "Pinpoint", "GitHub", "Linear", "T3", "MCP", "API", "modal", "dropdown", "sidebar",
        "localhost", "staging",
    ]

    /// - Parameter localModel: Transcribes with local Whisper whenever its model is loaded. Nil uses only Apple's
    ///   recognizer.
    public init(localModel: WhisperModelManager? = nil) {
        self.localModel = localModel
    }

    /// Asks for permission on first use. On failure, sets `errorMessage` and throws the same error.
    @discardableResult
    public func start() async throws -> UUID {
        try await start(continuous: false)
    }

    /// - Parameter continuous: Live narration from the HUD, which outlives any single pin.
    @discardableResult
    public func start(continuous: Bool) async throws -> UUID {
        if isRecording { return ownership.current ?? ownership.begin() }
        let token = ownership.begin()
        attempt += 1
        recording += 1
        let current = attempt
        task?.cancel()
        task = nil
        whisper?.cancel()
        whisper = nil
        errorMessage = nil
        transcript = ""
        dictation = DictationBuffer(wordLimit: Self.wordLimit)
        quickFailures = 0
        let runner = localModel?.runner
        // The first dictation fetches the model; Apple's recognizer covers until it is ready.
        if runner == nil { localModel?.downloadIfWanted() }
        do {
            try await Self.requestPermissions(speech: runner == nil)
            guard current == attempt else { return token }
            try beginRecording(attempt: current, continuous: continuous, whisper: runner)
        } catch {
            guard current == attempt else { return token }
            ownership.end()
            releaseAudio()
            task?.cancel()
            task = nil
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
        isRecording = false
        isContinuous = false
        releaseAudio()
        levelMeter.reset()
        if let whisper {
            Task { [weak self] in
                await whisper.finish(timeout: Self.tailTimeout)
                if self?.whisper === whisper { self?.whisper = nil }
            }
        } else {
            // Not `cancel()`, which would discard the last words.
            task?.finish()
        }
    }

    /// Whisper decodes about once a second; this reads what was said since, for a pin about to be saved.
    public func finishPendingSpeech() async {
        await whisper?.flush(timeout: Self.tailTimeout)
    }

    public func recentTranscript(within seconds: TimeInterval) -> String {
        dictation.text(since: Date().addingTimeInterval(-seconds))
    }

    public func clearTranscript() {
        if let whisper {
            whisper.clear()
            dictation.endUtterance()
        }
        dictation.clear()
        transcript = ""
    }

    // MARK: Permissions

    /// Whisper needs only the microphone; Apple's recognizer also needs Speech Recognition.
    private nonisolated static func requestPermissions(speech: Bool) async throws {
        if speech {
            if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                try requireUsageDescription("NSSpeechRecognitionUsageDescription")
                await withCheckedContinuation { continuation in
                    SFSpeechRecognizer.requestAuthorization { _ in continuation.resume() }
                }
            }
            guard SFSpeechRecognizer.authorizationStatus() == .authorized else {
                throw PinpointError.permissionDenied(.speechRecognition)
            }
        }
        if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
            try requireUsageDescription("NSMicrophoneUsageDescription")
            _ = await AVCaptureDevice.requestAccess(for: .audio)
        }
        guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
            throw PinpointError.permissionDenied(.microphone)
        }
    }

    /// macOS kills a process that asks for these permissions without the matching Info.plist text.
    private nonisolated static func requireUsageDescription(_ key: String) throws {
        guard Bundle.main.object(forInfoDictionaryKey: key) != nil else {
            throw PinpointError.voiceUnavailable("run Pinpoint from its app bundle to use the microphone.")
        }
    }

    // MARK: Recording

    private func beginRecording(attempt: Int, continuous: Bool, whisper runner: WhisperRunner?) throws {
        let recognizer = runner == nil ? try Self.onDeviceRecognizer() : nil

        // A new engine each time: a reused one keeps the format of a microphone that may since have been unplugged.
        let engine = AVAudioEngine()
        let format = engine.inputNode.outputFormat(forBus: 0)
        guard format.sampleRate > 0, format.channelCount > 0 else {
            throw PinpointError.voiceUnavailable("no microphone was found.")
        }
        let id = recording
        let store = AudioBufferStore()
        let sink = AudioTapSink(inputFormat: format, store: store, onLevel: Self.levelHandler { [weak self] level in
            guard let self, self.recording == id, self.isRecording else { return }
            self.levelMeter.receive(level)
        })
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: format, block: Self.tap(feeding: sink))
        self.engine = engine
        self.sink = sink

        engine.prepare()
        do { try engine.start() } catch {
            throw PinpointError.voiceUnavailable("the microphone couldn't be started.")
        }
        observeInterruptions(of: engine)

        isContinuous = continuous
        isRecording = true
        usesLocalWhisper = runner != nil
        if let runner {
            activeAttempt = attempt
            let live = WhisperLiveTranscription(store: store, runner: runner) { [weak self] update in
                guard let self, self.recording == id else { return }
                self.apply(update)
            }
            whisper = live
            live.start()
        } else if let recognizer {
            self.recognizer = recognizer
            recognize(connectRequest(), with: recognizer, attempt: attempt)
        }
    }

    private nonisolated static func onDeviceRecognizer() throws -> SFSpeechRecognizer {
        guard let recognizer = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable
        else { throw PinpointError.voiceUnavailable("speech recognition isn't available right now.") }
        guard recognizer.supportsOnDeviceRecognition else {
            throw PinpointError.voiceUnavailable(Self.onDeviceUnavailable)
        }
        return recognizer
    }

    private func apply(_ update: WhisperLiveTranscription.Update) {
        switch update {
        case .open(let text):
            dictation.replaceUtterance(text)
        case .committed(let text):
            dictation.replaceUtterance(text)
            dictation.endUtterance()
        }
        transcript = dictation.text
    }

    /// Routes the microphone into a new request, replacing the previous one.
    private func connectRequest() -> SFSpeechAudioBufferRecognitionRequest {
        let request = SFSpeechAudioBufferRecognitionRequest()
        request.shouldReportPartialResults = true
        request.addsPunctuation = true
        request.taskHint = .dictation
        request.requiresOnDeviceRecognition = true
        request.contextualStrings = Self.contextualStrings
        sink?.route(to: request)
        self.request?.endAudio()
        self.request = request
        return request
    }

    private func recognize(
        _ request: SFSpeechAudioBufferRecognitionRequest,
        with recognizer: SFSpeechRecognizer,
        attempt: Int
    ) {
        activeAttempt = attempt
        recognitionStartedAt = Date()
        task = recognizer.recognitionTask(with: request, resultHandler: Self.resultHandler { [weak self] update in
            self?.handle(update, attempt: attempt)
        })
    }

    /// Apple's recognizer gives up after a pause or its own time limit. Recording carries on with a new task on the
    /// same microphone, unless tasks keep dying right away. Returns whether it did.
    private func continueRecognition() -> Bool {
        guard isRecording, sink != nil, let recognizer else { return false }
        quickFailures = Date().timeIntervalSince(recognitionStartedAt) < 1 ? quickFailures + 1 : 0
        guard quickFailures < Self.maxQuickFailures else { return false }
        attempt += 1
        dictation.endUtterance()
        recognize(connectRequest(), with: recognizer, attempt: attempt)
        return true
    }

    /// The engine stops itself when the audio device changes, e.g. when headphones disconnect.
    private func observeInterruptions(of engine: AVAudioEngine) {
        nonisolated(unsafe) let observer = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.isRecording, self.engine?.isRunning != true else { return }
                self.stop()
                self.errorMessage = "The microphone changed. Start dictation again."
            }
        }
        engineObservation = MainActorCleanup { NotificationCenter.default.removeObserver(observer) }
    }

    private func releaseAudio() {
        engineObservation = nil
        engine?.inputNode.removeTap(onBus: 0)
        engine?.stop()
        engine = nil
        sink?.route(to: nil)
        sink = nil
        request?.endAudio()
        request = nil
    }

    // MARK: Results

    private enum Update: Sendable {
        case text(String, endsUtterance: Bool, isFinal: Bool)
        case failed(String)
    }

    private func handle(_ update: Update, attempt: Int) {
        guard attempt == activeAttempt, task != nil else { return }
        switch update {
        case .text(let text, let endsUtterance, let isFinal):
            dictation.update(text, endsUtterance: endsUtterance)
            transcript = dictation.text
            if isFinal, !continueRecognition() { finishTask() }
        case .failed(let message):
            if continueRecognition() { return }
            // Stopping in silence also reports an error, which isn't worth showing.
            if isRecording { errorMessage = "Dictation stopped: \(message)" }
            finishTask()
        }
    }

    private func finishTask() {
        stop()
        task = nil
        recognizer = nil
    }

    // Built outside the main actor because audio and speech frameworks call these on their own threads, where a
    // main-actor closure would trap.

    private nonisolated static func tap(feeding sink: AudioTapSink) -> AVAudioNodeTapBlock {
        { buffer, _ in sink.receive(buffer) }
    }

    private nonisolated static func levelHandler(
        _ deliver: @escaping @MainActor @Sendable (Float) -> Void
    ) -> @Sendable (Float) -> Void {
        { level in DispatchQueue.main.async { deliver(level) } }
    }

    private nonisolated static func resultHandler(
        _ deliver: @escaping @MainActor @Sendable (Update) -> Void
    ) -> (SFSpeechRecognitionResult?, (any Error)?) -> Void {
        { result, error in
            let update: Update
            if let result {
                update = .text(
                    result.bestTranscription.formattedString,
                    endsUtterance: result.speechRecognitionMetadata != nil,
                    isFinal: result.isFinal
                )
            } else if let error {
                update = .failed(error.localizedDescription)
            } else {
                return
            }
            DispatchQueue.main.async { deliver(update) }
        }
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

/// Joins utterances into one transcript. After a pause, the recognizer can restart its running text from scratch,
/// which would otherwise erase everything said before it.
struct DictationBuffer {
    private struct Word {
        let text: Substring
        let heardAt: Date
    }

    /// Oldest words beyond this are dropped. Nil keeps everything.
    let wordLimit: Int?
    private var committed: [Word] = []
    private var utterance: [Word] = []
    /// Leading words of the current utterance hidden by `clear()`; the recognizer keeps repeating them.
    private var clearedWords = 0
    private var utteranceEnded = false

    init(wordLimit: Int? = nil) {
        self.wordLimit = wordLimit
    }

    var text: String { Self.joined(words) }

    func text(since date: Date) -> String {
        Self.joined(words.drop { $0.heardAt < date })
    }

    private var words: [Word] {
        let all = committed + utterance.dropFirst(clearedWords)
        return wordLimit.map { all.suffix($0) } ?? all
    }

    mutating func update(_ newText: String, endsUtterance: Bool = false, at now: Date = Date()) {
        let newWords = newText.split(whereSeparator: \.isWhitespace)
        // Final results are sometimes empty; keep what was heard.
        guard let opening = newWords.first else { return }
        let sameOpening = Self.letters(opening) == Self.letters(utterance.first?.text ?? "")
        let shrank = newWords.count * 2 < utterance.count
        if utteranceEnded ? (shrank || !sameOpening) : (shrank && !sameOpening) { endUtterance() }
        // Partial results reword what is already there, so a word keeps the time its position was first heard.
        utterance = newWords.enumerated().map { index, word in
            Word(text: word, heardAt: index < utterance.count ? utterance[index].heardAt : now)
        }
        utteranceEnded = endsUtterance
    }

    /// Replaces the current utterance outright, for a recognizer that re-reads it from the start every time.
    mutating func replaceUtterance(_ newText: String, at now: Date = Date()) {
        let newWords = newText.split(whereSeparator: \.isWhitespace)
        utterance = newWords.enumerated().map { index, word in
            Word(text: word, heardAt: index < utterance.count ? utterance[index].heardAt : now)
        }
        utteranceEnded = false
    }

    /// Whatever comes next starts a new utterance.
    mutating func endUtterance() {
        committed = words
        utterance = []
        clearedWords = 0
        utteranceEnded = false
    }

    mutating func clear() {
        committed = []
        clearedWords = utterance.count
    }

    private static func joined(_ words: some Sequence<Word>) -> String {
        words.map(\.text).joined(separator: " ")
    }

    private static func letters(_ word: Substring) -> String {
        word.lowercased().filter(\.isLetter)
    }
}
