// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// Drives the daemon's own sampler, database and API (🎯T76): a tick every five seconds with a
/// volume reading or a failed probe and a CPU load, a stretch with no ticks, a restart. Beside
/// the daemon it keeps what 0.14.0 would have: every sample given (its database) and the
/// samples its detector would hold of them (`Reference014.record`, `Reference014.seed`), so
/// what 0.14.0 would publish is at hand at every tick.
final class ReviewSampler {
    static let tick: UInt64 = 5
    let fixture: SamplerFixture
    private(set) var daemon: Daemon
    /// Seconds since the fixture's start.
    private(set) var offset: UInt64 = 0
    /// CPU percent the next ticks read.
    var cpu = 10.0
    private var given: [Reference014.Point] = []
    private var kept: [Reference014.Point] = []
    /// Checks made against 0.14.0, how many differed, and the first of those.
    private(set) var checked = 0
    private(set) var differs = 0
    private(set) var differences: [String] = []
    /// One line for an expectation's message.
    var differing: String { "\(differs) of \(checked) checks differ from 0.14.0, first \(differences.joined(separator: "; "))" }
    private var busy: UInt32 = 0
    private var total: UInt32 = 0

    /// What 0.14.0 would publish: its disk verdict, whether the CPU is busy, and memory 0 `ok`,
    /// 1 `warn`, 2 `critical`.
    struct Release {
        var disk = Reference014.Verdict()
        var cpuBusy = false
        var memory = 0
        var level: Int { disk.level }
    }

    /// The volume's capacity in GiB, which the floors scale to.
    let capacityGiB: UInt64

    init(config: String? = nil, capacityGiB: UInt64 = 2000) throws {
        self.capacityGiB = capacityGiB
        fixture = try config.map { try SamplerFixture(config: $0) } ?? SamplerFixture()
        daemon = fixture.daemon
        sample(nil, baseline: true)
    }

    func close() {
        // Each daemon is stopped once: the fixture's by the fixture, a successor here or at the
        // restart that replaced it.
        if daemon !== fixture.daemon { daemon.stop() }
        fixture.close()
    }

    private func sample(_ free: Double?, baseline: Bool = false) {
        total += 1000
        busy += UInt32(max(0, min(100, cpu)) * 10)
        let reading = SystemReading(mono: offset * 1_000_000_000, cpuBusy: busy, cpuTotal: total, gpuDevice: 0, gpuTimeByPid: [:],
                                    diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "",
                                    netRx: 0, netTx: 0, netIface: "", linkMbps: 0, wifi: false)
        let bytes = free.map { UInt64(max(0, $0) * Double(1 << 30)) }
        let now = fixture.start + Double(offset)
        daemon.tick(reading: reading, now: now, source: fixture.kernel) { _ in
            bytes.map { VolumeSpace(freeBytes: $0, totalBytes: capacityGiB << 30, usedPercent: 0) }
        }
        // A sampler's first tick is its baseline: it records nothing.
        guard !baseline else { return }
        // CPU and memory as the daemon recorded them: memory is the host's own.
        let recorded = daemon.snapshot().tick?.sample
        let point = Reference014.Point(ts: now, freeBytes: bytes ?? given.last?.freeBytes ?? 0, measured: bytes != nil,
                                       cpu: recorded?.cpu ?? cpu, memPressure: recorded?.memPressure ?? 1)
        given.append(point)
        Reference014.record(point, into: &kept)
    }

    /// One tick, five seconds on: `free` GiB read, or nil for a probe that fails.
    func tick(_ free: Double?) {
        offset += ReviewSampler.tick
        sample(free)
    }

    /// Ticks for `seconds`, free space from `free` at each tick's offset (nil: the probe fails).
    func run(_ seconds: UInt64, free: (UInt64) -> Double?) {
        for _ in 0..<(seconds / ReviewSampler.tick) { tick(free(offset + ReviewSampler.tick)) }
    }

    /// `run`, held to 0.14.0 after every tick: what differs goes to `differences`. `sparse`
    /// checks every tick of the first two minutes, where a change of course shows, and one a
    /// minute after that: a verdict costs ten times a tick.
    func watch(_ seconds: UInt64, sparse: Bool = false, free: (UInt64) -> Double?) {
        for index in 0..<(seconds / ReviewSampler.tick) {
            tick(free(offset + ReviewSampler.tick))
            if !sparse || index < 24 || index % 12 == 0 { check() }
        }
    }

    /// Holds what the daemon publishes now, asked `later` seconds after its last tick, to 0.14.0.
    func check(later: UInt64 = 0) {
        checked += 1
        guard let difference = difference(later: later) else { return }
        differs += 1
        if differences.count < 3 { differences.append(difference) }
    }

    /// No ticks for `seconds`: the Mac asleep, or the sampler starved.
    func silent(_ seconds: UInt64) { offset += seconds }

