import Foundation

/// A session as it happened, for exports and the review window alike.
struct TimelineEntry: Identifiable {
    enum Moment {
        case said(TranscriptSegment)
        case went(ActionEvent)
        case highlighted(PinItem)
    }

    let offset: TimeInterval
    let moment: Moment

    var id: UUID {
        switch moment {
        case .said(let segment): segment.id
        case .went(let event): event.id
        case .highlighted(let pin): pin.id
        }
    }

    /// What was said, where the user went, and `highlights`, in order. Clicks stay with the highlight they led to.
    static func entries(of session: QASession, highlights: [PinItem]) -> [TimelineEntry] {
        var entries = session.transcriptSegments.map { TimelineEntry(offset: $0.offsetSeconds, moment: .said($0)) }
        var previous: String?
        for event in session.recentEvents where event.kind == .navigation || event.kind == .appSwitch {
            // Going back and forth between two pages is worth telling; reloading one isn't.
            if event.summary != previous {
                let offset = max(0, event.timestamp.timeIntervalSince(session.startedAt))
                entries.append(TimelineEntry(offset: offset, moment: .went(event)))
            }
            previous = event.summary
        }
        entries += highlights.map { TimelineEntry(offset: session.offset(of: $0), moment: .highlighted($0)) }
        // Stable, so what was said comes before what happened in the same instant.
        return entries.enumerated()
            .sorted { ($0.element.offset, $0.offset) < ($1.element.offset, $1.offset) }
            .map(\.element)
    }

    /// `00:18`, or `1:02:03` past the hour.
    static func timestamp(_ offset: TimeInterval) -> String {
        let seconds = max(0, Int(offset))
        let tail = String(format: "%02d:%02d", seconds / 60 % 60, seconds % 60)
        return seconds >= 3600 ? "\(seconds / 3600):\(tail)" : tail
    }
}
