import AppKit
import SwiftUI

/// Owns the single welcome guide window.
@MainActor
final class OnboardingWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    func show(
        step: OnboardingStep,
        shortcuts: HotKeyBindings,
        permissions: PermissionsManager,
        connections: AgentConnections,
        onFinish: @escaping @MainActor () -> Void
    ) {
        if window == nil {
            let size = OnboardingView.size
            let window = EditableWindow.onCanvas(title: "Welcome to Nit", size: size, minSize: size, styleMask: [])
            window.standardWindowButton(.miniaturizeButton)?.isHidden = true
            window.standardWindowButton(.zoomButton)?.isHidden = true
            window.isMovableByWindowBackground = true
            window.delegate = self
            let host = NSHostingView(rootView: OnboardingView(
                step: step,
                shortcuts: shortcuts,
                permissions: permissions,
                connections: connections,
                onFinish: onFinish
            ))
            host.sizingOptions = []
            window.contentView = host
            window.center()
            self.window = window
        }
        window?.bringToFront()
    }

    func close() { window?.close() }

    func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window?.delegate = nil
        window = nil
    }
}

enum OnboardingStep: Int, CaseIterable {
    case howItWorks, permissions, aiApps
}

struct OnboardingView: View {
    static let size = NSSize(width: 540, height: 520)

    @State private var step: OnboardingStep
    @ObservedObject private var connections: AgentConnections
    private let shortcuts: HotKeyBindings
    private let permissions: PermissionsManager
    private let onFinish: () -> Void
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(
        step: OnboardingStep,
        shortcuts: HotKeyBindings,
        permissions: PermissionsManager,
        connections: AgentConnections,
        onFinish: @escaping () -> Void
    ) {
        _step = State(initialValue: step)
        self.connections = connections
        self.shortcuts = shortcuts
        self.permissions = permissions
        self.onFinish = onFinish
    }

    var body: some View {
        VStack(spacing: 0) {
            progress.frame(height: 32)
            Group {
                switch step {
                case .howItWorks: HowItWorksStep(shortcuts: shortcuts)
                case .permissions: PermissionsStep(permissions: permissions)
                case .aiApps: AIAppsStep(connections: connections)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .padding(.horizontal, 36)
            .transition(.opacity)
            controls
        }
        .frame(width: Self.size.width, height: Self.size.height)
        .font(.system(size: 13))
        .foregroundStyle(NitTheme.ink)
        .background(NitTheme.canvas)
        .ignoresSafeArea()
        .task { connections.refresh() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            connections.refresh()
        }
    }

    /// Level with the close button.
    private var progress: some View {
        HStack(spacing: 5) {
            ForEach(OnboardingStep.allCases, id: \.self) { item in
                Capsule()
                    .fill(NitTheme.ink.opacity(item == step ? 0.75 : 0.14))
                    .frame(width: item == step ? 20 : 10, height: 4)
            }
        }
        .accessibilityElement()
        .accessibilityLabel("Step \(step.rawValue + 1) of \(OnboardingStep.allCases.count)")
    }

    private var controls: some View {
        HStack {
            if let previous = OnboardingStep(rawValue: step.rawValue - 1) {
                button("Back", .ghost) { go(to: previous) }
            }
            Spacer()
            if let next = OnboardingStep(rawValue: step.rawValue + 1) {
                button("Continue", .strong) { go(to: next) }.keyboardShortcut(.defaultAction)
            } else {
                button("Start Using Nit", .strong, action: onFinish).keyboardShortcut(.defaultAction)
            }
        }
        // The label of Back, not its invisible box, lines up with the content.
        .padding(.leading, 20)
        .padding(.trailing, 36)
        .padding(.bottom, 24)
    }

    private func button(
        _ title: String,
        _ prominence: TactileButtonStyle.Prominence,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title).padding(.horizontal, 16).frame(height: 34)
        }
        .buttonStyle(TactileButtonStyle(prominence, fontSize: 13))
    }

    private func go(to step: OnboardingStep) {
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) { self.step = step }
    }
}

private struct StepHeading: View {
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 6) {
            Text(title)
                .font(.system(size: 22, weight: .semibold))
                .tracking(-0.3)
                .accessibilityAddTraits(.isHeader)
            Text(detail).foregroundStyle(NitTheme.inkSecondary)
        }
        .multilineTextAlignment(.center)
        .padding(.top, 28)
        .padding(.bottom, 24)
    }
}

// MARK: - How it works

