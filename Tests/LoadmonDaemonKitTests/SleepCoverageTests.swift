// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// The 16 Dec 2026 sleep bug, driven through `Daemon.tick` the way the laptop wakes:
/// the monotonic clock moves only while the machine is up, and the wall clock jumps.
private final class SleepMachine {
    let root: URL
    var daemon: Daemon
    let kernel = FakeKernel()
    let pid: Int32 = 42
    let start: Double = 1_800_000_000
    private var wall: Double
    private var mono: UInt64 = 0
    private var reading: SystemReading
    private var booted = false
    var freeBytes: UInt64 = 400 << 30
    var busy: UInt32 = 10

    init(config: String) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-sleep-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try config.write(to: root.appendingPathComponent("config.json"), atomically: true, encoding: .utf8)
        daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
        daemon.detector.readOffenderArguments = { _ in nil }
        kernel.spawn(pid, parent: 1, name: "vm")
        wall = start
        reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 1_000, gpuDevice: 0, gpuTimeByPid: [:],
                                diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0,
                                diskDevice: "disk0", netRx: 0, netTx: 0, netIface: "en0", linkMbps: 1_000, wifi: false)
    }

    func restart() throws {
        daemon.stop()
        daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true),
                            startedAt: wall)
        daemon.detector.readOffenderArguments = { _ in nil }
        tick(mono: 0, wall: 0, bytes: small)
    }

    func adjustWall(_ delta: Double) { wall += delta }

    func close() {
        daemon.stop()
        try? FileManager.default.removeItem(at: root)
    }

    /// `mono` seconds is how long the machine was actually awake. `wall` is the clock jump,
    /// including sleep. A dark wake passes a small `mono` and a large `wall`.
    func tick(mono awake: Double, wall jump: Double, bytes: UInt64, readable: Bool = true) {
        kernel.procs[pid]?.readable = readable
        kernel.procs[pid]?.mem = bytes
        mono += UInt64(awake * 1_000_000_000)
        wall += jump
        reading.mono = mono
        reading.continuous = (reading.continuous ?? 0) + UInt64(jump * 1e9)
        reading.cpuBusy += busy
        reading.cpuTotal += 100
        let disk = VolumeSpace(freeBytes: freeBytes, totalBytes: 500 << 30, usedPercent: 20)
        daemon.tick(reading: reading, now: wall, source: kernel) { _ in disk }
        booted = true
    }

    /// One fully sampled minute, wall and monotonic together.
    func minute(bytes: UInt64) { tick(mono: 60, wall: 60, bytes: bytes) }

    func incidents(_ rule: RuleName) -> [Incident] {
        daemon.detector.openIncidents().filter { $0.rule == rule && $0.workload == key }
    }

    var key: String {
        daemon.snapshot().processes.values.first { $0.id.pid == pid }?.workload ?? "svc:vm"
    }

    /// The first tick only baselines the sampler.
    func boot(bytes: UInt64) {
        guard !booted else { return }
        tick(mono: 0, wall: 0, bytes: bytes)
    }

    /// Cumulative bytes written, so the next tick sees the rise.
    func wrote(_ bytes: UInt64) { kernel.procs[pid]?.written = bytes }

    func incidentIDs() -> [String] {
        daemon.detector.openIncidents().map { "\($0.id) \($0.rule.rawValue)" }.sorted()
    }
}

/// Disk low, memory pinned ok, a short writer window: a 400 MiB burst is a disk_writer incident.
private func writerMachine() throws -> SleepMachine {
    try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},\
    "dev":{"force_disk_state":"low","force_memory_state":"ok"},\
    "rules":{"clear_after_seconds":300,\
    "disk_writer":{"seconds":20,"min_gib":0.05,"written_gib":1000,"free_drop_gib":1000}}}
    """)
}

private let gib = Double(1 << 30)
private func bytes(_ value: Double) -> UInt64 { UInt64(value * gib) }
private let held = bytes(24.6)
private let small = bytes(0.020) // 20 MiB, under the ledger's 64 MiB reporting line.
/// Above the reporting line, below every memory threshold: a real low reading.
private let low = bytes(1)

/// `memory: "ok"` also pins the host-wide triggers of the one-sample `memory` rule. The tests of that
/// rule use it, so the host's own memory pressure (the laptop running them) cannot keep it firing.
private func machine(_ extra: String = "", memory: String = "warn") throws -> SleepMachine {
    try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},\
    "dev":{"force_memory_state":"\(memory)"}\(extra)}
    """)
}

/// Flat 24.6 GiB, asleep, one unreadable two-second wake. Nothing resolves or reopens,
/// and nothing is reported as growth from 0.
@Test func darkWakeDoesNotResolveOrReopenAFlatWorkload() throws {
    let rig = try machine()
    defer { rig.close() }
    rig.boot(bytes: bytes(16))
    // Thirty minutes of sampled rise, so both memory incidents open the way #36 and #40 did,
    // then the footprint sits still.
    for step in 0..<32 {
        let footprint = 16 + (24.6 - 16) * Double(step) / 31
        rig.minute(bytes: bytes(footprint))
    }
    let pressure = try #require(rig.incidents(.memPressure).first)
    let growth = try #require(rig.incidents(.memGrowth).first)
    #expect(growth.evidence.numbers["mem_start_bytes"] != 0)

    // The owner's night: twenty minutes asleep, one two-second wake that cannot read the VM,
    // then the same again with the VM readable and still at 24.6 GiB.
    rig.tick(mono: 2, wall: 20 * 60, bytes: held, readable: false)
    #expect(rig.daemon.detector.live(pressure.id)?.state == .open)
    #expect(rig.daemon.detector.live(growth.id)?.state == .open)
    #expect(rig.daemon.detector.live(pressure.id)?.resolved == nil)
    #expect(rig.daemon.detector.live(growth.id)?.resolved == nil)

    rig.tick(mono: 2, wall: 20 * 60, bytes: held, readable: true)
    rig.tick(mono: 2, wall: 20 * 60, bytes: held, readable: false)
    rig.tick(mono: 2, wall: 20 * 60, bytes: held, readable: true)
    let pressureNow = rig.daemon.detector.live(pressure.id)
    let growthNow = rig.daemon.detector.live(growth.id)
    #expect(pressureNow?.state == .open)
    #expect(growthNow?.state == .open)
    #expect(pressureNow?.resolved == nil)
    #expect(growthNow?.resolved == nil)
    #expect(growthNow?.evidence.numbers["mem_start_bytes"] != 0)
    #expect(rig.incidents(.memPressure).count == 1)
    #expect(rig.incidents(.memGrowth).count == 1)
}

