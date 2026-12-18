// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

private let gib = Double(1 << 30)

// The disk level's persistence and basis (work laptop feedback, 18 Dec 2026, item 1). The class
// of fault is "a level decided from one signal, without saying which and without persistence":
// every false critical was a free-space floor crossed at 25 GiB with nothing filling, read at
// first as a time-to-full bug, and every flap was one sample either side of a line. The rule that
// closes the class is that a level is the maximum of its signals, says which signal set it
// (`SystemState.DiskBasis`), and a signal that is a threshold on a noisy reading carries its own
// hysteresis and its own confirmation (`DiskFloor`, `DiskBurst`), replayed from the samples the
// detector already holds so a published level and a fold's level agree and a restart loses
// nothing.

/// A free-space floor with hysteresis: it holds from the first sample below it until free space
/// has stayed `diskFloorMarginGiB` above it (at most a fifth of the floor) for
/// `diskFloorClearSeconds` of sampled time. Replayed over the samples held, so it needs no state
/// of its own. A margin and a clear time of zero are 0.14.0's floor.
enum DiskFloor {
    static func holds(_ samples: ArraySlice<SysPoint>, below floor: Double, rules r: RuleConfig) -> Bool {
        let margin = min(r.diskFloorMarginGiB * gib, 0.2 * floor)
        var inside = false
        var counting = false
        var above = 0.0
        var previous: Double?
        for sample in samples where sample.diskMeasured {
            defer { previous = sample.ts }
            let free = Double(sample.diskFreeBytes)
            if free < floor {
                inside = true
                counting = false
                above = 0
            } else if inside {
                guard free >= floor + margin else {
                    counting = false
                    above = 0
                    continue
                }
                // Only seconds in which samples were arriving count: a sleep clears nothing.
                if counting, let previous, sample.ts - previous <= r.diskGapSeconds { above += sample.ts - previous }
                counting = true
                if above >= r.diskFloorClearSeconds {
                    inside = false
                    counting = false
                    above = 0
                }
            }
        }
        return inside
    }
}

/// The burst's confirmation: a burst sets `critical` only when its condition held at each of the
/// last `diskBurstMinSamples` samples. A step that has just landed, or has already ended, sets at
/// most `low`.
enum DiskBurst {
    static func confirmed(_ samples: ArraySlice<SysPoint>, rules r: RuleConfig) -> Bool {
        let n = r.diskBurstMinSamples
        guard n > 0 else { return true }
        let indices = samples.indices.filter { samples[$0].diskMeasured }
        guard indices.count >= n else { return false }
        for index in indices.suffix(n) {
            let upTo = samples[samples.startIndex...index]
            let point = samples[index]
            guard let rate = ReleasedForecast.fillRate(upTo, since: point.ts - r.diskBurstSeconds, minimumSpan: r.diskBurstSeconds / 2),
                  rate > 0,
                  ReleasedForecast.freeFall(upTo, since: point.ts - r.diskBurstSeconds) >= r.diskBurstMinGiB * gib,
                  Double(point.diskFreeBytes) / rate < r.diskCriticalHoursToFull
            else { return false }
        }
        return true
    }

    /// The window the burst's numbers cover: seconds from the first to the last measured sample
    /// inside `diskBurstSeconds`, which is what `fell_bytes` was taken over.
    static func span(_ samples: ArraySlice<SysPoint>, at: Double, rules r: RuleConfig) -> Double {
        let points = samples.filter { $0.ts >= at - r.diskBurstSeconds && $0.diskMeasured }
        guard let first = points.first, let last = points.last else { return 0 }
        return last.ts - first.ts
    }
}

/// The free-space alarm (work laptop feedback, item 2): one hint when free space first falls
/// under the alarm floor, and one more each time it halves, whatever the level. The class is "the
/// monitor goes quiet exactly when the resource it monitors is exhausted": a level hints on a
/// change of level, and the disk that ran from 27 GiB to 0.11 GiB never left `critical`.
struct DiskAlarm: Equatable, Sendable {
    /// The highest tier fired: 0 none, 1 under the floor, 2 under half of it, and so on.
    var tier = 0
    static let deepest = 12

    /// The tier free space is in: 0 at or above `floorGiB`, then one more for each halving.
    static func tier(free: Double, floorGiB: Double) -> Int {
        let floor = floorGiB * gib
        guard floor > 0, free < floor else { return 0 }
        guard free > 0 else { return deepest }
        return min(deepest, Int(log2(floor / free).rounded(.down)) + 1)
    }

    /// The free space at which a tier is entered.
    static func threshold(tier: Int, floorGiB: Double) -> Double {
        floorGiB * gib / pow(2, Double(max(0, tier - 1)))
    }

    /// Moves to the tier of `free` and returns the tiers newly reached, in order, for a hint
    /// each. Free space rising back out of a tier re-arms it only once it is a quarter above
    /// that tier's threshold, so a reading that wobbles on a line does not repeat it.
    mutating func advance(free: Double, floorGiB: Double) -> [Int] {
        guard floorGiB > 0 else {
            tier = 0
            return []
        }
        let now = DiskAlarm.tier(free: free, floorGiB: floorGiB)
        if now > tier {
            let fired = Array((tier + 1)...now)
            tier = now
            return fired
        }
        while tier > now, free >= 1.25 * DiskAlarm.threshold(tier: tier, floorGiB: floorGiB) { tier -= 1 }
        return []
    }

    /// The hint for a tier. The kind and the arguments are the level hint's: Sentinel is told a
    /// disk fact changed, and reads `/v1/pressure` for which. The id names the free-space line
    /// crossed, `alarm-<GiB>`, where a level change names the level.
    static func hint(tier: Int, floorGiB: Double) -> SentinelHint {
        let line = threshold(tier: tier, floorGiB: floorGiB) / gib
        return SentinelHint(kind: .diskLevel, id: "alarm-" + String(format: "%g", line))
    }
}
