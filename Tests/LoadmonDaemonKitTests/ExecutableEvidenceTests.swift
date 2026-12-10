// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

private func tempDatabase() throws -> (Database, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-exe-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (try Database(path: root.appendingPathComponent("loadmon.sqlite").path), root)
}

// MARK: Keg roots

@Test func kegParsingFindsFormulaVersionAndRoot() throws {
    let keg = try #require(HomebrewKeg.parse("/opt/homebrew/Cellar/ruff/0.17.6/bin/ruff"))
    #expect(keg.prefix == "/opt/homebrew")
    #expect(keg.formula == "ruff")
    #expect(keg.version == "0.17.6")
    #expect(keg.kegRoot == "/opt/homebrew/Cellar/ruff/0.17.6")
    #expect(keg.optPath == "/opt/homebrew/opt/ruff")
    #expect(keg.json["prefix_known"] as? Bool == true)
    let versioned = try #require(HomebrewKeg.parse("/usr/local/Cellar/python@3.13/3.13.1/bin/python3"))
    #expect(versioned.formula == "python@3.13")
    #expect(try #require(HomebrewKeg.parse("/tmp/x/Cellar/f/1")).json["prefix_known"] as? Bool == false)
    #expect(HomebrewKeg.parse("/opt/homebrew/Cellar/ruff") == nil)
    #expect(HomebrewKeg.parse("/opt/homebrew/bin/ruff") == nil)
    #expect(HomebrewKeg.parse("/Cellar/ruff/1/bin") == nil)
    #expect(HomebrewKeg.parse("/opt/homebrew/Cellar/../1/bin") == nil)
    #expect(HomebrewKeg.validName("a b") == false)
}

@Test func kegInstallationListsVersionsAndTheActiveOne() throws {
    let prefix = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-keg-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: prefix) }
    let fm = FileManager.default
    for version in ["1.0", "1.1"] {
        try fm.createDirectory(at: prefix.appendingPathComponent("Cellar/tool/\(version)/bin"), withIntermediateDirectories: true)
    }
    try fm.createDirectory(at: prefix.appendingPathComponent("opt"), withIntermediateDirectories: true)
    try fm.createSymbolicLink(at: prefix.appendingPathComponent("opt/tool"),
                              withDestinationURL: prefix.appendingPathComponent("Cellar/tool/1.1"))
    let real = prefix.resolvingSymlinksInPath().path
    let old = try #require(HomebrewKeg.parse(real + "/Cellar/tool/1.0/bin/tool"))
    let facts = old.installation()
    #expect(facts["installed_versions"] as? [String] == ["1.0", "1.1"])
    #expect(facts["active_version"] as? String == "1.1")
    #expect(facts["is_active_version"] as? Bool == false)
    #expect(HomebrewKeg.formulaRoots("tool", prefixes: [real, "/nonexistent"]) == [real + "/Cellar/tool"])
}

// MARK: File generations

@Test func fileGenerationDistinguishesRewriteFromReplacement() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-gen-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("tool")
    try Data("one".utf8).write(to: file)
    let first = try #require(FileGeneration.current(path: file.path))
    #expect(first.differences(from: first).isEmpty)

    // In place: the inode stays, the size and modification time move.
    let handle = try FileHandle(forWritingTo: file)
    try handle.seekToEnd()
    try handle.write(contentsOf: Data("-more".utf8))
    try handle.close()
    let rewritten = try #require(FileGeneration.current(path: file.path))
    #expect(rewritten.ino == first.ino)
    #expect(rewritten.differences(from: first).contains("size"))
    #expect(!rewritten.differences(from: first).contains("inode"))

    // Renamed over: a new inode, as a package manager does it.
    let staged = dir.appendingPathComponent("staged")
    try Data("three-three".utf8).write(to: staged)
    #expect(rename(staged.path, file.path) == 0)
    let replaced = try #require(FileGeneration.current(path: file.path))
    #expect(replaced.differences(from: rewritten).contains("inode"))

    #expect(FileGeneration.current(path: dir.path) == nil)
    #expect(FileGeneration.current(path: dir.appendingPathComponent("absent").path) == nil)
}

