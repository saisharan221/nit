import AVFoundation

/// Something a cloud service does with the user's own API key.
struct CloudAPI: Equatable, Sendable {
    let name: String
    let endpoint: URL
    let model: String
    /// Where the Keychain keeps the user's key.
    let keyAccount: String
    let keyPage: URL
    let keyPlaceholder: String

    /// Why an answer with this status is no use, without quoting it: it may repeat part of the key.
    func explanation(of status: Int, for task: String) -> String {
        switch status {
        case 200: "\(name) sent an answer Pinpoint couldn’t read."
        case 401, 403: "\(name) didn’t accept your API key. Check it in Settings."
        case 429: "\(name) is busy, or your account has reached its limit."
        default: "\(name) couldn’t \(task) (error \(status))."
        }
    }
}

extension TranscriptionProvider {
    /// Nil for `.local`.
    var cloudAPI: CloudAPI? {
        switch self {
        case .local: nil
        case .groq: CloudAPI(
            name: "Groq",
            endpoint: URL(string: "https://api.groq.com/openai/v1/audio/transcriptions")!,
            model: "whisper-large-v3-turbo",
            keyAccount: "groq-api-key",
            keyPage: URL(string: "https://console.groq.com/keys")!,
            keyPlaceholder: "gsk_…"
        )
        case .openai: CloudAPI(
            name: "OpenAI",
            endpoint: URL(string: "https://api.openai.com/v1/audio/transcriptions")!,
            // The only OpenAI model that says when each segment was spoken.
            model: "whisper-1",
            keyAccount: "openai-api-key",
            keyPage: URL(string: "https://platform.openai.com/api-keys")!,
            keyPlaceholder: "sk-…"
        )
        }
    }
}

/// Sends a session's clips to a cloud speech service, compressed. Its errors never repeat the key or the server's
/// answer, which may quote part of it.
struct CloudSpeechClient: Sendable {
    /// Keeps no cookies, cache or credentials on disk.
    static let ephemeralSession = URLSession(configuration: .ephemeral)
    private static let bitRate = 32_000
    /// About 14 MB at `bitRate`. Both services refuse files over 25 MB.
    static let defaultPartDuration: TimeInterval = 3600

    let api: CloudAPI
    let key: String
    var session = ephemeralSession
    var partDuration = defaultPartDuration

    private struct Part {
        let url: URL
        /// Where it starts in the clip.
        let start: Double
        var duration: Double = 0
    }

    private struct Response: Decodable {
        struct Segment: Decodable {
            /// Nil when it isn't a number a clip could have.
            let start, end: Double?
            let text: String

            enum CodingKeys: CodingKey { case start, end, text }

            init(from decoder: any Decoder) throws {
                let values = try decoder.container(keyedBy: CodingKeys.self)
                start = (try? values.decode(Double.self, forKey: .start)).flatMap { $0.isFinite ? $0 : nil }
                end = (try? values.decode(Double.self, forKey: .end)).flatMap { $0.isFinite ? $0 : nil }
                text = try values.decode(String.self, forKey: .text)
            }
        }

        let text: String?
        let segments: [Segment]?
        private let hasError: Bool

        enum CodingKeys: CodingKey { case text, segments, error }

        init(from decoder: any Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            text = try values.decodeIfPresent(String.self, forKey: .text)
            segments = try values.decodeIfPresent([Segment].self, forKey: .segments)
            hasError = try values.contains(.error) && !values.decodeNil(forKey: .error)
        }

        /// Some services answer an error with status 200. An answer without words in it says nothing was said, but one
        /// that doesn't mention any isn't a transcript.
        var isTranscript: Bool { !hasError && (text != nil || segments != nil) }

