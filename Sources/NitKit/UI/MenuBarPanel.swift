import AppKit
import SwiftUI

/// The menubar item and the panel under it.
///
/// `MenuBarExtra(.window)` can keep the height of taller content it showed earlier and center what is there now in it,
/// which leaves a dark gap above and below. This panel is measured from its content before it opens and whenever that
/// changes, always hangs from the menubar, and is built anew each time so nothing carries over.
@MainActor
final class MenuBarPanelController: NSObject, NSWindowDelegate {
    private static let gap: CGFloat = 4
    private static let margin: CGFloat = 8

    private(set) var panel: NSPanel?
    private let content: (_ dismiss: @escaping () -> Void) -> AnyView
    private let onOpen: () -> Void
    private var statusItem: NSStatusItem?
    private var outsideClicks: MainActorCleanup?
    /// The menubar item and the usable part of its screen, in screen coordinates.
    private var placement = (anchor: NSRect.zero, visible: NSRect.zero)
    /// Where the mouse is, and how many times any button has been pressed, which tells two clicks apart.
    var mouse: () -> (location: NSPoint, clicks: UInt32) = {
        let clicks = [CGEventType.leftMouseDown, .rightMouseDown].map {
            CGEventSource.counterForEventType(.combinedSessionState, eventType: $0)
        }
        return (NSEvent.mouseLocation, clicks[0] &+ clicks[1])
    }
    /// The click on the item that already closed the panel by taking its focus away. That one must not reopen it.
    private var closingClick: UInt32?

    /// - Parameter onOpen: Runs before the content is built, so what it brings up to date is measured right away.
    init(onOpen: @escaping () -> Void = {}, content: @escaping (_ dismiss: @escaping () -> Void) -> AnyView) {
        self.onOpen = onOpen
        self.content = content
    }

    // MARK: Menubar item

    func setIcon(symbol: String, label: String) {
        let item = statusItem ?? makeStatusItem()
        let image = NSImage(systemSymbolName: symbol, accessibilityDescription: label)
        image?.isTemplate = true
        item.button?.image = image
        item.button?.setAccessibilityLabel(label)
    }

    private func makeStatusItem() -> NSStatusItem {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.target = self
        item.button?.action = #selector(toggle)
        item.button?.sendAction(on: [.leftMouseDown, .rightMouseDown])
        statusItem = item
        return item
    }

    @objc private func toggle() {
        guard let place = itemPlacement() else { return close() }
        itemClicked(at: place.anchor, in: place.visible)
        highlightItem()
    }

    /// Opens the panel without a click on the item. Leaves an open one alone.
    func openFromItem() {
        guard panel == nil, let place = itemPlacement() else { return }
        open(below: place.anchor, in: place.visible)
        highlightItem()
    }

    private func itemPlacement() -> (anchor: NSRect, visible: NSRect)? {
        guard let window = statusItem?.button?.window, let screen = window.screen ?? NSScreen.main else { return nil }
        return (window.frame, screen.visibleFrame)
    }

    /// Once the click that opened the panel is over, because the button drops its highlight then.
    private func highlightItem() {
        Task { if panel != nil { statusItem?.button?.highlight(true) } }
    }

    func itemClicked(at item: NSRect, in visible: NSRect) {
        let isHandled = closingClick == mouse().clicks
        closingClick = nil
        if panel != nil { close() } else if !isHandled { open(below: item, in: visible) }
    }

    // MARK: Panel

