import Darwin
import Foundation

/// What Renn remembers across sessions, in `memory.sqlite`. `session_entries` is only an index of the sessions on disk:
/// `SessionStore.syncMemory` rebuilds whatever is missing or out of date. `project_notes` exists nowhere else.
///
/// The menubar app and every `--mcp` process open the same file. Within one, everything runs on `queue`; between them,
/// SQLite's write-ahead log lets anyone read while one writes, and writers wait for each other.
final class MemoryStore: @unchecked Sendable {
    static let fileName = "memory.sqlite"

    struct Query: Sendable {
        /// Any text at all. What looks like search syntax in it means nothing.
        var text: String?
        var project: String?
        var app: String?
        var url: String?
        var limit = 10
    }

    struct Context: Sendable {
        var notes: [ProjectNote] = []
        var noteCount = 0
        var entries: [MemoryEntry] = []
        /// Most highlighted first.
        var routes: [(name: String, count: Int)] = []
        var components: [(name: String, count: Int)] = []
    }

    static let maxContextNotes = 50

    private let baseURL: URL
    private let busyTimeout: Duration
    private let queue = DispatchQueue(label: "com.renn.memory")
    /// Only on `queue`, with the file it has open.
    private var connection: (database: SQLiteConnection, file: ino_t)?

    init(baseURL: URL, busyTimeout: Duration = .seconds(5)) {
        self.baseURL = baseURL
        self.busyTimeout = busyTimeout
    }

    // MARK: Sessions

    /// The indexed sessions, and when the `session.json` had changed last that each was read from.
    func indexedSessions() throws -> [String: Int64] {
        try access { database in
            let rows = try database.rows("SELECT session_id, changed FROM indexed_sessions") { ($0.text(0) ?? "", $0.integer(1)) }
            return Dictionary(rows) { $1 }
        }
    }

    /// How often anything was deleted or replaced, by any process. Whatever was read while this stayed the same is still there.
    func erasures() throws -> Int64 {
        try access { try $0.rows("SELECT requested FROM scrubs", [], { $0.integer(0) }).first ?? 0 }
    }

    /// Brings everything about a session in line with what `read` returns, or removes it when that is nil. One that can't be
    /// read counts as looked at, with nothing in it. `read` runs while no other process can write here, so an older version
    /// never lands on top of a newer one, or of a deletion.
    func sync(_ sessionID: String, read: () -> (session: QASession?, changed: Int64)?) throws {
        try access { database in
            try database.transaction {
                let found = read()
                let entries = found?.session.map(MemoryEntry.entries) ?? []
                // Only what changed. Most saves change nothing that is remembered, and a new pin leaves nothing to erase.
                let stored = try database.rows(Self.entriesOfSession, [.text(sessionID)]) { (entry: Self.entry($0), id: $0.integer(12)) }
                let outdated = stored.filter { !entries.contains($0.entry) }
                for (_, id) in outdated { try database.run("DELETE FROM session_entries WHERE id = ?1", [.integer(id)]) }
                if !outdated.isEmpty { try Self.requestScrub(database) }
                for entry in entries where !stored.contains(where: { $0.entry == entry }) { try Self.insert(entry, into: database) }
                try database.run("DELETE FROM indexed_sessions WHERE session_id = ?1", [.text(sessionID)])
                let wasIndexed = database.changes > 0
                if let found {
                    try database.run("INSERT INTO indexed_sessions VALUES (?1, ?2)", [.text(sessionID), .integer(found.changed)])
                } else {
                    try database.run("UPDATE project_notes SET source_session_id = NULL WHERE source_session_id = ?1", [.text(sessionID)])
                    // The ID has to go too, even of a session that had nothing in it.
                    if wasIndexed || database.changes > 0 { try Self.requestScrub(database) }
                }
            }
        }
    }

    private static let entriesOfSession: StaticString = """
        SELECT session_id, highlight_id, project_key, app_name, url, route_path, component_name, title, body, linked_issues,
            screenshot_path, created_at, id
        FROM session_entries WHERE session_id = ?1
        """