@Test func codeDirectoryHashIsReadOnceAndSpentWithinTheBudget() throws {
    let reader = GenerationReader(hashesPerReset: 1)
    let first = try #require(reader.read(path: "/bin/ls"))
    let hash = try #require(first.cdhash)
    #expect(hash.count >= 40)
    #expect(try #require(reader.read(path: "/bin/ls")).cdhash == hash)
    // The budget is spent: another file stays unhashed until the budget resets.
    #expect(try #require(reader.read(path: "/bin/cat")).cdhash == nil)
    reader.resetBudget()
    #expect(try #require(reader.read(path: "/bin/cat")).cdhash != nil)
    #expect(try #require(reader.read(path: "/bin/ls", withHash: false)).cdhash == nil)
}

private func procRow(_ id: Int64, pid: Int32, start: UInt64, exe: String, first: Int64, generation: FileGeneration?) -> ProcRow {
    ProcRow(id: id, proc: ProcID(pid: pid, startUs: start), parentID: nil, workloadID: 1, uid: 501,
            name: "tool", exe: exe, cwd: "/", firstSeen: first, generation: generation)
}

@Test func sampledGenerationsDistinguishReplacedBinariesAndCountUnknowns() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let exe = "/opt/homebrew/Cellar/tool/1.0/bin/tool"
    let gen1 = FileGeneration(dev: 1, ino: 100, size: 10, mtimeNs: 1_000_000_000_000, cdhash: nil)
    let gen1Hashed = FileGeneration(dev: 1, ino: 100, size: 10, mtimeNs: 1_000_000_000_000, cdhash: "aabb")
    let gen2 = FileGeneration(dev: 1, ino: 200, size: 12, mtimeNs: 2_000_000_000_000, cdhash: "ccdd")
    var batch = FoldBatch(minute: 1_000)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:w", kind: "svc", rule: 8, title: "w", firstSeen: 1_000)]
    batch.procs = [
        procRow(1, pid: 11, start: 1, exe: exe, first: 1_000, generation: gen1),
        procRow(2, pid: 12, start: 2, exe: exe, first: 1_100, generation: gen1Hashed),
        procRow(3, pid: 13, start: 3, exe: exe, first: 2_000, generation: gen2),
        procRow(4, pid: 14, start: 4, exe: exe, first: 2_100, generation: nil),
        procRow(5, pid: 15, start: 5, exe: "/other/tool", first: 2_100, generation: gen2),
    ]
    try db.writeMinutes([(samples: [], batch: batch)])
    let summary = try #require(db.executableGenerations(paths: [exe], root: false, since: 0, until: 3_000, limit: 50))
    #expect(summary.observations == 4)
    #expect(summary.withGeneration == 3)
    #expect(summary.distinctGenerations == 2)
    #expect(summary.distinctPaths == 1)
    let known = summary.items.filter { $0.generation != nil }
    #expect(known.map(\.count) == [2, 1])
    // The hash arrived with the second observation of the first generation and was kept.
    #expect(known.first?.generation?.cdhash == "aabb")
    #expect(known.last?.generation?.differences(from: try #require(known.first?.generation)) == ["inode", "size", "mtime", "cdhash"])
    #expect(summary.items.contains { $0.generation == nil && $0.count == 1 })

    let tree = try #require(db.executableGenerations(paths: ["/opt/homebrew/Cellar/tool"], root: true, since: 0, until: 3_000, limit: 50))
    #expect(tree.observations == 4)
    let lives = try #require(db.executableLives(paths: [exe], root: false, since: 0, until: 3_000, limit: 10))
    #expect(lives.rows.compactMap { $0["generation_id"] as? Int64 }.count == 3)

    // Pruning removes a generation once nothing refers to it.
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    try sql.exec("DELETE FROM proc WHERE pid IN (13, 15)")
    try sql.exec(Database.pruneGenerations)
    #expect(try sql.scalarInt("SELECT count(*) FROM exe_gen") == 1)
}

@Test func historyRootCoverageStartsWhenTheRootIsConfiguredAndResetsWhenDropped() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    try db.syncHistoryRoots(["/a", "/b"], now: 100)
    try db.syncHistoryRoots(["/a", "/c"], now: 200)
    #expect(db.historyRootStarts() == ["/a": 100, "/c": 200])
    try db.syncHistoryRoots(["/a", "/b"], now: 300)
    #expect(db.historyRootStarts() == ["/a": 100, "/b": 300])
}

