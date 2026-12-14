// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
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

    /// The time of the latest tick, and the pressure a reader sees then.
    private(set) var lastTick: Double = 1_800_000_000
    var pressure: SystemState { daemon.detector.pressure(at: lastTick) }

    func tick(_ offset: UInt64, readVolume: (String) -> VolumeSpace? = HostProbe.volume) {
        lastTick = start + Double(offset)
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
    #expect(fixture.pressure.disk == .critical)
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
func samplerRetriesWorkloadFoldsWhileSystemHistoryAdvances(atShutdown: Bool) async throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let path = fixture.daemon.options.databasePath
    let sql = try SQLiteDB(path: path)
    defer { sql.close() }
    let start = Int64(fixture.start)
    try sql.exec("""
        CREATE TRIGGER reject_fold BEFORE INSERT ON proc_1m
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
    let system = fixture.daemon.database.sysSamples(from: start, to: start + Defaults.foldSeconds, limit: 10)
    #expect(system.rows.first?.ts == start + 5)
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

@Test func rejectedWorkloadIndexKeepsDetectorLevelAndFreshGauges() async throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let sql = try SQLiteDB(path: fixture.daemon.options.databasePath)
    defer { sql.close() }
    try sql.exec("""
        CREATE TRIGGER reject_fold BEFORE INSERT ON proc_1m
        BEGIN SELECT RAISE(ABORT, 'injected write failure'); END;
        """)
    var reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 0, gpuDevice: 40, gpuTimeByPid: [:],
                                diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0,
                                diskDevice: "disk0", netRx: 0, netTx: 0, netIface: "en0", linkMbps: 1_000, wifi: false)
    let disk = VolumeSpace(freeBytes: 50 << 30, totalBytes: 100 << 30, usedPercent: 50)
    func tick(_ minute: Int) {
        let seconds = UInt64(minute) * UInt64(Defaults.foldSeconds)
        reading.mono = seconds * 1_000_000_000
        reading.cpuBusy = UInt32(minute * 25)
        reading.cpuTotal = UInt32(minute * 100)
        reading.gpuDevice = 40
        reading.diskReadTime = seconds * 1_000_000_000 / 5
        reading.netRx = seconds * 12_500_000
        fixture.kernel.burn(fixture.pid, minute == 0 ? 0 : 1_000_000_000)
        fixture.daemon.tick(reading: reading, now: fixture.start + Double(seconds), source: fixture.kernel) { _ in disk }
    }
    for minute in 0...Defaults.foldsPerWrite { tick(minute) }
    let deadline = ContinuousClock.now + .seconds(10)
    while fixture.daemon.snapshot().foldError == nil, ContinuousClock.now < deadline {
        try await Task.sleep(for: .milliseconds(20))
    }
    let snap = fixture.daemon.snapshot()
    let sample = try #require(snap.tick?.sample)
    // lastFoldAt is the real clock; the fixture's tick time is not. Judge the line at the write.
    let now = try #require(snap.lastFoldAt)
    let line = DaemonAPI.healthLine(snap, schema: fixture.daemon.database.schemaVersion, now: now)
    #expect(snap.foldError?.contains("injected write failure") == true)
    #expect(DaemonAPI.staleReason(snap, now: now)?.hasPrefix("the last write failed:") == true)
    #expect(line.hasPrefix("stale "))
    #expect(sample.cpu == 25)
    #expect(sample.gpu == 40)
    #expect(abs(sample.net - 10) < 0.05)
    #expect(abs(sample.diskIO - 20) < 0.05)
    #expect(line.contains(String(format: "cpu=%.1f gpu=%.1f net=%.1f disk=%.1f", sample.cpu, sample.gpu, sample.net, sample.diskIO)))
    #expect(snap.lastFoldRows > 0)
    #expect(line.contains("rows=\(snap.lastFoldRows)"))
    #expect(snap.level == fixture.pressure.level)
    #expect(["ok", "busy", "critical"].contains(snap.level.rawValue))
    #expect(line.contains("level=\(snap.level.rawValue)"))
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

@Test func workloadAndProcessWindowsClipAnOverrun() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.kernel.procs[fixture.pid]!.written = 75 << 20
    fixture.tick(80)

    let from = fixture.start + 20
    let workload = try #require(fixture.daemon.workloadTotals(since: from).first)
    let process = try #require(fixture.daemon.processTotals(workload: workload.view.ref.key, since: from).first)
    #expect(workload.cpuNs == 60_000_000_000)
    #expect(workload.writtenBytes == 60 << 20)
    #expect(process.cpuNs == 60_000_000_000)
    #expect(process.writtenBytes == 60 << 20)
    #expect(workload.peakCPUCores == 1)

    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    for path in ["/v1/workloads", "/v1/workloads/\(workload.view.ref.key)", "/v1/overview"] {
        let reply = api.reply(method: "GET", target: "\(path)?window=60", now: fixture.start + 80)
        let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let rows = (body["workloads"] as? [[String: Any]])
            ?? ((body["workloads"] as? [String: Any])?["by_cpu"] as? [[String: Any]]) ?? [body]
        #expect(rows.first?["cpu_cores"] as? Double == 1)
        #expect((rows.first?["written_bytes"] as? NSNumber)?.uint64Value == 60 << 20)
        if let processes = body["processes"] as? [[String: Any]] {
            #expect(processes.first?["cpu_cores"] as? Double == 1)
        }
    }
}

@Test(arguments: [false, true])
func minuteFoldsSplitTicksAcrossEveryBoundary(firstTickIsLate: Bool) throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    if !firstTickIsLate {
        fixture.kernel.burn(fixture.pid, 5_000_000_000)
        fixture.tick(5)
    }
    let duration: UInt64 = firstTickIsLate ? 195 : 190
    fixture.kernel.burn(fixture.pid, duration * 1_000_000_000)
    fixture.kernel.procs[fixture.pid]!.written = duration << 20
    fixture.tick(195)
    let live = try #require(fixture.daemon.snapshot().processes.values.first)
    let id = live.id
    let key = live.workload
    fixture.stop()
    let db = try Database(path: fixture.daemon.options.databasePath)
    defer { db.close() }
    let proc = try #require(db.storedProc(id))
    let from = Int64(fixture.start)
    let rows = db.procSeries(dbID: proc.dbID, from: from, to: from + 240, hourly: false, limit: 10)
    #expect(rows.map(\.ts) == [from, from + 60, from + 120, from + 180])
    #expect(rows.map(\.cpuMs) == [60_000, 60_000, 60_000, 15_000])
    let workload = db.workloadSeries(key: key, from: from, to: from + 240, hourly: false)
    #expect(workload.map(\.cpuMs) == [60_000, 60_000, 60_000, 15_000])
    let expectedWrites: [Int64] = [firstTickIsLate ? 60 : 55, 60, 60, 15].map { $0 * 1024 }
    #expect(workload.map(\.writtenKB) == expectedWrites)
}

@Test func workloadSeriesConservesUsageAtBothWindowEdges() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.kernel.procs[fixture.pid]!.written = 75 << 20
    fixture.tick(80)
    let key = try #require(fixture.daemon.snapshot().processes.values.first?.workload)
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    for (from, to) in [(20.0, 80.0), (20.25, 50.5), (5.0, 80.0)] {
        let reply = api.reply(method: "GET", target: "/v1/workloads/\(key)/series?from=\(fixture.start + from)&to=\(fixture.start + to)", now: fixture.start + 80)
        let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let rows = try #require(body["rows"] as? [[Double]])
        let step = try #require(body["step"] as? Double)
        #expect(abs(rows.reduce(0) { $0 + $1[1] * step } - (to - from)) < 1e-8)
        #expect(abs(rows.reduce(0) { $0 + $1[3] } - (to - from) * Double(1 << 20)) < 1)
        #expect(rows.allSatisfy { $0[0] > fixture.start + from && $0[0] <= fixture.start + to })
    }
}

@Test func incidentEvidenceClipsAtTheFoldBeingEvaluated() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.kernel.procs[fixture.pid]!.written = 75 << 20
    fixture.tick(80)
    let key = try #require(fixture.daemon.snapshot().processes.values.first?.workload)
    let evidence = try #require(fixture.daemon.heaviest(workload: key, by: .cpu, window: 60, now: fixture.start + 60).first)
    #expect(evidence.cpuCores == 1)
    #expect(evidence.writtenBytes == 55 << 20)
}

@Test func systemAndWorkloadsUseTheSameWindowSeconds() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    var reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 1,
                                gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                netIface: "", linkMbps: 0, wifi: false)
    fixture.daemon.tick(reading: reading, now: fixture.start, source: fixture.kernel)
    fixture.kernel.burn(fixture.pid, 60_000_000_000)
    reading.mono = 60_000_000_000
    reading.cpuBusy = 6_000
    reading.cpuTotal += 6_000 * UInt32(fixture.daemon.ncpu)
    fixture.daemon.tick(reading: reading, now: fixture.start + 60, source: fixture.kernel)
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    // The request trails the last tick; the missing twenty seconds must be treated
    // the same on both sides of system - measured, including overview's reuse.
    for (path, window) in [("/v1/workloads", 60.0), ("/v1/overview", 60.0),
                           ("/v1/workloads", 300.0), ("/v1/overview", 300.0)] {
        let reply = api.reply(method: "GET", target: "\(path)?window=\(window)", now: fixture.start + 80)
        let root = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let body = path == "/v1/overview" ? try #require(root["workloads"] as? [String: Any]) : root
        let system = try #require(body["system"] as? [String: Any])
        let unobserved = try #require(body["unobserved"] as? [String: Any])
        let systemCores = try #require(system["cpu_cores"] as? Double)
        let unobservedCores = try #require(unobserved["cpu_cores"] as? Double)
        let expected = min(60, window - 20) / window
        #expect(body["seconds"] as? Double == window)
        #expect(abs(systemCores - expected) < 1e-9)
        #expect(abs(unobservedCores) < 1e-9)
    }
}

@Test func systemMemoryStaysTheMeasuredLevelWhenTheWindowTrailsTheSample() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    var reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 1,
                                gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                netIface: "", linkMbps: 0, wifi: false)
    fixture.daemon.tick(reading: reading, now: fixture.start, source: fixture.kernel)
    reading.mono = 60_000_000_000
    reading.cpuBusy = 6_000
    reading.cpuTotal += 6_000 * UInt32(fixture.daemon.ncpu)
    fixture.daemon.tick(reading: reading, now: fixture.start + 60, source: fixture.kernel)
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    func memory(_ path: String, at: Double, window: Double) throws -> UInt64 {
        let reply = api.reply(method: "GET", target: "\(path)?window=\(window)", now: fixture.start + at)
        let root = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let body = path == "/v1/overview" ? try #require(root["workloads"] as? [String: Any]) : root
        let system = try #require(body["system"] as? [String: Any])
        return (system["mem_bytes"] as? NSNumber)?.uint64Value ?? 0
    }
    // The same sample, once filling the window and once trailed by twenty unsampled
    // seconds. Memory is a level, so the trail must not scale it down with the CPU rate.
    for path in ["/v1/workloads", "/v1/overview"] {
        let covered = try memory(path, at: 60, window: 60)
        let trailing = try memory(path, at: 80, window: 60)
        #expect(covered > 0)
        #expect(trailing == covered)
    }
}

@Test func aWindowKeepsItsWallSpanDuringStartupWithoutStoredMinutes() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let now = fixture.daemon.snapshot().started + 30
    let totals = api.totals(window: 300, now: now)
    #expect(totals.seconds == 300)
    #expect(totals.storedSeconds == 0)
}

@Test(arguments: [0, 1, 2])
func emptySystemWindowsReturnZeroMemoryAndRates(stage: Int) throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    // No tick, a baseline only, or a measured tick entirely before the window.
    if stage >= 1 { fixture.tick(0) }
    if stage >= 2 { fixture.tick(60) }
    let now = fixture.start + 120
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    for path in ["/v1/workloads", "/v1/overview"] {
        let reply = api.reply(method: "GET", target: "\(path)?window=60", now: now)
        #expect(reply.status == 200)
        let root = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let body = path == "/v1/overview" ? try #require(root["workloads"] as? [String: Any]) : root
        let system = try #require(body["system"] as? [String: Any])
        let unobserved = try #require(body["unobserved"] as? [String: Any])
        #expect(body["seconds"] as? Double == 60)
        #expect(try #require(system["mem_bytes"] as? NSNumber).uint64Value == 0)
        #expect(try #require(system["cpu_cores"] as? Double) == 0)
        #expect(try #require(unobserved["cpu_cores"] as? Double) == 0)
    }
}

@Test(arguments: [0.25, 60.0])
func memoryAndRateUnitsAgreeAcrossAPIConsumers(elapsed: Double) throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let processMemory: UInt64 = 128 << 20
    var reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 1,
                                gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                netIface: "", linkMbps: 0, wifi: false)
    fixture.daemon.tick(reading: reading, now: fixture.start, source: fixture.kernel)
    fixture.kernel.procs[fixture.pid]!.mem = processMemory
    fixture.kernel.burn(fixture.pid, UInt64(elapsed * 1e9))
    reading.mono = UInt64(elapsed * 1e9)
    reading.cpuBusy = 100
    reading.cpuTotal += 100 * UInt32(fixture.daemon.ncpu)
    var now = fixture.start + elapsed
    fixture.daemon.tick(reading: reading, now: now, source: fixture.kernel)
    let snapshot = fixture.daemon.snapshot()
    let tick = try #require(snapshot.tick)
    let process = try #require(snapshot.processes.values.first)
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    func object(_ target: String) throws -> [String: Any] {
        let reply = api.reply(method: "GET", target: target, now: now)
        #expect(reply.status == 200)
        return try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    }
    let window = 60.0
    let expectedCores = elapsed / window
    let levelBytes = tick.sample.mem / 100 * Double(ProcessInfo.processInfo.physicalMemory)
    // A sub-tick sample uses at least one tick's denominator; it cannot inflate a gauge.
    let expectedSystemMemory = levelBytes * min(1, elapsed / fixture.daemon.tickSeconds)
    for path in ["/v1/workloads", "/v1/overview"] {
        let root = try object("\(path)?window=\(window)")
        let body = path == "/v1/overview" ? try #require(root["workloads"] as? [String: Any]) : root
        let system = try #require(body["system"] as? [String: Any])
        let memory = try #require(system["mem_bytes"] as? NSNumber).doubleValue
        #expect(abs(memory - expectedSystemMemory) < 1)
        #expect(memory <= levelBytes)
        #expect(abs(try #require(system["cpu_cores"] as? Double) - expectedCores) < 1e-9)
        let rows = try #require(body[path == "/v1/overview" ? "by_cpu" : "workloads"] as? [[String: Any]])
        let row = try #require(rows.first)
        #expect(try #require(row["mem_bytes"] as? NSNumber).uint64Value == processMemory)
        #expect(abs(try #require(row["cpu_cores"] as? Double) - expectedCores) < 1e-9)
    }
    let detail = try object("/v1/workloads/\(process.workload)?window=\(window)")
    let rows = try #require(detail["processes"] as? [[String: Any]])
    for row in [detail, try #require(rows.first)] {
        #expect(try #require(row["mem_bytes"] as? NSNumber).uint64Value == processMemory)
        #expect(abs(try #require(row["cpu_cores"] as? Double) - expectedCores) < 1e-9)
    }
    let evidence = try #require(fixture.daemon.heaviest(workload: process.workload, by: .mem, window: window, now: now).first)
    #expect(evidence.memBytes == processMemory)
    #expect(abs(evidence.cpuCores - expectedCores) < 1e-9)

    // The app's status/graph and process routes use percent of the machine, not cores
    // or byte-seconds. Decode graph replies with the same client the app uses.
    let percentCPU = 100 / Double(snapshot.ncpu)
    let status = try object("/v1/ui/status")
    #expect(status["cpu"] as? Double == tick.sample.cpu)
    #expect(status["mem"] as? Double == tick.sample.mem)
    let live = try object("/v1/processes/\(process.id.key.text)")
    #expect(live["cpu"] as? Double == percentCPU)
    #expect(try #require(live["mem_bytes"] as? NSNumber).uint64Value == processMemory)
    let samples = try object("/v1/processes/\(process.id.key.text)/samples?from=\(fixture.start - 1)&to=\(now)")
    let sampleRows = try #require(samples["samples"] as? [[String: Any]])
    let sample = try #require(sampleRows.last)
    #expect(sample["cpu"] as? Double == percentCPU)
    #expect(try #require(sample["mem_bytes"] as? NSNumber).uint64Value == processMemory)
    // The graph ends five seconds before the latest tick. Advance one quiet tick
    // so the measured sample reaches that edge without changing its values.
    reading.mono += UInt64(fixture.daemon.tickSeconds * 1e9)
    now += fixture.daemon.tickSeconds
    fixture.daemon.tick(reading: reading, now: now, source: fixture.kernel)
    for focused in [false, true] {
        let graph = try object("/v1/graph?columns=48" + (focused ? "&process=\(process.id.key.text)&history=hour" : ""))
        let series = try #require(graph["series"] as? [String: Any])
        let bin = try #require(DaemonClient.bins(series, columns: 48).last { !$0.isEmpty })
        let expectedMemory = focused ? 100 * Double(processMemory) / Double(ProcessInfo.processInfo.physicalMemory) : tick.sample.mem
        #expect(abs(bin.cpu - percentCPU) < 1e-9)
        #expect(abs(bin.mem - expectedMemory) < 1e-9)
    }
}

@Test func startupWindowRatesUseTheRequestedWallSpan() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let started = fixture.daemon.snapshot().started
    let fold = Double(fixture.daemon.foldSeconds)
    let minuteEnd = (started / fold).rounded(.down) * fold + fold
    // Keep the measured tick inside one minute. Crossing the boundary would store
    // a fold before the query and make the numerator depend on the clock.
    let baseline: Double
    let measured: Double
    if minuteEnd - started >= 15 {
        baseline = started
        measured = started + 10
    } else {
        baseline = minuteEnd + 1
        measured = minuteEnd + 11
    }
    var reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 1,
                                gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                netIface: "", linkMbps: 0, wifi: false)
    fixture.daemon.tick(reading: reading, now: baseline, source: fixture.kernel)
    fixture.kernel.burn(fixture.pid, 10_000_000_000)
    reading.mono = 10_000_000_000
    fixture.daemon.tick(reading: reading, now: measured, source: fixture.kernel)
    let key = try #require(fixture.daemon.snapshot().processes.values.first?.workload)
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let window = 300.0
    let expected = 10 / window
    func cores(_ path: String) throws -> Double {
        let reply = api.reply(method: "GET", target: "\(path)?window=\(window)", now: measured)
        let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        let row: [String: Any]
        if let processes = body["processes"] as? [[String: Any]], let first = processes.first {
            row = first
        } else {
            let rows = try #require(body["workloads"] as? [[String: Any]])
            row = try #require(rows.first)
        }
        if let number = row["cpu_cores"] as? NSNumber { return number.doubleValue }
        if let number = row["cpu_cores"] as? Int { return Double(number) }
        return try #require(row["cpu_cores"] as? Double)
    }
    // Ten core-seconds inside a 300s request is 1/30 core on every route that
    // shares the wall span, including while this daemon has been up for far less.
    let listed = try cores("/v1/workloads")
    let detailed = try cores("/v1/workloads/\(key)")
    #expect(abs(listed - expected) < 1e-9)
    #expect(abs(detailed - expected) < 1e-9)
    let evidence = try #require(fixture.daemon.heaviest(workload: key, by: .cpu, window: window, now: measured).first)
    #expect(abs(evidence.cpuCores - expected) < 1e-9)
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
        #expect(rows.count == 15)
        #expect(rows.last?[0] == fixture.start + 80)
        #expect(abs(rows.reduce(0) { $0 + $1[1] * fixture.daemon.tickSeconds }
                    - (fixture.start + 80 - from)) < 1e-9)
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
    #expect(fixture.pressure.disk == .ok)
}

@Test func pressureAndOverviewReportDistinctDiskProjections() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let gib: UInt64 = 1 << 30
    let now = fixture.start
    // An hour at 400 GiB, then 100 GiB gone in the last five minutes, at the sampler's cadence.
    let points = stride(from: now - 3600, through: now, by: 5).map { ts in
        SysPoint(ts: ts, cpu: 0, mem: 0, memPressure: 1, swapBytes: 0,
                 diskFreeBytes: UInt64((400 - max(ts - (now - 300), 0) / 300 * 100) * Double(gib)))
    }
    fixture.daemon.detector.seed(points)
    fixture.daemon.detector.fold(now: now, seconds: 60, batch: FoldBatch(minute: Int64(now))) { _, _, _ in [] }

    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let reply = api.reply(method: "GET", target: "/v1/overview", now: now)
    #expect(reply.status == 200)
    let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    let disk = try #require(body["disk"] as? [String: Any])
    let burst = try #require(disk["burst"] as? [String: Any])
    let burstEstimate = try #require(burst["hours_to_full"] as? Double)
    #expect(abs(burstEstimate - 0.25) < 1e-6)
    // The hour's line, as fitted now, projects hours; a fall of five minutes is not sustained
    // evidence of a fill, so the published hour estimate (the one Sentinel reads) says nothing.
    let rawRate = try #require(disk["raw_fill_bytes_per_hour"] as? Double)
    #expect(Double(300 * gib) / rawRate > burstEstimate)
    #expect(disk["hours_to_full"] is NSNull)
    #expect(disk["fill_bytes_per_hour"] as? Double ?? 0 <= 0)

    let pressure = api.reply(method: "GET", target: "/v1/pressure", now: now)
    let pressureBody = try #require(try JSONSerialization.jsonObject(with: pressure.body) as? [String: Any])
    let pressureDisk = try #require(pressureBody["disk"] as? [String: Any])
    let pressureBurst = try #require(pressureDisk["burst"] as? [String: Any])
    #expect(pressureBurst["fell_bytes"] as? Double == Double(100 * gib))
}

@Test func anOverrunCountsAsTheFullDurationForCPURules() throws {
    let fixture = try SamplerFixture(config: """
        {"scope":{"only":["svc:worker"]},"locations":{"enabled":false},"profiles":{"enabled":false},
         "rules":{"cpu_runaway":{"cores":0.9,"seconds":120}}}
        """)
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 75_000_000_000)
    fixture.tick(80)
    // Only the first sixty seconds have closed; the remaining twenty still
    // belong to the open minute. The rule sees them when that minute closes.
    #expect(!fixture.daemon.detector.openIncidents().contains { $0.rule == .cpuRunaway })
    fixture.kernel.burn(fixture.pid, 40_000_000_000)
    fixture.tick(120)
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
    let start = Int64(fixture.start)
    #expect(try sql.scalarInt("SELECT count(*) FROM sys_1m WHERE ts < ?", [.int(start + 3600)]) == 2)
    #expect(try sql.scalarInt("SELECT count(*) FROM sys_1m WHERE ts = ?", [.int(start + 3600)]) == 1)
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

@Test func culpritsRanksWorkloadsWithTheirHeaviestProcesses() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let quiet: Int32 = 43
    fixture.kernel.spawn(quiet, parent: 1, name: "idler")
    fixture.tick(0)
    fixture.tick(5)
    fixture.kernel.burn(fixture.pid, 55_000_000_000)
    fixture.kernel.procs[fixture.pid]!.written = 55 << 20
    fixture.tick(60)

    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let reply = api.reply(method: "GET", target: "/v1/culprits?window=60&limit=1", now: fixture.start + 60)
    #expect(reply.status == 200)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let report = try decoder.decode(CulpritReport.self, from: reply.body)
    #expect(report.machine.seconds == 60)
    #expect(report.machine.ncpu == fixture.daemon.ncpu)
    #expect(report.workloadsTotal == 2)
    // `limit=1` keeps the heavier of the two.
    #expect(report.workloads.count == 1)
    let top = try #require(report.workloads.first)
    #expect(top.load.key == "svc:worker")
    #expect(top.load.kind == "svc")
    // 55 s of CPU over the 60 s window.
    #expect(abs(top.load.cores - 55.0 / 60) < 1e-9)
    #expect(top.load.writtenBytes == Double(55 << 20))
    #expect(abs(top.cpuShare - top.load.cores / Double(fixture.daemon.ncpu)) < 1e-9)
    let process = try #require(top.processes.first)
    #expect(process.pid == Int(fixture.pid))
    #expect(process.name == "worker")
    #expect(process.live)
    #expect(abs(process.cores - top.load.cores) < 1e-9)

    // Windows beyond the in-memory hour are refused, as is a bad limit.
    #expect(api.reply(method: "GET", target: "/v1/culprits?window=7200", now: fixture.start + 60).status == 400)
    #expect(api.reply(method: "GET", target: "/v1/culprits?limit=0", now: fixture.start + 60).status == 400)
}

@Test func culpritsAtASampleUseThatTick() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let other: Int32 = 43
    fixture.kernel.spawn(other, parent: 1, name: "helper")
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 4_000_000_000)
    fixture.tick(5)
    fixture.kernel.burn(other, 5_000_000_000)
    fixture.tick(10)

    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let now = fixture.start + 10
    func report(_ target: String) throws -> CulpritReport {
        let reply = api.reply(method: "GET", target: target, now: now)
        #expect(reply.status == 200)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(CulpritReport.self, from: reply.body)
    }
    let early = try report("/v1/culprits?at=\(Int(fixture.start + 5))&limit=1")
    #expect(early.machine.seconds == 5)
    #expect(early.machine.loadAverage == nil)
    #expect(early.workloads.first?.load.key == "svc:worker")
    #expect(abs((early.workloads.first?.load.cores ?? -1) - 4.0 / 5) < 1e-6)
    let process = try #require(early.workloads.first?.processes.first)
    #expect(process.pid == Int(fixture.pid))

    // +7 is closer to the sample at +5 than to the one at +10.
    let between = try report("/v1/culprits?at=\(Int(fixture.start + 7))&limit=1")
    #expect(between.workloads.first?.load.key == "svc:worker")

    let late = try report("/v1/culprits?at=\(Int(fixture.start + 10))&limit=1")
    #expect(late.workloads.first?.load.key == "svc:helper")
    #expect(abs((late.workloads.first?.load.cores ?? -1) - 1) < 1e-6)

    #expect(api.reply(method: "GET", target: "/v1/culprits?at=nope", now: now).status == 400)
    // Nothing is stored for that minute, and it is not a sample in the rings.
    #expect(api.reply(method: "GET", target: "/v1/culprits?at=\(Int(fixture.start - 4000))", now: now).status == 404)
}

/// 🎯T65: a hover on the 7-day graph lists culprits from the stored minute rows once the rings have let go.
@Test func culpritsAtAnOlderMomentComeFromTheStoredMinute() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.kernel.burn(fixture.pid, 30_000_000_000)
    fixture.kernel.procs[fixture.pid]!.written = 30 << 20
    fixture.tick(30)
    fixture.kernel.burn(fixture.pid, 6_000_000_000)
    fixture.tick(60)
    fixture.tick(65)

    func decode(_ reply: APIReply) throws -> CulpritReport {
        #expect(reply.status == 200)
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try decoder.decode(CulpritReport.self, from: reply.body)
    }

    // Inside the rings: the nearest five-second sample, as before.
    let live = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let ring = try decode(live.reply(method: "GET", target: "/v1/culprits?at=\(Int(fixture.start + 30))&limit=1",
                                      now: fixture.start + 65))
    #expect(ring.resolution == CulpritReport.ringResolution)
    #expect(ring.machine.seconds == 30)

    // Stopping writes the folded minute; a daemon opened later has only rows for it.
    fixture.stop()
    // The first daemon's writer lease can take a moment to free (EAGAIN), so wait for it briefly.
    var successor: Daemon?
    for _ in 0..<100 where successor == nil {
        successor = try? Daemon(options: fixture.daemon.options)
        if successor == nil { Thread.sleep(forTimeInterval: 0.02) }
    }
    let reopened = try #require(successor)
    defer { reopened.stop() }
    let api = DaemonAPI(daemon: reopened, disk: { nil })
    let day = 86_400.0
    let now = fixture.start + 3 * day

    // Three days on, a moment inside that minute is answered from its stored rows.
    let stored = try decode(api.reply(method: "GET", target: "/v1/culprits?at=\(Int(fixture.start + 41))&limit=5", now: now))
    #expect(stored.resolution == CulpritReport.minuteResolution)
    #expect(stored.machine.seconds == 60)
    let top = try #require(stored.workloads.first)
    #expect(top.load.key == "svc:worker")
    #expect(top.load.kind == "svc")
    // 36 s of CPU over the minute.
    #expect(abs(top.load.cores - 36.0 / 60) < 1e-6)
    let process = try #require(top.processes.first)
    #expect(process.pid == Int(fixture.pid))
    #expect(process.name == "worker")
    #expect(!process.live)
    #expect(abs(process.cores - top.load.cores) < 1e-6)

    // A minute nothing was stored for has no rows.
    let empty = api.reply(method: "GET", target: "/v1/culprits?at=\(Int(fixture.start + 2 * 3600))", now: now)
    #expect(empty.status == 404)
    #expect(String(decoding: empty.body, as: UTF8.self).contains("no stored rows"))

    // Past the 7 days the graph shows, even where rows exist, there is nothing to answer from.
    let late = api.reply(method: "GET", target: "/v1/culprits?at=\(Int(fixture.start + 41))",
                         now: fixture.start + 8 * day)
    #expect(late.status == 404)
}

/// The disk forecast through the daemon's own sampler and detector (🎯T76): ticks every five
/// seconds while awake, none while asleep, free space from `freeGiB`.
@Test func theDetectorJudgesDiskFillOnObservedTime() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let total: UInt64 = 1000 << 30
    func volume(_ gib: Double) -> (String) -> VolumeSpace? {
        { _ in VolumeSpace(freeBytes: UInt64(gib * Double(1 << 30)), totalBytes: total, usedPercent: 0) }
    }
    // Half an hour quiet at 300 GiB, asleep an hour, then 200 GiB an hour from waking.
    for offset in stride(from: UInt64(0), through: 1800, by: 5) { fixture.tick(offset, readVolume: volume(300)) }
    let wake: UInt64 = 1800 + 3600
    func filling(_ offset: UInt64) -> Double { 300 - Double(offset - wake) / 3600 * 200 }
    for offset in stride(from: wake, through: wake + 600, by: 5) { fixture.tick(offset, readVolume: volume(filling(offset))) }
    #expect(fixture.pressure.disk == .ok, "ten minutes is not the fast window")
    for offset in stride(from: wake + 605, through: wake + 900, by: 5) { fixture.tick(offset, readVolume: volume(filling(offset))) }
    let woke = fixture.pressure
    #expect(woke.disk == .critical)
    #expect((woke.hoursToFull ?? 99) < 3)
    // The probe fails for ten minutes while the sampler runs on: the forecast is stale and goes.
    for offset in stride(from: wake + 905, through: wake + 1500, by: 5) { fixture.tick(offset) { _ in nil } }
    // The fold's critical is held as `low`, the probe is reported stale beside it.
    let stale = fixture.pressure
    #expect(stale.fillBytesPerHour == nil)
    #expect(stale.disk == .low)
    #expect(stale.diskProbe == .stale)
}

@Test func theDetectorDoesNotCallAFallThatStoppedCritical() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let total: UInt64 = 1000 << 30
    // 100 GiB free for five minutes, 25 GiB gone in two, then thirteen flat minutes.
    for offset in stride(from: UInt64(0), through: 1200, by: 5) {
        let gib = 100 - min(max(Double(offset) - 300, 0), 120) / 120 * 25
        fixture.tick(offset) { _ in VolumeSpace(freeBytes: UInt64(gib * Double(1 << 30)), totalBytes: total, usedPercent: 0) }
        #expect(fixture.pressure.disk != .critical, "at +\(offset) s")
    }
}

/// A disk probe that stops answering is reported as `stale`, not `ok`, wherever disk pressure is
/// reported, never pages as a critical disk, and clears when readings return (🎯T76).
@Test func aStaleDiskProbeIsReportedAndClearsWhenReadingsReturn() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let total: UInt64 = 1000 << 30
    func volume(_ gib: Double) -> (String) -> VolumeSpace? {
        { _ in VolumeSpace(freeBytes: UInt64(gib * Double(1 << 30)), totalBytes: total, usedPercent: 0) }
    }
    func pressure(_ offset: UInt64) throws -> [String: Any] {
        let reply = api.reply(method: "GET", target: "/v1/pressure", now: fixture.start + Double(offset))
        return try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    }
    func overviewDisk(_ offset: UInt64) throws -> [String: Any] {
        let reply = api.reply(method: "GET", target: "/v1/overview", now: fixture.start + Double(offset))
        let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
        return try #require(body["disk"] as? [String: Any])
    }

    // Fifteen minutes from 300 GiB at 200 GiB an hour: a forecast-only critical.
    for offset in stride(from: UInt64(0), through: 900, by: 5) {
        fixture.tick(offset, readVolume: volume(300 - Double(offset) / 3600 * 200))
    }
    var body = try pressure(900)
    var disk = try #require(body["disk"] as? [String: Any])
    #expect(disk["state"] as? String == "critical")
    #expect(disk["probe"] as? String == "fresh")
    #expect(body["level"] as? String == "critical")

    // The probe stops answering. Within `diskGapSeconds` nothing changes.
    for offset in stride(from: UInt64(905), through: 1020, by: 5) { fixture.tick(offset) { _ in nil } }
    disk = try #require(try pressure(1020)["disk"] as? [String: Any])
    #expect(disk["probe"] as? String == "fresh")
    #expect(disk["state"] as? String == "critical")

    // Past it: no forecast, so no critical; the fold's critical is held as `low` (the same
    // `low` the fold reports), and the stale probe is said beside it, in the advice and the
    // overview.
    for offset in stride(from: UInt64(1025), through: 1500, by: 5) { fixture.tick(offset) { _ in nil } }
    body = try pressure(1500)
    disk = try #require(body["disk"] as? [String: Any])
    #expect(disk["state"] as? String == "low")
    #expect(disk["probe"] as? String == "stale")
    #expect((disk["reading_age_seconds"] as? Double ?? 0) >= 600)
    #expect(disk["fill_bytes_per_hour"] is NSNull)
    #expect(body["level"] as? String != "critical")
    #expect((body["advice"] as? String ?? "").contains("disk probe has not answered"))
    #expect(fixture.pressure.disk != .critical)
    let overview = try overviewDisk(1500)
    #expect(overview["state"] as? String == "low")
    #expect(overview["probe"] as? String == "stale")

    // Readings return, flat: the probe is fresh again and the note goes; the hold runs its course.
    for offset in stride(from: UInt64(1505), through: 1560, by: 5) { fixture.tick(offset, readVolume: volume(250)) }
    body = try pressure(1560)
    disk = try #require(body["disk"] as? [String: Any])
    #expect(disk["probe"] as? String == "fresh")
    #expect(disk["state"] as? String == "low")
    #expect(!(body["advice"] as? String ?? "").contains("disk probe"))
    // Thirty minutes of flat readings later the hold is released: `ok` means ok.
    for offset in stride(from: UInt64(1565), through: 1560 + 1860, by: 5) { fixture.tick(offset, readVolume: volume(250)) }
    disk = try #require(try pressure(1560 + 1860)["disk"] as? [String: Any])
    #expect(disk["probe"] as? String == "fresh")
    #expect(disk["state"] as? String == "ok")
}

/// A probe that never answered goes stale too, once that has lasted `diskGapSeconds`.
@Test func aDiskProbeThatNeverAnsweredGoesStale() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    for offset in stride(from: UInt64(0), through: 60, by: 5) { fixture.tick(offset) { _ in nil } }
    #expect(fixture.pressure.diskProbe == .none)
    #expect(fixture.pressure.diskReport == "ok")
    for offset in stride(from: UInt64(65), through: 300, by: 5) { fixture.tick(offset) { _ in nil } }
    #expect(fixture.pressure.diskProbe == .stale)
    #expect(fixture.pressure.diskReport == "stale")
    #expect(fixture.pressure.disk == .ok, "stale does not raise the level")
}

/// A flat disk whose probe stops answering reads `stale`, never `ok`, and comes back `ok`.
@Test func aFlatDiskWithAFailedProbeReadsStale() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let space = VolumeSpace(freeBytes: 300 << 30, totalBytes: 1000 << 30, usedPercent: 0)
    for offset in stride(from: UInt64(0), through: 900, by: 5) { fixture.tick(offset) { _ in space } }
    #expect(fixture.pressure.diskReport == "ok")
    for offset in stride(from: UInt64(905), through: 1200, by: 5) { fixture.tick(offset) { _ in nil } }
    #expect(fixture.pressure.diskReport == "stale")
    #expect(fixture.pressure.disk == .ok)
    fixture.tick(1205) { _ in space }
    #expect(fixture.pressure.diskProbe == .fresh)
    #expect(fixture.pressure.diskReport == "ok")
}

// MARK: Review of 39721ae (🎯T76), through Daemon.tick and the API.

private func space(_ gib: Double) -> (String) -> VolumeSpace? {
    { _ in VolumeSpace(freeBytes: UInt64(gib * Double(1 << 30)), totalBytes: 1000 << 30, usedPercent: 0) }
}

private func pressureDisk(_ fixture: SamplerFixture, at offset: Double) throws -> [String: Any] {
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let reply = api.reply(method: "GET", target: "/v1/pressure", now: fixture.start + offset)
    let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    return try #require(body["disk"] as? [String: Any])
}

@Test func reviewAStalledSamplerIsNotFresh() throws {
    // Fifteen minutes at 200 GiB an hour, then the sampler stops. 39721ae still reported
    // `fresh`, age 0 and 200 GiB/h ten minutes later.
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    for offset in stride(from: UInt64(0), through: 900, by: 5) {
        fixture.tick(offset, readVolume: space(300 - Double(offset) / 3600 * 200))
    }
    #expect(try pressureDisk(fixture, at: 900)["state"] as? String == "critical")
    let later = try pressureDisk(fixture, at: 1500)
    #expect(later["probe"] as? String == "stale")
    #expect((later["reading_age_seconds"] as? Double ?? 0) >= 599)
    #expect(later["fill_bytes_per_hour"] is NSNull)
    #expect(later["state"] as? String != "critical")
}

@Test func reviewAnEstablishedLowSurvivesSleep() throws {
    // Two hours filling at 22 GiB an hour (low), asleep three hours, then ten more minutes of
    // the fill. 39721ae trimmed history by wall clock and lost the forecast.
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    var watched = 0.0
    for offset in stride(from: UInt64(0), through: 7200, by: 5) {
        fixture.tick(offset, readVolume: space(400 - watched / 3600 * 22))
        watched += 5
    }
    #expect(try pressureDisk(fixture, at: 7200)["state"] as? String == "low")
    let wake: UInt64 = 7200 + 3 * 3600
    for offset in stride(from: wake, through: wake + 600, by: 5) {
        fixture.tick(offset, readVolume: space(400 - watched / 3600 * 22))
        watched += 5
    }
    let disk = try pressureDisk(fixture, at: Double(wake + 600))
    #expect(disk["state"] as? String == "low")
    #expect(abs((disk["fill_bytes_per_hour"] as? Double ?? 0) - 22 * Double(1 << 30)) < 2 * Double(1 << 30))
}

@Test func reviewAStaleFloorSurvivesEviction() throws {
    // 20 GiB free (under the critical floor), then the probe fails for longer than history is
    // kept (7,320 s) while sampling goes on. 39721ae evicted the reading and called the disk ok.
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let failed: UInt64 = 300 + 7320 + 120
    for offset in stride(from: UInt64(0), through: 300, by: 5) { fixture.tick(offset, readVolume: space(20)) }
    for offset in stride(from: UInt64(305), through: failed, by: 5) { fixture.tick(offset) { _ in nil } }
    let disk = try pressureDisk(fixture, at: Double(failed))
    #expect(disk["state"] as? String == "critical")
    #expect(disk["probe"] as? String == "stale")
}
