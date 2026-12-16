// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// When an orphan is load worth polling, and when it is raised (🎯T92).
/// `idleSeconds` comes from `DurationClock`, so sampled time is a one-line change there.
enum OrphanRule {
    static let gib = 1024.0 * 1024.0 * 1024.0

    struct Verdict: Equatable {
        /// Above the floor or the immediate line: the driver is worth polling, and an open
        /// incident does not clear.
        var loaded: Bool
        /// The finding is raised now.
        var fire: Bool
    }

    static func judge(cores: Double, memBytes: Double, idleSeconds: Double, rules: RuleConfig) -> Verdict {
        let immediate = cores >= rules.orphanMinCores || memBytes >= rules.orphanMinGiB * gib
        let aboveFloor = cores >= rules.orphanFloorCores || memBytes >= rules.orphanFloorGiB * gib
        let fire: Bool
        if immediate {
            fire = idleSeconds >= rules.orphanIdleSeconds
        } else if aboveFloor, rules.orphanPersistSeconds > 0 {
            fire = idleSeconds >= rules.orphanPersistSeconds
        } else {
            fire = false
        }
        return Verdict(loaded: immediate || aboveFloor, fire: fire)
    }
}
