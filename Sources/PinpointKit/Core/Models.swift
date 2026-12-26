import CoreGraphics
import Foundation

public enum PinType: String, Codable, CaseIterable, Sendable {
    case bug, uxPolish, idea

    public var label: String {
        switch self {
        case .bug: "Bug"
        case .uxPolish: "UX Polish"
        case .idea: "Idea"
        }
    }
}

/// A rectangle in `0...1` image space with a **top-left** origin, independent of display scale.
public struct NormalizedRect: Codable, Equatable, Sendable {
    public let x: Double
    public let y: Double
    public let width: Double
    public let height: Double

    /// Clamps to the unit square.
    public init(x: Double, y: Double, width: Double, height: Double) {
        self.x = min(max(x, 0), 1)
        self.y = min(max(y, 0), 1)
        self.width = min(max(x + width, 0), 1) - self.x
        self.height = min(max(y + height, 0), 1) - self.y
    }

    /// Normalizes a top-left-origin `rect` (any drag direction) against its container. Nil if `size` is empty.
    public init?(_ rect: CGRect, in size: CGSize) {
        guard size.width > 0, size.height > 0 else { return nil }
        self.init(
            x: rect.minX / size.width,
            y: rect.minY / size.height,
            width: rect.width / size.width,
            height: rect.height / size.height
        )
    }

    /// Top-left-origin rect scaled to `size` (pixels or points).
    public func rect(in size: CGSize) -> CGRect {
        CGRect(x: x * size.width, y: y * size.height, width: width * size.width, height: height * size.height)
    }
}

public enum ActionKind: String, Codable, Sendable {
    case click, rightClick, appSwitch, navigation, textEdit, pin
}

/// One step of the repro trail. `url` and text must already be scrubbed with `SecretRedactor`.
public struct ActionEvent: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let kind: ActionKind
    public let appName: String
    public let windowTitle: String?
    public let url: String?
    public let elementRole: String?
    public let elementTitle: String?
    public let summary: String

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        kind: ActionKind,
        appName: String,
        windowTitle: String? = nil,
        url: String? = nil,
        elementRole: String? = nil,
        elementTitle: String? = nil,
        summary: String
    ) {
        self.id = id
        self.timestamp = timestamp
        self.kind = kind
        self.appName = appName
        self.windowTitle = windowTitle
        self.url = url
        self.elementRole = elementRole
        self.elementTitle = elementTitle
        self.summary = summary
    }
}

public struct KeyframeRef: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    /// Relative to the session directory, e.g. `keyframes/kf-001.jpg`.
    public let relativePath: String
    public let appName: String
    public var url: String?
    public var isPinned: Bool
    public let byteSize: Int

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        relativePath: String,
        appName: String,
        url: String? = nil,
        isPinned: Bool = false,
        byteSize: Int
    ) {
        self.id = id
        self.timestamp = timestamp
        self.relativePath = relativePath
        self.appName = appName
        self.url = url
        self.isPinned = isPinned
        self.byteSize = byteSize
    }
}

/// v1.1 telemetry slot; always empty in v1.
public struct FailedRequestSummary: Codable, Equatable, Sendable {
    public let method: String
    public let url: String
    public let statusCode: Int?
    public let timestamp: Date
    public let snippet: String?

    public init(method: String, url: String, statusCode: Int?, timestamp: Date, snippet: String? = nil) {
        self.method = method
        self.url = url
        self.statusCode = statusCode
        self.timestamp = timestamp
        self.snippet = snippet
    }
}

public struct PinItem: Codable, Identifiable, Equatable, Sendable {
    public let id: UUID
    /// 1-based. Assigned by `SessionStore.addPin`.
    public var index: Int
    /// The freeze-frame moment, not the moment the composer was submitted.
    public let createdAt: Date
    public var type: PinType
    public var title: String
    public var note: String
    public var expectedBehavior: String
    public let appName: String
    public var windowTitle: String?
    public var url: String?
    /// Numbered highlight boxes in drawing order; empty for a full-screen pin.
    public var selectionRects: [NormalizedRect] {
        didSet { selectionRect = selectionRects.first }
    }
    /// Always the first box. Stored so it stays in the JSON for readers that predate `selectionRects`.
    public private(set) var selectionRect: NormalizedRect?
    /// Exactly what was dictated, before any cleanup. Nil when the pin was typed.
    public var rawVoiceTranscript: String?
    /// Asset paths are relative to the session directory.
    public var annotatedImagePath: String?
    public var croppedImagePath: String?
    public var beforeKeyframePath: String?
    public var reproSteps: [ActionEvent]
    public var consoleErrors: [String]
    public var failedRequests: [FailedRequestSummary]
    public var linearIssueIdentifier: String?
    public var linearIssueURL: String?
    /// Linear-hosted copies of this pin's screenshots, keyed by relative path, so a retried ship never uploads twice.
    public var uploadedAssetURLs: [String: String]
    public var isSelectedForExport: Bool

