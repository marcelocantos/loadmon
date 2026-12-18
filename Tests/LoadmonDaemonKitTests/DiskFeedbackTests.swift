// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// The work laptop's feedback of 18 Dec 2026, items 1, 2 and 8, replayed with the owner's own
// numbers. Each replay runs twice: with `RuleConfig.released` (the level rules as 0.14.0 and
// 0.15.0 had them, which is the "before"), where it shows the fault, and with the build's
// defaults, where it does not.

private let gib = Double(1 << 30)
private let t0 = 1_800_000_000.0
private let laptop: UInt64 = 460 << 30

/// A free-space history sampled every five seconds.
private struct Timeline {
    var samples: [SysPoint] = []
    private(set) var now = t0
    private(set) var free: Double

    init(free: Double, before seconds: Double = 0) {
        self.free = free
        now = t0 - seconds
        append()
        if seconds > 0 { hold(seconds) }
    }

    private mutating func append() {
        samples.append(SysPoint(ts: now, cpu: 10, mem: 50, memPressure: 1, swapBytes: 0,
                                diskFreeBytes: UInt64(max(0, free) * gib), diskMeasured: true))
    }

    /// Free space moves in a line to `to` GiB over `seconds`.
    mutating func ramp(_ seconds: Double, to: Double) {
        let from = free
        let steps = Int((seconds / 5).rounded())
        for step in 1...max(1, steps) {
            now += 5
            free = from + (to - from) * Double(step) / Double(max(1, steps))
            append()
        }
    }

    mutating func hold(_ seconds: Double) { ramp(seconds, to: free) }
}

/// What the folds say each minute, as `Detector` chains them: the level held, the clear time, the
/// time the lower level has held.
private func foldLevels(_ timeline: Timeline, rules: RuleConfig, capacity: UInt64, from: Double? = nil)
    -> [(ts: Double, state: SystemState)] {
    var out: [(Double, SystemState)] = []
    var level: SystemState.Disk?
    var clear: DiskClear?
    var lower: DiskClear?
    let first = (timeline.samples.first!.ts / 60).rounded(.up) * 60
    for minute in stride(from: first, through: timeline.samples.last!.ts, by: 60) {
        let held = timeline.samples.filter { $0.ts <= minute + 5 && $0.ts >= minute - 7320 }
        var input = RuleInput(now: minute, samples: held, folds: [], kinds: [:], drivers: [:], ncpu: 16, ramBytes: 128 << 30,
                              tickSeconds: 5, rules: rules, previousDisk: level, diskClear: clear)
        input.diskLower = lower
        input.diskCapacity = capacity
        let state = Rules.systemState(input)
        guard state.diskWatched else { continue }
        level = state.disk
        clear = state.diskClear
        lower = state.diskLower
        if from.map({ minute >= $0 }) ?? true { out.append((minute, state)) }
    }
    return out
}

/// The published verdict at the last sample.
private func published(_ timeline: Timeline, rules: RuleConfig, capacity: UInt64) -> SystemState {
    var input = RuleInput(now: timeline.samples.last!.ts, samples: timeline.samples.filter { $0.ts >= timeline.samples.last!.ts - 7320 },
                          folds: [], kinds: [:], drivers: [:], ncpu: 16, ramBytes: 128 << 30, tickSeconds: 5, rules: rules)
    input.diskCapacity = capacity
    return Rules.systemState(input)
}

/// Changes of level across the verdicts.
private func changes(_ levels: [(ts: Double, state: SystemState)]) -> Int {
    zip(levels, levels.dropFirst()).filter { $0.0.state.disk != $0.1.state.disk }.count
}

private func owner(_ configure: (inout RuleConfig) -> Void) -> RuleConfig {
    var rules = RuleConfig()
    configure(&rules)
    return rules
}

// MARK: Item 1: the level says which signal set it, and does not flap

