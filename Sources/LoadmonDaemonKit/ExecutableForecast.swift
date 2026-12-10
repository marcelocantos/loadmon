// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A period during which a process of the scope was observed alive. Its start is when Loadmon first
/// saw the process. `endKnown` is false when the end was lost (the daemon restarted, or the process
/// was last seen alive): the interval is then a lower bound.
struct ObservedInterval: Equatable {
    var start: Double
    var end: Double
    var endKnown: Bool

    func overlaps(_ from: Double, _ to: Double) -> Bool {
        start < to && max(end, start + 1) > from
    }
}

/// Quiet-window forecasts from sampled process lifetimes (🎯T50), scored by replaying them.
///
/// Method `same_slot_prior_days_occupancy_v1`: a future slot is quiet when a process of the scope
/// was observed in no comparable slot (same local clock time, an earlier day) over the covered
/// days, and at least `minCoveredDays` days were covered. The replay applies the same rule at
/// earlier origins using only what was observed before each one, then checks the result against what
/// was observed afterwards. That measures how often a "quiet" call turned out quiet on this machine,
/// for this scope, not whether the next window will be.
enum ExecutableForecast {
    static let method = "same_slot_prior_days_occupancy_v1"
    static let historyDays = 7
    static let minCoveredDays = 3
    static let minSlotMinutes = 5
    static let maxSlotMinutes = 120
    static let maxSlots = 288
    static let minReplayQuietSlots = 10
    static let supportedLowerBound = 0.8
    static let z95 = 1.96

    enum SlotClass: String {
        case unknown, quiet, mixed, busy
    }

    struct Slot {
        var start: Double
        var end: Double
        var covered: Int
        var busy: Int
        var running: Bool
        var scheduled: Bool
        var cls: SlotClass
        var quietEstimate: Double { Double(covered - busy + 1) / Double(covered + 2) }
    }

    /// Slots aligned to the local clock (multiples of `slotSeconds` from local midnight) that start
    /// at or after `origin` and end by `origin + horizon`.
    static func grid(origin: Double, horizon: Double, slotSeconds: Double, calendar: Calendar) -> [(Double, Double)] {
        let dayStart = calendar.startOfDay(for: Date(timeIntervalSince1970: origin)).timeIntervalSince1970
        var start = dayStart + (((origin - dayStart) / slotSeconds).rounded(.up)) * slotSeconds
        var slots: [(Double, Double)] = []
        while start + slotSeconds <= origin + horizon && slots.count < maxSlots {
            slots.append((start, start + slotSeconds))
            start += slotSeconds
        }
        return slots
    }

    /// Classifies each slot from `visible` intervals only. `aliveAtOrigin` marks the first slot busy.
    static func classify(slots: [(Double, Double)], visible: [ObservedInterval], origin: Double,
                         coverageStart: Double, aliveAtOrigin: Bool, nominal: [Double],
                         calendar: Calendar) -> [Slot] {
        slots.enumerated().map { index, slot in
            var covered = 0
            var busy = 0
            for day in 1...historyDays {
                guard let from = calendar.date(byAdding: .day, value: -day, to: Date(timeIntervalSince1970: slot.0))?
                        .timeIntervalSince1970 else { continue }
                let to = from + (slot.1 - slot.0)
                guard from >= coverageStart, to <= origin else { continue }
                covered += 1
                if visible.contains(where: { $0.overlaps(from, to) }) { busy += 1 }
            }
            let running = aliveAtOrigin && index == 0
            let scheduled = nominal.contains { $0 >= slot.0 && $0 < slot.1 }
            let cls: SlotClass
            if covered < minCoveredDays { cls = .unknown }
            else if busy == 0 { cls = .quiet }
            else if busy * 2 >= covered { cls = .busy }
            else { cls = .mixed }
            return Slot(start: slot.0, end: slot.1, covered: covered, busy: busy, running: running,
                        scheduled: scheduled, cls: running ? .busy : cls)
        }
    }

    /// Adjacent quiet slots with no nominal schedule inside, merged.
    static func windows(_ slots: [Slot]) -> [[String: Any]] {
        var windows: [[String: Any]] = []
        var run: [Slot] = []
        func flush() {
            guard let first = run.first, let last = run.last else { return }
            windows.append([
                "start": first.start, "end": last.end, "minutes": Int((last.end - first.start) / 60),
                "slots": run.count, "min_covered_days": run.map(\.covered).min() ?? 0,
                "quiet_estimate": run.map(\.quietEstimate).min() ?? 0,
            ])
            run = []
        }
        for slot in slots {
            if slot.cls == .quiet, !slot.scheduled { run.append(slot) } else { flush() }
        }
        flush()
        return windows
    }

