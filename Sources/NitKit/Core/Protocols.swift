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
    /// CPU-bound; call off the main actor. Boxes are numbered in order, then the note's marker. `croppedJPEG` is nil when
    /// nothing was drawn.
    func renderPinAssets(
        from image: CGImage,
        selectionRects: [NormalizedRect],
        sketchStrokes: [SketchStroke],
        arrows: [ArrowAnnotation],
        noteAnchor: NormalizedPoint?
    ) throws -> (annotatedJPEG: Data, croppedJPEG: Data?)
}

extension ScreenCapturing {
    public func renderPinAssets(
        from image: CGImage,
        selectionRects: [NormalizedRect],
        sketchStrokes: [SketchStroke],
        arrows: [ArrowAnnotation]
    ) throws -> (annotatedJPEG: Data, croppedJPEG: Data?) {
        try renderPinAssets(
            from: image, selectionRects: selectionRects, sketchStrokes: sketchStrokes, arrows: arrows, noteAnchor: nil
        )
    }

    public func renderPinAssets(
        from image: CGImage,
        selectionRects: [NormalizedRect]
    ) throws -> (annotatedJPEG: Data, croppedJPEG: Data?) {
        try renderPinAssets(from: image, selectionRects: selectionRects, sketchStrokes: [], arrows: [])
    }

