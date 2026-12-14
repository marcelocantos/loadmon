// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let gib: UInt64 = 1 << 30
private let now = 1_800_000_000.0
private let step = 60.0
private let ncpu = 16
private let ram: UInt64 = 128 * gib
private let thread = "t3:00000000-0000-4000-8000-000000000001"
private let session = "claude:00000000-0000-4000-8000-000000000002"

/// Folds ending at `now`, oldest first. `load` gives each workload's fold for a fold index (0 = oldest).
private func folds(_ count: Int, systemCores: Double = 4, _ load: (Int) -> [String: WorkloadFold]) -> [FoldPoint] {
    (0..<count).map { index in
        FoldPoint(ts: now - Double(count - 1 - index) * step, seconds: step,
                  systemCPUNs: UInt64(systemCores * step * 1e9), workloads: load(index))
    }
}

private func cores(_ value: Double) -> UInt64 { UInt64(value * step * 1e9) }

/// Five-second samples over the last `seconds`.
private func samples(_ seconds: Double, cpu: Double = 20, pressure: Int = 1, free: UInt64 = 500 * gib,
                     freeAt: ((Double) -> UInt64)? = nil) -> [SysPoint] {
    stride(from: now - seconds, through: now, by: 5).map { ts in
        SysPoint(ts: ts, cpu: cpu, mem: 50, memPressure: pressure, swapBytes: 0, diskFreeBytes: freeAt?(ts) ?? free)
    }
}

private func input(samples: [SysPoint] = samples(3600), folds: [FoldPoint], kinds: [String: String],
                   drivers: [String: DriverState] = [:], rules: RuleConfig = RuleConfig(),
                   scope: ScopeConfig = ScopeConfig(), levelSince: Double? = nil) -> RuleInput {
    RuleInput(now: now, samples: samples, folds: folds, kinds: kinds, drivers: drivers, ncpu: ncpu, ramBytes: ram,
              tickSeconds: 5, rules: rules, scope: scope, levelSince: levelSince)
}

private func rules(_ evaluation: Evaluation, _ key: String?) -> [RuleName] {
    evaluation.findings.filter { $0.workload == key }.map(\.rule)
}

@Test func orphanFiresOnlyForAnIdleOrGoneDriverWithLoad() {
    let loadFolds = folds(10) { _ in [thread: WorkloadFold(cpuNs: cores(0.5)), session: WorkloadFold(cpuNs: cores(0.5))] }
    let kinds = [thread: "t3", session: "claude", "app:Chrome": "app"]
    let idle = Rules.evaluate(input(folds: loadFolds, kinds: kinds,
                                    drivers: [thread: .idle(since: now - 700), session: .gone(since: now - 601)]))
    #expect(rules(idle, thread) == [.orphan])
    #expect(rules(idle, session) == [.orphan])
    #expect(idle.findings.first { $0.workload == thread }?.evidence.finding.contains("idle for 11 min") == true)
    #expect(idle.loaded.contains(thread))

    // Not idle long enough, active, unknown, or no driver at all (an app): no finding.
    for driver in [DriverState.idle(since: now - 300), .active, .unknown] {
        let evaluation = Rules.evaluate(input(folds: loadFolds, kinds: kinds, drivers: [thread: driver]))
        #expect(rules(evaluation, thread).isEmpty)
        // Driver activity alone does not clear it: the load half is still true.
        #expect(!evaluation.clears.contains(PairKey(workload: thread, rule: .orphan)))
    }
    #expect(rules(idle, "app:Chrome").isEmpty)

    // Holding 2 GiB counts as load too; dropping both clears.
    let memory = folds(10) { _ in [thread: WorkloadFold(memBytes: 3 * gib)] }
    #expect(rules(Rules.evaluate(input(folds: memory, kinds: kinds, drivers: [thread: .idle(since: now - 700)])), thread) == [.orphan])
    let quiet = Rules.evaluate(input(folds: folds(10) { _ in [:] }, kinds: kinds, drivers: [thread: .idle(since: now - 700)]))
    #expect(quiet.clears.contains(PairKey(workload: thread, rule: .orphan)))
}

@Test func cpuContentionNeedsABusyMachineAndHalfItsCPU() {
    let busy = samples(3600, cpu: 92)
    let heavy = folds(10, systemCores: 10) { _ in [thread: WorkloadFold(cpuNs: cores(6))] }
    let fires = Rules.evaluate(input(samples: busy, folds: heavy, kinds: [thread: "t3"]))
    #expect(fires.system.cpu == .busy)
    #expect(rules(fires, thread) == [.cpuContention])
    #expect(fires.findings.first?.evidence.finding.contains("60% of it") == true)

    let light = folds(10, systemCores: 10) { _ in [thread: WorkloadFold(cpuNs: cores(4))] }
    let below = Rules.evaluate(input(samples: busy, folds: light, kinds: [thread: "t3"]))
    #expect(rules(below, thread).isEmpty)
    #expect(below.clears.contains(PairKey(workload: thread, rule: .cpuContention)))

    let idleMachine = Rules.evaluate(input(samples: samples(3600, cpu: 50), folds: heavy, kinds: [thread: "t3"]))
    #expect(rules(idleMachine, thread).isEmpty)
}

@Test func cpuRunawayNeedsEveryFoldOfTheWindow() {
    let steady = folds(120) { _ in [thread: WorkloadFold(cpuNs: cores(2.5))] }
    #expect(rules(Rules.evaluate(input(folds: steady, kinds: [thread: "t3"])), thread) == [.cpuRunaway])

    let dip = folds(120) { index in [thread: WorkloadFold(cpuNs: cores(index == 60 ? 1 : 2.5))] }
    let broken = Rules.evaluate(input(folds: dip, kinds: [thread: "t3"]))
    #expect(rules(broken, thread).isEmpty)
    #expect(broken.clears.contains(PairKey(workload: thread, rule: .cpuRunaway)))

    // Less history than the window (a fresh start) proves nothing.
    let short = folds(100) { _ in [thread: WorkloadFold(cpuNs: cores(2.5))] }
    #expect(rules(Rules.evaluate(input(folds: short, kinds: [thread: "t3"])), thread).isEmpty)
}

@Test func consecutiveMinuteFoldsCoverAnEightySecondRunaway() {
    var config = RuleConfig()
    config.runawaySeconds = 80
    config.runawayCores = 2
    // Two minute folds. The older one starts 40s before the window and overlaps it by 20s.
    let steady = folds(2) { _ in [thread: WorkloadFold(cpuNs: cores(2.5))] }
    #expect(rules(Rules.evaluate(input(folds: steady, kinds: [thread: "t3"], rules: config)), thread) == [.cpuRunaway])
}