/// 16 Dec, the owner's own night, at the owner's own spacing: dark wakes at 02:36:24, 02:54:23,
/// 06:35:06 and 06:50:17 (17:59, 3:40:43 and 15:11 apart), the VM flat at 24.6 GiB throughout and
/// missing from some of them. #36 and #40 neither clear, resolve nor reopen, and no growth is
/// reported from 0. After the last wake the machine is awake again: one fresh minute that happens
/// to read the VM small is inside the settle and clears nothing.
@Test func theOwnersFourDarkWakesNeitherClearNorResolveNorReopen() throws {
    let rig = try machine()
    defer { rig.close() }
    rig.boot(bytes: bytes(16))
    for step in 0..<32 { rig.minute(bytes: bytes(16 + (24.6 - 16) * Double(step) / 31)) }
    let pressure = try #require(rig.incidents(.memPressure).first)
    let growth = try #require(rig.incidents(.memGrowth).first)
    let hour = 3600.0
    let wakes: [(wall: Double, readable: Bool)] = [
        (2 * hour + 36 * 60 + 24, false),
        (17 * 60 + 59, true),
        (3 * hour + 40 * 60 + 43, false),
        (15 * 60 + 11, true),
    ]
    for wake in wakes {
        rig.tick(mono: 2, wall: wake.wall, bytes: held, readable: wake.readable)
        for id in [pressure.id, growth.id] {
            let live = rig.daemon.detector.live(id)
            #expect(live?.state == .open)
            #expect(live?.resolved == nil)
            #expect(live?.clearSince == nil)
        }
        #expect(rig.daemon.detector.openIncidents().allSatisfy { $0.evidence.numbers["mem_start_bytes"] != 0 })
    }
    // Awake again, and the VM reads small for one minute.
    rig.minute(bytes: low)
    #expect(rig.daemon.detector.live(pressure.id)?.state == .open)
    #expect(rig.daemon.detector.live(growth.id)?.state == .open)
    #expect(rig.incidents(.memPressure).map(\.id) == [pressure.id])
    #expect(rig.incidents(.memGrowth).map(\.id) == [growth.id])
}

/// Five two-second low readings, twenty minutes apart: ten sampled seconds, not a five-minute clear.
@Test func tenSampledSecondsDoNotSatisfyAFiveMinuteClear() throws {
    let rig = try machine()
    defer { rig.close() }
    rig.boot(bytes: held)
    for _ in 0..<3 { rig.minute(bytes: held) }
    let pressure = try #require(rig.incidents(.memPressure).first)

    // Drop, so the rule is clearing, then five dark wakes that each see the small footprint
    // for two seconds. A sixth wake closes the fifth minute.
    for _ in 0..<6 {
        rig.tick(mono: 2, wall: 20 * 60, bytes: low)
    }
    let still = rig.daemon.detector.live(pressure.id)
    #expect(still?.state == .open)
    #expect(still?.resolved == nil)
}

/// An awake machine that measured 20 MiB can tell that from "not observed": the incidents
/// resolve, and the return to 24.6 GiB alerts again.
@Test func aMeasuredSmallWorkloadResolvesAndTheReboundAlerts() throws {
    let rig = try machine()
    defer { rig.close() }
    rig.boot(bytes: bytes(16))
    for step in 0..<32 {
        rig.minute(bytes: bytes(16 + (24.6 - 16) * Double(step) / 31))
    }
    let pressure = try #require(rig.incidents(.memPressure).first)
    let growth = try #require(rig.incidents(.memGrowth).first)
    for _ in 0..<10 { rig.minute(bytes: small) }
    #expect(rig.daemon.detector.live(pressure.id)?.state == .resolved)
    #expect(rig.daemon.detector.live(growth.id)?.state == .resolved)

    for _ in 0..<3 { rig.minute(bytes: held) }
    #expect(rig.incidents(.memPressure).count == 1)
    #expect(rig.daemon.detector.live(pressure.id)?.state == .open)
    #expect(rig.incidents(.memGrowth).contains { $0.evidence.numbers["mem_start_bytes"] == 0 } == false)
}

/// The one-sample memory rule must not resolve across a twenty-minute gap on wall time.
@Test func aMemoryIncidentDoesNotResolveAcrossAGap() throws {
    let rig = try machine()
    defer { rig.close() }
    let huge = bytes(80) // Half of this machine's 128 GiB is 64; 80 crosses the one-sample rule.
    rig.boot(bytes: huge)
    rig.minute(bytes: huge)
    rig.minute(bytes: huge)
    let memory = try #require(rig.incidents(.memory).first)
    // The footprint falls, so a clear starts, then the machine sleeps for twenty minutes.
    rig.tick(mono: 5, wall: 5, bytes: small)
    rig.tick(mono: 2, wall: 20 * 60, bytes: small)
    let still = rig.daemon.detector.live(memory.id)
    #expect(still?.state == .open)
    #expect(still?.resolved == nil)
}

/// A rise that is only visible by comparing across a sleep is not growth, and not growth from 0.
@Test func growthIsNotComputedAcrossASleep() throws {
    let rig = try machine()
    defer { rig.close() }
    rig.boot(bytes: bytes(16))
    for _ in 0..<32 { rig.minute(bytes: bytes(16)) }
    #expect(rig.incidents(.memGrowth).isEmpty)
    rig.tick(mono: 2, wall: 10 * 60, bytes: held)
    rig.minute(bytes: held)
    #expect(rig.incidents(.memGrowth).isEmpty)
    #expect(rig.daemon.detector.openIncidents().allSatisfy { $0.evidence.numbers["mem_start_bytes"] != 0 })
}

@Test func aGapDoesNotClearRulesThatUsedToReadZero() throws {
    let thread = "t3:00000000-0000-4000-8000-000000000001"
    let now = 1_800_000_000.0
    func points(_ count: Int, _ load: (Int) -> [String: WorkloadFold]) -> [FoldPoint] {
        (0..<count).map { index in
            FoldPoint(ts: now - Double(count - 1 - index) * 60, seconds: 60,
                      systemCPUNs: UInt64(4 * 60 * 1e9), workloads: load(index))
        }
    }
    var window = points(3) { _ in [thread: WorkloadFold(cpuNs: UInt64(3 * 60 * 1e9), memBytes: 3 * (1 << 30), writtenBytes: 2 * (1 << 30))] }
    window.append(FoldPoint(ts: now + 60, seconds: 60, systemCPUNs: 0, workloads: [:], gap: true))
    let kinds = [thread: "t3"]
    let evaluation = Rules.evaluate(RuleInput(now: now + 60, samples: [], folds: window, kinds: kinds, drivers: [thread: .idle(since: now - 5_000)],
                                              ncpu: 16, ramBytes: UInt64(128) << 30, tickSeconds: 5, rules: RuleConfig()))
    for rule in [RuleName.cpuRunaway, .cpuContention, .diskWriter, .orphan] {
        #expect(!evaluation.clears.contains(PairKey(workload: thread, rule: rule)), "\(rule) cleared on a gap")
    }
}

