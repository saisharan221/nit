import AppKit
import SwiftUI

/// The floating session pill. It never takes focus, so the app under test stays frontmost while you pin.
@MainActor
public final class FloatingHUDController {
    private static let gapBelowMenuBar: CGFloat = 10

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

    /// Lights up the Live Voice button. The host keeps it in step with the microphone.
    public var isVoiceActive: Bool {
        get { model.isVoiceActive }
        set { model.isVoiceActive = newValue }
    }

    public var isVisible: Bool { panel?.isVisible ?? false }

    /// Shows the pill top-center on the screen under the pointer. Calling again while visible only updates it, so a
    /// pill the user dragged stays put.
    public func show(_ status: LiveSessionStatus) {
        model.status = status
        guard panel == nil else { return }

        let panel = HUDPanel()
        let host = FirstMouseHostingView(rootView: HUDView(
            model: model,
            onPinIssue: onPinIssue,
            onEndSession: onEndSession,
            onToggleVoice: onToggleVoice,
            onResize: { [weak self] in self?.resize(to: $0) }
        ))
        panel.contentView = host
        self.panel = panel

        let size = host.fittingSize
        let area = NSScreen.underPointer?.visibleFrame ?? .zero
        panel.setFrame(
            NSRect(
                x: (area.midX - size.width / 2).rounded(),
                y: area.maxY - size.height - Self.gapBelowMenuBar,
                width: size.width,
                height: size.height
            ),
            display: true
        )
        panel.orderFrontRegardless()
    }

    public func updatePinCount(_ count: Int) {
        model.status.pinCount = count
    }

    /// Shows a problem in the pill for a few seconds, where the user is already looking.
    public func showMessage(_ message: String) {
        model.message = message
        messageExpiry?.cancel()
        messageExpiry = Task {
            try? await Task.sleep(for: .seconds(6))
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

    private func resize(to size: CGSize) {
        guard let panel, size.width > 0, panel.frame.size != size else { return }
        var frame = panel.frame
        frame.origin.x = (frame.midX - size.width / 2).rounded()
        frame.origin.y = frame.maxY - size.height
        frame.size = size
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }
}

extension NSScreen {
    /// `NSScreen.main` follows the key window, which a background app doesn't have.
    static var underPointer: NSScreen? {
        screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) } ?? main
    }
}

private final class HUDPanel: NSPanel {
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    init() {
        super.init(
            contentRect: .zero,
            styleMask: [.nonactivatingPanel, .borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        level = .floating
        sharingType = .none
        hidesOnDeactivate = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = true
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        isReleasedWhenClosed = false
        appearance = NSAppearance(named: .darkAqua)
        setAccessibilityLabel("Pinpoint session")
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
            pill
            if let message = model.message {
                Text(message)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 360)
                    .fixedSize()
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(.black.opacity(0.82), in: .rect(cornerRadius: 10))
            }
        }
        .fixedSize()
        .onGeometryChange(for: CGSize.self, of: \.size, action: onResize)
    }

    private var pill: some View {
        HStack(spacing: 10) {
            HStack(spacing: 7) {
                RecordingIndicator()
                ElapsedTime(since: model.status.startedAt)
                    .font(.system(size: 13, weight: .medium))
            }
            .accessibilityElement(children: .combine)

            Text(PinpointStyle.pinCount(model.status.pinCount))
                .font(.system(size: 11, weight: .medium).monospacedDigit())
                .contentTransition(reduceMotion ? .identity : .numericText(value: Double(model.status.pinCount)))
                .animation(.snappy(duration: 0.25), value: model.status.pinCount)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(.white.opacity(0.1), in: .capsule)

            HStack(spacing: 4) {
                voiceButton

                Button(action: onPinIssue) {
                    HStack(spacing: 6) {
                        Image(systemName: "viewfinder")
                        Text("Pin")
                        ShortcutBadge("⌘⇧P")
                    }
                    .padding(.horizontal, 11)
                    .frame(height: 28)
                }
                .buttonStyle(TactileButtonStyle(.coral, cornerRadius: 14))
                .help("Freeze the screen and pin an issue")

                Button(action: onEndSession) {
                    Text("End").padding(.horizontal, 12).frame(height: 28)
                }
                .buttonStyle(TactileButtonStyle(.quiet, cornerRadius: 14))
                .help("End the session and review (⌘⇧E)")
            }
        }
        .padding(.leading, 14)
        .padding(.trailing, 6)
        .frame(height: 40)
        .background {
            GlassBackground(cornerRadius: 20)
            Capsule().fill(.black.opacity(0.5))
        }
        .overlay { Capsule().strokeBorder(.white.opacity(0.16), lineWidth: 1) }
    }

    /// Same size on and off, so toggling never shifts the pill under the pointer.
    private var voiceButton: some View {
        Button(action: onToggleVoice) {
            HStack(spacing: 5) {
                Image(systemName: model.isVoiceActive ? "mic.fill" : "mic")
                    .frame(width: 18, height: 18)
                    .background {
                        if model.isVoiceActive { PulsingDisc(diameter: 22, opacity: 0.45) }
                    }
                Text("Live Voice")
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(.white.opacity(model.isVoiceActive ? 1 : 0.8))
            .padding(.leading, 7)
            .padding(.trailing, 11)
            .frame(height: 28)
            .background(model.isVoiceActive ? PinpointStyle.coral.opacity(0.28) : .white.opacity(0.09), in: .capsule)
            .overlay {
                Capsule().strokeBorder(PinpointStyle.coral.opacity(model.isVoiceActive ? 0.7 : 0), lineWidth: 1)
            }
            .contentShape(.capsule)
        }
        .buttonStyle(.plain)
        .help(model.isVoiceActive ? "Stop listening" : "Narrate while you browse; your next pin starts with what you just said")
        .accessibilityAddTraits(model.isVoiceActive ? .isSelected : [])
    }
}
