import AppKit
import AVFoundation
import Carbon.HIToolbox
import SwiftUI

/// The frozen-screen overlay: draw on what you see, keep talking or type a note, and press Return. No form, no window to come back
/// from; the app under test never loses focus.
///
/// Holds the only UI reference to the freeze-frame and drops it on every dismissal. If you need the image to render
/// pin assets after `onSubmit`, keep your own reference and release it when done.
@MainActor
public final class PinOverlayController<Voice: VoiceRecording> {
    private let voice: Voice
    private(set) var panel: OverlayPanel?
    private var frame: FrozenFrame?
    private(set) var canvas: AnnotationCanvas?
    private var onSubmit: ((PinDraft) -> Void)?
    private var onCancel: (() -> Void)?
    /// The dictation this overlay started. Only that one is stopped on dismissal, never live narration or a newer
    /// recording.
    private var listening: OverlayVoiceSession<Voice>?
    /// The next overlay starts with the tool last used here: at first a box, the easiest on a trackpad. An arrow is a one-off, so it isn't remembered.
    private var lastTool = AnnotationTool.box

    public init(voice: Voice) {
        self.voice = voice
    }

    public var isPresented: Bool { panel != nil }

    /// Covers `screen` with `image`, which should be a capture of that same screen. Replaces any overlay already up,
    /// cancelling it. Exactly one of the callbacks fires, after the overlay is gone.
    /// - Parameters:
    ///   - listensImmediately: Starts dictation now, unless something is recording or the microphone was refused.
    ///   - resumesNarration: Turning the microphone on here starts narration, which carries on after this overlay.
    ///   - copiesWhenDone: Done puts the pin on the clipboard, and says so.
    ///   - onMute: The user turned the microphone off (true) or on here.
    ///   - onSubmit: Receives what was drawn and typed; the host knows what was said.
    public func present(
        image: CGImage,
        on screen: NSScreen,
        listensImmediately: Bool = false,
        resumesNarration: Bool = false,
        copiesWhenDone: Bool = false,
        onMute: @escaping (Bool) -> Void = { _ in },
        onSubmit: @escaping (PinDraft) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        let panel = prepare(
            image: image, on: screen, resumesNarration: resumesNarration, copiesWhenDone: copiesWhenDone,
            onMute: onMute, onSubmit: onSubmit, onCancel: onCancel
        )
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        if listensImmediately { listening?.listenNow() }
    }

    /// Everything but showing it.
    func prepare(
        image: CGImage,
        on screen: NSScreen,
        resumesNarration: Bool = false,
        copiesWhenDone: Bool = false,
        onMute: @escaping (Bool) -> Void = { _ in },
        onSubmit: @escaping (PinDraft) -> Void,
        onCancel: @escaping () -> Void = {}
    ) -> OverlayPanel {
        cancel()
        self.onSubmit = onSubmit
        self.onCancel = onCancel

        let frame = FrozenFrame(image: image, scale: screen.backingScaleFactor)
        let canvas = AnnotationCanvas(bounds: screen.frame.size, tool: lastTool)
        let panel = OverlayPanel(covering: screen)
        let listening = OverlayVoiceSession(voice: voice)
        listening.resumesNarration = resumesNarration
        listening.onMute = onMute
        let noteView = NoteTextView(canvas: canvas)
        noteView.onKey = { [weak self] in self?.handle($0) }
        panel.noteView = noteView
        panel.isTyping = { [weak canvas] in canvas?.isEditingNote == true }
        panel.onKey = { [weak self] in self?.handle($0) }
        // The first dictation shows macOS permission prompts, which open below this panel's normal level and would be
        // invisible behind the frozen screen.
        listening.makeRoomForPrompt = { [weak panel] needsRoom in
            guard let panel else { return }
            panel.level = needsRoom ? .normal : OverlayPanel.coveringLevel
            if !needsRoom { panel.makeKeyAndOrderFront(nil) }
        }

        let host = FirstMouseHostingView(rootView: PinOverlayView(
            frame: frame,
            canvas: canvas,
            noteView: noteView,
            voice: voice,
            listening: listening,
            copiesWhenDone: copiesWhenDone,
            onDone: { [weak self] in self?.submit() }
        ))
        // A notched display would otherwise inset the frozen image and shift it against the real screen.
        host.safeAreaRegions = []
        host.sizingOptions = []
        panel.show(host)

        self.frame = frame
        self.canvas = canvas
        self.panel = panel
        self.listening = listening
        panel.setFrame(screen.frame, display: true)
        return panel
    }