    private static func insert(_ entry: MemoryEntry, into database: SQLiteConnection) throws {
        try database.run(
            """
            INSERT INTO session_entries (session_id, highlight_id, project_key, app_name, url, route_path, component_name,
                title, body, linked_issues, screenshot_path, created_at)
            VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
            """,
            [
                .text(entry.sessionID), .text(entry.highlightID), .text(entry.place.projectKey), .text(entry.place.appName),
                .text(entry.place.url), .text(entry.place.routePath), .text(entry.componentName), .text(entry.title),
                .text(entry.body), .text(entry.linkedIssues), .text(entry.screenshotPath), .integer(Self.milliseconds(entry.createdAt)),
            ]
        )
    }

    // MARK: Notes

    /// Saving the same note for the same project again makes it the newest and takes over where it was said this time. Returns
    /// its ID.
    @discardableResult
    func saveNote(_ note: String, project: String, app: String? = nil, url: String? = nil, sourceSessionID: String? = nil) throws -> String {
        let note = Self.cleaned(note)
        let key = MemoryPlace.projectKey(named: project)
        guard note.replacing(SecretRedactor.placeholder, with: "").contains(where: { $0.isLetter || $0.isNumber }) else {
            throw NitError.noteRejected("The note is empty.")
        }
        guard note.count <= ProjectNote.maxLength else {
            throw NitError.noteRejected("The note has \(note.count) characters. Keep it to \(ProjectNote.maxLength).")
        }
        let app = app.map(MarkdownExporter.singleLine).flatMap(MarkdownExporter.nonEmpty)
        guard !key.isEmpty, [key, app ?? ""].allSatisfy({ $0.count <= ProjectNote.maxNameLength }) else {
            throw NitError.noteRejected("Name the project and the app in 1 to \(ProjectNote.maxNameLength) characters.")
        }
        let address = url.map { String(MemoryAddress.normalized($0).prefix(ProjectNote.maxLength)) }
        let details: [SQLiteConnection.Value] = [
            .text(app), .text(address), .text(address.flatMap { MemoryAddress($0)?.host }), .text(sourceSessionID),
            .integer(Self.milliseconds(Date())),
        ]
        return try access { database in
            try database.transaction {
                if let id = try Self.noteID(note, projectKey: key, in: database) {
                    try database.run(
                        """
                        UPDATE project_notes SET app_name = coalesce(?2, app_name), url = coalesce(?3, url),
                            host = CASE WHEN ?3 IS NULL THEN host ELSE ?4 END,
                            source_session_id = coalesce(?5, source_session_id), updated_at = ?6
                        WHERE id = ?1
                        """,
                        [.text(id)] + details
                    )
                    try Self.requestScrub(database)
                    return id
                }
                let id = UUID().uuidString
                try database.run(
                    """
                    INSERT INTO project_notes
                        (id, app_name, url, host, source_session_id, created_at, updated_at, project_key, note)
                    VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?6, ?7, ?8)
                    """,
                    [.text(id)] + details + [.text(key), .text(note)]
                )
                return id
            }
        }
    }

    /// Returns whether there was one.
    @discardableResult
    func deleteNote(id: String) throws -> Bool {
        try access { database in
            try database.transaction {
                try database.run("DELETE FROM project_notes WHERE id = ?1", [.text(id)])
                guard database.changes > 0 else { return false }
                try Self.requestScrub(database)
                return true
            }
        }
    }

    /// The notes saved under any of these names, newest first. Takes up to three.
    func rules(for projectKeys: [String]) throws -> [ProjectNote] {
        try access { database in
            try database.rows(
                """
                SELECT id, project_key, app_name, url, note, updated_at FROM project_notes
                WHERE project_key IN (?1, ?2, ?3) ORDER BY updated_at DESC, row DESC
                """,
                (0..<3).map { .text($0 < projectKeys.count ? projectKeys[$0] : nil) }, Self.note
            )
        }
    }

    /// The ID of this very note, if it is saved.
    func noteID(_ note: String, project: String) throws -> String? {
        try access { try Self.noteID(Self.cleaned(note), projectKey: MemoryPlace.projectKey(named: project), in: $0) }
    }

    private static func noteID(_ note: String, projectKey: String, in database: SQLiteConnection) throws -> String? {
        try database.rows(
            "SELECT id FROM project_notes WHERE project_key = ?1 AND note = ?2", [.text(projectKey), .text(note)]
        ) { $0.text(0) }.first ?? nil
    }

    /// On one line, so nothing in it can pass for more than one note where agents read it.
    private static func cleaned(_ note: String) -> String { MarkdownExporter.singleLine(note) }

    // MARK: Looking things up

