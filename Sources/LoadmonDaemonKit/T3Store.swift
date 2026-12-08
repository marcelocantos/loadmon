// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

/// Thread titles, links and run state from T3 Code's own files, read without starting a process.
///
/// `t3 thread show` answers the same questions, but it starts the whole T3 server bundle: half
/// a second from a terminal, and more than its 20-second timeout from this daemon on a
/// saturated machine (2026-12-02), burning about a core each time, which is exactly when a
/// person needs the answers. So they come from T3's state database, opened read-only for keyed
/// lookups and closed again (🎯T31). This reads another program's private store: a missing
/// file, table or column only means no answer, and the driver state stays `unknown`.
public final class T3Store: @unchecked Sendable {
    /// Titles change rarely, and a miss may be a thread T3 has not written yet.
    public static let cacheSeconds = 60.0
    static let titleSQL = "SELECT title FROM orchestration_v2_projection_threads WHERE thread_id = ?1"
    static let threadSQL = "SELECT title, archived_at IS NOT NULL FROM orchestration_v2_projection_threads WHERE thread_id = ?1"
    /// Run states in which `t3 thread show` reports the run as the thread's `activeRunId`.
    /// `queued` is not one: a thread whose runs are only queued shows `status: queued` and no
    /// active run. Checked against the command for 25 threads on 2026-12-07.
    public static let activeRunStates = ["preparing", "starting", "running", "waiting"]
    static let activeRunSQL = "SELECT run_id, status FROM orchestration_v2_projection_runs WHERE thread_id = ?1 AND status IN ("
        + activeRunStates.map { "'\($0)'" }.joined(separator: ", ") + ") ORDER BY ordinal DESC LIMIT 1"
    /// The threads, not archived or deleted, whose worktree is `?1` or contains it (🎯T46).
    static let worktreeSQL = "SELECT thread_id FROM orchestration_v2_projection_threads "
        + "WHERE archived_at IS NULL AND deleted_at IS NULL "
        + "AND json_extract(payload_json, '$.worktreePath') IS NOT NULL "
        + "AND length(json_extract(payload_json, '$.worktreePath')) > 1 "
        + "AND (json_extract(payload_json, '$.worktreePath') = ?1 "
        + "OR substr(?1, 1, length(json_extract(payload_json, '$.worktreePath')) + 1) "
        + "= json_extract(payload_json, '$.worktreePath') || '/') LIMIT ?2"
    /// More threads than this on one worktree is already ambiguous.
    static let worktreeThreadLimit = 3
    /// T3 is writing the file. Give up at once rather than wait on it.
    static let busyTimeoutMs: Int32 = 50
    /// The state directory under the home directory.
    public static let defaultDirectory = "~/.t3/userdata"
    static let webBase = "https://app.t3.codes/threads/"
    /// Unreserved URL characters. T3 escapes everything else in a thread id, colons included.
    static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    private let directory: String
    private let lock = NSLock()
    private var titles: [String: (title: String?, at: Double)] = [:]
    private var environment: (id: String?, at: Double)?

    /// `home` is the user's home directory; T3 keeps its state in `.t3/userdata` under it.
    public convenience init(home: String) {
        self.init(directory: home + "/.t3/userdata")
    }

    /// `directory` holds T3's `statev2.sqlite` and `environment-id`.
    public init(directory: String) {
        self.directory = directory
    }

    /// The thread as the driver poll needs it (section 7.5): its title, whether it is archived,
    /// and its active run if it has one. Nil when the store does not have the thread or cannot
    /// be read. Two keyed lookups; nothing is cached.
    public func thread(_ id: String, now: Double = Date().timeIntervalSince1970) -> T3Thread? {
        guard let db = open() else { return nil }
        defer { sqlite3_close(db) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, T3Store.threadSQL, -1, &statement, nil) == SQLITE_OK else { return nil }
        sqlite3_bind_text(statement, 1, id, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW else {
            sqlite3_finalize(statement)
            return nil
        }
        let title = sqlite3_column_text(statement, 0).map { TextSafety.clean(String(cString: $0), limit: T3Store.titleLimit) } ?? ""
        let archived = sqlite3_column_int(statement, 1) != 0
        sqlite3_finalize(statement)

        guard sqlite3_prepare_v2(db, T3Store.activeRunSQL, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_text(statement, 1, id, -1, transient)
        var status = "idle"
        var runID: String?
        switch sqlite3_step(statement) {
        case SQLITE_ROW:
            runID = sqlite3_column_text(statement, 0).map { String(cString: $0) }
            status = sqlite3_column_text(statement, 1).map { String(cString: $0) } ?? "running"
        case SQLITE_DONE:
            break
        default:
            return nil
        }
        return T3Thread(status: status, activeRunID: runID, archived: archived, settled: false, title: title,
                        link: link(id, now: now) ?? "")
    }

    /// The ids of the live threads whose worktree is `path` or holds it. Empty when T3's store
    /// cannot be read or has no such column. Not cached: callers ask once per unplaced container.
    public func threads(forWorktree path: String) -> [String] {
        guard path.hasPrefix("/"), let db = open() else { return [] }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, T3Store.worktreeSQL, -1, &statement, nil) == SQLITE_OK else { return [] }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, path, -1, transient)
        sqlite3_bind_int(statement, 2, Int32(T3Store.worktreeThreadLimit))
        var ids: [String] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            if let text = sqlite3_column_text(statement, 0) { ids.append(String(cString: text)) }
        }
        return ids
    }

    /// The thread's title, or nil when T3's store does not have one.
    public func title(_ thread: String, now: Double = Date().timeIntervalSince1970) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if let cached = titles[thread], now - cached.at < T3Store.cacheSeconds { return cached.title }
        let found = readTitle(thread)
        titles[thread] = (found, now)
        return found
    }

    /// The link T3 gives for the thread: `https://app.t3.codes/threads/<environment>/<thread>`.
    public func link(_ thread: String, now: Double = Date().timeIntervalSince1970) -> String? {
        lock.lock()
        defer { lock.unlock() }
        if environment == nil || now - environment!.at >= T3Store.cacheSeconds {
            let text = (try? String(contentsOfFile: directory + "/environment-id", encoding: .utf8))?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            let valid = text.flatMap { $0.isEmpty || $0.count > 80 || $0.rangeOfCharacter(from: T3Store.unreserved.inverted) != nil ? nil : $0 }
            environment = (valid, now)
        }
        guard let id = environment?.id,
              let escaped = thread.addingPercentEncoding(withAllowedCharacters: T3Store.unreserved) else { return nil }
        return T3Store.webBase + id + "/" + escaped
    }

    static let titleLimit = 120

    private func open() -> OpaquePointer? {
        let path = directory + "/statev2.sqlite"
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        sqlite3_busy_timeout(db, T3Store.busyTimeoutMs)
        return db
    }

    private func readTitle(_ thread: String) -> String? {
        guard let db = open() else { return nil }
        defer { sqlite3_close(db) }
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, T3Store.titleSQL, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, thread, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        let title = TextSafety.clean(String(cString: text), limit: T3Store.titleLimit)
        return title.isEmpty ? nil : title
    }
}