@Test func anOverlappingFoldIsProRatedAtTheWindowEdge() {
    var config = RuleConfig()
    config.runawaySeconds = 80
    config.runawayCores = 2
    // The older minute is 6 cores, but only its last 20s are inside the 80s window.
    // (6 * 20 + 2 * 60) / 80 = 3 cores. Counting that whole minute would read 6.
    let points = folds(2) { index in [thread: WorkloadFold(cpuNs: cores(index == 0 ? 6 : 2))] }
    let fired = Rules.evaluate(input(folds: points, kinds: [thread: "t3"], rules: config))
    let rate = fired.findings.first { $0.rule == .cpuRunaway }?.evidence.numbers["cpu_cores"] ?? -1
    #expect(abs(rate - 3) < 1e-9)

    // 30 GiB in that same older minute. A third of it, 10 GiB, is inside the window,
    // under the 20 GiB line. The whole minute would clear the line.
    config = RuleConfig()
    config.diskWriterSeconds = 80
    config.diskWriterWrittenGiB = 20
    config.diskWriterFreeDropGiB = 0.1
    let wrote = folds(2) { index in [thread: WorkloadFold(writtenBytes: index == 0 ? 30 * gib : 0)] }
    let falling = samples(3600) { ts in UInt64(400 * Double(gib) - (ts - (now - 3600)) / 3600 * 12 * Double(gib)) }
    let quiet = Rules.evaluate(input(samples: falling, folds: wrote, kinds: [thread: "t3"], rules: config))
    #expect(quiet.system.disk == .ok)
    #expect(rules(quiet, thread).isEmpty)
}

@Test func aGapInTheWindowIsNotCovered() {
    var config = RuleConfig()
    config.runawaySeconds = 80
    config.runawayCores = 2
    // The minute ending at now - 60 overlaps the window by 20s. The next fold is only the last
    // 20s, so 40s in the middle is missing. Each fold's full length sums to 80 and would look
    // covered; the time actually inside the window is 40s.
    let minute = 60.0
    let tail = 20.0
    let load = 2.5
    let older = FoldPoint(ts: now - minute, seconds: minute, systemCPUNs: UInt64(4 * minute * 1e9),
                          workloads: [thread: WorkloadFold(cpuNs: UInt64(load * minute * 1e9))])
    let newer = FoldPoint(ts: now, seconds: tail, systemCPUNs: UInt64(4 * tail * 1e9),
                          workloads: [thread: WorkloadFold(cpuNs: UInt64(load * tail * 1e9))])
    let broken = Rules.evaluate(input(folds: [older, newer], kinds: [thread: "t3"], rules: config))
    #expect(rules(broken, thread).isEmpty)
    #expect(broken.clears.contains(PairKey(workload: thread, rule: .cpuRunaway)))
}

@Test func memPressureNamesTheLargestWorkloadAndFollowsTheMemoryState() {
    let held = folds(3) { _ in [thread: WorkloadFold(memBytes: 20 * gib), session: WorkloadFold(memBytes: 14 * gib)] }
    let kinds = [thread: "t3", session: "claude"]
    let warn = Rules.evaluate(input(samples: samples(3600, pressure: 2), folds: held, kinds: kinds))
    #expect(warn.system.memory == .warn)
    #expect(rules(warn, thread) == [.memPressure])
    #expect(rules(warn, session).isEmpty)
    #expect(warn.findings.first?.severity == .warn)

    let critical = Rules.evaluate(input(samples: samples(3600, pressure: 4), folds: held, kinds: kinds))
    #expect(critical.system.memory == .critical)
    #expect(critical.findings.first { $0.rule == .memPressure }?.severity == .critical)

    // Pressure that came and went within the window is not a state.
    var flicker = samples(3600, pressure: 2)
    flicker[flicker.count - 3].memPressure = 1
    #expect(Rules.evaluate(input(samples: flicker, folds: held, kinds: kinds)).system.memory == .ok)

    // Under 10% of RAM: no finding even when largest.
    let small = folds(3) { _ in [thread: WorkloadFold(memBytes: 8 * gib)] }
    #expect(rules(Rules.evaluate(input(samples: samples(3600, pressure: 2), folds: small, kinds: kinds)), thread).isEmpty)
}

@Test func memGrowthNeedsASteadyRiseToAHighFootprint() {
    let rising = folds(31) { index in [thread: WorkloadFold(memBytes: UInt64((9 + Double(index) * 0.4) * Double(gib)))] }
    let fires = Rules.evaluate(input(folds: rising, kinds: [thread: "t3"]))
    #expect(rules(fires, thread) == [.memGrowth])
    #expect(fires.findings.first?.evidence.finding.hasPrefix("Memory in this workload grew from 9.") == true)

    // A fall of more than 10% between rows breaks the rise, and clears.
    let dropped = folds(31) { index in
        [thread: WorkloadFold(memBytes: index == 30 ? 17 * gib : UInt64((9 + Double(index) * 0.4) * Double(gib)))]
    }
    let broken = Rules.evaluate(input(folds: dropped, kinds: [thread: "t3"]))
    #expect(rules(broken, thread).isEmpty)
    #expect(broken.clears.contains(PairKey(workload: thread, rule: .memGrowth)))

    // Still high and steady but not rising enough: neither fires nor clears.
    let flat = folds(31) { _ in [thread: WorkloadFold(memBytes: 20 * gib)] }
    let neither = Rules.evaluate(input(folds: flat, kinds: [thread: "t3"]))
    #expect(rules(neither, thread).isEmpty)
    #expect(!neither.clears.contains(PairKey(workload: thread, rule: .memGrowth)))
}

@Test func diskWriterFiresOnALowDiskOrOnHeavyWritesThatFillIt() {
    let writes = folds(60) { _ in [thread: WorkloadFold(writtenBytes: gib / 10), session: WorkloadFold(writtenBytes: gib / 20)] }
    let kinds = [thread: "t3", session: "claude"]
    let low = Rules.evaluate(input(samples: samples(3600, free: 50 * gib), folds: writes, kinds: kinds))
    #expect(low.system.disk == .low)
    #expect(rules(low, thread) == [.diskWriter])
    #expect(rules(low, session).isEmpty)
    #expect(low.findings.first?.severity == .warn)

    let critical = Rules.evaluate(input(samples: samples(3600, free: 20 * gib), folds: writes, kinds: kinds))
    #expect(critical.system.disk == .critical)
    #expect(critical.findings.first { $0.rule == .diskWriter }?.severity == .critical)

    // A small writer, or too little history, is not named however large its share.
    let trickle = folds(60) { _ in [thread: WorkloadFold(writtenBytes: 1 << 20)] }
    #expect(rules(Rules.evaluate(input(samples: samples(3600, free: 50 * gib), folds: trickle, kinds: kinds)), thread).isEmpty)
    let recent = folds(5) { _ in [thread: WorkloadFold(writtenBytes: gib)] }
    #expect(rules(Rules.evaluate(input(samples: samples(3600, free: 50 * gib), folds: recent, kinds: kinds)), thread).isEmpty)

    // Plenty free, but 24 GiB written while free space fell 12 GiB.
    let heavy = folds(60) { _ in [thread: WorkloadFold(writtenBytes: 410 << 20)] }
    let falling = samples(3600) { ts in UInt64(400 * Double(gib) - (ts - (now - 3600)) / 3600 * 12 * Double(gib)) }
    let filling = Rules.evaluate(input(samples: falling, folds: heavy, kinds: kinds))
    #expect(filling.system.disk == .ok)
    #expect(rules(filling, thread) == [.diskWriter])
}

