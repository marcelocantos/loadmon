// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Per-project behaviour profiles. Section 24 of docs/design.md. Pure: the clock and the
/// size measurements are parameters; the daemon walks the disk and calls back.

public struct ProfileConfig: Equatable, Sendable {
    public var enabled = true
    /// A burst is within the envelope when it is at most this many times the project's peak.
    public var margin = 1.25
    /// Completed runs a project needs before its profile quiets anything.
    public var minRuns = 3
    /// The envelope is taken over this many of the latest runs.
    public var historyRuns = 20
    /// A fold is part of a run when the project uses this many cores, or writes this much a minute.
    public var runMinCores = 1.0
    public var runMinWrittenMiBPerMinute = 64.0
    /// A run ends after this long below both.
    public var runQuietSeconds = 600.0
    /// A run that leaves at least this much more on disk than before it, and more than the
    /// project's usual (`margin` times its peak), is flagged.
    public var retainedMinGiB = 5.0
    /// The project's size after each of its last `creepRuns` runs rose, by this much in all: flagged.
    public var creepRuns = 3
    public var creepMinGiB = 5.0
    /// Below this much free space on the main volume, profiles quiet nothing.
    public var floorGiB = 60.0
    /// A size measured this recently stands in for the size before a run.
    public var measureReuseSeconds = 900.0
    /// While a retained-space alert stands, the project is measured again this often.
    public var remeasureSeconds = 3600.0

    public init() {}

    public static let gib = 1024.0 * 1024 * 1024
    public static let mib = 1024.0 * 1024
}

/// One heavy run of a project: from the first busy fold to the last one before a quiet spell.
public struct ProjectRun: Equatable, Sendable {
    public enum Source: String, Sendable { case seed, live }

    public var project: String
    public var source: Source
    public var started: Double
    public var ended: Double
    public var writtenBytes: UInt64
    /// The most the project wrote in any window of the run as long as `disk_writer`'s
    /// (60 minutes unless configured otherwise), so the rule compares like with like.
    public var peakWrittenHourBytes: UInt64
    public var peakCores: Double
    public var peakMemBytes: UInt64
    /// The project's size on disk before the run and after its quiet spell. Seed runs have neither.
    public var sizeBefore: UInt64?
    public var sizeAfter: UInt64?

    public init(project: String, source: Source, started: Double, ended: Double, writtenBytes: UInt64,
                peakWrittenHourBytes: UInt64, peakCores: Double, peakMemBytes: UInt64,
                sizeBefore: UInt64? = nil, sizeAfter: UInt64? = nil) {
        self.project = project
        self.source = source
        self.started = started
        self.ended = ended
        self.writtenBytes = writtenBytes
        self.peakWrittenHourBytes = peakWrittenHourBytes
        self.peakCores = peakCores
        self.peakMemBytes = peakMemBytes
        self.sizeBefore = sizeBefore
        self.sizeAfter = sizeAfter
    }

    public var seconds: Double { ended - started }

    /// Bytes the run left on disk; negative when the project shrank.
    public var retained: Int64? {
        guard let before = sizeBefore, let after = sizeAfter else { return nil }
        return Int64(clamping: after) - Int64(clamping: before)
    }
}

/// What a project's runs usually do: the peaks over its latest runs.
public struct Envelope: Equatable, Sendable {
    public var runs: Int
    public var peakWrittenHourBytes: UInt64
    public var peakCores: Double
    public var peakMemBytes: UInt64
    public var longestSeconds: Double
    /// Runs with a size before and after.
    public var measuredRuns: Int
    /// The most any measured run left behind (0 when none grew).
    public var peakRetainedBytes: Int64

    public init(_ runs: [ProjectRun]) {
        self.runs = runs.count
        peakWrittenHourBytes = runs.map(\.peakWrittenHourBytes).max() ?? 0
        peakCores = runs.map(\.peakCores).max() ?? 0
        peakMemBytes = runs.map(\.peakMemBytes).max() ?? 0
        longestSeconds = runs.map(\.seconds).max() ?? 0
        let retained = runs.compactMap(\.retained)
        measuredRuns = retained.count
        peakRetainedBytes = max(0, retained.max() ?? 0)
    }
}

/// A project's run in progress.
public struct RunState: Equatable, Sendable {
    public var started: Double
    public var lastActive: Double
    public var writtenBytes: UInt64 = 0
    public var peakWrittenHourBytes: UInt64 = 0
    public var peakCores = 0.0
    public var peakMemBytes: UInt64 = 0
    public var sizeBefore: UInt64?
}

