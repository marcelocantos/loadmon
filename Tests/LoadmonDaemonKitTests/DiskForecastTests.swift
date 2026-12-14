// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// The properties of docs/disk-forecast.md, checked on generated histories (🎯T76). A history is
// built from what happened (watching, sleep, a starved sampler, a failing probe, a cliff), and
// the builder keeps the true watched curve by construction, not by reading its samples back,
// so the checks do not share the forecast's own inference. Every generated case names its seed.

private let gib = Double(1 << 30)
private let rules = RuleConfig()
private let gap = rules.diskGapSeconds
private let step = rules.diskSustainStepSeconds
private let fast = rules.diskFastSustainSeconds
private let hour = rules.diskProjectionSeconds
private let long = rules.diskSustainSeconds + rules.diskGapSeconds

/// SplitMix64: small, deterministic, and replayable from the seed a failure prints.
private struct Random {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var z = state
        z = (z ^ (z >> 30)) &* 0xBF58_476D_1CE4_E5B9
        z = (z ^ (z >> 27)) &* 0x94D0_49BB_1331_11EB
        return z ^ (z >> 31)
    }

    mutating func unit() -> Double { Double(next() >> 11) / Double(1 << 53) }
    mutating func between(_ low: Double, _ high: Double) -> Double { low + unit() * (high - low) }
    mutating func chance(_ probability: Double) -> Bool { unit() < probability }
    mutating func pick<T>(_ items: [T]) -> T { items[Int(next() % UInt64(items.count))] }
    /// Whole seconds, as the sampler's timestamps are.
    mutating func seconds(_ low: Double, _ high: Double) -> Double { between(low, high).rounded() }
    /// A whole number of ticks.
    mutating func ticks(_ low: Double, _ high: Double) -> Double { (between(low, high) / Timeline.tick).rounded() * Timeline.tick }
}

/// What happened, one step at a time. Paces are GiB an hour (negative: free space rising).
private enum Event {
    /// Sampled every tick. `probe` false: the volume probe fails throughout.
    case watch(seconds: Double, pace: Double, probe: Bool = true)
    /// Nobody watching (asleep, or loadmon down): no samples, and free space `drop` GiB lower after.
    case unwatched(seconds: Double, drop: Double)
    /// The sampler starved while the Mac was awake: no samples, then one that proves it.
    case stall(seconds: Double, pace: Double)
    /// Free space `gib` lower by the next tick.
    case cliff(gib: Double)
}

/// A history as the sampler would have recorded it, and the truth it was recorded from.
private struct Timeline {
    static let tick = 5.0
    static let start = 1_800_000_000.0

    struct Truth {
        var ts: Double
        var watched: Double
        var fell: Double
        var span: Int
        var free: Double
    }

    var samples: [SysPoint] = []
    /// One entry per disk reading: the watching up to it and the fall while watched, in GiB.
    var truth: [Truth] = []
    var now = Timeline.start
    var free: Double
    private var watched = 0.0
    private var fell = 0.0
    private var span = 0
    /// Free space at the last reading of the current awake span, if it has one.
    private var read: Double?
    private var reported: Double

    init(free: Double) {
        self.free = free
        reported = free
        sample(measured: true, awake: false)
    }

    init(free: Double, _ events: [Event]) {
        self.init(free: free)
        for event in events { play(event) }
    }

    private mutating func sample(measured: Bool, awake: Bool) {
        if measured {
            if let read { fell += read - free }
            read = free
            reported = free
            truth.append(Truth(ts: now, watched: watched, fell: fell, span: span, free: free))
        }
        samples.append(SysPoint(ts: now, cpu: 10, mem: 50, memPressure: 1, swapBytes: 0,
                                diskFreeBytes: UInt64(max(0, reported) * gib), diskMeasured: measured, awake: awake))
    }

