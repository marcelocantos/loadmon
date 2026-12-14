// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

// Every example from the four reviews that held the 0.14 fast-follow (🎯T76), one test each,
// named for the review and its finding. They use only what `f7137b2` also has, so the same file
// runs there: the examples the fourth review reproduced fail on it (docs/disk-forecast.md).
//
//   review 1: 1982402 (cold-start observations)      review 3: 39721ae (seven findings)
//   review 2: e6daf13 (the cold-start fast branch)    review 4: f7137b2 (six findings)

private let gib = Double(1 << 30)
private let now = 1_800_000_000.0

/// Five-second samples over each range of offsets from `now` (a range per awake stretch), free
/// space in GiB from `free`, the disk read where `measured` says.
private func samples(_ ranges: [ClosedRange<Double>], free: (Double) -> Double,
                     measured: (Double) -> Bool = { _ in true }) -> [SysPoint] {
    ranges.flatMap { range in
        stride(from: range.lowerBound, through: range.upperBound, by: 5).map { offset in
            SysPoint(ts: now + offset, cpu: 20, mem: 50, memPressure: 1, swapBytes: 0,
                     diskFreeBytes: UInt64(free(offset) * gib), diskMeasured: measured(offset))
        }
    }
}

/// What a reader sees at `at` (an offset from `now`), from the samples up to then.
private func state(_ points: [SysPoint], at: Double = 0) -> SystemState {
    Rules.systemState(RuleInput(now: now + at, samples: points.filter { $0.ts <= now + at }, folds: [], kinds: [:], drivers: [:],
                                ncpu: 16, ramBytes: 128 << 30, tickSeconds: 5, rules: RuleConfig()))
}

private func rate(_ state: SystemState) -> Double { (state.fillBytesPerHour ?? 0) / gib }

/// A fall of `pace` GiB an hour between two offsets, flat before and after.
private func fall(from start: Double, to end: Double = .infinity, pace: Double, free: Double) -> (Double) -> Double {
    { offset in free - min(max(offset - start, 0), end - start) / 3600 * pace }
}

// MARK: Review 1 (1982402)

@Test func review1ABurstOfAnHourFromAColdStartIsNotAFill() {
    // "A 60-minute burst starting right at daemon cold start (span == 3600) still passes."
    for after: Double in [0, 300, 900, 1800, 3600] {
        let reading = state(samples([-3600 - after...0], free: fall(from: -3600 - after, to: -after, pace: 25, free: 400)))
        #expect(reading.disk == .ok, "\(Int(after)) s after the burst")
        #expect(reading.hoursToFull.map { $0 >= 24 } ?? true, "\(Int(after)) s after the burst")
    }
}

@Test func review1ACriticalFillFromAColdStartIsCalled() {
    // "No test verifies that a cold-start critical fill still fires `.critical`."
    let points = samples([-1200...0], free: fall(from: -1200, pace: 200, free: 300))
    #expect(state(points).disk == .critical)
    #expect((state(points).hoursToFull ?? 99) < 3)
}

// MARK: Review 2 (e6daf13)

@Test func review2AnEndedBurstIsNotCriticalWhileTheDiskIsFlat() {
    // 100 GiB free, 25 GiB written in two minutes from a cold start, then thirteen flat minutes.
    let points = samples([0...1800], free: fall(from: 0, to: 120, pace: 750, free: 100))
    for at in stride(from: 0.0, through: 1800, by: 15) {
        #expect(state(points, at: at).disk != .critical, "at +\(Int(at)) s")
    }
}

