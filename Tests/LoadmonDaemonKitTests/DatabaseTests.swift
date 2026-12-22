// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

private func tempDatabase() throws -> (Database, URL) {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-db-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (try Database(path: root.appendingPathComponent("loadmon.sqlite").path), root)
}

private func sample(_ ts: Int64, cpu: Double = 10) -> SysSample {
    SysSample(ts: ts, cpu: cpu, gpu: 1, net: 2, diskIO: 3, mem: 40, memPressure: 1, swapBytes: 5,
              diskFreeBytes: 100, diskUsed: 50, netBytes: 7, diskBytes: 9)
}

@Test(arguments: [1, 3])
func retryingRolledBackFoldsDoesNotReuseUncommittedTextIDs(reusedIDs: Int) throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    try sql.exec("""
        CREATE TRIGGER reject_second_fold BEFORE INSERT ON sys_5s WHEN NEW.ts = 65
        BEGIN SELECT RAISE(ABORT, 'injected second fold failure'); END;
        """)
    let worker = ProcID(pid: 42, startUs: 1)
    var batch = FoldBatch(minute: 0)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:worker", kind: "svc", rule: 8, title: "worker", firstSeen: 5)]
    batch.procs = [ProcRow(id: 1, proc: worker, parentID: nil, workloadID: 1, uid: 501,
                           name: "worker", exe: "/bin/worker", cwd: "/fixture", firstSeen: 5)]
    let folds = [(samples: [sample(55)], batch: batch), (samples: [sample(65)], batch: FoldBatch(minute: 60))]
    #expect(throws: SQLiteError.self) { try db.writeMinutes(folds) }
    #expect(try sql.scalarInt("SELECT count(*) FROM text_value") == 0)
    for id in 1...reusedIDs {
        try sql.run("INSERT INTO text_value (id, value) VALUES (?, ?)", [.int(id), .text("unrelated-\(id)")])
    }
    try sql.exec("DROP TRIGGER reject_second_fold")
    try db.writeMinutes(folds)
    #expect(db.storedProc(worker)?.name == "worker")
    try sql.run("""
        SELECT exe.value, cwd.value
        FROM proc
        JOIN text_value AS exe ON exe.id = proc.exe_id
        JOIN text_value AS cwd ON cwd.id = proc.cwd_id
        WHERE proc.id = 1
        """) { row in
        #expect(row.text(0) == "/bin/worker")
        #expect(row.text(1) == "/fixture")
    }
}

@Test func aMinuteIsWrittenInOneTransactionAndRolledUp() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let minute: Int64 = 1_794_600_000
    let samples = (0..<12).map { sample(minute + Int64($0) * 5, cpu: Double($0)) }
    var batch = FoldBatch(minute: minute)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:cc", kind: "svc", rule: 8, title: "cc", firstSeen: minute)]
    batch.procs = [ProcRow(id: 1, proc: ProcID(pid: 10, startUs: 5), parentID: nil, workloadID: 1, uid: 501,
                           name: "cc", exe: "/usr/bin/cc", cwd: "/tmp", firstSeen: minute)]
    batch.minutes = [ProcMinuteRow(procID: 1, cpuMs: 1500, reapedMs: 200, cpuPeak: 900, memMB: 64,
                                   readKB: 1, writtenKB: 2048, gpuMs: 0, netKB: 0)]
    let rows = try db.writeMinute(samples: samples, batch: batch)
    #expect(rows == 12 + 1 + 1 + 1 + 1)
    let page = db.sysSamples(from: minute - 1, to: minute + 60, limit: 100)
    #expect(page.rows.count == 12)
    #expect(!page.truncated)
    let series = db.procSeries(dbID: 1, from: minute, to: minute + 60, hourly: false, limit: 10)
    #expect(series.first?.cpuMs == 1500)
    #expect(db.storedProc(ProcID(pid: 10, startUs: 5))?.name == "cc")

    // The hour after is complete, so the hourly fold rolls it up once, however often it runs.
    let later = minute / 3600 * 3600 + 7200
    try db.hourly(now: later)
    try db.hourly(now: later)
    let hourly = db.procSeries(dbID: 1, from: minute / 3600 * 3600, to: later, hourly: true, limit: 10)
    #expect(hourly.count == 1)
    #expect(hourly.first?.cpuMs == 1500)
}

@Test func retentionDropsOldRowsAndProcessRowsNothingRefersTo() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let old: Int64 = 1_700_000_000
    var batch = FoldBatch(minute: old)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:x", kind: "svc", rule: 8, title: "x", firstSeen: old)]
    batch.procs = [
        ProcRow(id: 1, proc: ProcID(pid: 1, startUs: 1), parentID: nil, workloadID: 1, uid: 0, name: "parent", exe: "", cwd: "", firstSeen: old),
        ProcRow(id: 2, proc: ProcID(pid: 2, startUs: 2), parentID: 1, workloadID: 1, uid: 0, name: "child", exe: "", cwd: "", firstSeen: old),
    ]
    batch.minutes = [ProcMinuteRow(procID: 2, cpuMs: 100, reapedMs: 0, cpuPeak: 1, memMB: 0, readKB: 0, writtenKB: 0, gpuMs: 0, netKB: 0)]
    batch.ended = [(1, old + 10), (2, old + 10)]
    try db.writeMinute(samples: [sample(old)], batch: batch)
    // A year later every series row is past retention, so both process rows go, parent first or not.
    try db.hourly(now: old + 365 * 86_400)
    #expect(db.storedProc(ProcID(pid: 1, startUs: 1)) == nil)
    #expect(db.storedProc(ProcID(pid: 2, startUs: 2)) == nil)
    #expect(db.sysSamples(from: 0, to: old + 100, limit: 10).rows.isEmpty)
}

@Test func reopeningKeepsOpenProcessRowsAndIdCounters() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-db-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("loadmon.sqlite").path
    do {
        let db = try Database(path: path)
        var batch = FoldBatch(minute: 60)
        batch.workloads = [WorkloadRow(id: 3, key: "svc:a", kind: "svc", rule: 8, title: "a", firstSeen: 60)]
        batch.procs = [ProcRow(id: 7, proc: ProcID(pid: 9, startUs: 99), parentID: nil, workloadID: 3, uid: 501,
                               name: "a", exe: "", cwd: "", firstSeen: 60)]
        try db.writeMinute(samples: [], batch: batch)
        db.close()
    }
    let db = try Database(path: path)
    defer { db.close() }
    let seed = try db.seed()
    #expect(seed.openProcs[ProcID(pid: 9, startUs: 99)] == 7)
    #expect(seed.nextProcID == 8)
    #expect(seed.workloads["svc:a"] == 3)
    #expect(seed.nextWorkloadID == 4)
}

