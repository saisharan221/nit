import AppKit
import AVFoundation
import Speech
import SwiftUI

/// The frozen-screen overlay: drag a box or click for the full screen, then describe the issue. Dragging again while
/// describing adds more numbered boxes.
///
/// Holds the only UI reference to the freeze-frame and drops it on every dismissal. If you need the image to render
/// pin assets after `onSubmit`, keep your own reference and release it when done.
@MainActor
public final class PinOverlayController<Voice: VoiceTranscribing> {
    private let voice: Voice
    private var panel: OverlayPanel?
    private var frame: FrozenFrame?
    private var onCancel: (() -> Void)?
    /// The dictation this overlay started. Only that one is stopped on dismissal, never live narration or a newer
    /// recording.
    private var voiceToken: UUID?

    public init(voice: Voice) {
        self.voice = voice
    }

    public var isPresented: Bool { panel != nil }

    /// Covers `screen` with `image`, which should be a capture of that same screen. Replaces any overlay already up,
    /// cancelling it. Exactly one of the callbacks fires, after the overlay is gone.
    /// - Parameter initialVoiceText: Narration from just before the pin. It starts the note, and if `voice` is still
    ///   recording, what is said next continues it.
    public func present(
        image: CGImage,
        on screen: NSScreen,
        initialVoiceText: String = "",
        onSubmit: @escaping (PinDraft) -> Void,
        onCancel: @escaping () -> Void = {}
    ) {
        cancel()
        self.onCancel = onCancel

        let frame = FrozenFrame(image: image, scale: screen.backingScaleFactor)
        let selection = SelectionModel(bounds: screen.frame.size)
        let panel = OverlayPanel(covering: screen)
        panel.onEscape = { [weak self] in self?.cancel() }
        panel.onReturn = { [weak selection] in selection?.confirmFullScreen() ?? false }

        let host = FirstMouseHostingView(rootView: PinOverlayView(
            frame: frame,
            selection: selection,
            voice: voice,
            initialVoiceText: initialVoiceText,
            startVoice: { [weak self] in try await self?.startVoice() },
            onSubmit: { [weak self] draft in
                var draft = draft
                draft.selectionRects = selection.normalizedRects
                self?.dismiss()
                onSubmit(draft)
            },
            onCancel: { [weak self] in self?.cancel() }
        ))
        // A notched display would otherwise inset the frozen image and shift it against the real screen.
        host.safeAreaRegions = []
        host.sizingOptions = []
        panel.contentView = host

        self.frame = frame
        self.panel = panel
        panel.setFrame(screen.frame, display: true)
        panel.makeKeyAndOrderFront(nil)
        panel.orderFrontRegardless()
    }

    /// Same as pressing Esc. No-op when nothing is presented.
    public func cancel() {
        guard panel != nil else { return }
        let onCancel = onCancel
        dismiss()
        onCancel?()
    }

    private func dismiss() {
        if let voiceToken { voice.stop(token: voiceToken) }
        voiceToken = nil
        onCancel = nil
        frame?.image = nil
        frame = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    /// The first dictation shows macOS permission prompts, which open below this panel's normal level and would be
    /// invisible behind the frozen screen.
    private func startVoice() async throws -> UUID {
        let willPrompt = AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined
            || SFSpeechRecognizer.authorizationStatus() == .notDetermined
        let panel = panel
        if willPrompt { panel?.level = .normal }
        defer {
            if willPrompt, let panel, self.panel === panel {
                panel.level = OverlayPanel.coveringLevel
                panel.makeKeyAndOrderFront(nil)
            }
        }
        let token = try await voice.start()
        // Dismissed while macOS asked for permission: nobody is left to use this recording.
        guard let panel, self.panel === panel else {
            voice.stop(token: token)
            return token
        }
        voiceToken = token
        return token
    }
}

// MARK: - Panel

private final class OverlayPanel: NSPanel {
    static let coveringLevel = NSWindow.Level.screenSaver

    var onEscape: (() -> Void)?
    /// Returns whether the key was used.
    var onReturn: (() -> Bool)?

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

    /// Handled before the text fields, whose field editors use Esc for completions. A half-composed character still
    /// gets its own Esc and Return.
    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, (firstResponder as? NSTextView)?.hasMarkedText() != true {
            switch event.keyCode {
            case 53:
                onEscape?()
                return
            case 36, 76:
                if onReturn?() == true { return }
            default: break
            }
        }
        super.sendEvent(event)
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || EditingShortcuts.perform(event, in: self)
    }
}

// MARK: - State

/// Separate from `SelectionModel` so dragging never re-evaluates the image, and clearable so the bitmap is freed even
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

@MainActor
private final class SelectionModel: ObservableObject {
    /// Below this the gesture was a click, so it pins the full screen.
    private static let minimumDrag: CGFloat = 6

