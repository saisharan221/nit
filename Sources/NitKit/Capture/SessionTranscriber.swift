import AVFoundation
import Speech

/// Something said without a break, and when.
struct SpokenPassage: Equatable, Sendable {
    let startedAt: Date
    let text: String
    /// When each word of `text` was over.
    let heard: [Date]
}

extension SpokenPassage {
    /// Nil when there are no words in it. Speech services time whole segments, so each word gets a share of the time
    /// that matches its length.
    init?(_ speech: TimedSpeech, in clip: AudioClip) {
        let text = SecretRedactor.redactLabelled(WhisperTextFilter.clean(speech.text, hadSpeech: true))
        let words = SentenceEnd.words(text)
        guard !words.isEmpty else { return nil }
        let total = Double(words.reduce(0) { $0 + $1.count })
        let duration = max(0, speech.end - speech.start)
        var spoken = 0
        startedAt = clip.startedAt.addingTimeInterval(speech.start)
        self.text = text
        heard = words.map { word in
            spoken += word.count
            return clip.startedAt.addingTimeInterval(speech.start + duration * Double(spoken) / total)
        }
    }
}

/// Why reading a clip stopped, and what was read until then.
struct InterruptedTranscription: Error {
    let speech: [TimedSpeech]
    let reason: any Error

    init(speech: [TimedSpeech], reason: any Error) {
        self.speech = speech
        self.reason = reason
    }

    init(_ error: any Error) { self = error as? Self ?? Self(speech: [], reason: error) }
}

/// Reads a finished session's clips once, off the main actor.
struct SessionTranscriber: Sendable {
    struct Outcome: Sendable {
        var passages: [SpokenPassage] = []
        /// Why some words are missing, or came from another engine than the one chosen. For the user.
        var notice: String?
        fileprivate var isMissingWords = false

        var status: TranscriptionStatus {
            guard isMissingWords else { return .completed }
            return passages.isEmpty ? .failed : .partial
        }

        /// Some of what was said never reached the disk.
        mutating func addLostAudio(_ reason: String) {
            isMissingWords = true
            notice = [reason, notice].compactMap(\.self).joined(separator: " ")
        }
    }

    let provider: TranscriptionProvider
    let models: WhisperModelManager
    var speechKey: @Sendable (CloudAPI) -> KeychainRead
    var urlSession = CloudSpeechClient.ephemeralSession
    var cloudPartDuration = CloudSpeechClient.defaultPartDuration
    /// Returns once this Mac may be kept busy. Asked before every piece that is read here.
    var waitForQuiet: @Sendable () async throws -> Void = {}

    /// A clip that can't be read costs only its own words, and only those not read yet. Throws only when cancelled.
    func transcribe(_ clips: [AudioClip]) async throws -> Outcome {
        var outcome = Outcome()
        var heard: [(speech: TimedSpeech, clip: AudioClip)] = []
        var usesCloud = provider != .local
        for clip in clips {
            try Task.checkCancellation()
            let speech: [TimedSpeech]
            do {
                guard try clip.containsSpeech() else { continue }
                speech = usesCloud
                    ? try await transcribeInCloud(clip, usesCloud: &usesCloud, notice: &outcome.notice)
                    : try await transcribeLocally(clip)
            } catch {
                try Task.checkCancellation()
                let interrupted = InterruptedTranscription(error)
                speech = interrupted.speech
                outcome.isMissingWords = true
                outcome.notice = "Some of what you said is missing. \(interrupted.reason.localizedDescription)"
            }
            heard += speech.map { ($0, clip) }
        }
        outcome.passages = Self.passages(heard)
        return outcome
    }

    /// Redacted together, since a password may be said in the segment after its label, or even in the next clip.
    static func passages(_ heard: [(speech: TimedSpeech, clip: AudioClip)]) -> [SpokenPassage] {
        let texts = SecretRedactor.redactLabelled(heard.map { WhisperTextFilter.clean($0.speech.text, hadSpeech: true) })
        return zip(heard, texts).compactMap { heard, text in
            SpokenPassage(TimedSpeech(start: heard.speech.start, end: heard.speech.end, text: text), in: heard.clip)
        }
    }

    /// Reads the clip on this Mac instead, and all later ones, if the service fails and Whisper is here. What the
    /// service had read by then is only given up for words.
    private func transcribeInCloud(_ clip: AudioClip, usesCloud: inout Bool, notice: inout String?) async throws -> [TimedSpeech] {
        do {
            return try await cloudClient().transcribe(clip)
        } catch {
            try Task.checkCancellation()
            let interrupted = InterruptedTranscription(error)
            guard await models.isDownloaded else { throw interrupted }
            usesCloud = false
            notice = "\(interrupted.reason.localizedDescription) Your words were transcribed on this Mac instead."
            func hasWords(_ speech: [TimedSpeech]) -> Bool { speech.contains { SpokenPassage($0, in: clip) != nil } }
            let speech: [TimedSpeech]
            do {
                speech = try await transcribeLocally(clip)
            } catch {
                let local = InterruptedTranscription(error)
                let heardMore = hasWords(local.speech) && (local.speech.last?.end ?? 0) > (interrupted.speech.last?.end ?? 0)
                throw InterruptedTranscription(speech: heardMore ? local.speech : interrupted.speech, reason: local.reason)
            }
            if hasWords(interrupted.speech), !hasWords(speech) { throw interrupted }
            return speech
        }
    }

