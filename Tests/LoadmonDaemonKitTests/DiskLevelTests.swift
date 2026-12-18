// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let gib = 1024.0 * 1024.0 * 1024.0
private let t0 = 1_800_000_000.0

private func samples(from: Double, to: Double, freeAt: (Double) -> Double) -> [SysPoint] {
    stride(from: from, through: to, by: 5).map { ts in
        SysPoint(ts: ts, cpu: 10, mem: 40, memPressure: 1, swapBytes: 0,
                 diskFreeBytes: UInt64(max(0, freeAt(ts))), diskMeasured: true)
    }
}

private func level(at: Double, freeAt: @escaping (Double) -> Double, rules: RuleConfig,
                   previous: SystemState.Disk? = nil, clear: DiskClear? = nil,
                   sustain: DiskClear? = nil, basis: SystemState.DiskBasis? = nil) -> SystemState {
    Rules.systemState(RuleInput(
        now: at, samples: samples(from: at - 7200, to: at, freeAt: freeAt), folds: [], kinds: [:], drivers: [:],
        ncpu: 8, ramBytes: 64 * UInt64(gib), tickSeconds: 5, rules: rules,
        previousDisk: previous, diskClear: clear, burstSustain: sustain, previousBasis: basis))
}

/// Free space falling at `perHour` GiB/h from `start`, flat before that.
private func falling(start: Double, fromGiB: Double, perHour: Double) -> (Double) -> Double {
    { ts in
        let elapsed = max(0, ts - start)
        return (fromGiB - elapsed / 3600 * perHour) * gib
    }
}

@Test func diskHoursAndTheDowngradeHoldAreConfig() throws {
    let config = try DaemonConfig.parse(Data(#"""
    {"rules": {"disk": {"low_hours_to_full": 12, "critical_hours_to_full": 1, "downgrade_after_seconds": 600},
               "disk_burst": {"sustain_seconds": 600, "projected_min_gib": 30}}}
    """#.utf8), development: false, home: "/Users/x")
    #expect(config.rules.diskLowHoursToFull == 12)
    #expect(config.rules.diskCriticalHoursToFull == 1)
    #expect(config.rules.diskClearSeconds == 600)
    #expect(config.rules.diskBurstSustainSeconds == 600)
    #expect(config.rules.diskBurstProjectedMinGiB == 30)
    let defaults = try DaemonConfig.parse(Data("{}".utf8), development: false, home: "/Users/x")
    #expect(defaults.rules.diskLowHoursToFull == 24)
    #expect(defaults.rules.diskCriticalHoursToFull == 3)
    #expect(defaults.rules.diskClearSeconds == 1800)
    #expect(defaults.rules.diskBurstSustainSeconds == 0)
}

@Test func aFreeFloorAndAProjectionNameTheirBasis() {
    let full = level(at: t0, freeAt: { _ in 20 * gib }, rules: RuleConfig())
    #expect(full.disk == .critical)
    #expect(full.diskBasis == .freeFloor)

    var rules = RuleConfig()
    rules.diskBurstMinGiB = 1
    rules.diskCriticalHoursToFull = 1
    let fast = level(at: t0, freeAt: falling(start: t0 - 300, fromGiB: 80, perHour: 39), rules: rules)
    #expect(fast.disk == .low)
    #expect(fast.diskBasis == .timeToFull)
    #expect((fast.levelHoursToFull ?? 0) > 1)
    #expect((fast.levelHoursToFull ?? 99) < 24)
}

@Test func theFifteenthOfDecemberDoesNotCallAShortDownloadCritical() {
    // 15:48 was 70 GiB free and critical on a 5-minute burst of about 39 GiB/h (1.9 h to full).
    // The default burst minimum is 30 GiB, so that download is not a burst. With the minimum
    // lowered so the burst would count, it still does not set critical until it has held for
    // sustain_seconds, unless the projected fill over that wait is already large.
    let download = falling(start: t0 - 300, fromGiB: 73.25, perHour: 39)
    let defaults = level(at: t0, freeAt: download, rules: RuleConfig())
    #expect(defaults.disk != .critical)
    #expect(defaults.burstFellBytes < 30 * gib)

    var eager = RuleConfig()
    eager.diskBurstMinGiB = 1
    // These tests are about the sustain hold; the real-fall guard (DiskFeedbackTests) is off here.
    eager.diskCriticalFallGiB = 0
    eager.diskCriticalFallShare = 0
    let atOnce = level(at: t0, freeAt: download, rules: eager)
    #expect(atOnce.disk == .critical)
    #expect(atOnce.diskBasis == .timeToFull)
    #expect(atOnce.projection == .burst)

    var patient = eager
    patient.diskBurstSustainSeconds = 600
    patient.diskBurstProjectedMinGiB = 30
    let early = level(at: t0, freeAt: download, rules: patient)
    #expect(early.disk != .critical)

    var carried = early.burstSustain
    var later = early
    for minute in 1...12 {
        let at = t0 + Double(minute) * 60
        later = level(at: at, freeAt: falling(start: t0 - 300, fromGiB: 73.25, perHour: 39),
                      rules: patient, sustain: carried)
        carried = later.burstSustain
    }
    #expect(later.disk == .critical)
    #expect(later.diskBasis == .timeToFull)

    let huge = level(at: t0, freeAt: falling(start: t0 - 300, fromGiB: 200, perHour: 400), rules: patient)
    #expect(huge.disk == .critical)
    #expect(huge.projection == .burst)
}

@Test func aLevelDropsOnlyAfterTheDowngradeHold() {
    var rules = RuleConfig()
    rules.diskClearSeconds = 600
    rules.diskDowngradeSeconds = 0 // the critical hold has its own tests (DiskFeedbackTests)
    let flat = { (_: Double) in 100 * gib }
    let held = level(at: t0, freeAt: flat, rules: rules, previous: .critical,
                     clear: DiskClear(seconds: 100, at: t0 - 100), basis: .timeToFull)
    #expect(held.disk == .low)
    #expect(held.diskUnheld == .ok)
    #expect(held.diskBasis == .timeToFull)
    let hint = SentinelHint(kind: .diskLevel, id: held.disk.rawValue, basis: held.diskBasis?.rawValue)
    #expect(hint.basis == "time_to_full")
    #expect(hint.id == "low")

    let released = level(at: t0, freeAt: flat, rules: rules, previous: .low,
                         clear: DiskClear(seconds: 700, at: t0 - 700), basis: .timeToFull)
    #expect(released.disk == .ok)
    #expect(released.diskBasis == nil)
}