private struct HowItWorksStep: View {
    let shortcuts: HotKeyBindings

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 14) {
                Image(nsImage: NSApp.applicationIconImage)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 56, height: 56)
                    .accessibilityHidden(true)
                Text("Think out loud. Sketch what’s off.\nHand it to your AI.")
                    .font(.system(size: 22, weight: .semibold))
                    .tracking(-0.3)
                    .accessibilityAddTraits(.isHeader)
            }
            .padding(.top, 12)
            .padding(.bottom, 20)

            FrozenScreenPreview()

            HStack(alignment: .top, spacing: 20) {
                beat(shortcuts.toggleSession, "Start", "Voice and video record on their own. Use your app and talk.")
                beat(shortcuts.pinIssue, "Sketch & Point", "The screen freezes. Circle, box or arrow, then press ↵ to go on.")
                beat(shortcuts.endSession, "End & Share", "Review it, copy the brief, ship to Linear, or let your AI read it.")
            }
            .padding(.top, 20)
        }
    }

    private func beat(_ keys: HotKeyBinding, _ title: String, _ detail: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            KeycapPill(keys.displayString).padding(.bottom, 4)
            Text(title).font(.system(size: 13, weight: .semibold))
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(NitTheme.inkSecondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

/// What ⌘⇧P looks like in use: a page with a problem, the user's circle and words, and the real drawing dock.
private struct FrozenScreenPreview: View {
    private static let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var drawn: CGFloat = 0

    var body: some View {
        ZStack(alignment: .top) {
            HStack(alignment: .top, spacing: 24) {
                checkout
                spokenWords.padding(.top, 34)
            }
            .padding(.top, 20)
            dock.frame(maxHeight: .infinity, alignment: .bottom).padding(.bottom, 14)
        }
        .frame(maxWidth: .infinity)
        .frame(height: 188)
        .background(NitTheme.mat, in: Self.shape)
        .overlay { Self.shape.strokeBorder(NitTheme.divider, lineWidth: 1) }
        .clipShape(Self.shape)
        .onAppear {
            withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.7).delay(0.35)) { drawn = 1 }
        }
        .accessibilityElement()
        .accessibilityLabel("Example: a Pay now button that is off center, circled while saying so.")
    }

    private var checkout: some View {
        VStack(spacing: 10) {
            HStack {
                Text("Total")
                Spacer()
                Text("$48.00").monospacedDigit()
            }
            .font(.system(size: 13, weight: .semibold))
            Text("Pay now")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(NitTheme.canvas)
                .frame(width: 92, height: 28)
                .background(NitTheme.ink, in: .rect(cornerRadius: 7, style: .continuous))
                .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(14)
        .frame(width: 196)
        .modifier(CardChrome())
        .overlay(alignment: .bottomTrailing) { circle.offset(x: 2, y: -3) }
    }

    /// Loose, like a hand: it starts above the button and overshoots where it began.
    private var circle: some View {
        let points = stride(from: -0.62, through: 0.5, by: 0.035).map { turn in
            let angle = turn * 2 * .pi
            let wobble = 1 + 0.05 * sin(angle * 1.5)
            return CGPoint(x: 62 + 60 * wobble * cos(angle), y: 25 + (23 + 2 * turn) * wobble * sin(angle))
        }
        return Path(AnnotationPath.sketch(through: points))
            .trim(from: 0, to: drawn)
            .stroke(NitTheme.pen, style: StrokeStyle(lineWidth: 3, lineCap: .round, lineJoin: .round))
            .frame(width: 124, height: 50)
    }

    private var spokenWords: some View {
        HStack(spacing: 8) {
            AudioWaveform(isActive: true, color: NitTheme.pen)
            Text("“This button isn’t centered.”")
        }
        .font(.system(size: 12, weight: .medium))
        .fixedSize()
    }

    private var dock: some View {
        HStack(spacing: 3) {
            ForEach(AnnotationTool.allCases, id: \.self) { tool in
                let isSelected = tool == .sketch
                DockItem(label: tool.label, symbol: tool.symbol, keys: tool.keys[0])
                    .foregroundStyle(.white.opacity(isSelected ? 0.96 : 0.60))
                    .background(.white.opacity(isSelected ? 0.14 : 0), in: .capsule)
            }
            DockDoneLabel()
                .fontWeight(.semibold)
                .foregroundStyle(Color(white: 0.08))
                .background(.white.opacity(0.92), in: .capsule)
                .padding(.leading, 4)
        }
        .font(.system(size: 12, weight: .medium))
        .modifier(DockChrome())
    }
}

// MARK: - Permissions

private struct PermissionsStep: View {
    @ObservedObject var permissions: PermissionsManager

    var body: some View {
        VStack(spacing: 0) {
            StepHeading(title: "Quick permissions", detail: "What you record stays on this Mac until you share it.")
            VStack(spacing: 0) {
                row(
                    "Screen Recording", "Required", symbol: "rectangle.dashed.badge.record",
                    detail: "Captures highlights and session video. macOS may ask you to reopen Nit.",
                    status: permissions.screenRecording, prominence: .strong, grant: permissions.requestScreenRecording
                )
                RowDivider()
                row(
                    "Microphone & Speech", "Recommended", symbol: "mic",
                    detail: "Turns what you say into text, offline on this Mac.",
                    status: permissions.voice
                ) { Task { await permissions.requestVoice() } }
                RowDivider()
                row(
                    "Accessibility", "Optional", symbol: "cursorarrow.click",
                    detail: "Adds button names and browser URLs to repro steps.",
                    status: permissions.accessibility, grant: permissions.openAccessibilitySettings
                )
            }
            .modifier(CardChrome())
            Text("If Nit isn’t listed in System Settings, click + and pick Nit from Applications.")
                .font(.system(size: 11))
                .foregroundStyle(NitTheme.inkSecondary)
                .padding(.top, 14)
        }
        // Switches are flipped in System Settings, which doesn't tell anyone.
        .task {
            while !Task.isCancelled {
                permissions.refresh()
                try? await Task.sleep(for: .seconds(1))
            }
        }
    }

    private func row(
        _ title: String,
        _ badge: String,
        symbol: String,
        detail: String,
        status: PermissionStatus,
        prominence: TactileButtonStyle.Prominence = .quiet,
        grant: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 14) {
            Image(systemName: symbol)
                .font(.system(size: 17))
                .foregroundStyle(NitTheme.inkSecondary)
                .frame(width: 24)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(title).fontWeight(.medium)
                    QuietBadge(badge)
                }
                Note(detail)
            }
            Spacer(minLength: 0)
            if status == .granted {
                SuccessMark("Granted")
            } else {
                SettingsButton("Grant", prominence, action: grant).accessibilityLabel("Grant \(title)")
            }
        }
        .padding(.horizontal, 16)
        .frame(height: 80)
    }
}