    /// Same as pressing Return: hands over what was drawn. No-op when nothing is presented.
    public func submit() {
        guard let canvas, let onSubmit else { return }
        // A shortcut can come mid-drag; what is under the pen counts.
        let draft = canvas.finishedDraft()
        dismiss()
        onSubmit(draft)
    }

    /// Same as pressing Esc. No-op when nothing is presented.
    public func cancel() {
        guard panel != nil else { return }
        let onCancel = onCancel
        dismiss()
        onCancel?()
    }

    private func handle(_ key: OverlayKey) {
        switch key {
        case .cancel: cancel()
        case .done: submit()
        case .undo: canvas?.undo()
        case .tool(let tool): canvas?.tool = tool
        case .note: canvas?.editNote()
        }
    }

    private func dismiss() {
        if let tool = canvas?.tool, tool != .arrow { lastTool = tool }
        listening?.end()
        listening = nil
        onSubmit = nil
        onCancel = nil
        canvas = nil
        frame?.image = nil
        frame = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }
}

/// The microphone while the screen is frozen. Narration that was already running carries on underneath; without it, the
/// overlay can listen for as long as it is open.
@MainActor
final class OverlayVoiceSession<Voice: VoiceRecording>: ObservableObject {
    let voice: Voice
    /// Waiting for the microphone, e.g. on a permission prompt.
    @Published private(set) var isStarting = false
    /// Names the recording that stops when the overlay closes. Nil for narration, which doesn't.
    private(set) var token: UUID?
    private var isEnded = false
    /// Listening again starts narration rather than a dictation that ends with the overlay.
    var resumesNarration = false
    /// Called when the user turns the microphone off (true) or on.
    var onMute: (Bool) -> Void = { _ in }
    /// Called with true before a permission prompt and false after it.
    var makeRoomForPrompt: (Bool) -> Void = { _ in }
    private let microphoneAllowed: () -> Bool
    private let willPrompt: () -> Bool

    init(
        voice: Voice,
        microphoneAllowed: (() -> Bool)? = nil,
        willPrompt: (() -> Bool)? = nil
    ) {
        self.voice = voice
        self.microphoneAllowed = microphoneAllowed ?? { MicrophoneAccess.notRefused() }
        self.willPrompt = willPrompt ?? { MicrophoneAccess.promptPending() }
    }

    /// Starts listening unless something already is or the microphone was refused. Failures land in
    /// `voice.errorMessage`.
    func listenNow() {
        guard !voice.isRecording, microphoneAllowed() else { return }
        Task { try? await listen() }
    }

    func listen() async throws {
        guard !voice.isRecording, !isStarting, !isEnded else { return }
        let prompting = willPrompt()
        if prompting { makeRoomForPrompt(true) }
        isStarting = true
        defer {
            isStarting = false
            if prompting, !isEnded { makeRoomForPrompt(false) }
        }
        let token = try await voice.start(continuous: resumesNarration)
        guard !resumesNarration else { return }
        // Closed while the microphone started: nobody is left to show or stop this recording.
        if isEnded { voice.stop(token: token) } else { self.token = token }
    }

    /// The dock's microphone: mutes whatever is recording, or listens again.
    func toggle() {
        if voice.isRecording {
            resumesNarration = voice.isContinuous
            voice.stop()
            onMute(true)
        } else {
            onMute(false)
            Task { try? await listen() }
        }
    }

    func end() {
        isEnded = true
        if let token { voice.stop(token: token) }
        token = nil
    }
}

@MainActor
enum MicrophoneAccess {
    static func notRefused() -> Bool {
        let status = AVCaptureDevice.authorizationStatus(for: .audio)
        return status != .denied && status != .restricted
    }

    static func promptPending() -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
    }
}

