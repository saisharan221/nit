import AppKit
import SwiftUI

/// Everything Settings asks its host to do. Thrown errors are shown next to the control that caused them.
public struct SettingsActions {
    public var onSaveSettings: @MainActor (PinpointSettings) throws -> Void
    public var onRecordingShortcut: @MainActor (Bool) -> Void
    public var onSaveLinearKey: @MainActor (String) async throws -> Void
    public var onClearLinearKey: @MainActor () async throws -> Void
    public var onResolveKeyStatus: @MainActor () async -> APIKeyStatus
    var onSaveCloudKey: @MainActor (String, CloudAPI) async throws -> Void
    /// Has that service write the tickets too, unless the user chose otherwise.
    var onSpeechKeyReady: @MainActor (_ account: String) -> Void
    var onResolveCloudKeyStatus: @MainActor (CloudAPI) async -> APIKeyStatus
    /// Outlives the window, so reopening it can't overtake a change still under way.
    let keychain: KeychainAccounts
    public var onMeasureDiskUsage: @MainActor () async -> Int
    public var onPruneSessions: @MainActor (_ cutoff: Date) async throws -> Int
    public var onOpenDataFolder: @MainActor () -> Void

    /// - Parameters:
    ///   - onSaveSettings: Called on every change; also apply it to whatever is running, hotkeys included.
    ///   - onRecordingShortcut: True while the user is pressing a new shortcut; global hotkeys must be off meanwhile.
    ///   - onSaveCloudKey: A blank key deletes the saved one. Any other also does what `onSpeechKeyReady` does.
    ///   - onPruneSessions: Returns how many sessions were deleted.
    @MainActor
    init(
        keychain: KeychainAccounts = KeychainAccounts(),
        onSaveSettings: @escaping @MainActor (PinpointSettings) throws -> Void,
        onRecordingShortcut: @escaping @MainActor (Bool) -> Void,
        onSaveLinearKey: @escaping @MainActor (String) async throws -> Void,
        onClearLinearKey: @escaping @MainActor () async throws -> Void,
        onResolveKeyStatus: @escaping @MainActor () async -> APIKeyStatus,
        onSaveCloudKey: @escaping @MainActor (String, CloudAPI) async throws -> Void = { _, _ in },
        onSpeechKeyReady: @escaping @MainActor (_ account: String) -> Void = { _ in },
        onResolveCloudKeyStatus: @escaping @MainActor (CloudAPI) async -> APIKeyStatus = { _ in APIKeyStatus(source: .none) },
        onMeasureDiskUsage: @escaping @MainActor () async -> Int,
        onPruneSessions: @escaping @MainActor (_ cutoff: Date) async throws -> Int,
        onOpenDataFolder: @escaping @MainActor () -> Void
    ) {
        self.keychain = keychain
        self.onSaveSettings = onSaveSettings
        self.onRecordingShortcut = onRecordingShortcut
        self.onSaveLinearKey = onSaveLinearKey
        self.onClearLinearKey = onClearLinearKey
        self.onResolveKeyStatus = onResolveKeyStatus
        self.onSaveCloudKey = onSaveCloudKey
        self.onSpeechKeyReady = onSpeechKeyReady
        self.onResolveCloudKeyStatus = onResolveCloudKeyStatus
        self.onMeasureDiskUsage = onMeasureDiskUsage
        self.onPruneSessions = onPruneSessions
        self.onOpenDataFolder = onOpenDataFolder
    }
}

/// Changes each saved key one step at a time, in the order asked for, however many controls share it.
@MainActor
final class KeychainAccounts: ObservableObject {
    /// How many changes to an account are waiting or under way.
    @Published private var pending: [String: Int] = [:]
    private var revisions: [String: Int] = [:]
    private var lastChange: [String: Task<Void, Never>] = [:]

    func isChanging(_ account: String) -> Bool { pending[account, default: 0] > 0 }

    func change(_ account: String, _ work: @escaping @MainActor () async throws -> Void) async throws {
        pending[account, default: 0] += 1
        revisions[account, default: 0] += 1
        let previous = lastChange[account]
        let change = Task {
            await previous?.value
            try await work()
        }
        lastChange[account] = Task { _ = await change.result }
        defer { pending[account, default: 0] -= 1 }
        try await change.value
    }

    /// Reads again when the account changed meanwhile, so what this returns is never out of date.
    func status(of account: String, _ read: @MainActor () async -> APIKeyStatus) async -> APIKeyStatus {
        while true {
            while let change = lastChange[account] {
                await change.value
                if change == lastChange[account] { break }
            }
            let revision = revisions[account]
            let status = await read()
            if revision == revisions[account] { return status }
        }
    }
}

/// Owns the single Settings window.
@MainActor
public final class SettingsWindowController: NSObject, NSWindowDelegate {
    private var window: NSWindow?

    public override init() {
        super.init()
    }

    public func show(
        settings: PinpointSettings,
        permissions: PermissionsManager,
        voiceModel: WhisperModelManager,
        polisher: any TicketPolishing = OnDeviceTicketStructurer(),
        actions: SettingsActions
    ) {
        permissions.refresh()
        if window == nil {
            let size = NSSize(width: 640, height: 480)
            let window = EditableWindow.onCanvas(title: "Pinpoint Settings", size: size, minSize: size)
            window.contentMaxSize = NSSize(width: size.width, height: 900)
            window.delegate = self
            let host = NSHostingView(rootView: SettingsView(
                settings: settings,
                permissions: permissions,
                voiceModel: voiceModel,
                polisher: polisher,
                actions: actions
            ))
            host.sizingOptions = []
            window.contentView = host
            window.center()
            self.window = window
        }
        window?.bringToFront()
    }