@Test func review2ACliffDuringAColdStartIsLeftToTheBurstRule() {
    // Fifteen flat minutes at 100 GiB, then 20 GiB in five minutes: under the burst minimum.
    let small = samples([-1200...0], free: fall(from: -300, pace: 240, free: 100))
    #expect(state(small).disk != .critical)
    #expect(state(small).hoursToFull.map { $0 >= 3 } ?? true)
    // 1,400 GiB an hour for five minutes at span 20 minutes: the burst's, not a sustained fill's.
    let big = samples([-1200...0], free: fall(from: -300, pace: 1400, free: 400))
    #expect(state(big).projection == .burst)
    #expect(state(big).hoursToFull.map { $0 >= 3 } ?? true)
}

@Test func review2ACriticalFillAfterASleepIsNotMissed() {
    // Quiet history, asleep 35 to 119 minutes, then 200 GiB an hour from waking. e6daf13 was
    // blind for half an hour.
    for asleep: Double in [35, 60, 90, 119] {
        let wake = -1200.0
        let slept = wake - asleep * 60
        let points = samples([slept - 7200...slept, wake...0], free: fall(from: wake, pace: 200, free: 300))
        #expect(state(points).disk == .critical, "asleep \(Int(asleep)) min")
        #expect(state(points, at: -700).disk != .critical, "asleep \(Int(asleep)) min, awake 500 s")
    }
}

@Test func review2ReadingsThatStoppedAreNotCurrent() {
    // The disk probe stops while time goes on: the stale samples are not a critical fill.
    let points = samples([-2400...(-600)], free: fall(from: -2400, pace: 200, free: 300))
    #expect(state(points, at: -600).disk == .critical)
    #expect(state(points).disk != .critical)
    #expect(state(points).fillBytesPerHour == nil)
}

// MARK: Review 3 (39721ae)

@Test func review3And4TheRateDoesNotOutrunTheLastSlice() {
    // Finding 1, and its return in review 4 from 700 GiB: a long fill, then five flat minutes
    // (39721ae published 110.93 GiB/h, critical; f7137b2 96.1 from 700 GiB), or a last slice at
    // 60 GiB an hour (126.56, then 111.8).
    for free: Double in [500, 700] {
        func history(lastSlice: Double) -> [SysPoint] {
            samples([-9000...0]) { offset in
                fall(from: -7500, to: -300, pace: 130, free: free)(offset) - max(offset + 300, 0) / 3600 * lastSlice
            }
        }
        let flat = state(history(lastSlice: 0))
        #expect(flat.disk != .critical, "from \(Int(free)) GiB")
        #expect(rate(flat) < 5, "from \(Int(free)) GiB, five flat minutes: published \(rate(flat)) GiB/h")
        let slower = state(history(lastSlice: 60))
        #expect(rate(slower) <= 61, "from \(Int(free)) GiB, last slice at 60: published \(rate(slower)) GiB/h")
    }
}

@Test func review3CriticalIsNotCalledBeforeFifteenMinutes() {
    // Finding 3: critical at 755 s from a cold start and 750 s after waking; and a fill that
    // stopped at 755 s was still critical at 900 s.
    for history: Double in [755, 800, 890] {
        #expect(state(samples([-history...0], free: fall(from: -history, pace: 200, free: 300))).disk != .critical, "cold \(Int(history)) s")
    }
    let woke = samples([-750 - 3600 - 7200...(-750 - 3600), -750...0], free: fall(from: -750, pace: 200, free: 300))
    #expect(state(woke).disk != .critical, "750 s after waking")
    let stopped = samples([-900...0], free: fall(from: -900, to: -145, pace: 200, free: 300))
    #expect(state(stopped).disk != .critical, "stopped at 755 s, read at 900 s")
}

@Test func review3OneReadingAfterAnOutageResurrectsNothing() {
    // Finding 4: ten minutes of failed probes, then one unchanged reading: 83.29 GiB/h, critical.
    let points = samples([-2400...0], free: fall(from: -2400, to: -1200, pace: 200, free: 300),
                         measured: { $0 <= -600 || $0 == 0 })
    #expect(state(points).disk != .critical)
    #expect(rate(state(points)) <= 0)
}

