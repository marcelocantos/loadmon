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
    /// `policy` nil is a config with no `notify` key: every lifecycle hint is sent, as today.
    static func decide(events: [IncidentEvent], incidents: [Int64: Incident], distinctReopen: Bool,
                       policy: NotifyPolicy? = nil, now: Double = 0, rules: RuleConfig = RuleConfig(),
                       detail: HintDetailMode = .off, titles: [String: String] = [:],
                       hintAges: [Int64: Double] = [:]) -> HintDecision {
        var decision: HintDecision
        if let policy {
            decision = filtered(events: events, incidents: incidents, distinctReopen: distinctReopen,
                                policy: policy, now: now, rules: rules, hintAges: hintAges)
        } else {
            let hints = SentinelHint.hints(for: events, distinctReopen: distinctReopen)
            var last: [Int64: LastHinted] = [:]
            for hint in hints {
                guard let id = Int64(hint.id), let incident = incidents[id] else { continue }
                let ts = events.filter { $0.incidentID == id }.map(\.ts).max() ?? incident.opened
                last[id] = LastHinted(severity: incident.severity, numbers: incident.evidence.numbers, ts: ts)
            }
            decision = HintDecision(hints: hints, lastHinted: last)
        }
        guard detail != .off else { return decision }
        decision.hints = decision.hints.map { hint in
            guard let id = Int64(hint.id), let incident = incidents[id] else { return hint }
            var hint = hint
            let event = events.last { event in
                event.incidentID == id && SentinelHint.hints(for: [event], distinctReopen: distinctReopen).first?.kind == hint.kind
            }
            hint.detailJSON = HintPayload.incident(incident, event: event, titles: titles, rules: rules, policy: policy)
            hint.detailDelivery = detail
            return hint
        }
        return decision
    }

    private static func filtered(events: [IncidentEvent], incidents: [Int64: Incident], distinctReopen: Bool,
                                 policy: NotifyPolicy, now: Double, rules: RuleConfig,
                                 hintAges: [Int64: Double]) -> HintDecision {
        var decision = HintDecision()
        var seen = Set<String>()
        for event in events {
            guard let incident = incidents[event.incidentID] else { continue }
            if !policy.allows(event, incident: incident, now: now, rulesConfig: rules, hintAge: hintAges[incident.id]) {
                decision.suppressed += 1
                continue
            }
            let kind: SentinelHint.Kind
            switch event.kind {
            case .opened: kind = .incidentOpened
            case .reopened: kind = distinctReopen ? .incidentReopened : .incidentOpened
            case .severity: kind = .incidentChanged
            case .resolve: kind = .incidentClosed
            }
            let hint = SentinelHint(kind: kind, id: String(event.incidentID))
            if seen.insert("\(hint.kind.rawValue) \(hint.id)").inserted { decision.hints.append(hint) }
            let ts = max(decision.lastHinted[event.incidentID]?.ts ?? event.ts, event.ts)
            decision.lastHinted[event.incidentID] = LastHinted(
                severity: incident.severity, numbers: incident.evidence.numbers, ts: ts)
        }
        decision.noteQuietChanges(incidents: incidents, policy: policy, now: now, rules: rules, seen: &seen)
        return decision
    }
}

extension HintDecision {
    /// A fold that only refreshes evidence. A magnitude that has grown enough is a hint, and an
    /// incident the rule bar previously withheld is a hint once it has been open long enough.
    fileprivate mutating func noteQuietChanges(incidents: [Int64: Incident], policy: NotifyPolicy, now: Double,
                                               rules: RuleConfig, seen: inout Set<String>) {
        for incident in incidents.values where incident.isOpen && lastHinted[incident.id] == nil {
            if policy.ignoreLostBaseline, Magnitude.lostBaseline(incident) { continue }
            if let rule = policy.rules[incident.rule], !rule.passes(incident, now: now) { continue }
            let kind: SentinelHint.Kind
            if let previous = incident.lastHinted {
                guard incident.severity == previous.severity || incident.rule == .memPressure,
                      policy.materiallyWorse(incident, than: previous, rulesConfig: rules) else { continue }
                kind = .incidentChanged
            } else if policy.rules[incident.rule] != nil {
                kind = .incidentOpened
            } else {
                continue
            }
            let hint = SentinelHint(kind: kind, id: String(incident.id))
            if seen.insert("\(hint.kind.rawValue) \(hint.id)").inserted { hints.append(hint) }
            lastHinted[incident.id] = LastHinted(severity: incident.severity, numbers: incident.evidence.numbers, ts: now)
        }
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
