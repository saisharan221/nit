import Foundation
import Testing
@testable import PinpointKit

private func names(_ places: (app: String, title: String?, url: String?)...) -> [String] {
    AppContextNaming.productNames(in: places.map { .init(appName: $0.app, windowTitle: $0.title, url: $0.url) })
}

@Suite struct AppContextNamingTests {
    @Test(arguments: [
        "Strawberry", "Arc", "Google Chrome", "chrome", "Chrome Beta", "Google Chrome Canary", "Chrome Dev", "Chromium",
        "Safari", "SAFARI Technology Preview", "Firefox", "Firefox Developer Edition", "Firefox Nightly", "Brave Browser",
        "Brave", "Microsoft Edge", "Edge", "Dia", "Zen", "Zen Browser", "Orion", "Vivaldi", "Opera", "Waterfox", " Comet ",
    ])
    func knowsBrowsersByName(name: String) { #expect(AppContextNaming.isBrowser(appName: name)) }

    @Test(arguments: ["Vidcode", "Linear", "Xcode", "Figma", "Search", "Archive", "", "Beta"])
    func leavesOtherAppsAlone(name: String) { #expect(!AppContextNaming.isBrowser(appName: name)) }

    @Test func knowsBrowsersByBundleID() {
        #expect(AppContextNaming.isBrowser(appName: "Renamed", bundleID: "com.mirror-browser"))
        #expect(AppContextNaming.isBrowser(appName: nil, bundleID: "com.apple.Safari"))
        #expect(!AppContextNaming.isBrowser(appName: "Xcode", bundleID: "com.apple.dt.Xcode"))
    }

    @Test(arguments: [
        ("Strawberry", "Project | Videntic", "http://localhost:3000/project", "Highlight 1 in Videntic"),
        ("Strawberry", "localhost:3000", "http://localhost:3000", "Highlight 1"),
        ("Google Chrome", nil, nil, "Highlight 1"), ("Unknown", nil, nil, "Highlight 1"),
        ("Vidcode", "main.swift", nil, "Highlight 1 in Vidcode"),
    ] as [(String, String?, String?, String)])
    func aHighlightIsNamedAfterTheProduct(app: String, title: String?, url: String?, expected: String) {
        #expect(PinItem(index: 1, appName: app, windowTitle: title, url: url).placeTitle == expected)
    }

    @Test(arguments: [
        ("Project | Videntic", "Videntic"), ("Sira - Videntic", "Videntic"), ("Billing — Acme", "Acme"),
        ("(3) Inbox – Acme", "Acme"), ("Videntic | Dashboard", "Videntic"), ("Project | Videntic - Google Chrome", "Videntic"),
        ("Project", nil), ("New Tab", nil), ("Dashboard | Settings", nil), ("Sign-up flow", "Sign-up flow"),
        ("app.videntic.com/clients/1844?tab=actions", nil), ("localhost:3000", nil),
        ("A long headline that is no name at all", nil), ("Key ghp_window123456", nil), ("", nil),
    ] as [(String, String?)])
    func readsTheBrandFromAWindowTitle(title: String, name: String?) {
        #expect(AppContextNaming.productName(fromWindowTitle: title) == name)
    }

    @Test(arguments: [
        ("app.videntic.com", "Videntic"), ("www.videntic.com", "Videntic"), ("staging.portal.videntic.com", "Videntic"),
        ("linear.app", "Linear"), ("shop.acme.co.uk", "Acme"), ("t.co", "T"), ("my-shop.vercel.app", "My Shop"),
        ("localhost", nil), ("app.localhost", nil), ("127.0.0.1", nil), ("192.168.1.20", nil), ("::1", nil),
        ("ab12.ngrok-free.app", nil),
    ] as [(String, String?)])
    func readsTheBrandFromAHost(host: String, name: String?) {
        #expect(AppContextNaming.productName(fromHost: host) == name)
    }

    @Test func namesTheSiteInsteadOfTheBrowser() {
        let videntic = "https://app.videntic.com/clients/1844?tab=actions"
        #expect(names(("Strawberry", "Project | Videntic", videntic)) == ["Videntic"])
        #expect(names(("Strawberry", nil, videntic)) == ["Videntic"])
        #expect(names(("Safari", "Inbox", "https://app.acme.com")) == ["Acme"])
        // The address says which part is the brand, and the title how it is written.
        #expect(names(("Arc", "GitHub - Pull requests", "https://github.com/pulls")) == ["GitHub"])
        #expect(names(("Arc", "Acme – Billing", "http://localhost:3000"), ("Arc", "Acme – Users", "http://localhost:3000")) == ["Acme"])
        #expect(names(("Google Chrome", nil, "http://localhost:3000"), ("Chrome", "New Tab", "chrome://newtab")).isEmpty)
        #expect(names(("Chrome", "Project | Videntic", "http://127.0.0.1:3000/a")) == ["Videntic"])
    }

    @Test func countsPagesOfASiteTogetherAndKeepsNativeApps() {
        let places = names(
            ("Figma", "Project | Draft", nil), ("Figma", nil, nil), ("Unknown", nil, nil),
            ("Chrome", "Project | Videntic", "https://app.videntic.com/a"), ("Chrome", nil, "https://docs.videntic.com/b"),
            ("Arc", "videntic.com/c", "https://videntic.com/c"), ("Arc", "Issue | Linear", "https://linear.app/x")
        )
        #expect(places == ["Videntic", "Figma", "Linear"])
    }

    @Test func aSessionInABrowserIsTitledAfterTheSite() {
        let url = "https://app.videntic.com/clients/1844"
        let session = QASession(
            id: "s",
            pins: [PinItem(appName: "Strawberry", windowTitle: "Project | Videntic", url: url)],
            keyframes: [.init(relativePath: "k.jpg", appName: "Strawberry", url: url, byteSize: 1)],
            recentEvents: [.init(kind: .click, appName: "Strawberry", windowTitle: "Project | Videntic", url: url, summary: "Clicked")]
        )
        #expect(SessionTitleInput(session).appNames == ["Videntic"])
        #expect(SessionTitleInput(speech: "", appNames: ["Arc", "Figma"]).appNames == ["Figma"])
        let summary = SessionSummary(session: session, directory: URL(fileURLWithPath: "/tmp/s"), totalBytes: 0)
        #expect(summary.appName == "Videntic")
    }

    @Test func highlightPromptsDontNameTheBrowserEither() {
        func step(_ kind: ActionKind, _ app: String, _ summary: String) -> ActionEvent {
            ActionEvent(kind: kind, appName: app, summary: summary)
        }
        let pin = PinItem(appName: "Strawberry", reproSteps: [
            step(.appSwitch, "Strawberry", "Switched to Strawberry"), step(.click, "Strawberry", "Clicked “Save” button in Strawberry"),
            step(.click, "Figma", "Clicked “Share” in Figma"), step(.pin, "Strawberry", "Pinned an issue in Strawberry"),
        ])
        #expect(TicketInput(pin).reproSteps == ["Clicked “Save” button", "Clicked “Share” in Figma"])
    }

    @Test(arguments: [
        ("Strawberry: Actions inbox feels clumped", "The actions inbox feels clumped.", nil),
        ("Actions inbox clumped in Google Chrome", "The actions inbox feels clumped.", nil),
        ("Videntic: Actions inbox feels clumped", "The actions inbox feels clumped.", "Videntic: Actions inbox feels clumped"),
        ("Actions inbox clumped in Safari", "In Safari the actions inbox is clumped.", "Actions inbox clumped in Safari"),
        ("Actions inbox clumped in Google Chrome", "In Chrome the actions inbox is clumped.", "Actions inbox clumped in Google Chrome"),
        ("Search archive inbox is clumped", "The search archive inbox is clumped.", "Search archive inbox is clumped"),
    ] as [(String, String, String?)])
    func rejectsABrowserNobodyMentioned(draft: String, speech: String, title: String?) async throws {
        let titler = OnDeviceTicketStructurer(availability: { .available }, generateTitle: { _ in draft })
        #expect(try await titler.summarizeSessionTitle(for: .init(speech: speech, appNames: ["Videntic"])) == title)
    }
}
