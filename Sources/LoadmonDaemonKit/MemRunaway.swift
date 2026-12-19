// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One process footprint at one sample. History is per process id, not per name:
/// a pid reused after exit is a different process.
public struct FootprintPoint: Equatable, Sendable {
    public var ts: Double
    public var bytes: UInt64

    public init(ts: Double, bytes: UInt64) {
        self.ts = ts
        self.bytes = bytes
    }
}

/// One long-lived instance's typical footprint, used to form a name's baseline.
public struct RunawayInstanceTypical: Equatable, Sendable {
    public var id: String
    public var name: String
    public var typicalMiB: Int

    public init(id: String, name: String, typicalMiB: Int) {
        self.id = id
        self.name = name
        self.typicalMiB = typicalMiB
    }
}

/// Thresholds of the runaway-memory rule. Defaults match the 19 Dec 2026 panic guard.
public enum MemRunawayRule {
    public static let holdGiB = 32.0
    public static let holdSeconds = 600.0
    /// A hold of ten minutes cannot see a process that dies in one. The 18–19 Dec
    /// `git`, `regex` and `jago.test` runaways all crossed 32 GiB and were gone
    /// within seven minutes. Crossing this line is critical on the sample.
    public static let immediateGiB = 48.0
    public static let daemonWarnGiB = 4.0
    public static let daemonCriticalGiB = 8.0
    public static let daemonRiseSeconds = 3600.0
    public static let baselineSeconds = 86_400.0
    public static let baselineLookbackSeconds = 7 * 86_400.0
    /// Ordinary jitter of a few hundred mebibytes is not a departure from baseline.
    public static let materialRiseBytes: UInt64 = 256 << 20
    /// An instance needs this many hourly samples before it contributes a typical.
    public static let baselineMinHours = 6
    /// A window may forecast this many times its own length. Warn is the longer
    /// horizon: a 16 h window warns inside 64 h of the 32 GiB line. Critical is
    /// the window itself. Tuned so +200 MiB/h from 2 GiB warns within a day and
    /// ordinary residents (mnemo, daemon-pin) stay quiet.
    public static let warnHorizonK = 4.0
    public static let criticalHorizonK = 1.0
    /// Sample windows, then hourly windows. A fast climb needs a short window;
    /// a slow leak is caught once a long window has persisted.
    public static let sampleWindows: [Double] = [300, 900, 3600]
    public static let hourlyWindows: [Double] = [4 * 3600, 16 * 3600, 64 * 3600]
    public static let hourlyKeepSeconds = 65 * 3600.0
    public static let risingPairFraction = 0.70
    public static let trendMaxPoints = 32
    /// Parallels, OrbStack, Apple Virtualization guests, and the Android / qemu
    /// guests this Mac runs. An explicit list, not a guess from the name.
    /// VM memory is reserved by design, so these names skip the whole rule.
    public static let vmNames = [
        "prl_vm_app",
        "qemu-system-aarch64",
        "qemu-system-aarch64-headless",
        "qemu-system-xtensa",
        "emulator",
        "OrbStack Helper",
        "com.apple.Virtualization.VirtualMachine",
    ]
    /// Local model runners on this 128 GB Mac. Loading a model is ordinary work
    /// here; the absolute lines still apply, and a leak still projects.
    public static let modelNames = [
        "ollama",
        "llama-server",
        "llama-cli",
        "LM Studio",
        "LM Studio Helper",
        "mlx",
        "mlx_lm.server",
        "mlx-lm",
    ]
}

/// The runaway-memory rule's findings for this sample.
public struct MemRunawayOutcome: Equatable, Sendable {
    public var findings: [Finding]
    public var offenders: [MemoryProcess]
    public var clears: Set<PairKey>

    public init(findings: [Finding] = [], offenders: [MemoryProcess] = [], clears: Set<PairKey> = []) {
        self.findings = findings
        self.offenders = offenders
        self.clears = clears
    }
}

/// A significant rising window and the hours it projects until the hold line.
public struct MemRunawayProjection: Equatable, Sendable {
    public var hoursToHold: Double
    public var windowSeconds: Double
    public var slopeBytesPerHour: Double
    public var severity: Severity
}

public enum MemRunaway {
    static let gib = 1024.0 * 1024.0 * 1024.0

