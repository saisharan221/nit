import Foundation
@preconcurrency import WhisperKit

/// Downloads, loads and removes the local Whisper model. Files live only in `~/.renn/models`: the Core ML model
/// under `argmaxinc/whisperkit-coreml/<variant>` and its tokenizer under `openai/<name>`.
@MainActor
public final class WhisperModelManager: ObservableObject {
    public enum Status: Equatable, Sendable {
        case notDownloaded
        case downloading(Double)
        /// Being loaded onto the Neural Engine. The first load after a download takes longer.
        case loading
        /// Downloaded. It is in memory only around the time it is used.
        case ready
        case failed(String)
    }

    /// How the model is fetched and loaded; replaced in tests.
    struct Backend: Sendable {
        var fetch: @Sendable (WhisperModelVariant, URL, @escaping @Sendable (Double) -> Void) async throws -> Void
        var load: @Sendable (WhisperModelVariant, URL) async throws -> any WhisperTranscribing

        static let live = Backend(fetch: WhisperModelManager.fetch, load: WhisperModelManager.loadKit)
    }

    @Published public private(set) var status = Status.notDownloaded
    @Published public private(set) var variant: WhisperModelVariant
    /// Deleting files, after any download or load in progress has stopped.
    @Published public private(set) var isRemoving = false
    /// The model in memory. Nil until it is needed, and again once it has been idle for `idleTimeout`.
    private(set) var runner: (any WhisperTranscribing)?
    /// Whether this is the speech engine the user chose. Once it isn't, a download stops. A recording that still has to be
    /// read with it goes on with that download by itself.
    @Published var isChosen = true {
        didSet { if oldValue, !isChosen { stop() } }
    }
    /// Whether the model will be needed soon, so it stays loaded however long it has been idle.
    var isNeeded: () -> Bool = { false }
    /// The user removed the model; dictation won't fetch it again until they download it. The host persists this.
    public private(set) var isRemovedByUser: Bool
    public var onRemovedByUserChange: ((Bool) -> Void)?

    private let baseURL: URL
    private let backend: Backend
    private let idleTimeout: Duration
    private var unloading: Task<Void, Never>?
    private var work: Task<Void, Never>?
    /// What was cancelled last, which may need a moment to let go of its files.
    private var interrupted: Task<Void, Never>?
    private var removal: Task<Void, Never>?
    /// Bumped whenever `work` is replaced, so a superseded download or load can't report back.
    private(set) var generation = 0

    public convenience init(
        variant: WhisperModelVariant,
        baseURL: URL = SessionStore.defaultBaseURL,
        removedByUser: Bool = false
    ) {
        self.init(variant: variant, baseURL: baseURL, removedByUser: removedByUser, backend: .live)
    }

    init(
        variant: WhisperModelVariant,
        baseURL: URL,
        removedByUser: Bool = false,
        backend: Backend,
        idleTimeout: Duration = .seconds(300)
    ) {
        self.variant = variant
        self.baseURL = baseURL
        self.backend = backend
        self.idleTimeout = idleTimeout
        isRemovedByUser = removedByUser
        status = Self.isDownloaded(variant, in: baseURL) ? .ready : .notDownloaded
    }

    public var isDownloaded: Bool { Self.isDownloaded(variant, in: baseURL) }

    /// Anything of this model on disk, complete or not, that Remove Model would delete.
    public var hasFilesOnDisk: Bool {
        FileManager.default.fileExists(atPath: Self.modelFolder(variant, in: baseURL).path)
            || FileManager.default.fileExists(atPath: Self.tokenizerFolder(variant, in: baseURL).path)
    }

    /// Loads the model in the background if it's on disk.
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

    /// The model, loaded or even downloaded first if need be. Throws why there is none.
    func loadedRunner() async throws -> any WhisperTranscribing {
        while true {
            try Task.checkCancellation()
            if let runner { return runner }
            downloadIfWanted()
            guard let current = removal ?? work else { throw NitError.voiceUnavailable("the Whisper model isn't downloaded.") }
            // Unlike `current.value`, this returns when the caller is cancelled in the middle of a long download.
            _ = await current.value(within: .seconds(3600))
            // Another model was chosen, or this one is only now being fetched again.
            if removal != nil || work != nil { continue }
            if case .failed(let reason) = status { throw NitError.transcriptionFailed(reason) }
        }
    }

