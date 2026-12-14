// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// What loadmon 0.14.0 (`f166931`) published, frozen: the release this build must never be
/// worse than (🎯T76). The functions are that commit's `Rules.systemState` (its disk part and
/// its CPU and memory windows), `sustainedFillRate`, `fillRate` and `freeFall`, copied as they
/// were, with its thresholds as constants and its own point type, so nothing here follows the
/// code under test. `record` and `seed` are which samples its detector held: what
/// `Detector.record` kept and what `Daemon.init` seeded after a restart. Do not edit it to make
/// a test pass: it is the oracle.
enum Reference014 {
    struct Point {
        var ts: Double
        var freeBytes: UInt64
        var measured: Bool
        var cpu = 0.0
        var memPressure = 1
    }

    // RuleConfig and Config at f166931.
    static let cpuBusyPercent = 85.0
    static let cpuBusySeconds = 300.0
    static let memWarnLevel = 2
    static let memCriticalLevel = 4
    static let memWarnSeconds = 120.0
    static let memCriticalSeconds = 60.0
    static let tickSeconds = 5.0
    static let foldSeconds = 60.0
    /// `RuleConfig.longestWindow`: the largest of its windows, the disk's two hours.
    static let longestWindow = 7200.0

    /// `Detector.record` at f166931: the new sample, and nothing more than `longestWindow` and
    /// two folds older than it. Samples leave only when another arrives.
    static func record(_ point: Point, into samples: inout [Point]) {
        samples.append(point)
        let horizon = point.ts - (longestWindow + 2 * foldSeconds)
        if let first = samples.first, first.ts < horizon {
            samples.removeFirst(samples.prefix { $0.ts < horizon }.count)
        }
    }

    /// `Daemon.init` at f166931: after a restart at `now` the detector holds the stored rows of
    /// the last `longestWindow`. 0.14.0 stored no row for a sample whose probe failed
    /// (`Daemon.tick`: "don't write a system row whose free space was not measured"), so those
    /// samples are gone, their CPU and memory with them; and a row with zero bytes free was read
    /// back as no reading.
    static func seed(_ rows: [Point], now: Double) -> [Point] {
        rows.filter { $0.measured && $0.ts >= now - longestWindow }.map { row in
            var point = row
            point.measured = row.freeBytes > 0
            return point
        }
    }

    /// `Rules.systemState` at f166931, its CPU and memory part: whether the CPU is `busy`, and
    /// memory 0 `ok`, 1 `warn`, 2 `critical`.
    static func system(_ samples: [Point], now: Double) -> (cpuBusy: Bool, memory: Int) {
        // A window counts only when the samples reach back to its start.
        func window(_ seconds: Double) -> ArraySlice<Point>? {
            guard let first = samples.first, first.ts <= now - seconds + 1.5 * tickSeconds else { return nil }
            let start = samples.firstIndex { $0.ts > now - seconds } ?? samples.count
            let slice = samples[start...]
            return slice.isEmpty ? nil : slice
        }
        var cpuBusy = false
        if let busy = window(cpuBusySeconds) {
            let mean = busy.reduce(0) { $0 + $1.cpu } / Double(busy.count)
            if mean >= cpuBusyPercent { cpuBusy = true }
        }
        var memory = 0
        if let critical = window(memCriticalSeconds), critical.allSatisfy({ $0.memPressure >= memCriticalLevel }) {
            memory = 2
        } else if let warn = window(memWarnSeconds), warn.allSatisfy({ $0.memPressure >= memWarnLevel }) {
            memory = 1
        }
        return (cpuBusy, memory)
    }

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
