import Foundation
#if canImport(FoundationModels)
import FoundationModels
#endif

/// Whether this Mac can polish highlights right now.
public enum OnDeviceAvailability: Equatable, Sendable {
    case available
    case unavailable(reason: String)

    public var isAvailable: Bool { self == .available }
}

/// What was said about a highlight, and where. `OnDeviceTicketStructurer` redacts all of it before the model sees it.
public struct TicketInput: Equatable, Sendable {
    public var note: String
    public var windowTitle: String?
    public var url: String?
    public var componentHint: String?
    /// Oldest first.
    public var reproSteps: [String]

    public init(
        note: String,
        windowTitle: String? = nil,
        url: String? = nil,
        componentHint: String? = nil,
        reproSteps: [String] = []
    ) {
        self.note = note
        self.windowTitle = windowTitle
        self.url = url
        self.componentHint = componentHint
        self.reproSteps = reproSteps
    }

    /// Prefers the raw transcript, so polishing again starts from what was said rather than from an earlier polish.
    init(_ pin: PinItem) {
        self.init(
            note: pin.rawVoiceTranscript ?? pin.inOwnText().note,
            windowTitle: pin.windowTitle,
            url: pin.url,
            componentHint: pin.componentHint,
            reproSteps: pin.reproSteps.compactMap(AppContextNaming.summaryWithoutBrowser)
        )
    }
}

public struct StructuredTicketResult: Equatable, Sendable {
    public var title: String
    public var note: String
    /// Empty when the user didn't say what should happen instead.
    public var expectedBehavior: String
    public var type: PinType?

    public init(title: String, note: String, expectedBehavior: String = "", type: PinType? = nil) {
        self.title = title
        self.note = note
        self.expectedBehavior = expectedBehavior
        self.type = type
    }
}

/// What was said during a whole session, and about which apps and websites. Redacted like `TicketInput`.
public struct SessionTitleInput: Equatable, Sendable {
    public var speech: String
    /// Most used first. Never a web browser: the model takes one it doesn't know for the app being tested.
    public let appNames: [String]

    public init(speech: String, appNames: [String] = []) {
        self.speech = speech
        self.appNames = appNames.filter { !AppContextNaming.isBrowser(appName: $0) }
    }

    init(_ session: QASession) {
        self.init(speech: session.titleSource, appNames: session.productNames)
    }
}

/// Turns what was said about a highlight into a ticket, and what was said in a session into its title.
public protocol TicketPolishing: Sendable {
    /// Must return right away; the UI asks on the main thread.
    var availability: OnDeviceAvailability { get }
    /// Throws when there is nothing better than what the highlight already says. Stops early when cancelled.
    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult
    /// A few words on what the session is about, or nil when nothing said gives it a good name.
    func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String?
}

extension TicketPolishing {
    public func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String? { nil }
}

/// Polishes with Apple's on-device model: no network, no key, no download. Secrets are redacted on the way in and on
/// the way out.
public struct OnDeviceTicketStructurer: TicketPolishing {
    /// What the model fills in.
    struct Draft: Sendable {
        var title: String
        var observed: String
        var expectedBehavior: String
        var kind: String
    }

    enum Failure: Error { case unavailable, nothingSaid, timedOut, unusable }

    /// Together with the instructions, far below the model's 4,096-token window in any language.
    static let speechLimit = 1_200
    static let contextLimit = 300

    private let timeout: Duration
    private let titleTimeout: Duration
    private let checkAvailability: @Sendable () -> OnDeviceAvailability
    private let generate: @Sendable (_ prompt: String) async throws -> Draft
    private let generateTitle: @Sendable (_ prompt: String) async throws -> String

    public init() {
        self.init(
            timeout: .seconds(8), titleTimeout: .seconds(6), availability: Self.systemAvailability,
            generate: Self.generateWithSystemModel, generateTitle: Self.generateTitleWithSystemModel
        )
    }

    init(
        timeout: Duration = .seconds(8),
        titleTimeout: Duration = .seconds(6),
        availability: @escaping @Sendable () -> OnDeviceAvailability,
        generate: @escaping @Sendable (_ prompt: String) async throws -> Draft = { _ in throw Failure.unavailable },
        generateTitle: @escaping @Sendable (_ prompt: String) async throws -> String = { _ in throw Failure.unavailable }
    ) {
        self.timeout = timeout
        self.titleTimeout = titleTimeout
        checkAvailability = availability
        self.generate = generate
        self.generateTitle = generateTitle
    }

    public var availability: OnDeviceAvailability { checkAvailability() }