@Test func diskStateProjectsAFullDisk() {
    // 100 GiB free, falling 10 GiB an hour for two hours: full in 10 hours, under the 24-hour line.
    let points = samples(7200) { ts in UInt64((100 + (now - ts) / 3600 * 10) * Double(gib)) }
    let state = Rules.systemState(input(samples: points, folds: [], kinds: [:]))
    #expect(state.disk == .low)
    #expect(abs((state.hoursToFull ?? 0) - 10) < 0.2)
    #expect(abs((state.fillBytesPerHour ?? 0) - 10 * Double(gib)) < 0.01 * Double(gib))
    #expect(state.projectionSeconds == 3600)
    // A projection from ten minutes is noise.
    let short = Array(points.suffix(120))
    #expect(Rules.systemState(input(samples: short, folds: [], kinds: [:])).hoursToFull == nil)
    #expect(Rules.systemState(input(samples: short, folds: [], kinds: [:])).fillBytesPerHour == nil)
    // Rising free space: no time to full, but a known (negative) rate, so "not falling" is not "no data".
    let rising = samples(3600) { ts in UInt64(100 * Double(gib) + (ts - (now - 3600)) / 3600 * 5 * Double(gib)) }
    let up = Rules.systemState(input(samples: rising, folds: [], kinds: [:]))
    #expect(up.hoursToFull == nil)
    #expect(abs((up.fillBytesPerHour ?? 0) + 5 * Double(gib)) < 0.01 * Double(gib))
}

@Test func aBurstThatWouldFillTheDiskInMinutesSetsTheLevel() {
    // 19 Nov 13:51: steady for most of the hour, then 189 GiB in 8 minutes (about 1,400 GiB an
    // hour). Five minutes in, the hour's line still says hours; the burst says minutes.
    let start = now - 300
    let points = samples(3600) { ts in
        ts < start ? 397 * gib : UInt64(397 * Double(gib) - (ts - start) / 3600 * 1400 * Double(gib))
    }
    let state = Rules.systemState(input(samples: points, folds: [], kinds: [:]))
    #expect(state.projection == .burst)
    #expect(state.disk == .critical)
    #expect(abs((state.burstFillBytesPerHour ?? 0) - 1400 * Double(gib)) < 10 * Double(gib))
    #expect((state.burstHoursToFull ?? 99) < 0.25)
    // Five minutes of fall is not sustained evidence of an hour's fill: only the burst speaks.
    #expect(state.hoursToFull == nil)
    #expect((state.rawFillBytesPerHour ?? 0) > 0)
    #expect(state.burstSeconds == 300)
    #expect(state.burstFellBytes > 100 * Double(gib))
    #expect(state.levelHoursToFull == state.burstHoursToFull)

    // A single 9.4 GiB step (19 Nov 09:31) projects a fast line too, but has not used enough
    // space to count: the level stays on the hour's projection.
    let step = samples(3600) { ts in ts < now - 120 ? 410 * gib : UInt64(400.6 * Double(gib)) }
    let quiet = Rules.systemState(input(samples: step, folds: [], kinds: [:]))
    #expect(quiet.projection == .hour)
    #expect(quiet.disk == .ok)
    #expect(quiet.burstFillBytesPerHour ?? 0 > 0)

    // The minimum is configurable.
    var rules = RuleConfig()
    rules.diskBurstMinGiB = 5
    #expect(Rules.systemState(input(samples: step, folds: [], kinds: [:], rules: rules)).projection == .burst)
}

@Test func unattributedOnlyWhenNoWorkloadExplainsAPersistentLevel() {
    let quiet = folds(10) { _ in [:] }
    let busy = samples(3600, cpu: 95)
    let fires = Rules.evaluate(input(samples: busy, folds: quiet, kinds: [:], levelSince: now - 1000))
    #expect(fires.findings.map(\.rule) == [.unattributed])
    #expect(fires.findings.first?.severity == .info)
    #expect(Rules.evaluate(input(samples: busy, folds: quiet, kinds: [:], levelSince: now - 300)).findings.isEmpty)
    var scope = ScopeConfig()
    scope.only = ["owner:test:*"]
    #expect(Rules.evaluate(input(samples: busy, folds: quiet, kinds: [:], scope: scope, levelSince: now - 1000)).findings.isEmpty)
}

@Test func scopeExemptsAndLimits() {
    let steady = folds(120) { _ in [thread: WorkloadFold(cpuNs: cores(3)), "owner:test:x": WorkloadFold(cpuNs: cores(3))] }
    let kinds = [thread: "t3", "owner:test:x": "owner"]
    var exempt = ScopeConfig()
    exempt.exempt = ["t3:*"]
    #expect(Rules.evaluate(input(folds: steady, kinds: kinds, scope: exempt)).findings.map(\.workload) == ["owner:test:x"])
    var only = ScopeConfig()
    only.only = ["owner:test:*"]
    #expect(Rules.evaluate(input(folds: steady, kinds: kinds, scope: only)).findings.map(\.workload) == ["owner:test:x"])
    #expect(Glob.matches("t3:00000000-*", "t3:00000000-0000-4000-8000-000000000001"))
    #expect(!Glob.matches("owner:test:*", "owner:jevons:x"))
    #expect(Glob.matches("*:x", "owner:test:x"))
}

@Test func freeSpaceAccountingLabelsWhatWritesDoNotExplain() {
    let gibs = Int64(gib)
    let short = FreeAccounting(seconds: 3600, fellBytes: 50 * gibs, writtenBytes: UInt64(0.1 * Double(gib)))
    #expect(short.unexplainedBytes == 50 * gibs - Int64(0.1 * Double(gib)))
    #expect(short.text.contains("Free space fell 50.0 GiB over the last 60 min"))
    #expect(short.text.contains("49.9 GiB is unexplained"))
    let over = FreeAccounting(seconds: 3600, fellBytes: 2 * gibs, writtenBytes: 9 * UInt64(gib))
    #expect(over.unexplainedBytes == -7 * gibs)
    #expect(over.text.contains("more than the fall: writes are not space"))
    #expect(over.text.contains("swap allocation was not recorded at the start of the window"))
    let rose = FreeAccounting(seconds: 1800, fellBytes: -3 * gibs, writtenBytes: UInt64(gib))
    #expect(rose.text.contains("did not fall over the last 30 min (it rose 3.0 GiB)"))
}

