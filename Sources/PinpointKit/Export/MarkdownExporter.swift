import Foundation

/// Renders sessions as compact Markdown that a coding agent or a Linear ticket can act on without extra context.
public enum MarkdownExporter {
    public static func renderSession(
        _ session: QASession,
        sessionDirectory: URL,
        selectedOnly: Bool = true
    ) -> String {
        let tellsStory = !selectedOnly || session.exportsWalkthrough
        let session = tellsStory ? session : session.withoutWalkthrough()
        let pins = selectedOnly ? session.pins.filter(\.isSelectedForExport) : session.pins
        let isPartial = pins.count < session.pins.count
        let duration = formatDuration(session.durationSeconds) + (session.endedAt == nil ? " (still recording)" : "")
        let video = tellsStory ? recording(of: session, in: sessionDirectory) : nil
        let header = [
            "# Pinpoint QA Session `\(session.id)`",
            "",
            session.exportedTitle.map { "- **Title:** \($0)" },
            "- **Started:** \(format(session.startedAt, "yyyy-MM-dd HH:mm:ss xxx"))",
            "- **Duration:** \(duration)",
            "- **Highlights:** \(pins.count)\(isPartial ? " selected of \(session.pins.count)" : "")",
            session.transcriptionStatus.explanation.map { "- **Transcript:** \($0)" },
            video.map { "- **Video:** `\($0.path)`" },
            "- **Session JSON:** `\(sessionDirectory.appendingPathComponent("session.json").path)`",
        ].compactMap(\.self).joined(separator: "\n")

        var sections = zip(pins, deltaTrails(of: pins)).map { pin, trails in
            renderPin(
                pin, heading: "###", offset: session.offset(of: pin), trails: trails,
                sessionDirectory: sessionDirectory, assetURLOverrides: [:]
            )
        }
        if !sections.isEmpty { sections[0] = "## Highlights\n\n" + sections[0] }
        let story = tellsStory ? timeline(of: session, highlights: pins) : nil
        let summary = tellsStory ? session.exportedSummary.map { "## Summary\n\n\($0)" } : nil
        return ([header, summary, story].compactMap(\.self) + sections).joined(separator: "\n\n---\n\n") + "\n"
    }

    /// The recording's file, if there is one and it is inside the session folder.
    static func recording(of session: QASession, in directory: URL) -> URL? {
        session.videoPath.flatMap { SessionStore.safeAssetURL(relativePath: $0, in: directory) }
            .flatMap { FileManager.default.fileExists(atPath: $0.path) ? $0 : nil }
    }

    /// One pin on its own, in its own text and with its full repro trail.
    /// - Parameter assetURLOverrides: Hosted URLs keyed by the pin's relative asset path, e.g.
    ///   `["pins/pin-001-annotated.png": "https://uploads.linear.app/…"]`. Other assets keep their absolute local path.
    public static func renderPin(
        _ pin: PinItem,
        sessionDirectory: URL,
        assetURLOverrides: [String: String] = [:]
    ) -> String {
        renderPin(
            pin.inOwnText(), heading: "##", offset: pin.sessionOffsetSeconds, trails: [fullTrail(of: pin)],
            sessionDirectory: sessionDirectory, assetURLOverrides: assetURLOverrides
        )
    }

    // MARK: Timeline

    /// Nil when nothing was said and no page or app changed, since the highlights alone tell that story.
    static func timeline(of session: QASession, highlights: [PinItem], heading: String = "##") -> String? {
        var tellsMore = false
        let lines = TimelineEntry.entries(of: session, highlights: highlights).compactMap { entry -> String? in
            let time = "[\(TimelineEntry.timestamp(entry.offset))]"
            switch entry.moment {
            case .said(let segment):
                guard let text = nonEmpty(singleLine(segment.text)) else { return nil }
                tellsMore = true
                return "- \(time) “\(text)”"
            case .went(let event):
                tellsMore = true
                return "- \(time) \(singleLine(event.summary))"
            case .highlighted(let pin):
                return "- → **Highlight #\(pin.index)** \(time) — \(singleLine(pin.displayTitle))"
            }
        }
        return tellsMore ? "\(heading) Walkthrough Timeline\n\n" + lines.joined(separator: "\n") : nil
    }

    // MARK: Highlights

    struct Trail {
        let label: String
        let steps: [ActionEvent]
    }

    static func fullTrail(of pin: PinItem) -> Trail { Trail(label: "Repro Trail", steps: pin.reproSteps) }

    /// The trails of pins shown together. Each pin stores its own full trail, so after the first only the steps not yet
    /// shown are worth repeating.
    static func deltaTrails(of pins: [PinItem]) -> [[Trail]] {
        var shown: Set<ActionEvent.ID> = []
        return pins.enumerated().map { index, pin in
            defer { shown.formUnion(pin.reproSteps.map(\.id)) }
            return index == 0 ? [fullTrail(of: pin)] : newTrails(of: pin, since: pins[index - 1], shown: shown)
        }
    }

    /// The steps no earlier pin showed. One that happened before `previous` but was recorded too late for it is listed
    /// apart, so "since" is always true.
    private static func newTrails(of pin: PinItem, since previous: PinItem, shown: Set<ActionEvent.ID>) -> [Trail] {
        let steps = pin.reproSteps.filter { $0.kind != .pin && !shown.contains($0.id) }
        return [
            Trail(label: "Earlier steps", steps: steps.filter { $0.timestamp <= previous.createdAt }),
            Trail(label: "Steps since Highlight #\(previous.index)", steps: steps.filter { $0.timestamp > previous.createdAt }),
        ]
    }