@Test func healthKeepsItsFirstSevenFields() {
    let tick = SystemTick(sample: sample(1000), netBytesPerSec: 0, diskBytesPerSec: 0, linkMbps: 1000,
                          interface: "en0", diskDevice: "disk0", wifi: false)
    var snap = DaemonSnapshot(started: 900, installed: Date(timeIntervalSince1970: 0), tick: tick, tickAt: 1000,
                              elapsed: 5, ncpu: 16, processes: [:], loads: [], ranked: [], tree: [],
                              lastFoldAt: 990, lastFoldRows: 42, foldError: nil, detail: false)
    let line = DaemonAPI.healthLine(snap, schema: 1, now: 1002)
    let fields = line.split(separator: " ").map(String.init)
    #expect(fields.prefix(7) == ["ok", "cpu=10.0", "gpu=1.0", "net=2.0", "disk=3.0", "age=2s", "writer=user"])
    #expect(line.contains("rows=42"))
    #expect(line.hasSuffix("\n"))
    #expect(line.utf8.count < 512)
    // No database write for two write periods is a broken writer.
    snap.lastFoldAt = 1000 - 700
    #expect(DaemonAPI.healthLine(snap, schema: 1, now: 1002).hasPrefix("stale "))
}

@Test func graphBinsAverageThePointsInEachColumn() {
    let now = 10_000.0
    let points = (0..<100).map { GraphPoint(ts: now - Double($0) * 5, values: [Double($0), 0, 0, 0, 0, 0]) }.reversed()
    let columns = Daemon.bin(Array(points), now: now, columns: 320, series: 6)
    #expect(columns.count == 320)
    #expect(columns.last??.first != nil)
    // Older than seven days: nothing.
    #expect(columns.first! == nil)
}

/// No external drive is a missing measurement, not an idle drive: the empty set the probe returns
/// must come out nil, or every consumer shows an external disk at 0%.
@Test func externalDiskIOIsNilForNoDriveAndZeroForAnIdleOne() {
    #expect(Daemon.externalDiskIO(current: [:], previous: [:], wall: 5) == nil)
    #expect(Daemon.externalDiskIO(current: [:], previous: [1: 100], wall: 5) == nil)
    #expect(Daemon.externalDiskIO(current: nil, previous: [:], wall: 5) == nil)
    #expect(Daemon.externalDiskIO(current: [1: 100], previous: [1: 100], wall: 5) == 0)
    #expect(Daemon.externalDiskIO(current: [1: 100], previous: [:], wall: 5) == 0)
}

@Test func externalDiskHistorySurvivesRestartAndIgnoresLifetimeCounters() throws {
    let measured = Daemon.externalDiskIO(
        current: [1: 130, 2: 250, 3: 5_000, 4: 1],
        previous: [1: 100, 2: 200, 4: 8, 5: 1_000], wall: 200
    )
    #expect(measured == 40)
    let (db, root) = try tempDatabase()
    defer { try? FileManager.default.removeItem(at: root) }
    var current = sample(55)
    current.externalDiskIO = measured
    current.internalDiskUsed = 70
    current.externalDiskUsed = 100
    try db.writeMinute(samples: [sample(50), current], batch: FoldBatch(minute: 0))
    let path = db.path
    do {
        let sql = try SQLiteDB(path: path)
        defer { sql.close() }
        try sql.run("UPDATE sys_5s SET internal_disk_used = 100, external_disk_used = 100, storage_writable_space = 0 WHERE ts = 50")
    }
    db.close()
    let reopened = try Database(path: path)
    defer { reopened.close() }
    let history = reopened.recentSamples(since: 0).map {
        GraphPoint(ts: Double($0.ts), values: Daemon.graphValues($0, total: 0))
    }
    #expect(history.count == 2)
    #expect(history.first?.values.suffix(3).allSatisfy(\.isNaN) == true)
    #expect(history.last?.values.suffix(3) == [40, 70, 100])
    #expect(Daemon.bin(history, now: 60, columns: 1, series: GraphSeriesName.system.count).first??.suffix(3) == [40, 70, 100])
}

@Test func storageCapacityCountsSharedContainersOnceAndWeightsByCapacity() {
    let drive = { DriveOccupancy.APFS.Device(DeviceIdentifier: $0, CapacityReserve: nil) }
    let apfs = DriveOccupancy.APFS(Containers: [
        .init(CapacityCeiling: 1_000, CapacityFree: 100, PhysicalStores: [drive("internal")],
              Volumes: [drive("system"), drive("data")]),
        .init(CapacityCeiling: 4_000, CapacityFree: 0, PhysicalStores: [drive("external")],
              Volumes: [drive("storage"), drive("backup")]),
        .init(CapacityCeiling: 1_000, CapacityFree: 0, PhysicalStores: [drive("external")],
              Volumes: [drive("unmounted")]),
        .init(CapacityCeiling: 1_000, CapacityFree: 0, PhysicalStores: [drive("internal"), drive("external")],
              Volumes: [drive("mixed")]),
    ])
    let mounts = ["system", "data", "storage", "backup", "mixed"].map {
        DriveOccupancy.Mount(device: $0, isAPFS: true, totalBytes: 50, freeBytes: 20, availableBytes: 20)
    } + [.init(device: "usb", isAPFS: false, totalBytes: 1_000, freeBytes: 500, availableBytes: 500)]
    let occupancy = DriveOccupancy.summarize(apfs: apfs, mounts: mounts) { device in
        device == "internal" ? "Internal" : "External"
    }
    #expect(occupancy.internalPercent == 90)
    #expect(occupancy.externalPercent == 90)
}

