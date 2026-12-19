// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The incident lifecycle. Section 10 of docs/design.md. Pure: the clock is a parameter.
/// Loadmon only publishes incidents; Sentinel decides who is told and what is done.

public enum IncidentState: String, Sendable, CaseIterable {
    case open, resolved
}

public enum DetailValue: Equatable, Sendable {
    case string(String)
    case number(Double)
    case bool(Bool)

    public var json: Any {
        switch self {
        case let .string(value): return value
        case let .number(value): return value
        case let .bool(value): return value
        }
    }
}

public enum EventKind: String, Sendable, CaseIterable {
    case opened, reopened, severity, resolve
}

public struct IncidentEvent: Equatable, Sendable {
    public var incidentID: Int64
    public var ts: Double
    public var kind: EventKind
    public var detail: [String: DetailValue]

    public init(incidentID: Int64, ts: Double, kind: EventKind, detail: [String: DetailValue] = [:]) {
        self.incidentID = incidentID
        self.ts = ts
        self.kind = kind
        self.detail = detail
    }
}

/// Severity and evidence numbers at the last hint that was sent for an incident (🎯T90).
public struct LastHinted: Equatable, Sendable {
    public var severity: Severity
    public var numbers: [String: Double]
    public var ts: Double

    public init(severity: Severity, numbers: [String: Double], ts: Double) {
        self.severity = severity
        self.numbers = numbers
        self.ts = ts
    }
}

public struct Incident: Equatable, Sendable {
    public var id: Int64
    public var workload: String?
    public var rule: RuleName
    public var severity: Severity
    public var state: IncidentState
    public var opened: Double
    public var resolved: Double?
    /// Since when the rule's clear condition has held without a break.
    public var clearSince: Double?
    public var evidence: Evidence
    /// The heaviest processes when the evidence was taken; filled by the daemon.
    public var processes: [EvidenceProcess] = []
    /// Set when a hint for this incident is sent. A suppressed hint does not move it.
    public var lastHinted: LastHinted?

    /// The three phases `IncidentBook.step` writes. Open may be clearing
    /// (`clearSince` set) and has no `resolved`. Resolved has `resolved` set
    /// and no clear timer. A stored row outside these stays in the database
    /// and is skipped on load: the daemon keeps running, and every other
    /// incident still loads. See `Database.incident`.
    public static func legalPhase(state: IncidentState, resolved: Double?, clearSince: Double?) -> Bool {
        switch state {
        case .open: return resolved == nil
        case .resolved: return resolved != nil && clearSince == nil
        }
    }

    public init?(id: Int64, workload: String?, rule: RuleName, severity: Severity, state: IncidentState = .open,
                 opened: Double, resolved: Double? = nil, clearSince: Double? = nil, evidence: Evidence) {
        guard Self.legalPhase(state: state, resolved: resolved, clearSince: clearSince) else { return nil }
        self.id = id
        self.workload = workload
        self.rule = rule
        self.severity = severity
        self.state = state
        self.opened = opened
        self.resolved = resolved
        self.clearSince = clearSince
        self.evidence = evidence
    }

    public var pair: PairKey { PairKey(workload: workload, rule: rule) }
    public var isOpen: Bool { state != .resolved }
}

public struct EvidenceProcess: Equatable, Sendable {
    public var id: String
    public var pid: Int32
    public var name: String
    public var cpuCores: Double
    public var memBytes: UInt64
    public var writtenBytes: UInt64
    public var cwd: String
    /// The argument vector, stored for a `memory` incident's offender. Empty for every other process.
    public var argv: [String]
    public var argvTruncated: Bool

    public init(id: String, pid: Int32, name: String, cpuCores: Double, memBytes: UInt64, writtenBytes: UInt64,
                cwd: String, argv: [String] = [], argvTruncated: Bool = false) {
        self.id = id
        self.pid = pid
        self.name = name
        self.cpuCores = cpuCores
        self.memBytes = memBytes
        self.writtenBytes = writtenBytes
        self.cwd = cwd
        self.argv = argv
        self.argvTruncated = argvTruncated
    }
}

public struct IncidentStep: Equatable, Sendable {
    /// Incidents that changed, in id order.
    public var changed: [Incident] = []
    public var events: [IncidentEvent] = []
}

