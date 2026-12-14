// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The disk forecast of section 9.1 (🎯T76). docs/disk-forecast.md states what it guarantees
/// and why it is built this way.
///
/// Every rate is a slope on one curve. Each disk reading is placed at the seconds loadmon had
/// been watching up to it, and at how far free space had fallen while it watched. Time nobody
/// watched (the Mac asleep, loadmon down) has no width on that curve and the change in free
/// space across it has no height, so no rate can be a difference across unwatched time.
enum DiskForecast {
    /// One disk reading on the watched curve.
    struct Reading: Equatable {
        /// Real time.
        var ts: Double
        /// Seconds of watching up to this reading.
        var watched: Double
        /// Bytes free space has fallen while watched, up to this reading. Negative when it rose.
        var fell: Double
        /// The awake span it belongs to. Readings of one span are joined by watching alone.
        var span: Int
        var freeBytes: UInt64
    }

    /// What one evaluation knows about the disk: the samples up to its own time, and no later.
    struct History {
        /// The readings no evidence is barred from joining, oldest first.
        var readings: [Reading] = []
        /// The newest reading, whatever its age.
        var latest: Reading?
        /// Real seconds since the newest reading, or since the first sample when there has been
        /// none. Nil with no samples.
        var age: Double?
        /// A reading within `gap` of the evaluation.
        var fresh = false
        /// A sample of any kind within `gap` of the evaluation.
        var watching = false
        /// Samples exist after the evaluation's time: it is judging the past.
        var later = false
    }

    /// The watched curve as of `now`. Consecutive samples at most `gap` apart are continuous
    /// watching, and so is a longer interval the sampler proved awake (`SysPoint.awake`). Any
    /// other interval is unwatched and starts a new awake span.
    static func history(_ samples: [SysPoint], now: Double, gap: Double) -> History {
        var history = History()
        var watched = 0.0
        var fell = 0.0
        var span = 0
        var previous: SysPoint?
        var first: Double?
        for sample in samples {
            guard sample.ts <= now else {
                history.later = true
                continue
            }
            if first == nil { first = sample.ts }
            if let previous {
                let step = sample.ts - previous.ts
                if step <= gap || sample.awake { watched += max(0, step) } else { span += 1 }
            }
            previous = sample
            guard sample.diskMeasured else { continue }
            if let last = history.latest {
                if last.span == span {
                    fell += Double(last.freeBytes) - Double(sample.diskFreeBytes)
                } else if watched - last.watched > gap {
                    // The probe was blind next to unwatched time (a restart in the middle of an
                    // outage). What the disk did there is unknown: nothing joins across it.
                    history.readings.removeAll(keepingCapacity: true)
                }
            }
            let reading = Reading(ts: sample.ts, watched: watched, fell: fell, span: span, freeBytes: sample.diskFreeBytes)
            history.readings.append(reading)
            history.latest = reading
        }
        if let latest = history.latest {
            history.age = now - latest.ts
            history.fresh = now - latest.ts <= gap
        } else if let first {
            history.age = now - first
        }
        history.watching = previous.map { now - $0.ts <= gap } ?? false
        return history
    }

    /// The stretch of `grain` seconds of watching that ends at reading `end`: it starts at the
    /// latest reading at least `grain` before. Its pace, in bytes an hour, is exact whatever
    /// happened between the two readings. Nil when that reading is more than `slack` further
    /// back: nothing was read where the stretch should begin.
    static func stretch(_ readings: [Reading], end: Int, grain: Double, slack: Double) -> (start: Int, pace: Double)? {
        let target = readings[end].watched - grain
        var low = 0
        var high = end
        while low < high {
            let middle = (low + high) / 2
            if readings[middle].watched <= target { low = middle + 1 } else { high = middle }
        }
        let start = low - 1
        guard start >= 0 else { return nil }
        let seconds = readings[end].watched - readings[start].watched
        guard seconds > 0, seconds <= grain + slack else { return nil }
        return (start, (readings[end].fell - readings[start].fell) / seconds * 3600)
    }

    /// The slowest pace over every `grain` stretch, back from the latest reading with no hole,
    /// until one ends at least `lasted` before it. That stretch lies wholly before any fall
    /// younger than `lasted`, so a positive result proves the fall is at least that old.
    /// `complete` is false when the stretches stop short: history too short, or a hole.
    ///
    /// `covered` is how far back a finer scale already reaches. The stretches need only join
    /// that, not end at the latest reading: after a few minutes without a reading, the stretch
    /// that would end now has nowhere to start, and the present already covers those minutes.
    /// `reach` is how far back these stretches cover in turn.
    static func sustained(_ readings: [Reading], grain: Double, lasted: Double, slack: Double,
                          covered: Double) -> (slowest: Double?, complete: Bool, reach: Double) {
        guard let last = readings.last, grain > 0 else { return (nil, false, covered) }
        var reach = covered
        var slowest: Double?
        for end in readings.indices.reversed() {
            guard let found = stretch(readings, end: end, grain: grain, slack: slack) else { continue }
            guard readings[end].watched >= reach - slack else { break }
            slowest = min(slowest ?? found.pace, found.pace)
            reach = min(reach, readings[found.start].watched)
            if readings[end].watched <= last.watched - lasted { return (slowest, true, reach) }
        }
        return (slowest, false, reach)
    }

