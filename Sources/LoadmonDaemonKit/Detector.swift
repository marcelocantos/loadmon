// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Runs the rules and the incident state machine at each fold, keeps the history they need,
/// polls T3 for driver state, and hints Sentinel when an incident or the disk level changes.
/// Loadmon tells no one else: Sentinel decides who is told and what is done (section 11).
public final class Detector: @unchecked Sendable {
    public static let pollSeconds = 60.0
    public static let pollTimeout = 20.0
    public static let evidenceProcesses = 5

    public let configFile: ConfigFile
    public let development: Bool
    private let home: String
    private let ncpu: Int
    private let ramBytes: UInt64
    private let hints: SentinelEvents
    private let persist: ([Incident], [IncidentEvent]) -> Void
    private let lock = NSLock()
    private let pollQueue = DispatchQueue(label: "com.marcelocantos.loadmon.t3poll", qos: .utility)

    private var book: IncidentBook
    private var samples: [SysPoint] = []
    private var folds: [FoldPoint] = []
    private var levelSince: Double?
    private var system = SystemState()
    private var loaded = Set<String>()
    private var goneSince: [String: Double] = [:]
    private var threads: [String: (thread: T3Thread?, polledAt: Double, idleSince: Double?)] = [:]
    private var polling = Set<String>()
    private var tickSeconds: Double
    /// The disk level at the last evaluation; a change is a hint to Sentinel.
    private var diskLevel: SystemState.Disk?
    /// Called, outside the lock, when the disk level rises to `low` or `critical`: the daemon
    /// starts a fresh census then, so the facts behind the alert are current (🎯T11).
    private var diskWorse: (@Sendable (SystemState.Disk) -> Void)?

    public func onDiskWorse(_ call: @escaping @Sendable (SystemState.Disk) -> Void) {
        lock.lock()
        diskWorse = call
        lock.unlock()
    }

    // Profiles (section 24).
    public static let quietLogLimit = 100
    /// The longest a fold waits to resolve one working directory's project.
    public static let projectLookupSeconds = 0.5
    private let resolver: ProjectResolver
    private let measure: @Sendable (String) -> UInt64?
    private let persistRuns: ([ProjectRun]) -> Void
    /// Shared locations and spyder's devices (section 25), read at each fold.
    private let locationAlerts: @Sendable () -> [RetainedAlert]
    /// Walks run here, one at a time: a large project takes seconds.
    private let measureQueue = DispatchQueue(label: "com.marcelocantos.loadmon.measure", qos: .background)
    private var profiles: ProfileBook
    private var projectMembers: [String: [String]] = [:]
    /// Each workload's project when last seen live, kept for an hour: a workload whose processes
    /// all ended within one fold still has that fold's load counted toward its project's run.
    private var lastProject: [String: (project: String, seen: Double)] = [:]
    public static let lastProjectSeconds = 3600.0
    private var quietNow: [PairKey: (since: Double, quiet: Quiet)] = [:]
    private var quietLog: [(since: Double, quiet: Quiet)] = []

    public init(configFile: ConfigFile, development: Bool, home: String, ncpu: Int,
                ramBytes: UInt64, tickSeconds: Double, stored: (open: [Incident], lastResolved: [Incident], nextID: Int64),
                runs: [ProjectRun] = [], resolver: ProjectResolver? = nil,
                measure: @escaping @Sendable (String) -> UInt64? = { _ in nil },
                persistRuns: @escaping ([ProjectRun]) -> Void = { _ in },
                locationAlerts: @escaping @Sendable () -> [RetainedAlert] = { [] },
                persist: @escaping ([Incident], [IncidentEvent]) -> Void) {
        self.configFile = configFile
        self.development = development
        self.home = home
        self.ncpu = ncpu
        self.ramBytes = ramBytes
        self.tickSeconds = tickSeconds
        self.persist = persist
        hints = SentinelEvents(home: home)
        book = IncidentBook(open: stored.open, lastResolved: stored.lastResolved, nextID: stored.nextID)
        self.resolver = resolver ?? ProjectResolver(home: home)
        self.measure = measure
        self.persistRuns = persistRuns
        self.locationAlerts = locationAlerts
        profiles = ProfileBook(runs: runs, historyRuns: configFile.config.profiles.historyRuns)
    }

