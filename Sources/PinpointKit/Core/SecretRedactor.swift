import Foundation

public enum SecretRedactor {
    public static let placeholder = "[REDACTED]"

    // MARK: URLs

    /// Drops credentials and sensitive parameters from the query and fragment, including inside nested redirect URLs,
    /// then scrubs what remains.
    public static func sanitizeURL(_ string: String) -> String {
        redactTokens(strippingSecrets(fromURL: string, depth: 0))
    }

    public static func isSensitiveParameter(_ name: String) -> Bool {
        let normalized = (name.removingPercentEncoding ?? name).lowercased().filter { $0 != "_" && $0 != "-" }
        return sensitiveNames.contains(normalized) || sensitiveFragments.contains { normalized.contains($0) }
    }

    private static let sensitiveNames: Set = [
        "key", "auth", "authorization", "jwt", "session", "sessionid", "sid", "code", "state", "sig", "bearer",
    ]
    private static let sensitiveFragments = [
        "token", "secret", "password", "passwd", "apikey", "signature", "credential",
    ]
    /// Redirect chains rarely nest deeper; anything beyond is dropped rather than parsed.
    private static let maxNesting = 3
    /// URL-safe stand-in, so re-sanitizing an already redacted URL can't percent-encode the brackets.
    private static let protectedPlaceholder = "PINPOINT_REDACTED_PLACEHOLDER"

    private static func strippingSecrets(fromURL string: String, depth: Int) -> String {
        let protected = string.replacingOccurrences(of: placeholder, with: protectedPlaceholder)
        guard depth < maxNesting, var components = URLComponents(string: protected) else {
            return String(string.prefix { $0 != "?" && $0 != "#" })
        }
        components.user = nil
        components.password = nil
        components.percentEncodedQuery = components.percentEncodedQuery.flatMap { strippingPairs($0, depth: depth) }
        components.percentEncodedFragment = components.percentEncodedFragment.flatMap { sanitizeFragment($0, depth: depth) }
        return (components.string ?? "").replacingOccurrences(of: protectedPlaceholder, with: placeholder)
    }

    /// Drops sensitive pairs and scrubs values that carry their own query, e.g. `next=https%3A%2F%2F…%3Fcode%3D…`.
    private static func strippingPairs(_ query: String, depth: Int) -> String? {
        let kept = query.split(separator: "&").compactMap { pair -> String? in
            let name = String(pair.prefix { $0 != "=" })
            guard !isSensitiveParameter(name) else { return nil }
            guard let equals = pair.firstIndex(of: "=") else { return String(pair) }
            let value = String(pair[pair.index(after: equals)...])
            return "\(name)=\(sanitizedValue(value, depth: depth))"
        }
        return kept.isEmpty ? nil : kept.joined(separator: "&")
    }

    /// A value that decodes to a URL, absolute or relative like `/cb?code=…`, goes through the same URL sanitizing.
    private static func sanitizedValue(_ value: String, depth: Int) -> String {
        let decoded = value.replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? value
        guard decoded.contains("=") || decoded.contains("://") else { return value }
        guard depth + 1 < maxNesting else { return "" }
        let isURL = decoded.contains("://") || decoded.contains("?") || decoded.contains("#")
        let cleaned = isURL
            ? strippingSecrets(fromURL: decoded, depth: depth + 1)
            : strippingPairs(decoded, depth: depth + 1) ?? ""
        guard cleaned != decoded else { return value }
        return cleaned.addingPercentEncoding(withAllowedCharacters: valueCharacters) ?? ""
    }

    private static let valueCharacters = CharacterSet.urlQueryAllowed.subtracting(CharacterSet(charactersIn: "&=+?#/:"))

    /// Handles OAuth-style `#access_token=…` and SPA-style `#/route?token=…`; plain anchors pass through.
    private static func sanitizeFragment(_ fragment: String, depth: Int) -> String? {
        guard let queryStart = fragment.firstIndex(of: "?") else {
            return fragment.contains("=") ? strippingPairs(fragment, depth: depth) : fragment
        }
        let route = String(fragment[..<queryStart])
        let query = strippingPairs(String(fragment[fragment.index(after: queryStart)...]), depth: depth)
        return query.map { "\(route)?\($0)" } ?? route
    }

    // MARK: Free text

    /// Sanitizes URLs embedded anywhere in the text, then replaces recognizable secrets with `[REDACTED]`.
    /// Idempotent, and always call it before truncating so a cut can't hide part of a secret.
    public static func redact(_ text: String) -> String {
        redactTokens(sanitizingEmbeddedURLs(in: text))
    }