// MARK: - Panel

final class OverlayPanel: NSPanel {
    static let coveringLevel = NSWindow.Level.screenSaver

    var onKey: ((OverlayKey) -> Void)?
    var isTyping: () -> Bool = { false }
    weak var noteView: NoteTextView?
    /// Holds the note, clipped away, until SwiftUI takes it into its card.
    private let noteWaitingArea = NSView()
    /// The key that ran the last command. Until it is pressed again, it only repeats: holding N types no "nnn".
    private var heldKey: UInt16?

    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { false }

    /// Non-activating: it takes typing without deactivating the app under test, which keeps its own focus state.
    init(covering screen: NSScreen) {
        super.init(
            contentRect: screen.frame,
            styleMask: [.borderless, .nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        level = Self.coveringLevel
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        backgroundColor = .black
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityLabel("Add a pin")
    }

    func show(_ host: NSView) {
        let container = NSView(frame: CGRect(origin: .zero, size: frame.size))
        host.frame = container.bounds
        host.autoresizingMask = [.width, .height]
        noteWaitingArea.clipsToBounds = true
        container.subviews = [noteWaitingArea, host]
        contentView = container
    }

    /// The default pushes windows below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// Every key goes to the note while it is being typed. Otherwise it is a command, or ignored without a beep.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown else { return super.sendEvent(event) }
        if event.isARepeat, event.keyCode == heldKey { return }
        heldKey = nil
        if isTyping() {
            focusNote()
            if !performKeyEquivalent(with: event) { super.sendEvent(event) }
        } else if !event.isARepeat, let key = OverlayKey(event) {
            heldKey = event.keyCode
            onKey?(key)
        }
    }

    /// Before the main menu, whose Undo would take back typing instead of a mark once the note is closed.
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        guard isTyping() else {
            guard OverlayKey(event) == .undo else { return super.performKeyEquivalent(with: event) }
            if !event.isARepeat { onKey?(.undo) }
            return true
        }
        focusNote()
        guard let noteView, let action = EditingShortcuts.action(for: event, in: self) else {
            return super.performKeyEquivalent(with: event)
        }
        return noteView.tryToPerform(action, with: nil)
    }

    /// The next key can come before SwiftUI has put the note on screen, and belongs in it all the same. When SwiftUI does
    /// that depends on the macOS version: forcing a layout is enough on 27 but not on 15.
    private func focusNote() {
        guard let noteView, firstResponder !== noteView else { return }
        if noteView.window == nil { noteWaitingArea.addSubview(noteView) }
        makeFirstResponder(noteView)
    }
}

/// What the keyboard does while the screen is frozen.
enum OverlayKey: Equatable {
    case cancel, done, undo, note
    case tool(AnnotationTool)

    init?(_ event: NSEvent) {
        self.init(
            keyCode: event.keyCode,
            characters: event.charactersIgnoringModifiers ?? "",
            modifiers: event.modifierFlags.intersection([.command, .option, .control])
        )
    }

    init?(keyCode: UInt16, characters: String, modifiers: NSEvent.ModifierFlags) {
        let characters = characters.lowercased()
        switch Int(keyCode) {
        case kVK_Escape: self = .cancel
        case kVK_Return, kVK_ANSI_KeypadEnter, kVK_Space: self = .done
        default:
            if modifiers == .command, characters == "z" {
                self = .undo
            } else if modifiers.isEmpty, characters == "n" || Int(keyCode) == kVK_Tab {
                self = .note
            } else if modifiers.isEmpty, let tool = AnnotationTool.allCases.first(where: { $0.keys.contains(characters) }) {
                self = .tool(tool)
            } else {
                return nil
            }
        }
    }
}

// MARK: - State

/// Separate from `AnnotationCanvas` so drawing never re-evaluates the image, and clearable so the bitmap is freed even
/// if SwiftUI keeps the view graph around for a moment.
@MainActor
private final class FrozenFrame: ObservableObject {
    @Published var image: CGImage?
    let scale: CGFloat

    init(image: CGImage, scale: CGFloat) {
        self.image = image
        self.scale = scale
    }

