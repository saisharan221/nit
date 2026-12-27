import Foundation

/// What a drag on the frozen screen draws.
public enum AnnotationTool: CaseIterable, Sendable {
    case sketch, box, arrow

    var label: String {
        switch self {
        case .sketch: "Sketch"
        case .box: "Box"
        case .arrow: "Arrow"
        }
    }

    var symbol: String {
        switch self {
        case .sketch: "pencil.tip"
        case .box: "rectangle"
        case .arrow: "arrow.up.right"
        }
    }

    /// The first is shown on the dock.
    var keys: [String] {
        switch self {
        case .sketch: ["1", "p"]
        case .box: ["2", "b"]
        case .arrow: ["3", "a"]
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
    }

    /// Anything smaller was a stray click.
    private static let minimumDrag: CGFloat = 6
    /// A hand moves in far finer steps than a smooth curve needs.
    private static let pointSpacing: CGFloat = 2.5

    let bounds: CGSize
    @Published var tool: AnnotationTool
    @Published private(set) var marks: [Mark] = []
    /// The mark being drawn.
    @Published private(set) var draft: Mark?
    private var dragStart: CGPoint?

    init(bounds: CGSize, tool: AnnotationTool = .sketch) {
        self.bounds = bounds
        self.tool = tool
    }

    var visibleMarks: [Mark] { marks + [draft].compactMap(\.self) }

    /// In `#1`, `#2`, … order.
    var visibleBoxes: [CGRect] {
        visibleMarks.compactMap { if case .box(let rect) = $0 { rect } else { nil } }
    }

    /// Everything drawn, including a mark still under the pointer, ready to save.
    func finishedDraft() -> PinDraft {
        if dragStart != nil { finishMark() }
        var pin = PinDraft()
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
            }
        }
        return pin
    }

    func began(at point: CGPoint) {
        dragStart = point
        draft = nil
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
        case let mark?: marks.append(mark)
        case nil: return
        }
    }

    /// Takes back the last mark, or the one being drawn. No-op when there is nothing.
    func undo() {
        if dragStart != nil {
            dragStart = nil
            draft = nil
        } else {
            _ = marks.popLast()
        }
    }
}
