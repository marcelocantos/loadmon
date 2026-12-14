// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// What the daemon publishes, against what 0.14.0 would publish of the same history (🎯T76, the
// seventh review). The bar's second clause is "never a level 0.14.0 would not raise", and three
// things broke it without touching the forecast: a hold that was published, history trimmed by
// watched time (so a dead probe's last reading was a floor for ever, and one hot sample after a
// long sleep counted as five minutes of CPU), and a restart that seeded more than 0.14.0 did.
// `ReviewSampler` keeps the samples 0.14.0's detector would hold, tick for tick, and every
// tick here is held to its verdict: the disk's level, rate and free space, the CPU's state and
// memory's. Nothing is allowed for a hold, a stale probe or a restart.

private let hour: UInt64 = 3600

/// One at a time. Each history starts and stops daemons, some many times, and a test elsewhere
/// that launches a process at the moment a descriptor closes fails with "Bad file descriptor"
/// (`Process` lists the open descriptors, then closes each in the child). Two dozen of these at
/// once made that common.
@Suite(.serialized) struct DiskPublishedTests {
    // MARK: Finding 1: the level published is not held

    @Test func aClearedLevelIsPublishedClearAsTheReleaseDid() throws {
        // A critical fill that stops. 0.14.0 published `critical`, then `low`, then `ok` as its
        // forecast gave them; the build published thirty more minutes of `low`, its fold's hold.
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(1810) { 400 - Double($0) / 3600 * 200 }
        #expect(sampler.state() == "critical")
        let free = 400 - 1810.0 / 3600 * 200
        sampler.watch(hour) { _ in free }
        #expect(sampler.differs == 0, "\(sampler.differing)")
        #expect(sampler.state() == "ok")
    }

    @Test func aBurstAcrossAShortSleepClearsWhenTheReleasesDoes() throws {
        // E2: 35 GiB gone across 85 s asleep. 0.14.0 calls it a burst, `critical` for three and a
        // half minutes (🎯T82), and then `ok`. The build added half an hour of `low`.
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(1800) { _ in 300 }
        sampler.silent(85)
        sampler.watch(2400) { _ in 265 }
        #expect(sampler.differs == 0, "\(sampler.differing)")
        #expect(sampler.state() == "ok")
    }

    // MARK: Finding 2: a dead probe's last reading expires as the release's did

    @Test(arguments: [20.0, 55.0]) func aDeadProbesLastReadingExpiresAsTheReleasesDid(free: Double) throws {
        // Under a floor, then the probe stops answering for three hours while sampling goes on.
        // 0.14.0 kept the level while it held the reading, two hours and two minutes, and then had
        // nothing to judge. The build kept the reading, and the level, for ever.
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(300) { _ in free }
        #expect(sampler.state() == (free < 25 ? "critical" : "low"))
        sampler.watch(3 * hour) { _ in nil }
        #expect(sampler.differs == 0, "\(sampler.differing)")
        // No level, and the marker says why there is nothing behind it.
        #expect(sampler.state() == "stale")
        #expect(sampler.disk()["probe"] as? String == "stale")
        // Readings return: the floor is seen again at once.
        sampler.watch(300) { _ in free }
        #expect(sampler.differs == 0, "\(sampler.differing)")
        #expect(sampler.state() == (free < 25 ? "critical" : "low"))
    }

    @Test func aRestartWithTheProbeDeadSaysWhatTheReleaseWould() throws {
        // C3 and C4: the daemon starts with the probe dead. What it says of the disk is what the
        // rows of the last two hours say, as 0.14.0 seeded them: nothing once they are older.
        for (down, outage): (UInt64, UInt64) in [(30, 3 * hour), (3 * hour, 600), (600, 3 * hour)] {
            let sampler = try ReviewSampler()
            defer { sampler.close() }
            // `low` by the floor, then space returns: the fold holds `low`.
            sampler.watch(300) { _ in 55 }
            sampler.watch(600) { _ in 70 }
            try sampler.restart(down: down)
            sampler.check()
            sampler.watch(outage) { _ in nil }
            sampler.watch(600) { _ in 70 }
            #expect(sampler.differs == 0, "down \(down) s, probe dead \(outage) s: \(sampler.differing)")
        }
        // Under the floor when it stopped, and down for longer than the rows count.
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(600) { _ in 20 }
        try sampler.restart(down: 3 * hour)
        sampler.check()
        sampler.watch(900) { _ in nil }
        #expect(sampler.differs == 0, "\(sampler.differing)")
        #expect(sampler.state() == "stale")
    }

    @Test func aHoldTheFoldsKeepIsNotPublishedAfterARestart() throws {
        // The fold's hold is worked out again from the stored rows after a restart; it is not what
        // readers are told.
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(1810) { 400 - Double($0) / 3600 * 200 }
        let free = 400 - 1810.0 / 3600 * 200
        sampler.watch(1500) { _ in free }
        try sampler.restart(down: 20)
        sampler.check()
        sampler.watch(1800) { _ in free }
        #expect(sampler.differs == 0, "\(sampler.differing)")
    }

    // MARK: Finding 3: a window of CPU or memory is covered when the release's was

    @Test func oneHotSampleAfterALongSleepIsNotFiveMinutesOfCPU() throws {
        // W1: a cool quarter hour, more than two hours asleep, then a hot CPU. 0.14.0 dropped the
        // samples from before the sleep at the first one after it, and said `busy` when five
        // minutes of hot ones had come. The build kept them, and said `busy` on the first.
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(900) { _ in 300 }
        sampler.silent(3 * hour)
        sampler.cpu = 97
        sampler.watch(135) { _ in 300 }
        #expect((sampler.pressure()["cpu"] as? [String: Any])?["state"] as? String == "ok")
        sampler.watch(465) { _ in 300 }
        #expect((sampler.pressure()["cpu"] as? [String: Any])?["state"] as? String == "busy")
        #expect(sampler.differs == 0, "\(sampler.differing)")
    }