    var pixelSize: CGSize { image.map { CGSize(width: $0.width, height: $0.height) } ?? .zero }
}

// MARK: - Views

private struct PinOverlayView<Voice: VoiceRecording>: View {
    let frame: FrozenFrame
    let canvas: AnnotationCanvas
    let noteView: NoteTextView
    let voice: Voice
    let listening: OverlayVoiceSession<Voice>
    let copiesWhenDone: Bool
    let onDone: () -> Void

    @State private var dockFrame: CGRect?

    var body: some View {
        ZStack(alignment: .topLeading) {
            FrozenImage(frame: frame)
            DrawingLayer(canvas: canvas, note: canvas.noteState, dockFrame: dockFrame)
            MarksLayer(canvas: canvas)
            DockLayer(
                canvas: canvas, voice: voice, listening: listening, copiesWhenDone: copiesWhenDone, onDone: onDone,
                dockFrame: $dockFrame
            )
            NoteCardLayer(canvas: canvas, note: canvas.noteState, textView: noteView, copiesWhenDone: copiesWhenDone)
        }
        .frame(width: canvas.bounds.width, height: canvas.bounds.height, alignment: .topLeading)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }
}

/// The scrim and everything drawn. Observes no typing, which would redraw all of it on every key.
struct MarksLayer: View {
    @ObservedObject var canvas: AnnotationCanvas
    /// A light shade over everything says the screen is frozen, even before there is a box.
    var isFrozenScreen = true

    var body: some View {
        let marks = canvas.visibleMarks
        let boxes = canvas.visibleBoxes
        let marker = canvas.visibleNoteAnchor.map { AnnotationPath.noteMarker(at: $0, lineWidth: AnnotationCanvas.lineWidth) }
        ZStack(alignment: .topLeading) {
            if isFrozenScreen || !boxes.isEmpty { Scrim(holes: boxes, bounds: canvas.bounds) }
            ForEach(boxes.indices, id: \.self) { Highlight(rect: boxes[$0]) }
            ForEach(marks.indices, id: \.self) { PenMark(mark: marks[$0]) }
            if let marker { NoteMarker(ring: marker.ring, dot: marker.dot) }
            Callouts(boxes: boxes + [marker?.ring].compactMap(\.self), bounds: canvas.bounds)
        }
        .allowsHitTesting(false)
    }
}

private struct DrawingLayer: View {
    @ObservedObject var canvas: AnnotationCanvas
    @ObservedObject var note: NoteCardState
    let dockFrame: CGRect?

    var body: some View {
        DrawingSurface(canvas: canvas, controlFrames: [dockFrame, canvas.noteCardFrame].compactMap(\.self))
    }
}

private struct DockLayer<Voice: VoiceRecording>: View {
    @ObservedObject var canvas: AnnotationCanvas
    let voice: Voice
    let listening: OverlayVoiceSession<Voice>
    let copiesWhenDone: Bool
    let onDone: () -> Void
    @Binding var dockFrame: CGRect?

    var body: some View {
        VStack(spacing: 10) {
            if canvas.visibleMarks.isEmpty { DrawingHint(note: canvas.noteState) }
            AnnotationDock(canvas: canvas, voice: voice, listening: listening, copiesWhenDone: copiesWhenDone, onDone: onDone)
                .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { dockFrame = $0 }
        }
        // Out of the way while the pen passes under it.
        .opacity(canvas.draft == nil ? 1 : 0.35)
        .animation(.easeOut(duration: 0.12), value: canvas.draft == nil)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        .padding(.bottom, 40)
    }
}

private struct DrawingHint: View {
    @ObservedObject var note: NoteCardState

    var body: some View {
        if !note.isVisible {
            Text("Draw on what you see and keep talking, or press N to type. Esc cancels.")
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.86))
                .padding(.horizontal, 12)
                .frame(height: 26)
                .background(NitTheme.obsidian.opacity(0.72), in: .capsule)
                .allowsHitTesting(false)
        }
    }
}

private struct NoteCardLayer: View {
    @ObservedObject var canvas: AnnotationCanvas
    @ObservedObject var note: NoteCardState
    let textView: NoteTextView
    let copiesWhenDone: Bool

