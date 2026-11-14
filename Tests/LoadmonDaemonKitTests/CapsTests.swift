// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let t0 = 1_800_000_000.0

private func caps(perDay: Int = 6, perHour: Int = 20, ownerPerHour: Int = 10) -> MessageCaps {
    var config = NotifyConfig()
    config.perWorkloadPerDay = perDay
    config.perHour = perHour
    config.ownerInfoPerHour = ownerPerHour
    return MessageCaps(config)
}

@Test func aWorkloadGetsAtMostSixDriverMessagesADay() {
    var c = caps()
    for i in 0..<6 {
        #expect(c.admit(i.isMultiple(of: 2) ? .notice : .reminder, workload: "t3:a", now: t0 + Double(i) * 600).decision == .send)
    }
    #expect(c.admit(.notice, workload: "t3:a", now: t0 + 4000).decision == .capped("per_workload_per_day"))
    // Another workload is not affected.
    #expect(c.admit(.notice, workload: "t3:b", now: t0 + 4000).decision == .send)
    // A day after the first, one slot is free again.
    #expect(c.admit(.notice, workload: "t3:a", now: t0 + MessageCaps.daySeconds).decision == .send)
    #expect(c.admit(.notice, workload: "t3:a", now: t0 + MessageCaps.daySeconds + 1).decision == .capped("per_workload_per_day"))
}

@Test func theTwentyFirstDriverMessageInAnHourPausesThemForAnHourAndTellsTheOwnerOnce() {
    var c = caps()
    for i in 0..<20 {
        #expect(c.admit(.notice, workload: "t3:\(i)", now: t0 + Double(i)).decision == .send)
    }
    let trip = c.admit(.notice, workload: "t3:20", now: t0 + 30)
    #expect(trip.decision == .capped("per_hour"))
    #expect(trip.tripped)
    #expect(c.pausedUntil == t0 + 30 + MessageCaps.hourSeconds)
    // Paused: capped, and the owner is not told again.
    let again = c.admit(.reminder, workload: "t3:21", now: t0 + 1000)
    #expect(again.decision == .capped("per_hour"))
    #expect(!again.tripped)
    // Owner messages and problems are not paused.
    #expect(c.admit(.info, workload: "t3:21", now: t0 + 1000).decision == .send)
    #expect(c.admit(.problem, workload: "t3:21", now: t0 + 1000).decision == .send)
    // After the hour, driver messages flow again.
    #expect(c.admit(.notice, workload: "t3:22", now: t0 + 30 + MessageCaps.hourSeconds).decision == .send)
}

@Test func ownerInfoAndOkShareTenAnHourAndProblemsAreNeverCapped() {
    var c = caps()
    for i in 0..<10 {
        #expect(c.admit(i.isMultiple(of: 2) ? .info : .ok, workload: nil, now: t0 + Double(i)).decision == .send)
    }
    #expect(c.admit(.ok, workload: nil, now: t0 + 20).decision == .capped("owner_info_per_hour"))
    for i in 0..<50 { #expect(c.admit(.problem, workload: nil, now: t0 + 20 + Double(i)).decision == .send) }
    #expect(c.admit(.info, workload: nil, now: t0 + MessageCaps.hourSeconds).decision == .send)
}

@Test func aCappedMessageDoesNotCountAgainstTheOverallCap() {
    var c = caps(perDay: 1, perHour: 2)
    #expect(c.admit(.notice, workload: "t3:a", now: t0).decision == .send)
    for i in 1...5 { #expect(c.admit(.reminder, workload: "t3:a", now: t0 + Double(i)).decision == .capped("per_workload_per_day")) }
    #expect(c.admit(.notice, workload: "t3:b", now: t0 + 10).decision == .send)
    #expect(c.admit(.notice, workload: "t3:c", now: t0 + 11).tripped)
}