    /// Frees the model's memory after `idleTimeout`, counted from the latest call.
    func unloadWhenIdle() {
        unloading?.cancel()
        unloading = Task { [weak self, idleTimeout] in
            try? await Task.sleep(for: idleTimeout)
            guard !Task.isCancelled, let self, !isNeeded() else { return }
            unload()
        }
    }

    /// Frees the model's memory. It loads again the next time it is needed.
    func unload() { runner = nil }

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
        cancelWork()
        runner = nil
        setRemovedByUser(true)
        isRemoving = true
        let removal = Task { [self, variant, baseURL, interrupted] in
            await interrupted?.value
            let result = await Task.detached(priority: .utility) {
                Result { try Self.deleteFiles(of: variant, in: baseURL) }
            }.value
            isRemoving = false
            self.removal = nil
            // Another model was chosen meanwhile; its own files are untouched.
            guard self.variant == variant else {
                return status = isDownloaded ? .ready : .notDownloaded
            }
            switch result {
            case .success: status = .notDownloaded
            case .failure(let error): status = .failed("Couldn't remove the model: \(error.localizedDescription)")
            }
        }
        self.removal = removal
        await removal.value
    }

    /// For the first session: fetches the model unless the user removed it in Settings.
    func downloadIfWanted() {
        guard !isRemovedByUser else { return }
        download()
    }

    /// Whether the guide offers it. One the user removed is theirs to bring back, in Settings.
    var isOffered: Bool { isChosen && (isDownloaded || !isRemovedByUser) }

    /// Downloads the model ahead of the first recording, if it is still the one to use by now.
    func fetchAhead() {
        guard isOffered, !isDownloaded || status == .notDownloaded else { return }
        download()
    }

    /// Switches models. The new one is loaded when it is needed, and the old one stays on disk.
    public func select(_ newVariant: WhisperModelVariant) {
        guard newVariant != variant else { return }
        variant = newVariant
        stop()
    }

    private func stop() {
        cancelWork()
        runner = nil
        status = isDownloaded ? .ready : .notDownloaded
    }

    private func setRemovedByUser(_ removed: Bool) {
        guard removed != isRemovedByUser else { return }
        isRemovedByUser = removed
        onRemovedByUserChange?(removed)
    }

    private func cancelWork() {
        generation += 1
        work?.cancel()
        interrupted = work ?? interrupted
        work = nil
    }

    private func run(_ job: @escaping @Sendable (_ report: @escaping @Sendable (Status) -> Void) async throws -> any WhisperTranscribing) {
        generation += 1
        let current = generation
        let report: @Sendable (Status) -> Void = { status in
            Task { @MainActor [weak self] in
                guard let self, self.generation == current else { return }
                self.status = status
            }
        }
        work = Task { [weak self, interrupted] in
            // Two downloads at once would write the same files.
            await interrupted?.value
            guard !Task.isCancelled else { return }
            let background = Task.detached(priority: .utility) { () -> Result<any WhisperTranscribing, any Error> in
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
                unloadWhenIdle()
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
    private nonisolated static let completeMarker = ".renn-complete"
    /// In models downloaded when Renn was called Nit or Pinpoint.
    private nonisolated static let formerCompleteMarkers = [".nit-complete", ".pinpoint-complete"]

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

    /// Has a model that Nit or Pinpoint finished downloading count as downloaded.
    nonisolated static func renameFormerMarkers(in baseURL: URL) throws {
        for variant in WhisperModelVariant.allCases {
            let folder = modelFolder(variant, in: baseURL)
            guard let former = formerCompleteMarkers.map(folder.appendingPathComponent)
                .first(where: { FileManager.default.fileExists(atPath: $0.path) }) else { continue }
            try FileManager.default.moveItem(at: former, to: folder.appendingPathComponent(completeMarker))
        }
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
                throw NitError.voiceUnavailable("the Whisper tokenizer settings are damaged.")
            }
            config = parsed
        }
        if let name = config["tokenizer_class"] as? String, !name.isEmpty { return }
        config["tokenizer_class"] = "WhisperTokenizer"
        try JSONSerialization.data(withJSONObject: config, options: [.prettyPrinted, .sortedKeys]).write(to: file, options: .atomic)
    }

    /// WhisperKit's Hub client puts everything under `<downloadBase>/models/<repo>`, so `~/.renn` as the base
    /// keeps it all in `~/.renn/models`.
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
    ) async throws -> any WhisperTranscribing {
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

    private nonisolated static func loadKit(_ variant: WhisperModelVariant, in baseURL: URL) async throws -> any WhisperTranscribing {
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

/// Some words and when they were said, in seconds from the start of the audio they came from.
struct TimedSpeech: Sendable, Equatable {
    let start: Double
    let end: Double
    let text: String
}

/// Turns 16 kHz samples into words.
protocol WhisperTranscribing: Sendable {
    /// Reads all of `samples` once: one of `AudioWindows`, never longer.
    func transcribe(_ samples: [Float]) async throws -> [TimedSpeech]
}

/// Owns a loaded WhisperKit pipeline. Give it one recording at a time.
final class WhisperRunner: WhisperTranscribing, @unchecked Sendable {
    /// Names Whisper mostly gets wrong otherwise. A prompt biases spelling without forcing words in.
    static let vocabulary = "Renn, GitHub, Linear, Figma, MCP, API, modal, dropdown, sidebar, localhost, staging."

    private let kit: WhisperKit
    private let promptTokens: [Int]

    /// - Parameter usesVocabulary: Only for models it helps; `base.en` returns nothing at all with a prompt.
    init(kit: WhisperKit, usesVocabulary: Bool) {
        self.kit = kit
        let tokenizer = usesVocabulary ? kit.tokenizer : nil
        promptTokens = tokenizer.map { tokenizer in
            tokenizer.encode(text: " " + Self.vocabulary).filter { $0 < tokenizer.specialTokens.specialTokenBegin }
        } ?? []
    }

    func transcribe(_ samples: [Float]) async throws -> [TimedSpeech] {
        // WhisperKit stops a second before the end, where it would otherwise make things up.
        let padded = samples + [Float](repeating: 0, count: PCMResampler.sampleRate)
        return try await decode(padded).map { segment in
            let range = [segment.start, segment.end].map { min(max(0, Int($0 * Float(PCMResampler.sampleRate))), padded.count) }
            let heard = padded[range[0]..<max(range[0], range[1])]
            return TimedSpeech(
                start: Double(segment.start),
                end: Double(segment.end),
                text: WhisperTextFilter.clean(segment.text, hadSpeech: AudioLevel.containsSpeech(heard))
            )
        }
    }

    private func decode(_ samples: [Float]) async throws -> [TranscriptionSegment] {
        let segments = try await decode(samples, prompt: promptTokens)
        // A prompt occasionally makes Whisper skip real speech; the plain decode is the safer second opinion.
        guard !promptTokens.isEmpty,
              WhisperTextFilter.clean(WhisperTextFilter.join(segments.map(\.text)), hadSpeech: true).isEmpty
        else { return segments }
        return try await decode(samples, prompt: [])
    }

    private func decode(_ samples: [Float], prompt: [Int]) async throws -> [TranscriptionSegment] {
        let options = DecodingOptions(
            task: .transcribe,
            language: "en",
            temperature: 0,
            temperatureFallbackCount: 1,
            usePrefillPrompt: true,
            skipSpecialTokens: true,
            withoutTimestamps: false,
            promptTokens: prompt.isEmpty ? nil : prompt,
            suppressBlank: true,
            chunkingStrategy: ChunkingStrategy.none
        )
        return try await kit.transcribe(audioArray: samples, decodeOptions: options).flatMap(\.segments)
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