    var body: some View {
        if let frame = canvas.noteCardFrame {
            NoteCard(note: note, textView: textView, copiesWhenDone: copiesWhenDone)
                .frame(width: frame.width, height: frame.height)
                .opacity(canvas.draft == nil ? 1 : 0.35)
                .allowsHitTesting(canvas.draft == nil)
                .offset(x: frame.minX, y: frame.minY)
        }
    }
}

/// The only controls on the frozen screen: what to draw with, undo, whether the microphone hears you, and Done.
private struct AnnotationDock<Voice: VoiceRecording>: View {
    @ObservedObject var canvas: AnnotationCanvas
    @ObservedObject var voice: Voice
    @ObservedObject var listening: OverlayVoiceSession<Voice>
    let copiesWhenDone: Bool
    let onDone: () -> Void

    var body: some View {
        HStack(spacing: 3) {
            ForEach(AnnotationTool.allCases, id: \.self, content: toolButton)
            divider
            Button(action: canvas.undo) {
                DockItem(label: "Undo", symbol: "arrow.uturn.backward", keys: "⌘Z")
            }
            .buttonStyle(TactileButtonStyle(.ghost, cornerRadius: 14, fontSize: 12, onDarkSurface: true))
            .disabled(canvas.marks.isEmpty)
            .help("Take back the last mark (⌘Z)")
            divider
            microphone
            Button(action: onDone) {
                DockDoneLabel(title: copiesWhenDone ? "Copy" : "Done")
            }
            .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 14, fontSize: 12, onDarkSurface: true))
            .help(copiesWhenDone ? "Copy for your AI agent (Return or Space)" : "Save and go back (Return or Space)")
        }
        .modifier(DockChrome())
    }

    private func toolButton(_ tool: AnnotationTool) -> some View {
        HoverReader { isHovered in
            let isSelected = canvas.tool == tool
            Button {
                canvas.tool = tool
                // After drawing, the note is about that. Otherwise the next click says where it belongs.
                if tool == .note, !canvas.marks.isEmpty { canvas.editNote() }
            } label: {
                DockItem(label: tool.label, symbol: tool.symbol, keys: tool.keys[0])
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(isSelected ? 0.96 : isHovered ? 0.84 : 0.60))
                    .background(.white.opacity(isSelected ? 0.14 : isHovered ? 0.06 : 0), in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help(tool == .note
                ? "Click where a note belongs (4), or press N to type one now"
                : "\(tool.label) (\(tool.keys.map { $0.uppercased() }.joined(separator: " or ")))")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    /// Bars that follow the voice show it is still listening; clicking mutes or listens again.
    private var microphone: some View {
        Button(action: listening.toggle) {
            Group {
                if voice.isRecording {
                    LiveAudioWaveform(meter: voice.levelMeter, color: NitTheme.pen, width: 18, height: 14)
                } else {
                    Image(systemName: listening.isStarting ? "mic" : "mic.slash")
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(.white.opacity(0.55))
                }
            }
            .frame(width: 38, height: 28)
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(listening.isStarting)
        .help(voice.isRecording ? "Listening. Click to mute." : voice.errorMessage ?? "Microphone off. Click to listen.")
        .accessibilityLabel(voice.isRecording ? "Listening" : "Microphone off")
    }

    private var divider: some View {
        Rectangle().fill(NitTheme.darkDivider).frame(width: 1, height: 14).padding(.horizontal, 3)
    }
}

struct DockItem: View {
    let label: String
    let symbol: String
    var keys: String?

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
            Text(label)
            if let keys { ShortcutBadge(keys, fontSize: 10, opacity: 0.5) }
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
    }
}

struct DockDoneLabel: View {
    var title = "Done"

    var body: some View {
        HStack(spacing: 6) {
            Text(title)
            ShortcutBadge("↵", fontSize: 11, opacity: 0.6)
        }
        .padding(.horizontal, 13)
        .frame(height: 28)
    }
}

/// The capsule of dark glass the drawing tools sit on. Only the capsule casts the shadow: on the whole dock, it would be
/// blurred again every time the waveform moves.
struct DockChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(4)
            .background {
                Capsule().fill(NitTheme.obsidian.opacity(0.90)).shadow(color: NitTheme.darkShadow, radius: 14, y: 5)
                Capsule().fill(NitTheme.darkSheen)
            }
            .overlay {
                Capsule(style: .circular).strokeBorder(NitTheme.darkHairline, lineWidth: 1)
            }
            .fixedSize()
    }
}

