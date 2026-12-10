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
    #expect(config.rules.clearAfterSeconds == 300)
    #expect(config.t3State == "/Users/x/.t3/userdata")
    #expect(config.senPath == "/Users/x/.local/bin/sen")
    #expect(config.tickSeconds == Defaults.tickSeconds)
}

@Test func aDevelopmentRunHintsSentinelOnlyWhenItsConfigSaysWhere() throws {
    #expect(try parse("{}", development: true).senPath == "")
    #expect(try parse(#"{"sen_path": "~/fake/sen"}"#, development: true).senPath == "/Users/x/fake/sen")
    #expect(try parse(#"{"sen_path": ""}"#).senPath == "")
}

@Test func timingAndDevAreHonouredOnlyInADevelopmentRun() throws {
    let json = #"{"timing": {"tick_seconds": 1, "fold_seconds": 5}, "dev": {"force_memory_state": "critical"}}"#
    let live = try parse(json)
    #expect(live.tickSeconds == Defaults.tickSeconds)
    #expect(live.foldSeconds == Defaults.foldSeconds)
    #expect(live.dev.forceMemoryState == nil)
    let dev = try parse(json, development: true)
    #expect(dev.tickSeconds == 1)
    #expect(dev.foldSeconds == 5)
    #expect(dev.dev.forceMemoryState == "critical")
}

@Test func wrongTypesAreErrorsAndNestedRulesParse() throws {
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"rules": {"clear_after_seconds": "ten"}}"#) }
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"scope": {"only": "owner:*"}}"#) }
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"[1, 2]"#) }
    let config = try parse(#"{"rules": {"cpu_runaway": {"cores": 2, "seconds": 20}}}"#)
    #expect(config.rules.runawaySeconds == 20)
}

@Test func memoryThresholdsParseAndRejectAShareOutsideTheOpenUnitInterval() throws {
    let defaults = try parse("{}")
    #expect(defaults.rules.memoryRAMShare == MemoryRule.ramShare)
    #expect(defaults.rules.memorySwapGrowthGiB == MemoryRule.swapGrowthGiB)
    let set = try parse(#"{"rules": {"memory": {"ram_share": 0.25, "swap_growth_gib": 0}}}"#)
    #expect(set.rules.memoryRAMShare == 0.25)
    #expect(set.rules.memorySwapGrowthGiB == 0)
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"rules": {"memory": {"ram_share": 0}}}"#) }
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"rules": {"memory": {"ram_share": 1.5}}}"#) }
    #expect(try parse(#"{"rules": {"memory": {"ram_share": 1}}}"#).rules.memoryRAMShare == 1)
}

@Test func aBadFileKeepsTheLastGoodConfiguration() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-config-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("config.json").path
    try #"{"rules": {"clear_after_seconds": 30}}"#.write(toFile: path, atomically: true, encoding: .utf8)
    let file = ConfigFile(path: path, development: false, home: "/Users/x")
    #expect(file.config.rules.clearAfterSeconds == 30)
    #expect(file.error == nil)
    try "{ not json".write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(5)], ofItemAtPath: path)
    file.reload()
    #expect(file.config.rules.clearAfterSeconds == 30)
    #expect(file.error != nil)
}

@Test func evidenceFieldsAreCleanedAndCut() {
    #expect(TextSafety.clean("node\n--evil\u{1b}[31m", limit: 120) == "node--evil[31m")
    #expect(TextSafety.clean(String(repeating: "x", count: 300)).count == 120)
}

@Test func aGuestMappingNamesItsRuntime() throws {
    let json = """
    {"guests":[{"id":"8E693657-4E75-46F3-AAD1-245D7F6B797B","runtime":"app:Windows_11","name":"Windows 11","bundle":"~/VMs/Windows 11.app"}]}
    """
    let config = try parse(json)
    #expect(config.guests.count == 1)
    #expect(config.guests[0].id == "8E693657-4E75-46F3-AAD1-245D7F6B797B")
    #expect(config.guests[0].runtime == "app:Windows_11")
    #expect(config.guests[0].name == "Windows 11")
    #expect(config.guests[0].bundle == "/Users/x/VMs/Windows 11.app")
    #expect(try parse("{}").guests.isEmpty)
    #expect(throws: DaemonConfig.ConfigError.self) {
        try parse(#"{"guests":[{"id":"../x","runtime":"app:A","name":"N","bundle":"/A.app"}]}"#)
    }
    #expect(throws: DaemonConfig.ConfigError.self) { try parse(#"{"guests":{"id":"abc"}}"#) }
}