private struct SuccessMark: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Label(text, systemImage: "checkmark.circle.fill")
            .labelStyle(.titleAndIcon)
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(NitTheme.success)
            .fixedSize()
    }
}

// MARK: - AI apps

/// Nit connects what is here on its own at launch, so this shows the result rather than a list of chores.
private struct AIAppsStep: View {
    @ObservedObject var connections: AgentConnections

    private var apps: [AgentApp] { connections.installedApps }

    var body: some View {
        VStack(spacing: 0) {
            heading
            if !apps.isEmpty {
                VStack(spacing: 0) {
                    ForEach(apps) { app in
                        if app != apps.first { RowDivider() }
                        AgentAppRow(app: app, connections: connections, canConnect: false, height: 44) {
                            SuccessMark("Connected").padding(.trailing, 4)
                        }
                    }
                }
                .modifier(CardChrome())
            }
            // One row, no taller than the button: with every app listed there is no room for more.
            HStack(spacing: 12) {
                note.lineLimit(2)
                if connections.canConnectMore {
                    Spacer(minLength: 0)
                    SettingsButton("Connect All") { connections.connectAll() }.disabled(connections.isBusy)
                }
            }
            .frame(minHeight: 32)
            .padding(.top, 10)
        }
    }

    private var heading: StepHeading {
        if connections.connectedCount > 0 {
            StepHeading(title: "Connected to your AI apps", detail: "They can read every session you record.")
        } else if connections.statuses.isEmpty || connections.isBusy {
            StepHeading(title: "Connecting your AI apps", detail: "This takes a moment.")
        } else if apps.isEmpty {
            StepHeading(title: "Ready for your AI apps", detail: "None found on this Mac yet.")
        } else {
            StepHeading(title: "Connect your AI apps", detail: "They can then read every session you record.")
        }
    }

    @ViewBuilder
    private var note: some View {
        if let message = connections.errorMessage {
            InlineError(message: message)
        } else if connections.needsClaudeRestart {
            Note("Restart Claude Desktop once, then ask: “Grab my latest Nit session.”")
        } else if connections.connectedCount > 0 {
            Note("Just ask: “Grab my latest Nit session.” Change this anytime in Settings.")
        } else if apps.isEmpty, !connections.isBusy {
            Note("Install one, and Nit connects to it the next time Nit opens.")
        }
    }
}
