import Foundation
@preconcurrency import WhisperKit

/// Downloads, loads and removes the local Whisper model. Files live only in `~/.pinpoint/models`: the Core ML model
/// under `argmaxinc/whisperkit-coreml/<variant>` and its tokenizer under `openai/<name>`.
@MainActor
public final class WhisperModelManager: ObservableObject {
    public enum Status: Equatable, Sendable {
        case notDownloaded
        case downloading(Double)
        /// Downloaded; being loaded onto the Neural Engine. The first load after a download takes longer.
        case loading
        case ready
        case failed(String)
    }

    @Published public private(set) var status = Status.notDownloaded
    @Published public private(set) var variant: WhisperModelVariant
    /// Set while `status` is `.ready`.
    private(set) var runner: WhisperRunner?

    private let baseURL: URL
    private var work: Task<Void, Never>?
    /// Bumped whenever `work` is replaced, so a superseded download or load can't report back.
    private var generation = 0
    /// Until the next explicit download, dictation doesn't fetch the model again.
    private var removedByUser = false

    public init(variant: WhisperModelVariant, baseURL: URL = SessionStore.defaultBaseURL) {
        self.variant = variant
        self.baseURL = baseURL
        status = Self.isDownloaded(variant, in: baseURL) ? .loading : .notDownloaded
    }

    public var isReady: Bool { status == .ready }

    public var isDownloaded: Bool { Self.isDownloaded(variant, in: baseURL) }

    /// Loads the model in the background if it's on disk, so the first dictation has no cold start.
    public func prepare() {
        guard runner == nil, work == nil else { return }
        guard isDownloaded else {
            status = .notDownloaded
            return
        }
        run { [variant, baseURL] report in
            try await Self.load(variant, in: baseURL, report: report)
        }
    }

    /// Downloads the model if needed, then loads it. Does nothing while already downloading, loading or ready.
    public func download() {
        removedByUser = false
        guard runner == nil, work == nil else { return }
        if isDownloaded { return prepare() }
        status = .downloading(0)
        run { [variant, baseURL] report in
            try await Self.fetch(variant, into: baseURL) { report(.downloading($0)) }
            return try await Self.load(variant, in: baseURL, report: report)
        }
    }

    public func remove() {
        cancelWork()
        runner = nil
        removedByUser = true
        try? FileManager.default.removeItem(at: Self.modelFolder(variant, in: baseURL))
        try? FileManager.default.removeItem(at: Self.tokenizerFolder(variant, in: baseURL))
        status = .notDownloaded
    }

    /// For the first dictation: fetches the model unless the user removed it in Settings.
    func downloadIfWanted() {
        guard !removedByUser else { return }
        download()
    }

    /// Switches models, loading the new one if it's already on disk. The old one stays on disk.
    public func select(_ newVariant: WhisperModelVariant) {
        guard newVariant != variant else { return }
        cancelWork()
        runner = nil
        variant = newVariant
        status = isDownloaded ? .loading : .notDownloaded
        prepare()
    }

    private func cancelWork() {
        generation += 1
        work?.cancel()
        work = nil
    }

