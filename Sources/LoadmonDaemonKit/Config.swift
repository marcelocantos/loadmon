// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Thresholds of the rules in section 9.2. Every window is in seconds.
public struct RuleConfig: Equatable, Sendable {
    public var clearAfterSeconds: Double = 300
    /// A rule that must stay clear longer than `clearAfterSeconds` before it resolves, by rule.
    /// `rules.mem_pressure.clear_after_seconds` sets one: a flat footprint under flickering system
    /// pressure is one situation, so the clear is sustained, not momentary.
    public var clearAfterByRule: [RuleName: Double] = [:]
    public func clearAfter(_ rule: RuleName) -> Double { clearAfterByRule[rule] ?? clearAfterSeconds }
    public var cooldownSeconds: Double = 3600
    public var cpuBusyPercent: Double = 85
    public var cpuBusySeconds: Double = 300
    public var memWarnLevel = 2
    public var memCriticalLevel = 4
    public var memWarnSeconds: Double = 120
    public var memCriticalSeconds: Double = 60
    public var diskLowGiB: Double = 60
    public var diskCriticalGiB: Double = 25
    public var diskProjectionSeconds: Double = 3600
    public var diskLowHoursToFull: Double = 24
    /// A fill must hold this long before it sets `low` or is published as the fill rate: the
    /// hour's line is re-fitted at every step back across this window, and the slowest fit
    /// counts. A release build that writes for an hour projects a fast line for an hour, and
    /// has never filled a disk; one that is still filling two hours in is a fill (🎯T76).
    public var diskSustainSeconds: Double = 3600
    public var diskSustainStepSeconds: Double = 300
    /// A fill fast enough to reach `diskCriticalHoursToFull` needs only this much evidence: at
    /// that pace an hour's wait is an hour in which the disk fills.
    public var diskFastSustainSeconds: Double = 900
    /// A disk reading older than this is stale, and reported so beside the forecast. It is
    /// also the longest time between two samples that the folds' hold counts as sampling, and
    /// how far from any sample a fold must be to count as unwatched. It has no part in what
    /// history is kept: `Detector.record` trims by the clock alone, as 0.14.0 did, and must,
    /// because trimming by time sampled keeps a dead probe's last reading as a floor for ever.
    public var diskGapSeconds: Double = 120
    /// The folds' level, once cleared, stays `low` until the forecast has been clear this long,
    /// counted in the seconds the sampler was running, so a fill hovering at the 24 h line does
    /// not flap the census request and Sentinel's hint. It is never a published level.
    public var diskClearSeconds: Double = 1800
    public var diskCriticalHoursToFull: Double = 3
    /// The floors are the owner's when set (`disk_low_gib`, `disk_critical_gib`, or
    /// `rules.disk.low_gib`, `critical_gib`). Left alone they scale to the volume's capacity, so a
    /// 460 GiB disk is not critical for hours at 25 GiB free (work laptop, 18 Dec 2026): never
    /// above the figures above, and never below `diskFloorMinGiB`. Capacity unknown (0) means the
    /// figures above.
    public var diskLowExplicit = false
    public var diskCriticalExplicit = false
    public var diskLowShare: Double = 0.10
    public var diskCriticalShare: Double = 0.03
    public var diskFloorMinGiB: Double = 10
    /// A floor's level clears only once free space has stayed `diskFloorMarginGiB` (at most a fifth
    /// of the floor) above it for `diskFloorClearSeconds` of sampled time. Zero for both is the
    /// 0.14.0 floor: the level follows the disk at once.
    public var diskFloorMarginGiB: Double = 2
    public var diskFloorClearSeconds: Double = 300
    /// The folds' level (hints, incidents) drops from `critical` only after the lower level has
    /// held this long, in sampled seconds. The published level follows the disk (🎯T76).
    public var diskDowngradeSeconds: Double = 600
    /// A burst sets `critical` only after its condition has held at each of this many consecutive
    /// samples; short of that it sets at most `low`. Zero is 0.14.0: one sample is enough.
    public var diskBurstMinSamples = 12
    /// A forecast sets `critical` only once free space has really fallen: by this many GiB, or this
    /// share of the free space if that is less, over the last 15 minutes. A finite download that
    /// the forecast extrapolates to a full disk (10 GiB in 25 minutes, 15 Dec 2026) sets at most
    /// `low`. Zero is 0.14.0: the forecast alone.
    public var diskCriticalFallGiB: Double = 10
    public var diskCriticalFallShare: Double = 0.25
    /// A hint whenever free space is under this, whatever the level, and again at each halving
    /// below it. Zero turns it off.
    public var diskAlarmFreeGiB: Double = 10
    /// A workload that wrote at least this share of the free space in `diskWriterSeconds` is a
    /// writer on a low disk, whatever its share of all writes. Zero turns it off.
    public var diskWriterFreeShare: Double = 0.5

