// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private func parse(_ json: String, development: Bool = false) throws -> DaemonConfig {
    try DaemonConfig.parse(Data(json.utf8), development: development, home: "/Users/x")
}

@Test func missingKeysKeepTheDefaults() throws {
    let config = try parse("{}")
    #expect(config.mode == .observe)
    #expect(config.rules.graceSeconds == 600)
    #expect(config.notify.t3Path == "/Users/x/.t3/bin/t3")
    #expect(config.tickSeconds == Defaults.tickSeconds)
}

@Test func thisBuildRunsObserveAndNotifyButNotAct() throws {
    #expect(try parse(#"{"mode": "notify"}"#).mode == .notify)
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"mode": "act"}"#) }
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"mode": "loud"}"#) }
}

@Test func aDevelopmentRunStaysInObserveWithoutScopeOnly() {
    var config = DaemonConfig()
    config.mode = .notify
    #expect(config.effectiveMode(development: false) == .notify)
    #expect(config.effectiveMode(development: true) == .observe)
    config.scope.only = ["owner:test:*"]
    #expect(config.effectiveMode(development: true) == .notify)
    config.mode = .act
    #expect(config.effectiveMode(development: false) == .observe)
}

@Test func timingAndDevAreHonouredOnlyInADevelopmentRun() throws {
    let json = #"{"timing": {"tick_seconds": 1, "fold_seconds": 5, "retry_seconds": 2}, "dev": {"force_memory_state": "critical"}}"#
    let live = try parse(json)
    #expect(live.retrySeconds == Defaults.sendRetrySeconds)
    #expect(live.tickSeconds == Defaults.tickSeconds)
    #expect(live.foldSeconds == Defaults.foldSeconds)
    #expect(live.dev.forceMemoryState == nil)
    let dev = try parse(json, development: true)
    #expect(dev.tickSeconds == 1)
    #expect(dev.retrySeconds == 2)
    #expect(dev.foldSeconds == 5)
    #expect(dev.dev.forceMemoryState == "critical")
}

@Test func wrongTypesAreErrorsAndNestedRulesParse() throws {
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"rules": {"grace_seconds": "ten"}}"#) }
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"scope": {"only": "owner:*"}}"#) }
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"[1, 2]"#) }
    let config = try parse(#"{"rules": {"cpu_runaway": {"cores": 2, "seconds": 20}}, "notify": {"commands": {"test": ["~/bin/stub", "{id}"]}}}"#)
    #expect(config.rules.runawaySeconds == 20)
    #expect(config.notify.commands["test"] == ["/Users/x/bin/stub", "{id}"])
}

@Test func aBadFileKeepsTheLastGoodConfiguration() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-config-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("config.json").path
    try #"{"rules": {"grace_seconds": 30}}"#.write(toFile: path, atomically: true, encoding: .utf8)
    let file = ConfigFile(path: path, development: false, home: "/Users/x")
    #expect(file.config.rules.graceSeconds == 30)
    #expect(file.error == nil)
    try "{ not json".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: path)
    file.reload()
    #expect(file.config.rules.graceSeconds == 30)
    #expect(file.error != nil)
}

@Test func messageFieldsAreCleanedAndCut() {
    #expect(MessageText.clean("node\n--evil\u{1b}[31m", limit: 120) == "node--evil[31m")
    #expect(MessageText.clean(String(repeating: "x", count: 300)).count == 120)
    #expect(MessageText.reason("") == nil)
    #expect(MessageText.reason(String(repeating: "y", count: 501)) == nil)
    #expect(MessageText.reason(" needed \n for the release ") == "needed  for the release")
}

@Test func theNoticeCarriesTheIncidentTheKeyAndTheThreeCommands() {
    let incident = Incident(id: 42, workload: "t3:00000000-0000-4000-8000-000000000001", rule: .orphan, severity: .warn,
                            state: .notified, driver: .agent, opened: 1000, notifiedAt: 1000,
                            evidence: Evidence(window: 600, finding: "The thread has been idle.", numbers: [:]),
                            processes: [EvidenceProcess(id: "x", pid: 5123, name: "node", cpuCores: 1.1, memBytes: 2 << 30,
                                                        writtenBytes: 0, cwd: "/Users/x/work/app")])
    let text = MessageText.notice(MessageText.Context(incident: incident, system: SystemState(), workloadTitle: "t",
                                                      threadLink: nil, now: 1600))
    #expect(text.hasPrefix("[loadmon] This workload's processes are creating excess load on this machine."))
    #expect(text.contains("Incident 42 · rule orphan"))
    #expect(text.contains("loadmonctl workload t3:00000000-0000-4000-8000-000000000001"))
    #expect(text.contains("loadmonctl incident 42"))
    #expect(text.contains("loadmonctl ack 42 --for 30m"))
    #expect(text.contains("loadmonctl escalate 42 --reason"))
    #expect(text.contains("pid 5123  node  1.1 cores  2.0 GiB"))
}
