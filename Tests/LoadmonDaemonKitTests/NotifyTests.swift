// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let gib = 1024.0 * 1024.0 * 1024.0
private let t0 = 1_800_000_000.0
private let key = "t3:00000000-0000-4000-8000-000000000001"

private let emailNotify = """
{"notify": {
  "on_resolve": ["critical"],
  "reopen_same_situation_seconds": 86400,
  "materiality": 1.5,
  "ignore_lost_baseline": true,
  "rules": {
    "cpu_contention": {"min_severity": "critical"},
    "cpu_runaway": {"min_severity": "critical"},
    "orphan": {"min_cores": 2, "min_gib": 2, "or_open_seconds": 3600}
  }
}}
"""

private func policy() throws -> NotifyPolicy {
    try #require(DaemonConfig.parse(Data(emailNotify.utf8), development: false, home: "/Users/x").notify)
}

private func incident(_ id: Int64, _ rule: RuleName, _ severity: Severity, numbers: [String: Double],
                      opened: Double = t0, hinted: LastHinted? = nil) -> Incident {
    var incident = Incident(id: id, workload: key, rule: rule, severity: severity, opened: opened,
                            evidence: Evidence(window: 3600, finding: "load", numbers: numbers))!
    incident.lastHinted = hinted
    return incident
}

private func decide(_ events: [IncidentEvent], _ incidents: [Incident], now: Double, distinct: Bool = false) throws -> HintDecision {
    HintGate.decide(events: events, incidents: Dictionary(uniqueKeysWithValues: incidents.map { ($0.id, $0) }),
                    distinctReopen: distinct, policy: try policy(), now: now)
}

@Test func aConfigWithoutNotifySendsTheSameHintsAsBefore() throws {
    let plain = try DaemonConfig.parse(Data("{}".utf8), development: false, home: "/Users/x")
    #expect(plain.notify == nil)
    let events = [
        IncidentEvent(incidentID: 40, ts: t0, kind: .reopened),
        IncidentEvent(incidentID: 7, ts: t0, kind: .opened),
        IncidentEvent(incidentID: 7, ts: t0, kind: .severity, detail: ["from": .string("warn"), "to": .string("critical")]),
        IncidentEvent(incidentID: 9, ts: t0, kind: .resolve),
    ]
    let row = incident(40, .memPressure, .warn, numbers: ["mem_bytes": 24.6 * gib])
    let other = incident(7, .cpuRunaway, .critical, numbers: ["cpu_cores": 4])
    let closed = incident(9, .diskWriter, .warn, numbers: ["written_bytes": gib])
    let incidents: [Int64: Incident] = [40: row, 7: other, 9: closed]
    let decision = HintGate.decide(events: events, incidents: incidents, distinctReopen: false)
    #expect(decision.hints == SentinelHint.hints(for: events))
    #expect(decision.suppressed == 0)
    let kinds = decision.hints.map(\.kind)
    #expect(kinds == [.incidentOpened, .incidentOpened, .incidentChanged, .incidentClosed])
}

@Test func theEmailPolicyKeepsASameSituationReopenQuietAndHintsARealEscalation() throws {
    // #40 and #36 reopened the same night, the memory unchanged. Not a new situation.
    let memory = 24.6 * gib
    let hinted = LastHinted(severity: .warn, numbers: ["mem_bytes": memory, "mem_start_bytes": 20 * gib], ts: t0)
    let forty = incident(40, .memPressure, .warn, numbers: ["mem_bytes": memory], hinted: hinted)
    let thirtySix = incident(36, .memGrowth, .warn, numbers: ["mem_bytes": memory, "mem_start_bytes": 20 * gib], hinted: hinted)
    let quiet = try decide([
        IncidentEvent(incidentID: 40, ts: t0 + 6 * 3600, kind: .reopened),
        IncidentEvent(incidentID: 36, ts: t0 + 6 * 3600, kind: .reopened),
    ], [forty, thirtySix], now: t0 + 6 * 3600)
    #expect(quiet.hints.isEmpty)
    #expect(quiet.suppressed == 2)

    // #43 reopened at about 67 GiB/h against 25 GiB/h. That is materially worse.
    let writer = incident(43, .diskWriter, .warn, numbers: ["written_bytes": 67 * gib],
                          hinted: LastHinted(severity: .warn, numbers: ["written_bytes": 25 * gib], ts: t0))
    let escalated = try decide([IncidentEvent(incidentID: 43, ts: t0 + 4 * 3600, kind: .reopened)], [writer], now: t0 + 4 * 3600)
    #expect(escalated.hints == [SentinelHint(kind: .incidentOpened, id: "43")])
    #expect(escalated.suppressed == 0)

    // #42 reopened at 454 MiB/h. Against the 25 GiB/h already hinted, that is not worse.
    let small = 454.0 * 1024 * 1024
    let scanner = incident(42, .diskWriter, .warn, numbers: ["written_bytes": small],
                           hinted: LastHinted(severity: .warn, numbers: ["written_bytes": 25 * gib], ts: t0))
    let notWorse = try decide([IncidentEvent(incidentID: 42, ts: t0 + 4 * 3600, kind: .reopened)], [scanner], now: t0 + 4 * 3600)
    #expect(notWorse.hints.isEmpty)
    #expect(notWorse.suppressed == 1)
}

@Test func anEscalationHintsEvenInsideTheReopenWindow() throws {
    let row = incident(43, .diskWriter, .critical, numbers: ["written_bytes": 25 * gib],
                       hinted: LastHinted(severity: .warn, numbers: ["written_bytes": 25 * gib], ts: t0))
    let decision = try decide([
        IncidentEvent(incidentID: 43, ts: t0 + 60, kind: .reopened),
        IncidentEvent(incidentID: 43, ts: t0 + 60, kind: .severity, detail: ["from": .string("warn"), "to": .string("critical")]),
    ], [row], now: t0 + 60)
    let kinds = decision.hints.map(\.kind)
    #expect(kinds == [.incidentOpened, .incidentChanged])
    #expect(decision.suppressed == 0)
}