    public func close() { window?.close() }

    public func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window?.delegate = nil
        window = nil
    }
}

enum SettingsSection: CaseIterable {
    case aiApps, shortcuts, voiceAndCapture, linear

    var title: String {
        switch self {
        case .aiApps: "AI Apps"
        case .shortcuts: "Shortcuts"
        case .voiceAndCapture: "Voice & Capture"
        case .linear: "Linear"
        }
    }
}

public struct SettingsView: View {
    @State private var settings: PinpointSettings
    @State private var section: SettingsSection
    @State private var keyStatus: APIKeyStatus?
    @State private var saveError: String?
    @State private var isRestoringShortcuts = false
    @StateObject private var connections: AgentConnections
    @ObservedObject private var permissions: PermissionsManager
    @ObservedObject private var voiceModel: WhisperModelManager
    @State private var polishAvailability: OnDeviceAvailability
    private let polisher: any TicketPolishing
    private let actions: SettingsActions

    public init(
        settings: PinpointSettings,
        permissions: PermissionsManager,
        voiceModel: WhisperModelManager,
        polisher: any TicketPolishing = OnDeviceTicketStructurer(),
        actions: SettingsActions
    ) {
        self.init(
            settings: settings,
            permissions: permissions,
            voiceModel: voiceModel,
            polisher: polisher,
            actions: actions,
            connector: .forCurrentUser(),
            section: .aiApps
        )
    }

    init(
        settings: PinpointSettings,
        permissions: PermissionsManager,
        voiceModel: WhisperModelManager,
        polisher: any TicketPolishing,
        actions: SettingsActions,
        connector: AgentConnector,
        section: SettingsSection
    ) {
        _settings = State(initialValue: settings)
        _section = State(initialValue: section)
        _connections = StateObject(wrappedValue: AgentConnections(connector: connector))
        self.permissions = permissions
        self.voiceModel = voiceModel
        self.polisher = polisher
        _polishAvailability = State(initialValue: polisher.availability)
        self.actions = actions
    }

    public var body: some View {
        HStack(spacing: 0) {
            navigation
            RowDivider(isVertical: true).ignoresSafeArea()
            ScrollView {
                VStack(alignment: .leading, spacing: 24) { content }
                    .padding(.horizontal, 24)
                    .padding(.top, 8)
                    .padding(.bottom, 24)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .id(section)
        }
        .font(.system(size: 13))
        .foregroundStyle(PinpointTheme.ink)
        .tint(PinpointTheme.control)
        .background(PinpointTheme.canvas.ignoresSafeArea())
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let saveError {
                VStack(alignment: .leading, spacing: 0) {
                    RowDivider()
                    InlineError(message: saveError).padding(12)
                }
                .background(PinpointTheme.canvas)
            }
        }
        .onChange(of: settings) { old, new in
            // Putting refused shortcuts back isn't a change to save, and the reason stays on screen.
            if isRestoringShortcuts { return isRestoringShortcuts = false }
            do {
                try actions.onSaveSettings(new)
                saveError = nil
            } catch {
                saveError = error.localizedDescription
                guard case PinpointError.shortcutsTaken = error else { return }
                isRestoringShortcuts = true
                settings.hotKeys = old.hotKeys
            }
        }
        .task {
            connections.refresh()
            keyStatus = await actions.keychain.status(of: KeychainHelper.linearAccount, actions.onResolveKeyStatus)
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
            connections.refresh()
            // Apple Intelligence may have just been turned on in System Settings.
            polishAvailability = polisher.availability
        }
    }

    private var navigation: some View {
        VStack(alignment: .leading, spacing: 4) {
            ForEach(SettingsSection.allCases, id: \.self) { item in
                NavigationRow(title: item.title, status: status(of: item), isSelected: item == section) { section = item }
            }
            Spacer()
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .frame(width: 165)
    }

    private func status(of section: SettingsSection) -> String {
        switch section {
        case .aiApps:
            if connections.statuses.isEmpty { return "Checking" }
            let count = connections.connectedCount
            return count == 0 ? "None connected" : "\(count) connected"
        case .shortcuts:
            let count = settings.hotKeys.customizedCount
            return count == 0 ? "Default" : "\(count) customized"
        case .voiceAndCapture:
            if let api = settings.transcriptionProvider.cloudAPI { return api.name }
            return switch voiceModel.status {
            case .notDownloaded: voiceModel.isRemovedByUser ? "Apple Speech" : "Whisper not downloaded"
            case .downloading(let fraction): "Downloading \(Int(fraction * 100))%"
            case .loading: "Preparing Whisper"
            case .ready: "Whisper ready"
            case .failed: "Whisper failed"
            }
        case .linear:
            return switch keyStatus?.source {
            case nil: "Checking"
            case .saved: "Key saved"
            case .environment: "Key from environment"
            case .denied: "Key unreadable"
            case .some(.none): "No key"
            }
        }
    }

    @ViewBuilder
    private var content: some View {
        switch section {
        case .aiApps: AIAppsSettings(connections: connections)
        case .shortcuts: ShortcutSettings(bindings: $settings.hotKeys, onRecording: actions.onRecordingShortcut)
        case .voiceAndCapture:
            VoiceSettings(settings: $settings, model: voiceModel, polishAvailability: polishAvailability, actions: actions)
            WebBridgeSettings(settings: $settings)
            PermissionSettings(permissions: permissions)
            StorageSettings(settings: $settings, actions: actions)
        case .linear: LinearSettings(settings: $settings, keyStatus: $keyStatus, actions: actions, keychain: actions.keychain)
        }
    }
}

// MARK: - Building blocks

private struct NavigationRow: View {
    let title: String
    let status: String
    let isSelected: Bool
    let action: () -> Void

