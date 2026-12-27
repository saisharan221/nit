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

/// The 320pt menubar popover, as tall as what it shows. `MenuBarPanelController` hosts it.
public struct MenuBarView: View {
    private static let recentLimit = 5

    @Environment(\.menuBarMaxHeight) private var maxHeight
    @ObservedObject private var permissions: PermissionsManager
    private let liveSession: LiveSessionStatus?
    private let recentSessions: [SessionSummary]
    private let transcribingSessionIDs: Set<String>
    private let errorMessage: String?
    private let shortcuts: HotKeyBindings
    private let onStartSession: () -> Void
    private let onEndSession: () -> Void
    private let onPinIssue: () -> Void
    private let onOpenReview: (String) -> Void
    private let onCopyBrief: (String) -> Task<Bool, Never>
    private let onDeleteSession: (String) -> Void
    private let onOpenSettings: () -> Void
    private let onOpenWelcomeGuide: () -> Void
    private let onQuit: () -> Void

    /// - Parameters:
    ///   - liveSession: Nil when idle.
    ///   - recentSessions: Finished sessions, newest first. Only the first five are shown.
    ///   - transcribingSessionIDs: Those that can't be copied yet.
    ///   - errorMessage: The last thing that went wrong, if it hasn't been resolved.
    ///   - onPinIssue: Also the idle "Quick Pin".
    ///   - onCopyBrief: The value is whether the brief reached the clipboard; only then is "Copied" shown.
    public init(
        permissions: PermissionsManager,
        liveSession: LiveSessionStatus?,
        recentSessions: [SessionSummary],
        transcribingSessionIDs: Set<String> = [],
        errorMessage: String? = nil,
        shortcuts: HotKeyBindings = HotKeyBindings(),
        onStartSession: @escaping () -> Void,
        onEndSession: @escaping () -> Void,
        onPinIssue: @escaping () -> Void,
        onOpenReview: @escaping (String) -> Void,
        onCopyBrief: @escaping (String) -> Task<Bool, Never>,
        onDeleteSession: @escaping (String) -> Void,
        onOpenSettings: @escaping () -> Void,
        onOpenWelcomeGuide: @escaping () -> Void,
        onQuit: @escaping () -> Void
    ) {
        self.permissions = permissions
        self.liveSession = liveSession
        self.recentSessions = recentSessions
        self.transcribingSessionIDs = transcribingSessionIDs
        self.errorMessage = errorMessage
        self.shortcuts = shortcuts
        self.onStartSession = onStartSession
        self.onEndSession = onEndSession
        self.onPinIssue = onPinIssue
        self.onOpenReview = onOpenReview
        self.onCopyBrief = onCopyBrief
        self.onDeleteSession = onDeleteSession
        self.onOpenSettings = onOpenSettings
        self.onOpenWelcomeGuide = onOpenWelcomeGuide
        self.onQuit = onQuit
    }

