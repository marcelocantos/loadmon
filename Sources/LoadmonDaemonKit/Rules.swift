// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// System state and findings. Section 9 of docs/design.md. Pure: values in, values out.

public enum Severity: String, Sendable, Comparable, CaseIterable {
    case info, warn, critical

    private var rank: Int {
        switch self {
        case .info: return 0
        case .warn: return 1
        case .critical: return 2
        }
    }

    public static func < (lhs: Severity, rhs: Severity) -> Bool { lhs.rank < rhs.rank }
}

public enum RuleName: String, Sendable, CaseIterable {
    case orphan
    case cpuContention = "cpu_contention"
    case cpuRunaway = "cpu_runaway"
    case memPressure = "mem_pressure"
    case memGrowth = "mem_growth"
    /// One sample: a footprint past a share of RAM, pressure level 2, or a swap jump.
    case memory
    case diskWriter = "disk_writer"
    /// A project kept space after its runs (section 24.4). Its workload is `project:<path>`.
    case diskRetained = "disk_retained"
    case unattributed

    /// The dimension heaviest processes are ranked by in the evidence.
    public var dimension: Dimension {
        switch self {
        case .orphan, .cpuContention, .cpuRunaway, .unattributed: return .cpu
        case .memPressure, .memGrowth, .memory: return .mem
        case .diskWriter, .diskRetained: return .written
        }
    }
}

public enum Dimension: String, Sendable {
    case cpu, mem, written
}

/// What a workload's driver is doing. Section 7.5.
public enum DriverState: Equatable, Sendable {
    case active
    case idle(since: Double)
    case gone(since: Double)
    case unknown

    public var name: String {
        switch self {
        case .active: return "active"
        case .idle: return "idle"
        case .gone: return "gone"
        case .unknown: return "unknown"
        }
    }

    public var since: Double? {
        switch self {
        case let .idle(since), let .gone(since): return since
        default: return nil
        }
    }
}

/// One stored-resolution system sample.
public struct SysPoint: Equatable, Sendable {
    public var ts: Double
    public var cpu: Double
    public var mem: Double
    public var memPressure: Int
    public var swapBytes: UInt64
    public var diskFreeBytes: UInt64
    var diskMeasured: Bool

    public init(ts: Double, cpu: Double, mem: Double, memPressure: Int, swapBytes: UInt64, diskFreeBytes: UInt64,
                diskMeasured: Bool = true) {
        self.ts = ts
        self.cpu = cpu
        self.mem = mem
        self.memPressure = memPressure
        self.swapBytes = swapBytes
        self.diskFreeBytes = diskFreeBytes
        self.diskMeasured = diskMeasured
    }
}

/// One workload over one fold.
public struct WorkloadFold: Equatable, Sendable {
    public var cpuNs: UInt64 = 0
    public var memBytes: UInt64 = 0
    public var writtenBytes: UInt64 = 0
    public var procs = 0

    public init(cpuNs: UInt64 = 0, memBytes: UInt64 = 0, writtenBytes: UInt64 = 0, procs: Int = 0) {
        self.cpuNs = cpuNs
        self.memBytes = memBytes
        self.writtenBytes = writtenBytes
        self.procs = procs
    }
}

/// Every workload's load over one fold, and the whole machine's CPU over the same ticks.
public struct FoldPoint: Equatable, Sendable {
    /// End of the fold.
    public var ts: Double
    public var seconds: Double
    public var systemCPUNs: UInt64
    public var workloads: [String: WorkloadFold]

    public init(ts: Double, seconds: Double, systemCPUNs: UInt64, workloads: [String: WorkloadFold]) {
        self.ts = ts
        self.seconds = seconds
        self.systemCPUNs = systemCPUNs
        self.workloads = workloads
    }
}

public struct RuleInput: Sendable {
    public var now: Double
    public var samples: [SysPoint]
    public var folds: [FoldPoint]
    /// Live workloads and their kinds. A workload absent here is not evaluated.
    public var kinds: [String: String]
    public var drivers: [String: DriverState]
    public var ncpu: Int
    public var ramBytes: UInt64
    public var tickSeconds: Double
    public var rules: RuleConfig
    public var scope: ScopeConfig
    public var dev: DevConfig
    /// When the overall level last became something other than `ok`, if it is not `ok` now.
    public var levelSince: Double?
    /// Each workload's project and that project's envelope (section 24). Absent: no profile.
    public var profiles: [String: ProfileView]
    public var profileConfig: ProfileConfig
    /// Standing retained-space alerts, one finding each.
    public var alerts: [RetainedAlert]
    /// The disk level at the last evaluation, and since when the forecast alone has been clear
    /// (no floor, no projection) if it is. Nil for a first evaluation: a level is held only
    /// once it has been set (🎯T76).
    public var previousDisk: SystemState.Disk?
    public var diskClearSince: Double?

    public init(now: Double, samples: [SysPoint], folds: [FoldPoint], kinds: [String: String],
                drivers: [String: DriverState], ncpu: Int, ramBytes: UInt64, tickSeconds: Double,
                rules: RuleConfig, scope: ScopeConfig = ScopeConfig(), dev: DevConfig = DevConfig(),
                levelSince: Double? = nil, profiles: [String: ProfileView] = [:],
                profileConfig: ProfileConfig = ProfileConfig(), alerts: [RetainedAlert] = [],
                previousDisk: SystemState.Disk? = nil, diskClearSince: Double? = nil) {
        self.previousDisk = previousDisk
        self.diskClearSince = diskClearSince
        self.now = now
        self.samples = samples
        self.folds = folds
        self.kinds = kinds
        self.drivers = drivers
        self.ncpu = ncpu
        self.ramBytes = ramBytes
        self.tickSeconds = tickSeconds
        self.rules = rules
        self.scope = scope
        self.dev = dev
        self.levelSince = levelSince
        self.profiles = profiles
        self.profileConfig = profileConfig
        self.alerts = alerts
    }
}

/// A workload's project as the rules see it.
public struct ProfileView: Equatable, Sendable {
    public var project: String
    /// Every live workload in the project, this one included.
    public var members: [String]
    public var envelope: Envelope?
    /// How long the project's current run has lasted, if one is going.
    public var runSeconds: Double?

    public init(project: String, members: [String], envelope: Envelope?, runSeconds: Double?) {
        self.project = project
        self.members = members
        self.envelope = envelope
        self.runSeconds = runSeconds
    }
}

/// A finding a profile kept quiet, and the numbers that decided it.
public struct Quiet: Equatable, Sendable {
    public var workload: String
    public var rule: RuleName
    public var project: String
    /// `written_bytes` (over `disk_writer`'s window), `cores`, `mem_bytes` or `run_seconds`.
    public var measure: String
    public var value: Double
    public var limit: Double
    public var runs: Int