/// 17 Dec 21:53: 24.2 GiB free, critical; a minute later 25.0 GiB, low. Hourly forecast 18.6 h.
private func flap17Dec() -> Timeline {
    var timeline = Timeline(free: 27.7, before: 0)
    timeline.ramp(7200, to: 25.4)       // two hours at about 1.2 GiB an hour: 20 h to full
    timeline.ramp(30, to: 24.2)
    timeline.hold(60)                   // critical at 24.2 GiB
    timeline.ramp(30, to: 25.0)
    timeline.hold(600)                  // low at 25.0 GiB, ten more minutes
    return timeline
}

@Test func theFloorFlapOf17DecFlapsWithTheReleasedFloorAndNotWithTheBuilds() {
    let flap = flap17Dec()

    // Before: the released floor follows the disk across 25 GiB at once, critical then low.
    let before = foldLevels(flap, rules: .released, capacity: laptop, from: t0 + 7200)
    #expect(before.contains { $0.state.disk == .critical })
    #expect(changes(before) >= 2, "low, critical, low: the page and its retraction a minute later")

    // After, a laptop whose owner keeps the 25 GiB floor: critical once, held, and it says why.
    let kept = owner { $0.diskCriticalGiB = 25; $0.diskCriticalExplicit = true }
    let held = foldLevels(flap, rules: kept, capacity: laptop, from: t0 + 7200)
    let seen = held.filter { $0.state.disk == .critical }
    #expect(!seen.isEmpty)
    #expect(held.last?.state.disk == .critical, "25.0 GiB is inside the margin: still critical, not low")
    #expect(changes(held) <= 1, "one change into critical; no flap back")
    #expect(seen.allSatisfy { $0.state.diskBasis == .freeFloor }, "the floor set it, not the forecast")
    #expect(seen.allSatisfy { ($0.state.hoursToFull ?? 99) > 3 })

    // After, with the floors scaled to a 460 GiB disk (3% is 13.8 GiB): 24 GiB is not critical.
    let scaled = foldLevels(flap, rules: RuleConfig(), capacity: laptop, from: t0 + 7200)
    #expect(!scaled.contains { $0.state.disk == .critical })
    #expect(abs(scaled.last!.state.criticalFloorBytes - 0.03 * Double(laptop)) < 1)
}

@Test func theFloorClearsOnlyAfterTheMarginHoldsForFiveMinutes() {
    var timeline = Timeline(free: 40, before: 7200)
    timeline.ramp(60, to: 20)           // under the 25 GiB floor
    timeline.hold(120)
    timeline.ramp(60, to: 26.5)         // above the floor, inside the 2 GiB margin
    timeline.hold(900)
    let kept = owner { $0.diskCriticalGiB = 25; $0.diskCriticalExplicit = true }
    #expect(published(timeline, rules: kept, capacity: laptop).disk == .critical, "26.5 GiB is not 27")
    timeline.ramp(60, to: 28)
    timeline.hold(240)
    #expect(published(timeline, rules: kept, capacity: laptop).disk == .critical, "28 GiB for four minutes is not five")
    timeline.hold(120)
    let cleared = published(timeline, rules: kept, capacity: laptop)
    #expect(cleared.disk != .critical)
    #expect(published(timeline, rules: .released, capacity: laptop).disk != .critical)
}

@Test func aFloorWithNothingFillingReportsTheFloorAsItsBasis() {
    // 18 Dec 15:31: critical at 24.99 GiB, hourly projection -0.06 GB/h, nothing filling.
    var timeline = Timeline(free: 25.0, before: 7200)
    timeline.hold(600)
    let kept = owner { $0.diskCriticalGiB = 25; $0.diskCriticalExplicit = true }
    let state = published(timeline, rules: kept, capacity: laptop)
    // 25.0 GiB is not under a 25 GiB floor: use the owner's 24.99.
    var under = Timeline(free: 24.99, before: 7200)
    under.hold(600)
    let floor = published(under, rules: kept, capacity: laptop)
    #expect(state.disk != .critical)
    #expect(floor.disk == .critical)
    #expect(floor.diskBasis == .freeFloor)
    #expect(floor.hoursToFull == nil)
}

@Test func aFillingDiskReportsTimeToFullAsItsBasis() {
    var timeline = Timeline(free: 300, before: 7200)
    timeline.ramp(900, to: 150)         // 600 GiB an hour
    let state = published(timeline, rules: RuleConfig(), capacity: 2000 << 30)
    #expect(state.disk == .critical)
    #expect(state.diskBasis == .timeToFull)
    #expect((state.levelHoursToFull ?? 99) < 3)
}