    /// Notes and entries that match everything given, best first, or newest first without any words to look for. When
    /// nothing has all of the words, whatever has some of them.
    func recall(_ query: Query) throws -> (notes: [ProjectNote], entries: [MemoryEntry]) {
        let words = Self.words(in: query.text ?? "")
        let address = query.url.map(MemoryAddress.init)
        let filters: [SQLiteConnection.Value] = [
            .text(query.project.map(MemoryPlace.projectKey)),
            .text(query.app.map(MarkdownExporter.singleLine)),
            // An address that isn't one matches nothing rather than everything.
            .text(address.flatMap { $0 == nil ? query.url : $0?.host }),
            .text(address??.route),
            .integer(Int64(query.limit)),
        ]
        return try access { database in
            func find(_ expression: String) throws -> (notes: [ProjectNote], entries: [MemoryEntry]) {
                (
                    try database.rows(Self.findNotes, [.text(expression)] + filters, Self.note),
                    try database.rows(Self.findEntries, [.text(expression)] + filters, Self.entry)
                )
            }
            let all = try find(words.isEmpty ? Self.noWords : words.joined(separator: " "))
            guard words.count > 1, all.notes.isEmpty, all.entries.isEmpty else { return all }
            return try find(words.joined(separator: " OR "))
        }
    }

    /// What there is to know about a project before working on it. It may go by a name in notes and by its host in
    /// sessions, so `project` and the host of `url` both count. Without either, `app` does, and without that, wherever
    /// something was last recorded.
    func context(project: String?, app: String?, url: String?, limit: Int) throws -> Context {
        try access { database in
            var keys = [project.map(MemoryPlace.projectKey), url.flatMap { MemoryAddress($0)?.host ?? $0 }]
            var app = keys.contains { $0 != nil } ? nil : app.map(MarkdownExporter.singleLine)
            if app == nil, keys.allSatisfy({ $0 == nil }) {
                keys[0] = try database.rows("SELECT project_key FROM session_entries WHERE project_key <> 'Unknown' ORDER BY created_at DESC LIMIT 1") { $0.text(0) }.first ?? nil
                if keys[0] == nil { app = "" }
            }
            let place: [SQLiteConnection.Value] = [.text(keys[0]), .text(keys[1]), .text(app)]
            func count(_ row: SQLiteConnection.Row) -> (name: String, count: Int) { (row.text(0) ?? "", Int(row.integer(1))) }
            return Context(
                notes: try database.rows(
                    """
                    SELECT id, project_key, app_name, url, note, updated_at FROM project_notes
                    WHERE project_key IN (?1, ?2) OR app_name = ?3 OR project_key = ?3 OR host = ?2
                    ORDER BY updated_at DESC, row DESC LIMIT ?4
                    """,
                    place + [.integer(Int64(Self.maxContextNotes))], Self.note
                ),
                noteCount: try database.rows(
                    """
                    SELECT count(*) FROM project_notes
                    WHERE project_key IN (?1, ?2) OR app_name = ?3 OR project_key = ?3 OR host = ?2
                    """,
                    place
                ) { Int($0.integer(0)) }.first ?? 0,
                entries: try database.rows(
                    """
                    SELECT session_id, highlight_id, project_key, app_name, url, route_path, component_name, title, body,
                        linked_issues, screenshot_path, created_at FROM session_entries
                    WHERE project_key IN (?1, ?2) OR app_name = ?3 OR project_key = ?3 ORDER BY created_at DESC, id DESC LIMIT ?4
                    """,
                    place + [.integer(Int64(limit))], Self.entry
                ),
                routes: try database.rows(
                    """
                    SELECT route_path, count(*) FROM session_entries
                    WHERE route_path IS NOT NULL AND (project_key IN (?1, ?2) OR app_name = ?3 OR project_key = ?3)
                    GROUP BY route_path ORDER BY 2 DESC, 1 LIMIT 5
                    """,
                    place, count
                ),
                components: try database.rows(
                    """
                    SELECT component_name, count(*) FROM session_entries
                    WHERE component_name IS NOT NULL AND (project_key IN (?1, ?2) OR app_name = ?3 OR project_key = ?3)
                    GROUP BY component_name ORDER BY 2 DESC, 1 LIMIT 5
                    """,
                    place, count
                )
            )
        }
    }