    /// Also hides what follows a label like `Password: …`, which `redact` leaves alone since testers write that in notes.
    /// For titles, speech, what other apps call their windows, and everything that is exported: there a wrong guess costs
    /// one word and a missed one shows a password.
    static func redactLabelled(_ text: String) -> String {
        redact(text).replacingOccurrences(of: labelledSecret, with: "$1\(placeholder)", options: .regularExpression)
    }

    /// For texts that follow each other, like the segments of a transcript: also hides a secret whose label or first
    /// words are in an earlier one. Returns one text for each.
    static func redactLabelled(_ texts: [String]) -> [String] {
        var texts = texts.map(redact)
        var ranges: [NSRange] = []
        for text in texts {
            ranges.append(NSRange(location: ranges.last.map { $0.upperBound + 1 } ?? 0, length: text.utf16.count))
        }
        let joined = texts.joined(separator: "\n")
        for match in secretAcrossTexts.matches(in: joined, range: NSRange(joined.startIndex..., in: joined)).reversed() {
            // One within a single text is found again below, however long its quote is.
            guard !ranges.contains(where: { NSIntersectionRange($0, match.range) == match.range }) else { continue }
            for index in texts.indices {
                let part = NSIntersectionRange(ranges[index], match.range(at: 2))
                guard part.length > 0 else { continue }
                let local = NSRange(location: part.location - ranges[index].location, length: part.length)
                texts[index] = (texts[index] as NSString).replacingCharacters(in: local, with: placeholder)
            }
        }
        return texts.map(redactLabelled)
    }

    private static let labelledSecret = labelledSecretPattern(quoteLength: "*")
    /// A quote that is never closed must not take the rest of the transcript with it.
    private static let secretAcrossTexts = try! NSRegularExpression(pattern: labelledSecretPattern(quoteLength: "{0,200}"))

