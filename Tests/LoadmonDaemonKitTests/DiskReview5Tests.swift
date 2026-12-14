// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// The fifth review, of 51b0763 (🎯T76): every case it reproduced, through the daemon's sampler,
// database and API. They use only `ReviewSampler`, so the same file runs against 0.14.0 and
// f7137b2 with a copy of that class that carries no clocks.

/// 200 GiB an hour from 300 GiB, by offset.
private func filling(_ offset: UInt64) -> Double { 300 - Double(offset) / 3600 * 200 }

@Test func review5RepeatedShortStallsDoNotHideAFill() throws {
    // Finding 1. A steady 200 GiB/h fill, ten minutes sampled normally, three 209 s stalls five
    // seconds apart, then normal sampling: 51b0763 was `ok` with no rate at 30 m 42 s and at
    // 35 m 42 s.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(600, free: filling)
    for _ in 0..<3 {
        sampler.stall(209)
        sampler.tick(filling(sampler.offset + 5))
    }
    sampler.run(1842 - sampler.offset, free: filling)
    #expect(sampler.state() == "critical", "at 30 m 42 s, \(sampler.rate()) GiB/h")
    sampler.run(300, free: filling)
    #expect(sampler.state() == "critical", "at 35 m 42 s")
    #expect(abs(sampler.rate() - 200) < 2)
}

@Test func review5StallsWithoutEndDoNotHideAFill() throws {
    // The same stalls repeated for good: still `ok` after 42 m 48 s.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(600, free: filling)
    while sampler.offset < 2568 {
        sampler.stall(209)
        sampler.tick(filling(sampler.offset + 5))
    }
    #expect(sampler.state() == "critical", "after 42 m 48 s of a fill sampled every 214 s")
}

@Test func review5RepeatedShortProbeOutagesDoNotHideAFill() throws {
    // Finding 1 again: three probe outages, some minutes between successful readings. (The
    // review's were 210 s apart; 51b0763 happens to pass that spacing here and fails this one.)
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(600, free: filling)
    for _ in 0..<3 {
        sampler.run(250, free: { _ in nil })
        sampler.tick(filling(sampler.offset + 5))
    }
    sampler.run(1842 - sampler.offset, free: filling)
    #expect(sampler.state() == "critical", "\(sampler.rate()) GiB/h")
}

@Test func review5ADropAcrossAShortSleepIsNotABurst() throws {
    // Finding 2. A flat 300 GiB disk, 85 s asleep inside a 90 s gap, then 265 GiB flat: 51b0763
    // was critical by the burst rule, still 160 s after waking.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(1800, free: { _ in 300 })
    sampler.sleep(85)
    for _ in 0..<60 {
        sampler.tick(265)
        #expect(sampler.state() == "ok", "\(sampler.offset - 1885) s after waking")
    }
}

@Test func review5ADropAcrossAShortSleepIsNotARate() throws {
    // Finding 2. Twenty minutes at 200 GiB/h, the same sleep with 5 GiB gone across it, then
    // 115 flat seconds: 51b0763 published 87.8 GiB/h, critical.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(1800, free: { _ in 300 })
    sampler.run(1200, free: { 300 - Double($0 - 1800) / 3600 * 200 })
    #expect(sampler.state() == "critical")
    let before = 300 - 1200.0 / 3600 * 200
    sampler.sleep(85)
    for _ in 0..<60 {
        sampler.tick(before - 5)
        #expect(sampler.state() != "critical" && sampler.rate() <= 0, "\(sampler.offset - 3085) s after waking: \(sampler.rate()) GiB/h")
    }
}

@Test func review5AMeasuredZeroSurvivesARestart() throws {
    // Finding 3. A reading of zero bytes free was stored, and the restarted daemon said `ok`,
    // fresh, 92 GiB free, from the reading before it.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(300, free: { _ in 92 })
    sampler.tick(0)
    #expect(sampler.state() == "critical")
    try sampler.restart(down: 10)
    #expect(sampler.state() == "critical")
    #expect(sampler.freeGiB() == 0)
}

@Test func review5ARestartKeepsAFillSeenThroughAStall() throws {
    // Finding 4. A fill with one 209 s stall was critical at 1,204 s; restarted on its database
    // the daemon said `ok`, fresh, no rate.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(600, free: filling)
    sampler.stall(209)
    sampler.run(1210 - sampler.offset, free: filling)
    #expect(sampler.state() == "critical")
    try sampler.restart(down: 10)
    sampler.run(20, free: filling)
    #expect(sampler.state() == "critical", "after the restart: \(sampler.rate()) GiB/h")
}