    public var pair: PairKey { PairKey(workload: workload, rule: rule) }
}

public enum Level: String, Sendable {
    case ok, busy, critical
}

public struct SystemState: Equatable, Sendable {
    public enum CPU: String, Sendable { case ok, busy }
    public enum Memory: String, Sendable { case ok, warn, critical }
    public enum Disk: String, Sendable { case ok, low, critical }

    public var cpu: CPU = .ok
    public var cpuPercent = 0.0
    public var memory: Memory = .ok
    public var memPercent = 0.0
    public var memPressure = 1
    public var swapBytes: UInt64 = 0
    public var disk: Disk = .ok
    public var freeBytes: UInt64 = 0
    var diskMeasured = false
    /// Whether the volume probe is answering (🎯T76). `stale` once it has not answered for
    /// `diskGapSeconds` of observed time: nothing is forecast from old readings, so a level that
    /// reads `ok` then means "unknown", and the report says so instead of `ok`.
    public var diskProbe: DiskProbe = .none
    /// Observed seconds since the last disk reading (or since the first sample, when there has
    /// been none). Nil with no samples.
    public var diskReadingAgeSeconds: Double?

    public enum DiskProbe: String, Sendable { case fresh, stale, none }

    /// The disk state as reported: `stale` in place of an `ok` that only means nothing could be
    /// forecast. A held `low` or a floor stays as it is; `stale` never pages.
    public var diskReport: String { disk == .ok && diskProbe == .stale ? "stale" : disk.rawValue }
    public var hoursToFull: Double?
    /// How fast free space falls, in bytes an hour, from the line through the projection
    /// window: negative when it rises. Nil only when the samples span less than half the window.
    public var fillBytesPerHour: Double?
    /// The hour's line as fitted now, without the sustained-evidence rule `fillBytesPerHour`
    /// answers to (🎯T76). For a reader who wants to see a burst the level ignores.
    public var rawFillBytesPerHour: Double?
    /// The level before a held `low` was applied: `ok` while the forecast is clear even if the
    /// level is still held at `low`.
    var diskUnheld: Disk = .ok
    public var projectionSeconds: Double = 0
    /// The same over the burst window (🎯T11): minutes, so a burst that would fill the disk
    /// before the hour's line catches up shows. Nil when the samples span less than half of it.
    public var burstFillBytesPerHour: Double?
    public var burstHoursToFull: Double?
    public var burstSeconds: Double = 0
    /// How far free space fell over the burst window (0 when it rose).
    public var burstFellBytes: Double = 0
    /// Which projection set the level: the burst's once free space fell at least the burst
    /// minimum in its window and it fills sooner, otherwise the hour's.
    public var projection: Projection = .hour

    public enum Projection: String, Sendable { case hour, burst }

    /// The time to full the level used.
    public var levelHoursToFull: Double? { projection == .burst ? burstHoursToFull : hoursToFull }

    public var level: Level {
        if memory == .critical || disk == .critical { return .critical }
        if cpu == .busy || memory == .warn || disk == .low { return .busy }
        return .ok
    }

    public var advice: String {
        var reasons: [String] = []
        if cpu == .busy { reasons.append("CPU has been above its busy threshold for 5 minutes") }
        if memory != .ok { reasons.append("memory pressure is \(memory.rawValue)") }
        if disk != .ok {
            reasons.append(String(format: "the disk has %@ free", Format.bytes(freeBytes)))
        }
        let probe = diskProbe == .stale
            ? " The disk probe has not answered for \(Format.duration(diskReadingAgeSeconds ?? 0)), so whether the disk is filling is unknown."
            : ""
        guard !reasons.isEmpty else { return "No pressure: heavy work is fine." + probe }
        return "Defer heavy work if you can: " + reasons.joined(separator: "; ") + "." + probe
    }
}

public struct Evidence: Equatable, Sendable {
    public var window: Double
    public var finding: String
    public var numbers: [String: Double]

    public init(window: Double, finding: String, numbers: [String: Double]) {
        self.window = window
        self.finding = finding
        self.numbers = numbers
    }
}

public struct Finding: Equatable, Sendable {
    public var workload: String?
    public var rule: RuleName
    public var severity: Severity
    public var evidence: Evidence

    public var pair: PairKey { PairKey(workload: workload, rule: rule) }
}

public struct PairKey: Hashable, Sendable {
    public var workload: String?
    public var rule: RuleName

    public init(workload: String?, rule: RuleName) {
        self.workload = workload
        self.rule = rule
    }
}

public struct Evaluation: Sendable {
    public var system: SystemState
    public var findings: [Finding]
    /// Pairs whose clear condition holds now.
    public var clears: Set<PairKey>
    /// Workloads that meet a rule's load condition (orphan's load half), whose driver is worth polling.
    public var loaded: Set<String>
    /// Findings a project profile kept quiet. Their pairs are in `clears`.
    public var quiet: [Quiet] = []
}

/// Thresholds for the one-sample `memory` rule. A profile cannot quiet it.
public enum MemoryRule {
    /// A process, or one workload's processes together, at or above this share of physical memory.
    public static let ramShare = 0.5
    /// Swap growth, in GiB, since the previous sample. Zero disables that trigger.
    public static let swapGrowthGiB = 4.0
    /// Argument vector stored on the incident: how many arguments, and how long each may be.
    public static let maxArguments = 64
    public static let maxArgumentBytes = 1024
    /// The whole stored vector, in bytes of the cleaned strings.
    public static let maxArgumentListBytes = 8192
    /// A `KERN_PROCARGS2` block larger than this is not read. The incident still names the pid.
    public static let maxProbeBytes = 2 * 1024 * 1024
}

/// One process as the memory rule sees it on a single sample.
public struct MemoryProcess: Equatable, Sendable {
    public var workload: String
    public var pid: Int32
    public var name: String
    public var memBytes: UInt64
    public var cwd: String
    public var id: String

    public init(workload: String, pid: Int32, name: String, memBytes: UInt64, cwd: String = "", id: String = "") {
        self.workload = workload
        self.pid = pid
        self.name = name
        self.memBytes = memBytes
        self.cwd = cwd
        self.id = id
    }
}

/// The memory rule's finding for this sample, and the process it names.
public struct MemoryOutcome: Equatable, Sendable {
    public var finding: Finding?
    public var offender: MemoryProcess?

    public init(finding: Finding? = nil, offender: MemoryProcess? = nil) {
        self.finding = finding
        self.offender = offender
    }
}

