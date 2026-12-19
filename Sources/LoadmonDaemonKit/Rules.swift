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
    /// A non-VM process holding a huge footprint, or a long-lived process leaking past its baseline.
    case memRunaway = "mem_runaway"
    case diskWriter = "disk_writer"
    /// A project kept space after its runs (section 24.4). Its workload is `project:<path>`.
    case diskRetained = "disk_retained"
    case unattributed

    /// The dimension heaviest processes are ranked by in the evidence.
    public var dimension: Dimension {
        switch self {
        case .orphan, .cpuContention, .cpuRunaway, .unattributed: return .cpu
        case .memPressure, .memGrowth, .memory, .memRunaway: return .mem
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
    /// Position in the awake history. The released disk forecast uses ts independently.
    var awakeAt: Double?
    var activeTime: Double { awakeAt ?? ts }
    public var cpu: Double
    public var mem: Double
    public var memPressure: Int
    public var swapBytes: UInt64
    public var diskFreeBytes: UInt64
    /// False when the volume probe did not answer on this sample: `diskFreeBytes` is then not
    /// a reading.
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

/// One workload over one fold. The numbers are what was read. They are never a stand-in for
/// "we did not look": that is `Sampled.unobserved`.
public struct WorkloadFold: Codable, Equatable, Sendable {
    public var cpuNs: UInt64 = 0
    public var memBytes: UInt64 = 0
    public var writtenBytes: UInt64 = 0
    public var procs = 0
    /// False when this fold is awake time past the level-hold bound: the counters happened,
    /// and the memory level was not observed here.
    public var memObserved: Bool = true
    public var complete: Bool = true

    public init(cpuNs: UInt64 = 0, memBytes: UInt64 = 0, writtenBytes: UInt64 = 0, procs: Int = 0,
                memObserved: Bool = true, complete: Bool = true) {
        self.cpuNs = cpuNs
        self.memBytes = memBytes
        self.writtenBytes = writtenBytes
        self.procs = procs
        self.memObserved = memObserved
        self.complete = complete
    }
}

/// A quantity the sampler either read or did not. Zero is a reading. Absence is not zero,
/// and a small reading is not absence. A rule has to match on this before it can use a number.
public enum Sampled<Value: Equatable & Sendable>: Equatable, Sendable {
    case observed(Value)
    case unobserved

    public var value: Value? {
        if case let .observed(value) = self { return value }
        return nil
    }
}

extension Sampled: Codable where Value: Codable {}

/// Every workload's load over one fold, and the whole machine's CPU over the same ticks.
public struct FoldPoint: Codable, Equatable, Sendable {
    /// End of the fold.
    public var ts: Double
    /// Width of the bucket on the same timeline as ts.
    public var seconds: Double
    /// Seconds inside the bucket that were actually sampled. A two-second wake is about two.
    public var covered: Double
    public var systemCPUNs: UInt64
    public var workloads: [String: Sampled<WorkloadFold>]

    /// A fold that covers a sleep or a minute with no sample. It is not a memory baseline.
    public var gap: Bool
    /// Counter totals survive a sleep. A rise in a level across it is ambiguous.
    var resumed = false

    public init(ts: Double, seconds: Double, systemCPUNs: UInt64, workloads: [String: WorkloadFold],
                covered: Double? = nil, gap: Bool = false, unobserved: Set<String> = []) {
        self.ts = ts
        self.seconds = seconds
        self.covered = covered ?? seconds
        self.systemCPUNs = systemCPUNs
        var mapped: [String: Sampled<WorkloadFold>] = workloads.mapValues { .observed($0) }
        for key in unobserved { mapped[key] = .unobserved }
        self.workloads = mapped
        self.gap = gap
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
    /// The disk level at the last watched evaluation, and how long the forecast alone has been
    /// clear (no floor, no projection) if it is. Nil for a first evaluation: a level is held
    /// only once it has been set (🎯T76).
    public var previousDisk: SystemState.Disk?
    public var diskClear: DiskClear?
    /// How long the forecast has put the level below `previousDisk`, in sampled seconds, while
    /// that is `critical`: a drop from `critical` waits for `diskDowngradeSeconds`.
    public var diskLower: DiskClear?
    /// The volume's capacity in bytes, 0 when unknown: the floors scale to it.
    public var diskCapacity: UInt64 = 0
    /// When a reader asked, if later than `now`. Everything is judged at `now`, as 0.14.0
    /// judged it; this is only how old the disk probe's last answer is to that reader.
    public var asked: Double?
    /// When the disk probe last answered, for its age once that reading has left the samples.
    public var diskReadAt: Double?
    /// The clock durations use. It advances only by sampled seconds. Callers that do not track
    /// coverage leave it equal to `now`, which is what a fully sampled machine's clock is.
    public var clock: Double
    /// Positive-only evaluation of the full delta between two late readings.
    var counterInterval: (cpu: Double?, drop: UInt64?)?
    /// How long a burst has already looked critical, and the basis of the level being held.
    public var burstSustain: DiskClear?
    public var previousBasis: SystemState.DiskBasis?

    public init(now: Double, samples: [SysPoint], folds: [FoldPoint], kinds: [String: String],
                drivers: [String: DriverState], ncpu: Int, ramBytes: UInt64, tickSeconds: Double,
                rules: RuleConfig, scope: ScopeConfig = ScopeConfig(), dev: DevConfig = DevConfig(),
                levelSince: Double? = nil, profiles: [String: ProfileView] = [:],
                profileConfig: ProfileConfig = ProfileConfig(), alerts: [RetainedAlert] = [],
                previousDisk: SystemState.Disk? = nil, diskClear: DiskClear? = nil, asked: Double? = nil,
                diskReadAt: Double? = nil, burstSustain: DiskClear? = nil,
                previousBasis: SystemState.DiskBasis? = nil, clock: Double? = nil) {
        self.previousDisk = previousDisk
        self.diskClear = diskClear
        self.asked = asked
        self.diskReadAt = diskReadAt
        self.clock = clock ?? now
        self.burstSustain = burstSustain
        self.previousBasis = previousBasis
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
    /// Whether the volume probe is answering (🎯T76). `stale` once the newest reading is more
    /// than `diskGapSeconds` old: the forecast is then from old readings, as 0.14.0's was, so a
    /// level that reads `ok` means "unknown", and the report says so instead of `ok`.
    public var diskProbe: DiskProbe = .none
    /// Real seconds since the last disk reading (or since the first sample, when there has
    /// been none). Nil with no samples.
    public var diskReadingAgeSeconds: Double?
    /// False for an evaluation of a moment nobody was watching (a minute fold closed after a
    /// sleep): its level is the one carried in, and it changes no hold and sends no hint.
    var diskWatched = true
    /// The forecast's clear time after this evaluation, for the next one's hold.
    var diskClear: DiskClear?
    /// How long a lower level has held against a `critical` one, after this evaluation.
    var diskLower: DiskClear?
    /// The floors in force, scaled to the volume's capacity unless the owner set them.
    public var lowFloorBytes: Double = 0
    public var criticalFloorBytes: Double = 0
    /// Whether the burst has held at each of the last `diskBurstMinSamples` samples. Only a
    /// confirmed burst can set `critical`.
    public var burstConfirmed = true
    /// The seconds the burst's `fell_bytes` was taken over (first to last sample in its window),
    /// and the rate that implies. `burst.fill_bytes_per_hour` is the line fitted through the same
    /// samples; the two differ when the readings are noisy and the level used the fitted one.
    public var burstSpanSeconds: Double = 0
    public var burstFallBytesPerHour: Double?

    public enum DiskProbe: String, Sendable { case fresh, stale, none }

    /// The disk state as reported: `stale` in place of an `ok` that rests on old readings. A
    /// level the forecast, the hold or a floor sets stays as it is; `stale` never pages.
    public var diskReport: String { disk == .ok && diskProbe == .stale ? "stale" : disk.rawValue }
    public var hoursToFull: Double?
    /// How fast free space falls, in bytes an hour, by 0.14.0's sustained-evidence rule
    /// (`ReleasedForecast.sustainedFillRate`): negative when it rises. Nil when the samples
    /// span less than half the projection window.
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

    /// Why the disk level is what it is (🎯T94). Nil while the level is `ok`.
    public enum DiskBasis: String, Sendable {
        case timeToFull = "time_to_full"
        case freeFloor = "free_floor"
    }

    public var diskBasis: DiskBasis?
    /// How long a burst has already looked critical, in seconds the sampler was watching.
    var burstSustain: DiskClear?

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
            ? " The disk probe has not answered for \(Format.duration(diskReadingAgeSeconds ?? 0)), so the disk figures are from readings that old."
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
    /// A definite non-clear without a new finding. No verdict at all freezes the pair.
    public var holds: Set<PairKey> = []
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

    /// Describe what a late sweep measured before appending any profile explanation.
    private static func lateFinding(_ finding: Finding, point: FoldPoint, cpu: Double?, rules: RuleConfig) -> Finding? {
        let seconds = point.seconds
        guard seconds > 0, let key = finding.workload,
              let load = point.workloads[key]?.value else { return nil }
        var result = finding
        let minutes = seconds / 60
        let duration = minutes == 1 ? "1 awake minute" : minutes == minutes.rounded()
            ? "\(Int(minutes)) awake minutes" : "\(Int(seconds.rounded(.up))) awake seconds"
        let span = "somewhere in the last \(duration)"
        let description: String
        switch finding.rule {
        case .diskWriter:
            description = "This workload wrote \(Format.bytes(load.writtenBytes)) \(span)."
        case .cpuContention, .cpuRunaway, .orphan:
            let used = Double(load.cpuNs) / 1e9
            // A large memory level alone belongs to the normal orphan rule.
            if finding.rule == .orphan && used < rules.orphanMinCores * rules.orphanIdleSeconds {
                return nil
            }
            let subject = finding.rule == .orphan ? "This idle driver's workload" : "This workload"
            description = "\(subject) used \(String(format: "%.1f", used)) CPU seconds \(span)."
            result.evidence.numbers["cpu_seconds"] = used
            result.evidence.numbers["cpu_cores"] = used / seconds
            if let cpu { result.evidence.numbers["system_cpu_percent"] = cpu }
        default:
            return nil
        }
        result.evidence.numbers["rule_window_seconds"] = finding.evidence.window
        result.evidence.numbers["awake_seconds"] = seconds
        result.evidence.window = seconds
        result.evidence.finding = description + " Sampling was late, so the timing within that interval is unknown."
        return result
    }

    public static func evaluate(_ input: RuleInput) -> Evaluation {
        let system = systemState(input, incidentWindows: true)
        let r = input.rules
        let now = input.clock
        var findings: [Finding] = []
        var clears = Set<PairKey>()
        var holds = Set<PairKey>()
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
            if input.counterInterval != nil { return total }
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
        /// Folds after the latest gap. Nothing before it is a baseline, and the gap itself is not a sample.
        func fresh(_ window: ArraySlice<FoldPoint>) -> ArraySlice<FoldPoint> {
            guard let cut = window.lastIndex(where: { $0.gap || $0.covered <= 0 }) else { return window }
            return window[window.index(after: cut)...]
        }
        /// Sampled seconds of `window` inside the last `seconds`, not the wall span of its buckets.
        /// A minute that holds one two-second observation contributes those two seconds.
        func covered(_ window: ArraySlice<FoldPoint>, _ seconds: Double) -> Bool {
            let live = fresh(window)
            let from = now - seconds
            let span = live.reduce(0.0) { partial, fold in
                let wall = overlap(fold, from: from)
                guard wall > 0 else { return partial }
                let fraction = fold.seconds > 0 ? min(1, wall / fold.seconds) : 1
                return partial + fold.covered * fraction
            }
            return span >= seconds - Rules.windowEdgeSlop
        }
        /// Missing and unobserved are one fact. The caller decides what to do; there is no zero to read.
        func reading(_ key: String, _ fold: FoldPoint) -> Sampled<WorkloadFold> {
            fold.workloads[key] ?? .unobserved
        }
        func sum(_ key: String, _ window: ArraySlice<FoldPoint>, _ seconds: Double, _ pick: (WorkloadFold) -> UInt64) -> Sampled<UInt64> {
            let live = fresh(window)
            guard !live.isEmpty else { return .unobserved }
            let from = now - seconds
            var total: UInt64 = 0
            var saw = false
            // A minute that was not read is not a zero, and it does not erase a minute that was.
            // The writes measured in the minutes we did read still happened.
            for fold in live {
                switch reading(key, fold) {
                case .unobserved: continue
                case let .observed(load):
                    saw = true
                    total &+= weighted(pick(load), fold, from: from)
                }
            }
            return saw ? .observed(total) : .unobserved
        }
        func rate(_ ns: UInt64, _ fold: FoldPoint) -> Double {
            let denom = input.counterInterval != nil ? r.runawaySeconds : fold.covered > 0 ? fold.covered : fold.seconds
            guard denom > 0 else { return 0 }
            return Double(ns) / 1e9 / denom
        }
        func systemCPU(_ window: ArraySlice<FoldPoint>, _ seconds: Double) -> UInt64 {
            let from = now - seconds
            return fresh(window).reduce(0) { $0 &+ weighted($1.systemCPUNs, $1, from: from) }
        }
        let latest = input.folds.last
        func memSample(_ key: String, _ fold: FoldPoint) -> UInt64? {
            guard !fold.gap, fold.covered > 0 else { return nil }
            guard let load = reading(key, fold).value, load.memObserved else { return nil }
            return load.memBytes
        }

        func combined(_ members: [String], _ window: ArraySlice<FoldPoint>, _ seconds: Double, _ pick: (WorkloadFold) -> UInt64) -> Sampled<UInt64> {
            var total: UInt64 = 0
            var any = false
            for member in members {
                switch sum(member, window, seconds, pick) {
                case .unobserved: continue
                case let .observed(value):
                    any = true
                    total &+= value
                }
            }
            return any ? .observed(total) : .unobserved
        }

        // Shares compare against the in-scope workloads when scope.only is set (section 18).
        let busyFolds = folds(r.cpuBusySeconds)
        let busyTotal: Sampled<UInt64> = scoped
            ? combined(keys, busyFolds, r.cpuBusySeconds, \.cpuNs)
            : .observed(systemCPU(busyFolds, r.cpuBusySeconds))
        let writerFolds = folds(r.diskWriterSeconds)
        let writtenTotal = combined(keys, writerFolds, r.diskWriterSeconds, \.writtenBytes)
        let largest = keys.compactMap { key -> (String, UInt64)? in
            guard let latest, let mem = memSample(key, latest) else { return nil }
            return (key, mem)
        }.max { $0.1 == $1.1 ? $0.0 > $1.0 : $0.1 < $1.1 }?.0
        let awakeEnd = input.samples.last.map { $0.activeTime + (input.now - $0.ts) } ?? input.now
        let freeDrop = input.counterInterval.map { Double($0.drop ?? 0) }
            ?? freeFall(input.samples, since: awakeEnd - r.diskWriterSeconds)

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
        func emit(_ candidate: Finding) {
            var finding = candidate
            if let interval = input.counterInterval {
                guard let latest, let measured = lateFinding(candidate, point: latest, cpu: interval.cpu, rules: r) else { return }
                finding = measured
            }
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
                guard let wrote = combined(members, writerFolds, r.diskWriterSeconds, \.writtenBytes).value else {
                    findings.append(finding)
                    return
                }
                checks.append(("written_bytes", Double(wrote), Double(envelope.peakWrittenHourBytes) * pc.margin))
            case .cpuContention:
                guard let ns = combined(members, busyFolds, r.cpuBusySeconds, \.cpuNs).value else {
                    findings.append(finding)
                    return
                }
                checks.append(("cores", Double(ns) / 1e9 / r.cpuBusySeconds, envelope.peakCores * pc.margin))
            case .cpuRunaway:
                let runFolds = folds(r.runawaySeconds)
                guard let ns = combined(members, runFolds, r.runawaySeconds, \.cpuNs).value else {
                    findings.append(finding)
                    return
                }
                checks.append(("cores", Double(ns) / 1e9 / r.runawaySeconds, envelope.peakCores * pc.margin))
                checks.append(("run_seconds", view.runSeconds ?? r.runawaySeconds, envelope.longestSeconds * pc.margin))
            case .memGrowth:
                let memories = members.compactMap { member in latest.flatMap { memSample(member, $0) } }
                guard memories.count == members.count else {
                    findings.append(finding)
                    return
                }
                checks.append(("mem_bytes", Double(memories.reduce(0, +)), Double(envelope.peakMemBytes) * pc.margin))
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
                if input.counterInterval != nil {
                    out.evidence.finding += " The total exceeds project \(name)'s usual allowance for a \(Format.duration(candidate.evidence.window)) window."
                } else {
                    out.evidence.finding += " That is above project \(name)'s usual: \(Rules.describe(over.measure, over.value, window: r.diskWriterSeconds)) "
                        + "against at most \(Rules.describe(over.measure, over.limit, window: r.diskWriterSeconds)) over its last \(envelope.runs) runs."
                }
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

        let growthWindow = fresh(folds(r.memGrowthSeconds))
        let growthFolds = growthWindow.lastIndex(where: { $0.resumed }).map { growthWindow[$0...] } ?? growthWindow
        for key in keys {
            guard let latestFold = latest, !latestFold.gap, latestFold.covered > 0,
                  let measured = reading(key, latestFold).value, measured.complete else { continue }
            // orphan. Idle is sampled time, and a workload we could not read is not idle at zero.
            let idleFolds = folds(r.orphanIdleSeconds)
            let orphanPair = PairKey(workload: key, rule: .orphan)
            if case let .observed(ns) = sum(key, idleFolds, r.orphanIdleSeconds, \.cpuNs),
               let mem = latest.flatMap({ memSample(key, $0) }) {
                let idleCores = Double(ns) / 1e9 / r.orphanIdleSeconds
                let idleFor = input.drivers[key]?.since.map { DurationClock.elapsed(now: now, since: $0) } ?? 0
                let orphan = OrphanRule.judge(cores: idleCores, memBytes: Double(mem), idleSeconds: idleFor, rules: r)
                if orphan.loaded {
                    loaded.insert(key)
                    holds.insert(orphanPair)
                } else {
                    clears.insert(orphanPair)
                }
                if orphan.fire, let driver = input.drivers[key] {
                    let what = driver.name == "gone" ? "The agent that started this workload has exited" : "The thread has been idle for \(Format.duration(idleFor))"
                    emit(Finding(
                        workload: key, rule: .orphan, severity: .warn,
                        evidence: Evidence(
                            window: r.orphanIdleSeconds,
                            finding: "\(what) but its processes still use \(Format.cores(idleCores)) cores and \(Format.bytes(mem)).",
                            numbers: ["cpu_cores": idleCores, "mem_bytes": Double(mem), "driver_idle_seconds": idleFor]
                        )
                    ))
                }
            }

            // cpu_contention
            let contentionPair = PairKey(workload: key, rule: .cpuContention)
            if case let .observed(busyNs) = sum(key, busyFolds, r.cpuBusySeconds, \.cpuNs),
               case let .observed(total) = busyTotal {
                // A late counter can prove the workload's share immediately. A
                // short sweep cannot also prove the host was busy for the whole
                // window, even when the workload is the only one in scope.
                let busy = input.counterInterval.map { interval in
                    (interval.cpu ?? 0) >= r.cpuBusyPercent &&
                        ((latest?.seconds ?? 0) >= r.cpuBusySeconds || system.cpu == .busy)
                } ?? (system.cpu == .busy)
                // Compare the delta with one window at the observed host load.
                // Letting the required CPU seconds grow with a delay hides the
                // same burst. The reported share is still the measured fraction
                // of the entire sweep. Scoped totals are direct process deltas.
                var windowNs = Double(total)
                if input.counterInterval != nil, !scoped, let latest, latest.seconds > 0 {
                    windowNs = Double(total) / latest.seconds * r.cpuBusySeconds
                }
                if busy, total > 0, Double(busyNs) >= r.contentionShare * windowNs {
                    let share = Double(busyNs) / Double(total)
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
            }

            // cpu_runaway: at least `cores` in every sampled fold of the window. An unobserved fold is not a zero.
            let runFolds = fresh(folds(r.runawaySeconds))
            let runObserved = !runFolds.isEmpty && runFolds.allSatisfy { reading(key, $0).value?.complete == true }
            let enoughHistory = input.counterInterval != nil || covered(runFolds, r.runawaySeconds)
            let runaway = runObserved && enoughHistory && runFolds.allSatisfy { fold in
                guard let ns = reading(key, fold).value?.cpuNs else { return false }
                return rate(ns, fold) >= r.runawayCores
            }
            if runaway {
                let cores = Double(sum(key, runFolds, r.runawaySeconds, \.cpuNs).value ?? 0) / 1e9 / r.runawaySeconds
                emit(Finding(
                    workload: key, rule: .cpuRunaway, severity: .warn,
                    evidence: Evidence(
                        window: r.runawaySeconds,
                        finding: "This workload has used at least \(Format.cores(r.runawayCores)) cores without a break for \(Format.duration(r.runawaySeconds)) (\(Format.cores(cores)) on average).",
                        numbers: ["cpu_cores": cores]
                    )
                ))
            } else if runObserved {
                clears.insert(PairKey(workload: key, rule: .cpuRunaway))
            }

            // mem_pressure. No sample of this workload in the newest fold is not a reading of 0.
            let heldNow = latest.flatMap { memSample(key, $0) }
            if input.counterInterval == nil, let heldNow, system.memory != .ok, key == largest,
               Double(heldNow) >= r.memPressureMinRAMShare * Double(input.ramBytes), heldNow > 0 {
                findings.append(Finding(
                    workload: key, rule: .memPressure, severity: system.memory == .critical ? .critical : .warn,
                    evidence: Evidence(
                        window: r.memWarnSeconds,
                        finding: "Memory pressure is \(system.memory.rawValue) and this workload holds the most memory: \(Format.bytes(heldNow)) (\(Format.percent(Double(heldNow) / Double(max(1, input.ramBytes)))) of RAM).",
                        numbers: ["mem_bytes": Double(heldNow), "mem_pressure": Double(system.memPressure),
                                  "swap_bytes": Double(system.swapBytes)]
                    )
                ))
            } else if heldNow != nil {
                clears.insert(PairKey(workload: key, rule: .memPressure))
            }

            // mem_growth. The first and last folds of the window must both have a real sample,
            // and a start of 0 is not growth. A missing fold is skipped, not read as 0.
            let series = growthFolds.map { memSample(key, $0) }
            let growthPair = PairKey(workload: key, rule: .memGrowth)
            // At sparse cadences the first bucket can be past the level hold, yet a
            // real reading sits exactly on its left boundary. Use that endpoint only.
            let start = series.first.flatMap { $0 } ?? growthFolds.first.flatMap { first in
                guard !first.resumed else { return nil }
                return input.folds.last(where: {
                    abs($0.ts - (now - r.memGrowthSeconds)) <= Rules.windowEdgeSlop
                }).flatMap { memSample(key, $0) }
            }
            if let first = start, let last = series.last ?? nil, first > 0,
               covered(growthFolds, r.memGrowthSeconds) {
                var steady = true
                var prior: UInt64? = first
                for sample in series {
                    guard let sample else { continue }
                    if let prior, Double(sample) < (1 - r.memGrowthMaxDrop) * Double(prior) {
                        steady = false
                        break
                    }
                    prior = sample
                }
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
            let current = heldNow
            let earlier = series.dropLast().compactMap { $0 }.last
            let fell = current.flatMap { now in earlier.map { Double(now) < (1 - r.memGrowthMaxDrop) * Double($0) } } ?? false
            if let current {
                if Double(current) < r.memGrowthMinGiB * gib || fell {
                    clears.insert(growthPair)
                } else {
                    holds.insert(growthPair)
                }
            }

            // disk_writer. Writes we did not read are not zero, so they neither name the workload nor clear it.
            if case let .observed(wrote) = sum(key, writerFolds, r.diskWriterSeconds, \.writtenBytes) {
                let shareTotal = writtenTotal.value
                // The share clause needs a whole window of history and a material amount: half of a few
                // minutes' attributed writes is not what fills a disk.
                let hasWindow = input.counterInterval == nil ? covered(writerFolds, r.diskWriterSeconds)
                    : now >= r.diskWriterSeconds - windowEdgeSlop
                let shareFires = system.disk != .ok && (shareTotal ?? 0) > 0 && hasWindow
                    && shareTotal != nil && Double(wrote) >= r.diskWriterShare * Double(shareTotal ?? 0)
                    && Double(wrote) >= r.diskWriterMinGiB * gib
                let volumeFires = Double(wrote) >= r.diskWriterWrittenGiB * gib && freeDrop >= r.diskWriterFreeDropGiB * gib
                // An absolute rate against what is left, whatever the share (item 2.2 of the 18 Dec
                // 2026 feedback): 24 GiB written in the hour onto a disk with 2 GiB free is a
                // writer, though kernel and sibling writes made its share 0.17. A project's
                // workloads count together, so a job split into short-lived workloads is one
                // writer; the one that wrote most carries the finding.
                var groupWrote = wrote
                var groupSize = 1
                var carries = true
                let lowDisk = system.diskMeasured && system.disk != .ok && system.freeBytes > 0
                if r.diskWriterFreeShare > 0, lowDisk {
                    var members: [String] = [key]
                    if let listed = input.profiles[key]?.members, !listed.isEmpty { members = listed }
                    if members.count > 1, let total = combined(members, writerFolds, r.diskWriterSeconds, \.writtenBytes).value {
                        groupWrote = max(wrote, total)
                        groupSize = members.count
                        var leader: (key: String, bytes: UInt64)?
                        for member in members {
                            guard let memberWrote = sum(member, writerFolds, r.diskWriterSeconds, \.writtenBytes).value else { continue }
                            if let best = leader, best.bytes > memberWrote || (best.bytes == memberWrote && best.key < member) { continue }
                            leader = (member, memberWrote)
                        }
                        carries = leader?.key == key
                    }
                }
                let freeLimit = r.diskWriterFreeShare * Double(system.freeBytes)
                let freeFires = r.diskWriterFreeShare > 0 && lowDisk && Double(groupWrote) >= freeLimit
                    && Double(groupWrote) >= r.diskWriterMinGiB * gib
                if freeFires, !carries, !shareFires, !volumeFires {
                    // Another workload of the project carries this writer's finding.
                    holds.insert(PairKey(workload: key, rule: .diskWriter))
                } else if (shareFires || volumeFires || freeFires) && wrote > 0 {
                    let wrote = (freeFires && !shareFires && !volumeFires) ? groupWrote : wrote
                    let fill = system.hoursToFull.map { _ in freeDrop / (r.diskWriterSeconds / 3600) }
                    let freeShare: Double = system.freeBytes > 0 ? Double(wrote) / Double(system.freeBytes) : 0
                    let subject = groupSize > 1 && wrote == groupWrote ? "This workload's project wrote" : "This workload wrote"
                    var text = "\(subject) \(Format.bytes(wrote)) in the last \(Format.duration(r.diskWriterSeconds)); the disk has \(Format.bytes(system.freeBytes)) free"
                    if let fill, fill > 0 { text += " and is filling at \(Format.bytes(UInt64(fill))) per hour" }
                    emit(Finding(
                        workload: key, rule: .diskWriter, severity: system.disk == .critical ? .critical : .warn,
                        evidence: Evidence(
                            window: r.diskWriterSeconds,
                            finding: text + ".",
                            numbers: ["written_bytes": Double(wrote), "free_bytes": Double(system.freeBytes),
                                      "share": (shareTotal ?? 0) > 0 ? Double(wrote) / Double(shareTotal ?? 1) : 0,
                                      "free_share": freeShare, "workloads": Double(groupSize)]
                        )
                    ))
                } else if shareTotal != nil || wrote == 0 {
                    clears.insert(PairKey(workload: key, rule: .diskWriter))
                }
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
        return Evaluation(system: system, findings: findings, clears: clears, loaded: loaded, quiet: quiet, holds: holds)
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
    public static func systemState(_ input: RuleInput, incidentWindows: Bool = false) -> SystemState {
        let r = input.rules
        let now = input.now
        var state = SystemState()
        guard let last = input.samples.last else { return state }
        state.cpuPercent = last.cpu
        state.memPercent = last.mem
        state.memPressure = last.memPressure
        state.swapBytes = last.swapBytes

        // The public pressure summary is the 0.14.0 reading, even at restart.
        // Only an incident requires the window to have passed on the awake clock.
        func time(_ point: SysPoint) -> Double { incidentWindows ? point.activeTime : point.ts }
        func window(_ seconds: Double) -> ArraySlice<SysPoint>? {
            let end = incidentWindows ? last.activeTime + (now - last.ts) : now
            guard let first = input.samples.first, time(first) <= end - seconds + 1.5 * input.tickSeconds else { return nil }
            let start = input.samples.firstIndex { time($0) > end - seconds } ?? input.samples.count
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

        // The disk (🎯T76, docs/disk-forecast.md). The forecast is 0.14.0's, on the samples its
        // detector would have held and at the moment it would have judged: a fold at its
        // boundary, a request at the last sample.
        let held = ReleasedForecast.held(input.samples, at: now)
        let disk = held.last { $0.diskMeasured }
        state.freeBytes = disk?.diskFreeBytes ?? 0
        state.diskMeasured = disk != nil
        let free = Double(state.freeBytes)
        // Whether the probe is answering is real time: a reading within the gap of the moment
        // the reader asks. A stale probe is reported beside the forecast, never in place of it:
        // 0.14.0 went on forecasting from the readings it had, and a reader that drops its
        // incident when the rate goes must not lose it because the probe failed.
        let asked = max(input.asked ?? now, now)
        // A reading the history has dropped still dates the probe's silence; with none ever,
        // the silence is as long as the history.
        let age = (disk?.ts ?? input.diskReadAt).map { asked - $0 } ?? held.first.map { asked - $0.ts }
        let fresh = disk.map { asked - $0.ts <= r.diskGapSeconds } ?? false
        state.diskReadingAgeSeconds = age.map { max(0, $0) }
        if let age { state.diskProbe = fresh ? .fresh : (age > r.diskGapSeconds ? .stale : .none) }
        let at = min(now, held.last?.ts ?? now)
        let fill = ReleasedForecast.sustainedFillRate(held, now: at, rules: r)
        state.rawFillBytesPerHour = ReleasedForecast.fillRate(held, since: at - r.diskProjectionSeconds,
                                                             minimumSpan: r.diskProjectionSeconds / 2)
        state.fillBytesPerHour = fill
        state.hoursToFull = fill.flatMap { rate in rate > 0 ? free / rate : nil }
        // A burst is projected too, but only one that has already used real space: a step of a
        // few GiB in five minutes projects a fast line that the next minutes do not follow.
        let burst = ReleasedForecast.fillRate(held, since: at - r.diskBurstSeconds, minimumSpan: r.diskBurstSeconds / 2)
        state.burstFillBytesPerHour = burst
        state.burstHoursToFull = burst.flatMap { rate in rate > 0 ? free / rate : nil }
        state.burstFellBytes = ReleasedForecast.freeFall(held, since: at - r.diskBurstSeconds)
        let burstSooner = state.burstFellBytes >= r.diskBurstMinGiB * gib
            && (state.burstHoursToFull ?? .infinity) < (state.hoursToFull ?? .infinity)
        let criticalBurst = burstSooner && (state.burstHoursToFull ?? .infinity) < r.diskCriticalHoursToFull
        if criticalBurst {
            if let have = input.burstSustain {
                let watched = DurationClock.watched(samples: input.samples, now: now, since: have.at, gap: r.diskGapSeconds)
                state.burstSustain = DiskClear(seconds: have.seconds + watched.seconds, at: watched.through)
            } else if let started = input.samples.last(where: { $0.ts <= now }) {
                state.burstSustain = DiskClear(seconds: 0, at: started.ts)
            }
        } else {
            state.burstSustain = nil
        }
        // Zero sustain is today's rule: a burst that has already moved the minimum sets the level
        // at once. A positive sustain waits, unless the burst would write at least
        // `projected_min_gib` over that wait (a finite download is not extrapolated to a full disk).
        let projectedFill = (state.burstFillBytesPerHour ?? 0) * (r.diskBurstSustainSeconds / 3600)
        let projectedEnough = r.diskBurstProjectedMinGiB > 0 && projectedFill >= r.diskBurstProjectedMinGiB * gib
        let burstHeld = r.diskBurstSustainSeconds <= 0
            || (state.burstSustain?.seconds ?? 0) >= r.diskBurstSustainSeconds
            || projectedEnough
        if burstSooner && (!criticalBurst || burstHeld) {
            state.projection = .burst
        }
        state.projectionSeconds = r.diskProjectionSeconds
        state.burstSeconds = r.diskBurstSeconds
        let hours = state.levelHoursToFull
        let floors = r.floors(capacity: input.diskCapacity)
        state.lowFloorBytes = floors.low
        state.criticalFloorBytes = floors.critical
        state.burstSpanSeconds = DiskBurst.span(held, at: at, rules: r)
        if state.burstSpanSeconds > 0 { state.burstFallBytesPerHour = state.burstFellBytes / state.burstSpanSeconds * 3600 }
        if state.diskMeasured {
            // Each signal gives a level; the disk's is the highest, and the basis says whose.
            var criticalHours = hours
            if state.projection == .burst, let fast = state.burstHoursToFull, fast < r.diskCriticalHoursToFull {
                state.burstConfirmed = DiskBurst.confirmed(held, rules: r)
                // A burst that has not held is not evidence of a fill: it sets at most `low`.
                if !state.burstConfirmed { criticalHours = state.hoursToFull }
            }
            // A forecast that has not seen free space really fall sets at most `low`.
            let fell = ReleasedForecast.freeFall(held, since: at - max(r.diskBurstSeconds, r.diskFastSustainSeconds))
            let realFall = fell >= min(r.diskCriticalFallGiB * gib, r.diskCriticalFallShare * free)
            let timeCritical = (criticalHours.map { $0 < r.diskCriticalHoursToFull } ?? false) && realFall
            let timeLevel: SystemState.Disk = timeCritical ? .critical
                : (hours.map { $0 < r.diskLowHoursToFull } ?? false) || (criticalHours.map { $0 < r.diskCriticalHoursToFull } ?? false)
                ? .low : .ok
            let floorLevel: SystemState.Disk = free == 0 || DiskFloor.holds(held, below: floors.critical, rules: r) ? .critical
                : DiskFloor.holds(held, below: floors.low, rules: r) ? .low : .ok
            func rank(_ level: SystemState.Disk) -> Int { level == .critical ? 2 : level == .low ? 1 : 0 }
            state.disk = rank(floorLevel) > rank(timeLevel) ? floorLevel : timeLevel
            state.diskBasis = state.disk == .ok ? nil : (timeLevel == state.disk ? .timeToFull : .freeFloor)
        }
        state.diskUnheld = state.disk
        // The hold is the folds' own: it keeps a level from flapping in hints and incidents, and
        // is never published (`Detector.pressure`). Clear time is the seconds since the last
        // clear evaluation in which samples were arriving, whether or not the probe answered:
        // 0.14.0's thirty minutes by the clock, less the time nobody was watching, so a sleep
        // or a late evaluation does not release a hold.
        let before = input.samples.last { $0.ts <= now }
        if state.diskUnheld != .ok {
            state.diskClear = nil
        } else if let before, now - before.ts <= r.diskGapSeconds {
            if let clear = input.diskClear {
                let watched = DurationClock.watched(samples: input.samples, now: now, since: clear.at, gap: r.diskGapSeconds)
                state.diskClear = DiskClear(seconds: clear.seconds + watched.seconds, at: watched.through)
            } else {
                state.diskClear = DiskClear(seconds: 0, at: before.ts)
            }
        } else {
            state.diskClear = input.diskClear
        }
        // A `critical` level that drops waits for the lower level to have held for
        // `diskDowngradeSeconds` of sampled time: a finite download projects a full disk for a
        // few minutes (15 Dec 2026), and the page that followed was gone before anyone read it.
        // The published level has no previous level, so it follows the disk.
        if state.diskMeasured, input.previousDisk == .critical, state.disk != .critical {
            if let before, now - before.ts <= r.diskGapSeconds {
                if let lower = input.diskLower {
                    let watched = DurationClock.watched(samples: input.samples, now: now, since: lower.at, gap: r.diskGapSeconds)
                    state.diskLower = DiskClear(seconds: lower.seconds + watched.seconds, at: watched.through)
                } else {
                    state.diskLower = DiskClear(seconds: 0, at: before.ts)
                }
            } else {
                state.diskLower = input.diskLower
            }
            if (state.diskLower?.seconds ?? 0) < r.diskDowngradeSeconds {
                state.disk = .critical
                if state.diskBasis == nil || state.diskUnheld != .critical { state.diskBasis = input.previousBasis ?? state.diskBasis }
            }
        }
        // Hysteresis: a level drops from `ok` only after it has held lower for
        // `downgrade_after_seconds` (`diskClearSeconds`), counted in seconds the sampler was
        // watching (🎯T94, the folds' hold).
        if state.diskMeasured, state.disk == .ok, let previous = input.previousDisk, previous != .ok,
           (state.diskClear?.seconds ?? 0) < r.diskClearSeconds {
            state.disk = .low
            if state.diskBasis == nil { state.diskBasis = input.previousBasis }
        }
        // A fold being closed for a moment in the middle of a sleep or a late tick, a gap or
        // more from any sample: nobody was watching, and the level stays as it was.
        let after = input.samples.first { $0.ts > now }
        if let after, after.ts - now > r.diskGapSeconds, before.map({ now - $0.ts > r.diskGapSeconds }) ?? true {
            state.diskWatched = false
            state.disk = input.previousDisk ?? state.disk
            state.diskBasis = input.previousBasis ?? state.diskBasis
            state.diskClear = input.diskClear
            state.diskLower = input.diskLower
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

    /// How far free space fell from the start of the window to now (0 when it rose).
    static func freeFall(_ samples: [SysPoint], since: Double) -> Double {
        let points = samples.filter { $0.activeTime >= since && $0.diskMeasured }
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
