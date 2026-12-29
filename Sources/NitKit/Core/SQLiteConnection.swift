import Darwin
import Foundation
import SQLite3

/// The little of SQLite that `MemoryStore` needs. SQL is a `StaticString`, so the compiler rejects a statement with a value
/// written into it; values can only be bound. Not thread-safe.
final class SQLiteConnection {
    enum Value {
        case text(String?), integer(Int64)
    }

    struct Failure: LocalizedError {
        let code: Int32
        let message: String
        var errorDescription: String? { message }
        /// Another process holds a lock.
        var isBusy: Bool { code & 0xFF == SQLITE_BUSY }
    }

    struct Row {
        fileprivate let statement: OpaquePointer

        func text(_ column: Int32) -> String? {
            guard let bytes = sqlite3_column_text(statement, column) else { return nil }
            return String(decoding: UnsafeBufferPointer(start: bytes, count: Int(sqlite3_column_bytes(statement, column))), as: UTF8.self)
        }

        func integer(_ column: Int32) -> Int64 { sqlite3_column_int64(statement, column) }
    }

    /// Makes SQLite copy a bound text, which is gone when the call returns.
    private static let copied = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

    /// Whether FTS5 has the `secure-delete` option.
    static let canSecureDeleteWords = sqlite3_libversion_number() >= 3_042_000

    private let handle: OpaquePointer

    /// How long to wait for others who hold a lock.
    var busyTimeout: Duration {
        didSet { sqlite3_busy_timeout(handle, Int32(busyTimeout / .milliseconds(1))) }
    }

    /// The file must exist. Refuses a symlink anywhere in `path`.
    init(path: String, busyTimeout: Duration) throws {
        var handle: OpaquePointer?
        let code = sqlite3_open_v2(path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW | SQLITE_OPEN_NOMUTEX, nil)
        guard code == SQLITE_OK, let handle else {
            sqlite3_close_v2(handle)
            throw Failure(code: code, message: String(cString: sqlite3_errstr(code)))
        }
        self.handle = handle
        self.busyTimeout = busyTimeout
        sqlite3_busy_timeout(handle, Int32(busyTimeout / .milliseconds(1)))
    }

    deinit { sqlite3_close_v2(handle) }

    func run(_ sql: StaticString, _ values: [Value] = []) throws {
        _ = try rows(sql, values) { _ in }
    }

    /// `?1` in `sql` is the first of `values`.
    func rows<T>(_ sql: StaticString, _ values: [Value] = [], _ read: (Row) -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "\(sql)", -1, &statement, nil) == SQLITE_OK, let statement else { throw failure }
        defer { sqlite3_finalize(statement) }
        for (index, value) in zip(Int32(1)..., values) {
            let code = switch value {
            case .text(let text?): sqlite3_bind_text(statement, index, text, Int32(text.utf8.count), Self.copied)
            case .text(nil): sqlite3_bind_null(statement, index)
            case .integer(let number): sqlite3_bind_int64(statement, index, number)
            }
            guard code == SQLITE_OK else { throw failure }
        }
        var result: [T] = []
        while true {
            switch sqlite3_step(statement) {
            case SQLITE_ROW: result.append(read(Row(statement: statement)))
            case SQLITE_DONE: return result
            default: throw failure
            }
        }
    }

    /// Several statements without values.
    func script(_ sql: StaticString) throws {
        guard sqlite3_exec(handle, "\(sql)", nil, nil, nil) == SQLITE_OK else { throw failure }
    }

    /// Takes the write lock at the start, so whatever `body` reads can't change before it is done, in any process.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try run("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try run("COMMIT")
            return result
        } catch {
            try? run("ROLLBACK")
            throw error
        }
    }

    /// Rows the last statement changed, without those changed by triggers.
    var changes: Int { Int(sqlite3_changes(handle)) }

    private var failure: Failure {
        Failure(code: sqlite3_errcode(handle), message: String(cString: sqlite3_errmsg(handle)))
    }
}
