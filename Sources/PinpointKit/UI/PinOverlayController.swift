import AppKit
import AVFoundation
import Carbon.HIToolbox
import Speech
import SwiftUI

/// The frozen-screen overlay: draw on what you see, keep talking, and press Return. No form, no window to come back
/// from; the app under test never loses focus.
///
/// Holds the only UI reference to the freeze-frame and drops it on every dismissal. If you need the image to render
/// pin assets after `onSubmit`, keep your own reference and release it when done.
@MainActor
public final class PinOverlayController<Voice: VoiceTranscribing> {
    private let voice: Voice
    private var panel: OverlayPanel?
    private var frame: FrozenFrame?
    private var canvas: AnnotationCanvas?
    private var onSubmit: ((PinDraft) -> Void)?
    private var onCancel: (() -> Void)?
    /// The dictation this overlay started. Only that one is stopped on dismissal, never live narration or a newer
    /// recording.
    private var listening: OverlayVoiceSession<Voice>?
    /// The next overlay starts with the tool last used here. An arrow is a one-off, so it isn't remembered.
    private var lastTool = AnnotationTool.sketch

    public init(voice: Voice) {
        self.voice = voice
    }

    public var isPresented: Bool { panel != nil }

    /// Covers `screen` with `image`, which should be a capture of that same screen. Replaces any overlay already up,
    /// cancelling it. Exactly one of the callbacks fires, after the overlay is gone.
    /// - Parameters:
    ///   - listensImmediately: Starts dictation now, unless something is recording or the microphone was refused.
    ///   - resumesNarration: Turning the microphone on here starts narration, which carries on after this overlay.
    ///   - onMute: The user turned the microphone off (true) or on here.
    ///   - onSubmit: Receives what was drawn, without a note; the host knows what was said.
    public func present(
        image: CGImage,
        on screen: NSScreen,
        listensImmediately: Bool = false,
        resumesNarration: Bool = false,
        onMute: @escaping (Bool) -> Void = { _ in },
        onSubmit: @escaping (PinDraft) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        cancel()
        self.onSubmit = onSubmit
        self.onCancel = onCancel

        let frame = FrozenFrame(image: image, scale: screen.backingScaleFactor)
        let canvas = AnnotationCanvas(bounds: screen.frame.size, tool: lastTool)
        let panel = OverlayPanel(covering: screen)
        let listening = OverlayVoiceSession(voice: voice)
        listening.resumesNarration = resumesNarration
        listening.onMute = onMute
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
            voice: voice,
            listening: listening,
            onDone: { [weak self] in self?.submit() }
        ))
        // A notched display would otherwise inset the frozen image and shift it against the real screen.
        host.safeAreaRegions = []
        host.sizingOptions = []
        panel.contentView = host

        self.frame = frame
        self.canvas = canvas
        self.panel = panel
        self.listening = listening
        panel.setFrame(screen.frame, display: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
        if listensImmediately { listening.listenNow() }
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
final class OverlayVoiceSession<Voice: VoiceTranscribing>: ObservableObject {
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
        self.willPrompt = willPrompt ?? { MicrophoneAccess.promptPending(for: voice) }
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

    /// The first dictation asks for the microphone and, until local Whisper is ready, Speech Recognition.
    static func promptPending(for voice: some VoiceTranscribing) -> Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
            || (voice.localModel?.runner == nil && SFSpeechRecognizer.authorizationStatus() == .notDetermined)
    }
}

// MARK: - Panel

private final class OverlayPanel: NSPanel {
    static let coveringLevel = NSWindow.Level.screenSaver

    var onKey: ((OverlayKey) -> Void)?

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
        sharingType = .none
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        backgroundColor = .black
        hasShadow = false
        isMovable = false
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityLabel("Pin an issue")
    }

    /// The default pushes windows below the menu bar.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }

    /// There is nothing to type into, so every key is either a command or ignored without a beep.
    override func sendEvent(_ event: NSEvent) {
        guard event.type == .keyDown else { return super.sendEvent(event) }
        guard !event.isARepeat, let key = OverlayKey(event) else { return }
        onKey?(key)
    }
}

/// What the keyboard does while the screen is frozen.
enum OverlayKey: Equatable {
    case cancel, done, undo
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

private struct PinOverlayView<Voice: VoiceTranscribing>: View {
    let frame: FrozenFrame
    @ObservedObject var canvas: AnnotationCanvas
    let voice: Voice
    let listening: OverlayVoiceSession<Voice>
    let onDone: () -> Void

