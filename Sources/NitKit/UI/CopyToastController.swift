import AppKit
import SwiftUI

/// What became of a copy that Renn makes on its own.
enum CopyToastState: Equatable {
    case transcribing(String)
    case copied
    case failed(String, reason: String)
}

/// Says when the clipboard is ready, in the session pill's place and dark glass. Like the pill it never takes focus, so
/// the user can paste right away.
@MainActor
final class CopyToastController {
    private let model = CopyToastModel()
    private let lifetime: Duration
    private var onReview: () -> Void = {}
    private var isHovered = false
    private var expiry: Task<Void, Never>?
    private(set) var panel: HUDPanel?

    /// - Parameter lifetime: How long a finished copy shows. A failed one has more to read and gets three times that.
    init(lifetime: Duration = .seconds(4)) {
        self.lifetime = lifetime
    }

    /// Nil when nothing shows.
    var state: CopyToastState? { panel == nil ? nil : model.state }

    /// Replaces whatever shows, in place.
    func show(_ state: CopyToastState, onReview: @escaping () -> Void) {
        self.onReview = onReview
        model.state = state
        if panel == nil { open() }
        scheduleExpiry()
    }

    func hide() {
        expiry?.cancel()
        isHovered = false
        guard let panel else { return }
        self.panel = nil
        panel.ignoresMouseEvents = true
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 0
        } completionHandler: {
            MainActor.assumeIsolated {
                panel.orderOut(nil)
                panel.contentView = nil
            }
        }
    }

    func review() {
        hide()
        onReview()
    }

    /// Stays for as long as the pointer is on it.
    func hover(_ isHovered: Bool) {
        self.isHovered = isHovered
        scheduleExpiry()
    }

    private func open() {
        let panel = HUDPanel(label: "Renn copy status")
        self.panel = panel
        panel.alphaValue = 0
        panel.showAboveDock(FirstMouseHostingView(rootView: CopyToastView(
            model: model,
            onReview: { [weak self] in self?.review() },
            onClose: { [weak self] in self?.hide() },
            onHover: { [weak self] in self?.hover($0) },
            onResize: { [weak panel] in panel?.resize(to: $0) }
        )))
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.16
            panel.animator().alphaValue = 1
        }
    }

    private func scheduleExpiry() {
        expiry?.cancel()
        let lifetime: Duration
        switch model.state {
        case .transcribing: return
        case .copied: lifetime = self.lifetime
        case .failed: lifetime = self.lifetime * 3
        }
        guard !isHovered else { return }
        expiry = Task {
            try? await Task.sleep(for: lifetime)
            if !Task.isCancelled { hide() }
        }
    }
}

@MainActor
final class CopyToastModel: ObservableObject {
    @Published var state = CopyToastState.copied
}

struct CopyToastView: View {
    @ObservedObject var model: CopyToastModel
    let onReview: () -> Void
    let onClose: () -> Void
    let onHover: (Bool) -> Void
    let onResize: (CGSize) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        HStack(spacing: 8) {
            // Not the pill itself, whose window takes on a new size at once.
            Group {
                icon.frame(width: 16, height: 16)
                message
            }
            .animation(reduceMotion ? nil : .easeOut(duration: 0.2), value: model.state)
            Rectangle()
                .fill(NitTheme.darkDivider)
                .frame(width: 1, height: 13)
                .padding(.leading, 4)
            HStack(spacing: 0) {
                Button(action: onReview) {
                    Text("Open Review")
                        .fixedSize()
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                }
                .help("Edit it, or send it to Linear or GitHub")
                Button(action: onClose) {
                    Image(systemName: "xmark")
                        .font(.system(size: 9, weight: .semibold))
                        .frame(width: 24, height: 24)
                }
                .help("Close")
                .accessibilityLabel("Close")
            }
            .buttonStyle(TactileButtonStyle(.ghost, cornerRadius: 12, fontSize: 11.5, onDarkSurface: true))
        }
        .padding(.leading, 11)
        .padding(.trailing, 5)
        .frame(minHeight: 34)
        .modifier(GlassPill())
        .fixedSize()
        .onHover(perform: onHover)
        .onGeometryChange(for: CGSize.self, of: \.size, action: onResize)
    }

    @ViewBuilder
    private var icon: some View {
        switch model.state {
        case .transcribing:
            ProgressView().controlSize(.small).scaleEffect(0.8).transition(.opacity)
        case .copied:
            Image(systemName: "checkmark.circle.fill")
                .font(.system(size: 14, weight: .semibold))
                .foregroundStyle(NitTheme.success)
                .transition(.scale(scale: 0.6).combined(with: .opacity))
                .accessibilityHidden(true)
        case .failed:
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(NitTheme.warning)
                .transition(.opacity)
                .accessibilityHidden(true)
        }
    }

    /// "Copied" always takes up its space, so finishing never moves the buttons under the pointer.
    private var message: some View {
        ZStack(alignment: .leading) {
            HStack(spacing: 5) {
                Text("Copied")
                Text("· ⌘V to paste").foregroundStyle(.white.opacity(0.62))
            }
            .opacity(model.state == .copied ? 1 : 0)
            .accessibilityElement(children: .combine)
            .accessibilityHidden(model.state != .copied)
            switch model.state {
            case .copied: EmptyView()
            case .transcribing(let label): Text(label).transition(.opacity)
            case .failed(let title, let reason):
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                    Text(reason)
                        .font(.system(size: 11))
                        .foregroundStyle(.white.opacity(0.68))
                        .lineLimit(3)
                        .frame(width: 270, alignment: .leading)
                }
                .padding(.vertical, 8)
                .transition(.opacity)
            }
        }
        .font(.system(size: 12, weight: .medium))
        .foregroundStyle(.white.opacity(0.94))
    }
}