    private func run(_ job: @escaping @Sendable (_ report: @escaping @Sendable (Status) -> Void) async throws -> WhisperRunner) {
        generation += 1
        let current = generation
        let report: @Sendable (Status) -> Void = { status in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                self.status = status
            }
        }
        work = Task { [weak self] in
            let background = Task.detached(priority: .utility) { () -> Result<WhisperRunner, any Error> in
                do { return .success(try await job(report)) } catch { return .failure(error) }
            }
            // Removing or switching models mid-download stops the download too.
            let result = await withTaskCancellationHandler { await background.value } onCancel: { background.cancel() }
            guard let self, self.generation == current else { return }
            work = nil
            switch result {
            case .success(let runner):
                self.runner = runner
                status = .ready
            case .failure where Task.isCancelled:
                break
            case .failure(let error):
                status = .failed(Self.describe(error))
            }
        }
    }

    // MARK: Files

    private nonisolated static let modelRepo = "argmaxinc/whisperkit-coreml"
    /// Written last, so a half-finished download never counts as downloaded.
    private nonisolated static let completeMarker = ".pinpoint-complete"

    nonisolated static func modelsURL(in baseURL: URL) -> URL {
        baseURL.appendingPathComponent("models", isDirectory: true)
    }

    nonisolated static func modelFolder(_ variant: WhisperModelVariant, in baseURL: URL) -> URL {
        modelsURL(in: baseURL).appendingPathComponent("\(modelRepo)/\(variant.rawValue)", isDirectory: true)
    }

    nonisolated static func tokenizerFolder(_ variant: WhisperModelVariant, in baseURL: URL) -> URL {
        modelsURL(in: baseURL).appendingPathComponent(variant.tokenizerRepo, isDirectory: true)
    }

    nonisolated static func isDownloaded(_ variant: WhisperModelVariant, in baseURL: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: modelFolder(variant, in: baseURL).appendingPathComponent(completeMarker).path
        )
    }

    /// WhisperKit's Hub client puts everything under `<downloadBase>/models/<repo>`, so `~/.pinpoint` as the base
    /// keeps it all in `~/.pinpoint/models`.
    private nonisolated static func fetch(
        _ variant: WhisperModelVariant,
        into baseURL: URL,
        progress: @escaping @Sendable (Double) -> Void
    ) async throws {
        let folder = try await WhisperKit.download(
            variant: variant.rawValue,
            downloadBase: baseURL,
            from: modelRepo
        ) { @Sendable value in
            // The tokenizer is tiny; keep the last percent for it.
            progress(min(value.fractionCompleted, 0.99))
        }
        _ = try await ModelUtilities.loadTokenizer(for: ModelVariant(variant), tokenizerFolder: baseURL)
        try Task.checkCancellation()
        try Data().write(to: folder.appendingPathComponent(completeMarker))
    }

    private nonisolated static func load(
        _ variant: WhisperModelVariant,
        in baseURL: URL,
        report: @escaping @Sendable (Status) -> Void
    ) async throws -> WhisperRunner {
        report(.loading)
        let config = WhisperKitConfig(
            model: variant.rawValue,
            downloadBase: baseURL,
            modelFolder: modelFolder(variant, in: baseURL).path,
            tokenizerFolder: baseURL,
            verbose: false,
            logLevel: .none,
            prewarm: false,
            load: true,
            download: false
        )
        let kit = try await WhisperKit(config)
        try Task.checkCancellation()
        return WhisperRunner(kit: kit, usesVocabulary: variant == .accurate)
    }

    private static func describe(_ error: any Error) -> String {
        if let urlError = error as? URLError, urlError.code == .notConnectedToInternet {
            return "You're offline. Connect once to download the model."
        }
        return "Couldn't prepare local Whisper: \(error.localizedDescription)"
    }
}

private extension ModelVariant {
    init(_ variant: WhisperModelVariant) {
        self = switch variant {
        case .accurate: .smallEn
        case .fast: .baseEn
        }
    }
}

/// What one decode heard. Segment times are seconds from the start of the decoded audio.
struct WhisperDecode: Sendable, Equatable {
    struct Segment: Sendable, Equatable {
        let start: Double
        let text: String
    }

    let segments: [Segment]

    var text: String { WhisperTextFilter.join(segments.map(\.text)) }
}

/// Owns a loaded WhisperKit pipeline and runs one decode at a time, oldest request first.
final class WhisperRunner: @unchecked Sendable {
    /// Names Whisper mostly gets wrong otherwise. A prompt biases spelling without forcing words in.
    static let vocabulary = "Videntic, Sira, Pinpoint, GitHub, Linear, T3, MCP, API, modal, dropdown, sidebar, localhost, staging."

    private let kit: WhisperKit
    private let promptTokens: [Int]
    private let lock = NSLock()
    private var tail: Task<Void, Never>?

    /// - Parameter usesVocabulary: Only for models it helps; `base.en` returns nothing at all with a prompt.
    init(kit: WhisperKit, usesVocabulary: Bool) {
        self.kit = kit
        let tokenizer = usesVocabulary ? kit.tokenizer : nil
        promptTokens = tokenizer.map { tokenizer in
            tokenizer.encode(text: " " + Self.vocabulary).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        } ?? []
    }

    /// Call only for audio with speech in it. Nil when decoding failed.
    func transcribe(_ samples: [Float]) async -> WhisperDecode? {
        let decode: Task<WhisperDecode?, Never> = lock.withLock {
            let previous = tail
            let decode = Task { [self] in
                await previous?.value
                return await decodeNow(samples)
            }
            tail = Task { _ = await decode.value }
            return decode
        }
        return await decode.value
    }

