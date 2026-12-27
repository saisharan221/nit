import AppKit
import SwiftUI
import Testing
@testable import NitKit

@MainActor
private final class MenuState: ObservableObject {
    @Published var live: LiveSessionStatus?
    @Published var recents: [SessionSummary] = []
    @Published var error: String?
    var isTrusted = true
    lazy var permissions = PermissionsManager(hasScreenRecording: { [unowned self] in isTrusted }, hasAccessibility: { [unowned self] in isTrusted })
    /// Called by Start Session.
    var dismiss: () -> Void = {}

    func setRecents(_ count: Int) {
        recents = (0..<count).map {
            SessionSummary(
                session: QASession(id: "\($0)", startedAt: Date(timeIntervalSince1970: 0)),
                directory: URL(filePath: "/nowhere"), totalBytes: 0
            )
        }
    }

    var view: MenuBarView {
        MenuBarView(
            permissions: permissions, liveSession: live, recentSessions: recents, errorMessage: error,
            onStartSession: { [weak self] in self?.dismiss() }, onEndSession: {}, onPinIssue: {}, onOpenReview: { _ in },
            onCopyBrief: { _ in Task { true } }, onDeleteSession: { _ in }, onOpenSettings: {}, onOpenWelcomeGuide: {}, onQuit: {}
        )
    }
}

private struct Menu: View {
    @ObservedObject var state: MenuState
    var body: some View { state.view }
}

@MainActor
@Suite(.serialized) struct MenuBarPanelTests {
    /// Off every screen, so nothing shows while testing.
    private static let anchor = NSRect(x: -30000, y: -20000, width: 30, height: 24)
    private static let visible = NSRect(x: -30500, y: -22000, width: 2000, height: 2000)

    private func makePanel(_ state: MenuState) -> MenuBarPanelController {
        MenuBarPanelController(onOpen: { state.permissions.refresh() }) { dismiss in
            state.dismiss = dismiss
            return AnyView(Menu(state: state))
        }
    }