@Test func review5AnOutageUnderASuccessorDaemonResurrectsNothing() throws {
    // Finding 4. After a critical fill a second daemon saw ten minutes of failed probes and
    // stored none of them, having no reading of its own to carry; a third took the outage for
    // unwatched time and brought the old rate (198 GiB/h) back after two minutes of new writing.
    // The disk did not fall during the outage: those are ten flat minutes, so nothing is called
    // on two minutes of new writing, and no rate is more than the disk fell over the outage and
    // what came either side of it (about 70 GiB/h over sixteen minutes).
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(1500, free: filling)
    #expect(sampler.state() == "critical")
    let stopped = filling(1500)
    try sampler.restart(down: 10)
    sampler.run(600, free: { _ in nil })
    #expect(sampler.disk()["probe"] as? String == "stale")
    try sampler.restart(down: 10)
    let resumed = sampler.offset
    for _ in 0..<36 {
        sampler.tick(stopped - Double(sampler.offset + 5 - resumed) / 3600 * 200)
        let since = sampler.offset - resumed
        #expect(sampler.rate() <= 75, "\(since) s after the outage: \(sampler.rate()) GiB/h")
        if since <= 150 { #expect(sampler.state() != "critical", "\(since) s after the outage") }
    }
}

@Test func review5AShortOutageBesideARestartDoesNotHideAFill() throws {
    // Finding 4. A 125 s outage right beside a longer restart, in a fill that never stopped:
    // 51b0763 said nothing for another fifteen minutes.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(1500, free: filling)
    #expect(sampler.state() == "critical")
    sampler.run(125, free: { _ in nil })
    try sampler.restart(down: 150)
    sampler.run(180, free: filling)
    #expect(sampler.state() == "critical", "three minutes after the restart: \(sampler.rate()) GiB/h")
}

@Test func review5AStaleProbeDoesNotRunDownTheHold() throws {
    // Finding 5. A critical fill stops; ten flat minutes; thirty minutes of failed probes. The
    // hold stood through the outage and the first good reading released it.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(1500, free: filling)
    let stopped = filling(1500)
    sampler.run(600, free: { _ in stopped })
    #expect(sampler.state() == "low")
    sampler.run(1800, free: { _ in nil })
    #expect(sampler.state() == "low")
    sampler.run(900, free: { _ in stopped })
    #expect(sampler.state() == "low", "fifteen fresh minutes after the outage, twenty-five of thirty in all")
    sampler.run(600, free: { _ in stopped })
    #expect(sampler.state() == "ok")
}

@Test func review5ARestartDoesNotReleaseTheHold() throws {
    // Finding 5. A restart after ten flat minutes turned the held `low` straight to `ok`.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(1500, free: filling)
    let stopped = filling(1500)
    sampler.run(600, free: { _ in stopped })
    #expect(sampler.state() == "low")
    try sampler.restart(down: 10)
    sampler.run(60, free: { _ in stopped })
    #expect(sampler.state() == "low", "a minute after the restart")
    sampler.run(840, free: { _ in stopped })
    #expect(sampler.state() == "low", "twenty-five minutes of the thirty")
    sampler.run(600, free: { _ in stopped })
    #expect(sampler.state() == "ok")
}

@Test func review5AFastFillInLumpsIsCalled() throws {
    // 20 GiB written every six minutes from 240 GiB, 200 GiB an hour on average: 51b0763
    // published zero throughout and left it to the floors, twelve minutes before the disk was
    // full. Each write is under the burst rule's 30 GiB.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(1800, free: { _ in 240 })
    let began = sampler.offset
    func lumpy(_ offset: UInt64) -> Double { 240 - Double((offset - began) / 360 + 1) * 20 }
    sampler.run(1800, free: lumpy)
    // Thirty minutes in: five writes, 140 GiB left, forty-two minutes to go.
    #expect(sampler.state() == "critical", "\(sampler.freeGiB()) GiB free, \(sampler.rate()) GiB/h")
    #expect(sampler.rate() >= 100)
    // And it stays called between the writes.
    for _ in 0..<72 {
        sampler.tick(lumpy(sampler.offset + 5))
        #expect(sampler.state() == "critical", "at +\(sampler.offset - began) s")
    }
}
