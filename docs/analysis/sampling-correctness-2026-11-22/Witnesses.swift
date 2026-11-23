// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0
//
// One small, deterministic reproduction per finding in the report. Each drives the real
// Daemon (or Database) with a fake kernel under AnalysisClock and prints one
// `ANALYSIS_WITNESS <name> ...` line with the observed and the expected value. A passing
// witness means the discrepancy is still present at the audited revision; it is not a
// product regression test.
import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

/// A daemon on a scratch directory, ticked by hand on a simulated clock.
final class Rig {
    let root: URL
    var daemon: Daemon!
    let kernel = DiffKernel()
    let ncpu = Double(max(1, ProcessInfo.processInfo.processorCount))
    var wall: Double
    var mono = 1000.0
    var cpu: [Double]
    var busy = 0.0
    var total = 0.0
    var net = 0.0
    var stopped = false

    init(start: Double, processes: Int = 1) throws {
        root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ANALYSIS_SCRATCH"]!)
            .appendingPathComponent("witness-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
            {"scope":{"only":["owner:disabled"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
            """.write(to: root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        wall = start
        cpu = Array(repeating: 0, count: processes)
        kernel.owners = (0..<processes).map { "test:w\($0)" }
        kernel.procs = (0..<processes).map { KernelProc(pid: Int32(5101 + $0), ppid: 1, uid: 501, startUs: 1_000_000, kname: "w\($0)") }
        kernel.cpu = Array(repeating: 0, count: processes)
        kernel.written = Array(repeating: 0, count: processes)
        AnalysisClock.override = wall
        daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
    }

    deinit {
        if !stopped { daemon.stop() }
        AnalysisClock.override = nil
        try? FileManager.default.removeItem(at: root)
    }

    /// Advance `seconds` on both clocks with `cores` busy per process while awake, then tick.
    func tick(after seconds: Double, cores: Double = 1, awake: Double? = nil, wallJump: Double = 0,
              netRate: Double = 0, cpuFails: Bool = false) {
        let running = awake ?? seconds
        wall += seconds + wallJump
        mono += seconds
        for index in cpu.indices { cpu[index] += cores * running * 1e9 }
        busy += cores * Double(cpu.count) * running * 100
        total += ncpu * running * 100
        net += netRate * running
        kernel.cpu = cpu.map { UInt64($0.rounded()) }
        var reading = SystemReading(mono: UInt64((mono * 1e9).rounded()), cpuBusy: cpuFails ? 0 : UInt32(busy.rounded()),
                                    cpuTotal: cpuFails ? 0 : UInt32(total.rounded()), gpuDevice: 0, gpuTimeByPid: [:],
                                    diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0,
                                    diskDevice: "fake0", netRx: 0, netTx: UInt64(net.rounded()), netIface: "en9",
                                    linkMbps: 100_000, wifi: false)
        reading.cpuMeasured = !cpuFails
        AnalysisClock.override = wall
        daemon.tick(reading: reading, now: wall, source: kernel) { _ in
            VolumeSpace(freeBytes: 80 << 30, totalBytes: 100 << 30, usedPercent: 20)
        }
    }

    func json(_ target: String, now: Double? = nil) -> [String: Any] {
        let at = now ?? wall
        AnalysisClock.override = at
        let reply = DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: target, now: at)
        return (try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]) ?? ["status": reply.status]
    }

    func text(_ target: String) -> String {
        AnalysisClock.override = wall
        return String(decoding: DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: target, now: wall).body,
                      as: UTF8.self)
    }

    func stop() {
        AnalysisClock.override = wall
        daemon.stop()
        stopped = true
    }

    /// Stop and start a new daemon on the same directory, `down` seconds later.
    func restart(down: Double) throws {
        stop()
        wall += down
        mono += down
        for index in cpu.indices { cpu[index] += down * 1e9 }
        AnalysisClock.override = wall
        daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
        try daemon.database.hourly(now: Int64(wall))
        stopped = false
    }

    func sql() throws -> SQLiteDB { try SQLiteDB(path: daemon.options.databasePath, readOnly: true) }

    var workloadKey: String { "owner:" + kernel.owners[0] }
}

private let hourStart = 1_900_000_800.0 / 3600

private func witness(_ name: String, _ fields: KeyValuePairs<String, Any>) {
    print("ANALYSIS_WITNESS \(name) " + fields.map { "\($0.key)=\($0.value)" }.joined(separator: " "))
}

private func value(_ object: [String: Any], _ path: String...) -> Double {
    var current: Any? = object
    for key in path { current = (current as? [String: Any])?[key] }
    return (current as? NSNumber)?.doubleValue ?? .nan
}

/// A sleep is one tick whose monotonic interval includes the sleep. System CPU is charged as
/// the awake CPU percent over the whole interval: coverage and /v1/workloads report CPU the
/// machine never used, and the workloads' share collapses.
@Test func witnessSleepChargesPhantomSystemCPU() throws {
    let rig = try Rig(start: (hourStart.rounded(.down)) * 3600 - 1200)
    rig.tick(after: 0)
    for _ in 0..<12 { rig.tick(after: 5) }
    // One hour asleep; 5 s awake inside the interval, one core busy while awake.
    rig.tick(after: 3600, awake: 5)
    for _ in 0..<13 { rig.tick(after: 5) }
    let workloads = rig.json("/v1/workloads?window=3600")
    let measured = ((workloads["workloads"] as? [[String: Any]]) ?? []).reduce(0.0) { $0 + value($1, "cpu_cores") }
    let system = value(workloads, "system", "cpu_cores")
    let unobserved = value(workloads, "unobserved", "cpu_cores")
    rig.stop()
    let sql = try rig.sql()
    defer { sql.close() }
    let machine = Double(try sql.scalarInt("SELECT sum(cpu_ms) FROM rule_1m WHERE rule = 0") ?? 0) / 1000
    let processes = Double(try sql.scalarInt("SELECT sum(cpu_ms) FROM rule_1m WHERE rule <> 0") ?? 0) / 1000
    // Truth: one core busy for 25 x 5 s + 5 s awake = 130 core-seconds, all of it the process's.
    witness("sleep-phantom-cpu", ["rule0_core_seconds": machine, "process_core_seconds": processes,
                                  "expected_rule0": 130.0, "window3600_system_cores": system,
                                  "window3600_measured_cores": measured, "window3600_unobserved_cores": unobserved])
    #expect(machine > 3000)
    #expect(abs(processes - 130) < 0.1)
    #expect(unobserved > 0.9)
}

/// A backward wall step across a minute boundary: the minute that was open is folded, its
/// samples stay buffered, and when the clock passes that minute again they are written a
/// second time. sys_5s sums traffic on conflict, so the bytes are counted twice.
@Test func witnessBackwardStepDoublesStoredTraffic() throws {
    let minute = (hourStart.rounded(.down)) * 3600 - 1200
    let rig = try Rig(start: minute + 1)
    rig.tick(after: 0)
    for _ in 0..<12 { rig.tick(after: 5, netRate: 1000) }     // up to minute + 61
    let firstOfNewMinute = Int64(rig.wall)
    rig.tick(after: 5, wallJump: -8, netRate: 1000)           // wall minute + 58
    for _ in 0..<14 { rig.tick(after: 5, netRate: 1000) }     // past minute + 120
    rig.stop()
    let sql = try rig.sql()
    defer { sql.close() }
    let row = try sql.scalarInt("SELECT net_bytes FROM sys_5s WHERE ts = ?", [.int(firstOfNewMinute)]) ?? -1
    let stored = try sql.scalarInt("SELECT sum(net_bytes) FROM sys_5s") ?? -1
    let minuteSum = try sql.scalarInt("SELECT sum(net_bytes) FROM sys_1m") ?? -1
    let truth = Int64((rig.net).rounded())
    witness("backward-step-traffic", ["row_ts": firstOfNewMinute, "row_net_bytes": row, "expected_row": 5000,
                                      "sys_5s_total": stored, "sys_1m_total": minuteSum, "truth_total": truth])
    #expect(row == 10_000)
    #expect(stored > truth)
}

/// A backward wall step across an hour boundary moves `hour_folded_until` back. The hour is
/// folded again, but `ON CONFLICT DO NOTHING` keeps the first hour row, so the minutes
/// written after it never reach wl_1h or sys_1h.
@Test func witnessBackwardStepAcrossHourLosesMinutesFromHours() throws {
    let hour = (hourStart.rounded(.down)) * 3600
    let rig = try Rig(start: hour - 600)
    rig.tick(after: 0)
    for _ in 0..<121 { rig.tick(after: 5, netRate: 1000) }    // hour + 5: hour - 1 h is folded
    Thread.sleep(forTimeInterval: 0.5)
    let afterFirst = try { () throws -> Int64? in
        let sql = try rig.sql(); defer { sql.close() }
        return try sql.scalarInt("SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'hour_folded_until'")
    }()
    rig.tick(after: 5, wallJump: -12, netRate: 1000)          // wall hour - 2
    Thread.sleep(forTimeInterval: 0.5)
    let afterJump = try { () throws -> Int64? in
        let sql = try rig.sql(); defer { sql.close() }
        return try sql.scalarInt("SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'hour_folded_until'")
    }()
    for _ in 0..<30 { rig.tick(after: 5, netRate: 1000) }
    // Cross the next hour so the hour is folded again.
    rig.tick(after: 3600, netRate: 1000)
    rig.tick(after: 5, netRate: 1000)
    rig.stop()
    let sql = try rig.sql()
    defer { sql.close() }
    let previous = Int64(hour) - 3600
    let minutes = try sql.scalarInt("SELECT sum(cpu_ms) FROM wl_1m WHERE ts >= ? AND ts < ?", [.int(previous), .int(Int64(hour))]) ?? -1
    let hourRow = try sql.scalarInt("SELECT sum(cpu_ms) FROM wl_1h WHERE ts = ?", [.int(previous)]) ?? -1
    let netMinutes = try sql.scalarInt("SELECT sum(net_bytes) FROM sys_1m WHERE ts >= ? AND ts < ?", [.int(previous), .int(Int64(hour))]) ?? -1
    let netHour = try sql.scalarInt("SELECT net_bytes FROM sys_1h WHERE ts = ?", [.int(previous)]) ?? -1
    witness("backward-step-hour", ["folded_after_first": afterFirst ?? -1, "folded_after_jump": afterJump ?? -1,
                                   "wl_1m_ms": minutes, "wl_1h_ms": hourRow, "sys_1m_net": netMinutes, "sys_1h_net": netHour])
    #expect((afterJump ?? 0) < (afterFirst ?? 0))
    #expect(hourRow < minutes)
}

/// After a restart the workload series and the process samples answer from the new ring
/// alone for an hour, though the minute rows of the previous life are stored.
@Test func witnessRestartBlanksSeriesAndProcessSamples() throws {
    let rig = try Rig(start: (hourStart.rounded(.down)) * 3600 - 1200)
    rig.tick(after: 0)
    for _ in 0..<60 { rig.tick(after: 5) }
    try rig.restart(down: 30)
    rig.tick(after: 0)
    for _ in 0..<6 { rig.tick(after: 5) }
    let from = rig.wall - 900
    let series = rig.json("/v1/workloads/\(rig.workloadKey)/series?from=\(from)&to=\(rig.wall)")
    let rows = (series["rows"] as? [[Any]]) ?? []
    let integrated = rows.reduce(0.0) { $0 + ((($1[1] as? NSNumber)?.doubleValue) ?? 0) * value(series, "step") }
    let id = ProcID(pid: rig.kernel.procs[0].pid, startUs: rig.kernel.procs[0].startUs)
    let samples = rig.json("/v1/processes/\(id.key.text)/samples?from=\(Int64(from))&to=\(Int64(rig.wall))")
    let list = rig.json("/v1/workloads?window=900")
    let row = ((list["workloads"] as? [[String: Any]]) ?? []).first { $0["key"] as? String == rig.workloadKey } ?? [:]
    let listCore = value(row, "cpu_cores") * value(list, "seconds")
    // Truth over the 900 s: 300 s of the first life inside the window, 30 s down, 30 s of the new life.
    witness("restart-series", ["series_rows": rows.count, "series_core_seconds": integrated,
                               "process_sample_rows": (samples["samples"] as? [Any])?.count ?? -1,
                               "process_step": value(samples, "step"), "list_core_seconds": listCore])
    #expect(integrated < 60)
    #expect(listCore > 250)
}

/// A restart inside the minute it stopped in: the previous life's part of that minute is
/// stored at the minute's start, which the restored span excludes and the ring never had.
@Test func witnessSameMinuteRestartDropsPartialMinuteFromWindows() throws {
    let minute = (hourStart.rounded(.down)) * 3600 - 1200
    let rig = try Rig(start: minute)
    rig.tick(after: 0)
    for _ in 0..<18 { rig.tick(after: 5) }                    // minute + 90: 30 s into minute + 60
    try rig.restart(down: 2)
    rig.tick(after: 0)
    for _ in 0..<3 { rig.tick(after: 5) }                     // still minute + 60 .. + 120
    let list = rig.json("/v1/workloads?window=300")
    let row = ((list["workloads"] as? [[String: Any]]) ?? []).first { $0["key"] as? String == rig.workloadKey } ?? [:]
    let seconds = value(list, "seconds")
    let core = value(row, "cpu_cores") * seconds
    // Truth: 90 s of the first life and 15 s of the second, one core.
    witness("same-minute-restart", ["window_seconds": seconds, "core_seconds": core, "expected_core_seconds": 105.0])
    #expect(core < 80)
}

/// Time the daemon was down counts in the workloads' denominator but not in the system's,
/// so a window that spans downtime reports unobserved CPU though every core-second was measured.
@Test func witnessDowntimeInflatesUnobserved() throws {
    let rig = try Rig(start: (hourStart.rounded(.down)) * 3600 - 1200)
    rig.tick(after: 0)
    for _ in 0..<60 { rig.tick(after: 5) }
    try rig.restart(down: 400)
    rig.tick(after: 0)
    for _ in 0..<60 { rig.tick(after: 5) }
    let list = rig.json("/v1/workloads?window=900")
    let measured = ((list["workloads"] as? [[String: Any]]) ?? []).reduce(0.0) { $0 + value($1, "cpu_cores") }
    witness("downtime-unobserved", ["system_cores": value(list, "system", "cpu_cores"), "measured_cores": measured,
                                    "unobserved_cores": value(list, "unobserved", "cpu_cores"), "expected_unobserved": 0.0])
    #expect(value(list, "unobserved", "cpu_cores") > 0.3)
}

/// A failed CPU probe records 0 for its interval, and the next good tick spreads two
/// intervals' percent over one interval's seconds: half the host CPU of the pair is lost.
@Test func witnessFailedCPUProbeLosesSystemCPU() throws {
    let minute = (hourStart.rounded(.down)) * 3600 - 1200
    let rig = try Rig(start: minute)
    rig.tick(after: 0)
    for index in 0..<12 { rig.tick(after: 5, cpuFails: index == 5) }
    rig.tick(after: 5)
    rig.stop()
    let sql = try rig.sql()
    defer { sql.close() }
    let machine = Double(try sql.scalarInt("SELECT sum(cpu_ms) FROM rule_1m WHERE rule = 0") ?? 0) / 1000
    witness("cpu-probe-failure", ["rule0_core_seconds": machine, "expected": 65.0])
    #expect(abs(machine - 60) < 0.01)
}

/// sys_1m averages its rows without weighting them by the time each measured.
@Test func witnessMinuteAverageIgnoresTickDuration() throws {
    let minute = (hourStart.rounded(.down)) * 3600 - 1200
    let rig = try Rig(start: minute)
    rig.tick(after: 0)
    rig.tick(after: 30, cores: 1)                             // 30 s at one core per process
    for _ in 0..<5 { rig.tick(after: 5, cores: 0) }          // 25 s idle
    rig.tick(after: 10, cores: 0)                             // into the next minute
    rig.stop()
    let sql = try rig.sql()
    defer { sql.close() }
    var average = -1.0
    try sql.run("SELECT cpu_avg FROM sys_1m WHERE ts = ?", [.int(Int64(minute))]) { average = $0.double(0) }
    let busy = 100 / rig.ncpu
    let weighted = busy * 30 / 55
    witness("minute-average-weight", ["sys_1m_cpu_avg": average, "time_weighted": weighted, "row_count": 6])
    #expect(abs(average - busy / 6) < 1e-9)
}

/// What /health's `rows` counts: the rows of the last committed batch of up to five folds,
/// counting conflicting inserts as rows; 0 after a restart until the first batch commits.
@Test func witnessHealthRows() throws {
    let minute = (hourStart.rounded(.down)) * 3600 - 1200
    let rig = try Rig(start: minute + 2, processes: 3)
    func rows() -> String {
        let line = rig.text("/health")
        return line.split(separator: " ").first { $0.hasPrefix("rows=") }.map(String.init) ?? "none"
    }
    rig.tick(after: 0)
    var seen: [String] = []
    for index in 1...80 {
        rig.tick(after: 5)
        if index % 12 == 0 { Thread.sleep(forTimeInterval: 0.2); seen.append(rows()) }
    }
    try rig.restart(down: 3)
    rig.tick(after: 0)
    var afterRestart: [String] = []
    for index in 1...72 {
        rig.tick(after: 5)
        if index % 12 == 0 { Thread.sleep(forTimeInterval: 0.2); afterRestart.append(rows()) }
    }
    witness("health-rows", ["first_life_each_minute": seen.joined(separator: ","),
                            "after_restart_each_minute": afterRestart.joined(separator: ",")])
    #expect(afterRestart.first == "rows=0")
}

/// Coverage reads only committed minute rows: the open minute and up to five unwritten folds
/// are missing, so a short window is empty or nearly so.
@Test func witnessCoverageMissesUnwrittenMinutes() throws {
    let minute = (hourStart.rounded(.down)) * 3600 - 1200
    let rig = try Rig(start: minute)
    rig.tick(after: 0)
    for _ in 0..<(12 * 13 + 6) { rig.tick(after: 5) }       // 13.5 minutes of one busy core
    Thread.sleep(forTimeInterval: 0.5)
    var answers: [String] = []
    for window in [60, 300, 900] {
        let coverage = rig.json("/v1/coverage?window=\(window)")
        answers.append("w\(window):minutes=\(coverage["minutes"] ?? "nil"),core_s=\(value(coverage, "cpu", "total_core_seconds"))")
    }
    witness("coverage-lag", ["answers": answers.joined(separator: ";"), "expected_core_s_w300": 300.0])
    let short = rig.json("/v1/coverage?window=60")
    #expect(value(short, "cpu", "total_core_seconds") == 0)
}

/// Windows over an hour come from stored rows alone, so the unwritten folds and the open
/// minute are missing while `seconds` counts them; and a workload with no notable minute in
/// the window is not listed at all, whatever memory it holds.
@Test func witnessLongWindowsMissRecentAndQuietWorkloads() throws {
    let start = (hourStart.rounded(.down)) * 3600 - 1200
    let rig = try Rig(start: start, processes: 2)
    rig.tick(after: 0)
    // Process 0: one busy core. Process 1: 1 ms of CPU a tick, 128 MiB held throughout.
    for _ in 0..<(12 * 72 + 6) {
        rig.wall += 5
        rig.mono += 5
        rig.cpu[0] += 5e9
        rig.cpu[1] += 1e6
        rig.busy += 5 * 100 + 0.1
        rig.total += rig.ncpu * 5 * 100
        rig.tick(after: 0)
    }
    Thread.sleep(forTimeInterval: 0.5)
    let short = rig.json("/v1/workloads?window=3600")
    let long = rig.json("/v1/workloads?window=3601")
    func row(_ reply: [String: Any], _ key: String) -> [String: Any]? {
        ((reply["workloads"] as? [[String: Any]]) ?? []).first { $0["key"] as? String == key }
    }
    let busyKey = "owner:" + rig.kernel.owners[0]
    let quietKey = "owner:" + rig.kernel.owners[1]
    witness("long-window", ["w3600_busy_cores": row(short, busyKey).map { value($0, "cpu_cores") } ?? -1,
                            "w3601_busy_cores": row(long, busyKey).map { value($0, "cpu_cores") } ?? -1,
                            "w3600_quiet_listed": row(short, quietKey) != nil,
                            "w3601_quiet_listed": row(long, quietKey) != nil,
                            "w3600_quiet_mem": row(short, quietKey).map { value($0, "mem_bytes") } ?? -1])
    #expect(row(long, quietKey) == nil)
    #expect((row(long, busyKey).map { value($0, "cpu_cores") } ?? 1) < 0.97)
}
