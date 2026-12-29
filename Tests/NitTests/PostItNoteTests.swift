import AppKit
import Carbon.HIToolbox
import Combine
import Testing
@testable import NitKit

@MainActor
private final class CountingVoice: VoiceRecording {
    @Published var isRecording = false
    let isContinuous = false
    let errorMessage: String? = nil
    let levelMeter = AudioLevelMeter()
    private(set) var startCount = 0

    func start(continuous: Bool) async throws -> UUID {
        startCount += 1
        return UUID()
    }

    func stop(token: UUID?) {}
}

/// The real panel, sent real key and mouse events, but never put on screen.
@MainActor
private final class OverlayHarness {
    let voice = CountingVoice()
    let overlay: PinOverlayController<CountingVoice>
    private(set) var submitted: [PinDraft] = []
    private(set) var cancelCount = 0
    let panel: OverlayPanel
    let canvas: AnnotationCanvas

    init() throws {
        overlay = PinOverlayController(voice: voice)
        var onSubmit: (PinDraft) -> Void = { _ in }
        var onCancel: () -> Void = {}
        panel = overlay.prepare(
            image: makeNoteImage(width: 200, height: 100), on: try #require(NSScreen.main),
            onSubmit: { onSubmit($0) }, onCancel: { onCancel() }
        )
        canvas = try #require(overlay.canvas)
        onSubmit = { [weak self] in self?.submitted.append($0) }
        onCancel = { [weak self] in self?.cancelCount += 1 }
        canvas.tool = .sketch
        panel.contentView?.layoutSubtreeIfNeeded()
    }

    var note: NoteTextView? { panel.noteView }

    func press(_ keyCode: Int, _ characters: String, _ modifiers: NSEvent.ModifierFlags = [], isRepeat: Bool = false) throws {
        panel.sendEvent(try #require(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: modifiers, timestamp: 0, windowNumber: panel.windowNumber,
            context: nil, characters: characters, charactersIgnoringModifiers: characters, isARepeat: isRepeat,
            keyCode: UInt16(keyCode)
        )))
    }

    /// The key codes only matter for keys that aren't text.
    func type(_ text: String) throws {
        for character in text { try press(character == " " ? kVK_Space : kVK_ANSI_X, String(character)) }
    }

    func drag(_ points: CGPoint...) {
        canvas.began(at: points[0])
        points.dropFirst().dropLast().forEach(canvas.moved)
        canvas.ended(at: points[points.count - 1])
    }

    /// On whatever view is there, in the overlay's top-left coordinates. A window that isn't on screen gets no mouse
    /// events of its own.
    func click(_ point: CGPoint) throws {
        let location = CGPoint(x: point.x, y: canvas.bounds.height - point.y)
        let content = try #require(panel.contentView)
        let view = try #require(content.hitTest(content.isFlipped ? point : location))
        func event(_ type: NSEvent.EventType) throws -> NSEvent {
            try #require(NSEvent.mouseEvent(
                with: type, location: location, modifierFlags: [], timestamp: 0, windowNumber: panel.windowNumber,
                context: nil, eventNumber: 0, clickCount: 1, pressure: 1
            ))
        }
        view.mouseDown(with: try event(.leftMouseDown))
        view.mouseUp(with: try event(.leftMouseUp))
    }
}

