// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import SQLite3

/// Thread titles and links from T3 Code's own files, read without starting a process.
///
/// `t3 thread show` answers the same questions, but it starts the whole T3 server bundle: half
/// a second from a terminal, and more than its 20-second timeout from this daemon on a
/// saturated machine (2026-12-02), which is exactly when a person needs the names. So the title
/// comes from T3's state database, opened read-only for one keyed lookup and closed again.
/// This reads another program's private store: a missing file, table or column only means no
/// title, and the workload keeps the name loadmon gave it.
public final class T3Store: @unchecked Sendable {
    /// Titles change rarely, and a miss may be a thread T3 has not written yet.
    public static let cacheSeconds = 60.0
    static let titleSQL = "SELECT title FROM orchestration_v2_projection_threads WHERE thread_id = ?1"
    static let webBase = "https://app.t3.codes/threads/"
    /// Unreserved URL characters. T3 escapes everything else in a thread id, colons included.
    static let unreserved = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._~")

    private let directory: String
    private let lock = NSLock()
    private var titles: [String: (title: String?, at: Double)] = [:]
    private var environment: (id: String?, at: Double)?

    /// `home` is the user's home directory; T3 keeps its state in `.t3/userdata` under it.
    public init(home: String) {
        directory = home + "/.t3/userdata"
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

    private func readTitle(_ thread: String) -> String? {
        let path = directory + "/statev2.sqlite"
        guard FileManager.default.fileExists(atPath: path) else { return nil }
        var db: OpaquePointer?
        guard sqlite3_open_v2(path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(db) }
        // T3 is writing this file. Give up at once rather than wait on it.
        sqlite3_busy_timeout(db, 50)
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, T3Store.titleSQL, -1, &statement, nil) == SQLITE_OK else { return nil }
        defer { sqlite3_finalize(statement) }
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(statement, 1, thread, -1, transient)
        guard sqlite3_step(statement) == SQLITE_ROW, let text = sqlite3_column_text(statement, 0) else { return nil }
        let title = TextSafety.clean(String(cString: text), limit: 120)
        return title.isEmpty ? nil : title
    }
}
