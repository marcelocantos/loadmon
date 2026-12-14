// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// Drives the daemon's own sampler, database and API (🎯T76): a tick every five seconds with a
/// volume reading or a failed probe, a stretch with no ticks, a restart. It keeps every sample
/// it gave, so what 0.14.0 would say of the same samples (`Reference014`) is at hand beside
/// what the daemon says.
final class ReviewSampler {
    static let tick: UInt64 = 5
    let fixture: SamplerFixture
    private(set) var daemon: Daemon
    /// Seconds since the fixture's start.
    private(set) var offset: UInt64 = 0
    private var successors: [Daemon] = []
    private var given: [Reference014.Point] = []

    init() throws {
        fixture = try SamplerFixture()
        daemon = fixture.daemon
        sample(nil, baseline: true)
    }

    func close() {
        for daemon in successors { daemon.stop() }
        fixture.close()
    }

    private func sample(_ free: Double?, baseline: Bool = false) {
        let reading = SystemReading(mono: offset * 1_000_000_000, cpuBusy: 0, cpuTotal: 0, gpuDevice: 0, gpuTimeByPid: [:],
                                    diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "",
                                    netRx: 0, netTx: 0, netIface: "", linkMbps: 0, wifi: false)
        let bytes = free.map { UInt64(max(0, $0) * Double(1 << 30)) }
        daemon.tick(reading: reading, now: fixture.start + Double(offset), source: fixture.kernel) { _ in
            bytes.map { VolumeSpace(freeBytes: $0, totalBytes: 2000 << 30, usedPercent: 0) }
        }
        // A sampler's first tick is its baseline: it records nothing.
        guard !baseline else { return }
        given.append(Reference014.Point(ts: fixture.start + Double(offset), freeBytes: bytes ?? given.last?.freeBytes ?? 0,
                                        measured: bytes != nil))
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

    /// No ticks for `seconds`: the Mac asleep, or the sampler starved.
    func silent(_ seconds: UInt64) { offset += seconds }

    /// The daemon stops and another starts on its database `down` seconds later. The
    /// successor's first tick is its sampler's baseline.
    func restart(down: UInt64 = 0) throws {
        if daemon === fixture.daemon { fixture.stop() } else { daemon.stop() }
        offset += down
        let deadline = Date().addingTimeInterval(20)
        while true {
            do {
                daemon = try Daemon(options: fixture.daemon.options)
                break
            } catch let error as POSIXError where error.code == .EAGAIN && Date() < deadline {
                // Another test's child process, between fork and exec, still holds a copy of the
                // stopped daemon's lease descriptor.
                usleep(50_000)
            }
        }
        successors.append(daemon)
        sample(nil, baseline: true)
    }

    /// The `disk` object of `/v1/pressure`, read `later` seconds after the last tick. Empty when
    /// the API did not answer with one, which every expectation on it then fails.
    func disk(later: UInt64 = 0) -> [String: Any] {
        let reply = DaemonAPI(daemon: daemon, disk: { nil }).reply(method: "GET", target: "/v1/pressure",
                                                                    now: fixture.start + Double(offset + later))
        let body = (try? JSONSerialization.jsonObject(with: reply.body)) as? [String: Any]
        return body?["disk"] as? [String: Any] ?? [:]
    }

    func state() -> String { disk()["state"] as? String ?? "" }
    /// The published rate in GiB an hour; zero when none is published.
    func rate() -> Double { (disk()["fill_bytes_per_hour"] as? Double ?? 0) / Double(1 << 30) }
    func freeGiB() -> Double { ((disk()["free_bytes"] as? NSNumber)?.doubleValue ?? -1) / Double(1 << 30) }

    /// Everything the forecast says now, for comparing two runs.
    func summary() -> String {
        let disk = disk()
        let rate = (disk["fill_bytes_per_hour"] as? Double).map { String(format: "%.1f", $0 / Double(1 << 30)) } ?? "none"
        return "+\(offset) s \(disk["state"] as? String ?? "?") probe \(disk["probe"] as? String ?? "?") rate \(rate) free "
            + String(format: "%.1f", freeGiB())
    }

    /// What 0.14.0 would say of the samples given so far, asked as its API was: at the last one.
    func release() -> Reference014.Verdict {
        let now = given.last?.ts ?? fixture.start
        return Reference014.verdict(given.filter { $0.ts >= now - 2 * 3600 - 600 }, now: now)
    }

    /// How what the daemon publishes now differs from 0.14.0, with a fresh reading: its rate,
    /// and whether it forecasts a level 0.14.0 would not, or misses one it would. Nil when they
    /// agree. The daemon's `state` may be `low` where 0.14.0's verdict is `ok`: that is the hold.
    func difference() -> String? {
        let disk = disk()
        guard disk["probe"] as? String == "fresh" else { return nil }
        let was = release()
        let rate = disk["fill_bytes_per_hour"] as? Double
        if !DiskComparison.same(rate, was.fillBytesPerHour) {
            return "+\(offset) s: rate \(rate.map { String($0 / Double(1 << 30)) } ?? "none"), 0.14.0 \(was.fillBytesPerHour.map { String($0 / Double(1 << 30)) } ?? "none")"
        }
        let state = disk["state"] as? String ?? ""
        let level = state == "critical" ? 2 : state == "low" ? 1 : 0
        if level < was.level || (level == 2 && was.level < 2) {
            return "+\(offset) s: \(state), 0.14.0 level \(was.level)"
        }
        return nil
    }
}