/// Space a project kept after its runs. It stands until a measurement shows the space gone.
public struct RetainedAlert: Equatable, Sendable, Codable {
    public enum Kind: String, Sendable, Codable {
        /// One run kept more than the project's usual.
        case run
        /// Several runs in a row each kept some, adding up.
        case creep
        /// A shared location outside any project grew (section 25.3).
        case location
        /// Simulators, emulators or runtimes spyder reports nothing owns or uses (section 25.4).
        case spyder
    }

    /// The project, or empty for a location alert.
    public var project: String
    public var kind: Kind
    public var since: Double
    /// The size before the run (or before the first run of the creep, or the location's low point).
    public var baselineBytes: UInt64
    public var sizeBytes: UInt64
    public var retainedBytes: Int64
    /// The threshold it passed.
    public var limitBytes: UInt64
    public var runs: Int
    public var finding: String
    /// The incident's workload key: `project:<path>`, or `location:<name>`.
    public var key: String

    public init(project: String, kind: Kind, since: Double, baselineBytes: UInt64, sizeBytes: UInt64,
                retainedBytes: Int64, limitBytes: UInt64, runs: Int, finding: String, key: String? = nil) {
        self.project = project
        self.kind = kind
        self.since = since
        self.baselineBytes = baselineBytes
        self.sizeBytes = sizeBytes
        self.retainedBytes = retainedBytes
        self.limitBytes = limitBytes
        self.runs = runs
        self.finding = finding
        self.key = key ?? ProjectKey.key(project)
    }
}

public enum ProjectKey {
    public static let prefix = "project:"

    public static func key(_ project: String) -> String { prefix + project }

    /// The last path component, for messages.
    public static func name(_ project: String) -> String {
        let name = (project as NSString).lastPathComponent
        return name.isEmpty ? project : name
    }
}

/// Completed runs, runs in progress, the latest size of each project, and standing alerts.
public struct ProfileBook: Sendable {
    public struct Measured: Equatable, Sendable {
        public var bytes: UInt64
        /// When the walk started.
        public var at: Double
    }

    public struct Step: Equatable, Sendable {
        /// Projects to measure now.
        public var measure: [String] = []
        /// Runs that completed, to store.
        public var completed: [ProjectRun] = []
    }

    struct Slice: Equatable, Sendable {
        var ts: Double
        var written: UInt64
    }

    public private(set) var runs: [String: [ProjectRun]] = [:]
    public private(set) var active: [String: RunState] = [:]
    /// Ended runs waiting for the size after them.
    private var settlingRuns: [String: [ProjectRun]] = [:]
    public var settling: [String: ProjectRun] { settlingRuns.compactMapValues(\.first) }
    public private(set) var sizes: [String: Measured] = [:]
    public private(set) var alerts: [String: RetainedAlert] = [:]
    private var recent: [String: [Slice]] = [:]
    private var measuring = Set<String>()
    private let historyRuns: Int

    public static let hourSeconds = 3600.0

    /// `runs`: stored runs, oldest first. The newest measured size of each project stands as its latest size.
    public init(runs stored: [ProjectRun] = [], historyRuns: Int = ProfileConfig().historyRuns) {
        self.historyRuns = max(1, historyRuns)
        for run in stored.sorted(by: { $0.ended < $1.ended }) {
            runs[run.project, default: []].append(run)
            if let after = run.sizeAfter { sizes[run.project] = Measured(bytes: after, at: run.ended) }
        }
        for (project, list) in runs { runs[project] = Array(list.suffix(self.historyRuns)) }
    }

    /// The envelope over the latest runs, or nil when the project has none.
    public func envelope(_ project: String, config: ProfileConfig) -> Envelope? {
        guard let list = runs[project], !list.isEmpty else { return nil }
        return Envelope(Array(list.suffix(config.historyRuns)))
    }

    /// The written bytes of the last write window.
    public func writtenHour(_ project: String) -> UInt64 {
        (recent[project] ?? []).reduce(0) { $0 &+ $1.written }
    }

    /// Every project the book knows anything about.
    public var projects: [String] {
        Set(runs.keys).union(active.keys).union(settlingRuns.keys).union(alerts.keys).union(sizes.keys).sorted()
    }