@Test func anOkDiskHasNoBasis() {
    var timeline = Timeline(free: 300, before: 7200)
    timeline.hold(600)
    #expect(published(timeline, rules: RuleConfig(), capacity: 2000 << 30).diskBasis == nil)
}

@Test func theOsDownloadOf15DecIsNotProjectedToAFullDisk() {
    // 70 GiB free; an OS update writes about 10 GiB in about 25 minutes, then stops.
    // The laptop's own rules counted a 3 GiB fall in five minutes as a burst (39 GiB an hour).
    var timeline = Timeline(free: 80, before: 7200)
    timeline.ramp(1500, to: 70)
    var before = RuleConfig.released
    before.diskBurstMinGiB = 2
    let levels = foldLevels(timeline, rules: before, capacity: laptop, from: t0 + 600)
    #expect(levels.contains { $0.state.disk == .critical }, "extrapolated to a full disk in under 3 hours")
    var kept = RuleConfig()
    kept.diskBurstMinGiB = 2
    let after = foldLevels(timeline, rules: kept, capacity: laptop, from: t0 + 600)
    #expect(!after.contains { $0.state.disk == .critical }, "10 GiB has not fallen in the last 15 minutes")
    #expect(after.contains { $0.state.disk == .low }, "it is still said: low")
}

@Test func aRealFillStillReachesCritical() {
    var timeline = Timeline(free: 300, before: 7200)
    timeline.ramp(900, to: 150)
    let after = foldLevels(timeline, rules: RuleConfig(), capacity: 2000 << 30, from: t0)
    #expect(after.contains { $0.state.disk == .critical && $0.state.diskBasis == .timeToFull })
}

@Test func aBurstSetsCriticalOnlyOnceItHasHeldForTwelveSamples() {
    // 50 GiB gone at once from 300 GiB: free space really fell, and the burst line projects a full
    // disk in about an hour.
    var timeline = Timeline(free: 300, before: 7200)
    timeline.ramp(5, to: 250)
    timeline.hold(240)
    func firstCritical(_ rules: RuleConfig) -> Double? {
        var rising: Double?
        for index in timeline.samples.indices where timeline.samples[index].ts > t0 {
            let held = Array(timeline.samples[...index].filter { $0.ts >= timeline.samples[index].ts - 7320 })
            var input = RuleInput(now: held.last!.ts, samples: held, folds: [], kinds: [:], drivers: [:], ncpu: 16,
                                  ramBytes: 128 << 30, tickSeconds: 5, rules: rules)
            input.diskCapacity = 2000 << 30
            let state = Rules.systemState(input)
            if state.disk == .critical { rising = held.last!.ts; break }
        }
        return rising
    }
    let released = firstCritical(.released)
    let confirmed = firstCritical(RuleConfig())
    #expect(released != nil, "0.14.0 pages on the first sample the burst line crosses")
    #expect(confirmed != nil, "a burst that holds is still critical")
    if let released, let confirmed {
        #expect(confirmed - released >= 55, "twelve more samples: \(confirmed - released) s")
        #expect(confirmed - released <= 90)
    }
    // Between the two it is low, and says the burst is unconfirmed.
    if let released {
        let held = timeline.samples.filter { $0.ts <= released + 5 && $0.ts >= released - 7320 }
        var input = RuleInput(now: held.last!.ts, samples: held, folds: [], kinds: [:], drivers: [:], ncpu: 16,
                              ramBytes: 128 << 30, tickSeconds: 5, rules: RuleConfig())
        input.diskCapacity = 2000 << 30
        let state = Rules.systemState(input)
        #expect(state.disk == .low)
        #expect(state.burstConfirmed == false)
    }
}

