// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The incident lifecycle. Section 10 of docs/design.md. Pure: the clock is a parameter,
/// and sending is the caller's job; this only says what should be sent.

public enum IncidentState: String, Sendable, CaseIterable {
    case notified, reminded, escalated, resolved
}

/// Who is told first. Fixed when the incident opens.
public enum DriverKind: String, Sendable {
    case agent, owner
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
    case opened, reopened, severity, notify, remind, owner, ack, escalate, action, undo, resume, resolve, capped
    case sendFailed = "send_failed"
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
    /// The state it was in when it resolved, so a reopen can return to it.
    public var priorState: IncidentState?
    public var driver: DriverKind
    public var opened: Double
    public var notifiedAt: Double
    public var remindedAt: Double?
    public var escalatedAt: Double?
    public var resolved: Double?
    public var ackedUntil: Double?
    public var ackCount = 0
    /// The owner has been sent something about this incident.
    public var ownerTold = false
    /// The owner has been sent a `problem` about this incident.
    public var ownerProblem = false
    public var suspendUsed = false
    /// The driver has called escalate; a second call sends nothing.
    public var agentEscalated = false
    /// Since when the rule's clear condition has held without a break.
    public var clearSince: Double?
    public var evidence: Evidence
    /// The heaviest processes when the evidence was taken; filled by the daemon.
    public var processes: [EvidenceProcess] = []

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

    public init(id: String, pid: Int32, name: String, cpuCores: Double, memBytes: UInt64, writtenBytes: UInt64, cwd: String) {
        self.id = id
        self.pid = pid
        self.name = name
        self.cpuCores = cpuCores
        self.memBytes = memBytes
        self.writtenBytes = writtenBytes
        self.cwd = cwd
    }
}

public enum MessageKind: String, Sendable {
    /// To the driver.
    case notice, reminder
    /// To the owner, by blurter severity.
    case problem, info, ok
}

/// Something the caller should send (or, in observe mode, log).
public struct Outgoing: Equatable, Sendable {
    public var incidentID: Int64
    public var kind: MessageKind
    /// Appended to the owner key: "" for the incident's own condition, "/agent" for an
    /// agent's escalation (section 11.1).
    public var keySuffix: String = ""
    public var reason: String?

    public var toOwner: Bool { kind == .problem || kind == .info || kind == .ok }
}

public struct IncidentStep: Equatable, Sendable {
    /// Incidents that changed, in id order.
    public var changed: [Incident] = []
    public var events: [IncidentEvent] = []
    public var messages: [Outgoing] = []
}

public enum IncidentError: Error, Equatable, CustomStringConvertible {
    case unknown
    case resolved
    case badReason

    public var description: String {
        switch self {
        case .unknown: return "no such incident"
        case .resolved: return "the incident is resolved"
        case .badReason: return "reason must be 1 to 500 characters"
        }
    }
}