    /// The floors in bytes for a volume of `capacity` bytes.
    public func floors(capacity: UInt64) -> (low: Double, critical: Double) {
        let gib = Double(1 << 30)
        func scaled(_ explicit: Bool, _ configured: Double, _ share: Double) -> Double {
            guard !explicit, capacity > 0 else { return configured * gib }
            return min(configured * gib, max(diskFloorMinGiB * gib, share * Double(capacity)))
        }
        let critical = scaled(diskCriticalExplicit, diskCriticalGiB, diskCriticalShare)
        return (max(critical, scaled(diskLowExplicit, diskLowGiB, diskLowShare)), critical)
    }
    /// The burst projection's window, and how far free space must fall in it to count (🎯T11).
    public var diskBurstSeconds: Double = 300
    public var diskBurstMinGiB: Double = 30
    /// How long a burst must keep looking critical before it sets the level (🎯T94). Zero is
    /// today's behaviour: a burst that has already moved `diskBurstMinGiB` sets the level at once.
    public var diskBurstSustainSeconds: Double = 0
    /// Bytes the burst would write over `diskBurstSustainSeconds`. At least this, and the burst
    /// may set critical without waiting. Zero disables that bypass.
    public var diskBurstProjectedMinGiB: Double = 0
    public var orphanIdleSeconds: Double = 600
    public var orphanMinCores: Double = 0.25
    public var orphanMinGiB: Double = 2
    /// Below `min_cores` and `min_gib`, but at or above these, an orphan is raised only after
    /// `orphanPersistSeconds` (🎯T92). Defaults equal the minimums, so the band is empty.
    public var orphanFloorCores: Double = 0.25
    public var orphanFloorGiB: Double = 2
    /// Zero: the lower band never fires. The immediate line is unchanged.
    public var orphanPersistSeconds: Double = 0
    public var contentionShare: Double = 0.5
    public var runawayCores: Double = 2
    public var runawaySeconds: Double = 7200
    public var memPressureMinRAMShare: Double = 0.10
    public var memGrowthRiseGiB: Double = 8
    public var memGrowthSeconds: Double = 1800
    public var memGrowthMinGiB: Double = 16
    public var memGrowthMaxDrop: Double = 0.10
    /// One sample. See `MemoryRule`.
    public var memoryRAMShare: Double = MemoryRule.ramShare
    public var memorySwapGrowthGiB: Double = MemoryRule.swapGrowthGiB
    /// Runaway memory. See `MemRunawayRule`.
    public var memRunawayHoldGiB: Double = MemRunawayRule.holdGiB
    public var memRunawayHoldSeconds: Double = MemRunawayRule.holdSeconds
    public var memRunawayImmediateGiB: Double = MemRunawayRule.immediateGiB
    public var memRunawayDaemonWarnGiB: Double = MemRunawayRule.daemonWarnGiB
    public var memRunawayDaemonCriticalGiB: Double = MemRunawayRule.daemonCriticalGiB
    public var memRunawayRiseSeconds: Double = MemRunawayRule.daemonRiseSeconds
    public var memRunawayBaselineSeconds: Double = MemRunawayRule.baselineSeconds
    public var memRunawayWarnHorizonK: Double = MemRunawayRule.warnHorizonK
    public var memRunawayCriticalHorizonK: Double = MemRunawayRule.criticalHorizonK
    public var memRunawayVMNames: [String] = MemRunawayRule.vmNames
    public var memRunawayModelNames: [String] = MemRunawayRule.modelNames
    public var diskWriterShare: Double = 0.5
    public var diskWriterWrittenGiB: Double = 20
    public var diskWriterFreeDropGiB: Double = 10
    public var diskWriterSeconds: Double = 3600
    /// The least a workload must have written in the window to be named by the share clause.
    public var diskWriterMinGiB: Double = 1
    public var unattributedSeconds: Double = 900