@Test func swapAllocationGrowthExplainsAFallButSwapInUseDoesNot() {
    let gibs = Int64(gib)
    let mib = UInt64(1 << 20)
    // Sentinel's hour: free fell 34.9 GiB, workloads wrote 3.3 GiB. If the swap files grew from
    // 1 GiB to 32 GiB over the same hour, that growth is measured space and explains 31 GiB.
    let fell = Int64(34.9 * Double(gib))
    let written = UInt64(3.3 * Double(gib))
    let grew = FreeAccounting(seconds: 3600, fellBytes: fell, writtenBytes: written,
                              swapAllocated: (1024 * mib, 32768 * mib), swapUsed: (200 * mib, 31266 * mib))
    #expect(grew.swapAllocatedDeltaBytes == 31 * gibs)
    #expect(grew.unexplainedBytes == fell - Int64(written) - 31 * gibs)
    #expect(grew.text.contains("swap allocation grew 31.0 GiB"))
    #expect(grew.text.contains("is unexplained: processes Loadmon cannot read, APFS snapshots, or files that grew in place"))
    // Swap in use is reported, not counted.
    #expect(grew.swapUsedDeltaBytes == Int64(31066 * mib))

    // The same fall with the swap files already 32 GiB at the start: a large amount of swap in
    // use now proves nothing about the hour, so nothing is explained by it.
    let steady = FreeAccounting(seconds: 3600, fellBytes: fell, writtenBytes: written,
                                swapAllocated: (32768 * mib, 32768 * mib), swapUsed: (31000 * mib, 31266 * mib))
    #expect(steady.swapAllocatedDeltaBytes == 0)
    #expect(steady.unexplainedBytes == fell - Int64(written))
    #expect(steady.text.contains("swap allocation did not change"))

    // Not recorded at the start (rows from before schema 7): unavailable, not zero, and swap
    // stays among the possible causes.
    let unknown = FreeAccounting(seconds: 3600, fellBytes: fell, writtenBytes: written,
                                 swapAllocated: (nil, 32768 * mib), swapUsed: (200 * mib, 31266 * mib))
    #expect(unknown.swapAllocatedDeltaBytes == nil)
    #expect(unknown.swapAllocatedBytes == 32768 * mib)
    #expect(unknown.unexplainedBytes == fell - Int64(written))
    #expect(unknown.text.contains("swap allocation was not recorded at the start of the window"))
    #expect(unknown.text.contains("APFS snapshots, swap, or files"))

    // Swap files freed explain a rise: the delta is signed.
    let freed = FreeAccounting(seconds: 3600, fellBytes: -10 * gibs, writtenBytes: 0,
                               swapAllocated: (32768 * mib, 22528 * mib))
    #expect(freed.swapAllocatedDeltaBytes == -10 * gibs)
    #expect(freed.unexplainedBytes == 0)
    #expect(freed.text.contains("swap allocation shrank 10.0 GiB"))
}

@Test func zeroFreeSpaceIsCriticalEvenWithTheCriticalFloorDisabled() {
    var config = RuleConfig()
    config.diskCriticalGiB = 0
    let full = samples(0, free: 0)
    #expect(Rules.systemState(input(samples: full, folds: [], kinds: [:], rules: config)).disk == .critical)
}

@Test func unmeasuredDiskPointsDoNotChangeTheBurstProjection() {
    let baseline = samples(300) { ts in
        UInt64(200 * Double(gib) - (ts - (now - 300)) / 300 * 30 * Double(gib))
    }
    let missed = SysPoint(ts: now + 5, cpu: 0, mem: 50, memPressure: 1, swapBytes: 0,
                          diskFreeBytes: 0, diskMeasured: false)
    let expected = Rules.systemState(input(samples: baseline, folds: [], kinds: [:]))
    let actual = Rules.systemState(input(samples: baseline + [missed], folds: [], kinds: [:]))

    #expect(actual.freeBytes == 170 * gib)
    #expect(expected.burstFillBytesPerHour != nil)
    #expect(actual.burstFillBytesPerHour == expected.burstFillBytesPerHour)
    #expect(actual.burstFellBytes == 30 * Double(gib))
}

@Test func theExactMinimumFallQualifiesAsABurst() {
    let points = samples(3600) { $0 < now - 150 ? 200 * gib : 180 * gib }
    var config = RuleConfig()
    config.diskBurstMinGiB = 20
    let state = Rules.systemState(input(samples: points, folds: [], kinds: [:], rules: config))
    #expect(state.burstFellBytes == 20 * Double(gib))
    #expect(state.projection == .burst)
}

private func memoryProcess(_ workload: String, _ pid: Int32, _ mem: UInt64, name: String = "git") -> MemoryProcess {
    MemoryProcess(workload: workload, pid: pid, name: name, memBytes: mem)
}

private func memoryPoints(_ rows: [(pressure: Int, swap: UInt64)]) -> [SysPoint] {
    rows.enumerated().map { index, row in
        SysPoint(ts: now - Double(rows.count - 1 - index) * 5, cpu: 10, mem: 50, memPressure: row.pressure,
                 swapBytes: row.swap, diskFreeBytes: 500 * gib)
    }
}

private func memory(_ processes: [MemoryProcess], _ rows: [(pressure: Int, swap: UInt64)], rules: RuleConfig = RuleConfig(),
                    scope: ScopeConfig = ScopeConfig()) -> MemoryOutcome {
    Rules.memoryOutcome(samples: memoryPoints(rows), processes: processes, ramBytes: ram, rules: rules,
                        scope: scope, tickSeconds: 5)
}

@Test func memoryFiresOnTheSampleAFootprintCrossesHalfOfRAM() {
    let quiet = memory([memoryProcess(thread, 59639, 40 * gib)], [(1, 0)])
    #expect(quiet.finding == nil)
    let over = memory([memoryProcess(thread, 59639, 80 * gib), memoryProcess(thread, 2, gib, name: "other")], [(1, 0)])
    #expect(over.finding?.rule == .memory)
    #expect(over.finding?.workload == thread)
    #expect(over.finding?.severity == .warn)
    #expect(over.offender?.pid == 59639)
    #expect(over.finding?.evidence.window == 5)
    #expect(over.finding?.evidence.numbers["footprint_over"] == 1)
    #expect(over.finding?.evidence.numbers["mem_bytes"] == Double(80 * gib))
    #expect(over.finding?.evidence.finding.contains("pid 59639") == true)

    // Already over on the first sample. No earlier sample below the line is required.
    let immediate = memory([memoryProcess(thread, 7, 90 * gib)], [(1, 0)])
    #expect(immediate.offender?.pid == 7)

    // At least physical RAM, or pressure level 4, is critical. Level 2 alone is a warning.
    let huge = memory([memoryProcess(thread, 1, ram)], [(1, 0)])
    #expect(huge.finding?.severity == .critical)
    let level4 = memory([memoryProcess(thread, 1, gib)], [(4, 0)])
    #expect(level4.finding?.severity == .critical)
    let level2 = memory([memoryProcess(thread, 1, gib)], [(2, 0)])
    #expect(level2.finding?.severity == .warn)
    #expect(level2.finding?.evidence.numbers["pressure_over"] == 1)
    #expect(level2.finding?.evidence.numbers["footprint_over"] == 0)
    #expect(level2.offender?.pid == 1)
}