@Test func review3AQuietSliceDelaysCritical() {
    // The review's own check: a quiet middle slice keeps critical back. Ten minutes of fill are
    // not fifteen, nor are they once it pauses; and when it goes on, it is called once the fall
    // has held at some grain for as long as that grain asks, by seventeen minutes at the latest.
    let points = samples([-600...2400]) { offset in
        300 - (min(max(offset, 0), 600) + max(offset - 900, 0)) / 3600 * 200
    }
    for at in stride(from: 0.0, through: 900, by: 15) {
        #expect(state(points, at: at).disk != .critical, "at +\(Int(at)) s")
    }
    #expect(state(points, at: 900 + 1200).disk == .critical)
}

// MARK: Review 4 (f7137b2)

@Test func review4AFillYoungerThanFifteenMinutesIsNotCritical() {
    // "A quiet hour followed by 14 minutes at 200 GiB/h produced critical and a hint", from any
    // free space, at 840 s or at any moment before 900.
    for free: Double in [165, 300, 500] {
        let points = samples([-3600...895], free: fall(from: 0, pace: 200, free: free))
        for at in stride(from: 0.0, through: 895, by: 5) {
            #expect(state(points, at: at).disk != .critical, "from \(Int(free)) GiB at +\(Int(at)) s")
        }
    }
    // And one that ran long enough to be critical is not, two minutes after it stops.
    let stopped = samples([-3600...1800], free: fall(from: 0, to: 1500, pace: 200, free: 300))
    #expect(state(stopped, at: 1500).disk == .critical)
    #expect(state(stopped, at: 1500 + 125).disk != .critical)
}

@Test func review4ABriefGapDoesNotHideAnEmergency() {
    // 300 GiB an hour from 165 GiB with a 125 s gap: f7137b2 was still `ok` at 60 GiB free, and
    // critical only at the floor. Eighteen minutes in there are 75 GiB left: critical by then,
    // wherever the gap fell, whether the probe failed or nothing sampled at all.
    for gap: Double in [120, 420, 600, 780] {
        let free = fall(from: 0, pace: 300, free: 165)
        let blind = samples([-1800...1080], free: free, measured: { !($0 > gap && $0 < gap + 125) })
        #expect(state(blind, at: 1080).disk == .critical, "probe failed for 125 s from +\(Int(gap)) s")
        #expect(Double(state(blind, at: 1080).freeBytes) / gib >= 74)
        let unsampled = samples([-1800...gap, gap + 125...1080], free: free)
        #expect(state(unsampled, at: 1080).disk == .critical, "no samples for 125 s from +\(Int(gap)) s")
    }
}

@Test func review4AFallAcrossASleepIsNotABurst() {
    // 300 GiB before a three-hour absence, 265 GiB after it, then flat: f7137b2 was critical for
    // four minutes on the drop across the sleep. Nor for a shorter absence.
    for absent: Double in [125, 600, 3 * 3600] {
        let points = samples([-1800 - absent...(-absent), 0...900]) { $0 < 0 ? 300 : 265 }
        for at in stride(from: 0.0, through: 900, by: 5) {
            let reading = state(points, at: at)
            #expect(reading.disk == .ok, "absent \(Int(absent)) s, +\(Int(at)) s after waking")
            #expect(reading.burstFellBytes == 0 && rate(reading) <= 0, "absent \(Int(absent)) s, +\(Int(at)) s after waking")
        }
    }
}

// MARK: Through the daemon's sampler, its database and its API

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

private func space(_ gib: Double) -> (String) -> VolumeSpace? {
    { _ in VolumeSpace(freeBytes: UInt64(gib * Double(1 << 30)), totalBytes: 1000 << 30, usedPercent: 0) }
}

private func disk(_ daemon: Daemon, _ target: String, at: Double) throws -> [String: Any] {
    let reply = DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: target, now: at)
    let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    return try #require(body["disk"] as? [String: Any])
}

