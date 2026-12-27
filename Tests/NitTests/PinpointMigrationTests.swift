import Foundation
import Testing
@testable import NitKit

/// Every folder here is a temporary one. No test may touch the real `~/.pinpoint` or `~/.nit`.
@Suite struct PinpointMigrationTests {
    private let files = FileManager.default

    /// What Pinpoint left behind, and where Nit will keep its own, which doesn't exist yet.
    private func withHome(_ body: (_ old: URL, _ new: URL) throws -> Void) throws {
        let home = files.temporaryDirectory.appending(path: "nit-migration-\(UUID().uuidString)")
        defer { try? files.removeItem(at: home) }
        let old = home.appending(path: ".pinpoint")
        try files.createDirectory(at: old, withIntermediateDirectories: true)
        try body(old, home.appending(path: ".nit"))
    }

    private func write(_ text: String, to url: URL) throws {
        try files.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }

    private func permissions(_ url: URL) throws -> Int? {
        try files.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
    }

    private func names(in url: URL) throws -> [String] { try files.contentsOfDirectory(atPath: url.path).sorted() }

    @Test func copiesKeysAndModelsButNotSessions() throws {
        try withHome { old, new in
            let saved = CredentialsStore(baseURL: old)
            try saved.update { $0["linear"] = "one"; $0["cleared"] = nil }
            let model = WhisperModelManager.modelFolder(.accurate, in: old)
            try write("weights", to: model.appending(path: "weights.bin"))
            try write("", to: model.appending(path: ".pinpoint-complete"))
            try write("{}", to: WhisperModelManager.tokenizerFolder(.accurate, in: old).appending(path: "tokenizer.json"))
            try write("half", to: WhisperModelManager.modelFolder(.fast, in: old).appending(path: "weights.bin"))
            try write("{}", to: old.appending(path: "sessions/s/session.json"))

            PinpointMigration.run(from: old, to: new)

            let keys = CredentialsStore(baseURL: new)
            #expect(keys.read("linear") == .found("one") && keys.read("cleared") == .missing)
            #expect(try permissions(new) == 0o700 && permissions(new.appending(path: "credentials.json")) == 0o600)
            #expect(try names(in: new) == ["credentials.json", "models"])
            #expect(WhisperModelManager.isDownloaded(.accurate, in: new) && !WhisperModelManager.isDownloaded(.fast, in: new))
            #expect(files.fileExists(atPath: WhisperModelManager.tokenizerFolder(.accurate, in: new).appending(path: "tokenizer.json").path))
            // Pinpoint still has all of it.
            #expect(saved.read("linear") == .found("one"))
            #expect(try names(in: old) == ["credentials.json", "models", "sessions"])
            #expect(try names(in: model) == [".pinpoint-complete", "weights.bin"])
        }
    }

    @Test func neverReplacesWhatNitHas() throws {
        try withHome { old, new in
            try CredentialsStore(baseURL: old).update { $0["a"] = "old"; $0["b"] = "old" }
            try write("old", to: old.appending(path: "models/file"))
            try CredentialsStore(baseURL: new).update { $0["a"] = "new" }
            try write("new", to: new.appending(path: "models/file"))
            PinpointMigration.run(from: old, to: new)
            let keys = CredentialsStore(baseURL: new)
            #expect(keys.read("a") == .found("new") && keys.read("b") == nil)
            #expect(try String(contentsOf: new.appending(path: "models/file"), encoding: .utf8) == "new")
        }
    }

    /// A key deleted in Nit isn't brought back by the next launch.
    @Test func runsOnlyOnce() throws {
        try withHome { old, new in
            try CredentialsStore(baseURL: old).update { $0["a"] = "old" }
            PinpointMigration.run(from: old, to: new)
            try CredentialsStore(baseURL: new).update { $0["a"] = nil }
            PinpointMigration.run(from: old, to: new)
            #expect(CredentialsStore(baseURL: new).read("a") == .missing)
        }
    }

    @Test func leavesNothingBehindWithoutPinpointOrWithADamagedFile() throws {
        try withHome { old, new in
            PinpointMigration.run(from: old, to: new)
            PinpointMigration.run(from: old.appending(path: "missing"), to: new)
            try write("not JSON", to: old.appending(path: "credentials.json"))
            PinpointMigration.run(from: old, to: new)
            #expect(!files.fileExists(atPath: new.path))
        }
    }

    /// A planted link must not make Nit copy a file from elsewhere.
    @Test func neverFollowsALinkInPlaceOfTheKeys() throws {
        try withHome { old, new in
            let elsewhere = old.appending(path: "elsewhere.json")
            try write(#"{"a":"other"}"#, to: elsewhere)
            try files.createSymbolicLink(at: old.appending(path: "credentials.json"), withDestinationURL: elsewhere)
            PinpointMigration.run(from: old, to: new)
            #expect(!files.fileExists(atPath: new.path))
        }
    }
}