/// A freehand stroke or an arrow, in the exported screenshot's geometry. The halo is a few wider lines rather than a blur,
/// which would be re-rasterized across the whole screen on every mouse move.
private struct PenMark: View {
    private static let lineWidth = AnnotationCanvas.lineWidth
    static let halo: [CGFloat] = [6, 4, 2]

    let mark: AnnotationCanvas.Mark

    var body: some View {
        switch mark {
        case .box, .note: EmptyView()
        case .sketch(let points): line(AnnotationPath.sketch(through: points))
        case .arrow(let start, let end):
            let (shaft, head) = AnnotationPath.arrow(from: start, to: end, lineWidth: Self.lineWidth)
            ZStack {
                ForEach(Self.halo, id: \.self) { width in
                    Path(head).stroke(.black.opacity(0.09), style: Self.style(width: width))
                }
                line(shaft)
                Path(head).fill(NitTheme.pen)
            }
        }
    }

    private func line(_ path: CGPath) -> some View {
        ZStack {
            ForEach(Self.halo, id: \.self) { width in
                Path(path).stroke(.black.opacity(0.09), style: Self.style(width: Self.lineWidth + width))
            }
            Path(path).stroke(NitTheme.pen, style: Self.style(width: Self.lineWidth))
        }
    }

    private static func style(width: CGFloat) -> StrokeStyle {
        StrokeStyle(lineWidth: width, lineCap: .round, lineJoin: .round)
    }
}

private struct FrozenImage: View {
    @ObservedObject var frame: FrozenFrame

    var body: some View {
        if let image = frame.image {
            Image(decorative: image, scale: frame.scale, orientation: .up)
                .resizable()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }
}

/// Solid layers around the holes, which only move while dragging. One even-odd path would re-rasterize the whole
/// screen on every mouse event.
private struct Scrim: View {
    let holes: [CGRect]
    let bounds: CGSize

    var body: some View {
        if !holes.isEmpty {
            let shades = ScreenRegion.tiles(around: holes, in: bounds)
            ZStack(alignment: .topLeading) {
                ForEach(shades.indices, id: \.self) { index in
                    Color.black.opacity(0.26)
                        .frame(width: shades[index].width, height: shades[index].height)
                        .offset(x: shades[index].minX, y: shades[index].minY)
                }
            }
            .allowsHitTesting(false)
        } else {
            Color.black.opacity(0.08).allowsHitTesting(false)
        }
    }
}

enum ScreenRegion {
    /// Non-overlapping rectangles that cover everything in `bounds` except `holes`, which may overlap each other.
    static func tiles(around holes: [CGRect], in bounds: CGSize) -> [CGRect] {
        let holes = holes.map { $0.intersection(CGRect(origin: .zero, size: bounds)) }.filter { !$0.isEmpty }
        let edges = Set([0, bounds.height] + holes.flatMap { [$0.minY, $0.maxY] }).sorted()
        return zip(edges, edges.dropFirst()).flatMap { top, bottom in
            var tiles: [CGRect] = []
            var x: CGFloat = 0
            func addTile(upTo end: CGFloat) {
                if end > x { tiles.append(CGRect(x: x, y: top, width: end - x, height: bottom - top)) }
            }
            for hole in holes.sorted(by: { $0.minX < $1.minX }) where hole.minY < bottom && hole.maxY > top {
                addTile(upTo: hole.minX)
                x = max(x, hole.maxX)
            }
            addTile(upTo: bounds.width)
            return tiles
        }
    }
}

/// Understated dark-glass `#1`, `#2`, … mono callout pills aligned with the exported screenshot's layout.
private struct Callouts: View {
    private static let height: CGFloat = 20

    let boxes: [CGRect]
    let bounds: CGSize

