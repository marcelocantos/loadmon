// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The disk forecast as loadmon 0.14.0 released it (🎯T76, docs/disk-forecast.md).
///
/// The rate and the level's forecast part are this, unchanged, on the samples 0.14.0 would
/// have held, a stale probe included. Whatever the build adds is around it (the probe's age
/// is reported; the hold counts readings), never inside it, so no history can make the build
/// later than the release to a level, or give a level the release would not. A change here
/// is a change to what every reader of the forecast was promised; `DiskDifferentialTests`
/// holds it to a frozen copy.
enum ReleasedForecast {
    /// The samples the 0.14.0 detector held when it judged the moment `now`: everything up to
    /// the tick that closed that fold, which is the first sample at or after it. A request is
    /// judged after the last sample, and holds them all.
    static func held(_ samples: [SysPoint], at now: Double) -> ArraySlice<SysPoint> {
        guard let closing = samples.firstIndex(where: { $0.ts >= now }) else { return samples[...] }
        return samples[...closing]
    }

    /// The fill rate the level and Sentinel act on: the hour's line, re-fitted at every step
    /// back across `diskSustainSeconds`, and the slowest of those fits. It is high only when the
    /// disk has been filling at that pace for the whole sustain window; a burst that ended, or
    /// began within it, is outvoted by the fits that predate it. A fill fast enough to reach
    /// `diskCriticalHoursToFull` is held to `diskFastSustainSeconds` instead, so an emergency is
    /// not delayed by the rule that quiets the routine. The fall must also be going on in the
    /// last `diskFastSustainSeconds`. Nil when the current fit is.
    static func sustainedFillRate(_ samples: ArraySlice<SysPoint>, now: Double, rules r: RuleConfig) -> Double? {
        func slowest(over window: Double) -> Double? {
            guard let current = fillRate(samples, since: now - r.diskProjectionSeconds,
                                         minimumSpan: r.diskProjectionSeconds / 2) else { return nil }
            var slowest = current
            // A burst that has ended leaves the hour's line sloped for another hour: the fall must
            // also be going on now.
            if let recent = fillRate(samples, since: now - r.diskFastSustainSeconds, minimumSpan: r.diskFastSustainSeconds / 2) {
                slowest = min(slowest, recent)
            }
            var back = r.diskSustainStepSeconds
            while back <= window, r.diskSustainStepSeconds > 0 {
                let end = now - back
                if let earlier = fillRate(samples, since: end - r.diskProjectionSeconds, until: end,
                                          minimumSpan: r.diskProjectionSeconds / 2) {
                    slowest = min(slowest, earlier)
                }
                back += r.diskSustainStepSeconds
            }
            return slowest
        }
        guard let slow = slowest(over: r.diskSustainSeconds) else { return nil }
        guard let last = samples.last(where: { $0.diskMeasured }) else { return slow }
        if let fast = slowest(over: r.diskFastSustainSeconds), fast > 0,
           Double(last.diskFreeBytes) / fast < r.diskCriticalHoursToFull {
            return max(slow, fast)
        }
        return slow
    }

    /// Bytes an hour by which free space falls on the least-squares line (negative when it
    /// rises); nil when the samples cover less than `minimumSpan`.
    static func fillRate(_ samples: ArraySlice<SysPoint>, since: Double, until: Double = .infinity, minimumSpan: Double) -> Double? {
        let points = samples.filter { $0.ts >= since && $0.ts <= until && $0.diskMeasured }
        guard points.count >= 2, let first = points.first, let last = points.last, last.ts - first.ts >= minimumSpan else { return nil }
        let n = Double(points.count)
        let meanX = points.reduce(0) { $0 + ($1.ts - first.ts) } / n
        let meanY = points.reduce(0) { $0 + Double($1.diskFreeBytes) } / n
        var sxy = 0.0
        var sxx = 0.0
        for point in points {
            let dx = point.ts - first.ts - meanX
            sxy += dx * (Double(point.diskFreeBytes) - meanY)
            sxx += dx * dx
        }
        guard sxx > 0 else { return nil }
        return -(sxy / sxx) * 3600
    }

    /// How far free space fell from the start of the window to now (0 when it rose).
    static func freeFall(_ samples: ArraySlice<SysPoint>, since: Double) -> Double {
        let points = samples.filter { $0.ts >= since && $0.diskMeasured }
        guard let first = points.first, let last = points.last else { return 0 }
        return max(0, Double(first.diskFreeBytes) - Double(last.diskFreeBytes))
    }
}

/// The hold's count (🎯T76), and the history's trim.
enum DiskHold {
    /// Seconds between two real times in which readings were arriving: between consecutive
    /// readings at most `gap` apart. `through` is the last reading counted up to, or `from`
    /// with none. The hold counts these, so time asleep, time without a reading and a late
    /// evaluation add nothing, and nothing after the last reading is counted until another
    /// confirms it.
    static func read(_ samples: [SysPoint], from: Double, to: Double, gap: Double) -> (seconds: Double, through: Double) {
        var total = 0.0
        var through = from
        var reading: Double?
        for sample in samples where sample.ts <= to && sample.diskMeasured {
            if let reading, sample.ts - reading <= gap, sample.ts > from { total += sample.ts - max(reading, from) }
            reading = sample.ts
            through = max(through, sample.ts)
        }
        return (total, through)
    }

    /// Seconds of sampling up to each sample, a gap or less at a time, for trimming history: a
    /// sleep does not age it out.
    static func watchedTimes(_ samples: [SysPoint], gap: Double) -> [Double] {
        var total = 0.0
        var previous: Double?
        return samples.map { sample in
            if let previous {
                let step = max(0, sample.ts - previous)
                if step <= gap { total += step }
            }
            previous = sample.ts
            return total
        }
    }
}

/// How long the disk forecast has been clear, for the hold (🎯T76): `seconds` in which readings
/// were arriving and the forecast set no level, counted up to the reading at `at`.
public struct DiskClear: Equatable, Sendable {
    public var seconds: Double
    public var at: Double

    public init(seconds: Double, at: Double) {
        self.seconds = seconds
        self.at = at
    }
}
