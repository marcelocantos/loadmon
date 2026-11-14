// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// How far Loadmon may go when an incident opens. Section 10.5 of docs/design.md.
public enum Mode: String, Sendable, CaseIterable {
    case observe, notify, act
}

/// Thresholds of the rules in section 9.2. Every window is in seconds.
public struct RuleConfig: Equatable, Sendable {
    public var graceSeconds: Double = 600
    public var clearAfterSeconds: Double = 300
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
    public var diskCriticalHoursToFull: Double = 3
    public var orphanIdleSeconds: Double = 600
    public var orphanMinCores: Double = 0.25
    public var orphanMinGiB: Double = 2
    public var contentionShare: Double = 0.5
    public var runawayCores: Double = 2
    public var runawaySeconds: Double = 7200
    public var memPressureMinRAMShare: Double = 0.10
    public var memGrowthRiseGiB: Double = 8
    public var memGrowthSeconds: Double = 1800
    public var memGrowthMinGiB: Double = 16
    public var memGrowthMaxDrop: Double = 0.10
    public var diskWriterShare: Double = 0.5
    public var diskWriterWrittenGiB: Double = 20
    public var diskWriterFreeDropGiB: Double = 10
    public var diskWriterSeconds: Double = 3600
    /// The least a workload must have written in the window to be named by the share clause.
    public var diskWriterMinGiB: Double = 1
    public var unattributedSeconds: Double = 900
    /// Longest an ack may last: `orphan` gets the long one.
    public var maxAckOrphanSeconds: Double = 8 * 3600
    public var maxAckSeconds: Double = 3600
    /// The third ack of one incident also tells the owner.
    public var ackTellsOwnerAt = 3

    public init() {}

