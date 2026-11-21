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

    init(config: String = """
        {"scope":{"only":["owner:sampler-test"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
        """) throws {
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        do {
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

@Test func samplerWaitsForAFirstSuccessfulListing() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.kernel.listingFailed = true
    fixture.tick(0)

    fixture.kernel.listingFailed = false
    fixture.kernel.burn(fixture.pid, 8_000_000_000)
    fixture.tick(5)
    #expect(fixture.daemon.snapshot().tickAt == nil)

    fixture.kernel.burn(fixture.pid, 2_000_000_000)
    fixture.tick(10)
    let snapshot = fixture.daemon.snapshot()
    #expect(snapshot.tickAt == fixture.start + 10)
    #expect(snapshot.elapsed == 5)
    #expect(snapshot.processes.values.first?.usage.cpuNs == 2_000_000_000)
}

@Test func systemTotalsClipALongTickToTheRequestedWindow() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.tick(5)
    fixture.tick(80)

    let totals = fixture.daemon.systemTotals(since: fixture.start + 20)
    #expect(totals.seconds == 60)
}

@Test func workloadPeakKeepsAnEarlierFasterTick() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 10_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.tick(80)

    let totals = try #require(fixture.daemon.workloadTotals(since: fixture.start).first)
    #expect(totals.peakCPUCores == 2)
}

@Test func processSampleAPIUsesTheActualTickDuration() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.tick(75)

    let snapshot = fixture.daemon.snapshot()
    let process = try #require(snapshot.processes.values.first)
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let reply = api.reply(method: "GET",
                          target: "/v1/processes/\(process.id.key.text)/samples?from=\(fixture.start)",
                          now: fixture.start + 75)
    #expect(reply.status == 200)
    let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    let samples = try #require(body["samples"] as? [[String: Double]])
    #expect(samples.count == 1)
    #expect(samples.first?["cpu"] == 100 / Double(snapshot.ncpu))
}

@Test func workloadSeriesUsesActualDurationAndOpenStart() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.tick(80)

    let key = try #require(fixture.daemon.snapshot().processes.values.first?.workload)
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    for from in [fixture.start + 5, fixture.start + 5.25] {
        let reply = api.reply(method: "GET",
                              target: "/v1/workloads/\(key)/series?from=\(from)&to=\(fixture.start + 80)",
                              now: fixture.start + 80)
        #expect(reply.status == 200)
        let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let rows = try #require(body["rows"] as? [[Double]])
        #expect(rows.count == 1)
        #expect(rows.first?[0] == fixture.start + 80)
        #expect(rows.first?[1] == 1)
    }
}

@Test func overviewAcceptsItsMinimumWindow() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    #expect(api.reply(method: "GET", target: "/v1/overview?window=59").status == 400)
    #expect(api.reply(method: "GET", target: "/v1/overview?window=60").status == 200)
}

@Test func failedVolumeProbesDoNotCreateAFullDiskAlarm() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    for offset: UInt64 in [0, 5, 60] {
        fixture.tick(offset) { _ in nil }
    }
    #expect(fixture.daemon.detector.pressure.disk == .ok)
}

@Test func pressureAndOverviewReportDistinctDiskProjections() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let gib: UInt64 = 1 << 30
    let now = fixture.start
    let points = (0...12).map { index in
        SysPoint(ts: now - Double(12 - index) * 300, cpu: 0, mem: 0, memPressure: 1, swapBytes: 0,
                 diskFreeBytes: (index < 12 ? 400 : 300) * gib)
    }
    fixture.daemon.detector.seed(points)
    fixture.daemon.detector.fold(now: now, seconds: 60, batch: FoldBatch(minute: Int64(now))) { _, _, _ in [] }

    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let reply = api.reply(method: "GET", target: "/v1/overview", now: now)
    #expect(reply.status == 200)
    let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    let disk = try #require(body["disk"] as? [String: Any])
    let burst = try #require(disk["burst"] as? [String: Any])
    let hourEstimate = try #require(disk["hours_to_full"] as? Double)
    let burstEstimate = try #require(burst["hours_to_full"] as? Double)
    #expect(burstEstimate == 0.25)
    #expect(hourEstimate > burstEstimate)

    let pressure = api.reply(method: "GET", target: "/v1/pressure", now: now)
    let pressureBody = try #require(try JSONSerialization.jsonObject(with: pressure.body) as? [String: Any])
    let pressureDisk = try #require(pressureBody["disk"] as? [String: Any])
    let pressureBurst = try #require(pressureDisk["burst"] as? [String: Any])
    #expect(pressureBurst["fell_bytes"] as? Double == Double(100 * gib))
}

@Test func anOverrunCountsAsTheFullDurationForCPURules() throws {
    let fixture = try SamplerFixture(config: """
        {"scope":{"only":["svc:worker"]},"locations":{"enabled":false},"profiles":{"enabled":false},
         "rules":{"cpu_runaway":{"cores":0.9,"seconds":80}}}
        """)
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.tick(80)
    #expect(fixture.daemon.detector.openIncidents().contains { $0.rule == .cpuRunaway })
}

