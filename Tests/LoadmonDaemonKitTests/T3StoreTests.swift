// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonDaemonKit
import SQLite3
import Testing

/// A home directory with T3's two files in it, as T3 Code writes them.
private func t3Home(threads: [(id: String, title: String)], environment: String? = "5181b969-5fe9-4f81-9157-c18f97ebedb1",
                    table: String = "orchestration_v2_projection_threads") throws -> String {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t3-\(UUID().uuidString)").path
    let directory = home + "/.t3/userdata"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    if let environment { try (environment + "\n").write(toFile: directory + "/environment-id", atomically: true, encoding: .utf8) }
    var db: OpaquePointer?
    #expect(sqlite3_open(directory + "/statev2.sqlite", &db) == SQLITE_OK)
    defer { sqlite3_close(db) }
    #expect(sqlite3_exec(db, "PRAGMA journal_mode = WAL; CREATE TABLE \(table) (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL)", nil, nil, nil) == SQLITE_OK)
    for thread in threads {
        let sql = "INSERT INTO \(table) VALUES ('\(thread.id)', '\(thread.title)')"
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
    }
    return home
}

@Test func t3ThreadTitlesAndLinksComeFromT3sOwnFiles() throws {
    let imported = "import:claudeAgent:d74036b6-2b0b-4cd3-a95c-27c09798dca1"
    let home = try t3Home(threads: [("7b38366a-2202-4e96-acb7-59cce6dae6ad", "Ideas for More Vivid Game Visuals"),
                                    (imported, "Go decimal types")])
    defer { try? FileManager.default.removeItem(atPath: home) }
    let store = T3Store(home: home)
    #expect(store.title("7b38366a-2202-4e96-acb7-59cce6dae6ad") == "Ideas for More Vivid Game Visuals")
    #expect(store.title(imported) == "Go decimal types")
    #expect(store.title("no-such-thread") == nil)
    // The same link `t3 thread show` prints, colons escaped.
    #expect(store.link(imported)
        == "https://app.t3.codes/threads/5181b969-5fe9-4f81-9157-c18f97ebedb1/import%3AclaudeAgent%3Ad74036b6-2b0b-4cd3-a95c-27c09798dca1")
}

@Test func aT3TitleIsReadAgainOnlyAfterAMinute() throws {
    let id = "7b38366a-2202-4e96-acb7-59cce6dae6ad"
    let home = try t3Home(threads: [(id, "First title")])
    defer { try? FileManager.default.removeItem(atPath: home) }
    let store = T3Store(home: home)
    #expect(store.title(id, now: 1000) == "First title")
    var db: OpaquePointer?
    #expect(sqlite3_open(home + "/.t3/userdata/statev2.sqlite", &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, "UPDATE orchestration_v2_projection_threads SET title = 'Renamed'", nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    #expect(store.title(id, now: 1030) == "First title")
    #expect(store.title(id, now: 1000 + T3Store.cacheSeconds) == "Renamed")
}

@Test func withoutT3sFilesThereIsNoTitleAndNoLink() throws {
    let empty = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t3-none-\(UUID().uuidString)").path
    #expect(T3Store(home: empty).title("7b38366a") == nil)
    #expect(T3Store(home: empty).link("7b38366a") == nil)

    // T3 renamed its table, or wrote something odd as its environment id.
    let changed = try t3Home(threads: [("a", "b")], environment: "../../etc", table: "threads_v3")
    defer { try? FileManager.default.removeItem(atPath: changed) }
    #expect(T3Store(home: changed).title("a") == nil)
    #expect(T3Store(home: changed).link("a") == nil)
}

/// T3's state directory with the two projection tables the driver read uses, shaped as T3
/// Code writes them (the columns loadmon reads, and the ones its queries name).
final class T3StateFixture {
    static let environment = "5181b969-5fe9-4f81-9157-c18f97ebedb1"
    let directory: String
    private var db: OpaquePointer?

