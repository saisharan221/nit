/// What the user drew for one pin.
public struct PinDraft: Equatable, Sendable {
    public var note: String
    /// Empty, like the strokes and arrows, for a full-screen pin.
    public var selectionRects: [NormalizedRect]
    public var sketchStrokes: [SketchStroke]
    public var arrows: [ArrowAnnotation]
    /// Where the user dropped a note on the screen.
    public var noteAnchor: NormalizedPoint?

    public init(
        note: String = "",
        selectionRects: [NormalizedRect] = [],
        sketchStrokes: [SketchStroke] = [],
        arrows: [ArrowAnnotation] = [],
        noteAnchor: NormalizedPoint? = nil
    ) {
        self.note = note
        self.selectionRects = selectionRects
        self.sketchStrokes = sketchStrokes
        self.arrows = arrows
        self.noteAnchor = noteAnchor
    }
}
