import Foundation

/// Rambling speech, sorted into pin fields.
public struct VoiceFeedback: Equatable, Sendable {
    public var title: String
    public var note: String
    public var expectedBehavior: String
    /// Exactly what was passed in.
    public var rawVoiceTranscript: String
}

/// Turns dictation into a title, a note and an expected behavior with plain text rules: no network, no model.
public enum VoiceFeedbackStructurer {
    public static let maxTitleLength = 65

    /// - Parameter expectedBehavior: What the user typed. When present it is kept as is, and "should" clauses stay in
    ///   the note instead of being dropped or merged into it.
    public static func structure(_ transcript: String, expectedBehavior: String = "") -> VoiceFeedback {
        let cleaned = removingFillers(from: transcript)
        let typed = expectedBehavior.trimmingCharacters(in: .whitespacesAndNewlines)
        let (note, expected) = typed.isEmpty ? splitExpectation(from: cleaned) : (sentence(cleaned), typed)
        return VoiceFeedback(
            title: title(from: note.isEmpty ? expected : note),
            note: note,
            expectedBehavior: expected,
            rawVoiceTranscript: transcript
        )
    }

    /// Whether `note` still holds some of `transcript`. False once the user has replaced dictation with their own words,
    /// so speech they threw away isn't exported.
    public static func isSpoken(_ note: String, in transcript: String) -> Bool {
        let (noteWords, spoken) = (words(note), words(transcript))
        let run = min(3, spoken.count)
        guard run > 0, noteWords.count >= run else { return false }
        let phrases = Set((0...spoken.count - run).map { spoken[$0..<$0 + run].joined(separator: " ") })
        return (0...noteWords.count - run).contains { phrases.contains(noteWords[$0..<$0 + run].joined(separator: " ")) }
    }

    private static func words(_ text: String) -> [String] {
        text.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "'" && $0 != "’" }.map(String.init)
    }

    // MARK: Cleaning

    /// "like" and "you know" only count as filler next to a comma, so "looks like a bug" and "like this" survive.
    private static let fillers: [(pattern: String, replacement: String)] = [
        (#"(?i)(?<![\w'’-])(?:u+m+|u+h+m*|e+r+m+|h+m{2,})(?![\w'’-])(?:,|\.{3}|…)?"#, ""),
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

    private static func removingFillers(from text: String) -> String {
        fillers.reduce(text) { replacing($1.pattern, in: $0, with: $1.replacement) }
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    // MARK: Splitting

    private static let expectation = #"(?i)\b(?:should(?:n['’]?t)?|supposed to|expected to|needs to|ought to)\b"#

    /// Where one thought can end and another begin: a new sentence, a contrast, or "and" introducing its own "should".
    /// A contrast needs three words after it, so "should be blue but it's red" stays in one piece.
    private static let boundary = #"(?i)(?<=[.!?])\s+"#
        + #"|,?\s+(?=(?:but|however|whereas|although|instead(?!\s+of\b)),?(?:\s+\S+){3})"#
        + #"|,?\s+(?=(?:and|so)\s+(?:[\w'’]+\s+){1,5}?(?:should|supposed to|expected to|needs to|ought to)\b)"#

    private static func splitExpectation(from text: String) -> (note: String, expected: String) {
        // Neighbours of the same kind are rejoined with their original wording between them.
        var runs: [(isExpectation: Bool, range: Range<String.Index>)] = []
        for range in ranges(in: text, separatedBy: boundary) {
            let isExpectation = text[range].range(of: expectation, options: .regularExpression) != nil
            if let last = runs.last, last.isExpectation == isExpectation {
                runs[runs.count - 1].range = last.range.lowerBound..<range.upperBound
            } else {
                runs.append((isExpectation, range))
            }
        }
        func joined(_ isExpectation: Bool) -> String {
            let parts = runs.filter { $0.isExpectation == isExpectation }
                .map { sentence(String(text[$0.range])) }
                .filter { !$0.isEmpty }
            return parts.enumerated().map { index, part in
                index == parts.count - 1 || part.last.map(".!?".contains) == true ? part : part + "."
            }.joined(separator: " ")
        }
        return (joined(false), joined(true))
    }

    private static func ranges(in text: String, separatedBy pattern: String) -> [Range<String.Index>] {
        var ranges: [Range<String.Index>] = []
        var start = text.startIndex
        while let separator = text.range(of: pattern, options: .regularExpression, range: start..<text.endIndex) {
            ranges.append(start..<separator.lowerBound)
            start = separator.upperBound
        }
        ranges.append(start..<text.endIndex)
        return ranges.filter { !$0.isEmpty }
    }

    /// Drops the conjunction a clause started with and capitalizes it.
    private static func sentence(_ clause: String) -> String {
        let body = replacing(#"(?i)^(?:(?:but|and|so|however|whereas|although|instead(?!\s+of\b)|okay|ok)\b,?\s*)+"#, in: clause, with: "")
            .trimmingCharacters(in: CharacterSet(charactersIn: " ,;\n"))
        return body.prefix(1).uppercased() + body.dropFirst()
    }

    // MARK: Title

    /// The first sentence without its lead-in, cut at a word if it's long. Redacted first, so the cut can't leave part
    /// of a secret behind where the redactor no longer recognizes it.
    private static func title(from text: String) -> String {
        let text = SecretRedactor.redact(text)
        let end = text.range(of: #"[.!?](?=\s|$)"#, options: .regularExpression)?.lowerBound ?? text.endIndex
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