    var body: some View {
        HoverReader { isHovered in
            Button(action: action) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(title).font(.system(size: 13, weight: .medium))
                    Text(status)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(PinpointTheme.inkSecondary)
                        .lineLimit(1)
                }
                .padding(.horizontal, 12)
                .frame(maxWidth: .infinity, minHeight: 48, alignment: .leading)
                .background(
                    isSelected ? PinpointTheme.selection : isHovered ? PinpointTheme.hover : .clear,
                    in: .rect(cornerRadius: PinpointTheme.controlRadius, style: .continuous)
                )
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// A heading with one card of rows under it.
private struct SettingsGroup<Accessory: View, Rows: View>: View {
    let title: String
    @ViewBuilder let accessory: Accessory
    @ViewBuilder let rows: Rows

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(title)
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityAddTraits(.isHeader)
                Spacer()
                accessory
            }
            .frame(height: 28)
            VStack(spacing: 0) { rows }.modifier(CardChrome())
        }
    }
}

private extension SettingsGroup where Accessory == EmptyView {
    init(title: String, @ViewBuilder rows: () -> Rows) {
        self.init(title: title, accessory: { EmptyView() }, rows: rows)
    }
}

struct CardChrome: ViewModifier {
    func body(content: Content) -> some View {
        content
            .background(PinpointTheme.card, in: .rect(cornerRadius: PinpointTheme.cardRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: PinpointTheme.cardRadius, style: .continuous)
                    .strokeBorder(PinpointTheme.divider, lineWidth: 1)
            }
    }
}

private struct SettingsRow<Control: View>: View {
    let title: String
    @ViewBuilder let control: Control

    var body: some View {
        HStack(spacing: 12) {
            Text(title).layoutPriority(1)
            Spacer(minLength: 0)
            control
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .frame(minHeight: 48)
    }
}

struct SettingsButton: View {
    let title: String
    let prominence: TactileButtonStyle.Prominence
    let action: () -> Void

    init(_ title: String, _ prominence: TactileButtonStyle.Prominence = .quiet, action: @escaping () -> Void) {
        self.title = title
        self.prominence = prominence
        self.action = action
    }

    var body: some View {
        Button(action: action) {
            Text(title).padding(.horizontal, 12).frame(height: 32)
        }
        .buttonStyle(TactileButtonStyle(prominence))
        .fixedSize()
    }
}

struct Note: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(PinpointTheme.inkSecondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

private struct FieldChrome: ViewModifier {
    let isFocused: Bool

    func body(content: Content) -> some View {
        content
            .textFieldStyle(.plain)
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(PinpointTheme.canvas, in: .rect(cornerRadius: PinpointTheme.controlRadius, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: PinpointTheme.controlRadius, style: .continuous)
                    .strokeBorder(isFocused ? PinpointTheme.emberBorder : PinpointTheme.divider, lineWidth: 1)
            }
    }
}

/// Enter, replace or clear an API key. It goes straight to `CredentialsStore` and is never shown again.
private struct APIKeyRow: View {
    let placeholder: String
    let status: APIKeyStatus?
    /// A change is still being saved, and another one would race it.
    let isChanging: Bool
    let onSave: (String) -> Void
    let onClear: () -> Void
    @Binding var key: String
    @FocusState private var isFocused: Bool

    private var prompt: String {
        status?.source == .saved ? "Key saved" : status?.maskedKey ?? placeholder
    }

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        SettingsRow(title: "API key") {
            SecureField("API key", text: $key, prompt: Text(prompt))
                .labelsHidden()
                .font(.system(size: 12, design: .monospaced))
                .focused($isFocused)
                .onSubmit(save)
                .modifier(FieldChrome(isFocused: isFocused))
                .frame(width: 208)
            if trimmedKey.isEmpty, status?.source == .saved {
                SettingsButton("Clear", .ghost, action: onClear)
                    .disabled(isChanging)
                    .help("Remove the saved key")
            } else {
                SettingsButton("Save", .strong, action: save).disabled(trimmedKey.isEmpty || isChanging)
            }
        }
    }

    private func save() {
        if !trimmedKey.isEmpty, !isChanging { onSave(trimmedKey) }
    }
}

// MARK: - AI Apps

/// Which AI apps are here and connected. Reads and writes their settings off the main thread.
@MainActor
final class AgentConnections: ObservableObject {
    /// Empty until the first `refresh()`.
    @Published private(set) var statuses: [AgentApp: AgentConnectionStatus] = [:]
    @Published private(set) var isBusy = false
    @Published private(set) var errorMessage: String?
    /// Claude Desktop reads its settings only when it opens.
    @Published private(set) var needsClaudeRestart = false

    let connector: AgentConnector

    init(connector: AgentConnector) {
        self.connector = connector
    }

