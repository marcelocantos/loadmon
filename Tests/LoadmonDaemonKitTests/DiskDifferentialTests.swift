// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// The disk forecast against the release it must not be worse than (🎯T76). Six reviews each
// found cases the suite had not: it had no oracle for "no worse than 0.14.0". This is that
// oracle. Generated histories, whose truth is known by how they were made (a fill that reaches
// the floor, or a write that stops or is given back), run through `Reference014` (0.14.0's
// forecast, frozen) and through the rules under test. The build fails when it is later than
// 0.14.0 to `low` or `critical` on a true fill, or says either on a history that is not a fill
// where 0.14.0 does not.
//
// No difference is allowed: through a probe outage and with the sampler stopped the build
// says what 0.14.0 says, and reports the probe stale beside it.

private let gib = Double(1 << 30)
private let start = 1_800_000_000.0
private let tick = 5.0

/// SplitMix64: deterministic, replayable from the seed a failure prints.
struct Random {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func between(_ low: Double, _ high: Double) -> Double { low + Double(next() >> 11) / Double(1 << 53) * (high - low) }
    mutating func chance(_ probability: Double) -> Bool { between(0, 1) < probability }
    /// A whole number of ticks.
    mutating func ticks(_ low: Double, _ high: Double) -> Double { (between(low, high) / tick).rounded() * tick }
    /// Whole seconds.
    mutating func seconds(_ low: Double, _ high: Double) -> Double { between(low, high).rounded() }
}

/// What happened to the disk, as the sampler saw it, and whether it was a fill.
struct DiskStory {
    struct Sample {
        var ts: Double
        var freeGiB: Double
        var measured: Bool
    }

    var name: String
    var samples: [Sample] = []
    /// True: free space really goes to the floor. False: the writing stops, or the space comes
    /// back. Nil: neither is claimed.
    var fill: Bool?
    private(set) var now = start
    private(set) var free: Double

    init(_ name: String, free: Double) {
        self.name = name
        self.free = free
        samples.append(Sample(ts: now, freeGiB: free, measured: true))
    }

    var full: Bool { free <= 0 }

    /// Sampled every tick for `seconds`, free space falling `pace` GiB an hour (negative: rising).
    mutating func watch(_ seconds: Double, pace: Double = 0, probe: Bool = true) {
        var left = seconds
        while left > 0 {
            now += tick
            free = max(0, free - pace * tick / 3600)
            left -= tick
            samples.append(Sample(ts: now, freeGiB: free, measured: probe))
        }
    }

    /// `gib` written at once.
    mutating func write(_ gib: Double) {
        free = max(0, free - gib)
    }

    /// No samples for `seconds`: the Mac asleep, or the sampler starved. Nothing is written.
    mutating func silent(_ seconds: Double) {
        now += seconds
    }
}

/// One comparison of the build with 0.14.0 over a story, a verdict a minute.
struct DiskComparison {
    /// Seconds from the story's start to the first `low` or worse, and to the first `critical`.
    /// Nil when never.
    var release: (low: Double?, critical: Double?) = (nil, nil)
    var build: (low: Double?, critical: Double?) = (nil, nil)
    /// The first moments the two disagreed.
    var differences: [String] = []
    var disagreements = 0
    /// Verdicts compared, and how many of them had no reading within the stale gap.
    var compared = 0
    var stale = 0
    /// Of the stale ones, those at which 0.14.0 forecast a level from its old readings.
    var staleAlarms = 0

    init(_ story: DiskStory, rules: RuleConfig = RuleConfig()) {
        var points: [SysPoint] = []
        var reference: [Reference014.Point] = []
        var lastRead: Double?
        for (index, sample) in story.samples.enumerated() {
            // A request while no samples arrive (the sampler stopped, or starved): 0.14.0
            // answered as of its last sample, for as long as it took. One each minute of the
            // silence, up to five.
            if let last = points.last, let lastRead, sample.ts - last.ts > 60 {
                var asked = last.ts + 60
                while asked < sample.ts, asked <= last.ts + 300 {
                    compare(points, reference, now: asked, judged: last.ts, lastRead: lastRead, rules: rules, count: false)
                    asked += 60
                }
            }
            let bytes = UInt64(sample.freeGiB * gib)
            // A failed probe carries the last reading, as the sampler does.
            let carried = sample.measured ? bytes : (points.last?.diskFreeBytes ?? 0)
            points.append(SysPoint(ts: sample.ts, cpu: 10, mem: 50, memPressure: 1, swapBytes: 0,
                                   diskFreeBytes: carried, diskMeasured: sample.measured))
            reference.append(Reference014.Point(ts: sample.ts, freeBytes: carried, measured: sample.measured))
            if sample.measured { lastRead = sample.ts }
            guard index % 12 == 0 || index == story.samples.count - 1, let lastRead else { continue }
            compare(points, reference, now: sample.ts, judged: sample.ts, lastRead: lastRead, rules: rules, count: true)
        }
    }