    /// The longest window any rule looks back over, so history can be trimmed to it.
    public var longestWindow: Double {
        [cpuBusySeconds, memWarnSeconds, diskProjectionSeconds, orphanIdleSeconds, runawaySeconds,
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

public struct NotifyConfig: Equatable, Sendable {
    public var t3Path = "~/.t3/bin/t3"
    public var blurterPath = "/opt/homebrew/bin/blurter"
    public var commands: [String: [String]] = [:]
    public var perWorkloadPerDay = 6
    public var perHour = 20
    public var ownerInfoPerHour = 10
    public init() {}
}

public struct DevConfig: Equatable, Sendable {
    /// `warn` or `critical`.
    public var forceMemoryState: String?
    /// `low` or `critical`.
    public var forceDiskState: String?
    public init() {}
}

/// `config.json` in the data directory. Section 18 of docs/design.md.
public struct DaemonConfig: Equatable, Sendable {
    public var mode: Mode = .observe
    public var scope = ScopeConfig()
    public var attribution = AttributionConfig()
    public var rules = RuleConfig()
    public var notify = NotifyConfig()
    public var profiles = ProfileConfig()
    public var locations = LocationConfig()
    public var neverTouch = ["loginwindow", "Dock", "Finder", "WindowServer", "SystemUIServer", "ControlCenter",
                             "Terminal", "iTerm2", "Ghostty", "tmux", "sshd", "launchd", "supervisord"]
    public var suspendAfterSeconds: Double = 120
    public var suspendMaxSeconds: Double = 3600
    public var tickSeconds = Defaults.tickSeconds
    public var foldSeconds = Defaults.foldSeconds
    /// How long a driver adapter waits before its one retry (section 11.1).
    public var retrySeconds = Defaults.sendRetrySeconds
    public var dev = DevConfig()

    public init() {}

    /// Modes this build will run. Phase 5 adds `notify` (section 20.5); `act` arrives in phase 6.
    public static let availableModes: Set<Mode> = [.observe, .notify]

    /// The mode the daemon actually runs in. A development run is held to `observe`
    /// unless `scope.only` limits it to test workloads (section 9.4).
    public func effectiveMode(development: Bool) -> Mode {
        guard DaemonConfig.availableModes.contains(mode) else { return .observe }
        if development, scope.only.isEmpty { return .observe }
        return mode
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
        var config = DaemonConfig()
        let reader = Reader(root)
        if let raw = try reader.string("mode") {
            guard let mode = Mode(rawValue: raw) else { throw ConfigError.bad("mode") }
            guard availableModes.contains(mode) else { throw ConfigError.bad("mode (\(raw) is not available in this build)") }
            config.mode = mode
        }
        if let scope = try reader.object("scope") {
            config.scope.only = try scope.strings("only") ?? []
            config.scope.exempt = try scope.strings("exempt") ?? []
        }
        if let attribution = try reader.object("attribution") {
            if let names = try attribution.strings("agent_executables") { config.attribution.agentExecutables = names }
            if let names = try attribution.strings("transparent_parents") { config.attribution.transparentParents = names }
        }
        if let rules = try reader.object("rules") {
            var r = config.rules
            try rules.number("grace_seconds", &r.graceSeconds)
            try rules.number("clear_after_seconds", &r.clearAfterSeconds)
            try rules.number("cooldown_seconds", &r.cooldownSeconds)
            try rules.number("cpu_busy_percent", &r.cpuBusyPercent)
            try rules.number("cpu_busy_seconds", &r.cpuBusySeconds)
            try rules.number("disk_low_gib", &r.diskLowGiB)
            try rules.number("disk_critical_gib", &r.diskCriticalGiB)
            try rules.number("unattributed_seconds", &r.unattributedSeconds)
            if let o = try rules.object("orphan") {
                try o.number("idle_seconds", &r.orphanIdleSeconds)
                try o.number("min_cores", &r.orphanMinCores)
                try o.number("min_gib", &r.orphanMinGiB)
            }
            if let o = try rules.object("cpu_contention") { try o.number("share", &r.contentionShare) }
            if let o = try rules.object("cpu_runaway") {
                try o.number("cores", &r.runawayCores)
                try o.number("seconds", &r.runawaySeconds)
            }
            if let o = try rules.object("mem_pressure") { try o.number("min_ram_share", &r.memPressureMinRAMShare) }
            if let o = try rules.object("mem_growth") {
                try o.number("rise_gib", &r.memGrowthRiseGiB)
                try o.number("seconds", &r.memGrowthSeconds)
                try o.number("min_gib", &r.memGrowthMinGiB)
            }
            if let o = try rules.object("disk_writer") {
                try o.number("share", &r.diskWriterShare)
                try o.number("written_gib", &r.diskWriterWrittenGiB)
                try o.number("free_drop_gib", &r.diskWriterFreeDropGiB)
                try o.number("seconds", &r.diskWriterSeconds)
                try o.number("min_gib", &r.diskWriterMinGiB)
            }
            config.rules = r
        }
        if let notify = try reader.object("notify") {
            if let path = try notify.string("t3_path") { config.notify.t3Path = path }
            if let path = try notify.string("blurter_path") { config.notify.blurterPath = path }
            if let commands = try notify.object("commands") {
                for key in commands.keys {
                    guard let argv = try commands.strings(key), !argv.isEmpty else { throw ConfigError.bad("notify.commands.\(key)") }
                    config.notify.commands[key] = argv.map { expandTilde($0, home: home) }
                }
            }
            var perDay = Double(config.notify.perWorkloadPerDay)
            var perHour = Double(config.notify.perHour)
            var ownerPerHour = Double(config.notify.ownerInfoPerHour)
            try notify.number("per_workload_per_day", &perDay)
            try notify.number("per_hour", &perHour)
            try notify.number("owner_info_per_hour", &ownerPerHour)
            config.notify.perWorkloadPerDay = Int(perDay)
            config.notify.perHour = Int(perHour)
            config.notify.ownerInfoPerHour = Int(ownerPerHour)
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
        config.notify.t3Path = expandTilde(config.notify.t3Path, home: home)
        config.notify.blurterPath = expandTilde(config.notify.blurterPath, home: home)
        if let actions = try reader.object("actions") {
            if let names = try actions.strings("never_touch") { config.neverTouch = names }
            try actions.number("suspend_after_seconds", &config.suspendAfterSeconds)
            try actions.number("suspend_max_seconds", &config.suspendMaxSeconds)
        }
        if development {
            if let timing = try reader.object("timing") {
                try timing.number("tick_seconds", &config.tickSeconds)
                var fold = Double(config.foldSeconds)
                try timing.number("fold_seconds", &fold)
                guard config.tickSeconds >= 0.5, fold >= config.tickSeconds else { throw ConfigError.bad("timing") }
                config.foldSeconds = Int64(fold)
                try timing.number("retry_seconds", &config.retrySeconds)
                guard config.retrySeconds >= 0 else { throw ConfigError.bad("timing.retry_seconds") }
            }
            if let dev = try reader.object("dev") {
                config.dev.forceMemoryState = try dev.string("force_memory_state")
                config.dev.forceDiskState = try dev.string("force_disk_state")
                if let state = config.dev.forceMemoryState, !["warn", "critical"].contains(state) {
                    throw ConfigError.bad("dev.force_memory_state")
                }
                if let state = config.dev.forceDiskState, !["low", "critical"].contains(state) {
                    throw ConfigError.bad("dev.force_disk_state")
                }
            }
        }
        return config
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

        func number(_ key: String, _ into: inout Double) throws {
            guard let value = value(key) else { return }
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue >= 0
            else { throw ConfigError.bad(name(key)) }
            into = number.doubleValue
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
        current = DaemonConfig()
        current.notify.t3Path = DaemonConfig.expandTilde(current.notify.t3Path, home: home)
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
            var fresh = DaemonConfig()
            fresh.notify.t3Path = DaemonConfig.expandTilde(fresh.notify.t3Path, home: home)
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
