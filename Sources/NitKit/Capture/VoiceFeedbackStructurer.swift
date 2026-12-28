import Foundation

/// Rambling speech, tidied into pin fields.
public struct VoiceFeedback: Equatable, Sendable {
    public var title: String
    public var note: String
    /// What was passed in, word for word except for secrets.
    public var rawVoiceTranscript: String
}

/// Turns dictation into a title and a note with plain text rules: no network, no model.
public enum VoiceFeedbackStructurer {
    public static let maxTitleLength = 65

    /// Redacts first: capitalizing or cutting a secret can leave it unrecognizable to the redactor but not to a reader.
    public static func structure(_ transcript: String) -> VoiceFeedback {
        let transcript = SecretRedactor.redact(transcript)
        let note = sentence(removingFillers(from: transcript))
        return VoiceFeedback(title: title(from: note), note: note, rawVoiceTranscript: transcript)
    }

    /// Whether both say the same once fillers, lead-ins, case and punctuation are ignored.
    static func saysTheSame(_ transcript: String, as note: String) -> Bool {
        meaningfulWords(transcript) == meaningfulWords(note)
    }

    /// Openers are dropped exactly as they are for titles, so a label like "OK/Cancel" counts as words here too.
    private static func meaningfulWords(_ text: String) -> [String] {
        let spoken = replacing(leadIn, in: removingFillers(from: text.replacingOccurrences(of: "’", with: "'")), with: "")
        return words(replacing(#"(?i)^(?:(?:like|i mean)\s+)+"#, in: spoken, with: ""))
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }.map(String.init)
    }

    // MARK: Cleaning

    /// "like" and "you know" only count as filler next to a comma, so "looks like a bug" and "like this" survive.
    private static let fillers: [(pattern: String, replacement: String)] = [
        (#"(?i)(?<![\w'’/-])(?:u+m+|u+h+m*|e+r+m+|h+m{2,})(?![\w'’/-])(?:,|\.{3}|…)?"#, ""),
        (#"(?i),\s*(?:like|you know|i mean),"#, " "),
        (#"(?i)(?<![\w'’-])(?<!\b(?:look|looks|looked|feel|feels|felt|seem|seems|sound|sounds|is|was|be)\s)(?:like|you know|i mean),"#, ""),
        (#"(?i),\s*(?:like|you know|i mean)(?=[.!?]|$)"#, ""),
        (#"(?i)(?<![\w'’-])so,? basically\b,?"#, ""),
        // Tidies what removal leaves behind.
        (#"[^\S\n]+"#, " "),
        (#"\s+([,.!?;:])"#, "$1"),
        (#",(?:\s*,)+"#, ","),
        (#",([.!?])"#, "$1"),
        (#"([.!?])\s*[,.](?=\s|$)"#, "$1"),
        (#"^[\s,.;:]+"#, ""),
    ]

    static func removingFillers(from text: String) -> String {
        fillers.reduce(text) { replacing($1.pattern, in: $0, with: $1.replacement) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Openers

    /// Punctuation that ends a spoken aside. "OK/Cancel", "Hey-there" and "Well spaced" have none, so they are content.
    private static let boundary = #"\s*[,.!?…—]+(?=\s|$)"#
    /// Words that also start ordinary labels and sentences, so they only count as openers before a `boundary`.
    private static let leadIn = opening(with: "all right|alright|okay|ok|so|u+m+|u+h+|hey|well")
    /// Notes keep more of what was said than titles.
    private static let noteLeadIn = opening(with: "okay|ok|so")

    /// Matches any run of leading conjunctions and of `openers` before a `boundary`.
    private static func opening(with openers: String) -> String {
        let conjunction = #"(?:(?:but|and)(?:\s+so)?|however|whereas|although|instead(?!\s+of\b))"#
        return "(?i)^(?:\\s*(?:\(conjunction)(?:\(boundary)|(?=\\s|$))|(?:\(openers))(?:\\s+(?:\(openers)))*\(boundary)))+\\s*"
    }

    /// Drops what a clause opened with and capitalizes it.
    private static func sentence(_ clause: String) -> String {
        let body = replacing(noteLeadIn, in: clause, with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;\n"))
        return body.prefix(1).uppercased() + body.dropFirst()
    }

    // MARK: Title

    /// The first sentence or line that says something, without its lead-in, cut at a word if it's long. Redacted first, so the
    /// cut can't leave part of a secret behind where the redactor no longer recognizes it.
    static func title(from text: String) -> String {
        let redacted = SecretRedactor.redact(text)
        let point = replacing(leadIn, in: redacted, with: "")
        let text = point.isEmpty ? redacted : point
        let end = text.range(of: #"[.!?](?=\s|$)|\n"#, options: .regularExpression)?.lowerBound ?? text.endIndex
        let title = sentence(replacing(
            #"(?i)^(?:(?:i think|i noticed|i see|it looks like|it seems like|it seems)(?: that)?\s+)+"#,
            in: String(text[..<end]),
            with: ""
        ))
        guard title.count > maxTitleLength else { return title }
        let whole = title.prefix(maxTitleLength).lastIndex(of: " ").map { title[..<$0] } ?? title.prefix(maxTitleLength - 1)
        return whole.trimmingCharacters(in: CharacterSet(charactersIn: " ,;:")) + "…"
    }

    private static func replacing(_ pattern: String, in text: String, with replacement: String) -> String {
        text.replacingOccurrences(of: pattern, with: replacement, options: .regularExpression)
    }
}

/// What was said around a pin, split where the screen froze.
struct PinNarration: Equatable, Sendable {
    private let before: String
    private let during: String

    /// - Parameter before: Cut from a longer narration, so it usually starts mid-sentence.
    init(before: String, during: String) {
        let startsMidSentence = before.first?.isLowercase == true
        let whole = startsMidSentence ? Self.sentences(in: before).dropFirst().joined(separator: " ") : before
        self.before = whole.isEmpty && during.isEmpty ? before : whole
        self.during = during
    }

    var text: String { Self.join(before, during) }

    /// The sentence being said as the screen froze, or the next one: people name an issue right as they point at it.
    var titleSource: String {
        let isBetweenSentences = before.last.map { ".!?".contains($0) } ?? true
        if isBetweenSentences, !during.isEmpty { return during }
        return Self.join(Self.sentences(in: before).last ?? "", during)
    }

    private static func sentences(in text: String) -> [String] {
        var sentences: [String] = []
        var rest = text[...]
        while let end = rest.range(of: #"[.!?]\s+"#, options: .regularExpression) {
            sentences.append(rest[..<end.upperBound].trimmingCharacters(in: .whitespaces))
            rest = rest[end.upperBound...]
        }
        return sentences + (rest.isEmpty ? [] : [String(rest)])
    }

    private static func join(_ parts: String...) -> String {
        parts.filter { !$0.isEmpty }.joined(separator: " ")
    }
}
