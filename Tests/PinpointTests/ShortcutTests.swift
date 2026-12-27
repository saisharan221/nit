import AppKit
import Carbon.HIToolbox
import Foundation
import Testing
@testable import PinpointKit

private func capture(
    _ keyCode: Int,
    _ flags: NSEvent.ModifierFlags,
    _ characters: String?,
    for action: HotKeyAction = .pinIssue,
    in bindings: HotKeyBindings = HotKeyBindings()
) -> HotKeyCapture {
    HotKeyCapture.evaluate(keyCode: UInt16(keyCode), flags: flags, characters: characters, for: action, in: bindings)
}

private func isRejected(_ capture: HotKeyCapture, mentioning text: String) -> Bool {
    if case .rejected(let reason) = capture { reason.contains(text) } else { false }
}

@Suite struct ShortcutTests {
    private static let optionK = HotKeyBinding(keyCode: UInt32(kVK_ANSI_K), modifiers: UInt32(optionKey), key: "K")

    @Test func defaultShortcuts() {
        let bindings = HotKeyBindings()
        #expect(HotKeyAction.allCases.map { bindings[$0].displayString } == ["⌘⇧R", "⌘⇧P", "⌘⇧E", "⌘⇧M"])
        #expect(bindings.customizedCount == 0)
    }

    @Test func customShortcutsPersist() throws {
        let suite = "pinpoint.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        var settings = PinpointSettings()
        settings.hotKeys[.pinIssue] = Self.optionK
        settings.whisperModelRemoved = true
        try store.save(settings)
        #expect(store.load() == settings)
        #expect(store.load().hotKeys.customizedCount == 1)
    }