    var body: some View {
        let sizes = boxes.indices.map { CGSize(width: $0 < 9 ? 26 : 33, height: Self.height) }
        let frames = CalloutLayout.frames(for: boxes.map { $0.insetBy(dx: -4, dy: -4) }, badgeSizes: sizes, in: bounds)
        ForEach(frames.indices, id: \.self) { index in
            HStack(spacing: 0.5) {
                Text("#")
                    .foregroundStyle(NitTheme.ember)
                Text(verbatim: "\(index + 1)")
                    .foregroundStyle(.white.opacity(0.95))
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .frame(width: frames[index].width, height: frames[index].height)
            .background(NitTheme.obsidian.opacity(0.90), in: .rect(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(NitTheme.darkHairline, lineWidth: 0.75)
            }
            .shadow(color: NitTheme.darkShadow, radius: 5, y: 2)
            .offset(x: frames[index].minX, y: frames[index].minY)
            .accessibilityLabel("Mark \(index + 1)")
        }
    }
}

private struct NoteMarker: View {
    let ring: CGRect
    let dot: CGRect

    var body: some View {
        ZStack {
            Circle().fill(.white).shadow(color: .black.opacity(0.4), radius: 4, y: 1)
            Circle().fill(NitTheme.pen).frame(width: dot.width, height: dot.height)
        }
        .frame(width: ring.width, height: ring.height)
        .offset(x: ring.minX, y: ring.minY)
    }
}

/// The note, typed on the same dark glass as the dock. Closed, it still shows what will be saved.
private struct NoteCard: View {
    private static let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    @ObservedObject var note: NoteCardState
    let textView: NoteTextView
    let copiesWhenDone: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            NoteField(textView: textView, isEditing: note.isEditing)
                .frame(height: note.textHeight)
                .overlay(alignment: .topLeading) {
                    if note.isEmpty {
                        Text("What should change here?")
                            .font(.system(size: NoteCardLayout.font.pointSize))
                            .foregroundStyle(.white.opacity(0.42))
                            .allowsHitTesting(false)
                    }
                }
            Text(note.isEditing ? "↵ \(copiesWhenDone ? "Copy" : "Done")   ⇧↵ New line" : "N to edit")
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(.white.opacity(0.5))
                .frame(height: NoteCardLayout.footerHeight)
                .allowsHitTesting(false)
        }
        .padding([.horizontal, .top], NoteCardLayout.padding)
        .background {
            // Denser than the dock: it often covers text, which would show between the lines.
            // The shadow is the shape's alone: around the text view, it would be blurred again on every caret blink.
            Self.shape.fill(NitTheme.obsidian.opacity(0.97))
                .shadow(color: NitTheme.darkShadow, radius: 14, y: 5)
            Self.shape.fill(NitTheme.darkSheen)
        }
        .overlay {
            Self.shape.strokeBorder(note.isEditing ? NitTheme.darkHairlineFocused : NitTheme.darkHairline, lineWidth: 1)
        }
    }
}

private struct NoteField: NSViewRepresentable {
    let textView: NoteTextView
    let isEditing: Bool

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        scrollView.drawsBackground = false
        scrollView.verticalScrollElasticity = .none
        scrollView.documentView = textView
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        guard let window = textView.window, (window.firstResponder === textView) != isEditing else { return }
        window.makeFirstResponder(isEditing ? textView : nil)
    }
}

/// Plain text. Return is Done, Shift-Return a new line, and Esc or Tab gives the keyboard back to the tools.
final class NoteTextView: NSTextView {
    private let canvas: AnnotationCanvas
    var onKey: ((OverlayKey) -> Void)?

