// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0
import Foundation
import Testing
@testable import LoadmonDaemonKit
import LoadmonKit

// The reference holds a flat tape of intervals, never product folds, SQL aggregates,
// rings or product helpers. Window integration deliberately scans the whole tape.
private struct Interval {
    var end: Double
    var duration: Double
    var cores: Double
    var bytes: Double
    var cpuPercent: Double
    func overlap(_ from: Double, _ to: Double) -> Double {
        max(0, min(end, to) - max(end - duration, from))
    }
}
private struct Reference {
    var tape: [Interval] = []
    func cpu(_ from: Double, _ to: Double) -> Double {
        tape.reduce(0) { $0 + $1.cores * $1.overlap(from, to) }
    }
    func writes(_ from: Double, _ to: Double) -> Double {
        tape.reduce(0) { $0 + $1.bytes * $1.overlap(from, to) / $1.duration }
    }
    func minuteCPU() -> [Int64: Double] {
        var out: [Int64: Double] = [:]
        for p in tape {
            var at = floor((p.end - p.duration) / 60) * 60
            while at < p.end {
                out[Int64(at), default: 0] += p.cores * p.overlap(at, at + 60) * 1000
                at += 60
            }
        }
        return out
    }
}
private final class Source: ProcessSource {
    var cpu: UInt64 = 0
    var written: UInt64 = 0
    var fail = false
    let process = KernelProc(pid: 4242, ppid: 1, uid: 501, startUs: 1_000_000, kname: "analysis")
    func list() -> [KernelProc]? { fail ? nil : [process] }
    func usage(_ pid: Int32) -> ProcUsage? {
        ProcUsage(ownNs: cpu, childNs: 0, footprint: 128 << 20, readBytes: 0, writtenBytes: written)
    }
    func facts(_ proc: KernelProc) -> ProcFacts {
        ProcFacts(exe: "/analysis/worker", stamps: ["LOADMON_OWNER": "test:analysis"])
    }
    func cwd(_ pid: Int32) -> String? { nil }
}
private final class Simulation {
    let root: URL
    var daemon: Daemon
    let source = Source()
    var mono = 0.0
    var wall: Double
    var busy: UInt32 = 0
    var total: UInt32 = 0
    var reference = Reference()
    var stopped = false
    init() throws {
        root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["ANALYSIS_SCRATCH"]!)
            .appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try """
        {"scope":{"only":["owner:disabled"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
        """.write(to: root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
        wall = ceil(daemon.snapshot().started / 60) * 60 + 60
        feed()
    }
    func feed() {
        let reading = SystemReading(mono: UInt64((mono * 1e9).rounded()), cpuBusy: busy, cpuTotal: total,
            gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
            diskReadBytes: 0, diskWriteBytes: source.written, diskDevice: "fake", netRx: 0, netTx: 0,
            netIface: "fake", linkMbps: 1000, wifi: false)
        daemon.tick(reading: reading, now: wall, source: source) { _ in
            VolumeSpace(freeBytes: 80 << 30, totalBytes: 100 << 30, usedPercent: 20)
        }
    }
    func step(_ duration: Double, cores: Double, jump: Double = 0, failed: Bool = false) {
        mono += duration
        wall += duration + jump
        source.cpu += UInt64((duration * cores * 1e9).rounded())
        source.written += UInt64((duration * cores * 1024 * 1024).rounded())
        busy += UInt32((duration * cores * 100).rounded())
        total += UInt32((duration * Double(daemon.ncpu) * 100).rounded())
        source.fail = failed
        feed()
        if !failed {
            // These runs use exact hundredths and a host with >= 2 CPUs.
            reference.tape.append(Interval(end: wall, duration: duration, cores: cores,
                bytes: duration * cores * 1024 * 1024, cpuPercent: 100 * cores / Double(daemon.ncpu)))
        }
    }
    func reply(_ target: String) throws -> [String: Any] {
        let response = DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: target, now: wall)
        #expect(response.status == 200)
        return try JSONSerialization.jsonObject(with: response.body) as! [String: Any]
    }
    func stop() { if !stopped { daemon.stop(); stopped = true } }
    deinit { stop(); try? FileManager.default.removeItem(at: root) }
}
private func number(_ row: [String: Any], _ key: String) -> Double {
    (row[key] as? NSNumber)?.doubleValue ?? 0
}
private struct RandomTape {
    var state: UInt64
    mutating func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1442695040888963407
        return state
    }
}
private struct Results {
    var checks: [String: Int] = [:]
    var mismatches: [String: Int] = [:]
    var examples: [String: [String: Double]] = [:]
    mutating func check(_ field: String, _ actual: Double, _ expected: Double, seed: Int, index: Int) {
        checks[field, default: 0] += 1
        if abs(actual - expected) > max(1e-6, abs(expected) * 1e-8) {
            mismatches[field, default: 0] += 1
            if examples[field] == nil { examples[field] = ["actual": actual, "expected": expected,
                                                         "seed": Double(seed), "event": Double(index)] }
        }
    }
}