    private func decodeNow(_ samples: [Float]) async -> WhisperDecode? {
        let decode = await decodeNow(samples, prompt: promptTokens)
        // A prompt occasionally makes Whisper skip real speech; the plain decode is the safer second opinion.
        guard !promptTokens.isEmpty, let decode, WhisperTextFilter.clean(decode.text, hadSpeech: true).isEmpty else {
            return decode
        }
        return await decodeNow(samples, prompt: [])
    }

    private func decodeNow(_ samples: [Float], prompt promptTokens: [Int]) async -> WhisperDecode? {
        var options = DecodingOptions(
            task: .transcribe,
            language: "en",
            temperature: 0,
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            promptTokens: promptTokens.isEmpty ? nil : promptTokens,
            suppressBlank: true
        )
        options.chunkingStrategy = ChunkingStrategy.none
        guard let results = try? await kit.transcribe(audioArray: samples, decodeOptions: options) else { return nil }
        let segments = results.flatMap(\.segments).map { WhisperDecode.Segment(start: Double($0.start), text: $0.text) }
        return WhisperDecode(segments: segments)
    }
}

/// Removes what Whisper writes for silence and noise instead of words.
enum WhisperTextFilter {
    /// What Whisper is known to invent on silence, compared without case or punctuation.
    private static let silencePhrases: Set = [
        "thank you", "thanks", "thank you for watching", "thanks for watching", "you", "bye", "okay", "so",
        "please subscribe", "subtitles by the amaraorg community", "the end",
    ]

