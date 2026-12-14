// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// Replays stored free-space rows through the disk rules, a verdict each minute with no hold,
/// and prints what the forecast, the burst rule and the floors would each have said (🎯T76).
/// It runs only when `LOADMON_REPLAY_CSV` names a file of `ts|disk_free_bytes` lines:
///
///     sqlite3 -readonly ~/Library/Application\ Support/loadmon/loadmon.sqlite \
///       "SELECT ts, disk_free_bytes FROM sys_5s ORDER BY ts" > rows.csv
///     LOADMON_REPLAY_CSV=rows.csv swift test --filter replayStoredFreeSpace
///
/// On real rows it also checks the forecast against them directly: wherever a positive rate
/// is published, free space is lower than it was one of the forecast's grains before.
@Test func replayStoredFreeSpaceThroughTheRules() throws {
    guard let path = ProcessInfo.processInfo.environment["LOADMON_REPLAY_CSV"] else { return }
    let gib = Double(1 << 30)
    let rules = RuleConfig()
    var samples: [SysPoint] = []
    for line in try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n") {
        let parts = line.split(separator: "|")
        guard parts.count == 2, let ts = Double(parts[0]), let free = UInt64(parts[1]) else { continue }
        samples.append(SysPoint(ts: ts, cpu: 0, mem: 0, memPressure: 1, swapBytes: 0, diskFreeBytes: free, diskMeasured: free > 0))
    }
    let first = try #require(samples.first)
    let last = try #require(samples.last)
    // History for one verdict: comfortably more than the rules keep.
    let kept = 2 * rules.longestWindow
    var low = 0
    var index = 0
    var minutes = 0
    var counts: [String: Int] = [:]
    var episodes: [String] = []
    var open: (kind: String, from: Double, peak: Double, free: Double)?
    for minute in stride(from: (first.ts / 60).rounded(.up) * 60, through: last.ts, by: 60) {
        while index < samples.count, samples[index].ts <= minute { index += 1 }
        guard index > 0, minute - samples[index - 1].ts <= rules.diskGapSeconds else { continue }
        while samples[low].ts < minute - kept { low += 1 }
        let state = Rules.systemState(RuleInput(now: minute, samples: Array(samples[low..<index]), folds: [], kinds: [:], drivers: [:],
                                                ncpu: 16, ramBytes: 128 << 30, tickSeconds: 5, rules: rules))
        minutes += 1
        let free = Double(state.freeBytes) / gib
        if let rate = state.fillBytesPerHour, rate > 0 {
            // At one of the forecast's grains, free space is lower than it was a grain ago.
            let fell = DiskForecast.scales(rules).contains { scale in
                let before = samples[low..<index].last { $0.diskMeasured && $0.ts <= samples[index - 1].ts - scale.grain }
                return (before?.diskFreeBytes ?? 0) > state.freeBytes
            }
            #expect(fell, "published \(rate / gib) GiB/h at \(Date(timeIntervalSince1970: minute))")
        }
        var kind = "ok"
        if state.disk != .ok {
            let floor = free < (state.disk == .critical ? rules.diskCriticalGiB : rules.diskLowGiB)
            kind = "\(state.disk.rawValue) by \(floor ? "floor" : state.projection == .burst ? "burst" : "forecast")"
        }
        counts[kind, default: 0] += 1
        let rate = (state.projection == .burst ? state.burstFillBytesPerHour : state.fillBytesPerHour).map { $0 / gib } ?? 0
        if let current = open, current.kind == kind {
            open = (kind, current.from, max(current.peak, rate), free)
            continue
        }
        if let current = open, current.kind != "ok", !current.kind.hasSuffix("floor") {
            episodes.append("\(current.kind) from \(Date(timeIntervalSince1970: current.from)) for \(Int((minute - current.from) / 60)) min, "
                + "peak \(Int(current.peak)) GiB/h, \(Int(current.free)) GiB free")
        }
        open = (kind, minute, rate, free)
    }
    print("replay: \(samples.count) rows, \(Date(timeIntervalSince1970: first.ts)) to \(Date(timeIntervalSince1970: last.ts)), \(minutes) minutes judged")
    print("replay: minutes by verdict: \(counts.sorted { $0.key < $1.key }.map { "\($0.key) \($0.value)" }.joined(separator: ", "))")
    for episode in episodes { print("replay:", episode) }
}