    @Test func olderAndDamagedSettingsFallBackPerField() throws {
        let older = try JSONDecoder().decode(PinpointSettings.self, from: Data(#"{"linearTeamKey":"ENG","groupLinearIssues":true}"#.utf8))
        #expect(older.hotKeys == HotKeyBindings())
        #expect(older.linearTeamKey == "ENG" && older.groupLinearIssues && !older.whisperModelRemoved)

        let damaged = try JSONDecoder().decode(HotKeyBindings.self, from: Data("""
            {"toggleSession":{"keyCode":40,"modifiers":0,"key":"K"},"pinIssue":"nope",
            "endSession":{"keyCode":40,"modifiers":\(optionKey),"key":"K"}}
            """.utf8))
        #expect(damaged.toggleSession == HotKeyBindings().toggleSession)
        #expect(damaged.pinIssue == HotKeyBindings().pinIssue)
        #expect(damaged.endSession == Self.optionK)
    }

    @Test func recorderAcceptsCancelsAndRejects() {
        #expect(capture(kVK_ANSI_K, .option, "k") == .accepted(Self.optionK))
        #expect(capture(kVK_Escape, [], "\u{1b}") == .cancelled)
        #expect(isRejected(capture(kVK_ANSI_K, [], "k"), mentioning: "⌘"))
        // Shift alone would swallow capital letters everywhere.
        #expect(isRejected(capture(kVK_ANSI_K, .shift, "k"), mentioning: "⌘"))
        let withSymbols = HotKeyBinding(keyCode: UInt32(kVK_F5), modifiers: UInt32(controlKey | cmdKey | shiftKey), key: "F5")
        #expect(capture(kVK_F5, [.control, .command, .shift, .function], nil) == .accepted(withSymbols))
        #expect(withSymbols.displayString == "⌃⌘⇧F5")
    }

    @Test func recorderWarnsAboutDuplicates() {
        #expect(isRejected(capture(kVK_ANSI_R, [.command, .shift], "r"), mentioning: "Start or end session"))
        // Pressing the action's own shortcut again is fine.
        #expect(capture(kVK_ANSI_P, [.command, .shift], "p") == .accepted(HotKeyBindings().pinIssue))
        #expect(HotKeyBindings().conflict(for: HotKeyBindings().endSession, assigning: .toggleVoice) == .endSession)
    }

    @MainActor
    @Test func recorderKeepsHotKeysOffOnlyWhileListening() {
        let recorder = ShortcutRecorder()
        var states: [Bool] = []
        var captured: [HotKeyBinding] = []
        recorder.start(.pinIssue, in: { HotKeyBindings() }, onRecording: { states.append($0) }, onCapture: { captured.append($0) })
        #expect(recorder.action == .pinIssue)
        recorder.receive(.rejected("Taken"), onCapture: { captured.append($0) })
        #expect(recorder.action == .pinIssue && recorder.problem == "Taken")
        recorder.receive(.accepted(Self.optionK), onCapture: { captured.append($0) })
        #expect(recorder.action == nil && recorder.problem == nil)
        recorder.stop()
        #expect(states == [true, false])
        #expect(captured == [Self.optionK])
    }

    /// Held by another registration, as when another app got there first.
    @MainActor
    @Test func aRefusedShortcutIsRolledBackAndNeverSaved() throws {
        func binding(_ keyCode: Int, _ key: String) -> HotKeyBinding {
            HotKeyBinding(keyCode: UInt32(keyCode), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), key: key)
        }
        let suite = "pinpoint.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let base = FileManager.default.temporaryDirectory.appending(path: suite)
        defer { try? FileManager.default.removeItem(at: base) }
        let settingsStore = SettingsStore(defaults: defaults)
        var settings = PinpointSettings()
        settings.hotKeys[.toggleSession] = binding(kVK_F17, "F17")
        try settingsStore.save(settings)
        let controller = SessionController(store: SessionStore(baseURL: base), settingsStore: settingsStore)

        let taken = binding(kVK_F18, "F18")
        let other = HotKeyManager()
        defer { other.unregisterAll() }
        try #require(other.register([.pinIssue: taken]).isEmpty)

        // The second applies only during a session, and is still tried now.
        for action in [HotKeyAction.toggleSession, .toggleVoice] {
            var changed = settings
            changed.hotKeys[action] = taken
            changed.linearTeamKey = action.label
            #expect { try controller.applySettings(changed) } throws: { error in
                error.localizedDescription.contains(taken.displayString)
            }
            #expect(controller.shortcuts == settings.hotKeys)
            #expect(settingsStore.load().hotKeys == settings.hotKeys)
            // The rest of the change is kept.
            #expect(settingsStore.load().linearTeamKey == action.label)
        }
        // The previous shortcut is registered again, so nobody else can take it.
        #expect(HotKeyManager().register([.toggleSession: settings.hotKeys.toggleSession]) == [.toggleSession])

        other.unregisterAll()
        settings.hotKeys[.toggleVoice] = taken
        try controller.applySettings(settings)
        #expect(controller.shortcuts == settings.hotKeys)
        #expect(settingsStore.load().hotKeys == settings.hotKeys)
    }

    /// Unlikely combinations, so the test can't take a shortcut someone is using.
    @MainActor
    @Test func registersReplacesAndSwaps() {
        func binding(_ keyCode: Int) -> HotKeyBinding {
            HotKeyBinding(keyCode: UInt32(keyCode), modifiers: UInt32(controlKey | optionKey | shiftKey | cmdKey), key: "F")
        }
        let manager = HotKeyManager()
        defer { manager.unregisterAll() }
        let (first, second) = (binding(kVK_F19), binding(kVK_F20))
        #expect(manager.register([.toggleSession: first, .toggleVoice: second]).isEmpty)
        #expect(manager.register([.toggleSession: second, .toggleVoice: first]).isEmpty)
        #expect(manager.active == [.toggleSession: second, .toggleVoice: first])
        manager.register([.toggleSession: first])
        #expect(manager.active == [.toggleSession: first])
        manager.unregisterAll()
        #expect(manager.active.isEmpty)
    }
}
