import Foundation
import LocalAuthentication
import Security
import Testing
@testable import NitKit

/// Stands in for the login Keychain, which no test may touch.
final class FakeKeychain: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String: String]
    private var readCount = 0
    private let deniesReads: Bool
    private let deniesDeletes: Bool
    /// The Keychain fails when asked whether there is a key.
    private let deniesStatus: Bool
    /// Runs while macOS would be asking the user.
    var whileAsking: (@Sendable () -> Void)?

    init(_ stored: [String: String] = [:], deniesReads: Bool = false, deniesDeletes: Bool = false, deniesStatus: Bool = false) {
        self.stored = stored
        self.deniesReads = deniesReads
        self.deniesDeletes = deniesDeletes
        self.deniesStatus = deniesStatus
    }

    /// How often macOS might have shown a prompt.
    var reads: Int { lock.withLock { readCount } }
    var accounts: [String] { lock.withLock { stored.keys.sorted() } }

    var legacy: LegacyKeychain {
        LegacyKeychain(
            status: { account in self.lock.withLock { self.deniesStatus ? .denied : self.stored[account] == nil ? .none : .saved } },
            read: { account in
                let key = self.lock.withLock {
                    self.readCount += 1
                    return self.stored[account]
                }
                self.whileAsking?()
                return key.map { self.deniesReads ? .denied : .found($0) } ?? .missing
            },
            delete: { account in
                if self.deniesDeletes { throw NitError.credentialsFailed("No") }
                self.lock.withLock { self.stored[account] = nil }
            }
        )
    }
}

