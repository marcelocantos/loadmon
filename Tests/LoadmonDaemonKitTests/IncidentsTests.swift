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
        book.step(now: t0 + t, evaluation: evaluation, live: live, tellable: { $0.hasPrefix("t3:") }, rules: rules)
    }

    func incident(_ workload: String? = key, _ rule: RuleName = .cpuRunaway) -> Incident? {
        book.open[PairKey(workload: workload, rule: rule)] ?? book.lastResolved[PairKey(workload: workload, rule: rule)]
    }
}

private func kinds(_ step: IncidentStep) -> [MessageKind] { step.messages.map(\.kind) }

@Test func anAgentIncidentIsNoticedRemindedThenEscalatedToTheOwner() {
    var m = Machine()
    let fires = evaluation([finding()])
    #expect(kinds(m.step(at: 0, fires)) == [.notice])
    #expect(m.incident()?.driver == .agent)
    #expect(m.incident()?.state == .notified)
    #expect(kinds(m.step(at: 300, fires)).isEmpty)
    #expect(kinds(m.step(at: 600, fires)) == [.reminder])
    #expect(m.incident()?.state == .reminded)
    #expect(kinds(m.step(at: 900, fires)).isEmpty)
    let escalation = m.step(at: 1200, fires)
    #expect(kinds(escalation) == [.info])
    #expect(escalation.messages.first?.toOwner == true)
    #expect(m.incident()?.state == .escalated)
    // Nothing more while it keeps firing: one notice, one reminder, one escalation.
    for t in stride(from: 1300.0, through: 5000, by: 100) { #expect(kinds(m.step(at: t, fires)).isEmpty) }
}

@Test func timersAdvanceOnlyWhileTheRuleFires() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    // Neither firing nor clear (an orphan whose driver is active but whose load remains).
    #expect(kinds(m.step(at: 700, evaluation())).isEmpty)
    #expect(m.incident()?.state == .notified)
    // The step whose time has passed happens at the first evaluation where it fires.
    #expect(kinds(m.step(at: 800, evaluation([finding()]))) == [.reminder])
}

@Test func anAckHoldsTheIncidentUntilItExpiresButCriticalOverridesIt() throws {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    let id = try #require(m.incident()?.id)
    let ack = try m.book.ack(id: id, forSeconds: 99_999, reason: "building the release", now: t0 + 10, rules: m.rules)
    #expect(ack.messages.isEmpty)
    // Capped at one hour for rules other than orphan.
    #expect(m.incident()?.ackedUntil == t0 + 10 + 3600)
    #expect(kinds(m.step(at: 1200, evaluation([finding()]))).isEmpty)
    #expect(kinds(m.step(at: 3611, evaluation([finding()]))) == [.reminder])

    var c = Machine()
    _ = c.step(at: 0, evaluation([finding()]))
    _ = try c.book.ack(id: try #require(c.incident()?.id), forSeconds: 1800, reason: "x", now: t0, rules: c.rules)
    let critical = c.step(at: 60, evaluation([finding(key, .cpuRunaway, .critical)]))
    #expect(kinds(critical) == [.problem])
    #expect(c.incident()?.state == .escalated)
    #expect(critical.events.contains { $0.kind == .severity })
}

@Test func theThirdAckTellsTheOwnerAndOrphanAcksLastLonger() throws {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding(key, .orphan)]))
    let id = try #require(m.incident(key, .orphan)?.id)
    #expect(try m.book.ack(id: id, forSeconds: 6 * 3600, reason: "a", now: t0, rules: m.rules).messages.isEmpty)
    #expect(m.incident(key, .orphan)?.ackedUntil == t0 + 6 * 3600)
    #expect(try m.book.ack(id: id, forSeconds: 60, reason: "b", now: t0, rules: m.rules).messages.isEmpty)
    #expect(kinds(try m.book.ack(id: id, forSeconds: 60, reason: "c", now: t0, rules: m.rules)) == [.info])
    #expect(throws: IncidentError.badReason) { try m.book.ack(id: id, forSeconds: 60, reason: "  \n", now: t0, rules: m.rules) }
    #expect(throws: IncidentError.unknown) { try m.book.ack(id: 999, forSeconds: 60, reason: "x", now: t0, rules: m.rules) }
}

@Test func escalateTellsTheOwnerOnceAndAppliesNothing() throws {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    let id = try #require(m.incident()?.id)
    let first = try m.book.escalate(id: id, reason: "would delete the build cache", now: t0 + 5)
    #expect(kinds(first) == [.problem])
    #expect(first.messages.first?.keySuffix == "/agent")
    #expect(first.messages.first?.reason == "would delete the build cache")
    #expect(m.incident()?.state == .escalated)
    let second = try m.book.escalate(id: id, reason: "again", now: t0 + 6)
    #expect(second.messages.isEmpty)
    #expect(second.events.map(\.kind) == [.escalate])
    // Later critical: the owner already has a problem, so none is sent again.
    #expect(kinds(m.step(at: 60, evaluation([finding(key, .cpuRunaway, .critical)]))).isEmpty)
}

