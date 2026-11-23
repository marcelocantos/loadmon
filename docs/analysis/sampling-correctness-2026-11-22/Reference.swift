// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0
//
// The slow reference: what the API should report, computed from the ground truth of a
// generated timeline. It imports nothing from the product and reuses none of its helpers,
// rings, folds or SQL. Every query scans the whole tape.
//
// The contract it encodes (section 2 of the report states it in prose):
// - A processed tick measures the interval since the previous processed tick of the same
//   daemon life, by the monotonic clock. The first successful tick of a life is a baseline
//   and measures nothing. A tick whose process listing fails, or that comes less than
//   0.2 s after the previous processed tick, measures nothing; the next processed tick
//   covers its time.
// - The interval is placed on the wall clock ending at the tick: (end - duration, end].
//   Usage inside it is spread evenly over it (the best a sampler can know).
// - A window (from, to] gets each interval's usage in proportion to their overlap.
// - System CPU in core-seconds is what the host counters say: busy ticks / 100, which is
//   CPU percent x cores x awake time. Sleep adds wall time, not CPU.
// - A minute row holds the usage of the part of each interval that lies in that minute.
// - A system row is keyed by the second its tick ended in; rows in one second merge,
//   summing traffic and weighting percentages by duration.
import Foundation

struct RefInterval {
    var life: Int
    var end: Double
    var duration: Double
    var awake: Double
    /// Per process, nanoseconds of CPU and bytes written in the interval.
    var cpuNs: [Double]
    var written: [Double]
    /// True busy core-seconds of the host in the interval.
    var hostCoreSeconds: Double
    /// What the tick's CPU percent should read: busy over total ticks since the last good
    /// CPU reading, or 0 when this tick's CPU probe failed.
    var cpuPercent: Double
    var netBytes: Double
    var diskBytes: Double
    var volumeMeasured: Bool

    var start: Double { end - duration }

    func overlap(_ from: Double, _ to: Double) -> Double {
        max(0, min(end, to) - max(start, from))
    }

    func share(_ from: Double, _ to: Double) -> Double {
        duration > 0 ? overlap(from, to) / duration : 0
    }
}

struct SamplingReference {
    var tape: [RefInterval] = []
    /// Wall time of each life's baseline tick.
    var lifeStarts: [Double] = []
    /// Process index -> workload key.
    var workloadOf: [String] = []
    var ncpu: Double = 1

    func coreSeconds(workload: String, from: Double, to: Double) -> Double {
        var total = 0.0
        for interval in tape {
            for (index, key) in workloadOf.enumerated() where key == workload {
                total += interval.cpuNs[index] / 1e9 * interval.share(from, to)
            }
        }
        return total
    }

    func writtenBytes(workload: String, from: Double, to: Double) -> Double {
        var total = 0.0
        for interval in tape {
            for (index, key) in workloadOf.enumerated() where key == workload {
                total += interval.written[index] * interval.share(from, to)
            }
        }
        return total
    }

    func hostCoreSeconds(from: Double, to: Double) -> Double {
        tape.reduce(0) { $0 + $1.hostCoreSeconds * $1.share(from, to) }
    }

    /// The seconds a window's rates divide by: the window, from the first data on.
    func windowSeconds(from: Double, to: Double) -> Double {
        guard let first = lifeStarts.first else { return 0 }
        return max(0, to - max(from, first))
    }

    /// Workload CPU by minute, in milliseconds, split by overlap.
    func minuteCPU(workload: String) -> [Int64: Double] {
        var out: [Int64: Double] = [:]
        for interval in tape {
            var cpu = 0.0
            for (index, key) in workloadOf.enumerated() where key == workload { cpu += interval.cpuNs[index] }
            guard cpu > 0 else { continue }
            var minute = floor(interval.start / 60) * 60
            while minute < interval.end {
                let part = interval.share(minute, minute + 60)
                if part > 0 { out[Int64(minute), default: 0] += cpu / 1e6 * part }
                minute += 60
            }
        }
        return out
    }

    func totalCPU(workload: String) -> Double {
        var total = 0.0
        for interval in tape {
            for (index, key) in workloadOf.enumerated() where key == workload { total += interval.cpuNs[index] }
        }
        return total
    }

    /// System rows as they should be stored: one per second a tick ended in.
    struct SecondRow { var ts: Int64; var cpu: Double; var netBytes: Double; var diskBytes: Double; var seconds: Double }

    func systemRows() -> [Int64: SecondRow] {
        var out: [Int64: SecondRow] = [:]
        for interval in tape {
            let ts = Int64(interval.end.rounded(.down))
            var row = out[ts] ?? SecondRow(ts: ts, cpu: 0, netBytes: 0, diskBytes: 0, seconds: 0)
            row.cpu = (row.cpu * row.seconds + interval.cpuPercent * interval.duration) / (row.seconds + interval.duration)
            row.seconds += interval.duration
            row.netBytes += interval.netBytes
            row.diskBytes += interval.diskBytes
            out[ts] = row
        }
        return out
    }

    /// The time-weighted CPU percent of the samples whose tick ended in each minute.
    func minuteCPUAverage() -> [Int64: Double] {
        var weighted: [Int64: (sum: Double, seconds: Double)] = [:]
        for row in systemRows().values {
            let minute = row.ts / 60 * 60
            var acc = weighted[minute] ?? (0, 0)
            acc.sum += row.cpu * row.seconds
            acc.seconds += row.seconds
            weighted[minute] = acc
        }
        return weighted.mapValues { $0.seconds > 0 ? $0.sum / $0.seconds : 0 }
    }

    func totalNetBytes() -> Double { tape.reduce(0) { $0 + $1.netBytes } }
    func totalHostCoreSeconds() -> Double { tape.reduce(0) { $0 + $1.hostCoreSeconds } }
}