    /// - Parameter hadSpeech: Whether the audio had any frame loud enough to be speech.
    static func clean(_ text: String, hadSpeech: Bool) -> String {
        // [BLANK_AUDIO], [ Silence ], (music), *coughs*, ♪ …
        let withoutTags = text
            .replacingOccurrences(of: #"\[[^\]]*\]|\([^)]*\)|\*[^*]*\*|[♪♫]+"#, with: " ", options: .regularExpression)
        let cleaned = join([withoutTags])
        guard !cleaned.isEmpty else { return "" }
        if !hadSpeech, silencePhrases.contains(letters(cleaned)) { return "" }
        if letters(cleaned) == letters(WhisperRunner.vocabulary) { return "" }
        return cleaned
    }

    static func join(_ parts: [String]) -> String {
        parts.joined(separator: " ").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func letters(_ text: String) -> String {
        text.lowercased().filter { $0.isLetter || $0 == " " }.split(separator: " ").joined(separator: " ")
    }
}

/// Decides how much of the open segment is final after each decode. Whisper reads at most 30 s, and re-reading a
/// long segment every second gets slow, so text is committed at pauses and before the segment grows too long.
enum LiveSegmentPlanner {
    struct Plan: Equatable {
        /// Words that are final; nil when nothing was committed.
        var committed: String?
        /// The still-changing tail, shown after the committed words.
        var open: String
        /// Where the next decode starts.
        var nextStart: Int
    }

    static let maxSegmentSeconds: Double = 20
    static let pauseSeconds: Double = 0.9

    /// - Parameters:
    ///   - start: Absolute sample index the decoded window began at.
    ///   - end: Absolute sample index it ended at.
    ///   - endsInPause: The window's last `pauseSeconds` held no speech.
    static func plan(
        _ decode: WhisperDecode,
        hadSpeech: Bool,
        start: Int,
        end: Int,
        endsInPause: Bool,
        sampleRate: Int = AudioBufferStore.sampleRate
    ) -> Plan {
        let text = WhisperTextFilter.clean(decode.text, hadSpeech: hadSpeech)
        let duration = Double(end - start) / Double(sampleRate)
        if !text.isEmpty, endsInPause {
            return Plan(committed: text, open: "", nextStart: end)
        }
        guard duration >= maxSegmentSeconds else { return Plan(committed: nil, open: text, nextStart: start) }
        // Everything but the last segment is final; the last one may still be mid-sentence.
        guard decode.segments.count > 1, let last = decode.segments.last, last.start > 0 else {
            return Plan(committed: text.isEmpty ? nil : text, open: "", nextStart: end)
        }
        let finished = WhisperTextFilter.clean(
            WhisperTextFilter.join(decode.segments.dropLast().map(\.text)),
            hadSpeech: hadSpeech
        )
        return Plan(
            committed: finished.isEmpty ? nil : finished,
            open: WhisperTextFilter.clean(last.text, hadSpeech: hadSpeech),
            nextStart: min(end, start + Int(last.start * Double(sampleRate)))
        )
    }
}

/// Streams Whisper text while the microphone records: about once a second it re-reads the open segment, and on
/// `finish` reads the last words before handing back.
@MainActor
final class WhisperLiveTranscription {
    enum Update {
        /// Replaces the open segment's text.
        case open(String)
        /// Final words; the open segment starts again empty.
        case committed(String)
    }

    private static let decodeStride = AudioBufferStore.sampleRate * 4 / 5
    /// Whisper reads 30 s at most. Segments are committed long before this unless decoding keeps failing.
    private static let maxWindow = AudioBufferStore.sampleRate * 28
    private static let pollInterval: Duration = .milliseconds(250)
    /// Silence kept before new speech, so the first word isn't clipped.
    private static let leadIn = AudioBufferStore.sampleRate / 4

    let store: AudioBufferStore
    private let runner: WhisperRunner
    private let deliver: (Update) -> Void
    private var segmentStart = 0
    private var decodedEnd = 0
    /// Bumped by `clear()`, so a decode under way can't bring back words that were cleared.
    private var epoch = 0
    private var chain: Task<Void, Never>?
    private var loop: Task<Void, Never>?

    init(store: AudioBufferStore, runner: WhisperRunner, deliver: @escaping (Update) -> Void) {
        self.store = store
        self.runner = runner
        self.deliver = deliver
    }

    func start() {
        loop = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: Self.pollInterval)
                guard let self, !Task.isCancelled else { return }
                await enqueue(force: false).value
            }
        }
    }

    /// Words not decoded yet still reach the transcript, after the clear.
    func clear() {
        epoch += 1
        segmentStart = decodedEnd
    }

    /// Decodes whatever hasn't been, giving up after `timeout`. Keeps listening.
    func flush(timeout: Duration) async {
        await Self.wait(for: enqueue(force: true), upTo: timeout)
    }

    /// Stops the periodic decode and reads the tail.
    func finish(timeout: Duration) async {
        loop?.cancel()
        loop = nil
        await flush(timeout: timeout)
    }

    func cancel() {
        loop?.cancel()
        loop = nil
        epoch += 1
    }

    private func enqueue(force: Bool) -> Task<Void, Never> {
        let previous = chain
        let decode = Task { [weak self] in
            await previous?.value
            await self?.decodeOnce(force: force)
        }
        chain = decode
        return decode
    }

    private func decodeOnce(force: Bool) async {
        let end = store.endIndex
        guard end - decodedEnd >= (force ? 1 : Self.decodeStride) else { return }
        let (start, window) = store.samples(from: max(segmentStart, end - Self.maxWindow), to: end)
        segmentStart = start
        let hadSpeech = AudioLevel.containsSpeech(window[...])
        guard hadSpeech else {
            // Nothing said since the segment began: skip the decode, keeping a little audio before what comes next.
            decodedEnd = end
            segmentStart = max(start, end - Self.leadIn)
            return
        }
        let epoch = epoch
        guard let decode = await runner.transcribe(window), epoch == self.epoch else { return }
        let plan = LiveSegmentPlanner.plan(
            decode,
            hadSpeech: hadSpeech,
            start: start,
            end: end,
            endsInPause: AudioLevel.endsInSilence(window, seconds: LiveSegmentPlanner.pauseSeconds)
        )
        decodedEnd = end
        segmentStart = plan.nextStart
        if let committed = plan.committed { deliver(.committed(committed)) }
        deliver(.open(plan.open))
    }

    private static func wait(for task: Task<Void, Never>, upTo timeout: Duration) async {
        let (done, continuation) = AsyncStream.makeStream(of: Void.self)
        let waiter = Task {
            await task.value
            continuation.finish()
        }
        let timer = Task {
            try? await Task.sleep(for: timeout)
            continuation.finish()
        }
        for await _ in done {}
        waiter.cancel()
        timer.cancel()
    }
}
