import Bridge
import Foundation
import SQLite3

// The store serializes access to this connection, including complete transactions.
final class Database {
    private let db: OpaquePointer

    init(_ path: String) throws {
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_CREATE | SQLITE_OPEN_READWRITE | SQLITE_OPEN_NOFOLLOW
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK, let handle else {
            sqlite3_close(handle)
            throw Failure.storage
        }
        db = handle
        // A cancelled reader may still be unwinding while a connection is
        // reopened. Bound lock contention without replaying any transaction.
        guard sqlite3_busy_timeout(db, 750) == SQLITE_OK else { throw Failure.storage }
        try execute("PRAGMA trusted_schema = OFF")
        try execute("""
            CREATE TABLE IF NOT EXISTS tasks (
                id TEXT PRIMARY KEY NOT NULL,
                thread TEXT NOT NULL,
                wake REAL,
                summary TEXT NOT NULL,
                state TEXT NOT NULL
            )
            """)
        try execute("CREATE TABLE IF NOT EXISTS settings (key TEXT PRIMARY KEY, value TEXT NOT NULL)")
        try execute("""
            CREATE TABLE IF NOT EXISTS library (
                id INTEGER PRIMARY KEY AUTOINCREMENT,
                version INTEGER NOT NULL,
                content TEXT NOT NULL
            )
            """)
        try execute("CREATE TABLE IF NOT EXISTS shared_versions (thread TEXT PRIMARY KEY, state TEXT NOT NULL)")
        try execute("CREATE INDEX IF NOT EXISTS by_thread ON tasks(thread)")
        try execute("CREATE INDEX IF NOT EXISTS by_wake ON tasks(wake) WHERE wake IS NOT NULL")
        try execute("""
            CREATE TABLE IF NOT EXISTS receipts (
                thread TEXT NOT NULL,
                key TEXT NOT NULL,
                request TEXT NOT NULL,
                reply TEXT NOT NULL,
                PRIMARY KEY(thread, key)
            )
            """)
    }

    deinit { sqlite3_close(db) }

    func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try execute("COMMIT")
            return result
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    func execute(_ sql: String, _ values: [String?] = []) throws {
        _ = try query(sql, values) { _ in () }
    }

    func query<T>(_ sql: String, _ values: [String?] = [], map: (Row) throws -> T) throws -> [T] {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw Failure.storage
        }
        defer { sqlite3_finalize(stmt) }
        for (index, value) in values.enumerated() {
            let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
            guard sqlite3_bind_text(stmt, Int32(index + 1), value, -1, transient) == SQLITE_OK else {
                throw Failure.storage
            }
        }
        var results = [T]()
        while true {
            switch sqlite3_step(stmt) {
            case SQLITE_DONE: return results
            case SQLITE_ROW: results.append(try map(Row(stmt: stmt)))
            default: throw Failure.storage
            }
        }
    }
}

struct Row {
    let stmt: OpaquePointer

    func text(_ index: Int32) throws -> String {
        guard let bytes = sqlite3_column_text(stmt, index) else { throw Failure.storage }
        return String(cString: bytes)
    }

    func decode<T: Decodable>(_ type: T.Type, _ index: Int32 = 0) throws -> T {
        try JSONDecoder().decode(type, from: Data(text(index).utf8))
    }
}
