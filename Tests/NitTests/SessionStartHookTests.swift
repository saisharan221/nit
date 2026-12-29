import Foundation
import Testing
@testable import NitKit

/// Every folder here is a temporary one, also for the real program.
@Suite struct SessionStartHookTests {
    private struct Place {
        let home = FileManager.default.temporaryDirectory.appending(path: "renn-hook-\(UUID().uuidString)")
        var store: SessionStore { SessionStore(baseURL: home.appending(path: ".renn")) }

        func write(_ text: String, to path: String) throws {
            let file = home.appending(path: path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(text.utf8).write(to: file)
        }

        func repository(_ path: String, remote: String? = nil) throws {
            try write(remote.map { "[core]\n\tbare = false\n[remote \"origin\"]\n\turl = \($0)\n" } ?? "[core]\n", to: "\(path)/.git/config")
        }

        func input(_ path: String) throws -> Data {
            try JSONSerialization.data(withJSONObject: ["cwd": home.appending(path: path).path, "session_id": "1", "source": "startup"])
        }

        /// What the agent is told in this folder.
        func context(_ path: String) throws -> String? {
            try SessionStartHook.output(for: input(path), store: store).map(Self.context)
        }

        static func context(_ output: Data) throws -> String {
            let json = try #require(try JSONSerialization.jsonObject(with: output) as? [String: [String: String]])
            #expect(Array(json.keys) == ["hookSpecificOutput"])
            #expect(json["hookSpecificOutput"]?["hookEventName"] == "SessionStart")
            return try #require(json["hookSpecificOutput"]?["additionalContext"])
        }
    }

    private func withPlace(_ body: (Place) async throws -> Void) async throws {
        let place = Place()
        defer { try? FileManager.default.removeItem(at: place.home) }
        try await body(place)
    }