@Test func seededSamplingDifferential() throws {
    var results = Results()
    // 24 independently seeded timelines; fixed PRNG, no system randomness in stimuli.
    // Half monotone (including late ticks), half additionally contain forward/backward wall jumps.
    for seed in 1...24 {
        let sim = try Simulation()
        var random = RandomTape(state: UInt64(seed))
        for index in 0..<80 {
            let durations = [0.25, 0.5, 1.0, 5.0, 5.0, 30.0, 75.0]
            let duration = durations[Int(random.next() % UInt64(durations.count))]
            let cores = Double(random.next() % 4 + 1) / 2
            let jump = seed > 12 && index % 17 == 16 ? (random.next() % 2 == 0 ? -120.0 : 180.0) : 0
            sim.step(duration, cores: cores, jump: jump)
            let latest = try sim.reply("/v1/latest")
            results.check("latest.cpu", number(latest, "cpu"), 100 * cores / Double(sim.daemon.ncpu), seed: seed, index: index)
            results.check("latest.disk_bytes_per_sec", number(latest, "disk_bytes_per_sec"), cores * 1024 * 1024, seed: seed, index: index)
            let detail = try sim.reply("/v1/processes/\(sim.source.processID.key.text)")
            results.check("process.cpu", number(detail, "cpu"), 100 * cores / Double(sim.daemon.ncpu), seed: seed, index: index)
            // Full intervals are the unambiguous oracle for constant-rate generated loads.
            // Product has no clock-epoch field. For jump tapes, this end-anchored policy is
            // an explicit proposed contract, not a claim that wall time is physically monotone.
            for window in [5.0, 60.0, 300.0] {
                let reply = try sim.reply("/v1/workloads?window=\(window)")
                let rows = reply["workloads"] as! [[String: Any]]
                let from = max(sim.wall - window, sim.daemon.snapshot().started)
                let seconds = max(5, sim.wall - from)
                let row = rows.first { $0["key"] as? String == "owner:test:analysis" } ?? [:]
                let prefix = seed <= 12 ? "window" : "clock.window"
                results.check(prefix + ".cpu", number(row, "cpu_cores"), sim.reference.cpu(from, sim.wall) / seconds, seed: seed, index: index)
                results.check(prefix + ".written", number(row, "written_bytes"), sim.reference.writes(from, sim.wall), seed: seed, index: index)
            }
        }
        sim.stop()
        let db = try Database(path: sim.daemon.options.databasePath)
        let sql = try SQLiteDB(path: sim.daemon.options.databasePath)
        defer { db.close(); sql.close() }
        let expected = sim.reference.minuteCPU()
        var actual: [Int64: Double] = [:]
        try sql.run("SELECT ts, cpu_ms FROM wl_1m") { row in actual[row.int(0)] = row.double(1) }
        for minute in Set(expected.keys).union(actual.keys) {
            results.check(seed <= 12 ? "minute.cpu" : "clock.minute.cpu", actual[minute] ?? 0, expected[minute] ?? 0,
                          seed: seed, index: Int(minute - Int64(sim.reference.tape.first!.end)))
        }
        results.check("all-folds.cpu", actual.values.reduce(0, +), sim.reference.tape.reduce(0) { $0 + $1.cores * $1.duration * 1000 }, seed: seed, index: 80)
        // Restart the real object on only this generated database. API JSON is tested
        // against a naive latest-in-second point store; byte summation is checked separately.
        let reopened = try Daemon(options: DaemonOptions(dataDirectory: sim.root.path, home: sim.root.path, development: true))
        var points: [Int64: Interval] = [:]
        for p in sim.reference.tape { points[Int64(p.end)] = p }
        let first = points.keys.min()! - 1, last = points.keys.max()! + 1
        let response = DaemonAPI(daemon: reopened, disk: { nil }).reply(method: "GET", target: "/v1/samples?from=\(first)&to=\(last)&limit=4096", now: sim.wall)
        let body = try JSONSerialization.jsonObject(with: response.body) as! [String: Any]
        let stored = body["samples"] as! [[String: Any]]
        results.check("restart.samples.count", Double(stored.count), Double(points.count), seed: seed, index: 81)
        for row in stored {
            let ts = Int64(number(row, "ts"))
            results.check("restart.samples.cpu", number(row, "cpu"), points[ts]!.cpuPercent, seed: seed, index: 81)
        }
        reopened.stop()
    }
    let data = try JSONSerialization.data(withJSONObject: ["checks": results.checks, "mismatches": results.mismatches,
                                                         "first_examples": results.examples], options: [.sortedKeys])
    print("ANALYSIS_DIFFERENTIAL " + String(decoding: data, as: UTF8.self))
    #expect(results.mismatches["latest.cpu"] == nil)
    #expect(results.mismatches["process.cpu"] == nil)
    #expect(results.mismatches["latest.disk_bytes_per_sec"] == nil)
    #expect(results.mismatches["all-folds.cpu"] == nil)
    #expect((results.mismatches["window.cpu"] ?? 0) > 0)
    #expect((results.mismatches["minute.cpu"] ?? 0) > 0)
}
private extension Source {
    var processID: ProcID { ProcID(pid: process.pid, startUs: process.startUs) }
}