    var connectedCount: Int { statuses.values.count { $0 == .connected } }

    /// Claude Desktop is always offered; the rest only when they are here.
    var visibleApps: [AgentApp] {
        AgentApp.allCases.filter { $0 == .claudeDesktop || statuses[$0] ?? .notInstalled != .notInstalled }
    }

    func refresh() {
        run { _ in }
    }

    func connect(_ app: AgentApp) { change(app) { try $0.connect(app) } }

    func disconnect(_ app: AgentApp) { change(app) { try $0.disconnect(app) } }

    private func change(_ app: AgentApp, _ work: @escaping @Sendable (AgentConnector) throws -> Void) {
        guard !isBusy else { return }
        errorMessage = nil
        run(work) { [weak self] in
            if app == .claudeDesktop { self?.needsClaudeRestart = true }
        }
    }

    private func run(
        _ work: @escaping @Sendable (AgentConnector) throws -> Void,
        onSuccess: @escaping @MainActor () -> Void = {}
    ) {
        isBusy = true
        Task { [connector] in
            let (failure, statuses) = await Task.detached(priority: .userInitiated) {
                var failure: String?
                do { try work(connector) } catch { failure = error.localizedDescription }
                return (failure, Self.statuses(connector))
            }.value
            self.statuses = statuses
            isBusy = false
            if let failure { errorMessage = failure } else { onSuccess() }
        }
    }

    private nonisolated static func statuses(_ connector: AgentConnector) -> [AgentApp: AgentConnectionStatus] {
        Dictionary(uniqueKeysWithValues: AgentApp.allCases.map { ($0, connector.status(of: $0)) })
    }
}

private struct AIAppsSettings: View {
    @ObservedObject var connections: AgentConnections
    @State private var didCopy = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsGroup(title: "Let your AI read your sessions") {
                ForEach(connections.visibleApps) { app in
                    AgentAppRow(app: app, connections: connections) {
                        Note("Connected")
                        SettingsButton("Disconnect", .ghost) { connections.disconnect(app) }
                            .accessibilityLabel("Disconnect \(app.name)")
                    }
                    RowDivider()
                }
                HStack(spacing: 12) {
                    Image(systemName: "curlybraces")
                        .font(.system(size: 14))
                        .foregroundStyle(PinpointTheme.inkSecondary)
                        .frame(width: 24, height: 24)
                        .accessibilityHidden(true)
                    Text("Any other MCP app")
                    Spacer(minLength: 0)
                    SettingsButton(didCopy ? "Copied" : "Copy Config", .ghost, action: copyConfig)
                        .help("Copy the MCP server settings to paste into another app")
                }
                .padding(.horizontal, 12)
                .frame(height: 52)
            }
            if let message = connections.errorMessage {
                InlineError(message: message)
            } else if connections.needsClaudeRestart {
                Note("Restart Claude Desktop to finish.")
            }
        }
    }

    private func copyConfig() {
        let server = MCPServerConfig(command: connections.connector.executablePath, args: AgentConnector.arguments)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let json = try? encoder.encode(["mcpServers": [AgentConnector.serverName: server]]) else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(String(decoding: json, as: UTF8.self), forType: .string)
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            didCopy = false
        }
    }

    private struct MCPServerConfig: Encodable {
        let command: String
        let args: [String]
    }
}

/// An AI app and whether it can read sessions, with a button to connect it.
struct AgentAppRow<Connected: View>: View {
    let app: AgentApp
    @ObservedObject var connections: AgentConnections
    /// Shown while the app is waiting to be connected.
    var badge: String?
    var height: CGFloat = 52
    /// Shown once the app is connected.
    @ViewBuilder let connected: Connected

    var body: some View {
        HStack(spacing: 12) {
            AppIcon(app: app, bundleURL: connections.connector.bundleURL(for: app))
            Text(app.name).fontWeight(.medium)
            if let badge, connections.statuses[app] == .available { QuietBadge(badge) }
            Spacer(minLength: 0)
            switch connections.statuses[app] {
            case nil:
                EmptyView()
            case .notInstalled:
                Note("Not installed").padding(.trailing, 12)
            case .conflict:
                Note("Another MCP server named pinpoint already exists")
                    .multilineTextAlignment(.trailing)
                    .padding(.trailing, 12)
            case .available:
                SettingsButton("Connect", app == .claudeDesktop ? .strong : .quiet) { connections.connect(app) }
                    .accessibilityLabel("Connect \(app.name)")
            case .needsUpdate:
                SettingsButton("Update") { connections.connect(app) }
                    .help("Connected to another copy of Pinpoint")
                    .accessibilityLabel("Update \(app.name)")
            case .connected:
                connected
            }
        }
        .disabled(connections.isBusy)
        .padding(.horizontal, 12)
        .frame(height: height)
    }
}

/// The installed app's own icon, or its logo for command line tools and apps that aren't here.
private struct AppIcon: View {
    /// macOS leaves a margin around the artwork, 824 of 1024 points wide. Scaled away so icons match the logo tiles.
    private static let artworkScale: CGFloat = 1024 / 824

    let app: AgentApp
    let bundleURL: URL?

    var body: some View {
        Group {
            if let bundleURL {
                Image(nsImage: NSWorkspace.shared.icon(forFile: bundleURL.path(percentEncoded: false)))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 24 * Self.artworkScale, height: 24 * Self.artworkScale)
            } else {
                BrandTile(app: app)
            }
        }
        .frame(width: 24, height: 24)
        .accessibilityHidden(true)
    }
}

