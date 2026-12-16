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

    public init(open: [Incident] = [], lastResolved: [Incident] = [], nextID: Int64 = 1) {
        for incident in open where incident.isOpen { self.open[incident.pair] = incident }
        for incident in lastResolved where !incident.isOpen {
            if let have = self.lastResolved[incident.pair], have.id > incident.id { continue }
            self.lastResolved[incident.pair] = incident
        }
        let highest = (open + lastResolved).map(\.id).max() ?? 0
        self.nextID = max(nextID, highest + 1)
    }

    public func incident(_ id: Int64) -> Incident? {
        open.values.first { $0.id == id } ?? lastResolved.values.first { $0.id == id }
    }

    /// One evaluation. `live` is the set of live workloads; an incident whose workload is not
    /// in it has ended. `only` limits the step to those rules, so a sample that knows about
    /// one rule does not reset the clear timers of the others.
    ///
    /// `sampled` is how many seconds of this step were actually sampled. When it is set, the
    /// clear timer counts that, not the wall clock, so a sleep between steps does not resolve
    /// an incident. `acceptClears` is false across a sleep and for the settle that follows:
    /// a clear does not start, and one already running does not resolve.
    public mutating func step(now: Double, evaluation: Evaluation, live: Set<String>, rules: RuleConfig,
                             only: Set<RuleName>? = nil, sampled: Double? = nil, acceptClears: Bool = true) -> IncidentStep {
        var out = IncidentStep()
        var touched = Set<PairKey>()
        for finding in evaluation.findings {
            if let only, !only.contains(finding.rule) { continue }
            let pair = finding.pair
            touched.insert(pair)
            var incident: Incident
            if let existing = open[pair] {
                incident = existing
            } else if var previous = lastResolved[pair], let resolved = previous.resolved,
                      now - resolved <= rules.cooldownSeconds {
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
                    if !acceptClears {
                        // The hole is not covered time, and it is not a reading to clear on.
                        if incident.clearSince != nil {
                            let covered = clearCovered[pair] ?? 0
                            clearCovered[pair] = covered
                            incident.clearSince = now - covered
                            open[pair] = incident
                            out.changed.append(incident)
                        }
                        continue
                    }
                    if evaluation.clears.contains(pair) {
                        var covered = clearCovered[pair]
                        if covered == nil {
                            if let since = incident.clearSince {
                                let wall = max(0, now - since)
                                // A stored timer that already spans a hole is the hole, not coverage.
                                covered = wall > max(sampled, 1) * 3 ? 0 : wall
                            } else {
                                covered = 0
                            }
                        }
                        let started = incident.clearSince == nil
                        let total = (covered ?? 0) + sampled
                        clearCovered[pair] = total
                        incident.clearSince = now - total
                        guard total >= rules.clearAfterSeconds else {
                            open[pair] = incident
                            if started { out.changed.append(incident) }
                            continue
                        }
                    } else {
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
                    guard now - since >= rules.clearAfterSeconds else {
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
            lastResolved[pair] = incident
            out.changed.append(incident)
        }
        out.changed.sort { $0.id < $1.id }
        return out
    }

    /// Replaces the evidence processes of an open incident (the daemon fills them after a step).
    public mutating func setProcesses(_ id: Int64, _ processes: [EvidenceProcess]) {
        guard let pair = open.first(where: { $0.value.id == id })?.key else { return }
        open[pair]?.processes = processes
    }
}