    private static func renderPin(
        _ pin: PinItem,
        heading: String,
        offset: TimeInterval?,
        trails: [Trail],
        sessionDirectory: URL,
        assetURLOverrides: [String: String]
    ) -> String {
        func image(_ label: String, _ path: String?) -> String? {
            // A tampered `session.json` or a planted symlink mustn't point agents at files outside the session.
            guard let path, let file = SessionStore.safeAssetURL(relativePath: path, in: sessionDirectory) else { return nil }
            let target = assetURLOverrides[path] ?? file.path
            return "![\(label)](\(linkTarget(target)))"
        }

        let context = [
            "- App: \(singleLine(pin.appName))",
            pin.windowTitle.flatMap { nonEmpty(singleLine($0)) }.map { "- Window: \($0)" },
            pin.url.flatMap { nonEmpty(sanitized(url: $0)) }.map { "- URL: \($0)" },
            pin.componentHint.flatMap { nonEmpty(singleLine($0)) }.map { "- Component: \($0)" },
        ].compactMap(\.self)
        let screenshots = [
            image("Annotated", pin.annotatedImagePath),
            image("Cropped", pin.croppedImagePath),
            image("Before", pin.beforeKeyframePath),
        ].compactMap(\.self)

        let time = offset.map { "[\(TimelineEntry.timestamp($0))] " } ?? ""
        let parts = [
            "\(heading) Highlight #\(pin.index) \(time)[\(pin.type.label)] — \(singleLine(pin.displayTitle))",
            block("Note / Observed", pin.note),
            block("Expected", pin.expectedBehavior),
            exportedRawVoice(of: pin).map { "> **Raw voice:** \($0)" },
            list("Context", context),
            list("Screenshots", screenshots),
        ] + trails.map(steps) + [telemetry(of: pin)]
        return parts.compactMap(\.self).joined(separator: "\n\n")
    }

    // MARK: Sections (nil when there is nothing to show)

    static func steps(of trail: Trail) -> String? {
        list(trail.label, trail.steps.enumerated().map { "\($0.offset + 1). \(describe($0.element))" })
    }

    /// What the web bridge saw go wrong.
    static func telemetry(of pin: PinItem) -> String? {
        nonEmpty([
            codeBlock("Console Errors", pin.consoleErrors),
            list("Failed Requests", pin.failedRequests.map(describe)),
        ].compactMap(\.self).joined(separator: "\n\n"))
    }

    static func block(_ label: String, _ text: String) -> String? {
        nonEmpty(SecretRedactor.redactLabelled(text)).map { "**\(label):** \($0)" }
    }

    /// The verbatim dictation, unless the note already says the same apart from fillers and punctuation.
    static func exportedRawVoice(of pin: PinItem) -> String? {
        guard let raw = pin.rawVoiceTranscript.flatMap({ nonEmpty(singleLine($0)) }),
              !VoiceFeedbackStructurer.saysTheSame(raw, as: singleLine(pin.note))
        else { return nil }
        return raw
    }

    private static func list(_ label: String, _ lines: [String]) -> String? {
        lines.isEmpty ? nil : "**\(label):**\n\n" + lines.joined(separator: "\n")
    }

    /// The fence is longer than any run of backticks inside, so nothing a page logs can close the block early.
    private static func codeBlock(_ label: String, _ lines: [String]) -> String? {
        guard !lines.isEmpty else { return nil }
        let text = SecretRedactor.redactLabelled(lines.joined(separator: "\n"))
        let longestRun = text.split { $0 != "`" }.map(\.count).max() ?? 0
        let fence = String(repeating: "`", count: max(4, longestRun + 1))
        return "**\(label):**\n\n\(fence)text\n\(text)\n\(fence)"
    }

    private static func describe(_ event: ActionEvent) -> String {
        "`\(format(event.timestamp, "HH:mm:ss"))` • \(singleLine(event.summary))"
    }

    private static func describe(_ request: FailedRequestSummary) -> String {
        let status = request.statusCode.map(String.init) ?? "no response"
        let snippet = request.snippet.flatMap { nonEmpty(singleLine($0)) }.map { " — \($0)" } ?? ""
        return "- `\(format(request.timestamp, "HH:mm:ss"))` • "
            + "`\(request.method) \(sanitized(url: request.url))` → \(status)\(snippet)"
    }

    // MARK: Text

    /// Window titles and element labels come from arbitrary pages, so keep them from breaking out of their line.
    static func singleLine(_ text: String) -> String {
        SecretRedactor.redactLabelled(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    /// Already-redacted URLs pass through, since re-parsing would percent-encode the placeholder.
    static func sanitized(url: String) -> String {
        url.contains(SecretRedactor.placeholder) ? singleLine(url) : SecretRedactor.sanitizeURL(url)
    }

    static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func linkTarget(_ target: String) -> String {
        target.contains { $0 == " " || $0 == "(" || $0 == ")" } ? "<\(target)>" : target
    }

    /// One formatter per pattern, made once; the lock keeps concurrent renders (MCP, Copy Brief) safe.
    private static let formatterLock = NSLock()
    nonisolated(unsafe) private static var formatters: [String: DateFormatter] = [:]

    private static func format(_ date: Date, _ pattern: String) -> String {
        formatterLock.withLock {
            let formatter = formatters[pattern] ?? {
                let formatter = DateFormatter()
                formatter.locale = Locale(identifier: "en_US_POSIX")
                formatter.dateFormat = pattern
                return formatter
            }()
            formatters[pattern] = formatter
            return formatter.string(from: date)
        }
    }

    static func formatDuration(_ interval: TimeInterval) -> String {
        let seconds = Int(interval.rounded())
        let (hours, minutes) = (seconds / 3600, seconds / 60 % 60)
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return minutes > 0 ? "\(minutes)m \(seconds % 60)s" : "\(seconds)s"
    }
}