    /// Seeds the system history after a restart.
    public func seed(_ points: [SysPoint]) {
        lock.lock()
        samples = points
        lock.unlock()
    }

    public func record(_ sample: SysSample, diskMeasured: Bool = true) {
        let point = SysPoint(ts: Double(sample.ts), cpu: sample.cpu, mem: sample.mem, memPressure: sample.memPressure,
                             swapBytes: sample.swapBytes, diskFreeBytes: sample.diskFreeBytes, diskMeasured: diskMeasured)
        let keep = configFile.config.rules.longestWindow + 2 * Double(configFile.config.foldSeconds)
        lock.lock()
        samples.append(point)
        let horizon = point.ts - keep
        if let first = samples.first, first.ts < horizon {
            samples.removeFirst(samples.prefix { $0.ts < horizon }.count)
        }
        lock.unlock()
    }

    /// One fold: evaluate, step the incidents, hint Sentinel about what changed.
    /// `processes` gives a workload's heaviest processes over a window by a dimension.
    public func fold(now: Double, seconds: Double, batch: FoldBatch,
                     processes: (String, Dimension, Double) -> [EvidenceProcess]) {
        configFile.reload()
        let config = configFile.config
        let systemCPUNs = UInt64(max(0, batch.ruleMinutes.first { $0.rule == 0 }?.cpuMs ?? 0)) * 1_000_000
        let point = FoldPoint(ts: now, seconds: seconds, systemCPUNs: systemCPUNs, workloads: batch.detection)
        // Projects (section 24.1). Resolving reads the disk, so it happens before the lock.
        var projectOf: [String: String] = [:]
        if config.profiles.enabled {
            // Scope covers projects too: a test daemon must not walk the owner's repositories.
            for (key, cwds) in batch.cwds {
                if let project = resolver.project(of: cwds, within: Detector.projectLookupSeconds),
                   config.scope.includes(ProjectKey.key(project)) {
                    projectOf[key] = project
                }
            }
        }

        lock.lock()
        folds.append(point)
        let horizon = now - config.rules.longestWindow - 2 * seconds
        if let first = folds.first, first.ts < horizon { folds.removeFirst(folds.prefix { $0.ts < horizon }.count) }
        let live = Set(batch.liveKinds.keys)

        // Driver state (section 7.5).
        var drivers: [String: DriverState] = [:]
        for (key, kind) in batch.liveKinds {
            switch kind {
            case "t3":
                guard let entry = threads[key] else { drivers[key] = .unknown; continue }
                if let thread = entry.thread {
                    drivers[key] = thread.running ? .active : .idle(since: entry.idleSince ?? entry.polledAt)
                } else {
                    drivers[key] = .unknown
                }
            case "claude", "owner", "agent":
                if batch.agentLive.contains(key) {
                    goneSince.removeValue(forKey: key)
                    drivers[key] = .active
                } else {
                    let since = goneSince[key] ?? now
                    goneSince[key] = since
                    drivers[key] = .gone(since: since)
                }
            default:
                break
            }
        }
        goneSince = goneSince.filter { live.contains($0.key) }

        // Profiles: this fold's load by project, then each workload's view of its project.
        let pc = config.profiles
        var activity: [String: WorkloadFold] = [:]
        var members: [String: [String]] = [:]
        for (key, project) in projectOf.sorted(by: { $0.key < $1.key }) {
            members[project, default: []].append(key)
            guard let load = batch.detection[key] else { continue }
            var sum = activity[project] ?? WorkloadFold()
            sum.cpuNs &+= load.cpuNs
            sum.memBytes &+= load.memBytes
            sum.writtenBytes &+= load.writtenBytes
            sum.procs += load.procs
            activity[project] = sum
        }
        for (key, project) in projectOf { lastProject[key] = (project, now) }
        lastProject = lastProject.filter { now - $0.value.seen < Detector.lastProjectSeconds }
        for (key, load) in batch.detection where projectOf[key] == nil {
            guard let project = lastProject[key]?.project, pc.enabled else { continue }
            var sum = activity[project] ?? WorkloadFold()
            sum.cpuNs &+= load.cpuNs
            sum.memBytes &+= load.memBytes
            sum.writtenBytes &+= load.writtenBytes
            sum.procs += load.procs
            activity[project] = sum
        }
        projectMembers = members
        let profileStep = pc.enabled ? profiles.observe(now: now, seconds: seconds, activity: activity, config: pc,
                                                                 writeWindow: config.rules.diskWriterSeconds) : ProfileBook.Step()
        var views: [String: ProfileView] = [:]
        for (key, project) in projectOf {
            views[key] = ProfileView(project: project, members: members[project] ?? [key],
                                     envelope: profiles.envelope(project, config: pc),
                                     runSeconds: profiles.active[project].map { now - $0.started })
        }
        let locationAlerts = self.locationAlerts()
        let alerts = (pc.enabled ? profiles.alerts.values.sorted { $0.project < $1.project } : []) + locationAlerts

        let input = RuleInput(now: now, samples: samples, folds: folds, kinds: batch.liveKinds, drivers: drivers,
                              ncpu: ncpu, ramBytes: ramBytes, tickSeconds: tickSeconds, rules: config.rules,
                              scope: config.scope, dev: config.dev, levelSince: levelSince,
                              profiles: views, profileConfig: pc, alerts: alerts)
        var evaluation = Rules.evaluate(input)
        // A project incident stands while its alert does, and clears when the alert is gone.
        let alertKeys = Set(alerts.map(\.key))
        var projectKeys = alertKeys
        for incident in book.open.values where incident.rule == .diskRetained {
            guard let key = incident.workload else { continue }
            projectKeys.insert(key)
            if !alertKeys.contains(key) { evaluation.clears.insert(incident.pair) }
        }
        noteQuiet(evaluation.quiet, now: now)
        var toSentinel: [SentinelHint] = []
        var worse: SystemState.Disk?
        if let previous = diskLevel, previous != evaluation.system.disk {
            toSentinel.append(SentinelHint(kind: .diskLevel, id: evaluation.system.disk.rawValue))
            if evaluation.system.disk == .critical || (evaluation.system.disk == .low && previous == .ok) {
                worse = evaluation.system.disk
            }
        }
        diskLevel = evaluation.system.disk
        system = evaluation.system
        if evaluation.system.level == .ok {
            levelSince = nil
        } else if levelSince == nil {
            levelSince = now
        }
        loaded = evaluation.loaded
        var step = book.step(now: now, evaluation: evaluation, live: live.union(projectKeys), rules: config.rules)

        // Evidence: the heaviest processes, for incidents that opened or whose evidence was refreshed.
        for index in step.changed.indices where step.changed[index].isOpen {
            let incident = step.changed[index]
            guard let key = incident.workload else { continue }
            let rows = processes(key, incident.rule.dimension, incident.evidence.window)
            step.changed[index].processes = rows
            book.setProcesses(incident.id, rows)
        }
        let toPoll = pollCandidates(now: now)
        let worseCall = diskWorse
        lock.unlock()

        persist(step.changed, step.events)
        hints.send(SentinelHint.hints(for: step.events) + toSentinel, senPath: config.senPath)
        if let worse { worseCall?(worse) }
        if !profileStep.completed.isEmpty { persistRuns(profileStep.completed) }
        for project in profileStep.measure { startMeasure(project) }
        for key in toPoll { poll(key, config: config) }
    }

