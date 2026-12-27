import Foundation

/// The stretch of a session's speech a pin takes its words from.
struct NarrationWindow: Equatable {
    let start: Date
    /// When the screen froze.
    let pinnedAt: Date
    /// When the drawing was done.
    let end: Date
}

/// What a pin quotes once everything said in its session has been read.
struct FinishedNarration: Equatable {
    let narration: PinNarration
    /// Indexes into the passages it quotes.
    let sources: [Int]
}

/// Lets a pin keep the sentence that was still being said when its drawing was done. The next pin then starts after it.
enum NarrationFinisher {
    /// How long someone may pause in the middle of a sentence.
    private static let longestPause: TimeInterval = 5

    private struct Word {
        let text: Substring
        let heardAt: Date
        let passage: Int
    }

    /// - Parameters:
    ///   - windows: In the order they were pinned.
    ///   - freezes: When the screen froze for each pin of the session, including those nothing was said for. No sentence
    ///     is carried on past the next one.
    /// - Returns: One element per window; nil where what the pin already quotes stays as it is.
    static func finish(_ windows: [NarrationWindow], passages: [SpokenPassage], freezes: [Date]) -> [FinishedNarration?] {
        let order = passages.indices.sorted { passages[$0].startedAt < passages[$1].startedAt }
        // By position, since words read together share one time.
        let words = order.flatMap { index in
            zip(SentenceEnd.words(passages[index].text), passages[index].heard).map { Word(text: $0, heardAt: $1, passage: index) }
        }
        func position(after date: Date) -> Int { words.firstIndex { $0.heardAt > date } ?? words.count }

        var taken = 0
        return windows.map { window in
            let start = position(after: window.start)
            let lower = max(start, taken)
            let done = position(after: window.end)
            // Nothing else was said for this pin, and a repeated half sentence is better than nothing.
            guard lower < done else { return nil }
            let limit = freezes.filter { $0 > window.end }.min() ?? .distantFuture
            let upper = sentenceEnd(from: done, in: words, startingAt: lower, before: limit, passages: passages)
            taken = done
            let quoted = words[lower..<upper]
            let sources = order.filter { index in quoted.contains { $0.passage == index } }
            guard lower > start || upper > done, sources.allSatisfy({ hasWordTimes(passages[$0]) }) else { return nil }
            taken = upper
            let frozen = min(max(lower, position(after: window.pinnedAt)), upper)
            return FinishedNarration(
                narration: PinNarration(
                    before: SecretRedactor.redact(joined(words[lower..<frozen])),
                    during: SecretRedactor.redact(joined(words[frozen..<upper]))
                ),
                sources: sources
            )
        }
    }

    /// Where the sentence being said at `done` ends: in the same passage, or in the next one if that followed soon.
    private static func sentenceEnd(
        from done: Int, in words: [Word], startingAt lower: Int, before limit: Date, passages: [SpokenPassage]
    ) -> Int {
        let origin = words[done - 1].passage
        var end = done
        while end < words.count, words[end].heardAt <= limit, !SentenceEnd.isReached(by: words[lower..<end].map(\.text)) {
            let (previous, next) = (words[end - 1], words[end])
            if next.passage != previous.passage {
                let mayContinue = previous.passage == origin
                    || SentenceEnd.words(passages[previous.passage].text).allSatisfy(SentenceEnd.isFiller)
                let paused = passages[next.passage].startedAt.timeIntervalSince(previous.heardAt)
                guard mayContinue, paused <= longestPause else { break }
            }
            end += 1
        }
        return end
    }

    /// Not when its recording was replaced before it was read.
    private static func hasWordTimes(_ passage: SpokenPassage) -> Bool {
        SentenceEnd.words(passage.text).count == passage.heard.count
    }

    private static func joined(_ words: ArraySlice<Word>) -> String { words.map(\.text).joined(separator: " ") }
}

/// Tells a finished sentence from one that was cut off.
enum SentenceEnd {
    /// Words that lead on to something.
    private static let openEnded: Set = [
        "a", "an", "the", "and", "or", "but", "because", "from", "to", "with", "of", "for",
    ]

    static func words(_ text: String) -> [Substring] { text.split(whereSeparator: \.isWhitespace) }

    /// Whisper puts a full stop after a hesitation too, so "from other, Um." isn't the end of anything.
    static func isReached(by words: [Substring]) -> Bool {
        guard let last = words.last(where: { !isFiller($0) }) else { return false }
        return last.range(of: #"(?<!\.)[.!?]["'”’)]*$"#, options: .regularExpression) != nil && !isOpenEnded(last)
    }

    static func isOpenEnded(_ word: Substring) -> Bool { openEnded.contains(letters(word)) }

    static func isFiller(_ word: Substring) -> Bool {
        letters(word).range(of: #"^(?:u+m+|u+h+m*|e+r+m*|h+m+|m{2,})$"#, options: .regularExpression) != nil
    }

    private static func letters(_ word: Substring) -> String { word.lowercased().filter(\.isLetter) }
}
