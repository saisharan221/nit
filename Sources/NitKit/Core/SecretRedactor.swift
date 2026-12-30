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

    /// Also cleans addresses without a scheme, like `/cb?code=…`, and hides what follows a label like `Password: …` or
    /// `My password is …`, which `redact` leaves alone since testers write that in notes.
    /// For titles, speech, what other apps call their windows, and everything that is exported: there a wrong guess costs
    /// one word and a missed one shows a password.
    static func redactLabelled(_ text: String) -> String {
        var texts = [
            sanitizingRelativeURLs(in: redact(text))
                .replacingOccurrences(of: labelledSecret, with: "$1\(placeholder)", options: .regularExpression),
        ]
        hideSpokenSecrets(in: &texts)
        return texts[0]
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
        hideSpokenSecrets(in: &texts)
        return texts.map(redactLabelled)
    }

    /// Hides the second group of every match, which may run from one text into the next.
    private static func hide(_ pattern: NSRegularExpression, in texts: inout [String], onlyAcrossTexts: Bool = true) {
        let (joined, ranges) = joined(texts)
        for match in pattern.matches(in: joined, range: NSRange(joined.startIndex..., in: joined)).reversed() {
            // One within a single text is found again there, however long its quote is.
            if onlyAcrossTexts, ranges.contains(where: { NSIntersectionRange($0, match.range) == match.range }) { continue }
            if pattern === detachedValue, !isSensitiveParameter((joined as NSString).substring(with: match.range(at: 1))) { continue }
            replace(match.range(at: 2), in: &texts, at: ranges)
        }
    }

    /// The texts one after the other, and where each of them is.
    private static func joined(_ texts: [String]) -> (text: String, ranges: [NSRange]) {
        var ranges: [NSRange] = []
        for text in texts {
            ranges.append(NSRange(location: ranges.last.map { $0.upperBound + 1 } ?? 0, length: text.utf16.count))
        }
        return (texts.joined(separator: "\n"), ranges)
    }

    private static func replace(_ secret: NSRange, in texts: inout [String], at ranges: [NSRange]) {
        for index in texts.indices {
            let part = NSIntersectionRange(ranges[index], secret)
            guard part.length > 0 else { continue }
            let local = NSRange(location: part.location - ranges[index].location, length: part.length)
            texts[index] = (texts[index] as NSString).replacingCharacters(in: local, with: placeholder)
        }
    }

    /// Hides what is said after `my password is`, unless that is about the password, like `hidden` or `8 characters long`.
    private static func hideSpokenSecrets(in texts: inout [String]) {
        let (joined, ranges) = joined(texts)
        for match in SpokenSecret.label.matches(in: joined, range: NSRange(joined.startIndex..., in: joined)).reversed() {
            if let secret = SpokenSecret.range(after: match, in: joined) { replace(secret, in: &texts, at: ranges) }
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

    fileprivate static func looksRandom(_ text: String) -> Bool {
        text.count >= 20 || text.contains(where: \.isNumber) || text.contains(/[a-z][A-Z]/)
    }

    /// Where a label with anything in front of it, like `my-api_key`, starts. `\b` would also try after every hyphen, which
    /// takes seconds on a few thousand characters like `a-a-a-…`.
    fileprivate static let labelStart = #"(?<![\w-])"#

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
        return label + #"(?!\[REDACTED\])("# + quoted(length: quoteLength) + #"|\S+)"#
    }

    fileprivate static func quoted(length: String) -> String {
        let quotes = [#""[^"]"#, #"“[^”]"#, #"'(?:[^']|'(?=\w))"#, #"‘(?:[^’]|’(?=\w))"#]
        return zip(quotes, ["\"", "”", #"'(?!\w)"#, #"’(?!\w)"#]).map { $0 + length + $1 }.joined(separator: "|")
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

// MARK: - Said out loud

/// Tells `the password is hunter2` from `the password is hidden`. After such a label comes either the secret or one of
/// the words people describe a field with, so any other word is taken for the secret.
private enum SpokenSecret {
    /// 1: a password or code. 2: `pin` alone, which in Renn is mostly something else. Neither for a key or token.
    /// 3: `’s`. 4: what is between the verb and the next word.
    static let label = try! NSRegularExpression(
        pattern: "(?i)\(SecretRedactor.labelStart)" + #"(?:([\w-]*(?:pass[\s-]?(?:words?|codes?|phrases?)|passwd)"#
            + #"|(?:pin|security|verification|access|login|recovery|one[\s-]time)[\s-](?:code|number)|pincode|otp)|(pin)"#
            + #"|[\w-]*(?:(?:api|secret|private|access)[\s_-]?key|token|secret))"#
            + #"(?:\s+here|\s+(?:for|to|of|on|I|we|you)(?:\s+[\w'’@.-]*[\w'’]){1,4}?)?(?:,?\s+(?:it|which))?"#
            + #"(?:(['’]s)|\s+(?:is|was|are|were|equals|(?:will|would|should|must|has\s+to)\s+be))([\s,:;.…–—-]+)"#
    )
    private static let word = try! NSRegularExpression(pattern: #"\S+"#)
    private static let quote = try! NSRegularExpression(pattern: SecretRedactor.quoted(length: "{0,200}"))

    /// Which part of the text after a label is the secret, if any.
    static func range(after match: NSTextCheckingResult, in joined: String) -> NSRange? {
        let text = joined as NSString
        let isPassword = match.range(at: 1).length > 0
        let isPin = match.range(at: 2).length > 0
        let isPhrase = text.substring(with: match.range).lowercased().contains("phrase")
        // Less so in `the password’s label` and `That’s what the password is. Next, …`
        let isCertain = isPassword && match.range(at: 3).length == 0
            && text.substring(with: match.range(at: 4)).count(where: { $0 == "." }) != 1
        func isSecret(_ words: some Collection<Word>) -> Bool {
            words.contains { !$0.isTalk } && (isCertain || words.contains { $0.isRandom && (isPassword || $0.text.count >= 8) })
        }

        let rest = NSRange(location: match.range.upperBound, length: text.length - match.range.upperBound)
        if !isPin, let quoted = quote.firstMatch(in: joined, options: .anchored, range: rest)?.range {
            let words = word.matches(in: joined, range: quoted).compactMap { Word($0.range, in: text) }
            return isSecret(words) ? quoted : nil
        }
        var words: [Word] = []
        // `Now!` is the secret only if nothing after it is.
        var exclaimed: Word?
        word.enumerateMatches(in: joined, range: rest) { found, _, stop in
            guard let found, let next = Word(found.range, in: text) else {
                if let found, text.substring(with: found.range).contains("REDACTED") { exclaimed = nil }
                return stop.pointee = true
            }
            if words.isEmpty, next.leadsUp {
                if next.text.contains("!") { exclaimed = next }
                return
            }
            words.append(next)
            if next.endsPhrase || words.count == 12 { stop.pointee = true }
        }
        let fallback = exclaimed.flatMap { !isPin && isSecret([$0]) ? $0.range : nil }
        guard let first = words.first else { return fallback }

        let spelled = words.prefix { $0.characters > 0 }
        let isAmount = words.dropFirst(spelled.count).first.map { units.contains($0.plain) } ?? false
        if !isAmount, spelled.reduce(0, { $0 + $1.characters }) >= (isPassword ? 3 : 4) {
            return NSUnionRange(first.range, spelled.last!.range)
        }
        let secret = isPhrase ? words.prefix { !joining.contains($0.plain) } : words.prefix(1)
        guard !isPin, spelled.isEmpty || first.text.contains("!"), isSecret(secret) else { return fallback }
        // `Hunter 2`
        let more = words.dropFirst(secret.count).prefix { $0.characters > 0 || $0.isRandom }
        return NSUnionRange(first.range, (more.last ?? secret.last!).range)
    }

    private struct Word {
        private static let opening = CharacterSet(charactersIn: "([{\"'“‘")
        private static let closing = CharacterSet(charactersIn: ".,;:?)]}\"'”’…")

        let text: String
        let range: NSRange
        /// What follows is about something else.
        let endsPhrase: Bool

        /// Nil for what isn't a word, or is hidden already.
        init?(_ range: NSRange, in joined: NSString) {
            let raw = joined.substring(with: range) as NSString
            let start = raw.rangeOfCharacter(from: Self.opening.inverted).location
            let end = raw.rangeOfCharacter(from: Self.closing.inverted, options: .backwards)
            guard start != NSNotFound, end.location != NSNotFound, start < end.upperBound else { return nil }
            text = raw.substring(with: NSRange(location: start, length: end.upperBound - start))
            self.range = NSRange(location: range.location + start, length: end.upperBound - start)
            endsPhrase = raw.substring(from: end.upperBound).contains { ".;:?…".contains($0) }
            guard text.contains(where: { $0.isLetter || $0.isNumber }), !text.contains("REDACTED") else { return nil }
        }

        /// Without the dashes and `!` of a transcript. The rest stays, so `One12345!` is never taken for `one`.
        var plain: String { text.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "!-–—")) }
        /// `um` or `now`, with the secret still to come.
        var leadsUp: Bool {
            let plain = plain
            guard plain.allSatisfy({ $0.isLetter || $0 == "-" }) else { return false }
            return leadingUp.contains(plain) || SentenceEnd.isFiller(Substring(plain))
        }
        /// How many are spelled out by `four`, `4`, `48-21` or `x`. None for an ordinary word.
        var characters: Int {
            let plain = plain
            if plain.allSatisfy({ $0.isNumber || ",.:-".contains($0) }) { return plain.count(where: \.isNumber) }
            return numbers.contains(plain) || plain.count == 1 && text != "I" && text != "a" ? 1 : 0
        }
        /// Not in `8`, `12px` or `H1`.
        var isRandom: Bool {
            SecretRedactor.looksRandom(text) && text.range(
                of: #"^(?:\d{1,2}|\d+(?:[.,]\d+)?(?:px|pt|r?em|%|x|m?s|st|nd|rd|th|k|dp|[vd]?[hw]|cm|mm|min)|h[1-6])$"#,
                options: [.regularExpression, .caseInsensitive]
            ) == nil
        }
        /// Says something about the password.
        var isTalk: Bool {
            if text.contains(where: \.isNumber), !isRandom { return true }
            let plain = text.replacingOccurrences(of: #"(?:['’](?:s|t|re|ll|ve|d)|!+)$"#, with: "", options: .regularExpression)
            let parts = plain.split { "-/.".contains($0) }
            // `case-sensitive`, but not `hunter2-red` or `horse-battery-red`
            let isCompound = parts.count == 2 && parts.allSatisfy { $0.allSatisfy(\.isLetter) }
            return !parts.isEmpty && (isCompound ? parts.suffix(1) : parts).allSatisfy(describes)
        }

        private func describes(_ part: Substring) -> Bool {
            let lowercased = part.lowercased()
            if [joining, describing, units].contains(where: { $0.contains(lowercased) }) { return true }
            // Not a name, like `Sterling`.
            return part.count > 4 && part.allSatisfy(\.isLetter) && text.first?.isLowercase == true
                && endings.contains { lowercased.hasSuffix($0) }
        }
    }

    // MARK: Words

    private static func list(_ words: String) -> Set<String> { Set(words.split(whereSeparator: \.isWhitespace).map(String.init)) }

    private static let numbers = list("zero oh one two three four five six seven eight nine ten")
    private static let units = list("""
        character characters char chars digit digits letter letters word words symbol symbols number numbers px pixel pixels
        point points pt percent time times line lines row rows column columns step steps second seconds minute minutes hour
        hours day days week weeks month months year years
        """)
    /// Said before either.
    private static let leadingUp = list("""
        like just now still actually literally currently always sometimes often basically simply probably maybe set to called
        """)
    private static let joining = list("""
        to a an the this that these those it its it's it’s i my your our their his her we you they and or but nor so if when
        while where which who what why how because then than as at by for from in into of off on onto out over under up down
        with within without above across after against around before behind below beneath beside between beyond during
        inside near next outside past through until not no never also only even too very quite rather really pretty super
        way more most less least much many almost nearly about both all every some any each same such there here again
        already yet ever is was are were be been being has have had do does did can could will would should must may might
        """)
    /// How people describe a field, apart from words that end like one of `endings`.
    private static let describing = list("""
        hidden shown show hide broken gone cut stuck written overwritten frozen chosen given taken wrong right correct incorrect invalid
        valid empty blank missing visible invisible plain text plaintext clear required masked encrypted expired dots stars
        asterisks bullets short long small big large tiny huge tall wide narrow thin thick bold italic light dark bright dim
        faint crisp sharp gray grey red green blue black white orange yellow purple pink teal weak strong bad good great fine
        ok okay okey weird odd strange ugly nice confusing optional mandatory old new outdated stale unknown unclear illegible
        different similar identical equal consistent inconsistent redundant irrelevant persistent apparent transparent opaque
        separate available unavailable present absent active inactive disabled enabled live readonly sensitive insensitive
        secure insecure safe unsafe unique random normal temporary permanent public private exposed left center centre top
        bottom middle high low higher lower bigger smaller larger longer shorter wider close far back forth first second third
        last apart together everywhere anywhere nowhere somewhere vertical horizontal diagonal square round flat uneven offset
        upside null nil undefined nan none true false default json base64 md5 sha1 sha256 sha512 utf8 bcrypt scrypt argon2
        argon2id oauth2 fuzzy blurry jagged choppy laggy slow fast quick jumpy glitchy flaky buggy messy sloppy heavy easy hard
        tricky important crucial necessary common simple complex fun easier harder better worse best worst supposed meant reset
        sent kept lost found seen known read put hit lit split spread due ready done free full half double single
        """)
    private static let endings = ["ed", "ing", "ly", "able", "ible", "less", "ful", "ous", "ive"]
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