/// Cooldown is sampled time. A sleep longer than the cooldown does not mint a new incident.
@Test func cooldownDoesNotAdvanceWhileAsleep() throws {
    let rig = try machine(#", "rules": {"clear_after_seconds": 60, "cooldown_seconds": 60}"#)
    defer { rig.close() }
    rig.boot(bytes: held)
    rig.minute(bytes: held)
    let pressure = try #require(rig.incidents(.memPressure).first)
    // One sampled minute under the line resolves it (clear_after is 60). Then forty minutes
    // asleep, and the footprint is back: the cooldown has not been sampled, so it is the same id.
    // The clear starts on the first low minute and resolves on the next, 60 sampled seconds later.
    rig.minute(bytes: low)
    rig.minute(bytes: low)
    #expect(rig.daemon.detector.live(pressure.id)?.state == .resolved)
    rig.tick(mono: 2, wall: 40 * 60, bytes: held)
    rig.minute(bytes: held)
    let again = try #require(rig.incidents(.memPressure).first)
    #expect(again.id == pressure.id)
}

@Test func healthPipeStartsTwiceAndAFailureIsOnTheHealthRoute() throws {
    let rig = try machine()
    defer { rig.close() }
    let first = try HealthProjection(daemon: rig.daemon)
    first.stop()
    let second = try HealthProjection(daemon: rig.daemon)
    second.stop()

    let pipe = rig.root.appendingPathComponent("health-pipe")
    try FileManager.default.removeItem(at: pipe)
    FileManager.default.createFile(atPath: pipe.path, contents: Data("not a directory".utf8))
    #expect(throws: Error.self) { _ = try HealthProjection(daemon: rig.daemon) }
    let reply = DaemonAPI(daemon: rig.daemon, disk: { nil }).reply(method: "GET", target: "/v1/health", now: rig.start)
    let body = try #require(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    let status = try #require(body["health_pipe"] as? String)
    #expect(status.hasPrefix("failed"))
}

/// With every minute fully sampled, open, resolve and reopen land on the same minutes as the
/// wall-clock book 0.14.0 used. `sampled: nil` is that book.
@Test func fullCoverageMatchesWallClockIncidentTiming() throws {
    let rules = RuleConfig()
    let evidence = Evidence(window: 60, finding: "load", numbers: [:])
    let openFinding = Finding(workload: "svc:vm", rule: .memPressure, severity: .warn, evidence: evidence)
    let pair = PairKey(workload: "svc:vm", rule: .memPressure)
    var covered = IncidentBook()
    var wall = IncidentBook()
    func fire(_ book: inout IncidentBook, at: Double, sampled: Double?) -> IncidentStep {
        book.step(now: at, evaluation: Evaluation(system: SystemState(), findings: [openFinding], clears: [], loaded: []),
                  live: ["svc:vm"], rules: rules, sampled: sampled, acceptClears: true)
    }
    func clear(_ book: inout IncidentBook, at: Double, sampled: Double?) -> IncidentStep {
        book.step(now: at, evaluation: Evaluation(system: SystemState(), findings: [], clears: [pair], loaded: []),
                  live: ["svc:vm"], rules: rules, sampled: sampled, acceptClears: true)
    }
    let openedCovered = fire(&covered, at: 0, sampled: 60)
    let openedWall = fire(&wall, at: 0, sampled: nil)
    #expect(openedCovered.events.map(\.kind) == openedWall.events.map(\.kind))
    var resolvedAt: Double?
    for minute in 1...8 {
        let at = Double(minute) * 60
        let left = clear(&covered, at: at, sampled: 60)
        let right = clear(&wall, at: at, sampled: nil)
        #expect(left.events.map(\.kind) == right.events.map(\.kind))
        if left.events.contains(where: { $0.kind == .resolve }) { resolvedAt = at }
    }
    #expect(resolvedAt == 360) // Clear starts at the first low minute; 300s of full minutes later.
    let reboundCovered = fire(&covered, at: 420, sampled: 60)
    let reboundWall = fire(&wall, at: 420, sampled: nil)
    #expect(reboundCovered.events.map(\.kind) == [.reopened])
    #expect(reboundCovered.events.map(\.kind) == reboundWall.events.map(\.kind))
    #expect(reboundCovered.events.first?.incidentID == reboundWall.events.first?.incidentID)
}

/// A tick that arrives late while the machine stayed awake is not a sleep. The same 400 MiB
/// burst opens the same incident when the ticks are on time and when they arrive late.
@Test func aLateTickDoesNotHideAMeasuredWrite() throws {
    let burst = UInt64(400) << 20
    func onTime() throws -> [String] {
        let rig = try writerMachine()
        defer { rig.close() }
        rig.boot(bytes: 1 << 20)
        for _ in 0..<6 { rig.tick(mono: 5, wall: 5, bytes: 1 << 20) }
        rig.wrote(burst)
        // Long enough that the minute holding the burst has closed, wherever it sat.
        for _ in 0..<16 { rig.tick(mono: 5, wall: 5, bytes: 1 << 20) }
        return rig.incidentIDs()
    }
    let punctual = try onTime()
    #expect(punctual.contains { $0.hasSuffix("disk_writer") })

    // Journey 6: a 400 MiB burst inside about five seconds, carried by a tick that is behind.
    // The machine was awake the whole time, so the monotonic clock moved with the wall clock.
    // Before the fix the closed minutes had no system-sample timestamp, were marked gaps, and
    // the rule ignored the writes: the same schedules opened [] instead of ["1 disk_writer"].
    for late in [125.0, 300, 3600] {
        let rig = try writerMachine()
        defer { rig.close() }
        rig.boot(bytes: 1 << 20)
        rig.wrote(burst)
        rig.tick(mono: late, wall: late, bytes: 1 << 20)
        #expect(rig.incidentIDs() == punctual, "late by \(late) seconds")
        try checkWriterReport(rig, amount: burst, interval: late, at: rig.start + late)
        for _ in 0..<16 { rig.tick(mono: 5, wall: 5, bytes: 1 << 20) }
        #expect(rig.incidentIDs() == punctual)
    }

    // A few dozen awake-but-irregular schedules. Sleep (wall ahead of the monotonic clock)
    // is not one of them: that is the other clock.
    var state: UInt64 = 0xC0FFEE
    func next() -> UInt64 {
        state = state &* 6364136223846793005 &+ 1
        return state
    }
    let lates = [10.0, 30, 45, 90, 120]
    for n in 0..<36 {
        let rig = try writerMachine()
        defer { rig.close() }
        rig.boot(bytes: 1 << 20)
        let steps = 4 + Int(next() % 5)
        for _ in 0..<steps {
            let gap = lates[Int(next() % UInt64(lates.count))]
            rig.tick(mono: gap, wall: gap, bytes: 1 << 20)
        }
        rig.wrote(burst)
        let late = lates[Int(next() % UInt64(lates.count))]
        rig.tick(mono: late, wall: late, bytes: 1 << 20)
        for _ in 0..<16 { rig.tick(mono: 5, wall: 5, bytes: 1 << 20) }
        let ids = rig.incidentIDs()
        #expect(ids == punctual, "schedule \(n) opened \(ids), on time opened \(punctual)")
    }
}

@Test func productionSampleUsesAwakeTime() {
    let time = SystemProbe().readSystem { UInt64($0.rawValue) }
    #expect(time.mono == UInt64(CLOCK_UPTIME_RAW.rawValue))
    #expect(time.continuous == UInt64(CLOCK_MONOTONIC_RAW.rawValue))
}

@Test func wallCorrectionsDoNotMoveIncidentTime() throws {
    for jump in [-600.0, 600.0] {
        let rig = try machine()
        defer { rig.close() }
        rig.boot(bytes: held)
        rig.minute(bytes: held)
        let pressure = try #require(rig.incidents(.memPressure).first)
        rig.adjustWall(jump)
        rig.minute(bytes: small)
        #expect(rig.daemon.detector.live(pressure.id)?.clearSince == rig.start + 120 + jump)
        for _ in 0..<5 { rig.minute(bytes: small) }
        #expect(rig.daemon.detector.live(pressure.id)?.resolved == rig.start + 420 + jump)
    }
}

@Test(arguments: [2, 5, 10, 15, 30, 60])
func fullyObservedMemoryKeepsReleaseTiming(cadence: Int) throws {
    let rig = try machine(memory: "ok")
    defer { rig.close() }
    let high = ProcessInfo.processInfo.physicalMemory
    rig.boot(bytes: high)
    let step = Double(cadence)
    rig.tick(mono: step, wall: step, bytes: high)
    let incident = try #require(rig.incidents(.memory).first)
    #expect(incident.opened == rig.start + step)
    for _ in 0..<(300 / cadence) { rig.tick(mono: step, wall: step, bytes: small) }
    #expect(rig.daemon.detector.live(incident.id)?.clearSince == rig.start + 2 * step)
    rig.tick(mono: step, wall: step, bytes: small)
    #expect(rig.daemon.detector.live(incident.id)?.resolved == rig.start + 2 * step + 300)
    rig.tick(mono: step, wall: step, bytes: high)
    #expect(rig.incidents(.memory).first?.id == incident.id)
}

@Test func anUnreadPeerCannotHideARunaway() throws {
    let rig = try machine()
    defer { rig.close() }
    rig.kernel.spawn(43, parent: 1, name: "peer")
    rig.boot(bytes: small)
    rig.kernel.procs[43]?.readable = false
    rig.minute(bytes: ProcessInfo.processInfo.physicalMemory)
    #expect(rig.incidents(.memory).count == 1)
}

@Test func unreadMinutesFreezeAnExistingClearUntilTheWorkloadIsRead() throws {
    let rig = try machine()
    defer { rig.close() }
    rig.boot(bytes: held)
    for step in 0..<32 { rig.minute(bytes: bytes(16 + (24.6 - 16) * Double(step) / 31)) }
    let ids = try [RuleName.memGrowth, .memPressure].map { rule in try #require(rig.incidents(rule).first).id }
    rig.minute(bytes: small)
    rig.minute(bytes: small)
    let before = ids.map { rig.daemon.detector.live($0) }
    for _ in 0..<6 { rig.tick(mono: 60, wall: 60, bytes: 0, readable: false) }
    #expect(ids.map { rig.daemon.detector.live($0) } == before)
    for _ in 0..<3 { rig.minute(bytes: small) }
    for id in ids { #expect(rig.daemon.detector.live(id)?.state == .open) }
    rig.minute(bytes: small)
    for id in ids { #expect(rig.daemon.detector.live(id)?.state == .resolved) }
}

@Test(arguments: [300.0, 3600.0])
func aVeryLateSampleStillNamesTheWriterAndItsMeasuredBytes(interval: Double) throws {
    let rig = try writerMachine()
    defer { rig.close() }
    rig.boot(bytes: small)
    let burst: UInt64 = 400 << 20
    rig.wrote(burst)
    rig.tick(mono: interval, wall: interval + 1200, bytes: held)
    rig.tick(mono: 5, wall: 5, bytes: held)
    let response = DaemonAPI(daemon: rig.daemon, disk: { nil }).reply(method: "GET", target: "/v1/health", now: rig.start + interval + 1205)
    let body = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    let late = try #require(body["last_late_sample"] as? [String: Any])
    #expect(late["awake_seconds"] as? Double == interval)
    #expect(late["observed_at"] as? Double == rig.start + interval + 1200)
    #expect(late["top_writer"] as? String == rig.key)
    #expect(late["top_writer_bytes"] as? UInt64 == burst)
    #expect(late["written_bytes"] as? UInt64 == burst)
}

@Test(arguments: [30, 90, 300])
func sparseLevelsStillRevealGrowth(cadence: Int) throws {
    let rig = try machine()
    defer { rig.close() }
    rig.boot(bytes: bytes(16))
    let step = Double(cadence)
    for t in stride(from: cadence, through: 3900, by: cadence) {
        rig.tick(mono: step, wall: step, bytes: t <= 1800 ? bytes(16) : held)
    }
    let growth = try #require(rig.incidents(.memGrowth).first)
    #expect(growth.evidence.numbers["mem_start_bytes"] == Double(bytes(16)))
    for _ in 0..<7 { rig.tick(mono: step, wall: step, bytes: small) }
    for _ in 0..<(360 / cadence) { rig.tick(mono: step, wall: step, bytes: small) }
    #expect(rig.daemon.detector.live(growth.id)?.state == .resolved)
}

@Test func restartFreezesTheClearAndCooldownAtTheirSampledAges() throws {
    let rig = try machine(#", "rules": {"clear_after_seconds": 300, "cooldown_seconds": 120}"#, memory: "ok")
    defer { rig.close() }
    let high = ProcessInfo.processInfo.physicalMemory
    rig.boot(bytes: high)
    rig.minute(bytes: high)
    let id = try #require(rig.incidents(.memory).first).id
    for _ in 0..<5 { rig.minute(bytes: small) }
    rig.adjustWall(3600)
    try rig.restart()
    rig.tick(mono: 59, wall: 59, bytes: small)
    #expect(rig.daemon.detector.live(id)?.state == .open)
    rig.tick(mono: 1, wall: 1, bytes: small)
    #expect(rig.daemon.detector.live(id)?.state == .resolved)
    rig.minute(bytes: small)
    rig.adjustWall(3600)
    try rig.restart()
    rig.minute(bytes: high)
    #expect(rig.incidents(.memory).first?.id == id)
}
@Test func cooldownExpiryUsesOnlyObservedTimeAcrossRestarts() throws {
    for age in [120, 121] {
        let rig = try machine(#", "rules": {"clear_after_seconds": 60, "cooldown_seconds": 120}"#, memory: "ok")
        defer { rig.close() }
        let high = ProcessInfo.processInfo.physicalMemory
        rig.boot(bytes: high)
        rig.minute(bytes: high)
        let id = try #require(rig.incidents(.memory).first).id
        rig.minute(bytes: small)
        rig.minute(bytes: small)
        rig.minute(bytes: small)
        rig.adjustWall(7200)
        try rig.restart()
        rig.tick(mono: Double(age - 60), wall: Double(age - 60), bytes: high)
        let again = try #require(rig.incidents(.memory).first)
        #expect((again.id == id) == (age <= 120))
    }
}

@Test func anAwakeWriterWindowSpansASleepWithoutLosingItsFirstMinute() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_disk_state":"low","force_memory_state":"ok"},
     "rules":{"disk_writer":{"seconds":120,"min_gib":0.05,"written_gib":1000,"free_drop_gib":1000}}}
    """)
    defer { rig.close() }
    rig.boot(bytes: small)
    rig.wrote(400 << 20)
    rig.minute(bytes: small)
    #expect(rig.incidents(.diskWriter).isEmpty)
    rig.tick(mono: 60, wall: 1260, bytes: small)
    let writer = try #require(rig.incidents(.diskWriter).first)
    #expect(writer.evidence.numbers["written_bytes"] == Double(400 << 20))
    #expect(writer.opened == rig.start + 1320)
}

@Test func twoSecondsOnWakeCannotEstablishSustainedPressure() throws {
    let rig = try SleepMachine(config: #"{"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false}}"#)
    defer { rig.close() }
    let detector = rig.daemon.detector
    func record(_ at: Int64, pressure: Int, slept: Bool = false) {
        detector.record(SysSample(ts: at, cpu: pressure > 1 ? 99 : 1, gpu: 0, net: 0, diskIO: 0, mem: 50,
                                  memPressure: pressure, swapBytes: 0, diskFreeBytes: 300 << 30, diskUsed: 20,
                                  netBytes: 0, diskBytes: 0), awake: 2)
        detector.observeMemory([], awake: 2, slept: slept)
    }
    record(60, pressure: 1)
    record(1260, pressure: 4, slept: true)
    // The public sample summary still follows 0.14.0. An incident needs awake evidence.
    #expect(detector.pressure(at: 1260).memory == .critical)
    #expect(detector.pressure(at: 1260).cpu == .busy)
    func judge(_ at: Int64, seconds: Double) {
        var batch = FoldBatch(minute: at)
        batch.liveKinds = ["svc:vm": "svc"]
        batch.detection = ["svc:vm": WorkloadFold(cpuNs: UInt64(seconds * 1e9), memBytes: held)]
        batch.ruleMinutes = [RuleMinuteRow(rule: 0, cpuMs: Int64(seconds * 1000), writtenKB: 0, memMBSeconds: 0)]
        detector.fold(now: Double(at), seconds: seconds, batch: batch) { _, _, _ in [] }
    }
    judge(1260, seconds: 2)
    #expect(detector.openIncidents().isEmpty)
    for t in stride(from: Int64(1262), through: 1320, by: 2) { record(t, pressure: 4) }
    judge(1320, seconds: 60)
    #expect(detector.openIncidents().map(\.rule) == [.memPressure])
    for t in stride(from: Int64(1322), through: 1560, by: 2) { record(t, pressure: 4) }
    judge(1560, seconds: 240)
    #expect(detector.openIncidents().contains { $0.rule == .cpuContention })
}

@Test func restartingWithinAWriterWindowDoesNotEraseMeasuredWrites() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_disk_state":"low","force_memory_state":"ok"},
     "rules":{"disk_writer":{"seconds":120,"min_gib":0.05,"written_gib":1000,"free_drop_gib":1000}}}
    """)
    defer { rig.close() }
    rig.boot(bytes: small)
    rig.wrote(400 << 20)
    rig.minute(bytes: small)
    rig.adjustWall(3600)
    try rig.restart()
    rig.minute(bytes: small)
    let writer = try #require(rig.incidents(.diskWriter).first)
    #expect(writer.evidence.numbers["written_bytes"] == Double(400 << 20))
    #expect(writer.opened == rig.start + 3720)
}

/// A single named workload, an unrelated reader and a counter with a known delta.
/// The reference knows the last verdict and awake seconds, never folds or wall dates.
/// Eight independent groups bound concurrent SQLite writers and process-list workers.
@Test(arguments: 0..<8)
func generatedAwakeIncidentHistories(shard: Int) throws {
    var seeds = Array(UInt64(shard * 32)..<UInt64(shard * 32 + 32))
    if shard == 0 {
        let extra = UInt64.random(in: .min ... .max)
        print("T89 seed \(extra)")
        seeds.append(extra)
    }
    for seed in seeds {
        var state = seed
        func draw(_ n: Int) -> Int {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return Int((state >> 32) % UInt64(n))
        }
        let rig = try SleepMachine(config: """
        {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
         "dev":{"force_memory_state":"ok"},"rules":{"clear_after_seconds":120,"cooldown_seconds":180}}
        """)
        defer { rig.close() }
        let other: Int32 = 43
        rig.kernel.spawn(other, parent: 1, name: "other")
        rig.kernel.procs[other]?.mem = small
        rig.kernel.spawn(44, parent: 1, name: "writer")
        rig.boot(bytes: small)
        var open = false
        var clearing: Int?
        var lastID: Int64?
        var sinceResolution = 0
        var settle = 0
        var trace: [String] = []
        var writerTotal: UInt64 = 0
        for step in 0..<16 {
            let action = draw(10)
            let awake = [2, 5, 30, 60, 90, 300][draw(6)]
            let slept = action == 0
            let absent = action == 1
            let unread = action == 2
            let large = action >= 7
            if step == 8 && seed.isMultiple(of: 4) {
                try rig.restart()
                trace.append("restart")
            }
            if action == 3 { rig.adjustWall(draw(2) == 0 ? -600 : 600) }
            if absent { rig.kernel.exitAndReap(rig.pid) }
            else if rig.kernel.procs[rig.pid] == nil { rig.kernel.spawn(rig.pid, parent: 1, name: "vm") }
            rig.kernel.procs[other]?.readable = action != 8
            // A separate always-readable counter gives an independent oracle for
            // the late-sweep report, including a reading spanning both sleep and load.
            let bytesWritten = UInt64(step + 1) << 20
            writerTotal += bytesWritten
            rig.kernel.procs[44]?.written = writerTotal
            let size = large ? ProcessInfo.processInfo.physicalMemory : small
            rig.tick(mono: Double(awake), wall: Double(awake + (slept ? 1200 : 0)), bytes: size, readable: !unread)
            trace.append("\(action)/\(awake)")
            sinceResolution += awake
            if slept { settle = 60 }
            let frozen = settle > 0
            settle = max(0, settle - awake)
            let wasOpen = open
            let opening = !open && large
            if large {
                open = true
                clearing = nil
            } else if open && absent {
                open = false
            } else if open && !unread && !frozen {
                clearing = clearing.map { $0 + awake } ?? 0
                if let clearing, clearing >= 120 { open = false }
            }
            let current = rig.daemon.detector.openIncidents().filter { $0.rule == .memory }
            let context = "seed \(seed), step \(step), \(trace)"
            if awake > 60 {
                let response = DaemonAPI(daemon: rig.daemon, disk: { nil }).reply(method: "GET", target: "/v1/health", now: rig.start)
                let body = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
                let late = body["last_late_sample"] as? [String: Any]
                #expect(late?["written_bytes"] as? UInt64 == bytesWritten, "\(context)")
                #expect(late?["awake_seconds"] as? Int == awake, "\(context)")
            }
            guard current.count == (open ? 1 : 0) else {
                Issue.record("Expected open \(open), got \(current.count): \(context)")
                return
            }
            if let item = current.first {
                if let lastID {
                    let reuse = !opening || sinceResolution <= 180
                    #expect((item.id == lastID) == reuse, "\(context)")
                }
                #expect((item.clearSince != nil) == (clearing != nil), "\(context)")
                lastID = item.id
                sinceResolution = 0
            } else if wasOpen {
                clearing = nil
                sinceResolution = 0
            }
        }
    }
}

private func checkWriterReport(_ rig: SleepMachine, amount: UInt64, interval: Double, at now: Double) throws {
    let api = DaemonAPI(daemon: rig.daemon, disk: { nil })
    let response = api.reply(method: "GET", target: "/v1/incidents?state=open&workload=\(rig.key)", now: now)
    let body = try #require(JSONSerialization.jsonObject(with: response.body) as? [String: Any])
    let rows = try #require(body["incidents"] as? [[String: Any]])
    let writers = rows.filter { $0["rule"] as? String == "disk_writer" }
    #expect(writers.count == 1)
    let evidence = try #require(writers.first?["evidence"] as? [String: Any])
    let numbers = try #require(evidence["numbers"] as? [String: Double])
    #expect(numbers["written_bytes"] == Double(amount))
    #expect(evidence["window"] as? Double == interval)
    #expect((evidence["finding"] as? String)?.contains("awake") == true)
    let processes = try #require(evidence["processes"] as? [[String: Any]])
    #expect(processes.first?["written_bytes"] as? UInt64 == amount)
    #expect(rig.daemon.detector.openIncidents().allSatisfy { $0.rule != .unattributed })
}

@Test(arguments: [300.0, 3600.0])
func aLateWriterOpensAtObservationAndRefreshesTheSameIncident(seconds: Double) throws {
    let rig = try writerMachine()
    defer { rig.close() }
    rig.boot(bytes: small)
    let burst: UInt64 = 400 << 20
    rig.wrote(burst)
    rig.tick(mono: seconds, wall: seconds, bytes: small)
    let first = try #require(rig.incidents(.diskWriter).first)
    #expect(first.opened == rig.start + seconds)
    rig.wrote(3 * burst)
    rig.tick(mono: seconds, wall: seconds + 1200, bytes: small)
    #expect(rig.incidents(.diskWriter).map(\.id) == [first.id])
    try checkWriterReport(rig, amount: 2 * burst, interval: seconds, at: rig.start + 2 * seconds + 1200)
    try rig.restart()
    #expect(rig.daemon.database.incidents(openOnly: false, workload: nil, limit: 20).map(\.id) == [first.id])
}

@Test func productionWriterThresholdSurvivesATwoHourTick() throws {
    for late in [false, true] {
        let rig = try SleepMachine(config: """
        {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},"dev":{"force_memory_state":"ok"}}
        """)
        defer { rig.close() }
        rig.boot(bytes: small)
        rig.minute(bytes: small)
        let burst: UInt64 = 20 << 30
        rig.wrote(burst)
        rig.freeBytes -= 10 << 30
        let elapsed = late ? 7200.0 : 60
        rig.tick(mono: elapsed, wall: elapsed, bytes: small)
        #expect(rig.incidents(.diskWriter).count == 1, "late=\(late)")
        if late { try checkWriterReport(rig, amount: burst, interval: elapsed, at: rig.start + 7260) }
    }
}

/// The CPU journey's burner is the only in-scope workload. That makes its
/// share 100%, even on the first busy reading after the daemon starts.
@Test func aBusyTickDoesNotEstablishFiveMinutesOfContention() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "scope":{"only":["svc:vm"]},"dev":{"force_memory_state":"ok"},
     "rules":{"cpu_runaway":{"cores":0.2,"seconds":20}}}
    """)
    defer { rig.close() }
    rig.busy = 100
    rig.boot(bytes: small)
    rig.kernel.burn(rig.pid, 6_000_000_000)
    rig.tick(mono: 6, wall: 6, bytes: small)
    #expect(rig.incidents(.cpuRunaway).count == 1)
    #expect(rig.incidents(.cpuContention).isEmpty)
    for _ in 0..<59 { rig.tick(mono: 5, wall: 5, bytes: small) }
    rig.kernel.burn(rig.pid, 6_000_000_000)
    rig.tick(mono: 6, wall: 6, bytes: small)
    #expect(rig.incidents(.cpuContention).count == 1)
}

@Test func aBusyFinishDoesNotOverrideAQuietHostWindow() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_memory_state":"ok"},"rules":{"cpu_busy_seconds":60}}
    """)
    defer { rig.close() }
    rig.boot(bytes: small)
    for _ in 0..<6 { rig.tick(mono: 5, wall: 5, bytes: small) }
    rig.busy = 100
    rig.kernel.burn(rig.pid, UInt64(ProcessInfo.processInfo.processorCount) * 30_000_000_000)
    rig.tick(mono: 30, wall: 30, bytes: small)
    #expect(rig.incidents(.cpuContention).isEmpty)
}

