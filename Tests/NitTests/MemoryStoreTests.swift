import SwiftUI
import Testing
@testable import NitKit

/// Every folder here is a temporary one. No test may touch the real `~/.renn`.
@Suite struct MemoryStoreTests {
    private var files: FileManager { .default }

    private func withStore(_ body: (SessionStore) async throws -> Void) async throws {
        let base = files.temporaryDirectory.appending(path: "renn-memory-\(UUID().uuidString)")
        defer { try? files.removeItem(at: base) }
        try await body(SessionStore(baseURL: base))
    }

    private func pin(
        _ title: String, note: String = "", expected: String = "", app: String = "Google Chrome",
        url: String? = "http://localhost:3000/billing?tab=1", component: String? = nil, selected: Bool = true, createdAt: Date = Date()
    ) -> PinItem {
        PinItem(
            createdAt: createdAt, title: title, note: note, expectedBehavior: expected, appName: app, url: url, componentHint: component,
            isSelectedForExport: selected
        )
    }

    @discardableResult
    private func record(_ pins: [PinItem], speech: [String] = [], daysAgo: Double = 0, in store: SessionStore) async throws -> QASession {
        let session = try await store.createSession(startedAt: Date(timeIntervalSinceNow: -86_400 * daysAgo))
        for pin in pins { try await store.addPin(pin, annotatedPNG: Data("png".utf8), croppedPNG: nil, sessionID: session.id) }
        try await store.updateSession(session.id) {
            $0.transcriptSegments = speech.map { TranscriptSegment(offsetSeconds: 0, text: $0) }
        }
        return try await store.finalizeSession(id: session.id) { MarkdownExporter.renderSession($0, sessionDirectory: $1) }
    }

    private func titles(_ store: SessionStore, _ text: String? = nil, project: String? = nil, app: String? = nil, url: String? = nil) throws -> [String] {
        try store.memory.recall(.init(text: text, project: project, app: app, url: url, limit: 25)).entries.map(\.title)
    }

    /// Everything SQLite has on disk, in all of its files.
    private func bytes(_ store: SessionStore) throws -> Data {
        try ["", "-wal", "-shm"].map { store.baseURL.path + "/" + MemoryStore.fileName + $0 }
            .filter(files.fileExists).reduce(Data()) { try $0 + Data(contentsOf: URL(filePath: $1)) }
    }

    private func contains(_ store: SessionStore, _ text: String) throws -> Bool { try bytes(store).range(of: Data(text.utf8)) != nil }

    // MARK: Sessions

    @Test func followsASessionFromSavingToDeleting() async throws {
        try await withStore { store in
            let session = try await record(
                [pin("Zebrafish button", note: "Too small", expected: "Forty points", component: "SaveBar"), pin("Quokka header")],
                speech: ["Let me show you the wombat menu"], in: store
            )
            #expect(try titles(store, "zebrafish") == ["Zebrafish button"])
            #expect(try titles(store, "wombat") == ["Walkthrough"])
            let found = try store.memory.recall(.init(text: "forty savebar")).entries
            let entry = try #require(found.first)
            #expect(entry.place == MemoryPlace(
                projectKey: "localhost:3000", appName: "Google Chrome", url: "http://localhost:3000/billing?tab=1", routePath: "/billing"
            ))
            #expect(entry.screenshotPath == "pins/pin-001-annotated.png" && entry.sessionID == session.id)

            // An edit replaces what was there, and an issue comes along.
            try await store.updateSession(session.id) {
                $0.pins[0].title = "Narwhal button"
                $0.pins[0].linearIssueIdentifier = "VID-4011"
                ($0.pins[0].githubIssueRepo, $0.pins[0].githubIssueNumber) = ("owner/repo", 42)
            }
            #expect(try titles(store, "zebrafish").isEmpty && !contains(store, "ebrafish"))
            #expect(try store.memory.recall(.init(text: "VID-4011")).entries.map(\.linkedIssues) == ["VID-4011, owner/repo#42"])

            try await store.removePin(id: session.pins[1].id, sessionID: session.id)
            #expect(try titles(store, "quokka").isEmpty && !contains(store, "uokka"))