    public init() {}

    /// The longest window any rule looks back over, so history can be trimmed to it.
    public var longestWindow: Double {
        [cpuBusySeconds, memWarnSeconds, diskProjectionSeconds + diskSustainSeconds, orphanIdleSeconds, runawaySeconds,
         memGrowthSeconds, diskWriterSeconds, unattributedSeconds].max() ?? runawaySeconds
    }
}

public struct ScopeConfig: Equatable, Sendable {
    public var only: [String] = []
    public var exempt: [String] = []
    public init() {}

    /// Whether a workload key is evaluated at all. Globs: `*` matches any run of characters.
    public func includes(_ key: String) -> Bool {
        if exempt.contains(where: { Glob.matches($0, key) }) { return false }
        if only.isEmpty { return true }
        return only.contains { Glob.matches($0, key) }
    }
}

public struct DevConfig: Equatable, Sendable {
    /// `warn` or `critical`.
    public var forceMemoryState: String?
    /// `low` or `critical`.
    public var forceDiskState: String?
    public init() {}
}

/// One Windows guest whose collector frames debit a single host workload.
public struct GuestVMConfig: Equatable, Sendable {
    public var id: String
    public var runtime: String
    public var name: String
    /// The VM's stub `.app`. Its `CFBundleIconFile` is the row icon.
    public var bundle: String

    public init(id: String, runtime: String, name: String, bundle: String) {
        self.id = id
        self.runtime = runtime
        self.name = name
        self.bundle = bundle
    }
}

/// `config.json` in the data directory. Section 18 of docs/design.md.
public struct DaemonConfig: Equatable, Sendable {
    public var scope = ScopeConfig()
    public var attribution = AttributionConfig()
    /// Explicit guest-to-host mappings. Empty: every frame is a peer and debits nothing.
    public var guests: [GuestVMConfig] = []
    /// Other Macs whose own API the app can show, each through an SSH forward (🎯T49).
    public var peers: [PeerConfig] = []
    public var rules = RuleConfig()
    /// T3 Code's state directory, read for the `orphan` rule's driver state and for thread
    /// titles and links (section 7.5). Replaces `t3_path`: the daemon no longer runs `t3`.
    public var t3State = T3Store.defaultDirectory
    /// Where hints to Sentinel go (section 11). Empty: none are sent. A development run
    /// sends none unless its config names one.
    public var senPath = "~/.local/bin/sen"
    /// When true, a reopen within `cooldown_seconds` is hinted as `incident.reopened`.
    /// Off, it stays `incident.opened`, so a config with no new keys keeps today's argv.
    public var hintDistinctReopen = false
    /// `off` keeps the argv and sends nothing on stdin. `stdin` or `flag` is how a consumer opts in.
    public var hintDetail: HintDetailMode = .off
    /// Nil when `notify` is absent: every lifecycle hint is sent. Set, the policy runs first.
    public var notify: NotifyPolicy?
    public var profiles = ProfileConfig()
    public var locations = LocationConfig()
    public var executableHistoryRoots: [String] = []
    public var tickSeconds = Defaults.tickSeconds
    public var foldSeconds = Defaults.foldSeconds
    public var dev = DevConfig()

    public init() {}

    /// The defaults for a run: a development run sends Sentinel nothing unless told to.
    public static func defaults(development: Bool, home: String) -> DaemonConfig {
        var config = DaemonConfig()
        if development { config.senPath = "" }
        config.t3State = expandTilde(config.t3State, home: home)
        config.senPath = expandTilde(config.senPath, home: home)
        return config
    }

    public enum ConfigError: Error, CustomStringConvertible {
        case notAnObject
        case bad(String)

        public var description: String {
            switch self {
            case .notAnObject: return "config.json is not a JSON object"
            case let .bad(field): return "config.json: bad \(field)"
            }
        }
    }

