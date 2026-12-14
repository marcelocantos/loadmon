// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// Drives the daemon's own sampler, database and API for the review examples (🎯T76): a tick
/// every five seconds with a volume reading or a failed probe, a starved sampler, a sleep, a
/// restart. The clocks each tick carries say which of those happened, as the real ones would.
///
/// The examples use only this class, so the same example file runs against an older build with
/// a copy of this file that leaves the clocks out (`scripts/review-baseline` keeps none: the
/// copy used for 0.14.0 and f7137b2 is in the report of 2026-12-14).
final class ReviewSampler {
    static let tick: UInt64 = 5
    let fixture: SamplerFixture
    private(set) var daemon: Daemon
    /// Seconds since the fixture's start.
    private(set) var offset: UInt64 = 0
    private var slept: UInt64 = 0
    private var wokeAt = 0.0
    private var successors: [Daemon] = []

    init() throws {
        fixture = try SamplerFixture()
        daemon = fixture.daemon
        sample(nil)
    }

    func close() {
        for daemon in successors { daemon.stop() }
        fixture.close()
    }

    private func sample(_ free: Double?) {
        var reading = SystemReading(mono: offset * 1_000_000_000, cpuBusy: 0, cpuTotal: 0, gpuDevice: 0, gpuTimeByPid: [:],
                                    diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "",
                                    netRx: 0, netTx: 0, netIface: "", linkMbps: 0, wifi: false)
        reading.wakefulness = Wakefulness(continuous: offset * 1_000_000_000, awake: (offset - slept) * 1_000_000_000, wokeAt: wokeAt)
        daemon.tick(reading: reading, now: fixture.start + Double(offset), source: fixture.kernel) { _ in
            free.map { VolumeSpace(freeBytes: UInt64(max(0, $0) * Double(1 << 30)), totalBytes: 2000 << 30, usedPercent: 0) }
        }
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

    /// The sampler gets no turn for `seconds` while the Mac is awake.
    func stall(_ seconds: UInt64) { offset += seconds }

    /// The Mac sleeps for `seconds`.
    func sleep(_ seconds: UInt64) {
        offset += seconds
        slept += seconds
        wokeAt = fixture.start + Double(offset)
    }

    /// The daemon stops and another starts on its database `down` seconds later, the Mac awake
    /// throughout unless `asleep`. The successor's first tick is its sampler's baseline.
    func restart(down: UInt64 = 0, asleep: Bool = false) throws {
        if daemon === fixture.daemon { fixture.stop() } else { daemon.stop() }
        if asleep { sleep(down) } else { stall(down) }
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
        sample(nil)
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
}
