/// What the user drew for one pin.
public struct PinDraft: Equatable, Sendable {
    public var note: String
    /// Empty, like the strokes and arrows, for a full-screen pin.
    public var selectionRects: [NormalizedRect]
    public var sketchStrokes: [SketchStroke]
    public var arrows: [ArrowAnnotation]

    public init(
        note: String = "",
        selectionRects: [NormalizedRect] = [],
        sketchStrokes: [SketchStroke] = [],
        arrows: [ArrowAnnotation] = []
    ) {
        self.note = note
        self.selectionRects = selectionRects
        self.sketchStrokes = sketchStrokes
        self.arrows = arrows
    }
}
