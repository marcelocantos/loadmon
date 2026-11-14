// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

public enum SQLiteError: Error, Equatable, CustomStringConvertible {
    case open(String)
    case statement(String, sql: String)

    public var description: String {
        switch self {
        case .open(let message): return "sqlite open: \(message)"
        case .statement(let message, let sql): return "sqlite: \(message) in \(sql.prefix(80))"
        }
    }
}

private let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// One connection. Not thread-safe; the owner serialises access.
final class SQLiteDB {
    private(set) var handle: OpaquePointer?
    private var cache: [String: OpaquePointer] = [:]

    init(path: String, readOnly: Bool = false) throws {
        var db: OpaquePointer?
        let flags = readOnly ? SQLITE_OPEN_READONLY : (SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE)
        guard sqlite3_open_v2(path, &db, flags | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            let message = db.map { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let db { sqlite3_close(db) }
            throw SQLiteError.open(message)
        }
        handle = db
        sqlite3_busy_timeout(db, 2000)
    }

    deinit { close() }

    func close() {
        for stmt in cache.values { sqlite3_finalize(stmt) }
        cache.removeAll()
        if let handle { sqlite3_close(handle) }
        handle = nil
    }

    func exec(_ sql: String) throws {
        var message: UnsafeMutablePointer<CChar>?
        guard sqlite3_exec(handle, sql, nil, nil, &message) == SQLITE_OK else {
            let text = message.map { String(cString: $0) } ?? "exec failed"
            sqlite3_free(message)
            throw SQLiteError.statement(text, sql: sql)
        }
    }

    /// Runs `body` inside BEGIN IMMEDIATE / COMMIT. Rolls back on a thrown error.
    func transaction<T>(_ body: () throws -> T) throws -> T {
        try exec("BEGIN IMMEDIATE")
        do {
            let result = try body()
            try exec("COMMIT")
            return result
        } catch {
            try? exec("ROLLBACK")
            throw error
        }
    }

    /// Runs a statement once. `rows` receives each result row.
    func run(_ sql: String, _ args: [SQLValue] = [], rows: ((Row) throws -> Void)? = nil) throws {
        let stmt = try prepared(sql)
        defer {
            sqlite3_reset(stmt)
            sqlite3_clear_bindings(stmt)
        }
        for (index, arg) in args.enumerated() {
            let position = Int32(index + 1)
            switch arg {
            case .null: sqlite3_bind_null(stmt, position)
            case .integer(let value): sqlite3_bind_int64(stmt, position, value)
            case .double(let value): sqlite3_bind_double(stmt, position, value)
            case .text(let value): sqlite3_bind_text(stmt, position, value, -1, transient)
            }
        }
        while true {
            let code = sqlite3_step(stmt)
            if code == SQLITE_DONE { return }
            guard code == SQLITE_ROW else {
                throw SQLiteError.statement(String(cString: sqlite3_errmsg(handle)), sql: sql)
            }
            try rows?(Row(stmt: stmt))
        }
    }

    func scalarInt(_ sql: String, _ args: [SQLValue] = []) throws -> Int64? {
        var out: Int64?
        try run(sql, args) { row in out = row.isNull(0) ? nil : row.int(0) }
        return out
    }

    var changes: Int { Int(sqlite3_changes(handle)) }

    private func prepared(_ sql: String) throws -> OpaquePointer {
        if let stmt = cache[sql] { return stmt }
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
            throw SQLiteError.statement(String(cString: sqlite3_errmsg(handle)), sql: sql)
        }
        cache[sql] = stmt
        return stmt
    }
}

enum SQLValue {
    case null
    case integer(Int64)
    case double(Double)
    case text(String)
}

extension SQLValue {
    static func int<T: BinaryInteger>(_ value: T) -> SQLValue { .integer(Int64(truncatingIfNeeded: value)) }
    static func optionalInt<T: BinaryInteger>(_ value: T?) -> SQLValue { value.map { .integer(Int64(truncatingIfNeeded: $0)) } ?? .null }
}

struct Row {
    let stmt: OpaquePointer

    func int(_ column: Int32) -> Int64 { sqlite3_column_int64(stmt, column) }
    func double(_ column: Int32) -> Double { sqlite3_column_double(stmt, column) }
    func isNull(_ column: Int32) -> Bool { sqlite3_column_type(stmt, column) == SQLITE_NULL }
    func text(_ column: Int32) -> String {
        guard let raw = sqlite3_column_text(stmt, column) else { return "" }
        return String(cString: raw)
    }
}