@Test func externalVolumeIsTheFullestOneThatIsNotABackup() {
    let volume = { DriveOccupancy.APFS.Device(DeviceIdentifier: $0, CapacityReserve: nil) }
    let backup = DriveOccupancy.APFS.Device(DeviceIdentifier: "timemachine", CapacityReserve: nil, Roles: ["Backup"])
    let apfs = DriveOccupancy.APFS(Containers: [
        .init(CapacityCeiling: 1_000, CapacityFree: 10, PhysicalStores: [volume("internal")],
              Volumes: [volume("data")]),
        .init(CapacityCeiling: 4_000, CapacityFree: 0, PhysicalStores: [volume("external")],
              Volumes: [volume("storage"), backup]),
    ])
    func mount(_ device: String, available: UInt64, path: String, userVisible: Bool = true,
               isAPFS: Bool = true) -> DriveOccupancy.Mount {
        .init(device: device, isAPFS: isAPFS, totalBytes: 1_000, freeBytes: available, availableBytes: available,
              path: path, userVisible: userVisible)
    }
    let location = { (device: String) -> String? in
        device == "internal" ? "Internal" : device == "image" ? "File" : "External"
    }
    var mounts = [mount("data", available: 10, path: "/System/Volumes/Data"),
                  mount("storage", available: 80, path: "/Volumes/Storage"),
                  mount("timemachine", available: 20, path: "/Volumes/Time Machine"),
                  mount("image", available: 0, path: "/Volumes/Installer", isAPFS: false),
                  mount("readonly", available: 0, path: "/Volumes/Camera", userVisible: false, isAPFS: false)]
    #expect(DriveOccupancy.summarize(apfs: apfs, mounts: mounts, location: location).externalVolume
        == .init(name: "Storage", percent: 92))
    // A fuller stick takes over, whatever its file system.
    mounts.append(mount("stick", available: 50, path: "/Volumes/Stick", isAPFS: false))
    #expect(DriveOccupancy.summarize(apfs: apfs, mounts: mounts, location: location).externalVolume?.name == "Stick")
    // Only the backup volume left mounted: nothing to warn about.
    mounts.removeAll { $0.device == "storage" || $0.device == "stick" }
    let unmounted = DriveOccupancy.summarize(apfs: apfs, mounts: mounts, location: location)
    #expect(unmounted.externalVolume == nil)
    #expect(unmounted.externalPercent != nil)
}

@Test(arguments: [UInt64(0), 100])
func storageCountsUnusedReservationsWithoutDoubleCountingSharedSpace(shared: UInt64) {
    let apfs = DriveOccupancy.APFS(Containers: [
        .init(CapacityCeiling: 4_000, CapacityFree: shared,
              PhysicalStores: [.init(DeviceIdentifier: "external", CapacityReserve: nil)],
              Volumes: [
                .init(DeviceIdentifier: "storage", CapacityReserve: 1_000),
                .init(DeviceIdentifier: "backup", CapacityReserve: 2_000),
                .init(DeviceIdentifier: "unreserved", CapacityReserve: 0),
              ]),
    ])
    let mounts: [DriveOccupancy.Mount] = [
        .init(device: "storage", isAPFS: true, totalBytes: 1_000, freeBytes: 500 + shared, availableBytes: 500 + shared),
        .init(device: "backup", isAPFS: true, totalBytes: 2_000, freeBytes: 300 + shared, availableBytes: 300 + shared),
        .init(device: "unreserved", isAPFS: true, totalBytes: 1_000, freeBytes: shared, availableBytes: shared),
    ]
    let occupancy = DriveOccupancy.summarize(apfs: apfs, mounts: mounts) { _ in "External" }
    #expect(occupancy.externalPercent == (shared == 0 ? 80 : 77.5))
}

@Test func schemaSixKeepsIncidentsAndDropsTheNotifier() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-db-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("loadmon.sqlite").path
    // A schema-5 database with an escalated incident, a resolved one, and notifier events.
    do {
        let old = try SQLiteDB(path: path)
        try old.exec("PRAGMA journal_mode = WAL")
        try old.exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID")
        for step in Schema.steps.prefix(5) { try old.exec(step) }
        try old.exec("""
            INSERT INTO meta VALUES ('schema_version', '5');
            INSERT INTO incident (id, workload, rule, severity, state, prior_state, driver, opened, notified_at, evidence)
              VALUES (1, 'svc:a', 'cpu_runaway', 'warn', 'escalated', NULL, 'owner', 100, 100, '{"finding":"f","window":60}');
            INSERT INTO incident (id, workload, rule, severity, state, prior_state, driver, opened, notified_at, resolved, evidence)
              VALUES (2, 'svc:b', 'orphan', 'info', 'resolved', 'notified', 'agent', 200, 200, 300, '{"finding":"g","window":60}');
            INSERT INTO incident_event (incident_id, ts, kind, detail) VALUES
              (1, 100, 'opened', '{}'), (1, 100, 'owner', '{"dry_run":true}'), (1, 160, 'severity', '{}'),
              (2, 200, 'opened', '{}'), (2, 200, 'notify', '{}'), (2, 250, 'ack', '{}'), (2, 300, 'resolve', '{}');
            """)
        old.close()
    }
    let db = try Database(path: path)
    defer { db.close() }
    let stored = try db.loadIncidents()
    #expect(stored.open.map(\.id) == [1])
    #expect(stored.open.first?.state == .open)
    #expect(stored.open.first?.evidence.finding == "f")
    #expect(stored.lastResolved.map(\.id) == [2])
    #expect(stored.lastResolved.first?.resolved == 300)
    #expect(stored.nextID == 3)
    #expect(db.incidentEvents(1).map(\.kind) == [.opened, .severity])
    #expect(db.incidentEvents(2).map(\.kind) == [.opened, .resolve])
}

@Test func schemaFiveRebuildsProcWithAnAppendOrderedIndex() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-db-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("loadmon.sqlite").path
    // A schema-4 database with a parent and a child process, as the deployed daemon left it.
    do {
        let old = try SQLiteDB(path: path)
        try old.exec("PRAGMA journal_mode = WAL")
        try old.exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID")
        for step in Schema.steps.prefix(4) { try old.exec(step) }
        try old.exec("""
            INSERT INTO meta VALUES ('schema_version', '4');
            INSERT INTO text_value VALUES (1, 'a');
            INSERT INTO workload (id, key, kind, rule, title, first_seen, last_seen) VALUES (3, 'svc:a', 'svc', 8, 'a', 60, 70);
            INSERT INTO proc VALUES (7, 900, 99, NULL, 3, 501, 1, 1, 1, 60, NULL);
            INSERT INTO proc VALUES (8, 12, 100, 7, 3, 501, 1, 1, 1, 61, 70);
            """)
        old.close()
    }
    let db = try Database(path: path)
    defer { db.close() }
    #expect(db.storedProc(ProcID(pid: 900, startUs: 99)) != nil)
    #expect(db.storedProc(ProcID(pid: 12, startUs: 100)) != nil)
    let seed = try db.seed()
    #expect(seed.openProcs[ProcID(pid: 900, startUs: 99)] == 7 && seed.nextProcID == 9)
    let check = try SQLiteDB(path: path, readOnly: true)
    defer { check.close() }
    var sql = ""
    try check.run("SELECT sql FROM sqlite_master WHERE name = 'proc'") { row in sql = row.text(0) }
    #expect(sql.contains("UNIQUE (start_us, pid)"))
    var version = ""
    try check.run("SELECT value FROM meta WHERE key = 'schema_version'") { row in version = row.text(0) }
    #expect(version == String(Schema.version))
    var parent: Int64 = 0
    try check.run("SELECT parent_id FROM proc WHERE id = 8") { row in parent = row.int(0) }
    #expect(parent == 7)
}