    @State private var dockFrame: CGRect?

    var body: some View {
        let marks = canvas.visibleMarks
        let boxes = canvas.visibleBoxes
        ZStack(alignment: .topLeading) {
            FrozenImage(frame: frame)
            Scrim(holes: boxes, bounds: canvas.bounds)
            DrawingSurface(canvas: canvas, dockFrame: dockFrame)
            Group {
                ForEach(boxes.indices, id: \.self) { Highlight(rect: boxes[$0]) }
                ForEach(marks.indices, id: \.self) { PenMark(mark: marks[$0]) }
                Callouts(boxes: boxes, bounds: canvas.bounds)
            }
            .allowsHitTesting(false)
            VStack(spacing: 10) {
                if marks.isEmpty { hint }
                AnnotationDock(canvas: canvas, voice: voice, listening: listening, onDone: onDone)
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { dockFrame = $0 }
            }
            // Out of the way while the pen passes under it.
            .opacity(canvas.draft == nil ? 1 : 0.35)
            .animation(.easeOut(duration: 0.12), value: canvas.draft == nil)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
            .padding(.bottom, 40)
        }
        .frame(width: canvas.bounds.width, height: canvas.bounds.height, alignment: .topLeading)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
    }

    private var hint: some View {
        Text("Draw on what you see and keep talking. Esc cancels.")
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.white.opacity(0.86))
            .padding(.horizontal, 12)
            .frame(height: 26)
            .background(PinpointTheme.obsidian.opacity(0.72), in: .capsule)
            .allowsHitTesting(false)
    }
}

/// The only controls on the frozen screen: what to draw with, undo, whether the microphone hears you, and Done.
private struct AnnotationDock<Voice: VoiceTranscribing>: View {
    @ObservedObject var canvas: AnnotationCanvas
    @ObservedObject var voice: Voice
    @ObservedObject var listening: OverlayVoiceSession<Voice>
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
                DockDoneLabel()
            }
            .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 14, fontSize: 12, onDarkSurface: true))
            .help("Save and go back (Return or Space)")
        }
        .modifier(DockChrome())
    }

    private func toolButton(_ tool: AnnotationTool) -> some View {
        HoverReader { isHovered in
            let isSelected = canvas.tool == tool
            Button { canvas.tool = tool } label: {
                DockItem(label: tool.label, symbol: tool.symbol, keys: tool.keys[0])
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(isSelected ? 0.96 : isHovered ? 0.84 : 0.60))
                    .background(.white.opacity(isSelected ? 0.14 : isHovered ? 0.06 : 0), in: .capsule)
                    .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help("\(tool.label) (\(tool.keys.map { $0.uppercased() }.joined(separator: " or ")))")
            .accessibilityAddTraits(isSelected ? .isSelected : [])
        }
    }

    /// Bars that follow the voice show it is still listening; clicking mutes or listens again.
    private var microphone: some View {
        Button(action: listening.toggle) {
            Group {
                if voice.isRecording {
                    LiveAudioWaveform(meter: voice.levelMeter, color: PinpointTheme.pen, width: 18, height: 14)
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
        Rectangle().fill(PinpointTheme.darkDivider).frame(width: 1, height: 14).padding(.horizontal, 3)
    }
}

struct DockItem: View {
    let label: String
    let symbol: String
    let keys: String

    var body: some View {
        HStack(spacing: 5) {
            Image(systemName: symbol).font(.system(size: 11, weight: .medium))
            Text(label)
            ShortcutBadge(keys, fontSize: 10, opacity: 0.5)
        }
        .padding(.horizontal, 10)
        .frame(height: 28)
    }
}

struct DockDoneLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            Text("Done")
            ShortcutBadge("↵", fontSize: 11, opacity: 0.6)
        }
        .padding(.horizontal, 13)
        .frame(height: 28)
    }
}

/// The capsule of dark glass the drawing tools sit on.
struct DockChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(4)
            .background {
                Capsule().fill(PinpointTheme.obsidian.opacity(0.90))
                Capsule().fill(PinpointTheme.darkSheen)
            }
            .overlay {
                Capsule(style: .circular).strokeBorder(PinpointTheme.darkHairline, lineWidth: 1)
            }
            .shadow(color: PinpointTheme.darkShadow, radius: 14, y: 5)
            .fixedSize()
    }
}