public enum Rules {
    static let gib = 1024.0 * 1024 * 1024
    /// A fold boundary this close to a window's edge still meets the window.
    static let windowEdgeSlop = 0.5
    /// The rules a profile can quiet: the ones about a burst's size. `orphan` (cleanup),
    /// `mem_pressure` and `memory` (the machine's own state) are never quieted.
    public static let profiled: Set<RuleName> = [.diskWriter, .cpuContention, .cpuRunaway, .memGrowth]

    public static func evaluate(_ input: RuleInput) -> Evaluation {
        let system = systemState(input)
        let r = input.rules
        let now = input.now
        var findings: [Finding] = []
        var clears = Set<PairKey>()
        var loaded = Set<String>()
        let keys = input.kinds.keys.filter { input.scope.includes($0) }.sorted()
        let scoped = !input.scope.only.isEmpty

        // Seconds of `fold` that lie inside `[from, now]`.
        func overlap(_ fold: FoldPoint, from: Double) -> Double {
            let start = fold.ts - fold.seconds
            return max(0, min(fold.ts, now) - max(start, from))
        }
        // `total` scaled by the fraction of `fold` inside the window. A fold wholly inside
        // contributes all of it, so an aligned window is unchanged.
        func weighted(_ total: UInt64, _ fold: FoldPoint, from: Double) -> UInt64 {
            let inside = overlap(fold, from: from)
            guard inside > 0, fold.seconds > 0 else { return 0 }
            if inside >= fold.seconds { return total }
            return UInt64((Double(total) * inside / fold.seconds).rounded())
        }
        // Folds that meet the window, including one that starts before it and crosses its left edge.
        func folds(_ seconds: Double) -> ArraySlice<FoldPoint> {
            let from = now - seconds
            let start = input.folds.firstIndex { overlap($0, from: from) > 0 } ?? input.folds.count
            return input.folds[start...]
        }
        func covered(_ window: ArraySlice<FoldPoint>, _ seconds: Double) -> Bool {
            let from = now - seconds
            let span = window.reduce(0.0) { $0 + overlap($1, from: from) }
            return span >= seconds - Rules.windowEdgeSlop
        }
        func cpuNs(_ key: String, _ window: ArraySlice<FoldPoint>, _ seconds: Double) -> UInt64 {
            let from = now - seconds
            return window.reduce(0) { $0 &+ weighted($1.workloads[key]?.cpuNs ?? 0, $1, from: from) }
        }
        func written(_ key: String, _ window: ArraySlice<FoldPoint>, _ seconds: Double) -> UInt64 {
            let from = now - seconds
            return window.reduce(0) { $0 &+ weighted($1.workloads[key]?.writtenBytes ?? 0, $1, from: from) }
        }
        func systemCPU(_ window: ArraySlice<FoldPoint>, _ seconds: Double) -> UInt64 {
            let from = now - seconds
            return window.reduce(0) { $0 &+ weighted($1.systemCPUNs, $1, from: from) }
        }
        let latest = input.folds.last
        func memNow(_ key: String) -> UInt64 { latest?.workloads[key]?.memBytes ?? 0 }

        // Shares compare against the in-scope workloads when scope.only is set (section 18).
        let busyFolds = folds(r.cpuBusySeconds)
        let busyTotal: UInt64 = scoped
            ? keys.reduce(0) { $0 &+ cpuNs($1, busyFolds, r.cpuBusySeconds) }
            : systemCPU(busyFolds, r.cpuBusySeconds)
        let writerFolds = folds(r.diskWriterSeconds)
        let writtenTotal: UInt64 = keys.reduce(0) { $0 &+ written($1, writerFolds, r.diskWriterSeconds) }
        let largest = keys.max { memNow($0) == memNow($1) ? $0 > $1 : memNow($0) < memNow($1) }
        let freeDrop = freeFall(input.samples, since: now - r.diskWriterSeconds)

        // Profiles (section 24.3): a burst inside its project's envelope stays quiet, unless the
        // disk is below the floor.
        let pc = input.profileConfig
        let underFloor = system.diskMeasured && Double(system.freeBytes) < pc.floorGiB * gib
        let belowFloor = system.disk == .critical || underFloor
        // Say which of the two set the profile aside (🎯T4).
        let floorReason: String
        if underFloor {
            floorReason = "the disk has less than \(Format.bytes(UInt64(pc.floorGiB * gib))) free"
        } else if let hours = system.levelHoursToFull, hours < r.diskCriticalHoursToFull {
            floorReason = "the disk is projected to fill within \(Format.duration(hours * 3600))"
        } else {
            floorReason = "the disk is critical"
        }
        var quiet: [Quiet] = []
        func emit(_ finding: Finding) {
            guard pc.enabled, Rules.profiled.contains(finding.rule), let key = finding.workload,
                  let view = input.profiles[key], let envelope = view.envelope, envelope.runs >= pc.minRuns
            else {
                findings.append(finding)
                return
            }
            let members = view.members.isEmpty ? [key] : view.members
            var checks: [(measure: String, value: Double, limit: Double)] = []
            switch finding.rule {
            case .diskWriter:
                // The envelope's write peak is over windows as long as this rule's.
                let wrote = members.reduce(UInt64(0)) { $0 &+ written($1, writerFolds, r.diskWriterSeconds) }
                checks.append(("written_bytes", Double(wrote), Double(envelope.peakWrittenHourBytes) * pc.margin))
            case .cpuContention:
                let ns = members.reduce(UInt64(0)) { $0 &+ cpuNs($1, busyFolds, r.cpuBusySeconds) }
                checks.append(("cores", Double(ns) / 1e9 / r.cpuBusySeconds, envelope.peakCores * pc.margin))
            case .cpuRunaway:
                let runFolds = folds(r.runawaySeconds)
                let ns = members.reduce(UInt64(0)) { $0 &+ cpuNs($1, runFolds, r.runawaySeconds) }
                checks.append(("cores", Double(ns) / 1e9 / r.runawaySeconds, envelope.peakCores * pc.margin))
                checks.append(("run_seconds", view.runSeconds ?? r.runawaySeconds, envelope.longestSeconds * pc.margin))
            case .memGrowth:
                let mem = members.reduce(UInt64(0)) { $0 &+ memNow($1) }
                checks.append(("mem_bytes", Double(mem), Double(envelope.peakMemBytes) * pc.margin))
            default:
                break
            }
            let name = ProjectKey.name(view.project)
            var out = finding
            out.evidence.numbers["profile_runs"] = Double(envelope.runs)
            for check in checks {
                out.evidence.numbers["profile_\(check.measure)"] = check.value
                out.evidence.numbers["profile_\(check.measure)_limit"] = check.limit
            }
            if let over = checks.first(where: { $0.value > $0.limit }) {
                out.evidence.finding += " That is above project \(name)'s usual: \(Rules.describe(over.measure, over.value, window: r.diskWriterSeconds)) "
                    + "against at most \(Rules.describe(over.measure, over.limit, window: r.diskWriterSeconds)) over its last \(envelope.runs) runs."
                findings.append(out)
                return
            }
            if belowFloor {
                out.evidence.finding += " This is within project \(name)'s usual, but \(floorReason), so its profile does not apply."
                findings.append(out)
                return
            }
            let deciding = checks.first ?? ("none", 0, 0)
            quiet.append(Quiet(workload: key, rule: finding.rule, project: view.project, measure: deciding.measure,
                               value: deciding.value, limit: deciding.limit, runs: envelope.runs))
            clears.insert(finding.pair)
        }

        for key in keys {
            // orphan
            let idleFolds = folds(r.orphanIdleSeconds)
            let idleCores = Double(cpuNs(key, idleFolds, r.orphanIdleSeconds)) / 1e9 / r.orphanIdleSeconds
            let mem = memNow(key)
            let orphanLoad = idleCores >= r.orphanMinCores || Double(mem) >= r.orphanMinGiB * gib
            let orphanPair = PairKey(workload: key, rule: .orphan)
            if orphanLoad { loaded.insert(key) } else { clears.insert(orphanPair) }
            if orphanLoad, let driver = input.drivers[key], let since = driver.since, now - since >= r.orphanIdleSeconds {
                let what = driver.name == "gone" ? "The agent that started this workload has exited" : "The thread has been idle for \(Format.duration(now - since))"
                findings.append(Finding(
                    workload: key, rule: .orphan, severity: .warn,
                    evidence: Evidence(
                        window: r.orphanIdleSeconds,
                        finding: "\(what) but its processes still use \(Format.cores(idleCores)) cores and \(Format.bytes(mem)).",
                        numbers: ["cpu_cores": idleCores, "mem_bytes": Double(mem), "driver_idle_seconds": now - since]
                    )
                ))
            }

            // cpu_contention
            let busyNs = cpuNs(key, busyFolds, r.cpuBusySeconds)
            let contentionPair = PairKey(workload: key, rule: .cpuContention)
            if system.cpu == .busy, busyTotal > 0, Double(busyNs) >= r.contentionShare * Double(busyTotal) {
                let share = Double(busyNs) / Double(busyTotal)
                let cores = Double(busyNs) / 1e9 / r.cpuBusySeconds
                emit(Finding(
                    workload: key, rule: .cpuContention, severity: .warn,
                    evidence: Evidence(
                        window: r.cpuBusySeconds,
                        finding: String(format: "The machine has been at %.0f%% CPU for %@ and this workload is using %.0f%% of it (%@ cores).",
                                        system.cpuPercent, Format.duration(r.cpuBusySeconds), 100 * share, Format.cores(cores)),
                        numbers: ["cpu_cores": cores, "share": share, "system_cpu_percent": system.cpuPercent]
                    )
                ))
            } else {
                clears.insert(contentionPair)
            }

            // cpu_runaway: at least `cores` in every fold of the window.
            let runFolds = folds(r.runawaySeconds)
            let runaway = covered(runFolds, r.runawaySeconds) && !runFolds.isEmpty && runFolds.allSatisfy { fold in
                Double(fold.workloads[key]?.cpuNs ?? 0) / 1e9 / fold.seconds >= r.runawayCores
            }
            if runaway {
                let cores = Double(cpuNs(key, runFolds, r.runawaySeconds)) / 1e9 / r.runawaySeconds
                emit(Finding(
                    workload: key, rule: .cpuRunaway, severity: .warn,
                    evidence: Evidence(
                        window: r.runawaySeconds,
                        finding: "This workload has used at least \(Format.cores(r.runawayCores)) cores without a break for \(Format.duration(r.runawaySeconds)) (\(Format.cores(cores)) on average).",
                        numbers: ["cpu_cores": cores]
                    )
                ))
            } else {
                clears.insert(PairKey(workload: key, rule: .cpuRunaway))
            }

            // mem_pressure
            if system.memory != .ok, key == largest, Double(mem) >= r.memPressureMinRAMShare * Double(input.ramBytes), mem > 0 {
                findings.append(Finding(
                    workload: key, rule: .memPressure, severity: system.memory == .critical ? .critical : .warn,
                    evidence: Evidence(
                        window: r.memWarnSeconds,
                        finding: "Memory pressure is \(system.memory.rawValue) and this workload holds the most memory: \(Format.bytes(mem)) (\(Format.percent(Double(mem) / Double(max(1, input.ramBytes)))) of RAM).",
                        numbers: ["mem_bytes": Double(mem), "mem_pressure": Double(system.memPressure),
                                  "swap_bytes": Double(system.swapBytes)]
                    )
                ))
            } else {
                clears.insert(PairKey(workload: key, rule: .memPressure))
            }

            // mem_growth
            let growthFolds = folds(r.memGrowthSeconds)
            let series = growthFolds.map { $0.workloads[key]?.memBytes ?? 0 }
            let growthPair = PairKey(workload: key, rule: .memGrowth)
            if let first = series.first, let last = series.last, covered(growthFolds, r.memGrowthSeconds) {
                let steady = zip(series, series.dropFirst()).allSatisfy { Double($1) >= (1 - r.memGrowthMaxDrop) * Double($0) }
                if steady, Double(last) - Double(first) >= r.memGrowthRiseGiB * gib, Double(last) >= r.memGrowthMinGiB * gib {
                    emit(Finding(
                        workload: key, rule: .memGrowth, severity: .warn,
                        evidence: Evidence(
                            window: r.memGrowthSeconds,
                            finding: "Memory in this workload grew from \(Format.bytes(first)) to \(Format.bytes(last)) in \(Format.duration(r.memGrowthSeconds)).",
                            numbers: ["mem_bytes": Double(last), "mem_start_bytes": Double(first)]
                        )
                    ))
                }
            }
            let previous = series.count >= 2 ? series[series.count - 2] : nil
            let fell = previous.map { Double(mem) < (1 - r.memGrowthMaxDrop) * Double($0) } ?? false
            if Double(mem) < r.memGrowthMinGiB * gib || fell { clears.insert(growthPair) }

            // disk_writer
            let wrote = written(key, writerFolds, r.diskWriterSeconds)
            // The share clause needs a whole window of history and a material amount: half of a few
            // minutes' attributed writes is not what fills a disk.
            let shareFires = system.disk != .ok && writtenTotal > 0 && covered(writerFolds, r.diskWriterSeconds)
                && Double(wrote) >= r.diskWriterShare * Double(writtenTotal) && Double(wrote) >= r.diskWriterMinGiB * gib
            let volumeFires = Double(wrote) >= r.diskWriterWrittenGiB * gib && freeDrop >= r.diskWriterFreeDropGiB * gib
            if (shareFires || volumeFires) && wrote > 0 {
                let rate = system.hoursToFull.map { _ in freeDrop / (r.diskWriterSeconds / 3600) }
                var text = "This workload wrote \(Format.bytes(wrote)) in the last \(Format.duration(r.diskWriterSeconds)); the disk has \(Format.bytes(system.freeBytes)) free"
                if let rate, rate > 0 { text += " and is filling at \(Format.bytes(UInt64(rate))) per hour" }
                emit(Finding(
                    workload: key, rule: .diskWriter, severity: system.disk == .critical ? .critical : .warn,
                    evidence: Evidence(
                        window: r.diskWriterSeconds,
                        finding: text + ".",
                        numbers: ["written_bytes": Double(wrote), "free_bytes": Double(system.freeBytes),
                                  "share": writtenTotal > 0 ? Double(wrote) / Double(writtenTotal) : 0]
                    )
                ))
            } else {
                clears.insert(PairKey(workload: key, rule: .diskWriter))
            }
        }

        // disk_retained: one finding per standing alert (section 24.4).
        for alert in input.alerts where input.scope.includes(alert.key) {
            findings.append(Finding(
                workload: alert.key, rule: .diskRetained, severity: .warn,
                evidence: Evidence(
                    window: 0, finding: alert.finding,
                    numbers: ["retained_bytes": Double(alert.retainedBytes), "size_bytes": Double(alert.sizeBytes),
                              "baseline_bytes": Double(alert.baselineBytes), "limit_bytes": Double(alert.limitBytes),
                              "runs": Double(alert.runs), "free_bytes": Double(system.freeBytes)]
                )
            ))
        }

        // unattributed: the machine is under pressure and no workload explains it. A burst a
        // profile judged normal counts as explained.
        let unattributedPair = PairKey(workload: nil, rule: .unattributed)
        if !scoped, findings.isEmpty, quiet.isEmpty, system.level != .ok, let since = input.levelSince, now - since >= r.unattributedSeconds {
            findings.append(Finding(
                workload: nil, rule: .unattributed, severity: .info,
                evidence: Evidence(
                    window: r.unattributedSeconds,
                    finding: "The machine has been \(system.level.rawValue) for \(Format.duration(now - since)) and no workload rule explains it.",
                    numbers: ["cpu_percent": system.cpuPercent, "mem_percent": system.memPercent,
                              "free_bytes": Double(system.freeBytes)]
                )
            ))
        } else {
            clears.insert(unattributedPair)
        }
        return Evaluation(system: system, findings: findings, clears: clears, loaded: loaded, quiet: quiet)
    }