@Test func aBurstsNumbersCarryTheWindowTheyWereTakenOver() {
    // 11:45: free fell 98 MB over the window. The numbers reported must agree with each other.
    var timeline = Timeline(free: 100, before: 7200)
    timeline.ramp(300, to: 100 - 98_164_736 / gib)
    let state = published(timeline, rules: RuleConfig(), capacity: laptop)
    #expect(abs(state.burstSpanSeconds - 300) < 6)
    let rate = state.burstFallBytesPerHour ?? -1
    #expect(abs(rate - 98_164_736.0 / 300 * 3600) / rate < 0.03, "fell_bytes over window_seconds")
}

@Test func aCriticalLevelDropsOnlyAfterTheLowerLevelHasHeldForTen() {
    var timeline = Timeline(free: 40, before: 7200)
    timeline.ramp(120, to: 20)          // critical floor
    timeline.hold(300)
    timeline.ramp(60, to: 45)           // well clear
    timeline.hold(1500)
    let delayed = owner { $0.diskCriticalGiB = 25; $0.diskCriticalExplicit = true; $0.diskFloorClearSeconds = 0; $0.diskFloorMarginGiB = 0 }
    let immediate = owner { $0.diskCriticalGiB = 25; $0.diskCriticalExplicit = true; $0.diskFloorClearSeconds = 0; $0.diskFloorMarginGiB = 0; $0.diskDowngradeSeconds = 0 }
    func lastCritical(_ levels: [(ts: Double, state: SystemState)]) -> Double? { levels.last { $0.state.disk == .critical }?.ts }
    let rose = t0 + 120 + 300 + 60
    let soon = foldLevels(timeline, rules: immediate, capacity: laptop, from: t0)
    let late = foldLevels(timeline, rules: delayed, capacity: laptop, from: t0)
    #expect((lastCritical(soon) ?? 0) <= rose + 60)
    let held = (lastCritical(late) ?? 0) - rose
    #expect(held >= 540 && held <= 660, "critical held for ten minutes after the disk cleared: \(held) s")
    #expect(late.last?.state.disk != .critical)
}

// MARK: Item 2.1: the alarm

private func fakeSen(log: String) throws -> String {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-sen-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let path = directory.appendingPathComponent("sen").path
    try "#!/bin/sh\necho \"$@\" >> '\(log)'\n".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

/// The hints `sen` was called with, once `count` of them are alarms or half a minute has passed.
private func senLog(_ path: String, waiting count: Int) -> [String] {
    let deadline = Date().addingTimeInterval(30)
    while true {
        let lines = ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        if lines.filter({ $0.contains("--id alarm-") }).count >= count || Date() > deadline { return lines }
        usleep(50_000)
    }
}

private func alarmIDs(_ lines: [String]) -> [String] {
    lines.compactMap { $0.components(separatedBy: " --id ").last }.filter { $0.hasPrefix("alarm-") }
}

@Test func theDiskThatRanOutHintsAtTenGiBAndAtEachHalvingAtConstantCritical() throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-hints-\(UUID().uuidString)").path
    let sen = try fakeSen(log: log)
    let sampler = try ReviewSampler(config: """
        {"sen_path":"\(sen)","scope":{"only":["owner:sampler-test"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
        """)
    defer { sampler.close() }
    // 17 Dec: 27 GiB free to 0.11 GiB, over the best part of two hours, critical from 25 GiB.
    let seconds: UInt64 = 6000
    sampler.run(seconds) { max(0.11, 27 - 26.89 * Double($0) / Double(seconds)) }
    let ids = alarmIDs(senLog(log, waiting: 7))
    #expect(ids == ["alarm-10", "alarm-5", "alarm-2.5", "alarm-1.25", "alarm-0.625", "alarm-0.3125", "alarm-0.15625"])
    #expect(sampler.state() == "critical")
    #expect(sampler.held() == "critical", "no level change: the alarm is what spoke")
}