@Test func schemaElevenMigratesExistingStorageAsUnknown() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-db-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("loadmon.sqlite").path
    let prior: Int64 = 50
    // A schema-11 database already has storage percentages, and no writable-space flag.
    do {
        let old = try SQLiteDB(path: path)
        try old.exec("PRAGMA journal_mode = WAL")
        try old.exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID")
        for step in Schema.steps.prefix(11) { try old.exec(step) }
        try old.exec("""
            INSERT INTO meta VALUES ('schema_version', '11');
            INSERT INTO sys_5s (ts, cpu, gpu, net, disk_io, mem, mem_pressure, swap_bytes, disk_free_bytes,
                                net_bytes, disk_bytes, swap_allocated_bytes, external_disk_io,
                                internal_disk_used, external_disk_used)
            VALUES (\(prior), 10, 1, 2, 3, 40, 1, 5, 100, 7, 9, 0, 4, 70, 80);
            """)
        old.close()
    }
    let db = try Database(path: path)
    defer { db.close() }
    #expect(db.schemaVersion == Schema.version)
    let priorRow = try #require(db.sysSamples(from: prior - 1, to: prior, limit: 10).rows.first)
    #expect(priorRow.internalDiskUsed == nil)
    #expect(priorRow.externalDiskUsed == nil)
    let check = try SQLiteDB(path: path, readOnly: true)
    defer { check.close() }
    #expect(try check.scalarInt("SELECT storage_writable_space FROM sys_5s WHERE ts = ?", [.int(prior)]) == 0)

    let minute: Int64 = 60
    var current = sample(minute + 5)
    current.internalDiskUsed = 11
    current.externalDiskUsed = 22
    _ = try db.writeMinute(samples: [current], batch: FoldBatch(minute: minute))
    let written = try #require(db.sysSamples(from: prior, to: minute + 5, limit: 10).rows.first)
    #expect(written.internalDiskUsed == 11)
    #expect(written.externalDiskUsed == 22)
    #expect(try check.scalarInt("SELECT storage_writable_space FROM sys_5s WHERE ts = ?", [.int(minute + 5)]) == 1)
}

@Test func swapAllocationIsStoredPerSampleAndUnknownStaysNull() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let minute: Int64 = 1_794_700_000
    var old = sample(minute)
    old.swapAllocatedBytes = nil
    var first = sample(minute + 5)
    first.swapAllocatedBytes = 1 << 30
    first.swapBytes = 200 << 20
    var later = sample(minute + 10)
    later.swapAllocatedBytes = 32 << 30
    _ = try db.writeMinute(samples: [old, first, later], batch: FoldBatch(minute: minute))
    let rows = db.sysSamples(from: minute - 1, to: minute + 60, limit: 10).rows
    #expect(rows.map(\.swapAllocatedBytes) == [nil, 1 << 30, 32 << 30])
    // The window's first sample carries its swap figures; a pre-schema-7 row says nil, not zero.
    #expect(db.windowStart(atOrAfter: minute)?.swapAllocatedBytes == nil)
    let start = db.windowStart(atOrAfter: minute + 1)
    #expect(start?.ts == minute + 5 && start?.swapAllocatedBytes == 1 << 30 && start?.swapUsedBytes == 200 << 20)
}

@Test func eachHourlyPruneScansOnlyOncePerSetNeverPerRow() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let check = try SQLiteDB(path: root.appendingPathComponent("loadmon.sqlite").path)
    defer { check.close() }
    // The prune runs with foreign keys off (schema step seventeen dropped the indexes their
    // checks needed). A scan is allowed only as the outer pass or as an uncorrelated list
    // subquery, which runs once; a correlated subquery must search an index, or it scans per
    // row, which once held every write for over 10 minutes (20 Nov).
    try check.exec("PRAGMA foreign_keys = OFF")
    for (sql, table) in [(Database.pruneEndedProcs, "proc"), (Database.clearPrunedParents, "proc"),
                         (Database.pruneTextValues, "text_value")] {
        var plan: [(id: Int, parent: Int, detail: String)] = []
        try check.run("EXPLAIN QUERY PLAN " + sql) { row in plan.append((Int(row.int(0)), Int(row.int(1)), row.text(3))) }
        let byID = Dictionary(plan.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        func underCorrelated(_ step: (id: Int, parent: Int, detail: String)) -> Bool {
            var cursor = byID[step.parent]
            while let node = cursor {
                if node.detail.hasPrefix("CORRELATED") { return true }
                cursor = node.parent == node.id ? nil : byID[node.parent]
            }
            return false
        }
        let details = plan.map(\.detail)
        #expect(details.first == "SCAN \(table)", "\(table): \(details)")
        #expect(!plan.contains { $0.detail.hasPrefix("SCAN") && underCorrelated($0) }, "\(table): \(details)")
    }
}

@Test func queryWindowsTruncateNegativeFractions() throws {
    let window = try #require(DaemonAPI.window(["from": "-3.9", "to": "-1.1"], now: 100))
    #expect(window.from == -3)
    #expect(window.to == -1)
}

@Test func queryWindowsRejectZeroWidthAfterTruncation() {
    #expect(DaemonAPI.window(["from": "1.2", "to": "1.9"], now: 100) == nil)
}

