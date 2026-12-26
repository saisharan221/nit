import AppKit
import ApplicationServices
import AVFoundation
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

/// Reads permission state without ever prompting. Only `requestScreenRecording()` and
/// `openAccessibilitySettings()` can show system UI, so call them from explicit user actions.
@MainActor
public final class PermissionsManager: ObservableObject {
    @Published public private(set) var screenRecording = PermissionStatus.denied
    @Published public private(set) var accessibility = PermissionStatus.denied
    @Published public private(set) var microphone = PermissionStatus.notDetermined
    @Published public private(set) var speechRecognition = PermissionStatus.notDetermined

    public init() {
        refresh()
    }

    /// Call when the menubar popover opens or the app becomes active. Don't poll.
    public func refresh() {
        screenRecording = CGPreflightScreenCaptureAccess() ? .granted : .denied
        accessibility = AXIsProcessTrusted() ? .granted : .denied
        microphone = switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
        speechRecognition = switch SFSpeechRecognizer.authorizationStatus() {
        case .authorized: .granted
        case .notDetermined: .notDetermined
        default: .denied
        }
    }

    public func requestScreenRecording() {
        if !CGRequestScreenCaptureAccess() { openSettings(for: .screenRecording) }
        refresh()
    }

    public func openAccessibilitySettings() {
        // The prompt option is what adds Pinpoint to the Accessibility list, so there is a row to switch on.
        // Literal key: the `kAXTrustedCheckOptionPrompt` global isn't concurrency-safe in Swift 6.
        _ = AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
        openSettings(for: .accessibility)
        refresh()
    }

    public func openSettings(for permission: Permission) {
        NSWorkspace.shared.open(permission.settingsURL)
    }
}