    @Test func aProjectGoesByItsFolderItsRemoteOrItsSite() async throws {
        try await withPlace { place in
            try place.store.memory.saveNote("Older rule", project: "Renn")
            try place.store.memory.saveNote("Newer rule", project: "renn")
            try place.repository("RENN")
            try place.repository("Pinpoint", remote: "git@github.com:someone/renn.git")
            try place.repository("checkout", remote: "https://github.com/someone/Renn/")
            try place.write("", to: "Pinpoint/Sources/App/main.swift")
            let expected = """
                Renn saved rules for renn:
                - Newer rule
                - Older rule
                (Use renn_recall if you need screenshots or full walkthroughs.)
                """
            for folder in ["RENN", "Pinpoint", "Pinpoint/Sources/App", "checkout"] { #expect(try place.context(folder) == expected, "\(folder)") }

            try place.store.memory.saveNote("Site rule", project: "https://www.tryrenn.dev/pricing")
            try place.repository("site")
            try place.write(#"{"homepage": "https://tryrenn.dev"}"#, to: "site/package.json")
            #expect(try place.context("site")?.contains("for tryrenn.dev:\n- Site rule\n") == true)
        }
    }

    /// A linked worktree is often named after its branch.
    @Test func aWorktreeGoesByItsRepository() async throws {
        try await withPlace { place in
            try place.store.memory.saveNote("Of the repository", project: "shop")
            try place.store.memory.saveNote("Of another project", project: "billing")
            try place.repository("shop")
            try place.write("../..\n", to: "shop/.git/worktrees/billing/commondir")
            try place.write("gitdir: \(place.home.path)/shop/.git/worktrees/billing\n", to: "trees/billing/.git")
            let context = try #require(try place.context("trees/billing"))
            #expect(context.contains("Of the repository") && !context.contains("Of another project"))
        }
    }

    @Test func noProjectGetsTheRulesOfAnother() async throws {
        try await withPlace { place in
            for project in ["renn", "localhost:3000", "github.com", "127.0.0.1", "Google Chrome"] {
                try place.store.memory.saveNote("Rule of \(project)", project: project, app: "website", url: "http://localhost:3000/")
            }
            try place.repository("renn-website", remote: "git@github.com:renn/website.git")
            try place.repository("app")
            for homepage in ["https://github.com/someone/app#readme", "http://localhost:3000", "http://127.0.0.1", "renn", ""] {
                try place.write("{\"homepage\": \"\(homepage)\"}", to: "app/package.json")
                #expect(try place.context("app") == nil, "\(homepage)")
            }
            #expect(try place.context("renn-website") == nil)
            #expect(try place.context("missing/folder") == nil)
        }
    }

    /// Only what the user saved as a rule. Everything else waits until an agent asks.
    @Test func nothingFromASessionAndNothingDeletedIsPrinted() async throws {
        try await withPlace { place in
            let store = place.store
            try place.repository("shop")
            var pins = [PinItem(title: "Included", appName: "shop"), PinItem(title: "Unchecked", appName: "shop")]
            pins[1].isSelectedForExport = false
            let session = try await store.createSession()
            for pin in pins { try await store.addPin(pin, annotatedPNG: nil, croppedPNG: nil, sessionID: session.id) }
            _ = try await store.finalizeSession(id: session.id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
            #expect(try store.recall { try $0.recall(.init(project: "shop")) }.entries.isEmpty == false)
            #expect(try place.context("shop") == nil)

            let id = try store.memory.saveNote("Use token=sk-ant-REDACTED never", project: "shop")
            let context = try #require(try place.context("shop"))
            #expect(context.contains("Use ") && !context.contains("abcdefghij") && !context.contains("Included") && !context.contains("Unchecked"))
            try store.memory.deleteNote(id: id)
            #expect(try place.context("shop") == nil)
        }
    }

    /// A memory that can't catch up with the disk might still hold what the user deleted.
    @Test func aMemoryThatCannotBeTrustedSaysNothing() async throws {
        try await withPlace { place in
            try place.repository("shop")
            #expect(try place.context("shop") == nil)
            #expect(!FileManager.default.fileExists(atPath: place.home.appending(path: ".renn").path))

            try place.store.memory.saveNote("A rule", project: "shop")
            try place.write("in the way", to: ".renn/sessions")
            #expect(try place.context("shop") == nil)
            try FileManager.default.removeItem(at: place.home.appending(path: ".renn/sessions"))
            #expect(try place.context("shop") != nil)
            for suffix in ["-wal", "-shm"] { try? FileManager.default.removeItem(at: place.home.appending(path: ".renn/memory.sqlite\(suffix)")) }
            try place.write("no database at all, but long enough to be looked at as if it were one", to: ".renn/memory.sqlite")
            #expect(try place.context("shop") == nil)
        }
    }

    @Test func staysShort() {
        func rules(_ count: Int, length: Int) -> [ProjectNote] {
            (0..<count).map { ProjectNote(id: "", projectKey: "shop", appName: nil, url: nil, note: "\($0) " + String(repeating: "x", count: length), updatedAt: .now) }
        }
        let many = SessionStartHook.context(rules(25, length: 5)).split(separator: "\n")
        #expect(many.count == 23 && many[1] == "- 0 xxxxx" && many[20] == "- 19 xxxxx")
        #expect(many[21] == "- 5 older rules left out. Find them with renn_recall.")
        for length in [100, 399, 2_000] {
            let context = SessionStartHook.context(rules(200, length: length))
            #expect(context.count <= SessionStartHook.maxLength && context.contains("\n- 3 xx"), "\(length)")
        }
    }

    // MARK: The real program

    private func run(_ arguments: [String], _ input: Data?, home: URL) async throws -> (output: Data, status: Int32) {
        let program = Bundle(for: BundleToken.self).bundleURL.deletingLastPathComponent().appending(path: "Renn")
        let process = Process(), stdin = Pipe(), stdout = Pipe()
        process.executableURL = program
        process.arguments = arguments
        process.environment = ["CFFIXED_USER_HOME": home.path, "HOME": home.path]
        (process.standardInput, process.standardOutput) = (stdin, stdout)
        try process.run()
        // Left open when nil, like an agent that forgets to close it.
        if let input {
            try stdin.fileHandleForWriting.write(contentsOf: input)
            try stdin.fileHandleForWriting.close()
        }
        let output = try stdout.fileHandleForReading.readToEnd() ?? Data()
        process.waitUntilExit()
        return (output, process.terminationStatus)
    }

    @Test func theProgramPrintsRulesOrNothingAndNeverFails() async throws {
        try await withPlace { place in
            try place.repository("shop")
            try place.repository("other")
            let id = try place.store.memory.saveNote("Buttons are red", project: "shop")
            let hook = SessionStartHook.arguments
            let found = try await run(hook, place.input("shop"), home: place.home)
            #expect(found.status == 0)
            #expect(try Place.context(found.output).contains("- Buttons are red\n"))

            func expectNothing(_ input: Data?, _ arguments: [String] = SessionStartHook.arguments) async throws {
                let result = try await run(arguments, input, home: place.home)
                #expect(result.output.isEmpty && result.status == 0, "\(arguments) \(input.map { String(decoding: $0, as: UTF8.self) } ?? "open")")
            }
            for input in [try place.input("other"), Data(), Data("nonsense".utf8), Data("{}".utf8), nil] { try await expectNothing(input) }
            try await expectNothing(place.input("shop"), ["--hook", "later"])
            try place.store.memory.deleteNote(id: id)
            try await expectNothing(place.input("shop"))
        }
    }
}

private final class BundleToken {}
