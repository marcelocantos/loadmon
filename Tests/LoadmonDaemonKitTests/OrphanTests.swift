// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private func rules(floorCores: Double = 0.1, floorGiB: Double = 0.05, persist: Double = 3600,
                   minCores: Double = 2, minGiB: Double = 2) -> RuleConfig {
    var rules = RuleConfig()
    rules.orphanMinCores = minCores
    rules.orphanMinGiB = minGiB
    rules.orphanFloorCores = floorCores
    rules.orphanFloorGiB = floorGiB
    rules.orphanPersistSeconds = persist
    rules.orphanIdleSeconds = 600
    return rules
}

@Test func theDefaultOrphanLineIsUnchangedUntilAFloorIsSet() throws {
    let config = try DaemonConfig.parse(Data(#"{"rules": {"orphan": {"min_cores": 2}}}"#.utf8),
                                        development: false, home: "/Users/x")
    #expect(config.rules.orphanMinCores == 2)
    #expect(config.rules.orphanFloorCores == 2)
    #expect(config.rules.orphanPersistSeconds == 0)
    let named = try DaemonConfig.parse(Data(#"""
    {"rules": {"orphan": {"min_cores": 2, "min_gib": 2, "floor_cores": 0.1, "floor_gib": 0.05, "persist_seconds": 3600}}}
    """#.utf8), development: false, home: "/Users/x")
    #expect(named.rules.orphanFloorCores == 0.1)
    #expect(named.rules.orphanPersistSeconds == 3600)
}

@Test func smallOrphansFromTheFifteenthDoNotFireUnlessTheyStay() {
    let band = rules()
    let mib = 1024.0 * 1024.0
    // #44 to #47: 0.3 to 0.9 cores, under 400 MiB, gone within 6 to 50 minutes.
    for cores in [0.3, 0.9] {
        let early = OrphanRule.judge(cores: cores, memBytes: 300 * mib, idleSeconds: 50 * 60, rules: band)
        #expect(early.fire == false)
        #expect(early.loaded == true)
        let stayed = OrphanRule.judge(cores: cores, memBytes: 300 * mib, idleSeconds: 3600, rules: band)
        #expect(stayed.fire == true)
    }
    let large = OrphanRule.judge(cores: 2.5, memBytes: 100 * mib, idleSeconds: 600, rules: band)
    #expect(large.fire == true)
    let tiny = OrphanRule.judge(cores: 0.05, memBytes: 20 * mib, idleSeconds: 7200, rules: band)
    #expect(tiny.fire == false)
    #expect(tiny.loaded == false)

    // No new keys: 0.5 cores still fires once the driver has been idle for idle_seconds.
    var defaults = RuleConfig()
    let asBefore = OrphanRule.judge(cores: 0.5, memBytes: 100 * mib, idleSeconds: 700, rules: defaults)
    #expect(asBefore.fire == true)
    defaults.orphanPersistSeconds = 3600
    let stillImmediate = OrphanRule.judge(cores: 0.5, memBytes: 100 * mib, idleSeconds: 700, rules: defaults)
    #expect(stillImmediate.fire == true)
}