@Test func aRootFirstRecordedAfterItsCollectionBeganStartsAtItsEarliestHistoryOnlyProcess() throws {
    // Before schema 15 there was no start record, but idle processes under a configured root were
    // already stored. A process with no minute row was stored only for the root; one with a minute
    // row may have been stored for its load alone, before the root was configured.
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    try db.writer.exec("""
        INSERT INTO workload (id, key, kind, rule, first_seen, last_seen) VALUES (1, 'svc:x', 'svc', 7, 0, 0);
        INSERT INTO text_value (id, value) VALUES (1, 'tool'), (2, '/r/tool/1/bin/tool'), (3, '/'), (4, '/rx/tool');
        INSERT INTO proc (id, pid, start_us, workload_id, uid, name_id, exe_id, cwd_id, first_seen)
          VALUES (1, 10, 1, 1, 501, 1, 2, 3, 50),
                 (2, 11, 2, 1, 501, 1, 2, 3, 80),
                 (3, 12, 3, 1, 501, 1, 4, 3, 20);
        INSERT INTO proc_1m (ts, proc_id, cpu_ms, reaped_ms, cpu_peak, mem_mb, read_kb, written_kb, gpu_ms, net_kb)
          VALUES (60, 1, 1000, 0, 1, 1, 0, 0, 0, 0);
        """)
    try db.syncHistoryRoots(["/r", "/rx/other", "/empty"], now: 500)
    // /r: process 1 had load of its own, so the earliest history-only process (80) is the start.
    // /rx/other does not cover /rx/tool, and /empty has nothing, so both start now.
    #expect(db.historyRootStarts() == ["/r": 80, "/rx/other": 500, "/empty": 500])
}

// MARK: Forecast and replay

private var utc: Calendar {
    var calendar = Calendar(identifier: .gregorian)
    calendar.timeZone = TimeZone(identifier: "UTC")!
    return calendar
}

private let day = 86_400.0
/// A Thursday, 12:00 UTC.
private let noon = 1_800_000_000.0 - 1_800_000_000.0.truncatingRemainder(dividingBy: day) + 12 * 3_600

/// A process alive 02:00 to 02:30 UTC every day for `days` days before `noon`, plus never otherwise.
private func nightly(days: Int, minute: Double = 0) -> [ObservedInterval] {
    (0...days).map { back in
        let start = noon - Double(back) * day - 10 * 3_600 + minute * 60
        return ObservedInterval(start: start, end: start + 1_800, endKnown: true)
    }
}

@Test func forecastMarksTheHabitualSlotBusyAndTheRestQuiet() {
    let origin = noon
    let grid = ExecutableForecast.grid(origin: origin, horizon: 24 * 3_600, slotSeconds: 3_600, calendar: utc)
    #expect(grid.count == 24)
    #expect(grid.first?.0 == origin)
    let slots = ExecutableForecast.classify(slots: grid, visible: nightly(days: 7), origin: origin,
                                            coverageStart: origin - 7 * day, aliveAtOrigin: false, nominal: [],
                                            calendar: utc)
    let night = slots.first { utc.component(.hour, from: Date(timeIntervalSince1970: $0.start)) == 2 }
    #expect(night?.cls == .busy)
    #expect(night?.busy == night?.covered)
    #expect(slots.filter { $0.cls == .quiet }.count == 23)
    let windows = ExecutableForecast.windows(slots)
    #expect(windows.count == 2) // 12:00-02:00 and 03:00-12:00 the next day
    #expect(windows.first?["minutes"] as? Int == 14 * 60)
}

@Test func nominalScheduleAndRunningProcessRemoveSlotsFromWindows() {
    let origin = noon
    let grid = ExecutableForecast.grid(origin: origin, horizon: 4 * 3_600, slotSeconds: 3_600, calendar: utc)
    let slots = ExecutableForecast.classify(slots: grid, visible: [], origin: origin, coverageStart: origin - 7 * day,
                                            aliveAtOrigin: true, nominal: [origin + 2 * 3_600 + 5 * 60], calendar: utc)
    #expect(slots[0].cls == .busy && slots[0].running)
    #expect(slots[2].scheduled && slots[2].cls == .quiet)
    let windows = ExecutableForecast.windows(slots)
    #expect(windows.map { $0["slots"] as? Int } == [1, 1]) // hours 1 and 3; hour 2 is scheduled
}