    mutating func play(_ event: Event) {
        switch event {
        case let .watch(seconds, pace, probe):
            var left = seconds
            while left > 0 {
                now += Timeline.tick
                watched += Timeline.tick
                free = max(1, free - pace * Timeline.tick / 3600)
                left -= Timeline.tick
                sample(measured: probe, awake: false)
            }
        case let .unwatched(seconds, drop):
            now += seconds
            free = max(1, free - drop)
            span += 1
            read = nil
            sample(measured: true, awake: false)
        case let .stall(seconds, pace):
            now += seconds
            watched += seconds
            free = max(1, free - pace * seconds / 3600)
            sample(measured: true, awake: true)
        case let .cliff(gib):
            free = max(1, free - gib)
            play(.watch(seconds: Timeline.tick, pace: 0))
        }
    }

    /// The state a reader sees at the time of sample `index`, from the samples up to it.
    func state(at index: Int? = nil, later: Double = 0, previous: SystemState.Disk? = nil,
               clear: DiskClear? = nil) -> SystemState {
        let end = index ?? samples.count - 1
        return Rules.systemState(RuleInput(now: samples[end].ts + later, samples: Array(samples[...end]), folds: [], kinds: [:],
                                           drivers: [:], ncpu: 16, ramBytes: 128 << 30, tickSeconds: Timeline.tick,
                                           rules: rules, previousDisk: previous, diskClear: clear))
    }

    /// The truth up to the time of sample `index`.
    func truth(at index: Int) -> ArraySlice<Truth> {
        truth.prefix { $0.ts <= samples[index].ts }
    }
}

/// The true pace, GiB an hour, of the stretch of `grain` watching that ends at `end`, by a plain
/// scan. Nil when no reading lies within a gap of where it should start.
private func truePace(_ truth: ArraySlice<Timeline.Truth>, end: Int, grain: Double) -> Double? {
    guard let start = truth.indices.last(where: { $0 < end && truth[$0].watched <= truth[end].watched - grain }) else { return nil }
    let seconds = truth[end].watched - truth[start].watched
    guard seconds <= grain + gap else { return nil }
    return (truth[end].fell - truth[start].fell) / seconds * 3600
}

/// Sentinel's `classifyDisk` (disk.go), which reads the published rate with its own horizons.
private func sentinel(free: Double, rate: Double?) -> Int {
    var level = free < 25 ? 2 : free < 60 ? 1 : 0
    if let rate, rate > 0 {
        let hours = free * gib / rate
        if hours < 3 { level = 2 } else if hours < 24 { level = max(level, 1) }
    }
    return level
}

private func severity(_ disk: SystemState.Disk) -> Int { disk == .critical ? 2 : disk == .low ? 1 : 0 }

/// A random history: quiet, slow and fast falls, rises, cliffs, sleeps with a jump across them,
/// stalls, probe outages, from a cold start or after hours. Free space stays far from the floors,
/// so every level it reaches is the forecast's.
private func randomEvents(_ random: inout Random) -> [Event] {
    var events: [Event] = []
    for _ in 0..<Int(random.between(3, 14)) {
        switch Int(random.between(0, 10)) {
        case 0, 1: events.append(.watch(seconds: random.ticks(60, 5400), pace: 0))
        case 2: events.append(.watch(seconds: random.ticks(300, 9000), pace: random.between(2, 30)))
        case 3, 4: events.append(.watch(seconds: random.ticks(60, 2700), pace: random.between(40, 280)))
        case 5: events.append(.watch(seconds: random.ticks(60, 1800), pace: -random.between(5, 200)))
        case 6: events.append(.unwatched(seconds: random.seconds(gap + 1, 8 * 3600), drop: random.between(-30, 40)))
        case 7: events.append(.stall(seconds: random.seconds(gap + 1, 500), pace: random.between(0, 250)))
        case 8: events.append(.watch(seconds: random.ticks(10, 900), pace: random.between(0, 250), probe: false))
        default: events.append(.cliff(gib: random.between(1, 40)))
        }
        // A probe outage next to unwatched time has its own test; keep readings between them here.
        if case .watch(_, _, false) = events.last! { events.append(.watch(seconds: 15, pace: 0)) }
        if case .unwatched = events.last! { events.append(.watch(seconds: 15, pace: 0)) }
    }
    return events
}

