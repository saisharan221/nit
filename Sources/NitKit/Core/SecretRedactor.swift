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
    private static let protectedPlaceholder = "RENN_REDACTED_PLACEHOLDER"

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
        // First, since the address that gives such a value away loses its parameter next.
        var texts = [text]
        hide(detachedValue, in: &texts, onlyAcrossTexts: false)
        return redactTokens(sanitizingEmbeddedURLs(in: texts[0]))
    }

    /// Also cleans addresses without a scheme, like `/cb?code=…`, and hides what follows a label like `Password: …`, which `redact` leaves alone since testers write that in notes.
    /// For titles, speech, what other apps call their windows, and everything that is exported: there a wrong guess costs
    /// one word and a missed one shows a password.
    static func redactLabelled(_ text: String) -> String {
        sanitizingRelativeURLs(in: redact(text)).replacingOccurrences(of: labelledSecret, with: "$1\(placeholder)", options: .regularExpression)
    }

    /// For texts that follow each other, like the segments of a transcript: also hides a secret whose label or first
    /// words are in an earlier one. Returns one text for each.
    static func redactLabelled(_ texts: [String]) -> [String] {
        var texts = texts
        // Before anything is taken out that shows where the rest of a secret is.
        for pattern in [detachedValue, assignedSecret, bearerToken] { hide(pattern, in: &texts) }
        hideBrokenSecrets(in: &texts)
        texts = texts.map(redact)
        hide(secretAcrossTexts, in: &texts)
        return texts.map(redactLabelled)
    }

    /// Hides the second group of every match, which may run from one text into the next.
    private static func hide(_ pattern: NSRegularExpression, in texts: inout [String], onlyAcrossTexts: Bool = true) {
        var ranges: [NSRange] = []
        for text in texts {
            ranges.append(NSRange(location: ranges.last.map { $0.upperBound + 1 } ?? 0, length: text.utf16.count))
        }
        let joined = texts.joined(separator: "\n")
        for match in pattern.matches(in: joined, range: NSRange(joined.startIndex..., in: joined)).reversed() {
            // One within a single text is found again there, however long its quote is.
            if onlyAcrossTexts, ranges.contains(where: { NSIntersectionRange($0, match.range) == match.range }) { continue }
            if pattern === detachedValue, !isSensitiveParameter((joined as NSString).substring(with: match.range(at: 1))) { continue }
            for index in texts.indices {
                let part = NSIntersectionRange(ranges[index], match.range(at: 2))
                guard part.length > 0 else { continue }
                let local = NSRange(location: part.location - ranges[index].location, length: part.length)
                texts[index] = (texts[index] as NSString).replacingCharacters(in: local, with: placeholder)
            }
        }
    }

    /// Hides secrets that were cut in two, like `sk-ant-abc` and `def123`, along with the rest of an address's parameter.
    private static func hideBrokenSecrets(in texts: inout [String]) {
        var hidden = texts.map { _ in IndexSet() }
        // The unbroken characters that the texts so far end in, and where each part of them is.
        var tail = ""
        var parts: [(text: Int, range: NSRange)] = []
        for (index, text) in texts.enumerated() {
            let words = word.matches(in: text, range: NSRange(text.startIndex..., in: text)).map(\.range)
            guard let first = words.first, let last = words.last else { continue }
            let head = (text as NSString).substring(with: first)
            var start = 0
            let starts = parts.map { part in
                defer { start += part.range.length }
                return start
            }
            let secrets = tail.isEmpty ? [] : brokenSecrets(in: tail, startingAt: starts, continuedBy: head)
            start = 0
            for part in parts + [(index, first)] {
                for secret in secrets {
                    let shared = NSIntersectionRange(secret, NSRange(location: start, length: part.range.length))
                    guard shared.length > 0 else { continue }
                    let location = shared.location - start + part.range.location
                    hidden[part.text].insert(integersIn: location..<location + shared.length)
                }
                start += part.range.length
            }
            if words.count > 1 { (tail, parts) = ("", []) }
            tail += (text as NSString).substring(with: last)
            parts.append((index, last))
        }
        for index in texts.indices {
            for range in hidden[index].rangeView.reversed() {
                texts[index] = (texts[index] as NSString).replacingCharacters(in: NSRange(range), with: placeholder)
            }
        }
    }

    /// Where `tail + head` holds a secret that neither holds all of.
    /// - Parameter starts: Where each text's part of `tail` starts. A key can start there even right after a letter,
    ///   like `sk-ant-abc` after a text that ends in `key`.
    private static func brokenSecrets(in tail: String, startingAt starts: [Int], continuedBy head: String) -> [NSRange] {
        var head = head
        while let last = head.last, trailingPunctuation.contains(last) { head.removeLast() }
        let joined = tail + head
        let whole = NSRange(location: 0, length: joined.utf16.count)
        let cut = tail.utf16.count
        // A secret that could end where the text does is only taken to go on if it looks unfinished, or the rest random.
        let goesOn = "-_%=+/~".contains(tail.last ?? " ")
            || looksRandom(head) && !trailingPunctuation.contains(tail.last ?? " ")
        var secrets: [NSRange] = []
        for match in parameter.matches(in: joined, range: whole) where match.range.location < cut && match.range.upperBound > cut {
            let value = match.range(at: 2)
            guard isSensitiveParameter((joined as NSString).substring(with: match.range(at: 1))), value.location >= cut || goesOn
            else { continue }
            // The start goes with the rest of the parameter when the address is cleaned.
            let location = max(cut, value.location)
            secrets.append(NSRange(location: location, length: value.upperBound - location))
        }
        func find(_ rule: Rule, from start: Int, options: NSRegularExpression.MatchingOptions = []) {
            let range = NSRange(location: start, length: whole.length - start)
            for match in rule.regex.matches(in: joined, options: options, range: range)
            where match.range.location < cut && match.range.upperBound > cut {
                let isWholeBefore = rule.regex.matches(in: tail, options: options, range: NSRange(location: start, length: cut - start))
                    .contains { $0.range.upperBound == cut }
                guard !isWholeBefore || goesOn else { continue }
                // After the label, if the rule has one.
                let location = match.numberOfRanges > 2 ? match.range(at: 2).upperBound : match.range.location
                secrets.append(NSRange(location: location, length: match.range.upperBound - location))
            }
        }
        for rule in rules {
            find(rule, from: 0)
            // A label may have anything in front of it, so those are all found from the start.
            guard rule.regex.numberOfCaptureGroups == 0 else { continue }
            for start in starts.dropFirst() { find(rule, from: start, options: .anchored) }
        }
        return secrets
    }

    private static func looksRandom(_ text: String) -> Bool {
        text.count >= 20 || text.contains(where: \.isNumber) || text.contains(/[a-z][A-Z]/)
    }

    /// Where a label with anything in front of it, like `my-api_key`, starts. `\b` would also try after every hyphen, which
    /// takes seconds on a few thousand characters like `a-a-a-…`.
    private static let labelStart = #"(?<![\w-])"#

    private static let word = try! NSRegularExpression(pattern: #"\S+"#)
    /// A parameter of an address, which may itself be inside another one's encoded value.
    private static let parameterName = #"(?i)(?:[?&#;]|%3F|%26|%23)([^\s=&?#;%]+)(?:=|%3D)"#
    private static let parameter = try! NSRegularExpression(pattern: parameterName + #"([^\s&#]*)"#)
    /// A parameter whose value comes after a space or line break.
    private static let detachedValue = try! NSRegularExpression(pattern: parameterName + #"\s+(?!\[REDACTED\])(\S+)"#)
    private static let assignedSecret = try! NSRegularExpression(
        pattern: "(?i)\(labelStart)" + #"([\w-]*(?:token|secret|password|passwd|api[_-]?key|signature)"?\s*=\s*"?)(?!\[REDACTED\])([^\s"&]+)"#
    )
    private static let bearerToken = try! NSRegularExpression(
        pattern: #"(?i)\b(bearer\s+)((?=\S*\d|\S{20})[A-Za-z0-9._~+/=-]+)"#
    )

    private static let labelledSecret = labelledSecretPattern(quoteLength: "*")
    /// A quote that is never closed must not take the rest of the transcript with it.
    private static let secretAcrossTexts = try! NSRegularExpression(pattern: labelledSecretPattern(quoteLength: "{0,200}"))

    /// An apostrophe inside a word doesn't close a single quote.
    private static func labelledSecretPattern(quoteLength: String) -> String {
        let label = "(?i)\(labelStart)" + #"([\w-]*(?:password|passwd|passcode|passphrase|secret|api[\s_-]?key|token)\s*:\s*)"#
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

    /// Starts only where a word does, so a long one is read once.
    private static let relativeURL = try! NSRegularExpression(
        pattern: #"(?<![^\s<>"'`\[\]])[^\s<>"'`\[\]?#]*+[?#](?:\[REDACTED\]|[^\s<>"'`\[\]])++"#
    )

    /// Handles what `sanitizingEmbeddedURLs` doesn't take for an address: `/cb?code=…`, `app.test/cb?code=…`, `?code=…`.
    private static func sanitizingRelativeURLs(in text: String) -> String {
        var result = text
        for match in relativeURL.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let range = Range(match.range, in: result) else { continue }
            var url = result[range]
            while let last = url.last, trailingPunctuation.contains(last) { url.removeLast() }
            guard url.contains("="), !url.contains("://"), let start = url.firstIndex(where: { $0 == "?" || $0 == "#" }) else { continue }
            let anchor = url[start...].firstIndex(of: "#") ?? url.endIndex
            let query = strippingPairs(String(url[start..<anchor].dropFirst()), depth: 0).map { "?" + $0 } ?? ""
            let fragment = sanitizeFragment(String(url[anchor...].dropFirst()), depth: 0).map { $0.isEmpty ? "" : "#" + $0 } ?? ""
            result.replaceSubrange(url.startIndex..<url.endIndex, with: url[..<start] + query + fragment)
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
        // One of those with a space in it.
        Rule(
            #"\b(?:sk-ant-|gsk_|lin_(?:api|oauth)_|(?:gh[pousr]|github_pat)_|xox[abeprs]-)"#
                + #"(?:[A-Za-z0-9_-]{0,11}\s+(?=[A-Za-z_-]*\d)[A-Za-z0-9_-]{4,}|\s+[A-Za-z0-9_-]{8,})"#
        ),
        // `password=…` and `"password": "…"`. A bare `Password: …` is left alone since testers write that in notes.
        Rule(
            "(?i)\(labelStart)" + #"([\w-]*(?:token|secret|password|passwd|api[_-]?key|signature))("?\s*=\s*"?|"\s*:\s*")(?!\[REDACTED\])[^\s"&]+"#,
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
        pin.ownText.title?.text = SecretRedactor.redactLabelled(ownText.title?.text ?? "")
        pin.ownText.note = ownText.note.map(SecretRedactor.redact)
        pin.ownText.expectedBehavior?.text = SecretRedactor.redact(ownText.expectedBehavior?.text ?? "")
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