    // MARK: Profiles (section 24)

    /// Logs each pair the moment a profile starts keeping it quiet. Called under `lock`.
    private func noteQuiet(_ quiet: [Quiet], now: Double) {
        var next: [PairKey: (since: Double, quiet: Quiet)] = [:]
        for q in quiet {
            if let have = quietNow[q.pair] {
                next[q.pair] = (have.since, q)
                continue
            }
            next[q.pair] = (now, q)
            quietLog.append((now, q))
            fputs("loadmon: quiet \(q.rule.rawValue) on \(q.workload): project \(q.project) \(q.measure) "
                  + "\(q.value) within \(q.limit) over \(q.runs) runs\n", stderr)
        }
        if quietLog.count > Detector.quietLogLimit { quietLog.removeFirst(quietLog.count - Detector.quietLogLimit) }
        quietNow = next
    }

    /// Walks a project on `measureQueue` and hands the size to the book.
    private func startMeasure(_ project: String) {
        measureQueue.async { [weak self] in
            guard let self else { return }
            let started = Date().timeIntervalSince1970
            let bytes = self.measure(project)
            let took = Date().timeIntervalSince1970 - started
            fputs("loadmon: measured \(project): \(bytes.map { Format.bytes($0) } ?? "failed") in \(String(format: "%.1f", took)) s\n", stderr)
            let config = self.configFile.config.profiles
            self.lock.lock()
            let step = self.profiles.measured(project, bytes: bytes, startedAt: started, config: config)
            self.lock.unlock()
            if !step.completed.isEmpty { self.persistRuns(step.completed) }
            for next in step.measure { self.startMeasure(next) }
        }
    }