/// Keys in a folder of their own, which doesn't exist yet.
func withKeys(_ old: FakeKeychain = FakeKeychain(), _ body: (KeychainHelper, URL) throws -> Void) throws {
    let parent = FileManager.default.temporaryDirectory.appending(path: "nit.tests.\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }
    let base = parent.appending(path: ".renn", directoryHint: .isDirectory)
    try body(KeychainHelper(credentials: CredentialsStore(baseURL: base), legacy: old.legacy), base)
}

private func permissions(_ url: URL) -> Int? {
    (try? FileManager.default.attributesOfItem(atPath: url.path))?[.posixPermissions] as? Int
}

/// The keys, without the list of accounts that never look in the Keychain again.
private func contents(_ base: URL) -> [String: String]? {
    guard let data = try? Data(contentsOf: base.appending(path: "credentials.json")) else { return nil }
    return try? JSONDecoder().decode([String: String].self, from: data).filter { $0.key != CredentialsStore.managedEntry }
}

private func files(in base: URL) -> [String]? { try? FileManager.default.contentsOfDirectory(atPath: base.path) }

// MARK: - File

@Suite struct CredentialsStoreTests {
    private let manager = FileManager.default

    @Test func keepsKeysWhereOnlyTheUserCanReadThem() throws {
        try withKeys { keys, base in
            #expect(keys.readKey(account: "a") == .missing && !manager.fileExists(atPath: base.path))
            try keys.saveKey(" one\n", account: "a")
            try keys.saveKey("two", account: "b")
            #expect(contents(base) == ["a": "one", "b": "two"])
            #expect(permissions(base) == 0o700 && permissions(base.appending(path: "credentials.json")) == 0o600)
            try keys.saveKey("three", account: "a")
            #expect(keys.readKey(account: "a") == .found("three") && keys.readKey(account: "b") == .found("two"))
            try keys.deleteKey(account: "a")
            #expect(keys.readKey(account: "a") == .missing && keys.status(account: "b").source == .saved)
            // Nothing else is left lying around.
            #expect(files(in: base) == ["credentials.json"])
        }
    }

    @Test func closesWhatOthersCouldRead() throws {
        try withKeys { keys, base in
            let file = base.appending(path: "credentials.json")
            try manager.createDirectory(at: base, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o755])
            try Data(#"{"a":"one"}"#.utf8).write(to: file)
            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            #expect(keys.readKey(account: "a") == .found("one"))
            #expect(permissions(base) == 0o700 && permissions(file) == 0o600)
        }
    }

    /// Each write is a new file moved into place, so a reader sees the old keys or the new ones, never half of them.
    @Test func replacesTheFileAsAWhole() throws {
        try withKeys { keys, base in
            try keys.saveKey("one", account: "a")
            let open = try FileHandle(forReadingFrom: base.appending(path: "credentials.json"))
            // Left behind by a crash, and readable by everyone.
            let staging = base.appending(path: CredentialsStore.stagingName)
            try Data("half".utf8).write(to: staging)
            try manager.setAttributes([.posixPermissions: 0o644], ofItemAtPath: staging.path)
            try keys.saveKey("two", account: "a")
            let before = String(decoding: try open.readToEnd() ?? Data(), as: UTF8.self)
            #expect(before.contains("one"))
            #expect(contents(base) == ["a": "two"] && permissions(base.appending(path: "credentials.json")) == 0o600)
            #expect(!manager.fileExists(atPath: staging.path))
        }
    }

    @Test(arguments: ["folder", "file", "staging"])
    func neverFollowsALink(planted: String) throws {
        try withKeys { keys, base in
            let elsewhere = base.deletingLastPathComponent().appending(path: "elsewhere")
            try manager.createDirectory(at: elsewhere, withIntermediateDirectories: true)
            let target = elsewhere.appending(path: "credentials.json")
            let original = Data(#"{"a":"planted"}"#.utf8)
            try original.write(to: target)
            if planted == "folder" {
                try manager.createSymbolicLink(at: base, withDestinationURL: elsewhere)
            } else {
                try manager.createDirectory(at: base, withIntermediateDirectories: true)
                let name = planted == "file" ? CredentialsStore.fileName : CredentialsStore.stagingName
                try manager.createSymbolicLink(at: base.appending(path: name), withDestinationURL: target)
            }
            if planted == "staging" {
                try keys.saveKey("mine", account: "a")
                #expect(contents(base) == ["a": "mine"])
            } else {
                #expect(keys.readKey(account: "a") == .denied && keys.status(account: "a").source == .denied)
                #expect(throws: NitError.self) { try keys.saveKey("mine", account: "a") }
                #expect(throws: NitError.self) { try keys.deleteKey(account: "a") }
            }
            #expect(manager.contents(atPath: target.path) == original)
        }
    }

    @Test func aFileItCannotReadIsKeptAndReportedWithoutItsContents() throws {
        try withKeys(FakeKeychain(["a": "old"])) { keys, base in
            try manager.createDirectory(at: base, withIntermediateDirectories: true)
            let file = base.appending(path: "credentials.json")
            try Data(#"{"a": "sk-secret","#.utf8).write(to: file)
            #expect(keys.readKey(account: "a") == .denied)
            // Never another account's key instead.
            #expect(keys.resolveLinearAPIKey(environment: ["LINEAR_API_KEY": "other"]) == .denied)
            do {
                try keys.saveKey("sk-new", account: "a")
                Issue.record("Overwrote a file it couldn't read")
            } catch {
                #expect(error.localizedDescription.contains(file.path) && !error.localizedDescription.contains("sk-"))
            }
            #expect(manager.contents(atPath: file.path) == Data(#"{"a": "sk-secret","#.utf8))
        }
    }

    @Test func savingSeveralKeysAtOnceLosesNone() throws {
        try withKeys { keys, base in
            DispatchQueue.concurrentPerform(iterations: 40) { index in
                try? keys.saveKey("key \(index)", account: "account \(index)")
            }
            #expect(contents(base)?.count == 40)
        }
    }

    @Test func keysStayOutOfTheSettings() throws {
        let name = "nit.tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        try withKeys { keys, base in
            try keys.saveKey("sk-very-secret", account: "openai-api-key")
            var settings = NitSettings()
            settings.transcriptionProvider = .openai
            settings.useSpeechServiceForWriting(keyAccount: "openai-api-key")
            try SettingsStore(defaults: defaults).save(settings)
            #expect(!String(describing: defaults.persistentDomain(forName: name)).contains("secret"))
            let encoded = String(decoding: try JSONEncoder().encode(settings), as: UTF8.self)
            #expect(!encoded.contains("secret"))
            #expect(files(in: base) == ["credentials.json"])
        }
    }
}

// MARK: - Keys

@Suite struct KeychainHelperTests {
    @Test func anOldKeyMovesOnceAndIsNeverAskedForAgain() throws {
        let old = FakeKeychain(["a": "old", "b": "other"])
        try withKeys(old) { keys, base in
            // Looking whether there is one asks for nothing and moves nothing.
            #expect(keys.status(account: "a") == APIKeyStatus(source: .saved) && old.reads == 0)
            #expect(keys.readKey(account: "a") == .found("old") && old.reads == 1)
            #expect(old.accounts == ["b"])
            #expect(contents(base) == ["a": "old"] && permissions(base.appending(path: "credentials.json")) == 0o600)
            #expect(keys.readKey(account: "a") == .found("old") && keys.status(account: "a").source == .saved)
            #expect(old.reads == 1)
        }
    }

    @Test func savingAndClearingAlsoRemoveTheOldKey() throws {
        let old = FakeKeychain(["a": "old", "b": "old"])
        try withKeys(old) { keys, _ in
            try keys.saveKey("new", account: "a")
            #expect(keys.readKey(account: "a") == .found("new") && old.accounts == ["b"])
            try keys.saveKey(" ", account: "b")
            #expect(keys.readKey(account: "b") == .missing && old.accounts.isEmpty)
        }
    }

    @Test func anOldKeyThatCannotBeRemovedNeverWins() throws {
        try withKeys(FakeKeychain(["a": "old"], deniesDeletes: true)) { keys, _ in
            try keys.saveKey("new", account: "a")
            #expect(keys.readKey(account: "a") == .found("new"))
            // It is still in the Keychain, and the user should know.
            #expect(throws: NitError.credentialsFailed("No")) { try keys.deleteKey(account: "a") }
        }
    }

    @Test(arguments: [true, false])
    func anOldKeyThatCannotBeRemovedNeverComesBack(isReplacedFirst: Bool) throws {
        let old = FakeKeychain(["a": "old", "b": "other"], deniesDeletes: true)
        try withKeys(old) { keys, base in
            if isReplacedFirst { try keys.saveKey("new", account: "a") }
            #expect(throws: NitError.self) { try keys.deleteKey(account: "a") }
            // Also after Renn was opened again.
            let reopened = KeychainHelper(credentials: CredentialsStore(baseURL: base), legacy: old.legacy)
            for keys in [keys, reopened] {
                #expect(keys.readKey(account: "a") == .missing && keys.status(account: "a").source == .none)
            }
            #expect(old.accounts == ["a", "b"] && old.reads == 0)
            // Another account's is still found, and saving again works as ever.
            #expect(keys.readKey(account: "b") == .found("other"))
            try keys.saveKey("newer", account: "a")
            #expect(keys.readKey(account: "a") == .found("newer") && contents(base) == ["a": "newer", "b": "other"])
        }
    }

    /// Saved by the version before the list existed.
    @Test func aPlainFileStillLooksInTheKeychainForWhatItLacks() throws {
        let old = FakeKeychain(["b": "old"])
        try withKeys(old) { keys, base in
            try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
            try Data(#"{"a":"one"}"#.utf8).write(to: base.appending(path: "credentials.json"))
            #expect(keys.readKey(account: "a") == .found("one") && keys.status(account: "b").source == .saved)
            #expect(keys.readKey(account: "b") == .found("old") && old.accounts.isEmpty)
            #expect(contents(base) == ["a": "one", "b": "old"])
        }
    }

    @Test(arguments: ["disk", "status"])
    func anOldKeyIsOnlyDeletedOnceItsReplacementIsOnDisk(failure: String) throws {
        let old = FakeKeychain(["a": "old"], deniesStatus: failure == "status")
        try withKeys(old) { keys, base in
            let staging = base.appending(path: CredentialsStore.stagingName)
            // Nothing can be written while a folder is in the way.
            if failure == "disk" { try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: true) }
            #expect(keys.readKey(account: "a") == .found("old"))
            #expect(old.accounts == ["a"] && contents(base) == nil)
            guard failure == "disk" else { return #expect(keys.status(account: "a").source == .denied) }
            // It moves once that is possible again.
            try FileManager.default.removeItem(at: staging)
            #expect(keys.readKey(account: "a") == .found("old") && old.accounts.isEmpty && contents(base) == ["a": "old"])
        }
    }

    @Test func aKeyThatCannotBeMovedStillWorks() throws {
        let old = FakeKeychain(["a": "old"])
        try withKeys(old) { keys, base in
            let blocked = KeychainHelper(credentials: CredentialsStore(baseURL: base.appending(path: "none")), legacy: keys.legacy)
            #expect(blocked.readKey(account: "a") == .found("old") && old.accounts == ["a"])
        }
    }

    /// macOS may wait for the user for minutes, while Settings stays open.
    @Test(arguments: ["new", ""])
    func whatTheUserDoesDuringThePromptWins(newKey: String) throws {
        let old = FakeKeychain(["a": "old"])
        try withKeys(old) { keys, base in
            old.whileAsking = { try? keys.saveKey(newKey, account: "a") }
            #expect(keys.readKey(account: "a") == (newKey.isEmpty ? .missing : .found(newKey)))
            #expect(old.accounts.isEmpty && keys.status(account: "a").source == (newKey.isEmpty ? .none : .saved))
        }
    }

    @Test func resolvesInOrder() throws {
        let account = KeychainHelper.linearAccount
        try withKeys { keys, _ in
            #expect(keys.resolveLinearAPIKey(environment: [account: "e\n"]) == .found(key: "e", source: .environment))
            #expect(keys.resolveLinearAPIKey(environment: [account: ""]) == .missing)
            #expect(keys.resolveLinearAPIKey(environment: [:]) == .missing)
            try keys.saveKey("k", account: account)
            #expect(keys.resolveLinearAPIKey(environment: [account: "e"]) == .found(key: "k", source: .saved))
        }
    }

    /// A denied read is reported, never silently replaced by the environment's key.
    @Test func aDeniedKeyIsSurfacedInsteadOfFallingThrough() throws {
        let account = KeychainHelper.linearAccount
        try withKeys(FakeKeychain([account: "old"], deniesReads: true)) { keys, _ in
            let resolution = keys.resolveLinearAPIKey(environment: [account: "lin_api_other_account"])
            #expect(resolution == .denied && resolution.key == nil && resolution.source == .denied)
        }
    }

    /// Keys saved when Renn was called Pinpoint are under another name in the Keychain.
    @Test func looksUnderThePreviousNameOnlyWithoutAKeyUnderTheCurrentOne() throws {
        let current = FakeKeychain(["a": "new"]), former = FakeKeychain(["a": "old", "b": "former"])
        let keychain = current.legacy.fallingBack(to: former.legacy)
        #expect(keychain.read("a") == .found("new") && former.reads == 0)
        #expect(keychain.read("b") == .found("former") && keychain.status("b") == .saved)
        #expect(keychain.read("c") == .missing && keychain.status("c") == .none)
        try keychain.delete("a")
        #expect(current.accounts.isEmpty && former.accounts == ["b"])
        let denied = FakeKeychain(["b": "x"], deniesReads: true).legacy.fallingBack(to: former.legacy)
        #expect(denied.read("b") == .denied)
    }

    @Test func onlyNotFoundMeansThatThereIsNoKey() {
        #expect(LegacyKeychain.source(for: errSecItemNotFound) == .none && LegacyKeychain.source(for: errSecSuccess) == .saved)
        for status in [errSecAuthFailed, errSecUserCanceled, errSecInteractionNotAllowed, errSecNotAvailable, errSecIO, errSecInternalError] {
            #expect(LegacyKeychain.source(for: status) == .denied)
        }
    }

    @Test func statusShowsOnlyTheEndOfALongKey() {
        #expect(APIKeyStatus.mask("lin_api_abcdefghijklmnop1a2b") == "lin_api_••••••••1a2b")
        #expect(APIKeyStatus.mask("short") == "••••••••")
    }

    @Test func statusNeverAsksForTheKeyItself() {
        let query = LegacyKeychain.statusQuery(account: "a", service: "s")
        #expect(query[kSecReturnAttributes as String] as? Bool == true)
        #expect(query[kSecReturnData as String] == nil)
        #expect((query[kSecUseAuthenticationContext as String] as? LAContext)?.interactionNotAllowed == true)
    }

    @Test func linearStatusFallsBackToTheEnvironmentOnlyWithoutASavedKey() throws {
        let environment = ["LINEAR_API_KEY": "lin_api_abcdefghijklmnop1a2b"]
        try withKeys { keys, _ in
            #expect(keys.linearAPIKeyStatus(environment: [:]) == APIKeyStatus(source: .none))
            #expect(keys.linearAPIKeyStatus(environment: environment)
                == APIKeyStatus(source: .environment, maskedKey: "lin_api_••••••••1a2b"))
            try keys.saveKey("lin_api_saved", account: KeychainHelper.linearAccount)
            #expect(keys.linearAPIKeyStatus(environment: environment) == APIKeyStatus(source: .saved))
        }
    }
}
