/// What the user drew and said for one pin.
public struct PinDraft: Equatable, Sendable {
    public var note: String
    /// Empty, like the strokes and arrows, for a full-screen pin.
    public var selectionRects: [NormalizedRect]
    public var sketchStrokes: [SketchStroke]
    public var arrows: [ArrowAnnotation]
    /// Everything said around this pin, word for word. Nil if nothing was.
    public var rawVoiceTranscript: String?
    /// The part of the speech that names the issue. Nil takes the title from the whole note.
    public var titleSource: String?

    public init(
        note: String = "",
        selectionRects: [NormalizedRect] = [],
        sketchStrokes: [SketchStroke] = [],
        arrows: [ArrowAnnotation] = [],
        rawVoiceTranscript: String? = nil,
        titleSource: String? = nil
    ) {
        self.note = note
        self.selectionRects = selectionRects
        self.sketchStrokes = sketchStrokes
        self.arrows = arrows
        self.rawVoiceTranscript = rawVoiceTranscript
        self.titleSource = titleSource
    }
}