    /// What there is anything about, the most first.
    func knownProjects() throws -> [String] {
        try access { database in
            try database.rows(
                """
                SELECT project_key FROM (SELECT project_key FROM session_entries UNION ALL SELECT project_key FROM project_notes)
                WHERE project_key <> 'Unknown'
                GROUP BY project_key ORDER BY count(*) DESC, 1 LIMIT 10
                """
            ) { $0.text(0) ?? "" }
        }
    }

    /// The newest highlights that other sessions made on a page before `date`, and how many there are. Without a route, on
    /// the whole site or in the whole app.
    func earlierHighlights(
        projectKey: String, route: String?, before date: Date, excluding sessionID: String
    ) throws -> (newest: [(title: String, date: Date)], count: Int) {
        try access { database in
            let rows = try database.rows(
                """
                SELECT title, created_at, count(*) OVER () FROM session_entries
                WHERE highlight_id IS NOT NULL AND project_key = ?1 AND (?2 IS NULL OR route_path = ?2)
                    AND created_at < ?3 AND session_id <> ?4
                ORDER BY created_at DESC, id DESC LIMIT 5
                """,
                [.text(projectKey), .text(route), .integer(Self.milliseconds(date)), .text(sessionID)]
            ) { (title: $0.text(0) ?? "", date: Self.date($0.integer(1)), count: Int($0.integer(2))) }
            return (rows.map { ($0.title, $0.date) }, rows.first?.count ?? 0)
        }
    }

    // MARK: Search

    private static let maxWords = 32
    /// A phrase without words, which finds nothing. An empty expression would be an error.
    private static let noWords = "\"\""

    /// Every word quoted, so none of FTS5's operators can get through.
    static func words(in text: String) -> [String] {
        var seen: Set<String> = []
        return text.lowercased().split { !$0.isLetter && !$0.isNumber }.map { "\"\($0)\"" }
            .filter { seen.insert($0).inserted }.prefix(maxWords).map(\.self)
    }

    /// Of a long text, the part with the words in it.
    private static let findEntries: StaticString = """
        WITH found AS MATERIALIZED (
            SELECT rowid AS id, bm25(session_entries_fts, 4, 1, 2, 2, 1, 1, 3) AS score,
                snippet(session_entries_fts, 1, '', '', '…', 40) AS excerpt
            FROM session_entries_fts
            WHERE session_entries_fts MATCH ?1
        )
        SELECT session_id, highlight_id, project_key, app_name, url, route_path, component_name, title,
            coalesce(excerpt, body), linked_issues, screenshot_path, created_at
        FROM session_entries AS entry LEFT JOIN found ON found.id = entry.id
        WHERE (?1 = '""' OR found.id IS NOT NULL)
            AND (?2 IS NULL OR project_key = ?2)
            AND (?3 IS NULL OR app_name = ?3 OR project_key = ?3)
            AND (?4 IS NULL OR project_key = ?4)
            AND (?5 IS NULL OR route_path = ?5 OR substr(route_path, 1, length(?5) + 1) = ?5 || '/')
        ORDER BY score, created_at DESC, entry.id DESC LIMIT ?6
        """

    /// A note about a whole project also holds in every app and on every page of it.
    private static let findNotes: StaticString = """
        WITH found AS MATERIALIZED (
            SELECT rowid AS id, bm25(project_notes_fts) AS score FROM project_notes_fts WHERE project_notes_fts MATCH ?1
        )
        SELECT project_notes.id, project_key, app_name, url, note, updated_at
        FROM project_notes LEFT JOIN found ON found.id = project_notes.row
        WHERE (?1 = '""' OR found.id IS NOT NULL)
            AND (?2 IS NULL OR project_key = ?2)
            AND (?3 IS NULL OR app_name = ?3 OR project_key = ?3 OR (app_name IS NULL AND (?2 IS NOT NULL OR ?4 IS NOT NULL)))
            AND (?4 IS NULL OR project_key = ?4 OR host = ?4)
        ORDER BY score, updated_at DESC, project_notes.row DESC LIMIT ?6
        """

    private static func entry(_ row: SQLiteConnection.Row) -> MemoryEntry {
        MemoryEntry(
            sessionID: row.text(0) ?? "",
            highlightID: row.text(1),
            place: MemoryPlace(projectKey: row.text(2) ?? "", appName: row.text(3) ?? "", url: row.text(4), routePath: row.text(5)),
            componentName: row.text(6),
            title: row.text(7) ?? "",
            body: row.text(8) ?? "",
            linkedIssues: row.text(9) ?? "",
            screenshotPath: row.text(10),
            createdAt: date(row.integer(11))
        )
    }