    init(root: String) throws {
        directory = root + "/t3-state"
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        try (T3StateFixture.environment + "\n").write(toFile: directory + "/environment-id", atomically: true, encoding: .utf8)
        #expect(sqlite3_open(directory + "/statev2.sqlite", &db) == SQLITE_OK)
        exec("""
            PRAGMA journal_mode = WAL;
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL,
              archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL DEFAULT '{}');
            CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
              ordinal INTEGER NOT NULL, status TEXT NOT NULL);
            """)
    }

    deinit { sqlite3_close(db) }

    func exec(_ sql: String) {
        #expect(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK, "\(sql)")
    }

    /// The thread with `title` and one run per status, oldest first. No title: no thread row.
    func set(_ thread: String, title: String?, runs: [String] = [], archived: Bool = false) {
        exec("DELETE FROM orchestration_v2_projection_threads WHERE thread_id = '\(thread)'")
        exec("DELETE FROM orchestration_v2_projection_runs WHERE thread_id = '\(thread)'")
        if let title {
            exec("INSERT INTO orchestration_v2_projection_threads (thread_id, title, archived_at) VALUES ('\(thread)', '\(title)', "
                 + (archived ? "'2026-12-07T00:00:00Z'" : "NULL") + ")")
        }
        for (ordinal, status) in runs.enumerated() {
            exec("INSERT INTO orchestration_v2_projection_runs VALUES ('run:\(thread):\(ordinal + 1)', '\(thread)', \(ordinal + 1), '\(status)')")
        }
    }
}

/// 🎯T31: the driver state `t3 thread show` gave, read from T3's own tables. A run that is
/// preparing, starting, running or waiting is the active run; queued, completed, failed,
/// cancelled and interrupted runs are not.
@Test func t3DriverStateComesFromItsRunsTable() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t3-runs-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let state = try T3StateFixture(root: root)
    let store = T3Store(directory: state.directory)
    let id = "thread:delegated-task:command%3Amcp%3Aabc"

    #expect(store.thread(id) == nil)

    for status in T3Store.activeRunStates {
        state.set(id, title: "Build", runs: ["completed", status])
        let thread = try #require(store.thread(id))
        #expect(thread.running, "\(status)")
        #expect(thread.status == status)
        #expect(thread.activeRunID == "run:\(id):2")
        #expect(thread.title == "Build")
        #expect(thread.link == "https://app.t3.codes/threads/\(T3StateFixture.environment)/"
            + "thread%3Adelegated-task%3Acommand%253Amcp%253Aabc")
    }
    for status in ["queued", "completed", "failed", "cancelled", "interrupted", "rolled_back"] {
        state.set(id, title: "Build", runs: ["running", status].filter { $0 != "running" })
        let thread = try #require(store.thread(id))
        #expect(!thread.running, "\(status)")
        #expect(thread.status == "idle")
        #expect(thread.activeRunID == nil)
    }
    state.set(id, title: "Build")
    #expect(store.thread(id)?.running == false)
    state.set(id, title: "Old", archived: true)
    #expect(store.thread(id)?.archived == true)

    // A store T3 has changed underneath: no answer, so the driver stays unknown.
    state.exec("ALTER TABLE orchestration_v2_projection_runs RENAME TO runs_v3")
    #expect(store.thread(id) == nil)
}

/// The read is a pair of keyed lookups: well under the busy timeout even with many runs.
@Test func t3DriverReadIsCheap() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t3-cheap-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: root) }
    let state = try T3StateFixture(root: root)
    state.exec("CREATE INDEX runs_thread_status ON orchestration_v2_projection_runs (thread_id, status)")
    state.exec("BEGIN")
    for thread in 0..<200 {
        state.set("t\(thread)", title: "T \(thread)", runs: Array(repeating: "completed", count: 40) + ["running"])
    }
    state.exec("COMMIT")
    let store = T3Store(directory: state.directory)
    let started = Date()
    for thread in 0..<200 { #expect(store.thread("t\(thread)")?.running == true) }
    // 200 reads, opening and closing the database each time.
    #expect(Date().timeIntervalSince(started) < 2)
}