@Test func theAlarmDoesNotRepeatAfterARestartAndRearmsWhenSpaceReturns() throws {
    let log = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-hints-\(UUID().uuidString)").path
    let sen = try fakeSen(log: log)
    let sampler = try ReviewSampler(config: """
        {"sen_path":"\(sen)","scope":{"only":["owner:sampler-test"]},"locations":{"enabled":false},"profiles":{"enabled":false}}
        """)
    defer { sampler.close() }
    sampler.run(600) { _ in 4.0 }
    #expect(alarmIDs(senLog(log, waiting: 2)) == ["alarm-10", "alarm-5"])
    try sampler.restart()
    sampler.run(300) { _ in 4.0 }
    usleep(300_000)
    #expect(alarmIDs(senLog(log, waiting: 2)) == ["alarm-10", "alarm-5"], "a restart is not a new fall")
    // Space comes back (past a quarter above the 10 GiB line) and falls again: it speaks again.
    sampler.run(300) { _ in 20.0 }
    sampler.run(300) { _ in 9.0 }
    #expect(alarmIDs(senLog(log, waiting: 3)) == ["alarm-10", "alarm-5", "alarm-10"])
}

@Test func theAlarmTiersHalveBelowTheFloor() {
    #expect(DiskAlarm.tier(free: 10.0 * gib, floorGiB: 10) == 0)
    #expect(DiskAlarm.tier(free: 9.99 * gib, floorGiB: 10) == 1)
    #expect(DiskAlarm.tier(free: 5.0 * gib, floorGiB: 10) == 2)
    #expect(DiskAlarm.tier(free: 4.9 * gib, floorGiB: 10) == 2)
    #expect(DiskAlarm.tier(free: 2.4 * gib, floorGiB: 10) == 3)
    #expect(DiskAlarm.tier(free: 0, floorGiB: 10) == DiskAlarm.deepest)
    var alarm = DiskAlarm()
    #expect(alarm.advance(free: 27 * gib, floorGiB: 10).isEmpty)
    #expect(alarm.advance(free: 4 * gib, floorGiB: 10) == [1, 2], "a fall past two lines in one sample says both")
    #expect(alarm.advance(free: 0, floorGiB: 0).isEmpty, "off")
}

// MARK: Item 2.4: the reserve and the store

@Test func aFullDiskGivesBackTheReserveAndTheWriteIsRetried() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-reserve-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let reserve = DiskReserve(directory: directory.path, bytes: 1 << 20)
    reserve.maintain(free: 1 << 20)   // too little room: no reserve
    #expect(!reserve.isArmed)
    reserve.maintain(free: 1 << 30)
    #expect(reserve.isArmed)
    let size = (try FileManager.default.attributesOfItem(atPath: directory.appendingPathComponent("reserve.bin").path)[.size] as? Int) ?? 0
    #expect(size == 1 << 20, "real blocks, not a hole")
    #expect(reserve.release())
    #expect(!reserve.release(), "once")
    #expect(DiskReserve.isFull(SQLiteError.statement("database or disk is full", sql: "COMMIT")))
    #expect(!DiskReserve.isFull(SQLiteError.statement("no such table", sql: "SELECT")))
}

@Test func incidentStepsTheStoreCouldNotCommitAreKeptInOrderAndWrittenWhenItCan() {
    let unsaved = UnsavedIncidents()
    func event(_ id: Int64) -> IncidentEvent { IncidentEvent(incidentID: id, ts: 1, kind: .opened, detail: [:]) }
    unsaved.add([], [event(1)], nil, nil)
    unsaved.add([], [event(2)], nil, nil)
    var committed: [Int64] = []
    var failing = true
    for attempt in 0..<2 {
        unsaved.flush { _, events, _, _ in
            if failing { return false }
            committed.append(contentsOf: events.map(\.incidentID))
            return true
        }
        if attempt == 0 {
            #expect(committed.isEmpty)
            failing = false
            unsaved.add([], [event(3)], nil, nil)
        }
    }
    #expect(committed == [1, 2, 3], "oldest first, nothing lost to the failure")
}

// MARK: Item 2.2: the writer

private let key = "claude:00000000-0000-4000-8000-000000000001"
private let other = "claude:00000000-0000-4000-8000-000000000002"
private let third = "claude:00000000-0000-4000-8000-000000000003"

