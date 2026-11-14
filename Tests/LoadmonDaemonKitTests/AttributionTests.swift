// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let thread = "7506a10e-3d28-4a8b-9d57-e6599b2561d7"
private let session = "7aef60c7-4546-4fe1-af24-c6b5502c95b0"
private let config = AttributionConfig()

private func input(
    pid: Int32 = 100,
    names: [String] = ["proc"],
    exe: String = "/usr/bin/proc",
    stamps: [String: String] = [:],
    parent: AttributionInput.Relative? = nil,
    responsible: AttributionInput.Relative? = nil
) -> AttributionInput {
    AttributionInput(pid: pid, startUs: 5, names: names, displayName: names.last ?? "proc", exe: exe,
                     stamps: stamps, parent: parent, responsible: responsible)
}

private func relative(_ pid: Int32, _ key: String, rule: Int, names: [String] = ["parent"]) -> AttributionInput.Relative {
    AttributionInput.Relative(pid: pid, names: names,
                              workload: WorkloadRef(key: key, kind: String(key.prefix { $0 != ":" }), rule: rule))
}

@Test func ruleOneOwnerStampWinsOverEverything() {
    let result = Attributor.attribute(input(stamps: ["LOADMON_OWNER": "jevons:agent-7", "T3CODE_THREAD_ID": thread],
                                            parent: relative(9, "t3:\(thread)", rule: 2)), config: config)
    #expect(result.workload == WorkloadRef(key: "owner:jevons:agent-7", kind: "owner", rule: 1))
    #expect(result.creates)
}

@Test func ruleTwoT3ThreadStamp() {
    let result = Attributor.attribute(input(stamps: ["T3CODE_THREAD_ID": thread.uppercased()]), config: config)
    #expect(result.workload == WorkloadRef(key: "t3:\(thread)", kind: "t3", rule: 2))
}

@Test func ruleThreeClaudeSessionOnlyWhenTheParentIsNotAnAgent() {
    let alone = Attributor.attribute(input(stamps: ["CLAUDE_CODE_SESSION_ID": session],
                                           parent: relative(9, "app:Terminal", rule: 7)), config: config)
    #expect(alone.workload.key == "claude:\(session)")
    // Under a `claude` process (rule 4), the session's children stay in that agent's workload.
    let underAgent = Attributor.attribute(input(stamps: ["CLAUDE_CODE_SESSION_ID": session],
                                                parent: relative(9, "agent:claude:9-1", rule: 4)), config: config)
    #expect(underAgent.workload.key == "agent:claude:9-1")
    #expect(!underAgent.creates)
}

@Test func ruleFourAgentExecutablesMatchAnyName() {
    // Claude Code's kernel name is its version; the invoked name is `claude` (fact F15).
    let result = Attributor.attribute(input(pid: 13495, names: ["2.1.322", "claude"],
                                            parent: relative(9, "app:Terminal", rule: 7)), config: config)
    #expect(result.workload == WorkloadRef(key: "agent:claude:13495-5", kind: "agent", rule: 4))
}

@Test func ruleFiveInheritsButNotThroughSupervisord() {
    let child = Attributor.attribute(input(parent: relative(9, "t3:\(thread)", rule: 2)), config: config)
    #expect(child.workload.key == "t3:\(thread)")
    #expect(!child.creates)
    // supervisord's kernel name is Python; its script name is supervisord (fact F15).
    let supervised = Attributor.attribute(
        input(names: ["loadmon-api"], exe: "/Users/x/.local/bin/loadmon-api",
              parent: relative(10352, "app:Python", rule: 7, names: ["Python", "supervisord"]),
              responsible: relative(10352, "app:Python", rule: 7, names: ["Python", "supervisord"])),
        config: config
    )
    #expect(supervised.workload == WorkloadRef(key: "svc:loadmon-api", kind: "svc", rule: 8))
}

@Test func ruleSixFollowsTheResponsibleProcess() {
    let result = Attributor.attribute(input(parent: relative(1, "svc:launchd", rule: 8),
                                            responsible: relative(51612, "app:T3_Code__Beta_", rule: 7)), config: config)
    #expect(result.workload.key == "app:T3_Code__Beta_")
    #expect(!result.creates)
}

@Test func ruleSevenNamesTheOutermostAppButNotAFrameworkApp() {
    let chrome = Attributor.attribute(
        input(names: ["Google Chrome Helper"],
              exe: "/Applications/Google Chrome.app/Contents/Frameworks/Google Chrome Framework.framework/Helpers/Google Chrome Helper.app/Contents/MacOS/Google Chrome Helper"),
        config: config
    )
    #expect(chrome.workload.key == "app:Google_Chrome")
    #expect(chrome.title == "Google Chrome")
    let python = Attributor.attribute(
        input(names: ["Python"], exe: "/opt/homebrew/Cellar/python@3.13/3.13.17/Frameworks/Python.framework/Versions/3.13/Resources/Python.app/Contents/MacOS/Python"),
        config: config
    )
    #expect(python.workload.kind == "svc")
}

@Test func ruleEightIsTheProgramName() {
    let result = Attributor.attribute(input(names: ["mds_stores"], exe: "/System/Library/mds_stores"), config: config)
    #expect(result.workload == WorkloadRef(key: "svc:mds_stores", kind: "svc", rule: 8))
}