    /// On a screen too short for all of it, what is above the footer scrolls.
    public var body: some View {
        HeightCap(maxHeight: maxHeight) {
            ViewThatFits(in: .vertical) {
                VStack(spacing: 0) {
                    main
                    footerBar
                }
                VStack(spacing: 0) {
                    ScrollView { main }
                    footerBar
                }
            }
        }
        .frame(width: 320)
        .fixedSize(horizontal: false, vertical: true)
        .foregroundStyle(NitTheme.ink)
        .background(NitTheme.canvas)
        .onAppear { permissions.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeKeyNotification)) { _ in
            permissions.refresh()
        }
    }

    private var main: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                header
                primaryActions
                if let errorMessage {
                    InlineError(message: errorMessage)
                }
                PermissionsSection(permissions: permissions)
            }
            .padding(12)

            RowDivider()
            recents
        }
    }

    private var footerBar: some View {
        VStack(spacing: 0) {
            RowDivider()
            footer
        }
    }

    private var header: some View {
        HStack(spacing: 7) {
            Image(systemName: "dot.viewfinder")
                .font(.system(size: 14, weight: .medium))
                .accessibilityHidden(true)
            Text("Nit")
                .font(.system(size: 13, weight: .semibold))
            Spacer()
            if let liveSession {
                HStack(spacing: 8) {
                    RecordingIndicator(diameter: 6)
                    ElapsedTime(since: liveSession.startedAt)
                    Text(NitTheme.highlightCount(liveSession.pinCount))
                        .foregroundStyle(NitTheme.inkSecondary)
                        .monospacedDigit()
                }
                .font(.system(size: 12, weight: .medium))
                .accessibilityElement(children: .combine)
            }
        }
        .padding(.horizontal, 4)
        .frame(height: 24)
    }

    @ViewBuilder
    private var primaryActions: some View {
        VStack(spacing: 8) {
            if liveSession == nil {
                ActionButton("Start Session", symbol: "record.circle", shortcut: shortcuts.toggleSession.displayString, action: onStartSession)
                    .buttonStyle(TactileButtonStyle(.strong, fontSize: 13))
                // No shortcut shown: it belongs to other apps until a session is live.
                ActionButton("Quick Pin", symbol: "viewfinder", action: onPinIssue)
                    .buttonStyle(TactileButtonStyle(.quiet, fontSize: 13))
            } else {
                ActionButton("Pin Issue", symbol: "viewfinder", shortcut: shortcuts.pinIssue.displayString, action: onPinIssue)
                    .buttonStyle(TactileButtonStyle(.strong, fontSize: 13))
                ActionButton("End & Review", symbol: "stop.fill", shortcut: shortcuts.endSession.displayString, action: onEndSession)
                    .buttonStyle(TactileButtonStyle(.quiet, fontSize: 13))
            }
        }
    }

    private var recents: some View {
        VStack(alignment: .leading, spacing: 0) {
            if recentSessions.isEmpty {
                if liveSession == nil {
                    FirstUseSteps(shortcuts: shortcuts)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                } else {
                    Text("Press \(shortcuts.pinIssue.displayString) to highlight and pin anything.")
                        .font(.system(size: 12))
                        .foregroundStyle(NitTheme.inkSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 4)
                }
            } else {
                Text("Recent sessions")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(NitTheme.inkSecondary)
                    .padding(.horizontal, 10)
                    .padding(.bottom, 4)
                ForEach(recentSessions.prefix(Self.recentLimit)) { session in
                    RecentSessionRow(
                        session: session,
                        isTranscribing: transcribingSessionIDs.contains(session.id),
                        onReview: { onOpenReview(session.id) },
                        onCopy: { onCopyBrief(session.id) },
                        onDelete: { onDeleteSession(session.id) }
                    )
                }
            }
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 12)
    }

    private var footer: some View {
        HStack(spacing: 0) {
            Button("Settings…", action: onOpenSettings).keyboardShortcut(",")
            Button("Welcome Guide…", action: onOpenWelcomeGuide)
            Spacer()
            Button("Quit", action: onQuit).keyboardShortcut("q")
        }
        .buttonStyle(FooterButtonStyle())
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
    }
}

// MARK: - First use