private let generatedCases = 160
/// So much free space that no generated pace is critical and no floor is near: a rate then
/// depends on the curve alone.
private let freeFarFromFloors = 20000.0

// MARK: Properties 1, 4 and 6: what any published rate proves

/// Whatever happened, a positive published rate is backed by the true curve: the last two
/// minutes were watched in one span and fell at least that fast, so did every five-minute
/// stretch of the last fifteen, and the watching reaches back twenty minutes. A rate that is
/// not critical has the hour's evidence too. Sentinel, reading the rate, never reaches a level
/// the forecast did not.
@Test func aPublishedRateIsBackedByTheTrueCurve() {
    var positive = 0
    var critical = 0
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        // Free space where the generated paces straddle the critical one.
        let timeline = Timeline(free: random.between(250, 2500), randomEvents(&random))
        var points = (0..<14).map { _ in Int(random.between(0, Double(timeline.samples.count))) }
        points.append(timeline.samples.count - 1)
        for index in points {
            let state = timeline.state(at: index)
            let truth = timeline.truth(at: index)
            let label: Comment = "seed \(seed), sample \(index)"
            guard let last = truth.indices.last else { continue }
            let fresh = timeline.samples[index].ts - truth[last].ts <= gap
            if !fresh {
                #expect(state.fillBytesPerHour == nil && state.rawFillBytesPerHour == nil && state.burstFillBytesPerHour == nil, label)
                #expect(state.diskProbe != .fresh, label)
                continue
            }
            #expect(sentinel(free: truth[last].free, rate: state.fillBytesPerHour) <= severity(state.diskUnheld), label)
            guard let rate = state.fillBytesPerHour.map({ $0 / gib }), rate > 0 else { continue }
            positive += 1
            let slack = 1e-6 * max(1, rate)
            // The present: two minutes of real time in one awake span.
            let present = truth.indices.last { $0 < last && truth[$0].ts <= truth[last].ts - gap }
            #expect(present.map { truth[$0].span == truth[last].span && truth[last].ts - truth[$0].ts <= 2 * gap } ?? false, label)
            if let present {
                let pace = (truth[present].free - truth[last].free) / (truth[last].ts - truth[present].ts) * 3600
                #expect(rate <= pace + slack, "\(label): published \(rate), the last two minutes fell at \(pace)")
            }
            // Fast: every five-minute stretch of the last fifteen, and twenty minutes of watching.
            #expect(truth[truth.startIndex].watched <= truth[last].watched - fast - step, label)
            for end in truth.indices where truth[end].watched >= truth[last].watched - fast {
                guard let pace = truePace(truth, end: end, grain: step) else { continue }
                #expect(rate <= pace + slack, "\(label): published \(rate), a five-minute stretch fell at \(pace)")
            }
            if truth[last].free / rate < rules.diskCriticalHoursToFull {
                critical += 1
                continue
            }
            // Long: every hour's stretch of the last 62 minutes, and 122 minutes of watching.
            #expect(truth[truth.startIndex].watched <= truth[last].watched - long - hour, label)
            for end in truth.indices where truth[end].watched >= truth[last].watched - long {
                guard let pace = truePace(truth, end: end, grain: hour) else { continue }
                #expect(rate <= pace + slack, "\(label): published \(rate), an hour's stretch fell at \(pace)")
            }
        }
    }
    // The generator must reach the cases the property is about.
    #expect(positive >= 40 && critical >= 10, "\(positive) positive rates, \(critical) critical")
}

