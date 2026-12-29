import Foundation
import os

/// Renn was called Nit. The first launch brings over the API keys, the Whisper models, the recorded sessions and the
/// settings, so nobody loses anything or has to set it up again. `~/.nit` stays as it is.
enum NitMigration {
    static let formerBaseURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".nit", isDirectory: true)
    private static let logger = Logger(subsystem: "com.renn", category: "migration")

    private static let settingsMigratedKey = "renn.migratedNitSettings"
    static let copiedSessionsName = ".copied-nit-sessions"

    /// The sessions that came over. JSON, so a file that was cut short can't pass for a shorter list.
    private struct CopiedSessions: Codable {
        var version = 1
        var migrated: [String]
    }

    /// Call before anything reads the settings, and never for `--mcp`.
    static func run() {
        run(from: formerBaseURL, pinpoint: PinpointMigration.formerBaseURL, to: SessionStore.defaultBaseURL)
        guard let nit = UserDefaults(suiteName: "com.videntic.nit"), let pinpoint = UserDefaults(suiteName: "com.videntic.pinpoint")
        else { return }
        migrateSettings(from: nit, pinpoint: pinpoint, to: .standard)
    }

    /// Never replaces what Renn already has. What fails is tried again at the next launch.
    static func run(from nit: URL, pinpoint: URL, to new: URL) {
        // Nit already took what it wanted from Pinpoint. What was deleted or couldn't be read since mustn't come back.
        guard (try? FileManager.default.attributesOfItem(atPath: nit.path)) != nil else {
            return PinpointMigration.run(from: pinpoint, to: new)
        }
        PinpointMigration.run(from: nit, to: new)
        copySessions(from: nit, to: new)
    }

    // MARK: Sessions

    /// Each one comes over once, so deleting it in Renn is final. One that Nit is still recording or transcribing waits
    /// for a later launch.
    static func copySessions(from nit: URL, to new: URL) {
        let files = FileManager.default
        let source = nit.appendingPathComponent("sessions", isDirectory: true)
        let target = new.appendingPathComponent("sessions", isDirectory: true)
        let list = new.appendingPathComponent(copiedSessionsName)
        let known: [String]?
        do { known = try copiedSessions(in: list) } catch {
            // Copying them again could bring back what the user deleted since.
            return logger.error("No sessions copied, since \(copiedSessionsName) can't be read: \(error.localizedDescription)")
        }
        let waiting = Set((try? files.contentsOfDirectory(atPath: source.path)) ?? []).subtracting(known ?? []).filter { id in
            let folder = source.appendingPathComponent(id, isDirectory: true)
            let type = try? files.attributesOfItem(atPath: folder.path)[.type] as? FileAttributeType
            return SessionStore.isGeneratedID(id) && type == .typeDirectory && !SessionLock.isHeld(in: folder)
        }
        guard !waiting.isEmpty else { return }

        var copied = known ?? []
        do {
            try PinpointMigration.withStagingFolder(in: new) { staging in
                try files.createDirectory(at: target, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                for id in waiting.sorted() {
                    let (copy, place) = (staging.appendingPathComponent(id), target.appendingPathComponent(id))
                    do {
                        if !files.fileExists(atPath: place.path) {
                            try files.copyItem(at: source.appendingPathComponent(id), to: copy)
                            try movePaths(in: copy.appendingPathComponent("bundle.md"), from: nit, to: new)
                            try files.moveItem(at: copy, to: place)
                        }
                        copied.append(id)
                    } catch {
                        logger.error("Copying session \(id) failed: \(error.localizedDescription)")
                    }
                }
                // Only the first time: later, they may be gone because the user deleted every session.
                for name in known == nil ? ["latest.json", "latest.md"] : [] {
                    let (copy, place) = (staging.appendingPathComponent(name), new.appendingPathComponent(name))
                    guard !files.fileExists(atPath: place.path) else { continue }
                    try? files.copyItem(at: nit.appendingPathComponent(name), to: copy)
                    try movePaths(in: copy, from: nit, to: new)
                    try? files.moveItem(at: copy, to: place)
                }
                guard !copied.isEmpty else { return }
                let written = staging.appendingPathComponent(copiedSessionsName)
                let data = try JSONEncoder().encode(CopiedSessions(migrated: copied))
                guard files.createFile(atPath: written.path, contents: data, attributes: [.posixPermissions: 0o600]),
                      rename(written.path, list.path) == 0
                else { throw CocoaError(.fileWriteUnknown) }
            }
        } catch {
            logger.error("Copying the sessions failed: \(error.localizedDescription)")
        }
    }

    /// Nil only if there is no list, so nothing was copied yet. One that is there but isn't a list of sessions is an error.
    private static func copiedSessions(in list: URL) throws -> [String]? {
        var info = stat()
        guard lstat(list.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(.init(rawValue: errno) ?? .EIO)
        }
        let copied = try JSONDecoder().decode(CopiedSessions.self, from: Data(contentsOf: list))
        guard copied.version == 1, copied.migrated.allSatisfy(SessionStore.isGeneratedID) else { throw CocoaError(.fileReadCorruptFile) }
        return copied.migrated
    }

    /// Exports name their files with absolute paths, which would go on pointing into Nit's folder.
    private static func movePaths(in file: URL, from nit: URL, to new: URL) throws {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return }
        func encoded(_ url: URL) -> String { url.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? url.path }
        let moved = text.replacing(nit.path + "/sessions/", with: new.path + "/sessions/")
            .replacing(encoded(nit) + "/sessions/", with: encoded(new) + "/sessions/")
        if moved != text { try Data(moved.utf8).write(to: file, options: .atomic) }
    }

    // MARK: Settings

    /// Once only, like Pinpoint's, which come next if Nit never had them. When Nit's can't be read, Renn starts with the
    /// choices that still can, everything else is a no, and nothing acts on them as if the user had never said no.
    static func migrateSettings(from nit: UserDefaults, pinpoint: UserDefaults, to new: UserDefaults) {
        let store = SettingsStore(defaults: new), former = SettingsStore(defaults: nit, key: "nit.settings")
        if !new.bool(forKey: settingsMigratedKey), store.knowsUserChoices, former.stored != .missing {
            if !former.knowsUserChoices { store.markChoicesUnknown() }
            do {
                if case .valid(let current) = store.stored {
                    try store.save(PinpointMigration.merge(former.load(), into: current))
                } else {
                    try store.save(former.load())
                }
            } catch {
                return logger.error("Copying the settings failed: \(error.localizedDescription)")
            }
            if nit.bool(forKey: "nit.migratedPinpointSettings") { new.set(true, forKey: PinpointMigration.settingsMigratedKey) }
            new.set(true, forKey: settingsMigratedKey)
        }
        PinpointMigration.migrateSettings(from: pinpoint, to: new)
    }
}
