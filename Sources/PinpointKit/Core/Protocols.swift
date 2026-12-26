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
    func start() async throws
    func stop()
    /// Only what was said in the last `seconds`.
    func recentTranscript(within seconds: TimeInterval) -> String
    /// Forgets what was heard so far without interrupting recording.
    func clearTranscript()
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

public protocol LinearShipping: Sendable {
    /// Ships pins where `isSelectedForExport` is true. Returns one result per selected pin in pin order,
    /// or exactly one result when `grouped`.
    func shipSession(
        _ session: QASession,
        directory: URL,
        apiKey: String,
        teamKey: String,
        grouped: Bool
    ) async throws -> [LinearIssueResult]
}

public enum PinpointError: LocalizedError, Equatable, Sendable {
    case permissionDenied(Permission)
    case captureFailed(String)
    case voiceUnavailable(String)
    case storageFailed(String)
    case sessionNotFound(String)
    case linearAPIKeyMissing
    case linearTeamNotFound(String)
    case linearRequestFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let permission):
            "Pinpoint needs \(permission.label) permission. Enable it in System Settings → Privacy & Security."
        case .captureFailed(let reason): "Couldn't capture the screen: \(reason)"
        case .voiceUnavailable(let reason): "Dictation is unavailable: \(reason)"
        case .storageFailed(let reason): "Couldn't save or read session files: \(reason)"
        case .sessionNotFound(let id): "No session found for “\(id)”."
        case .linearAPIKeyMissing: "Add a Linear API key in Settings first."
        case .linearTeamNotFound(let key): "No Linear team with key “\(key)”."
        case .linearRequestFailed(let reason): "Linear request failed: \(reason)"
        }
    }
}