private func tick(_ daemon: Daemon, _ fixture: SamplerFixture, _ offset: UInt64, _ volume: (String) -> VolumeSpace?) {
    let reading = SystemReading(mono: offset * 1_000_000_000, cpuBusy: 0, cpuTotal: 0, gpuDevice: 0, gpuTimeByPid: [:],
                                diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "",
                                netRx: 0, netTx: 0, netIface: "", linkMbps: 0, wifi: false)
    daemon.tick(reading: reading, now: fixture.start + Double(offset), source: fixture.kernel, readVolume: volume)
}

/// A daemon on the data directory of one that has stopped. The writer lease is an `flock`, and
/// while another test's child process is between fork and exec it holds a copy of the stopped
/// daemon's descriptor, so for a moment the lease can still read as held. launchd would start
/// the daemon again; so does this.
private func successor(of fixture: SamplerFixture) throws -> Daemon {
    let deadline = Date().addingTimeInterval(20)
    while true {
        do {
            return try Daemon(options: fixture.daemon.options)
        } catch let error as POSIXError where error.code == .EAGAIN && Date() < deadline {
            usleep(50_000)
        }
    }
}

@Test func review3AStalledSamplerIsStaleAndTheHoldIsWhatReadersSee() throws {
    // Findings 2 and 5: ten minutes after sampling stopped the API said `fresh`, age 0, 200
    // GiB/h; and a `low` the detector held was missing from both APIs.
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    // The first tick is the sampler's baseline, so twenty minutes of samples end at +1205 s.
    for offset in stride(from: UInt64(0), through: 1205, by: 5) {
        fixture.tick(offset, readVolume: space(300 - Double(offset) / 3600 * 200))
    }
    #expect(try disk(fixture.daemon, "/v1/pressure", at: fixture.start + 1205)["state"] as? String == "critical")
    let later = try disk(fixture.daemon, "/v1/pressure", at: fixture.start + 1805)
    #expect(later["probe"] as? String == "stale")
    #expect((later["reading_age_seconds"] as? Double ?? 0) >= 599)
    #expect(later["fill_bytes_per_hour"] is NSNull)
    #expect(later["state"] as? String != "critical")
    // The fill stops: the forecast clears, the detector holds `low`, and both APIs say `low`.
    for offset in stride(from: UInt64(1210), through: 1500, by: 5) { fixture.tick(offset, readVolume: space(233)) }
    #expect(fixture.pressure.disk == .low)
    #expect(try disk(fixture.daemon, "/v1/pressure", at: fixture.start + 1500)["state"] as? String == "low")
    #expect(try disk(fixture.daemon, "/v1/overview", at: fixture.start + 1500)["state"] as? String == "low")
}

@Test func review4ARestartDuringAProbeOutageResurrectsNothing() throws {
    // Twenty minutes at 200 GiB an hour, ten minutes of failed probes, a restart, then one
    // unchanged reading: f7137b2 said critical, 198.2 GiB/h. The restart must not turn the
    // outage into a sleep, whether it takes seconds or minutes.
    for down: UInt64 in [20, 300] {
        let fixture = try SamplerFixture()
        defer { fixture.close() }
        for offset in stride(from: UInt64(0), through: 1205, by: 5) {
            fixture.tick(offset, readVolume: space(300 - Double(offset) / 3600 * 200))
        }
        #expect(fixture.pressure.disk == .critical)
        for offset in stride(from: UInt64(1210), through: 1800, by: 5) { fixture.tick(offset) { _ in nil } }
        fixture.stop()

        let restarted = try successor(of: fixture)
        defer { restarted.stop() }
        let back = 1800 + down
        // The outage is still an outage to the restarted daemon: stale, by its real age.
        tick(restarted, fixture, back) { _ in nil }
        tick(restarted, fixture, back + 5) { _ in nil }
        let outage = try disk(restarted, "/v1/pressure", at: fixture.start + Double(back + 5))
        #expect(outage["probe"] as? String == "stale", "down \(down) s")
        #expect((outage["reading_age_seconds"] as? Double ?? 0) >= 595, "down \(down) s")
        // One unchanged reading, then five flat minutes: never critical, never a positive rate.
        for offset in stride(from: back + 10, through: back + 310, by: 5) {
            tick(restarted, fixture, offset, space(300 - 1205.0 / 3600 * 200))
            let reading = try disk(restarted, "/v1/pressure", at: fixture.start + Double(offset))
            #expect(reading["state"] as? String != "critical", "down \(down) s, +\(offset - back) s")
            #expect((reading["fill_bytes_per_hour"] as? Double ?? 0) <= 0, "down \(down) s, +\(offset - back) s")
        }
    }
}