    public struct ProjectSnapshot: Sendable {
        public var project: String
        public var workloads: [String]
        public var envelope: Envelope?
        public var runs: [ProjectRun]
        public var active: RunState?
        public var settling: ProjectRun?
        public var size: ProfileBook.Measured?
        public var alert: RetainedAlert?
        public var writtenHourBytes: UInt64
    }

    public struct ProfilesSnapshot: Sendable {
        public var config: ProfileConfig
        public var projects: [ProjectSnapshot]
        /// Pairs a profile keeps quiet now, and since when.
        public var quiet: [(since: Double, quiet: Quiet)]
        /// The latest pairs to go quiet, oldest first.
        public var quietLog: [(since: Double, quiet: Quiet)]
    }

    public func profilesSnapshot() -> ProfilesSnapshot {
        let config = configFile.config.profiles
        lock.lock()
        defer { lock.unlock() }
        let names = Set(profiles.projects).union(projectMembers.keys).sorted()
        let projects = names.map { project in
            ProjectSnapshot(project: project, workloads: projectMembers[project] ?? [],
                            envelope: profiles.envelope(project, config: config),
                            runs: profiles.runs[project] ?? [], active: profiles.active[project],
                            settling: profiles.settling[project], size: profiles.sizes[project],
                            alert: profiles.alerts[project], writtenHourBytes: profiles.writtenHour(project))
        }
        return ProfilesSnapshot(config: config, projects: projects,
                                quiet: quietNow.values.sorted { ($0.since, $0.quiet.workload) < ($1.since, $1.quiet.workload) },
                                quietLog: quietLog)
    }

    /// The projects, runs and processes the location monitor needs (section 25). `batch` is the fold just done.
    public func locationContext(now: Double, batch: FoldBatch) -> LocationContext {
        lock.lock()
        defer { lock.unlock() }
        var context = LocationContext()
        for (project, run) in profiles.active { context.active[project] = run.started }
        for (project, list) in profiles.runs {
            for run in list { context.runs.append(RunSpan(project: project, started: run.started, ended: run.ended)) }
        }
        for (project, run) in profiles.active { context.runs.append(RunSpan(project: project, started: run.started, ended: now)) }
        context.projects = Set(profiles.projects).union(projectMembers.keys).sorted()
        for (project, keys) in projectMembers where context.active[project] != nil {
            context.processes[project] = keys.flatMap { batch.pids[$0] ?? [] }
        }
        return context
    }