/// Property 4. The jump in free space across unwatched time, and how long nobody watched,
/// change no rate: not the published one, the raw line or the burst.
@Test func noRateDependsOnWhatHappenedUnwatched() {
    var compared = 0
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var events = randomEvents(&random)
        // End watching, so the present exists and the rates are not all nil.
        events.append(.watch(seconds: random.ticks(130, 1500), pace: random.between(0, 250)))
        guard events.contains(where: { if case .unwatched = $0 { return true } else { return false } }) else { continue }
        var other = Random(state: seed ^ 0xA5A5)
        let changed = events.map { event -> Event in
            guard case .unwatched = event else { return event }
            return .unwatched(seconds: other.seconds(gap + 1, 3 * 24 * 3600), drop: other.between(-200, 400))
        }
        let a = Timeline(free: freeFarFromFloors, events).state()
        let b = Timeline(free: freeFarFromFloors, changed).state()
        func same(_ x: Double?, _ y: Double?) -> Bool {
            guard let x, let y else { return x == nil && y == nil }
            return abs(x - y) <= 1e-3 * gib
        }
        compared += 1
        #expect(same(a.fillBytesPerHour, b.fillBytesPerHour), "seed \(seed): published rate")
        #expect(same(a.rawFillBytesPerHour, b.rawFillBytesPerHour), "seed \(seed): raw rate")
        #expect(same(a.burstFillBytesPerHour, b.burstFillBytesPerHour), "seed \(seed): burst rate")
        #expect(abs(a.burstFellBytes - b.burstFellBytes) <= 1e-3 * gib, "seed \(seed): burst fall")
    }
    #expect(compared >= generatedCases / 2)
}

// MARK: Property 1: critical needs evidence

/// A fall younger than fifteen minutes of watching publishes nothing positive, whatever its
/// pace, whatever came before that was not a fall, and however the watching was interrupted.
@Test func aFallYoungerThanTheFastWindowIsNeverAFill() {
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var events: [Event] = []
        // Before: any length of history that does not fall, from a cold start to hours.
        for _ in 0..<Int(random.between(0, 5)) {
            events.append(.watch(seconds: random.ticks(30, 5400), pace: -random.between(0, 40)))
            if random.chance(0.4) { events.append(.unwatched(seconds: random.seconds(gap + 1, 6 * 3600), drop: random.between(-20, 60))) }
        }
        var timeline = Timeline(free: random.between(100, 900), events)
        let before = timeline.samples.count
        // The fall: under fifteen minutes of watching in all, interrupted at random.
        var left = random.ticks(30, fast - Timeline.tick)
        let pace = random.between(20, 290)
        while left > 0 {
            let piece = min(left, random.ticks(5, 400))
            switch Int(random.between(0, 6)) {
            case 0:
                timeline.play(.unwatched(seconds: random.seconds(gap + 1, 4 * 3600), drop: random.between(-10, 60)))
                continue
            case 1:
                let seconds = min(left, random.seconds(gap + 1, 400))
                timeline.play(.stall(seconds: seconds, pace: pace))
                left -= seconds
                continue
            case 2: timeline.play(.watch(seconds: piece, pace: pace, probe: false))
            default: timeline.play(.watch(seconds: piece, pace: pace))
            }
            left -= piece
        }
        for index in before..<timeline.samples.count {
            let state = timeline.state(at: index)
            #expect((state.fillBytesPerHour ?? 0) <= 1e-3 * gib,
                    "seed \(seed), sample \(index): published \((state.fillBytesPerHour ?? 0) / gib) GiB/h")
            #expect(state.hoursToFull == nil, "seed \(seed), sample \(index)")
        }
    }
}

/// Two minutes after free space stops falling, nothing positive is published, whatever the
/// history. No fall that stopped is a fill.
@Test func aFallThatStoppedPublishesNothingPositive() {
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var events = randomEvents(&random)
        events.append(.watch(seconds: random.ticks(60, 7200), pace: random.between(30, 290)))
        events.append(.watch(seconds: gap + Timeline.tick + random.ticks(0, 900), pace: -random.between(0, 5)))
        let state = Timeline(free: freeFarFromFloors, events).state()
        #expect(state.diskProbe == .fresh, "seed \(seed)")
        #expect((state.fillBytesPerHour ?? 0) <= 1e-3 * gib, "seed \(seed): published \((state.fillBytesPerHour ?? 0) / gib) GiB/h")
        #expect(state.hoursToFull == nil, "seed \(seed)")
    }
}

// MARK: Property 2: a fast fall is never silent