    public func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult {
        guard availability.isAvailable else { throw Failure.unavailable }
        let speech = SecretRedactor.redactLabelled(ticket.note).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !speech.isEmpty else { throw Failure.nothingSaid }
        let prompt = Self.prompt(speech: speech, ticket: ticket)
        return try Self.result(from: await Self.answer(within: timeout) { [generate] in try await generate(prompt) }, speech: speech)
    }

    public func summarizeSessionTitle(for input: SessionTitleInput) async throws -> String? {
        guard availability.isAvailable else { throw Failure.unavailable }
        let speech = String(Self.singleLine(input.speech).prefix(Self.speechLimit))
        guard WhisperTextFilter.hasWords(speech) else { return nil }
        let apps = Self.singleLine(input.appNames.prefix(3).joined(separator: ", ")).prefix(100)
        let prompt = (apps.isEmpty ? "" : "What they were testing, most used first: \(apps)\n\n") + "What the tester said:\n\(speech)"
        let draft = try await Self.answer(within: titleTimeout) { [generateTitle] in try await generateTitle(prompt) }
        return Self.sessionTitle(from: draft, speech: speech, apps: String(apps))
    }

    /// Stops the model on timeout and on cancellation, not just the wait for it.
    private static func answer<Answer: Sendable>(
        within timeout: Duration, _ generate: @escaping @Sendable () async throws -> Answer
    ) async throws -> Answer {
        let work = Task {
            do { return Result<Answer, any Error>.success(try await generate()) } catch { return .failure(error) }
        }
        defer { work.cancel() }
        let outcome = await work.value(within: timeout)
        try Task.checkCancellation()
        guard let outcome else { throw Failure.timedOut }
        return try outcome.get()
    }

    private static func singleLine(_ text: String) -> String {
        SecretRedactor.redactLabelled(text).split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    // MARK: Prompt

    /// Everything is redacted before it is cut, so a cut can't hide part of a secret from the redactor.
    static func prompt(speech: String, ticket: TicketInput) -> String {
        func line(_ label: String, _ text: String?, limit: Int) -> String? {
            let clean = singleLine(text ?? "")
            return clean.isEmpty ? nil : "\(label): \(clean.prefix(limit))"
        }
        let context = [
            line("Window", ticket.windowTitle, limit: 80),
            line("Page", ticket.url.map(SecretRedactor.sanitizeURL), limit: 100),
            line("Component", ticket.componentHint, limit: 60),
        ].compactMap(\.self) + ticket.reproSteps.suffix(3).compactMap { line("Did", $0, limit: 60) }
        let said = "What the tester said:\n\(speech.prefix(speechLimit))"
        guard !context.isEmpty else { return said }
        return "Where they were, for reference only:\n\(context.joined(separator: "\n").prefix(contextLimit))\n\n\(said)"
    }

    static let instructions = """
        You turn a tester's spoken feedback about an app into a short ticket for an engineer.
        Rewrite only what the tester said. Keep every product, feature, page and button name they mentioned.
        Never add causes, error codes, labels, steps or expectations they did not say.
        Drop filler, hesitation and small talk. Be plain and direct.
        """

    static let titleInstructions = """
        You name a recorded walkthrough of an app, so the tester can find it again in a list.
        Say which part of the app it is about and what is wrong or wanted, in 3 to 7 words, like a headline.
        Start with the name of what they were testing if it is given, like "Name: headline". Use the tester's own words.
        Never add a topic, cause or error they did not mention.
        """

    // MARK: Result

    /// Nil unless it is a short, concrete name made from what was said. Left with nothing but small talk, the model makes
    /// up a topic.
    private static func sessionTitle(from draft: String, speech: String, apps: String) -> String? {
        let edges = CharacterSet.whitespaces.union(CharacterSet(charactersIn: "\"'“”‘’`*.,;:!"))
        let title = singleLine(draft).trimmingCharacters(in: edges)
        let words = title.split(separator: " ").filter { WhisperTextFilter.hasWords(String($0)) }
        guard (3...7).contains(words.count), !title.contains(SecretRedactor.placeholder), !contradicts(title, speech),
              isAbout(title, speech, apps: apps), !AppContextNaming.namesUnspokenBrowser(title, speech: speech),
              title.range(of: #"(?i)\b(?:not sure why|just testing|all ?right)\b"#, options: .regularExpression) == nil
        else { return nil }
        return title
    }

    private static func result(from draft: Draft, speech: String) throws -> StructuredTicketResult {
        // Scrubbed before they are tidied or cut.
        let title = VoiceFeedbackStructurer.title(from: SecretRedactor.redactLabelled(draft.title))
        var note = VoiceFeedbackStructurer.structure(SecretRedactor.redactLabelled(draft.observed)).note
        var expected = VoiceFeedbackStructurer.structure(SecretRedactor.redactLabelled(draft.expectedBehavior)).note
        guard !title.isEmpty, !note.isEmpty, !contradicts(title, speech), !contradicts(note, speech),
              !AppContextNaming.namesUnspokenBrowser(title, speech: speech),
              !AppContextNaming.namesUnspokenBrowser(note, speech: speech)
        else {
            throw Failure.unusable
        }
        if isFragment(expected) || contradicts(expected, speech) || !isWish(expected, statedIn: speech)
            || AppContextNaming.namesUnspokenBrowser(expected, speech: speech) { expected = "" }
        // The model never saw the end of it, so its summary would lose what was said there.
        if speech.count > speechLimit { note = VoiceFeedbackStructurer.structure(speech).note }
        return StructuredTicketResult(
            title: title,
            note: note,
            expectedBehavior: expected,
            type: PinType(rawValue: draft.kind)
        )
    }

    /// Whether `text` stops in the middle of saying what should happen. "It should work." doesn't, "from other" does.
    private static func isFragment(_ text: String) -> Bool {
        let words = SentenceEnd.words(text).filter { WhisperTextFilter.hasWords(String($0)) }
        guard words.count >= 2, let first = words.first, let last = words.last, !SentenceEnd.isOpenEnded(last) else { return true }
        guard words.count < 4 else { return false }
        return SentenceEnd.isOpenEnded(first) && !["a", "an", "the"].contains(first.lowercased())
            || wantsMore.contains(last.lowercased().filter(\.isLetter))
    }

    /// Words that few short sentences end on.
    private static let wantsMore: Set = [
        "other", "another", "take", "get", "make", "use", "have", "need", "want", "give", "put", "add", "let", "be", "should",
        "must", "could", "would", "can", "in", "into", "at", "by", "its", "their", "than",
    ]

    /// The model likes to turn "it's cut off" into "it should be fully visible". An expectation only counts when the
    /// tester voiced one, mostly in the same words.
    private static func isWish(_ expected: String, statedIn speech: String) -> Bool {
        speech.range(of: wish, options: .regularExpression) != nil
            && isMostlySaid(expected.replacing(/(?i)\bshould/, with: ""), in: speech)
    }

    /// Compares longer words by how they start, so "remembers" matches "remember".
    private static func isMostlySaid(_ text: String, in speech: String) -> Bool {
        let said = Set(stems(speech))
        let words = stems(text)
        return words.count { said.contains($0) } * 4 >= words.count * 3
    }

    private static func stems(_ text: String) -> [Substring] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 4 }.map { $0.prefix(4) }
    }