/// Every unresolved incident, and the latest resolved one for each pair (for reopening).
public struct IncidentBook: Sendable {
    public private(set) var open: [PairKey: Incident] = [:]
    public private(set) var lastResolved: [PairKey: Incident] = [:]
    public private(set) var nextID: Int64
    /// Covered seconds the clear condition has held. Wall time across a sleep is not covered.
    /// Absent until a step is told how much of it was sampled.
    private var clearCovered: [PairKey: Double] = [:]
    /// Sampled seconds since the book started counting them. Cooldown is measured on this, not the wall.
    private var coveredNow: Double = 0
    private var tickNow: Double = 0

    /// Rules judged on the 5 s sample, not the fold.
    static let tickRules: Set<RuleName> = [.memory, .memRunaway]

    private func clock(_ pair: PairKey) -> Double {
        IncidentBook.tickRules.contains(pair.rule) ? tickNow : coveredNow
    }
    /// `coveredNow` when the pair last resolved, on the sampled path.
    private var resolvedAtCovered: [PairKey: Double] = [:]
    /// The situation record: for each (rule, workload), the last hint that was sent about it, whatever
    /// incident id it went out under. A new id for the same pair inherits it, so an id (and the cooldown
    /// that mints new ones) is only a row; what a person was told about the situation lives here.
    private var situations: [PairKey: LastHinted] = [:]
    /// `clock(pair)` when that hint was sent. Its age is sampled seconds, never wall time.
    private var hintedAtCovered: [PairKey: Double] = [:]

    /// Store elapsed time by incident id so a stale row can never supply another
    /// incident's clear or cooldown. The daemon is unobserved while it is down.
    struct Progress: Codable, Sendable {
        var clearing: [Int64: Double] = [:]
        var resolved: [Int64: Double] = [:]
        /// Sampled seconds since each pair's last hint, by the id that carries it. Absent in stores
        /// written before the situation record; their age comes from the hint's date once.
        var hinted: [Int64: Double]?
    }

    var hasCooldown: Bool { !resolvedAtCovered.isEmpty }

    var progress: Progress {
        var result = Progress()
        for (pair, seconds) in clearCovered {
            if let id = open[pair]?.id { result.clearing[id] = seconds }
        }
        for (pair, mark) in resolvedAtCovered {
            if let id = lastResolved[pair]?.id { result.resolved[id] = clock(pair) - mark }
        }
        var hinted: [Int64: Double] = [:]
        for (pair, mark) in hintedAtCovered {
            if let id = (open[pair] ?? lastResolved[pair])?.id { hinted[id] = clock(pair) - mark }
        }
        result.hinted = hinted
        return result
    }

    // A release database has dates but no sampled checkpoint. Convert once,
    // before either clock starts. After migration a missing mark means expired,
    // even if the wall clock is subsequently set back across the resolve.
    private var needsReleaseDates = false

    mutating func importReleaseDates(at now: Double, rules: RuleConfig) -> Bool {
        guard needsReleaseDates else { return false }
        needsReleaseDates = false
        for (pair, row) in open {
            if let since = row.clearSince {
                clearCovered[pair] = min(rules.clearAfter(pair.rule), max(0, now - since))
            }
        }
        for (pair, row) in lastResolved where open[pair] == nil {
            guard let date = row.resolved else { continue }
            let age = max(0, now - date)
            if age <= rules.cooldownSeconds { resolvedAtCovered[pair] = clock(pair) - age }
        }
        for (pair, hinted) in situations where hintedAtCovered[pair] == nil {
            hintedAtCovered[pair] = clock(pair) - max(0, now - hinted.ts)
        }
        return true
    }

    mutating func restore(_ progress: Progress) {
        needsReleaseDates = false
        for (pair, incident) in open where incident.clearSince != nil {
            clearCovered[pair] = progress.clearing[incident.id]
        }
        for (pair, incident) in lastResolved {
            if let age = progress.resolved[incident.id] { resolvedAtCovered[pair] = clock(pair) - age }
        }
        // A store from before the situation record has no hinted ages; the gate then falls back to the
        // hint's own date, and from the next save the age is sampled.
        let saved = progress.hinted
        for (pair, _) in situations {
            let id = (open[pair] ?? lastResolved[pair])?.id
            if let id, let age = saved?[id] { hintedAtCovered[pair] = clock(pair) - age }
        }
    }

