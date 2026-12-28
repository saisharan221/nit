import AppKit

/// What the pointer does on the frozen screen.
public enum AnnotationTool: CaseIterable, Sendable {
    /// In the dock's order.
    case box, sketch, arrow, note

    var label: String {
        switch self {
        case .box: "Box"
        case .sketch: "Sketch"
        case .arrow: "Arrow"
        case .note: "Note"
        }
    }

    var symbol: String {
        switch self {
        case .box: "rectangle"
        case .sketch: "pencil.tip"
        case .arrow: "arrow.up.right"
        case .note: "note.text"
        }
    }

    /// The first is shown on the dock.
    var keys: [String] {
        switch self {
        case .box: ["1", "b"]
        case .sketch: ["2", "p"]
        case .arrow: ["3", "a"]
        case .note: ["4"]
        }
    }
}

/// Everything drawn on one frozen screen. Top-left origin, in points.
@MainActor
final class AnnotationCanvas: ObservableObject {
    enum Mark: Equatable {
        case sketch([CGPoint])
        case box(CGRect)
        case arrow(CGPoint, CGPoint)
        /// Where the note belongs. There is one note, so at most one of these.
        case note(CGPoint)

        var isNote: Bool { if case .note = self { true } else { false } }

        var bounds: CGRect {
            switch self {
            case .sketch(let points): AnnotationPath.bounds(of: points)
            case .box(let rect): rect
            case .arrow(let start, let end): AnnotationPath.bounds(of: [start, end])
            case .note(let point): AnnotationPath.noteMarker(at: point, lineWidth: AnnotationCanvas.lineWidth).ring
            }
        }
    }

    nonisolated static let lineWidth: CGFloat = 3

    /// Anything smaller was a stray click.
    private static let minimumDrag: CGFloat = 6
    /// A hand moves in far finer steps than a smooth curve needs.
    private static let pointSpacing: CGFloat = 2.5

    let bounds: CGSize
    @Published var tool: AnnotationTool
    @Published private(set) var marks: [Mark] = []
    /// The mark being drawn.
    @Published private(set) var draft: Mark?
    /// What the user typed. Kept while the note is closed, and even if its marker is undone.
    @Published var note = ""
    /// Whether the keyboard writes the note instead of choosing tools.
    @Published private(set) var isEditingNote = false
    private var dragStart: CGPoint?

    init(bounds: CGSize, tool: AnnotationTool) {
        self.bounds = bounds
        self.tool = tool
    }

    var visibleMarks: [Mark] {
        guard let draft else { return marks }
        return (draft.isNote ? marks.filter { !$0.isNote } : marks) + [draft]
    }

    var visibleNoteAnchor: CGPoint? {
        visibleMarks.lazy.compactMap { if case .note(let point) = $0 { point } else { nil } }.first
    }

    var hasNote: Bool { !trimmedNote.isEmpty }
    private var trimmedNote: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    /// Beside its marker, or else whatever was drawn last. Nil while there is no note.
    var noteCardFrame: CGRect? {
        guard isEditingNote || hasNote else { return nil }
        let marks = visibleMarks
        let anchor = (marks.first(where: \.isNote) ?? marks.last)?.bounds
        return NoteCardLayout.frame(beside: anchor, size: NoteCardLayout.size(for: note), in: bounds)
    }

    func editNote() {
        if !isEditingNote { isEditingNote = true }
    }

    /// The keyboard goes back to the tools. What was typed stays.
    func finishEditingNote() {
        if isEditingNote { isEditingNote = false }
    }

    /// In `#1`, `#2`, … order.
    var visibleBoxes: [CGRect] {
        visibleMarks.compactMap { if case .box(let rect) = $0 { rect } else { nil } }
    }

    /// Everything drawn, including a mark still under the pointer, ready to save.
    func finishedDraft() -> PinDraft {
        if dragStart != nil { finishMark() }
        var pin = PinDraft(note: trimmedNote)
        for mark in marks {
            switch mark {
            case .box(let rect):
                if let rect = NormalizedRect(rect, in: bounds) { pin.selectionRects.append(rect) }
            case .sketch(let points):
                pin.sketchStrokes.append(SketchStroke(points: points.compactMap { NormalizedPoint($0, in: bounds) }))
            case .arrow(let start, let end):
                if let start = NormalizedPoint(start, in: bounds), let end = NormalizedPoint(end, in: bounds) {
                    pin.arrows.append(ArrowAnnotation(start: start, end: end))
                }
            case .note(let point):
                pin.noteAnchor = NormalizedPoint(point, in: bounds)
            }
        }
        return pin
    }

