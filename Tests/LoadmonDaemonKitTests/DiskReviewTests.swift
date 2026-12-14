// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// Every case the six reviews of the 0.14 fast-follow raised (🎯T76). The forecast's verdicts
// are held to what 0.14.0 says of the same history, minute by minute (`DiskComparison`,
// `ReviewSampler.difference`): the bar is "never worse than the release", and several of these
// cases are ones 0.14.0 gets wrong too. What the build adds around the forecast (the probe's age,
// the hold, what survives a restart) is held to what it should be.

// MARK: The histories of reviews one to five, against the release

@Test func everyReviewedHistoryComesOutAsTheReleaseDoes() {
    var cases: [DiskStory] = []
    func add(_ name: String, free: Double, _ build: (inout DiskStory) -> Void) {
        var story = DiskStory(name, free: free)
        build(&story)
        cases.append(story)
    }

    // Review 1 (1982402).
    add("1: an hour's burst from a cold start", free: 400) { $0.watch(3600, pace: 25); $0.watch(3600) }
    add("1: a critical fill from a cold start", free: 300) { $0.watch(3600, pace: 200) }
    // Review 2 (e6daf13).
    add("2: 25 GiB in two minutes, then flat", free: 100) { $0.watch(120, pace: 750); $0.watch(1800) }
    add("2: a 20 GiB cliff after a quiet quarter hour", free: 100) { $0.watch(900); $0.watch(300, pace: 240); $0.watch(1800) }
    add("2: a 1,400 GiB/h cliff after a quiet quarter hour", free: 400) { $0.watch(900); $0.watch(300, pace: 1400); $0.watch(600) }
    add("2: a critical fill after an hour asleep", free: 300) { $0.watch(7200); $0.silent(3600); $0.watch(3600, pace: 200) }
    add("2: the readings stop", free: 300) { $0.watch(1800, pace: 200); $0.watch(1200, probe: false); $0.watch(600) }
    // Review 3 (39721ae).
    for free: Double in [500, 700] {
        add("3 and 4: a long fill from \(Int(free)) GiB, then flat", free: free) { $0.watch(1500); $0.watch(7200, pace: 130); $0.watch(1800) }
        add("3 and 4: a long fill from \(Int(free)) GiB, then 60 GiB/h", free: free) {
            $0.watch(1500); $0.watch(7200, pace: 130); $0.watch(1800, pace: 60)
        }
    }
    add("3: 755 s of fill from a cold start, then flat", free: 300) { $0.watch(755, pace: 200); $0.watch(1800) }
    add("3: 750 s of fill after waking", free: 300) { $0.watch(7200); $0.silent(3600); $0.watch(750, pace: 200); $0.watch(1800) }
    add("3: one reading after a ten-minute outage", free: 300) {
        $0.watch(1200, pace: 200); $0.watch(600); $0.watch(600, probe: false); $0.watch(1800)
    }
    add("3: a quiet slice in a fill", free: 300) { $0.watch(600); $0.watch(600, pace: 200); $0.watch(300); $0.watch(3600, pace: 200) }
    // Review 4 (f7137b2).
    for free: Double in [165, 300, 500] {
        add("4: a quiet hour, then 14 minutes at 200 GiB/h from \(Int(free)) GiB", free: free) {
            $0.watch(3600); $0.watch(840, pace: 200); $0.watch(1800)
        }
    }
    add("4: 300 GiB/h with the probe out for 125 s", free: 165) {
        $0.watch(1800); $0.watch(420, pace: 300); $0.watch(125, pace: 300, probe: false); $0.watch(1200, pace: 300)
    }
    add("4: 300 GiB/h with no samples for 125 s", free: 165) {
        $0.watch(1800); $0.watch(420, pace: 300); $0.write(300 * 125 / 3600); $0.silent(125); $0.watch(1200, pace: 300)
    }
    add("4: 35 GiB gone across three hours asleep", free: 300) { $0.watch(1800); $0.write(35); $0.silent(3 * 3600); $0.watch(900) }
    // Review 5 (51b0763).
    add("5: a fill sampled every 214 s", free: 300) {
        $0.watch(600, pace: 200)
        for _ in 0..<9 { $0.write(200 * 209 / 3600); $0.silent(209); $0.watch(5, pace: 200) }
        $0.watch(900, pace: 200)
    }
    add("5: a fill through three short probe outages", free: 300) {
        $0.watch(600, pace: 200)
        for _ in 0..<3 { $0.watch(250, pace: 200, probe: false); $0.watch(5, pace: 200) }
        $0.watch(1200, pace: 200)
    }
    add("5: 35 GiB gone across 85 s asleep", free: 300) { $0.watch(1800); $0.write(35); $0.silent(85); $0.watch(900) }
    add("5: 5 GiB gone across 85 s asleep after a fill", free: 300) {
        $0.watch(1800); $0.watch(1200, pace: 200); $0.write(5); $0.silent(85); $0.watch(900)
    }
    add("5: a ten-minute outage in which nothing fell, then writing again", free: 300) {
        $0.watch(1500, pace: 200); $0.watch(600, probe: false); $0.watch(600, pace: 200)
    }
    add("5: 20 GiB every six minutes", free: 240) {
        $0.watch(1800)
        while !$0.full { $0.write(20); $0.watch(360) }
    }

    for story in cases {
        let comparison = DiskComparison(story)
        #expect(comparison.disagreements == 0,
                "\(story.name): \(comparison.disagreements) minutes differ from 0.14.0, first \(comparison.differences.joined(separator: "; "))")
    }
}