    /// A profile measure, formatted for a message.
    static func describe(_ measure: String, _ value: Double, window: Double) -> String {
        switch measure {
        case "written_bytes": return "\(Format.bytes(UInt64(max(0, value)))) in \(Format.duration(window))"
        case "cores": return "\(Format.cores(value)) cores"
        case "mem_bytes": return Format.bytes(UInt64(max(0, value)))
        case "run_seconds": return "a run of \(Format.duration(value))"
        default: return String(value)
        }
    }

    /// Section 9.1, from the stored-resolution samples.
    public static func systemState(_ input: RuleInput) -> SystemState {
        let r = input.rules
        let now = input.now
        var state = SystemState()
        guard let last = input.samples.last else { return state }
        state.cpuPercent = last.cpu
        state.memPercent = last.mem
        state.memPressure = last.memPressure
        state.swapBytes = last.swapBytes
        let disk = input.samples.last { $0.diskMeasured }
        state.freeBytes = disk?.diskFreeBytes ?? 0
        state.diskMeasured = disk != nil

        // A window counts only when the samples reach back to its start.
        func window(_ seconds: Double) -> ArraySlice<SysPoint>? {
            guard let first = input.samples.first, first.ts <= now - seconds + 1.5 * input.tickSeconds else { return nil }
            let start = input.samples.firstIndex { $0.ts > now - seconds } ?? input.samples.count
            let slice = input.samples[start...]
            return slice.isEmpty ? nil : slice
        }
        if let busy = window(r.cpuBusySeconds) {
            let mean = busy.reduce(0) { $0 + $1.cpu } / Double(busy.count)
            state.cpuPercent = mean
            if mean >= r.cpuBusyPercent { state.cpu = .busy }
        }
        if let critical = window(r.memCriticalSeconds), critical.allSatisfy({ $0.memPressure >= r.memCriticalLevel }) {
            state.memory = .critical
        } else if let warn = window(r.memWarnSeconds), warn.allSatisfy({ $0.memPressure >= r.memWarnLevel }) {
            state.memory = .warn
        }
        switch input.dev.forceMemoryState {
        // "ok" pins the level, so a journey does not follow the host's own memory pressure.
        case "ok": state.memory = .ok
        case "warn": state.memory = .warn
        case "critical": state.memory = .critical
        default: break
        }

        let free = Double(state.freeBytes)
        // One observed-time view of the disk history, read by every disk verdict (🎯T76).
        let view = diskView(input.samples, now: now, tickSeconds: input.tickSeconds, rules: r)
        state.diskReadingAgeSeconds = view.age
        if let age = view.age {
            state.diskProbe = view.fresh ? .fresh : (age > r.diskGapSeconds ? .stale : .none)
        }
        let points = view.fresh ? view.points : []
        let at = view.now
        let fill = sustainedFillRate(view, rules: r, tickSeconds: input.tickSeconds)
        state.rawFillBytesPerHour = fillRate(points, since: at - r.diskProjectionSeconds, minimumSpan: r.diskProjectionSeconds / 2)
        state.fillBytesPerHour = fill
        state.projectionSeconds = r.diskProjectionSeconds
        state.hoursToFull = fill.flatMap { rate in rate > 0 ? free / rate : nil }
        // A burst is projected too, but only one that has already used real space: a step of a
        // few GiB in five minutes projects a fast line that the next minutes do not follow.
        let burst = fillRate(points, since: at - r.diskBurstSeconds, minimumSpan: r.diskBurstSeconds / 2)
        state.burstFillBytesPerHour = burst
        state.burstSeconds = r.diskBurstSeconds
        state.burstHoursToFull = burst.flatMap { rate in rate > 0 ? free / rate : nil }
        state.burstFellBytes = freeFall(points, since: at - r.diskBurstSeconds)
        if state.burstFellBytes >= r.diskBurstMinGiB * gib, let fast = state.burstHoursToFull,
           fast < (state.hoursToFull ?? .infinity) {
            state.projection = .burst
        }
        let hours = state.levelHoursToFull
        if disk != nil {
            if free == 0 || free < r.diskCriticalGiB * gib || (hours.map { $0 < r.diskCriticalHoursToFull } ?? false) {
                state.disk = .critical
            } else if free < r.diskLowGiB * gib || (hours.map { $0 < r.diskLowHoursToFull } ?? false) {
                state.disk = .low
            }
        }
        state.diskUnheld = state.disk
        // Hysteresis: a `low` the forecast set holds until the forecast has been clear for
        // `diskClearSeconds` of observed time. The floors and `critical` follow the disk at once.
        if disk != nil, state.disk == .ok, input.previousDisk != nil, input.previousDisk != .ok {
            let clearFor = at - view.observed(input.diskClearSince ?? now)
            if clearFor < r.diskClearSeconds { state.disk = .low }
        }
        switch input.dev.forceDiskState {
        // "ok" pins the level, so a journey's starting point does not follow the host's own disk.
        case "ok": state.disk = .ok
        case "low": state.disk = .low
        case "critical": state.disk = .critical
        default: break
        }
        return state
    }