    /// One fold. `activity` is each project's load in the fold, summed over its workloads.
    /// `writeWindow` is `disk_writer`'s window. With `measure` false (seeding), a run completes
    /// when it ends, with no sizes.
    public mutating func observe(now: Double, seconds: Double, activity: [String: WorkloadFold],
                                 config: ProfileConfig, writeWindow: Double = ProfileBook.hourSeconds,
                                 source: ProjectRun.Source = .live, measure: Bool = true) -> Step {
        var step = Step()
        let minWritten = config.runMinWrittenMiBPerMinute * ProfileConfig.mib * seconds / 60
        for project in Set(activity.keys).union(active.keys).union(recent.keys).sorted() {
            let load = activity[project] ?? WorkloadFold()
            let cores = Double(load.cpuNs) / 1e9 / max(1, seconds)
            var slices = recent[project] ?? []
            if load.writtenBytes > 0 { slices.append(Slice(ts: now, written: load.writtenBytes)) }
            slices.removeAll { now - $0.ts >= writeWindow }
            recent[project] = slices.isEmpty ? nil : slices
            let busy = cores >= config.runMinCores || Double(load.writtenBytes) >= minWritten

            if var run = active[project] {
                // Only the run's own writes count toward its peak hour.
                let hour = slices.filter { $0.ts > run.started }.reduce(0) { $0 &+ $1.written }
                run.writtenBytes &+= load.writtenBytes
                run.peakWrittenHourBytes = max(run.peakWrittenHourBytes, hour)
                run.peakCores = max(run.peakCores, cores)
                run.peakMemBytes = max(run.peakMemBytes, load.memBytes)
                if busy { run.lastActive = now }
                guard now - run.lastActive >= config.runQuietSeconds else {
                    active[project] = run
                    continue
                }
                active.removeValue(forKey: project)
                let ended = ProjectRun(project: project, source: source, started: run.started, ended: run.lastActive,
                                       writtenBytes: run.writtenBytes, peakWrittenHourBytes: run.peakWrittenHourBytes,
                                       peakCores: run.peakCores, peakMemBytes: run.peakMemBytes,
                                       sizeBefore: run.sizeBefore)
                if measure {
                    settlingRuns[project, default: []].append(ended)
                    request(project, &step)
                } else {
                    step.completed.append(complete(ended, now: now, config: config))
                }
            } else if busy {
                var run = RunState(started: now - seconds, lastActive: now)
                run.writtenBytes = load.writtenBytes
                run.peakWrittenHourBytes = load.writtenBytes
                run.peakCores = cores
                run.peakMemBytes = load.memBytes
                if measure {
                    if let size = sizes[project], now - size.at <= config.measureReuseSeconds, settlingRuns[project] == nil {
                        run.sizeBefore = size.bytes
                    } else {
                        request(project, &step)
                    }
                }
                active[project] = run
            }
        }
        if measure {
            for project in alerts.keys.sorted() where active[project] == nil && settlingRuns[project] == nil {
                if now - (sizes[project]?.at ?? -Double.infinity) >= config.remeasureSeconds { request(project, &step) }
            }
        }
        return step
    }

    /// A walk finished. `bytes` is nil when it failed; `startedAt` is when it began.
    public mutating func measured(_ project: String, bytes: UInt64?, startedAt: Double, config: ProfileConfig) -> Step {
        var step = Step()
        measuring.remove(project)
        if let bytes { sizes[project] = Measured(bytes: bytes, at: startedAt) }
        var pending = settlingRuns.removeValue(forKey: project) ?? []
        while var run = pending.first, startedAt >= run.ended {
            pending.removeFirst()
            let nextStarted = pending.first?.started ?? active[project]?.started
            // A walk that began after the next run started cannot measure this run's aftermath.
            if nextStarted.map({ startedAt < $0 }) ?? true {
                run.sizeAfter = bytes
            }
            step.completed.append(complete(run, now: startedAt, config: config))
        }
        if let first = pending.first {
            if pending[0].sizeBefore == nil, startedAt >= first.started - config.measureReuseSeconds {
                pending[0].sizeBefore = bytes
            }
            settlingRuns[project] = pending
            request(project, &step)
        } else if var run = active[project], run.sizeBefore == nil,
                  startedAt >= run.started - config.measureReuseSeconds {
            run.sizeBefore = bytes
            active[project] = run
        }
        if let bytes, let alert = alerts[project], active[project] == nil, pending.isEmpty {
            if bytes <= alert.baselineBytes &+ alert.limitBytes / 2 {
                alerts.removeValue(forKey: project)
            } else {
                var updated = alert
                updated.sizeBytes = bytes
                alerts[project] = updated
            }
        }
        return step
    }

    private mutating func request(_ project: String, _ step: inout Step) {
        if measuring.insert(project).inserted { step.measure.append(project) }
    }

    /// Files a finished run and judges what it kept.
    private mutating func complete(_ run: ProjectRun, now: Double, config: ProfileConfig) -> ProjectRun {
        let prior = Array((runs[run.project] ?? []).suffix(config.historyRuns))
        var list = runs[run.project] ?? []
        list.append(run)
        runs[run.project] = Array(list.suffix(max(historyRuns, config.historyRuns)))
        judge(run, prior: prior, now: now, config: config)
        return run
    }