    /// The daemon stops and another starts on its database `down` seconds later. The
    /// successor's first tick is its sampler's baseline.
    func restart(down: UInt64 = 0) throws {
        if daemon === fixture.daemon { fixture.stop() } else { daemon.stop() }
        offset += down
        let now = fixture.start + Double(offset)
        let deadline = Date().addingTimeInterval(20)
        while true {
            do {
                daemon = try Daemon(options: fixture.daemon.options, startedAt: now)
                break
            } catch let error as POSIXError where error.code == .EAGAIN && Date() < deadline {
                // Another test's child process, between fork and exec, still holds a copy of the
                // stopped daemon's lease descriptor.
                usleep(50_000)
            }
        }
        kept = Reference014.seed(given, now: now)
        sample(nil, baseline: true)
    }

    /// `/v1/pressure`, read `later` seconds after the last tick.
    func pressure(later: UInt64 = 0) -> [String: Any] {
        let reply = DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: "/v1/pressure",
                                                                    now: fixture.start + Double(offset + later))
        return (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any] ?? [:]
    }

    /// The `disk` object of `/v1/pressure`. Empty when the API did not answer with one, which
    /// every expectation on it then fails.
    func disk(later: UInt64 = 0) -> [String: Any] { pressure(later: later)["disk"] as? [String: Any] ?? [:] }

    func state() -> String { disk()["state"] as? String ?? "" }
    /// The published rate in GiB an hour; zero when none is published.
    func rate() -> Double { (disk()["fill_bytes_per_hour"] as? Double ?? 0) / Double(1 << 30) }
    func freeGiB() -> Double { ((disk()["free_bytes"] as? NSNumber)?.doubleValue ?? -1) / Double(1 << 30) }
    /// The level the detector's folds hold, which de-duplicates its hints and is not published.
    func held() -> String { daemon.detector.heldDisk?.rawValue ?? "none" }

    /// Everything the forecast says now, for comparing two runs.
    func summary() -> String {
        let disk = disk()
        let rate = (disk["fill_bytes_per_hour"] as? Double).map { String(format: "%.1f", $0 / Double(1 << 30)) } ?? "none"
        return "+\(offset) s \(disk["state"] as? String ?? "?") probe \(disk["probe"] as? String ?? "?") rate \(rate) free "
            + String(format: "%.1f", freeGiB())
    }

    /// What 0.14.0 would publish now, asked as its API was: of the samples its detector holds,
    /// at the last one, whenever the request comes. With none (a restart after two hours down,
    /// before the first sample) it had nothing to say.
    func release() -> Release {
        guard let last = kept.last else { return Release() }
        let system = Reference014.system(kept, now: last.ts)
        return Release(disk: Reference014.verdict(kept, now: last.ts), cpuBusy: system.cpuBusy, memory: system.memory)
    }

    /// How what the daemon publishes differs from what 0.14.0 would: the disk's level, rate and
    /// free space, the CPU's state and memory's. Nil when they agree. Nothing is allowed for a
    /// hold, a stale probe or a restart: 0.14.0 published its verdict unheld, from the samples
    /// it held.
    func difference(later: UInt64 = 0) -> String? {
        let body = pressure(later: later)
        let disk = body["disk"] as? [String: Any] ?? [:]
        let was = release()
        let state = disk["state"] as? String ?? ""
        let level = state == "critical" ? 2 : state == "low" ? 1 : 0
        if level != was.level { return "+\(offset + later) s: disk \(state), 0.14.0 level \(was.level)" }
        let rate = disk["fill_bytes_per_hour"] as? Double
        if !DiskComparison.same(rate, was.disk.fillBytesPerHour) {
            return "+\(offset + later) s: rate \(rate.map { String($0 / Double(1 << 30)) } ?? "none"), 0.14.0 \(was.disk.fillBytesPerHour.map { String($0 / Double(1 << 30)) } ?? "none")"
        }
        let free = (disk["free_bytes"] as? NSNumber)?.uint64Value ?? 0
        if free != was.disk.freeBytes { return "+\(offset + later) s: \(free) bytes free, 0.14.0 \(was.disk.freeBytes)" }
        let cpuBusy = (body["cpu"] as? [String: Any])?["state"] as? String == "busy"
        if cpuBusy != was.cpuBusy {
            return "+\(offset + later) s: cpu \(cpuBusy ? "busy" : "ok"), 0.14.0 \(was.cpuBusy ? "busy" : "ok")"
        }
        let said = (body["memory"] as? [String: Any])?["state"] as? String ?? ""
        let memory = said == "critical" ? 2 : said == "warn" ? 1 : 0
        if memory != was.memory {
            return "+\(offset + later) s: memory \(said), 0.14.0 level \(was.memory)"
        }
        return nil
    }
}


extension RuleConfig {
    /// The level rules as 0.14.0 had them: a floor that follows the disk at once, a burst that
    /// counts on one sample, no downgrade delay and no alarm. The differential oracle holds the
    /// forecast to this setting; what the build adds is tested on its own (`DiskLevelTests`).
    static var released: RuleConfig {
        var rules = RuleConfig()
        rules.diskFloorMarginGiB = 0
        rules.diskFloorClearSeconds = 0
        rules.diskDowngradeSeconds = 0
        rules.diskBurstMinSamples = 0
        rules.diskCriticalFallGiB = 0
        rules.diskAlarmFreeGiB = 0
        // 0.14.0's floors were the same on every disk.
        rules.diskLowExplicit = true
        rules.diskCriticalExplicit = true
        return rules
    }
}
