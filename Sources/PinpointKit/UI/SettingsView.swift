import AppKit
import SwiftUI

/// Everything Settings asks its host to do. Thrown errors are shown next to the control that caused them.
public struct SettingsActions {
    public var onSaveSettings: @MainActor (PinpointSettings) throws -> Void
    public var onSaveLinearKey: @MainActor (String) async throws -> Void
    public var onClearLinearKey: @MainActor () async throws -> Void
    public var onResolveKeySource: @MainActor () async -> KeySource
    public var onDetectDopplerKey: @MainActor () async -> KeySource
    public var onMeasureDiskUsage: @MainActor () async -> Int
    public var onPruneSessions: @MainActor (_ cutoff: Date) async throws -> Int
    public var onOpenDataFolder: @MainActor () -> Void

    /// - Parameters:
    ///   - onSaveSettings: Called on every change; also apply `maxUnpinnedKeyframes` to the live `SessionStore`.
    ///   - onResolveKeySource: Keychain and environment only; return `.none` when no key is found.
    ///   - onDetectDopplerKey: Like `onResolveKeySource`, then Doppler. Only on the user's request: it can take seconds.
    ///   - onPruneSessions: Returns how many sessions were deleted.
    public init(
        onSaveSettings: @escaping @MainActor (PinpointSettings) throws -> Void,
        onSaveLinearKey: @escaping @MainActor (String) async throws -> Void,
        onClearLinearKey: @escaping @MainActor () async throws -> Void,
        onResolveKeySource: @escaping @MainActor () async -> KeySource,
        onDetectDopplerKey: @escaping @MainActor () async -> KeySource,
        onMeasureDiskUsage: @escaping @MainActor () async -> Int,
        onPruneSessions: @escaping @MainActor (_ cutoff: Date) async throws -> Int,
        onOpenDataFolder: @escaping @MainActor () -> Void
    ) {
        self.onSaveSettings = onSaveSettings
        self.onSaveLinearKey = onSaveLinearKey
        self.onClearLinearKey = onClearLinearKey
        self.onResolveKeySource = onResolveKeySource
        self.onDetectDopplerKey = onDetectDopplerKey
        self.onMeasureDiskUsage = onMeasureDiskUsage
        self.onPruneSessions = onPruneSessions
        self.onOpenDataFolder = onOpenDataFolder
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
        voiceModel: WhisperModelManager? = nil,
        actions: SettingsActions
    ) {
        permissions.refresh()
        if window == nil {
            let window = EditableWindow(
                contentRect: NSRect(x: 0, y: 0, width: 480, height: 460),
                styleMask: [.titled, .closable, .resizable],
                backing: .buffered,
                defer: false
            )
            window.title = "Pinpoint Settings"
            window.contentMinSize = NSSize(width: 480, height: 420)
            window.contentMaxSize = NSSize(width: 480, height: 900)
            window.isReleasedWhenClosed = false
            window.delegate = self
            let host = NSHostingView(rootView: SettingsView(
                settings: settings,
                permissions: permissions,
                voiceModel: voiceModel,
                actions: actions
            ))
            host.sizingOptions = []
            window.contentView = host
            window.center()
            self.window = window
        }
        window?.makeKeyAndOrderFront(nil)
        NSApp.activate()
    }

    public func close() { window?.close() }

    public func windowWillClose(_ notification: Notification) {
        window?.contentView = nil
        window?.delegate = nil
        window = nil
    }
}

public struct SettingsView: View {
    @State private var settings: PinpointSettings
    @ObservedObject private var permissions: PermissionsManager
    private let voiceModel: WhisperModelManager?
    private let actions: SettingsActions
    @State private var saveError: String?

    public init(
        settings: PinpointSettings,
        permissions: PermissionsManager,
        voiceModel: WhisperModelManager? = nil,
        actions: SettingsActions
    ) {
        _settings = State(initialValue: settings)
        self.permissions = permissions
        self.voiceModel = voiceModel
        self.actions = actions
    }

    public var body: some View {
        Form {
            VoiceSection(settings: $settings, model: voiceModel)
            LinearSection(settings: $settings, actions: actions)
            T3Section()
            StorageSection(settings: $settings, actions: actions)
            ShortcutsSection()
            PermissionStatusSection(permissions: permissions)
        }
        .formStyle(.grouped)
        .safeAreaInset(edge: .bottom, spacing: 0) {
            if let saveError {
                InlineError(message: saveError)
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.bar)
            }
        }
        .onChange(of: settings) { _, settings in
            do {
                try actions.onSaveSettings(settings)
                saveError = nil
            } catch {
                saveError = error.localizedDescription
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            permissions.refresh()
        }
    }
}

private struct InlineError: View {
    let message: String

