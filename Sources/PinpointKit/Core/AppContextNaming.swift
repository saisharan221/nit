import Foundation

/// Names what was being tested. In a browser that is the site, never the browser.
enum AppContextNaming {
    // MARK: Browsers

    private static let browserNames: Set = [
        "strawberry", "arc", "google chrome", "chrome", "google chrome for testing", "chromium", "safari",
        "safari technology preview", "firefox", "firefox developer edition", "brave browser", "brave", "microsoft edge",
        "edge", "dia", "zen", "zen browser", "orion", "vivaldi", "opera", "waterfox", "comet",
    ]

    static func isBrowser(appName: String?, bundleID: String? = nil) -> Bool {
        if BrowserURLReader.isSupported(bundleID: bundleID) { return true }
        let name = (appName ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return browserNames.contains(name.replacing(/\ (?:beta|canary|dev|nightly)$/, with: ""))
    }

    /// What a step says without the browser it happened in. Nil when that was all it said.
    static func summaryWithoutBrowser(of step: ActionEvent) -> String? {
        guard isBrowser(appName: step.appName) else { return step.summary }
        guard step.kind != .appSwitch, step.kind != .pin else { return nil }
        let browser = " in \(step.appName)"
        return step.summary.hasSuffix(browser) ? String(step.summary.dropLast(browser.count)) : step.summary
    }

    /// A window title without the browser some browsers put in it. Nil when that was all it said.
    static func titleWithoutBrowser(_ title: String) -> String? {
        let parts = title.split(separator: separator).filter { !isBrowser(appName: String($0)) }
        return parts.isEmpty ? nil : parts.joined(separator: " | ")
    }

    /// Whether `title` names a browser that `speech` doesn't. "Chrome" said out loud also covers "Google Chrome".
    static func namesUnspokenBrowser(_ title: String, speech: String) -> Bool {
        let spoken = browsers(in: speech)
        return browsers(in: title).contains { name in !spoken.contains { name.contains($0) || $0.contains(name) } }
    }

    private static func browsers(in text: String) -> [String] {
        let words = " " + text.lowercased().split { !$0.isLetter && !$0.isNumber }.joined(separator: " ") + " "
        return browserNames.filter { words.contains(" \($0) ") }
    }

    // MARK: Products

    /// Where something happened, as recorded.
    struct Place {
        let appName: String
        var windowTitle: String?
        var url: String?
    }

    /// The native apps and websites in `places`, most used first. Redacted.
    static func productNames(in places: [Place]) -> [String] {
        var counts: [String: Int] = [:]
        for place in places where !isBrowser(appName: place.appName) && !["", "Unknown"].contains(place.appName) {
            let name = SecretRedactor.redactLabelled(place.appName)
            if !name.contains(SecretRedactor.placeholder) { counts[name, default: 0] += 1 }
        }
        let pages = places.filter { isBrowser(appName: $0.appName) }.map(Page.init)
        for pages in Dictionary(grouping: pages, by: \.site).values {
            if let name = siteName(of: pages) { counts[name, default: 0] += pages.count }
        }
        return counts.sorted { ($1.value, $0.key) < ($0.value, $1.key) }.map(\.key)
    }

    private struct Page {
        /// The site as its address spells it, or the local server it ran on.
        let site: String?
        let hostName: String?
        let segments: [String]

        init(_ place: Place) {
            let address = place.url.map(SecretRedactor.sanitizeURL).flatMap(URLComponents.init(string:))
            let host = address.flatMap { ["http", "https"].contains($0.scheme?.lowercased()) ? $0.host : nil }
            hostName = host.flatMap(AppContextNaming.productName(fromHost:))
            site = hostName ?? host.map { "\($0):\(address?.port ?? 80)" }
            segments = AppContextNaming.segments(of: place.windowTitle ?? "")
        }
    }

    /// The part of the page titles that matches the address, else the part that recurs, else the last one, where sites
    /// put their name. Titles of a single part name the page rather than the site, so the address goes before them.
    private static func siteName(of pages: [Page]) -> String? {
        let titles = Array(Set(pages.map(\.segments))).sorted { $0.joined() < $1.joined() }
        let hostName = pages.first?.hostName
        if let host = hostName.map(compact) {
            let segments = titles.flatMap(\.self)
            if let exact = segments.first(where: { compact($0) == host }) { return exact }
            let similar = segments.filter { compact($0).count >= 3 && (compact($0).contains(host) || host.contains(compact($0))) }
            if let shortest = similar.min(by: { $0.count < $1.count }) { return shortest }
        }
        let branded = titles.filter { $0.count > 1 }
        let candidates = branded.flatMap { title in
            title.enumerated().map { part in
                (name: part.element, uses: branded.count { $0.contains(part.element) }, isLast: part.offset == title.count - 1)
            }
        }
        let best = candidates.max { ($0.uses, $0.isLast ? 1 : 0) < ($1.uses, $1.isLast ? 1 : 0) }
        return best?.name ?? hostName ?? titles.first { !$0.isEmpty }?.first
    }

    /// The brand in a page title like "Project | Videntic". Nil when nothing in it could be one.
    static func productName(fromWindowTitle title: String) -> String? { segments(of: title).last }

    /// "Videntic" for `app.videntic.com`. Nil for local servers, raw addresses and tunnels, whose hosts name no product.
    static func productName(fromHost host: String) -> String? {
        var labels = host.lowercased().split(separator: ".").map(String.init)
        guard labels.count > 1, !host.contains(":"), !labels.allSatisfy({ $0.allSatisfy(\.isNumber) }) else { return nil }
        let suffix = labels.removeLast()
        guard suffix != "localhost" else { return nil }
        // `acme.co.uk`, and sites that live on someone else's domain, like `acme.vercel.app`.
        if labels.count > 1,
           suffix.count == 2 && ["co", "com", "org", "net", "ac", "gov", "edu"].contains(labels.last)
            || sharedDomains.contains("\(labels[labels.count - 1]).\(suffix)") {
            labels.removeLast()
        }
        guard let label = labels.last, !["ngrok", "ngrok-free", "trycloudflare"].contains(label) else { return nil }
        let words = label.split(separator: "-").map { $0.prefix(1).uppercased() + $0.dropFirst() }
        let name = words.joined(separator: " ")
        return words.count <= 3 && isProductName(name) ? name : nil
    }

    private static let sharedDomains: Set = [
        "vercel.app", "netlify.app", "pages.dev", "workers.dev", "github.io", "web.app", "herokuapp.com", "fly.dev",
        "onrender.com", "railway.app",
    ]

    private static var separator: Regex<Substring> { /\s*[|—]\s*|\s+[-–·•]\s+/ }

    /// Redacted before it is split, so no part of a secret can end up in a name.
    private static func segments(of title: String) -> [String] {
        SecretRedactor.redactLabelled(title)
            .replacing(/^\(\d+\+?\)\s*/, with: "")
            .split(separator: separator)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter(isProductName)
    }

    /// Leaves out generic page names, browsers, addresses, and anything too long to be a name.
    private static func isProductName(_ text: String) -> Bool {
        let words = text.split(whereSeparator: \.isWhitespace)
        let isAddress = words.count == 1
            && (text.contains("/") || text.contains(/:\d/) || text.lowercased() == "localhost" || text.count { $0 == "." } > 1)
        return text.contains(where: \.isLetter) && words.count <= 4 && text.count <= 40 && !isAddress
            && !text.contains("@") && !text.contains(SecretRedactor.placeholder)
            && !genericNames.contains(text.lowercased()) && !isBrowser(appName: text)
    }

    private static let genericNames: Set = [
        "project", "projects", "home", "homepage", "dashboard", "overview", "settings", "login", "log in", "sign in",
        "sign up", "tab", "new tab", "start page", "untitled", "loading", "loading...", "loading…", "app", "index",
        "private browsing", "incognito",
    ]

    private static func compact(_ text: String) -> String { text.lowercased().filter { $0.isLetter || $0.isNumber } }
}
