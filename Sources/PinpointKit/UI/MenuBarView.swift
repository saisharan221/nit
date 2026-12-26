import AppKit
import SwiftUI

/// What the menubar and HUD need to know about a session in progress.
public struct LiveSessionStatus: Equatable, Sendable {
    public var startedAt: Date
    public var pinCount: Int

    public init(startedAt: Date, pinCount: Int = 0) {
        self.startedAt = startedAt
        self.pinCount = pinCount
    }
}

/// The 320pt menubar popover. Host it in `MenuBarExtra { … }.menuBarExtraStyle(.window)`.
public struct MenuBarView: View {
    private static let recentLimit = 5

    @ObservedObject private var permissions: PermissionsManager
    private let liveSession: LiveSessionStatus?
    private let recentSessions: [SessionSummary]
    private let errorMessage: String?
    private let onStartSession: () -> Void
    private let onEndSession: () -> Void
    private let onPinIssue: () -> Void
    private let onOpenReview: (String) -> Void
    private let onCopyForT3: (String) -> Void
    private let onDeleteSession: (String) -> Void
    private let onOpenSettings: () -> Void
    private let onQuit: () -> Void

    /// - Parameters:
    ///   - liveSession: Nil when idle.
    ///   - recentSessions: Finished sessions, newest first. Only the first five are shown.
    ///   - errorMessage: The last thing that went wrong, if it hasn't been resolved.
    ///   - onPinIssue: Also the idle "Quick Pin".
    public init(
        permissions: PermissionsManager,
        liveSession: LiveSessionStatus?,
        recentSessions: [SessionSummary],
        errorMessage: String? = nil,
        onStartSession: @escaping () -> Void,
        onEndSession: @escaping () -> Void,
        onPinIssue: @escaping () -> Void,
        onOpenReview: @escaping (String) -> Void,
        onCopyForT3: @escaping (String) -> Void,
        onDeleteSession: @escaping (String) -> Void,
        onOpenSettings: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.permissions = permissions
        self.liveSession = liveSession
        self.recentSessions = recentSessions
        self.errorMessage = errorMessage
        self.onStartSession = onStartSession
        self.onEndSession = onEndSession
        self.onPinIssue = onPinIssue
        self.onOpenReview = onOpenReview
        self.onCopyForT3 = onCopyForT3
        self.onDeleteSession = onDeleteSession
        self.onOpenSettings = onOpenSettings
        self.onQuit = onQuit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                header
                primaryActions
                if let errorMessage {
                    Label(errorMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(PinpointStyle.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PermissionsSection(permissions: permissions)
            }
            .padding(14)

            Divider()
            recents
            Divider()
            footer
        }
        .frame(width: 320)
        .onAppear { permissions.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            permissions.refresh()
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "dot.viewfinder")
                .font(.system(size: 16, weight: .semibold))
                .foregroundStyle(PinpointStyle.coral)
                .accessibilityHidden(true)
            Text("Pinpoint").font(.system(size: 14, weight: .semibold))
            Spacer()
            if let liveSession {
                HStack(spacing: 8) {
                    RecordingIndicator()
                    ElapsedTime(since: liveSession.startedAt)
                    Text(PinpointStyle.pinCount(liveSession.pinCount)).foregroundStyle(.secondary)
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(PinpointStyle.coral.opacity(0.14), in: .capsule)
                .accessibilityElement(children: .combine)
            } else {
                Text("Ready")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(.primary.opacity(0.07), in: .capsule)
            }
        }
    }

    @ViewBuilder
    private var primaryActions: some View {
        VStack(spacing: 6) {
            if liveSession == nil {
                ActionButton("Start Session", symbol: "record.circle", shortcut: "⌘⇧R", action: onStartSession)
                    .buttonStyle(TactileButtonStyle(.strong))
                // No shortcut shown: ⌘⇧P belongs to other apps until a session is live.
                ActionButton("Quick Pin", symbol: "viewfinder", action: onPinIssue)
                    .buttonStyle(TactileButtonStyle(.quiet))
            } else {
                ActionButton("Pin Issue", symbol: "viewfinder", shortcut: "⌘⇧P", action: onPinIssue)
                    .buttonStyle(TactileButtonStyle(.coral))
                ActionButton("End & Review", symbol: "stop.fill", shortcut: "⌘⇧E", action: onEndSession)
                    .buttonStyle(TactileButtonStyle(.quiet))
            }
        }
    }

    private var recents: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("Recent sessions")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.bottom, 2)
            if recentSessions.isEmpty {
                Text("Your finished sessions will show up here, ready to review or hand to T3.")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
            } else {
                ForEach(recentSessions.prefix(Self.recentLimit)) { session in
                    RecentSessionRow(
                        session: session,
                        onReview: { onOpenReview(session.id) },
                        onCopy: { onCopyForT3(session.id) },
                        onDelete: { onDeleteSession(session.id) }
                    )
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 10)
    }