    struct Counts {
        var predictedQuiet = 0
        var actuallyQuiet = 0
        var predictedBusy = 0
        var actuallyBusy = 0
        var unknown = 0
        var slots = 0
        var origins = 0
        var quietOverall = 0
    }

    /// Replays the forecast at origins one to `historyDays - 1` days back against `full` intervals.
    static func replay(full: [ObservedInterval], now: Double, horizon: Double, slotSeconds: Double,
                       coverageStart: Double, calendar: Calendar) -> Counts {
        var counts = Counts()
        for back in 1..<historyDays {
            guard let origin = calendar.date(byAdding: .day, value: -back, to: Date(timeIntervalSince1970: now))?
                    .timeIntervalSince1970 else { continue }
            let visible = full.filter { $0.start < origin }.map { interval -> ObservedInterval in
                var seen = interval
                if seen.end > origin { seen.end = origin; seen.endKnown = false }
                return seen
            }
            let alive = full.contains { $0.start < origin && $0.end > origin }
            let slots = grid(origin: origin, horizon: horizon, slotSeconds: slotSeconds, calendar: calendar)
            guard origin + horizon <= now else { continue }
            let predictions = classify(slots: slots, visible: visible, origin: origin, coverageStart: coverageStart,
                                       aliveAtOrigin: alive, nominal: [], calendar: calendar)
            var counted = false
            for slot in predictions where slot.start >= coverageStart {
                let busy = full.contains { $0.overlaps(slot.start, slot.end) }
                counts.slots += 1
                counted = true
                if !busy { counts.quietOverall += 1 }
                switch slot.cls {
                case .unknown: counts.unknown += 1
                case .quiet:
                    counts.predictedQuiet += 1
                    if !busy { counts.actuallyQuiet += 1 }
                case .busy, .mixed:
                    counts.predictedBusy += 1
                    if busy { counts.actuallyBusy += 1 }
                }
            }
            if counted { counts.origins += 1 }
        }
        return counts
    }

    /// Lower end of the 95% Wilson interval for `hits` of `total`.
    static func wilsonLower(_ hits: Int, _ total: Int) -> Double? {
        guard total > 0 else { return nil }
        let n = Double(total)
        let p = Double(hits) / n
        let z2 = z95 * z95
        return (p + z2 / (2 * n) - z95 * (p * (1 - p) / n + z2 / (4 * n * n)).squareRoot()) / (1 + z2 / n)
    }

    static func replayJSON(_ counts: Counts) -> [String: Any] {
        func rate(_ hits: Int, _ total: Int) -> Any { total > 0 ? Double(hits) / Double(total) : NSNull() }
        let lower = wilsonLower(counts.actuallyQuiet, counts.predictedQuiet)
        let known = counts.slots - counts.unknown
        let base: Double? = known > 0 ? Double(counts.quietOverall) / Double(counts.slots) : nil
        let assessment: String
        if counts.predictedQuiet < minReplayQuietSlots { assessment = "insufficient_evidence" }
        else if let lower, lower >= supportedLowerBound, Double(counts.actuallyQuiet) / Double(counts.predictedQuiet) > (base ?? 0) {
            assessment = "supported"
        } else { assessment = "weak" }
        return [
            "method": "forecast_at_earlier_origins_scored_on_later_observations",
            "origins": counts.origins, "slots_evaluated": counts.slots, "unknown_slots": counts.unknown,
            "predicted_quiet": ["slots": counts.predictedQuiet, "actually_quiet": counts.actuallyQuiet,
                                "hit_rate": rate(counts.actuallyQuiet, counts.predictedQuiet),
                                "hit_rate_lower_95": lower.map { $0 as Any } ?? NSNull()],
            "predicted_busy": ["slots": counts.predictedBusy, "actually_busy": counts.actuallyBusy,
                               "hit_rate": rate(counts.actuallyBusy, counts.predictedBusy)],
            "base_rate_quiet": base.map { $0 as Any } ?? NSNull(),
            "schedule_replayed": false,
            "assessment": assessment,
            "assessment_rule": "insufficient_evidence below \(minReplayQuietSlots) quiet predictions; supported when the "
                + "95% Wilson lower bound of the quiet hit rate is at least \(supportedLowerBound) and the hit rate "
                + "beats the base rate of quiet slots; weak otherwise",
        ]
    }
}