    func began(at point: CGPoint) {
        dragStart = point
        draft = tool == .note ? .note(point) : nil
        if tool != .note { finishEditingNote() }
    }

    func moved(to point: CGPoint) {
        guard let start = dragStart else { return }
        let end = CGPoint(x: min(max(point.x, 0), bounds.width), y: min(max(point.y, 0), bounds.height))
        guard draft != nil || max(abs(end.x - start.x), abs(end.y - start.y)) >= Self.minimumDrag else { return }
        switch tool {
        case .sketch:
            var points = [start]
            if case .sketch(let drawn)? = draft { points = drawn }
            guard let last = points.last, hypot(end.x - last.x, end.y - last.y) >= Self.pointSpacing else { return }
            draft = .sketch(points + [end])
        case .box:
            draft = .box(CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y).standardized.integral)
        case .arrow:
            draft = .arrow(start, end)
        case .note:
            draft = .note(end)
        }
    }

    func ended(at point: CGPoint) {
        moved(to: point)
        finishMark()
    }

    private func finishMark() {
        dragStart = nil
        defer { draft = nil }
        switch draft {
        case .box(let rect) where min(rect.width, rect.height) < Self.minimumDrag: return
        // Dragged out and back to where it began: it points at nothing.
        case .arrow(let start, let end) where hypot(end.x - start.x, end.y - start.y) < Self.minimumDrag: return
        case .note(let point):
            marks.removeAll(where: \.isNote)
            marks.append(.note(point))
            editNote()
        case let mark?: marks.append(mark)
        case nil: return
        }
    }

    /// Takes back the last mark, or the one being drawn. No-op when there is nothing.
    func undo() {
        if dragStart != nil {
            dragStart = nil
            draft = nil
        } else if marks.popLast()?.isNote == true, !hasNote {
            finishEditingNote()
        }
    }
}

/// Where the note is typed, in points with a top-left origin.
@MainActor
enum NoteCardLayout {
    static let width: CGFloat = 264
    static let padding: CGFloat = 12
    static let footerHeight: CGFloat = 26
    static let font = NSFont.systemFont(ofSize: 13)
    static let maximumLines = 4
    private static let gap: CGFloat = 14
    /// Clear of the menu bar and the dock, wherever the dock's own edges are.
    private static let (margin, top, bottom): (CGFloat, CGFloat, CGFloat) = (12, 40, 88)

    static func size(for note: String) -> CGSize {
        CGSize(width: width, height: padding + textHeight(note) + footerHeight)
    }

    static func textHeight(_ note: String) -> CGFloat {
        let storage = NSTextStorage(string: note, attributes: [.font: font])
        let container = NSTextContainer(size: CGSize(width: width - padding * 2, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        let layout = NSLayoutManager()
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let line = layout.defaultLineHeight(for: font)
        let used = max(layout.usedRect(for: container).maxY, layout.extraLineFragmentRect.maxY)
        return min(max(used, line), line * CGFloat(maximumLines)).rounded(.up)
    }

    /// On whichever side of `anchor` has room, or above the dock if none does or there is no anchor.
    static func frame(beside anchor: CGRect?, size: CGSize, in bounds: CGSize) -> CGRect {
        let safe = CGRect(x: margin, y: top, width: bounds.width - margin * 2, height: bounds.height - top - bottom)
        let aboveDock = CGRect(
            x: (bounds.width - size.width) / 2, y: safe.maxY - size.height, width: size.width, height: size.height
        )
        guard let anchor else { return aboveDock }
        func clamped(_ value: CGFloat, _ low: CGFloat, _ high: CGFloat) -> CGFloat { max(low, min(value, high)) }
        let x = clamped(anchor.minX, safe.minX, safe.maxX - size.width)
        let y = clamped(anchor.minY, safe.minY, safe.maxY - size.height)
        return [
            CGPoint(x: anchor.maxX + gap, y: y),
            CGPoint(x: anchor.minX - gap - size.width, y: y),
            CGPoint(x: x, y: anchor.maxY + gap),
            CGPoint(x: x, y: anchor.minY - gap - size.height),
        ].map { CGRect(origin: $0, size: size) }.first(where: safe.contains) ?? aboveDock
    }
}
