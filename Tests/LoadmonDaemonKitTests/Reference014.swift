// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The disk forecast of loadmon 0.14.0 (`f166931`), frozen: the release this build must never be
/// worse than (🎯T76). The functions are that commit's `Rules.systemState` (its disk part),
/// `sustainedFillRate`, `fillRate` and `freeFall`, copied as they were, with its thresholds as
/// constants and its own point type, so nothing here follows the code under test. Do not edit it
/// to make a test pass: it is the oracle.
enum Reference014 {
    struct Point {
        var ts: Double
        var freeBytes: UInt64
        var measured: Bool
    }

    // RuleConfig at f166931.
    static let diskLowGiB = 60.0
    static let diskCriticalGiB = 25.0
    static let diskProjectionSeconds = 3600.0
    static let diskLowHoursToFull = 24.0
    static let diskSustainSeconds = 3600.0
    static let diskSustainStepSeconds = 300.0
    static let diskFastSustainSeconds = 900.0
    static let diskCriticalHoursToFull = 3.0
    static let diskBurstSeconds = 300.0
    static let diskBurstMinGiB = 30.0
    static let gib = 1024.0 * 1024 * 1024

    /// What 0.14.0 said, before its hold: 0 `ok`, 1 `low`, 2 `critical`.
    struct Verdict {
        var level = 0
        var fillBytesPerHour: Double?
        var rawFillBytesPerHour: Double?
        var burstFillBytesPerHour: Double?
        var burstFellBytes = 0.0
        var burst = false
        var freeBytes: UInt64 = 0
    }

    /// `Rules.systemState` at f166931, its disk part, with `samples` what its detector held
    /// and `now` the fold's boundary, or the last sample's time for a request.
    static func verdict(_ samples: [Point], now: Double) -> Verdict {
        var state = Verdict()
        let disk = samples.last { $0.measured }
        state.freeBytes = disk?.freeBytes ?? 0

        let free = Double(state.freeBytes)
        let fill = sustainedFillRate(samples, now: now)
        state.rawFillBytesPerHour = fillRate(samples, since: now - diskProjectionSeconds, minimumSpan: diskProjectionSeconds / 2)
        state.fillBytesPerHour = fill
        let hoursToFull = fill.flatMap { rate in rate > 0 ? free / rate : nil }
        let burst = fillRate(samples, since: now - diskBurstSeconds, minimumSpan: diskBurstSeconds / 2)
        state.burstFillBytesPerHour = burst
        let burstHoursToFull = burst.flatMap { rate in rate > 0 ? free / rate : nil }
        state.burstFellBytes = freeFall(samples, since: now - diskBurstSeconds)
        if state.burstFellBytes >= diskBurstMinGiB * gib, let fast = burstHoursToFull,
           fast < (hoursToFull ?? .infinity) {
            state.burst = true
        }
        let hours = state.burst ? burstHoursToFull : hoursToFull
        if disk != nil {
            if free == 0 || free < diskCriticalGiB * gib || (hours.map { $0 < diskCriticalHoursToFull } ?? false) {
                state.level = 2
            } else if free < diskLowGiB * gib || (hours.map { $0 < diskLowHoursToFull } ?? false) {
                state.level = 1
            }
        }
        return state
    }

    static func sustainedFillRate(_ samples: [Point], now: Double) -> Double? {
        func slowest(over window: Double) -> Double? {
            guard let current = fillRate(samples, since: now - diskProjectionSeconds,
                                         minimumSpan: diskProjectionSeconds / 2) else { return nil }
            var slowest = current
            if let recent = fillRate(samples, since: now - diskFastSustainSeconds, minimumSpan: diskFastSustainSeconds / 2) {
                slowest = min(slowest, recent)
            }
            var back = diskSustainStepSeconds
            while back <= window, diskSustainStepSeconds > 0 {
                let end = now - back
                if let earlier = fillRate(samples, since: end - diskProjectionSeconds, until: end,
                                          minimumSpan: diskProjectionSeconds / 2) {
                    slowest = min(slowest, earlier)
                }
                back += diskSustainStepSeconds
            }
            return slowest
        }
        guard let slow = slowest(over: diskSustainSeconds) else { return nil }
        guard let last = samples.last(where: { $0.measured }) else { return slow }
        if let fast = slowest(over: diskFastSustainSeconds), fast > 0,
           Double(last.freeBytes) / fast < diskCriticalHoursToFull {
            return max(slow, fast)
        }
        return slow
    }

    static func fillRate(_ samples: [Point], since: Double, until: Double = .infinity, minimumSpan: Double) -> Double? {
        let points = samples.filter { $0.ts >= since && $0.ts <= until && $0.measured }
        guard points.count >= 2, let first = points.first, let last = points.last, last.ts - first.ts >= minimumSpan else { return nil }
        let n = Double(points.count)
        let meanX = points.reduce(0) { $0 + ($1.ts - first.ts) } / n
        let meanY = points.reduce(0) { $0 + Double($1.freeBytes) } / n
        var sxy = 0.0
        var sxx = 0.0
        for point in points {
            let dx = point.ts - first.ts - meanX
            sxy += dx * (Double(point.freeBytes) - meanY)
            sxx += dx * dx
        }
        guard sxx > 0 else { return nil }
        return -(sxy / sxx) * 3600
    }

    static func freeFall(_ samples: [Point], since: Double) -> Double {
        let points = samples.filter { $0.ts >= since && $0.measured }
        guard let first = points.first, let last = points.last else { return 0 }
        return max(0, Double(first.freeBytes) - Double(last.freeBytes))
    }
}