private func makeNoteImage(width: Int, height: Int) -> CGImage {
    let context = CGContext(
        data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
        space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
    )!
    context.setFillColor(CGColor(srgbRed: 1, green: 1, blue: 1, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    return context.makeImage()!
}

// MARK: - Typing

@MainActor
@Suite(.serialized) struct PostItTypingTests {
    @Test func aClickWithTheNoteToolDropsAMarkerAndTakesTyping() throws {
        let harness = try OverlayHarness()
        try harness.press(kVK_ANSI_4, "4")
        #expect(harness.canvas.tool == .note && !harness.canvas.isEditingNote)
        try harness.click(CGPoint(x: 300, y: 200))
        // No run loop in between: the very next key belongs to the note.
        try harness.type("1 2 3 4 nope")
        #expect(harness.panel.firstResponder === harness.note)
        #expect(harness.canvas.note == "1 2 3 4 nope" && harness.canvas.tool == .note && harness.submitted.isEmpty)

        try harness.press(kVK_Return, "\r")
        let draft = try #require(harness.submitted.first)
        #expect(draft == PinDraft(
            note: "1 2 3 4 nope", noteAnchor: NormalizedPoint(CGPoint(x: 300, y: 200), in: harness.canvas.bounds)
        ))
        #expect(harness.submitted.count == 1 && harness.cancelCount == 0 && !harness.overlay.isPresented)
        #expect(!harness.panel.isVisible && harness.panel.contentView?.subviews.isEmpty != false)
        #expect(harness.voice.startCount == 0)
    }

    @Test(arguments: [(kVK_ANSI_N, "n"), (kVK_Tab, "\t")])
    func aNoteGoesWithWhatWasJustDrawn(code: Int, characters: String) throws {
        let harness = try OverlayHarness()
        harness.drag(CGPoint(x: 100, y: 100), CGPoint(x: 150, y: 120), CGPoint(x: 200, y: 100))
        try harness.press(code, characters)
        // Still held down from opening the note.
        try harness.press(code, characters, isRepeat: true)
        try harness.type("Too tight")
        try harness.press(kVK_Delete, "\u{7F}")
        #expect(harness.canvas.note == "Too tigh")
        try harness.press(kVK_Return, "\r", .shift)
        try harness.type("Second line ")
        #expect(harness.submitted.isEmpty)
        try harness.press(kVK_ANSI_KeypadEnter, "\u{3}")
        let draft = try #require(harness.submitted.first)
        #expect(draft.note == "Too tigh\nSecond line")
        #expect(draft.sketchStrokes.count == 1 && draft.noteAnchor == nil)
    }

    @Test func editShortcutsBelongToTheNoteWhileTyping() throws {
        let harness = try OverlayHarness()
        harness.drag(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100))
        try harness.press(kVK_ANSI_N, "n")
        try harness.type("abc")
        try harness.press(kVK_ANSI_A, "a", .command)
        #expect(harness.note?.selectedRange() == NSRange(location: 0, length: 3))
        try harness.type("x")
        #expect(harness.canvas.note == "x")
        try harness.press(kVK_ANSI_Z, "z", .command)
        #expect(harness.canvas.note != "x" && harness.canvas.marks.count == 1)

        for (key, action) in [("c", #selector(NSText.copy(_:))), ("v", #selector(NSText.paste(_:))), ("x", #selector(NSText.cut(_:)))] {
            let event = try #require(NSEvent.keyEvent(
                with: .keyDown, location: .zero, modifierFlags: .command, timestamp: 0, windowNumber: 0, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: 0
            ))
            #expect(EditingShortcuts.action(for: event, in: harness.panel) == action)
            #expect(harness.note?.responds(to: action) == true)
        }
        harness.overlay.cancel()
    }

    @Test func escKeepsATypedNoteFirstAndCancelsNext() throws {
        let harness = try OverlayHarness()
        harness.drag(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100))
        try harness.press(kVK_ANSI_N, "n")
        try harness.type("Keep me")
        try harness.press(kVK_Escape, "\u{1B}")
        #expect(harness.overlay.isPresented && !harness.canvas.isEditingNote && harness.canvas.note == "Keep me")
        #expect(harness.canvas.noteCardFrame != nil)
        // The keyboard is back with the tools, and Undo with the marks.
        try harness.press(kVK_ANSI_1, "1")
        try harness.press(kVK_ANSI_Z, "z", .command)
        #expect(harness.canvas.tool == .box && harness.canvas.marks.isEmpty && harness.canvas.note == "Keep me")
        try harness.press(kVK_ANSI_N, "n")
        try harness.type("!")
        #expect(harness.canvas.note == "Keep me!")
        try harness.press(kVK_Escape, "\u{1B}")
        try harness.press(kVK_Escape, "\u{1B}")
        #expect(harness.cancelCount == 1 && harness.submitted.isEmpty && !harness.overlay.isPresented)
    }

    @Test func escInAnEmptyNoteCancels() throws {
        let harness = try OverlayHarness()
        try harness.press(kVK_ANSI_N, "n")
        try harness.type(" ")
        try harness.press(kVK_Escape, "\u{1B}")
        #expect(harness.cancelCount == 1 && !harness.overlay.isPresented)
    }

    @Test func anInputMethodKeepsItsReturnAndEsc() throws {
        let harness = try OverlayHarness()
        try harness.press(kVK_ANSI_N, "n")
        try harness.type("a")
        harness.note?.setMarkedText("か", selectedRange: NSRange(location: 1, length: 0), replacementRange: NSRange(location: NSNotFound, length: 0))
        try harness.press(kVK_Return, "\r")
        #expect(harness.submitted.isEmpty && harness.overlay.isPresented)
        harness.overlay.cancel()
    }

    /// SwiftUI takes the note into its card whenever it gets to it, which can be after the first keys.
    @Test func movingIntoItsCardKeepsTheKeyboard() throws {
        let harness = try OverlayHarness()
        try harness.press(kVK_ANSI_N, "n")
        try harness.type("ab")
        let card = NSScrollView(frame: CGRect(x: 100, y: 100, width: 240, height: 40))
        card.documentView = try #require(harness.note)
        harness.panel.contentView?.addSubview(card)
        #expect(harness.panel.firstResponder === harness.note)
        try harness.type("c")
        #expect(harness.canvas.note == "abc")

        // Closed, it leaves the keyboard to the tools.
        try harness.press(kVK_Escape, "\u{1B}")
        harness.panel.makeFirstResponder(nil)
        card.removeFromSuperview()
        harness.panel.contentView?.addSubview(card)
        #expect(harness.panel.firstResponder !== harness.note)
        harness.overlay.cancel()
    }

    @Test func withoutANoteEveryKeyWorksAsBefore() throws {
        let harness = try OverlayHarness()
        for (code, key, tool) in [(kVK_ANSI_1, "1", AnnotationTool.box), (kVK_ANSI_3, "3", .arrow), (kVK_ANSI_2, "2", .sketch)] {
            try harness.press(code, key)
            #expect(harness.canvas.tool == tool)
        }
        harness.drag(CGPoint(x: 100, y: 100), CGPoint(x: 200, y: 100))
        harness.drag(CGPoint(x: 100, y: 300), CGPoint(x: 200, y: 300))
        try harness.press(kVK_ANSI_Z, "z", .command)
        #expect(harness.canvas.marks.count == 1 && harness.canvas.noteCardFrame == nil)
        try harness.press(kVK_Space, " ")
        #expect(harness.submitted.first?.note == "" && harness.submitted.first?.sketchStrokes.count == 1)
    }
}

