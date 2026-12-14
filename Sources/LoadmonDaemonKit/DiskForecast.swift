// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// How the time between a sample and the one before it is known (🎯T76).
public enum Watching: Int, Sendable {
    /// Nothing is recorded about it. At most a gap long it counts as watched (an ordinary tick,
    /// or a row from before this was recorded); longer, as unwatched.
    case plain = 0
    /// The Mac was proved awake for all of it, however long: a late tick, a daemon restart.
    case awake = 1
    /// The Mac slept, or was off, for some of it, however short.
    case slept = 2
}

/// The disk forecast of section 9.1 (🎯T76). docs/disk-forecast.md states what it guarantees
/// and why it is built this way.
///
/// Every rate is a slope on one curve. Each disk reading is placed at the seconds loadmon had
/// been watching up to it, and at how far free space had fallen while it watched. Time the Mac
/// slept has no width on that curve and the change in free space across it has no height, so
/// no rate can be a difference across a sleep. Time awake without a reading (the probe failing,
/// the sampler starved, the daemon restarting) keeps its real width and its real fall.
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
        /// The readings evidence may join, oldest first.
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

    /// Whether the time between a sample and the one `step` seconds before it was watched.
    static func watched(_ sample: SysPoint, step: Double, gap: Double) -> Bool {
        switch sample.since {
        case .awake: return true
        case .slept: return false
        case .plain: return step <= gap
        }
    }

    /// The watched curve as of `now`. Readings of one awake span are joined in real time,
    /// across whatever went unread between them. Across unwatched time the next reading joins
    /// at the same place, at no height. Time awake without a reading on one side of unwatched
    /// time has no reading to close it, so what the disk did in it is unknown: up to `bridge`
    /// of that is passed over, and past it the curve starts again.
    static func history(_ samples: [SysPoint], now: Double, gap: Double, bridge: Double) -> History {
        var history = History()
        var watched = 0.0
        var fell = 0.0
        var span = 0
        // Watched seconds since the last reading, in its span and in later ones.
        var unread = 0.0
        var previous: SysPoint?
        var first: Double?
        for sample in samples {
            guard sample.ts <= now else {
                history.later = true
                continue
            }
            if first == nil { first = sample.ts }
            if let previous {
                let step = max(0, sample.ts - previous.ts)
                if DiskForecast.watched(sample, step: step, gap: gap) { unread += step } else { span += 1 }
            }
            previous = sample
            guard sample.diskMeasured else { continue }
            if let last = history.latest {
                if last.span == span {
                    watched += unread
                    fell += Double(last.freeBytes) - Double(sample.diskFreeBytes)
                } else if unread > bridge {
                    history.readings.removeAll(keepingCapacity: true)
                }
            }
            unread = 0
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
    /// happened between the two readings. Nil when that reading is more than `bridge` further
    /// back: too much went unread for this grain to say anything there.
    static func stretch(_ readings: [Reading], end: Int, grain: Double, bridge: Double) -> (start: Int, pace: Double)? {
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
        guard seconds > 0, seconds <= grain + bridge else { return nil }
        return (start, (readings[end].fell - readings[start].fell) / seconds * 3600)
    }

    /// One grain of the forecast: stretches this long, and how long a fall must have lasted to
    /// count at it.
    struct Scale: Equatable {
        var grain: Double
        var lasted: Double
    }

    /// What the stretches of one grain show, from the latest reading back with no hole.
    struct Evidence {
        /// The slowest stretch ending at least a grain before the latest reading: the fall as
        /// it was, without its newest stretch. Nil with none.
        var before: Double?
        /// The slowest stretch ending within a grain of the latest reading: the fall as it is.
        /// Nil when no stretch ends at the latest reading.
        var recent: Double?
        /// One stretch ends at least `lasted` before the latest reading. It lies wholly before
        /// any fall younger than that, so a positive `before` proves the fall is that old.
        var complete = false

        /// The slowest of them all.
        var slowest: Double? {
            guard let recent else { return nil }
            return min(before ?? recent, recent)
        }
    }

    static func evidence(_ readings: [Reading], scale: Scale, bridge: Double) -> Evidence {
        var evidence = Evidence()
        guard let last = readings.last, scale.grain > 0 else { return evidence }
        var reach = last.watched
        for end in readings.indices.reversed() {
            guard let found = stretch(readings, end: end, grain: scale.grain, bridge: bridge) else {
                // No stretch ends now: this grain cannot say what the fall is doing.
                if end == readings.count - 1 { return evidence }
                continue
            }
            // A hole: nothing older joins what has been gathered.
            guard readings[end].watched >= reach else { break }
            reach = min(reach, readings[found.start].watched)
            if readings[end].watched > last.watched - scale.grain {
                evidence.recent = min(evidence.recent ?? found.pace, found.pace)
            } else {
                evidence.before = min(evidence.before ?? found.pace, found.pace)
            }
            if readings[end].watched <= last.watched - scale.lasted {
                evidence.complete = true
                break
            }
        }
        return evidence
    }

    /// The grains, finest first: the gap, doubling up to the projection window. A fall must have
    /// lasted `diskFastSustainSeconds` to count, or two grains if that is longer: the stretches
    /// that show how it has been then end over at least a grain, and a fall that comes in lumps
    /// further apart than the grain always leaves one of them flat. At the coarsest it is
    /// `diskSustainSeconds` and a gap, so a fall of exactly that never counts.
    static func scales(_ r: RuleConfig) -> [Scale] {
        var scales: [Scale] = []
        var grain = r.diskGapSeconds
        while grain > 0, grain < r.diskProjectionSeconds {
            scales.append(Scale(grain: grain, lasted: max(r.diskFastSustainSeconds, 2 * grain)))
            grain *= 2
        }
        scales.append(Scale(grain: r.diskProjectionSeconds, lasted: r.diskSustainSeconds + r.diskGapSeconds))
        return scales
    }

    /// Whether the latest awake span reaches back `gap` seconds from the latest reading: the
    /// present has been watched in real time since any sleep. Until then readings from before
    /// the sleep would speak for now.
    static func present(_ readings: [Reading], gap: Double) -> Bool {
        guard let last = readings.last else { return false }
        return readings.last { $0.watched <= last.watched - gap }?.span == last.span
    }

    /// The fill rate the level and Sentinel act on, in bytes an hour.
    ///
    /// A fall counts at a level's pace (full within `diskCriticalHoursToFull`, or
    /// `diskLowHoursToFull`) when there is a grain at which it has held that pace for as long
    /// as the grain requires, at the finest such grain its newest stretches hold it too, and
    /// no finer grain at which it was unbroken shows it stopped. A smooth fall is judged at
    /// the finest grain, so it is seen to stop within the gap; one that arrives in lumps is
    /// judged at the grain of its lumps, and a pause no longer than the ones it has already
    /// shown does not end it. `low` also needs the coarsest grain's evidence, which a fall of
    /// an hour or less never has.
    ///
    /// The rate is the slowest stretch at that grain. With no level reached it is the slowest
    /// stretch at any grain: zero or below as soon as one is seen, positive only once the
    /// coarsest evidence is complete. Nil without a present: the readings do not reach now.
    static func rate(_ readings: [Reading], rules r: RuleConfig) -> Double? {
        let bridge = r.diskSustainStepSeconds
        guard let last = readings.last, present(readings, gap: r.diskGapSeconds) else { return nil }
        let free = Double(last.freeBytes)
        let shown = scales(r).map { evidence(readings, scale: $0, bridge: bridge) }
        /// The slowest stretch at the finest grain whose history holds the pace. Nil when there
        /// is none, or when a finer grain at which the fall was unbroken shows it broken now:
        /// its history fell throughout and its newest stretch did not fall at all.
        func steady(_ holds: (Double) -> Bool) -> Double? {
            for evidence in shown where evidence.complete {
                guard let before = evidence.before, let recent = evidence.recent else { continue }
                if holds(before) { return min(before, recent) }
                if before > 0, recent <= 0 { return nil }
            }
            return nil
        }
        let critical = free / r.diskCriticalHoursToFull
        if let pace = steady({ $0 >= critical }), pace > 0, pace >= critical { return pace }
        let coarsest = shown.last.flatMap { $0.complete ? $0.slowest : nil }
        let low = free / r.diskLowHoursToFull
        if let pace = steady({ $0 >= low }), let coarsest, pace > 0, pace >= low, coarsest >= low { return min(pace, coarsest) }
        // No level. The rate is then the slowest stretch at any grain: what is known not to be a
        // fall is said, and a fall too slow to matter only once the coarsest evidence is complete.
        guard let slowest = shown.compactMap(\.slowest).min() else { return nil }
        if slowest <= 0 { return slowest }
        return coarsest != nil && slowest < low ? slowest : nil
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
    /// them. A drop across a sleep is in another span, so it is never a burst.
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

    /// Seconds between two real times in which readings were arriving: between consecutive
    /// readings at most `gap` apart with watching between them. `through` is the last reading
    /// counted up to, or `from` with none. The hold counts these, so time asleep, time without
    /// a reading and a late evaluation add nothing, and nothing after the last reading is
    /// counted until another confirms it.
    static func read(_ samples: [SysPoint], from: Double, to: Double, gap: Double) -> (seconds: Double, through: Double) {
        var total = 0.0
        var through = from
        var previous: SysPoint?
        var reading: Double?
        for sample in samples where sample.ts <= to {
            if let previous, !watched(sample, step: sample.ts - previous.ts, gap: gap) { reading = nil }
            previous = sample
            guard sample.diskMeasured else { continue }
            if let reading, sample.ts - reading <= gap, sample.ts > from { total += sample.ts - max(reading, from) }
            reading = sample.ts
            through = max(through, sample.ts)
        }
        return (total, through)
    }

    /// Seconds of watching up to each sample, for trimming history: a sleep does not age it out.
    static func watchedTimes(_ samples: [SysPoint], gap: Double) -> [Double] {
        var total = 0.0
        var previous: Double?
        return samples.map { sample in
            if let previous {
                let step = max(0, sample.ts - previous)
                if watched(sample, step: step, gap: gap) { total += step }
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