@Test func aLateCpuTotalNamesTheWorkloadWithoutClaimingContinuousUse() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_memory_state":"ok"},"rules":{"cpu_busy_seconds":60,
     "cpu_runaway":{"cores":2,"seconds":60}}}
    """)
    defer { rig.close() }
    rig.boot(bytes: small)
    rig.kernel.burn(rig.pid, 120_000_000_000)
    rig.tick(mono: 300, wall: 300, bytes: small)
    let runaway = try #require(rig.incidents(.cpuRunaway).first)
    #expect(runaway.evidence.numbers["cpu_seconds"] == 120)
    #expect(runaway.evidence.window == 300)
    #expect(!runaway.evidence.finding.contains("without a break"))
    #expect(rig.incidents(.cpuContention).isEmpty)
    rig.busy = 100
    rig.kernel.burn(rig.pid, UInt64(ProcessInfo.processInfo.processorCount) * 200_000_000_000)
    rig.tick(mono: 300, wall: 300, bytes: small)
    let contention = try #require(rig.incidents(.cpuContention).first)
    #expect(contention.evidence.window == 300)
    #expect(contention.evidence.finding.contains("awake"))
}

@Test func lateCpuTimeCanIdentifyAnIdleOrphan() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_memory_state":"ok"},"rules":{"orphan":{"idle_seconds":60,"min_cores":1}}}
    """)
    defer { rig.close() }
    rig.boot(bytes: small)
    rig.minute(bytes: small)
    var batch = FoldBatch(minute: Int64(rig.start))
    batch.liveKinds = [rig.key: "agent"]
    batch.detection = [rig.key: WorkloadFold()]
    rig.daemon.detector.fold(now: rig.start + 60, seconds: 60, batch: batch) { _, _, _ in [] }
    rig.kernel.burn(rig.pid, 60_000_000_000)
    rig.tick(mono: 300, wall: 300, bytes: small)
    let orphan = try #require(rig.incidents(.orphan).first)
    #expect(orphan.evidence.numbers["cpu_seconds"] == 60)
    #expect(orphan.evidence.window == 300)
}