@Test func aRecentFailedWriteMakesHealthStale() {
    let tick = SystemTick(sample: sample(1000), netBytesPerSec: 0, diskBytesPerSec: 0, linkMbps: 1000,
                          interface: "en0", diskDevice: "disk0", wifi: false)
    let snapshot = DaemonSnapshot(started: 900, installed: nil, tick: tick, tickAt: 1000, elapsed: 5,
                                  ncpu: 8, processes: [:], loads: [], ranked: [], tree: [],
                                  lastFoldAt: 995, lastFoldRows: 12, foldError: "busy", detail: false)
    #expect(DaemonAPI.staleReason(snapshot, now: 1001) == "the last write failed: busy")
    #expect(DaemonAPI.healthLine(snapshot, schema: 8, now: 1001).hasPrefix("stale "))
}

@Test func systemSamplePaginationRespectsBothBoundsAndReportsMore() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    try db.writeMinute(samples: [sample(60), sample(65), sample(70), sample(75)], batch: FoldBatch(minute: 60))

    let first = db.sysSamples(from: 60, to: 70, limit: 1)
    #expect(first.rows.map(\.ts) == [65])
    #expect(first.truncated)
    let second = db.sysSamples(from: 65, to: 70, limit: 1)
    #expect(second.rows.map(\.ts) == [70])
    #expect(!second.truncated)
}

@Test func retentionKeepsAnEndedParentOfALiveProcess() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let hour: Int64 = 1_800_000_000
    let parent = ProcID(pid: 41, startUs: 1)
    let child = ProcID(pid: 42, startUs: 2)
    var batch = FoldBatch(minute: hour)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:x", kind: "svc", rule: 8, title: "x", firstSeen: hour)]
    batch.procs = [
        ProcRow(id: 1, proc: parent, parentID: nil, workloadID: 1, uid: 501,
                name: "parent", exe: "", cwd: "", firstSeen: hour),
        ProcRow(id: 2, proc: child, parentID: 1, workloadID: 1, uid: 501,
                name: "child", exe: "", cwd: "", firstSeen: hour),
    ]
    batch.ended = [(1, hour + 10)]
    try db.writeMinute(samples: [], batch: batch)

    try db.hourly(now: hour + 3600)
    #expect(db.storedProc(parent)?.ended == hour + 10)
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    #expect(try sql.scalarInt("SELECT parent_id FROM proc WHERE pid = 42") == 1)
}

@Test func retentionKeepsExactCutoffAndReferencedProcessRows() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let hour: Int64 = 1_800_000_000
    let worker = ProcID(pid: 42, startUs: 1)
    var batch = FoldBatch(minute: hour)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:x", kind: "svc", rule: 8, title: "x", firstSeen: hour)]
    batch.procs = [ProcRow(id: 1, proc: worker, parentID: nil, workloadID: 1, uid: 501,
                           name: "child", exe: "", cwd: "", firstSeen: hour)]
    batch.minutes = [ProcMinuteRow(procID: 1, cpuMs: 100, reapedMs: 0, cpuPeak: 1, memMB: 0,
                                   readKB: 0, writtenKB: 0, gpuMs: 0, netKB: 0)]
    batch.ended = [(1, hour + 10)]
    try db.writeMinute(samples: [sample(hour + 5)], batch: batch)

    let cutoff = hour + 8 * 86_400
    try db.hourly(now: cutoff)
    #expect(db.procSeries(dbID: 1, from: hour, to: hour + 60, hourly: false, limit: 10).map(\.ts) == [hour])
    try db.hourly(now: cutoff + 1)
    #expect(db.procSeries(dbID: 1, from: hour, to: hour + 60, hourly: false, limit: 10).isEmpty)
    #expect(db.procSeries(dbID: 1, from: hour, to: hour + 3600, hourly: true, limit: 10).map(\.ts) == [hour])
    #expect(db.storedProc(worker)?.dbID == 1)
}

@Test func thePruneClearsAPrunedParentAndDropsOnlyUnusedTextWithForeignKeysRestored() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    // 1: an old ended parent; 2: its child, still running; 3: an old ended process whose minute
    // row keeps it. Text 1–3 are used, 4 is not.
    try db.writer.exec("""
        INSERT INTO workload (id, key, kind, rule, first_seen, last_seen) VALUES (1, 'svc:x', 'svc', 8, 0, 0);
        INSERT INTO text_value (id, value) VALUES (1, 'name'), (2, '/bin/x'), (3, '/'), (4, 'unused');
        INSERT INTO proc (id, pid, start_us, parent_id, workload_id, uid, name_id, exe_id, cwd_id, first_seen, ended)
          VALUES (1, 10, 1, NULL, 1, 501, 1, 2, 3, 0, 10),
                 (2, 11, 2, 1, 1, 501, 1, 2, 3, 5, NULL),
                 (3, 12, 3, NULL, 1, 501, 1, 2, 3, 0, 10);
        INSERT INTO proc_1h (ts, proc_id, cpu_ms, reaped_ms, cpu_peak, mem_mb, read_kb, written_kb, gpu_ms, net_kb)
          VALUES (999992800, 3, 1, 0, 1, 0, 0, 0, 0, 0);
        """)
    try db.hourly(now: 1_000_000_000)
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    // The parent is kept while its child runs (the child-check), so nothing is cleared yet.
    #expect(try sql.scalarInt("SELECT count(*) FROM proc WHERE id = 1") == 1)
    try db.writer.exec("UPDATE proc SET ended = 20 WHERE id = 2")
    try db.hourly(now: 1_000_000_000)
    // Both ended processes without stored rows are gone; the one with an hour row stays.
    #expect(try sql.scalarInt("SELECT group_concat(id) FROM proc") == 3)
    #expect(try sql.scalarInt("SELECT count(*) FROM text_value WHERE id = 4") == 0)
    #expect(try sql.scalarInt("SELECT count(*) FROM text_value WHERE id IN (1, 2, 3)") == 3)
    #expect(try db.writer.scalarInt("PRAGMA foreign_keys") == 1)
}