    var body: some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .font(.system(size: 11))
            .foregroundStyle(PinpointTheme.warning)
            .fixedSize(horizontal: false, vertical: true)
    }
}

// MARK: - Voice

private struct VoiceSection: View {
    @Binding var settings: PinpointSettings
    let model: WhisperModelManager?

    var body: some View {
        Section {
            Toggle("Listen as soon as you press ⌘⇧P", isOn: $settings.autoListenOnPin)
            if let model {
                Picker("Local Whisper model", selection: $settings.whisperModel) {
                    ForEach(WhisperModelVariant.allCases, id: \.self) { variant in
                        Text("\(variant.label) · \(variant.approximateSize)").tag(variant)
                    }
                }
                WhisperModelRow(model: model)
            }
        } header: {
            Text("Voice")
        } footer: {
            Text("Dictation runs on this Mac. Until the model is ready, Apple’s on-device recognizer stands in.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }
}

private struct WhisperModelRow: View {
    @ObservedObject var model: WhisperModelManager

    var body: some View {
        LabeledContent("Model") {
            HStack(spacing: 10) {
                switch model.status {
                case .notDownloaded:
                    Text("Not downloaded").foregroundStyle(.secondary)
                    Button("Download Model", action: model.download)
                case .downloading(let fraction):
                    ProgressView(value: fraction).frame(width: 90)
                    Text("Downloading \(Int(fraction * 100))%…")
                        .monospacedDigit()
                        .foregroundStyle(.secondary)
                case .loading:
                    ProgressView().controlSize(.small)
                    Text("Preparing…").foregroundStyle(.secondary)
                case .ready:
                    Label("Ready · \(model.variant.approximateSize)", systemImage: "checkmark.circle.fill")
                        .foregroundStyle(PinpointTheme.success)
                    Button("Remove Model", action: model.remove)
                case .failed(let message):
                    Text(message)
                        .foregroundStyle(PinpointTheme.warning)
                        .lineLimit(2)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Try Again", action: model.download)
                }
            }
            .font(.system(size: 12))
        }
    }
}

// MARK: - Linear

private struct LinearSection: View {
    @Binding var settings: PinpointSettings
    let actions: SettingsActions

    @State private var key = ""
    @State private var teamKey = ""
    @State private var source: KeySource?
    @State private var error: String?
    @FocusState private var isTeamKeyFocused: Bool

    private var trimmedKey: String { key.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        Section("Linear") {
            LabeledContent("API key") {
                KeySourceBadge(source: source)
            }
            HStack(spacing: 8) {
                SecureField("API key", text: $key, prompt: Text("lin_api_…"))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .onSubmit(save)
                Button("Save", action: save).disabled(trimmedKey.isEmpty)
                Button("Clear", action: clear)
                    .disabled(source != .keychain)
                    .help("Remove the key saved in Keychain")
            }
            if let error { InlineError(message: error) }
            if source == KeySource.none || source == .keychainDenied {
                HStack {
                    Spacer()
                    Button("Detect via Doppler", action: detectDoppler)
                        .help("Run `doppler secrets get LINEAR_API_KEY` once to find a key")
                }
            }

            LabeledContent("Team key") {
                TextField("Team key", text: $teamKey, prompt: Text(PinpointSettings().linearTeamKey))
                    .labelsHidden()
                    .textFieldStyle(.roundedBorder)
                    .fontDesign(.monospaced)
                    .frame(width: 80)
                    .focused($isTeamKeyFocused)
                    .onSubmit(commitTeamKey)
                    .onChange(of: isTeamKeyFocused) { _, focused in if !focused { commitTeamKey() } }
            }
            Toggle("Group all pins into one issue by default", isOn: $settings.groupLinearIssues)
        }
        .onAppear { teamKey = settings.linearTeamKey }
        .onDisappear(perform: commitTeamKey)
        .task { source = await actions.onResolveKeySource() }
    }

    private func save() {
        guard !trimmedKey.isEmpty else { return }
        let newKey = trimmedKey
        update { try await actions.onSaveLinearKey(newKey) }
    }

    private func clear() {
        update { try await actions.onClearLinearKey() }
    }

    private func detectDoppler() {
        source = nil
        Task { source = await actions.onDetectDopplerKey() }
    }

    private func update(_ change: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await change()
                key = ""
                error = nil
            } catch {
                self.error = error.localizedDescription
            }
            source = await actions.onResolveKeySource()
        }
    }

    private func commitTeamKey() {
        let cleaned = teamKey.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        teamKey = cleaned.isEmpty ? PinpointSettings().linearTeamKey : cleaned
        settings.linearTeamKey = teamKey
    }
}

private struct KeySourceBadge: View {
    let source: KeySource?

