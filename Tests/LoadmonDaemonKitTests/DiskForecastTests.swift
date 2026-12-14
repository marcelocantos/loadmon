// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// The properties of docs/disk-forecast.md, checked on generated histories (🎯T76). A history is
// built from what happened: watching, a sleep, a starved sampler, a failing probe, a cliff. What
// each property expects comes from those events, never from the forecast's own rules for
// choosing readings: the generator keeps the true fall at every sample, read or not, and each
// family of histories is one whose right answer is known by how it was made. Every case names
// its seed.

private let gib = Double(1 << 30)
private let rules = RuleConfig()
private let gap = rules.diskGapSeconds
private let bridge = rules.diskSustainStepSeconds
private let fast = rules.diskFastSustainSeconds
private let hour = rules.diskProjectionSeconds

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
    /// Whole seconds, as the sampler's timestamps are.
    mutating func seconds(_ low: Double, _ high: Double) -> Double { between(low, high).rounded() }
    /// A whole number of ticks.
    mutating func ticks(_ low: Double, _ high: Double) -> Double { (between(low, high) / Timeline.tick).rounded() * Timeline.tick }
}

/// What happened, one step at a time. Paces are GiB an hour (negative: free space rising).
private enum Event {
    /// Sampled every tick. `probe` false: the volume probe fails throughout.
    case watch(seconds: Double, pace: Double, probe: Bool = true)
    /// The Mac sleeps, for any time at all, and free space is `drop` GiB lower when it wakes.
    case asleep(seconds: Double, drop: Double)
    /// No samples and nothing recorded about why, as in rows from an older build.
    case unrecorded(seconds: Double, drop: Double)
    /// No samples while the Mac is awake (a starved sampler, a restart), free space falling.
    case stall(seconds: Double, pace: Double)
    /// Free space `gib` lower by the next tick.
    case cliff(gib: Double)
}

/// A history as the sampler would have recorded it, and the truth it was recorded from.
private struct Timeline {
    static let tick = 5.0
    static let start = 1_800_000_000.0

    /// The truth at one sample, read or not: seconds awake so far, and GiB fallen while awake.
    struct Truth {
        var ts: Double
        var awake: Double
        var fell: Double
    }

    var samples: [SysPoint] = []
    var truth: [Truth] = []
    var now = Timeline.start
    var free: Double
    private var awake = 0.0
    private var fell = 0.0
    private var reported: Double

    init(free: Double) {
        self.free = free
        reported = free
        sample(measured: true, since: .plain)
    }

    init(free: Double, _ events: [Event]) {
        self.init(free: free)
        for event in events { play(event) }
    }

    private mutating func sample(measured: Bool, since: Watching) {
        if measured { reported = free }
        truth.append(Truth(ts: now, awake: awake, fell: fell))
        samples.append(SysPoint(ts: now, cpu: 10, mem: 50, memPressure: 1, swapBytes: 0,
                                diskFreeBytes: UInt64(max(0, reported) * gib), diskMeasured: measured, since: since))
    }

    /// Free space falls `gib` while the Mac is awake.
    private mutating func fall(_ gib: Double) {
        let next = max(1, free - gib)
        fell += free - next
        free = next
    }

