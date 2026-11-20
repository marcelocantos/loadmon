// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

final class SamplerFixture {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-sampler-\(UUID().uuidString)")
    let daemon: Daemon
    let kernel = FakeKernel()
    let start: Double = 1_800_000_000
    let pid: Int32 = 42
    private var stopped = false

    init() throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
            let config = """
                {"scope":{"only":["owner:sampler-test"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
                """
            try config.write(to: root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
            daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
        } catch {
            try? FileManager.default.removeItem(at: root)
            throw error
        }
        kernel.spawn(pid, parent: 1, name: "worker")
    }

    func close() {
        stop()
        try? FileManager.default.removeItem(at: root)
    }

    func stop() {
        guard !stopped else { return }
        stopped = true
        daemon.stop()
    }

    func tick(_ offset: UInt64, readVolume: (String) -> VolumeSpace? = HostProbe.volume) {
        let reading = SystemReading(mono: offset * 1_000_000_000, cpuBusy: 0, cpuTotal: 0,
                                    gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                    diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                    netIface: "", linkMbps: 0, wifi: false)
        daemon.tick(reading: reading, now: start + Double(offset), source: kernel, readVolume: readVolume)
    }
}

@Test func samplerRecordsAnOverrunAtItsActualRate() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.tick(80)
    let late = fixture.daemon.snapshot()
    #expect(late.tickAt == fixture.start + 80)
    #expect(late.elapsed == 75)
    #expect(late.processes.values.first?.usage.cpuNs == 75_000_000_000)
    #expect(late.loads.first?.cpu == 100 / Double(late.ncpu))
    let process = try #require(late.processes.values.first)
    #expect(fixture.daemon.ring(process.id).last?.elapsed == 75)
    #expect(fixture.daemon.workloadRing(process.workload).last?.cpuCores == 1)
    #expect(fixture.daemon.workloadTotals(since: fixture.start).first?.peakCPUCores == 1)
    #expect(fixture.daemon.systemTotals(since: fixture.start).seconds == 80)

    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(85)
    let next = fixture.daemon.snapshot()
    #expect(next.elapsed == 5)
    #expect(next.processes.values.first?.usage.cpuNs == 5_000_000_000)
    #expect(next.loads.first?.cpu == 100 / Double(next.ncpu))
}

@Test func samplerPreservesLiveProcessesThroughAListingFailure() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(5)
    let live = fixture.daemon.snapshot()
    let process = try #require(live.processes.values.first)

    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.kernel.listingFailed = true
    fixture.tick(10)
    let failed = fixture.daemon.snapshot()
    #expect(failed.tickAt == live.tickAt)
    #expect(failed.processes[process.id] != nil)

    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.kernel.listingFailed = false
    fixture.tick(15)
    let recovered = fixture.daemon.snapshot()
    #expect(recovered.elapsed == 10)
    #expect(recovered.processes[process.id]?.usage.cpuNs == 10_000_000_000)

    fixture.kernel.exitAndReap(fixture.pid)
    fixture.tick(20)
    #expect(fixture.daemon.snapshot().processes.isEmpty)
}

@Test func samplerClassifiesAFullVolumeAndOmitsFailedReadings() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let full = VolumeSpace(freeBytes: 0, totalBytes: 128 << 30, usedPercent: 100)
    fixture.tick(0)
    fixture.tick(5) { _ in nil }
    fixture.tick(10) { _ in full }
    fixture.tick(60) { _ in nil }
    #expect(fixture.daemon.detector.pressure.disk == .critical)
    #expect(fixture.daemon.snapshot().level == .critical)
    #expect(fixture.daemon.snapshot().tickAt == fixture.start + 60)
    #expect(fixture.daemon.snapshot().tick?.sample.diskUsed == 100)
    fixture.stop()

    let db = try Database(path: fixture.daemon.options.databasePath)
    defer { db.close() }
    let samples = db.sysSamples(from: Int64(fixture.start), to: Int64(fixture.start + 60), limit: 10).rows
    #expect(samples.map(\.ts) == [Int64(fixture.start + 10)])
    #expect(samples.first?.diskFreeBytes == 0)
}

@Test(arguments: [false, true])
func samplerRetriesRolledBackFolds(atShutdown: Bool) async throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let path = fixture.daemon.options.databasePath
    let sql = try SQLiteDB(path: path)
    defer { sql.close() }
    let start = Int64(fixture.start)
    try sql.exec("""
        CREATE TRIGGER reject_fold BEFORE INSERT ON sys_5s WHEN NEW.ts = \(start + 5)
        BEGIN SELECT RAISE(ABORT, 'injected write failure'); END;
        """)
    fixture.tick(0)
    fixture.tick(5)
    let id = try #require(fixture.daemon.snapshot().processes.values.first?.id)
    for minute in 1...Defaults.foldsPerWrite {
        fixture.kernel.burn(fixture.pid, 1_000_000_000)
        fixture.tick(UInt64(Int64(minute) * Defaults.foldSeconds))
    }
    let deadline = ContinuousClock.now + .seconds(10)
    while fixture.daemon.snapshot().foldError == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    try #require(fixture.daemon.snapshot().foldError?.contains("injected write failure") == true)
    #expect(fixture.daemon.database.storedProc(id) == nil)
    try sql.exec("DROP TRIGGER reject_fold")

    let lastMinute = Defaults.foldsPerWrite * (atShutdown ? 1 : 2)
    for minute in (Defaults.foldsPerWrite + 1)...(lastMinute + (atShutdown ? 1 : 0)) {
        fixture.kernel.burn(fixture.pid, 1_000_000_000)
        fixture.tick(UInt64(Int64(minute) * Defaults.foldSeconds))
    }
    let db: Database
    if atShutdown {
        fixture.stop()
        db = try Database(path: path)
    } else {
        let deadline = ContinuousClock.now + .seconds(10)
        while fixture.daemon.snapshot().foldError != nil, ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(fixture.daemon.snapshot().foldError == nil)
        db = fixture.daemon.database
    }
    defer { if atShutdown { db.close() } }
    let end = start + Int64(lastMinute) * Defaults.foldSeconds
    #expect(db.sysSamples(from: start, to: end, limit: lastMinute * 2).rows.first?.ts == start + 5)
    let stored = try #require(db.storedProc(id))
    let series = db.procSeries(dbID: stored.dbID, from: start, to: end, hourly: false, limit: lastMinute + 1)
    #expect(series.map(\.ts) == (0..<lastMinute).map { start + Int64($0) * Defaults.foldSeconds })
    #expect(series.allSatisfy { $0.cpuMs == 1_000 })
}