    /// The pace over the last `gap` seconds, all of them in the latest awake span, so in real
    /// time, and how far back on the watched curve that reaches. Nil until that much has been
    /// watched since any unwatched time.
    static func present(_ readings: [Reading], gap: Double) -> (pace: Double, reach: Double)? {
        guard let end = readings.indices.last, let found = stretch(readings, end: end, grain: gap, slack: gap),
              readings[found.start].span == readings[end].span else { return nil }
        return (found.pace, readings[found.start].watched)
    }

    /// The fill rate the level and Sentinel act on, in bytes an hour. Three nested scales, each
    /// the slowest of its own stretches and of the scale below: the present (the last `gap`),
    /// fast (`diskSustainStepSeconds` stretches, lasting `diskFastSustainSeconds`) and long
    /// (`diskProjectionSeconds` stretches, lasting `diskSustainSeconds` and a gap, so a fall
    /// of exactly `diskSustainSeconds` never counts).
    ///
    /// The fast scale speaks alone only to say critical. Otherwise the rate is the long one,
    /// which cannot exceed the fast. While the evidence is incomplete nothing positive is
    /// published; a pace of zero or below already seen is, because the slowest can only be
    /// slower. Nil without a present: the readings do not reach now.
    static func rate(_ readings: [Reading], rules r: RuleConfig) -> Double? {
        guard let last = readings.last, let now = present(readings, gap: r.diskGapSeconds) else { return nil }
        let step = r.diskSustainStepSeconds > 0 ? min(r.diskSustainStepSeconds, r.diskFastSustainSeconds)
                                                : r.diskFastSustainSeconds
        let fast = sustained(readings, grain: step, lasted: r.diskFastSustainSeconds, slack: r.diskGapSeconds,
                             covered: now.reach)
        let quick = min(fast.slowest ?? now.pace, now.pace)
        if fast.complete, quick > 0, Double(last.freeBytes) / quick < r.diskCriticalHoursToFull { return quick }
        let long = sustained(readings, grain: r.diskProjectionSeconds, lasted: r.diskSustainSeconds + r.diskGapSeconds,
                             slack: r.diskGapSeconds, covered: fast.reach)
        let slowest = min(long.slowest ?? quick, quick)
        if fast.complete, long.complete { return slowest }
        return slowest <= 0 ? slowest : nil
    }

    /// The least-squares line through the last `window` seconds of the watched curve, in bytes
    /// an hour: the hour's line as fitted now, held to no evidence. Nil when the readings cover
    /// less than half the window.
    static func line(_ readings: [Reading], window: Double) -> Double? {
        guard let last = readings.last else { return nil }
        let points = readings.filter { $0.watched >= last.watched - window }
        return slope(points.map { ($0.watched, $0.fell) }, minimumSpan: window / 2)
    }

    /// The burst projection (🎯T11): the line through the readings of the latest awake span in
    /// the `diskBurstSeconds` of real time before `now`, and how far free space fell across
    /// them. A drop across unwatched time is in another span, so it is never a burst.
    static func burst(_ readings: [Reading], now: Double, rules r: RuleConfig) -> (rate: Double?, fell: Double) {
        guard let last = readings.last else { return (nil, 0) }
        let points = readings.filter { $0.span == last.span && $0.ts >= now - r.diskBurstSeconds }
        guard let first = points.first else { return (nil, 0) }
        let rate = slope(points.map { ($0.ts, $0.fell) }, minimumSpan: r.diskBurstSeconds / 2)
        return (rate, max(0, last.fell - first.fell))
    }

    /// The least-squares slope of `y` over `x`, times an hour. Nil when the points span less
    /// than `minimumSpan`.
    static func slope(_ points: [(x: Double, y: Double)], minimumSpan: Double) -> Double? {
        guard points.count >= 2, let first = points.first, let last = points.last, last.x - first.x >= minimumSpan else { return nil }
        let n = Double(points.count)
        let meanX = points.reduce(0) { $0 + ($1.x - first.x) } / n
        let meanY = points.reduce(0) { $0 + ($1.y - first.y) } / n
        var sxy = 0.0
        var sxx = 0.0
        for point in points {
            let dx = point.x - first.x - meanX
            sxy += dx * (point.y - first.y - meanY)
            sxx += dx * dx
        }
        guard sxx > 0 else { return nil }
        return sxy / sxx * 3600
    }

    /// Seconds of watching between two real times, whatever the cadence of the evaluations
    /// that ask: the hold counts these, so time asleep is not time the forecast was clear.
    static func watched(_ samples: [SysPoint], from: Double, to: Double, gap: Double) -> Double {
        guard to > from else { return 0 }
        var total = 0.0
        var previous: SysPoint?
        for sample in samples where sample.ts <= to {
            if let previous, sample.ts - previous.ts <= gap || sample.awake {
                total += max(0, sample.ts - max(previous.ts, from))
            }
            previous = sample
        }
        if let previous, to - previous.ts <= gap { total += max(0, to - max(previous.ts, from)) }
        return total
    }

    /// Seconds of watching up to each sample, for trimming history: a sleep does not age it out.
    static func watchedTimes(_ samples: [SysPoint], gap: Double) -> [Double] {
        var watched = 0.0
        var previous: Double?
        return samples.map { sample in
            if let previous {
                let step = sample.ts - previous
                if step <= gap || sample.awake { watched += max(0, step) }
            }
            previous = sample.ts
            return watched
        }
    }
}

/// How long the disk forecast has been clear, for the hold (🎯T76): `seconds` of watching with
/// no forecast level, counted up to the evaluation at `at`.
public struct DiskClear: Equatable, Sendable {
    public var seconds: Double
    public var at: Double

    public init(seconds: Double, at: Double) {
        self.seconds = seconds
        self.at = at
    }
}
