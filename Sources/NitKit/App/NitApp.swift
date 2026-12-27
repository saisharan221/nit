import AppKit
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

    var body: some Scene {
        MenuBarExtra {
            MenuBarContent(controller: delegate.controller)
        } label: {
            MenuBarIcon(controller: delegate.controller)
        }
        .menuBarExtraStyle(.window)
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    let controller = SessionController()

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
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

private struct MenuBarIcon: View {
    @ObservedObject var controller: SessionController

    var body: some View {
        let isLive = controller.liveSession != nil
        Image(systemName: isLive ? "record.circle.fill" : "dot.viewfinder")
            .accessibilityLabel(isLive ? "Nit, recording" : "Nit")
    }
}

private struct MenuBarContent: View {
    @ObservedObject var controller: SessionController
    @Environment(\.dismiss) private var dismiss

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
