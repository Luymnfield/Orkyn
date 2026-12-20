import Foundation
import SQLite3

/// Errors thrown by the SQLite storage layer.
public enum SQLiteError: LocalizedError, Sendable {
    case openFailed(String)
    case prepareFailed(String)
    case stepFailed(String)
    case execFailed(String)

    public var errorDescription: String? {
        switch self {
        case .openFailed(let m): return "SQLite open failed: \(m)"
        case .prepareFailed(let m): return "SQLite prepare failed: \(m)"
        case .stepFailed(let m): return "SQLite step failed: \(m)"
        case .execFailed(let m): return "SQLite exec failed: \(m)"
        }
    }
}

/// Typed SQLite parameter / column value.
public enum SQLValue: Sendable, Hashable {
    case null
    case int(Int64)
    case double(Double)
    case text(String)
    case blob(Data)
}

/// Lightweight single-row wrapper returned by queries.
public struct SQLRow: Sendable {
    private let values: [String: SQLValue]

    init(values: [String: SQLValue]) {
        self.values = values
    }

    public func string(_ column: String) -> String? {
        if case .text(let s) = values[column] { return s }
        return nil
    }

    public func int(_ column: String) -> Int64? {
        if case .int(let i) = values[column] { return i }
        return nil
    }

    public func double(_ column: String) -> Double? {
        switch values[column] {
        case .double(let d): return d
        case .int(let i): return Double(i)
        default: return nil
        }
    }

    public func bool(_ column: String) -> Bool {
        (int(column) ?? 0) != 0
    }

    public func date(_ column: String) -> Date? {
        double(column).map(Date.init(timeIntervalSince1970:))
    }
}

private let sqliteTransient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// Thread-safe, zero-dependency SQLite3 wrapper with WAL mode and schema migrations.
public final class SQLiteDB: @unchecked Sendable {
    public let path: String
    private var db: OpaquePointer?
    private let lock = NSRecursiveLock()

    public init(path: String) throws {
        self.path = path
        if path != ":memory:" {
            let parent = URL(fileURLWithPath: path).deletingLastPathComponent()
            try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        }
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX
        let rc = sqlite3_open_v2(path, &handle, flags, nil)
        guard rc == SQLITE_OK, let handle else {
            let msg = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "code \(rc)"
            if let handle { sqlite3_close(handle) }
            throw SQLiteError.openFailed(msg)
        }
        self.db = handle
        // Opening another connection can race a worker committing a run or checkpointing WAL.
        try exec("PRAGMA busy_timeout=5000;")
        try exec("PRAGMA journal_mode=WAL;")
        try exec("PRAGMA foreign_keys=ON;")
    }

    deinit {
        lock.lock()
        if let db { sqlite3_close(db) }
        db = nil
        lock.unlock()
    }

    public func exec(_ sql: String) throws {
        try withLock {
            var errPtr: UnsafeMutablePointer<CChar>?
            let rc = sqlite3_exec(db, sql, nil, nil, &errPtr)
            if rc != SQLITE_OK {
                let msg = errPtr.map { String(cString: $0) } ?? currentError()
                sqlite3_free(errPtr)
                throw SQLiteError.execFailed(msg)
            }
        }
    }

    @discardableResult
    public func run(_ sql: String, _ params: [SQLValue] = []) throws -> Int {
        try withLock {
            let stmt = try prepare(sql, params: params)
            defer { sqlite3_finalize(stmt) }
            let rc = sqlite3_step(stmt)
            guard rc == SQLITE_DONE || rc == SQLITE_ROW else {
                throw SQLiteError.stepFailed(currentError())
            }
            return Int(sqlite3_changes(db))
        }
    }

    public func query(_ sql: String, _ params: [SQLValue] = []) throws -> [SQLRow] {
        try withLock {
            let stmt = try prepare(sql, params: params)
            defer { sqlite3_finalize(stmt) }
            let colCount = sqlite3_column_count(stmt)
            var names: [String] = []
            names.reserveCapacity(Int(colCount))
            for i in 0..<colCount {
                names.append(String(cString: sqlite3_column_name(stmt, i)))
            }
            var rows: [SQLRow] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else {
                    throw SQLiteError.stepFailed(currentError())
                }
                var dict: [String: SQLValue] = [:]
                for i in 0..<colCount {
                    let val: SQLValue
                    switch sqlite3_column_type(stmt, i) {
                    case SQLITE_INTEGER:
                        val = .int(sqlite3_column_int64(stmt, i))
                    case SQLITE_FLOAT:
                        val = .double(sqlite3_column_double(stmt, i))
                    case SQLITE_TEXT:
                        if let ptr = sqlite3_column_text(stmt, i) {
                            val = .text(String(cString: ptr))
                        } else {
                            val = .null
                        }
                    case SQLITE_BLOB:
                        let len = Int(sqlite3_column_bytes(stmt, i))
                        if let ptr = sqlite3_column_blob(stmt, i), len > 0 {
                            val = .blob(Data(bytes: ptr, count: len))
                        } else {
                            val = .blob(Data())
                        }
                    default:
                        val = .null
                    }
                    dict[names[Int(i)]] = val
                }
                rows.append(SQLRow(values: dict))
            }
            return rows
        }
    }

    public func transaction<T>(_ body: () throws -> T) throws -> T {
        try withLock {
            try exec("BEGIN IMMEDIATE TRANSACTION;")
            do {
                let result = try body()
                try exec("COMMIT;")
                return result
            } catch {
                try? exec("ROLLBACK;")
                throw error
            }
        }
    }

    public var userVersion: Int {
        get throws {
            let rows = try query("PRAGMA user_version;")
            return Int(rows.first?.int("user_version") ?? 0)
        }
    }

    public func setUserVersion(_ version: Int) throws {
        try exec("PRAGMA user_version = \(version);")
    }

    private func withLock<T>(_ body: () throws -> T) rethrows -> T {
        lock.lock()
        defer { lock.unlock() }
        return try body()
    }

    private func prepare(_ sql: String, params: [SQLValue]) throws -> OpaquePointer? {
        var stmt: OpaquePointer?
        let rc = sqlite3_prepare_v2(db, sql, -1, &stmt, nil)
        guard rc == SQLITE_OK, let stmt else {
            throw SQLiteError.prepareFailed(currentError())
        }
        for (idx, value) in params.enumerated() {
            let col = Int32(idx + 1)
            let bindRC: Int32
            switch value {
            case .null:
                bindRC = sqlite3_bind_null(stmt, col)
            case .int(let v):
                bindRC = sqlite3_bind_int64(stmt, col, v)
            case .double(let v):
                bindRC = sqlite3_bind_double(stmt, col, v)
            case .text(let s):
                bindRC = sqlite3_bind_text(stmt, col, s, -1, sqliteTransient)
            case .blob(let d):
                bindRC = d.withUnsafeBytes { ptr in
                    sqlite3_bind_blob(stmt, col, ptr.baseAddress, Int32(d.count), sqliteTransient)
                }
            }
            if bindRC != SQLITE_OK {
                sqlite3_finalize(stmt)
                throw SQLiteError.prepareFailed(currentError())
            }
        }
        return stmt
    }

    private func currentError() -> String {
        guard let db else { return "database closed" }
        return String(cString: sqlite3_errmsg(db))
    }
}