@Test func aPrunedParentLeavesItsKeptChildWithoutADanglingParent() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    try db.writer.exec("""
        INSERT INTO workload (id, key, kind, rule, first_seen, last_seen) VALUES (1, 'svc:x', 'svc', 8, 0, 0);
        INSERT INTO text_value (id, value) VALUES (1, 'name'), (2, '/bin/x'), (3, '/');
        INSERT INTO proc (id, pid, start_us, parent_id, workload_id, uid, name_id, exe_id, cwd_id, first_seen, ended)
          VALUES (1, 10, 1, NULL, 1, 501, 1, 2, 3, 0, 10),
                 (2, 11, 2, 1, 1, 501, 1, 2, 3, 5, 10);
        INSERT INTO proc_1h (ts, proc_id, cpu_ms, reaped_ms, cpu_peak, mem_mb, read_kb, written_kb, gpu_ms, net_kb)
          VALUES (999992800, 2, 1, 0, 1, 0, 0, 0, 0, 0);
        """)
    try db.hourly(now: 1_000_000_000)
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    #expect(try sql.scalarInt("SELECT count(*) FROM proc WHERE id = 1") == 0)
    #expect(try sql.scalarInt("SELECT count(*) FROM proc WHERE id = 2 AND parent_id IS NULL") == 1)
    #expect(try sql.scalarInt("SELECT count(*) FROM pragma_foreign_key_check('proc')") == 0)
}

@Test func processHourSumsSeparateMinutesAndKeepsTheirPeak() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let hour: Int64 = 1_800_000_000
    let worker = ProcID(pid: 42, startUs: 1)
    var first = FoldBatch(minute: hour)
    first.workloads = [WorkloadRow(id: 1, key: "svc:x", kind: "svc", rule: 8, title: "x", firstSeen: hour)]
    first.procs = [ProcRow(id: 1, proc: worker, parentID: nil, workloadID: 1, uid: 501,
                           name: "child", exe: "", cwd: "", firstSeen: hour)]
    first.minutes = [ProcMinuteRow(procID: 1, cpuMs: 700, reapedMs: 200, cpuPeak: 500, memMB: 0,
                                   readKB: 0, writtenKB: 0, gpuMs: 0, netKB: 0)]
    var second = FoldBatch(minute: hour + 60)
    second.minutes = [ProcMinuteRow(procID: 1, cpuMs: 1100, reapedMs: 300, cpuPeak: 800, memMB: 0,
                                    readKB: 0, writtenKB: 0, gpuMs: 0, netKB: 0)]
    try db.writeMinutes([(samples: [sample(hour + 5)], batch: first), (samples: [], batch: second)])

    try db.hourly(now: hour + 3600)
    let rows = db.procSeries(dbID: 1, from: hour, to: hour + 3600, hourly: true, limit: 10)
    #expect(rows.count == 1)
    #expect(rows.first?.cpuMs == 1800)
    #expect(rows.first?.reapedMs == 500)
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    #expect(try sql.scalarInt("SELECT cpu_peak FROM proc_1h WHERE proc_id = 1") == 800)
}

@Test func restartingWithinAMinuteMergesBothLivesIntoTheHour() throws {
    let (first, root) = try tempDatabase()
    defer { try? FileManager.default.removeItem(at: root) }
    let hour: Int64 = 1_800_000_000
    let path = first.path
    func batch(cpuMs: Int64, peak: Int64, mem: Int64) -> FoldBatch {
        var result = FoldBatch(minute: hour)
        result.minutes = [ProcMinuteRow(procID: 1, cpuMs: cpuMs, reapedMs: 50, cpuPeak: peak, memMB: mem,
                                        readKB: 2, writtenKB: 3, gpuMs: 4, netKB: 5)]
        result.workloadMinutes = [WorkloadMinuteRow(workloadID: 1, cpuMs: cpuMs, cpuPeak: peak, memMB: mem,
                                                   readKB: 2, writtenKB: 3, gpuMs: 4, netKB: 5, procs: 1)]
        result.ruleMinutes = [RuleMinuteRow(rule: 8, cpuMs: cpuMs, writtenKB: 3, memMBSeconds: mem * 5)]
        return result
    }

    var start = batch(cpuMs: 700, peak: 900, mem: 64)
    start.workloads = [WorkloadRow(id: 1, key: "svc:x", kind: "svc", rule: 8, title: "x", firstSeen: hour)]
    start.procs = [ProcRow(id: 1, proc: ProcID(pid: 42, startUs: 1), parentID: nil, workloadID: 1,
                           uid: 501, name: "worker", exe: "", cwd: "", firstSeen: hour)]
    try first.writeMinute(samples: [sample(hour + 5, cpu: 10)], batch: start)
    first.close()

    let second = try Database(path: path)
    defer { second.close() }
    try second.writeMinute(samples: [sample(hour + 15, cpu: 20)], batch: batch(cpuMs: 1300, peak: 500, mem: 96))
    try second.hourly(now: hour + 3600)
    let sql = try SQLiteDB(path: path)
    defer { sql.close() }
    for table in ["proc_1m", "wl_1m", "proc_1h", "wl_1h"] {
        var metrics: [Int64]?
        try sql.run("SELECT cpu_ms, cpu_peak, mem_mb, written_kb FROM \(table)") { row in
            metrics = (0...3).map { row.int(Int32($0)) }
        }
        #expect(metrics == [2000, 900, 96, 6], "wrong rollup for \(table)")
    }
    #expect(try sql.scalarInt("SELECT cpu_ms FROM rule_1m WHERE rule = 8") == 2000)
    for table in ["sys_1m", "sys_1h"] {
        var metrics: [Double]?
        try sql.run("SELECT cpu_avg, cpu_max, net_bytes FROM \(table)") { row in
            metrics = (0...2).map { row.double(Int32($0)) }
        }
        #expect(metrics == [15, 20, 14], "wrong rollup for \(table)")
    }
}

@Test(arguments: [false, true])
func aLongShutdownPreservesUnfoldedProcessHoursWithinRetention(checkpointExists: Bool) throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let hour: Int64 = 1_800_000_000
    let worker = ProcID(pid: 42, startUs: 1)
    if checkpointExists {
        try db.hourly(now: hour)
    }
    var batch = FoldBatch(minute: hour + 60)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:x", kind: "svc", rule: 8, title: "x", firstSeen: hour)]
    batch.procs = [ProcRow(id: 1, proc: worker, parentID: nil, workloadID: 1, uid: 501,
                           name: "worker", exe: "", cwd: "", firstSeen: hour)]
    batch.minutes = [ProcMinuteRow(procID: 1, cpuMs: 1_000, reapedMs: 0, cpuPeak: 1, memMB: 0,
                                   readKB: 0, writtenKB: 0, gpuMs: 0, netKB: 0)]
    batch.ended = [(1, hour + 70)]
    // The volume probe can fail for every sample in a fold, leaving process rows alone.
    try db.writeMinute(samples: [], batch: batch)

    try db.hourly(now: hour + 70 * 86_400)
    #expect(db.procSeries(dbID: 1, from: hour, to: hour + 3600, hourly: false, limit: 10).isEmpty)
    #expect(db.procSeries(dbID: 1, from: hour, to: hour + 3600, hourly: true, limit: 10).map(\.cpuMs) == [1_000])
    #expect(db.storedProc(worker)?.dbID == 1)
}

