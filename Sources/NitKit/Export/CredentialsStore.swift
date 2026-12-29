import Darwin
import Foundation

/// API keys in `credentials.json`, readable only by the user, like `~/.ssh`. Unlike a Keychain item, it isn't tied to
/// the build that saved it, so macOS never asks for a password after an update.
struct CredentialsStore: Sendable {
    static let fileName = "credentials.json"
    /// Holds a new version until it is complete. A crash can leave one behind, which the next write replaces.
    static let stagingName = ".credentials.json.tmp"
    /// Lists the managed accounts among the keys, as text, so the file stays a plain list that other versions can read.
    static let managedEntry = "migratedAccounts"

    struct Contents: Equatable {
        fileprivate(set) var keys: [String: String] = [:]
        /// Whose key was ever saved, moved or deleted here. For these, whatever is left in the Keychain is out of date.
        fileprivate(set) var managed: Set<String> = []

        /// Setting it, also to nil, makes the account managed.
        subscript(account: String) -> String? {
            get { keys[account].flatMap(KeychainHelper.trimmed) }
            set {
                keys[account] = newValue
                managed.insert(account)
            }
        }

        fileprivate init(entries: [String: String]) {
            keys = entries
            managed = Set(keys.removeValue(forKey: CredentialsStore.managedEntry)?.components(separatedBy: ",") ?? [])
        }

        fileprivate var entries: [String: String] {
            managed.isEmpty ? keys : keys.merging([CredentialsStore.managedEntry: managed.sorted().joined(separator: ",")]) { $1 }
        }
    }

    let baseURL: URL

    init(baseURL: URL = SessionStore.defaultBaseURL) {
        self.baseURL = baseURL
    }

    /// `.denied` when there is a file that can't be trusted or understood, which is not the same as no key. Nil when the
    /// account was never managed here, so there may be a key in the Keychain; `.missing` when there is none to look for.
    func read(_ account: String) -> KeychainRead? {
        do {
            guard let directory = try openDirectory(creating: false) else { return nil }
            defer { close(directory) }
            let contents = try contents(of: directory)
            return contents[account].map(KeychainRead.found) ?? (contents.managed.contains(account) ? .missing : nil)
        } catch {
            return .denied
        }
    }

    /// Changes the keys while no other thread or Renn can. `afterwards` runs before anyone else gets their turn, and
    /// only once the change is on disk.
    func update<Value>(_ change: (inout Contents) -> Value, afterwards: () -> Void = {}) throws -> Value {
        guard let directory = try openDirectory(creating: true) else { throw failure("it couldn’t be created") }
        defer { close(directory) }
        while flock(directory, LOCK_EX) != 0 {
            guard errno == EINTR else { throw failure(Self.reason()) }
        }
        let saved = try contents(of: directory)
        var changed = saved
        let value = change(&changed)
        if changed != saved { try write(changed, in: directory) }
        afterwards()
        return value
    }

    /// Copies the keys of `other`, unless there is a file here already. That one is left as it is.
    func adopt(_ other: CredentialsStore) throws {
        guard let source = try other.openDirectory(creating: false) else { return }
        defer { close(source) }
        let saved = try other.contents(of: source)
        guard saved != Contents(entries: [:]), let directory = try openDirectory(creating: true) else { return }
        defer { close(directory) }
        while flock(directory, LOCK_EX) != 0 {
            guard errno == EINTR else { throw failure(Self.reason()) }
        }
        var info = stat()
        guard fstatat(directory, Self.fileName, &info, AT_SYMLINK_NOFOLLOW) != 0, errno == ENOENT else { return }
        try write(saved, in: directory)
    }

    // MARK: Files

    /// Nil if there is none. Closing it also ends a lock.
    private func openDirectory(creating: Bool) throws -> Int32? {
        if creating, mkdir(baseURL.path, 0o700) != 0, errno != EEXIST { throw failure(Self.reason()) }
        let directory = open(baseURL.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else {
            if errno == ENOENT { return nil }
            throw failure(Self.reason())
        }
        do {
            try secure(directory, S_IFDIR, 0o700)
            return directory
        } catch {
            close(directory)
            throw error
        }
    }

    private func contents(of directory: Int32) throws -> Contents {
        // Without O_NONBLOCK, a planted pipe would hang this forever.
        let descriptor = openat(directory, Self.fileName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else {
            if errno == ENOENT { return Contents(entries: [:]) }
            throw failure(Self.reason())
        }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        try secure(descriptor, S_IFREG, 0o600)
        guard let data = try? file.readToEnd(), let entries = try? JSONDecoder().decode([String: String].self, from: data) else {
            // Never overwritten, since the other keys in it may still be saved by hand.
            throw failure("it isn’t valid JSON. Fix or delete it")
        }
        return Contents(entries: entries)
    }

    /// Never through a link, and readable by nobody else from the moment it exists.
    private func write(_ contents: Contents, in directory: Int32) throws {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(contents.entries)
        unlinkat(directory, Self.stagingName, 0)
        let descriptor = openat(directory, Self.stagingName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard descriptor >= 0 else { throw failure(Self.reason()) }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        do {
            try secure(descriptor, S_IFREG, 0o600)
            try file.write(contentsOf: data)
            try file.synchronize()
            guard renameat(directory, Self.stagingName, directory, Self.fileName) == 0 else { throw failure(Self.reason()) }
        } catch {
            unlinkat(directory, Self.stagingName, 0)
            throw error is NitError ? error : failure(error.localizedDescription)
        }
        // Not every file system can do this for a folder.
        guard fsync(directory) == 0 || errno == EINVAL || errno == ENOTSUP else { throw failure(Self.reason()) }
    }

    /// Accepts only the user's own, of the right type, and closes it to everyone else.
    private func secure(_ descriptor: Int32, _ type: mode_t, _ permissions: mode_t) throws {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw failure(Self.reason()) }
        guard info.st_mode & S_IFMT == type, info.st_uid == geteuid() else { throw failure("it isn’t your own file") }
        guard info.st_mode & 0o7777 == permissions || fchmod(descriptor, permissions) == 0 else { throw failure(Self.reason()) }
    }

    private static func reason() -> String {
        errno == ELOOP || errno == ENOTDIR ? "a symbolic link or another file is in its place" : String(cString: strerror(errno))
    }

    private func failure(_ reason: String) -> NitError {
        .credentialsFailed("Couldn’t use \(baseURL.appendingPathComponent(Self.fileName).path): \(reason).")
    }
}
