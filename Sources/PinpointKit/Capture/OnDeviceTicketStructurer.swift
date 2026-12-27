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
            note: pin.rawVoiceTranscript ?? pin.note,
            windowTitle: pin.windowTitle,
            url: pin.url,
            componentHint: pin.componentHint,
            reproSteps: pin.reproSteps.map(\.summary)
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

/// Turns what was said about a highlight into a ticket.
public protocol TicketPolishing: Sendable {
    /// Must return right away; the UI asks on the main thread.
    var availability: OnDeviceAvailability { get }
    /// Throws when there is nothing better than what the highlight already says. Stops early when cancelled.
    func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult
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
    private let checkAvailability: @Sendable () -> OnDeviceAvailability
    private let generate: @Sendable (_ prompt: String) async throws -> Draft

    public init() {
        self.init(timeout: .seconds(8), availability: Self.systemAvailability, generate: Self.generateWithSystemModel)
    }

    init(
        timeout: Duration,
        availability: @escaping @Sendable () -> OnDeviceAvailability,
        generate: @escaping @Sendable (_ prompt: String) async throws -> Draft
    ) {
        self.timeout = timeout
        checkAvailability = availability
        self.generate = generate
    }

    public var availability: OnDeviceAvailability { checkAvailability() }

    public func polish(_ ticket: TicketInput) async throws -> StructuredTicketResult {
        guard availability.isAvailable else { throw Failure.unavailable }
        let speech = SecretRedactor.redact(ticket.note).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !speech.isEmpty else { throw Failure.nothingSaid }
        let prompt = Self.prompt(speech: speech, ticket: ticket)

        let work = Task { [generate] in
            do { return Result<Draft, any Error>.success(try await generate(prompt)) } catch { return .failure(error) }
        }
        // Stops the model on timeout and on cancellation, not just the wait for it.
        defer { work.cancel() }
        let outcome = await work.value(within: timeout)
        try Task.checkCancellation()
        guard let outcome else { throw Failure.timedOut }
        return try Self.result(from: outcome.get(), speech: speech, prompt: prompt)
    }

    // MARK: Prompt

    /// Everything is redacted before it is cut, so a cut can't hide part of a secret from the redactor.
    static func prompt(speech: String, ticket: TicketInput) -> String {
        func line(_ label: String, _ text: String?, limit: Int) -> String? {
            let clean = SecretRedactor.redact(text ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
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

    // MARK: Result

    private static func result(from draft: Draft, speech: String, prompt: String) throws -> StructuredTicketResult {
        // Both redact before they tidy or cut.
        let title = VoiceFeedbackStructurer.title(from: draft.title)
        var note = VoiceFeedbackStructurer.structure(draft.observed).note
        var expected = VoiceFeedbackStructurer.structure(draft.expectedBehavior).note
        guard !title.isEmpty, !note.isEmpty, !inventsCode(title, prompt), !inventsCode(note, prompt) else {
            throw Failure.unusable
        }
        if inventsCode(expected, prompt) || !isWish(expected, statedIn: speech) { expected = "" }
        // The model never saw the end of it, so its summary would lose what was said there.
        if speech.count > speechLimit { note = VoiceFeedbackStructurer.structure(speech).note }
        return StructuredTicketResult(
            title: title,
            note: note,
            expectedBehavior: expected,
            type: PinType(rawValue: draft.kind)
        )
    }

    /// The model likes to turn "it's cut off" into "it should be fully visible". An expectation only counts when the
    /// tester voiced one, mostly in the same words.
    private static func isWish(_ expected: String, statedIn speech: String) -> Bool {
        guard speech.range(of: wish, options: .regularExpression) != nil else { return false }
        // Compared by how they start, so "remembers" matches "remember".
        func stems(_ text: String) -> [Substring] {
            text.lowercased().split { !$0.isLetter && !$0.isNumber }.filter { $0.count >= 4 }.map { $0.prefix(4) }
        }
        let said = Set(stems(speech))
        let words = stems(expected).filter { $0 != "shou" }
        return words.count { said.contains($0) } * 4 >= words.count * 3
    }

    private static let wish =
        #"(?i)\b(?:should(?:n['’]t)?|supposed to|ought|must|wants?|wanted|expect\w*|needs?|would|could|wish|hop(?:e|ing)|instead|prefer|rather|please|let me|make it)\b"#

    /// Whether `text` has a number like an error code that was never in `source`.
    private static func inventsCode(_ text: String, _ source: String) -> Bool {
        text.split { !$0.isNumber }.contains { $0.count >= 3 && !source.contains($0) }
    }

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
            let session = LanguageModelSession(instructions: instructions)
            return try await session.respond(
                to: prompt,
                generating: GeneratedTicket.self,
                options: GenerationOptions(sampling: .greedy, maximumResponseTokens: 600)
            ).content.draft
        }
        #endif
        throw Failure.unavailable
    }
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
                description: "One to three sentences on what went wrong or felt off, with every name the tester used",
                type: String.self
            ),
            .init(
                name: "expectedBehavior",
                description: "What the tester said should happen instead. An empty string if they didn't say",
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
#endif