@Test func samplesInTheSameSecondKeepBothTrafficDeltas() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    var first = sample(65, cpu: 10)
    first.netBytes = 10
    first.diskBytes = 14
    var second = sample(65, cpu: 20)
    second.netBytes = 25
    second.diskBytes = 19
    try db.writeMinute(samples: [first, second], batch: FoldBatch(minute: 60))

    let rows = db.sysSamples(from: 60, to: 65, limit: 2).rows
    #expect(rows.count == 1)
    #expect(rows.first?.netBytes == 35)
    #expect(rows.first?.diskBytes == 33)
    #expect(rows.first?.cpu == 20)
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    #expect(try sql.scalarInt("SELECT net_bytes FROM sys_1m WHERE ts = 60") == 35)
}

@Test func captureRejectsTornTailEvenWithAValidFrameAfterIt() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("capture").path
    let log = try CaptureLog(path: path, committed: 0)
    let point = sample(65)
    for _ in 0..<3 { _ = try log.append(point.capturePayload()) }

    let url = URL(fileURLWithPath: path)
    let complete = try Data(contentsOf: url)
    let frame = complete.count / 3
    for end in frame..<(2 * frame) {
        try complete.prefix(end).write(to: url)
        let reopened = try CaptureLog(path: path, committed: 0)
        #expect(reopened.records().map(\.sequence) == [1])
    }
    var torn = complete
    torn[frame + 30] ^= 0xff
    try torn.write(to: url)
    let reopened = try CaptureLog(path: path, committed: 0)
    #expect(reopened.records().map(\.sequence) == [1])
    #expect(try SysSample(capture: #require(reopened.records().first).payload) == point)
    #expect(try reopened.append(point.capturePayload()) == 2)
}

@Test func captureAdvancesSystemHistoryWhenWorkloadIndexFails() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    let sys = try CaptureLog(path: root.appendingPathComponent("system").path, committed: 0)
    let workloads = try CaptureLog(path: root.appendingPathComponent("workload").path, committed: 0)
    var batch = FoldBatch(minute: 60)
    batch.workloads = [WorkloadRow(id: 1, key: "job:fixture", kind: "job", rule: 9, title: "test", firstSeen: 60)]
    batch.ruleMinutes = [RuleMinuteRow(rule: 9, cpuMs: 70, writtenKB: 0, memMBSeconds: 0)]
    _ = try workloads.append(batch.capturePayload())
    _ = try sys.append(sample(65).capturePayload())
    try sql.exec("""
        CREATE TRIGGER reject_workload BEFORE INSERT ON workload
        BEGIN SELECT RAISE(ABORT, 'injected workload failure'); END;
        """)
    #expect(throws: SQLiteError.self) { try db.indexWorkloadCapture(workloads.records()) }
    #expect(db.meta("capture_workload") == nil)
    _ = try db.indexSystemCapture(sys.records())
    _ = try db.indexSystemCapture(sys.records())
    #expect(try sql.scalarInt("SELECT net_bytes FROM sys_5s WHERE ts = 65") == 7)
    try sql.exec("DROP TRIGGER reject_workload")
    _ = try db.indexWorkloadCapture(workloads.records())
    _ = try db.indexWorkloadCapture(workloads.records())
    #expect(try sql.scalarInt("SELECT cpu_ms FROM rule_1m WHERE rule = 9") == 70)
}

@Test func fiveSecondSpikeKeepsItsAreaAcrossMovingLogColumns() {
    let spikeEnd = 2_000.0
    let samples = (1...800).map { tick in
        let end = Double(tick) * 5
        return GraphPoint(ts: end, values: [end == spikeEnd ? 80 : 0], elapsed: 5)
    }
    let columns = TimeScale.columns
    for age in stride(from: 10, through: 300, by: 5) {
        let now = spikeEnd + Double(age)
        let curve = Daemon.bin(samples, now: now, columns: columns, series: 1)
        var area = 0.0
        for index in 0..<columns {
            let duration = TimeScale.age(fraction: Double(index) / Double(columns))
                - TimeScale.age(fraction: Double(index + 1) / Double(columns))
            area += (curve[index]?.first ?? 0) * duration
        }
        #expect(abs(area - 400) < 1e-7, "Spike area at age \(age) seconds")
    }
}