    /// One verdict from each: the build asked at `now`, 0.14.0 judging at `judged` (its last
    /// sample). `count` is false for a request between samples, which sets no first time: the
    /// level then is the one already counted at the sample before.
    private mutating func compare(_ points: [SysPoint], _ reference: [Reference014.Point], now: Double, judged: Double,
                                  lastRead: Double, rules: RuleConfig, count: Bool) {
        // Both see what 0.14.0's detector held: nothing more than its longest window and two
        // folds older than its last sample. A reading older than that is gone.
        let horizon = judged - Reference014.longestWindow - 2 * Reference014.foldSeconds
        let held = Array(points.drop { $0.ts < horizon })
        // As the detector asks for a reader: judged at its last sample, the reader's time beside it.
        let state = Rules.systemState(RuleInput(now: judged, samples: held, folds: [], kinds: [:], drivers: [:], ncpu: 16,
                                                ramBytes: 128 << 30, tickSeconds: tick, rules: rules, asked: now,
                                                diskReadAt: lastRead))
        let was = Reference014.verdict(Array(reference.drop { $0.ts < horizon }), now: judged)
        let level = state.diskUnheld == .critical ? 2 : state.diskUnheld == .low ? 1 : 0
        let at = now - start
        let when = "+\(Int(at) / 60) min \(Int(at) % 60) s, \(String(format: "%.1f", Double(state.freeBytes) / gib)) GiB free"
        func note(_ text: String) {
            disagreements += 1
            if differences.count < 3 { differences.append("\(when): \(text)") }
        }
        compared += 1
        let old = now - lastRead > rules.diskGapSeconds
        if old { stale += 1 }
        if old, was.level >= 1, (was.fillBytesPerHour ?? 0) > 0 { staleAlarms += 1 }
        if (state.diskProbe == .stale) != old { note("probe \(state.diskProbe.rawValue), \(Int(now - lastRead)) s after the last reading") }
        if count {
            if level >= 1, build.low == nil { build.low = at }
            if level >= 2, build.critical == nil { build.critical = at }
            if was.level >= 1, release.low == nil { release.low = at }
            if was.level >= 2, release.critical == nil { release.critical = at }
        }
        if level != was.level {
            note("level \(level), 0.14.0 said \(was.level)")
        } else if !DiskComparison.same(state.fillBytesPerHour, was.fillBytesPerHour) {
            note("rate \(state.fillBytesPerHour.map { String($0 / gib) } ?? "none"), 0.14.0 published \(was.fillBytesPerHour.map { String($0 / gib) } ?? "none")")
        }
    }

    static func same(_ a: Double?, _ b: Double?) -> Bool {
        guard let a, let b else { return a == nil && b == nil }
        return abs(a - b) <= 1e-6 * max(abs(a), abs(b)) + 1
    }

    /// Later than 0.14.0 to a level on a true fill.
    func later(_ story: DiskStory) -> String? {
        guard story.fill == true else { return nil }
        if let was = release.critical, (build.critical ?? .infinity) > was {
            return "critical \(build.critical.map { "at +\(Int($0)) s" } ?? "never"), 0.14.0 at +\(Int(was)) s"
        }
        if let was = release.low, (build.low ?? .infinity) > was {
            return "low \(build.low.map { "at +\(Int($0)) s" } ?? "never"), 0.14.0 at +\(Int(was)) s"
        }
        return nil
    }

    /// A level on something that is not a fill, where 0.14.0 never gave it.
    func falser(_ story: DiskStory) -> String? {
        guard story.fill == false else { return nil }
        if let at = build.critical, release.critical == nil { return "critical at +\(Int(at)) s, 0.14.0 never" }
        if let at = build.low, release.low == nil { return "low at +\(Int(at)) s, 0.14.0 never" }
        return nil
    }
}

// MARK: The histories

/// Free space to start from: anywhere from just above the floors to a nearly empty disk.
private func someFree(_ random: inout Random) -> Double {
    random.chance(0.3) ? random.between(62, 160) : random.between(100, 900)
}