    private static func note(_ row: SQLiteConnection.Row) -> ProjectNote {
        ProjectNote(
            id: row.text(0) ?? "", projectKey: row.text(1) ?? "", appName: row.text(2), url: row.text(3), note: row.text(4) ?? "",
            updatedAt: date(row.integer(5))
        )
    }

    private static func milliseconds(_ date: Date) -> Int64 { Int64((date.timeIntervalSince1970 * 1000).rounded()) }
    private static func date(_ milliseconds: Int64) -> Date { Date(timeIntervalSince1970: Double(milliseconds) / 1000) }

    // MARK: File

    private func access<T>(_ body: (SQLiteConnection) throws -> T) throws -> T {
        try queue.sync {
            do {
                let database = try open()
                let result = try body(database)
                // Whatever is left to erase waits for the next time.
                try? Self.scrub(database)
                return result
            } catch let error as NitError {
                throw error
            } catch {
                throw NitError.memoryUnavailable(error.localizedDescription)
            }
        }
    }

    /// The connection, made again if the file was deleted or replaced since, as writes would go nowhere.
    private func open() throws -> SQLiteConnection {
        try FileManager.default.createDirectory(at: baseURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        guard let base = realpath(baseURL.path, nil) else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
        defer { free(base) }
        let path = String(cString: base) + "/" + Self.fileName
        let file = try Self.secure(path)
        if let connection, connection.file == file { return connection.database }
        connection = nil
        let database = try SQLiteConnection(path: path, busyTimeout: busyTimeout)
        try Self.prepare(database)
        connection = (database, file)
        return database
    }

    /// Makes sure the database is the user's own file and nobody else can read it, from the moment it exists. SQLite gives
    /// the two files next to it the same permissions. Never opens an existing one: closing it again would drop the locks
    /// SQLite holds on it in this process.
    private static func secure(_ path: String) throws -> ino_t {
        let descriptor = Darwin.open(path, O_CREAT | O_EXCL | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        if descriptor >= 0 { close(descriptor) }
        var file: ino_t = 0
        for suffix in ["-shm", "-wal", ""] {
            var info = stat()
            guard lstat(path + suffix, &info) == 0 else {
                if suffix.isEmpty { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                continue
            }
            guard info.st_mode & S_IFMT == S_IFREG, info.st_uid == geteuid() else {
                throw NitError.memoryUnavailable("\(fileName)\(suffix) is a symbolic link or not your own file.")
            }
            guard info.st_mode & 0o777 == 0o600 || lchmod(path + suffix, 0o600) == 0 else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
            file = info.st_ino
        }
        return file
    }

    /// Call in the transaction that deletes something, so not even a crash right after it can leave the words in the file.
    private static func requestScrub(_ database: SQLiteConnection) throws {
        try database.run("UPDATE scrubs SET requested = requested + 1")
    }

    /// Erases what was deleted from the files. The log can only be emptied while nobody reads, so this may take several
    /// tries. Rebuilding the file gets rid of the copies SQLite leaves behind when it moves rows between pages.
    private static func scrub(_ database: SQLiteConnection) throws {
        guard let requested = try database.rows("SELECT requested FROM scrubs WHERE requested > done", [], { $0.integer(0) }).first
        else { return }
        let patience = database.busyTimeout
        database.busyTimeout = min(patience, .milliseconds(250))
        defer { database.busyTimeout = patience }
        // Whether anyone kept it from finishing, then how much is in the log and how much of that was moved.
        func emptyLog() throws -> Bool {
            try database.rows("PRAGMA wal_checkpoint(TRUNCATE)", [], { $0.integer(0) == 0 && $0.integer(1) == $0.integer(2) }) == [true]
        }
        guard try emptyLog() else { return }
        if !SQLiteConnection.canSecureDeleteWords {
            try database.script("""
                INSERT INTO session_entries_fts (session_entries_fts) VALUES ('optimize');
                INSERT INTO project_notes_fts (project_notes_fts) VALUES ('optimize');
                """)
        }
        try database.run("VACUUM")
        guard try emptyLog() else { return }
        // Not what another process deleted meanwhile.
        try database.run("UPDATE scrubs SET done = max(done, ?1)", [.integer(requested)])
    }

    private static func prepare(_ database: SQLiteConnection) throws {
        // Two processes switching a new file at once can be told it is busy without any waiting.
        for attempt in 1... {
            do {
                try database.run("PRAGMA journal_mode = WAL")
                break
            } catch let failure as SQLiteConnection.Failure where failure.isBusy && attempt < 100 {
                usleep(20_000)
            }
        }
        // Overwrites what is deleted instead of leaving it in the file.
        try database.run("PRAGMA secure_delete = ON")
        // Rebuilding the file needs a copy, which would otherwise be written to a temporary folder.
        try database.run("PRAGMA temp_store = MEMORY")
        func version() throws -> Int64 { try database.rows("PRAGMA user_version", [], { $0.integer(0) }).first ?? 0 }
        guard try version() < 2 else { return }
        try database.transaction {
            // Another process may have been first.
            let former = try version()
            guard former < 2 else { return }
            if former == 1 { try removeWhatChanged(database) }
            try database.script(schema)
            if former == 1 { try refreshNotes(database) }
            // The indexes would otherwise keep deleted words until they are next merged.
            if SQLiteConnection.canSecureDeleteWords {
                try database.script("""
                    INSERT INTO session_entries_fts (session_entries_fts, rank) VALUES ('secure-delete', 1);
                    INSERT INTO project_notes_fts (project_notes_fts, rank) VALUES ('secure-delete', 1);
                    """)
            }
        }
    }

    /// The first version didn't know the host of a note or how to erase, and told sessions apart by when they were modified.
    /// Its index of the sessions is made again at the next sync. Notes exist nowhere else, so they stay.
    private static func removeWhatChanged(_ database: SQLiteConnection) throws {
        try database.script("""
            DROP TABLE IF EXISTS session_entries_fts;
            DROP TABLE IF EXISTS session_entries;
            DROP TABLE IF EXISTS indexed_sessions;
            """)
        if try database.rows("SELECT 1 FROM pragma_table_info('project_notes') WHERE name = 'host'", [], { $0.integer(0) }).isEmpty {
            try database.run("ALTER TABLE project_notes ADD COLUMN host TEXT")
        }
    }

    private static func refreshNotes(_ database: SQLiteConnection) throws {
        for (id, url) in try database.rows("SELECT id, url FROM project_notes WHERE url IS NOT NULL", [], { ($0.text(0), $0.text(1) ?? "") }) {
            let url = MemoryAddress.normalized(url)
            try database.run("UPDATE project_notes SET url = ?2, host = ?3 WHERE id = ?1", [.text(id), .text(url), .text(MemoryAddress(url)?.host)])
        }
        try requestScrub(database)
    }

    /// The search indexes read their text from the tables, and follow them through the triggers.
    private static let schema: StaticString = """
        CREATE TABLE IF NOT EXISTS session_entries (
            id INTEGER PRIMARY KEY,
            session_id TEXT NOT NULL,
            highlight_id TEXT,
            project_key TEXT NOT NULL COLLATE NOCASE,
            app_name TEXT NOT NULL COLLATE NOCASE,
            url TEXT,
            route_path TEXT,
            component_name TEXT,
            title TEXT NOT NULL,
            body TEXT NOT NULL,
            linked_issues TEXT NOT NULL,
            screenshot_path TEXT,
            created_at INTEGER NOT NULL
        );
        CREATE INDEX IF NOT EXISTS session_entries_by_session ON session_entries (session_id);
        CREATE INDEX IF NOT EXISTS session_entries_by_project ON session_entries (project_key, created_at);
        CREATE TABLE IF NOT EXISTS indexed_sessions (session_id TEXT PRIMARY KEY, changed INTEGER NOT NULL);
        CREATE TABLE IF NOT EXISTS scrubs (requested INTEGER NOT NULL, done INTEGER NOT NULL);
        INSERT INTO scrubs SELECT 0, 0 WHERE NOT EXISTS (SELECT 1 FROM scrubs);
        CREATE TABLE IF NOT EXISTS project_notes (
            row INTEGER PRIMARY KEY,
            id TEXT NOT NULL UNIQUE,
            project_key TEXT NOT NULL COLLATE NOCASE,
            app_name TEXT COLLATE NOCASE,
            url TEXT,
            host TEXT,
            note TEXT NOT NULL,
            source_session_id TEXT,
            created_at INTEGER NOT NULL,
            updated_at INTEGER NOT NULL
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS session_entries_fts USING fts5(
            title, body, component_name, route_path, project_key, app_name, linked_issues,
            content = 'session_entries', content_rowid = 'id', tokenize = 'porter unicode61'
        );
        CREATE VIRTUAL TABLE IF NOT EXISTS project_notes_fts USING fts5(
            note, project_key, app_name, content = 'project_notes', content_rowid = 'row', tokenize = 'porter unicode61'
        );
        CREATE TRIGGER IF NOT EXISTS session_entries_added AFTER INSERT ON session_entries BEGIN
            INSERT INTO session_entries_fts (rowid, title, body, component_name, route_path, project_key, app_name, linked_issues)
            VALUES (new.id, new.title, new.body, new.component_name, new.route_path, new.project_key, new.app_name, new.linked_issues);
        END;
        CREATE TRIGGER IF NOT EXISTS session_entries_removed AFTER DELETE ON session_entries BEGIN
            INSERT INTO session_entries_fts
                (session_entries_fts, rowid, title, body, component_name, route_path, project_key, app_name, linked_issues)
            VALUES ('delete', old.id, old.title, old.body, old.component_name, old.route_path, old.project_key, old.app_name,
                old.linked_issues);
        END;
        CREATE TRIGGER IF NOT EXISTS project_notes_added AFTER INSERT ON project_notes BEGIN
            INSERT INTO project_notes_fts (rowid, note, project_key, app_name)
            VALUES (new.row, new.note, new.project_key, new.app_name);
        END;
        CREATE TRIGGER IF NOT EXISTS project_notes_removed AFTER DELETE ON project_notes BEGIN
            INSERT INTO project_notes_fts (project_notes_fts, rowid, note, project_key, app_name)
            VALUES ('delete', old.row, old.note, old.project_key, old.app_name);
        END;
        CREATE TRIGGER IF NOT EXISTS project_notes_changed AFTER UPDATE OF app_name ON project_notes BEGIN
            INSERT INTO project_notes_fts (project_notes_fts, rowid, note, project_key, app_name)
            VALUES ('delete', old.row, old.note, old.project_key, old.app_name);
            INSERT INTO project_notes_fts (rowid, note, project_key, app_name)
            VALUES (new.row, new.note, new.project_key, new.app_name);
        END;
        PRAGMA user_version = 2;
        """
}

// MARK: - Seen before

/// What Review says about a highlight from memory.
struct HighlightMemory: Equatable, Sendable {
    struct Earlier: Equatable, Sendable {
        let title: String
        let date: Date
    }

    /// The newest few of `count`.
    var earlier: [Earlier] = []
    var count = 0
    /// Like `on /billing` or `in T3 Code`.
    var place = ""
    /// Of the rule that says the same as the highlight does now.
    var ruleID: String?
}

extension MemoryStore {
    /// On the same page if there were any, else on the same site or in the same app.
    func memory(of pin: PinItem, sessionID: String) throws -> HighlightMemory {
        let place = MemoryPlace(appName: pin.appName, windowTitle: pin.windowTitle, url: pin.url)
        var memory = HighlightMemory()
        memory.ruleID = try noteID(pin.ruleText, project: place.projectKey)
        guard !place.isJustABrowser else { return memory }
        for route in place.routePath == nil ? [nil] : [place.routePath, nil] {
            let found = try earlierHighlights(projectKey: place.projectKey, route: route, before: pin.createdAt, excluding: sessionID)
            guard found.count > 0 else { continue }
            memory.earlier = found.newest.map { .init(title: $0.title, date: $0.date) }
            memory.count = found.count
            memory.place = route.map { "on \($0)" } ?? (place.url == nil ? "in \(place.projectKey)" : "on \(place.projectKey)")
            break
        }
        return memory
    }

    /// Returns its ID.
    func saveRule(from pin: PinItem, sessionID: String) throws -> String {
        let place = MemoryPlace(appName: pin.appName, windowTitle: pin.windowTitle, url: pin.url)
        return try saveNote(pin.ruleText, project: place.projectKey, app: place.appName, url: place.url, sourceSessionID: sessionID)
    }
}

extension PinItem {
    /// What the user wants, with what prompted it, or the title when there is nothing else.
    var ruleText: String {
        let parts = [note, expectedBehavior].compactMap(MarkdownExporter.nonEmpty)
        guard let first = parts.first else { return title }
        return parts.count == 2 ? "\(first) Expected: \(parts[1])" : first
    }
}