/// A steady fall at a critical pace, watched for twenty minutes in all, is critical, whatever
/// came before and however the watching was interrupted: sleeps and restarts of any length
/// with any jump across them, a starved sampler, probe outages. Time awake without a reading
/// (up to five minutes at a stretch here) can add its own length: the stretch that proves the
/// fall fifteen minutes old has to start and end on readings.
@Test func aCriticalFallWatchedForTwentyMinutesIsCritical() {
    let unread = 300.0
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var timeline = Timeline(free: random.between(150, 900), Array(randomEvents(&random).prefix(Int(random.between(0, 6)))))
        timeline.free = random.between(150, 900)
        timeline.play(.watch(seconds: 2 * Timeline.tick, pace: 0))
        // Fast enough to be critical with free space as it is when the fall begins, so it is at the end.
        let pace = timeline.free / rules.diskCriticalHoursToFull * random.between(1.05, 2.5)
        // Twenty minutes, the longest time without a reading, and the slack a stretch may start short by.
        var left = fast + step + unread + gap + 4 * Timeline.tick
        // After time without a reading, a reading: two such stretches side by side are one
        // longer than a stretch can bridge, which is another test's subject.
        var unreadBefore = false
        while left > 0 {
            let piece = min(left, random.ticks(5, 600))
            switch unreadBefore ? 9 : Int(random.between(0, 7)) {
            case 0:
                timeline.play(.unwatched(seconds: random.seconds(gap + 1, 6 * 3600), drop: random.between(-5, 5)))
                unreadBefore = true
                continue
            case 1:
                let seconds = min(left, random.seconds(gap + 1, unread))
                timeline.play(.stall(seconds: seconds, pace: pace))
                left -= seconds
                continue
            case 2:
                let blind = min(piece, unread - Timeline.tick)
                timeline.play(.watch(seconds: blind, pace: pace, probe: false))
                left -= blind
                unreadBefore = true
                continue
            default: timeline.play(.watch(seconds: piece, pace: pace))
            }
            unreadBefore = false
            left -= piece
        }
        // The present: two minutes watched since any interruption.
        timeline.play(.watch(seconds: gap + 2 * Timeline.tick, pace: pace))
        guard timeline.free > rules.diskLowGiB else { continue }
        let state = timeline.state()
        #expect(state.disk == .critical, "seed \(seed): \(state.disk), \(timeline.free) GiB free at \(pace) GiB/h")
        #expect((state.fillBytesPerHour ?? 0) >= 0.98 * pace * gib, "seed \(seed): published \((state.fillBytesPerHour ?? 0) / gib) of \(pace) GiB/h")
        #expect((state.hoursToFull ?? 99) < rules.diskCriticalHoursToFull, "seed \(seed)")
    }
}

/// The floors act on the last reading at once: cold, in the middle of anything, and while the
/// probe is stale or nobody has sampled for ten minutes.
@Test func theFloorsActOnTheLastReadingWhateverElseIsKnown() {
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var timeline = Timeline(free: random.between(1, 400), Array(randomEvents(&random).prefix(Int(random.between(0, 5)))))
        timeline.free = random.between(1, 120)
        timeline.play(.watch(seconds: Timeline.tick, pace: 0))
        let free = timeline.free
        if random.chance(0.5) { timeline.play(.watch(seconds: random.ticks(5, 1800), pace: 0, probe: false)) }
        for later: Double in [0.0, 600] {
            let state = timeline.state(later: later)
            if free < rules.diskCriticalGiB {
                #expect(state.disk == .critical, "seed \(seed): \(free) GiB free, \(later) s later")
            } else if free < rules.diskLowGiB {
                #expect(state.disk != .ok, "seed \(seed): \(free) GiB free, \(later) s later")
            }
        }
    }
}

// MARK: The long scale