    private mutating func judge(_ run: ProjectRun, prior: [ProjectRun], now: Double, config: ProfileConfig) {
        guard let retained = run.retained, let before = run.sizeBefore, let after = run.sizeAfter else { return }
        let name = ProjectKey.name(run.project)
        let measuredPrior = prior.filter { $0.retained != nil }
        let usual = measuredPrior.count >= config.minRuns ? max(0, measuredPrior.compactMap(\.retained).max() ?? 0) : 0
        let floor = UInt64(config.retainedMinGiB * ProfileConfig.gib)
        let limit = max(floor, UInt64(config.margin * Double(usual)))
        if retained > 0, UInt64(retained) >= limit {
            var text = "Project \(name) kept \(Format.bytes(UInt64(retained))) more on disk after its run ended "
                + "(\(Format.bytes(before)) before, \(Format.bytes(after)) after; the run wrote \(Format.bytes(run.writtenBytes)))."
            if measuredPrior.count >= config.minRuns {
                text += " Its runs usually keep at most \(Format.bytes(UInt64(usual)))."
            }
            text += " Space that stays after a run is what fills the disk."
            alerts[run.project] = RetainedAlert(project: run.project, kind: .run, since: alerts[run.project]?.since ?? now,
                                                baselineBytes: before, sizeBytes: after, retainedBytes: retained,
                                                limitBytes: limit, runs: 1, finding: text)
            return
        }
        // Creep: the size after each run is higher than after the one before, and the project
        // has grown by `creepMinGiB` since before the first of them. A project that returns
        // to the same size between runs (an output that is replaced) is not creeping.
        let streak = Array((measuredPrior + [run]).suffix(config.creepRuns))
        let afters = streak.compactMap(\.sizeAfter)
        let creepLimit = UInt64(config.creepMinGiB * ProfileConfig.gib)
        guard streak.count == config.creepRuns, afters.count == streak.count,
              zip(afters, afters.dropFirst()).allSatisfy({ $0 < $1 }), let first = streak.first?.sizeBefore,
              after > first else { return }
        let total = Int64(after - first)
        guard UInt64(total) >= creepLimit else { return }
        let text = "Project \(name) grew after each of its last \(streak.count) runs, by \(Format.bytes(UInt64(total))) in all "
            + "(\(Format.bytes(first)) to \(Format.bytes(after))). Space that stays after a run is what fills the disk."
        alerts[run.project] = RetainedAlert(project: run.project, kind: .creep, since: alerts[run.project]?.since ?? now,
                                            baselineBytes: first, sizeBytes: after, retainedBytes: total,
                                            limitBytes: creepLimit, runs: streak.count, finding: text)
    }
}

/// The first profiles, from stored minute rows (section 24.6). Pure, so the same rows give the same runs.
public enum ProfileSeed {
    public struct Minute: Equatable, Sendable {
        /// Start of the minute.
        public var ts: Double
        public var workload: String
        public var fold: WorkloadFold

        public init(ts: Double, workload: String, fold: WorkloadFold) {
            self.ts = ts
            self.workload = workload
            self.fold = fold
        }
    }

    public static let minuteSeconds = 60.0

    /// Replays the minutes before `until` through a fresh book. Runs still going at `until` are dropped.
    public static func runs(_ minutes: [Minute], projectOf: [String: String], until: Double,
                            config: ProfileConfig, writeWindow: Double = ProfileBook.hourSeconds) -> [ProjectRun] {
        var byMinute: [Double: [String: WorkloadFold]] = [:]
        for minute in minutes where minute.ts < until {
            guard let project = projectOf[minute.workload] else { continue }
            var fold = byMinute[minute.ts]?[project] ?? WorkloadFold()
            fold.cpuNs &+= minute.fold.cpuNs
            fold.memBytes &+= minute.fold.memBytes
            fold.writtenBytes &+= minute.fold.writtenBytes
            fold.procs += minute.fold.procs
            byMinute[minute.ts, default: [:]][project] = fold
        }
        guard let first = byMinute.keys.min() else { return [] }
        var book = ProfileBook(historyRuns: Int.max)
        var out: [ProjectRun] = []
        var ts = first
        // Past the last row, quiet minutes still end the runs that were going.
        let last = min(until, (byMinute.keys.max() ?? first) + config.runQuietSeconds + 2 * minuteSeconds)
        while ts < last {
            let step = book.observe(now: ts + minuteSeconds, seconds: minuteSeconds, activity: byMinute[ts] ?? [:],
                                    config: config, writeWindow: writeWindow, source: .seed, measure: false)
            out += step.completed
            ts += minuteSeconds
        }
        return out
    }
}