    /// The observed clock (🎯T76): each sample's time with every stretch of more than `gap`
    /// seconds without any sample (the Mac asleep, loadmon down) closed up to one tick. Disk
    /// windows, freshness, hysteresis and history eviction all count time on this clock.
    public static func observedTimes(_ samples: [SysPoint], gap: Double, tickSeconds: Double) -> [Double] {
        var shift = 0.0
        var previous: Double?
        return samples.map { sample in
            if let previous, sample.ts - previous > gap { shift += sample.ts - previous - tickSeconds }
            previous = sample.ts
            return sample.ts - shift
        }
    }

    /// The disk history one evaluation reads, built once: measured points on the observed clock,
    /// evicted to `longestWindow`, and how old the latest reading is at the evaluation's real
    /// time. The time after the last sample of any kind is never closed up, so a sampler that
    /// stopped makes its last reading stale rather than current.
    struct DiskView {
        /// Measured points, observed timestamps, oldest first.
        var points: [SysPoint] = []
        /// The evaluation on the observed clock.
        var now: Double
        /// Observed seconds since the last disk reading, or since the first sample when there
        /// has been none; nil with no samples.
        var age: Double?
        /// A reading within `diskGapSeconds` of the evaluation.
        var fresh = false
        /// Closed-up gaps: the real time each ended and the seconds removed.
        var gaps: [(end: Double, removed: Double)] = []