    private func cloudClient() throws -> CloudSpeechClient {
        guard let api = provider.cloudAPI else { throw NitError.transcriptionFailed("No speech service is chosen.") }
        switch speechKey(api) {
        case .found(let key): return CloudSpeechClient(api: api, key: key, session: urlSession, partDuration: cloudPartDuration)
        case .denied: throw NitError.transcriptionFailed("Renn couldn’t read your saved \(api.name) API key. Save it again in Settings.")
        case .missing: throw NitError.transcriptionFailed("\(api.name) needs an API key. Add it in Settings.")
        }
    }

    private func transcribeLocally(_ clip: AudioClip) async throws -> [TimedSpeech] {
        try await waitForQuiet()
        if await !models.isDownloaded, await models.isRemovedByUser { return try await AppleSpeech.transcribe(clip) }
        let runner = try await models.loadedRunner()
        var windows = try clip.windows()
        var speech: [TimedSpeech] = []
        do {
            while let window = try windows.next() {
                guard AudioLevel.containsSpeech(window.samples[...]) else { continue }
                try await waitForQuiet()
                try Task.checkCancellation()
                speech += try await runner.transcribe(window.samples).map {
                    TimedSpeech(start: window.start + $0.start, end: window.start + $0.end, text: $0.text)
                }
            }
        } catch {
            throw InterruptedTranscription(speech: speech, reason: error)
        }
        return speech
    }
}

/// macOS's own recognizer, on this Mac only. Stands in for people who removed the Whisper model.
enum AppleSpeech {
    /// What the recognizer reports for audio without words.
    private static let noSpeechCode = 1110
    private static let longestPause: TimeInterval = 1

    static func transcribe(_ clip: AudioClip) async throws -> [TimedSpeech] {
        try await VoicePermissions.requestSpeechRecognition()
        guard let recognizer = SFSpeechRecognizer() ?? SFSpeechRecognizer(locale: Locale(identifier: "en-US")),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition
        else {
            throw NitError.voiceUnavailable("on-device speech recognition isn't available for this language in macOS Settings.")
        }
        let file = try AVAudioFile(forReading: clip.url)
        let duration = Double(file.length) / file.processingFormat.sampleRate
        // It starts over after a pause, so each result may hold only the latest words. The times tell them apart.
        var words: [Double: TimedSpeech] = [:]
        for try await heard in results(of: recognizer, for: clip.url, timeout: .seconds(30 + duration)) {
            for word in heard { words[word.start] = word }
        }
        return sentences(from: words.values.sorted { $0.start < $1.start })
    }

    private static func results(
        of recognizer: SFSpeechRecognizer, for url: URL, timeout: Duration
    ) -> AsyncThrowingStream<[TimedSpeech], any Error> {
        let request = SFSpeechURLRecognitionRequest(url: url)
        request.requiresOnDeviceRecognition = true
        request.addsPunctuation = true
        request.contextualStrings = WhisperRunner.vocabulary.dropLast().components(separatedBy: ", ")
        recognizer.queue = OperationQueue()
        return AsyncThrowingStream { continuation in
            nonisolated(unsafe) let task = recognizer.recognitionTask(with: request) { result, error in
                if let result, result.isFinal || result.speechRecognitionMetadata != nil {
                    continuation.yield(result.bestTranscription.segments.map {
                        TimedSpeech(start: $0.timestamp, end: $0.timestamp + $0.duration, text: $0.substring)
                    })
                }
                if let error {
                    continuation.finish(throwing: (error as NSError).code == noSpeechCode ? nil : error)
                } else if result?.isFinal == true {
                    continuation.finish()
                }
            }
            let timer = Task {
                try await Task.sleep(for: timeout)
                continuation.finish(throwing: NitError.transcriptionFailed("Apple Speech took too long."))
            }
            continuation.onTermination = { _ in
                timer.cancel()
                task.cancel()
            }
        }
    }

    static func sentences(from words: [TimedSpeech]) -> [TimedSpeech] {
        words.reduce(into: []) { sentences, word in
            guard let last = sentences.last, word.start - last.end <= longestPause,
                  !SentenceEnd.isReached(by: SentenceEnd.words(last.text))
            else { return sentences.append(word) }
            sentences[sentences.count - 1] = TimedSpeech(start: last.start, end: word.end, text: "\(last.text) \(word.text)")
        }
    }
}
