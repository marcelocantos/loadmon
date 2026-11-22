// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0
// Analysis-only probes. Copied into an isolated package by run_sampling_analysis.py.
import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

private final class APIKernel: ProcessSource {
    var cpu: UInt64 = 0
    var written: UInt64 = 0
    var memory: UInt64 = 64 << 20
    let proc = KernelProc(pid: 42, ppid: 1, uid: 501, startUs: 1_000_000, kname: "api-probe")
    func list() -> [KernelProc]? { [proc] }
    func usage(_ pid: Int32) -> ProcUsage? {
        ProcUsage(ownNs: cpu, childNs: 0, footprint: memory, readBytes: 0, writtenBytes: written)
    }
    func facts(_ proc: KernelProc) -> ProcFacts { ProcFacts(exe: "/fake/api-probe") }
    func cwd(_ pid: Int32) -> String? { nil }
}

private func apiRoot() throws -> URL {
    let root = URL(fileURLWithPath: try #require(ProcessInfo.processInfo.environment["ANALYSIS_SCRATCH"]))
        .appendingPathComponent("api-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    try """
        {"scope":{"only":["owner:excluded"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
        """.write(to: root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
    return root
}

private func apiDaemon(_ root: URL) throws -> Daemon {
    try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
}

private func apiTick(_ daemon: Daemon, _ kernel: APIKernel, now: Double, mono: UInt64) {
    let elapsed = mono / 1_000_000_000
    let reading = SystemReading(mono: mono, cpuBusy: UInt32(elapsed), cpuTotal: UInt32(elapsed) * UInt32(daemon.ncpu),
        gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
        diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
        netIface: "", linkMbps: 0, wifi: false)
    daemon.tick(reading: reading, now: now, source: kernel,
                readVolume: { _ in VolumeSpace(freeBytes: 200 << 30, totalBytes: 400 << 30, usedPercent: 50) })
}

private func apiJSON(_ daemon: Daemon, _ target: String, now: Double) throws -> [String: Any] {
    let reply = DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: target, now: now)
    #expect(reply.status == 200)
    return try #require(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
}

@Test func apiLongTickIncludesCPUOutsideRequestedWindow() throws {
    let root = try apiRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let daemon = try apiDaemon(root)
    defer { daemon.stop() }
    let kernel = APIKernel()
    let start = daemon.snapshot().started
    apiTick(daemon, kernel, now: start, mono: 0)
    kernel.cpu = 5_000_000_000
    kernel.written = 5 << 20
    apiTick(daemon, kernel, now: start + 5, mono: 5_000_000_000)
    kernel.cpu = 80_000_000_000
    kernel.written = 80 << 20
    apiTick(daemon, kernel, now: start + 80, mono: 80_000_000_000)
    let reply = try apiJSON(daemon, "/v1/workloads?window=60", now: start + 80)
    let rows = try #require(reply["workloads"] as? [[String: Any]])
    let row = try #require(rows.first)
    let actual = try #require(row["cpu_cores"] as? Double)
    let written = try #require(row["written_bytes"] as? UInt64)
    let system = try #require(reply["system"] as? [String: Any])
    #expect(actual == 1.25)
    #expect(written == 75 << 20)
    #expect(abs((system["cpu_cores"] as? Double ?? 0) - 1) < 0.000001)
    print("ANALYSIS api-window-clipping actual_cores=\(actual) expected_cores=1 actual_written=\(written) expected_written=\(60 << 20) system_cores=1")
    let series = try apiJSON(daemon, "/v1/workloads/svc:api-probe/series?from=\(start)&to=\(start + 80)", now: start + 80)
    let points = try #require(series["rows"] as? [[Any]])
    let step = try #require(series["step"] as? Double)
    let integrated = points.reduce(0.0) { $0 + (($1[1] as? Double) ?? 0) * step }
    #expect(integrated == 10)
    print("ANALYSIS api-series-duration advertised_step=\(step) integrated_core_seconds=\(integrated) measured_core_seconds=80")
}

@Test func apiRestartSeriesDropsCommittedRecentHistory() throws {
    let root = try apiRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let minute = Int64(Date().timeIntervalSince1970) / 60 * 60 - 120
    let db = try Database(path: root.appendingPathComponent("loadmon.sqlite").path)
    var batch = FoldBatch(minute: minute)
    batch.workloads = [WorkloadRow(id: 1, key: "svc:api-probe", kind: "svc", rule: 8, title: "probe", firstSeen: minute)]
    batch.workloadMinutes = [WorkloadMinuteRow(workloadID: 1, cpuMs: 60_000, cpuPeak: 1000, memMB: 64,
        readKB: 0, writtenKB: 60 * 1024, gpuMs: 0, netKB: 0, procs: 1)]
    try db.writeMinute(samples: [], batch: batch)
    db.close()
    let daemon = try apiDaemon(root)
    defer { daemon.stop() }
    let now = daemon.snapshot().started
    let totals = try apiJSON(daemon, "/v1/workloads?window=600", now: now)
    let rows = try #require(totals["workloads"] as? [[String: Any]])
    #expect(rows.count == 1)
    #expect(rows.first?["written_bytes"] as? UInt64 == 60 << 20)
    let series = try apiJSON(daemon, "/v1/workloads/svc:api-probe/series?from=\(minute)&to=\(Int64(now))", now: now)
    #expect((series["rows"] as? [[Any]])?.isEmpty == true)
    #expect(series["step"] as? Int == 5)
    print("ANALYSIS api-restart-series stored_minutes=1 list_written=\(60 << 20) series_rows=0 expected_series_rows=1")
}

@Test func apiIdleProcessLosesMemoryWhenItsSparseRingExpires() throws {
    let root = try apiRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let daemon = try apiDaemon(root)
    defer { daemon.stop() }
    let kernel = APIKernel()
    let start = daemon.snapshot().started
    apiTick(daemon, kernel, now: start, mono: 0)
    // Memory never changes, so no new sparse process points are appended.
    for second in stride(from: 5, through: 3605, by: 5) {
        apiTick(daemon, kernel, now: start + Double(second), mono: UInt64(second) * 1_000_000_000)
    }
    let reply = try apiJSON(daemon, "/v1/workloads/svc:api-probe?window=60", now: start + 3605)
    #expect(reply["mem_bytes"] as? UInt64 == 64 << 20)
    #expect(reply["live_processes"] as? Int == 1)
    #expect(reply["processes_total"] as? Int == 0)
    print("ANALYSIS api-idle-memory workload_mem=\(64 << 20) live_processes=1 processes_total=0 expected_processes_total=1")
}

@Test func apiHealthRowsRestartsAtZeroWithoutLosingStoredRows() throws {
    let root = try apiRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let first = try apiDaemon(root)
    let kernel = APIKernel()
    let start = first.snapshot().started
    apiTick(first, kernel, now: start, mono: 0)
    kernel.cpu = 5_000_000_000
    apiTick(first, kernel, now: start + 5, mono: 5_000_000_000)
    first.stop()
    let rowsWritten = first.snapshot().lastFoldRows
    #expect(rowsWritten > 0)
    let restarted = try apiDaemon(root)
    defer { restarted.stop() }
    let now = restarted.snapshot().started
    apiTick(restarted, kernel, now: now, mono: 0)
    apiTick(restarted, kernel, now: now + 5, mono: 5_000_000_000)
    let reply = DaemonAPI(daemon: restarted, disk: { nil }).reply(method: "GET", target: "/health", now: now + 5)
    let line = String(decoding: reply.body, as: UTF8.self)
    #expect(line.contains(" rows=0 "))
    let count = restarted.database.sysSamples(from: Int64(start) - 1, to: Int64(start) + 10, limit: 100).rows.count
    #expect(count == 1)
    print("ANALYSIS health-rows prior_batch_rows=\(rowsWritten) restarted_rows=0 persisted_system_rows=\(count) no_data_loss=true")
}

@Test func apiCoverageChargesBaselineMemoryWithoutSystemTime() throws {
    let root = try apiRoot()
    defer { try? FileManager.default.removeItem(at: root) }
    let daemon = try apiDaemon(root)
    defer { daemon.stop() }
    let minute = Int64(daemon.snapshot().started) / 60 * 60 - 60
    let kernel = APIKernel()
    let ledger = Ledger()
    // Match Daemon.tick's baseline branch: it calls Ledger.tick but does not recordSystem.
    _ = ledger.tick(now: Double(minute), elapsed: 5, source: kernel)
    _ = ledger.tick(now: Double(minute + 5), elapsed: 5, source: kernel)
    ledger.recordSystem(cpuNs: 0, memBytes: kernel.memory, elapsed: 5)
    let batch = ledger.fold(minute: minute)
    try daemon.database.writeMinute(samples: [], batch: batch)
    let reply = try apiJSON(daemon, "/v1/coverage?window=60", now: Double(minute + 60))
    let memory = try #require(reply["memory"] as? [String: Any])
    let rules = try #require(memory["by_rule"] as? [String: Any])
    #expect(rules["8"] as? Double == 2)
    print("ANALYSIS api-baseline-memory process_mb_seconds=640 system_mb_seconds=320 actual_share=2 expected_share=1")
}
