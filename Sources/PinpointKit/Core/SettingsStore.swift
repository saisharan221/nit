import Foundation

/// `UserDefaults`-backed settings. API keys are never stored here; they belong in `CredentialsStore`.
public struct SettingsStore {
    private static let key = "pinpoint.settings"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> PinpointSettings {
        guard let stored = defaults.dictionary(forKey: Self.key),
              // Decoding fills in what is missing. It has to see that, since one default depends on the other settings.
              let data = try? JSONSerialization.data(withJSONObject: stored),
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