/// Shown only while idle with nothing recorded yet.
private struct FirstUseSteps: View {
    let shortcuts: HotKeyBindings

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                GridRow {
                    KeycapPill(shortcuts.toggleSession.displayString)
                    Text("Start a session")
                }
                GridRow {
                    Image(systemName: "mic")
                        .font(.system(size: 12, weight: .medium))
                        .frame(height: 22)
                        .gridColumnAlignment(.center)
                        .accessibilityHidden(true)
                    Text("Talk while you browse")
                }
                GridRow {
                    KeycapPill(shortcuts.pinIssue.displayString)
                    Text("Highlight anything to pin it")
                }
            }
            .font(.system(size: 12.5))

            Text("Finished sessions show up here, ready for your AI app or Linear.")
                .font(.system(size: 12))
                .foregroundStyle(NitTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

// MARK: - Permissions

private struct PermissionsSection: View {
    @ObservedObject var permissions: PermissionsManager

    private var isReady: Bool {
        permissions.screenRecording == .granted && permissions.accessibility == .granted
    }

    var body: some View {
        if !isReady {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Permissions needed", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(NitTheme.warning)
                    Spacer()
                    Button("Check again", systemImage: "arrow.clockwise", action: permissions.refresh)
                        .labelStyle(.iconOnly)
                        .buttonStyle(IconButtonStyle(size: 22))
                        .help("Check again")
                }
                if permissions.screenRecording != .granted {
                    row(.screenRecording, reason: "To freeze the screen. macOS may ask you to reopen Nit.") {
                        permissions.requestScreenRecording()
                    }
                }
                if permissions.accessibility != .granted {
                    row(.accessibility, reason: "To name what you clicked in the steps.") {
                        permissions.openAccessibilitySettings()
                    }
                }
                Text("Not listed? Click **+** in System Settings and pick Nit from Applications.")
                    .font(.system(size: 11))
                    .foregroundStyle(NitTheme.inkSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(12)
            .background(NitTheme.warning.opacity(0.08), in: .rect(cornerRadius: NitTheme.cardRadius, style: .continuous))
        }
    }

    private func row(_ permission: Permission, reason: String, grant: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(permission.label).font(.system(size: 12, weight: .medium))
                Text(reason)
                    .font(.system(size: 11))
                    .foregroundStyle(NitTheme.inkSecondary)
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
    let isTranscribing: Bool
    let onReview: () -> Void
    let onCopy: () -> Task<Bool, Never>
    let onDelete: () -> Void

    @State private var isHovered = false
    @State private var isConfirmingDelete = false
    @State private var didCopy = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onReview) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.displayTitle)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(session.title == nil && session.pinTitles.isEmpty ? NitTheme.inkSecondary : NitTheme.ink)
                            .lineLimit(1)
                        Text(isTranscribing ? "Transcribing…" : NitTheme.relativeDate(session.startedAt))
                            .font(.system(size: 11))
                            .foregroundStyle(NitTheme.inkSecondary)
                    }
                    Spacer(minLength: 4)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .help("Review this session")
            trailing
        }
        .padding(.horizontal, 10)
        .frame(height: 44)
        .background(isHovered ? NitTheme.hover : .clear, in: .rect(cornerRadius: 8, style: .continuous))
        .onHover { hovering in
            isHovered = hovering
            if !hovering { isConfirmingDelete = false }
        }
        .contextMenu {
            Button("Review", action: onReview)
            Button("Copy Brief", action: copy).disabled(isTranscribing)
            Divider()
            Button("Delete", role: .destructive, action: onDelete)
        }
        .accessibilityElement(children: .contain)
        .accessibilityAction(named: "Copy Brief", copy)
        .accessibilityAction(named: "Delete", onDelete)
    }

    @ViewBuilder
    private var trailing: some View {
        if isConfirmingDelete {
            Button("Delete", role: .destructive, action: onDelete)
                .controlSize(.small)
                .tint(NitTheme.danger)
                .buttonStyle(.borderedProminent)
        } else if isHovered || didCopy {
            HStack(spacing: 2) {
                Button("Review", systemImage: "arrow.up.right.square", action: onReview).help("Review")
                Button("Copy Brief", systemImage: didCopy ? "checkmark" : "doc.on.doc", action: copy)
                    .foregroundStyle(didCopy ? NitTheme.success : NitTheme.ink)
                    .help("Copy Brief")
                    .disabled(isTranscribing)
                Button("Delete", systemImage: "trash") { isConfirmingDelete = true }.help("Delete")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(IconButtonStyle())
        } else {
            Text(NitTheme.highlightCount(session.pinCount))
                .font(.system(size: 12).monospacedDigit())
                .foregroundStyle(NitTheme.inkSecondary)
                .fixedSize()
                .help(NitTheme.byteCount(session.totalBytes))
        }
    }

    private func copy() {
        let copying = onCopy()
        Task {
            guard await copying.value else { return }
            didCopy = true
            try? await Task.sleep(for: .seconds(2))
            didCopy = false
        }
    }
}

// MARK: - Local Button Chrome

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
                Image(systemName: symbol)
                    .font(.system(size: 12, weight: .medium))
                    .frame(width: 16)
                Text(title)
                Spacer()
                if let shortcut { ShortcutBadge(shortcut, fontSize: 10.5, opacity: 0.65) }
            }
            .padding(.horizontal, 11)
            .frame(height: 34)
        }
    }
}

private struct FooterButtonStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        HoverReader { isHovered in
            configuration.label
                .font(.system(size: 12))
                .foregroundStyle(isHovered ? NitTheme.ink : NitTheme.inkSecondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    configuration.isPressed ? NitTheme.selection : isHovered ? NitTheme.hover : .clear,
                    in: .rect(cornerRadius: 6, style: .continuous)
                )
                .contentShape(.rect)
        }
    }
}