/// A fall of an hour or less never publishes a positive rate once it is not critical, so an
/// hour's build never raises `low`; a fill that goes on is published by 122 minutes.
@Test func anHoursBuildIsNotAFillAndALongerOneIs() {
    for seed in 0..<UInt64(60) {
        var random = Random(state: seed)
        let pace = random.between(5, 60)
        let quiet = random.ticks(0, 3 * 3600)
        let build = random.ticks(600, 3600)
        var timeline = Timeline(free: 400, [.watch(seconds: quiet, pace: 0)])
        if random.chance(0.3) { timeline.play(.unwatched(seconds: random.seconds(gap + 1, 3600), drop: 0)) }
        timeline.play(.watch(seconds: build, pace: pace))
        timeline.play(.watch(seconds: 2 * 3600, pace: 0))
        for index in stride(from: 0, to: timeline.samples.count, by: 24) {
            let state = timeline.state(at: index)
            #expect((state.fillBytesPerHour ?? 0) <= 1e-3 * gib && state.diskUnheld == .ok,
                    "seed \(seed): a \(Int(build)) s build at \(pace) GiB/h published \((state.fillBytesPerHour ?? 0) / gib) at sample \(index)")
        }
    }
    // 400 GiB falling 22 GiB an hour, warm and cold: `low` between 62 and 122 minutes in.
    for quiet: Double in [0.0, 600, 2 * 3600] {
        let timeline = Timeline(free: 400, [.watch(seconds: quiet, pace: 0), .watch(seconds: 3 * 3600, pace: 22)])
        let began = Timeline.start + quiet
        let states = timeline.samples.indices.filter { $0 % 12 == 0 }.map { (timeline.samples[$0].ts - began, timeline.state(at: $0)) }
        let raised = states.first { $0.1.disk == .low }?.0 ?? .infinity
        let earliest = quiet == 0 ? long + hour - Timeline.tick : long
        #expect(raised >= earliest && raised <= long + hour + 60, "after \(Int(quiet)) s quiet, raised \(raised) s into the fill")
        #expect(states.filter { $0.0 >= raised }.allSatisfy { $0.1.disk == .low })
        let end = timeline.state()
        #expect(abs((end.fillBytesPerHour ?? 0) - 22 * gib) < 0.01 * gib)
    }
}

// MARK: Property 3: unwatched is not failing

/// A probe outage beside unwatched time (a restart in the middle of one) joins no evidence:
/// twenty minutes at a critical pace before it never make a rate after it, with the readings
/// that follow unchanged or falling, until twenty minutes have been watched again.
@Test func nothingJoinsAcrossAnOutageBesideUnwatchedTime() {
    for outage: Double in [gap + 5, 600, 3600] {
        for down: Double in [gap + 1, 600, 4 * 3600] {
            for pace: Double in [0.0, 200] {
                var timeline = Timeline(free: 300, [
                    .watch(seconds: 1800, pace: 0), .watch(seconds: 1200, pace: 200),
                    .watch(seconds: outage, pace: 0, probe: false), .unwatched(seconds: down, drop: 0),
                ])
                let label: Comment = "outage \(Int(outage)) s, down \(Int(down)) s, then \(pace) GiB/h"
                #expect(timeline.state().fillBytesPerHour == nil, label)
                #expect(timeline.state().disk != .critical, label)
                timeline.play(.watch(seconds: fast + step - 2 * Timeline.tick, pace: pace))
                for index in timeline.samples.indices.suffix(Int((fast + step) / Timeline.tick) - 2) {
                    let state = timeline.state(at: index)
                    #expect(state.disk != .critical && (state.fillBytesPerHour ?? 0) <= 0, "\(label), sample \(index)")
                }
                // The same outage with the sampler running throughout is no different.
                let watched = Timeline(free: 300, [
                    .watch(seconds: 1800, pace: 0), .watch(seconds: 1200, pace: 200),
                    .watch(seconds: outage + 600, pace: 0, probe: false), .watch(seconds: Timeline.tick, pace: 0),
                ])
                #expect(watched.state().disk != .critical && (watched.state().fillBytesPerHour ?? 0) <= 0, label)
            }
        }
    }
}