@MainActor
@Suite(.serialized) struct PostItRedrawTests {
    /// Everything on the frozen screen but the note's own card redraws when the canvas publishes.
    @Test func typingBesideABoxNeverRedrawsTheScreen() throws {
        let harness = try OverlayHarness()
        harness.canvas.tool = .box
        harness.drag(CGPoint(x: 100, y: 100), CGPoint(x: 300, y: 200), CGPoint(x: 500, y: 300))
        var redraws = 0
        let canvasChanges = harness.canvas.objectWillChange.sink { redraws += 1 }
        try harness.press(kVK_ANSI_N, "n")
        var cardRedraws = 0
        let cardChanges = harness.canvas.noteState.objectWillChange.sink { cardRedraws += 1 }
        defer { [canvasChanges, cardChanges].forEach { $0.cancel() } }
        let oneLine = try #require(harness.canvas.noteCardFrame)

        // macOS sets up text input on the first key, once.
        try harness.type("i")
        let keys = try (0..<50).map { _ in try ContinuousClock().measure { try harness.type("i") } }
        // A quarter of a frame, for the median: CI machines are slow and pause now and then.
        #expect(redraws == 0 && keys.sorted()[25] < .milliseconds(4))
        // The placeholder went away.
        #expect(cardRedraws == 1)
        #expect(harness.canvas.note.count == 51 && harness.canvas.noteCardFrame == oneLine)

        try harness.type(String(repeating: "i", count: 50))
        let twoLines = try #require(harness.canvas.noteCardFrame)
        #expect(redraws == 0 && cardRedraws == 2 && twoLines.height > oneLine.height)
        #expect(twoLines.size == NoteCardLayout.size(for: harness.canvas.note))
        harness.overlay.cancel()
    }
}

