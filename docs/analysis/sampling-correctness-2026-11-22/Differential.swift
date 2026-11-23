// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0
//
// Seeded random timelines driven through the real Daemon and through SamplingReference side by side.
// Every API answer the harness reads is compared with the reference; every difference is
// tallied by family and field, with the first example kept. Run by run.py, never by the
// repository's own `swift test`.
import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

final class DiffKernel: ProcessSource {
    var procs: [KernelProc] = []
    var owners: [String] = []
    var cpu: [UInt64] = []
    var written: [UInt64] = []
    var fail = false
    func list() -> [KernelProc]? { fail ? nil : procs }
    func usage(_ pid: Int32) -> ProcUsage? {
        guard let index = procs.firstIndex(where: { $0.pid == pid }) else { return nil }
        return ProcUsage(ownNs: cpu[index], childNs: 0, footprint: 128 << 20, readBytes: 0, writtenBytes: written[index])
    }
    func facts(_ proc: KernelProc) -> ProcFacts {
        let index = procs.firstIndex(where: { $0.pid == proc.pid }) ?? 0
        return ProcFacts(exe: "/analysis/worker\(index)", stamps: ["LOADMON_OWNER": owners[index]])
    }
    func cwd(_ pid: Int32) -> String? { nil }
}

struct SplitMix {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }
    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func pick<T>(_ items: [T]) -> T { items[Int(next() % UInt64(items.count))] }
}

enum Event: String, CaseIterable {
    case normal, late, sub, sameSecond, listingFail, cpuFail, volumeFail, sleep, jump, restart
}

struct Family {
    var name: String
    var weights: [Event: Double]
}

let families: [Family] = {
    let steady: [Event: Double] = [.normal: 0.80, .late: 0.06, .sub: 0.03, .sameSecond: 0.04, .listingFail: 0.04]
    func plus(_ extra: [Event: Double]) -> [Event: Double] { steady.merging(extra) { $1 } }
    return [
        Family(name: "aligned", weights: [.normal: 1]),
        Family(name: "steady", weights: steady),
        Family(name: "sleep", weights: plus([.sleep: 0.01])),
        Family(name: "restart", weights: plus([.restart: 0.012])),
        Family(name: "clock", weights: plus([.jump: 0.015])),
        Family(name: "probes", weights: plus([.cpuFail: 0.04, .volumeFail: 0.04])),
    ]
}()

struct Tally {
    var checks: [String: Int] = [:]
    var mismatches: [String: Int] = [:]
    /// Mismatches whose error exceeds 1% and 10% of the expected value (or of 1 when it is 0).
    var over1: [String: Int] = [:]
    var over10: [String: Int] = [:]
    var worst: [String: Double] = [:]
    var examples: [String: [String: String]] = [:]

    mutating func check(_ field: String, actual: Double, expected: Double, tolerance: Double = 1e-6,
                        context: @autoclosure () -> [String: String]) {
        checks[field, default: 0] += 1
        let error = abs(actual - expected)
        guard error > tolerance + 1e-7 * abs(expected) else { return }
        mismatches[field, default: 0] += 1
        let relative = expected != 0 ? error / abs(expected) : error
        worst[field] = max(worst[field] ?? 0, relative)
        if relative > 0.01 { over1[field, default: 0] += 1 }
        if relative > 0.10 { over10[field, default: 0] += 1 }
        if examples[field] == nil {
            var example = context()
            example["actual"] = String(format: "%.6f", actual)
            example["expected"] = String(format: "%.6f", expected)
            examples[field] = example
        }
    }
}

final class Timeline {
    let seed: UInt64
    let family: Family
    var random: SplitMix
    let root: URL
    var daemon: Daemon?
    let kernel = DiffKernel()
    var reference = SamplingReference()
    var tally: Tally
    // Clocks.
    var wall: Double
    var mono = 1000.0
    // Truth counters, cumulative. Rounded to the kernel's integer units when read.
    var cpuTruth: [Double] = [0, 0, 0]
    var writtenTruth: [Double] = [0, 0, 0]
    var busyTicks = 0.0
    var totalTicks = 0.0
    var netTruth = 0.0
    var diskTruth = 0.0
    // Rates.
    var cores: [Double] = [1, 0.5, 0.25]
    var writeRate: [Double] = [0, 300_000, 2000]
    var extraCores = 0.25
    var netRate = 10_000.0
    var diskRate = 100_000.0
    // SamplingReference observation state for the current life.
    var life = 0
    var baselinePending = true
    var last: (mono: Double, cpu: [UInt64], written: [UInt64], busy: UInt32, net: UInt64, disk: UInt64, awake: Double)?
    var lastGoodCPU: (busy: UInt32, total: UInt32)?
    var awakeSince = 0.0
    var history: [String] = []
    var step = 0