    mutating func play(_ event: Event) {
        switch event {
        case let .watch(seconds, pace, probe):
            var left = seconds
            while left > 0 {
                now += Timeline.tick
                awake += Timeline.tick
                fall(pace * Timeline.tick / 3600)
                left -= Timeline.tick
                sample(measured: probe, since: .plain)
            }
        case let .asleep(seconds, drop):
            now += seconds
            free = max(1, free - drop)
            sample(measured: true, since: .slept)
        case let .unrecorded(seconds, drop):
            now += seconds
            free = max(1, free - drop)
            sample(measured: true, since: .plain)
        case let .stall(seconds, pace):
            now += seconds
            awake += seconds
            fall(pace * seconds / 3600)
            sample(measured: true, since: .awake)
        case let .cliff(gib):
            now += Timeline.tick
            awake += Timeline.tick
            fall(gib)
            sample(measured: true, since: .plain)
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

    /// The fastest the disk truly fell, in GiB an hour of awake time, over any stretch between
    /// two samples that ends in `ending` (awake seconds before sample `index`) and is from
    /// `grain` to `grain + bridge` long. Every sample counts, read or not: this asks the truth,
    /// not the readings. Nil when no two samples are placed so.
    func fastest(grain: Double, ending: ClosedRange<Double>, before index: Int) -> Double? {
        let last = truth[index]
        var best: Double?
        for end in stride(from: index, through: 0, by: -1) {
            let back = last.awake - truth[end].awake
            if back > ending.upperBound { break }
            guard back >= ending.lowerBound else { continue }
            for start in stride(from: end - 1, through: 0, by: -1) {
                let seconds = truth[end].awake - truth[start].awake
                if seconds > grain + bridge { break }
                guard seconds >= grain else { continue }
                let pace = (truth[end].fell - truth[start].fell) / seconds * 3600
                best = max(best ?? pace, pace)
            }
        }
        return best
    }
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

/// A random history: quiet, slow and fast falls, rises, cliffs, sleeps long and short with a
/// jump across them, stalls, probe outages, from a cold start or after hours.
private func randomEvents(_ random: inout Random) -> [Event] {
    var events: [Event] = []
    for _ in 0..<Int(random.between(3, 14)) {
        switch Int(random.between(0, 11)) {
        case 0, 1: events.append(.watch(seconds: random.ticks(60, 5400), pace: 0))
        case 2: events.append(.watch(seconds: random.ticks(300, 9000), pace: random.between(2, 30)))
        case 3, 4: events.append(.watch(seconds: random.ticks(60, 2700), pace: random.between(40, 280)))
        case 5: events.append(.watch(seconds: random.ticks(60, 1800), pace: -random.between(5, 200)))
        case 6: events.append(.asleep(seconds: random.seconds(1, 8 * 3600), drop: random.between(-30, 40)))
        case 7: events.append(.asleep(seconds: random.seconds(1, gap), drop: random.between(-30, 40)))
        case 8: events.append(.stall(seconds: random.seconds(gap + 1, 500), pace: random.between(0, 250)))
        case 9: events.append(.watch(seconds: random.ticks(10, 900), pace: random.between(0, 250), probe: false))
        default: events.append(.cliff(gib: random.between(1, 40)))
        }
        // A probe outage beside a sleep has its own test; keep readings between them here, so
        // the forecast's curve is the truth's.
        if case .watch(_, _, false) = events.last! { events.append(.watch(seconds: 15, pace: 0)) }
        if case .asleep = events.last! { events.append(.watch(seconds: 15, pace: 0)) }
    }
    return events
}

private let generatedCases = 160
/// So much free space that no generated pace reaches a level and no floor is near: a rate then
/// depends on the curve alone.
private let freeFarFromLevels = 200_000.0

// MARK: What any published rate proves

/// Whatever happened: with no fresh reading nothing is published; Sentinel, reading the rate,
/// never reaches a level the forecast did not; and a positive rate is no faster than the disk
/// truly fell, at one of the forecast's grains, both over its newest stretch and over one that
/// ended as long ago as that grain requires. So it never outruns the present, and never speaks
/// of a fall younger than fifteen minutes.
@Test func aPublishedRateIsNoFasterThanTheDiskTrulyFell() {
    var positive = 0
    var critical = 0
    let scales = DiskForecast.scales(rules)
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        // Free space where the generated paces straddle both levels.
        let timeline = Timeline(free: random.between(250, 2500), randomEvents(&random))
        var points = (0..<14).map { _ in Int(random.between(0, Double(timeline.samples.count))) }
        points.append(timeline.samples.count - 1)
        for index in points {
            let state = timeline.state(at: index)
            let label: Comment = "seed \(seed), sample \(index)"
            let read = timeline.samples[...index].last { $0.diskMeasured }
            guard let read, timeline.samples[index].ts - read.ts <= gap else {
                #expect(state.fillBytesPerHour == nil && state.rawFillBytesPerHour == nil && state.burstFillBytesPerHour == nil, label)
                #expect(state.diskProbe != .fresh, label)
                continue
            }
            let free = Double(read.diskFreeBytes) / gib
            #expect(sentinel(free: free, rate: state.fillBytesPerHour) <= severity(state.diskUnheld), label)
            guard let rate = state.fillBytesPerHour.map({ $0 / gib }), rate > 0 else { continue }
            positive += 1
            if free / rate < rules.diskCriticalHoursToFull { critical += 1 }
            let slack = 1e-6 * max(1, rate) + 0.01
            let backed = scales.contains { scale in
                let newest = timeline.fastest(grain: scale.grain, ending: 0...0, before: index) ?? -.infinity
                let old = timeline.fastest(grain: scale.grain, ending: scale.lasted...(scale.lasted + scale.grain + bridge), before: index)
                    ?? -.infinity
                return rate <= newest + slack && rate <= old + slack
            }
            #expect(backed, "\(label): published \(rate) GiB/h")
        }
    }
    // The generator must reach the cases the property is about.
    #expect(positive >= 40 && critical >= 10, "\(positive) positive rates, \(critical) critical")
}

/// Property 4. The jump in free space across a sleep, and how long it lasted, change no rate:
/// not the published one, the raw line or the burst. Nor does a sleep of a few seconds.
@Test func noRateDependsOnWhatHappenedAsleep() {
    var compared = 0
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var events = randomEvents(&random)
        // End watching, so the present exists and the rates are not all nil.
        events.append(.watch(seconds: random.ticks(130, 1500), pace: random.between(0, 250)))
        guard events.contains(where: { if case .asleep = $0 { return true } else { return false } }) else { continue }
        var other = Random(state: seed ^ 0xA5A5)
        let changed = events.map { event -> Event in
            guard case .asleep = event else { return event }
            return .asleep(seconds: other.chance(0.5) ? other.seconds(1, gap) : other.seconds(gap, 3 * 24 * 3600),
                           drop: other.between(-200, 400))
        }
        let a = Timeline(free: freeFarFromLevels, events).state()
        let b = Timeline(free: freeFarFromLevels, changed).state()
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

/// A drop across a sleep is never a burst and never a rate, however short the sleep, however
/// far free space fell, flat before and after. The same gap with nothing recorded about it is
/// watched time when it is at most two minutes (a late tick in an old row), and then the drop
/// is real; longer, it is unwatched.
@Test func aDropAcrossASleepIsNeverABurstOrARate() {
    for seed in 0..<UInt64(60) {
        var random = Random(state: seed)
        let asleep = random.chance(0.6) ? random.seconds(1, gap) : random.seconds(gap, 6 * 3600)
        var timeline = Timeline(free: 400, [.watch(seconds: random.ticks(600, 3600), pace: 0),
                                            .asleep(seconds: asleep, drop: random.between(31, 250))])
        for _ in 0..<Int(random.between(1, 120)) {
            timeline.play(.watch(seconds: Timeline.tick, pace: 0))
            let state = timeline.state()
            #expect(state.diskUnheld == .ok && state.burstFellBytes == 0 && (state.fillBytesPerHour ?? 0) <= 0,
                    "seed \(seed): asleep \(Int(asleep)) s")
        }
    }
    let unrecorded = Timeline(free: 400, [.watch(seconds: 1800, pace: 0), .unrecorded(seconds: gap + 5, drop: 40),
                                          .watch(seconds: 60, pace: 0)]).state()
    #expect(unrecorded.diskUnheld == .ok && unrecorded.burstFellBytes == 0)
    let late = Timeline(free: 400, [.watch(seconds: 1800, pace: 0), .unrecorded(seconds: gap, drop: 40), .watch(seconds: 60, pace: 0)]).state()
    #expect(late.burstFellBytes == 40 * gib && late.projection == .burst)
}

// MARK: Property 1: critical needs evidence

/// A fall younger than fifteen minutes of watching publishes nothing positive, whatever its
/// pace, whatever came before that was not a fall, however the watching was interrupted, and
/// wherever the history ends: in a sleep, a stall or an outage as much as in plain watching.
@Test func aFallYoungerThanFifteenMinutesIsNeverAFill() {
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var events: [Event] = []
        // Before: any length of history that does not fall, from a cold start to hours.
        for _ in 0..<Int(random.between(0, 5)) {
            events.append(.watch(seconds: random.ticks(30, 5400), pace: -random.between(0, 40)))
            if random.chance(0.4) { events.append(.asleep(seconds: random.seconds(1, 6 * 3600), drop: random.between(-20, 60))) }
        }
        var timeline = Timeline(free: random.between(100, 900), events)
        let before = timeline.samples.count
        // The fall: under fifteen minutes awake in all, interrupted at random, cliffs included.
        var left = random.ticks(30, fast - Timeline.tick)
        let pace = random.between(20, 290)
        while left > 0 {
            let piece = min(left, random.ticks(5, 400))
            switch Int(random.between(0, 7)) {
            case 0:
                timeline.play(.asleep(seconds: random.seconds(1, 4 * 3600), drop: random.between(-10, 60)))
                continue
            case 1:
                let seconds = min(left, random.seconds(gap + 1, 400))
                timeline.play(.stall(seconds: seconds, pace: pace))
                left -= seconds
                continue
            case 2: timeline.play(.watch(seconds: piece, pace: pace, probe: false))
            case 3:
                timeline.play(.cliff(gib: random.between(1, 25)))
                left -= Timeline.tick
                continue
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

/// A steady fall that stops is seen to stop. After any history that was not a fall, a fall at a
/// steady pace for any time, then at least two minutes in which free space does not fall:
/// nothing positive is published, at that moment or at any later one.
@Test func aSteadyFallThatStoppedPublishesNothingPositive() {
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var events: [Event] = []
        for _ in 0..<Int(random.between(0, 4)) {
            events.append(.watch(seconds: random.ticks(30, 5400), pace: -random.between(0, 40)))
            if random.chance(0.3) { events.append(.asleep(seconds: random.seconds(1, 6 * 3600), drop: random.between(-20, 60))) }
        }
        events.append(.watch(seconds: random.ticks(60, 3 * 3600), pace: random.between(5, 290)))
        var timeline = Timeline(free: 2000, events)
        timeline.play(.watch(seconds: gap + Timeline.tick, pace: 0))
        for _ in 0..<40 {
            let state = timeline.state()
            #expect(state.diskProbe == .fresh, "seed \(seed)")
            #expect((state.fillBytesPerHour ?? 0) <= 1e-3 * gib && state.hoursToFull == nil && state.diskUnheld == .ok,
                    "seed \(seed): published \((state.fillBytesPerHour ?? 0) / gib) GiB/h, \(Int(timeline.now - Timeline.start)) s in")
            timeline.play(.watch(seconds: random.ticks(5, 900), pace: -random.between(0, 3)))
        }
    }
}

// MARK: Property 2: a fast fall is never silent

/// A steady fall at a critical pace is critical once it has been watched for twenty-two
/// minutes in all, whatever came before and however the watching was interrupted: sleeps of any
/// length with any jump across them, a starved sampler and probe outages of up to five minutes
/// each, as many as there are and wherever they fall, the last moment included. Only a sleep
/// makes it wait: two minutes of watching after waking.
@Test func aCriticalFallWatchedForTwentyTwoMinutesIsCritical() {
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var timeline = Timeline(free: random.between(150, 900), Array(randomEvents(&random).prefix(Int(random.between(0, 6)))))
        timeline.free = random.between(150, 900)
        timeline.play(.watch(seconds: 2 * Timeline.tick, pace: 0))
        // Fast enough to be critical with free space as it is when the fall begins, so it is at the end.
        let pace = timeline.free / rules.diskCriticalHoursToFull * random.between(1.05, 2.5)
        // Fifteen minutes old, a stretch of the finest grain before that, and the most a
        // stretch may start early by.
        var left = fast + gap + bridge + 2 * Timeline.tick
        // The most without a reading at a stretch: one stall or outage, not two side by side.
        var unread = false
        var woke = Double.infinity
        while left > 0 {
            let piece = min(left, random.ticks(5, 600))
            switch unread ? 9 : Int(random.between(0, 7)) {
            case 0:
                timeline.play(.asleep(seconds: random.seconds(1, 6 * 3600), drop: random.between(-5, 5)))
                woke = 0
                unread = true
                continue
            case 1:
                let seconds = min(left, random.seconds(gap + 1, bridge))
                timeline.play(.stall(seconds: seconds, pace: pace))
                left -= seconds
                woke += seconds
                unread = true
                continue
            case 2:
                let blind = min(piece, bridge - Timeline.tick)
                timeline.play(.watch(seconds: blind, pace: pace, probe: false))
                timeline.play(.watch(seconds: Timeline.tick, pace: pace))
                left -= blind + Timeline.tick
                woke += blind + Timeline.tick
                unread = true
                continue
            default: timeline.play(.watch(seconds: piece, pace: pace))
            }
            unread = false
            woke += piece
            left -= piece
        }
        guard timeline.free > rules.diskLowGiB else { continue }
        if woke < gap + Timeline.tick {
            // It ended just after a sleep: two minutes of watching, and then it is called.
            timeline.play(.watch(seconds: gap + Timeline.tick, pace: pace))
        }
        let state = timeline.state()
        #expect(state.disk == .critical, "seed \(seed): \(state.disk), \(timeline.free) GiB free at \(pace) GiB/h")
        #expect((state.fillBytesPerHour ?? 0) >= 0.98 * pace * gib, "seed \(seed): published \((state.fillBytesPerHour ?? 0) / gib) of \(pace) GiB/h")
        #expect((state.hoursToFull ?? 99) < rules.diskCriticalHoursToFull, "seed \(seed)")
    }
}

/// A fast fill that arrives in lumps is called too. Writes of one size at one interval, each
/// under the burst rule's 30 GiB and flat between, averaging a critical pace: critical once
/// the fall has lasted as long as the grain of its lumps requires, and it stays critical
/// between the writes. The published rate is no more than the true average.
@Test func aFastFillInLumpsIsCritical() {
    var called = 0
    let scales = DiskForecast.scales(rules)
    for seed in 0..<UInt64(120) {
        var random = Random(state: seed)
        // A grain, and an interval between writes that every stretch of it holds one of, and
        // that some stretch of the next finer grain does not.
        let scale = scales[Int(random.between(0, 4))]
        let every = random.ticks(scale.grain / 2 + 3 * Timeline.tick, scale.grain - Timeline.tick)
        // One write in each stretch of that grain is a critical pace even at the start.
        let most = 29 / ((scale.grain + Timeline.tick) / 3600) * rules.diskCriticalHoursToFull / 1.15
        let free = random.between(150, min(900, most))
        guard free < most else { continue }
        let size = free / rules.diskCriticalHoursToFull * (scale.grain + Timeline.tick) / 3600 * random.between(1.1, 1.15)
        var timeline = Timeline(free: free, [.watch(seconds: random.ticks(0, 3600), pace: 0)])
        let lumps = Int(((scale.lasted + scale.grain + bridge) / every).rounded(.up)) + 2
        for _ in 0..<lumps {
            timeline.play(.cliff(gib: size))
            timeline.play(.watch(seconds: every - Timeline.tick, pace: 0))
        }
        guard timeline.free > rules.diskLowGiB + 2 * size else { continue }
        called += 1
        let average = size / every * 3600
        // Through two more lumps: critical at every tick, between the writes as on them.
        for _ in 0..<2 {
            timeline.play(.cliff(gib: size))
            for _ in 0..<Int(every / Timeline.tick) - 1 {
                timeline.play(.watch(seconds: Timeline.tick, pace: 0))
                let state = timeline.state()
                #expect(state.disk == .critical, "seed \(seed): \(size) GiB every \(Int(every)) s, \(timeline.free) GiB free")
                #expect((state.fillBytesPerHour ?? 0) <= average * 1.01 * gib, "seed \(seed): published \((state.fillBytesPerHour ?? 0) / gib) of \(average)")
            }
        }
        // The writes stop. Within twice their grain, and from then on, nothing is called.
        timeline.play(.watch(seconds: 2 * scale.grain + bridge, pace: 0))
        for _ in 0..<12 {
            let state = timeline.state()
            #expect(state.diskUnheld == .ok, "seed \(seed): \(size) GiB every \(Int(every)) s at grain \(Int(scale.grain)), \(timeline.free) GiB free, still \(state.diskUnheld) at \((state.fillBytesPerHour ?? 0) / gib) GiB/h \(state.projection)")
            timeline.play(.watch(seconds: random.ticks(5, 600), pace: 0))
        }
    }
    #expect(called >= 20, "\(called) lumpy fills were fast enough to test")
}

/// The floors act on the last reading at once: cold, in the middle of anything, and while the
/// probe is stale or nobody has sampled for ten minutes.
@Test func theFloorsActOnTheLastReadingWhateverElseIsKnown() {
    for seed in 0..<UInt64(generatedCases) {
        var random = Random(state: seed)
        var timeline = Timeline(free: random.between(1, 400), Array(randomEvents(&random).prefix(Int(random.between(0, 5)))))
        timeline.free = random.between(0, 120)
        timeline.play(.watch(seconds: Timeline.tick, pace: 0))
        let free = timeline.free
        if random.chance(0.5) { timeline.play(.watch(seconds: random.ticks(5, 1800), pace: 0, probe: false)) }
        for later: Double in [0, 600] {
            let state = timeline.state(later: later)
            if free < rules.diskCriticalGiB {
                #expect(state.disk == .critical, "seed \(seed): \(free) GiB free, \(later) s later")
            } else if free < rules.diskLowGiB {
                #expect(state.disk != .ok, "seed \(seed): \(free) GiB free, \(later) s later")
            }
        }
    }
}

// MARK: The coarsest grain

/// A fall of an hour or less never publishes a positive rate once it is not critical, so an
/// hour's build never raises `low`; a fill that goes on is published by 122 minutes.
@Test func anHoursBuildIsNotAFillAndALongerOneIs() {
    let lasted = rules.diskSustainSeconds + gap
    for seed in 0..<UInt64(60) {
        var random = Random(state: seed)
        let pace = random.between(5, 60)
        let quiet = random.ticks(0, 3 * 3600)
        let build = random.ticks(600, 3600)
        var timeline = Timeline(free: 400, [.watch(seconds: quiet, pace: 0)])
        if random.chance(0.3) { timeline.play(.asleep(seconds: random.seconds(1, 3600), drop: 0)) }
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
        let earliest = quiet == 0 ? lasted + hour - Timeline.tick : lasted
        #expect(raised >= earliest && raised <= lasted + hour + 60, "after \(Int(quiet)) s quiet, raised \(raised) s into the fill")
        #expect(states.filter { $0.0 >= raised }.allSatisfy { $0.1.disk == .low })
        let end = timeline.state()
        #expect(abs((end.fillBytesPerHour ?? 0) - 22 * gib) < 0.01 * gib)
    }
}

// MARK: Property 3: asleep, failing and unknown are different things

/// A probe outage is watched time in which the disk did what it did. The readings on its two
/// sides give its true fall: one in which nothing fell is so many flat minutes, and does not
/// let the fill before it speak again; one through which the fill went on is no interruption.
@Test func anOutageIsWatchedTimeWithItsTrueFall() {
    for outage: Double in [gap + 5, 300, 600, 1800] {
        // The fill stopped when the probe did.
        var stopped = Timeline(free: 300, [.watch(seconds: 1800, pace: 0), .watch(seconds: 1500, pace: 200),
                                           .watch(seconds: outage, pace: 0, probe: false)])
        for _ in 0..<Int((gap + 30) / Timeline.tick) {
            stopped.play(.watch(seconds: Timeline.tick, pace: 0))
            let state = stopped.state()
            #expect(state.disk != .critical && (state.fillBytesPerHour ?? 0) <= 0, "stopped, outage \(Int(outage)) s")
        }
        // The fill went on through it and after. Up to ten minutes unread, a stretch takes the
        // outage in whole and the first reading back says so. After half an hour unread, the
        // only stretches long enough reach back before the fill began: it is called again once
        // it has been read for seventeen minutes.
        var going = Timeline(free: 400, [.watch(seconds: 1800, pace: 0), .watch(seconds: 1500, pace: 200),
                                         .watch(seconds: outage, pace: 200, probe: false)])
        going.play(.watch(seconds: outage <= 600 ? Timeline.tick : fast + gap + Timeline.tick, pace: 200))
        #expect(going.state().disk == .critical, "going on, outage \(Int(outage)) s")
        #expect(abs((going.state().fillBytesPerHour ?? 0) - 200 * gib) < gib, "going on, outage \(Int(outage)) s")
    }
}

/// A probe outage beside a sleep has no reading to close it. Up to five minutes of that is
/// passed over, and a fill before and after it is one fill once the present has been watched;
/// more, and what the disk did is unknown, so the curve starts again.
@Test func anOutageBesideASleepJoinsOnlyWhenShort() {
    for asleep: Double in [5, gap + 1, 4 * 3600] {
        var short = Timeline(free: 400, [.watch(seconds: 1800, pace: 0), .watch(seconds: 1500, pace: 200),
                                         .watch(seconds: 125, pace: 0, probe: false), .asleep(seconds: asleep, drop: 0)])
        #expect(short.state().fillBytesPerHour == nil, "the present has not been watched")
        short.play(.watch(seconds: gap + Timeline.tick, pace: 200))
        #expect(short.state().disk == .critical, "125 s outage, asleep \(Int(asleep)) s")

        var long = Timeline(free: 400, [.watch(seconds: 1800, pace: 0), .watch(seconds: 1500, pace: 200),
                                        .watch(seconds: bridge + 60, pace: 0, probe: false), .asleep(seconds: asleep, drop: 0)])
        long.play(.watch(seconds: fast, pace: 200))
        for index in long.samples.indices.suffix(Int(fast / Timeline.tick)) {
            let state = long.state(at: index)
            #expect(state.disk != .critical && (state.fillBytesPerHour ?? 0) <= 0, "six-minute outage, asleep \(Int(asleep)) s")
        }
    }
}

/// A starved sampler that proves the Mac awake is not a sleep: the fall across it is real time
/// and real fall, the present reaches through it, and a critical fill stays critical, however
/// often it happens. The same gap as a sleep waits two minutes, and no rate uses the fall
/// across it.
@Test func aStarvedSamplerIsNotASleep() {
    let filling: [Event] = [.watch(seconds: 600, pace: 0), .watch(seconds: 1500, pace: 200)]
    var starved = Timeline(free: 400, filling)
    starved.play(.stall(seconds: 209, pace: 200))
    let state = starved.state()
    #expect(state.disk == .critical)
    #expect(abs((state.fillBytesPerHour ?? 0) - 200 * gib) < 0.5 * gib)

    var slept = Timeline(free: 400, filling)
    slept.play(.asleep(seconds: 209, drop: 200 * 209 / 3600))
    #expect(slept.state().fillBytesPerHour == nil, "the present has not been watched yet")
    slept.play(.watch(seconds: gap + Timeline.tick, pace: 200))
    #expect(slept.state().disk == .critical)
    #expect(abs((slept.state().fillBytesPerHour ?? 0) - 200 * gib) < 0.5 * gib)

    // Starved again and again, for any time up to five minutes with one reading between.
    for seed in 0..<UInt64(40) {
        var random = Random(state: seed)
        var hungry = Timeline(free: 600, [.watch(seconds: 600, pace: 0)])
        var fallen = 0.0
        while fallen < fast + gap + bridge + 2 * Timeline.tick {
            let stall = random.seconds(gap + 1, bridge)
            hungry.play(.stall(seconds: stall, pace: 200))
            fallen += stall
            if random.chance(0.5) {
                let read = random.ticks(5, 60)
                hungry.play(.watch(seconds: read, pace: 200))
                fallen += read
            }
        }
        #expect(hungry.state().disk == .critical, "seed \(seed)")
    }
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

// MARK: Restarts: the forecast is a function of what was stored

/// A history played through the daemon's sampler and database, with the daemon stopped and
/// started again on that database at random moments: for a few seconds or minutes, the Mac
/// awake or asleep meanwhile, in the middle of a fill, an outage or a hold. A daemon that ran
/// through the same history without stopping (starved for as long, or asleep for as long) says
/// the same at every check: level, held or not, rate, free space, probe.
@Test func aRestartChangesNothingTheForecastSays() throws {
    for seed in 0..<UInt64(10) {
        var random = Random(state: seed)
        struct Step {
            var seconds: UInt64
            var pace: Double
            var probe: Bool
            /// After it: the daemon down for this long, asleep or awake.
            var down: UInt64?
            var asleep = false
        }
        var steps: [Step] = [Step(seconds: UInt64(random.ticks(600, 1500)), pace: 0, probe: true)]
        for _ in 0..<Int(random.between(4, 8)) {
            var step = Step(seconds: UInt64(random.ticks(60, 1500)), pace: random.chance(0.7) ? random.between(100, 250) : 0,
                            probe: random.chance(0.85))
            if !step.probe { step.seconds = min(step.seconds, 600) }
            if random.chance(0.6) {
                step.down = UInt64(random.seconds(0, 400))
                step.asleep = random.chance(0.3)
            }
            steps.append(step)
        }
        steps.append(Step(seconds: UInt64(random.ticks(150, 900)), pace: random.chance(0.5) ? 200 : 0, probe: true))

        func play(restarting: Bool) throws -> [String] {
            let sampler = try ReviewSampler()
            defer { sampler.close() }
            var free = 600.0
            var said: [String] = []
            for step in steps {
                sampler.run(step.seconds) { _ in
                    free = max(30, free - step.pace * 5 / 3600)
                    return step.probe ? free : nil
                }
                if let down = step.down {
                    free = max(30, free - (step.asleep ? 0 : step.pace * Double(down) / 3600))
                    if restarting {
                        try sampler.restart(down: down, asleep: step.asleep)
                    } else if step.asleep {
                        sampler.sleep(down)
                    } else {
                        sampler.stall(down)
                    }
                    // What it says on its first samples back.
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

// MARK: Property 5: only fresh, clear watching runs down a hold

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

/// A forecast `low`, then the fill stops, and the level holds for thirty minutes in which
/// readings arrive and the forecast is clear. Whatever comes between does not shorten that:
/// sleeps of any length, a starved sampler, probe outages; each adds its own length to the
/// wait and nothing to the count. The level changes exactly twice.
@Test func aHoldLastsThirtyFreshClearMinutesWhateverComesBetween() {
    let fill: [Event] = [.watch(seconds: 2.5 * 3600, pace: 22)]
    var plain = Folds()
    plain.run(Timeline(free: 400, fill + [.watch(seconds: 3600, pace: 0)]))
    #expect(plain.changes.map(\.to) == [.low, .ok])
    let stopped = Timeline.start + 2.5 * 3600
    let held = (plain.changes.last?.at ?? 0) - stopped
    #expect(held >= rules.diskClearSeconds && held <= rules.diskClearSeconds + gap + 120, "held \(held) s")

    for seed in 0..<UInt64(60) {
        var random = Random(state: seed)
        var events = fill
        // Flat readings, cut by interruptions. `fresh` is the most that can have counted when
        // each piece ends; `elapsed` is the real time since the fill stopped.
        var fresh = 0.0
        var elapsed = 0.0
        var earliest: Double?
        while fresh < rules.diskClearSeconds + 900 {
            let flat = random.ticks(60, 900)
            events.append(.watch(seconds: flat, pace: 0))
            // Thirty minutes of readings can be complete no sooner than inside this piece.
            if earliest == nil, fresh + flat >= rules.diskClearSeconds { earliest = elapsed + rules.diskClearSeconds - fresh }
            fresh += flat
            elapsed += flat
            let unread: Double
            switch Int(random.between(0, 4)) {
            case 0:
                unread = random.seconds(1, 30 * 3600)
                events.append(.asleep(seconds: unread, drop: random.between(-20, 20)))
            case 1:
                unread = random.seconds(gap + 1, 3600)
                events.append(.stall(seconds: unread, pace: 0))
            case 2:
                unread = random.ticks(gap + 5, 3600)
                events.append(.watch(seconds: unread, pace: 0, probe: false))
            default: unread = 0
            }
            elapsed += unread
        }
        events.append(.watch(seconds: 900, pace: 0))
        var folds = Folds()
        folds.run(Timeline(free: 400, events))
        #expect(folds.changes.map(\.to) == [.low, .ok], "seed \(seed): \(folds.changes)")
        let released = (folds.changes.last?.at ?? 0) - stopped
        #expect(released >= (earliest ?? .infinity), "seed \(seed): released \(released) s after the fill stopped, before thirty minutes of readings (\(earliest ?? 0) s)")
    }
}

/// The hold through an outage and out the other side: stale beside `low` for as long as the
/// probe fails, still `low` on the first reading back, and released only when the readings
/// since, with those before, make thirty minutes.
@Test func aHoldComesBackFromAnOutageWithWhatItHad() {
    for outage: Double in [gap + 5, 1800, 4 * 3600] {
        let before = 600.0
        var timeline = Timeline(free: 400, [.watch(seconds: 2.5 * 3600, pace: 22), .watch(seconds: before, pace: 0),
                                            .watch(seconds: outage, pace: 0, probe: false)])
        var folds = Folds()
        folds.run(timeline)
        #expect(folds.changes.map(\.to) == [.low], "outage \(Int(outage)) s")
        let during = timeline.state(previous: folds.level, clear: folds.clear)
        #expect(during.disk == .low && during.diskProbe == .stale && during.diskReport == "low", "outage \(Int(outage)) s")
        // Readings return. A minute short of the twenty still owed: ten were had before the outage.
        timeline.play(.watch(seconds: rules.diskClearSeconds - before - 60, pace: 0))
        folds = Folds()
        folds.run(timeline)
        #expect(folds.changes.map(\.to) == [.low], "outage \(Int(outage)) s: released early, \(folds.changes)")
        timeline.play(.watch(seconds: 2 * gap + 180, pace: 0))
        folds = Folds()
        folds.run(timeline)
        #expect(folds.changes.map(\.to) == [.low, .ok], "outage \(Int(outage)) s")
    }
}

/// A fill that goes on across a sleep keeps its level: no change on waking, none while asleep.
@Test func anOngoingFillChangesNoLevelAcrossASleep() {
    for asleep: Double in [5, gap + 1, 600, 3 * 3600, 26 * 3600] {
        var folds = Folds()
        let timeline = Timeline(free: 400, [.watch(seconds: 2.5 * 3600, pace: 22), .asleep(seconds: asleep, drop: 0),
                                            .watch(seconds: 3600, pace: 22)])
        folds.run(timeline)
        #expect(folds.changes.map(\.to) == [.low], "asleep \(Int(asleep)) s: \(folds.changes)")
        #expect(abs((timeline.state().fillBytesPerHour ?? 0) - 22 * gib) < 0.01 * gib)
    }
}