@Test func hourlyFailureKeepsTheMinuteCommitAndRetriesOnlyTheHour() async throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let sql = try SQLiteDB(path: fixture.daemon.options.databasePath)
    defer { sql.close() }
    try sql.exec("""
        CREATE TRIGGER reject_hour BEFORE INSERT ON sys_1h
        BEGIN SELECT RAISE(ABORT, 'injected hourly failure'); END;
        """)
    let disk = VolumeSpace(freeBytes: 50 << 30, totalBytes: 100 << 30, usedPercent: 50)
    for offset: UInt64 in [0, 5, 60, 3601] {
        fixture.tick(offset) { _ in disk }
    }
    let deadline = ContinuousClock.now + .seconds(10)
    while fixture.daemon.snapshot().foldError == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    let afterWrite = fixture.daemon.snapshot()
    try #require(afterWrite.foldError?.contains("injected hourly failure") == true)
    #expect(afterWrite.lastFoldAt != nil)
    #expect(afterWrite.lastFoldRows > 0)
    #expect(try sql.scalarInt("SELECT count(*) FROM sys_1m") == 2)
    #expect(try sql.scalarInt("SELECT count(*) FROM sys_1h") == 0)

    try sql.exec("DROP TRIGGER reject_hour")
    fixture.stop()
    #expect(try sql.scalarInt("SELECT count(*) FROM sys_1h") == 1)
}

@Test func processGraphUsesMeasuredOverrunIntervals() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.tick(80)

    let snapshot = fixture.daemon.snapshot()
    let process = try #require(snapshot.processes.values.first)
    let graph = fixture.daemon.processGraph(process.id, columns: 1, hourOnly: true)
    let cpu = try #require(graph["cpu"]?.last ?? nil)
    #expect(abs(cpu - 100 / Double(snapshot.ncpu)) < 1e-9)
}

@Test func processGraphUsesMeasuredGpuDuration() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    var reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 0, gpuDevice: 0,
                                gpuTimeByPid: [fixture.pid: 0], diskReadTime: 0, diskWriteTime: 0,
                                diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                netIface: "", linkMbps: 0, wifi: false)
    fixture.daemon.tick(reading: reading, now: fixture.start, source: fixture.kernel)
    reading.mono = 80_000_000_000
    reading.gpuTimeByPid[fixture.pid] = 40_000_000_000
    fixture.daemon.tick(reading: reading, now: fixture.start + 80, source: fixture.kernel)

    // The graph's right edge trails the latest tick by one nominal interval.
    let step = fixture.daemon.tickSeconds
    reading.mono += UInt64(step * 1e9)
    fixture.daemon.tick(reading: reading, now: fixture.start + 80 + step, source: fixture.kernel)

    let process = try #require(fixture.daemon.snapshot().processes.values.first)
    #expect(fixture.daemon.ring(process.id).last?.usage.gpuNs == 40_000_000_000)
    let graph = fixture.daemon.processGraph(process.id, columns: 1, hourOnly: true)
    #expect((graph["gpu"]?.last ?? nil) == 50)
}

@Test func aFailedCPUProbePreservesTheCounterBaseline() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    var reading = SystemReading(mono: 0, cpuBusy: 100, cpuTotal: 1_000,
                                gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                netIface: "", linkMbps: 0, wifi: false)
    let disk = VolumeSpace(freeBytes: 50 << 30, totalBytes: 100 << 30, usedPercent: 50)
    func tick(_ seconds: UInt64) {
        reading.mono = seconds * 1_000_000_000
        fixture.daemon.tick(reading: reading, now: fixture.start + Double(seconds), source: fixture.kernel) { _ in disk }
    }
    tick(0)
    reading.cpuBusy = 0
    reading.cpuTotal = 0
    reading.cpuMeasured = false
    fixture.kernel.burn(fixture.pid, 1_000_000_000)
    tick(5)
    #expect(fixture.daemon.snapshot().tick?.sample.cpu == 0)
    #expect(fixture.daemon.snapshot().processes.values.first?.usage.cpuNs == 1_000_000_000)

    reading.cpuBusy = 110
    reading.cpuTotal = 1_200
    reading.cpuMeasured = true
    tick(10)
    #expect(fixture.daemon.snapshot().tick?.sample.cpu == 5)
}

@Test func aNetworkInterfaceSwitchStartsANewTrafficBaseline() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    var reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 0,
                                gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 30_000, netTx: 40_000,
                                netIface: "en0", linkMbps: 1_000, wifi: false)
    let disk = VolumeSpace(freeBytes: 50 << 30, totalBytes: 100 << 30, usedPercent: 50)
    func tick(_ seconds: UInt64) -> SystemTick? {
        reading.mono = seconds * 1_000_000_000
        fixture.daemon.tick(reading: reading, now: fixture.start + Double(seconds), source: fixture.kernel) { _ in disk }
        return fixture.daemon.snapshot().tick
    }
    _ = tick(0)

    reading.netIface = "en1"
    reading.netRx = 8_000_000
    reading.netTx = 4_000_000
    let switched = try #require(tick(5))
    #expect(switched.interface == "en1")
    #expect(switched.sample.netBytes == 0)
    #expect(switched.netBytesPerSec == 0)

    reading.netRx += 100
    reading.netTx += 50
    let observed = try #require(tick(10))
    #expect(observed.sample.netBytes == 100)
    #expect(observed.netBytesPerSec == 20)
}

@Test func onlyOneSamplerCanOwnADataDirectory() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let options = fixture.daemon.options
    #expect(throws: POSIXError.self) {
        let second = try Daemon(options: options)
        second.stop()
    }
    fixture.stop()

    let successor = try Daemon(options: options)
    successor.stop()
}