    /// Whether `title` has something from `speech` in it, and little that is neither from there nor an app's name.
    private static func isAbout(_ title: String, _ speech: String, apps: String) -> Bool {
        let topic = title.replacing(/(?i)\b(?:issue|problem)s?\b/, with: "")
        return !Set(stems(topic)).isDisjoint(with: stems(speech)) && isMostlySaid(topic, in: "\(speech) \(apps)")
    }

    private static let wish =
        #"(?i)\b(?:should(?:n['’]t)?|supposed to|ought|must|wants?|wanted|expect\w*|needs?|would|could|wish|hop(?:e|ing)|instead|prefer|rather|please|let me|make it)\b"#

    /// Whether `text` says something `speech` rules out. Only what was said counts: a number in the page address isn't
    /// the tester's.
    private static func contradicts(_ text: String, _ speech: String) -> Bool {
        inventsNumber(text, speech) || turnsAround(text, speech)
    }

    /// Whole numbers only, so 503 isn't found in 15033. Small ones may have been transcribed as words.
    private static func inventsNumber(_ text: String, _ speech: String) -> Bool {
        func numbers(_ text: String) -> Set<Substring> { Set(text.split { !$0.isNumber }) }
        let words = Set(speech.lowercased().split { !$0.isLetter })
        return numbers(text).subtracting(numbers(speech)).contains { number in
            guard let value = Int(number), smallNumbers.indices.contains(value) else { return true }
            return !words.contains(smallNumbers[value])
        }
    }

