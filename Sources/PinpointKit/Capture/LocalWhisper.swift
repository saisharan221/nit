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

    /// How the model is fetched and loaded; replaced in tests.
    struct Backend: Sendable {
        var fetch: @Sendable (WhisperModelVariant, URL, @escaping @Sendable (Double) -> Void) async throws -> Void
        var load: @Sendable (WhisperModelVariant, URL) async throws -> WhisperRunner

        static let live = Backend(fetch: WhisperModelManager.fetch, load: WhisperModelManager.loadKit)
    }

    @Published public private(set) var status = Status.notDownloaded
    @Published public private(set) var variant: WhisperModelVariant
    /// Deleting files, after any download or load in progress has stopped.
    @Published public private(set) var isRemoving = false
    /// Set while `status` is `.ready`.
    private(set) var runner: WhisperRunner?
    /// The user removed the model; dictation won't fetch it again until they download it. The host persists this.
    public private(set) var isRemovedByUser: Bool
    public var onRemovedByUserChange: ((Bool) -> Void)?

    private let baseURL: URL
    private let backend: Backend
    private var work: Task<Void, Never>?
    private var removal: Task<Void, Never>?
    /// Bumped whenever `work` is replaced, so a superseded download or load can't report back.
    private var generation = 0

    public convenience init(
        variant: WhisperModelVariant,
        baseURL: URL = SessionStore.defaultBaseURL,
        removedByUser: Bool = false
    ) {
        self.init(variant: variant, baseURL: baseURL, removedByUser: removedByUser, backend: .live)
    }

    init(variant: WhisperModelVariant, baseURL: URL, removedByUser: Bool = false, backend: Backend) {
        self.variant = variant
        self.baseURL = baseURL
        self.backend = backend
        isRemovedByUser = removedByUser
        status = Self.isDownloaded(variant, in: baseURL) ? .loading : .notDownloaded
    }

    public var isReady: Bool { status == .ready }

    public var isDownloaded: Bool { Self.isDownloaded(variant, in: baseURL) }

    /// Anything of this model on disk, complete or not, that Remove Model would delete.
    public var hasFilesOnDisk: Bool {
        FileManager.default.fileExists(atPath: Self.modelFolder(variant, in: baseURL).path)
            || FileManager.default.fileExists(atPath: Self.tokenizerFolder(variant, in: baseURL).path)
    }

    /// Loads the model in the background if it's on disk, so the first dictation has no cold start.
    public func prepare() {
        guard runner == nil, work == nil, removal == nil else { return }
        guard isDownloaded else {
            status = .notDownloaded
            return
        }
        run { [variant, baseURL, backend] report in
            try await Self.load(variant, in: baseURL, backend: backend, report: report)
        }
    }

    /// Downloads the model if needed, then loads it. Does nothing while already downloading, loading or ready.
    public func download() {
        setRemovedByUser(false)
        if let removal {
            Task { [weak self] in
                await removal.value
                self?.download()
            }
            return
        }
        guard runner == nil, work == nil else { return }
        if isDownloaded { return prepare() }
        status = .downloading(0)
        run { [variant, baseURL, backend] report in
            try await backend.fetch(variant, baseURL) { report(.downloading($0)) }
            try Task.checkCancellation()
            return try await Self.load(variant, in: baseURL, backend: backend, report: report)
        }
    }

    /// Stops any download or load, waits for it to let go of its files, then deletes them off the main actor.
    /// A failure to delete is shown as `.failed`. The model isn't fetched again until the user asks.
    public func remove() async {
        if let removal { return await removal.value }
        let interrupted = work
        cancelWork()
        runner = nil
        setRemovedByUser(true)
        isRemoving = true
        let removal = Task { [self, variant, baseURL] in
            await interrupted?.value
            let result = await Task.detached(priority: .utility) {
                Result { try Self.deleteFiles(of: variant, in: baseURL) }
            }.value
            isRemoving = false
            self.removal = nil
            // Another model was chosen meanwhile; its own files are untouched.
            guard self.variant == variant else {
                status = isDownloaded ? .loading : .notDownloaded
                return prepare()
            }
            switch result {
            case .success: status = .notDownloaded
            case .failure(let error): status = .failed("Couldn't remove the model: \(error.localizedDescription)")
            }
        }
        self.removal = removal
        await removal.value
    }

    /// For the first dictation: fetches the model unless the user removed it in Settings.
    func downloadIfWanted() {
        guard !isRemovedByUser else { return }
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

    private func setRemovedByUser(_ removed: Bool) {
        guard removed != isRemovedByUser else { return }
        isRemovedByUser = removed
        onRemovedByUserChange?(removed)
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

    /// Where the Hub client keeps this variant's partial downloads and their metadata.
    nonisolated static func downloadCacheFolder(_ variant: WhisperModelVariant, in baseURL: URL) -> URL {
        modelsURL(in: baseURL).appendingPathComponent(
            "\(modelRepo)/.cache/huggingface/download/\(variant.rawValue)",
            isDirectory: true
        )
    }

    nonisolated static func isDownloaded(_ variant: WhisperModelVariant, in baseURL: URL) -> Bool {
        FileManager.default.fileExists(
            atPath: modelFolder(variant, in: baseURL).appendingPathComponent(completeMarker).path
        )
    }

    nonisolated static func deleteFiles(of variant: WhisperModelVariant, in baseURL: URL) throws {
        for folder in folders(of: variant, in: baseURL) where FileManager.default.fileExists(atPath: folder.path) {
            try FileManager.default.removeItem(at: folder)
        }
    }

    private nonisolated static func folders(of variant: WhisperModelVariant, in baseURL: URL) -> [URL] {
        [modelFolder(variant, in: baseURL), tokenizerFolder(variant, in: baseURL), downloadCacheFolder(variant, in: baseURL)]
    }

    /// Deletes a model that won't load, so Retry downloads it from scratch instead of failing the same way. The marker
    /// goes first: if a folder can't be deleted, the model still doesn't count as downloaded.
    nonisolated static func invalidate(_ variant: WhisperModelVariant, in baseURL: URL) {
        let marker = modelFolder(variant, in: baseURL).appendingPathComponent(completeMarker)
        for url in [marker] + folders(of: variant, in: baseURL) { try? FileManager.default.removeItem(at: url) }
    }

    /// The Hub client falls back to its own resource bundle when the tokenizer config is missing or doesn't name its
    /// class, and stops the process if that bundle is missing too. Naming the class keeps the fallback out of play
    /// even in a build packaged without it.
    nonisolated static func ensureTokenizerClass(_ variant: WhisperModelVariant, in baseURL: URL) throws {
        let folder = tokenizerFolder(variant, in: baseURL)
        guard FileManager.default.fileExists(atPath: folder.path) else { return }
        let file = folder.appendingPathComponent("tokenizer_config.json")
        var config: [String: Any] = [:]
        if let data = FileManager.default.contents(atPath: file.path) {
            guard let parsed = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                throw PinpointError.voiceUnavailable("the Whisper tokenizer settings are damaged.")
            }
            config = parsed
        }
        if let name = config["tokenizer_class"] as? String, !name.isEmpty { return }
        config["tokenizer_class"] = "WhisperTokenizer"
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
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
        try Task.checkCancellation()
        _ = try await ModelUtilities.loadTokenizer(for: ModelVariant(variant), tokenizerFolder: baseURL)
        try Task.checkCancellation()
        try ensureTokenizerClass(variant, in: baseURL)
        try Data().write(to: folder.appendingPathComponent(completeMarker))
    }

    private nonisolated static func load(
        _ variant: WhisperModelVariant,
        in baseURL: URL,
        backend: Backend,
        report: @escaping @Sendable (Status) -> Void
    ) async throws -> WhisperRunner {
        try Task.checkCancellation()
        report(.loading)
        do {
            try ensureTokenizerClass(variant, in: baseURL)
            let runner = try await backend.load(variant, baseURL)
            try Task.checkCancellation()
            return runner
        } catch where !(error is CancellationError) && !Task.isCancelled {
            invalidate(variant, in: baseURL)
            throw error
        }
    }

    private nonisolated static func loadKit(_ variant: WhisperModelVariant, in baseURL: URL) async throws -> WhisperRunner {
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

/// Anything that turns 16 kHz samples into words. `isCurrent` is checked before decoding starts and before the
/// result is handed back, so audio from a cancelled or discarded recording is never decoded or delivered.
protocol WhisperTranscribing: Sendable {
    func transcribe(_ samples: [Float], isCurrent: @escaping @Sendable () -> Bool) async -> WhisperDecode?
}

/// Owns a loaded WhisperKit pipeline and runs one decode at a time.
final class WhisperRunner: WhisperTranscribing, @unchecked Sendable {
    /// Names Whisper mostly gets wrong otherwise. A prompt biases spelling without forcing words in.
    static let vocabulary = "Videntic, Sira, Pinpoint, GitHub, Linear, T3, MCP, API, modal, dropdown, sidebar, localhost, staging."

    private let scheduler: DecodeScheduler<WhisperDecode>

    /// - Parameter usesVocabulary: Only for models it helps; `base.en` returns nothing at all with a prompt.
    init(kit: WhisperKit, usesVocabulary: Bool) {
        let tokenizer = usesVocabulary ? kit.tokenizer : nil
        let promptTokens = tokenizer.map { tokenizer in
            tokenizer.encode(text: " " + Self.vocabulary).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        } ?? []
        nonisolated(unsafe) let kit = kit
        scheduler = DecodeScheduler { samples in await Self.decode(samples, kit: kit, promptTokens: promptTokens) }
    }

    /// Call only for audio with speech in it. Nil when decoding failed, was cancelled or was superseded.
    func transcribe(_ samples: [Float], isCurrent: @escaping @Sendable () -> Bool) async -> WhisperDecode? {
        await scheduler.run(samples, isCurrent: isCurrent)
    }

    private static func decode(_ samples: [Float], kit: WhisperKit, promptTokens: [Int]) async -> WhisperDecode? {
        let decode = await decode(samples, kit: kit, prompt: promptTokens)
        // A prompt occasionally makes Whisper skip real speech; the plain decode is the safer second opinion.
        guard !promptTokens.isEmpty, !Task.isCancelled, let decode,
              WhisperTextFilter.clean(decode.text, hadSpeech: true).isEmpty
        else { return decode }
        return await Self.decode(samples, kit: kit, prompt: [])
    }

    private static func decode(_ samples: [Float], kit: WhisperKit, prompt promptTokens: [Int]) async -> WhisperDecode? {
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

/// Runs one job at a time and keeps at most one waiting. A newer request replaces the waiting one, which gets nil,
/// so audio from a pin that is already gone never queues ahead of the current recording. Cancelling a caller's task
/// hands back nil at once and withdraws its request, or cancels its job if it is running.
final class DecodeScheduler<Output: Sendable>: @unchecked Sendable {
    typealias Job = @Sendable ([Float]) async -> Output?

    private final class Request: @unchecked Sendable {
        let samples: [Float]
        let isCurrent: @Sendable () -> Bool
        var continuation: CheckedContinuation<Output?, Never>?
        var isCancelled = false

        init(samples: [Float], isCurrent: @escaping @Sendable () -> Bool) {
            self.samples = samples
            self.isCurrent = isCurrent
        }
    }

    private let lock = NSLock()
    private let job: Job
    private var running: (request: Request, task: Task<Void, Never>)?
    private var waiting: Request?

    init(job: @escaping Job) {
        self.job = job
    }

    func run(_ samples: [Float], isCurrent: @escaping @Sendable () -> Bool) async -> Output? {
        let request = Request(samples: samples, isCurrent: isCurrent)
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let replaced: Request? = lock.withLock {
                    request.continuation = continuation
                    if request.isCancelled { return request }
                    guard running != nil else {
                        start(request)
                        return nil
                    }
                    defer { waiting = request }
                    return waiting
                }
                replaced.map(Self.reject)
            }
        } onCancel: {
            // Taken under the lock, so a job finishing right now can't answer the caller a second time.
            let caller: CheckedContinuation<Output?, Never>? = lock.withLock {
                request.isCancelled = true
                if waiting === request {
                    waiting = nil
                } else if running?.request === request {
                    running?.task.cancel()
                } else {
                    return nil
                }
                defer { request.continuation = nil }
                return request.continuation
            }
            caller?.resume(returning: nil)
        }
    }

    /// Hands back nil, once.
    private static func reject(_ request: Request) {
        request.continuation?.resume(returning: nil)
        request.continuation = nil
    }

    /// Call with `lock` held.
    private func start(_ request: Request) {
        let task = Task { [job] in
            let wanted = request.isCurrent() && !Task.isCancelled
            let output = wanted ? await job(request.samples) : nil
            finish(request, with: output)
        }
        running = (request, task)
    }

    private func finish(_ request: Request, with output: Output?) {
        let deliverable = request.isCurrent() && !Task.isCancelled ? output : nil
        lock.withLock {
            request.continuation?.resume(returning: request.isCancelled ? nil : deliverable)
            request.continuation = nil
            running = nil
            if let next = waiting {
                waiting = nil
                start(next)
            }
        }
    }
}

/// A counter that a decode compares against before it starts and before it delivers. Read off the main actor.
final class DecodeGeneration: @unchecked Sendable {
    private let lock = NSLock()
    private var current = 0

    var value: Int { lock.withLock { current } }

    func advance() {
        lock.withLock { current += 1 }
    }

    func isCurrent(_ generation: Int) -> @Sendable () -> Bool {
        { [self] in value == generation }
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
            .replacingOccurrences(of: #"\([^)]*\)|\*[^*]*\*|[♪♫]+"#, with: " ", options: .regularExpression)
        let cleaned = removingBrackets(from: withoutTags)
        guard !cleaned.isEmpty else { return "" }
        if !hadSpeech, silencePhrases.contains(letters(cleaned)) { return "" }
        if letters(cleaned) == letters(WhisperRunner.vocabulary) { return "" }
        return cleaned
    }

    /// Without `[tags]`, including one cut off at either end like `[BLANK_AUDIO`. Empty when no word or number is left.
    /// Keeps `[REDACTED]`, so it also works on speech that was saved.
    static func removingBrackets(from text: String) -> String {
        let spoken = brackets.reduce(text) { $0.replacingOccurrences(of: $1, with: " ", options: .regularExpression) }
        return hasWords(spoken) ? join([spoken]) : ""
    }

    static func hasWords(_ text: String) -> Bool { text.contains { $0.isLetter || $0.isNumber } }

    /// A cut-off tag is a few words at most. Anything longer is speech, which only loses the bracket.
    private static let brackets = [
        #"\[(?!REDACTED\])[^\[\]]*\]"#,
        #"\[\s*(?:[\w'-]+\s+){0,2}[\w'-]*[.…]*\s*$"#,
        #"^\s*(?:[\w'-]+\s+){0,2}[\w'-]*\s*\]"#,
        #"\[(?!REDACTED\])|(?<!\[REDACTED)\]"#,
    ]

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
    private let runner: any WhisperTranscribing
    private let deliver: (Update) -> Void
    /// Receives final words with the sample they began at, including the last ones, read after recording stopped.
    var onCommit: (_ text: String, _ start: Int) -> Void = { _, _ in }
    /// Where the open segment, and so the next decode, starts.
    private(set) var segmentStart = 0
    /// Everything before this has been decoded or deliberately skipped.
    private(set) var decodedEnd = 0
    /// The open segment as last read, and where its first word begins.
    private var open = (text: "", start: 0)
    /// When the audio read last was heard. Decoding takes a moment, so this is earlier than when its words arrive.
    private(set) var heardUntil = Date.distantPast
    /// Moments up to which everything is to be read, oldest first. No decode reads past the first one.
    private var marks: [(end: Int, moment: Date)] = []
    /// Advanced by `discard()` and `cancel()`, so a decode under way can't bring back words.
    private let generation = DecodeGeneration()
    private var chain: Task<Void, Never>?
    private var decodes: [UUID: Task<Void, Never>] = [:]
    private var loop: Task<Void, Never>?

    init(store: AudioBufferStore, runner: any WhisperTranscribing, deliver: @escaping (Update) -> Void) {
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

    /// Forgets everything recorded so far, decoded or not, and drops any decode under way. Nothing said before this
    /// call can reach the transcript again.
    func discard() {
        generation.advance()
        let end = store.endIndex
        decodedEnd = end
        segmentStart = end
        open.text = ""
    }

    /// Reads what was heard up to now and nothing said after, however long the decodes ahead of it take.
    /// - Parameter moment: When its last word was heard at the latest.
    @discardableResult
    func settle(at moment: Date = Date()) -> Task<Void, Never> {
        marks.append((store.endIndex, moment))
        return enqueue(force: true)
    }

    /// Decodes whatever hasn't been, giving up after `timeout`. Keeps listening. Returns whether it got to the end.
    @discardableResult
    func flush(timeout: Duration, at moment: Date = Date()) async -> Bool {
        await settle(at: moment).value(within: timeout) != nil
    }

    /// Stops the periodic decode, reads the tail and commits it. Past `timeout` the unread part of the tail is given up
    /// for good, so it neither shows up late nor holds up the next recording.
    /// - Parameter stoppedAt: When the microphone was turned off.
    func finish(timeout: Duration, stoppedAt: Date = Date()) async {
        loop?.cancel()
        loop = nil
        if await !flush(timeout: timeout, at: stoppedAt) { cancel() }
        commitOpen()
    }

    private func commitOpen() {
        guard !open.text.isEmpty else { return }
        commit(open.text, start: open.start)
        open.text = ""
    }

    private func commit(_ text: String, start: Int) {
        onCommit(text, start)
        deliver(.committed(text))
    }

    /// Stops listening and cancels every decode, queued or running.
    func cancel() {
        loop?.cancel()
        loop = nil
        generation.advance()
        decodes.values.forEach { $0.cancel() }
        decodes.removeAll()
        marks.removeAll()
        chain = nil
    }

    private func enqueue(force: Bool) -> Task<Void, Never> {
        let previous = chain
        let id = UUID()
        let decode = Task { [weak self] in
            await previous?.value
            await self?.decodeOnce(force: force)
            self?.decodes[id] = nil
        }
        decodes[id] = decode
        chain = decode
        return decode
    }

    private func decodeOnce(force: Bool) async {
        guard !Task.isCancelled else { return }
        let mark = marks.isEmpty ? nil : marks.removeFirst()
        // A periodic decode got to the mark this one was for.
        guard mark != nil || !force else { return }
        let end = mark?.end ?? store.endIndex
        guard end - decodedEnd >= (mark == nil ? Self.decodeStride : 1) else { return }
        let (start, window) = store.samples(from: max(segmentStart, end - Self.maxWindow), to: end)
        segmentStart = start
        let hadSpeech = AudioLevel.containsSpeech(window[...])
        guard hadSpeech else {
            commitOpen()
            // Nothing said since the segment began: skip the decode, keeping a little audio before what comes next.
            decodedEnd = end
            segmentStart = max(start, end - Self.leadIn)
            return
        }
        let current = generation.value
        guard let decode = await runner.transcribe(window, isCurrent: generation.isCurrent(current)),
              generation.value == current, !Task.isCancelled
        else { return }
        let plan = LiveSegmentPlanner.plan(
            decode,
            hadSpeech: hadSpeech,
            start: start,
            end: end,
            endsInPause: AudioLevel.endsInSilence(window, seconds: LiveSegmentPlanner.pauseSeconds)
        )
        decodedEnd = end
        heardUntil = mark?.moment ?? store.date(of: end)
        segmentStart = plan.nextStart
        if let committed = plan.committed { commit(committed, start: start + AudioLevel.speechStart(in: window[...])) }
        let tail = window[min(plan.nextStart - start, window.count)...]
        open = (plan.open, start + AudioLevel.speechStart(in: tail))
        deliver(.open(plan.open))
    }
}
