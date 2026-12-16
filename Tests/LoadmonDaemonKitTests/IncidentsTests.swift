// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let key = "t3:00000000-0000-4000-8000-000000000001"
private let app = "app:Xcode"
private let t0 = 1_800_000_000.0

private func finding(_ workload: String? = key, _ rule: RuleName = .cpuRunaway, _ severity: Severity = .warn) -> Finding {
    Finding(workload: workload, rule: rule, severity: severity,
            evidence: Evidence(window: 600, finding: "load", numbers: [:]))
}

private func evaluation(_ findings: [Finding] = [], clears: [PairKey] = []) -> Evaluation {
    Evaluation(system: SystemState(), findings: findings, clears: Set(clears), loaded: [])
}

/// A book driven by a fake clock, one evaluation at a time.
private struct Machine {
    var book = IncidentBook()
    var rules = RuleConfig()
    var live: Set<String> = [key, app]

    mutating func step(at t: Double, _ evaluation: Evaluation) -> IncidentStep {
        book.step(now: t0 + t, evaluation: evaluation, live: live, rules: rules)
    }

    func incident(_ workload: String? = key, _ rule: RuleName = .cpuRunaway) -> Incident? {
        book.open[PairKey(workload: workload, rule: rule)] ?? book.lastResolved[PairKey(workload: workload, rule: rule)]
    }
}

private func kinds(_ step: IncidentStep) -> [EventKind] { step.events.map(\.kind) }

@Test func anIncidentOpensOnceAndStaysOpenWhileItsRuleFires() {
    var m = Machine()
    let fires = evaluation([finding()])
    #expect(kinds(m.step(at: 0, fires)) == [.opened])
    #expect(m.incident()?.state == .open)
    // Firing on: evidence refreshes, nothing else happens however long it lasts.
    for t in stride(from: 60.0, through: 7200, by: 60) { #expect(kinds(m.step(at: t, fires)).isEmpty) }
    #expect(m.incident()?.state == .open)
}

@Test func aSeverityChangeIsAnEvent() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    let critical = m.step(at: 60, evaluation([finding(key, .cpuRunaway, .critical)]))
    #expect(kinds(critical) == [.severity])
    #expect(critical.events.first?.detail["to"] == .string("critical"))
    #expect(m.incident()?.severity == .critical)
}

@Test func clearingTakesClearAfterWithoutABreak() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    let clear = evaluation(clears: [PairKey(workload: key, rule: .cpuRunaway)])
    _ = m.step(at: 60, clear)
    _ = m.step(at: 200, evaluation())  // a break: neither fires nor clears
    _ = m.step(at: 260, clear)
    #expect(m.incident()?.state == .open)
    let resolved = m.step(at: 560, clear)
    #expect(m.incident()?.state == .resolved)
    #expect(kinds(resolved) == [.resolve])
}

@Test func anEndedWorkloadResolvesItsIncidents() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    m.live = [app]
    let ended = m.step(at: 10, evaluation())
    #expect(m.incident()?.state == .resolved)
    #expect(ended.events.first?.detail["why"] == .string("workload ended"))
}

@Test func aReopenWithinCooldownKeepsTheIdAndAfterItANewOneOpens() {
    var m = Machine()
    let fires = evaluation([finding()])
    let clear = evaluation(clears: [PairKey(workload: key, rule: .cpuRunaway)])
    _ = m.step(at: 0, fires)
    _ = m.step(at: 700, clear)
    _ = m.step(at: 1000, clear)  // resolved
    let id = m.incident()?.id
    let reopened = m.step(at: 1500, fires)
    #expect(kinds(reopened) == [.reopened])
    #expect(m.incident()?.id == id)
    #expect(m.incident()?.state == .open)

    _ = m.step(at: 1600, clear)
    _ = m.step(at: 1900, clear)
    let fresh = m.step(at: 1900 + 3601, fires)
    #expect(kinds(fresh) == [.opened])
    #expect(m.incident()?.id != id)
}

@Test func machineWideIncidentsHaveNoWorkload() {
    var m = Machine()
    #expect(kinds(m.step(at: 0, evaluation([finding(nil, .unattributed, .info)]))) == [.opened])
    #expect(m.incident(nil, .unattributed)?.workload == nil)
}

@Test func aBookRebuiltFromStoredRowsCarriesOn() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    let open = Array(m.book.open.values)
    var rebuilt = Machine()
    rebuilt.book = IncidentBook(open: open, lastResolved: [], nextID: 1)
    #expect(rebuilt.book.nextID == 2)
    #expect(kinds(rebuilt.step(at: 600, evaluation([finding()]))).isEmpty)
}