/// A quiet stretch before anything happens: none (a cold start), minutes, or hours.
private func prelude(_ story: inout DiskStory, _ random: inout Random) {
    switch Int(random.between(0, 4)) {
    case 0: break
    case 1: story.watch(random.ticks(60, 1800))
    default: story.watch(random.ticks(1800, 3 * 3600))
    }
}

/// Writes of one size at one interval, from a minute apart to an hour apart, until the disk is
/// full or `limit` seconds have passed. Returns whether it filled.
private func lumps(_ story: inout DiskStory, size: Double, every: Double, limit: Double, first: Double) -> Bool {
    var spent = 0.0
    story.watch(first)
    spent += first
    while spent < limit, !story.full {
        story.write(size)
        story.watch(every)
        spent += every
    }
    return story.full
}

private func stories(seed: UInt64) -> [DiskStory] {
    var random = Random(state: seed &* 7919 &+ 1)
    var out: [DiskStory] = []

    // A fill in lumps, at every cadence up to the hour.
    do {
        var story = DiskStory("lumps", free: someFree(&random))
        prelude(&story, &random)
        let every = random.ticks(60, 3600)
        let size = random.between(2, 60)
        let filled = lumps(&story, size: size, every: every, limit: 4 * 3600, first: random.ticks(0, every))
        story.fill = filled ? true : nil
        story.name = "lumps of \(Int(size)) GiB every \(Int(every)) s"
        out.append(story)
    }
    // A steady fill, slow or fast, to the floor.
    do {
        var story = DiskStory("steady", free: someFree(&random))
        prelude(&story, &random)
        let pace = random.chance(0.5) ? random.between(3, 40) : random.between(40, 400)
        var spent = 0.0
        while spent < 4 * 3600, !story.full {
            story.watch(600, pace: pace)
            spent += 600
        }
        story.fill = story.full ? true : nil
        story.name = "steady \(Int(pace)) GiB/h"
        out.append(story)
    }
    // Writing that stops, in lumps or steadily, and then nothing.
    do {
        var story = DiskStory("stops", free: someFree(&random))
        prelude(&story, &random)
        if random.chance(0.5) {
            let every = random.ticks(60, 1200)
            _ = lumps(&story, size: random.between(2, 40), every: every, limit: random.ticks(120, 3600), first: random.ticks(0, every))
        } else {
            story.watch(random.ticks(120, 5400), pace: random.between(5, 400))
        }
        story.watch(random.ticks(1800, 2 * 3600))
        story.fill = false
        out.append(story)
    }
    // A temporary write: space used, then given back.
    do {
        var story = DiskStory("temporary", free: someFree(&random))
        prelude(&story, &random)
        let pace = random.between(20, 400)
        let seconds = random.ticks(300, 2400)
        story.watch(seconds, pace: pace)
        let back = random.ticks(60, 600)
        story.watch(back, pace: -pace * seconds / back)
        story.watch(random.ticks(1800, 5400))
        story.fill = false
        out.append(story)
    }
    // A fill that pauses and goes on.
    do {
        var story = DiskStory("pause", free: someFree(&random))
        prelude(&story, &random)
        let pace = random.between(20, 400)
        story.watch(random.ticks(120, 1800), pace: pace)
        story.watch(random.ticks(60, 1800))
        var spent = 0.0
        while spent < 4 * 3600, !story.full {
            story.watch(600, pace: pace)
            spent += 600
        }
        story.fill = story.full ? true : nil
        out.append(story)
    }
    // A fill that stops; the Mac sleeps; the probe fails on waking; then flat readings.
    do {
        var story = DiskStory("sleep, then a failed probe", free: someFree(&random))
        prelude(&story, &random)
        story.watch(random.ticks(600, 3600), pace: random.between(20, 400))
        story.silent(random.seconds(30, 3 * 3600))
        story.watch(random.ticks(5, 1200), probe: false)
        story.watch(random.ticks(1800, 5400))
        story.fill = false
        out.append(story)
    }
    // A fill through probe outages, sleeps and a starved sampler, to the floor.
    do {
        var story = DiskStory("interrupted fill", free: someFree(&random))
        prelude(&story, &random)
        let pace = random.between(20, 400)
        var spent = 0.0
        while spent < 4 * 3600, !story.full {
            story.watch(random.ticks(60, 1800), pace: pace)
            switch Int(random.between(0, 4)) {
            case 0: story.watch(random.ticks(30, 1800), pace: pace, probe: false)
            case 1: story.silent(random.seconds(125, 2 * 3600))
            case 2: story.silent(random.seconds(125, 400))
            default: break
            }
            spent += 1800
        }
        story.fill = story.full ? true : nil
        out.append(story)
    }
    // A fill 0.14.0 has called, then the probe fails or the sampler stops, for minutes or the
    // best part of an hour, and the fill goes on to the floor.
    do {
        var story = DiskStory("outage in a called fill", free: random.between(200, 900))
        prelude(&story, &random)
        let pace = random.between(120, 400)
        story.watch(random.ticks(2400, 4800), pace: pace)
        if random.chance(0.6) {
            story.watch(random.ticks(130, 3000), pace: pace, probe: false)
        } else {
            let stopped = random.seconds(130, 900)
            story.write(pace * stopped / 3600)
            story.silent(stopped)
        }
        var spent = 0.0
        while spent < 4 * 3600, !story.full {
            story.watch(600, pace: pace)
            spent += 600
        }
        story.fill = story.full ? true : nil
        out.append(story)
    }
    return out
}