@Test func invalidStampsAreIgnored() {
    let result = Attributor.attribute(input(stamps: ["T3CODE_THREAD_ID": "-rf", "LOADMON_OWNER": "Bad Owner:x",
                                                     "CLAUDE_CODE_SESSION_ID": "not-a-uuid"]), config: config)
    #expect(result.workload.rule == 8)
    #expect(Attributor.validStamp(StampKeys.owner, "jevons:agent-7") == "jevons:agent-7")
    #expect(Attributor.validStamp(StampKeys.owner, "jevons:-x") == nil)
}

@Test func workloadKeysFollowTheGrammar() {
    #expect(Attributor.isValidKey("owner:jevons:agent-7"))
    #expect(Attributor.isValidKey("agent:claude:13495-1794620000123456"))
    #expect(Attributor.isValidKey("app:Google_Chrome"))
    #expect(!Attributor.isValidKey("app:Google Chrome"))
    #expect(!Attributor.isValidKey("svc:a/b"))
    #expect(!Attributor.isValidKey("nope:x"))
}

// MARK: Through the ledger

private func stamped(_ h: Harness, _ pid: Int32, parent: Int32, name: String = "proc", stamps: [String: String]) {
    h.spawn(pid, parent: parent, name: name)
    h.kernel.facts[pid] = ProcFacts(exe: "/bin/\(name)", stamps: stamps)
}

@Test func aStampedTreeIsOneWorkloadAndKeepsItAfterReparenting() {
    let h = Harness()
    h.spawn(10, parent: 1, name: "T3 Code")
    h.kernel.facts[10] = ProcFacts(exe: "/Applications/T3 Code.app/Contents/MacOS/T3 Code")
    h.tick()
    stamped(h, 11, parent: 10, name: "claude", stamps: ["T3CODE_THREAD_ID": thread])
    h.spawn(12, parent: 11, name: "zsh")
    h.spawn(13, parent: 12, name: "node")
    let first = h.tick()
    let byPid = Dictionary(uniqueKeysWithValues: first.processes.map { ($0.id.pid, $0.workload) })
    #expect(byPid[10] == "app:T3_Code")
    #expect(byPid[11] == "t3:\(thread)")
    #expect(byPid[12] == "t3:\(thread)")
    #expect(byPid[13] == "t3:\(thread)")
    // The shell exits and the dev server is re-parented to launchd: it stays with the thread.
    h.kernel.exitAndReap(12)
    h.kernel.burn(13, 300 * ms)
    let after = h.tick()
    #expect(after.processes.first { $0.id.pid == 13 }?.workload == "t3:\(thread)")
    let totals = h.ledger.workloadTotals(since: 0)
    let thread = totals.first { $0.view.ref.key == "t3:\(thread)" }
    #expect(thread?.cpuNs == 300 * ms)
    #expect(thread?.view.anchor?.pid == 11)
    #expect(thread?.view.live == 2)
}

@Test func anExecIntoAnAgentMovesTheProcessOnce() {
    let h = Harness()
    h.spawn(10, parent: 1, name: "zsh")
    h.tick()
    h.spawn(11, parent: 10, name: "zsh")
    h.tick()
    #expect(h.ledger.workloadKey(pid: 11) == "svc:zsh")
    // exec: same pid and start time, new program name.
    h.kernel.procs[11]!.proc.kname = "codex"
    h.kernel.facts[11] = ProcFacts(exe: "/opt/homebrew/bin/codex", invoked: "codex")
    h.tick()
    #expect(h.ledger.workloadKey(pid: 11)?.hasPrefix("agent:codex:11-") == true)
    // A second exec does not move it again.
    h.kernel.procs[11]!.proc.kname = "node"
    h.kernel.facts[11] = ProcFacts(exe: "/opt/homebrew/bin/node", invoked: "node", stamps: ["LOADMON_OWNER": "x:y"])
    h.tick()
    #expect(h.ledger.workloadKey(pid: 11)?.hasPrefix("agent:codex:11-") == true)
}

@Test func aFoldWritesWorkloadAndRuleRows() {
    let h = Harness()
    stamped(h, 10, parent: 1, stamps: ["LOADMON_OWNER": "test:fold"])
    h.spawn(11, parent: 10)
    h.tick()
    h.kernel.burn(10, 100 * ms)
    h.kernel.burn(11, 200 * ms)
    h.tick()
    let batch = h.ledger.fold(minute: 0)
    let row = batch.workloads.first { $0.key == "owner:test:fold" }
    #expect(row?.rule == 1)
    #expect(batch.workloadMinutes.first { $0.workloadID == row?.id }?.cpuMs == 300)
    #expect(batch.ruleMinutes.first { $0.rule == 1 }?.cpuMs == 300)
}

@Test func anUnseenPidIsResolvedThroughItsParents() {
    let h = Harness()
    stamped(h, 10, parent: 1, stamps: ["T3CODE_THREAD_ID": thread])
    h.tick()
    // Started after the tick, so the ledger has not seen it.
    h.spawn(11, parent: 10, name: "loadmonctl")
    #expect(h.ledger.resolve(pid: 11, source: h.kernel) == "t3:\(thread)")
    #expect(h.ledger.resolve(pid: 999, source: h.kernel) == nil)
}

@Test func anEndedWorkloadIsReportedAtTheFold() {
    let h = Harness()
    stamped(h, 10, parent: 1, stamps: ["LOADMON_OWNER": "test:end"])
    h.tick()
    h.kernel.burn(10, 200 * ms)
    h.tick()
    _ = h.ledger.fold(minute: 0)
    h.kernel.exitAndReap(10)
    h.tick()
    let batch = h.ledger.fold(minute: 60)
    #expect(!batch.workloadsEnded.isEmpty)
    #expect(h.ledger.workloadView("owner:test:end")?.live == 0)
}
