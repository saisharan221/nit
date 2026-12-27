import Combine
import CoreGraphics
import Foundation

/// An already-encoded keyframe plus the context it was taken in. Deliberately holds no bitmap:
/// encode and release `CGImage`s before constructing one.
public struct CapturedFrame: Sendable {
    public let jpegData: Data
    public let capturedAt: Date
    public let appName: String
    public let url: String?

    public init(jpegData: Data, capturedAt: Date = Date(), appName: String, url: String? = nil) {
        self.jpegData = jpegData
        self.capturedAt = capturedAt
        self.appName = appName
        self.url = url
    }
}

public protocol ScreenCapturing: Sendable {
    /// Full-resolution frame of the active display. The caller must drop it when the overlay closes.
    func captureFreezeFrame() async throws -> CGImage
    /// Downscaled JPEG, encoded off the main thread.
    func captureKeyframeData(maxWidth: Int, quality: Double) async throws -> Data
    /// CPU-bound; call off the main actor. Boxes are numbered in order. `croppedPNG` is nil when there are none.
    func renderPinAssets(
        from image: CGImage,
        selectionRects: [NormalizedRect]
    ) throws -> (annotatedPNG: Data, croppedPNG: Data?)
}

extension ScreenCapturing {
    public func renderPinAssets(
        from image: CGImage,
        selectionRect: NormalizedRect?
    ) throws -> (annotatedPNG: Data, croppedPNG: Data?) {
        try renderPinAssets(from: image, selectionRects: [selectionRect].compactMap(\.self))
    }
}

/// Main-actor bound because `NSEvent` monitors and `NSWorkspace` notifications deliver there.
@MainActor
public protocol EventTracking: AnyObject {
    /// Fires on clicks, app switches and navigations. Drives throttled keyframe capture.
    var onSignificantAction: (@Sendable (ActionEvent) -> Void)? { get set }
    func start()
    func stop()
    /// Oldest first, at most `limit` of the most recent events.
    func snapshotRecentEvents(limit: Int) -> [ActionEvent]
    /// Frontmost app context, with `url` already redacted.
    func currentContext() async -> (appName: String, windowTitle: String?, url: String?)
}

/// `ObservableObject` so views can take `@ObservedObject var voice: Voice` with `Voice: VoiceTranscribing`.
@MainActor
public protocol VoiceTranscribing: ObservableObject {
    var isRecording: Bool { get }
    /// True while live narration runs from the HUD, which outlives any single pin.
    var isContinuous: Bool { get }
    /// Everything heard since recording started or `clearTranscript()`.
    var transcript: String { get }
    var errorMessage: String? { get }
    /// The live microphone level for waveforms, updated about 30 times a second while recording.
    var levelMeter: AudioLevelMeter { get }
    /// The local Whisper model, when this transcriber can use one.
    var localModel: WhisperModelManager? { get }
    /// Returns a token naming this recording, or the one already running.
    @discardableResult func start() async throws -> UUID
    /// Stops the recording `token` names; nil stops whatever is recording. A stale token does nothing, so closing
    /// one pin can never cut off a newer recording.
    func stop(token: UUID?)
    /// Brings `transcript` up to what was just said, waiting a moment at most. Recording carries on.
    func finishPendingSpeech() async
    /// Only what was said in the last `seconds`.
    func recentTranscript(within seconds: TimeInterval) -> String
    /// Forgets what was heard so far without interrupting recording. Words still being decoded carry over, for a
    /// pin that continues narration.
    func clearTranscript()
    /// Forgets everything heard so far, including words still being decoded, so speech from a closed or cancelled
    /// pin can never reach the next one. Recording carries on.
    func discardTranscript()
}

extension VoiceTranscribing {
    /// Stops whatever is recording, e.g. when the user turns dictation off.
    public func stop() { stop(token: nil) }
}

public struct LinearIssueResult: Codable, Equatable, Sendable {
    public let id: String
    public let identifier: String
    public let url: String
    public let title: String

    public init(id: String, identifier: String, url: String, title: String) {
        self.id = id
        self.identifier = identifier
        self.url = url
        self.title = title
    }
}

/// One step of a Linear ship that must be saved immediately, so a failure later in the same ship can't lose it.
public enum LinearShipEvent: Equatable, Sendable {
    case uploaded(relativePath: String, assetURL: String)
    /// About to call `issueCreate` for `pinIDs`; the key is in the description so a retry can find the issue.
    case submitting(pinIDs: [PinItem.ID], key: String, grouped: Bool)
    case created(pinIDs: [PinItem.ID], issue: LinearIssueResult)
}

public protocol LinearShipping: Sendable {
    /// Ships pins where `isSelectedForExport` is true. Returns one result per selected pin in pin order,
    /// or exactly one result when `grouped`. Screenshots already in a pin's `uploadedAssetURLs` are reused.
    /// `onProgress` runs after every upload and every created issue; persist what it reports before returning.
    func shipSession(
        _ session: QASession,
        directory: URL,
        apiKey: String,
        teamKey: String,
        grouped: Bool,
        onProgress: @escaping @Sendable (LinearShipEvent) async throws -> Void
    ) async throws -> [LinearIssueResult]
}

public enum PinpointError: LocalizedError, Equatable, Sendable {
    case permissionDenied(Permission)
    case captureFailed(String)
    case voiceUnavailable(String)
    case storageFailed(String)
    case webBridgeFailed(port: UInt16, reason: String)
    case sessionNotFound(String)
    case linearAPIKeyMissing
    case linearAPIKeyDenied
    case linearTeamNotFound(String)
    /// No team key is set and the workspace doesn't have exactly one team. Carries the keys it does have.
    case linearTeamKeyRequired([String])
    case linearRequestFailed(String)
    /// Carries the shortcuts macOS refused, for display.
    case shortcutsTaken([String])

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let permission):
            "Pinpoint needs \(permission.label) permission. Enable it in System Settings → Privacy & Security."
        case .captureFailed(let reason): "Couldn't capture the screen: \(reason)"
        case .voiceUnavailable(let reason): "Dictation is unavailable: \(reason)"
        case .storageFailed(let reason): "Couldn't save or read session files: \(reason)"
        case .webBridgeFailed(let port, let reason): "Web Bridge couldn't listen on port \(port): \(reason)"
        case .sessionNotFound(let id): "No session found for “\(id)”."
        case .linearAPIKeyMissing: "Add a Linear API key in Settings first."
        case .linearAPIKeyDenied:
            "macOS denied access to the Linear key in Keychain. Allow access, or save it again in Settings."
        case .linearTeamNotFound(let key): "No Linear team with key “\(key)”."
        case .linearTeamKeyRequired(let keys):
            keys.isEmpty
                ? "This Linear key can’t see any team. Enter your team key in Settings."
                : "Your Linear workspace has several teams. Enter a team key in Settings: \(keys.prefix(5).joined(separator: ", "))."
        case .linearRequestFailed(let reason): "Linear request failed: \(reason)"
        case .shortcutsTaken(let shortcuts):
            "Another app is using \(shortcuts.joined(separator: " and ")). Choose a different shortcut in Settings."
        }
    }
}