    private var footer: some View {
        HStack {
            Button("Settings…", action: onOpenSettings).keyboardShortcut(",")
            Spacer()
            Button("Quit", action: onQuit).keyboardShortcut("q")
        }
        .buttonStyle(FooterButtonStyle())
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }
}

// MARK: - Permissions

private struct PermissionsSection: View {
    @ObservedObject var permissions: PermissionsManager

    private var isReady: Bool {
        permissions.screenRecording == .granted && permissions.accessibility == .granted
    }

    var body: some View {
        if isReady {
            Label {
                Text("Permissions ready").foregroundStyle(.secondary)
            } icon: {
                Image(systemName: "checkmark.circle.fill").foregroundStyle(PinpointStyle.success)
            }
            .font(.system(size: 11))
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Permissions needed", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(PinpointStyle.warning)
                    Spacer()
                    Button("Check again", systemImage: "arrow.clockwise", action: permissions.refresh)
                        .labelStyle(.iconOnly)
                        .buttonStyle(IconButtonStyle())
                        .help("Check again")
                }
                if permissions.screenRecording != .granted {
                    row(.screenRecording, reason: "To freeze the screen. macOS may ask you to reopen Pinpoint.") {
                        permissions.requestScreenRecording()
                    }
                }
                if permissions.accessibility != .granted {
                    row(.accessibility, reason: "To name what you clicked in the steps.") {
                        permissions.openAccessibilitySettings()
                    }
                }
            }
            .padding(10)
            .background(.orange.opacity(0.12), in: .rect(cornerRadius: 9))
        }
    }

    private func row(_ permission: Permission, reason: String, grant: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(permission.label).font(.system(size: 12, weight: .medium))
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 0)
            Button("Grant", action: grant)
                .controlSize(.small)
                .accessibilityLabel("Grant \(permission.label)")
        }
    }
}

// MARK: - Recent sessions

private struct RecentSessionRow: View {
    let session: SessionSummary
    let onReview: () -> Void
    let onCopy: () -> Void
    let onDelete: () -> Void

    @State private var isHovered = false
    @State private var isConfirmingDelete = false
    @State private var didCopy = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onReview) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1) {
                        Text(session.pinTitles.first ?? "No pins")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(session.pinTitles.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                        Text(PinpointStyle.relativeDate(session.startedAt))
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Review this session")
            trailing
        }
        .padding(.horizontal, 8)
        .frame(height: 40)
        .background(.primary.opacity(isHovered ? 0.07 : 0), in: .rect(cornerRadius: 7))
        .onHover { hovering in
            isHovered = hovering
            if !hovering { isConfirmingDelete = false }
        }
        .contextMenu {
            Button("Review", action: onReview)
            Button("Copy for T3", action: copy)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Copy for T3", copy)
        .accessibilityAction(named: "Delete", onDelete)
    }

    @ViewBuilder
    private var trailing: some View {
        if isConfirmingDelete {
            Button("Delete", role: .destructive, action: onDelete)
                .controlSize(.small)
                .tint(.red)
                .buttonStyle(.borderedProminent)
        } else if isHovered || didCopy {
            HStack(spacing: 2) {
                Button("Review", systemImage: "arrow.up.right.square", action: onReview).help("Review")
                Button("Copy for T3", systemImage: didCopy ? "checkmark" : "doc.on.doc", action: copy)
                    .foregroundStyle(didCopy ? PinpointStyle.success : .primary)
                    .help("Copy for T3")
                Button("Delete", systemImage: "trash") { isConfirmingDelete = true }.help("Delete")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(IconButtonStyle())
        } else {
            HStack(spacing: 8) {
                Text(PinpointStyle.byteCount(session.totalBytes))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.secondary)
                Text(PinpointStyle.pinCount(session.pinCount))
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(.primary.opacity(0.08), in: .capsule)
            }
            .fixedSize()
        }
    }

    private func copy() {
        onCopy()
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            didCopy = false
        }
    }
}

// MARK: - Shared style

enum PinpointStyle {
    /// #FF3B30. Matches the highlight box burned into annotated PNGs.
    static let coral = Color(red: 1, green: 59 / 255, blue: 48 / 255)
    /// Darker, so white label text on it keeps 4.5:1 contrast.
    static let coralFill = Color(red: 219 / 255, green: 51 / 255, blue: 41 / 255)
    static let coralFillHover = Color(red: 204 / 255, green: 43 / 255, blue: 34 / 255)