@Test func memorySwapGrowthIsOneSampleAndNamesTheHeaviestProcess() {
    let four = 4 * gib
    let grew = memory([memoryProcess(thread, 9, gib), memoryProcess(session, 3, 2 * gib, name: "big")],
                      [(1, 0), (1, four)])
    #expect(grew.offender?.pid == 3)
    #expect(grew.finding?.evidence.numbers["swap_over"] == 1)
    #expect(grew.finding?.evidence.numbers["swap_growth_bytes"] == Double(four))

    #expect(memory([memoryProcess(thread, 1, gib)], [(1, 0), (1, 3 * gib)]).finding == nil)
    #expect(memory([memoryProcess(thread, 1, gib)], [(1, 10 * gib), (1, 5 * gib)]).finding == nil)
    #expect(memory([memoryProcess(thread, 1, gib)], [(1, 100 * gib)]).finding == nil)

    var disabled = RuleConfig()
    disabled.memorySwapGrowthGiB = 0
    #expect(memory([memoryProcess(thread, 1, gib)], [(1, 0), (1, 20 * gib)], rules: disabled).finding == nil)

    var noShare = RuleConfig()
    noShare.memoryRAMShare = 0
    #expect(memory([memoryProcess(thread, 1, 200 * gib)], [(1, 0)], rules: noShare).finding == nil)
    #expect(memory([], [(2, 0)]).finding == nil)
}

@Test func memoryNamesTheHeaviestProcessWhenAWorkloadSumCrosses() {
    // 70 GiB is itself past half of 128 GiB, so it is named even though another workload's
    // processes sum to more without any one of them crossing.
    let named = memory([
        memoryProcess(thread, 8, 70 * gib, name: "solo"),
        memoryProcess(session, 2, 30 * gib, name: "a"),
        memoryProcess(session, 3, 30 * gib, name: "b"),
        memoryProcess(session, 4, 30 * gib, name: "c"),
    ], [(1, 0)])
    #expect(named.offender?.pid == 8)

    let summed = memory([
        memoryProcess(thread, 5, 40 * gib, name: "a"),
        memoryProcess(thread, 3, 40 * gib, name: "b"),
    ], [(1, 0)])
    #expect(summed.offender?.pid == 3)
    #expect(summed.finding?.evidence.numbers["footprint_over"] == 1)
    #expect(summed.finding?.workload == thread)

    var scope = ScopeConfig()
    scope.exempt = [thread]
    #expect(memory([memoryProcess(thread, 1, 200 * gib)], [(2, 0)], scope: scope).finding == nil)
}

// 🎯T76. Alert levels need sustained evidence. A release build writes for an hour and projects a
// fast line for that hour; the disk it ran on had 300 GiB free and never filled. The fill rate
// the level and Sentinel read must stay quiet through that, and must still say so when a fill
// is real.

/// The disk level and the published fill rate at every `stepSeconds` from `from`, as the
/// detector would see them: history capped at what it keeps, the previous level and the time the
/// forecast cleared carried from one evaluation to the next.
private struct DiskReading {
    var at: Double
    var state: SystemState
}

private func diskReadings(freeAt: (Double) -> Double, from: Double, to: Double, stepSeconds: Double = 300,
                          rules: RuleConfig = RuleConfig()) -> [DiskReading] {
    let all = stride(from: from - 7200, through: to, by: 5).map { ts in
        SysPoint(ts: ts, cpu: 20, mem: 50, memPressure: 1, swapBytes: 0, diskFreeBytes: UInt64(freeAt(ts)))
    }
    var readings: [DiskReading] = []
    var previous: SystemState.Disk?
    var clearSince: Double?
    for at in stride(from: from, through: to, by: stepSeconds) {
        let kept = all.filter { $0.ts <= at && $0.ts >= at - rules.longestWindow }
        let state = Rules.systemState(RuleInput(now: at, samples: kept, folds: [], kinds: [:], drivers: [:], ncpu: ncpu,
                                                ramBytes: ram, tickSeconds: 5, rules: rules,
                                                previousDisk: previous, diskClearSince: clearSince))
        previous = state.disk
        clearSince = state.diskUnheld == .ok ? (clearSince ?? at) : nil
        readings.append(DiskReading(at: at, state: state))
    }
    return readings
}

/// With `LOADMON_T76_DUMP=<dir>`, writes what `/v1/pressure` would have published at each reading,
/// for a replay through Sentinel's own classifier (see the attestation on 🎯T76).
private func dump(_ name: String, _ readings: [DiskReading]) {
    guard let directory = ProcessInfo.processInfo.environment["LOADMON_T76_DUMP"] else { return }
    let rows: [[String: Any]] = readings.map { reading in
        ["at": reading.at, "free_bytes": reading.state.freeBytes,
         "level": reading.state.disk.rawValue,
         "fill_bytes_per_hour": reading.state.fillBytesPerHour.map { $0 as Any } ?? NSNull(),
         "raw_fill_bytes_per_hour": reading.state.rawFillBytesPerHour.map { $0 as Any } ?? NSNull()]
    }
    if let data = try? JSONSerialization.data(withJSONObject: rows, options: [.sortedKeys]) {
        try? data.write(to: URL(fileURLWithPath: directory).appendingPathComponent(name + ".json"))
    }
}

@Test func aColdStartShorterThanTheSustainWindowDoesNotTreatABurstAsAFill() {
    // Forty minutes of a 25 GiB/h fall and nothing before it. Without a sustain window of
    // history, every fit agrees with the burst, and the level must stay quiet. The raw line
    // is still published.
    let points = samples(2400) { ts in
        UInt64(400 * Double(gib) - (ts - (now - 2400)) / 3600 * 25 * Double(gib))
    }
    let state = Rules.systemState(input(samples: points, folds: [], kinds: [:]))
    #expect(state.disk == .ok)
    #expect(state.hoursToFull == nil)
    #expect(state.fillBytesPerHour == nil)
    #expect((state.rawFillBytesPerHour ?? 0) > 0)
}

@Test func aCriticalColdStartOnTheFastWindowIsCritical() {
    // Fifteen minutes from 200 GiB at 200 GiB/h, and nothing before it. Full in 45 minutes
    // at the end, still above the free-space floor. The five-minute burst is under 30 GiB,
    // so the level comes from the fast window, not from the burst rule or the 25 GiB floor.
    // The hour's projection needs half an hour of points and must not be what gates this.
    let seconds = 900.0
    let points = samples(seconds) { ts in
        let fell = (ts - (now - seconds)) / 3600 * 200
        return UInt64((200 - fell) * Double(gib))
    }
    let state = Rules.systemState(input(samples: points, folds: [], kinds: [:]))
    #expect((state.fillBytesPerHour ?? 0) > 100 * Double(gib))
    #expect(state.disk == .critical)
    #expect((state.hoursToFull ?? 99) < 3)
    #expect(Double(state.freeBytes) > 60 * Double(gib))
}

@Test func aCriticalPaceShorterThanTheFastWindowStaysQuiet() {
    // The same pace for ten minutes. The fast window is fifteen, and there is no hour behind it.
    let seconds = 600.0
    let points = samples(seconds) { ts in
        let fell = (ts - (now - seconds)) / 3600 * 200
        return UInt64((200 - fell) * Double(gib))
    }
    let state = Rules.systemState(input(samples: points, folds: [], kinds: [:]))
    #expect(state.fillBytesPerHour == nil)
    #expect(state.hoursToFull == nil)
    #expect(state.disk == .ok)
}