    var body: some View {
        if let source {
            let tone = source == .none || source == .keychainDenied ? PinpointTheme.warning : PinpointTheme.success
            Text(label(source))
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tone)
                .padding(.horizontal, 8)
                .frame(height: 20)
                .background(tone.opacity(0.11), in: .capsule)
                .overlay {
                    Capsule().strokeBorder(tone.opacity(0.22), lineWidth: 0.75)
                }
        } else {
            ProgressView().controlSize(.small)
        }
    }

    private func label(_ source: KeySource) -> String {
        switch source {
        case .keychain: "Keychain"
        case .environment: "Env Var"
        case .doppler: "Doppler"
        case .keychainDenied: "Keychain access denied"
        case .none: "Not configured"
        }
    }
}

// MARK: - T3 Code

private struct T3Section: View {
    @State private var didCopy = false

    private var executable: String {
        Bundle.main.executablePath ?? "/Applications/Pinpoint.app/Contents/MacOS/Pinpoint"
    }

    var body: some View {
        Section {
            LabeledContent("Command") {
                Text("\(executable) --mcp")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .multilineTextAlignment(.trailing)
            }
            HStack {
                Spacer()
                Button(didCopy ? "Copied" : "Copy MCP Config", systemImage: didCopy ? "checkmark" : "doc.on.doc", action: copy)
            }
        } header: {
            Text("T3 Code")
        } footer: {
            Text("Paste the config into T3 Code’s MCP servers to let agents read your sessions.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
        }
    }

    private func copy() {
        let config = ["mcpServers": ["pinpoint": MCPServerConfig(command: executable, args: ["--mcp"])]]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let json = try? encoder.encode(config) else { return }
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

// MARK: - Storage

private struct StorageSection: View {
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
        Section("Capture & storage") {
            LabeledContent("Background screenshots kept") {
                HStack(spacing: 10) {
                    Slider(value: $keyframes, in: 10...60, step: 5) { isEditing in
                        if !isEditing { settings.maxUnpinnedKeyframes = Int(keyframes) }
                    }
                    .labelsHidden()
                    .frame(width: 150)
                    Text("\(Int(keyframes))")
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                        .frame(width: 24, alignment: .trailing)
                }
            }
            LabeledContent("Used in ~/.pinpoint") {
                if let diskUsage {
                    Text(PinpointTheme.byteCount(diskUsage))
                        .font(.system(size: 12).monospacedDigit())
                        .foregroundStyle(.secondary)
                } else {
                    ProgressView().controlSize(.small)
                }
            }
            HStack {
                Button("Prune Sessions Older Than \(Self.pruneDays) Days…") { isConfirmingPrune = true }
                    .disabled(isPruning)
                Spacer()
                Button("Open Data Folder", action: actions.onOpenDataFolder)
            }
            if let result { Text(result).font(.system(size: 11)).foregroundStyle(.secondary) }
            if let error { InlineError(message: error) }
        }
        .onAppear { keyframes = Double(settings.maxUnpinnedKeyframes) }
        .task { diskUsage = await actions.onMeasureDiskUsage() }
        .confirmationDialog(
            "Delete sessions older than \(Self.pruneDays) days?",
            isPresented: $isConfirmingPrune
        ) {
            Button("Delete Old Sessions", role: .destructive, action: prune)
        } message: {
            Text("Their pins and screenshots are deleted from this Mac. Linear issues are not affected.")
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

// MARK: - Shortcuts and permissions

private struct ShortcutsSection: View {
    var body: some View {
        Section("Shortcuts") {
            LabeledContent("Start or end a session") { KeycapPill("⌘⇧R") }
            LabeledContent("Pin an issue, during a session") { KeycapPill("⌘⇧P") }
            LabeledContent("End and review, during a session") { KeycapPill("⌘⇧E") }
        }
    }
}

private struct PermissionStatusSection: View {
    @ObservedObject var permissions: PermissionsManager

    var body: some View {
        Section("Permissions") {
            row(.screenRecording, permissions.screenRecording, grant: permissions.requestScreenRecording)
            row(.accessibility, permissions.accessibility, grant: permissions.openAccessibilitySettings)
            row(.microphone, permissions.microphone) { permissions.openSettings(for: .microphone) }
            row(.speechRecognition, permissions.speechRecognition) { permissions.openSettings(for: .speechRecognition) }
        }
    }

    private func row(_ permission: Permission, _ status: PermissionStatus, grant: @escaping () -> Void) -> some View {
        LabeledContent(permission.label) {
            switch status {
            case .granted:
                Label("Granted", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 12))
                    .foregroundStyle(PinpointTheme.success)
            case .denied:
                Button("Grant", action: grant).accessibilityLabel("Grant \(permission.label)")
            case .notDetermined:
                Text("Asked on first dictation")
                    .font(.system(size: 12))
                    .foregroundStyle(.secondary)
            }
        }
    }
}
