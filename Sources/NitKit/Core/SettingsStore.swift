import Foundation

/// `UserDefaults`-backed settings. API keys are never stored here; they belong in `CredentialsStore`.
public struct SettingsStore {
    private static let key = "nit.settings"
    private let defaults: UserDefaults

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public func load() -> NitSettings {
        guard let stored = defaults.dictionary(forKey: Self.key),
              // Decoding fills in what is missing. It has to see that, since one default depends on the other settings.
              let data = try? JSONSerialization.data(withJSONObject: stored),
              let settings = try? JSONDecoder().decode(NitSettings.self, from: data)
        else { return NitSettings() }
        return settings
    }

    public func save(_ settings: NitSettings) throws {
        defaults.set(try Self.dictionary(from: settings), forKey: Self.key)
    }

    private static func dictionary(from settings: NitSettings) throws -> [String: Any] {
        try JSONSerialization.jsonObject(with: JSONEncoder().encode(settings)) as? [String: Any] ?? [:]
    }
}
