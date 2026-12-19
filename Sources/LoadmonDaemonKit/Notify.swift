// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One rule's extra bar in `notify.rules` (🎯T91). Absent fields do not filter.
public struct NotifyRule: Equatable, Sendable {
    var minSeverity: Severity?
    var minCores: Double?
    var minGiB: Double?
    var orOpenSeconds: Double?

    /// False when this incident is below the rule's bar. An escalation is not asked.
    func passes(_ incident: Incident, now: Double) -> Bool {
        if let minSeverity, incident.severity < minSeverity { return false }
        guard incident.rule == .orphan, minCores != nil || minGiB != nil || orOpenSeconds != nil else { return true }
        let cores = incident.evidence.numbers["cpu_cores"] ?? 0
        let gibs = (incident.evidence.numbers["mem_bytes"] ?? 0) / Magnitude.gib
        if minCores.map({ cores >= $0 }) == true || minGiB.map({ gibs >= $0 }) == true { return true }
        if let orOpenSeconds, DurationClock.elapsed(now: now, since: incident.opened) >= orOpenSeconds { return true }
        return false
    }
}

/// `notify` in config.json. Nil on the daemon means the key is absent and every hint is sent.
public struct NotifyPolicy: Equatable, Sendable {
    /// Nil announces every close. A set announces only those severities.
    var onResolve: Set<Severity>?
    var reopenSameSituationSeconds: Double = 0
    /// Same-severity growth, as a ratio of the last hinted magnitude, that is worth a hint.
    /// Zero means same-severity growth is not, by itself, a hint.
    var materiality: Double = 0
    var ignoreLostBaseline = false
    var rules: [RuleName: NotifyRule] = [:]

    /// `hintAge` is sampled seconds since the situation's last hint. Absent, the hint's date stands in.
    func allows(_ event: IncidentEvent, incident: Incident, now: Double, rulesConfig: RuleConfig,
                hintAge: Double? = nil) -> Bool {
        if ignoreLostBaseline, Magnitude.lostBaseline(incident) { return false }
        if escalation(event, incident: incident, rulesConfig: rulesConfig) { return true }
        if let rule = rules[incident.rule], !rule.passes(incident, now: now) { return false }
        switch event.kind {
        case .resolve:
            // mem_pressure's severity is the pressure level at the close, a trigger. The close is
            // announced at the severity the person was last told.
            let told = incident.rule == .memPressure ? (incident.lastHinted?.severity ?? incident.severity) : incident.severity
            return onResolve?.contains(told) ?? true
        case .opened, .reopened:
            // A reopen keeps its id; a new id for the same (rule, workload) inherits the situation's
            // last hint. Either way it is news only if the situation is new, expired or worse.
            guard reopenSameSituationSeconds > 0, let previous = incident.lastHinted else { return true }
            let elapsed = hintAge ?? DurationClock.elapsed(now: now, since: previous.ts)
            guard elapsed < reopenSameSituationSeconds else { return true }
            return materiallyWorse(incident, than: previous, rulesConfig: rulesConfig)
        case .severity:
            // A rise already returned. A drop is not materially worse, so it is not a hint.
            return false
        }
    }

    /// A rise in severity. It hints even when the reopen window, the rule bar or materiality would not.
    /// `mem_pressure` is the exception: its severity is the system pressure level, which is only the
    /// trigger (item 3.2 of the 18 Dec feedback), so a rise counts only when the footprint has grown
    /// by `materiality` since the last hint. Every rule whose severity comes from its own magnitude
    /// keeps the plain rule.
    func escalation(_ event: IncidentEvent, incident: Incident, rulesConfig: RuleConfig = RuleConfig()) -> Bool {
        guard event.kind == .severity || event.kind == .reopened || event.kind == .opened else { return false }
        var rose = false
        if event.kind == .severity, case let .string(from)? = event.detail["from"],
           let previous = Severity(rawValue: from), incident.severity > previous {
            rose = true
        }
        if let hinted = incident.lastHinted, incident.severity > hinted.severity { rose = true }
        guard rose else { return false }
        guard incident.rule == .memPressure else { return true }
        guard let hinted = incident.lastHinted else { return true }
        return materiallyWorse(incident, than: hinted, rulesConfig: rulesConfig)
    }

    func materiallyWorse(_ incident: Incident, than previous: LastHinted, rulesConfig: RuleConfig) -> Bool {
        guard materiality > 0 else { return false }
        let rule = rules[incident.rule]
        guard let now = Magnitude.of(incident.rule, numbers: incident.evidence.numbers, notify: rule, rules: rulesConfig),
              let then = Magnitude.of(incident.rule, numbers: previous.numbers, notify: rule, rules: rulesConfig)
        else { return false }
        if then <= 0 { return now > 0 }
        // Memory rules are judged on the workload's footprint, and a footprint within this much of
        // the last hint is the same situation however small `materiality` is.
        let floor = Magnitude.footprintRules.contains(incident.rule) ? 1 + Magnitude.sameFootprint : 1
        return now >= then * max(materiality, floor)
    }
}

/// The one number each rule is judged on (🎯T91).
enum Magnitude {
    static let gib = 1024.0 * 1024.0 * 1024.0
    /// Rules whose magnitude is the workload's memory footprint, and the band (±5%) inside which it
    /// is the same footprint (item 3 of the 18 Dec feedback).
    static let footprintRules: Set<RuleName> = [.memPressure, .memory, .memRunaway]
    static let sameFootprint = 0.05

    static func of(_ rule: RuleName, numbers: [String: Double], notify: NotifyRule?, rules: RuleConfig) -> Double? {
        switch rule {
        case .diskWriter:
            return numbers["written_bytes"]
        case .diskRetained:
            return numbers["retained_bytes"]
        case .memPressure, .memory, .memRunaway:
            return numbers["mem_bytes"]
        case .memGrowth:
            let end = numbers["mem_bytes"] ?? 0
            let start = numbers["mem_start_bytes"] ?? 0
            return end - start
        case .orphan:
            let cores = numbers["cpu_cores"] ?? 0
            let mem = numbers["mem_bytes"] ?? 0
            let minCores = notify?.minCores ?? rules.orphanMinCores
            let minGiB = notify?.minGiB ?? rules.orphanMinGiB
            let coreRatio = minCores > 0 ? cores / minCores : 0
            let gibRatio = minGiB > 0 ? (mem / gib) / minGiB : 0
            return max(coreRatio, gibRatio)
        case .cpuContention, .cpuRunaway:
            return numbers["cpu_cores"]
        case .unattributed:
            return nil
        }
    }

    /// A growth whose start was lost. Item 1's false reopen said it grew from 0.
    static func lostBaseline(_ incident: Incident) -> Bool {
        incident.rule == .memGrowth && (incident.evidence.numbers["mem_start_bytes"] ?? 0) == 0
    }
}
