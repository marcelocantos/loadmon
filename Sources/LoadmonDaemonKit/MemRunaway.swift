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
    /// A rise has to lift the windowed minimum by this much. Endpoint jitter of a
    /// few mebibytes is not a leak.
    public static let materialRiseBytes: UInt64 = 256 << 20
    /// An instance needs this many hourly samples before it contributes a typical.
    public static let baselineMinHours = 6
    /// Parallels, OrbStack, Apple Virtualization guests, and the Android / qemu
    /// guests this Mac runs. An explicit list, not a guess from the name.
    public static let vmNames = [
        "prl_vm_app",
        "qemu-system-aarch64",
        "qemu-system-aarch64-headless",
        "qemu-system-xtensa",
        "emulator",
        "OrbStack Helper",
        "com.apple.Virtualization.VirtualMachine",
    ]
    /// Local model runners on this 128 GB Mac. Crossing an absolute line is a
    /// warning: loading a model is ordinary work here, not a runaway.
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

public enum MemRunaway {
    static let gib = 1024.0 * 1024.0 * 1024.0

    /// Judge every live process. `history` is keyed by `MemoryProcess.id`. `baselines`
    /// is keyed by process name, in bytes. `held` is how long each process id has
    /// stayed at or above `holdGiB`, in sampled seconds. `holding` is the severity of
    /// an already-open incident for that workload: once open, the incident stays
    /// while the process remains above baseline plus the warn margin.
    public static func outcome(now: Double, processes: [MemoryProcess], history: [String: [FootprintPoint]],
                               baselines: [String: UInt64], held: [String: Double], ramBytes: UInt64,
                               memPercent: Double, rules: RuleConfig, scope: ScopeConfig,
                               tickSeconds: Double, holding: [String: Severity] = [:]) -> MemRunawayOutcome {
        let eligible = processes.filter { scope.includes($0.workload) }
        var byWorkload: [String: Finding] = [:]
        var offenders: [String: MemoryProcess] = [:]
        var seen = Set<String>()
        for process in eligible {
            seen.insert(process.workload)
            guard !isVM(process.name, rules: rules) else { continue }
            let id = process.id.isEmpty ? "\(process.pid):\(process.name)" : process.id
            guard let finding = judge(now: now, process: process, history: history[id] ?? [],
                                      baseline: baselines[process.name], held: held[id] ?? 0,
                                      ramBytes: ramBytes, memPercent: memPercent, rules: rules,
                                      tickSeconds: tickSeconds, holding: holding[process.workload])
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

    /// Median of each instance's typical footprint. Many tiny copies of a name
    /// do not pull the baseline toward zero.
    public static func baseline(of instanceTypicalMiB: [Int]) -> UInt64? {
        let values = instanceTypicalMiB.filter { $0 > 0 }.sorted()
        guard !values.isEmpty else { return nil }
        return UInt64(values[values.count / 2]) << 20
    }

    /// True when the later half's minimum footprint sits at least `material`
    /// above the earlier half's minimum. Two endpoints cannot say this: jitter
    /// on a flat process lifts one sample without lifting the floor.
    public static func materialRise(now: Double, current: UInt64, history: [FootprintPoint],
                                    window: Double, material: UInt64 = MemRunawayRule.materialRiseBytes) -> Bool {
        let series = history.filter { $0.ts <= now }
        let start = now - window
        let mid = now - window / 2
        let earlier = series.filter { $0.ts >= start && $0.ts < mid }.map(\.bytes)
        var later = series.filter { $0.ts >= mid && $0.ts <= now }.map(\.bytes)
        later.append(current)
        guard let earlierMin = earlier.min(), let laterMin = later.min() else { return false }
        return laterMin >= earlierMin &+ material
    }

    static func judge(now: Double, process: MemoryProcess, history: [FootprintPoint], baseline: UInt64?,
                      held: Double, ramBytes: UInt64, memPercent: Double, rules: RuleConfig,
                      tickSeconds: Double, holding: Severity? = nil) -> Finding? {
        let bytes = process.memBytes
        let holdBytes = UInt64(rules.memRunawayHoldGiB * gib)
        let immediateBytes = UInt64(rules.memRunawayImmediateGiB * gib)
        let model = isModel(process.name, rules: rules)
        var severity: Severity?
        var reasons: [String] = []
        if holdBytes > 0, bytes >= holdBytes {
            if immediateBytes > 0, bytes >= immediateBytes {
                severity = model ? .warn : .critical
                reasons.append("immediate")
            } else if held + 0.5 >= rules.memRunawayHoldSeconds {
                severity = model ? .warn : .critical
                reasons.append("held")
            }
        }
        let series = history.filter { $0.ts <= now }
        let rise = rules.memRunawayRiseSeconds
        let lifetime = series.first.map { now - $0.ts } ?? 0
        let rising = materialRise(now: now, current: bytes, history: series, window: rise)
        if let baseline, baseline > 0, lifetime + 0.5 >= rise, rising {
            let above = Double(bytes) - Double(baseline)
            if above >= rules.memRunawayDaemonCriticalGiB * gib {
                severity = .critical
                reasons.append("daemon")
            } else if above >= rules.memRunawayDaemonWarnGiB * gib {
                if severity == nil { severity = .warn }
                reasons.append("daemon")
            }
        }
        if severity == nil, let holding, let baseline, baseline > 0 {
            let margin = UInt64(max(0, rules.memRunawayDaemonWarnGiB) * gib)
            if bytes >= baseline &+ margin {
                severity = holding
                reasons.append("daemon")
            }
        } else if let holding, holding > (severity ?? .info), let baseline, baseline > 0 {
            let margin = UInt64(max(0, rules.memRunawayDaemonWarnGiB) * gib)
            if bytes >= baseline &+ margin {
                severity = holding
                if !reasons.contains("daemon") { reasons.append("daemon") }
            }
        }
        guard let severity else { return nil }

        let rate = growthRate(now: now, current: bytes, history: series, window: min(rise, max(tickSeconds, lifetime)))
        let remaining = ramBytes > 0 ? Double(ramBytes) * max(0, 1 - memPercent / 100) : 0
        let hoursToFull: Double? = rate > 0 && remaining > 0 ? remaining / rate : nil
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
        if let hoursToFull {
            parts.append("at this rate memory fills in \(Format.duration(hoursToFull * 3600))")
        } else if remaining > 0, bytes >= holdBytes {
            parts.append("the machine has about \(Format.bytes(UInt64(remaining))) of RAM left")
        }
        let action: String
        if model, reasons.contains("immediate") || reasons.contains("held") {
            action = "A local model runner holding this much is ordinary on this Mac; stop it if the machine is paging."
        } else if reasons.contains("daemon") {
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
            "remaining_bytes": remaining,
        ]
        if let baseline { numbers["baseline_bytes"] = Double(baseline) }
        if let hoursToFull { numbers["hours_to_full"] = hoursToFull }
        if reasons.contains("immediate") { numbers["immediate"] = 1 }
        if reasons.contains("held") { numbers["held"] = 1 }
        if reasons.contains("daemon") { numbers["daemon"] = 1 }
        return Finding(
            workload: process.workload, rule: .memRunaway, severity: severity,
            evidence: Evidence(window: reasons.contains("held") ? rules.memRunawayHoldSeconds : tickSeconds,
                               finding: text, numbers: numbers)
        )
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