@Test func hintsToSentinelNameTheIncidentAndNothingElse() {
    let events = [
        IncidentEvent(incidentID: 7, ts: t0, kind: .opened, detail: ["severity": .string("warn")]),
        IncidentEvent(incidentID: 7, ts: t0, kind: .severity),
        IncidentEvent(incidentID: 8, ts: t0, kind: .reopened),
        IncidentEvent(incidentID: 9, ts: t0, kind: .resolve),
        IncidentEvent(incidentID: 9, ts: t0, kind: .resolve),
    ]
    #expect(SentinelHint.hints(for: events) == [
        SentinelHint(kind: .incidentOpened, id: "7"),
        SentinelHint(kind: .incidentChanged, id: "7"),
        SentinelHint(kind: .incidentOpened, id: "8"),
        SentinelHint(kind: .incidentClosed, id: "9"),
    ])
}

@Test func hintsGoThroughSenAndAMissingSenDropsThem() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-sen-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("calls").path
    let sen = dir.appendingPathComponent("sen").path
    try "#!/bin/sh\necho \"$@\" >> '\(log)'\n".write(toFile: sen, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sen)

    let events = SentinelEvents(home: dir.path)
    events.send([SentinelHint(kind: .incidentOpened, id: "12"), SentinelHint(kind: .diskLevel, id: "low")], senPath: sen)
    let deadline = Date().addingTimeInterval(10)
    while events.counts.sent < 2, Date() < deadline { usleep(20_000) }
    #expect(events.counts.sent == 2)
    let calls = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n").sorted()
    #expect(calls == ["event --source loadmon --kind disk.level --id low",
                      "event --source loadmon --kind incident.opened --id 12"])

    events.send([SentinelHint(kind: .incidentClosed, id: "12")], senPath: dir.appendingPathComponent("absent").path)
    events.send([SentinelHint(kind: .incidentClosed, id: "12")], senPath: "")
    #expect(events.counts.dropped == 2)
}

/// #40 and #36 each reopened overnight and were delivered as `incident.opened`. With no new
/// config key that is still the argv. `hints.distinct_reopen` is what names them `incident.reopened`.
@Test func aReopenStaysIncidentOpenedUntilTheConfigOptsIntoTheNewKind() throws {
    let events = [
        IncidentEvent(incidentID: 40, ts: t0, kind: .reopened),
        IncidentEvent(incidentID: 36, ts: t0, kind: .reopened),
    ]
    #expect(SentinelHint.hints(for: events) == [
        SentinelHint(kind: .incidentOpened, id: "40"),
        SentinelHint(kind: .incidentOpened, id: "36"),
    ])
    #expect(SentinelHint.hints(for: events, distinctReopen: true) == [
        SentinelHint(kind: .incidentReopened, id: "40"),
        SentinelHint(kind: .incidentReopened, id: "36"),
    ])
    let plain = try DaemonConfig.parse(Data("{}".utf8), development: false, home: "/Users/x")
    let opted = try DaemonConfig.parse(Data(#"{"hints": {"distinct_reopen": true}}"#.utf8), development: false, home: "/Users/x")
    #expect(plain.hintDistinctReopen == false)
    #expect(opted.hintDistinctReopen == true)
}

/// #43 reopened at about 67 GiB/h against 25 GiB/h when first hinted. The incident keeps that
/// first hint so the change can be read off `/v1/incidents/{id}` without the consumer's own state.
@Test func theLastHintRecordsSeverityEvidenceAndTime() throws {
    let gib = 1024.0 * 1024 * 1024
    let first = try #require(Incident(
        id: 43, workload: key, rule: .diskWriter, severity: .warn, opened: t0,
        evidence: Evidence(window: 3600, finding: "wrote 25 GiB/h", numbers: ["written_bytes": 25 * gib])))
    let opened = HintGate.decide(
        events: [IncidentEvent(incidentID: 43, ts: t0, kind: .opened, detail: ["severity": .string("warn")])],
        incidents: [43: first], distinctReopen: false)
    let hinted = try #require(opened.lastHinted[43])
    #expect(hinted.severity == .warn)
    #expect(hinted.numbers["written_bytes"] == 25 * gib)
    #expect(hinted.ts == t0)
    #expect(opened.hints == [SentinelHint(kind: .incidentOpened, id: "43")])

    var again = first
    again.lastHinted = hinted
    again.evidence = Evidence(window: 3600, finding: "wrote 67 GiB/h", numbers: ["written_bytes": 67 * gib])
    let body = IncidentJSON.incident(again, events: nil)
    let last = try #require(body["last_hinted"] as? [String: Any])
    #expect(last["severity"] as? String == "warn")
    #expect((last["numbers"] as? [String: Double])?["written_bytes"] == 25 * gib)
    #expect(last["ts"] as? Double == t0)

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-hint-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Database(path: root.appendingPathComponent("loadmon.sqlite").path)
    try db.saveIncidents([again], events: [])
    let stored = try #require(db.storedIncident(43))
    #expect(stored.lastHinted == hinted)
}