@Test func lateTotalsRefreshAPunctualWriterWithoutAnotherAlert() throws {
    let rig = try writerMachine()
    defer { rig.close() }
    rig.boot(bytes: small)
    let burst: UInt64 = 400 << 20
    rig.wrote(burst)
    for _ in 0..<12 { rig.tick(mono: 5, wall: 5, bytes: small) }
    let first = try #require(rig.incidents(.diskWriter).first)
    rig.wrote(2 * burst)
    rig.tick(mono: 3600, wall: 3600, bytes: small)
    #expect(rig.incidents(.diskWriter).map(\.id) == [first.id])
    #expect(rig.incidents(.diskWriter).first?.opened == first.opened)
    try checkWriterReport(rig, amount: burst, interval: 3600, at: rig.start + 3660)
}

/// 0.14 stored wall dates for clearing and resolved incidents. It had no
/// checkpoint for awake time, driver idle, settle or the per-workload window.
@Test func upgradeImportsReleaseDatesAndStartsOnlyUnknownWindowsEmpty() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_memory_state":"warn","force_disk_state":"low"},
     "rules":{"orphan":{"idle_seconds":120},"disk_writer":{"seconds":120},"cpu_runaway":{"seconds":120}}}
    """)
    defer { rig.close() }
    let evidence = Evidence(window: 60, finding: "Before upgrade", numbers: [:])
    let recent = try #require(Incident(id: 41, workload: "svc:large", rule: .memPressure, severity: .warn,
                                      state: .resolved, opened: rig.start - 5000, resolved: rig.start - 3540,
                                      evidence: evidence))
    let clearing = try #require(Incident(id: 42, workload: "svc:tiny", rule: .memGrowth, severity: .warn,
                                        opened: rig.start - 500, clearSince: rig.start - 240, evidence: evidence))
    let expired = try #require(Incident(id: 43, workload: "svc:busy", rule: .cpuRunaway, severity: .warn,
                                       state: .resolved, opened: rig.start - 5000, resolved: rig.start - 4000,
                                       evidence: evidence))
    try rig.daemon.database.saveIncidents([recent, clearing, expired], events: [])
    #expect(rig.daemon.database.meta("incident_timing") == nil)
    #expect(try rig.daemon.database.incidentFolds().isEmpty)
    try rig.restart()
    #expect(rig.daemon.database.meta("incident_timing") != nil)
    // Restart before the first fold. A wall step must not revive the expired
    // CPU cooldown or discard the four minutes of clear already held.
    let shift = -1800.0
    rig.adjustWall(shift)
    try rig.restart()
    let detector = rig.daemon.detector
    for minute in 1...3 {
        let end = Int64(rig.start + shift) + Int64(60 * minute)
        detector.record(SysSample(ts: end, cpu: 20, gpu: 0, net: 0, diskIO: 0, mem: 50, memPressure: 1,
                                  swapBytes: 0, diskFreeBytes: 40 << 30, diskUsed: 90, netBytes: 0, diskBytes: 0))
        var batch = FoldBatch(minute: end - 60)
        batch.liveKinds = ["svc:large":"svc", "svc:tiny":"svc", "agent:orphan":"agent", "svc:busy":"svc"]
        batch.detection = [
            "svc:large": WorkloadFold(memBytes: ProcessInfo.processInfo.physicalMemory / 4, procs: 1),
            "svc:tiny": WorkloadFold(memBytes: small, procs: 1),
            "agent:orphan": WorkloadFold(memBytes: 3 << 30, procs: 1),
            "svc:busy": WorkloadFold(cpuNs: 180_000_000_000, memBytes: low, writtenBytes: 600 << 20, procs: 1)
        ]
        detector.fold(now: Double(end), seconds: 60, batch: batch) { _, _, _ in [] }
        let open = detector.openIncidents()
        if minute == 1 {
            #expect(open.first { $0.rule == .memPressure }?.id == recent.id)
            #expect(detector.live(clearing.id)?.resolved == Double(end))
        }
        #expect(open.contains { $0.rule == .orphan } == (minute == 3))
        #expect(open.contains { $0.rule == .diskWriter } == (minute >= 2))
        #expect(open.contains { $0.rule == .cpuRunaway && $0.id > expired.id } == (minute >= 2))
    }
}

/// Replay through Detector.fold, including the driver and incident book. Shorter
/// windows allow every rule to recur within the release's one-hour cooldown.
@Test func fourFullyObservedRulesMatchTheRelease() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-parity-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("config.json")
    try """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_disk_state":"low"},
     "rules":{"mem_growth":{"seconds":180},"cpu_runaway":{"seconds":180},
              "disk_writer":{"seconds":180},"orphan":{"idle_seconds":120}}}
    """.write(to: path, atomically: true, encoding: .utf8)
    let start: Int64 = 1_800_000_000
    var events: [String: [String]] = [:]
    let detector = Detector(configFile: ConfigFile(path: path.path, development: true, home: root.path),
                            development: true, home: root.path, ncpu: 16, ramBytes: 128 << 30,
                            tickSeconds: 5, stored: ([], [], 1), persist: { rows, changes in
        for event in changes {
            guard let row = rows.first(where: { $0.id == event.incidentID }) else {
                Issue.record("Event without a changed incident")
                continue
            }
            let minute = (Int64(event.ts) - start) / 60
            events[row.rule.rawValue, default: []].append("\(event.kind.rawValue)@\(minute)#\(row.id)")
        }
    })
    for minute in 1...16 {
        let end = start + Int64(minute * 60)
        for t in stride(from: end - 55, through: end, by: 5) {
            detector.record(SysSample(ts: t, cpu: 20, gpu: 0, net: 0, diskIO: 0, mem: 50, memPressure: 1,
                                      swapBytes: 0, diskFreeBytes: 40 << 30, diskUsed: 90, netBytes: 0, diskBytes: 0))
        }
        let busy = minute <= 4 || minute >= 13
        let level = busy ? [12, 16, 21, 24][(minute - 1) % 4] : 1
        var batch = FoldBatch(minute: end - 60)
        batch.liveKinds = ["agent:worker": "agent"]
        batch.detection = ["agent:worker": WorkloadFold(cpuNs: busy ? 180_000_000_000 : 0,
                                                       memBytes: UInt64(level) << 30,
                                                       writtenBytes: busy ? 1 << 30 : 0, procs: 1)]
        detector.fold(now: Double(end), seconds: 60, batch: batch) { _, _, _ in [] }
    }
    // Captured on v0.14.0 (f166931). Include the id to distinguish reopen from a new alert.
    #expect(events == [
        "orphan": ["opened@3#1", "resolve@11#1", "reopened@13#1"],
        "cpu_runaway": ["opened@3#2", "resolve@10#2", "reopened@15#2"],
        "mem_growth": ["opened@3#3", "resolve@10#3", "reopened@14#3"],
        "disk_writer": ["opened@3#4", "resolve@12#4", "reopened@13#4"]
    ])
}

/// Put a burst in the final tick of a fully sampled minute. After its agent
/// exits, the child is eligible for all four rules. Set the CPU thresholds
/// to 5% of one busy minute so the same burst fits in one five-second tick.
@Test(arguments: [99, 100, 101])
func counterDetectionIsMonotonicInLateness(percent: Int) throws {
    let cores = Double(ProcessInfo.processInfo.processorCount) / 20
    let cpu = UInt64(ProcessInfo.processInfo.processorCount * 3 * percent) * 10_000_000
    let written = UInt64(400 * percent / 100) << 20
    let config = """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_disk_state":"low","force_memory_state":"ok"},
     "rules":{"cpu_busy_seconds":60,"cpu_contention":{"share":0.05},
              "cpu_runaway":{"seconds":60,"cores":\(cores)},
              "orphan":{"idle_seconds":60,"min_cores":\(cores)},
              "disk_writer":{"seconds":60,"min_gib":0.390625,"written_gib":1000}}}
    """
    func read(_ gap: Int) throws -> [RuleName: Evidence] {
        let rig = try SleepMachine(config: config)
        defer { rig.close() }
        rig.busy = 100
        rig.kernel.spawn(41, parent: 1, name: "codex")
        rig.kernel.spawn(rig.pid, parent: 41, name: "worker")
        rig.boot(bytes: small)
        rig.kernel.exitAndReap(41)
        // The driver went away before the first fold. Its idle window
        // completes in this tick, including the open minute's first 55 s.
        for _ in 0..<23 { rig.tick(mono: 5, wall: 5, bytes: small) }
        rig.wrote(written)
        rig.kernel.burn(rig.pid, cpu)
        rig.tick(mono: Double(gap), wall: Double(gap), bytes: small)
        let rows = rig.daemon.detector.openIncidents().filter { $0.workload == rig.key }
        return Dictionary(uniqueKeysWithValues: rows.map { ($0.rule, $0.evidence) })
    }
    let baseline = try read(5)
    let rules: Set<RuleName> = [.diskWriter, .cpuRunaway, .cpuContention, .orphan]
    try #require(Set(baseline.keys) == (percent < 100 ? [] : rules))
    var seed: UInt64 = 0xC0FFEE
    var gaps = Set([6, 59, 60, 61])
    for band in 0..<4 {
        for _ in 0..<4 {
            seed = seed &* 6364136223846793005 &+ 1
            gaps.insert(6 + 60 * band + Int((seed >> 32) % 54))
        }
    }
    for gap in gaps.sorted() {
        let delayed = try read(gap)
        let context = "\(percent)% of threshold, \(gap)s gap"
        #expect(Set(delayed.keys) == Set(baseline.keys), "\(context)")
        for (rule, evidence) in delayed {
            let counter = rule == .diskWriter ? "written_bytes" : "cpu_seconds"
            let expected = rule == .diskWriter ? Double(written) : Double(cpu) / 1e9
            #expect(evidence.numbers[counter] == expected, "\(context), \(rule)")
            #expect(evidence.window == Double(gap), "\(context), \(rule)")
            #expect(evidence.finding.contains("Sampling was late"), "\(context), \(rule)")
        }
    }
}

/// Production volume clause, including the last second before the next
/// minute, the hour boundary and a slow write across two hours.
@Test func aWriterReportsTheWholeDeltaAtAnyPhaseOfTheHour() throws {
    for gib in [19, 20, 23, 25] {
        let amount = UInt64(gib) << 30
        for gap in [5, 6, 359, 3599, 3600, 3601, 7200] {
            let rig = try SleepMachine(config: """
            {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
             "dev":{"force_memory_state":"ok"}}
            """)
            defer { rig.close() }
            rig.boot(bytes: small)
            // Close the punctual burst on a minute boundary. Start delayed
            // sweeps just after a fold, as in the 359 and 3599 second reports.
            for _ in 0..<(gap == 5 ? 11 : 12) { rig.tick(mono: 5, wall: 5, bytes: small) }
            rig.wrote(amount)
            rig.freeBytes -= 10 << 30
            rig.tick(mono: Double(gap), wall: Double(gap), bytes: small)
            let writer = rig.incidents(.diskWriter).first
            let context = "\(gib) GiB, \(gap)s gap"
            #expect((writer != nil) == (gib >= 20), "\(context)")
            if let writer {
                #expect(writer.evidence.numbers["written_bytes"] == Double(amount), "\(context)")
                if gap > 5 { #expect(writer.evidence.window == Double(gap), "\(context)") }
            }
        }
    }
}

@Test func fourHoursOfOneCoreAreReportedAsATotal() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},"dev":{"force_memory_state":"ok"}}
    """)
    defer { rig.close() }
    rig.boot(bytes: small)
    rig.kernel.burn(rig.pid, 14_400_000_000_000)
    rig.tick(mono: 14400, wall: 14400, bytes: small)
    let rows = rig.daemon.detector.openIncidents()
    #expect(rows.map(\.rule) == [.cpuRunaway])
    let evidence = try #require(rows.first?.evidence)
    #expect(evidence.numbers["cpu_seconds"] == 14400)
    #expect(evidence.numbers["cpu_cores"] == 1)
    #expect(evidence.finding.contains("240 awake minutes"))
    #expect(!evidence.finding.contains("without a break"))
}

@Test func theMinuteCanQualifyWhenNeitherLateDeltaDoes() throws {
    let rig = try SleepMachine(config: """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},
     "dev":{"force_disk_state":"ok","force_memory_state":"ok"}}
    """)
    defer { rig.close() }
    rig.boot(bytes: small)
    rig.tick(mono: 5, wall: 5, bytes: small)
    rig.wrote(10 << 30)
    rig.freeBytes -= 5 << 30
    rig.tick(mono: 25, wall: 25, bytes: small)
    #expect(rig.incidents(.diskWriter).isEmpty)
    rig.wrote(20 << 30)
    rig.freeBytes -= 5 << 30
    rig.tick(mono: 30, wall: 30, bytes: small)
    let writer = try #require(rig.incidents(.diskWriter).first)
    #expect(writer.evidence.numbers["written_bytes"] == Double(20 << 30))
    #expect(writer.evidence.window == RuleConfig().diskWriterSeconds)
}