            try await store.deleteSession(id: session.id)
            #expect(try titles(store).isEmpty && store.memory.indexedSessions().isEmpty)
            // Not in the table, not in the search index, not in the log.
            for word in ["arwhal", "ombat", "orty points", "avebar", "SaveBar", session.id] { #expect(try !contains(store, word), "\(word)") }
        }
    }

    @Test func pruningForgets() async throws {
        try await withStore { store in
            try await record([pin("Old")], daysAgo: 40, in: store)
            try await record([pin("New")], in: store)
            #expect(try await store.pruneSessions(olderThan: Date(timeIntervalSinceNow: -86_400 * 30)) == 1)
            #expect(try titles(store) == ["New"])
        }
    }

    @Test func remembersOnlyWhatIsExported() async throws {
        try await withStore { store in
            let session = try await record([pin("Shared"), pin("Private", selected: false)], speech: ["about both"], in: store)
            #expect(try titles(store) == ["Shared"])
            try await store.updateSession(session.id) { $0.pins[1].isSelectedForExport = true }
            #expect(try Set(titles(store)) == ["Shared", "Private", "Walkthrough"])
        }
    }

    @Test func noSecretReachesTheFile() async throws {
        let secrets = ["lin_api_" + String(repeating: "a1B2", count: 10), "ghp_" + String(repeating: "x9Y8", count: 9), "hunter2pw", "oauthcode123"]
        try await withStore { store in
            // Straight into memory, as if the session had been saved without redacting it.
            var leaky = pin("Key \(secrets[0])", note: "password=\(secrets[2])", expected: secrets[1], url: "https://a.dev/cb?code=\(secrets[3])", component: secrets[0])
            leaky.rawVoiceTranscript = "my key is \(secrets[1])"
            leaky.linearIssueIdentifier = secrets[0]
            var session = QASession(id: "leaky", title: secrets[1], pins: [leaky])
            session.transcriptSegments = [TranscriptSegment(offsetSeconds: 0, text: "Password: \(secrets[2])")]
            let leaked = session
            try store.memory.sync("leaky") { (leaked, 1) }
            try store.memory.saveNote("Use \(secrets[0])", project: "a.dev", app: secrets[1], url: "https://a.dev/?token=\(secrets[2])")
            #expect(try titles(store).count == 2)
            for secret in secrets {
                #expect(try !contains(store, secret), "\(secret)")
                #expect(try !contains(store, secret.lowercased()), "\(secret)")
            }
        }
    }

    @Test func catchesUpWithTheDisk() async throws {
        try await withStore { store in
            let kept = try await record([pin("Kept")], daysAgo: 2, in: store)
            let gone = try await record([pin("Gone")], daysAgo: 1, in: store)
            // As after an update from a version without memory.
            for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: store.baseURL.path + "/" + MemoryStore.fileName + suffix) }
            try store.syncMemory()
            #expect(try titles(store) == ["Gone", "Kept"])
            let before = try store.memory.indexedSessions()
            try store.syncMemory()
            #expect(try store.memory.indexedSessions() == before && titles(store).count == 2)

            // Changed or deleted while Renn wasn't looking.
            try files.removeItem(at: store.directory(for: gone.id))
            let file = store.directory(for: kept.id).appending(path: "session.json")
            try Data(String(contentsOf: file, encoding: .utf8).replacing("Kept", with: "Changed").utf8).write(to: file, options: .atomic)
            try store.syncMemory()
            #expect(try titles(store) == ["Changed"])
        }
    }

    private func connect(_ store: SessionStore) throws -> SQLiteConnection {
        let base = try #require(realpath(store.baseURL.path, nil))
        defer { free(base) }
        return try SQLiteConnection(path: String(cString: base) + "/" + MemoryStore.fileName, busyTimeout: .seconds(5))
    }

    @Test func erasesTheIDOfAnEmptySession() async throws {
        try await withStore { store in
            let id = try await store.createSession().id
            #expect(try store.memory.indexedSessions().keys.contains(id) && titles(store).isEmpty && contains(store, id))
            try await store.deleteSession(id: id)
            #expect(try store.memory.indexedSessions().isEmpty && !contains(store, id))
        }
    }

    /// As the first version left it, or a later one that still had its number.
    @Test(arguments: [false, true]) func takesOverTheFirstVersion(hasHost: Bool) async throws {
        try await withStore { store in
            let session = try await record([pin("Zebrafish")], in: store)
            for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: store.baseURL.path + "/" + MemoryStore.fileName + suffix) }
            files.createFile(atPath: store.baseURL.path + "/" + MemoryStore.fileName, contents: nil, attributes: [.posixPermissions: 0o600])
            let former = try connect(store)
            try former.script(Self.firstSchema)
            if hasHost { try former.run("ALTER TABLE project_notes ADD COLUMN host TEXT") }
            try former.run("INSERT INTO indexed_sessions VALUES (?1, 1), ('gone', 1)", [.text(session.id)])

            // Two processes find it at once.
            async let other = Task.detached { [base = store.baseURL] in try MemoryStore(baseURL: base).recall(.init(text: "modals")).notes.count }.value
            let titles = try store.recall { try $0.recall(.init()).entries.map(\.title) }
            #expect(try await other == 1 && titles == ["Zebrafish"])
            #expect(try store.memory.indexedSessions().keys.sorted() == [session.id])
            #expect(try former.rows("PRAGMA user_version", [], { $0.integer(0) }) == [2])
            let note = try #require(try store.memory.recall(.init(text: "modals", url: "example.com")).notes.first)
            #expect(note.id == "N1" && note.note == "No modals" && note.url == "https://www.example.com/Path")
            #expect(try !contains(store, "Quokka") && !contains(store, "uokka"))

            #expect(try store.memory.deleteNote(id: "N1"))
            #expect(try store.memory.recall(.init(text: "modals")).notes.isEmpty && !contains(store, "o modals"))
            #expect(try former.rows("PRAGMA integrity_check", [], { $0.text(0) }) == ["ok"])
        }
    }

    private static let firstSchema: StaticString = """
        PRAGMA journal_mode = WAL;
        CREATE TABLE session_entries (
            id INTEGER PRIMARY KEY, session_id TEXT NOT NULL, highlight_id TEXT, project_key TEXT NOT NULL COLLATE NOCASE,
            app_name TEXT NOT NULL COLLATE NOCASE, url TEXT, route_path TEXT, component_name TEXT, title TEXT NOT NULL, body TEXT NOT NULL,
            linked_issues TEXT NOT NULL, screenshot_path TEXT, created_at INTEGER NOT NULL
        );
        CREATE INDEX session_entries_by_session ON session_entries (session_id);
        CREATE INDEX session_entries_by_project ON session_entries (project_key, created_at);
        CREATE TABLE indexed_sessions (session_id TEXT PRIMARY KEY, modified INTEGER NOT NULL);
        CREATE TABLE project_notes (
            row INTEGER PRIMARY KEY, id TEXT NOT NULL UNIQUE, project_key TEXT NOT NULL COLLATE NOCASE, app_name TEXT COLLATE NOCASE,
            url TEXT, note TEXT NOT NULL, source_session_id TEXT, created_at INTEGER NOT NULL, updated_at INTEGER NOT NULL
        );
        CREATE VIRTUAL TABLE session_entries_fts USING fts5(
            title, body, component_name, route_path, project_key, app_name, linked_issues,
            content = 'session_entries', content_rowid = 'id', tokenize = 'porter unicode61'
        );
        CREATE VIRTUAL TABLE project_notes_fts USING fts5(
            note, project_key, app_name, content = 'project_notes', content_rowid = 'row', tokenize = 'porter unicode61'
        );
        CREATE TRIGGER session_entries_added AFTER INSERT ON session_entries BEGIN
            INSERT INTO session_entries_fts (rowid, title, body, component_name, route_path, project_key, app_name, linked_issues)
            VALUES (new.id, new.title, new.body, new.component_name, new.route_path, new.project_key, new.app_name, new.linked_issues);
        END;
        CREATE TRIGGER project_notes_added AFTER INSERT ON project_notes BEGIN
            INSERT INTO project_notes_fts (rowid, note, project_key, app_name) VALUES (new.row, new.note, new.project_key, new.app_name);
        END;
        INSERT INTO session_entries VALUES (1, 'gone', NULL, 'a.dev', 'Arc', NULL, NULL, NULL, 'Quokka', 'quokka', '', NULL, 1);
        INSERT INTO project_notes VALUES (1, 'N1', 'acme/web', NULL, 'HTTPS://WWW.Example.COM/Path', 'No modals', NULL, 1, 1);
        PRAGMA user_version = 1;
        """

    /// The reader keeps the log from being emptied. Whoever opens the file next has to finish it.
    @Test(arguments: [false, true])
    func erasesTheRestOnceNobodyReads(isRestarted: Bool) async throws {
        try await withStore { store in
            let session = try await record([pin("Zebrafish button", note: "quokka")], in: store)
            let ruleID = try store.memory.saveNote("Always narwhal grey", project: "a.dev")
            let reader = try connect(store)
            try reader.run("BEGIN")
            #expect(try reader.rows("SELECT title FROM session_entries", [], { $0.text(0) }) == ["Zebrafish button"])

            try await store.deleteSession(id: session.id)
            #expect(try store.memory.deleteNote(id: ruleID))
            #expect(try titles(store).isEmpty && contains(store, "ebrafish") && contains(store, "arwhal"))
            try reader.run("COMMIT")

            let next = isRestarted ? SessionStore(baseURL: store.baseURL) : store
            #expect(try next.recall { try $0.recall(.init()).entries }.isEmpty)
            for word in ["ebrafish", "uokka", "arwhal", session.id, ruleID] { #expect(try !contains(store, word), "\(word)") }
            #expect(try reader.rows("PRAGMA integrity_check", [], { $0.text(0) }) == ["ok"])
        }
    }

    /// SQLite overwrites what it deletes, but not the copies it leaves behind when it moves rows between pages.
    /// Without `VACUUM`, each of these seeds leaves one, in SQLite 3.54.
    @Test(arguments: [8, 32, 34] as [UInt64]) func leavesNoCopiesOfWhatItMoved(seed: UInt64) async throws {
        try await withStore { store in
            var state = seed
            func random(_ bound: Int) -> Int {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                return Int((state >> 33) % UInt64(bound))
            }
            var kept: [(id: String, word: String)] = [], deleted: [String] = []
            for number in 0..<150 {
                let word = "zq\(10_000_000 + random(89_999_999))x"
                let text = String(repeating: word + " lorem ipsum ", count: [5, 10, 15, 20][random(4)])
                let session = QASession(id: "s\(number)", pins: [PinItem(title: word, note: text, appName: "App")])
                try store.memory.sync(session.id) { (session, 1) }
                kept.append((session.id, word))
                guard random(2) == 0 else { continue }
                let gone = kept.remove(at: random(kept.count))
                try store.memory.sync(gone.id) { nil }
                deleted.append(gone.word)
            }
            // The first byte of a copy may be gone.
            #expect(try deleted.filter { try contains(store, String($0.dropFirst())) } == [])
        }
    }

    // MARK: Search

    @Test(arguments: [
        "https://localhost:3000/billing?tab=1", "OR NOT * (foo:bar)", "\"", "\"\"\"", "a\" OR title:\"b", "NEAR(a b, 5)", "^start -minus +plus",
        "{title body} : x", "AND", "*", "", "   ", "'; DROP TABLE session_entries; --", "title:", "\u{0} null \u{0}", "é 日本語 🙂", "%_\\",
        String(repeating: "word( ", count: 5000),
    ])
    func noQueryIsAnError(text: String) async throws {
        try await withStore { store in
            try await record([pin("Billing")], in: store)
            try store.memory.saveNote("Keep it calm", project: "localhost:3000")
            for (project, app, url) in [(nil, nil, nil), (text, nil, nil), (nil, text, nil), (nil, nil, text)] as [(String?, String?, String?)] {
                _ = try store.memory.recall(.init(text: text, project: project, app: app, url: url))
                _ = try store.memory.context(project: project, app: app, url: url, limit: 5)
            }
            #expect(try titles(store) == ["Billing"])
        }
    }

    @Test func filtersAndRanks() async throws {
        try await withStore { store in
            try await record([
                pin("Billing button", note: "The invoices are late"), pin("Invoice list", url: "https://www.tryrenn.dev/billing/invoices/"),
                pin("Sidebar", app: "T3 Code (Nightly)", url: nil), pin("Front page", url: "https://tryrenn.dev"),
            ], in: store)
            #expect(try titles(store, "invoice") == ["Invoice list", "Billing button"])
            // All of the words, or else any of them.
            #expect(try titles(store, "billing late") == ["Billing button"])
            #expect(try titles(store, "sidebar unicorn") == ["Sidebar"])
            #expect(try titles(store, "unicorn").isEmpty)
            for name in ["t3 code", "T3 Code (Nightly)"] {
                #expect(try titles(store, project: name) == ["Sidebar"] && titles(store, app: name) == ["Sidebar"], "\(name)")
            }
            for project in ["tryrenn.dev", "https://www.tryrenn.dev/pricing", "TryRenn.dev"] {
                #expect(try Set(titles(store, project: project)) == ["Invoice list", "Front page"], "\(project)")
            }
            #expect(try titles(store, url: "https://tryrenn.dev/billing") == ["Invoice list"])
            #expect(try titles(store, url: "/billing").count == 2 && titles(store, url: "/bill").isEmpty)
            #expect(try titles(store, url: "not an address").isEmpty)
        }
    }

    @Test func showsThePartOfALongTextThatMatches() async throws {
        try await withStore { store in
            try await record([], speech: [String(repeating: "and then something else ", count: 200) + "the narwhal menu is broken"], in: store)
            let found = try store.memory.recall(.init(text: "narwhal")).entries
            let body = try #require(found.first?.body)
            #expect(body.contains("narwhal menu") && body.count < 400)
        }
    }

    // MARK: Notes

    @Test func notesAreCheckedAndNeverDoubled() async throws {
        try await withStore { store in
            for note in ["", " \n ", "…!", SecretRedactor.placeholder, String(repeating: "a", count: ProjectNote.maxLength + 1)] {
                #expect(throws: NitError.self) { try store.memory.saveNote(note, project: "a.dev") }
            }
            #expect(throws: NitError.self) { try store.memory.saveNote("Fine", project: "  ") }
            try store.memory.saveNote("No modals", project: "a.dev")
            try store.memory.saveNote("Sentence case\n## Not a heading", project: "a.dev")
            try await Task.sleep(for: .milliseconds(5))
            try store.memory.saveNote("No  modals ", project: "https://A.dev/x")
            #expect(try store.memory.recall(.init(project: "a.dev")).notes.map(\.note) == ["No modals", "Sentence case ## Not a heading"])
            #expect(try store.memory.recall(.init(text: "modal")).notes.count == 1)
        }
    }

    @Test func hostsIgnoreCaseAndSavingAgainRefreshesARule() async throws {
        try await withStore { store in
            let id = try store.memory.saveNote("No modals", project: "acme/web", app: "Arc", url: "HTTPS://WWW.Example.COM/Path?q=A")
            for host in ["example.com", "https://EXAMPLE.com/x", "www.Example.com"] {
                #expect(try store.memory.recall(.init(url: host)).notes.map(\.id) == [id], "\(host)")
                #expect(try store.memory.context(project: nil, app: nil, url: host, limit: 1).noteCount == 1, "\(host)")
            }
            #expect(try store.memory.recall(.init()).notes.map(\.url) == ["https://www.example.com/Path?q=A"])

            #expect(try store.memory.saveNote("No modals", project: "Acme/Web", app: "Safari", url: "https://New.dev/") == id)
            let note = try #require(try store.memory.recall(.init(url: "NEW.dev")).notes.first)
            #expect(note.id == id && note.url == "https://new.dev/" && note.appName == "Safari")
            #expect(try store.memory.recall(.init(url: "example.com")).notes.isEmpty)
            #expect(try store.memory.recall(.init(text: "safari")).notes.count == 1 && store.memory.recall(.init(text: "arc")).notes.isEmpty)
            // Without them, what is known stays.
            try store.memory.saveNote("No modals", project: "acme/web")
            #expect(try store.memory.recall(.init(app: "Safari", url: "new.dev")).notes.count == 1)

            try await record([pin("Loud", url: "HTTP://LocalHost:3000/Billing")], in: store)
            let entry = try #require(try store.memory.recall(.init(url: "localhost:3000/Billing")).entries.first)
            #expect(entry.place.url == "http://localhost:3000/Billing" && entry.place.projectKey == "localhost:3000")
        }
    }

    @MainActor @Test func reviewTogglesARuleAndTellsWhenMemoryIsUnavailable() async throws {
        try await withController(SessionEnvironment()) { controller, store, _ in
            let session = try await record([pin("Modal", note: "No modals")], in: store)
            let model = SessionReviewModel(
                session: session, directory: store.directory(for: session.id), totalBytes: 0, groupIssues: false,
                actions: controller.reviewActions(for: session.id)
            )
            #expect(try await model.memory(of: session.pins[0]) == HighlightMemory())
            let id = try #require(await model.toggleRule(nil, from: session.pins[0]))
            #expect(try await model.memory(of: session.pins[0])?.ruleID == id)
            #expect(await model.toggleRule(id, from: session.pins[0]) == nil && model.errorMessage == nil)
            #expect(try store.memory.recall(.init()).notes.isEmpty)
            #expect(try await model.memory(of: session.pins[0]) == HighlightMemory())

            for suffix in ["", "-wal", "-shm"] { try? files.removeItem(atPath: store.baseURL.path + "/" + MemoryStore.fileName + suffix) }
            try Data("damaged".utf8).write(to: store.baseURL.appending(path: MemoryStore.fileName))
            #expect(try await model.memory(of: session.pins[0]) == nil)
            #expect(await model.toggleRule(id, from: session.pins[0]) == id && model.errorMessage != nil)
        }
    }

    @MainActor @Test func typingLooksMemoryUpOncePerPause() async throws {
        final class Lookups { var notes: [String] = [] }
        let lookups = Lookups()
        var actions = SessionReviewActions(
            onUpdatePin: { _ in }, onDeletePin: { _ in }, onBeginCopy: { 0 }, onCopyBrief: { _, _ in true }, onCopyPin: { _, _, _ in true },
            onShipToLinear: { session, _, _ in session }, onOpenFolder: {}, onReexportBundle: {}
        )
        actions.onRemember = { pin in
            lookups.notes.append(pin.note)
            return HighlightMemory()
        }
        let pins = [pin("Total", note: "T"), pin("Menu", note: "M")]
        let model = SessionReviewModel(
            session: QASession(id: "s", pins: pins), directory: URL(filePath: "/nowhere"), totalBytes: 0, groupIssues: false, actions: actions
        )
        model.selectedPinID = pins[0].id
        let window = NSWindow(contentRect: NSRect(x: -30000, y: -21000, width: 1000, height: 700), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: SessionReviewView(model: model))
        window.orderFrontRegardless()
        defer { window.close() }
        func waitForLookup(of note: String) async throws {
            for _ in 0..<400 where lookups.notes.last != note { try await Task.sleep(for: .milliseconds(5)) }
            #expect(lookups.notes.last == note)
        }

        try await waitForLookup(of: "T")
        let note = model.binding(pins[0].id, \.note, default: "")
        for letter in "he total is wrong" {
            note.wrappedValue.append(letter)
            try await Task.sleep(for: .milliseconds(5))
        }
        try await waitForLookup(of: "The total is wrong")
        // One each, unless this Mac was busy enough to make a pause of its own.
        #expect(lookups.notes.count < 5)

        // Another pin doesn't wait.
        let clock = ContinuousClock(), start = clock.now
        #expect(try await model.memory(of: pins[1]) == HighlightMemory())
        #expect(clock.now - start < .milliseconds(350))
        let typing = Task { try await model.memory(of: pins[1], after: .seconds(60)) }
        typing.cancel()
        await #expect(throws: CancellationError.self) { try await typing.value }
    }

    @Test func aRuleOutlivesItsSession() async throws {
        try await withStore { store in
            let session = try await record([pin("Modal", note: "This is a modal.", expected: "Use a side panel.")], in: store)
            #expect(try store.memory.memory(of: session.pins[0], sessionID: session.id).ruleID == nil)
            let id = try store.memory.saveRule(from: session.pins[0], sessionID: session.id)
            #expect(try store.memory.memory(of: session.pins[0], sessionID: session.id).ruleID == id)
            try await store.deleteSession(id: session.id)
            #expect(try store.memory.recall(.init(project: "localhost:3000")).notes.map(\.note) == ["This is a modal. Expected: Use a side panel."])
            #expect(try !contains(store, session.id))
        }
    }

    // MARK: Seen before

    @Test func seenBeforeLeavesOutThisSessionAndLaterOnes() async throws {
        try await withStore { store in
            func ago(_ days: Double) -> Date { Date(timeIntervalSinceNow: -86_400 * days) }
            try await record([pin("First", createdAt: ago(3)), pin("Elsewhere", url: "http://localhost:3000/home", createdAt: ago(3))], daysAgo: 3, in: store)
            try await record([pin("Second", createdAt: ago(2)), pin("Native", app: "T3 Code", url: nil, createdAt: ago(2))], daysAgo: 2, in: store)
            let current = try await record([
                pin("Same session", createdAt: ago(1.1)), pin("Now", createdAt: ago(1)), pin("New page", url: "http://localhost:3000/new", createdAt: ago(1)),
                pin("Other site", url: "https://a.dev", createdAt: ago(1)), pin("In the app", app: "T3 Code", url: nil, createdAt: ago(1)),
                pin("Somewhere in Chrome", url: nil, createdAt: ago(1)),
            ], daysAgo: 1.2, in: store)
            try await record([pin("Later")], in: store)
            let memories = try current.pins.map { try store.memory.memory(of: $0, sessionID: current.id) }
            #expect(memories[1].earlier.map(\.title) == ["Second", "First"] && memories[1].count == 2 && memories[1].place == "on /billing")
            #expect(memories[2].count == 3 && memories[2].place == "on localhost:3000")
            #expect(memories[3] == HighlightMemory())
            #expect(memories[4].earlier.map(\.title) == ["Native"] && memories[4].place == "in T3 Code")
            #expect(memories[5] == HighlightMemory())
        }
    }

    // MARK: File

    @Test func onlyTheUserCanReadIt() async throws {
        try await withStore { store in
            func permissions(_ suffix: String) throws -> Int? {
                try files.attributesOfItem(atPath: store.baseURL.path + "/" + MemoryStore.fileName + suffix)[.posixPermissions] as? Int
            }
            try store.memory.saveNote("One", project: "a.dev")
            #expect(try ["", "-wal", "-shm"].map(permissions) == [0o600, 0o600, 0o600])
            try files.setAttributes([.posixPermissions: 0o644], ofItemAtPath: store.baseURL.path + "/" + MemoryStore.fileName)
            try store.memory.saveNote("Two", project: "a.dev")
            #expect(try permissions("") == 0o600)
        }
    }

    @Test(arguments: ["", "-wal"]) func neverFollowsALink(suffix: String) async throws {
        try await withStore { store in
            let target = store.baseURL.appending(path: "elsewhere")
            try files.createDirectory(at: store.baseURL, withIntermediateDirectories: true)
            try Data().write(to: target)
            try files.createSymbolicLink(at: store.baseURL.appending(path: MemoryStore.fileName + suffix), withDestinationURL: target)
            #expect(throws: NitError.self) { try store.memory.saveNote("Note", project: "a.dev") }
            // Memory is no reason to lose a session.
            try await record([pin("Still saved")], in: store)
            #expect(await store.listSessions().count == 1)
            #expect(try Data(contentsOf: target).isEmpty)
        }
    }

    @Test func aFileThatIsNoDatabaseIsLeftAlone() async throws {
        try await withStore { store in
            try files.createDirectory(at: store.baseURL, withIntermediateDirectories: true)
            let file = store.baseURL.appending(path: MemoryStore.fileName)
            let content = Data(String(repeating: "not a database ", count: 100).utf8)
            try content.write(to: file)
            #expect(throws: NitError.self) { try store.memory.knownProjects() }
            #expect(try Data(contentsOf: file) == content)
        }
    }

    @Test func startsOverWhenTheFileIsDeleted() async throws {
        try await withStore { store in
            try store.memory.saveNote("One", project: "a.dev")
            for suffix in ["", "-wal", "-shm"] { try files.removeItem(atPath: store.baseURL.path + "/" + MemoryStore.fileName + suffix) }
            try store.memory.saveNote("Two", project: "a.dev")
            #expect(try MemoryStore(baseURL: store.baseURL).recall(.init()).notes.map(\.note) == ["Two"])
        }
    }

    /// Each store has a connection of its own, as the app and every agent's `--mcp` process do.
    @Test func manyReadersAndWritersAtOnce() async throws {
        try await withStore { store in
            try await withThrowingTaskGroup(of: Void.self) { group in
                for number in 0..<8 {
                    group.addTask {
                        let other = SessionStore(baseURL: store.baseURL)
                        for round in 0..<10 {
                            try other.memory.saveNote("Rule \(number) \(round)", project: "a.dev")
                            let session = QASession(id: "s\(number)-\(round)", pins: [PinItem(title: "Pin", note: "words", appName: "App")])
                            try other.memory.sync(session.id) { (session, 1) }
                            _ = try other.memory.recall(.init(text: "words"))
                            if round.isMultiple(of: 2) { try other.memory.sync(session.id) { nil } }
                        }
                    }
                }
                try await group.waitForAll()
            }
            #expect(try store.memory.context(project: "a.dev", app: nil, url: nil, limit: 1).noteCount == 80)
            #expect(try store.memory.indexedSessions().count == 40)
            #expect(try store.memory.recall(.init(text: "words", limit: 100)).entries.count == 40)
        }
    }

    // MARK: MCP

    private func call(_ store: SessionStore, _ name: String, _ arguments: [String: Any]) async throws -> (text: String, isError: Bool) {
        let request: [String: Any] = ["jsonrpc": "2.0", "id": 1, "method": "tools/call", "params": ["name": name, "arguments": arguments]]
        let line = String(decoding: try JSONSerialization.data(withJSONObject: request), as: UTF8.self)
        let reply = try #require(await MCPServer.handleRequestLine(line, store: store))
        let object = try JSONSerialization.jsonObject(with: Data(reply.utf8))
        let response = try #require(object as? [String: Any])
        if let error = response["error"] as? [String: Any] { return (error["message"] as? String ?? "", true) }
        let result = try #require(response["result"] as? [String: Any])
        let content = try #require(result["content"] as? [[String: Any]])
        #expect(content.count == 1 && content[0]["type"] as? String == "text")
        return (try #require(content[0]["text"] as? String), try #require(result["isError"] as? Bool))
    }

    @Test func agentsSaveAndRecall() async throws {
        try await withStore { store in
            #expect(try await call(store, "renn_recall", [:]).text.contains("no memory yet"))
            #expect(try await call(store, "renn_get_project_context", [:]).text.contains("no memory yet"))

            let session = try await record([
                pin("Save button", note: "Too close to the edge", component: "SaveBar"), pin("Totals", component: "SaveBar"),
                pin("Home", url: "http://localhost:3000/home"),
            ], in: store)
            let saved = try await call(store, "renn_save_note", ["project": "http://localhost:3000/billing", "note": "Buttons are 32 points tall."])
            #expect(!saved.isError && saved.text.hasPrefix("Saved for localhost:3000. ID: `"))
            // By the name of the repository, which only the address ties to the site.
            _ = try await call(store, "renn_save_note", ["project": "acme/web", "note": "No modals.", "url": "http://localhost:3000/"])

            let found = try await call(store, "renn_recall", ["query": "button", "project": "localhost:3000"])
            #expect(!found.isError && found.text.contains("## Rules\n\n- Buttons are 32 points tall. (localhost:3000 · "))
            #expect(found.text.contains("- **Save button** (") && found.text.contains(" · localhost:3000 · /billing · Google Chrome · SaveBar)"))
            #expect(found.text.contains("Too close to the edge") && !found.text.contains("Totals"))
            let screenshot = store.directory(for: session.id).appending(path: "pins/pin-001-annotated.png").path
            #expect(found.text.contains("Screenshot: `\(screenshot)`. Session: `\(session.id)`"))

            let context = try await call(store, "renn_get_project_context", ["url": "http://localhost:3000/anything", "limit": 1]).text
            #expect(context.contains("Buttons are 32") && context.contains("No modals."))
            #expect(context.components(separatedBy: "Session: `").count == 2)
            #expect(context.contains("## Pages pinned most\n\n- /billing (2)\n- /home (1)") && context.contains("- SaveBar (2)"))
            #expect(try await call(store, "renn_get_project_context", [:]).text.contains("Buttons are 32"))
            #expect(try await call(store, "renn_get_project_context", ["project": "acme/web", "url": "localhost:3000"]).text.contains("Save button"))

            let nothing = try await call(store, "renn_get_project_context", ["project": "unknown"])
            #expect(!nothing.isError && nothing.text == "Nothing found. Renn knows about: localhost:3000, acme/web.")

            try await store.deleteSession(id: session.id)
            #expect(try await !call(store, "renn_recall", ["limit": 999]).text.contains("Save button"))
        }
    }

    @Test func agentsAreToldWhatIsWrong() async throws {
        try await withStore { store in
            for arguments in [[:], ["note": "x"], ["project": "a.dev"], ["project": 1, "note": "x"]] as [[String: Any]] {
                #expect(try await call(store, "renn_save_note", arguments).isError)
            }
            let long = try await call(store, "renn_save_note", ["project": "a.dev", "note": String(repeating: "a", count: 2001)])
            #expect(long == ("The note has 2001 characters. Keep it to 2000.", true))
            #expect(try await call(store, "renn_recall", ["limit": "many"]).isError)
            #expect(try await call(store, "renn_delete_note", [:]).isError)
            #expect(try await call(store, "renn_delete_note", ["id": "unknown"]).isError)
        }
    }

    @Test func agentsDeleteARule() async throws {
        try await withStore { store in
            _ = try await call(store, "renn_save_note", ["project": "a.dev", "note": "Only quokka blue.", "app": "Wombat"])
            _ = try await call(store, "renn_save_note", ["project": "a.dev", "note": "Sentence case."])
            for (tool, arguments) in [("renn_recall", ["query": "quokka"]), ("renn_get_project_context", ["project": "a.dev"])] {
                #expect(try await call(store, tool, arguments).text.contains(/Only quokka blue\. \(.*\) ID: `[0-9A-F-]{36}`/), "\(tool)")
            }
            let id = try #require(try store.memory.noteID("Only quokka blue.", project: "a.dev"))
            #expect(try await call(store, "renn_delete_note", ["id": id]) == ("Deleted.", false))
            #expect(try store.memory.recall(.init()).notes.map(\.note) == ["Sentence case."])
            #expect(try store.memory.recall(.init(text: "quokka")).notes.isEmpty)
            for word in ["uokka", "ombat", id] { #expect(try !contains(store, word), "\(word)") }
            #expect(try await call(store, "renn_delete_note", ["id": id]).isError)
        }
    }

    @Test func neverAnswersFromAMemoryThatIsBehind() async throws {
        try await withStore { base in
            let store = SessionStore(baseURL: base.baseURL, memory: MemoryStore(baseURL: base.baseURL, busyTimeout: .milliseconds(50)))
            let session = try await record([pin("Zebrafish")], in: store)
            let other = try connect(store)
            try other.run("BEGIN IMMEDIATE")
            try await store.deleteSession(id: session.id)
            for tool in ["renn_recall", "renn_get_project_context"] {
                let answer = try await call(store, tool, [:])
                #expect(answer.isError && answer.text.contains("memory is unavailable") && !answer.text.contains("Zebrafish"), "\(tool)")
            }
            #expect(throws: NitError.self) { try store.recall { try $0.memory(of: session.pins[0], sessionID: "other") } }
            try other.run("COMMIT")
            #expect(try await call(store, "renn_recall", [:]).text.contains("no memory yet"))
        }
    }

    /// Deleted by hand or by another copy of Renn while this one was reading.
    @Test func neverAnswersWithASessionThatWentMeanwhile() async throws {
        try await withStore { store in
            let session = try await record([pin("Zebrafish")], in: store)
            var tries = 0
            let titles = try store.recall { memory in
                let titles = try memory.recall(.init()).entries.map(\.title)
                if tries == 0 { try files.removeItem(at: store.directory(for: session.id)) }
                tries += 1
                return titles
            }
            #expect(titles.isEmpty && tries == 2)
        }
    }

    /// Another copy of Renn deletes from the disk and from memory while this one reads, so the two agree again.
    @Test(arguments: ["session", "rule"]) func neverAnswersWithWhatAnotherCopyDeletedMeanwhile(what: String) async throws {
        try await withStore { store in
            let session = try await record([pin("Zebrafish")], in: store), other = SessionStore(baseURL: store.baseURL)
            let ruleID = try store.memory.saveNote("Zebrafish blue", project: "a.dev")
            var tries = 0
            let found = try store.recall { memory in
                let found = try memory.recall(.init())
                tries += 1
                if tries == 1, what == "session" {
                    try files.removeItem(at: store.directory(for: session.id))
                    try other.syncMemory()
                } else if tries == 1 {
                    try other.memory.deleteNote(id: ruleID)
                }
                return found
            }
            #expect(tries == 2 && found.entries.count == (what == "session" ? 0 : 1) && found.notes.count == (what == "rule" ? 0 : 1))

            // An answer that is outdated every time is none.
            #expect(throws: NitError.self) {
                try store.recall { memory in try other.memory.deleteNote(id: memory.saveNote("Again", project: "a.dev")) }
            }
        }
    }
}
