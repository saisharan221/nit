import Foundation

/// The stretch of a session's speech a pin takes its words from.
struct NarrationWindow: Equatable, Sendable {
    let start: Date
    /// When the screen froze.
    let pinnedAt: Date
    /// When the drawing was done.
    let end: Date
}

/// Everything said in a session, and what each of its highlights quotes from it.
struct SessionTranscript: Equatable, Sendable {
    struct Quote: Equatable, Sendable {
        let narration: PinNarration
        let sources: [TranscriptSegment.ID]
    }

    let segments: [TranscriptSegment]
    let quotes: [PinItem.ID: Quote]
    let status: TranscriptionStatus

    init(
        _ passages: [SpokenPassage], startedAt: Date, windows: [PinItem.ID: NarrationWindow],
        status: TranscriptionStatus = .completed
    ) {
        let passages = passages.sorted { $0.startedAt < $1.startedAt }
        let pins = windows.sorted { $0.value.pinnedAt < $1.value.pinnedAt }
        let finished = NarrationFinisher.finish(pins.map(\.value), passages: passages)
        // Where each segment is from.
        var pieces: [(passage: Int, words: Range<Int>)] = []
        var segments: [TranscriptSegment] = []
        for (index, passage) in passages.enumerated() {
            let quoted = finished.compactMap { $0?.quoted[index] }
            for (words, piece) in passage.split(for: quoted) {
                pieces.append((index, words))
                segments.append(TranscriptSegment(offsetSeconds: max(0, piece.startedAt.timeIntervalSince(startedAt)), text: piece.text))
            }
        }
        self.segments = segments
        self.status = status
        quotes = Dictionary(uniqueKeysWithValues: zip(pins, finished).compactMap { pin, finished in
            finished.map { finished in
                let sources = zip(pieces, segments).filter { finished.quoted[$0.0.passage]?.overlaps($0.0.words) == true }
                return (pin.key, Quote(narration: finished.narration, sources: sources.map(\.1.id)))
            }
        })
    }
}

extension SpokenPassage {
    /// One piece for each stretch that other highlights quote, and for what none does, so correcting the words of one
    /// never touches another's or adds any to it. A passage quoted whole, or not at all, stays whole.
    fileprivate func split(for quoted: [Range<Int>]) -> [(words: Range<Int>, piece: SpokenPassage)] {
        let words = SentenceEnd.words(text)
        let whole = 0..<words.count
        guard quoted.contains(where: { $0 != whole }), words.count == heard.count else { return [(whole, self)] }
        let cuts = Set([0, words.count] + quoted.flatMap { [$0.lowerBound, $0.upperBound] }).sorted()
        return zip(cuts, cuts.dropFirst()).map { lower, upper in
            (lower..<upper, SpokenPassage(
                startedAt: startOfWord(lower), text: words[lower..<upper].joined(separator: " "), heard: Array(heard[lower..<upper])
            ))
        }
    }

    /// A word starts when the one before it is over.
    fileprivate func startOfWord(_ index: Int) -> Date { index == 0 ? startedAt : heard[index - 1] }
}

/// What a pin quotes once everything said in its session has been read.
struct FinishedNarration: Equatable {
    let narration: PinNarration
    /// Which words of which passages, by index.
    let quoted: [Int: Range<Int>]
}

/// Gives every pin the words said around it, and the rest of the sentence that was still being said when its drawing
/// was done. The next pin then starts after it.
enum NarrationFinisher {
    /// How long someone may pause in the middle of a sentence.
    private static let longestPause: TimeInterval = 5
    /// How far a sentence is followed, for speech that comes without full stops.
    private static let longestRest: TimeInterval = 20

    private struct Word {
        let text: Substring
        let startedAt: Date
        let heardAt: Date
        let passage: Int
        /// Within its passage.
        let index: Int
    }

    /// - Parameters:
    ///   - windows: One for every pin, in the order they were pinned. No sentence is carried on past the next freeze.
    ///   - passages: In spoken order.
    /// - Returns: One element per window; nil where nothing was said.
    static func finish(_ windows: [NarrationWindow], passages: [SpokenPassage]) -> [FinishedNarration?] {
        let words = passages.enumerated().flatMap { index, passage in
            zip(SentenceEnd.words(passage.text), passage.heard).enumerated().map { word in
                Word(
                    text: word.element.0, startedAt: passage.startOfWord(word.offset), heardAt: word.element.1,
                    passage: index, index: word.offset
                )
            }
        }
        func position(after date: Date) -> Int { words.firstIndex { $0.heardAt > date } ?? words.count }

        var taken = 0
        return windows.map { window in
            let start = position(after: window.start)
            var done = position(after: window.end)
            // Done in the middle of the first word: it still belongs to this pin.
            if done == start, start < words.count, words[start].startedAt <= window.end { done += 1 }
            guard start < done else { return nil }
            // If the pin before finished its sentence with all of this one's words, both quote them.
            let lower = max(start, taken) < done ? max(start, taken) : start
            let nextFreeze = windows.map(\.pinnedAt).filter { $0 > window.end }.min() ?? .distantFuture
            let limit = min(nextFreeze, window.end.addingTimeInterval(longestRest))
            let upper = sentenceEnd(from: done, in: words, startingAt: lower, before: limit, passages: passages)
            taken = upper
            let quoted = words[lower..<upper]
            let frozen = min(max(lower, position(after: window.pinnedAt)), upper)
            return FinishedNarration(
                narration: PinNarration(
                    before: SecretRedactor.redactLabelled(joined(words[lower..<frozen])),
                    during: SecretRedactor.redactLabelled(joined(words[frozen..<upper]))
                ),
                quoted: Dictionary(grouping: quoted, by: \.passage).mapValues { $0[0].index..<$0[$0.count - 1].index + 1 }
            )
        }
    }

    /// Where the sentence being said at `done` ends, which may be a few passages on.
    private static func sentenceEnd(
        from done: Int, in words: [Word], startingAt lower: Int, before limit: Date, passages: [SpokenPassage]
    ) -> Int {
        var end = done
        while end < words.count, words[end].heardAt <= limit, !SentenceEnd.isReached(by: words[lower..<end].map(\.text)) {
            let (previous, next) = (words[end - 1], words[end])
            if next.passage != previous.passage,
               passages[next.passage].startedAt.timeIntervalSince(previous.heardAt) > longestPause { break }
            end += 1
        }
        return end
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