    private static let smallNumbers: [Substring] = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
    ]

    /// Whether `text` uses a word where `speech` only has its opposite.
    private static func turnsAround(_ text: String, _ speech: String) -> Bool {
        func says(_ word: String, _ text: String) -> Bool {
            text.range(of: "(?i)\\b(?:\(word))\\b", options: .regularExpression) != nil
        }
        return opposites.contains { one, other in
            [(one, other), (other, one)].contains { word, opposite in
                says(word, text) && !says(word, speech) && says(opposite, speech)
            }
        }
    }

    private static let opposites = [
        ("up", "down"),
        ("show(?:s|n|ed|ing)?", "hid(?:e|es|den|ing)?"),
        ("open(?:s|ed|ing)?", "clos(?:e|es|ed|ing)"),
        ("enabl(?:e|es|ed|ing)", "disabl(?:e|es|ed|ing)"),
    ]

    // MARK: System model

    @Sendable private static func systemAvailability() -> OnDeviceAvailability {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) { return OnDeviceAvailability(SystemLanguageModel.default.availability) }
        #endif
        return .unavailable(reason: "Requires macOS 26 or later.")
    }

    @Sendable private static func generateWithSystemModel(_ prompt: String) async throws -> Draft {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return try await respond(to: prompt, as: GeneratedTicket.self, instructions: instructions, maxTokens: 600).draft
        }
        #endif
        throw Failure.unavailable
    }

    @Sendable private static func generateTitleWithSystemModel(_ prompt: String) async throws -> String {
        #if canImport(FoundationModels)
        if #available(macOS 26.0, *) {
            return try await respond(
                to: prompt, as: SessionTitleDraft.self, instructions: titleInstructions, maxTokens: 60
            ).title
        }
        #endif
        throw Failure.unavailable
    }

    #if canImport(FoundationModels)
    @available(macOS 26.0, *)
    private static func respond<Content: Generable>(
        to prompt: String, as type: Content.Type, instructions: String, maxTokens: Int
    ) async throws -> Content {
        try await LanguageModelSession(instructions: instructions).respond(
            to: prompt,
            generating: type,
            options: GenerationOptions(sampling: .greedy, maximumResponseTokens: maxTokens)
        ).content
    }
    #endif
}

#if canImport(FoundationModels)
@available(macOS 26.0, *)
extension OnDeviceAvailability {
    init(_ availability: SystemLanguageModel.Availability) {
        self = switch availability {
        case .available: .available
        case .unavailable(.deviceNotEligible): .unavailable(reason: "This Mac doesn’t support Apple Intelligence.")
        case .unavailable(.appleIntelligenceNotEnabled):
            .unavailable(reason: "Turn on Apple Intelligence in System Settings to use this.")
        case .unavailable(.modelNotReady):
            .unavailable(reason: "Apple Intelligence is still getting ready. Try again in a little while.")
        case .unavailable: .unavailable(reason: "Apple Intelligence isn’t available right now.")
        }
    }
}

/// What `@Generable` and `@Guide` would write. By hand because their macro plugin ships only with Xcode, and Pinpoint
/// builds with the Command Line Tools.
@available(macOS 26.0, *)
private struct GeneratedTicket: Generable {
    let draft: OnDeviceTicketStructurer.Draft

    static var generationSchema: GenerationSchema {
        GenerationSchema(type: Self.self, description: "A ticket made only from what the tester said", properties: [
            .init(
                name: "observed",
                description: """
                    Summarize the tester's main point in 1 to 3 clear, complete sentences. Include what is wrong or missing \
                    AND the key context they mentioned, keeping every product, feature, page and button name.
                    """,
                type: String.self
            ),
            .init(
                name: "expectedBehavior",
                description: """
                    If the tester explained what should happen instead or what they want built, summarize that complete goal \
                    clearly in 1 to 2 sentences. Never output a cut-off fragment. Leave empty if they did not state what \
                    should happen instead.
                    """,
                type: String.self
            ),
            .init(
                name: "title",
                description: "The concrete issue in at most 65 characters, without an opener like \"All right\" or \"Not sure why\"",
                type: String.self
            ),
            .init(
                name: "kind",
                description: "bug: something is broken. uxPolish: it works but looks or feels off. idea: a suggestion for something new",
                type: String.self,
                guides: [.anyOf(PinType.allCases.map(\.rawValue))]
            ),
        ])
    }

    init(_ content: GeneratedContent) throws {
        draft = OnDeviceTicketStructurer.Draft(
            title: try content.value(forProperty: "title"),
            observed: try content.value(forProperty: "observed"),
            expectedBehavior: try content.value(forProperty: "expectedBehavior"),
            kind: try content.value(forProperty: "kind")
        )
    }

    var generatedContent: GeneratedContent {
        GeneratedContent(properties: [
            "observed": draft.observed,
            "expectedBehavior": draft.expectedBehavior,
            "title": draft.title,
            "kind": draft.kind,
        ])
    }
}

@available(macOS 26.0, *)
private struct SessionTitleDraft: Generable {
    let title: String

    static var generationSchema: GenerationSchema {
        GenerationSchema(type: Self.self, description: "The name of a recorded walkthrough", properties: [
            .init(
                name: "title",
                description: "3 to 7 concrete words. No quotes, no full stop, no filler like \"Not sure why\" or \"Just testing\"",
                type: String.self
            ),
        ])
    }

    init(_ content: GeneratedContent) throws { title = try content.value(forProperty: "title") }

    var generatedContent: GeneratedContent { GeneratedContent(properties: ["title": title]) }
}
#endif