@Test func aCloseIsAnnouncedOnlyForTheSeveritiesNamed() throws {
    let warn = incident(1, .diskWriter, .warn, numbers: ["written_bytes": gib])
    let critical = incident(2, .diskWriter, .critical, numbers: ["written_bytes": gib])
    let decision = try decide([
        IncidentEvent(incidentID: 1, ts: t0, kind: .resolve),
        IncidentEvent(incidentID: 2, ts: t0, kind: .resolve),
    ], [warn, critical], now: t0)
    #expect(decision.hints == [SentinelHint(kind: .incidentClosed, id: "2")])
    #expect(decision.suppressed == 1)
}

@Test func cpuRulesBelowTheMinimumAndALostBaselineAreNotHints() throws {
    let runaway = incident(1, .cpuRunaway, .warn, numbers: ["cpu_cores": 3])
    let contention = incident(2, .cpuContention, .warn, numbers: ["cpu_cores": 4])
    let lost = incident(36, .memGrowth, .warn, numbers: ["mem_bytes": 24.6 * gib, "mem_start_bytes": 0])
    let decision = try decide([
        IncidentEvent(incidentID: 1, ts: t0, kind: .opened),
        IncidentEvent(incidentID: 2, ts: t0, kind: .opened),
        IncidentEvent(incidentID: 36, ts: t0, kind: .opened),
    ], [runaway, contention, lost], now: t0)
    #expect(decision.hints.isEmpty)
    #expect(decision.suppressed == 3)

    var risen = runaway
    risen.severity = .critical
    let escalation = try decide([
        IncidentEvent(incidentID: 1, ts: t0 + 60, kind: .severity, detail: ["from": .string("warn"), "to": .string("critical")]),
    ], [risen], now: t0 + 60)
    #expect(escalation.hints == [SentinelHint(kind: .incidentChanged, id: "1")])
}

@Test func aSmallOrphanIsQuietUntilItHasStayedAndALargeOneIsNot() throws {
    let small = incident(44, .orphan, .warn, numbers: ["cpu_cores": 0.5, "mem_bytes": 200 * 1024 * 1024], opened: t0)
    let early = try decide([IncidentEvent(incidentID: 44, ts: t0, kind: .opened)], [small], now: t0 + 50 * 60)
    #expect(early.hints.isEmpty)
    #expect(early.suppressed == 1)

    let stayed = try decide([], [small], now: t0 + 3600)
    #expect(stayed.hints == [SentinelHint(kind: .incidentOpened, id: "44")])

    let large = incident(48, .orphan, .warn, numbers: ["cpu_cores": 2.5, "mem_bytes": 100 * 1024 * 1024])
    let atOnce = try decide([IncidentEvent(incidentID: 48, ts: t0, kind: .opened)], [large], now: t0)
    #expect(atOnce.hints == [SentinelHint(kind: .incidentOpened, id: "48")])
}

@Test func theSameSeverityHintsAgainOnlyWhenTheMagnitudeGrowsEnough() throws {
    let hinted = LastHinted(severity: .warn, numbers: ["written_bytes": 25 * gib], ts: t0)
    let grown = incident(43, .diskWriter, .warn, numbers: ["written_bytes": 40 * gib], hinted: hinted)
    let hint = try decide([], [grown], now: t0 + 600)
    #expect(hint.hints == [SentinelHint(kind: .incidentChanged, id: "43")])

    let little = incident(43, .diskWriter, .warn, numbers: ["written_bytes": 30 * gib], hinted: hinted)
    let quiet = try decide([], [little], now: t0 + 600)
    #expect(quiet.hints.isEmpty)
    #expect(quiet.suppressed == 0)
}

@Test func aSuppressedHintIsCountedWhereHealthReadsIt() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-notify-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let daemon = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
    daemon.detector.hints.noteSuppressed(3)
    let api = DaemonAPI(daemon: daemon, disk: { nil })
    let body = api.healthJSON(daemon.snapshot(), now: t0)
    let hints = try #require(body["sentinel_hints"] as? [String: Int])
    #expect(hints["suppressed"] == 3)
    #expect(hints["sent"] == 0)
    #expect(hints["dropped"] == 0)
}

@Test func theDefaultArgvIsUnchangedWhenNoNewKeyIsSet() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-sen-argv-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("calls").path
    let sen = dir.appendingPathComponent("sen").path
    try "#!/bin/sh\ncat > /dev/null\necho \"$@\" >> '\(log)'\n".write(toFile: sen, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sen)
    let events = [
        IncidentEvent(incidentID: 40, ts: t0, kind: .reopened),
        IncidentEvent(incidentID: 12, ts: t0, kind: .opened),
    ]
    let hints = HintGate.decide(events: events, incidents: [
        40: incident(40, .memPressure, .warn, numbers: [:]),
        12: incident(12, .cpuRunaway, .warn, numbers: [:]),
    ], distinctReopen: false).hints
    let sender = SentinelEvents(home: dir.path)
    sender.send(hints + [SentinelHint(kind: .diskLevel, id: "low")], senPath: sen)
    let deadline = Date().addingTimeInterval(10)
    while sender.counts.sent < 3, Date() < deadline { usleep(20_000) }
    let calls = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").map(String.init).sorted()
    #expect(calls == [
        "event --source loadmon --kind disk.level --id low",
        "event --source loadmon --kind incident.opened --id 12",
        "event --source loadmon --kind incident.opened --id 40",
    ])
}
