import AVFoundation
import Speech

/// Dictation that never leaves this Mac. Local Whisper transcribes once its model is ready; until then Apple's
/// recognizer does, strictly on-device (a language without an on-device model is refused rather than sent to Apple).
///
/// Every recording keeps going through silences, pauses and recognizer time limits until it is stopped. `transcript`
/// keeps only the latest words; `onSpeech` receives all of them, the last ones shortly after `stop()`.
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
    /// Receives everything said, one finished passage at a time. A recording keeps the receiver it started with, so
    /// its last words can't end up in a later session.
    var onSpeech: ((SpokenPassage) -> Void)?

    private var engine: AVAudioEngine?
    private var sink: AudioTapSink?
    private var request: SFSpeechAudioBufferRecognitionRequest?
    private var task: SFSpeechRecognitionTask?
    private var recognizer: SFSpeechRecognizer?
    /// Kept after `stop()` until it has read the last words.
    private var whisper: WhisperLiveTranscription?
    private var engineObservation: MainActorCleanup?
    private var dictation = DictationBuffer()
    private var receiver: ((SpokenPassage) -> Void)?
    /// Reads the last words of stopped recordings.
    private var tail: Task<Void, Never>?
    private var ownership = RecordingOwnership()
    /// Tells a stopped recording that Apple's recognizer has finished the words it already had.
    private let finalResult = FinalResultWaiter()

    /// Bumped by `start()` and `stop()`, so a start that was waiting on a permission prompt can tell it was superseded.
    private var attempt = 0
    /// The attempt whose recognizer results may update `transcript`.
    private var activeAttempt = 0
    /// Bumped only by `start()`: the last words Whisper reads after `stop()` still belong to that recording.
    private var recording = 0
    private var recordingStartedAt = Date.distantPast
    private var recognitionStartedAt = Date.distantPast
    /// Words that arrive after this were still said before it.
    private var stoppedAt: Date?
    private var quickFailures = 0

    /// About four minutes of nonstop speech, more than one pin ever needs.
    private static let wordLimit = 600
    private static let maxQuickFailures = 3
    /// How long to wait for the last words before going on without them.
    static let speechFlushTimeout: Duration = .milliseconds(1500)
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
    public func start(continuous: Bool) async throws -> UUID {
        if isRecording { return ownership.current ?? ownership.begin() }
        let token = ownership.begin()
        attempt += 1
        recording += 1
        let current = attempt
        // The previous recording's last words are still being read, and still reach its receiver.
        commitUtterance()
        task?.cancel()
        task = nil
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
        let stoppedAt = Date()
        self.stoppedAt = stoppedAt
        isRecording = false
        isContinuous = false
        releaseAudio()
        levelMeter.reset()
        let (previous, id) = (tail, recording)
        if let whisper {
            tail = Task { [weak self] in
                await previous?.value
                await whisper.finish(timeout: Self.speechFlushTimeout, stoppedAt: stoppedAt)
                if self?.whisper === whisper { self?.whisper = nil }
            }
        } else {
            // Not `cancel()`, which would discard the last words.
            task?.finish()
            tail = Task { [weak self, finalResult] in
                await previous?.value
                if self?.recording == id, self?.task != nil { await finalResult.wait(upTo: Self.speechFlushTimeout) {} }
                if self?.recording == id { self?.commitUtterance() }
            }
        }
    }

    /// Stops recording and waits, a moment at most, until the last words have reached `onSpeech`.
    func finishRecording() async {
        stop()
        await tail?.value
    }

    /// Whisper decodes about once a second; this reads what was said until now, and is done a moment later at most.
    /// Apple's recognizer is never that far behind while it records. A recording that was just stopped still has its
    /// last words coming.
    func settleSpeech(at moment: Date = Date()) -> Task<Void, Never> {
        guard isRecording else { return tail ?? Task {} }
        guard let reading = whisper?.settle(at: moment) else { return Task {} }
        return Task { _ = await reading.value(within: Self.speechFlushTimeout) }
    }

    /// What was heard after `start` and no later than `end`, from the latest words kept.
    func transcript(from start: Date, to end: Date) -> String {
        dictation.text(from: start, to: end)
    }

    /// Forgets everything heard so far, including words still being decoded, for a session that is thrown away.
    func discardTranscript() {
        whisper?.discard()
        dictation = DictationBuffer(wordLimit: Self.wordLimit)
        transcript = ""
        // Apple's recognizer delivers late words after a stop.
        task?.cancel()
        task = nil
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
        recordingStartedAt = Date()
        // Apple's recognizer reads the audio itself; only Whisper needs the samples kept.
        let store = runner == nil ? nil : AudioBufferStore()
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

        if let runner, let store {
            transcribe(store, with: runner, continuous: continuous)
        } else if let recognizer {
            receiver = onSpeech
            stoppedAt = nil
            isContinuous = continuous
            isRecording = true
            usesLocalWhisper = false
            self.recognizer = recognizer
            recognize(connectRequest(), with: recognizer, attempt: attempt)
        }
    }

    /// Starts reading what the microphone appends to `store`.
    func transcribe(_ store: AudioBufferStore, with runner: any WhisperTranscribing, continuous: Bool) {
        let id = recording
        receiver = onSpeech
        stoppedAt = nil
        isContinuous = continuous
        isRecording = true
        usesLocalWhisper = true
        activeAttempt = attempt
        let live = WhisperLiveTranscription(store: store, runner: runner) { [weak self] update in
            guard let self, self.recording == id else { return }
            // Final words went into the transcript in `onCommit`.
            if case .open(let text) = update { self.dictation.replaceUtterance(text, at: self.whisper?.heardUntil ?? Date()) }
            self.transcript = self.dictation.text
        }
        live.onCommit = { [weak self, weak live, receiver] text, start in
            let startedAt = store.date(of: start)
            let heard = self.flatMap { voice in
                voice.recording == id ? voice.dictation.commitUtterance(text, at: live?.heardUntil ?? Date()) : nil
            }
            // Once a newer recording has replaced the buffer, only when it began and ended is known.
            receiver?(SpokenPassage(startedAt: startedAt, text: text, heard: heard ?? [startedAt, live?.heardUntil ?? startedAt]))
        }
        whisper = live
        live.start()
    }

    /// Hands over what Apple's recognizer heard last. Whisper commits its own passages.
    private func commitUtterance() {
        guard !usesLocalWhisper else { return }
        dictation.endUtterance().map { receiver?($0) }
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
        commitUtterance()
        recognize(connectRequest(), with: recognizer, attempt: attempt)
        return true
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
                    self.errorMessage = "The microphone changed. Start dictation again."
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
            dictation.update(text, endsUtterance: endsUtterance, at: stoppedAt ?? Date()).map { receiver?($0) }
            transcript = dictation.text
            guard isFinal else { return }
            if !continueRecognition() { finishTask() }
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
        finalResult.resolve()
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

/// Something said without a longer pause, and when it began.
struct SpokenPassage: Equatable, Sendable {
    let startedAt: Date
    let text: String
    /// The times its words have in `DictationBuffer`, which decide the pins they belong to.
    let heard: [Date]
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

/// Waits for a recognizer's final result after its audio ends, up to a timeout, so the last words of a dictation
/// aren't cut off by saving too early.
@MainActor
final class FinalResultWaiter {
    private var waiters: [UUID: AsyncStream<Bool>.Continuation] = [:]

    var isWaiting: Bool { !waiters.isEmpty }

    /// Runs `endAudio`, then returns true once `resolve()` is called, or false after `timeout`.
    @discardableResult
    func wait(upTo timeout: Duration, after endAudio: () -> Void) async -> Bool {
        let id = UUID()
        let (result, continuation) = AsyncStream.makeStream(of: Bool.self)
        waiters[id] = continuation
        endAudio()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            continuation.yield(false)
            continuation.finish()
        }
        defer {
            timer.cancel()
            waiters[id] = nil
        }
        for await arrived in result { return arrived }
        return false
    }

    /// The final result arrived, or there won't be one.
    func resolve() {
        let pending = waiters.values
        waiters.removeAll()
        for waiter in pending {
            waiter.yield(true)
            waiter.finish()
        }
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
    private var utteranceEnded = false
    /// When words already heard, but not among the ones just committed, were heard. They open the next utterance.
    private var carriedTimes: [Date] = []

    init(wordLimit: Int? = nil) {
        self.wordLimit = wordLimit
    }

    var text: String { Self.joined(words) }

    /// Leaves out `start` itself, so windows that touch never share a word.
    func text(from start: Date, to end: Date = .distantFuture) -> String {
        Self.joined(words.filter { $0.heardAt > start && $0.heardAt <= end })
    }

    private var words: [Word] {
        let all = committed + utterance
        return wordLimit.map { all.suffix($0) } ?? all
    }

    /// Returns the previous utterance when this text starts a new one.
    @discardableResult
    mutating func update(_ newText: String, endsUtterance: Bool = false, at now: Date = Date()) -> SpokenPassage? {
        let newWords = newText.split(whereSeparator: \.isWhitespace)
        // Final results are sometimes empty; keep what was heard.
        guard let opening = newWords.first else { return nil }
        let sameOpening = Self.letters(opening) == Self.letters(utterance.first?.text ?? "")
        let shrank = newWords.count * 2 < utterance.count
        let startsOver = utteranceEnded ? (shrank || !sameOpening) : (shrank && !sameOpening)
        let finished = startsOver ? endUtterance() : nil
        // Partial results reword what is already there, so a word keeps the time its position was first heard.
        utterance = newWords.enumerated().map { index, word in
            Word(text: word, heardAt: index < utterance.count ? utterance[index].heardAt : now)
        }
        utteranceEnded = endsUtterance
        return finished
    }

    /// Replaces the current utterance outright, for a recognizer that re-reads it from the start every time.
    mutating func replaceUtterance(_ newText: String, at now: Date = Date()) {
        let times = utterance.isEmpty ? carriedTimes : utterance.map(\.heardAt)
        carriedTimes = []
        utterance = newText.split(whereSeparator: \.isWhitespace).enumerated().map { index, word in
            Word(text: word, heardAt: index < times.count ? times[index] : now)
        }
        utteranceEnded = false
    }

    /// Ends the utterance with its final words and returns when they were heard. Words after them, which open the next
    /// utterance right away, keep their times.
    @discardableResult
    mutating func commitUtterance(_ finalText: String, at now: Date = Date()) -> [Date]? {
        let times = utterance.map(\.heardAt)
        replaceUtterance(finalText, at: now)
        let rest = times.dropFirst(utterance.count)
        defer { carriedTimes = Array(rest) }
        return endUtterance()?.heard
    }

    /// Whatever comes next starts a new utterance. Returns the one that ended, if anything was said.
    @discardableResult
    mutating func endUtterance() -> SpokenPassage? {
        let finished = utterance.first.map { first in
            SpokenPassage(startedAt: first.heardAt, text: Self.joined(utterance), heard: utterance.map(\.heardAt))
        }
        committed = words
        utterance = []
        utteranceEnded = false
        return finished
    }

    private static func joined(_ words: some Sequence<Word>) -> String {
        words.map(\.text).joined(separator: " ")
    }

    private static func letters(_ word: Substring) -> String {
        word.lowercased().filter(\.isLetter)
    }
}