        /// A real timestamp on the observed clock.
        func observed(_ ts: Double) -> Double { ts - gaps.reduce(0) { $1.end <= ts ? $0 + $1.removed : $0 } }
    }

    static func diskView(_ samples: [SysPoint], now: Double, tickSeconds: Double, rules r: RuleConfig) -> DiskView {
        let times = observedTimes(samples, gap: r.diskGapSeconds, tickSeconds: tickSeconds)
        var view = DiskView(now: now)
        for index in samples.indices where index > 0 {
            let removed = (samples[index].ts - times[index]) - (samples[index - 1].ts - times[index - 1])
            if removed > 0 { view.gaps.append((samples[index].ts, removed)) }
        }
        view.now = view.observed(now)
        let horizon = view.now - r.longestWindow
        for (sample, ts) in zip(samples, times) where sample.diskMeasured && ts >= horizon {
            var point = sample
            point.ts = ts
            view.points.append(point)
        }
        if let lastIndex = samples.lastIndex(where: { $0.diskMeasured }) {
            view.age = view.now - times[lastIndex]
            view.fresh = view.age! <= r.diskGapSeconds && !view.points.isEmpty
        } else if let first = times.first {
            view.age = view.now - first
        }
        return view
    }

    /// The fill rate the level and Sentinel act on (🎯T76). Nil unless the latest reading is
    /// fresh and the last `diskFastSustainSeconds` were watched end to end: measured from their
    /// start, with no two readings more than `diskGapSeconds` apart. Within that window:
    ///
    /// - Critical: free space fell at a pace that fills the disk within `diskCriticalHoursToFull`
    ///   in every `diskSustainStepSeconds` slice, in the window's first `diskGapSeconds`, and in
    ///   the `diskGapSeconds` up to the latest reading. The rate is the slowest of them. A fall that stopped, a cliff in one slice, or
    ///   a fill younger than the window is not critical; a cliff is the burst rule's to judge.
    /// - Routine: the hour's line, re-fitted at every step back across `diskSustainSeconds`, and
    ///   the slowest of those fits and of the last `diskFastSustainSeconds`. A positive routine
    ///   rate needs every one of those fits: history that does not reach back is not evidence
    ///   that the fill held.
    ///
    /// A published rate never exceeds what the critical rule accepts: a routine rate at the
    /// critical pace that the slices did not confirm is cut to the slowest of them, and is
    /// withheld if it would still be critical.
    static func sustainedFillRate(_ view: DiskView, rules r: RuleConfig, tickSeconds: Double) -> Double? {
        let points = view.points
        let now = view.now
        guard view.fresh, let first = points.first, let last = points.last else { return nil }
        let start = now - r.diskFastSustainSeconds
        guard first.ts <= start + 1.5 * tickSeconds else { return nil }
        var previous = first.ts
        for point in points {
            if point.ts > start, point.ts - previous > r.diskGapSeconds { return nil }
            previous = point.ts
        }

        let free = Double(last.diskFreeBytes)
        func critical(_ rate: Double?) -> Bool {
            guard let rate, rate > 0 else { return false }
            return free / rate < r.diskCriticalHoursToFull
        }
        let step = r.diskSustainStepSeconds > 0 ? min(r.diskSustainStepSeconds, r.diskFastSustainSeconds)
                                                : r.diskFastSustainSeconds
        var evidence: [Double?] = []
        var end = now
        while end - start > 1 {
            let from = max(start, end - step)
            evidence.append(fillRate(points, since: from, until: end, minimumSpan: (end - from) / 2))
            end = from
        }
        // The window's two ends at the finer grain of `diskGapSeconds`: a fill that began inside
        // the first slice, or stopped inside the last, has not held for the whole window.
        evidence.append(fillRate(points, since: start, until: start + r.diskGapSeconds,
                                 minimumSpan: r.diskGapSeconds / 2))
        evidence.append(fillRate(points, since: last.ts - r.diskGapSeconds, until: last.ts,
                                 minimumSpan: r.diskGapSeconds / 2))
        if evidence.allSatisfy(critical) { return evidence.compactMap { $0 }.min() }

        guard let routine = routineFillRate(points, now: now, rules: r) else { return nil }
        guard critical(routine) else { return routine }
        let cut = (evidence.compactMap { $0 } + [routine]).min() ?? routine
        return critical(cut) ? nil : cut
    }

