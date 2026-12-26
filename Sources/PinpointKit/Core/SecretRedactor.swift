import Foundation

public enum SecretRedactor {
    public static let placeholder = "[REDACTED]"

    // MARK: URLs

    /// Drops credentials and sensitive parameters from the query and fragment, then scrubs what remains.
    public static func sanitizeURL(_ string: String) -> String {
        guard var components = URLComponents(string: string) else {
            return redact(String(string.prefix { $0 != "?" && $0 != "#" }))
        }
        components.user = nil
        components.password = nil
        components.percentEncodedQuery = components.percentEncodedQuery.flatMap(strippingSensitivePairs)
        components.percentEncodedFragment = components.percentEncodedFragment.flatMap(sanitizeFragment)
        return redact(components.string ?? "")
    }

    public static func isSensitiveParameter(_ name: String) -> Bool {
        let normalized = (name.removingPercentEncoding ?? name).lowercased().filter { $0 != "_" && $0 != "-" }
        return sensitiveNames.contains(normalized) || sensitiveFragments.contains { normalized.contains($0) }
    }

    private static let sensitiveNames: Set = [
        "key", "auth", "authorization", "jwt", "session", "sessionid", "sid", "code", "sig", "bearer",
    ]
    private static let sensitiveFragments = [
        "token", "secret", "password", "passwd", "apikey", "signature", "credential",
    ]

    private static func strippingSensitivePairs(_ query: String) -> String? {
        let kept = query.split(separator: "&").filter { pair in
            !isSensitiveParameter(String(pair.prefix { $0 != "=" }))
        }
        return kept.isEmpty ? nil : kept.joined(separator: "&")
    }

    /// Handles OAuth-style `#access_token=…` and SPA-style `#/route?token=…`; plain anchors pass through.
    private static func sanitizeFragment(_ fragment: String) -> String? {
        guard let queryStart = fragment.firstIndex(of: "?") else {
            return fragment.contains("=") ? strippingSensitivePairs(fragment) : fragment
        }
        let route = String(fragment[..<queryStart])
        let query = strippingSensitivePairs(String(fragment[fragment.index(after: queryStart)...]))
        return query.map { "\(route)?\($0)" } ?? route
    }

    // MARK: Free text

    /// Replaces recognizable secrets in arbitrary text with `[REDACTED]`.
    public static func redact(_ text: String) -> String {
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
        Rule(#"\bsk[-_](?=[A-Za-z_-]*\d)[A-Za-z0-9_-]{8,}"#),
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