private func writerInput(free: Double, writes: [String: Double], rules: RuleConfig, projects: [String: ProfileView] = [:])
    -> RuleInput {
    let now = t0
    let folds = (0..<60).map { index in
        FoldPoint(ts: now - Double(59 - index) * 60, seconds: 60, systemCPUNs: UInt64(4 * 60 * 1e9),
                  workloads: writes.mapValues { WorkloadFold(writtenBytes: UInt64($0 * gib / 60)) })
    }
    var timeline = Timeline(free: free, before: 3600)
    timeline.hold(0)
    var config = ProfileConfig()
    config.enabled = !projects.isEmpty
    return RuleInput(now: now, samples: timeline.samples, folds: folds, kinds: writes.mapValues { _ in "claude" },
                     drivers: [:], ncpu: 16, ramBytes: 128 << 30, tickSeconds: 5, rules: rules,
                     profiles: projects, profileConfig: config)
}

@Test func aWorkloadThatWroteMoreThanHalfTheFreeSpaceIsAWriterWhateverItsShare() {
    // 17 Dec 11:30: 24 GiB written in the hour onto a disk with 2.1 GiB free, share 0.17 of writes
    // dominated by the kernel and coresymbolicationd.
    let writes = [key: 24.0, "svc:kernel": 80.0, "svc:coresymbolicationd": 40.0]
    let before = Rules.evaluate(writerInput(free: 2.1, writes: writes, rules: owner { $0.diskWriterFreeShare = 0 }))
    #expect(!before.findings.contains { $0.rule == .diskWriter && $0.workload == key }, "the share is 0.17 and free space did not fall")
    let after = Rules.evaluate(writerInput(free: 2.1, writes: writes, rules: RuleConfig()))
    let finding = after.findings.first { $0.rule == .diskWriter && $0.workload == key }
    #expect(finding != nil)
    #expect(finding?.severity == .critical)
    #expect((finding?.evidence.numbers["free_share"] ?? 0) > 5)
    // A disk with room is not troubled by the same writes.
    let roomy = Rules.evaluate(writerInput(free: 900, writes: writes, rules: RuleConfig()))
    #expect(!roomy.findings.contains { $0.rule == .diskWriter && $0.workload == key })
}

@Test func theWorkloadsOfOneProjectAreOneWriter() {
    // Three short-lived jobs of one project, 8 GiB each onto a disk with 40 GiB free (low): each
    // under half of it, together 24 GiB over it.
    let writes = [key: 8.0, other: 8.0, third: 8.0]
    let view = ProfileView(project: "/work/project", members: [key, other, third], envelope: nil, runSeconds: nil)
    let projects = [key: view, other: view, third: view]
    let separate = Rules.evaluate(writerInput(free: 40, writes: writes, rules: owner { $0.diskWriterFreeShare = 0 }, projects: projects))
    #expect(!separate.findings.contains { $0.rule == .diskWriter } || separate.findings.filter { $0.rule == .diskWriter }.count == 3)
    let grouped = Rules.evaluate(writerInput(free: 40, writes: writes, rules: RuleConfig(), projects: projects))
    let writers = grouped.findings.filter { $0.rule == .diskWriter }
    #expect(writers.count == 1, "one finding for the project, not one per job")
    #expect(writers.first?.workload == key, "the lowest key of equal writers carries it")
    #expect(abs((writers.first?.evidence.numbers["written_bytes"] ?? 0) - 24 * gib) < 1_000)
    #expect(writers.first?.evidence.numbers["workloads"] == 3)
    #expect(!grouped.clears.contains(PairKey(workload: other, rule: .diskWriter)), "the others are held, not cleared")
}

// MARK: Item 8: accounting

