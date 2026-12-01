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