// MARK: The oracle

/// Over generated histories of every kind: never later than 0.14.0 to a level on a true fill,
/// never a level on a history that is not a fill where 0.14.0 gave none, and the same level
/// and the same published rate at every minute, a stale probe and a stopped sampler included.
/// The same 24 seeds as before, one case each so they run together. The per-story comparisons
/// are unchanged. The totals are the same sums, checked once the whole set has reported.
@Test(arguments: 0..<UInt64(24)) func theForecastIsNeverWorseThanTheRelease(seed: UInt64) {
    var fills = 0
    var called = 0
    var stale = 0
    var staleAlarms = 0
    for story in stories(seed: seed) {
        let comparison = DiskComparison(story)
        let label = "seed \(seed), \(story.name)"
        if story.fill == true { fills += 1 }
        if comparison.release.critical != nil { called += 1 }
        stale += comparison.stale
        staleAlarms += comparison.staleAlarms
        #expect(comparison.later(story) == nil, "\(label): later than 0.14.0 on a true fill: \(comparison.later(story) ?? "")")
        #expect(comparison.falser(story) == nil, "\(label): a level 0.14.0 never gave, on what was not a fill: \(comparison.falser(story) ?? "")")
        #expect(comparison.disagreements == 0,
                "\(label): \(comparison.disagreements) minutes differ from 0.14.0, first \(comparison.differences.joined(separator: "; "))")
    }
    guard let totals = ForecastTally.shared.add(seed: seed, fills: fills, called: called, stale: stale, staleAlarms: staleAlarms) else { return }
    // The generator must reach what the oracle is about: true fills, and histories 0.14.0 calls.
    #expect(totals.fills >= 40 && totals.called >= 40, "\(totals.fills) true fills, \(totals.called) histories 0.14.0 called critical")
    // And a stale probe, with 0.14.0 forecasting a level through it.
    #expect(totals.stale >= 500 && totals.staleAlarms >= 100, "\(totals.stale) verdicts with a stale probe, \(totals.staleAlarms) of them at a level 0.14.0 forecast")
    print("differential: \(totals.fills) true fills, \(totals.called) called critical, \(totals.stale) stale verdicts, \(totals.staleAlarms) stale at a forecast level")
}

/// Adds each seed's counts and, on the last of the 24, returns the same totals the serial loop summed.
private final class ForecastTally: @unchecked Sendable {
    static let shared = ForecastTally()
    private let lock = NSLock()
    private var fills = 0
    private var called = 0
    private var stale = 0
    private var staleAlarms = 0
    private var seen = Set<UInt64>()

    func add(seed: UInt64, fills: Int, called: Int, stale: Int, staleAlarms: Int) -> (fills: Int, called: Int, stale: Int, staleAlarms: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard seen.insert(seed).inserted else { return nil }
        self.fills += fills
        self.called += called
        self.stale += stale
        self.staleAlarms += staleAlarms
        guard seen.count == 24 else { return nil }
        return (self.fills, self.called, self.stale, self.staleAlarms)
    }
}

// MARK: The sixth review's table, by name