@Test func aHomeDirectoryCwdLinksNothing() {
    let home = "/Users/owner"
    let dirs = [GrowingDirectory(path: "\(home)/.local/state/plugin", bytes: 3 << 30),
                GrowingDirectory(path: "\(home)/Library/Application Support/app/db", bytes: 2 << 30)]
    // The writer's cwd was the home directory; it had a file open under the second directory.
    let candidates = DiskLinks.candidates(["owner:app": [home]], treeForm: { $0 }, access: PathAccess(home: home, volumes: .denied),
                                          excluding: [home])
    #expect(candidates.cwds["owner:app"] == nil, "home names no directory")
    #expect(candidates.anchors["owner:app"] == nil)
    let links = DiskLinks.link(dirs, cwds: candidates.cwds, anchors: candidates.anchors,
                               writing: ["owner:app": ["\(home)/Library/Application Support/app/db/x.sqlite"]],
                               written: ["owner:app": 5 << 30])
    #expect(links[0].workload == nil, "no cwd link to the plugin state")
    #expect(links[1].workload == "owner:app" && links[1].confidence == .direct, "the file it holds open still links")
    // Before: the home directory as an ordinary cwd linked everything under it.
    let before = DiskLinks.link(dirs, cwds: ["owner:app": [home]], anchors: ["owner:app": [home]], writing: [:], written: ["owner:app": 5 << 30])
    #expect(before.allSatisfy { $0.workload == "owner:app" })
    let root = DiskLinks.candidates(["owner:app": ["/"]], treeForm: { $0 }, access: PathAccess(home: home, volumes: .denied), excluding: [home])
    #expect(root.cwds["owner:app"] == nil)
}

@Test func aCwdLinksOnlyTheGrowingDirectoryOrAnAncestorWithinTwoLevels() {
    let cwds = ["t3:a": ["/data/repo/build/obj/deep"]]
    func link(_ path: String) -> String? {
        DiskLinks.link([GrowingDirectory(path: path, bytes: 1 << 30)], cwds: cwds, anchors: [:], writing: [:], written: ["t3:a": 1]).first?.workload
    }
    #expect(link("/data/repo/build/obj/deep") == "t3:a", "the cwd itself")
    #expect(link("/data/repo/build/obj") == "t3:a", "one level up")
    #expect(link("/data/repo/build") == "t3:a", "two levels up")
    #expect(link("/data/repo") == nil, "three levels up")
    #expect(link("/data/repo/build/obj/deep/x") == "t3:a", "just below the cwd")
    #expect(link("/data/repo/build/obj/deep/x/y/z") == nil)
}

@Test func aCounterThatGoesDownIsAResetAndOneThatWrapsAddsNothing() throws {
    #expect(Ledger.byteRise(500, from: 1_000, elapsed: 5) == 0, "a decrease is a reset")
    #expect(Ledger.byteRise(UInt64.max - 100, from: 1_000, elapsed: 5) == 0, "read back as unsigned after a reset")
    #expect(Ledger.byteRise(10 << 30, from: 1 << 30, elapsed: 5) == 9 << 30, "a real 9 GiB in 5 s stays")

    let kernel = FakeKernel()
    kernel.spawn(42, parent: 1, name: "Google Chrome Helper")
    kernel.procs[42]!.written = 5 << 30
    let ledger = Ledger()
    _ = ledger.tick(now: 0, elapsed: 5, source: kernel)
    kernel.procs[42]!.written = 6 << 30
    _ = ledger.tick(now: 5, elapsed: 5, source: kernel)
    kernel.procs[42]!.written = 1 << 20             // the helper's counter restarts (exec)
    _ = ledger.tick(now: 10, elapsed: 5, source: kernel)
    kernel.procs[42]!.written = UInt64.max - 4096   // and is read back as a wrapped unsigned value
    _ = ledger.tick(now: 15, elapsed: 5, source: kernel)
    let total = try #require(ledger.processTotals(workload: nil, since: 0, until: 15).first)
    #expect(total.writtenBytes <= 1 << 30, "only the real gibibyte: \(total.writtenBytes)")
}

// MARK: Configuration