    /// System green and orange are too pale for small text on light backgrounds.
    static let success = adaptive(light: NSColor(srgbRed: 0.07, green: 0.45, blue: 0.19, alpha: 1), dark: .systemGreen)
    static let warning = adaptive(light: NSColor(srgbRed: 0.65, green: 0.32, blue: 0, alpha: 1), dark: .systemOrange)

    private static func adaptive(light: NSColor, dark: NSColor) -> Color {
        Color(nsColor: NSColor(name: nil) { $0.bestMatch(from: [.aqua, .darkAqua]) == .darkAqua ? dark : light })
    }

    private static let relativeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        formatter.doesRelativeDateFormatting = true
        return formatter
    }()

    static func relativeDate(_ date: Date) -> String { relativeFormatter.string(from: date) }

    static func pinCount(_ count: Int) -> String { count == 1 ? "1 pin" : "\(count) pins" }

    static func byteCount(_ bytes: Int) -> String { Int64(bytes).formatted(.byteCount(style: .file)) }

    /// `MM:SS`, or `H:MM:SS` from one hour.
    static func clock(_ interval: TimeInterval) -> String {
        let total = max(0, Int(interval))
        let (hours, minutes, seconds) = (total / 3600, total / 60 % 60, total % 60)
        return hours > 0
            ? String(format: "%d:%02d:%02d", hours, minutes, seconds)
            : String(format: "%02d:%02d", minutes, seconds)
    }
}

extension PinType {
    var tint: Color {
        switch self {
        case .bug: PinpointStyle.coral
        case .uxPolish: .orange
        case .idea: .blue
        }
    }

    var symbol: String {
        switch self {
        case .bug: "ladybug.fill"
        case .uxPolish: "paintbrush.pointed.fill"
        case .idea: "lightbulb.fill"
        }
    }
}

struct ShortcutBadge: View {
    let keys: String

    init(_ keys: String) { self.keys = keys }

    var body: some View {
        HStack(spacing: 0) {
            if keys.first?.isLetter == true {
                Text(keys)
            } else {
                // SF Mono draws ⌘ and ⇧ wider than its own cell, so they overlap unless each key gets a slot.
                ForEach(Array(keys.enumerated()), id: \.offset) { _, key in
                    Text(String(key)).frame(width: 11)
                }
            }
        }
        .font(.system(size: 11, weight: .medium, design: .monospaced))
        .opacity(0.75)
        .accessibilityHidden(true)
    }
}

struct ElapsedTime: View {
    let startedAt: Date

    init(since startedAt: Date) { self.startedAt = startedAt }

    var body: some View {
        TimelineView(.periodic(from: startedAt, by: 1)) { context in
            Text(PinpointStyle.clock(context.date.timeIntervalSince(startedAt) + 0.05))
                .fontDesign(.monospaced)
        }
    }
}

/// Pulses in the render server through Core Animation. A repeating SwiftUI animation would redraw on the
/// main thread for the whole session.
struct RecordingIndicator: View {
    var body: some View {
        PulsingDisc(diameter: 8)
            .accessibilityElement()
            .accessibilityLabel("Recording")
    }
}

struct PulsingDisc: View {
    let diameter: CGFloat
    var opacity: Float = 1

    var body: some View {
        PulsingLayer(diameter: diameter, opacity: opacity).frame(width: diameter, height: diameter)
    }

    private struct PulsingLayer: NSViewRepresentable {
        let diameter: CGFloat
        let opacity: Float
        func makeNSView(context: Context) -> PulsingView { PulsingView(diameter: diameter, opacity: opacity) }
        func updateNSView(_ view: PulsingView, context: Context) {}
    }

    private final class PulsingView: NSView {
        /// A sublayer, because SwiftUI resets the corner radius of the backing layer.
        private let disc = CALayer()
        private let diameter: CGFloat

        init(diameter: CGFloat, opacity: Float) {
            self.diameter = diameter
            super.init(frame: .zero)
            disc.opacity = opacity
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            wantsLayer = true
            disc.frame = CGRect(x: 0, y: 0, width: diameter, height: diameter)
            disc.cornerRadius = diameter / 2
            disc.backgroundColor = NSColor(PinpointStyle.coral).cgColor
            layer?.addSublayer(disc)
            disc.removeAllAnimations()
            guard window != nil, !NSWorkspace.shared.accessibilityDisplayShouldReduceMotion else { return }
            let pulse = CABasicAnimation(keyPath: "opacity")
            pulse.fromValue = disc.opacity
            pulse.toValue = disc.opacity * 0.35
            pulse.duration = 0.9
            pulse.autoreverses = true
            pulse.repeatCount = .infinity
            pulse.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            pulse.isRemovedOnCompletion = false
            disc.add(pulse, forKey: "pulse")
        }
    }
}

