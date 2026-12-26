import AppKit
import Carbon.HIToolbox

public enum HotKeyAction: Sendable, CaseIterable {
    case toggleSession, pinIssue, endSession

    /// For menus and settings.
    public var displayShortcut: String {
        switch self {
        case .toggleSession: "⌘⇧R"
        case .pinIssue: "⌘⇧P"
        case .endSession: "⌘⇧E"
        }
    }

    fileprivate var keyCode: UInt32 {
        switch self {
        case .toggleSession: UInt32(kVK_ANSI_R)
        case .pinIssue: UInt32(kVK_ANSI_P)
        case .endSession: UInt32(kVK_ANSI_E)
        }
    }

    fileprivate var id: UInt32 {
        switch self {
        case .toggleSession: 1
        case .pinIssue: 2
        case .endSession: 3
        }
    }
}

/// Global hotkeys through Carbon, which needs no Accessibility permission. A registered shortcut is swallowed
/// system-wide, so register ⌘⇧P and ⌘⇧E only while a session is live to leave them to other apps otherwise.
@MainActor
public final class HotKeyManager {
    public var onAction: ((HotKeyAction) -> Void)?
    private var registrations: [HotKeyAction: MainActorCleanup] = [:]
    private var handler: MainActorCleanup?

    nonisolated private static let signature: OSType = 0x504E_5054 // "PNPT"

    public init() {}

    /// Makes `actions` the exact set of active hotkeys. Returns those macOS refused, usually because another app
    /// owns the shortcut.
    @discardableResult
    public func register(_ actions: Set<HotKeyAction> = Set(HotKeyAction.allCases)) -> Set<HotKeyAction> {
        registrations = registrations.filter { actions.contains($0.key) }
        guard !actions.isEmpty else { return [] }
        guard installHandler() else { return actions }

        for action in actions where registrations[action] == nil {
            var reference: EventHotKeyRef?
            let status = RegisterEventHotKey(
                action.keyCode,
                UInt32(cmdKey | shiftKey),
                EventHotKeyID(signature: Self.signature, id: action.id),
                GetApplicationEventTarget(),
                0,
                &reference
            )
            guard status == noErr, let reference else { continue }
            nonisolated(unsafe) let hotKey = reference
            registrations[action] = MainActorCleanup { UnregisterEventHotKey(hotKey) }
        }
        return actions.subtracting(registrations.keys)
    }

    public func unregisterAll() {
        registrations.removeAll()
        handler = nil
    }

    /// Carbon holds this box, never the manager, so a late event can't reach freed memory.
    private final class Target {
        weak var manager: HotKeyManager?
        init(_ manager: HotKeyManager) { self.manager = manager }
    }

    private func installHandler() -> Bool {
        guard handler == nil else { return true }
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        nonisolated(unsafe) let target = Unmanaged.passRetained(Target(self))
        var reference: EventHandlerRef?
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            var hotKeyID = EventHotKeyID()
            let status = GetEventParameter(
                event,
                EventParamName(kEventParamDirectObject),
                EventParamType(typeEventHotKeyID),
                nil,
                MemoryLayout<EventHotKeyID>.size,
                nil,
                &hotKeyID
            )
            // Another component's hotkey with a colliding ID isn't ours to handle.
            guard status == noErr, hotKeyID.signature == HotKeyManager.signature, let userData,
                  let action = HotKeyAction.allCases.first(where: { $0.id == hotKeyID.id })
            else { return OSStatus(eventNotHandledErr) }
            nonisolated(unsafe) let pointer = userData
            // Carbon delivers application events on the main thread.
            MainActor.assumeIsolated {
                Unmanaged<Target>.fromOpaque(pointer).takeUnretainedValue().manager?.onAction?(action)
            }
            return noErr
        }, 1, &eventType, target.toOpaque(), &reference)

        guard status == noErr, let reference else {
            target.release()
            return false
        }
        nonisolated(unsafe) let installed = reference
        handler = MainActorCleanup {
            RemoveEventHandler(installed)
            target.release()
        }
        return true
    }
}
