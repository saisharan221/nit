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
    private let onCopyForT3: (String) async -> Bool
    private let onDeleteSession: (String) -> Void
    private let onOpenSettings: () -> Void
    private let onQuit: () -> Void

    /// - Parameters:
    ///   - liveSession: Nil when idle.
    ///   - recentSessions: Finished sessions, newest first. Only the first five are shown.
    ///   - errorMessage: The last thing that went wrong, if it hasn't been resolved.
    ///   - onPinIssue: Also the idle "Quick Pin".
    ///   - onCopyForT3: Returns whether the brief reached the clipboard; only then is "Copied" shown.
    public init(
        permissions: PermissionsManager,
        liveSession: LiveSessionStatus?,
        recentSessions: [SessionSummary],
        errorMessage: String? = nil,
        onStartSession: @escaping () -> Void,
        onEndSession: @escaping () -> Void,
        onPinIssue: @escaping () -> Void,
        onOpenReview: @escaping (String) -> Void,
        onCopyForT3: @escaping (String) async -> Bool,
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
                        .foregroundStyle(PinpointTheme.warning)
                        .fixedSize(horizontal: false, vertical: true)
                }
                PermissionsSection(permissions: permissions)
            }
            .padding(14)

            Rectangle().fill(PinpointTheme.hairline).frame(height: 1)
            recents
            Rectangle().fill(PinpointTheme.hairline).frame(height: 1)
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
                .font(.system(size: 14.5, weight: .medium))
                .foregroundStyle(.primary.opacity(0.85))
                .accessibilityHidden(true)
            Text("Pinpoint")
                .font(.system(size: 13.5, weight: .semibold))
                .tracking(-0.1)
            Spacer()
            if let liveSession {
                HStack(spacing: 6) {
                    RecordingIndicator(diameter: 6)
                    ElapsedTime(since: liveSession.startedAt)
                    Text("·").foregroundStyle(.tertiary)
                    Text(PinpointTheme.pinCount(liveSession.pinCount))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
                .font(.system(size: 11, weight: .medium))
                .padding(.horizontal, 9)
                .frame(height: 22)
                .background(PinpointTheme.emberWash, in: .capsule)
                .overlay {
                    Capsule().strokeBorder(PinpointTheme.ember.opacity(0.28), lineWidth: 0.75)
                }
                .accessibilityElement(children: .combine)
            } else {
                Text("Ready")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 9)
                    .frame(height: 22)
                    .background(PinpointTheme.mutedPill, in: .capsule)
                    .overlay {
                        Capsule().strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
                    }
            }
        }
    }

    @ViewBuilder
    private var primaryActions: some View {
        VStack(spacing: 6) {
            if liveSession == nil {
                ActionButton("Start Session", symbol: "record.circle", shortcut: "⌘⇧R", action: onStartSession)
                    .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 9, fontSize: 12.5))
                // No shortcut shown: ⌘⇧P belongs to other apps until a session is live.
                ActionButton("Quick Pin", symbol: "viewfinder", action: onPinIssue)
                    .buttonStyle(TactileButtonStyle(.quiet, cornerRadius: 9, fontSize: 12.5))
            } else {
                ActionButton("Pin Issue", symbol: "viewfinder", shortcut: "⌘⇧P", action: onPinIssue)
                    .buttonStyle(TactileButtonStyle(.strong, cornerRadius: 9, fontSize: 12.5))
                ActionButton("End & Review", symbol: "stop.fill", shortcut: "⌘⇧E", action: onEndSession)
                    .buttonStyle(TactileButtonStyle(.quiet, cornerRadius: 9, fontSize: 12.5))
            }
        }
    }

    private var recents: some View {
        VStack(alignment: .leading, spacing: 4) {
            if recentSessions.isEmpty {
                if liveSession == nil {
                    FirstUseWhisperStrip()
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                } else {
                    Text("Session in progress — press ⌘⇧P to highlight and pin anything.")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 6)
                }
            } else {
                Text("Recent sessions")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 8)
                    .padding(.bottom, 2)
                ForEach(recentSessions.prefix(Self.recentLimit)) { session in
                    RecentSessionRow(
                        session: session,
                        onReview: { onOpenReview(session.id) },
                        onCopy: { await onCopyForT3(session.id) },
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

// MARK: - Zero-Friction First-Use Whisper Strip

/// Calm 3-step guide shown only when idle with zero recent sessions — zero banners or modal tutorials.
private struct FirstUseWhisperStrip: View {
    var body: some View {
        VStack(alignment: .leading, spacing: 9) {
            VStack(alignment: .leading, spacing: 7) {
                step(badge: { KeycapPill("⌘⇧R") }, text: "Start session")
                step(
                    badge: {
                        Image(systemName: "mic")
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .frame(width: 24, height: 20)
                            .background(PinpointTheme.mutedPill, in: .rect(cornerRadius: 5, style: .continuous))
                            .overlay {
                                RoundedRectangle(cornerRadius: 5, style: .continuous)
                                    .strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
                            }
                    },
                    text: "Talk while you browse"
                )
                step(badge: { KeycapPill("⌘⇧P") }, text: "Highlight anything to pin")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(PinpointTheme.surface, in: .rect(cornerRadius: 10, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(PinpointTheme.hairline, lineWidth: 0.75)
            }

            Text("Finished sessions show up here, ready for T3 or Linear.")
                .font(.system(size: 11))
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 2)
        }
    }

    private func step<Badge: View>(@ViewBuilder badge: () -> Badge, text: String) -> some View {
        HStack(spacing: 10) {
            badge()
                .frame(width: 48, alignment: .leading)
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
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
        if isReady {
            HStack(spacing: 5) {
                Image(systemName: "checkmark.circle.fill")
                    .font(.system(size: 10.5))
                    .foregroundStyle(PinpointTheme.success.opacity(0.85))
                Text("Permissions ready")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            }
        } else {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Permissions needed", systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(PinpointTheme.warning)
                    Spacer()
                    Button("Check again", systemImage: "arrow.clockwise", action: permissions.refresh)
                        .labelStyle(.iconOnly)
                        .buttonStyle(IconButtonStyle(size: 22))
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
                Text("Not listed? Click **+** in System Settings and pick Pinpoint from Applications.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(10)
            .background(PinpointTheme.warning.opacity(0.08), in: .rect(cornerRadius: 9, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(PinpointTheme.warning.opacity(0.22), lineWidth: 0.75)
            }
        }
    }

    private func row(_ permission: Permission, reason: String, grant: @escaping () -> Void) -> some View {
        HStack(alignment: .top, spacing: 8) {
            VStack(alignment: .leading, spacing: 1) {
                Text(permission.label).font(.system(size: 11.5, weight: .medium))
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
    let onCopy: () async -> Bool
    let onDelete: () -> Void

    @State private var isHovered = false
    @State private var isConfirmingDelete = false
    @State private var didCopy = false

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onReview) {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(session.pinTitles.first ?? "No pins")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(session.pinTitles.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                        Text(PinpointTheme.relativeDate(session.startedAt))
                            .font(.system(size: 11))
                            .foregroundStyle(.tertiary)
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
        .background(isHovered ? PinpointTheme.surfaceHover : .clear, in: .rect(cornerRadius: 7, style: .continuous))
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
                .tint(PinpointTheme.ember)
                .buttonStyle(.borderedProminent)
        } else if isHovered || didCopy {
            HStack(spacing: 2) {
                Button("Review", systemImage: "arrow.up.right.square", action: onReview).help("Review")
                Button("Copy for T3", systemImage: didCopy ? "checkmark" : "doc.on.doc", action: copy)
                    .foregroundStyle(didCopy ? PinpointTheme.success : .primary)
                    .help("Copy for T3")
                Button("Delete", systemImage: "trash") { isConfirmingDelete = true }.help("Delete")
            }
            .labelStyle(.iconOnly)
            .buttonStyle(IconButtonStyle())
        } else {
            HStack(spacing: 7) {
                Text(PinpointTheme.byteCount(session.totalBytes))
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(.tertiary)
                Text(PinpointTheme.pinCount(session.pinCount))
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 7)
                    .frame(height: 19)
                    .background(PinpointTheme.mutedPill, in: .capsule)
            }
            .fixedSize()
        }
    }

    private func copy() {
        Task {
            guard await onCopy() else { return }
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
                .font(.system(size: 11.5))
                .foregroundStyle(isHovered ? .primary : .secondary)
                .padding(.horizontal, 8)
                .frame(height: 26)
                .background(
                    .primary.opacity(configuration.isPressed ? 0.10 : isHovered ? 0.06 : 0),
                    in: .rect(cornerRadius: 6, style: .continuous)
                )
                .contentShape(.rect)
        }
    }
}