@MainActor
@Suite struct FirstToolTests {
    private func open(_ overlay: PinOverlayController<CountingVoice>) throws -> AnnotationCanvas {
        _ = overlay.prepare(image: makeNoteImage(width: 20, height: 10), on: try #require(NSScreen.main), onSubmit: { _ in })
        return try #require(overlay.canvas)
    }

    @Test func aBoxComesFirstAndEveryToolButTheArrowIsRemembered() throws {
        #expect(AnnotationTool.allCases == [.box, .sketch, .arrow, .note])
        #expect(AnnotationTool.allCases.map(\.keys[0]) == ["1", "2", "3", "4"])
        let overlay = PinOverlayController(voice: CountingVoice())
        #expect(try open(overlay).tool == .box)
        for (used, next) in [(AnnotationTool.sketch, AnnotationTool.sketch), (.arrow, .sketch), (.note, .note), (.box, .box)] {
            overlay.canvas?.tool = used
            #expect(try open(overlay).tool == next)
        }
        overlay.cancel()
    }
}

// MARK: - The marker and its card

@MainActor
@Suite struct PostItCanvasTests {
    private let canvas = AnnotationCanvas(bounds: CGSize(width: 1440, height: 900), tool: .note)

    private func click(_ x: Double, _ y: Double) {
        canvas.began(at: CGPoint(x: x, y: y))
        canvas.ended(at: CGPoint(x: x, y: y))
    }

    @Test func anotherClickMovesTheMarkerAndUndoRemovesIt() {
        click(100, 100)
        click(500, 400)
        #expect(canvas.marks == [.note(CGPoint(x: 500, y: 400))] && canvas.isEditingNote)
        canvas.undo()
        #expect(canvas.marks.isEmpty && !canvas.isEditingNote && canvas.noteCardFrame == nil)
        click(500, 400)
        canvas.note = "Typed"
        canvas.undo()
        #expect(canvas.marks.isEmpty && canvas.finishedDraft() == PinDraft(note: "Typed"))
    }

    @Test func drawingAgainClosesTheNoteButKeepsIt() {
        click(100, 100)
        canvas.note = "Typed"
        canvas.tool = .box
        canvas.began(at: CGPoint(x: 300, y: 300))
        canvas.ended(at: CGPoint(x: 400, y: 400))
        let draft = canvas.finishedDraft()
        #expect(!canvas.isEditingNote && draft.note == "Typed" && draft.noteAnchor != nil && draft.selectionRects.count == 1)
    }