/// The cases the sixth review measured against 0.14.0, as histories. Each must come out as
/// 0.14.0 does, minute by minute; the comments give what the review saw from each build.
@Test func theSixthReviewsCasesComeOutAsTheReleaseDoes() {
    var cases: [DiskStory] = []

    // 0.14.0: critical at 30 min, 112 GiB left. ab3b58f: low at 51 min, critical at 85 with none left.
    var story = DiskStory("140 GiB free, 28 GiB written every 17 min", free: 140)
    story.fill = lumps(&story, size: 28, every: 17 * 60, limit: 2 * 3600, first: 17 * 60)
    cases.append(story)

    // 0.14.0: critical at 30 min. ab3b58f: at 48 min.
    story = DiskStory("240 GiB free, 20 GiB every 9 min", free: 240)
    story.fill = lumps(&story, size: 20, every: 9 * 60, limit: 3 * 3600, first: 9 * 60)
    cases.append(story)

    // 0.14.0: never critical. ab3b58f: critical at min 24, publishing 150 GiB/h after 7 flat minutes.
    story = DiskStory("240 GiB free, 20 GiB at min 3, 10 and 17, then flat", free: 240)
    story.watch(180)
    for _ in 0..<3 {
        story.write(20)
        story.watch(420)
    }
    story.watch(2 * 3600)
    story.fill = false
    cases.append(story)

    // 0.14.0: critical 5 min after it resumes. ab3b58f: 12 min 35 s after.
    story = DiskStory("10 quiet min, 10 at 200 GiB/h, 5 quiet, then filling", free: 300)
    story.watch(600)
    story.watch(600, pace: 200)
    story.watch(300)
    story.watch(2 * 3600, pace: 200)
    story.fill = story.full
    cases.append(story)

    // 0.14.0: low at 30 min. ab3b58f: at 122 min.
    story = DiskStory("20 GiB/h from 300 GiB, cold", free: 300)
    story.watch(13 * 3600, pace: 20)
    story.fill = story.full
    cases.append(story)

    // 0.14.0: never critical. ab3b58f: critical from min 17, then held low.
    story = DiskStory("20 min at 200 GiB/h, then given back", free: 300)
    story.watch(1200, pace: 200)
    story.watch(300, pace: -800)
    story.watch(2 * 3600)
    story.fill = false
    cases.append(story)

    // 0.14.0: ok, no rate. ab3b58f: critical at 200 GiB/h from the readings before the sleep.
    story = DiskStory("20-min fill stops, 85 s asleep, the probe fails on waking", free: 300)
    story.watch(1200, pace: 200)
    story.silent(85)
    story.watch(600, probe: false)
    story.watch(3600)
    story.fill = false
    cases.append(story)

    // 0.14.0: critical on recovery and after. ab3b58f: alternated low and critical.
    story = DiskStory("200 GiB/h through a 14-min probe outage", free: 500)
    story.watch(2400, pace: 200)
    story.watch(840, pace: 200, probe: false)
    story.watch(2 * 3600, pace: 200)
    story.fill = story.full
    cases.append(story)

    for story in cases {
        let comparison = DiskComparison(story)
        #expect(story.fill != nil, "\(story.name): the case must be a fill or not")
        #expect(comparison.later(story) == nil, "\(story.name): later than 0.14.0: \(comparison.later(story) ?? "")")
        #expect(comparison.falser(story) == nil, "\(story.name): a level 0.14.0 never gave: \(comparison.falser(story) ?? "")")
        #expect(comparison.disagreements == 0,
                "\(story.name): \(comparison.disagreements) minutes differ from 0.14.0, first \(comparison.differences.joined(separator: "; "))")
    }
    // What the review saw of 0.14.0, where the case pins it down.
    let release = cases.map { DiskComparison($0).release }
    let halfHour = 1800.0
    #expect(release[0].critical == halfHour, "28 GiB every 17 min: 0.14.0 critical at 30 min, here \(String(describing: release[0].critical))")
    #expect(release[1].critical == halfHour, "20 GiB every 9 min: 0.14.0 critical at 30 min, here \(String(describing: release[1].critical))")
    #expect(release[2].critical == nil, "three writes then flat: 0.14.0 never critical")
    #expect(release[3].critical == halfHour, "pause and resume: 0.14.0 critical 5 min after it resumes, here \(String(describing: release[3].critical))")
    #expect(release[4].low == halfHour, "20 GiB/h cold: 0.14.0 low at 30 min, here \(String(describing: release[4].low))")
    #expect(release[5].critical == nil, "temporary write: 0.14.0 never critical")
    print("sixth review, 0.14.0:", release.map { "low \($0.low.map { String(Int($0)) } ?? "never"), critical \($0.critical.map { String(Int($0)) } ?? "never")" })
    #expect(release[7].critical != nil, "outage in a fill: 0.14.0 critical")
}
