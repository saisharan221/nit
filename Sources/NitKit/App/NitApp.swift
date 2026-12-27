import AppKit
import Combine
import SwiftUI

public enum NitAppEntry {
    /// Runs the menubar app and never returns. Handle command-line flags before calling it.
    @MainActor public static func run() {
        PinpointMigration.run()
        NitApp.main()
    }
}

struct NitApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate

    /// `MenuBarPanelController` shows the menubar item. This scene is only here for the standard menus, whose Settings
    /// item opens Nit's own window.
    var body: some Scene {
        Settings { EmptyView() }
            .commands {
                CommandGroup(replacing: .appSettings) {
                    Button("Settings…") { delegate.controller.openSettings() }.keyboardShortcut(",")
                }
            }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = SessionController()
    private lazy var menuBar = MenuBarPanelController(
        onOpen: { [controller] in controller.permissions.refresh() },
        content: { [controller] in AnyView(MenuBarContent(controller: controller, dismiss: $0)) }
    )
    private var iconUpdates: AnyCancellable?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        iconUpdates = controller.$liveSession.map { $0 != nil }.removeDuplicates().sink { [menuBar] isLive in
            menuBar.setIcon(symbol: isLive ? "record.circle.fill" : "dot.viewfinder", label: isLive ? "Nit, recording" : "Nit")
        }
        controller.activate()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { false }

    /// Saves the live session and pending review edits before quitting. Stays open if the user wants to keep edits that
    /// couldn't be saved.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Task {
            sender.reply(toApplicationShouldTerminate: await controller.prepareToQuit())
        }
        return .terminateLater
    }
}

private struct MenuBarContent: View {
    @ObservedObject var controller: SessionController
    let dismiss: () -> Void

    var body: some View {
        MenuBarView(
            permissions: controller.permissions,
            liveSession: controller.liveSession,
            recentSessions: controller.recentSessions,
            transcribingSessionIDs: controller.transcribingSessionIDs,
            errorMessage: controller.errorMessage,
            shortcuts: controller.shortcuts,
            onStartSession: closing(controller.startSession),
            onEndSession: closing(controller.endSession),
            onPinIssue: closing(controller.pinIssue),
            onOpenReview: { id in closing { controller.openReview(id) }() },
            onCopyBrief: controller.copyBrief,
            onDeleteSession: controller.deleteSession,
            onOpenSettings: closing(controller.openSettings),
            onOpenWelcomeGuide: closing { controller.openOnboarding() },
            onQuit: { NSApp.terminate(nil) }
        )
    }

    private func closing(_ action: @escaping () -> Void) -> () -> Void {
        {
            dismiss()
            action()
        }
    }
}