    /// Parses `config.json`. Missing keys keep their defaults; a value of the wrong type is an error.
    /// `timing` and `dev` are honoured only in a development run.
    public static func parse(_ data: Data, development: Bool, home: String) throws -> DaemonConfig {
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { throw ConfigError.notAnObject }
        var config = DaemonConfig.defaults(development: development, home: home)
        let reader = Reader(root)
        if let roots = try reader.strings("executable_history_roots") {
            guard roots.count <= 8, roots.allSatisfy({ $0.hasPrefix("/") && $0 != "/"
                && !$0.hasSuffix("/") && !$0.contains("//")
                && !$0.split(separator: "/").contains(where: { $0 == "." || $0 == ".." })
                && !$0.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) }) else {
                throw ConfigError.bad("executable_history_roots")
            }
            config.executableHistoryRoots = roots
        }
        if let path = try reader.string("t3_state") { config.t3State = expandTilde(path, home: home) }
        if let path = try reader.string("sen_path") { config.senPath = expandTilde(path, home: home) }
        if let hints = try reader.object("hints") {
            if let distinct = try hints.bool("distinct_reopen") { config.hintDistinctReopen = distinct }
            if let detail = try hints.string("detail") {
                guard let mode = HintDetailMode(rawValue: detail) else { throw ConfigError.bad("hints.detail") }
                config.hintDetail = mode
            }
        }
        if let notify = try reader.object("notify") { config.notify = try notifyPolicy(notify) }
        if let scope = try reader.object("scope") {
            config.scope.only = try scope.strings("only") ?? []
            config.scope.exempt = try scope.strings("exempt") ?? []
        }
        if let attribution = try reader.object("attribution") {
            if let names = try attribution.strings("agent_executables") { config.attribution.agentExecutables = names }
            if let names = try attribution.strings("transparent_parents") { config.attribution.transparentParents = names }
            if let orchestrators = try attribution.object("orchestrators") {
                for executable in orchestrators.keys {
                    guard !executable.isEmpty, let tag = try orchestrators.string(executable),
                          !tag.isEmpty, tag.count <= 32, WorkloadKey.sanitize(tag) == tag
                    else { throw ConfigError.bad("attribution.orchestrators.\(executable)") }
                    config.attribution.orchestrators[executable] = tag
                }
            }
        }
        if let guests = try reader.array("guests") {
            config.guests = try guestMappings(guests, home: home)
        }
        if let peers = try reader.array("peers") {
            config.peers = try peerList(peers)
        }
        if let rules = try reader.object("rules") {
            var r = config.rules
            try rules.number("clear_after_seconds", &r.clearAfterSeconds)
            try rules.number("cooldown_seconds", &r.cooldownSeconds)
            try rules.number("cpu_busy_percent", &r.cpuBusyPercent)
            try rules.number("cpu_busy_seconds", &r.cpuBusySeconds)
            try rules.number("disk_low_gib", &r.diskLowGiB)
            try rules.number("disk_critical_gib", &r.diskCriticalGiB)
            if rules.has("disk_low_gib") { r.diskLowExplicit = true }
            if rules.has("disk_critical_gib") { r.diskCriticalExplicit = true }
            if let o = try rules.object("disk") {
                try o.number("low_gib", &r.diskLowGiB)
                try o.number("critical_gib", &r.diskCriticalGiB)
                if o.has("low_gib") { r.diskLowExplicit = true }
                if o.has("critical_gib") { r.diskCriticalExplicit = true }
                try o.number("low_hours_to_full", &r.diskLowHoursToFull)
                try o.number("critical_hours_to_full", &r.diskCriticalHoursToFull)
                try o.number("alarm_free_gib", &r.diskAlarmFreeGiB)
                try o.number("floor_margin_gib", &r.diskFloorMarginGiB)
                try o.number("floor_clear_seconds", &r.diskFloorClearSeconds)
                try o.number("critical_downgrade_seconds", &r.diskDowngradeSeconds)
                try o.number("critical_fall_gib", &r.diskCriticalFallGiB)
                try o.number("critical_fall_share", &r.diskCriticalFallShare)
                try o.number("critical_share", &r.diskCriticalShare)
                try o.number("low_share", &r.diskLowShare)
                try o.number("floor_min_gib", &r.diskFloorMinGiB)
            }
            guard r.diskCriticalHoursToFull <= r.diskLowHoursToFull else { throw ConfigError.bad("rules.disk.critical_hours_to_full") }
            try rules.number("unattributed_seconds", &r.unattributedSeconds)
            if let o = try rules.object("orphan") {
                try o.number("idle_seconds", &r.orphanIdleSeconds)
                try o.number("min_cores", &r.orphanMinCores)
                try o.number("min_gib", &r.orphanMinGiB)
                if let floor = try o.optionalNumber("floor_cores") { r.orphanFloorCores = floor }
                else { r.orphanFloorCores = r.orphanMinCores }
                if let floor = try o.optionalNumber("floor_gib") { r.orphanFloorGiB = floor }
                else { r.orphanFloorGiB = r.orphanMinGiB }
                try o.number("persist_seconds", &r.orphanPersistSeconds)
            }
            if let o = try rules.object("cpu_contention") { try o.number("share", &r.contentionShare) }
            if let o = try rules.object("cpu_runaway") {
                try o.number("cores", &r.runawayCores)
                try o.number("seconds", &r.runawaySeconds)
            }
            if let o = try rules.object("mem_pressure") {
                try o.number("min_ram_share", &r.memPressureMinRAMShare)
                if let clear = try o.optionalNumber("clear_after_seconds") {
                    guard clear >= 0 else { throw ConfigError.bad("rules.mem_pressure.clear_after_seconds") }
                    r.clearAfterByRule[.memPressure] = clear
                }
            }
            if let o = try rules.object("mem_growth") {
                try o.number("rise_gib", &r.memGrowthRiseGiB)
                try o.number("seconds", &r.memGrowthSeconds)
                try o.number("min_gib", &r.memGrowthMinGiB)
            }
            if let o = try rules.object("memory") {
                try o.number("ram_share", &r.memoryRAMShare)
                try o.number("swap_growth_gib", &r.memorySwapGrowthGiB)
            }
            guard r.memoryRAMShare > 0, r.memoryRAMShare <= 1 else { throw ConfigError.bad("rules.memory.ram_share") }
            if let o = try rules.object("mem_runaway") {
                try o.number("hold_gib", &r.memRunawayHoldGiB)
                try o.number("hold_seconds", &r.memRunawayHoldSeconds)
                try o.number("immediate_gib", &r.memRunawayImmediateGiB)
                try o.number("daemon_warn_gib", &r.memRunawayDaemonWarnGiB)
                try o.number("daemon_critical_gib", &r.memRunawayDaemonCriticalGiB)
                try o.number("rise_seconds", &r.memRunawayRiseSeconds)
                try o.number("baseline_seconds", &r.memRunawayBaselineSeconds)
                try o.number("warn_horizon_k", &r.memRunawayWarnHorizonK)
                try o.number("critical_horizon_k", &r.memRunawayCriticalHorizonK)
                if let names = try o.strings("vm_names") { r.memRunawayVMNames = names }
                if let names = try o.strings("model_names") { r.memRunawayModelNames = names }
            }
            guard r.memRunawayDaemonCriticalGiB >= r.memRunawayDaemonWarnGiB else {
                throw ConfigError.bad("rules.mem_runaway.daemon_critical_gib")
            }
            guard r.memRunawayWarnHorizonK > 0, r.memRunawayCriticalHorizonK > 0,
                  r.memRunawayCriticalHorizonK <= r.memRunawayWarnHorizonK
            else {
                throw ConfigError.bad("rules.mem_runaway.critical_horizon_k")
            }
            if let o = try rules.object("disk") {
                try o.number("low_hours_to_full", &r.diskLowHoursToFull)
                try o.number("critical_hours_to_full", &r.diskCriticalHoursToFull)
                try o.number("downgrade_after_seconds", &r.diskClearSeconds)
            }
            if let o = try rules.object("disk_burst") {
                try o.number("seconds", &r.diskBurstSeconds)
                try o.number("min_gib", &r.diskBurstMinGiB)
                try o.number("sustain_seconds", &r.diskBurstSustainSeconds)
                try o.number("projected_min_gib", &r.diskBurstProjectedMinGiB)
                var samples = Double(r.diskBurstMinSamples)
                try o.number("min_samples", &samples)
                r.diskBurstMinSamples = Int(samples)
            }
            if let o = try rules.object("disk_writer") {
                try o.number("share", &r.diskWriterShare)
                try o.number("written_gib", &r.diskWriterWrittenGiB)
                try o.number("free_drop_gib", &r.diskWriterFreeDropGiB)
                try o.number("seconds", &r.diskWriterSeconds)
                try o.number("min_gib", &r.diskWriterMinGiB)
                try o.number("free_share", &r.diskWriterFreeShare)
            }
            config.rules = r
        }
        if let profiles = try reader.object("profiles") {
            var p = config.profiles
            if let enabled = try profiles.bool("enabled") { p.enabled = enabled }
            try profiles.number("margin", &p.margin)
            var minRuns = Double(p.minRuns)
            var historyRuns = Double(p.historyRuns)
            var creepRuns = Double(p.creepRuns)
            try profiles.number("min_runs", &minRuns)
            try profiles.number("history_runs", &historyRuns)
            try profiles.number("creep_runs", &creepRuns)
            p.minRuns = Int(minRuns)
            p.historyRuns = Int(historyRuns)
            p.creepRuns = Int(creepRuns)
            try profiles.number("run_min_cores", &p.runMinCores)
            try profiles.number("run_min_written_mib", &p.runMinWrittenMiBPerMinute)
            try profiles.number("run_quiet_seconds", &p.runQuietSeconds)
            try profiles.number("retained_min_gib", &p.retainedMinGiB)
            try profiles.number("creep_min_gib", &p.creepMinGiB)
            try profiles.number("floor_gib", &p.floorGiB)
            try profiles.number("measure_reuse_seconds", &p.measureReuseSeconds)
            try profiles.number("remeasure_seconds", &p.remeasureSeconds)
            guard p.margin >= 1 else { throw ConfigError.bad("profiles.margin") }
            guard p.minRuns >= 1, p.historyRuns >= p.minRuns else { throw ConfigError.bad("profiles.history_runs") }
            guard p.creepRuns >= 2 else { throw ConfigError.bad("profiles.creep_runs") }
            guard p.runMinCores > 0 || p.runMinWrittenMiBPerMinute > 0 else { throw ConfigError.bad("profiles.run_min_cores") }
            config.profiles = p
        }
        if let locations = try reader.object("locations") {
            var l = config.locations
            if let enabled = try locations.bool("enabled") { l.enabled = enabled }
            if let spec = try locations.string("spec") {
                guard !spec.isEmpty else { throw ConfigError.bad("locations.spec") }
                l.specPath = spec
            }
            if let builtin = try locations.bool("builtin") { l.builtin = builtin }
            if let watch = try locations.bool("watch") { l.watch = watch }
            try locations.number("measure_seconds", &l.measureSeconds)
            try locations.number("growth_gib", &l.growthGiB)
            try locations.number("candidate_measure_seconds", &l.candidateMeasureSeconds)
            var minRuns = Double(l.candidateMinRuns)
            var measureLimit = Double(l.candidateMeasureLimit)
            var sample = Double(l.sampleProcesses)
            try locations.number("candidate_min_runs", &minRuns)
            try locations.number("candidate_measure_limit", &measureLimit)
            try locations.number("sample_processes", &sample)
            l.candidateMinRuns = Int(minRuns)
            l.candidateMeasureLimit = Int(measureLimit)
            l.sampleProcesses = Int(sample)
            guard l.candidateMinRuns >= 1 else { throw ConfigError.bad("locations.candidate_min_runs") }
            guard l.growthGiB > 0 else { throw ConfigError.bad("locations.growth_gib") }
            if let spyder = try locations.object("spyder") {
                if let enabled = try spyder.bool("enabled") { l.spyder.enabled = enabled }
                if let url = try spyder.string("url") {
                    guard URL(string: url)?.scheme?.hasPrefix("http") == true else { throw ConfigError.bad("locations.spyder.url") }
                    l.spyder.url = url
                }
                try spyder.number("poll_seconds", &l.spyder.pollSeconds)
                try spyder.number("idle_days", &l.spyder.idleDays)
                try spyder.number("min_gib", &l.spyder.minGiB)
                guard l.spyder.minGiB > 0 else { throw ConfigError.bad("locations.spyder.min_gib") }
            }
            config.locations = l
        }
        if development {
            if let timing = try reader.object("timing") {
                try timing.number("tick_seconds", &config.tickSeconds)
                var fold = Double(config.foldSeconds)
                try timing.number("fold_seconds", &fold)
                guard config.tickSeconds >= 0.5, fold >= config.tickSeconds else { throw ConfigError.bad("timing") }
                config.foldSeconds = Int64(fold)
            }
            if let dev = try reader.object("dev") {
                config.dev.forceMemoryState = try dev.string("force_memory_state")
                config.dev.forceDiskState = try dev.string("force_disk_state")
                if let state = config.dev.forceMemoryState, !["ok", "warn", "critical"].contains(state) {
                    throw ConfigError.bad("dev.force_memory_state")
                }
                if let state = config.dev.forceDiskState, !["ok", "low", "critical"].contains(state) {
                    throw ConfigError.bad("dev.force_disk_state")
                }
            }
        }
        return config
    }

    /// `notify` applied before a hint is sent (🎯T91). Missing keys keep the policy's defaults,
    /// which still announce every open and every close; the key's presence is what installs it.
    static func notifyPolicy(_ reader: Reader) throws -> NotifyPolicy {
        var policy = NotifyPolicy()
        if let names = try reader.strings("on_resolve") {
            var set = Set<Severity>()
            for name in names {
                guard let severity = Severity(rawValue: name) else { throw ConfigError.bad("notify.on_resolve") }
                set.insert(severity)
            }
            policy.onResolve = set
        }
        try reader.number("reopen_same_situation_seconds", &policy.reopenSameSituationSeconds)
        try reader.number("materiality", &policy.materiality)
        if let ignore = try reader.bool("ignore_lost_baseline") { policy.ignoreLostBaseline = ignore }
        if let rules = try reader.object("rules") {
            for name in rules.keys {
                guard let rule = RuleName(rawValue: name), let child = try rules.object(name) else {
                    throw ConfigError.bad("notify.rules.\(name)")
                }
                var row = NotifyRule()
                if let text = try child.string("min_severity") {
                    guard let severity = Severity(rawValue: text) else {
                        throw ConfigError.bad("notify.rules.\(name).min_severity")
                    }
                    row.minSeverity = severity
                }
                row.minCores = try child.optionalNumber("min_cores")
                row.minGiB = try child.optionalNumber("min_gib")
                row.orOpenSeconds = try child.optionalNumber("or_open_seconds")
                policy.rules[rule] = row
            }
        }
        return policy
    }

    /// A guest id is the frame filename, so it stays a short hex token.
    static func guestMappings(_ list: [Any], home: String) throws -> [GuestVMConfig] {
        guard list.count <= 16 else { throw ConfigError.bad("guests") }
        var seenID = Set<String>()
        var seenRuntime = Set<String>()
        var guests: [GuestVMConfig] = []
        let hex = CharacterSet(charactersIn: "0123456789abcdefABCDEF-")
        for item in list {
            guard let object = item as? [String: Any] else { throw ConfigError.bad("guests") }
            let reader = Reader(object, path: "guests")
            guard let id = try reader.string("id"), !id.isEmpty, id.count <= 64,
                  id.unicodeScalars.allSatisfy({ hex.contains($0) }), seenID.insert(id.lowercased()).inserted
            else { throw ConfigError.bad("guests.id") }
            guard let runtime = try reader.string("runtime"), !runtime.isEmpty, runtime.count <= 256,
                  !runtime.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  seenRuntime.insert(runtime).inserted
            else { throw ConfigError.bad("guests.runtime") }
            guard let name = try reader.string("name"), !name.isEmpty, name.count <= 128,
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
            else { throw ConfigError.bad("guests.name") }
            guard let bundle = try reader.string("bundle") else { throw ConfigError.bad("guests.bundle") }
            let expanded = expandTilde(bundle, home: home)
            guard !expanded.isEmpty, expanded.count <= 1024,
                  !expanded.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  (expanded as NSString).pathExtension.lowercased() == "app"
            else { throw ConfigError.bad("guests.bundle") }
            guests.append(GuestVMConfig(id: id, runtime: runtime, name: name, bundle: expanded))
        }
        return guests
    }

    static func expandTilde(_ path: String, home: String) -> String {
        if path == "~" { return home }
        if path.hasPrefix("~/") { return (home as NSString).appendingPathComponent(String(path.dropFirst(2))) }
        return path
    }

    /// Typed access to one JSON object. Null counts as absent.
    struct Reader {
        let object: [String: Any]
        let path: String

        init(_ object: [String: Any], path: String = "") {
            self.object = object
            self.path = path
        }

        var keys: [String] { object.keys.sorted() }

        func has(_ key: String) -> Bool { value(key) != nil }

        private func value(_ key: String) -> Any? {
            guard let value = object[key], !(value is NSNull) else { return nil }
            return value
        }

        private func name(_ key: String) -> String { path.isEmpty ? key : "\(path).\(key)" }

        func string(_ key: String) throws -> String? {
            guard let value = value(key) else { return nil }
            guard let text = value as? String else { throw ConfigError.bad(name(key)) }
            return text
        }

        func strings(_ key: String) throws -> [String]? {
            guard let value = value(key) else { return nil }
            guard let list = value as? [Any] else { throw ConfigError.bad(name(key)) }
            return try list.map { item in
                guard let text = item as? String else { throw ConfigError.bad(name(key)) }
                return text
            }
        }

        func bool(_ key: String) throws -> Bool? {
            guard let value = value(key) else { return nil }
            guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { throw ConfigError.bad(name(key)) }
            return number.boolValue
        }

        func object(_ key: String) throws -> Reader? {
            guard let value = value(key) else { return nil }
            guard let child = value as? [String: Any] else { throw ConfigError.bad(name(key)) }
            return Reader(child, path: name(key))
        }

        func array(_ key: String) throws -> [Any]? {
            guard let value = value(key) else { return nil }
            guard let list = value as? [Any] else { throw ConfigError.bad(name(key)) }
            return list
        }

        func number(_ key: String, _ into: inout Double) throws {
            guard let value = value(key) else { return }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0
            else { throw ConfigError.bad(name(key)) }
            into = number.doubleValue
        }

        /// Nil when the key is absent. Zero is a value.
        func optionalNumber(_ key: String) throws -> Double? {
            guard value(key) != nil else { return nil }
            var number = 0.0
            try self.number(key, &number)
            return number
        }
    }
}