    let bounds: CGSize
    /// Finished boxes in `#1`, `#2`, … order. Top-left origin, in points. Empty for full-screen pins.
    @Published private(set) var rects: [CGRect] = []
    /// The box being dragged.
    @Published private(set) var draggedRect: CGRect?
    @Published private(set) var isComposing = false
    /// What the composer was opened beside. Fixed from then on, so adding or undoing boxes never moves it.
    private(set) var anchorRect: CGRect?
    private(set) var clickPoint: CGPoint
    private var dragStart: CGPoint?

    init(bounds: CGSize) {
        self.bounds = bounds
        clickPoint = CGPoint(x: bounds.width / 2, y: bounds.height / 3)
    }

    var allRects: [CGRect] { rects + [draggedRect].compactMap(\.self) }
    var normalizedRects: [NormalizedRect] { rects.compactMap { NormalizedRect($0, in: bounds) } }

    func began(at point: CGPoint) {
        dragStart = point
        draggedRect = nil
    }

    func moved(to point: CGPoint) {
        guard let start = dragStart else { return }
        let end = CGPoint(x: min(max(point.x, 0), bounds.width), y: min(max(point.y, 0), bounds.height))
        let dragged = CGRect(x: start.x, y: start.y, width: end.x - start.x, height: end.y - start.y).standardized
        guard draggedRect != nil || max(dragged.width, dragged.height) >= Self.minimumDrag else { return }
        draggedRect = dragged.integral
    }

    func ended(at point: CGPoint) {
        guard dragStart != nil else { return }
        moved(to: point)
        dragStart = nil
        if let draggedRect, min(draggedRect.width, draggedRect.height) >= Self.minimumDrag { rects.append(draggedRect) }
        draggedRect = nil
        guard !isComposing else { return }
        anchorRect = rects.first
        clickPoint = point
        isComposing = true
    }

    func undoLastBox() {
        _ = rects.popLast()
    }

    func confirmFullScreen() -> Bool {
        guard !isComposing, dragStart == nil else { return false }
        isComposing = true
        return true
    }
}

// MARK: - Views

private struct PinOverlayView<Voice: VoiceTranscribing>: View {
    let frame: FrozenFrame
    @ObservedObject var selection: SelectionModel
    let voice: Voice
    let initialVoiceText: String
    let startVoice: () async throws -> UUID?
    let onSubmit: (PinDraft) -> Void
    let onCancel: () -> Void

    @State private var composerFrame: CGRect?

    var body: some View {
        let boxes = selection.allRects
        ZStack(alignment: .topLeading) {
            FrozenImage(frame: frame)
            Scrim(holes: boxes, bounds: selection.bounds, isFullScreenPin: isFullScreenPin)
            SelectionSurface(model: selection, composerFrame: composerFrame)
            Group {
                if !boxes.isEmpty {
                    ForEach(boxes.indices, id: \.self) { Highlight(rect: boxes[$0]) }
                    Callouts(boxes: boxes, bounds: selection.bounds)
                    if let rect = selection.draggedRect { dimensions(of: rect) }
                } else if isFullScreenPin {
                    ZStack {
                        Rectangle().strokeBorder(PinpointTheme.ember, lineWidth: 2)
                        Rectangle().inset(by: 2).strokeBorder(.white.opacity(0.45), lineWidth: 0.75)
                    }
                } else {
                    hint
                }
            }
            .allowsHitTesting(false)
            if selection.isComposing {
                ComposerPlacement(selection: selection.anchorRect, clickPoint: selection.clickPoint) {
                    PinComposerView(
                        voice: voice,
                        initialVoiceText: initialVoiceText,
                        boxCount: selection.rects.count,
                        onUndoBox: selection.undoLastBox,
                        startVoice: startVoice,
                        onSubmit: onSubmit,
                        onCancel: onCancel
                    )
                    .onGeometryChange(for: CGRect.self, of: { $0.frame(in: .global) }) { composerFrame = $0 }
                }
            }
        }
        .frame(width: selection.bounds.width, height: selection.bounds.height, alignment: .topLeading)
        .ignoresSafeArea()
    }

    private var isFullScreenPin: Bool { selection.isComposing && selection.allRects.isEmpty }