/// A freehand stroke or an arrow, in the exported PNG's geometry. The halo is a few wider lines rather than a blur,
/// which would be re-rasterized across the whole screen on every mouse move.
private struct PenMark: View {
    private static let lineWidth: CGFloat = 3
    private static let halo: [CGFloat] = [6, 4, 2]

    let mark: AnnotationCanvas.Mark

    var body: some View {
        switch mark {
        case .box: EmptyView()
        case .sketch(let points): line(AnnotationPath.sketch(through: points))
        case .arrow(let start, let end):
            let (shaft, head) = AnnotationPath.arrow(from: start, to: end, lineWidth: Self.lineWidth)
            ZStack {
                ForEach(Self.halo, id: \.self) { width in
                    Path(head).stroke(.black.opacity(0.09), style: Self.style(width: width))
                }
                line(shaft)
                Path(head).fill(PinpointTheme.pen)
            }
        }
    }

    private func line(_ path: CGPath) -> some View {
        ZStack {
            ForEach(Self.halo, id: \.self) { width in
                Path(path).stroke(.black.opacity(0.09), style: Self.style(width: Self.lineWidth + width))
            }
            Path(path).stroke(PinpointTheme.pen, style: Self.style(width: Self.lineWidth))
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

/// Understated dark-glass `#1`, `#2`, … mono callout pills aligned with the exported PNG's layout.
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
                    .foregroundStyle(PinpointTheme.ember)
                Text(verbatim: "\(index + 1)")
                    .foregroundStyle(.white.opacity(0.95))
            }
            .font(.system(size: 11, weight: .semibold, design: .monospaced))
            .frame(width: frames[index].width, height: frames[index].height)
            .background(PinpointTheme.obsidian.opacity(0.90), in: .rect(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(PinpointTheme.darkHairline, lineWidth: 0.75)
            }
            .shadow(color: PinpointTheme.darkShadow, radius: 5, y: 2)
            .offset(x: frames[index].minX, y: frames[index].minY)
            .accessibilityLabel("Box \(index + 1)")
        }
    }
}

/// Whisper-thin 1.5pt warm-ember highlight frame with a subtle white inner hairline for contrast on any background.
private struct Highlight: View {
    let rect: CGRect

    var body: some View {
        let outer = rect.insetBy(dx: -2, dy: -2)
        ZStack {
            RoundedRectangle(cornerRadius: 4, style: .continuous)
                .strokeBorder(PinpointTheme.ember, lineWidth: 1.5)
                .shadow(color: .black.opacity(0.30), radius: 4, y: 1)
            RoundedRectangle(cornerRadius: 3, style: .continuous)
                .inset(by: 1.5)
                .strokeBorder(.white.opacity(0.58), lineWidth: 0.75)
        }
        .frame(width: outer.width, height: outer.height)
        .offset(x: outer.minX, y: outer.minY)
    }
}

/// AppKit mouse tracking: no gesture-recognition delay, and cursor rects that work while another app is active.
private struct DrawingSurface: NSViewRepresentable {
    let canvas: AnnotationCanvas
    /// Keeps the crosshair off the dock; cursor rects ignore views in front.
    let dockFrame: CGRect?

    func makeNSView(context: Context) -> SurfaceView { SurfaceView(canvas: canvas) }

    func updateNSView(_ view: SurfaceView, context: Context) {
        guard view.dockFrame != dockFrame else { return }
        view.dockFrame = dockFrame
        view.window?.invalidateCursorRects(for: view)
    }

    final class SurfaceView: NSView {
        private let canvas: AnnotationCanvas
        var dockFrame: CGRect?

        init(canvas: AnnotationCanvas) {
            self.canvas = canvas
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            for tile in ScreenRegion.tiles(around: [dockFrame].compactMap(\.self), in: bounds.size) {
                addCursorRect(tile, cursor: .crosshair)
            }
            if let dockFrame { addCursorRect(dockFrame, cursor: .arrow) }
        }

        override func mouseDown(with event: NSEvent) { canvas.began(at: location(of: event)) }
        override func mouseDragged(with event: NSEvent) { canvas.moved(to: location(of: event)) }
        override func mouseUp(with event: NSEvent) { canvas.ended(at: location(of: event)) }

        private func location(of event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    }
}
