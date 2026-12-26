import Foundation

/// `UserDefaults`-backed settings. The Linear API key is never stored here; it belongs in the Keychain.
public struct SettingsStore {
    private static let key = "pinpoint.settings"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> PinpointSettings {
        guard let stored = defaults.dictionary(forKey: Self.key),
              let base = try? Self.dictionary(from: PinpointSettings()),
              // Overlaying on defaults keeps saved values when a later version adds settings.
              let data = try? JSONSerialization.data(withJSONObject: base.merging(stored) { $1 }),
              let settings = try? JSONDecoder().decode(PinpointSettings.self, from: data)
        else { return PinpointSettings() }
        return settings
    }

    public func save(_ settings: PinpointSettings) throws {
        defaults.set(try Self.dictionary(from: settings), forKey: Self.key)
    }

    private static func dictionary(from settings: PinpointSettings) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any] ?? [:]
    }
}
