import AppKit
import Carbon.HIToolbox

extension HotKeyAction {
    fileprivate var id: UInt32 {
        switch self {
        case .toggleSession: 1
        case .pinIssue: 2
        case .endSession: 3
        case .toggleVoice: 4
        }
    }
}

/// What a key press means while the user is recording a new shortcut.
enum HotKeyCapture: Equatable {
    case cancelled
    case rejected(String)
    case accepted(HotKeyBinding)

    static func evaluate(_ event: NSEvent, for action: HotKeyAction, in bindings: HotKeyBindings) -> HotKeyCapture {
        evaluate(
            keyCode: event.keyCode,
            flags: event.modifierFlags,
            characters: event.characters(byApplyingModifiers: []),
            for: action,
            in: bindings
        )
    }

    static func evaluate(
        keyCode: UInt16,
        flags: NSEvent.ModifierFlags,
        characters: String?,
        for action: HotKeyAction,
        in bindings: HotKeyBindings
    ) -> HotKeyCapture {
        let pairs: [(NSEvent.ModifierFlags, Int)] = [
            (.command, cmdKey), (.option, optionKey), (.control, controlKey), (.shift, shiftKey),
        ]
        let modifiers = pairs.reduce(0) { flags.contains($1.0) ? $0 | $1.1 : $0 }
        if Int(keyCode) == kVK_Escape, modifiers == 0 { return .cancelled }
        let key = specialKeys[Int(keyCode)] ?? characters?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
        let binding = HotKeyBinding(keyCode: UInt32(keyCode), modifiers: UInt32(modifiers), key: key)
        guard binding.isValid else { return .rejected("Add ⌘, ⌥ or ⌃ to the shortcut.") }
        if let other = bindings.conflict(for: binding, assigning: action) {
            return .rejected("\(binding.displayString) is already used for “\(other.label)”.")
        }
        return .accepted(binding)
    }

    private static let specialKeys = [
        kVK_Space: "Space", kVK_Return: "↩", kVK_ANSI_KeypadEnter: "⌅", kVK_Tab: "⇥", kVK_Delete: "⌫",
        kVK_ForwardDelete: "⌦", kVK_Escape: "⎋", kVK_LeftArrow: "←", kVK_RightArrow: "→", kVK_UpArrow: "↑",
        kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘", kVK_PageUp: "⇞", kVK_PageDown: "⇟",
        kVK_F1: "F1", kVK_F2: "F2", kVK_F3: "F3", kVK_F4: "F4", kVK_F5: "F5", kVK_F6: "F6", kVK_F7: "F7",
        kVK_F8: "F8", kVK_F9: "F9", kVK_F10: "F10", kVK_F11: "F11", kVK_F12: "F12", kVK_F13: "F13", kVK_F14: "F14",
        kVK_F15: "F15", kVK_F16: "F16", kVK_F17: "F17", kVK_F18: "F18", kVK_F19: "F19", kVK_F20: "F20",
    ]
}

/// Global hotkeys through Carbon, which needs no Accessibility permission. A registered shortcut is swallowed
/// system-wide, so register the pin, end and voice shortcuts only while a session is live.
@MainActor
public final class HotKeyManager {
    /// Takes a shortcut system-wide until the result is released. Nil if it is refused.
    typealias Claim = @MainActor @Sendable (HotKeyAction, HotKeyBinding) -> MainActorCleanup?

    public var onAction: ((HotKeyAction) -> Void)?
    private let claim: Claim
    private var registrations: [HotKeyAction: (binding: HotKeyBinding, cleanup: MainActorCleanup)] = [:]
    private var handler: MainActorCleanup?

    nonisolated private static let signature: OSType = 0x504E_5054 // "PNPT"

    public convenience init() { self.init(claim: Self.claimFromMacOS) }

    init(claim: @escaping Claim) { self.claim = claim }

    nonisolated static let claimFromMacOS: Claim = { action, binding in
        var reference: EventHotKeyRef?
        let status = RegisterEventHotKey(
            binding.keyCode,
            binding.modifiers,
            EventHotKeyID(signature: signature, id: action.id),
            GetApplicationEventTarget(),
            0,
            &reference
        )
        guard status == noErr, let reference else { return nil }
        nonisolated(unsafe) let hotKey = reference
        return MainActorCleanup { UnregisterEventHotKey(hotKey) }
    }

    /// The shortcuts currently registered with macOS.
    var active: [HotKeyAction: HotKeyBinding] { registrations.mapValues(\.binding) }

    /// Makes `shortcuts` the exact set of active hotkeys, replacing any whose keys changed. Returns the actions macOS
    /// refused, usually because the shortcut is taken.
    @discardableResult
    public func register(_ shortcuts: [HotKeyAction: HotKeyBinding]) -> Set<HotKeyAction> {
        // Everything outdated goes first, so two actions can swap shortcuts.
        registrations = registrations.filter { shortcuts[$0.key]?.matches($0.value.binding) == true }
        guard !shortcuts.isEmpty else { return [] }
        guard installHandler() else { return Set(shortcuts.keys) }

        for (action, binding) in shortcuts where registrations[action] == nil && binding.isValid {
            registrations[action] = claim(action, binding).map { (binding, $0) }
        }
        return Set(shortcuts.keys).subtracting(registrations.keys)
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
