import AppKit
import SwiftUI

/// The floating ambient session pill (Wispr Flow-inspired).
/// Tucked near bottom-center above the Dock, draggable anywhere, and never takes focus so the app under test
/// stays frontmost while you browse and pin.
@MainActor
public final class FloatingHUDController {
    private let onPinIssue: () -> Void
    private let onEndSession: () -> Void
    private let onToggleVoice: () -> Void
    private let model = HUDModel()
    private var panel: HUDPanel?
    private var messageExpiry: Task<Void, Never>?

    public init(
        onPinIssue: @escaping () -> Void,
        onEndSession: @escaping () -> Void,
        onToggleVoice: @escaping () -> Void
    ) {
        self.onPinIssue = onPinIssue
        self.onEndSession = onEndSession
        self.onToggleVoice = onToggleVoice
    }

    /// Lights up the Live Voice equalizer. The host keeps it in step with the microphone.
    public var isVoiceActive: Bool {
        get { model.isVoiceActive }
        set { model.isVoiceActive = newValue }
    }

    /// Makes the Live Voice bars follow the microphone instead of breathing.
    public var levelMeter: AudioLevelMeter? {
        get { model.levelMeter }
        set { model.levelMeter = newValue }
    }

    /// Shown next to the actions they trigger.
    public var shortcuts: HotKeyBindings {
        get { model.shortcuts }
        set { model.shortcuts = newValue }
    }

    public var isVisible: Bool { panel?.isVisible ?? false }

    /// Shows the pill bottom-center above the Dock on the screen under the pointer. Calling again while visible
    /// only updates it, so a pill the user dragged stays put.
    public func show(_ status: LiveSessionStatus) {
        model.status = status
        guard panel == nil else { return }

        let panel = HUDPanel(label: "Renn session")
        self.panel = panel
        panel.showAboveDock(FirstMouseHostingView(rootView: HUDView(
            model: model,
            onPinIssue: onPinIssue,
            onEndSession: onEndSession,
            onToggleVoice: onToggleVoice,
            onResize: { [weak panel] in panel?.resize(to: $0) }
        )))
    }

    public func updatePinCount(_ count: Int) {
        model.status.pinCount = count
    }

    /// Shows a quiet transient notice above the pill, where the user is already looking.
    public func showMessage(_ message: String, for duration: Duration = .seconds(6)) {
        model.message = message
        messageExpiry?.cancel()
        messageExpiry = Task {
            try? await Task.sleep(for: duration)
            guard !Task.isCancelled else { return }
            model.message = nil
        }
    }

    public func hide() {
        messageExpiry?.cancel()
        model.message = nil
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel = nil
    }
}

extension NSScreen {
    /// `NSScreen.main` follows the key window, which a background app doesn't have.
    static var underPointer: NSScreen? {
        screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? main
    }
}

/// Floats over every app without ever taking focus from it.
final class HUDPanel: NSPanel {
    private static let gapAboveDock: CGFloat = 14

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init(label: String) {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        level = .floating
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityLabel(label)
    }

    /// Bottom-center on the screen under the pointer.
    func showAboveDock(_ host: NSView) {
        contentView = host
        let size = host.fittingSize
        let area = NSScreen.underPointer?.visibleFrame ?? .zero
        setFrame(
            NSRect(
                x: (area.midX - size.width / 2).rounded(),
                y: (area.minY + Self.gapAboveDock).rounded(),
                width: size.width,
                height: size.height
            ),
            display: true
        )
        orderFrontRegardless()
    }

    /// Keeps it horizontally centered and bottom-anchored, so notices floating above never shift the pill.
    func resize(to size: CGSize) {
        guard size.width > 0, frame.size != size else { return }
        var frame = frame
        frame.origin.x = (frame.midX - size.width / 2).rounded()
        frame.size = size
        setFrame(frame, display: true)
        invalidateShadow()
    }
}

/// The dark glass of the session pill, for content at least twice as high as its corner radius.
struct GlassPill: ViewModifier {
    private static let radius: CGFloat = 17

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: Self.radius, style: .circular)
        content
            .background {
                GlassBackground(material: .hudWindow, cornerRadius: Self.radius)
                shape.fill(NitTheme.obsidian.opacity(0.84))
                shape.fill(NitTheme.darkSheen)
            }
            .overlay {
                shape.strokeBorder(NitTheme.darkHairline, lineWidth: 1)
            }
    }
}