    /// Measured apart from the panel, in a window like it: text heights depend on the pixels of the screen.
    private func contentHeight(_ state: MenuState) -> CGFloat {
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -21000, width: 320, height: 100), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: state.view)
        window.contentView = host
        return host.fittingSize.height.rounded(.up)
    }

    /// The panel is exactly as tall as its content, still hangs from the menubar, and is painted from edge to edge.
    private func expectFit(_ controller: MenuBarPanelController, _ state: MenuState, _ step: Comment) async throws {
        let height = contentHeight(state)
        for _ in 0..<200 where controller.panel?.frame.height != height { try await Task.sleep(for: .milliseconds(5)) }
        let panel = try #require(controller.panel, step)
        #expect(panel.frame.height == height, step)
        #expect(panel.frame.width == 320, step)
        #expect(panel.frame.maxY == Self.anchor.minY - 4, step)
        let host = try #require(panel.contentView, step)
        host.layoutSubtreeIfNeeded()
        let image = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds), step)
        host.cacheDisplay(in: host.bounds, to: image)
        for y in [2, image.pixelsHigh / 2, image.pixelsHigh - 3] {
            #expect(image.colorAt(x: image.pixelsWide / 2, y: y)?.alphaComponent == 1, step)
        }
    }

    @Test func fitsItsContentThroughEveryChangeWhileOpen() async throws {
        let state = MenuState()
        state.isTrusted = false
        let controller = makePanel(state)
        controller.open(below: Self.anchor, in: Self.visible)
        defer { controller.close() }
        try await expectFit(controller, state, "permissions missing")
        let tallest = try #require(controller.panel).frame.height
        state.isTrusted = true
        state.permissions.refresh()
        try await expectFit(controller, state, "permissions granted")
        #expect(contentHeight(state) < tallest)
        for count in [1, 5, 1, 0] {
            state.setRecents(count)
            try await expectFit(controller, state, "\(count) sessions")
        }
        state.live = LiveSessionStatus(startedAt: Date())
        try await expectFit(controller, state, "recording")
        state.live = nil
        state.setRecents(1)
        try await expectFit(controller, state, "idle again")
        state.error = "Something went wrong, and saying so takes more than a single line in this narrow panel."
        try await expectFit(controller, state, "error")
        state.error = nil
        try await expectFit(controller, state, "error gone")
    }

    /// The bug: a height from an earlier opening was kept, with the shorter content centered in it.
    @Test func neverKeepsAHeightFromAnEarlierOpening() async throws {
        let state = MenuState()
        state.isTrusted = false
        let controller = makePanel(state)
        controller.open(below: Self.anchor, in: Self.visible)
        let before = try #require(controller.panel).frame.height
        controller.close()
        #expect(controller.panel == nil)

        state.isTrusted = true
        state.setRecents(1)
        controller.open(below: Self.anchor, in: Self.visible)
        defer { controller.close() }
        // Right from the first frame, permissions included.
        let height = try #require(controller.panel).frame.height
        #expect(height == contentHeight(state) && height < before)
        try await expectFit(controller, state, "reopened")
    }

    @Test func actionsAndEscapeTakeItOffTheScreenAtOnce() throws {
        let state = MenuState()
        let controller = makePanel(state)
        controller.open(below: Self.anchor, in: Self.visible)
        let first = try #require(controller.panel)
        #expect(first.isVisible && first.canBecomeKey && first.styleMask.contains(.nonactivatingPanel))
        state.dismiss()
        #expect(controller.panel == nil && !first.isVisible)

        controller.open(below: Self.anchor, in: Self.visible)
        let second = try #require(controller.panel)
        second.cancelOperation(nil)
        #expect(controller.panel == nil && !second.isVisible)
    }

    @Test func staysOnTheScreen() {
        let screen = NSRect(x: 0, y: 0, width: 1000, height: 800)
        let size = CGSize(width: 320, height: 200)
        let frame = { MenuBarPanelController.frame(for: size, below: NSRect(x: $0, y: 800, width: 30, height: 24), in: screen) }
        #expect(frame(500) == NSRect(x: 500, y: 596, width: 320, height: 200))
        #expect(frame(980).maxX == 992)
        #expect(frame(-50).minX == 8)
        let fraction = MenuBarPanelController.frame(
            for: CGSize(width: 320, height: 200.3), below: NSRect(x: 500, y: 800, width: 30, height: 24), in: screen
        )
        #expect(fraction.height == 201 && fraction.maxY == 796)
    }

    /// Too short for five sessions and an error: the panel fills the screen, and the footer is on it.
    @Test func keepsTheFooterOnAShortScreen() async throws {
        let state = MenuState()
        state.isTrusted = false
        state.setRecents(5)
        let short = NSRect(x: -30500, y: Self.anchor.minY - 300, width: 2000, height: 300)
        let controller = makePanel(state)
        controller.open(below: Self.anchor, in: short)
        defer { controller.close() }
        #expect(contentHeight(state) > 300)
        for _ in 0..<20 { try await Task.sleep(for: .milliseconds(5)) }
        let panel = try #require(controller.panel)
        #expect(panel.frame.height == 284 && panel.frame.minY >= short.minY && panel.frame.maxY <= Self.anchor.minY)
        let host = try #require(panel.contentView)
        #expect(host.fittingSize.height == 284)
        #expect(scrollView(in: host) != nil)

        // The footer's row looks the same as at the bottom of a panel with room for everything.
        let footer = try pixels(of: host, bottom: 36)
        controller.close()
        controller.open(below: Self.anchor, in: Self.visible)
        let tall = try #require(controller.panel?.contentView)
        #expect(scrollView(in: tall) == nil)
        #expect(try pixels(of: tall, bottom: 36) == footer)
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        view as? NSScrollView ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    private func pixels(of view: NSView, bottom height: Int) throws -> [NSColor?] {
        view.layoutSubtreeIfNeeded()
        let image = try #require(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: image)
        let scale = image.pixelsHigh / Int(view.bounds.height)
        return (image.pixelsHigh - height * scale..<image.pixelsHigh).flatMap { y in
            stride(from: 20, to: image.pixelsWide - 20, by: 2).map { image.colorAt(x: $0, y: y) }
        }
    }

    // MARK: Clicks

    @Test func onlyTheClickThatClosedThePanelIsIgnored() throws {
        let controller = makePanel(MenuState())
        defer { controller.close() }
        var mouse = (location: NSPoint(x: Self.anchor.midX, y: Self.anchor.midY), clicks: UInt32(1))
        controller.mouse = { mouse }
        let click = { controller.itemClicked(at: Self.anchor, in: Self.visible) }
        let resign = { controller.windowDidResignKey(Notification(name: NSWindow.didResignKeyNotification)) }

        click()
        #expect(controller.panel != nil)
        // The next click on the item takes the focus first, then arrives.
        mouse.clicks = 2
        resign()
        click()
        #expect(controller.panel == nil)
        // Any later one opens it, however soon.
        mouse.clicks = 3
        click()
        #expect(controller.panel != nil)

        // A click elsewhere, and right after it one on the item.
        mouse = (NSPoint(x: 0, y: 0), 4)
        resign()
        #expect(controller.panel == nil)
        mouse = (NSPoint(x: Self.anchor.midX, y: Self.anchor.midY), 5)
        click()
        #expect(controller.panel != nil)

        // The focus went away without a click while the mouse rests on the item.
        resign()
        mouse.clicks = 6
        click()
        #expect(controller.panel != nil)
    }
}