@Test func aOneHourWriteBurstDoesNotRaiseTheDiskLevelOrTheFillRate() {
    // 400 GiB free, then an hour at 25 GiB an hour (a release build), then nothing more written.
    let burstStart = now
    let readings = diskReadings(freeAt: { ts in
        let fell = min(max(ts - burstStart, 0), 3600) / 3600 * 25
        return (400 - fell) * Double(gib)
    }, from: burstStart - 3600, to: burstStart + 3 * 3600)
    dump("burst", readings)
    // Without the rule, the hour's line would have said "full in under 24 h" for most of the hour.
    let rawAlarm = readings.filter { reading in
        guard let raw = reading.state.rawFillBytesPerHour, raw > 0 else { return false }
        return Double(reading.state.freeBytes) / raw < 24
    }
    #expect(rawAlarm.count >= 6, "the burst must be one the raw projection would have alarmed on")
    for reading in readings {
        #expect(reading.state.disk == .ok, "at +\(Int(reading.at - burstStart)) s")
        #expect(reading.state.hoursToFull == nil || reading.state.hoursToFull! >= 24, "at +\(Int(reading.at - burstStart)) s")
        #expect(Double(reading.state.freeBytes) / max(reading.state.fillBytesPerHour ?? 0, 1) >= 24,
                "published rate \((reading.state.fillBytesPerHour ?? 0) / Double(gib)) GiB/h at +\(Int(reading.at - burstStart)) s")
    }
}

@Test func aFillThatHoldsRaisesTheLevelAndTheRateSentinelReads() {
    // 400 GiB free, falling 22 GiB an hour and not stopping: full in 18 hours.
    let start = now
    let readings = diskReadings(freeAt: { ts in (400 - max(ts - start, 0) / 3600 * 22) * Double(gib) },
                                from: start - 3600, to: start + 6 * 3600)
    dump("sustained", readings)
    let raised = try? #require(readings.first { $0.state.disk == .low })
    let after = (raised?.at ?? .infinity) - start
    // Evidence: half an hour of fall to fit, and the fit an hour back must show it too.
    #expect(after >= 3600 && after <= 2 * 3600, "raised \(after) s after the fill began")
    let rate = raised?.state.fillBytesPerHour ?? 0
    // The rate is still catching up with the line (its earlier fits include the quiet before the
    // fill) but is already the fill's, not a burst's: a Sentinel at its 24 h horizon alerts here.
    #expect(rate > 12 * Double(gib) && rate <= 22.5 * Double(gib), "published rate \(rate / Double(gib)) GiB/h")
    #expect((raised?.state.hoursToFull ?? 99) < 24)
    // And it stays raised while the fill goes on.
    for reading in readings where reading.at >= (raised?.at ?? .infinity) {
        #expect(reading.state.disk == .low, "at +\(Int(reading.at - start)) s")
    }
}

@Test func aFastFillIsNotDelayedByTheSustainRule() {
    // 400 GiB falling 150 GiB an hour: full in under 3 hours once it has run for a while.
    let start = now
    let readings = diskReadings(freeAt: { ts in (400 - max(ts - start, 0) / 3600 * 150) * Double(gib) },
                                from: start - 3600, to: start + 3600)
    dump("fast", readings)
    let critical = readings.first { $0.state.disk == .critical }
    #expect(critical != nil)
    #expect((critical?.at ?? .infinity) - start <= RuleConfig().diskFastSustainSeconds + 300,
            "critical after \((critical?.at ?? .infinity) - start) s")
    #expect((critical?.state.hoursToFull ?? 99) < 3)
}

@Test func aLowTheForecastRaisedHoldsUntilTheForecastHasBeenClearForAWhile() {
    // Fall for three hours at 30 GiB an hour, then stop: the line goes flat. The level holds `low`
    // for `diskClearSeconds` after the forecast clears, then goes `ok`, and does not flap.
    let start = now
    let stop = start + 3 * 3600
    let readings = diskReadings(freeAt: { ts in (500 - min(max(ts - start, 0), stop - start) / 3600 * 30) * Double(gib) },
                                from: start - 3600, to: stop + 3 * 3600)
    let clear = readings.first { $0.at > stop && $0.state.diskUnheld == .ok }
    let released = readings.first { $0.at > stop && $0.state.disk == .ok }
    #expect(clear != nil && released != nil)
    #expect((released?.at ?? 0) - (clear?.at ?? .infinity) >= RuleConfig().diskClearSeconds - 1)
    let flips = zip(readings, readings.dropFirst()).filter { $0.state.disk != $1.state.disk }.count
    #expect(flips == 2, "one rise and one fall, not a flap: \(flips)")
}

// MARK: Discontinuous history (🎯T76)

/// Five-second samples at the given offsets from `now` (a range per awake stretch), free space
/// from `freeAt` in GiB, the disk measured where `measured` says.
private func stretches(_ ranges: [ClosedRange<Double>], freeAt: (Double) -> Double,
                       measured: (Double) -> Bool = { _ in true }) -> [SysPoint] {
    ranges.flatMap { range in
        stride(from: now + range.lowerBound, through: now + range.upperBound, by: 5).map { ts in
            SysPoint(ts: ts, cpu: 20, mem: 50, memPressure: 1, swapBytes: 0,
                     diskFreeBytes: UInt64(freeAt(ts) * Double(gib)), diskMeasured: measured(ts))
        }
    }
}

private func state(_ points: [SysPoint], at: Double = now, rules: RuleConfig = RuleConfig()) -> SystemState {
    Rules.systemState(RuleInput(now: at, samples: points, folds: [], kinds: [:], drivers: [:], ncpu: ncpu,
                                ramBytes: ram, tickSeconds: 5, rules: rules))
}

@Test func aFallThatStoppedIsNotACriticalFill() {
    // 100 GiB free, 25 GiB gone in two minutes, then thirteen flat minutes. 75 GiB is above
    // both floors, the fall has stopped and it was never 30 GiB in five minutes.
    let fall = { (ts: Double) -> Double in
        let into = ts - (now - 900)
        return 100 - min(max(into, 0), 120) / 120 * 25
    }
    for history in [900.0, 1200, 1800, 3600, 7200] {
        let reading = state(stretches([-history...0], freeAt: fall))
        #expect(reading.disk != .critical, "with \(Int(history)) s of history")
        #expect(reading.hoursToFull.map { $0 >= 3 } ?? true, "with \(Int(history)) s of history")
    }
}

@Test func aCliffAfterAQuietQuarterHourIsLeftToTheBurstRule() {
    // Fifteen flat minutes at 100 GiB, then a five-minute cliff.
    func cliff(_ gib: Double) -> (Double) -> Double {
        { ts in 100 - min(max(ts - (now - 300), 0), 300) / 300 * gib }
    }
    for history in [1200.0, 1800, 3600] {
        // 20 GiB is under the burst minimum: nothing sustained, nothing critical.
        let small = state(stretches([-history...0], freeAt: cliff(20)))
        #expect(small.disk == .ok, "with \(Int(history)) s of history")
        #expect(small.hoursToFull.map { $0 >= 24 } ?? true, "with \(Int(history)) s of history")
        // 35 GiB is a genuine burst: critical, on the burst's projection, not as a sustained fill.
        let big = state(stretches([-history...0], freeAt: cliff(35)))
        #expect(big.disk == .critical, "with \(Int(history)) s of history")
        #expect(big.projection == .burst, "with \(Int(history)) s of history")
        #expect(big.hoursToFull.map { $0 >= 3 } ?? true, "with \(Int(history)) s of history")
    }
    // A cliff in the middle of the fast window, flat on both sides.
    let middle = state(stretches([-3600...0]) { ts in 100 - min(max(ts - (now - 600), 0), 300) / 300 * 25 })
    #expect(middle.disk != .critical)
}

