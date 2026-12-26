import Foundation
import Security

public enum KeySource: String, Sendable {
    case keychain, environment, doppler, none
}

/// Stores the Linear API key in the login Keychain and resolves it from fallbacks.
public enum KeychainHelper {
    public static let defaultService = "com.videntic.pinpoint"
    public static let linearAccount = "LINEAR_API_KEY"

    // MARK: Keychain

    public static func readLinearAPIKey(service: String = defaultService) -> String? {
        var query = itemQuery(service)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data
        else { return nil }
        return trimmed(String(data: data, encoding: .utf8))
    }

    /// Adds or replaces the key. A blank key deletes it.
    public static func saveLinearAPIKey(_ key: String, service: String = defaultService) throws {
        guard let key = trimmed(key) else { return try deleteLinearAPIKey(service: service) }
        let value = [kSecValueData as String: Data(key.utf8)]
        var status = SecItemUpdate(itemQuery(service) as CFDictionary, value as CFDictionary)
        if status == errSecItemNotFound {
            status = SecItemAdd(itemQuery(service).merging(value) { $1 } as CFDictionary, nil)
        }
        try check(status)
    }

    /// Succeeds when there is nothing to delete.
    public static func deleteLinearAPIKey(service: String = defaultService) throws {
        let status = SecItemDelete(itemQuery(service) as CFDictionary)
        if status != errSecItemNotFound { try check(status) }
    }

    private static func itemQuery(_ service: String) -> [String: Any] {
        [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: linearAccount,
        ]
    }

    private static func check(_ status: OSStatus) throws {
        guard status != errSecSuccess else { return }
        let reason = SecCopyErrorMessageString(status, nil) as String? ?? "OSStatus \(status)"
        throw PinpointError.storageFailed("Keychain: \(reason)")
    }

    // MARK: Resolution

    /// Keychain, then the `LINEAR_API_KEY` environment variable, then Doppler if allowed.
    /// Doppler can block for up to 4 seconds, so call off the main actor when `allowDoppler` is true.
    public static func resolveLinearAPIKey(allowDoppler: Bool = false) -> (key: String, source: KeySource)? {
        resolve(
            keychain: { readLinearAPIKey() },
            environment: ProcessInfo.processInfo.environment,
            doppler: allowDoppler ? { readFromDoppler() } : nil
        )
    }

    static func resolve(
        keychain: () -> String?,
        environment: [String: String],
        doppler: (() -> String?)?
    ) -> (key: String, source: KeySource)? {
        if let key = trimmed(keychain()) { return (key, .keychain) }
        if let key = trimmed(environment[linearAccount]) { return (key, .environment) }
        if let key = trimmed(doppler?()) { return (key, .doppler) }
        return nil
    }

    private static func readFromDoppler() -> String? {
        let candidates = ["/opt/homebrew/bin/doppler", "/usr/local/bin/doppler"]
        guard let path = candidates.first(where: FileManager.default.isExecutableFile) else { return nil }
        return output(of: path, ["secrets", "get", linearAccount, "--plain"], timeout: 4)
    }

    /// Stdout of a short command, or nil if it fails or outlives `timeout`.
    /// Only for output smaller than a pipe buffer (64 KB), which is read after exit.
    static func output(of executable: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        let stdout = Pipe()
        let exited = DispatchSemaphore(value: 0)
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        process.currentDirectoryURL = FileManager.default.homeDirectoryForCurrentUser
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = stdout
        process.standardError = FileHandle.nullDevice
        process.terminationHandler = { _ in exited.signal() }
        guard (try? process.run()) != nil else { return nil }
        guard exited.wait(timeout: .now() + timeout) == .success else {
            kill(process.processIdentifier, SIGKILL)
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        return String(data: stdout.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)
    }

    private static func trimmed(_ key: String?) -> String? {
        guard let key = key?.trimmingCharacters(in: .whitespacesAndNewlines), !key.isEmpty else { return nil }
        return key
    }
}
