import Foundation

/// Renders sessions as compact Markdown that a coding agent or a Linear ticket can act on without extra context.
public enum MarkdownExporter {
    public static func renderSession(
        _ session: QASession,
        sessionDirectory: URL,
        selectedOnly: Bool = true
    ) -> String {
        let pins = selectedOnly ? session.pins.filter(\.isSelectedForExport) : session.pins
        let isPartial = pins.count < session.pins.count
        let duration = formatDuration(session.durationSeconds) + (session.endedAt == nil ? " (still recording)" : "")
        let header = [
            "# Pinpoint QA Session `\(session.id)`",
            "",
            "- **Started:** \(format(session.startedAt, "yyyy-MM-dd HH:mm:ss xxx"))",
            "- **Duration:** \(duration)",
            "- **Pins:** \(pins.count)\(isPartial ? " selected of \(session.pins.count)" : "")",
            "- **Session JSON:** `\(sessionDirectory.appendingPathComponent("session.json").path)`",
        ].joined(separator: "\n")

        let sections = pins.map { renderPin($0, sessionDirectory: sessionDirectory) }
        return ([header] + sections).joined(separator: "\n\n---\n\n") + "\n"
    }

    /// - Parameter assetURLOverrides: Hosted URLs keyed by the pin's relative asset path, e.g.
    ///   `["pins/pin-001-annotated.png": "https://uploads.linear.app/…"]`. Other assets keep their absolute local path.
    public static func renderPin(
        _ pin: PinItem,
        sessionDirectory: URL,
        assetURLOverrides: [String: String] = [:]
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
        ].compactMap(\.self)
        let screenshots = [
            image("Annotated", pin.annotatedImagePath),
            image("Cropped", pin.croppedImagePath),
            image("Before", pin.beforeKeyframePath),
        ].compactMap(\.self)
        let steps = pin.reproSteps.enumerated().map { "\($0.offset + 1). \(describe($0.element))" }

        return [
            "## Pin #\(pin.index) [\(pin.type.label)] — \(singleLine(pin.displayTitle))",
            block("Note / Observed", pin.note),
            block("Expected", pin.expectedBehavior),
            rawVoice(of: pin),
            list("Context", context),
            list("Screenshots", screenshots),
            list("Repro Trail", steps),
            codeBlock("Console Errors", pin.consoleErrors),
            list("Failed Requests", pin.failedRequests.map(describe)),
        ].compactMap(\.self).joined(separator: "\n\n")
    }

    // MARK: Sections (nil when there is nothing to show)

    private static func block(_ label: String, _ text: String) -> String? {
        nonEmpty(SecretRedactor.redact(text)).map { "**\(label):** \($0)" }
    }

    /// The verbatim dictation, unless the note already says the same.
    private static func rawVoice(of pin: PinItem) -> String? {
        guard let raw = pin.rawVoiceTranscript.flatMap({ nonEmpty(singleLine($0)) }), raw != singleLine(pin.note) else {
            return nil
        }
        return "> **Raw voice:** \(raw)"
    }

    private static func list(_ label: String, _ lines: [String]) -> String? {
        lines.isEmpty ? nil : "**\(label):**\n\n" + lines.joined(separator: "\n")
    }

    /// Four backticks, so a log line containing a normal ``` fence can't close the block early.
    private static func codeBlock(_ label: String, _ lines: [String]) -> String? {
        lines.isEmpty ? nil : "**\(label):**\n\n````text\n\(SecretRedactor.redact(lines.joined(separator: "\n")))\n````"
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
    private static func singleLine(_ text: String) -> String {
        SecretRedactor.redact(text.split(whereSeparator: \.isWhitespace).joined(separator: " "))
    }

    /// Already-redacted URLs pass through, since re-parsing would percent-encode the placeholder.
    private static func sanitized(url: String) -> String {
        url.contains(SecretRedactor.placeholder) ? singleLine(url) : SecretRedactor.sanitizeURL(url)
    }

    private static func nonEmpty(_ text: String) -> String? {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func linkTarget(_ target: String) -> String {
        target.contains { $0 == " " || $0 == "(" || $0 == ")" } ? "<\(target)>" : target
    }

    /// One formatter per pattern, made once; the lock keeps concurrent renders (MCP, Copy for T3) safe.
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

    private static func formatDuration(_ interval: TimeInterval) -> String {
        let seconds = Int(interval.rounded())
        let (hours, minutes) = (seconds / 3600, seconds / 60 % 60)
        if hours > 0 { return "\(hours)h \(minutes)m" }
        return minutes > 0 ? "\(minutes)m \(seconds % 60)s" : "\(seconds)s"
    }
}