    /// T3 workloads worth asking about: under load, or with an unresolved incident. At most once a minute.
    private func pollCandidates(now: Double) -> [String] {
        var keys = Set(loaded.filter { $0.hasPrefix("t3:") })
        for incident in book.open.values { if let key = incident.workload, key.hasPrefix("t3:") { keys.insert(key) } }
        var out: [String] = []
        for key in keys.sorted() where !polling.contains(key) {
            if let entry = threads[key], now - entry.polledAt < Detector.pollSeconds { continue }
            polling.insert(key)
            out.append(key)
        }
        let wanted = keys
        threads = threads.filter { wanted.contains($0.key) || polling.contains($0.key) }
        return out
    }

    private func poll(_ key: String, config: DaemonConfig) {
        let id = String(key.dropFirst("t3:".count))
        let argv = [config.t3Path, "thread", "show", "--json", id, "--messages", "0"]
        let home = self.home
        pollQueue.async { [weak self] in
            let result = CommandRunner.run(argv, stdin: nil, timeout: Detector.pollTimeout, home: home)
            let thread = result.status == 0 ? T3Thread.parse(result.stdout) : nil
            if thread == nil {
                // Without this the workload only ever shows as "unknown" and nobody learns why.
                let reason = result.timedOut ? "timed out after \(Int(Detector.pollTimeout)) s"
                    : result.status != 0 ? "exit \(result.status): \(TextSafety.clean(result.stderr, limit: 200))"
                    : "unreadable answer of \(result.stdout.utf8.count) bytes"
                FileHandle.standardError.write(Data("loadmon: t3 thread show \(id) failed: \(reason)\n".utf8))
            }
            let now = Date().timeIntervalSince1970
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.polling.remove(key)
            let previous = self.threads[key]
            var idleSince: Double?
            if let thread, !thread.running {
                idleSince = previous?.thread.map { $0.running ? now : (previous?.idleSince ?? now) } ?? now
            }
            self.threads[key] = (thread, now, idleSince)
        }
    }

    // MARK: Reads

    /// Section 9.1 from the samples so far, so it answers before the first fold.
    public var pressure: SystemState {
        let config = configFile.config
        lock.lock()
        defer { lock.unlock() }
        guard let last = samples.last else { return system }
        let input = RuleInput(now: last.ts, samples: samples, folds: [], kinds: [:], drivers: [:], ncpu: ncpu,
                              ramBytes: ramBytes, tickSeconds: tickSeconds, rules: config.rules, dev: config.dev)
        return Rules.systemState(input)
    }

    /// Hints to Sentinel that went through, and those dropped.
    public var hintCounts: (sent: Int, dropped: Int) { hints.counts }

    public var openCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return book.open.count
    }

    public func openIncidents() -> [Incident] {
        lock.lock()
        defer { lock.unlock() }
        return book.open.values.sorted { $0.id > $1.id }
    }

    public func live(_ id: Int64) -> Incident? {
        lock.lock()
        defer { lock.unlock() }
        return book.incident(id)
    }

    public func driver(_ key: String) -> (state: String, link: String?, title: String?)? {
        lock.lock()
        defer { lock.unlock() }
        if let entry = threads[key] {
            guard let thread = entry.thread else { return ("unknown", nil, nil) }
            return (thread.running ? "active" : "idle", thread.link, thread.title.isEmpty ? nil : thread.title)
        }
        if goneSince[key] != nil { return ("gone", nil, nil) }
        return nil
    }

    /// The repository a workload's processes worked in when last seen, for up to an hour.
    public func project(of key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        return lastProject[key]?.project
    }
}

public enum LoadmonPorts {
    public static let live = 18746
}