    /// Judge every live process. `history` is keyed by `MemoryProcess.id`. `hourly`
    /// is the hourly minimum footprint of that id. `baselines` is keyed by process
    /// id, in bytes. `held` is how long each process id has stayed at or above
    /// `holdGiB`, in sampled seconds. `holding` is the severity of an already-open
    /// incident for that workload: once open, the incident stays while a window
    /// is still a significant rise, or an absolute line holds. `born` is when
    /// each id was first seen, so hourly windows can drop the first hour.
    public static func outcome(now: Double, processes: [MemoryProcess], history: [String: [FootprintPoint]],
                               hourly: [String: [FootprintPoint]] = [:],
                               baselines: [String: UInt64], held: [String: Double], ramBytes: UInt64,
                               memPercent: Double, rules: RuleConfig, scope: ScopeConfig,
                               tickSeconds: Double, holding: [String: Severity] = [:],
                               born: [String: Double] = [:]) -> MemRunawayOutcome {
        let eligible = processes.filter { scope.includes($0.workload) }
        var byWorkload: [String: Finding] = [:]
        var offenders: [String: MemoryProcess] = [:]
        var seen = Set<String>()
        for process in eligible {
            seen.insert(process.workload)
            guard !isVM(process.name, rules: rules) else { continue }
            let id = process.id.isEmpty ? "\(process.pid):\(process.name)" : process.id
            guard let finding = judge(now: now, process: process, history: history[id] ?? [],
                                      hourly: hourly[id] ?? [],
                                      baseline: baselines[id] ?? baselines[process.name], held: held[id] ?? 0,
                                      ramBytes: ramBytes, memPercent: memPercent, rules: rules,
                                      tickSeconds: tickSeconds, holding: holding[process.workload],
                                      born: born[id])
            else { continue }
            if let have = byWorkload[process.workload] {
                if finding.severity < have.severity { continue }
                let haveBytes = have.evidence.numbers["mem_bytes"] ?? 0
                if finding.severity == have.severity, Double(process.memBytes) <= haveBytes { continue }
            }
            byWorkload[process.workload] = finding
            offenders[process.workload] = process
        }
        var clears = Set<PairKey>()
        for workload in seen where byWorkload[workload] == nil {
            clears.insert(PairKey(workload: workload, rule: .memRunaway))
        }
        let findings = byWorkload.keys.sorted().compactMap { byWorkload[$0] }
        let named = findings.compactMap { finding in finding.workload.flatMap { offenders[$0] } }
        return MemRunawayOutcome(findings: findings, offenders: named, clears: clears)
    }

    public static func isVM(_ name: String, rules: RuleConfig) -> Bool {
        rules.memRunawayVMNames.contains(name)
    }

    public static func isModel(_ name: String, rules: RuleConfig) -> Bool {
        rules.memRunawayModelNames.contains(name)
    }

    /// 25th percentile of one instance's hourly footprints. A leak that fills a
    /// minority of the lookback does not lift that instance's typical.
    public static func typical(of hourlyMiB: [Int]) -> Int? {
        let values = hourlyMiB.filter { $0 > 0 }.sorted()
        guard !values.isEmpty else { return nil }
        let index = min(values.count - 1, max(0, Int((Double(values.count - 1) * 0.25).rounded(.down))))
        return values[index]
    }

    /// Lower median of each instance's typical footprint. Many tiny copies of a
    /// name do not pull the baseline toward zero. Even counts take the lower of
    /// the two middle values, so one leaked instance cannot lift a two-instance name.
    public static func baseline(of instanceTypicalMiB: [Int]) -> UInt64? {
        let values = instanceTypicalMiB.filter { $0 > 0 }.sorted()
        guard !values.isEmpty else { return nil }
        return UInt64(values[(values.count - 1) / 2]) << 20
    }

    /// How far above baseline the floor must sit before a projection is judged.
    public static func ordinaryMargin(baseline: UInt64) -> UInt64 {
        max(MemRunawayRule.materialRiseBytes, baseline / 20)
    }

