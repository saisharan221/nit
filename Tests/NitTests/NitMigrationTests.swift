import Foundation
import Testing
@testable import NitKit

/// Every folder and every suite here is a temporary one. No test may touch the real `~/.nit`, `~/.renn` or preferences.
@Suite struct NitMigrationTests {
    private struct Folders { let nit, pinpoint, renn: URL }
    private let files = FileManager.default

    private func withFolders(_ body: (Folders) async throws -> Void) async throws {
        let home = files.temporaryDirectory.appending(path: "nit-migration-\(UUID().uuidString)")
        defer { try? files.removeItem(at: home) }
        try files.createDirectory(at: home.appending(path: ".nit"), withIntermediateDirectories: true)
        try await body(Folders(nit: home.appending(path: ".nit"), pinpoint: home.appending(path: ".pinpoint"), renn: home.appending(path: ".renn")))
    }

    private func migrate(_ folders: Folders) { NitMigration.run(from: folders.nit, pinpoint: folders.pinpoint, to: folders.renn) }

    private func permissions(_ url: URL) throws -> Int? {
        try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    /// A finished session, as Nit saved it.
    @discardableResult
    private func record(in base: URL, daysAgo: Double = 0) async throws -> String {
        let store = SessionStore(baseURL: base)
        let id = try await store.createSession(startedAt: Date(timeIntervalSinceNow: -86_400 * daysAgo)).id
        try await store.addPin(PinItem(title: "Pin", appName: "Chrome"), annotatedPNG: Data("png".utf8), croppedPNG: nil, sessionID: id)
        try await store.finalizeSession(id: id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
        return id
    }

    @Test func bringsOverKeysModelsAndSessions() async throws {
        try await withFolders { folders in
            try CredentialsStore(baseURL: folders.nit).update { $0["linear"] = "one"; $0["cleared"] = nil }
            // Deleted in Nit, or never wanted there.
            try CredentialsStore(baseURL: folders.pinpoint).update { $0["linear"] = "old"; $0["cleared"] = "old"; $0["groq"] = "old" }
            let model = WhisperModelManager.modelFolder(.accurate, in: folders.nit)
            try files.createDirectory(at: model, withIntermediateDirectories: true)
            try Data().write(to: model.appending(path: ".nit-complete"))
            let ids = [try await record(in: folders.nit, daysAgo: 1), try await record(in: folders.nit)]
            let before = try files.subpathsOfDirectory(atPath: folders.nit.path).sorted()

            migrate(folders)

            let keys = CredentialsStore(baseURL: folders.renn)
            #expect(keys.read("linear") == .found("one") && keys.read("cleared") == .missing && keys.read("groq") == nil)
            #expect(try permissions(folders.renn) == 0o700 && permissions(folders.renn.appending(path: "credentials.json")) == 0o600)
            #expect(WhisperModelManager.isDownloaded(.accurate, in: folders.renn))
            let store = SessionStore(baseURL: folders.renn)
            #expect(await store.listSessions().map(\.id) == ids.reversed())
            #expect(try await store.latestSession()?.id == ids[1])
            #expect(try permissions(folders.renn.appending(path: "sessions")) == 0o700 && permissions(store.directory(for: ids[0])) == 0o700)
            // What names files names the copies, which are all there.
            for file in ["sessions/\(ids[0])/bundle.md", "sessions/\(ids[1])/bundle.md", "latest.md", "latest.json"] {
                let text = try String(contentsOf: folders.renn.appending(path: file), encoding: .utf8)
                #expect(text.contains("/.renn/sessions/") && !text.contains("/.nit/"), "\(file)")
            }
            #expect(files.fileExists(atPath: store.directory(for: ids[0]).appending(path: "pins/pin-001-annotated.png").path))
            // Nit still has all of it, and nothing half-done is left.
            #expect(try files.subpathsOfDirectory(atPath: folders.nit.path).sorted() == before)
            #expect(try !files.contentsOfDirectory(atPath: folders.renn.path).contains { $0.hasPrefix(".migration") })
        }
    }

    @Test func aDeletedSessionStaysDeletedAndRennsOwnStay() async throws {
        try await withFolders { folders in
            let own = try await record(in: folders.renn, daysAgo: 2)
            let ids = [try await record(in: folders.nit, daysAgo: 1), try await record(in: folders.nit)]
            migrate(folders)
            let store = SessionStore(baseURL: folders.renn)
            #expect(await store.listSessions().map(\.id) == [ids[1], ids[0], own])
            for id in ids { try await store.deleteSession(id: id) }
            migrate(folders)
            #expect(await store.listSessions().map(\.id) == [own])
        }
    }

    @Test(arguments: ["cut short", "a short ID", "another version", "not text", "not JSON", "empty", "a folder", "locked", "a dead link"])
    func aListItCannotReadIsNoFirstRun(what: String) async throws {
        try await withFolders { folders in
            let id = try await record(in: folders.nit)
            migrate(folders)
            let store = SessionStore(baseURL: folders.renn)
            try await store.deleteSession(id: id)
            try await record(in: folders.nit)

            let list = folders.renn.appending(path: NitMigration.copiedSessionsName)
            let saved = try Data(contentsOf: list)
            #expect(try JSONSerialization.jsonObject(with: saved) as? NSDictionary == ["version": 1, "migrated": [id]])
            #expect(try permissions(list) == 0o600)
            let damaged: Data? = switch what {
            case "cut short": saved.dropLast()
            case "a short ID": Data(#"{"version":1,"migrated":["\#(id.dropLast())"]}"#.utf8)
            case "another version": Data(#"{"version":2,"migrated":["\#(id)"]}"#.utf8)
            case "not text": Data([0xFF, 0xFE, 0x00, 0xD8])
            case "not JSON": Data(id.utf8)
            case "empty": Data()
            default: nil
            }
            try damaged?.write(to: list)
            if ["a folder", "a dead link"].contains(what) { try files.removeItem(at: list) }
            if what == "a folder" { try files.createDirectory(at: list, withIntermediateDirectories: false) }
            if what == "a dead link" { try files.createSymbolicLink(at: list, withDestinationURL: folders.renn.appending(path: "gone")) }
            if what == "locked" { try files.setAttributes([.posixPermissions: 0], ofItemAtPath: list.path) }
            let before = try files.attributesOfItem(atPath: list.path)[.systemFileNumber] as? Int
            migrate(folders)
            #expect(await store.listSessions().isEmpty)
            #expect(try files.attributesOfItem(atPath: list.path)[.systemFileNumber] as? Int == before)
            if let damaged { #expect(try Data(contentsOf: list) == damaged) }
        }
    }

    @Test func aSessionStillInUseComesLater() async throws {
        try await withFolders { folders in
            let nit = SessionStore(baseURL: folders.nit)
            let live = try await nit.createSession(isRecording: true).id
            let done = try await record(in: folders.nit, daysAgo: 1)
            migrate(folders)
            let store = SessionStore(baseURL: folders.renn)
            #expect(await store.listSessions().map(\.id) == [done])
            await nit.release(live)
            migrate(folders)
            #expect(await store.listSessions().map(\.id) == [live, done])
        }
    }

    /// Links could lead anywhere, and damaged keys must not be replaced by older ones.
    @Test(arguments: ["link", "damaged"])
    func keysThatCannotBeTrustedAreLeftAlone(what: String) async throws {
        try await withFolders { folders in
            let file = folders.nit.appending(path: "credentials.json"), elsewhere = folders.nit.appending(path: "elsewhere.json")
            try Data(#"{"a":"other"}"#.utf8).write(to: elsewhere)
            if what == "link" { try files.createSymbolicLink(at: file, withDestinationURL: elsewhere) } else { try Data("{".utf8).write(to: file) }
            try CredentialsStore(baseURL: folders.pinpoint).update { $0["a"] = "old" }
            let sessions = folders.nit.appending(path: "sessions")
            try files.createDirectory(at: sessions, withIntermediateDirectories: true)
            try files.createSymbolicLink(at: sessions.appending(path: "linked"), withDestinationURL: folders.pinpoint)
            migrate(folders)
            #expect(!files.fileExists(atPath: folders.renn.path))
        }
    }

    @Test func withoutNitPinpointStillComesOver() async throws {
        try await withFolders { folders in
            try files.removeItem(at: folders.nit)
            try CredentialsStore(baseURL: folders.pinpoint).update { $0["a"] = "old" }
            migrate(folders)
            #expect(CredentialsStore(baseURL: folders.renn).read("a") == .found("old"))
        }
    }

    // MARK: Settings

    private func withDefaults(_ body: (_ nit: UserDefaults, _ pinpoint: UserDefaults, _ new: UserDefaults) throws -> Void) throws {
        let names = (0..<3).map { "nit.tests.\($0).\(UUID().uuidString)" }
        let suites = try names.map { try #require(UserDefaults(suiteName: $0)) }
        defer { for (suite, name) in zip(suites, names) { suite.removePersistentDomain(forName: name) } }
        var cloud = NitSettings()
        cloud.transcriptionProvider = .openai
        cloud.writingProvider = .openai
        cloud.linearTeamKey = "OLD"
        try SettingsStore(defaults: suites[1], key: "pinpoint.settings").save(cloud)
        try body(suites[0], suites[1], suites[2])
    }

    /// Every no the user ever gave.
    private var careful: NitSettings {
        var settings = NitSettings()
        settings.chooseTranscriptionProvider(.local)
        settings.chooseWritingProvider(.appleOnDevice)
        settings.sendScreenshotsToCloudLLM = false
        settings.disconnectedAgentApps = ["cursor"]
        settings.githubRepo = "acme/web"
        settings.linearTeamKey = "VID"
        return settings
    }

    private func isCareful(_ settings: NitSettings) -> Bool {
        settings.transcriptionProvider == .local && settings.keepsTranscriptionLocal && settings.writingProvider == .appleOnDevice
            && settings.keepsWritingOnDevice && !settings.sendScreenshotsToCloudLLM && settings.disconnectedAgentApps == ["cursor"]
    }

    @Test(arguments: [true, false])
    func everyChoiceMadeInNitSurvives(hasOpenedRenn: Bool) throws {
        try withDefaults { nit, pinpoint, new in
            try SettingsStore(defaults: nit, key: "nit.settings").save(careful)
            let store = SettingsStore(defaults: new)
            if hasOpenedRenn { try store.save(NitSettings()) }
            NitMigration.migrateSettings(from: nit, pinpoint: pinpoint, to: new)
            #expect(store.load() == careful && store.knowsUserChoices)

            // Going back to a default in Renn isn't undone by the next launch.
            try store.save(NitSettings())
            NitMigration.migrateSettings(from: nit, pinpoint: pinpoint, to: new)
            #expect(store.load() == NitSettings())
        }
    }

    /// What Nit took over and the user then cleared doesn't return from Pinpoint. What it never took over still comes.
    @Test(arguments: [true, false])
    func pinpointOnlyFillsInWhatNitNeverHad(hadMigrated: Bool) throws {
        try withDefaults { nit, pinpoint, new in
            try SettingsStore(defaults: nit, key: "nit.settings").save(NitSettings())
            nit.set(hadMigrated, forKey: "nit.migratedPinpointSettings")
            NitMigration.migrateSettings(from: nit, pinpoint: pinpoint, to: new)
            let settings = SettingsStore(defaults: new).load()
            #expect(settings.linearTeamKey == (hadMigrated ? "" : "OLD"))
            #expect(settings.transcriptionProvider == (hadMigrated ? .local : .openai))
        }
    }

    /// Nit's are damaged, or were once and then saved over. What can be read is kept, Pinpoint's don't step in, and Renn
    /// knows that it doesn't know.
    @Test(arguments: ["damaged", "saved over"])
    func choicesNitLostAreNotTakenForAYes(what: String) throws {
        try withDefaults { nit, pinpoint, new in
            let former = SettingsStore(defaults: nit, key: "nit.settings")
            try former.save(careful)
            var raw = try #require(nit.dictionary(forKey: "nit.settings"))
            raw["linearTeamKey"] = 123
            nit.set(raw, forKey: "nit.settings")
            if what == "saved over" { try former.save(former.load()) }
            let before = nit.object(forKey: "nit.settings") as? NSObject
            NitMigration.migrateSettings(from: nit, pinpoint: pinpoint, to: new)
            let store = SettingsStore(defaults: new)
            #expect(isCareful(store.load()) && !store.knowsUserChoices && store.load().linearTeamKey.isEmpty)
            #expect(nit.object(forKey: "nit.settings") as? NSObject == before)
        }
    }

    @Test func neverReplacesRennSettingsItCannotRead() throws {
        try withDefaults { nit, pinpoint, new in
            try SettingsStore(defaults: nit, key: "nit.settings").save(NitSettings())
            new.set("damaged", forKey: "renn.settings")
            NitMigration.migrateSettings(from: nit, pinpoint: pinpoint, to: new)
            #expect(new.string(forKey: "renn.settings") == "damaged" && !new.bool(forKey: "renn.migratedNitSettings"))
        }
    }

    @Test func withoutNitPinpointsSettingsComeOver() throws {
        try withDefaults { nit, pinpoint, new in
            NitMigration.migrateSettings(from: nit, pinpoint: pinpoint, to: new)
            #expect(SettingsStore(defaults: new).load().linearTeamKey == "OLD")
        }
    }
}