// MARK: - Shortcuts

/// Captures the next key press for one action. Works only while Settings is in front.
@MainActor
final class ShortcutRecorder: ObservableObject {
    @Published private(set) var action: HotKeyAction?
    @Published private(set) var problem: String?

    private var monitor: MainActorCleanup?
    private var onRecording: (Bool) -> Void = { _ in }

    func start(
        _ action: HotKeyAction,
        in bindings: @escaping () -> HotKeyBindings,
        onRecording: @escaping (Bool) -> Void,
        onCapture: @escaping (HotKeyBinding) -> Void
    ) {
        stop()
        self.action = action
        self.onRecording = onRecording
        onRecording(true)
        nonisolated(unsafe) let token = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            guard let self else { return event }
            receive(HotKeyCapture.evaluate(event, for: action, in: bindings()), onCapture: onCapture)
            return nil
        }
        monitor = MainActorCleanup { if let token { NSEvent.removeMonitor(token) } }
    }

    /// A rejected shortcut explains why and keeps listening for another.
    func receive(_ capture: HotKeyCapture, onCapture: (HotKeyBinding) -> Void) {
        switch capture {
        case .cancelled: stop()
        case .rejected(let reason): problem = reason
        case .accepted(let binding):
            stop()
            onCapture(binding)
        }
    }

    func stop() {
        problem = nil
        guard action != nil else { return }
        action = nil
        monitor = nil
        onRecording(false)
    }
}