@Test func theDiskRulesAreConfigurableUnderRulesDisk() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-config-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let path = directory.appendingPathComponent("config.json")
    try """
    {"rules":{"disk":{"low_hours_to_full":12,"critical_hours_to_full":2,"alarm_free_gib":8,"critical_downgrade_seconds":120,
    "floor_margin_gib":1,"floor_clear_seconds":60,"critical_gib":20,"critical_fall_gib":5},
    "disk_burst":{"min_samples":6},"disk_writer":{"free_share":0.25}}}
    """.write(to: path, atomically: true, encoding: .utf8)
    let rules = try DaemonConfig.parse(Data(contentsOf: path), development: false, home: "/Users/x").rules
    #expect(rules.diskLowHoursToFull == 12)
    #expect(rules.diskCriticalHoursToFull == 2)
    #expect(rules.diskAlarmFreeGiB == 8)
    #expect(rules.diskDowngradeSeconds == 120)
    #expect(rules.diskFloorMarginGiB == 1 && rules.diskFloorClearSeconds == 60)
    #expect(rules.diskCriticalGiB == 20 && rules.diskCriticalExplicit)
    #expect(rules.diskCriticalFallGiB == 5)
    #expect(rules.diskBurstMinSamples == 6)
    #expect(rules.diskWriterFreeShare == 0.25)
    #expect(RuleConfig().floors(capacity: 460 << 30).critical == 0.03 * Double(460 << 30))
    #expect(RuleConfig().floors(capacity: 2000 << 30).critical == 25 * gib, "never above the configured figure")
    #expect(RuleConfig().floors(capacity: 100 << 30).critical == 10 * gib, "never below the minimum")
    #expect(RuleConfig().floors(capacity: 0).critical == 25 * gib, "capacity unknown")
    #expect(throws: (any Error).self) {
        try DaemonConfig.parse(Data(#"{"rules":{"disk":{"low_hours_to_full":1,"critical_hours_to_full":5}}}"#.utf8), development: false, home: "/Users/x")
    }
}

@Test func theSamplerDoesNotWaitForAFoldHoldingTheDetectorsLock() throws {
    // Item 2.3: `record` takes only the sampler's lock. A fold that holds the detector's lock for
    // minutes (the disk tree's growth read under it) must not stop the sampler.
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let detector = fixture.daemon.detector
    let sample = SysSample(ts: Int64(t0), cpu: 1, gpu: 0, net: 0, diskIO: 0, mem: 1, memPressure: 1, swapBytes: 0,
                           diskFreeBytes: 100 << 30, diskUsed: 10, netBytes: 0, diskBytes: 0)
    let recorded = DispatchSemaphore(value: 0)
    detector.holdLockForTesting(seconds: 20) {
        // A thread of its own: the global pool starves when the whole suite runs at once.
        Thread {
            detector.record(sample, at: t0, awake: 5)
            recorded.signal()
        }.start()
        #expect(recorded.wait(timeout: .now() + 10) == .success, "the sample was recorded while a fold held the lock")
    }
}

@Test func theWalkerBacksOffWhileFseventsdDropsEvents() {
    #expect(DiskTreeKeeper.backoff(drops: 0) == 1)
    #expect(DiskTreeKeeper.backoff(drops: 3) == 4)
    #expect(DiskTreeKeeper.backoff(drops: 500) == DiskTreeKeeper.maxDropBackoff)
    let share = DiskTreeKeeper.workerCoreShare
    let calm = DiskTreeKeeper.pause(afterCPU: 0.25, wall: 0.25, share: share / DiskTreeKeeper.backoff(drops: 0))
    let dropping = DiskTreeKeeper.pause(afterCPU: 0.25, wall: 0.25, share: share / DiskTreeKeeper.backoff(drops: 9))
    #expect(dropping > 9 * calm * 0.9, "ten times the rest")
}

@Test func aLateSampleLeavesAGapRowAndAnOrdinaryOneDoesNot() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    fixture.tick(0)
    fixture.tick(5)
    fixture.tick(10)
    fixture.tick(70)   // the sampler was starved for a minute while awake
    let deadline = Date().addingTimeInterval(10)
    var gaps = fixture.daemon.database.sampleGaps(limit: 5)
    while gaps.isEmpty, Date() < deadline {
        usleep(50_000)
        gaps = fixture.daemon.database.sampleGaps(limit: 5)
    }
    #expect(gaps.count == 1)
    #expect(gaps.first.map { abs($0.seconds - 60) < 1 } == true)
    for index in 0..<(Database.gapsKept + 5) { try fixture.daemon.database.recordSampleGap(ts: Int64(index) + 10, seconds: 20) }
    #expect(fixture.daemon.database.sampleGaps(limit: 1000).count == Database.gapsKept, "the newest are kept")
}