    private var hint: some View {
        HStack(spacing: 8) {
            Text("Drag to highlight")
            whisperDot
            Text("Drag again for #2")
            whisperDot
            ShortcutBadge("Esc", fontSize: 10.5, opacity: 0.78)
                .padding(.horizontal, 5)
                .frame(height: 18)
                .background(.white.opacity(0.08), in: .rect(cornerRadius: 4, style: .continuous))
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.88))
        .padding(.horizontal, 14)
        .frame(height: 30)
        .background {
            Capsule().fill(PinpointTheme.obsidian.opacity(0.86))
            Capsule().fill(PinpointTheme.darkSheen)
        }
        .overlay {
            Capsule().strokeBorder(PinpointTheme.darkHairline, lineWidth: 1)
        }
        .shadow(color: PinpointTheme.darkShadow, radius: 12, y: 4)
        .frame(maxWidth: .infinity)
        .padding(.top, 46)
    }

    private var whisperDot: some View {
        Text("·")
            .foregroundStyle(.white.opacity(0.32))
            .accessibilityHidden(true)
    }

    private func dimensions(of rect: CGRect) -> some View {
        let pixels = frame.pixelSize
        let width = Int((rect.width / selection.bounds.width * pixels.width).rounded())
        let height = Int((rect.height / selection.bounds.height * pixels.height).rounded())
        let below = rect.maxY + 10
        let fitsBelow = below + 24 <= selection.bounds.height
        return Text(verbatim: "\(width) × \(height)")
            .font(.system(size: 10.5, weight: .medium, design: .monospaced))
            .foregroundStyle(.white.opacity(0.86))
            .padding(.horizontal, 7)
            .frame(height: 20)
            .background(PinpointTheme.obsidian.opacity(0.86), in: .rect(cornerRadius: 6, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .strokeBorder(PinpointTheme.darkHairline, lineWidth: 0.75)
            }
            .shadow(color: PinpointTheme.darkShadow, radius: 6, y: 2)
            .fixedSize()
            .offset(
                x: min(max(rect.minX, 8), selection.bounds.width - 110),
                y: fitsBelow ? below : max(rect.minY - 30, 8)
            )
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
    let isFullScreenPin: Bool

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
        } else if !isFullScreenPin {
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

/// Positions the composer from its measured size, so it never appears in the wrong place for a frame.
struct ComposerPlacement: Layout {
    private static let gap: CGFloat = 16
    private static let margin: CGFloat = 16

    let selection: CGRect?
    let clickPoint: CGPoint

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        proposal.replacingUnspecifiedDimensions()
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        for subview in subviews {
            let size = subview.sizeThatFits(.unspecified)
            let origin = Self.origin(for: size, selection: selection, clickPoint: clickPoint, in: bounds.size)
            subview.place(
                at: CGPoint(x: bounds.minX + origin.x, y: bounds.minY + origin.y),
                proposal: ProposedViewSize(size)
            )
        }
    }

    /// Beside the selection (right, left, below, above), else inside its bottom-right corner. Always on screen.
    static func origin(for size: CGSize, selection: CGRect?, clickPoint: CGPoint, in bounds: CGSize) -> CGPoint {
        let maxX = max(margin, bounds.width - size.width - margin)
        let maxY = max(margin, bounds.height - size.height - margin)
        func clamped(_ x: CGFloat, _ y: CGFloat) -> CGPoint {
            CGPoint(x: min(max(x, margin), maxX).rounded(), y: min(max(y, margin), maxY).rounded())
        }
        guard let selection else { return clamped(clickPoint.x + gap, clickPoint.y + gap) }

        let right = selection.maxX + gap
        if right <= maxX { return clamped(right, selection.minY) }
        let left = selection.minX - gap - size.width
        if left >= margin { return clamped(left, selection.minY) }
        let below = selection.maxY + gap
        if below <= maxY { return clamped(selection.minX, below) }
        let above = selection.minY - gap - size.height
        if above >= margin { return clamped(selection.minX, above) }
        return clamped(selection.maxX - size.width - gap, selection.maxY - size.height - gap)
    }
}

/// AppKit mouse tracking: no gesture-recognition delay, and cursor rects that work while another app is active.
private struct SelectionSurface: NSViewRepresentable {
    let model: SelectionModel
    /// Keeps the crosshair off the composer; cursor rects ignore views in front.
    let composerFrame: CGRect?

    func makeNSView(context: Context) -> SurfaceView { SurfaceView(model: model) }

    func updateNSView(_ view: SurfaceView, context: Context) {
        guard view.composerFrame != composerFrame else { return }
        view.composerFrame = composerFrame
        view.window?.invalidateCursorRects(for: view)
    }

    final class SurfaceView: NSView {
        private let model: SelectionModel
        var composerFrame: CGRect?

        init(model: SelectionModel) {
            self.model = model
            super.init(frame: .zero)
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override var isFlipped: Bool { true }
        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        override func resetCursorRects() {
            for tile in ScreenRegion.tiles(around: [composerFrame].compactMap(\.self), in: bounds.size) {
                addCursorRect(tile, cursor: .crosshair)
            }
            if let composerFrame { addCursorRect(composerFrame, cursor: .arrow) }
        }

        override func mouseDown(with event: NSEvent) { model.began(at: location(of: event)) }
        override func mouseDragged(with event: NSEvent) { model.moved(to: location(of: event)) }
        override func mouseUp(with event: NSEvent) { model.ended(at: location(of: event)) }

        private func location(of event: NSEvent) -> CGPoint { convert(event.locationInWindow, from: nil) }
    }
}