    /// - Parameter selectionRect: Shorthand for a single box; ignored when `selectionRects` isn't empty.
    public init(
        id: UUID = UUID(),
        index: Int = 0,
        createdAt: Date = Date(),
        type: PinType = .bug,
        title: String = "",
        note: String = "",
        expectedBehavior: String = "",
        appName: String,
        windowTitle: String? = nil,
        url: String? = nil,
        selectionRect: NormalizedRect? = nil,
        selectionRects: [NormalizedRect] = [],
        rawVoiceTranscript: String? = nil,
        annotatedImagePath: String? = nil,
        croppedImagePath: String? = nil,
        beforeKeyframePath: String? = nil,
        reproSteps: [ActionEvent] = [],
        consoleErrors: [String] = [],
        failedRequests: [FailedRequestSummary] = [],
        linearIssueIdentifier: String? = nil,
        linearIssueURL: String? = nil,
        uploadedAssetURLs: [String: String] = [:],
        isSelectedForExport: Bool = true
    ) {
        self.id = id
        self.index = index
        self.createdAt = createdAt
        self.type = type
        self.title = title
        self.note = note
        self.expectedBehavior = expectedBehavior
        self.appName = appName
        self.windowTitle = windowTitle
        self.url = url
        self.selectionRects = selectionRects.isEmpty ? [selectionRect].compactMap(\.self) : selectionRects
        self.selectionRect = self.selectionRects.first
        self.rawVoiceTranscript = rawVoiceTranscript
        self.annotatedImagePath = annotatedImagePath
        self.croppedImagePath = croppedImagePath
        self.beforeKeyframePath = beforeKeyframePath
        self.reproSteps = reproSteps
        self.consoleErrors = consoleErrors
        self.failedRequests = failedRequests
        self.linearIssueIdentifier = linearIssueIdentifier
        self.linearIssueURL = linearIssueURL
        self.uploadedAssetURLs = uploadedAssetURLs
        self.isSelectedForExport = isSelectedForExport
    }

    /// By hand only because sessions saved before `selectionRects` existed have just `selectionRect`.
    public init(from decoder: any Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(
            id: try values.decode(UUID.self, forKey: .id),
            index: try values.decode(Int.self, forKey: .index),
            createdAt: try values.decode(Date.self, forKey: .createdAt),
            type: try values.decode(PinType.self, forKey: .type),
            title: try values.decode(String.self, forKey: .title),
            note: try values.decode(String.self, forKey: .note),
            expectedBehavior: try values.decode(String.self, forKey: .expectedBehavior),
            appName: try values.decode(String.self, forKey: .appName),
            windowTitle: try values.decodeIfPresent(String.self, forKey: .windowTitle),
            url: try values.decodeIfPresent(String.self, forKey: .url),
            selectionRect: try values.decodeIfPresent(NormalizedRect.self, forKey: .selectionRect),
            selectionRects: try values.decodeIfPresent([NormalizedRect].self, forKey: .selectionRects) ?? [],
            rawVoiceTranscript: try values.decodeIfPresent(String.self, forKey: .rawVoiceTranscript),
            annotatedImagePath: try values.decodeIfPresent(String.self, forKey: .annotatedImagePath),
            croppedImagePath: try values.decodeIfPresent(String.self, forKey: .croppedImagePath),
            beforeKeyframePath: try values.decodeIfPresent(String.self, forKey: .beforeKeyframePath),
            reproSteps: try values.decode([ActionEvent].self, forKey: .reproSteps),
            consoleErrors: try values.decode([String].self, forKey: .consoleErrors),
            failedRequests: try values.decode([FailedRequestSummary].self, forKey: .failedRequests),
            linearIssueIdentifier: try values.decodeIfPresent(String.self, forKey: .linearIssueIdentifier),
            linearIssueURL: try values.decodeIfPresent(String.self, forKey: .linearIssueURL),
            uploadedAssetURLs: try values.decodeIfPresent([String: String].self, forKey: .uploadedAssetURLs) ?? [:],
            isSelectedForExport: try values.decode(Bool.self, forKey: .isSelectedForExport)
        )
    }

    /// `title`, else the first line of `note`, else e.g. "Bug 3". Redacted before it is cut, so a secret straddling
    /// the cut can't survive in part.
    public var displayTitle: String {
        for candidate in [title, note] {
            let line = SecretRedactor.redact(candidate)
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .prefix { !$0.isNewline }
            if !line.isEmpty { return String(line.prefix(120)) }
        }
        return "\(type.label) \(index)"
    }

