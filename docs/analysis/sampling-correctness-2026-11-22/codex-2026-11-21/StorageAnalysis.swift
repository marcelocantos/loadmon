// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Testing
@testable import LoadmonDaemonKit

// These are counterexample witnesses, not product regression tests: a passing
// witness means the described discrepancy still exists at the audited revision.
private func storageFixture() throws -> (Database, URL) {
    let base = try #require(ProcessInfo.processInfo.environment["ANALYSIS_SCRATCH"])
    let root = URL(fileURLWithPath: base).appendingPathComponent("storage-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return (try Database(path: root.appendingPathComponent("loadmon.sqlite").path), root)
}

private let storageHour: Int64 = 1_800_000_000
private let daySeconds: Int64 = 86_400

private func storageSample(_ ts: Int64, cpu: Double = 10) -> SysSample {
    SysSample(ts: ts, cpu: cpu, gpu: cpu, net: cpu, diskIO: cpu, mem: cpu,
              memPressure: 1, swapBytes: 0, diskFreeBytes: 100, diskUsed: 50,
              netBytes: 100, diskBytes: 200)
}

private func storageBatch(_ minute: Int64, cpu: Int64, metadata: Bool = false) -> FoldBatch {
    var batch = FoldBatch(minute: minute)
    if metadata {
        batch.workloads = [WorkloadRow(id: 1, key: "svc:fixture", kind: "svc", rule: 8,
                                      title: "fixture", firstSeen: minute)]
        batch.procs = [ProcRow(id: 1, proc: ProcID(pid: 42, startUs: 1), parentID: nil,
                              workloadID: 1, uid: 501, name: "fixture", exe: "", cwd: "",
                              firstSeen: minute)]
    }
    batch.minutes = [ProcMinuteRow(procID: 1, cpuMs: cpu, reapedMs: 0, cpuPeak: 1000,
                                  memMB: 100, readKB: 1, writtenKB: 2, gpuMs: 3, netKB: 4)]
    batch.workloadMinutes = [WorkloadMinuteRow(workloadID: 1, cpuMs: cpu, cpuPeak: 1000,
                                              memMB: 100, readKB: 1, writtenKB: 2,
                                              gpuMs: 3, netKB: 4, procs: 1)]
    return batch
}

@Test func storageLateMinuteCannotRepairCommittedHour() throws {
    let (db, root) = try storageFixture()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    try db.writeMinute(samples: [storageSample(storageHour + 5)],
                       batch: storageBatch(storageHour, cpu: 1000, metadata: true))
    try db.hourly(now: storageHour + 3600)
    // After a backward clock correction, a new fold can target an hour already
    // sealed by the watermark. This uses the production write and fold methods.
    try db.writeMinute(samples: [storageSample(storageHour + 65)],
                       batch: storageBatch(storageHour + 60, cpu: 2000))
    try db.hourly(now: storageHour + 7200)
    let minutes = db.procSeries(dbID: 1, from: storageHour, to: storageHour + 3600,
                                hourly: false, limit: 100).reduce(0) { $0 + $1.cpuMs }
    let hours = db.procSeries(dbID: 1, from: storageHour, to: storageHour + 3600,
                              hourly: true, limit: 100).reduce(0) { $0 + $1.cpuMs }
    #expect(minutes == 3000)
    #expect(hours == 1000)
    let sql = try SQLiteDB(path: db.path, readOnly: true)
    defer { sql.close() }
    #expect(try sql.scalarInt("SELECT SUM(net_bytes) FROM sys_1m") == 200)
    #expect(try sql.scalarInt("SELECT SUM(net_bytes) FROM sys_1h") == 100)
    #expect(try sql.scalarInt("SELECT SUM(cpu_ms) FROM wl_1h") == 1000)
    print("STORAGE late-hour: minute CPU=3000ms, hour CPU=1000ms; minute net=200B, hour net=100B")
}

@Test(arguments: [70, 91])
func storageCatchupMustPreserveForeverHours(daysStopped: Int) throws {
    let (db, root) = try storageFixture()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    try db.hourly(now: storageHour)
    try db.writeMinute(samples: [storageSample(storageHour + 5)],
                       batch: storageBatch(storageHour, cpu: 1000, metadata: true))
    try db.hourly(now: storageHour + Int64(daysStopped) * daySeconds)
    let sql = try SQLiteDB(path: db.path, readOnly: true)
    defer { sql.close() }
    let systems = try sql.scalarInt("SELECT COUNT(*) FROM sys_1h")
    let workloads = try sql.scalarInt("SELECT COUNT(*) FROM wl_1h")
    #expect(try sql.scalarInt("SELECT COUNT(*) FROM sys_1m") == 0)
    #expect(try sql.scalarInt("SELECT COUNT(*) FROM wl_1m") == 0)
    if daysStopped == 70 {
        #expect(systems == 1 && workloads == 1)
    } else {
        #expect(systems == 0 && workloads == 0)
    }
    print("STORAGE catchup \(daysStopped)d: expected forever system/workload hours=1/1, actual=\(systems ?? -1)/\(workloads ?? -1)")
}

@Test func storageUnequalMinuteWeightsChangeHourMean() throws {
    let (db, root) = try storageFixture()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    // All thirteen readings represent five seconds. The missing remainder of
    // the second minute is unknown, not a whole minute at 100%.
    let quiet = (0..<12).map { storageSample(storageHour + Int64($0 * 5), cpu: 0) }
    let busy = storageSample(storageHour + 60, cpu: 100)
    try db.writeMinute(samples: quiet, batch: FoldBatch(minute: storageHour))
    try db.writeMinute(samples: [busy], batch: FoldBatch(minute: storageHour + 60))
    try db.hourly(now: storageHour + 3600)
    let sql = try SQLiteDB(path: db.path, readOnly: true)
    defer { sql.close() }
    var actual = -1.0
    try sql.run("SELECT cpu_avg FROM sys_1h") { actual = $0.double(0) }
    let reference = (quiet + [busy]).reduce(0) { $0 + $1.cpu } / Double(quiet.count + 1)
    #expect(actual == 50)
    #expect(abs(reference - 100.0 / 13) < 1e-12)
    print("STORAGE unequal-minute-weights: reference=\(reference)%, hour=\(actual)%")
}

@Test func storageDuplicateSecondLosesItsEarlierPeak() throws {
    let (db, root) = try storageFixture()
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    try db.writeMinute(samples: [storageSample(storageHour + 5, cpu: 100),
                                storageSample(storageHour + 5, cpu: 0)],
                       batch: FoldBatch(minute: storageHour))
    let sql = try SQLiteDB(path: db.path, readOnly: true)
    defer { sql.close() }
    var maximum = -1.0
    try sql.run("SELECT cpu_max FROM sys_1m") { maximum = $0.double(0) }
    #expect(maximum == 0)
    #expect(try sql.scalarInt("SELECT net_bytes FROM sys_1m") == 200)
    print("STORAGE duplicate-second: input CPU peak=100%, minute peak=\(maximum)%; byte sum retained=200B")
}

@Test func storageRestartAndRepeatedHourlyConserveQuantizedTotals() throws {
    let (first, root) = try storageFixture()
    defer { try? FileManager.default.removeItem(at: root) }
    let path = first.path
    try first.writeMinute(samples: [storageSample(storageHour + 5)],
                          batch: storageBatch(storageHour, cpu: 1000, metadata: true))
    first.close()
    let second = try Database(path: path)
    defer { second.close() }
    try second.writeMinute(samples: [storageSample(storageHour + 15)],
                           batch: storageBatch(storageHour, cpu: 2000))
    try second.hourly(now: storageHour + 3600)
    try second.hourly(now: storageHour + 3600)
    let sql = try SQLiteDB(path: path, readOnly: true)
    defer { sql.close() }
    for table in ["proc_1m", "proc_1h", "wl_1m", "wl_1h"] {
        #expect(try sql.scalarInt("SELECT SUM(cpu_ms) FROM \(table)") == 3000)
    }
    #expect(try sql.scalarInt("SELECT SUM(net_bytes) FROM sys_1h") == 200)
    print("STORAGE restart-control: all minute/hour CPU=3000ms; repeated hourly did not duplicate")
}