@Test func review3And4SleepNeitherLosesNorExpiresALowNorRepeatsItsHints() throws {
    // Review 3, finding 6: an established `low` was lost across a sleep. Review 4: on waking, the
    // folds closed for the slept minutes released a held `low` at once, and an ongoing one sent
    // two more hints and asked for another census. Each extra hint is the level leaving `low`
    // and rising to it again, and each rise asks for a census, so the count of those is the check.
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let asked = Worse()
    fixture.daemon.detector.onDiskWorse { _ in asked.bump() }
    var watched = 0.0
    var falling = true
    var offset: UInt64 = 0
    func watch(_ seconds: UInt64) {
        for _ in stride(from: UInt64(0), to: seconds, by: 5) {
            offset += 5
            if falling { watched += 5 }
            fixture.tick(offset, readVolume: space(400 - watched / 3600 * 22))
        }
    }
    func level() throws -> String? { try disk(fixture.daemon, "/v1/pressure", at: fixture.start + Double(offset))["state"] as? String }

    // Two and a quarter hours filling at 22 GiB an hour: `low`, risen to once.
    fixture.tick(0, readVolume: space(400))
    watch(8100)
    #expect(try level() == "low")
    #expect(asked.count == 1)

    // Asleep three hours, then ten more minutes of the fill: still `low`, at the fill's rate,
    // with no further hint and no further census.
    offset += 3 * 3600
    watch(600)
    #expect(try level() == "low")
    let rate = try disk(fixture.daemon, "/v1/pressure", at: fixture.start + Double(offset))["fill_bytes_per_hour"] as? Double ?? 0
    #expect(abs(rate - 22 * gib) < 2 * gib, "published \(rate / gib) GiB/h")
    #expect(asked.count == 1, "waking sent the level round again")

    // The fill stops. Ten flat minutes: the forecast is clear and `low` is held.
    falling = false
    watch(600)
    #expect(try level() == "low")
    // Asleep three hours more. On waking the hold has not run: twenty flat minutes of it are left.
    offset += 3 * 3600
    watch(60)
    #expect(try level() == "low", "a sleep must not expire the hold")
    watch(840)
    #expect(try level() == "low", "the hold lasts thirty watched minutes")
    watch(600)
    #expect(try level() == "ok")
    #expect(asked.count == 1)
}

@Test func review3AStaleFloorOutlivesTheHistory() throws {
    // Finding 6: 20 GiB free, then the probe fails for longer than history is kept while
    // sampling goes on. 39721ae dropped the reading and called the disk ok.
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let failed: UInt64 = 300 + UInt64(RuleConfig().longestWindow) + 600
    for offset in stride(from: UInt64(0), through: 300, by: 5) { fixture.tick(offset, readVolume: space(20)) }
    for offset in stride(from: UInt64(305), through: failed, by: 5) { fixture.tick(offset) { _ in nil } }
    let reading = try disk(fixture.daemon, "/v1/pressure", at: fixture.start + Double(failed))
    #expect(reading["state"] as? String == "critical")
    #expect(reading["probe"] as? String == "stale")
}
