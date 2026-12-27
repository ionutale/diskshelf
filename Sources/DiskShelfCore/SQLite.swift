import Foundation
import SQLite3

public struct SQLiteError: Error, LocalizedError, Sendable {
    public let code: Int32
    public let message: String
    public var errorDescription: String? { "SQLite error \(code): \(message)" }
}

private let SQLITE_TRANSIENT_DESTRUCTOR = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

public final class SQLiteDatabase: @unchecked Sendable {
    public let path: String
    private var db: OpaquePointer?

    public init(path: String) throws {
        self.path = path
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let message = handle.map { String(cString: sqlite3_errmsg($0)) } ?? "Unable to open SQLite database"
            if let handle { sqlite3_close_v2(handle) }
            throw SQLiteError(code: rc, message: message)
        }
        self.db = handle
        try execute("PRAGMA foreign_keys = ON;")
        try execute("PRAGMA busy_timeout = 5000;")
        if path != ":memory:" {
            try execute("PRAGMA journal_mode = WAL;")
            try execute("PRAGMA synchronous = NORMAL;")
        }
        registerFunctions(on: handle)
    }

    private func registerFunctions(on db: OpaquePointer) {
        sqlite3_create_function_v2(
            db,
            "dix_lower",
            1,
            SQLITE_UTF8 | SQLITE_DETERMINISTIC,
            nil,
            dixLowerFunction,
            nil,
            nil,
            nil
        )
    }

    deinit {
        if let db {
            sqlite3_close_v2(db)
        }
    }

    public var lastInsertRowID: Int64 {
        guard let db else { return 0 }
        return sqlite3_last_insert_rowid(db)
    }

    public var changes: Int {
        guard let db else { return 0 }
        return Int(sqlite3_changes(db))
    }

    public func execute(_ sql: String) throws {
        guard let db else { throw SQLiteError(code: SQLITE_MISUSE, message: "Database is closed") }
        var errorPointer: UnsafeMutablePointer<CChar>?
        let rc = sqlite3_exec(db, sql, nil, nil, &errorPointer)
        if rc != SQLITE_OK {
            let message = errorPointer.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(db))
            if let errorPointer { sqlite3_free(errorPointer) }
            throw SQLiteError(code: rc, message: message)
        }
    }

    public func prepare(_ sql: String) throws -> SQLiteStatement {
        guard let db else { throw SQLiteError(code: SQLITE_MISUSE, message: "Database is closed") }
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(db)))
        }
        return SQLiteStatement(stmt: stmt, database: self)
    }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try execute("BEGIN IMMEDIATE;")
        do {
            let result = try body()
            try execute("COMMIT;")
            return result
        } catch {
            try? execute("ROLLBACK;")
            throw error
        }
    }

    public func userVersion() throws -> Int32 {
        let stmt = try prepare("PRAGMA user_version;")
        defer { stmt.finalize() }
        if try stmt.step() {
            return Int32(stmt.int64(0))
        }
        return 0
    }

    public func setUserVersion(_ version: Int32) throws {
        try execute("PRAGMA user_version = \(version);")
    }
}

public final class SQLiteStatement {
    private var stmt: OpaquePointer?
    private unowned let database: SQLiteDatabase
    private var didFinalize = false

    init(stmt: OpaquePointer, database: SQLiteDatabase) {
        self.stmt = stmt
        self.database = database
    }

    deinit {
        finalize()
    }

    public func finalize() {
        if !didFinalize, let stmt {
            sqlite3_finalize(stmt)
            self.stmt = nil
            didFinalize = true
        }
    }

    public func reset() {
        guard let stmt else { return }
        sqlite3_reset(stmt)
        sqlite3_clear_bindings(stmt)
    }

    public func bind(_ index: Int32, _ value: String?) {
        guard let stmt else { return }
        if let value {
            sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT_DESTRUCTOR)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    public func bind(_ index: Int32, _ value: Int64?) {
        guard let stmt else { return }
        if let value {
            sqlite3_bind_int64(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    public func bind(_ index: Int32, _ value: Int?) {
        bind(index, value.map { Int64($0) })
    }

    public func bind(_ index: Int32, _ value: UInt64?) {
        guard let stmt else { return }
        if let value, let signed = Int64(exactly: value) {
            sqlite3_bind_int64(stmt, index, signed)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    public func bind(_ index: Int32, _ value: Double?) {
        guard let stmt else { return }
        if let value {
            sqlite3_bind_double(stmt, index, value)
        } else {
            sqlite3_bind_null(stmt, index)
        }
    }

    public func bind(_ index: Int32, _ value: Bool) {
        bind(index, Int64(value ? 1 : 0))
    }

    @discardableResult
    public func step() throws -> Bool {
        guard let stmt else { throw SQLiteError(code: SQLITE_MISUSE, message: "Statement finalized") }
        let rc = sqlite3_step(stmt)
        switch rc {
        case SQLITE_ROW:
            return true
        case SQLITE_DONE:
            return false
        default:
            throw SQLiteError(code: rc, message: String(cString: sqlite3_errmsg(sqlite3_db_handle(stmt))))
        }
    }

    public func isNull(_ column: Int32) -> Bool {
        guard let stmt else { return true }
        return sqlite3_column_type(stmt, column) == SQLITE_NULL
    }

    public func string(_ column: Int32) -> String? {
        guard let stmt, sqlite3_column_type(stmt, column) != SQLITE_NULL, let cString = sqlite3_column_text(stmt, column) else { return nil }
        return String(cString: cString)
    }

    public func int64(_ column: Int32) -> Int64 {
        guard let stmt else { return 0 }
        return sqlite3_column_int64(stmt, column)
    }

    public func optionalInt64(_ column: Int32) -> Int64? {
        guard !isNull(column) else { return nil }
        return int64(column)
    }

    public func int(_ column: Int32) -> Int {
        Int(int64(column))
    }

    public func optionalInt(_ column: Int32) -> Int? {
        optionalInt64(column).map { Int($0) }
    }

    public func double(_ column: Int32) -> Double {
        guard let stmt else { return 0 }
        return sqlite3_column_double(stmt, column)
    }

    public func optionalDouble(_ column: Int32) -> Double? {
        guard !isNull(column) else { return nil }
        return double(column)
    }

    public func bool(_ column: Int32) -> Bool {
        int64(column) != 0
    }
}