/// 🎯T59. A stored incident is one of three phases: open with `resolved` nil
/// (clear timer nil or set), or resolved with `resolved` set and `clear_since`
/// nil. The other five combinations can already sit in a user's database.
/// They stay on disk, they are not opened or reopened, and the legal rows
/// around them still load. `nextID` stays past the highest id, skipped rows
/// included, so a later incident does not reuse one.
@Test func anIllegalStoredIncidentIsLeftInPlaceAndIsNotOpenOrReopenable() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let evidence = Evidence(window: 60, finding: "load", numbers: ["cores": 2])
    #expect(Incident.legalPhase(state: .open, resolved: nil, clearSince: nil))
    #expect(Incident.legalPhase(state: .open, resolved: nil, clearSince: 140))
    #expect(Incident.legalPhase(state: .resolved, resolved: 400, clearSince: nil))
    #expect(!Incident.legalPhase(state: .open, resolved: 150, clearSince: nil))
    #expect(!Incident.legalPhase(state: .open, resolved: 150, clearSince: 160))
    #expect(!Incident.legalPhase(state: .resolved, resolved: nil, clearSince: nil))
    #expect(!Incident.legalPhase(state: .resolved, resolved: nil, clearSince: 160))
    #expect(!Incident.legalPhase(state: .resolved, resolved: 500, clearSince: 160))
    #expect(Incident(id: 4, workload: "svc:d", rule: .cpuRunaway, severity: .warn, state: .open,
                     opened: 100, resolved: 150, evidence: evidence) == nil)
    #expect(Incident(id: 6, workload: "svc:f", rule: .memory, severity: .info, state: .resolved,
                     opened: 100, evidence: evidence) == nil)

    let open = try #require(Incident(id: 1, workload: "svc:a", rule: .cpuRunaway, severity: .warn, opened: 100,
                                    evidence: evidence))
    let clearing = try #require(Incident(id: 2, workload: "svc:b", rule: .orphan, severity: .info, opened: 110,
                                        clearSince: 140, evidence: evidence))
    let resolved = try #require(Incident(id: 3, workload: "svc:c", rule: .memory, severity: .critical, state: .resolved,
                                        opened: 120, resolved: 400, evidence: evidence))
    let opened = IncidentEvent(incidentID: 1, ts: 100, kind: .opened, detail: ["severity": .string("warn")])
    let closed = IncidentEvent(incidentID: 3, ts: 400, kind: .resolve, detail: ["why": .string("cleared")])
    try db.saveIncidents([open, clearing, resolved], events: [opened, closed])

    let round = try db.loadIncidents()
    #expect(round.open.map(\.id).sorted() == [1, 2])
    #expect(round.open.first { $0.id == 1 }?.state == .open)
    #expect(round.open.first { $0.id == 1 }?.resolved == nil)
    #expect(round.open.first { $0.id == 1 }?.clearSince == nil)
    #expect(round.open.first { $0.id == 2 }?.clearSince == 140)
    #expect(round.lastResolved.map(\.id) == [3])
    #expect(round.lastResolved.first?.state == .resolved)
    #expect(round.lastResolved.first?.resolved == 400)
    #expect(round.lastResolved.first?.clearSince == nil)
    #expect(db.incidentEvents(1) == [opened])
    #expect(db.incidentEvents(3) == [closed])

    // The five illegal phases, written as rows rather than through `Incident.init`,
    // plus a legal open neighbour (id 9) and a newer illegal resolved row (id 8)
    // for the same pair as id 3.
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    let bad = #"{"window":60,"finding":"bad","numbers":{}}"#
    try sql.exec("""
        INSERT INTO incident (id, workload, rule, severity, state, opened, resolved, clear_since, evidence) VALUES
          (4, 'svc:d', 'cpu_runaway', 'warn', 'open', 100, 150, NULL, '\(bad)'),
          (5, 'svc:e', 'orphan', 'warn', 'open', 100, 150, 160, '\(bad)'),
          (6, 'svc:f', 'memory', 'info', 'resolved', 100, NULL, NULL, '\(bad)'),
          (7, 'svc:g', 'cpu_runaway', 'info', 'resolved', 100, NULL, 160, '\(bad)'),
          (8, 'svc:c', 'memory', 'critical', 'resolved', 120, 500, 160, '\(bad)'),
          (9, 'svc:h', 'orphan', 'warn', 'open', 200, NULL, NULL, '\(bad)');
        INSERT INTO incident_event (incident_id, ts, kind, detail) VALUES
          (4, 150, 'resolve', '{}'),
          (9, 200, 'opened', '{"severity":"warn"}');
        """)

    let stored = try db.loadIncidents()
    #expect(stored.open.map(\.id).sorted() == [1, 2, 9])
    #expect(stored.lastResolved.map(\.id) == [3])
    #expect(stored.nextID == 10)
    for illegal in [Int64(4), 5, 6, 7, 8] {
        #expect(db.storedIncident(illegal) == nil)
    }
    #expect(db.incidents(openOnly: false, workload: nil, limit: 20).map(\.id).sorted() == [1, 2, 3, 9])
    #expect(try sql.scalarInt("SELECT count(*) FROM incident") == 9)
    #expect(db.incidentEvents(1) == [opened])
    #expect(db.incidentEvents(9).map(\.kind) == [.opened])

    var book = IncidentBook(open: stored.open, lastResolved: stored.lastResolved, nextID: stored.nextID)
    let again = Finding(workload: "svc:c", rule: .memory, severity: .critical,
                        evidence: Evidence(window: 60, finding: "load", numbers: [:]))
    let step = book.step(now: 500, evaluation: Evaluation(system: SystemState(), findings: [again], clears: [], loaded: []),
                         live: ["svc:a", "svc:b", "svc:c", "svc:h"], rules: RuleConfig())
    #expect(step.events.map(\.kind) == [.reopened])
    #expect(book.incident(3)?.state == .open)
    #expect(book.incident(3)?.id == 3)
    #expect(book.incident(8) == nil)
}

/// 🎯T59. A skipped row is not silent: the ids that cannot load are listed so the daemon can log them.
@Test func storedIncidentRowsThatCannotLoadAreListed() throws {
    let (db, root) = try tempDatabase()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    #expect(db.unloadableIncidentIDs().isEmpty)
    let sql = try SQLiteDB(path: db.path)
    defer { sql.close() }
    let json = #"{"window":60,"finding":"x","numbers":{}}"#
    try sql.exec("""
        INSERT INTO incident (id, workload, rule, severity, state, opened, resolved, clear_since, evidence) VALUES
          (1, 'svc:a', 'cpu_runaway', 'warn', 'open', 100, NULL, NULL, '\(json)'),
          (2, 'svc:b', 'cpu_runaway', 'warn', 'open', 100, NULL, 140, '\(json)'),
          (3, 'svc:c', 'memory', 'info', 'resolved', 100, 400, NULL, '\(json)'),
          (4, 'svc:d', 'cpu_runaway', 'warn', 'open', 100, 150, NULL, '\(json)'),
          (5, 'svc:e', 'memory', 'info', 'resolved', 100, NULL, NULL, '\(json)'),
          (6, 'svc:f', 'no_such_rule', 'warn', 'open', 100, NULL, NULL, '\(json)');
        """)
    #expect(db.unloadableIncidentIDs() == [4, 5, 6])
}

@Test func executableScheduleParsesCronRestrictedDaysAndSteps() throws {
    let pattern = try #require(ExecutableSchedules.cronCalendar(["*/15", "3-5", "1", "*", "7"]))
    #expect(pattern.matches([30, 4, 1, 12, 3]))
    #expect(pattern.matches([0, 5, 8, 12, 0]))
    #expect(!pattern.matches([1, 5, 8, 12, 0]))
    #expect(!pattern.matches([0, 5, 8, 12, 2]))
    #expect(ExecutableSchedules.cronCalendar(["*/0", "*", "*", "*", "*"]) == nil)
    #expect(ExecutableSchedules.cronCalendar(["0", "3", "*", "*", "MON"]) == nil)
    #expect(ExecutableSchedules.launchdCalendar(["Hour": true]) == nil)
}