/// A starved sampler that proves the Mac awake is not a sleep: the fall across it is real time
/// and real fall, the present reaches through it, and a critical fill stays critical. The same
/// gap unproven is unwatched: the present waits two minutes, and no rate uses the fall across.
@Test func aStarvedSamplerIsNotASleep() {
    let filling: [Event] = [.watch(seconds: 600, pace: 0), .watch(seconds: 1500, pace: 200)]
    var starved = Timeline(free: 400, filling)
    starved.play(.stall(seconds: 209, pace: 200))
    let state = starved.state()
    #expect(state.disk == .critical)
    #expect(abs((state.fillBytesPerHour ?? 0) - 200 * gib) < 0.5 * gib)

    var slept = Timeline(free: 400, filling)
    slept.play(.unwatched(seconds: 209, drop: 200 * 209 / 3600))
    #expect(slept.state().fillBytesPerHour == nil, "the present has not been watched yet")
    slept.play(.watch(seconds: gap + Timeline.tick, pace: 200))
    #expect(slept.state().disk == .critical)
    #expect(abs((slept.state().fillBytesPerHour ?? 0) - 200 * gib) < 0.5 * gib)

    // Starved again and again, three minutes in every four: still a fill, still called.
    var hungry = Timeline(free: 400, [.watch(seconds: 600, pace: 0)])
    for _ in 0..<12 {
        hungry.play(.stall(seconds: 180, pace: 200))
        hungry.play(.watch(seconds: 60, pace: 200))
    }
    #expect(hungry.state().disk == .critical)
}

/// The same, through the sampler's own proof.
@Test func aLateTickIsWatchedOnlyWhenTheClocksProveTheMacAwake() throws {
    // The live daemon's sampler skipped up to 209 s under load 500. A tick that late, with the
    // awake clock having kept up and no wake since, is watching: a critical fill stays critical
    // through it. The same gap with the awake clock stopped, or a wake on record, is a sleep:
    // the forecast waits for two watched minutes.
    for (name, sleptSeconds, woke) in [("starved", UInt64(0), false), ("asleep by the clocks", UInt64(209), false),
                                       ("woke on the kernel's record", UInt64(0), true)] {
        let fixture = try SamplerFixture()
        defer { fixture.close() }
        func tick(_ offset: UInt64, awake: UInt64, wokeAt: Double = 0) {
            var reading = SystemReading(mono: offset * 1_000_000_000, cpuBusy: 0, cpuTotal: 0, gpuDevice: 0, gpuTimeByPid: [:],
                                        diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "",
                                        netRx: 0, netTx: 0, netIface: "", linkMbps: 0, wifi: false)
            reading.wakefulness = Wakefulness(continuous: offset * 1_000_000_000, awake: awake * 1_000_000_000, wokeAt: wokeAt)
            fixture.daemon.tick(reading: reading, now: fixture.start + Double(offset), source: fixture.kernel,
                                readVolume: { _ in VolumeSpace(freeBytes: UInt64((400 - Double(offset) / 3600 * 200) * gib), totalBytes: 1000 << 30, usedPercent: 0) })
        }
        for offset in stride(from: UInt64(0), through: 1500, by: 5) { tick(offset, awake: offset) }
        #expect(fixture.daemon.detector.pressure(at: fixture.start + 1500).disk == .critical, "\(name)")
        tick(1709, awake: 1709 - sleptSeconds, wokeAt: woke ? fixture.start + 1700 : 0)
        let late = fixture.daemon.detector.pressure(at: fixture.start + 1709)
        if sleptSeconds == 0, !woke {
            #expect(late.disk == .critical && abs((late.fillBytesPerHour ?? 0) - 200 * gib) < gib, "\(name)")
        } else {
            #expect(late.fillBytesPerHour == nil, "\(name): the present has not been watched")
            for offset in stride(from: UInt64(1714), through: 1709 + 125, by: 5) {
                tick(offset, awake: offset - sleptSeconds, wokeAt: woke ? fixture.start + 1700 : 0)
            }
            #expect(fixture.daemon.detector.pressure(at: fixture.start + 1709 + 125).disk == .critical, "\(name)")
        }
    }
}

// MARK: Property 5: sleep does not expire a hold

