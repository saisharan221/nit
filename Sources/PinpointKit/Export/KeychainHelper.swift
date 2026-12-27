import Foundation
import Security

public enum KeySource: String, Sendable {
    /// `keychainDenied`: nothing usable was found, and macOS refused to read the saved key.
    case keychain, environment, keychainDenied, none
}

/// Where the Linear key came from, or why there is none.
public enum LinearKeyResolution: Equatable, Sendable {
    case found(key: String, source: KeySource)
    /// A key is saved but macOS refused to hand it over. Never silently replaced by another credential.
    case denied
    case missing

    public var key: String? {
        if case .found(let key, _) = self { key } else { nil }
    }

    public var source: KeySource {
        switch self {
        case .found(_, let source): source
        case .denied: .keychainDenied
        case .missing: .none
        }
    }
}

/// What Settings shows about a key: where it is, and enough of it to recognize.
public struct APIKeyStatus: Equatable, Sendable {
    public let source: KeySource
    /// For example "lin_api_••••••••1a2b". Nil when there is no key.
    public let maskedKey: String?

    public init(_ resolution: LinearKeyResolution) {
        source = resolution.source
        maskedKey = resolution.key.map(Self.mask)
    }

    init(_ read: KeychainRead) {
        switch read {
        case .found(let key): (source, maskedKey) = (.keychain, Self.mask(key))
        case .denied: (source, maskedKey) = (.keychainDenied, nil)
        case .missing: (source, maskedKey) = (.none, nil)
        }
    }

    /// Keeps the last four characters, and nothing at all of a key too short to spare them.
    static func mask(_ key: String) -> String {
        let prefix = ["lin_api_", "gsk_", "sk-ant-", "sk-"].first(where: key.hasPrefix) ?? ""
        return prefix + "••••••••" + (key.count >= 20 ? String(key.suffix(4)) : "")
    }
}

/// What a Keychain read returned.
enum KeychainRead: Equatable {
    case found(String)
    case denied
    case missing
}

/// Stores API keys in the login Keychain. Linear's also falls back to the environment.
public enum KeychainHelper {
    public static let defaultService = "com.videntic.pinpoint"
    public static let linearAccount = "LINEAR_API_KEY"

    // MARK: Keychain

    /// Read once per resolution: a denied read may have just shown the user a prompt.
    static func readLinearAPIKey(service: String = defaultService) -> KeychainRead {
        readKey(account: linearAccount, service: service)
    }

    static func readKey(account: String, service: String = defaultService) -> KeychainRead {
        var query = itemQuery(account, service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if deniedStatuses.contains(status) { return .denied }
        guard status == errSecSuccess, let data = result as? Data,
              let key = trimmed(String(data: data, encoding: .utf8))
        else { return .missing }
        return .found(key)
    }

    static let deniedStatuses: Set = [errSecAuthFailed, errSecInteractionNotAllowed, errSecUserCanceled]

    /// Adds or replaces the key. A blank key deletes it.
    public static func saveLinearAPIKey(_ key: String, service: String = defaultService) throws {
        try saveKey(key, account: linearAccount, service: service)
    }

    static func saveKey(_ key: String, account: String, service: String = defaultService) throws {
        guard let key = trimmed(key) else { return try deleteKey(account: account, service: service) }
        let value = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(itemQuery(account, service) as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(itemQuery(account, service).merging(value) { $1 } as CFDictionary, nil)
        }
        try check(status)
    }

    /// Succeeds when there is nothing to delete.
    public static func deleteLinearAPIKey(service: String = defaultService) throws {
        try deleteKey(account: linearAccount, service: service)
    }

    static func deleteKey(account: String, service: String = defaultService) throws {
        let status = SecItemDelete(itemQuery(account, service) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func itemQuery(_ account: String, _ service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
        ]
    }

    private static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        throw PinpointError.storageFailed("Keychain: \(reason)")
    }

    // MARK: Resolution

    /// Keychain, then the `LINEAR_API_KEY` environment variable. A denied Keychain read stops there, so a different
    /// account's key is never used behind the user's back. The Keychain can block on a prompt; call off the main actor.
    public static func resolveLinearAPIKey() -> LinearKeyResolution {
        resolve(keychain: { readLinearAPIKey() }, environment: ProcessInfo.processInfo.environment)
    }

    static func resolve(keychain: () -> KeychainRead, environment: [String: String]) -> LinearKeyResolution {
        switch keychain() {
        case .found(let key): return .found(key: key, source: .keychain)
        case .denied: return .denied
        case .missing: break
        }
        return trimmed(environment[linearAccount]).map { .found(key: $0, source: .environment) } ?? .missing
    }

    private static func trimmed(_ key: String?) -> String? {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }
}