    @Test func theCardStaysOnScreenAndOffTheDockAndTheMark() {
        let bounds = canvas.bounds
        let safe = CGRect(x: 12, y: 40, width: bounds.width - 24, height: bounds.height - 128)
        for note in ["", Array(repeating: "A long note that wraps.", count: 40).joined(separator: "\n")] {
            let size = NoteCardLayout.size(for: note)
            for x in stride(from: 0.0, through: 1440, by: 60) {
                for y in stride(from: 0.0, through: 900, by: 50) {
                    let marker = AnnotationPath.noteMarker(at: CGPoint(x: x, y: y), lineWidth: 3).ring
                    let card = NoteCardLayout.frame(beside: marker, size: size, in: bounds)
                    #expect(safe.contains(card) && !card.intersects(marker))
                }
            }
            let centered = NoteCardLayout.frame(beside: nil, size: size, in: bounds)
            #expect(centered.midX == 720 && centered.maxY == safe.maxY)
            #expect(NoteCardLayout.frame(beside: CGRect(origin: .zero, size: bounds), size: size, in: bounds) == centered)
        }
    }

    @Test func theCardGrowsToFourLines() {
        let heights = (1...6).map { NoteCardLayout.textHeight(Array(repeating: "x", count: $0).joined(separator: "\n")) }
        #expect(heights[0] == NoteCardLayout.textHeight("") && heights[0] < heights[1] && heights[2] < heights[3])
        #expect(heights[3] == heights[4] && heights[4] == heights[5])
        // The empty line the caret is on counts.
        #expect(NoteCardLayout.textHeight("x\n") == heights[1])
    }
}

// MARK: - Rendering

@Suite struct PostItRenderingTests {
    private let size = CGSize(width: 2880, height: 1800)

    private func decode(_ data: Data?) throws -> CGImage {
        try #require(data.flatMap(NSBitmapImageRep.init(data:))?.cgImage)
    }

    private func pixel(_ image: CGImage, _ x: Int, _ y: Int) throws -> [Int] {
        let part = try #require(image.cropping(to: CGRect(x: x, y: y, width: 1, height: 1)))
        var bytes = [UInt8](repeating: 0, count: 4)
        CGContext(
            data: &bytes, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue
        )!.draw(part, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return bytes[0..<3].map(Int.init)
    }

    private func isEmber(_ image: CGImage, _ x: Int, _ y: Int) throws -> Bool {
        try zip(pixel(image, x, y), [255, 90, 71]).allSatisfy { abs($0 - $1) <= 3 }
    }

    private func render(_ anchor: CGPoint, boxes: [NormalizedRect] = []) throws -> (CGImage, CGImage) {
        let assets = try ScreenCapturer().renderPinAssets(
            from: makeNoteImage(width: 2880, height: 1800), selectionRects: boxes, sketchStrokes: [], arrows: [],
            noteAnchor: NormalizedPoint(anchor, in: size)
        )
        let annotated = try ScreenCapturer.annotatedImage(
            from: makeNoteImage(width: 2880, height: 1800), selectionRects: boxes, noteAnchor: NormalizedPoint(anchor, in: size)
        )
        return (annotated, try decode(assets.croppedJPEG))
    }

    @Test func aNoteAloneIsMarkedAndCropped() throws {
        let (annotated, crop) = try render(CGPoint(x: 1400, y: 900))
        #expect(annotated.width == 2880 && annotated.height == 1800)
        #expect(try isEmber(annotated, 1400, 900))
        // The badge above it, and an untouched screen elsewhere.
        #expect(try isEmber(annotated, 1384, 870))
        #expect(try pixel(annotated, 200, 200) == [255, 255, 255])
        #expect(crop.width > 500 && crop.width < 900 && crop.height > 350 && crop.height < 700)
    }

    @Test(arguments: [CGPoint.zero, CGPoint(x: 2880, y: 1800), CGPoint(x: 2880, y: 0)])
    func aNoteInACornerIsCroppedWithItsSurroundings(anchor: CGPoint) throws {
        let (_, crop) = try render(anchor)
        #expect(crop.width > 500 && crop.height > 350)
    }

    @Test func theCropCoversTheBoxAndTheNote() throws {
        let box = try #require(NormalizedRect(CGRect(x: 400, y: 800, width: 200, height: 200), in: size))
        #expect(try render(CGPoint(x: 1400, y: 900), boxes: [box]).1.width > 1300)
    }
}

// MARK: - The saved pin

@Suite struct PostItPinTests {
    private func pin(_ draft: PinDraft) -> PinItem {
        SessionController.makePin(from: draft, createdAt: Date(), appName: "Chrome", windowTitle: nil, url: nil, reproSteps: [])
    }