    public init(open: [Incident] = [], lastResolved: [Incident] = [], nextID: Int64 = 1) {
        for incident in open where incident.isOpen { self.open[incident.pair] = incident }
        for incident in lastResolved where !incident.isOpen {
            if let have = self.lastResolved[incident.pair], have.id > incident.id { continue }
            self.lastResolved[incident.pair] = incident
        }
        let highest = (open + lastResolved).map(\.id).max() ?? 0
        self.nextID = max(nextID, highest + 1)
        for incident in open + lastResolved {
            guard let hinted = incident.lastHinted else { continue }
            if let have = situations[incident.pair], have.ts >= hinted.ts { continue }
            situations[incident.pair] = hinted
        }
        needsReleaseDates = !lastResolved.isEmpty || open.contains { $0.clearSince != nil || $0.lastHinted != nil }
    }

    public func incident(_ id: Int64) -> Incident? {
        open.values.first { $0.id == id } ?? lastResolved.values.first { $0.id == id }
    }

    /// One evaluation. `live` is the set of live workloads; an incident whose workload is not
    /// in it has ended. `only` limits the step to those rules, so a sample that knows about
    /// one rule does not reset the clear timers of the others.
    ///
    /// `sampled` is how many seconds of this step count toward a clear. When it is set, the
    /// clear timer counts that, not the wall clock, so a sleep between steps does not resolve
    /// an incident. The first sample of a clear starts the timer and does not itself count:
    /// the clear has not been held for that interval yet. `covered` is sampled time that passes
    /// even when clears are frozen, and it is what cooldown uses. It defaults to `sampled`.
    /// `acceptClears` is false across a sleep and for the settle that follows:
    /// a clear does not start, and one already running does not resolve.
    public mutating func step(now: Double, evaluation: Evaluation, live: Set<String>, rules: RuleConfig,
                             only: Set<RuleName>? = nil, sampled: Double? = nil, acceptClears: Bool = true,
                             covered: Double? = nil) -> IncidentStep {
        if let sampled {
            let elapsed = covered ?? (acceptClears ? sampled : 0)
            // Standalone books have no daemon startup date.
            if needsReleaseDates { _ = importReleaseDates(at: now - elapsed, rules: rules) }
            if only.map({ !$0.isDisjoint(with: IncidentBook.tickRules) }) ?? true { tickNow += elapsed }
            if only.map({ !$0.isSubset(of: IncidentBook.tickRules) }) ?? true { coveredNow += elapsed }
        }
        for (pair, mark) in resolvedAtCovered where clock(pair) - mark > rules.cooldownSeconds {
            resolvedAtCovered[pair] = nil
        }
        var out = IncidentStep()
        var touched = Set<PairKey>()
        for finding in evaluation.findings {
            if let only, !only.contains(finding.rule) { continue }
            let pair = finding.pair
            touched.insert(pair)
            defer { resolvedAtCovered[pair] = nil }
            var incident: Incident
            if let existing = open[pair] {
                incident = existing
            } else if var previous = lastResolved[pair], let resolved = previous.resolved,
                      withinCooldown(now: now, resolved: resolved, pair: pair, rules: rules, sampled: sampled != nil) {
                // Reopen within the cooldown: the same incident, so a flapping rule keeps one id.
                previous.state = .open
                previous.resolved = nil
                out.events.append(IncidentEvent(incidentID: previous.id, ts: now, kind: .reopened))
                lastResolved.removeValue(forKey: pair)
                incident = previous
            } else {
                // Open, with neither timestamp: one of the three legal phases.
                guard let openedIncident = Incident(id: nextID, workload: finding.workload, rule: finding.rule,
                                                    severity: finding.severity, opened: now, evidence: finding.evidence)
                else { preconditionFailure("opening an incident is a legal phase") }
                incident = openedIncident
                // Same pair, new id: the situation, and what was said about it, carry over.
                incident.lastHinted = situations[pair]
                nextID += 1
                out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .opened,
                                                detail: ["severity": .string(finding.severity.rawValue)]))
            }
            if incident.severity != finding.severity {
                out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .severity,
                                                detail: ["from": .string(incident.severity.rawValue),
                                                         "to": .string(finding.severity.rawValue)]))
                incident.severity = finding.severity
            }
            incident.evidence = finding.evidence
            incident.clearSince = nil
            clearCovered.removeValue(forKey: pair)
            open[pair] = incident
            out.changed.append(incident)
        }

        for (pair, var incident) in open where !touched.contains(pair) {
            if let only, !only.contains(pair.rule) { continue }
            let ended = incident.workload.map { !live.contains($0) } ?? false
            if !ended {
                if let sampled {
                    guard acceptClears else { continue }
                    if evaluation.clears.contains(pair) {
                        if incident.clearSince == nil {
                            // The condition became true at this sample. The interval that ended
                            // here was not yet clear, so it does not count. A fully sampled
                            // machine then resolves on the same later sample the wall clock would.
                            clearCovered[pair] = 0
                            incident.clearSince = now
                            open[pair] = incident
                            out.changed.append(incident)
                            continue
                        }
                        let total = (clearCovered[pair] ?? 0) + sampled
                        clearCovered[pair] = total
                        guard total >= rules.clearAfter(pair.rule) else {
                            open[pair] = incident
                            continue
                        }
                    } else {
                        guard evaluation.holds.contains(pair) else { continue }
                        clearCovered.removeValue(forKey: pair)
                        if incident.clearSince != nil {
                            incident.clearSince = nil
                            open[pair] = incident
                            out.changed.append(incident)
                        }
                        continue
                    }
                } else if evaluation.clears.contains(pair) {
                    let since = incident.clearSince ?? now
                    incident.clearSince = since
                    guard now - since >= rules.clearAfter(pair.rule) else {
                        if since == now { open[pair] = incident; out.changed.append(incident) }
                        continue
                    }
                } else {
                    if incident.clearSince != nil {
                        incident.clearSince = nil
                        open[pair] = incident
                        out.changed.append(incident)
                    }
                    continue
                }
            }
            incident.state = .resolved
            incident.resolved = now
            incident.clearSince = nil
            out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .resolve,
                                            detail: ["why": .string(ended ? "workload ended" : "cleared")]))
            open.removeValue(forKey: pair)
            clearCovered.removeValue(forKey: pair)
            if sampled != nil { resolvedAtCovered[pair] = clock(pair) }
            lastResolved[pair] = incident
            out.changed.append(incident)
        }
        out.changed.sort { $0.id < $1.id }
        return out
    }

    /// Cooldown on the sampled path is covered time since the resolve. The wall path keeps the clock.
    private func withinCooldown(now: Double, resolved: Double, pair: PairKey, rules: RuleConfig, sampled: Bool) -> Bool {
        if sampled {
            guard let mark = resolvedAtCovered[pair] else { return false }
            return clock(pair) - mark <= rules.cooldownSeconds
        }
        return now - resolved <= rules.cooldownSeconds
    }

    /// Replaces the evidence processes of an open incident (the daemon fills them after a step).
    public mutating func setProcesses(_ id: Int64, _ processes: [EvidenceProcess]) {
        guard let pair = open.first(where: { $0.value.id == id })?.key else { return }
        open[pair]?.processes = processes
    }

    /// The hints one step sends, and the `last_hinted` each records. The book is the one place that
    /// knows a situation's history, so the daemon asks here and never keeps its own.
    mutating func decideHints(_ step: inout IncidentStep, distinctReopen: Bool, policy: NotifyPolicy?,
                                     now: Double, rules: RuleConfig, detail: HintDetailMode = .off,
                                     titles: [String: String] = [:]) -> HintDecision {
        let incidents = Dictionary(step.changed.map { ($0.id, $0) }, uniquingKeysWith: { _, new in new })
        var ages: [Int64: Double] = [:]
        for incident in incidents.values {
            if let mark = hintedAtCovered[incident.pair] { ages[incident.id] = clock(incident.pair) - mark }
        }
        let decision = HintGate.decide(events: step.events, incidents: incidents, distinctReopen: distinctReopen,
                                       policy: policy, now: now, rules: rules, detail: detail, titles: titles,
                                       hintAges: ages)
        for (id, hinted) in decision.lastHinted {
            setLastHinted(id, hinted)
            if let index = step.changed.firstIndex(where: { $0.id == id }) { step.changed[index].lastHinted = hinted }
        }
        return decision
    }

    /// Records the severity and evidence of the last hint sent for an incident, open or resolved.
    public mutating func setLastHinted(_ id: Int64, _ hinted: LastHinted) {
        if let pair = open.first(where: { $0.value.id == id })?.key {
            open[pair]?.lastHinted = hinted
            noteHinted(pair, hinted)
        } else if let pair = lastResolved.first(where: { $0.value.id == id })?.key {
            lastResolved[pair]?.lastHinted = hinted
            noteHinted(pair, hinted)
        }
    }

    private mutating func noteHinted(_ pair: PairKey, _ hinted: LastHinted) {
        situations[pair] = hinted
        hintedAtCovered[pair] = clock(pair)
    }
}