@Test func tooLittleHistoryIsUnknownNotQuiet() {
    let origin = noon
    let grid = ExecutableForecast.grid(origin: origin, horizon: 3_600, slotSeconds: 3_600, calendar: utc)
    let slots = ExecutableForecast.classify(slots: grid, visible: [], origin: origin,
                                            coverageStart: origin - 2 * day, aliveAtOrigin: false, nominal: [],
                                            calendar: utc)
    #expect(slots.first?.covered == 2)
    #expect(slots.first?.cls == .unknown)
}

@Test func replayScoresRegularUseAsSupportedAndIrregularUseAsWeak() throws {
    let regular = ExecutableForecast.replay(full: nightly(days: 7), now: noon, horizon: 24 * 3_600, slotSeconds: 3_600,
                                            coverageStart: noon - 7 * day, calendar: utc)
    #expect(regular.predictedQuiet >= ExecutableForecast.minReplayQuietSlots)
    #expect(regular.actuallyQuiet == regular.predictedQuiet)
    let json = ExecutableForecast.replayJSON(regular)
    #expect(json["assessment"] as? String == "supported")
    #expect((json["predicted_quiet"] as? [String: Any])?["hit_rate"] as? Double == 1.0)

    // The start drifts by an hour a day, so yesterday's quiet slot is today's busy one.
    let drifting = (0...7).map { back -> ObservedInterval in
        let start = noon - Double(back) * day - 10 * 3_600 + Double(back) * 3_600
        return ObservedInterval(start: start, end: start + 1_800, endKnown: true)
    }
    let weak = ExecutableForecast.replay(full: drifting, now: noon, horizon: 24 * 3_600, slotSeconds: 3_600,
                                         coverageStart: noon - 7 * day, calendar: utc)
    let weakJSON = ExecutableForecast.replayJSON(weak)
    #expect(weakJSON["assessment"] as? String == "weak")
    let hit = try #require((weakJSON["predicted_quiet"] as? [String: Any])?["hit_rate"] as? Double)
    #expect(hit < 1.0)
    #expect(weakJSON["schedule_replayed"] as? Bool == false)
}

@Test func replayWithoutEnoughHistoryReportsInsufficientEvidence() {
    let counts = ExecutableForecast.replay(full: [], now: noon, horizon: 3_600, slotSeconds: 3_600,
                                           coverageStart: noon - 1 * day, calendar: utc)
    let json = ExecutableForecast.replayJSON(counts)
    #expect(json["assessment"] as? String == "insufficient_evidence")
    #expect((json["predicted_quiet"] as? [String: Any])?["hit_rate"] is NSNull)
}

@Test func wilsonBoundIsConservativeForSmallSamples() throws {
    let small = try #require(ExecutableForecast.wilsonLower(5, 5))
    let large = try #require(ExecutableForecast.wilsonLower(100, 100))
    #expect(small < large)
    #expect(small < 0.8 && large > 0.95)
    #expect(ExecutableForecast.wilsonLower(0, 0) == nil)
}

@Test func captureFramesCarryFileGenerationsAndEarlierFramesStillDecode() throws {
    let generation = FileGeneration(dev: 1, ino: 2, size: 3, mtimeNs: 4, cdhash: "ab")
    var batch = FoldBatch(minute: 60)
    batch.procs = [procRow(1, pid: 1, start: 1, exe: "/a", first: 5, generation: generation),
                   procRow(2, pid: 2, start: 2, exe: "/b", first: 5, generation: nil)]
    let decoded = try FoldBatch(capture: batch.capturePayload())
    #expect(decoded.procs == batch.procs)

    // A frame written before generations ends where the version 1 rows end.
    var older = FoldBatch(minute: 60)
    older.procs = [procRow(1, pid: 1, start: 1, exe: "/a", first: 5, generation: nil)]
    let payload = older.capturePayload()
    let truncated = try FoldBatch(capture: Data(payload.dropLast(4)))
    #expect(truncated.procs == older.procs)
}