        /// Every time lies within the part, so a made-up one can't move words out of the session.
        func speech(in part: Part) -> [TimedSpeech] {
            var previousEnd = 0.0
            let timed = (segments ?? []).compactMap { segment -> TimedSpeech? in
                guard !segment.text.allSatisfy(\.isWhitespace) else { return nil }
                func inside(_ time: Double?) -> Double? {
                    time.flatMap { (0...part.duration + 1).contains($0) ? min($0, part.duration) : nil }
                }
                let start = inside(segment.start) ?? previousEnd
                let end = max(inside(segment.end) ?? start, start)
                previousEnd = end
                return TimedSpeech(start: part.start + start, end: part.start + end, text: segment.text)
            }
            guard timed.isEmpty, let text, !text.allSatisfy(\.isWhitespace) else { return timed }
            return [TimedSpeech(start: part.start, end: part.start + part.duration, text: text)]
        }
    }

    /// Throws `InterruptedTranscription` with the parts read so far when a later one fails.
    func transcribe(_ clip: AudioClip) async throws -> [TimedSpeech] {
        var parts: [Part] = []
        defer { for part in parts { try? FileManager.default.removeItem(at: part.url) } }
        try compress(clip, into: &parts)
        var speech: [TimedSpeech] = []
        for part in parts {
            do { speech += try await transcribe(part) } catch where !speech.isEmpty {
                throw InterruptedTranscription(speech: speech, reason: error)
            }
        }
        return speech
    }

    /// Writes the clip as AAC next to it, starting a new file at the first quiet second after `partDuration`.
    private func compress(_ clip: AudioClip, into parts: inout [Part]) throws {
        let source = try AVAudioFile(forReading: clip.url)
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: PCMResampler.sampleRate, AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: Self.bitRate,
        ]
        var output: AVAudioFile?
        while let block = try source.nextBlock() {
            try Task.checkCancellation()
            if let written = parts.last?.duration, written >= partDuration,
               written >= partDuration + 60 || !AudioLevel.containsSpeech(block.monoSamples[...]) {
                output = nil
            }
            if output == nil {
                let name = "\(clip.url.deletingPathExtension().lastPathComponent)-\(parts.count + 1).m4a"
                let url = clip.url.deletingLastPathComponent().appendingPathComponent(name)
                parts.append(Part(url: url, start: parts.last.map { $0.start + $0.duration } ?? 0))
                output = try TemporaryAudioFile.create(at: url, settings: settings)
            }
            try output?.write(from: block)
            parts[parts.count - 1].duration += Double(block.frameLength) / source.processingFormat.sampleRate
        }
    }

    private func transcribe(_ part: Part) async throws -> [TimedSpeech] {
        let boundary = "pinpoint-\(UUID().uuidString)"
        var request = URLRequest(url: api.endpoint)
        request.httpMethod = "POST"
        // Nothing arrives while the service is still listening, which takes longer for longer audio.
        request.timeoutInterval = 30 + part.duration / 10
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        let body = try multipartBody(audio: Data(contentsOf: part.url), boundary: boundary)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.upload(for: request, from: body)
        } catch {
            try Task.checkCancellation()
            throw PinpointError.transcriptionFailed((error as? URLError)?.code == .timedOut
                ? "\(api.name) took too long to answer."
                : "\(api.name) couldn’t be reached.")
        }
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200, let answer = try? JSONDecoder().decode(Response.self, from: data), answer.isTranscript else {
            throw PinpointError.transcriptionFailed(api.explanation(of: status, for: "transcribe this session"))
        }
        return answer.speech(in: part)
    }

    private func multipartBody(audio: Data, boundary: String) -> Data {
        let fields = [
            ("model", api.model), ("language", "en"), ("response_format", "verbose_json"),
            ("timestamp_granularities[]", "segment"), ("prompt", WhisperRunner.vocabulary),
        ]
        var body = Data()
        for (name, value) in fields {
            body += Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8)
        }
        body += Data("""
        --\(boundary)\r
        Content-Disposition: form-data; name="file"; filename="audio.m4a"\r
        Content-Type: audio/mp4\r
        \r

        """.utf8)
        body += audio
        body += Data("\r\n--\(boundary)--\r\n".utf8)
        return body
    }
}