    @Test func aRestartCoversAWindowOnlyWithTheRowsTheReleaseSeeded() throws {
        // W4: a cool quarter hour, the daemon down for three hours, then a hot CPU. 0.14.0 seeded
        // nothing that old. Down for ten minutes it seeded the cool rows, and one hot sample after
        // them was `busy` to it: that is the release's, and stays (W2, W3: a sleep under two hours
        // does the same).
        for down: UInt64 in [3 * hour, 600] {
            let sampler = try ReviewSampler()
            defer { sampler.close() }
            sampler.watch(900) { _ in 300 }
            try sampler.restart(down: down)
            sampler.cpu = 97
            sampler.watch(600) { _ in 300 }
            #expect(sampler.differs == 0, "down \(down) s: \(sampler.differing)")
        }
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(900) { _ in 300 }
        sampler.silent(hour)
        sampler.cpu = 97
        sampler.watch(600) { _ in 300 }
        #expect(sampler.differs == 0, "an hour asleep: \(sampler.differing)")
    }

    @Test func aRestartAfterAProbeOutageSeesTheRowsTheReleaseStored() throws {
        // 0.14.0 stored no row for a sample whose probe failed, so after a restart an outage is a
        // hole in its history: in the disk's, and in the CPU's and memory's.
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.watch(1500) { 400 - Double($0) / 3600 * 200 }
        sampler.cpu = 97
        sampler.watch(600) { _ in nil }
        try sampler.restart(down: 15)
        sampler.check()
        sampler.watch(240) { _ in nil }
        sampler.watch(900) { 400 - Double($0) / 3600 * 200 }
        #expect(sampler.differs == 0, "\(sampler.differing)")
    }

    // MARK: Any history

    /// A history through the daemon's sampler, database and API: quiet stretches, fills, cliffs,
    /// space given back, a probe that fails for minutes or hours, sleeps of seconds to hours,
    /// restarts after seconds to hours, a hot CPU. What the daemon publishes is what 0.14.0
    /// would, at every tick of the two minutes after each change and each minute after that
    /// (the named cases above check every tick). Free space stays above zero: a reading of zero is kept across a restart,
    /// where 0.14.0 lost it (the fifth review, and the Overseer's ruling on the seventh).
    @Test(arguments: 0..<UInt64(24)) func whatTheDaemonPublishesIsWhatTheReleaseWould(seed: UInt64) throws {
        var random = Random(state: seed &* 0x2545_F491_4F6C_DD1D &+ 7)
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        var free = [700.0, 300, 150, 64, 28][Int(random.between(0, 5))]
        var steps: [String] = []
        func run(_ seconds: UInt64, pace: Double = 0, probe: Bool = true) {
            sampler.watch(seconds, sparse: true) { _ in
                free = max(1, free - pace * 5 / 3600)
                return probe ? free : nil
            }
        }
        run(UInt64(random.ticks(60, 2400)))
        for _ in 0..<Int(random.between(6, 13)) {
            let pace = random.chance(0.6) ? random.between(15, 400) : 0
            switch Int(random.between(0, 10)) {
            case 0, 1:
                let seconds = UInt64(random.ticks(60, 3000))
                steps.append("run \(seconds) s at \(Int(pace))")
                run(seconds, pace: pace)
            case 2:
                let seconds = UInt64(random.chance(0.3) ? random.ticks(2 * 3600, 3 * 3600) : random.ticks(30, 1200))
                steps.append("probe dead \(seconds) s at \(Int(pace))")
                run(seconds, pace: pace, probe: false)
            case 3:
                let seconds = UInt64(random.chance(0.3) ? random.seconds(3600, 4 * 3600) : random.seconds(20, 900))
                let written = random.chance(0.4) ? random.between(1, 40) : 0
                steps.append("asleep \(seconds) s, \(Int(written)) GiB written")
                free = max(1, free - written)
                sampler.silent(seconds)
            case 4:
                let down = UInt64(random.chance(0.3) ? random.seconds(3600, 3 * 3600) : random.seconds(0, 600))
                steps.append("restart, down \(down) s")
                try sampler.restart(down: down)
                sampler.check()
            case 5:
                let written = random.between(3, 45)
                steps.append("\(Int(written)) GiB at once")
                free = max(1, free - written)
                run(UInt64(random.ticks(60, 600)))
            case 6:
                sampler.cpu = sampler.cpu > 50 ? random.between(2, 40) : random.between(86, 100)
                let seconds = UInt64(random.ticks(30, 900))
                steps.append("cpu \(Int(sampler.cpu)) for \(seconds) s")
                run(seconds, pace: pace)
            case 7:
                let back = random.between(5, 200)
                steps.append("\(Int(back)) GiB given back")
                free += back
                run(UInt64(random.ticks(60, 2400)))
            case 8:
                // Nothing arrives, and a reader asks: the sampler stalled.
                let later = UInt64(random.seconds(10, 1800))
                steps.append("asked \(later) s after the last tick")
                sampler.check(later: later)
            default:
                let seconds = UInt64(random.ticks(900, 5400))
                steps.append("run \(seconds) s at \(Int(pace))")
                run(seconds, pace: pace)
            }
        }
        #expect(sampler.differs == 0, "seed \(seed): \(sampler.differing) [\(steps.joined(separator: "; "))]")
        #expect(sampler.checked > 60)
    }
}