    func open(below anchor: NSRect, in visible: NSRect) {
        close()
        onOpen()
        placement = (anchor, visible)
        let host = NSHostingView(rootView: MenuBarPanelContent(
            content: content { [weak self] in self?.close() },
            maxHeight: Self.maxHeight(in: visible),
            onResize: { [weak self] in self?.fit($0) }
        ))
        // The panel follows the content, never the other way around.
        host.sizingOptions = [.intrinsicContentSize]
        let panel = MenuBarPanel(
            contentRect: Self.frame(for: host.fittingSize, below: anchor, in: visible),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.onCancel = { [weak self] in self?.close() }
        panel.title = "Renn"
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.level = .popUpMenu
        panel.animationBehavior = .none
        panel.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary, .transient, .ignoresCycle]
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.contentView = host
        panel.delegate = self
        self.panel = panel
        panel.makeKeyAndOrderFront(nil)
        // Other apps' clicks don't always take the focus from a panel that never activated its own app.
        nonisolated(unsafe) let monitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) {
            [weak self] _ in MainActor.assumeIsolated { self?.loseFocus() }
        }
        outsideClicks = MainActorCleanup { if let monitor { NSEvent.removeMonitor(monitor) } }
    }

    /// Gone from the screen when this returns, so a highlight taken right after doesn't show it.
    func close() {
        guard let panel else { return }
        self.panel = nil
        outsideClicks = nil
        panel.delegate = nil
        panel.orderOut(nil)
        // Often called by a button in that content, which has to outlive its own click.
        Task { panel.contentView = nil }
        statusItem?.button?.highlight(false)
    }

    func windowDidResignKey(_ notification: Notification) { loseFocus() }

    private func loseFocus() {
        guard panel != nil else { return }
        let (location, clicks) = mouse()
        // The topmost point of the screen counts as the item, too.
        closingClick = placement.anchor.insetBy(dx: -1, dy: -1).contains(location) ? clicks : nil
        close()
    }

    private func fit(_ size: CGSize) {
        guard let panel, size.height > 0 else { return }
        let frame = Self.frame(for: size, below: placement.anchor, in: placement.visible)
        guard frame != panel.frame else { return }
        panel.setFrame(frame, display: true)
        panel.invalidateShadow()
    }

    static func maxHeight(in visible: NSRect) -> CGFloat { visible.height - 2 * margin }

    /// Hangs from the item, lined up with its left edge, and moves sideways to stay on the screen.
    static func frame(for size: CGSize, below anchor: NSRect, in visible: NSRect) -> NSRect {
        // Windows have whole heights and text doesn't always; rounding down would cut the last line off.
        let size = CGSize(width: size.width.rounded(.up), height: min(size.height.rounded(.up), maxHeight(in: visible)))
        let rightmost = visible.maxX - margin - size.width
        return NSRect(
            x: max(visible.minX + margin, min(anchor.minX, rightmost)),
            y: max(visible.minY, anchor.minY - gap - size.height),
            width: size.width,
            height: size.height
        )
    }
}

private final class MenuBarPanel: NSPanel {
    var onCancel: () -> Void = {}

    /// Borderless windows refuse the keyboard otherwise, and with it ⌘, and ⌘Q.
    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) { onCancel() }
}

private struct MenuBarPanelContent: View {
    private static let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

    let content: AnyView
    let maxHeight: CGFloat
    let onResize: (CGSize) -> Void

    var body: some View {
        content
            .environment(\.menuBarMaxHeight, maxHeight)
            .fixedSize()
            .clipShape(Self.shape)
            .overlay { Self.shape.strokeBorder(NitTheme.divider, lineWidth: 1) }
            .onGeometryChange(for: CGSize.self, of: \.size, action: onResize)
            // For the moment between new content and the panel catching up.
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            .ignoresSafeArea()
    }
}

private struct MenuBarMaxHeightKey: EnvironmentKey {
    static let defaultValue = CGFloat.infinity
}

extension EnvironmentValues {
    /// How tall the menubar popover may get on its screen.
    var menuBarMaxHeight: CGFloat {
        get { self[MenuBarMaxHeightKey.self] }
        set { self[MenuBarMaxHeightKey.self] = newValue }
    }
}

/// As tall as its content wants to be, up to a limit.
struct HeightCap: Layout {
    let maxHeight: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard let content = subviews.first else { return .zero }
        let ideal = content.sizeThatFits(ProposedViewSize(width: proposal.width, height: nil))
        return CGSize(width: ideal.width, height: min(ideal.height, maxHeight))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard let content = subviews.first else { return }
        let ideal = content.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil))
        content.place(at: bounds.origin, proposal: ProposedViewSize(width: bounds.width, height: ideal.height > maxHeight ? maxHeight : nil))
    }
}