/// Shell-style globs with only `*`, for workload keys.
public enum Glob {
    public static func matches(_ pattern: String, _ text: String) -> Bool {
        let parts = pattern.split(separator: "*", omittingEmptySubsequences: false).map(String.init)
        guard parts.count > 1 else { return pattern == text }
        var rest = Substring(text)
        guard rest.hasPrefix(parts[0]) else { return false }
        rest = rest.dropFirst(parts[0].count)
        for part in parts.dropFirst().dropLast() where !part.isEmpty {
            guard let range = rest.range(of: part) else { return false }
            rest = rest[range.upperBound...]
        }
        let last = parts[parts.count - 1]
        return last.isEmpty || (rest.count >= last.count && rest.hasSuffix(last))
    }
}

/// Watches `config.json` and reparses it when its modification time changes.
/// An invalid file keeps the last good configuration and records why.
public final class ConfigFile: @unchecked Sendable {
    public let path: String
    private let development: Bool
    private let home: String
    private let lock = NSLock()
    private var current: DaemonConfig
    private var stamp: Date?
    private var present = false
    private var problem: String?

    public init(path: String, development: Bool, home: String) {
        self.path = path
        self.development = development
        self.home = home
        current = DaemonConfig.defaults(development: development, home: home)
        _ = reload()
    }

    public var config: DaemonConfig {
        lock.lock()
        defer { lock.unlock() }
        return current
    }

    /// Nil when the file is absent or valid.
    public var error: String? {
        lock.lock()
        defer { lock.unlock() }
        return problem
    }

    /// Rereads the file if it changed. Returns true when the configuration changed.
    @discardableResult
    public func reload() -> Bool {
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let modified = attributes?[.modificationDate] as? Date
        lock.lock()
        defer { lock.unlock() }
        if attributes == nil {
            guard present else { return false }
            present = false
            stamp = nil
            problem = nil
            let fresh = DaemonConfig.defaults(development: development, home: home)
            let changed = fresh != current
            current = fresh
            return changed
        }
        guard !present || modified != stamp else { return false }
        present = true
        stamp = modified
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            let parsed = try DaemonConfig.parse(data, development: development, home: home)
            problem = nil
            let changed = parsed != current
            current = parsed
            return changed
        } catch {
            problem = "\(error)"
            fputs("loadmon: \(error)\n", stderr)
            return false
        }
    }
}