    /// An apostrophe inside a word doesn't close a single quote.
    private static func labelledSecretPattern(quoteLength: String) -> String {
        let label = #"(?i)\b([\w-]*(?:password|passwd|passcode|passphrase|secret|api[\s_-]?key|token)\s*:\s*)"#
        let quotes = [#""[^"]"#, #"“[^”]"#, #"'(?:[^']|'(?=\w))"#, #"‘(?:[^’]|’(?=\w))"#]
        let quoted = zip(quotes, ["\"", "”", #"'(?!\w)"#, #"’(?!\w)"#]).map { $0 + quoteLength + $1 }
        return label + #"(?!\[REDACTED\])("# + (quoted + [#"\S+"#]).joined(separator: "|") + ")"
    }

    /// `[REDACTED]` is the only bracketed run allowed, so an earlier pass's output is matched whole.
    private static let embeddedURL = try! NSRegularExpression(
        pattern: #"(?i)\b[a-z][a-z0-9+.-]*://(?:\[REDACTED\]|[^\s<>"'`\[\]])+"#
    )
    private static let trailingPunctuation = Set(".,;:!?)}'\"")

    private static func sanitizingEmbeddedURLs(in text: String) -> String {
        let matches = embeddedURL.matches(in: text, range: NSRange(text.startIndex..., in: text))
        guard !matches.isEmpty else { return text }
        var result = text
        for match in matches.reversed() {
            guard var range = Range(match.range, in: result) else { continue }
            // Sentence punctuation after a link isn't part of it.
            while range.lowerBound < range.upperBound,
                  trailingPunctuation.contains(result[result.index(before: range.upperBound)]) {
                range = range.lowerBound..<result.index(before: range.upperBound)
            }
            result.replaceSubrange(range, with: strippingSecrets(fromURL: String(result[range]), depth: 0))
        }
        return result
    }

    private static func redactTokens(_ text: String) -> String {
        rules.reduce(text) { result, rule in
            rule.regex.stringByReplacingMatches(
                in: result,
                range: NSRange(result.startIndex..., in: result),
                withTemplate: rule.template
            )
        }
    }

    private struct Rule: Sendable {
        let regex: NSRegularExpression
        let template: String

        init(_ pattern: String, template: String = SecretRedactor.placeholder) {
            regex = try! NSRegularExpression(pattern: pattern)
            self.template = template
        }
    }

    private static let rules = [
        // The lookahead requires a token-like value so prose such as "the bearer should" survives.
        Rule(#"(?i)\bbearer\s+(?=\S*\d|\S{20})[A-Za-z0-9._~+/=-]+"#, template: "Bearer \(placeholder)"),
        Rule(#"\beyJ[A-Za-z0-9_-]{6,}(?:\.[A-Za-z0-9_-]*){0,4}"#),
        Rule(#"\bsk-ant-[A-Za-z0-9_-]{12,}"#),
        Rule(#"\bsk[-_](?=[A-Za-z_-]*\d)[A-Za-z0-9_-]{8,}"#),
        Rule(#"\bgsk_[A-Za-z0-9_-]{12,}"#),
        Rule(#"\blin_(?:api|oauth)_[A-Za-z0-9]{6,}"#),
        Rule(#"\b(?:gh[pousr]|github_pat)_[A-Za-z0-9_]{6,}"#),
        Rule(#"\bxox[abeprs]-[A-Za-z0-9-]{8,}"#),
        Rule(#"\bAKIA[A-Z0-9]{16}\b"#),
        Rule(#"\bAIza[A-Za-z0-9_-]{35}"#),
        // `password=…` and `"password": "…"`. A bare `Password: …` is left alone since testers write that in notes.
        Rule(
            #"(?i)\b([\w-]*(?:token|secret|password|passwd|api[_-]?key|signature))("?\s*=\s*"?|"\s*:\s*")(?!\[REDACTED\])[^\s"&]+"#,
            template: "$1$2\(placeholder)"
        ),
    ]

    // MARK: Accessibility

    /// True when an element may hold a secret, so none of its text should be recorded.
    /// Titles only count for text inputs: a "Forgot password?" button is a safe, useful repro step.
    public static func isSensitiveField(role: String?, subrole: String?, title: String?) -> Bool {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return true }
        guard let title, role == nil || textInputRoles.contains(role!) else { return false }
        return title.range(of: sensitiveTitlePattern, options: .regularExpression) != nil
    }

    private static let textInputRoles: Set = ["AXTextField", "AXTextArea", "AXComboBox"]
    private static let sensitiveTitlePattern =
        #"(?i)passw(?:or)?d|passcode|passphrase|secret|token|(?:api|private|access)[ _-]?key|card number|credit card|(?:security|verification|recovery|auth\w*)[ -]code|one[ -]time|social security|\b(?:otp|cvv|cvc|ssn)\b"#
}

// MARK: - Stored models

/// What `SessionStore` writes: every free-text and URL field scrubbed, so nothing downstream (bundle, `latest.json`,
/// MCP, Linear) can see a secret even if a caller forgot to redact.
extension QASession {
    func redacted() -> QASession {
        var session = self
        session.title = title.map(SecretRedactor.redactLabelled)
        session.summary = summary.map(SecretRedactor.redactLabelled)
        session.pins = pins.map { $0.redacted() }
        session.recentEvents = recentEvents.map { $0.redacted() }
        session.keyframes = keyframes.map { $0.redacted() }
        let spoken = SecretRedactor.redactLabelled(transcriptSegments.map(\.text))
        for (index, text) in spoken.enumerated() { session.transcriptSegments[index].text = text }
        return session
    }
}

extension PinItem {
    func redacted() -> PinItem {
        var pin = self
        pin.title = SecretRedactor.redactLabelled(title)
        pin.note = SecretRedactor.redact(note)
        pin.expectedBehavior = SecretRedactor.redact(expectedBehavior)
        pin.rawVoiceTranscript = rawVoiceTranscript.map(SecretRedactor.redactLabelled)
        pin.appName = SecretRedactor.redactLabelled(appName)
        pin.windowTitle = windowTitle.map(SecretRedactor.redactLabelled)
        pin.url = url.map(SecretRedactor.sanitizeURL)
        pin.reproSteps = reproSteps.map { $0.redacted() }
        pin.consoleErrors = consoleErrors.map(SecretRedactor.redact)
        pin.componentHint = componentHint.map(SecretRedactor.redactLabelled)
        pin.failedRequests = failedRequests.map { request in
            FailedRequestSummary(
                method: request.method,
                url: SecretRedactor.sanitizeURL(request.url),
                statusCode: request.statusCode,
                timestamp: request.timestamp,
                snippet: request.snippet.map(SecretRedactor.redact)
            )
        }
        return pin
    }
}

extension ActionEvent {
    func redacted() -> ActionEvent {
        ActionEvent(
            id: id,
            timestamp: timestamp,
            kind: kind,
            appName: SecretRedactor.redactLabelled(appName),
            windowTitle: windowTitle.map(SecretRedactor.redactLabelled),
            url: url.map(SecretRedactor.sanitizeURL),
            elementRole: elementRole,
            elementTitle: elementTitle.map(SecretRedactor.redactLabelled),
            summary: SecretRedactor.redactLabelled(summary)
        )
    }
}

extension KeyframeRef {
    func redacted() -> KeyframeRef {
        var keyframe = self
        keyframe.appName = SecretRedactor.redactLabelled(appName)
        keyframe.url = url.map(SecretRedactor.sanitizeURL)
        return keyframe
    }
}