    /// Theil–Sen slope in bytes per hour, and the fraction of rising pairs.
    public static func trend(of points: [FootprintPoint]) -> (slope: Double, rising: Double)? {
        let pts = thin(points, limit: MemRunawayRule.trendMaxPoints)
        guard pts.count >= 3 else { return nil }
        var slopes: [Double] = []
        var rising = 0
        var pairs = 0
        for i in 0..<pts.count {
            for j in (i + 1)..<pts.count {
                let dt = pts[j].ts - pts[i].ts
                guard dt > 0 else { continue }
                pairs += 1
                let dy = Double(pts[j].bytes) - Double(pts[i].bytes)
                if dy > 0 { rising += 1 }
                slopes.append(dy / dt * 3600)
            }
        }
        guard !slopes.isEmpty, pairs > 0 else { return nil }
        slopes.sort()
        let mid = slopes.count / 2
        let slope = slopes.count.isMultiple(of: 2)
            ? (slopes[mid - 1] + slopes[mid]) / 2
            : slopes[mid]
        return (slope, Double(rising) / Double(pairs))
    }

    /// Rolling minimum over `sub` seconds, so a spike does not lift the floor.
    public static func rollingMinimum(_ points: [FootprintPoint], sub: Double) -> [FootprintPoint] {
        guard sub > 0, points.count >= 2 else { return points }
        var out: [FootprintPoint] = []
        out.reserveCapacity(points.count)
        for i in 0..<points.count {
            var floor = points[i].bytes
            var k = i
            while k >= 0, points[i].ts - points[k].ts <= sub {
                if points[k].bytes < floor { floor = points[k].bytes }
                k -= 1
            }
            out.append(FootprintPoint(ts: points[i].ts, bytes: floor))
        }
        return out
    }

    /// Project hours until `limit` from significant windows. A window of length W
    /// may only forecast a horizon of `k·W`. Nil when no window is significant
    /// or the soonest horizon is still beyond warn.
    public static func projection(now: Double, current: UInt64, history: [FootprintPoint],
                                  hourly: [FootprintPoint], limit: UInt64,
                                  warnK: Double, criticalK: Double, born: Double? = nil) -> MemRunawayProjection? {
        significant(now: now, current: current, history: history, hourly: hourly, limit: limit,
                    warnK: warnK, criticalK: criticalK, born: born, requireHorizon: true)
    }

    /// True when some window is still a rising leak, even if the hold line is
    /// farther away than the warn horizon. Used to keep an open incident.
    public static func rising(now: Double, current: UInt64, history: [FootprintPoint],
                              hourly: [FootprintPoint], limit: UInt64, born: Double? = nil) -> Bool {
        significant(now: now, current: current, history: history, hourly: hourly, limit: limit,
                    warnK: MemRunawayRule.warnHorizonK, criticalK: MemRunawayRule.criticalHorizonK,
                    born: born, requireHorizon: false) != nil
    }

    static func significant(now: Double, current: UInt64, history: [FootprintPoint],
                            hourly: [FootprintPoint], limit: UInt64,
                            warnK: Double, criticalK: Double, born: Double?,
                            requireHorizon: Bool) -> MemRunawayProjection? {
        guard current < limit, warnK > 0 else { return nil }
        var best: MemRunawayProjection?
        func consider(window: Double, points: [FootprintPoint], sub: Double) {
            let slice = points.filter { $0.ts >= now - window && $0.ts <= now }
            guard slice.count >= 4, let first = slice.first, let last = slice.last,
                  last.ts - first.ts + 0.5 >= window / 2
            else { return }
            let floor = sub > 0 ? rollingMinimum(thin(slice, limit: MemRunawayRule.trendMaxPoints), sub: sub) : slice
            guard let trend = trend(of: floor), trend.slope > 0,
                  trend.rising + 1e-12 >= MemRunawayRule.risingPairFraction,
                  recentRise(floor, now: now, window: window)
            else { return }
            let hours = Double(limit - current) / trend.slope
            let windowHours = window / 3600
            let severity: Severity
            if hours < criticalK * windowHours {
                severity = .critical
            } else if hours < warnK * windowHours {
                severity = .warn
            } else if requireHorizon {
                return
            } else {
                severity = .warn
            }
            let candidate = MemRunawayProjection(hoursToHold: hours, windowSeconds: window,
                                                 slopeBytesPerHour: trend.slope, severity: severity)
            if let have = best {
                if candidate.severity < have.severity { return }
                if candidate.severity == have.severity, candidate.hoursToHold >= have.hoursToHold { return }
            }
            best = candidate
        }
        for window in MemRunawayRule.sampleWindows {
            consider(window: window, points: history, sub: max(60, window / 6))
        }
        let settled = hourlyAfterStartup(hourly, born: born ?? history.first?.ts ?? hourly.first?.ts)
        for window in MemRunawayRule.hourlyWindows {
            consider(window: window, points: settled, sub: 0)
        }
        return best
    }