    public func renderPinAssets(
        from image: CGImage,
        selectionRect: NormalizedRect?
    ) throws -> (annotatedJPEG: Data, croppedJPEG: Data?) {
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

/// `ObservableObject` so views can take `@ObservedObject var voice: Voice` with `Voice: VoiceRecording`.
@MainActor
public protocol VoiceRecording: ObservableObject {
    var isRecording: Bool { get }
    /// True while live narration runs from the HUD, which outlives any single pin.
    var isContinuous: Bool { get }
    var errorMessage: String? { get }
    /// The live microphone level for waveforms, updated at most 10 times a second while recording.
    var levelMeter: AudioLevelMeter { get }
    /// Returns a token naming this recording, or the one already running.
    /// - Parameter continuous: Live narration, which outlives any single pin.
    @discardableResult func start(continuous: Bool) async throws -> UUID
    /// Stops the recording `token` names; nil stops whatever is recording. A stale token does nothing, so closing
    /// one pin can never cut off a newer recording.
    func stop(token: UUID?)
}

extension VoiceRecording {
    /// Stops whatever is recording, e.g. when the user turns the microphone off.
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
    /// About to call `issueCreate` for `pinIDs`, or for the walkthrough itself when empty; the key is in the description so a retry can find the issue.
    case submitting(pinIDs: [PinItem.ID], key: String, grouped: Bool, includesWalkthrough: Bool = false)
    case created(pinIDs: [PinItem.ID], issue: LinearIssueResult)
    /// What an older version didn't save about an issue it filed, read back from Linear.
    case identified(pinIDs: [PinItem.ID], issueID: String, includesWalkthrough: Bool)
    /// Only from GitHub: the context comment of the issue of `pinIDs`, or of the walkthrough when empty.
    case commented(pinIDs: [PinItem.ID], commentID: Int)
}

public protocol LinearShipping: Sendable {
    /// Ships pins where `isSelectedForExport` is true. Returns one result per selected pin in pin order,
    /// or exactly one result when `grouped`, or when there are no pins and the walkthrough itself is shipped.
    /// Files already uploaded are reused.
    /// New issues get the team's status named `defaultStateName` and the label named `defaultLabelName`, in any case. A
    /// name that is empty or not found is left out rather than stopping the ship.
    /// `onProgress` runs after every upload and every created issue; persist what it reports before returning.
    func shipSession(
        _ session: QASession,
        directory: URL,
        apiKey: String,
        teamKey: String,
        grouped: Bool,
        defaultStateName: String,
        defaultLabelName: String,
        onProgress: @escaping @Sendable (LinearShipEvent) async throws -> Void
    ) async throws -> [LinearIssueResult]

    /// Rewrites issues that were already filed so they say what the session says now, context comment included.
    /// Each issue keeps to the highlights it was filed for that are still checked. The session's summary, narration and
    /// recording go only into one that was filed with them and covers every highlight. An issue that doesn't carry this
    /// session's marker is never written to. Files already uploaded are reused, and `onProgress` reports the others.
    /// - Parameter pinIDs: Updates only the issues of these pins. Nil updates every issue, or that of the walkthrough.
    /// - Returns: The updated issues. If any fails, or keeps an outdated comment, the rest are still updated, and the
    ///   error names both.
    func updateShippedIssues(
        in session: QASession,
        pinIDs: [PinItem.ID]?,
        directory: URL,
        apiKey: String,
        onProgress: @escaping @Sendable (LinearShipEvent) async throws -> Void
    ) async throws -> [LinearIssueResult]
}

public enum NitError: LocalizedError, Equatable, Sendable {
    case permissionDenied(Permission)
    case captureFailed(String)
    case voiceUnavailable(String)
    /// Carries the whole explanation. Never what the server answered, which may repeat part of the API key.
    case transcriptionFailed(String)
    /// The same for a service that writes tickets.
    case writingFailed(String)
    case storageFailed(String)
    /// Carries the whole explanation.
    case noteRejected(String)
    /// Nothing could be looked up, which is not the same as finding nothing.
    case memoryUnavailable(String)
    /// Carries the whole explanation, without the key.
    case credentialsFailed(String)
    /// A recording of the user's voice that should be gone is still in this folder.
    case audioNotDeleted(String)
    case webBridgeFailed(port: UInt16, reason: String)
    case sessionNotFound(String)
    case linearAPIKeyMissing
    case linearAPIKeyDenied
    case linearTeamNotFound(String)
    /// No team key is set and the workspace doesn't have exactly one team. Carries the keys it does have.
    case linearTeamKeyRequired([String])
    case linearRequestFailed(String)
    /// Carries the identifiers of the issues that failed and of those that didn't, and the first reason.
    case linearUpdateFailed([String], updated: [String], reason: String)
    /// Every issue in `updated` was, except that these still have an outdated context comment.
    case linearCommentsOutdated([String], updated: [String], reason: String)
    case githubNotConnected
    case githubTokenDenied
    case githubRepoInvalid
    /// The status is 0 when GitHub never answered.
    case githubRequestFailed(String, status: Int = 0)
    /// Carries the issues that were filed, and what went wrong with the rest or with their comments.
    case githubShipIncomplete([String], reason: String)
    /// Carries the whole explanation.
    case nothingToExport(String)
    /// Carries the shortcuts macOS refused, for display.
    case shortcutsTaken([String])

    public var errorDescription: String? {
        switch self {
        case .permissionDenied(let permission):
            "Renn needs \(permission.label) permission. Enable it in System Settings → Privacy & Security."
        case .captureFailed(let reason): "Couldn't capture the screen: \(reason)"
        case .voiceUnavailable(let reason): "Dictation is unavailable: \(reason)"
        case .transcriptionFailed(let reason), .writingFailed(let reason), .credentialsFailed(let reason),
             .noteRejected(let reason): reason
        case .audioNotDeleted(let folder):
            "A recording of your voice couldn't be deleted. Renn tries again when it next opens, or delete it yourself in \(folder)"
        case .memoryUnavailable(let reason): "Renn’s memory is unavailable, so nothing was looked up. Try again in a moment. (\(reason))"
        case .storageFailed(let reason): "Couldn't save or read session files: \(reason)"
        case .webBridgeFailed(let port, let reason): "Web Bridge couldn't listen on port \(port): \(reason)"
        case .sessionNotFound(let id): "No session found for “\(id)”."
        case .linearAPIKeyMissing: "Add a Linear API key in Settings first."
        case .linearAPIKeyDenied:
            "Renn couldn’t read your saved Linear key. Save it again in Settings."
        case .linearTeamNotFound(let key): "No Linear team with key “\(key)”."
        case .linearTeamKeyRequired(let keys):
            keys.isEmpty
                ? "This Linear key can’t see any team. Enter your team key in Settings."
                : "Your Linear workspace has several teams. Enter a team key in Settings: \(keys.prefix(5).joined(separator: ", "))."
        case .linearRequestFailed(let reason): "Linear request failed: \(reason)"
        case .linearUpdateFailed(let failed, let updated, let reason):
            "Couldn’t update \(failed.joined(separator: ", ")): \(reason)"
                + (updated.isEmpty ? "" : " Updated \(updated.joined(separator: ", ")).")
        case .linearCommentsOutdated(let outdated, let updated, let reason):
            "Updated \(updated.joined(separator: ", ")), but couldn’t update "
                + (updated.count == 1 ? "its context comment" : "the context comment of \(outdated.joined(separator: ", "))")
                + ": \(reason)"
        case .githubNotConnected: "Connect GitHub in Settings first: add a token, or run “gh auth login” in Terminal."
        case .githubTokenDenied: "Renn couldn’t read your saved GitHub token. Save it again in Settings."
        // Doesn't repeat what was entered, which can be a token pasted into the wrong field.
        case .githubRepoInvalid: "Enter your GitHub repository as owner/repo in Settings."
        case .githubRequestFailed(let reason, _): "GitHub request failed: \(reason)"
        case .githubShipIncomplete(let filed, let reason): "Created \(filed.joined(separator: ", ")). \(reason)"
        case .nothingToExport(let reason): reason
        case .shortcutsTaken(let shortcuts):
            "Another app is using \(shortcuts.joined(separator: " and ")). Choose a different shortcut in Settings."
        }
    }
}