/// The detector's part of an evaluation, as `Detector.fold` does it: the level and the clear
/// time move only on a watched evaluation. A late tick closes every minute it skipped, each
/// evaluated at its own time against samples that already include the tick.
private struct Folds {
    var level: SystemState.Disk?
    var clear: DiskClear?
    var changes: [(at: Double, to: SystemState.Disk)] = []
    private var minute: Int64?

    mutating func run(_ timeline: Timeline) {
        for index in timeline.samples.indices {
            let current = Int64(timeline.samples[index].ts) / 60 * 60
            guard var closing = minute else {
                minute = current
                continue
            }
            while closing < current {
                closing += 60
                let state = Rules.systemState(RuleInput(now: Double(closing), samples: Array(timeline.samples[...index]), folds: [],
                                                        kinds: [:], drivers: [:], ncpu: 16, ramBytes: 128 << 30,
                                                        tickSeconds: Timeline.tick, rules: rules, previousDisk: level, diskClear: clear))
                guard state.diskWatched else { continue }
                if let level, level != state.disk { changes.append((Double(closing), state.disk)) }
                level = state.disk
                clear = state.diskClear
            }
            minute = current
        }
    }
}

/// A forecast `low`, then the fill stops. With no sleep the level holds for thirty minutes of
/// clear forecast and is released. A sleep of any length, anywhere, changes neither the two
/// level changes nor the watched time the hold lasted; nor does a probe outage release it.
@Test func aHoldLastsThirtyWatchedMinutesWhateverSleepsBetween() {
    let fill: [Event] = [.watch(seconds: 2.5 * 3600, pace: 22)]
    var plain = Folds()
    plain.run(Timeline(free: 400, fill + [.watch(seconds: 3600, pace: 0)]))
    #expect(plain.changes.map(\.to) == [.low, .ok])
    let stopped = Timeline.start + 2.5 * 3600
    let held = (plain.changes.last?.at ?? 0) - stopped
    #expect(held >= rules.diskClearSeconds && held <= rules.diskClearSeconds + gap + 120, "held \(held) s")

    for seed in 0..<UInt64(40) {
        var random = Random(state: seed)
        let before = random.ticks(0, 1700)
        let asleep = random.seconds(gap + 1, 30 * 3600)
        var folds = Folds()
        folds.run(Timeline(free: 400, fill + [.watch(seconds: before, pace: 0), .unwatched(seconds: asleep, drop: random.between(-20, 20)),
                                              .watch(seconds: 3600, pace: 0)]))
        #expect(folds.changes.map(\.to) == [.low, .ok], "seed \(seed): \(folds.changes)")
        let watchedHold = (folds.changes.last?.at ?? 0) - stopped - asleep
        #expect(watchedHold >= rules.diskClearSeconds - 60 && watchedHold <= held + gap + 60, "seed \(seed): held \(watchedHold) s of watching")
    }

    // An hour of failed probes after the fill stops: still held, the probe stale beside it.
    var blind = Folds()
    let outage = Timeline(free: 400, fill + [.watch(seconds: 600, pace: 0), .watch(seconds: 3600, pace: 0, probe: false)])
    blind.run(outage)
    #expect(blind.changes.map(\.to) == [.low])
    let state = outage.state(previous: blind.level, clear: blind.clear)
    #expect(state.disk == .low && state.diskProbe == .stale && state.diskReport == "low")
}

/// A fill that goes on across a sleep keeps its level: no change on waking, none while asleep.
@Test func anOngoingFillChangesNoLevelAcrossASleep() {
    for asleep: Double in [gap + 1, 600, 3 * 3600, 26 * 3600] {
        var folds = Folds()
        let timeline = Timeline(free: 400, [.watch(seconds: 2.5 * 3600, pace: 22), .unwatched(seconds: asleep, drop: 0),
                                            .watch(seconds: 3600, pace: 22)])
        folds.run(timeline)
        #expect(folds.changes.map(\.to) == [.low], "asleep \(Int(asleep)) s: \(folds.changes)")
        #expect(abs((timeline.state().fillBytesPerHour ?? 0) - 22 * gib) < 0.01 * gib)
    }
}
