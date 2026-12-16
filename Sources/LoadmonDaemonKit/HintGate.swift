// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Which incident hints go out, and the `last_hinted` each sent hint records (🎯T90).
/// Pure: the daemon applies the result to the book and then to `sen`.
struct HintDecision: Equatable {
    var hints: [SentinelHint] = []
    /// Hints the lifecycle would have sent that a later policy withholds. Zero until that policy.
    var suppressed = 0
    var lastHinted: [Int64: LastHinted] = [:]
}

enum HintGate {
    /// Every lifecycle hint is sent. A notify policy, added with 🎯T91, filters before this.
    static func decide(events: [IncidentEvent], incidents: [Int64: Incident], distinctReopen: Bool) -> HintDecision {
        let hints = SentinelHint.hints(for: events, distinctReopen: distinctReopen)
        var last: [Int64: LastHinted] = [:]
        for hint in hints {
            guard let id = Int64(hint.id), let incident = incidents[id] else { continue }
            let ts = events.filter { $0.incidentID == id }.map(\.ts).max() ?? incident.opened
            last[id] = LastHinted(severity: incident.severity, numbers: incident.evidence.numbers, ts: ts)
        }
        return HintDecision(hints: hints, lastHinted: last)
    }
}

/// Durations the new hint, disk and orphan thresholds measure.
/// `elapsed` is wall-clock seconds today. Sleep-coverage replaces that one body with sampled
/// seconds; every new threshold calls only this, so the switch is one line.
/// `watched` is already sampled time: the disk hold and a burst's sustain count only the
/// seconds the sampler was running.
enum DurationClock {
    static func elapsed(now: Double, since: Double) -> Double {
        max(0, now - since)
    }

    static func watched(samples: [SysPoint], now: Double, since: Double, gap: Double) -> (seconds: Double, through: Double) {
        DiskHold.watched(samples, from: since, to: now, gap: gap)
    }
}