// MARK: Through the daemon's sampler, its database and its API

/// Plays a story to the daemon, tick for tick, and returns how its API differed from 0.14.0.
private func play(_ story: DiskStory, on sampler: ReviewSampler) -> [String] {
    var differences: [String] = []
    let start = story.samples[0].ts
    for sample in story.samples.dropFirst() {
        let offset = UInt64(sample.ts - start)
        if offset > sampler.offset + ReviewSampler.tick { sampler.silent(offset - sampler.offset - ReviewSampler.tick) }
        sampler.tick(sample.measured ? sample.freeGiB : nil)
        if offset % 60 == 0, let difference = sampler.difference(), differences.count < 3 { differences.append(difference) }
    }
    return differences
}

/// The sixth review's table, through the daemon itself: what `/v1/pressure` publishes is what
/// 0.14.0 would, at every minute with a fresh reading.
@Test func theSixthReviewsCasesAgreeWithTheReleaseThroughTheDaemon() throws {
    var cases: [DiskStory] = []
    var story = DiskStory("28 GiB every 17 min from 140 GiB", free: 140)
    for _ in 0..<5 { story.watch(17 * 60); story.write(28) }
    story.watch(300)
    cases.append(story)
    story = DiskStory("20 GiB every 9 min from 240 GiB", free: 240)
    for _ in 0..<12 { story.watch(9 * 60); story.write(20) }
    story.watch(300)
    cases.append(story)
    story = DiskStory("20 GiB at min 3, 10 and 17, then flat", free: 240)
    story.watch(180)
    for _ in 0..<3 { story.write(20); story.watch(420) }
    story.watch(3600)
    cases.append(story)
    story = DiskStory("10 quiet, 10 at 200 GiB/h, 5 quiet, then filling", free: 300)
    story.watch(600); story.watch(600, pace: 200); story.watch(300); story.watch(3600, pace: 200)
    cases.append(story)
    story = DiskStory("20 GiB/h from 300 GiB, cold", free: 300)
    story.watch(3 * 3600, pace: 20)
    cases.append(story)
    story = DiskStory("20 min at 200 GiB/h, then given back", free: 300)
    story.watch(1200, pace: 200); story.watch(300, pace: -800); story.watch(3600)
    cases.append(story)
    story = DiskStory("a fill stops, 85 s asleep, the probe fails on waking", free: 300)
    story.watch(1200, pace: 200); story.silent(85); story.watch(600, probe: false); story.watch(1800)
    cases.append(story)
    story = DiskStory("200 GiB/h through a 14-min probe outage", free: 500)
    story.watch(2400, pace: 200); story.watch(840, pace: 200, probe: false); story.watch(3600, pace: 200)
    cases.append(story)

    for story in cases {
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        let differences = play(story, on: sampler)
        #expect(differences.isEmpty, "\(story.name): \(differences.joined(separator: "; "))")
    }
}

/// A fill 0.14.0 calls critical: 200 GiB an hour from 400 GiB, from a cold start, for the half
/// hour its hour's line needs. Returns the free space it ends at.
private func criticalFill(_ sampler: ReviewSampler) -> Double {
    sampler.run(1810) { 400 - Double($0) / 3600 * 200 }
    return 400 - 1810.0 / 3600 * 200
}

/// Flat readings until 0.14.0's forecast is clear, which is when the hold begins to count.
private func untilClear(_ sampler: ReviewSampler, free: Double) {
    for _ in 0..<360 where sampler.release().level != 0 { sampler.tick(free) }
}

