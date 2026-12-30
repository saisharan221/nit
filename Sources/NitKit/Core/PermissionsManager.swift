import AppKit
import ApplicationServices
import AVFoundation
import ScreenCaptureKit
import Speech

public enum Permission: String, CaseIterable, Sendable {
    case screenRecording, accessibility, microphone, speechRecognition

    public var label: String {
        switch self {
        case .screenRecording: "Screen Recording"
        case .accessibility: "Accessibility"
        case .microphone: "Microphone"
        case .speechRecognition: "Speech Recognition"
        }
    }

    var settingsURL: URL {
        let pane = switch self {
        case .screenRecording: "Privacy_ScreenCapture"
        case .accessibility: "Privacy_Accessibility"
        case .microphone: "Privacy_Microphone"
        case .speechRecognition: "Privacy_SpeechRecognition"
        }
        return URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!
    }
}

public enum PermissionStatus: Sendable {
    case granted
    /// macOS doesn't say whether Screen Recording or Accessibility was refused or never asked; both report this.
    case denied
    case notDetermined
}

/// Reads permission state without ever prompting. Only the `request…` and `open…` methods can show system UI, so call
/// them from explicit user actions.
@MainActor
public final class PermissionsManager: ObservableObject {
    @Published public private(set) var screenRecording = PermissionStatus.denied
    @Published public private(set) var accessibility = PermissionStatus.denied
    @Published public private(set) var microphone = PermissionStatus.notDetermined
    @Published public private(set) var speechRecognition = PermissionStatus.notDetermined

    private let hasScreenRecording: () -> Bool
    private let hasAccessibility: () -> Bool

    public convenience init() {
        self.init(hasScreenRecording: CGPreflightScreenCaptureAccess, hasAccessibility: AXIsProcessTrusted)
    }

    init(hasScreenRecording: @escaping () -> Bool, hasAccessibility: @escaping () -> Bool) {
        self.hasScreenRecording = hasScreenRecording
        self.hasAccessibility = hasAccessibility
        refresh()
    }

    /// Everything dictation can need, as one answer.
    public var voice: PermissionStatus {
        let both = [microphone, speechRecognition]
        return both.contains(.denied) ? .denied : both.contains(.notDetermined) ? .notDetermined : .granted
    }

    /// Call when the menubar popover opens or the app becomes active. Poll only while the user is granting permissions.
    public func refresh() {
        update(\.screenRecording, to: hasScreenRecording() ? .granted : .denied)
        update(\.accessibility, to: hasAccessibility() ? .granted : .denied)
        let microphone: PermissionStatus = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
        update(\.microphone, to: microphone)
        let speechRecognition: PermissionStatus = switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
        update(\.speechRecognition, to: speechRecognition)
    }

    /// Publishing a status that didn't change would still redraw every view that shows one.
    private func update(_ status: ReferenceWritableKeyPath<PermissionsManager, PermissionStatus>, to new: PermissionStatus) {
        if self[keyPath: status] != new { self[keyPath: status] = new }
    }

    public func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() {
            // A ScreenCaptureKit request is what reliably adds Renn to the Screen Recording list.
            Task.detached { _ = try? await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true) }
            // Give macOS a moment to add the row before the pane opens.
            Task {
                try? await Task.sleep(for: .milliseconds(200))
                openSettings(for: .screenRecording)
            }
        }
        refresh()
    }

    /// macOS asks for each only once. After a refusal, only System Settings can change it.
    public func requestVoice() async {
        refresh()
        if microphone == .denied { return openSettings(for: .microphone) }
        if speechRecognition == .denied { return openSettings(for: .speechRecognition) }
        NSApp.activate(ignoringOtherApps: true)
        // One at a time, and refusing the first doesn't skip the second. The outcome is read below.
        try? await VoicePermissions.requestMicrophone()
        try? await VoicePermissions.requestSpeechRecognition()
        refresh()
    }

    public func openAccessibilitySettings() {
        // A menubar app that isn't active can have its prompt silently dropped.
        NSApp.activate(ignoringOtherApps: true)
        // The prompt option is what adds Renn to the Accessibility list, so there is a row to switch on.
        // Literal key: the `kAXTrustedCheckOptionPrompt` global isn't concurrency-safe in Swift 6.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        openSettings(for: .accessibility)
        refresh()
    }

    public func openSettings(for permission: Permission) {
        NSWorkspace.shared.open(permission.settingsURL)
    }
}