    /// Drop each process's first hour from the hourly windows. Startup load is
    /// ordinary; a leak is a rise that continues after that.
    static func hourlyAfterStartup(_ hourly: [FootprintPoint], born: Double?) -> [FootprintPoint] {
        guard let born else { return hourly }
        return hourly.filter { $0.ts + 0.5 >= born + 3600 }
    }

    /// The recent half of the window must itself rise by a material amount, so
    /// one step and a flat tail is not a leak.
    static func recentRise(_ points: [FootprintPoint], now: Double, window: Double) -> Bool {
        let recent = points.filter { $0.ts + 0.5 >= now - window / 2 }
        guard let first = recent.first, let last = recent.last, last.ts > first.ts else { return false }
        return last.bytes >= first.bytes &+ MemRunawayRule.materialRiseBytes
    }

    static func thin(_ points: [FootprintPoint], limit: Int) -> [FootprintPoint] {
        guard points.count > limit, limit >= 2 else { return points }
        let last = points.count - 1
        var out: [FootprintPoint] = []
        var previous = -1
        for i in 0..<limit {
            let index = Int((Double(i) * Double(last) / Double(limit - 1)).rounded())
            if index != previous {
                out.append(points[index])
                previous = index
            }
        }
        return out
    }

    static func judge(now: Double, process: MemoryProcess, history: [FootprintPoint],
                      hourly: [FootprintPoint], baseline: UInt64?,
                      held: Double, ramBytes: UInt64, memPercent: Double, rules: RuleConfig,
                      tickSeconds: Double, holding: Severity? = nil, born: Double? = nil) -> Finding? {
        let bytes = process.memBytes
        let holdBytes = UInt64(rules.memRunawayHoldGiB * gib)
        let immediateBytes = UInt64(rules.memRunawayImmediateGiB * gib)
        var severity: Severity?
        var reasons: [String] = []
        if holdBytes > 0, bytes >= holdBytes {
            if immediateBytes > 0, bytes >= immediateBytes {
                severity = .critical
                reasons.append("immediate")
            } else if held + 0.5 >= rules.memRunawayHoldSeconds {
                severity = .critical
                reasons.append("held")
            }
        }
        let series = history.filter { $0.ts <= now }
        let hours = hourly.isEmpty ? hourlyMinima(from: series) : hourly.filter { $0.ts <= now }
        let lifetime = (born ?? series.first?.ts).map { now - $0 } ?? 0
        var projected: MemRunawayProjection?
        if holdBytes > 0, bytes < holdBytes, lifetime + 0.5 >= rules.memRunawayRiseSeconds {
            let floor = recentFloor(now: now, current: bytes, history: series)
            let leftOrdinary: Bool
            if let baseline, baseline > 0 {
                leftOrdinary = floor > baseline &+ ordinaryMargin(baseline: baseline)
            } else {
                leftOrdinary = false
            }
            if leftOrdinary {
                projected = projection(now: now, current: bytes, history: series, hourly: hours,
                                       limit: holdBytes, warnK: rules.memRunawayWarnHorizonK,
                                       criticalK: rules.memRunawayCriticalHorizonK, born: born ?? series.first?.ts)
                if let projected {
                    if projected.severity == .critical {
                        severity = .critical
                    } else if severity == nil {
                        severity = .warn
                    }
                    reasons.append("daemon")
                }
            }
            let stillRising = leftOrdinary && rising(now: now, current: bytes, history: series, hourly: hours,
                                                     limit: holdBytes, born: born ?? series.first?.ts)
            if severity == nil, let holding, stillRising {
                severity = holding
                reasons.append("daemon")
            } else if let holding, holding > (severity ?? .info), stillRising {
                severity = holding
                if !reasons.contains("daemon") { reasons.append("daemon") }
            }
        }
        guard let severity else { return nil }

        let rate = projected?.slopeBytesPerHour
            ?? growthRate(now: now, current: bytes, history: series, window: min(rules.memRunawayRiseSeconds, max(tickSeconds, lifetime)))
        let remainingRAM = ramBytes > 0 ? Double(ramBytes) * max(0, 1 - memPercent / 100) : 0
        let hoursToHold: Double? = {
            if let projected { return projected.hoursToHold }
            guard rate > 0, holdBytes > bytes else { return nil }
            return Double(holdBytes - bytes) / rate
        }()
        let hoursToFull: Double? = rate > 0 && remainingRAM > 0 ? remainingRAM / rate : nil
        let who = "\(TextSafety.clean(process.name)) (pid \(process.pid))"
        var parts: [String] = ["\(who) holds \(Format.bytes(bytes))"]
        if ramBytes > 0 {
            parts[0] += " (\(Format.percent(Double(bytes) / Double(ramBytes))) of RAM)"
        }
        if let baseline, baseline > 0, reasons.contains("daemon") {
            parts.append("\(Format.bytes(UInt64(max(0, Double(bytes) - Double(baseline))))) above its baseline of \(Format.bytes(baseline))")
        }
        if rate > 0 {
            parts.append("growing at \(Format.bytes(UInt64(rate))) per hour")
        } else if rate < 0 {
            parts.append("shrinking at \(Format.bytes(UInt64(-rate))) per hour")
        }
        if let hoursToHold {
            parts.append("at this rate the \(Format.bytes(holdBytes)) line is \(Format.duration(hoursToHold * 3600)) away")
        }
        if let hoursToFull {
            parts.append("at this rate memory fills in \(Format.duration(hoursToFull * 3600))")
        } else if remainingRAM > 0, bytes >= holdBytes {
            parts.append("the machine has about \(Format.bytes(UInt64(remainingRAM))) of RAM left")
        }
        let action: String
        if reasons.contains("daemon") {
            action = "Restart or update \(TextSafety.clean(process.name)); a leak this size will keep growing."
        } else {
            action = "Stop this process, then find why it allocated this much."
        }
        let text = parts.joined(separator: "; ") + ". " + action
        var numbers: [String: Double] = [
            "mem_bytes": Double(bytes),
            "pid": Double(process.pid),
            "held_seconds": held,
            "growth_bytes_per_hour": rate,
            "ram_bytes": Double(ramBytes),
            "remaining_bytes": remainingRAM,
        ]
        if let baseline { numbers["baseline_bytes"] = Double(baseline) }
        if let hoursToHold { numbers["hours_to_hold"] = hoursToHold }
        if let hoursToFull { numbers["hours_to_full"] = hoursToFull }
        if let projected {
            numbers["projection_window_seconds"] = projected.windowSeconds
        }
        if reasons.contains("immediate") { numbers["immediate"] = 1 }
        if reasons.contains("held") { numbers["held"] = 1 }
        if reasons.contains("daemon") { numbers["daemon"] = 1 }
        return Finding(
            workload: process.workload, rule: .memRunaway, severity: severity,
            evidence: Evidence(window: reasons.contains("held") ? rules.memRunawayHoldSeconds : tickSeconds,
                               finding: text, numbers: numbers)
        )
    }

