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

@Test func supervisedJobsKeepTheirSubmissionOwnerAndNeverRollUpToTheSupervisor() {
    let h = Harness()
    h.ledger.config.orchestrators = ["queued": "queue"]
    h.spawn(10, parent: 1, name: "queued")
    stamped(h, 11, parent: 1, name: "agent", stamps: ["T3CODE_THREAD_ID": thread])
    h.tick()
    stamped(h, 20, parent: 10, name: "shell", stamps: ["T3CODE_THREAD_ID": thread])
    stamped(h, 21, parent: 20, name: "worker", stamps: ["LOADMON_OWNER": "other:worker"])
    h.spawn(22, parent: 10, name: "shell")
    h.spawn(23, parent: 10, name: "shell")
    stamped(h, 24, parent: 10, name: "shell", stamps: ["LOADMON_OWNER": "other:submitter"])
    h.tick()
    h.kernel.burn(11, 30 * ms)
    h.kernel.burn(20, 40 * ms)
    h.kernel.burn(21, 50 * ms)
    h.kernel.burn(10, 10 * ms)
    h.kernel.procs[10]!.child += 90 * ms
    let tick = h.tick()
    let processes = Dictionary(uniqueKeysWithValues: tick.processes.map { ($0.id.pid, $0) })
    #expect(processes[20]?.jobRoot == true)
    #expect(processes[20]?.name == "[queue] shell")
    #expect(processes[21]?.jobRoot == false)
    #expect(processes[21]?.name == "[queue] worker")
    #expect(processes[20]?.workload == "t3:\(thread)")
    #expect(processes[21]?.workload == "t3:\(thread)")
    #expect(processes[24]?.workload == "owner:other:submitter")
    #expect(processes[22]?.workload.hasPrefix("job:queue:22-") == true)
    #expect(processes[23]?.workload.hasPrefix("job:queue:23-") == true)
    let cpu = Dictionary(uniqueKeysWithValues: h.ledger.workloadTotals(since: 0).map { ($0.view.ref.key, $0.cpuNs) })
    #expect(cpu["t3:\(thread)"] == 120 * ms)
    #expect(cpu["svc:queued"] == 10 * ms)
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

@Test func t3ThreadIdsThatAreNotUUIDsStillNameTheThread() {
    // Imported and agent-launched threads: the heaviest workload on 2026-12-02 was one, and it
    // was listed as "claude pid 66949" because only a UUID was accepted.
    let imported = "import:claudeAgent:d74036b6-2b0b-4cd3-a95c-27c09798dca1"
    let result = Attributor.attribute(input(names: ["claude"], stamps: ["T3CODE_THREAD_ID": imported]), config: config)
    #expect(result.workload == WorkloadRef(key: "t3:" + imported, kind: "t3", rule: 2))
    #expect(result.title == "T3 thread d74036b6")
    #expect(Attributor.isValidKey(result.workload.key))
    let launched = "mcp:launch:8a27544105bb836a364dad7a0af2e4f18c84297d7be477b97f6803b9b1b7f0a1"
    #expect(Attributor.validStamp(StampKeys.t3Thread, launched) == launched)
    #expect(Attributor.isValidKey("t3:" + launched))
    // A delegated task: T3 URL-encodes the colons of the command id inside its own id (2026-12-10).
    let delegated = "thread:delegated-task:command%3Amcp%3A40203354-fcf0-452d-be7e-193f62352d34%3Adelegate-task%3A56144ad6-dfc1-4bcd-88a5-4d6c5b39b585"
    let child = Attributor.attribute(input(names: ["claude"], stamps: ["T3CODE_THREAD_ID": delegated]), config: config)
    #expect(child.workload == WorkloadRef(key: "t3:" + delegated, kind: "t3", rule: 2))
    #expect(child.title == "T3 thread 56144ad6")
    #expect(Attributor.isValidKey(child.workload.key))
    #expect(Attributor.validStamp(StampKeys.t3Thread, "7B38366A-2202-4E96-ACB7-59CCE6DAE6AD") == "7b38366a-2202-4e96-acb7-59cce6dae6ad")
    for bad in ["-rf", "import:", "a b:c", "x:../../etc", "import:claudeAgent:" + String(repeating: "a", count: 200)] {
        #expect(Attributor.validStamp(StampKeys.t3Thread, bad) == nil, "\(bad)")
    }
}

@Test func simulatorBootstrapsPartitionDevicesAndLeaveTheTrampolineShared() {
    let deviceA = "484e666e-2924-4546-816c-fccddaeB6fc5".lowercased()
    let deviceB = "d18a9c0d-0e1e-43f2-b20e-caee94096c68"
    let trampoline = relative(9, "svc:SimulatorTrampoline", rule: 8)
    let first = Attributor.attribute(input(names: ["launchd_sim"],
        stamps: [StampKeys.simulatorID: deviceA.uppercased(), StampKeys.simulatorName: "iPad A"],
        responsible: trampoline), config: config)
    let second = Attributor.attribute(input(names: ["launchd_sim"],
        stamps: [StampKeys.simulatorID: deviceB, StampKeys.simulatorName: "iPhone B"],
        responsible: trampoline), config: config)
    #expect(first.workload.key == "sim:" + deviceA)
    #expect(second.workload.key == "sim:" + deviceB)
    #expect(first.title == "iPad A")
    #expect(second.title == "iPhone B")
    let parent = AttributionInput.Relative(pid: 100, names: ["launchd_sim"], workload: first.workload)
    let service = Attributor.attribute(input(names: ["backboardd"], parent: parent), config: config)
    #expect(service.workload == first.workload)
    #expect(!service.creates)

    let cloneApp = Attributor.attribute(input(names: ["MyApp"],
        exe: "/Users/x/Library/Developer/XCTestDevices/\(deviceB)/data/Containers/Bundle/Application/id/MyApp.app/MyApp",
        responsible: trampoline), config: config)
    #expect(cloneApp.workload == second.workload)
    let helper = Attributor.attribute(input(names: ["SimulatorTrampoline"],
        stamps: [StampKeys.simulatorID: deviceA], responsible: parent), config: config)
    #expect(helper.workload.key == "svc:SimulatorTrampoline")
}

/// 🎯T55: the host's shared CoreSimulator helpers serve every booted device, so none of their load may
/// land in a device total. Each runs from the framework, not a device directory, and is a child of
/// launchd; a hostile mix of responsible process and stamps must not pull it into a `sim:` workload.
@Test func sharedCoreSimulatorHelpersStayOutOfDeviceTotals() {
    let deviceA = "484e666e-2924-4546-816c-fccddaeb6fc5"
    let deviceB = "d18a9c0d-0e1e-43f2-b20e-caee94096c68"
    let trampoline = relative(9, "svc:SimulatorTrampoline", rule: 8)
    let bootA = Attributor.attribute(input(pid: 200, names: ["launchd_sim"],
        stamps: [StampKeys.simulatorID: deviceA, StampKeys.simulatorName: "iPhone A"], responsible: trampoline), config: config)
    let bootB = Attributor.attribute(input(pid: 300, names: ["launchd_sim"],
        stamps: [StampKeys.simulatorID: deviceB, StampKeys.simulatorName: "iPhone B"], responsible: trampoline), config: config)
    let bootstrapA = AttributionInput.Relative(pid: 200, names: ["launchd_sim"], workload: bootA.workload)
    let bootstrapB = AttributionInput.Relative(pid: 300, names: ["launchd_sim"], workload: bootB.workload)
    let launchd = AttributionInput.Relative(pid: 1, names: ["launchd"], workload: WorkloadRef(key: "svc:launchd", kind: "svc", rule: 8))
    let framework = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Versions/A"
    let helpers: [(name: String, exe: String)] = [
        ("com.apple.CoreSimulator.CoreSimulatorService", "\(framework)/XPCServices/com.apple.CoreSimulator.CoreSimulatorService.xpc/Contents/MacOS/com.apple.CoreSimulator.CoreSimulatorService"),
        ("SimulatorTrampoline", "\(framework)/XPCServices/SimulatorTrampoline.xpc/Contents/MacOS/SimulatorTrampoline"),
        ("simdiskimaged", "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/Resources/simdiskimaged"),
        ("Simulator", "/Applications/Xcode.app/Contents/Developer/Applications/Simulator.app/Contents/MacOS/Simulator"),
    ]
    var deviceLoad: [String: Double] = [bootA.workload.key: 0, bootB.workload.key: 0]
    var hostLoad = 0.0
    for helper in helpers {
        // Every way a helper could be tied to a device: a bootstrap as the responsible process, a bootstrap
        // as the parent, and the device's identity in the environment.
        let variants: [AttributionInput] = [
            input(names: [helper.name], exe: helper.exe, parent: launchd, responsible: bootstrapA),
            input(names: [helper.name], exe: helper.exe, stamps: [StampKeys.simulatorID: deviceB, StampKeys.simulatorName: "iPhone B"],
                  parent: launchd, responsible: bootstrapB),
            input(names: [helper.name], exe: helper.exe, stamps: [StampKeys.simulatorID: deviceA], parent: launchd, responsible: trampoline),
        ]
        for variant in variants {
            let result = Attributor.attribute(variant, config: config)
            #expect(!result.workload.key.hasPrefix("sim:"), "\(helper.name) was attributed to \(result.workload.key)")
            #expect(result.workload.kind == "svc" || result.workload.kind == "app", "\(helper.name)")
            let cores = 1.0
            if deviceLoad[result.workload.key] != nil { deviceLoad[result.workload.key]! += cores } else { hostLoad += cores }
        }
    }
    #expect(deviceLoad.values.allSatisfy { $0 == 0 }, "helpers leaked into device totals: \(deviceLoad)")
    #expect(hostLoad == Double(helpers.count * 3))

    // A device's own descendants, and only those, are its load: a service under A's bootstrap goes to A and
    // an app executing from B's data directory goes to B, even when its parent is A's bootstrap.
    let service = Attributor.attribute(input(names: ["backboardd"], parent: bootstrapA), config: config)
    #expect(service.workload == bootA.workload)
    let other = Attributor.attribute(input(names: ["App"],
        exe: "/Users/x/Library/Developer/CoreSimulator/Devices/\(deviceB)/data/Containers/Bundle/Application/id/App.app/App",
        parent: bootstrapA), config: config)
    #expect(other.workload.key == bootB.workload.key)
}