private struct ShortcutSettings: View {
    @Binding var bindings: HotKeyBindings
    let onRecording: (Bool) -> Void
    @StateObject private var recorder = ShortcutRecorder()

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsGroup(title: "Shortcuts") {
                SettingsButton("Reset", .ghost) {
                    recorder.stop()
                    bindings = HotKeyBindings()
                }
                .disabled(bindings.customizedCount == 0)
                .help("Go back to the default shortcuts")
            } rows: {
                ForEach(HotKeyAction.allCases, id: \.self) { action in
                    if action != HotKeyAction.allCases.first { RowDivider() }
                    SettingsRow(title: action.label) { recorderButton(action) }
                }
            }
            if let problem = recorder.problem { InlineError(message: problem) }
        }
        .onDisappear(perform: recorder.stop)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didResignKeyNotification)) { _ in recorder.stop() }
    }

    private func recorderButton(_ action: HotKeyAction) -> some View {
        let isRecording = recorder.action == action
        return HoverReader { isHovered in
            Button {
                if isRecording { return recorder.stop() }
                recorder.start(action, in: { bindings }, onRecording: onRecording) { bindings[action] = $0 }
            } label: {
                Group {
                    if isRecording {
                        Text("Press shortcut…")
                            .font(.system(size: 12))
                            .foregroundStyle(PinpointTheme.inkSecondary)
                    } else {
                        ShortcutBadge(bindings[action].displayString, fontSize: 12, opacity: 0.85)
                    }
                }
                .frame(width: 128, height: 32)
                .background(
                    isHovered || isRecording ? PinpointTheme.hover : PinpointTheme.selection,
                    in: .rect(cornerRadius: PinpointTheme.controlRadius, style: .continuous)
                )
                .overlay {
                    if isRecording {
                        RoundedRectangle(cornerRadius: PinpointTheme.controlRadius, style: .continuous)
                            .strokeBorder(PinpointTheme.ember, lineWidth: 1)
                    }
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
        }
        .help(isRecording ? "Esc to cancel" : "Click, then press a new shortcut")
        .accessibilityLabel("\(action.label), \(isRecording ? "press shortcut" : bindings[action].displayString)")
    }
}

// MARK: - Voice

private struct VoiceSettings: View {
    @Binding var settings: PinpointSettings
    @ObservedObject var model: WhisperModelManager
    let polishAvailability: OnDeviceAvailability
    let actions: SettingsActions
    /// Goes up when a key changes, since speech and summaries may share it.
    @State private var keyRevision = 0

    private var canPolish: Bool { settings.writingProvider != .appleOnDevice || polishAvailability.isAvailable }

    var body: some View {
        SettingsGroup(title: "Voice & Capture") {
            toggle("Auto-record voice on start", $settings.autoNarrateOnStart)
            if !settings.autoNarrateOnStart {
                toggle("Listen while pinning", $settings.autoListenOnPin)
                    .help("Only while you draw. Muting a session keeps it muted until you unmute it.")
            }
            toggle("Record lightweight H.265 video", $settings.recordSessionVideo)
                .help("The active display, without sound, about 3 MB a minute. It pauses while you type a password.")
            SettingsRow(title: "Speech engine") {
                Picker("Speech engine", selection: $settings.transcriptionProvider) {
                    ForEach(TranscriptionProvider.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            RowDivider()
            if let api = settings.transcriptionProvider.cloudAPI {
                CloudKeySettings(
                    api: api, caption: "Audio is sent only when you end a session and deleted right after.",
                    // Already stored by then; this is what the window shows.
                    onKeySaved: { settings.useSpeechServiceForWriting(keyAccount: api.keyAccount) },
                    revision: $keyRevision, actions: actions, keychain: actions.keychain
                )
                .id(api.keyAccount)
                if let note = settings.speechKeyNote {
                    RowDivider()
                    CaptionRow(note)
                }
                if let provider = settings.suggestedWritingProvider {
                    RowDivider()
                    SettingsButton("Use \(provider.label) for ticket summaries too", .ghost) { settings.chooseWritingProvider(provider) }
                        .help("Uses the same key. \(privacyCaption(of: provider))")
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 8)
                }
            } else {
                localRows
            }
            RowDivider()
            SettingsRow(title: "Ticket summaries") {
                Picker("Ticket summaries", selection: Binding { settings.writingProvider } set: { settings.chooseWritingProvider($0) }) {
                    ForEach(WritingProvider.allCases, id: \.self) { Text($0.label).tag($0) }
                }
                .labelsHidden()
                .fixedSize()
            }
            RowDivider()
            polishRow
            if settings.writingProvider.seesScreenshots {
                RowDivider()
                SettingsRow(title: "Include annotated screenshots") {
                    Toggle("Include annotated screenshots", isOn: $settings.sendScreenshotsToCloudLLM)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
                .help("Only those of highlights checked for export.")
            }
            if let api = settings.writingProvider.cloudAPI {
                RowDivider()
                CloudKeySettings(
                    api: api,
                    caption: privacyCaption(of: settings.writingProvider),
                    // OpenAI and Groq use the key that speech may already have.
                    showsSavedKeyAsReady: settings.writingProvider != .anthropic,
                    revision: $keyRevision, actions: actions, keychain: actions.keychain
                )
                .id(api.keyAccount)
            }
        }
        .onChange(of: settings.transcriptionProvider) { _, provider in
            guard let api = provider.cloudAPI else { return }
            Task {
                let status = await actions.keychain.status(of: api.keyAccount) { await actions.onResolveCloudKeyStatus(api) }
                guard status.source == .saved else { return }
                // The window may be gone by now, and then only the first of these has an effect.
                actions.onSpeechKeyReady(api.keyAccount)
                settings.useSpeechServiceForWriting(keyAccount: api.keyAccount)
            }
        }
    }

    private func privacyCaption(of provider: WritingProvider) -> String {
        provider.privacyCaption(includingScreenshots: settings.sendScreenshotsToCloudLLM)
    }

    @ViewBuilder
    private var localRows: some View {
        SettingsRow(title: "Whisper model") {
            Picker("Whisper model", selection: $settings.whisperModel) {
                ForEach(WhisperModelVariant.allCases, id: \.self) { variant in
                    Text("\(variant.label) (\(variant.approximateSize))").tag(variant)
                }
            }
            .labelsHidden()
            .fixedSize()
            .help("What you say never leaves this Mac. Apple’s on-device recognizer stands in if you remove the model.")
        }
        RowDivider()
        modelRow
        RowDivider()
        CaptionRow("Transcribes once when you end a session — stays quiet while you work.")
    }

    private var polishRow: some View {
        SettingsRow(title: "Rewrite highlights automatically") {
            if settings.writingProvider == .appleOnDevice {
                Note(polishAvailability.isAvailable
                    ? "Apple Intelligence ready"
                    : "Requires macOS 26 with Apple Intelligence enabled")
            }
            Toggle("Rewrite highlights automatically", isOn: $settings.structureTicketsOnDevice)
                .toggleStyle(.switch)
                .controlSize(.small)
                .labelsHidden()
                .disabled(!canPolish)
        }
        .help(polishHelp)
    }

    private var polishHelp: String {
        if let api = settings.writingProvider.cloudAPI {
            return "When a session ends, \(api.name) turns what you said into a summary and clear highlights."
        }
        return switch polishAvailability {
        case .available: "When a session ends, turns what you said into a clear title and note. Nothing leaves this Mac."
        case .unavailable(let reason): reason
        }
    }

    private func toggle(_ title: String, _ isOn: Binding<Bool>) -> some View {
        VStack(spacing: 0) {
            SettingsRow(title: title) {
                Toggle(title, isOn: isOn)
                    .toggleStyle(.switch)
                    .controlSize(.small)
                    .labelsHidden()
            }
            RowDivider()
        }
    }

    @ViewBuilder
    private var modelRow: some View {
        if model.isRemoving {
            statusRow("Removing…")
        } else {
            switch model.status {
            case .notDownloaded:
                statusRow("Not downloaded") { SettingsButton("Download", action: model.download) }
            case .downloading(let fraction):
                statusRow("Downloading \(Int(fraction * 100))%") {
                    ProgressView(value: fraction).frame(width: 80).tint(PinpointTheme.ink)
                    removeButton("Cancel")
                }
            case .loading: statusRow("Preparing…")
            case .ready: statusRow("Ready") { removeButton("Remove") }
            case .failed(let message):
                HStack(spacing: 12) {
                    InlineError(message: message)
                    Spacer(minLength: 0)
                    if model.hasFilesOnDisk { removeButton("Remove") }
                    SettingsButton("Retry", action: model.download)
                }
                .padding(12)
            }
        }
    }

    private func statusRow(_ status: String, @ViewBuilder control: () -> some View = { EmptyView() }) -> some View {
        SettingsRow(title: "Status") {
            Note(status).monospacedDigit()
            control()
        }
    }

    private func removeButton(_ title: String) -> some View {
        SettingsButton(title, .ghost) { Task { await model.remove() } }
    }
}

private struct CaptionRow: View {
    let text: String

    init(_ text: String) { self.text = text }

    var body: some View {
        Note(text).frame(maxWidth: .infinity, alignment: .leading).padding(12)
    }
}

/// The key of a cloud service, and what is sent there.
private struct CloudKeySettings: View {
    let api: CloudAPI
    let caption: String
    /// Says that a key is there instead of asking for one, until the user wants to change it.
    var showsSavedKeyAsReady = false
    var onKeySaved: @MainActor () -> Void = {}
    @Binding var revision: Int
    let actions: SettingsActions
    @ObservedObject var keychain: KeychainAccounts
    @State private var isChangingKey = false
    @State private var key = ""
    @State private var status: APIKeyStatus?
    @State private var error: String?

    var body: some View {
        VStack(spacing: 0) {
            if showsSavedKeyAsReady, status?.source == .saved, !isChangingKey {
                SettingsRow(title: "API key") {
                    Note("Using your saved \(api.name) key")
                    SettingsButton("Change", .ghost) { isChangingKey = true }
                }
            } else {
                APIKeyRow(
                    placeholder: api.keyPlaceholder, status: status, isChanging: keychain.isChanging(api.keyAccount),
                    onSave: save, onClear: { save("") }, key: $key
                )
            }
            if let message = error ?? deniedMessage { InlineError(message: message).padding([.horizontal, .bottom], 12) }
            RowDivider()
            HStack(spacing: 12) {
                Note(caption)
                Spacer(minLength: 0)
                SettingsButton("Get Key ↗", .ghost) { NSWorkspace.shared.open(api.keyPage) }
                    .help("Create an API key at \(api.name)")
            }
            .padding(12)
        }
        .task(id: revision) { status = await keychain.status(of: api.keyAccount) { await actions.onResolveCloudKeyStatus(api) } }
    }

    private var deniedMessage: String? {
        status?.source == .denied ? "Pinpoint couldn’t read this key. Save it again." : nil
    }

    private func save(_ newKey: String) {
        Task {
            do {
                try await keychain.change(api.keyAccount) { try await actions.onSaveCloudKey(newKey, api) }
                key = ""
                error = nil
                isChangingKey = false
                if !newKey.isEmpty { onKeySaved() }
            } catch {
                self.error = error.localizedDescription
            }
            revision += 1
        }
    }
}

// MARK: - Web bridge

private struct WebBridgeSettings: View {
    @Binding var settings: PinpointSettings
    @State private var didCopy = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsGroup(title: "Web pages") {
                SettingsRow(title: "Web Bridge (localhost:\(String(settings.webBridgePort)))") {
                    SettingsButton(didCopy ? "Copied" : "Copy Snippet", .ghost, action: copySnippet)
                        .help("Copy the script to add to your web app")
                    Toggle("Web Bridge", isOn: $settings.webBridgeEnabled)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                        .help("Add console errors, failed requests and React component names to pins. Listens on this Mac, only during a session.")
                }
            }
            if let error { InlineError(message: error) }
        }
    }

    private func copySnippet() {
        guard let snippet = WebBridgeSnippet.load(port: settings.webBridgePort) else {
            return error = "The snippet is missing from this build. Copy web/pinpoint-bridge.js from the repository instead."
        }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(snippet, forType: .string)
        error = nil
        didCopy = true
        Task {
            try? await Task.sleep(for: .seconds(2))
            didCopy = false
        }
    }
}

/// `web/pinpoint-bridge.js`, which `build-app.sh` puts in the app's resources.
enum WebBridgeSnippet {
    static func load(
        from url: URL? = Bundle.main.url(forResource: "pinpoint-bridge", withExtension: "js"),
        port: UInt16
    ) -> String? {
        let source = url.flatMap { try? String(contentsOf: $0, encoding: .utf8) }
        return source?.replacingOccurrences(of: "127.0.0.1:\(PinpointSettings().webBridgePort)", with: "127.0.0.1:\(port)")
    }
}

// MARK: - Permissions

private struct PermissionSettings: View {
    @ObservedObject var permissions: PermissionsManager

    var body: some View {
        SettingsGroup(title: "Permissions") {
            row(.screenRecording, permissions.screenRecording, grant: permissions.requestScreenRecording)
            RowDivider()
            row(.accessibility, permissions.accessibility, grant: permissions.openAccessibilitySettings)
            RowDivider()
            row(.microphone, permissions.microphone) { permissions.openSettings(for: .microphone) }
            RowDivider()
            row(.speechRecognition, permissions.speechRecognition) { permissions.openSettings(for: .speechRecognition) }
        }
    }

    private func row(_ permission: Permission, _ status: PermissionStatus, grant: @escaping () -> Void) -> some View {
        SettingsRow(title: permission.label) {
            switch status {
            case .granted: Note("Allowed")
            case .denied: SettingsButton("Grant", action: grant).accessibilityLabel("Grant \(permission.label)")
            case .notDetermined: Note("Asked when first used")
            }
        }
    }
}

// MARK: - Storage

private struct StorageSettings: View {
    private static let pruneDays = 14

    @Binding var settings: PinpointSettings
    let actions: SettingsActions

    @State private var keyframes = 30.0
    @State private var diskUsage: Int?
    @State private var isConfirmingPrune = false
    @State private var isPruning = false
    @State private var result: String?
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsGroup(title: "Storage") {
                SettingsRow(title: "Background screenshots") {
                    Slider(value: $keyframes, in: 10...60) { isEditing in
                        if !isEditing { settings.maxUnpinnedKeyframes = Int(keyframes.rounded()) }
                    }
                    .labelsHidden()
                    .frame(width: 128)
                    Text("\(Int(keyframes.rounded()))")
                        .monospacedDigit()
                        .foregroundStyle(PinpointTheme.inkSecondary)
                        .frame(width: 20, alignment: .trailing)
                }
                .help("How many screenshots a session keeps for the “before” view")
                RowDivider()
                SettingsRow(title: diskUsage.map { "\(PinpointTheme.byteCount($0)) used" } ?? "Measuring…") {
                    SettingsButton("Open Folder", .ghost, action: actions.onOpenDataFolder)
                    SettingsButton("Prune", .destructive) { isConfirmingPrune = true }
                        .disabled(isPruning)
                        .help("Delete sessions older than \(Self.pruneDays) days")
                }
            }
            if let result { Note(result) }
            if let error { InlineError(message: error) }
        }
        .onAppear { keyframes = Double(settings.maxUnpinnedKeyframes) }
        .task { diskUsage = await actions.onMeasureDiskUsage() }
        .confirmationDialog(
            "Delete sessions older than \(Self.pruneDays) days?",
            isPresented: $isConfirmingPrune
        ) {
            Button("Delete", role: .destructive, action: prune)
        } message: {
            Text("Their recordings, transcripts and screenshots are deleted from this Mac. Linear issues are not affected.")
        }
    }

    private func prune() {
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -Self.pruneDays, to: .now) else { return }
        isPruning = true
        Task {
            do {
                let count = try await actions.onPruneSessions(cutoff)
                result = count == 0 ? "No old sessions to delete." : "Deleted \(count) old session\(count == 1 ? "" : "s")."
                error = nil
            } catch {
                result = nil
                self.error = error.localizedDescription
            }
            diskUsage = await actions.onMeasureDiskUsage()
            isPruning = false
        }
    }
}