@Test func boundaryAndGapReproductions() throws {
    let sim = try Simulation()
    let base = sim.wall
    sim.step(5, cores: 1)
    sim.step(75, cores: 1)
    let before = sim.daemon.snapshot()
    #expect(before.elapsed == 75)
    let reply = try sim.reply("/v1/workloads?window=60")
    let row = (reply["workloads"] as! [[String: Any]]).first!
    #expect(number(row, "cpu_cores") == 1.25)
    #expect(sim.reference.cpu(sim.wall - 60, sim.wall) / 60 == 1)
    sim.stop()
    let sql = try SQLiteDB(path: sim.daemon.options.databasePath)
    defer { sql.close() }
    var rows: [[Int64]] = []
    try sql.run("SELECT ts, cpu_ms FROM wl_1m ORDER BY ts") { rows.append([$0.int(0) - Int64(base), $0.int(1)]) }
    print("ANALYSIS_BOUNDARY observed=\(rows) expected=[[0,60000],[60,20000]] window_cpu=1.25 expected=1")
    #expect(rows.first?[1] == 80_000)
}

@Test func failedListingGapPreservesCounterTotal() throws {
    let sim = try Simulation()
    sim.step(5, cores: 1)
    sim.step(5, cores: 1, failed: true)
    sim.step(5, cores: 1)
    #expect(sim.daemon.snapshot().elapsed == 10)
    #expect(sim.daemon.snapshot().processes.values.first?.usage.cpuNs == 10_000_000_000)
    print("ANALYSIS_LISTING_GAP recovered_ns=10000000000 elapsed=10")
}