@Test func aStalledSamplerIsStaleAndTheHoldIsWhatReadersSee() throws {
    // Review 3, findings 2 and 5: ten minutes after sampling stopped the API said `fresh`, age 0
    // and a rate; and a `low` the detector held was missing from both APIs. The probe is stale
    // by its real age; the verdict beside it is the one 0.14.0 went on giving, so that a
    // stopped sampler does not take a critical away.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    let free = criticalFill(sampler)
    #expect(sampler.state() == "critical")
    let later = sampler.disk(later: 600)
    #expect(later["probe"] as? String == "stale")
    #expect((later["reading_age_seconds"] as? Double ?? 0) >= 599)
    #expect(later["state"] as? String == "critical")
    #expect(sampler.difference(later: 600) == nil, "\(sampler.difference(later: 600) ?? "")")
    // The fill stops and the forecast clears: the detector holds `low`, and both APIs say `low`.
    untilClear(sampler, free: free)
    sampler.run(120) { _ in free }
    #expect(sampler.release().level == 0)
    #expect(sampler.state() == "low")
    let reply = DaemonAPI(daemon: sampler.daemon, disk: { nil }).reply(method: "GET", target: "/v1/overview",
                                                                        now: sampler.fixture.start + Double(sampler.offset))
    let overview = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    #expect((overview["disk"] as? [String: Any])?["state"] as? String == "low")
}

@Test func aRestartDuringAProbeOutageIsStillAnOutage() throws {
    // Review 4: a restart in the middle of a probe outage. The outage is still one to the
    // restarted daemon, stale by its real age, whether the restart took seconds or minutes; in
    // it and when readings return, its forecast is 0.14.0's.
    for down: UInt64 in [20, 300] {
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        let free = criticalFill(sampler)
        sampler.run(600) { _ in nil }
        try sampler.restart(down: down)
        sampler.run(10) { _ in nil }
        #expect(sampler.disk()["probe"] as? String == "stale", "down \(down) s")
        #expect((sampler.disk()["reading_age_seconds"] as? Double ?? 0) >= 600, "down \(down) s")
        #expect(sampler.difference() == nil, "down \(down) s, in the outage: \(sampler.difference() ?? "")")
        for _ in 0..<60 {
            sampler.tick(free)
            #expect(sampler.difference() == nil, "down \(down) s: \(sampler.difference() ?? "")")
        }
    }
}

@Test func aMeasuredZeroSurvivesARestart() throws {
    // Review 5, finding 3: a reading of zero bytes free was stored, and the restarted daemon
    // said `ok`, 92 GiB free, from the reading before it. 0.14.0 does the same.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(300) { _ in 92 }
    sampler.tick(0)
    #expect(sampler.state() == "critical")
    try sampler.restart(down: 10)
    #expect(sampler.state() == "critical")
    #expect(sampler.freeGiB() == 0)
}

@Test func aStaleProbeDoesNotRunDownTheHold() throws {
    // Review 5, finding 5: the hold stood through a thirty-minute outage and the first good
    // reading released it. It is released by thirty minutes of readings with a clear forecast.
    // The level here is raised by the floor and cleared by space coming back, so that 0.14.0's
    // forecast is clear throughout: after an outage that follows a fill it publishes the old
    // rate again, and the level with it.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(300) { _ in 55 }
    #expect(sampler.state() == "low")
    sampler.run(600) { _ in 70 }
    #expect(sampler.state() == "low", "ten clear minutes of the thirty")
    sampler.run(1800) { _ in nil }
    #expect(sampler.state() == "low")
    #expect(sampler.disk()["probe"] as? String == "stale")
    sampler.run(60) { _ in 70 }
    #expect(sampler.state() == "low", "the first readings after the outage")
    sampler.run(840) { _ in 70 }
    #expect(sampler.state() == "low", "twenty-five minutes of readings of the thirty")
    sampler.run(600) { _ in 70 }
    #expect(sampler.state() == "ok")
    #expect(sampler.difference() == nil)
}

@Test func aRestartDoesNotReleaseTheHold() throws {
    // Review 5, finding 5, and review 6's note on 0.14.0: after a critical fill, or an
    // established `low` at 22 GiB an hour, a restart ten flat minutes later turned the held
    // `low` straight to `ok`. The level and its hold are worked out again from the stored history.
    for (pace, seconds): (Double, UInt64) in [(200, 1810), (22, 2400)] {
        let sampler = try ReviewSampler()
        defer { sampler.close() }
        sampler.run(seconds) { 400 - Double($0) / 3600 * pace }
        let free = 400 - Double(seconds) / 3600 * pace
        #expect(sampler.state() == (pace > 100 ? "critical" : "low"), "\(pace) GiB/h")
        untilClear(sampler, free: free)
        sampler.run(600) { _ in free }
        #expect(sampler.state() == "low", "\(pace) GiB/h")
        try sampler.restart(down: 10)
        sampler.run(60) { _ in free }
        #expect(sampler.state() == "low", "\(pace) GiB/h: a minute after the restart")
        sampler.run(780) { _ in free }
        #expect(sampler.state() == "low", "\(pace) GiB/h: twenty-five minutes of the thirty")
        sampler.run(600) { _ in free }
        #expect(sampler.state() == "ok", "\(pace) GiB/h")
    }
}