@Test func aCriticalFillAfterSleepIsCriticalOnTheFastWindow() {
    // Two quiet hours at 300 GiB, asleep for 35 to 119 minutes, then 200 GiB an hour from the
    // moment of waking. The quiet hours are still in the history.
    for sleep in [35.0, 45, 60, 90, 119] {
        for awake in [600.0, 900, 1200] {
            let wake = -awake
            let slept = wake - sleep * 60
            let points = stretches([(slept - 7200)...slept, wake...0]) { ts in
                ts < now + wake ? 300 : 300 - (ts - (now + wake)) / 3600 * 200
            }
            let reading = state(points)
            if awake >= RuleConfig().diskFastSustainSeconds {
                #expect(reading.disk == .critical, "slept \(Int(sleep)) min, awake \(Int(awake)) s")
                #expect((reading.hoursToFull ?? 99) < 3, "slept \(Int(sleep)) min, awake \(Int(awake)) s")
            } else {
                #expect(reading.disk != .critical, "slept \(Int(sleep)) min, awake \(Int(awake)) s")
            }
        }
    }
}

@Test func aSustainedFillCarriesAcrossSleep() {
    // Filling at 22 GiB an hour for three hours, asleep an hour (nothing written), then filling
    // again for ten minutes. The routine forecast was established and stays.
    let sleepStart = -600.0 - 3600
    let points = stretches([(sleepStart - 3 * 3600)...sleepStart, -600...0]) { ts in
        let awake = ts < now + sleepStart ? ts - (now + sleepStart - 3 * 3600)
                                          : 3 * 3600 + (ts - (now - 600))
        return 400 - awake / 3600 * 22
    }
    let reading = state(points)
    #expect(reading.disk == .low)
    #expect(abs((reading.fillBytesPerHour ?? 0) - 22 * Double(gib)) < 1.5 * Double(gib),
            "published \((reading.fillBytesPerHour ?? 0) / Double(gib)) GiB/h")
    #expect(abs((reading.rawFillBytesPerHour ?? 0) - 22 * Double(gib)) < 1.5 * Double(gib))
    // A short gap (a daemon restart) changes nothing.
    let steady = stretches([-7200...(-1800), -1740...0]) { ts in 400 - (ts - (now - 7200)) / 3600 * 22 }
    let whole = stretches([-7200...0]) { ts in 400 - (ts - (now - 7200)) / 3600 * 22 }
    #expect(abs((state(steady).fillBytesPerHour ?? 0) - (state(whole).fillBytesPerHour ?? 1)) < 0.2 * Double(gib))
    #expect(state(steady).disk == state(whole).disk)
}

@Test func aStaleDiskReadingPublishesNoFillRate() {
    // Twenty minutes at 200 GiB an hour, then the disk probe fails for ten minutes while the
    // sampler runs on. What the disk did since is unknown: no rate, no burst, no forecast level.
    let fill = { (ts: Double) -> Double in 300 - max(ts - (now - 1800), 0) / 3600 * 200 }
    let probeFailed = state(stretches([-1800...0], freeAt: fill, measured: { $0 <= now - 600 }))
    #expect(probeFailed.fillBytesPerHour == nil)
    #expect(probeFailed.rawFillBytesPerHour == nil)
    #expect(probeFailed.burstFillBytesPerHour == nil)
    #expect(probeFailed.disk == .ok)
    // The same samples read when they were current are critical.
    let current = state(stretches([-1800...(-600)], freeAt: fill), at: now - 600)
    #expect(current.disk == .critical)
    // Read ten minutes after the last sample of any kind: also stale.
    let silent = state(stretches([-1800...(-600)], freeAt: fill))
    #expect(silent.fillBytesPerHour == nil)
    #expect(silent.disk == .ok)
    // A probe that missed one minute in the middle is still current.
    let blip = state(stretches([-1800...0], freeAt: fill, measured: { !($0 > now - 400 && $0 < now - 340) }))
    #expect(blip.disk == .critical)
}

@Test func theGapAndFreshnessBoundariesAreExact() {
    let gap = RuleConfig().diskGapSeconds
    // Two hours filling at 22 GiB an hour, then a pause with no samples at all, then ten more
    // minutes of the same fill. Up to the gap the pause is real time; past it, it is closed up.
    func pausedFor(_ pause: Double) -> SystemState {
        let resume = -600.0
        let points = stretches([(resume - pause - 7200)...(resume - pause), resume...0]) { ts in
            let watched = ts <= now + resume - pause ? ts - (now + resume - pause - 7200)
                                                     : 7200 + (ts - (now + resume))
            return 400 - watched / 3600 * 22
        }
        return state(points)
    }
    let atGap = pausedFor(gap)
    let pastGap = pausedFor(gap + 5)
    let long = pausedFor(3 * 3600)
    #expect(abs((pastGap.fillBytesPerHour ?? 0) - (long.fillBytesPerHour ?? 1)) < 0.01 * Double(gib))
    #expect(atGap.fillBytesPerHour != nil && atGap.disk == .low)
    #expect(long.disk == .low)

    // Freshness: the last disk reading exactly `gap` old still counts; one tick older does not.
    let fill = { (ts: Double) -> Double in 300 - max(ts - (now - 1800), 0) / 3600 * 200 }
    let fresh = state(stretches([-1800...0], freeAt: fill, measured: { $0 <= now - gap }))
    let stale = state(stretches([-1800...0], freeAt: fill, measured: { $0 <= now - gap - 5 }))
    #expect(fresh.disk == .critical)
    #expect(stale.fillBytesPerHour == nil && stale.disk == .ok)
}

@Test func aFastFillAfterAQuietHourIsCriticalOnTheFastWindow() {
    // Warm and cold alike: the fast window is the evidence, not the hour behind it. The oldest
    // slice's line is steep once the fill covers most of it, so the level rises within a few
    // minutes of the fast window, and never on its first slices.
    let start = now
    let fast = RuleConfig().diskFastSustainSeconds
    let readings = diskReadings(freeAt: { ts in (400 - max(ts - start, 0) / 3600 * 150) * Double(gib) },
                                from: start - 3600, to: start + 3600, stepSeconds: 60)
    let critical = readings.first { $0.state.disk == .critical }
    let after = (critical?.at ?? .infinity) - start
    #expect(after >= fast - 120 && after <= fast + 60, "critical after \(after) s")
    #expect(readings.filter { $0.at - start < fast - 120 }.allSatisfy { $0.state.disk != .critical })
}

