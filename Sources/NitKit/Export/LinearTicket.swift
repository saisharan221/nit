import Foundation

/// What an issue in Linear or GitHub says, in two layers: a description a person can take in at a glance, and a first comment with
/// everything an engineer or agent needs to dig in. All of it is redacted.
enum LinearTicket {
    // MARK: Description

    static func description(of pin: PinItem, assetURLs: [String: String]) -> String {
        let screenshot = pin.annotatedImagePath.map { path in
            image("Annotated", path, assetURLs) ?? "_The screenshot file was missing when this issue was filed._"
        }
        return joined([
            MarkdownExporter.block("Observed", pin.note),
            MarkdownExporter.block("Expected", pin.expectedBehavior),
            location(of: pin),
            screenshot,
        ])
    }

    /// The highlights and the recording or, without highlights, the recording and what was said.
    static func description(
        of session: QASession, pins: [PinItem], video: LinearClient.Recording, assetURLs: [String: String]
    ) -> String {
        let recording = recording(video, assetURLs).map { "## Recording\n\n\($0)" }
        let summary = session.exportedSummary.map { "## Summary\n\n\($0)" }
        guard !pins.isEmpty else {
            return joined([summary, recording, summary != nil ? nil : narration(of: session).map { "## Summary\n\n\($0)" }])
        }
        // One highlight needs no table of contents.
        let overview = summary != nil || pins.count == 1 ? summary : "## Overview\n\n" + pins.map {
            "- **\($0.type.label):** \(MarkdownExporter.singleLine($0.displayTitle))"
        }.joined(separator: "\n")
        let sections = pins.map { joined([heading($0, badge: "[\($0.type.label)] "), description(of: $0, assetURLs: assetURLs)]) }
        return joined([overview] + sections + [recording])
    }

    /// Numbered as in the timeline, so both layers mean the same highlight.
    private static func heading(_ pin: PinItem, badge: String = "") -> String {
        "### \(pin.index). \(badge)\(MarkdownExporter.singleLine(pin.displayTitle))"
    }

    /// The page as a link or, outside a browser, the app.
    private static func location(of pin: PinItem) -> String? {
        if let url = pin.url.map(MarkdownExporter.sanitized(url:)),
           let scheme = url.range(of: #"^https?://"#, options: [.regularExpression, .caseInsensitive]) {
            let address = url[scheme.upperBound...].prefix { $0 != "?" && $0 != "#" }
            let label = address.replacing(/[\\\[\]*_`]/) { "\\\($0.output)" }
            return "**Page:** [\(label)](\(MarkdownExporter.linkTarget(url)))"
        }
        let app = MarkdownExporter.singleLine(pin.appName)
        return app.isEmpty || app == "Unknown" || AppContextNaming.isBrowser(appName: app) ? nil : "**App:** \(app)"
    }

    private static func recording(_ video: LinearClient.Recording, _ assetURLs: [String: String]) -> String? {
        switch video {
        case .none: nil
        case .file(let path): image("Session recording", path, assetURLs)
        case .tooLarge(let bytes):
            "_The recording (\(bytes.formatted(.byteCount(style: .file)))) was too large to attach._"
        }
    }

    static let narrationLimit = 1_000

    /// What was said as plain paragraphs, without fillers or times. Long narration stops at the end of a paragraph; the
    /// comment has all of it.
    private static func narration(of session: QASession) -> String? {
        var paragraphs = [""]
        var length = 0
        for segment in session.transcriptSegments {
            let spoken = VoiceFeedbackStructurer.removingFillers(from: WhisperTextFilter.removingBrackets(from: segment.text))
            guard WhisperTextFilter.hasWords(spoken) else { continue }
            if paragraphs[paragraphs.count - 1].count > 300, paragraphs[paragraphs.count - 1].last.map({ ".!?".contains($0) }) == true {
                if length > narrationLimit {
                    paragraphs.append("…")
                    break
                }
                paragraphs.append("")
            }
            paragraphs[paragraphs.count - 1] += (paragraphs[paragraphs.count - 1].isEmpty ? "" : " ") + spoken
            length += spoken.count
        }
        let text = paragraphs.map(MarkdownExporter.singleLine).joined(separator: "\n\n")
        return text.isEmpty ? nil : text
    }

    // MARK: Comment

    /// Nil when there is nothing the description doesn't already say.
    /// - Parameter isWhole: The issue covers the session rather than one highlight, so its timeline belongs here.
    static func context(
        of session: QASession, pins: [PinItem], trails: [[MarkdownExporter.Trail]], isWhole: Bool, assetURLs: [String: String]
    ) -> String? {
        let timeline = isWhole ? MarkdownExporter.timeline(of: session, highlights: pins, heading: "###") : nil
        let details = zip(pins, trails).compactMap { pin, trails -> String? in
            let details = context(of: pin, trails: trails, assetURLs: assetURLs)
            return details.isEmpty ? nil : isWhole ? joined([heading(pin), details]) : details
        }
        let parts = [timeline].compactMap(\.self) + details
        guard !parts.isEmpty else { return nil }
        let footer = "---\n\n_Session `\(session.id)` • \(MarkdownExporter.formatDuration(session.durationSeconds))_"
        return joined(["## Full Walkthrough & Technical Context"] + parts + [footer])
    }

    private static func context(of pin: PinItem, trails: [MarkdownExporter.Trail], assetURLs: [String: String]) -> String {
        let window = pin.windowTitle.map(MarkdownExporter.singleLine).flatMap(MarkdownExporter.nonEmpty)
        let component = pin.componentHint.map(MarkdownExporter.singleLine).flatMap(MarkdownExporter.nonEmpty)
        return joined([
            MarkdownExporter.exportedRawVoice(of: pin).map { "> **Raw voice:** \($0)" },
            pin.croppedImagePath.flatMap { image("Cropped", $0, assetURLs) },
        ] + trails.map(MarkdownExporter.steps) + [
            component.map { "**Component:** \($0)" },
            MarkdownExporter.telemetry(of: pin),
            // The app alone says nothing worth a comment.
            window.map { "**Window:** \($0) (\(MarkdownExporter.singleLine(pin.appName)))" },
        ])
    }

    // MARK: Text

    /// Nil unless it was uploaded: local paths are dead links there and expose the reporter's username.
    private static func image(_ label: String, _ path: String, _ assetURLs: [String: String]) -> String? {
        assetURLs[path].map { "![\(label)](\(MarkdownExporter.linkTarget($0)))" }
    }

    private static func joined(_ parts: [String?]) -> String {
        parts.compactMap(\.self).filter { !$0.isEmpty }.joined(separator: "\n\n")
    }
}