    init(seed: UInt64, family: Family, tally: Tally) throws {
        self.seed = seed
        self.family = family
        self.tally = tally
        var rng = SplitMix(state: seed &* 7919 &+ UInt64(families.firstIndex { $0.name == family.name } ?? 0) &* 104_729)
        let phase = family.name == "aligned" ? 0 : rng.unit() * 5
        random = rng
        root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ANALYSIS_SCRATCH"]!)
            .appendingPathComponent("diff-\(family.name)-\(seed)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
            {"scope":{"only":["owner:disabled"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
            """.write(to: root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        // Twenty minutes before an hour, at a random phase inside a tick.
        let hour = 1_900_000_800.0 / 3600
        wall = hour.rounded(.down) * 3600 - 1200 + phase
        kernel.owners = ["test:a", "test:a", "test:b"]
        reference.workloadOf = kernel.owners.map { "owner:" + $0 }
        kernel.procs = (0..<3).map { KernelProc(pid: Int32(4101 + $0), ppid: 1, uid: 501, startUs: 1_000_000, kname: "w\($0)") }
        kernel.cpu = [0, 0, 0]
        kernel.written = [0, 0, 0]
        try startLife()
        reference.ncpu = Double(daemon!.ncpu)
    }

    deinit {
        if let daemon { daemon.stop() }
        try? FileManager.default.removeItem(at: root)
    }

    /// What SystemProbe.ncpu reads; fixed, so it holds while no daemon runs.
    let ncpu = Double(max(1, ProcessInfo.processInfo.processorCount))

    func startLife() throws {
        AnalysisClock.override = wall
        let made = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
        // What Daemon.start() runs first on the database queue (start() also starts the real sampler).
        try made.database.hourly(now: Int64(wall))
        daemon = made
        life += 1
        baselinePending = true
        last = nil
        lastGoodCPU = nil
        tick(listingFails: false, cpuFails: false, volumeFails: false)
    }

    func stopLife() {
        AnalysisClock.override = wall
        daemon?.stop()
        daemon = nil
    }

    /// Advance both clocks by `duration`, of which `awake` seconds the machine ran.
    func advance(_ duration: Double, awake: Double? = nil) {
        let running = awake ?? duration
        wall += duration
        mono += duration
        for index in 0..<3 {
            cpuTruth[index] += cores[index] * running * 1e9
            writtenTruth[index] += writeRate[index] * running
        }
        busyTicks += (cores.reduce(0, +) + extraCores) * running * 100
        totalTicks += ncpu * running * 100
        netTruth += netRate * running
        diskTruth += diskRate * running
        awakeSince += running
    }

    func tick(listingFails: Bool, cpuFails: Bool, volumeFails: Bool) {
        guard let daemon else { return }
        kernel.cpu = cpuTruth.map { UInt64($0.rounded()) }
        kernel.written = writtenTruth.map { UInt64($0.rounded()) }
        kernel.fail = listingFails
        let busy = UInt32(busyTicks.rounded())
        let total = UInt32(totalTicks.rounded())
        let net = UInt64(netTruth.rounded())
        let disk = UInt64(diskTruth.rounded())
        var reading = SystemReading(mono: UInt64((mono * 1e9).rounded()), cpuBusy: cpuFails ? 0 : busy,
                                    cpuTotal: cpuFails ? 0 : total, gpuDevice: 0, gpuTimeByPid: [:],
                                    diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: disk,
                                    diskDevice: "fake0", netRx: 0, netTx: net, netIface: "en9",
                                    linkMbps: 100_000, wifi: false)
        reading.cpuMeasured = !cpuFails
        AnalysisClock.override = wall
        daemon.tick(reading: reading, now: wall, source: kernel) { _ in
            volumeFails ? nil : VolumeSpace(freeBytes: 80 << 30, totalBytes: 100 << 30, usedPercent: 20)
        }
        // The reference's own reading of the same observation.
        if listingFails { return }
        if baselinePending {
            baselinePending = false
            last = (mono, kernel.cpu, kernel.written, busy, net, disk, awakeSince)
            if !cpuFails { lastGoodCPU = (busy, total) }
            reference.lifeStarts.append(wall)
            return
        }
        // The product compares whole nanoseconds against 200 ms (Daemon.swift:540-541); so does this.
        let monoNs = UInt64((mono * 1e9).rounded())
        guard let before = last, monoNs >= UInt64((before.mono * 1e9).rounded()) + 200_000_000 else { return }
        var percent = 0.0
        if !cpuFails, let good = lastGoodCPU {
            let dBusy = Double(busy &- good.busy)
            let dTotal = Double(total &- good.total)
            if dTotal != 0 { percent = min(100, max(0, 100 * dBusy / dTotal)) }
        }
        reference.tape.append(RefInterval(
            life: life, end: wall, duration: mono - before.mono, awake: awakeSince - before.awake,
            cpuNs: (0..<3).map { Double(kernel.cpu[$0] - before.cpu[$0]) },
            written: (0..<3).map { Double(kernel.written[$0] - before.written[$0]) },
            hostCoreSeconds: Double(busy &- before.busy) / 100, cpuPercent: percent,
            netBytes: Double(net - before.net), diskBytes: Double(disk - before.disk), volumeMeasured: !volumeFails))
        last = (mono, kernel.cpu, kernel.written, busy, net, disk, awakeSince)
        if !cpuFails { lastGoodCPU = (busy, total) }
    }

    func context(_ extra: [String: String] = [:]) -> [String: String] {
        var out = ["seed": String(seed), "step": String(step), "recent": history.suffix(4).joined(separator: ",")]
        out.merge(extra) { $1 }
        return out
    }

    func json(_ target: String, now: Double) -> [String: Any]? {
        guard let daemon else { return nil }
        AnalysisClock.override = now
        let reply = DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: target, now: now)
        guard reply.status == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: reply.body) as? [String: Any]
    }

    func run(steps: Int) throws {
        let events = Event.allCases.filter { (family.weights[$0] ?? 0) > 0 }
        let totalWeight = events.reduce(0) { $0 + family.weights[$1]! }
        for index in 0..<steps {
            step = index
            if random.unit() < 0.2 {
                cores = (0..<3).map { _ in random.pick([0, 0.25, 0.5, 1, 2]) }
                writeRate = (0..<3).map { _ in random.pick([0, 2000, 300_000, 2_000_000]) }
                extraCores = random.pick([0, 0.5])
                netRate = random.pick([0, 10_000, 1_000_000])
                diskRate = random.pick([0, 100_000, 5_000_000])
            }
            var roll = random.unit() * totalWeight
            var event = Event.normal
            for candidate in events {
                roll -= family.weights[candidate]!
                if roll <= 0 { event = candidate; break }
            }
            if event == .sameSecond, wall - wall.rounded(.down) >= 0.6 { event = .normal }
            history.append(event.rawValue)
            var listingFails = false, cpuFails = false, volumeFails = false
            switch event {
            case .normal: advance(5 + (family.name == "aligned" ? 0 : (random.unit() * 25).rounded() / 100))
            case .late: advance(random.pick([12, 30, 75, 130]))
            case .sub: advance(0.1)
            case .sameSecond: advance(0.3)
            case .listingFail: advance(5); listingFails = true
            case .cpuFail: advance(5); cpuFails = true
            case .volumeFail: advance(5); volumeFails = true
            case .sleep: advance(random.pick([600, 1800, 3700]), awake: 5)
            case .jump:
                wall += random.pick([40, 4000, -3, -40, -130])
                advance(5)
            case .restart:
                stopLife()
                advance(random.pick([2, 30, 400]))
                try startLife()
                continue
            }
            tick(listingFails: listingFails, cpuFails: cpuFails, volumeFails: volumeFails)
            if event != .normal || index % 5 == 0 || index == steps - 1 { compareAPI(event: event) }
        }
    }

    // MARK: Live API

    func compareAPI(event: Event) {
        let f = family.name
        let now = family.name == "aligned" ? wall : wall + random.unit() * 4.9
        if let interval = reference.tape.last, interval.life == life, let latest = json("/v1/latest", now: now) {
            let ctx = context(["event": event.rawValue])
            tally.check("\(f).latest.cpu", actual: jsonNumber(latest, "cpu"), expected: interval.cpuPercent, context: ctx)
            tally.check("\(f).latest.disk_bytes_per_sec", actual: jsonNumber(latest, "disk_bytes_per_sec"),
                        expected: interval.diskBytes / interval.duration, tolerance: 1, context: ctx)
            tally.check("\(f).latest.net_bytes_per_sec", actual: jsonNumber(latest, "net_bytes_per_sec"),
                        expected: interval.netBytes / interval.duration, tolerance: 1, context: ctx)
            for index in 0..<3 {
                let id = ProcID(pid: kernel.procs[index].pid, startUs: kernel.procs[index].startUs)
                guard let detail = json("/v1/processes/\(id.key.text)", now: now) else { continue }
                let expected = min(100, 100 * interval.cpuNs[index] / 1e9 / interval.duration / reference.ncpu)
                tally.check("\(f).process.cpu", actual: jsonNumber(detail, "cpu"), expected: expected, context: ctx)
            }
        }
        for window in [60.0, 300, 900, 3600] {
            guard let reply = json("/v1/workloads?window=\(Int(window))", now: now) else { continue }
            let from = now - window
            let seconds = jsonNumber(reply, "seconds")
            let expectedSeconds = reference.windowSeconds(from: from, to: now)
            let earlier = reference.tape.contains { $0.life < life && $0.end > from }
            let tag = earlier ? "\(f).restored" : f
            let minutes = window / 60 + 2
            let ctx = context(["event": event.rawValue, "window": String(Int(window))])
            tally.check("\(tag).window.seconds", actual: seconds, expected: expectedSeconds, tolerance: 1e-6, context: ctx)
            let rows = reply["workloads"] as? [[String: Any]] ?? []
            var measured = 0.0
            for key in Set(reference.workloadOf) {
                let row = rows.first { $0["key"] as? String == key } ?? [:]
                let expected = reference.coreSeconds(workload: key, from: from, to: now)
                measured += expected
                tally.check("\(tag).window.cpu_core_seconds", actual: jsonNumber(row, "cpu_cores") * seconds, expected: expected,
                            tolerance: earlier ? 0.001 * minutes : 1e-6, context: ctx)
                tally.check("\(tag).window.written_bytes", actual: jsonNumber(row, "written_bytes"),
                            expected: reference.writtenBytes(workload: key, from: from, to: now),
                            tolerance: earlier ? 1024 * minutes : 1, context: ctx)
            }
            let system = reply["system"] as? [String: Any] ?? [:]
            let host = reference.hostCoreSeconds(from: from, to: now)
            // The function the route divides: core-seconds and the seconds they cover.
            if let daemon {
                AnalysisClock.override = now
                let totals = daemon.systemTotals(since: from)
                let observed = reference.tape.reduce(0.0) { $0 + $1.overlap(from, now) }
                tally.check("\(tag).window.system_core_seconds", actual: totals.coreSeconds, expected: host, context: ctx)
                tally.check("\(tag).window.system_observed_seconds", actual: totals.seconds, expected: observed, context: ctx)
            }
            let rate = expectedSeconds > 0 ? host / expectedSeconds : 0
            tally.check("\(tag).window.system_cpu_cores", actual: jsonNumber(system, "cpu_cores"), expected: rate, context: ctx)
            let unobserved = reply["unobserved"] as? [String: Any] ?? [:]
            tally.check("\(tag).window.unobserved_cores", actual: jsonNumber(unobserved, "cpu_cores"),
                        expected: expectedSeconds > 0 ? max(0, (host - measured) / expectedSeconds) : 0, context: ctx)
        }
        let from = now - 900
        for key in Set(reference.workloadOf) {
            guard let series = json("/v1/workloads/\(key)/series?from=\(from)&to=\(now)", now: now) else { continue }
            let step = jsonNumber(series, "step")
            let rows = series["rows"] as? [[Any]] ?? []
            let integrated = rows.reduce(0.0) { $0 + ((($1[1] as? NSNumber)?.doubleValue) ?? 0) * step }
            let earlier = reference.tape.contains { $0.life < life && $0.end > from }
            tally.check("\(earlier ? "\(f).restored" : f).series.cpu_core_seconds", actual: integrated,
                        expected: reference.coreSeconds(workload: key, from: from, to: now), tolerance: 0.001 * 17,
                        context: context(["event": event.rawValue]))
        }
    }

    // MARK: Stored rows, after the last life stops

    func compareStorage() throws {
        let f = family.name
        stopLife()
        let path = root.appendingPathComponent("loadmon.sqlite").path
        let sql = try SQLiteDB(path: path, readOnly: true)
        defer { sql.close() }
        var keys: [Int64: String] = [:]
        try sql.run("SELECT id, key FROM workload") { keys[$0.int(0)] = $0.text(1) }
        var minuteCPU: [String: [Int64: Double]] = [:]
        var rowCount: [String: Int] = [:]
        try sql.run("SELECT ts, workload_id, cpu_ms FROM wl_1m") { row in
            let key = keys[row.int(1)] ?? "?"
            minuteCPU[key, default: [:]][row.int(0)] = Double(row.int(2))
            rowCount[key, default: 0] += 1
        }
        for key in Set(reference.workloadOf) {
            let stored = minuteCPU[key] ?? [:]
            tally.check("\(f).fold.wl_1m_total_ms", actual: stored.values.reduce(0, +),
                        expected: reference.totalCPU(workload: key) / 1e6, tolerance: Double(rowCount[key] ?? 0) + 1,
                        context: context(["workload": key]))
            let expected = reference.minuteCPU(workload: key)
            for minute in Set(expected.keys).union(stored.keys).sorted() {
                tally.check("\(f).fold.wl_1m_minute_ms", actual: stored[minute] ?? 0, expected: expected[minute] ?? 0,
                            tolerance: 1, context: context(["workload": key, "minute": String(minute)]))
            }
        }
        // Hours folded so far must equal their minutes.
        let folded = try sql.scalarInt("SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'hour_folded_until'") ?? 0
        var hourOfMinutes: [String: Double] = [:]
        try sql.run("SELECT ts / 3600 * 3600, workload_id, sum(cpu_ms) FROM wl_1m WHERE ts < ? GROUP BY 1, 2", [.int(folded)]) { row in
            hourOfMinutes["\(row.int(0))/\(row.int(1))"] = Double(row.int(2))
        }
        var hours: [String: Double] = [:]
        try sql.run("SELECT ts, workload_id, cpu_ms FROM wl_1h") { row in hours["\(row.int(0))/\(row.int(1))"] = Double(row.int(2)) }
        for cell in Set(hourOfMinutes.keys).union(hours.keys) {
            tally.check("\(f).fold.wl_1h_equals_minutes", actual: hours[cell] ?? 0, expected: hourOfMinutes[cell] ?? 0,
                        tolerance: 0, context: context(["cell": cell]))
        }
        var sysHourOfMinutes: [Int64: Double] = [:]
        try sql.run("SELECT ts / 3600 * 3600, sum(net_bytes) FROM sys_1m WHERE ts < ? GROUP BY 1", [.int(folded)]) { row in
            sysHourOfMinutes[row.int(0)] = Double(row.int(1))
        }
        var sysHours: [Int64: Double] = [:]
        try sql.run("SELECT ts, net_bytes FROM sys_1h") { sysHours[$0.int(0)] = Double($0.int(1)) }
        for hour in Set(sysHourOfMinutes.keys).union(sysHours.keys) {
            tally.check("\(f).fold.sys_1h_net_equals_minutes", actual: sysHours[hour] ?? 0, expected: sysHourOfMinutes[hour] ?? 0,
                        tolerance: 0, context: context(["hour": String(hour)]))
        }
        // System rows and traffic.
        let expectedRows = reference.systemRows()
        var stored: [Int64: (cpu: Double, net: Double)] = [:]
        try sql.run("SELECT ts, cpu, net_bytes FROM sys_5s") { stored[$0.int(0)] = ($0.double(1), Double($0.int(2))) }
        tally.check("\(f).fold.sys_5s_net_total", actual: stored.values.reduce(0) { $0 + $1.net },
                    expected: reference.totalNetBytes(), tolerance: Double(expectedRows.count), context: context())
        for ts in Set(expectedRows.keys).union(stored.keys) {
            let want = expectedRows[ts]
            tally.check("\(f).fold.sys_5s_row_present", actual: stored[ts] == nil ? 0 : 1, expected: want == nil ? 0 : 1,
                        tolerance: 0, context: context(["ts": String(ts)]))
            if let want, let have = stored[ts] {
                tally.check("\(f).fold.sys_5s_row_net", actual: have.net, expected: want.netBytes, tolerance: 1,
                            context: context(["ts": String(ts)]))
                tally.check("\(f).fold.sys_5s_row_cpu", actual: have.cpu, expected: want.cpu, tolerance: 1e-6,
                            context: context(["ts": String(ts)]))
            }
        }
        var minuteAvg: [Int64: Double] = [:]
        var minuteNet: [Int64: Double] = [:]
        try sql.run("SELECT ts, cpu_avg, net_bytes FROM sys_1m") { minuteAvg[$0.int(0)] = $0.double(1); minuteNet[$0.int(0)] = Double($0.int(2)) }
        let expectedAvg = reference.minuteCPUAverage()
        for minute in Set(expectedAvg.keys).union(minuteAvg.keys) {
            tally.check("\(f).fold.sys_1m_cpu_avg", actual: minuteAvg[minute] ?? -1, expected: expectedAvg[minute] ?? -1,
                        tolerance: 1e-6, context: context(["minute": String(minute)]))
        }
        var fiveByMinute: [Int64: Double] = [:]
        for (ts, row) in stored { fiveByMinute[ts / 60 * 60, default: 0] += row.net }
        for minute in Set(fiveByMinute.keys).union(minuteNet.keys) {
            tally.check("\(f).fold.sys_1m_net_equals_rows", actual: minuteNet[minute] ?? 0, expected: fiveByMinute[minute] ?? 0,
                        tolerance: 0, context: context(["minute": String(minute)]))
        }
        // A fresh life with no ticks answers from what is stored.
        try startLifeWithoutTicks()
        defer { stopLife() }
        let first = reference.lifeStarts.first ?? wall
        let window = min(60 * 86_400, max(60, wall - first + 600))
        if let coverage = json("/v1/coverage?window=\(Int(window))", now: wall) {
            let cpu = coverage["cpu"] as? [String: Any] ?? [:]
            let minutes = Double(coverage["minutes"] as? Int ?? 0)
            tally.check("\(f).coverage.total_core_seconds", actual: jsonNumber(cpu, "total_core_seconds"),
                        expected: reference.totalHostCoreSeconds(), tolerance: 0.001 * (minutes + 1), context: context())
        }
        let lo = Int64(first) - 1
        if let samples = json("/v1/samples?from=\(lo)&to=\(Int64(wall) + 1)&limit=4096", now: wall) {
            let rows = samples["samples"] as? [[String: Any]] ?? []
            tally.check("\(f).samples.count", actual: Double(rows.count), expected: Double(expectedRows.count), tolerance: 0,
                        context: context())
        }
    }

    func startLifeWithoutTicks() throws {
        AnalysisClock.override = wall
        daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
    }
}

func jsonNumber(_ row: [String: Any], _ key: String) -> Double {
    (row[key] as? NSNumber)?.doubleValue ?? 0
}

@Test func seededDifferential() throws {
    defer { AnalysisClock.override = nil }
    let seeds = Int(ProcessInfo.processInfo.environment["ANALYSIS_SEEDS"] ?? "") ?? 12
    let steps = Int(ProcessInfo.processInfo.environment["ANALYSIS_STEPS"] ?? "") ?? 1100
    var tally = Tally()
    for family in families {
        for seed in 1...UInt64(seeds) {
            let timeline = try Timeline(seed: seed, family: family, tally: tally)
            try timeline.run(steps: steps)
            try timeline.compareStorage()
            tally = timeline.tally
        }
    }
    var lines: [String] = []
    for field in tally.checks.keys.sorted() {
        let bad = tally.mismatches[field] ?? 0
        var line = "\(field) checks=\(tally.checks[field]!) mismatches=\(bad)"
        if bad > 0 {
            line += " over1pct=\(tally.over1[field] ?? 0) over10pct=\(tally.over10[field] ?? 0)"
            line += String(format: " worst_rel=%.4g", tally.worst[field] ?? 0)
            let example = tally.examples[field] ?? [:]
            line += " first=" + example.keys.sorted().map { "\($0):\(example[$0]!)" }.joined(separator: ";")
        }
        lines.append(line)
    }
    print("ANALYSIS_DIFF_BEGIN seeds=\(seeds) steps=\(steps)\n" + lines.joined(separator: "\n") + "\nANALYSIS_DIFF_END")
    #expect(!tally.checks.isEmpty)
}
