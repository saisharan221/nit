import Foundation
import LocalAuthentication
import Security

public enum KeySource: String, Sendable {
    /// `keychainDenied`: nothing usable was found, and macOS refused to look at the saved key.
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

/// What Settings shows about a key. A saved one is never read for this, so there is nothing of it to show.
public struct APIKeyStatus: Equatable, Sendable {
    public let source: KeySource
    /// For example "lin_api_••••••••1a2b". Only for a key from the environment.
    public let maskedKey: String?

    init(source: KeySource, maskedKey: String? = nil) {
        self.source = source
        self.maskedKey = maskedKey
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

    // MARK: Status

    /// Whether a key is saved, without reading it: asking for the key itself is what makes macOS show a prompt.
    static func status(account: String, service: String = defaultService) -> APIKeyStatus {
        let status = SecItemCopyMatching(statusQuery(account: account, service: service) as CFDictionary, nil)
        if deniedStatuses.contains(status) { return APIKeyStatus(source: .keychainDenied) }
        return APIKeyStatus(source: status == errSecSuccess ? .keychain : .none)
    }

    static func statusQuery(account: String, service: String) -> [String: Any] {
        let context = LAContext()
        context.interactionNotAllowed = true
        return itemQuery(account, service).merging([
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationContext as String: context,
        ]) { $1 }
    }

    /// Looks in the same order as `resolveLinearAPIKey`.
    static func linearAPIKeyStatus(
        service: String = defaultService, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> APIKeyStatus {
        let saved = status(account: linearAccount, service: service)
        guard saved.source == .none, let key = trimmed(environment[linearAccount]) else { return saved }
        return APIKeyStatus(source: .environment, maskedKey: APIKeyStatus.mask(key))
    }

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
        // An updated item would still trust only the build that first saved it, and prompt in this one.
        try deleteKey(account: account, service: service)
        let value = [kSecValueData as String: Data(key.utf8)]
        try check(SecItemAdd(itemQuery(account, service).merging(value) { $1 } as CFDictionary, nil))
    }

    /// Succeeds when there is nothing to delete.
    public static func deleteLinearAPIKey(service: String = defaultService) throws {
        try deleteKey(account: linearAccount, service: service)
    }

    static func deleteKey(account: String, service: String = defaultService) throws {
        var status = SecItemDelete(itemQuery(account, service) as CFDictionary)
        if status == errSecInvalidOwnerEdit { status = deleteItemOfAnotherBuild(account, service) }
        if status != errSecItemNotFound { try check(status) }
    }

    /// `SecItemDelete` refuses items that another build saved. The older call deletes them, without a prompt.
    private static func deleteItemOfAnotherBuild(_ account: String, _ service: String) -> OSStatus {
        var query = itemQuery(account, service)
        query[kSecReturnRef as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess, let item else { return status }
        let legacyItem: any LegacyKeychainItem = item as! SecKeychainItem
        return legacyItem.delete()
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

/// Calls the deprecated API through a protocol, which keeps the build free of warnings. It has no replacement.
private protocol LegacyKeychainItem {
    func delete() -> OSStatus
}

extension SecKeychainItem: LegacyKeychainItem {
    @available(macOS, deprecated: 10.10)
    func delete() -> OSStatus { SecKeychainItemDelete(self) }
}