@Test func diskBurstConfigPreservesTheConfiguredThreshold() throws {
    let data = Data(#"{"rules":{"disk_burst":{"seconds":120,"min_gib":7}}}"#.utf8)
    let config = try DaemonConfig.parse(data, development: true, home: "/unused")
    #expect(config.rules.diskBurstSeconds == 120)
    #expect(config.rules.diskBurstMinGiB == 7)
}

@Test func aPeerNamesAnSSHDestinationAndGetsASlug() throws {
    let config = try parse(#"{"peers":[{"name":"Monkey Man","ssh":"marcelo@monkey-man.local"},{"name":"Box 2","ssh":"box2","port":28746}]}"#)
    #expect(config.peers == [
        PeerConfig(name: "Monkey Man", ssh: "marcelo@monkey-man.local"),
        PeerConfig(name: "Box 2", ssh: "box2", remotePort: 28746),
    ])
    #expect(config.peers.map(\.id) == ["monkey-man", "box-2"])
    #expect(try parse("{}").peers.isEmpty)
    // A destination that ssh would read as an option, or that carries anything but a host, is refused.
    for bad in [#"{"peers":[{"name":"x","ssh":"-oProxyCommand=sh"}]}"#,
                #"{"peers":[{"name":"x","ssh":"host;rm"}]}"#,
                #"{"peers":[{"name":"x","ssh":"a b"}]}"#,
                #"{"peers":[{"name":"x","ssh":""}]}"#,
                #"{"peers":[{"name":"","ssh":"h"}]}"#,
                #"{"peers":[{"name":"A b","ssh":"h"},{"name":"a-B","ssh":"i"}]}"#,
                #"{"peers":[{"name":"x","ssh":"h","port":0}]}"#,
                #"{"peers":[{"name":"x","ssh":"h","port":1.5}]}"#,
                #"{"peers":{"name":"x"}}"#] {
        #expect(throws: DaemonConfig.ConfigError.self) { try parse(bad) }
    }
}

@Test func aPeerForwardStaysOnLoopbackOnBothEnds() {
    let args = PeerTunnels.arguments(peer: PeerConfig(name: "Monkey Man", ssh: "monkey-man.local"), localPort: 40001)
    #expect(args.contains("BatchMode=yes"))
    #expect(args.contains("ExitOnForwardFailure=yes"))
    let forward = args[args.firstIndex(of: "-L")! + 1]
    #expect(forward == "127.0.0.1:40001:127.0.0.1:18746")
    // The destination comes after `--`, so it can never be read as an option.
    #expect(Array(args.suffix(2)) == ["--", "monkey-man.local"])
    #expect(PeerConfig.slug("  Monkey   Man! ") == "monkey-man")
    #expect(PeerTunnels.lastLine(Data("Warning: x\nssh: connect to host h port 22: Connection refused\n\n".utf8))
        == "ssh: connect to host h port 22: Connection refused")
}

@Test func peerStatesAreListedWithTheirLocalPort() throws {
    let state = PeerState(peer: PeerConfig(name: "Monkey Man", ssh: "monkey-man.local"), localPort: 40001,
                          state: "down", error: "ssh: Could not resolve hostname", retryAt: 100)
    let object = state.json()
    #expect(object["id"] as? String == "monkey-man")
    #expect(object["local_port"] as? Int == 40001)
    #expect(object["remote_port"] as? Int == 18746)
    #expect(object["state"] as? String == "down")
    #expect(object["error"] as? String == "ssh: Could not resolve hostname")
}