// MARK: - Linear

private struct LinearSettings: View {
    private static let keyPage = URL(string: "https://linear.app/settings/account/security")!

    @Binding var settings: PinpointSettings
    @Binding var keyStatus: APIKeyStatus?
    let actions: SettingsActions
    @ObservedObject var keychain: KeychainAccounts

    private enum Field { case team, state, label }

    @State private var key = ""
    @State private var teamKey = ""
    @State private var error: String?
    @FocusState private var focus: Field?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SettingsGroup(title: "Linear") {
                SettingsButton("Get Key ↗", .ghost) { NSWorkspace.shared.open(Self.keyPage) }
                    .help("Create a personal API key in Linear")
            } rows: {
                APIKeyRow(
                    placeholder: "lin_api_…",
                    status: keyStatus,
                    isChanging: keychain.isChanging(KeychainHelper.linearAccount),
                    onSave: { key in update { try await actions.onSaveLinearKey(key) } },
                    onClear: { update { try await actions.onClearLinearKey() } },
                    key: $key
                )
                RowDivider()
                SettingsRow(title: "Team key") {
                    TextField("Team key", text: $teamKey, prompt: Text("Auto"))
                        .labelsHidden()
                        .font(.system(size: 12, design: .monospaced))
                        .focused($focus, equals: .team)
                        .onSubmit { teamKey = Self.cleaned(teamKey) }
                        .modifier(FieldChrome(isFocused: focus == .team))
                        .frame(width: 96)
                        .help("The letters before an issue number. Leave empty if your workspace has one team.")
                }
                RowDivider()
                nameRow("Default status", prompt: "Team default (e.g. Triage)", text: $settings.linearDefaultStateName, field: .state)
                    .help("The status new issues start in. Ignored if your team has no status with this name.")
                RowDivider()
                nameRow("Default label", prompt: "Optional (e.g. pinpoint)", text: $settings.linearDefaultLabelName, field: .label)
                    .help("Added to every new issue. Ignored if Linear has no label with this name.")
                RowDivider()
                SettingsRow(title: "Group highlights into one issue") {
                    Toggle("Group highlights into one issue", isOn: $settings.groupLinearIssues)
                        .toggleStyle(.switch)
                        .controlSize(.small)
                        .labelsHidden()
                }
            }
            if let message = error ?? deniedMessage { InlineError(message: message) }
        }
        .onAppear { teamKey = settings.linearTeamKey }
        // Saved while typing, so closing the window right after loses nothing.
        .onChange(of: teamKey) { _, key in settings.linearTeamKey = Self.cleaned(key) }
        .onChange(of: focus) { old, _ in if old == .team { teamKey = Self.cleaned(teamKey) } }
    }

    private func nameRow(_ title: String, prompt: String, text: Binding<String>, field: Field) -> some View {
        SettingsRow(title: title) {
            TextField(title, text: text, prompt: Text(prompt))
                .labelsHidden()
                .font(.system(size: 12))
                .focused($focus, equals: field)
                .modifier(FieldChrome(isFocused: focus == field))
                .frame(width: 208)
        }
    }

    private var deniedMessage: String? {
        keyStatus?.source == .denied ? PinpointError.linearAPIKeyDenied.errorDescription : nil
    }

    private func update(_ change: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await keychain.change(KeychainHelper.linearAccount, change)
                key = ""
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            keyStatus = await keychain.status(of: KeychainHelper.linearAccount, actions.onResolveKeyStatus)
        }
    }

    private static func cleaned(_ teamKey: String) -> String {
        teamKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
    }
}