/// Every unresolved incident, and the latest resolved one for each pair (for reopening).
public struct IncidentBook: Sendable {
    public private(set) var open: [PairKey: Incident] = [:]
    public private(set) var lastResolved: [PairKey: Incident] = [:]
    public private(set) var nextID: Int64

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
    /// in it has ended. `tellable` says whether a workload has an agent driver that can be told.
    public mutating func step(now: Double, evaluation: Evaluation, live: Set<String>,
                              tellable: (String) -> Bool, rules: RuleConfig) -> IncidentStep {
        var out = IncidentStep()
        var touched = Set<PairKey>()
        for finding in evaluation.findings {
            let pair = finding.pair
            touched.insert(pair)
            var incident: Incident
            if var existing = open[pair] {
                if existing.severity != finding.severity {
                    out.events.append(IncidentEvent(incidentID: existing.id, ts: now, kind: .severity,
                                                    detail: ["from": .string(existing.severity.rawValue),
                                                             "to": .string(finding.severity.rawValue)]))
                    existing.severity = finding.severity
                }
                existing.evidence = finding.evidence
                existing.clearSince = nil
                incident = existing
            } else if var previous = lastResolved[pair], let resolved = previous.resolved,
                      now - resolved <= rules.cooldownSeconds, let prior = previous.priorState {
                // Reopen: back to where it was, with its timers and what it already sent.
                previous.state = prior
                previous.priorState = nil
                previous.resolved = nil
                previous.clearSince = nil
                previous.evidence = finding.evidence
                if previous.severity != finding.severity {
                    out.events.append(IncidentEvent(incidentID: previous.id, ts: now, kind: .severity,
                                                    detail: ["from": .string(previous.severity.rawValue),
                                                             "to": .string(finding.severity.rawValue)]))
                    previous.severity = finding.severity
                }
                out.events.append(IncidentEvent(incidentID: previous.id, ts: now, kind: .reopened,
                                                detail: ["state": .string(prior.rawValue)]))
                lastResolved.removeValue(forKey: pair)
                incident = previous
            } else {
                let driver: DriverKind = finding.workload.map(tellable) == true ? .agent : .owner
                incident = Incident(id: nextID, workload: finding.workload, rule: finding.rule, severity: finding.severity,
                                    state: .notified, driver: driver, opened: now, notifiedAt: now,
                                    evidence: finding.evidence)
                nextID += 1
                out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .opened,
                                                detail: ["driver": .string(driver.rawValue),
                                                         "severity": .string(finding.severity.rawValue)]))
                if driver == .agent {
                    out.messages.append(Outgoing(incidentID: incident.id, kind: .notice))
                } else {
                    let kind: MessageKind = finding.severity == .critical ? .problem : .info
                    out.messages.append(Outgoing(incidentID: incident.id, kind: kind))
                    incident.ownerTold = true
                    incident.ownerProblem = kind == .problem
                }
            }
            advance(&incident, now: now, rules: rules, out: &out)
            open[pair] = incident
            out.changed.append(incident)
        }

        for (pair, var incident) in open where !touched.contains(pair) {
            let ended = incident.workload.map { !live.contains($0) } ?? false
            if !ended {
                if evaluation.clears.contains(pair) {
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
            incident.priorState = incident.state
            incident.state = .resolved
            incident.resolved = now
            incident.clearSince = nil
            out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .resolve,
                                            detail: ["why": .string(ended ? "workload ended" : "cleared")]))
            if incident.ownerTold { out.messages.append(Outgoing(incidentID: incident.id, kind: .ok)) }
            open.removeValue(forKey: pair)
            lastResolved[pair] = incident
            out.changed.append(incident)
        }
        out.changed.sort { $0.id < $1.id }
        return out
    }

    /// The timers of section 10.2, applied to an incident whose rule fires now.
    private func advance(_ incident: inout Incident, now: Double, rules: RuleConfig, out: inout IncidentStep) {
        let critical = incident.severity == .critical
        if let until = incident.ackedUntil, until > now, !critical { return }
        let agent = incident.driver == .agent
        if critical, incident.state == .notified || incident.state == .reminded {
            incident.state = .escalated
            incident.escalatedAt = now
            out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .escalate,
                                            detail: ["why": .string("critical")]))
            if !incident.ownerProblem {
                out.messages.append(Outgoing(incidentID: incident.id, kind: .problem))
                incident.ownerTold = true
                incident.ownerProblem = true
            }
        } else if critical, incident.state == .escalated, !incident.ownerProblem {
            out.messages.append(Outgoing(incidentID: incident.id, kind: .problem))
            incident.ownerTold = true
            incident.ownerProblem = true
        } else if incident.state == .notified, now - incident.notifiedAt >= rules.graceSeconds {
            incident.state = .reminded
            incident.remindedAt = now
            if agent {
                out.messages.append(Outgoing(incidentID: incident.id, kind: .reminder))
            } else {
                // Owner-driver incidents advance silently (section 10.2).
                out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .remind,
                                                detail: ["sent": .bool(false)]))
            }
        } else if incident.state == .reminded, now - (incident.remindedAt ?? now) >= rules.graceSeconds {
            incident.state = .escalated
            incident.escalatedAt = now
            out.events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .escalate,
                                            detail: ["why": .string("no response")]))
            if agent {
                out.messages.append(Outgoing(incidentID: incident.id, kind: .info))
                incident.ownerTold = true
            }
        }
    }

    /// Section 10.3. The driver needs the load for a while.
    public mutating func ack(id: Int64, forSeconds: Double, reason: String, now: Double,
                             rules: RuleConfig) throws -> IncidentStep {
        guard let reason = MessageText.reason(reason) else { throw IncidentError.badReason }
        guard var incident = open.values.first(where: { $0.id == id }) else {
            throw incident(id) == nil ? IncidentError.unknown : IncidentError.resolved
        }
        let limit = incident.rule == .orphan ? rules.maxAckOrphanSeconds : rules.maxAckSeconds
        let seconds = max(0, min(forSeconds, limit))
        incident.ackedUntil = now + seconds
        incident.ackCount += 1
        var out = IncidentStep()
        out.events.append(IncidentEvent(incidentID: id, ts: now, kind: .ack,
                                        detail: ["for_seconds": .number(seconds), "reason": .string(reason)]))
        if incident.ackCount == rules.ackTellsOwnerAt {
            out.messages.append(Outgoing(incidentID: id, kind: .info, keySuffix: "/agent", reason: reason))
            incident.ownerTold = true
        }
        open[incident.pair] = incident
        out.changed = [incident]
        return out
    }

    /// Section 10.3. The only fix is destructive: hand it to the owner. Applies no action.
    public mutating func escalate(id: Int64, reason: String, now: Double) throws -> IncidentStep {
        guard let reason = MessageText.reason(reason) else { throw IncidentError.badReason }
        guard var incident = open.values.first(where: { $0.id == id }) else {
            throw incident(id) == nil ? IncidentError.unknown : IncidentError.resolved
        }
        var out = IncidentStep()
        let repeated = incident.agentEscalated
        out.events.append(IncidentEvent(incidentID: id, ts: now, kind: .escalate,
                                        detail: ["why": .string("agent"), "reason": .string(reason),
                                                 "repeat": .bool(repeated)]))
        if !repeated {
            if incident.state != .escalated {
                incident.state = .escalated
                incident.escalatedAt = now
            }
            out.messages.append(Outgoing(incidentID: id, kind: .problem, keySuffix: "/agent", reason: reason))
            incident.ownerTold = true
            incident.ownerProblem = true
            incident.agentEscalated = true
        }
        open[incident.pair] = incident
        out.changed = [incident]
        return out
    }

    /// Replaces the evidence processes of an open incident (the daemon fills them after a step).
    public mutating func setProcesses(_ id: Int64, _ processes: [EvidenceProcess]) {
        guard let pair = open.first(where: { $0.value.id == id })?.key else { return }
        open[pair]?.processes = processes
    }
}