@Test func aHeldLowStaysLowWhileTheProbeIsStaleAndSaysSo() {
    // A forecast raised `low`; then the probe stops answering. The hold keeps `low` (not `ok`,
    // not `stale` in its place), and the probe is reported stale beside it.
    let fill = { (ts: Double) -> Double in 400 - max(ts - (now - 7200), 0) / 3600 * 22 }
    let points = stretches([-7200...0], freeAt: fill, measured: { $0 <= now - 600 })
    let held = Rules.systemState(RuleInput(now: now, samples: points, folds: [], kinds: [:], drivers: [:], ncpu: ncpu,
                                           ramBytes: ram, tickSeconds: 5, rules: RuleConfig(),
                                           previousDisk: .low, diskClearSince: now - 300))
    #expect(held.disk == .low)
    #expect(held.diskProbe == .stale)
    #expect(held.diskReport == "low")
    #expect(held.fillBytesPerHour == nil)
    // Past the hold, the level would read `ok`: it is reported `stale` instead.
    let released = Rules.systemState(RuleInput(now: now, samples: points, folds: [], kinds: [:], drivers: [:], ncpu: ncpu,
                                               ramBytes: ram, tickSeconds: 5, rules: RuleConfig(),
                                               previousDisk: .low, diskClearSince: now - 3600))
    #expect(released.disk == .ok)
    #expect(released.diskReport == "stale")
    #expect(released.level == .ok)
}

// MARK: Review of 39721ae (🎯T76): one reproduction per finding.

@Test func reviewARoutineRateNeverExceedsWhatTheCriticalRuleAccepts() {
    // Two hours at 130 GiB an hour from 500 GiB, then five flat minutes. 39721ae published about
    // 111 GiB/h here (critical); the last slice says the fill has stopped.
    func fill(lastSlice: Double) -> (Double) -> Double {
        { ts in
            let start = now - 7500
            let fillEnd = now - 300
            let filled = min(max(ts - start, 0), fillEnd - start) / 3600 * 130
            return 500 - filled - max(ts - fillEnd, 0) / 3600 * lastSlice
        }
    }
    let flat = state(stretches([-9000...0], freeAt: fill(lastSlice: 0)))
    #expect(flat.disk != .critical)
    #expect((flat.fillBytesPerHour ?? 0) < 5 * Double(gib), "published \((flat.fillBytesPerHour ?? 0) / Double(gib)) GiB/h")
    // The last slice at 60 GiB an hour: 39721ae published about 127 GiB/h.
    let slower = state(stretches([-9000...0], freeAt: fill(lastSlice: 60)))
    #expect((slower.fillBytesPerHour ?? 0) <= 61 * Double(gib), "published \((slower.fillBytesPerHour ?? 0) / Double(gib)) GiB/h")
    #expect(slower.disk != .critical)
    // A fill that holds through every slice is still critical, at its own pace.
    let held = state(stretches([-9000...0], freeAt: fill(lastSlice: 130)))
    #expect(held.disk == .critical)
    #expect(abs((held.fillBytesPerHour ?? 0) - 130 * Double(gib)) < 5 * Double(gib))
}

@Test func reviewCriticalNeedsTheWholeFastWindow() {
    // 200 GiB an hour from 300 GiB. 39721ae was critical from 755 s after a cold start.
    let pace = { (from: Double) in { (ts: Double) -> Double in 300 - max(ts - from, 0) / 3600 * 200 } }
    for history in [755.0, 800, 890] {
        #expect(state(stretches([-history...0], freeAt: pace(now - history))).disk != .critical, "cold \(Int(history)) s")
    }
    #expect(state(stretches([-900...0], freeAt: pace(now - 900))).disk == .critical)
    // 750 s after waking from an hour's sleep, with quiet history before it.
    let wake = -750.0
    let woke = stretches([(wake - 3600 - 7200)...(wake - 3600), wake...0]) { ts in
        ts < now + wake ? 300 : 300 - (ts - (now + wake)) / 3600 * 200
    }
    #expect(state(woke).disk != .critical, "750 s after waking")
    // A fill that stopped at 755 s is not critical at 900 s.
    let stopped = stretches([-900...0]) { ts in 300 - min(max(ts - (now - 900), 0), 755) / 3600 * 200 }
    #expect(state(stopped).disk != .critical)
}

@Test func reviewOneFreshReadingAfterAnOutageDoesNotResurrectAForecast() {
    // Twenty minutes at 200 GiB an hour, ten minutes of failed probes while sampling went on,
    // then one reading, unchanged. 39721ae published about 83 GiB/h, critical.
    let fill = { (ts: Double) -> Double in 300 - min(max(ts - (now - 1800 - 600), 0), 1200) / 3600 * 200 }
    let points = stretches([-2400...0], freeAt: fill, measured: { $0 <= now - 600 || $0 == now })
    let reading = state(points)
    #expect(reading.diskProbe == .fresh)
    #expect(reading.disk != .critical)
    #expect(reading.fillBytesPerHour == nil)
}

@Test func reviewAColdOneHourBuildDoesNotRaiseLow() {
    // History starts with the build: an hour at 25 GiB an hour from 400 GiB, then nothing. 39721ae
    // published 25 GiB/h (full in 15 h) as the build stopped.
    for after in [0.0, 300, 900, 1800, 3600] {
        let points = stretches([(-3600 - after)...0]) { ts in
            400 - min(max(ts - (now - 3600 - after), 0), 3600) / 3600 * 25
        }
        let reading = state(points)
        #expect(reading.disk == .ok, "\(Int(after)) s after the build")
        #expect(reading.hoursToFull.map { $0 >= 24 } ?? true, "\(Int(after)) s after the build")
    }
    // A cold fill that goes on is raised once the whole sustain evidence exists.
    let ongoing = stretches([-5400...0]) { ts in 400 - (ts - (now - 5400)) / 3600 * 25 }
    #expect(state(ongoing).disk == .low)
}

@Test func aPinnedOkMemoryStateIgnoresHostPressureButNotFootprints() {
    // Host pressure at warn, a small process: the memory rule names it unless the state is pinned.
    let points = memoryPoints([(pressure: 2, swap: 0), (pressure: 2, swap: 0)])
    let small = [memoryProcess("t3:a", 10, 1 * gib)]
    var dev = DevConfig()
    #expect(Rules.memoryOutcome(samples: points, processes: small, ramBytes: ram, rules: RuleConfig(),
                                scope: ScopeConfig(), tickSeconds: 5).finding != nil)
    dev.forceMemoryState = "ok"
    #expect(Rules.memoryOutcome(samples: points, processes: small, ramBytes: ram, rules: RuleConfig(),
                                scope: ScopeConfig(), tickSeconds: 5, dev: dev).finding == nil)
    // A footprint over the RAM share still fires.
    let big = [memoryProcess("t3:a", 10, ram / 2 + gib)]
    #expect(Rules.memoryOutcome(samples: points, processes: big, ramBytes: ram, rules: RuleConfig(),
                                scope: ScopeConfig(), tickSeconds: 5, dev: dev).finding != nil)
}
