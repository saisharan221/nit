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

/// Reads a finished session's clips once, off the main actor.
struct SessionTranscriber: Sendable {
    struct Outcome: Sendable {
        var passages: [SpokenPassage] = []
        /// Why some words are missing, or came from another engine than the one chosen. For the user.
        var notice: String?
    }

    let provider: TranscriptionProvider
    let models: WhisperModelManager
    var speechKey: @Sendable (CloudSpeechAPI) -> KeychainRead
    var urlSession = CloudSpeechClient.ephemeralSession

    /// A clip that can't be read costs only its own words. Throws only when cancelled.
    func transcribe(_ clips: [AudioClip]) async throws -> Outcome {
        var outcome = Outcome()
        var usesCloud = provider != .local
        for clip in clips {
            try Task.checkCancellation()
            do {
                guard try clip.containsSpeech() else { continue }
                var speech: [TimedSpeech]?
                if usesCloud {
                    do {
                        speech = try await cloudClient().transcribe(clip)
                    } catch {
                        try Task.checkCancellation()
                        guard await models.isDownloaded else { throw error }
                        usesCloud = false
                        outcome.notice = "\(error.localizedDescription) Your words were transcribed on this Mac instead."
                    }
                }
                let heard = if let speech { speech } else { try await transcribeLocally(clip) }
                outcome.passages += heard.compactMap { SpokenPassage($0, in: clip) }
            } catch {
                try Task.checkCancellation()
                outcome.notice = "Some of what you said is missing. \(error.localizedDescription)"
            }
        }
        return outcome
    }

    private func cloudClient() throws -> CloudSpeechClient {
        guard let api = provider.cloudAPI else { throw PinpointError.transcriptionFailed("No speech service is chosen.") }
        switch speechKey(api) {
        case .found(let key): return CloudSpeechClient(api: api, key: key, session: urlSession)
        case .denied: throw PinpointError.transcriptionFailed("macOS didn’t let Pinpoint read your \(api.name) API key.")
        case .missing: throw PinpointError.transcriptionFailed("\(api.name) needs an API key. Add it in Settings.")
        }
    }

    private func transcribeLocally(_ clip: AudioClip) async throws -> [TimedSpeech] {
        if await !models.isDownloaded, await models.isRemovedByUser { return try await AppleSpeech.transcribe(clip) }
        return try await models.loadedRunner().transcribe(clip.samples())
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
            throw PinpointError.voiceUnavailable("on-device speech recognition isn't available for this language in macOS Settings.")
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
                continuation.finish(throwing: PinpointError.transcriptionFailed("Apple Speech took too long."))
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