    /// The routine pace: see `sustainedFillRate`.
    static func routineFillRate(_ points: [SysPoint], now: Double, rules r: RuleConfig) -> Double? {
        guard let current = fillRate(points, since: now - r.diskProjectionSeconds,
                                     minimumSpan: r.diskProjectionSeconds / 2) else { return nil }
        var slowest = current
        var complete = true
        // A burst that has ended leaves the hour's line sloped for another hour: the fall must
        // also be going on now.
        if let recent = fillRate(points, since: now - r.diskFastSustainSeconds, minimumSpan: r.diskFastSustainSeconds / 2) {
            slowest = min(slowest, recent)
        } else {
            complete = false
        }
        var back = r.diskSustainStepSeconds
        while back <= r.diskSustainSeconds, r.diskSustainStepSeconds > 0 {
            let end = now - back
            if let earlier = fillRate(points, since: end - r.diskProjectionSeconds, until: end,
                                      minimumSpan: r.diskProjectionSeconds / 2) {
                slowest = min(slowest, earlier)
            } else {
                complete = false
            }
            back += r.diskSustainStepSeconds
        }
        return slowest > 0 && !complete ? nil : slowest
    }

    /// Hours until free space runs out on the least-squares line; nil when it does not fall
    /// or the samples cover less than `minimumSpan` (a projection from a few minutes is noise).
    static func hoursToFull(_ samples: [SysPoint], since: Double, minimumSpan: Double) -> Double? {
        guard let rate = fillRate(samples, since: since, minimumSpan: minimumSpan), rate > 0,
              let last = samples.last(where: { $0.ts >= since && $0.diskMeasured }) else { return nil }
        return Double(last.diskFreeBytes) / rate
    }

    /// Bytes an hour by which free space falls on the least-squares line (negative when it
    /// rises); nil when the samples cover less than `minimumSpan`.
    static func fillRate(_ samples: [SysPoint], since: Double, until: Double = .infinity, minimumSpan: Double) -> Double? {
        let points = samples.filter { $0.ts >= since && $0.ts <= until && $0.diskMeasured }
        guard points.count >= 2, let first = points.first, let last = points.last, last.ts - first.ts >= minimumSpan else { return nil }
        let n = Double(points.count)
        let meanX = points.reduce(0) { $0 + ($1.ts - first.ts) } / n
        let meanY = points.reduce(0) { $0 + Double($1.diskFreeBytes) } / n
        var sxy = 0.0
        var sxx = 0.0
        for point in points {
            let dx = point.ts - first.ts - meanX
            sxy += dx * (Double(point.diskFreeBytes) - meanY)
            sxx += dx * dx
        }
        guard sxx > 0 else { return nil }
        return -(sxy / sxx) * 3600
    }

    /// How far free space fell from the start of the window to now (0 when it rose).
    static func freeFall(_ samples: [SysPoint], since: Double) -> Double {
        let points = samples.filter { $0.ts >= since && $0.diskMeasured }
        guard let first = points.first, let last = points.last else { return 0 }
        return max(0, Double(first.diskFreeBytes) - Double(last.diskFreeBytes))
    }

    /// The one-sample memory rule. It is not part of `evaluate`: that runs at the fold, and a
    /// runaway has to open an incident on the sample that crosses. Any one trigger is enough.
    /// With no process to name, it does not fire.
    public static func memoryOutcome(samples: [SysPoint], processes: [MemoryProcess], ramBytes: UInt64,
                                     rules: RuleConfig, scope: ScopeConfig, tickSeconds: Double,
                                     dev: DevConfig = DevConfig()) -> MemoryOutcome {
        // A pinned `ok` memory state also pins the host-wide triggers (pressure, swap growth):
        // only a footprint names a process then.
        let hostSignals = dev.forceMemoryState != "ok"
        let eligible = processes.filter { scope.includes($0.workload) }
        guard let latest = samples.last, !eligible.isEmpty else { return MemoryOutcome() }
        let share = rules.memoryRAMShare * Double(ramBytes)
        func over(_ bytes: UInt64) -> Bool { share > 0 && Double(bytes) >= share }
        // Higher footprint wins. The same footprint keeps the lower pid, so the choice is stable.
        func heaviest(_ list: [MemoryProcess]) -> MemoryProcess? {
            list.max { a, b in
                if a.memBytes != b.memBytes { return a.memBytes < b.memBytes }
                return a.pid > b.pid
            }
        }
        var byWorkload: [String: [MemoryProcess]] = [:]
        for process in eligible { byWorkload[process.workload, default: []].append(process) }

        let processHit = heaviest(eligible.filter { over($0.memBytes) })
        var workloadHit: (sum: UInt64, process: MemoryProcess)?
        for members in byWorkload.values {
            let sum = members.reduce(UInt64(0)) { $0 &+ $1.memBytes }
            guard over(sum), let top = heaviest(members) else { continue }
            let better = workloadHit.map { have in
                sum > have.sum || (sum == have.sum && (top.memBytes > have.process.memBytes
                    || (top.memBytes == have.process.memBytes && top.pid < have.process.pid)))
            } ?? true
            if better { workloadHit = (sum, top) }
        }

        let pressureOver = hostSignals && latest.memPressure >= rules.memWarnLevel
        let previous = samples.count >= 2 ? samples[samples.count - 2].swapBytes : nil
        let growth: UInt64 = previous.map { latest.swapBytes > $0 ? latest.swapBytes &- $0 : 0 } ?? 0
        let swapOver = hostSignals && rules.memorySwapGrowthGiB > 0 && Double(growth) >= rules.memorySwapGrowthGiB * gib

        let named: MemoryProcess
        if let processHit {
            named = processHit
        } else if let workloadHit {
            named = workloadHit.process
        } else if pressureOver || swapOver {
            let positive = eligible.filter { $0.memBytes > 0 }
            guard let top = heaviest(positive.isEmpty ? eligible : positive) else { return MemoryOutcome() }
            named = top
        } else {
            return MemoryOutcome()
        }
        let workloadSum = byWorkload[named.workload]?.reduce(UInt64(0)) { $0 &+ $1.memBytes } ?? named.memBytes
        let footprintOver = over(named.memBytes) || over(workloadSum)
        let critical = (hostSignals && latest.memPressure >= rules.memCriticalLevel) || (ramBytes > 0 && named.memBytes >= ramBytes)
        var parts: [String] = []
        let ofRAM = ramBytes > 0 ? Double(named.memBytes) / Double(ramBytes) : 0
        if over(named.memBytes) {
            parts.append("its footprint is \(Format.bytes(named.memBytes)) (\(Format.percent(ofRAM)) of RAM)")
        } else if over(workloadSum) {
            let shareOfRAM = ramBytes > 0 ? Double(workloadSum) / Double(ramBytes) : 0
            parts.append("its workload holds \(Format.bytes(workloadSum)) (\(Format.percent(shareOfRAM)) of RAM)")
        }
        if pressureOver { parts.append("memory pressure is \(latest.memPressure)") }
        if swapOver { parts.append("swap grew by \(Format.bytes(growth)) since the previous sample") }
        let who = "\(TextSafety.clean(named.name)) (pid \(named.pid))"
        let text = parts.isEmpty ? "\(who) is the heaviest process." : "\(who) is the heaviest process: \(parts.joined(separator: "; "))."
        let finding = Finding(
            workload: named.workload, rule: .memory, severity: critical ? .critical : .warn,
            evidence: Evidence(
                window: tickSeconds, finding: text,
                numbers: [
                    "mem_bytes": Double(named.memBytes), "pid": Double(named.pid),
                    "mem_pressure": Double(latest.memPressure), "swap_bytes": Double(latest.swapBytes),
                    "swap_growth_bytes": Double(growth), "workload_mem_bytes": Double(workloadSum),
                    "ram_bytes": Double(ramBytes), "footprint_over": footprintOver ? 1 : 0,
                    "pressure_over": pressureOver ? 1 : 0, "swap_over": swapOver ? 1 : 0,
                ]
            )
        )
        return MemoryOutcome(finding: finding, offender: named)
    }
}