@Test func anEscalatedIncidentThatTurnsCriticalTellsTheOwnerOnce() {
    var m = Machine()
    let fires = evaluation([finding()])
    _ = m.step(at: 0, fires)
    _ = m.step(at: 600, fires)
    #expect(kinds(m.step(at: 1200, fires)) == [.info])
    let critical = evaluation([finding(key, .cpuRunaway, .critical)])
    #expect(kinds(m.step(at: 1300, critical)) == [.problem])
    #expect(kinds(m.step(at: 1400, critical)).isEmpty)
}

@Test func clearingTakesClearAfterWithoutABreak() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    let clear = evaluation(clears: [PairKey(workload: key, rule: .cpuRunaway)])
    _ = m.step(at: 60, clear)
    _ = m.step(at: 200, evaluation())  // a break: neither fires nor clears
    _ = m.step(at: 260, clear)
    #expect(m.incident()?.state == .notified)
    let resolved = m.step(at: 560, clear)
    #expect(m.incident()?.state == .resolved)
    #expect(m.incident()?.priorState == .notified)
    // The owner was never told, so no closing ok.
    #expect(resolved.messages.isEmpty)
    #expect(resolved.events.map(\.kind) == [.resolve])
}

@Test func theOwnerGetsAnOkWhenAnIncidentTheyWereToldAboutResolves() {
    var m = Machine()
    let fires = evaluation([finding()])
    _ = m.step(at: 0, fires)
    _ = m.step(at: 600, fires)
    _ = m.step(at: 1200, fires)
    let clear = evaluation(clears: [PairKey(workload: key, rule: .cpuRunaway)])
    _ = m.step(at: 1300, clear)
    #expect(kinds(m.step(at: 1600, clear)) == [.ok])
}

@Test func anEndedWorkloadResolvesItsIncidents() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    m.live = [app]
    let ended = m.step(at: 10, evaluation())
    #expect(m.incident()?.state == .resolved)
    #expect(ended.events.first?.detail["why"] == .string("workload ended"))
}

@Test func aReopenWithinCooldownReturnsToItsStateAndSendsNothingAgain() {
    var m = Machine()
    let fires = evaluation([finding()])
    let clear = evaluation(clears: [PairKey(workload: key, rule: .cpuRunaway)])
    _ = m.step(at: 0, fires)
    _ = m.step(at: 600, fires)  // reminded
    _ = m.step(at: 700, clear)
    _ = m.step(at: 1000, clear)  // resolved
    let id = m.incident()?.id
    let reopened = m.step(at: 1500, fires)
    #expect(m.incident()?.id == id)
    #expect(reopened.events.first { $0.kind == .reopened }?.detail["state"] == .string("reminded"))
    // Back in `reminded`, nothing already sent is sent again. Its timer kept its timestamp:
    // 600 + grace has long passed, so it escalates at once.
    #expect(kinds(reopened) == [.info])
    #expect(m.incident()?.state == .escalated)

    // After the cooldown a new incident opens with its own notice.
    _ = m.step(at: 1600, clear)
    _ = m.step(at: 1900, clear)
    let fresh = m.step(at: 1900 + 3601, fires)
    #expect(kinds(fresh) == [.notice])
    #expect(m.incident()?.id != id)
}

@Test func ownerDriverIncidentsTellTheOwnerAndAdvanceSilently() {
    var m = Machine()
    let fires = evaluation([finding(app)])
    #expect(kinds(m.step(at: 0, fires)) == [.info])
    #expect(m.incident(app)?.driver == .owner)
    let remind = m.step(at: 600, fires)
    #expect(remind.messages.isEmpty)
    #expect(remind.events.map(\.kind) == [.remind])
    #expect(kinds(m.step(at: 1200, fires)).isEmpty)
    #expect(m.incident(app)?.state == .escalated)
    // Critical after a first info: told again, as a problem, once.
    #expect(kinds(m.step(at: 1300, evaluation([finding(app, .cpuRunaway, .critical)]))) == [.problem])

    // Opened critical: a problem at once, and nothing more on escalating.
    var c = Machine()
    #expect(kinds(c.step(at: 0, evaluation([finding(app, .memPressure, .critical)]))) == [.problem])
    #expect(c.incident(app, .memPressure)?.state == .escalated)
    // unattributed has no workload and so always goes to the owner.
    #expect(kinds(c.step(at: 0, evaluation([finding(nil, .unattributed, .info)]))) == [.info])
}

@Test func aBookRebuiltFromStoredRowsCarriesOn() {
    var m = Machine()
    _ = m.step(at: 0, evaluation([finding()]))
    let open = Array(m.book.open.values)
    var rebuilt = Machine()
    rebuilt.book = IncidentBook(open: open, lastResolved: [], nextID: 1)
    #expect(rebuilt.book.nextID == 2)
    #expect(kinds(rebuilt.step(at: 600, evaluation([finding()]))) == [.reminder])
}