    private func transcript(_ pin: PinItem, _ text: String) -> SessionTranscript {
        let start = Date(timeIntervalSince1970: 1_798_000_000)
        let words = text.split(separator: " ")
        return SessionTranscript(
            [SpokenPassage(startedAt: start, text: text, heard: words.indices.map { start + Double($0 + 1) * 0.1 })], startedAt: start,
            windows: [pin.id: NarrationWindow(start: start, pinnedAt: start, end: start + 60)]
        )
    }

    @Test func aTypedNoteIsRedactedAndNamesThePin() throws {
        let typed = pin(PinDraft(note: "Header is cramped\nkey lin_api_AbC123dEf456", noteAnchor: NormalizedPoint(x: 0.5, y: 0.5)))
        #expect(typed.title == "Header is cramped" && typed.isAutoGeneratedTitle)
        #expect(typed.note == "Header is cramped\nkey \(SecretRedactor.placeholder)")
        #expect(!pin(PinDraft(note: "lin_api_AbC123dEf456 shows")).title.contains("lin_api"))
        let decoded = try JSONDecoder.nit.decode(PinItem.self, from: JSONEncoder.nit.encode(typed))
        #expect(decoded.noteAnchor == NormalizedPoint(x: 0.5, y: 0.5) && decoded.hasTypedNote)
    }

    @Test func pinsSavedBeforeNotesStillLoad() throws {
        let saved = try JSONSerialization.jsonObject(with: JSONEncoder.nit.encode(PinItem(title: "Old", appName: "Chrome")))
        var json = try #require(saved as? [String: Any])
        json["hasTypedNote"] = nil
        #expect(json["noteAnchor"] == nil)
        let decoded = try JSONDecoder.nit.decode(PinItem.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(!decoded.hasTypedNote && decoded.noteAnchor == nil)
    }

    @Test func speechComesAlongWithoutReplacingTheNote() throws {
        let typed = pin(PinDraft(note: "Header is cramped"))
        var session = QASession(id: "s", pins: [typed])
        session.take(transcript(typed, "This spacing looks off."), except: [])
        #expect(session.pins[0].note == "Header is cramped" && session.pins[0].title == "Header is cramped")
        #expect(session.pins[0].rawVoiceTranscript == "This spacing looks off." && !session.transcriptSegments.isEmpty)
        // Nothing rewrites it unasked, and asked, it starts from the note.
        #expect(!session.pins[0].isUntouchedSpeech && TicketInput(session.pins[0]).note == "Header is cramped")

        var segments = session.transcriptSegments
        segments[0].text = "Corrected."
        session.setTranscript(segments)
        #expect(session.pins[0].note == "Header is cramped" && session.pins[0].title == "Header is cramped")
        #expect(session.pins[0].rawVoiceTranscript == "Corrected.")
    }

    @Test func aPartialExportKeepsTheTypedNote() {
        let typed = pin(PinDraft(note: "Header is cramped"))
        var session = QASession(id: "s", pins: [typed])
        session.take(transcript(typed, "This spacing looks off."), except: [])
        session.pins[0].apply(StructuredTicketResult(title: "Other", note: "Rewritten."), context: session.transcriptSegments.map(\.id))
        #expect(session.pins[0].ownText.note == "Header is cramped")
        let partial = session.withoutWalkthrough().pins[0]
        #expect(partial.note == "Header is cramped" && partial.title == "Header is cramped")
    }
}