private struct ActionButton: View {
    let title: String
    let symbol: String
    let shortcut: String?
    let action: () -> Void

    init(_ title: String, symbol: String, shortcut: String? = nil, action: @escaping () -> Void) {
        self.title = title
        self.symbol = symbol
        self.shortcut = shortcut
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol).frame(width: 16)
                Text(title)
                Spacer()
                if let shortcut { ShortcutBadge(shortcut) }
            }
            .padding(.horizontal, 11)
            .frame(height: 36)
        }
    }
}

/// Instant pressed feedback, and no dimming when the window isn't key, which the HUD never is.
struct TactileButtonStyle: ButtonStyle {
    enum Prominence { case strong, coral, quiet }

    let prominence: Prominence
    let cornerRadius: CGFloat
    @Environment(\.isEnabled) private var isEnabled

    init(_ prominence: Prominence, cornerRadius: CGFloat = 9) {
        self.prominence = prominence
        self.cornerRadius = cornerRadius
    }

    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(foreground)
                .background {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .fill(fill(isHovered: isHovered))
                }
                .contentShape(.rect(cornerRadius: cornerRadius))
                .scaleEffect(configuration.isPressed ? 0.975 : 1)
                .opacity(isEnabled ? (configuration.isPressed ? 0.85 : 1) : 0.45)
                .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
        }
    }

    private var foreground: Color {
        switch prominence {
        case .strong: Color(nsColor: .windowBackgroundColor)
        case .coral: .white
        case .quiet: .primary
        }
    }

    private func fill(isHovered: Bool) -> Color {
        switch prominence {
        case .strong: .primary.opacity(isHovered ? 0.88 : 1)
        case .coral: isHovered ? PinpointStyle.coralFillHover : PinpointStyle.coralFill
        case .quiet: .primary.opacity(isHovered ? 0.15 : 0.09)
        }
    }
}

struct IconButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .font(.system(size: 12, weight: .medium))
                .frame(width: 26, height: 26)
                .background(
                    .primary.opacity(configuration.isPressed ? 0.16 : isHovered ? 0.09 : 0),
                    in: .rect(cornerRadius: 6)
                )
                .contentShape(.rect)
        }
    }
}

private struct FooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .font(.system(size: 12))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(.primary.opacity(configuration.isPressed ? 0.12 : isHovered ? 0.07 : 0), in: .rect(cornerRadius: 6))
                .contentShape(.rect)
        }
    }
}

private struct HoverReader<Content: View>: View {
    @ViewBuilder let content: (Bool) -> Content
    @State private var isHovered = false

    var body: some View {
        content(isHovered).onHover { isHovered = $0 }
    }
}

/// Behind-window glass that stays vibrant in windows that never become active.
struct GlassBackground: NSViewRepresentable {
    var material: NSVisualEffectView.Material = .hudWindow
    /// Clips through `maskImage`, which the window shadow follows; a layer corner radius would leave square shadows.
    var cornerRadius: CGFloat = 0

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = .behindWindow
        view.state = cornerRadius > 0 ? .active : .followsWindowActiveState
        if cornerRadius > 0 {
            let radius = cornerRadius
            let side = radius * 2 + 1
            let mask = NSImage(size: NSSize(width: side, height: side), flipped: false) { rect in
                NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
                return true
            }
            mask.capInsets = NSEdgeInsets(top: radius, left: radius, bottom: radius, right: radius)
            mask.resizingMode = .stretch
            view.maskImage = mask
        }
        return view
    }

    func updateNSView(_ view: NSVisualEffectView, context: Context) {}
}

/// Edit shortcuts for windows shown while no Edit menu is active, as in a menubar-only app. Without them ⌘V does
/// nothing in the API key field or the pin composer.
@MainActor
enum EditingShortcuts {
    static func perform(_ event: NSEvent, in window: NSWindow) -> Bool {
        let flags = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let action: Selector? = switch (flags, event.charactersIgnoringModifiers?.lowercased()) {
        case (.command, "x"): #selector(NSText.cut(_:))
        case (.command, "c"): #selector(NSText.copy(_:))
        case (.command, "v"): #selector(NSText.paste(_:))
        case (.command, "a"): #selector(NSText.selectAll(_:))
        case (.command, "z"): Selector(("undo:"))
        case ([.command, .shift], "z"): Selector(("redo:"))
        case (.command, "w"): window.styleMask.contains(.closable) ? #selector(NSWindow.performClose(_:)) : nil
        default: nil
        }
        guard let action else { return false }
        return NSApp.sendAction(action, to: nil, from: window)
    }
}

final class EditableWindow: NSWindow {
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        super.performKeyEquivalent(with: event) || EditingShortcuts.perform(event, in: self)
    }
}