    init(canvas: AnnotationCanvas) {
        self.canvas = canvas
        let storage = NSTextStorage()
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: 0, height: CGFloat.greatestFiniteMagnitude))
        container.widthTracksTextView = true
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        let width = NoteCardLayout.width - NoteCardLayout.padding * 2
        super.init(frame: CGRect(x: 0, y: 0, width: width, height: 0), textContainer: container)
        // A text view doesn't keep its storage alive.
        ownedStorage = storage
        autoresizingMask = .width
        isVerticallyResizable = true
        maxSize = CGSize(width: CGFloat.greatestFiniteMagnitude, height: .greatestFiniteMagnitude)
        textContainerInset = .zero
        drawsBackground = false
        font = NoteCardLayout.font
        textColor = .white.withAlphaComponent(0.95)
        insertionPointColor = NitTheme.hex(0xFF5A47)
        isRichText = false
        importsGraphics = false
        allowsUndo = true
        // The note says exactly what was typed.
        isAutomaticQuoteSubstitutionEnabled = false
        isAutomaticDashSubstitutionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        setAccessibilityLabel("Note")
    }

    private var ownedStorage: NSTextStorage?

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

    override func becomeFirstResponder() -> Bool {
        guard super.becomeFirstResponder() else { return false }
        canvas.editNote()
        return true
    }

    /// Moving into its card takes the keyboard away from it.
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if canvas.isEditingNote { window?.makeFirstResponder(self) }
    }

    override func didChangeText() {
        super.didChangeText()
        guard let layoutManager, let textContainer else { return }
        canvas.noteState.setText(string, height: NoteCardLayout.textHeight(of: layoutManager, in: textContainer))
    }

    override func keyDown(with event: NSEvent) {
        // Return, Esc and Tab belong to the input method while it is composing.
        guard !hasMarkedText() else { return super.keyDown(with: event) }
        switch Int(event.keyCode) {
        case kVK_Return, kVK_ANSI_KeypadEnter:
            if event.modifierFlags.contains(.shift) {
                insertText("\n", replacementRange: selectedRange())
            } else if !event.isARepeat {
                onKey?(.done)
            }
        case kVK_Escape:
            if canvas.hasNote { canvas.finishEditingNote() } else { onKey?(.cancel) }
        case kVK_Tab: canvas.finishEditingNote()
        default: super.keyDown(with: event)
        }
    }
}

/// Whisper-thin 1.5pt warm-ember highlight frame with a subtle white inner hairline for contrast on any background.
/// Its halo is wider lines, as on `PenMark`: a blur would cover the whole box, which can be the whole screen.
private struct Highlight: View {
    let rect: CGRect

    var body: some View {
        let outer = rect.insetBy(dx: -2, dy: -2)
        ZStack {
            ForEach(PenMark.halo, id: \.self) { width in
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .inset(by: 0.75)
                    .stroke(.black.opacity(0.09), lineWidth: 1.5 + width)
            }
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(NitTheme.ember, lineWidth: 1.5)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .inset(by: 1.5)
                .strokeBorder(.white.opacity(0.58), lineWidth: 0.75)
        }
        .frame(width: outer.width, height: outer.height)
        .offset(x: outer.minX, y: outer.minY)
    }
}

/// AppKit mouse tracking: no gesture-recognition delay, and cursor rects that work while another app is active.
struct DrawingSurface: NSViewRepresentable {
    let canvas: AnnotationCanvas
    /// Keeps the crosshair off the dock and the note; cursor rects ignore views in front.
    let controlFrames: [CGRect]

    func makeNSView(context: Context) -> SurfaceView { SurfaceView(canvas: canvas) }

    func updateNSView(_ view: SurfaceView, context: Context) {
        guard view.controlFrames != controlFrames else { return }
        view.controlFrames = controlFrames
        view.window?.invalidateCursorRects(for: view)
    }

    final class SurfaceView: NSView {
        private let canvas: AnnotationCanvas
        var controlFrames: [CGRect] = []

        init(canvas: AnnotationCanvas) {
            self.canvas = canvas
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override var isFlipped: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            for tile in ScreenRegion.tiles(around: controlFrames, in: bounds.size) {
                addCursorRect(tile, cursor: .crosshair)
            }
            for frame in controlFrames { addCursorRect(frame, cursor: .arrow) }
        }

        override func mouseDown(with event: NSEvent) { canvas.began(at: location(of: event)) }
        override func mouseDragged(with event: NSEvent) { canvas.moved(to: location(of: event)) }
        override func mouseUp(with event: NSEvent) { canvas.ended(at: location(of: event)) }

        private func location(of event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    }
}