/// How far free space fell over a window against what the measured workloads wrote (🎯T7.2)
/// and how much the swap files grew (🎯T10). Writes are logical bytes, so they are not space: an
/// overwrite or a file deleted again writes without using space, and APFS snapshots and
/// processes Loadmon cannot read use space without a measured write. The remainder is labelled
/// unexplained, never assigned.
///
/// Swap counts by the change in its allocation (the swap files on the VM volume, which share
/// the container's free space) between the window's first and last samples, signed: swap files
/// freed explain a rise. Swap I/O is the kernel's (pid 0), which Loadmon never counts as a
/// workload, so the two terms do not overlap. Swap in use is memory, not space: its change is
/// reported for context and explains nothing. When the window's first sample has no
/// allocation (rows from before schema 7) swap is unavailable, not zero.
public struct FreeAccounting: Equatable, Sendable {
    public var seconds: Double
    /// Positive when free space fell; negative when it rose.
    public var fellBytes: Int64
    public var writtenBytes: UInt64
    /// The change in swap allocation over the window; nil when it was not measured at both ends.
    public var swapAllocatedDeltaBytes: Int64?
    public var swapAllocatedBytes: UInt64?
    /// The change in swap in use over the window. Context only.
    public var swapUsedDeltaBytes: Int64?
    public var swapUsedBytes: UInt64?
    public var unexplainedBytes: Int64
    public var text: String

    public init(seconds: Double, fellBytes: Int64, writtenBytes: UInt64,
                swapAllocated: (start: UInt64?, end: UInt64?) = (nil, nil),
                swapUsed: (start: UInt64?, end: UInt64?) = (nil, nil)) {
        self.seconds = seconds
        self.fellBytes = fellBytes
        self.writtenBytes = writtenBytes
        func delta(_ pair: (start: UInt64?, end: UInt64?)) -> Int64? {
            guard let start = pair.start, let end = pair.end else { return nil }
            return Int64(clamping: end) - Int64(clamping: start)
        }
        swapAllocatedDeltaBytes = delta(swapAllocated)
        swapAllocatedBytes = swapAllocated.end
        swapUsedDeltaBytes = delta(swapUsed)
        swapUsedBytes = swapUsed.end
        let swap = swapAllocatedDeltaBytes
        unexplainedBytes = fellBytes - Int64(clamping: writtenBytes) - (swap ?? 0)
        let span = Format.duration(seconds)
        let wrote = "measured workloads wrote \(Format.bytes(writtenBytes))"
        let notRecorded = "swap allocation was not recorded at the start of the window"
        if fellBytes <= 0 {
            let swapClause = swap.map { $0 == 0 ? "swap allocation did not change"
                : "swap allocation \($0 > 0 ? "grew" : "shrank") \(Format.bytes($0.magnitude))" } ?? notRecorded
            text = "Free space did not fall over the last \(span) (it rose \(Format.bytes(fellBytes.magnitude))); "
                + "\(wrote); \(swapClause)."
        } else if let swap {
            let swapClause = swap == 0 ? "swap allocation did not change"
                : "swap allocation \(swap > 0 ? "grew" : "shrank") \(Format.bytes(swap.magnitude))"
            if unexplainedBytes > 0 {
                text = "Free space fell \(Format.bytes(UInt64(fellBytes))) over the last \(span); \(wrote) and \(swapClause), "
                    + "so \(Format.bytes(UInt64(unexplainedBytes))) is unexplained: processes Loadmon cannot read, "
                    + "APFS snapshots, or files that grew in place."
            } else {
                text = "Free space fell \(Format.bytes(UInt64(fellBytes))) over the last \(span); \(wrote) and \(swapClause), "
                    + "together at least the fall: writes are not space (overwrites, files deleted again)."
            }
        } else if unexplainedBytes > 0 {
            text = "Free space fell \(Format.bytes(UInt64(fellBytes))) over the last \(span); \(wrote), so "
                + "\(Format.bytes(UInt64(unexplainedBytes))) is unexplained: processes Loadmon cannot read, APFS snapshots, "
                + "swap, or files that grew in place (\(notRecorded))."
        } else {
            text = "Free space fell \(Format.bytes(UInt64(fellBytes))) over the last \(span); \(wrote), more than the fall: "
                + "writes are not space (overwrites, files deleted again); \(notRecorded)."
        }
    }
}

/// Numbers in messages are formatted by Loadmon (section 11.2).
public enum Format {
    public static func bytes(_ value: UInt64) -> String {
        let v = Double(value)
        if v >= 1024 * 1024 * 1024 { return String(format: "%.1f GiB", v / (1024 * 1024 * 1024)) }
        if v >= 1024 * 1024 { return String(format: "%.0f MiB", v / (1024 * 1024)) }
        return String(format: "%.0f KiB", v / 1024)
    }

    public static func cores(_ value: Double) -> String { String(format: "%.1f", value) }

    public static func percent(_ fraction: Double) -> String { String(format: "%.0f%%", 100 * fraction) }

    public static func duration(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        if s < 120 { return "\(s) s" }
        if s < 2 * 3600 { return "\(s / 60) min" }
        let h = s / 3600
        let m = (s % 3600) / 60
        return m == 0 ? "\(h) h" : "\(h) h \(m) min"
    }
}