/// Lets the first click press a button instead of being spent on focusing a window that can't take focus.
final class FirstMouseHostingView<Content: View>: NSHostingView<Content> {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

@MainActor
private final class HUDModel: ObservableObject {
    @Published var status = LiveSessionStatus(startedAt: .now)
    @Published var isVoiceActive = false
    @Published var message: String?
    @Published var shortcuts = HotKeyBindings()
    var levelMeter: AudioLevelMeter?
}

private struct HUDView: View {
    @ObservedObject var model: HUDModel
    let onPinIssue: () -> Void
    let onEndSession: () -> Void
    let onToggleVoice: () -> Void
    let onResize: (CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        VStack(spacing: 6) {
            if let message = model.message {
                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.92))
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 340)
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(NitTheme.obsidian.opacity(0.92))
                    }
                    .overlay {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .strokeBorder(NitTheme.darkHairline, lineWidth: 1)
                    }
            }
            pill
        }
        .fixedSize()
        .onGeometryChange(for: CGSize.self, of: \.size, action: onResize)
    }

    private var pill: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                RecordingIndicator(diameter: 6)
                ElapsedTime(since: model.status.startedAt)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.white.opacity(0.86))
            }
            .accessibilityElement(children: .combine)

            divider

            Text(NitTheme.pinCount(model.status.pinCount))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(model.status.pinCount)))
                .animation(.snappy(duration: 0.22), value: model.status.pinCount)
                .foregroundStyle(.white.opacity(0.54))
                .padding(.horizontal, 2)

            divider

            HStack(spacing: 4) {
                voiceButton

                Button(action: onPinIssue) {
                    HStack(spacing: 5) {
                        Image(systemName: "viewfinder")
                            .font(.system(size: 10.5, weight: .semibold))
                        Text("Pin")
                        ShortcutBadge(model.shortcuts.pinIssue.displayString, fontSize: 10, opacity: 0.56)
                    }
                    .fixedSize()
                    .padding(.horizontal, 10)
                    .frame(height: 24)
                }
                .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 12, fontSize: 11.5, onDarkSurface: true))
                .help("Freeze the screen and draw on it")

                Button(action: onEndSession) {
                    Text("End")
                        .fixedSize()
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                }
                .buttonStyle(TactileButtonStyle(.ghost, cornerRadius: 12, fontSize: 11.5, onDarkSurface: true))
                .help("End the session and \(model.status.copiesOnEnd ? "copy it" : "review") (\(model.shortcuts.endSession.displayString))")
            }
        }
        .padding(.leading, 12)
        .padding(.trailing, 5)
        .frame(height: 34)
        .modifier(GlassPill())
    }

    private var divider: some View {
        Rectangle()
            .fill(NitTheme.darkDivider)
            .frame(width: 1, height: 13)
    }

    /// Fixed width across idle and listening states so toggling never shifts the pill under the pointer.
    private var voiceButton: some View {
        HoverReader { isHovered in
            Button(action: onToggleVoice) {
                HStack(spacing: 5) {
                    ZStack {
                        if model.isVoiceActive, let meter = model.levelMeter {
                            LiveAudioWaveform(meter: meter, color: NitTheme.ember, width: 16, height: 11)
                        } else if model.isVoiceActive {
                            AudioWaveform(isActive: true, color: NitTheme.ember, width: 16, height: 11)
                        } else {
                            Image(systemName: "mic")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.white.opacity(isHovered ? 0.88 : 0.62))
                        }
                    }
                    .frame(width: 16, height: 12)

                    Text("Voice")
                        .fixedSize()
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(
                            model.isVoiceActive
                                ? .white.opacity(0.95)
                                : .white.opacity(isHovered ? 0.90 : 0.68)
                        )
                }
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(voiceBackground(isHovered: isHovered), in: .capsule)
                .overlay {
                    Capsule(style: .circular).strokeBorder(voiceBorder(isHovered: isHovered), lineWidth: 0.75)
                }
                .contentShape(.capsule)
            }
            .buttonStyle(.plain)
            .help(voiceHelp)
            .accessibilityLabel(model.isVoiceActive ? "Voice listening" : "Voice")
            .accessibilityAddTraits(model.isVoiceActive ? .isSelected : [])
        }
    }

    private var voiceHelp: String {
        let action = model.isVoiceActive
            ? "Stop listening"
            : "Narrate while you browse; everything you say goes into the walkthrough"
        return "\(action) (\(model.shortcuts.toggleVoice.displayString))"
    }

    private func voiceBackground(isHovered: Bool) -> Color {
        if model.isVoiceActive {
            return NitTheme.ember.opacity(isHovered ? 0.22 : 0.15)
        }
        return .white.opacity(isHovered ? 0.10 : 0.05)
    }

    private func voiceBorder(isHovered: Bool) -> Color {
        if model.isVoiceActive {
            return NitTheme.ember.opacity(isHovered ? 0.52 : 0.36)
        }
        return .white.opacity(isHovered ? 0.13 : 0.07)
    }
}