/// Counts the times the detector says the disk got worse (and would ask for a census).
private final class Worse: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    var count: Int {
        lock.lock()
        defer { lock.unlock() }
        return value
    }

    func bump() {
        lock.lock()
        value += 1
        lock.unlock()
    }
}

@Test func aSleepNeitherExpiresAHoldNorRepeatsItsHints() throws {
    // Review 4: on waking, the folds closed for the slept minutes released a held `low` at once,
    // and an ongoing one sent two more hints and asked for another census. Each extra hint is
    // the level leaving `low` and rising to it again, and each rise asks for a census.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    let asked = Worse()
    sampler.daemon.detector.onDiskWorse { _ in asked.bump() }
    var fallen = 0.0
    // Forty minutes at 22 GiB an hour from 400 GiB: 0.14.0 says `low` from thirty.
    sampler.run(2400) { _ in fallen += 5; return 400 - fallen / 3600 * 22 }
    #expect(sampler.state() == "low")
    #expect(asked.count == 1)
    // Asleep three hours, then ten more minutes of the fill. 0.14.0's line has only those ten
    // minutes and says nothing; the level is held, with no rise and no census.
    sampler.silent(3 * 3600)
    sampler.run(600) { _ in fallen += 5; return 400 - fallen / 3600 * 22 }
    #expect(sampler.state() == "low")
    #expect(asked.count == 1, "waking sent the level round again")
    // The fill stops: ten flat minutes, twenty clear in all. Asleep three hours more.
    let free = 400 - fallen / 3600 * 22
    sampler.run(600) { _ in free }
    sampler.silent(3 * 3600)
    sampler.run(60) { _ in free }
    #expect(sampler.state() == "low", "a sleep must not expire the hold")
    sampler.run(360) { _ in free }
    #expect(sampler.state() == "low", "twenty-seven minutes of the thirty")
    sampler.run(420) { _ in free }
    #expect(sampler.state() == "ok")
    #expect(asked.count == 1)
}

@Test func aStaleFloorOutlivesTheHistory() throws {
    // Review 3, finding 6: 20 GiB free, then the probe fails for longer than history is kept
    // while sampling goes on. The reading was dropped and the disk called ok.
    let sampler = try ReviewSampler()
    defer { sampler.close() }
    sampler.run(300) { _ in 20 }
    sampler.run(UInt64(RuleConfig().longestWindow) + 900) { _ in nil }
    #expect(sampler.state() == "critical")
    #expect(sampler.disk()["probe"] as? String == "stale")
}

/// A history played through the daemon's sampler and database, with the daemon stopped and
/// started again on that database at random moments, for seconds or minutes, in the middle of
/// a fill, an outage or a hold. A daemon that ran through the same history without stopping
/// says the same at every check: level, held or not, rate, free space, probe.
@Test func aRestartChangesNothingTheForecastSays() throws {
    for seed in 0..<UInt64(8) {
        var state = seed &* 0x9E37_79B9_7F4A_7C15 &+ 12345
        func random(_ low: Double, _ high: Double) -> Double {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return low + Double(state >> 11) / Double(1 << 53) * (high - low)
        }
        struct Step {
            var seconds: UInt64
            var pace: Double
            var probe: Bool
            var down: UInt64?
        }
        var steps = [Step(seconds: UInt64(random(120, 300)) * 5, pace: 0, probe: true)]
        for _ in 0..<Int(random(4, 8)) {
            var step = Step(seconds: UInt64(random(12, 480)) * 5, pace: random(0, 1) < 0.7 ? random(100, 250) : 0, probe: random(0, 1) < 0.85)
            if !step.probe { step.seconds = min(step.seconds, 600) }
            if random(0, 1) < 0.6 { step.down = UInt64(random(0, 400)) }
            steps.append(step)
        }
        steps.append(Step(seconds: UInt64(random(30, 180)) * 5, pace: random(0, 1) < 0.5 ? 200 : 0, probe: true))

        func play(restarting: Bool) throws -> [String] {
            let sampler = try ReviewSampler()
            defer { sampler.close() }
            var free = 700.0
            var said: [String] = []
            for step in steps {
                sampler.run(step.seconds) { _ in
                    free = max(30, free - step.pace * 5 / 3600)
                    return step.probe ? free : nil
                }
                if let down = step.down {
                    if restarting { try sampler.restart(down: down) } else { sampler.silent(down) }
                    for _ in 0..<4 {
                        sampler.run(10) { _ in
                            free = max(30, free - step.pace * 5 / 3600)
                            return step.probe ? free : nil
                        }
                        said.append(sampler.summary())
                    }
                }
                said.append(sampler.summary())
            }
            return said
        }
        let control = try play(restarting: false)
        let restarted = try play(restarting: true)
        #expect(control == restarted, "seed \(seed): \(zip(control, restarted).first { $0 != $1 }.map { "\($0.0) without restarts, \($0.1) with" } ?? "")")
    }
}