    static func hourlyMinima(from series: [FootprintPoint]) -> [FootprintPoint] {
        var out: [FootprintPoint] = []
        var bucket: Int?
        var floor: UInt64 = 0
        var stamp = 0.0
        for point in series {
            let hour = Int(point.ts / 3600)
            if bucket == nil {
                bucket = hour
                floor = point.bytes
                stamp = point.ts
            } else if hour != bucket {
                out.append(FootprintPoint(ts: stamp, bytes: floor))
                bucket = hour
                floor = point.bytes
                stamp = point.ts
            } else if point.bytes < floor {
                floor = point.bytes
            }
        }
        if bucket != nil { out.append(FootprintPoint(ts: stamp, bytes: floor)) }
        return out
    }

    static func recentFloor(now: Double, current: UInt64, history: [FootprintPoint]) -> UInt64 {
        var floor = current
        for point in history where point.ts >= now - 900 && point.ts <= now {
            if point.bytes < floor { floor = point.bytes }
        }
        return floor
    }

    /// Bytes per hour from the oldest sample still inside `window` to now. Zero when
    /// the history is too short to measure a rate.
    static func growthRate(now: Double, current: UInt64, history: [FootprintPoint], window: Double) -> Double {
        let from = now - max(window, 1)
        guard let first = history.first(where: { $0.ts >= from }) ?? history.first, now > first.ts else { return 0 }
        let hours = (now - first.ts) / 3600
        guard hours > 0 else { return 0 }
        return (Double(current) - Double(first.bytes)) / hours
    }
}