    /// Takes what the review window may change. Issue links and asset paths stay as stored, and a raw transcript the
    /// user removed can be cleared but never brought back.
    public mutating func applyEditableFields(from edited: PinItem) {
        title = edited.title
        note = edited.note
        expectedBehavior = edited.expectedBehavior
        type = edited.type
        isSelectedForExport = edited.isSelectedForExport
        if edited.rawVoiceTranscript == nil { rawVoiceTranscript = nil }
    }
}

public struct QASession: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let startedAt: Date
    public var endedAt: Date?
    public var pins: [PinItem]
    public var keyframes: [KeyframeRef]
    public var recentEvents: [ActionEvent]
    /// Relative to the session directory; set once finalized.
    public var bundleMarkdownPath: String?

    public init(
        id: String,
        startedAt: Date = Date(),
        endedAt: Date? = nil,
        pins: [PinItem] = [],
        keyframes: [KeyframeRef] = [],
        recentEvents: [ActionEvent] = [],
        bundleMarkdownPath: String? = nil
    ) {
        self.id = id
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.pins = pins
        self.keyframes = keyframes
        self.recentEvents = recentEvents
        self.bundleMarkdownPath = bundleMarkdownPath
    }

    /// Elapsed so far while the session is still live.
    public var durationSeconds: TimeInterval {
        max(0, (endedAt ?? Date()).timeIntervalSince(startedAt))
    }

    /// Keyframe bytes only. `SessionSummary.totalBytes` is the full on-disk size including pin PNGs.
    public var totalBytes: Int {
        keyframes.reduce(0) { $0 + $1.byteSize }
    }

    /// Saves one step of a Linear ship as soon as it happens, so a later failure can't orphan it.
    public mutating func record(_ event: LinearShipEvent) {
        switch event {
        case .uploaded(let path, let assetURL):
            for index in pins.indices where [pins[index].annotatedImagePath, pins[index].croppedImagePath].contains(path) {
                pins[index].uploadedAssetURLs[path] = assetURL
            }
        case .created(let pinIDs, let issue):
            for index in pins.indices where pinIDs.contains(pins[index].id) {
                pins[index].linearIssueIdentifier = issue.identifier
                pins[index].linearIssueURL = issue.url
            }
        }
    }
}

/// Lightweight listing row for the menubar, `--list`, and MCP; also the contents of `latest.json`. Titles are redacted
/// and cover only pins selected for export, since agents read them.
public struct SessionSummary: Codable, Identifiable, Equatable, Sendable {
    public let id: String
    public let startedAt: Date
    public let endedAt: Date?
    public let pinCount: Int
    public let pinTitles: [String]
    /// Absolute paths, so agents can open them directly.
    public let directoryPath: String
    public let bundleMarkdownPath: String?
    public let totalBytes: Int

    public init(session: QASession, directory: URL, totalBytes: Int) {
        id = session.id
        startedAt = session.startedAt
        endedAt = session.endedAt
        pinCount = session.pins.count
        pinTitles = session.pins.filter(\.isSelectedForExport).map(\.displayTitle)
        directoryPath = directory.path
        bundleMarkdownPath = session.bundleMarkdownPath.map { directory.appendingPathComponent($0).path }
        self.totalBytes = totalBytes
    }
}

public struct PinpointSettings: Codable, Equatable, Sendable {
    public var linearTeamKey = "VID"
    public var maxUnpinnedKeyframes = 30
    public var keyframeMinIntervalSeconds = 2.5
    public var maxKeyframeWidth = 1280
    public var jpegQuality = 0.55
    public var groupLinearIssues = false

    public init() {}
}

// MARK: - JSON

extension JSONEncoder {
    /// Stable, human-readable JSON with ISO-8601 millisecond dates. Pair with `JSONDecoder.pinpoint`.
    public static var pinpoint: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .custom { date, encoder in
            // Rounded by hand: the system formatter truncates, which drifts 1ms per load/save cycle.
            let (seconds, millis) = Int64((date.timeIntervalSince1970 * 1000).rounded())
                .quotientAndRemainder(dividingBy: 1000)
            let base = Date(timeIntervalSince1970: Double(seconds)).formatted(.iso8601).dropLast()
            var container = encoder.singleValueContainer()
            try container.encode(base + String(format: ".%03dZ", Int(millis)))
        }
        return encoder
    }
}

extension JSONDecoder {
    public static var pinpoint: JSONDecoder {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let string = try decoder.singleValueContainer().decode(String.self)
            if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(string) { return date }
            return try Date.ISO8601FormatStyle().parse(string)
        }
        return decoder
    }
}
