// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Runs the rules and the incident state machine at each fold, keeps the history they need,
/// reads T3's driver state, and hints Sentinel when an incident or the disk level changes.
/// Loadmon tells no one else: Sentinel decides who is told and what is done (section 11).
public final class Detector: @unchecked Sendable {
    public static let pollSeconds = 60.0
    public static let evidenceProcesses = 5
    /// A fold this many intervals after the previous one is a sleep or a stall, not a sample.
    static let foldGapFactor = 3.0
    /// After a gap, clears wait until this much fresh time has been sampled.
    static let clearSettleSeconds = 60.0

    public let configFile: ConfigFile
    public let development: Bool
    let home: String
    private let ncpu: Int
    private let ramBytes: UInt64
    let hints: SentinelEvents
    private let persist: ([Incident], [IncidentEvent], Timing, FoldPoint?) -> Void

    /// Durations and their common origin travel with the incident transaction.
    public struct Timing: Codable, Sendable {
        let book: IncidentBook.Progress
        let covered: Double
        let levelSince: Double?
        let idle: [String: Double]
        let gone: [String: Double]
        let tickSettle: Double
        let foldSettle: Double
        let oldestFold: Double?
        let resumed: Bool
    }

    private var timing: Timing {
        Timing(book: book.progress, covered: coveredNow, levelSince: levelSince,
               idle: idleCovered, gone: goneCovered, tickSettle: tickSettleRemaining,
               foldSettle: settleRemaining, oldestFold: folds.first?.ts, resumed: resumed)
    }

    /// The release stored no driver ages, settle, pending pressure or workload
    /// folds. These start with the first observation, as on a release restart.
    func importReleaseTiming(at now: Double) -> Timing? {
        book.importReleaseDates(at: now, rules: configFile.config.rules) ? timing : nil
    }

    func restoreTiming(_ timing: Timing) {
        book.restore(timing.book)
        coveredNow = timing.covered
        levelSince = timing.levelSince
        idleCovered = timing.idle
        goneCovered = timing.gone
        tickSettleRemaining = timing.tickSettle
        settleRemaining = timing.foldSettle
        resumed = timing.resumed
    }

    func restoreFolds(_ history: [FoldPoint]) {
        folds = history.filter { $0.ts <= coveredNow }
    }

    private let lock = NSLock()
    /// Driver state for `t3` workloads, from T3's own state database (🎯T31).
    private let t3: T3Store
    private let pollQueue = DispatchQueue(label: "com.marcelocantos.loadmon.t3poll", qos: .utility)

    private var book: IncidentBook
    /// The sampler's own lock (item 2.3 of the 18 Dec 2026 feedback). `record` runs on the 5 s
    /// sampler and takes only this, never `lock`: a fold holds `lock` while it evaluates every
    /// rule and reads the disk tree for the growing directories, which took minutes under load,
    /// and the sampler stood behind it. The rule: nothing the sampler calls waits on a fold.
    private let sampleLock = NSLock()
    private var _labelOffset = 0.0
    private var _samples: [SysPoint] = []
    private var _unfoldedSeconds: Double = 0
    private var _diskReadAt: Double?
    private var alarm = DiskAlarm()
    private var _diskCapacity: UInt64 = 0
    private var labelOffset: Double {
        get { sampleLock.lock(); defer { sampleLock.unlock() }; return _labelOffset }
    }
    private var samples: [SysPoint] {
        get { sampleLock.lock(); defer { sampleLock.unlock() }; return _samples }
        set { sampleLock.lock(); defer { sampleLock.unlock() }; _samples = newValue }
    }
    private var unfoldedSeconds: Double {
        get { sampleLock.lock(); defer { sampleLock.unlock() }; return _unfoldedSeconds }
        set { sampleLock.lock(); defer { sampleLock.unlock() }; _unfoldedSeconds = newValue }
    }
    private var diskReadAt: Double? {
        get { sampleLock.lock(); defer { sampleLock.unlock() }; return _diskReadAt }
        set { sampleLock.lock(); defer { sampleLock.unlock() }; _diskReadAt = newValue }
    }
    private var diskCapacity: UInt64 {
        get { sampleLock.lock(); defer { sampleLock.unlock() }; return _diskCapacity }
    }

    /// Holds the detector's lock for the length of `body`, as a fold that evaluates every rule
    /// does. Tests use it to show the sampler does not wait.
    func holdLockForTesting(seconds: Double, _ body: () -> Void) {
        lock.lock()
        defer { lock.unlock() }
        body()
    }

    /// The volume's capacity, from the sampler's reading: the floors scale to it.
    public func setDiskCapacity(_ bytes: UInt64) {
        sampleLock.lock()
        _diskCapacity = bytes
        sampleLock.unlock()
    }
    private var folds: [FoldPoint] = []
    private var resumed = false
    private var levelSince: Double?
    private var system = SystemState()
    private var loaded = Set<String>()
    private var goneSince: [String: Double] = [:]
    private var threads: [String: (thread: T3Thread?, polledAt: Double, idleSince: Double?)] = [:]
    private var polling = Set<String>()
    private var tickSeconds: Double
    /// Sampled seconds still required after a gap before a clear may start or resolve.
    private var settleRemaining: Double = 0
    private var tickSettleRemaining: Double = 0
    /// Sampled time. Idle, cooldown and unattributed duration use this, not the wall clock.
    private var coveredNow: Double = 0
    // Awake time already sampled in the still-open minute. A late reading can
    // finish a driver or disk history window before that minute closes.
    /// When a driver became idle or gone, on `coveredNow`.
    private var idleCovered: [String: Double] = [:]
    private var goneCovered: [String: Double] = [:]
    private var memoryExplainsPressure = false
    /// Arguments already read for the open offender. A failed read is tried once more.
    private var offenderArguments: (pid: Int32, value: ProcessArguments, reads: Int)?
    /// `KERN_PROCARGS2` for the one pid the memory rule names. Tests replace it.
    public var readOffenderArguments: @Sendable (Int32) -> ProcessArguments? = { KernelProbe.argumentList(pid: $0) }
    /// Per-process footprint history for `mem_runaway`, keyed by process id.
    private var runawayHistory: [String: [FootprintPoint]] = [:]
    /// Sampled seconds each process id has stayed at or above the hold line.
    private var runawayHeld: [String: Double] = [:]
    /// Per-name baseline in bytes, seeded from stored hourly history.
    private var runawayBaselines: [String: UInt64] = [:]
    /// Long-lived instance typicals, so a name's baseline can exclude the
    /// instance being judged and any instance that already ran away.
    private var runawayTypicals: [RunawayInstanceTypical] = []
    /// The same typicals, keyed by process name, so a sample does not scan
    /// every instance of every name.
    private var runawayTypicalsByName: [String: [RunawayInstanceTypical]] = [:]
    /// Process ids that have already opened a `mem_runaway` incident.
    private var runawayLeaked: Set<String> = []
    /// Never-seen process ids: footprint frozen once the process has been alive an hour.
    private var runawayFrozen: [String: UInt64] = [:]
    /// When each process id was first seen, for the never-seen freeze.
    private var runawayBorn: [String: Double] = [:]
    /// Running minimum of the current hour, keyed by process id.
    private var runawayHourMin: [String: FootprintPoint] = [:]
    /// Workload that last owned each process id, so a missed sample can keep a hold.
    private var runawayOwner: [String: String] = [:]
    /// When each process id was last present in a sample.
    private var runawaySeen: [String: Double] = [:]
    /// One footprint an hour per process, kept for `baseline_seconds`, so a
    /// never-seen name can form a typical without storing a day of 5 s samples.
    private var runawayHourly: [String: [FootprintPoint]] = [:]
    /// The disk level at the last evaluation; a change is a hint to Sentinel.
    private var diskLevel: SystemState.Disk?
    /// How long the forecast alone (floors and projections) has read `ok`, in watched time, if
    /// it does. A level that clears is held until this reaches `diskClearSeconds` (🎯T76), which
    /// `rules.disk.downgrade_after_seconds` sets (🎯T94).
    private var diskClear: DiskClear?
    /// How long a burst has looked critical, and why the held level was raised (🎯T94).
    private var burstSustain: DiskClear?
    private var diskBasis: SystemState.DiskBasis?
    private var diskLower: DiskClear?
    /// When the disk probe last answered. The samples forget a reading after two hours; the
    /// probe's age must not.
    /// Called, outside the lock, when the disk level rises to `low` or `critical`: the daemon
    /// starts a fresh census then, so the facts behind the alert are current (🎯T11).
    private var diskWorse: (@Sendable (SystemState.Disk) -> Void)?

    public func onDiskWorse(_ call: @escaping @Sendable (SystemState.Disk) -> Void) {
        lock.lock()
        diskWorse = call
        lock.unlock()
    }

    /// The disk tree's growth, read when a `disk_writer` finding needs its directories (16.5).
    private var growth: (@Sendable (Double) -> GrowthSnapshot?)?

    public func onGrowth(_ call: @escaping @Sendable (Double) -> GrowthSnapshot?) {
        lock.lock()
        growth = call
        lock.unlock()
    }

    /// Called under `lock`.
    func growthSnapshot(_ now: Double) -> GrowthSnapshot? { growth?(now) }

    /// Each workload's writes over the folds of the last `window` seconds, for a reader outside the lock.
    public func written(over window: Double, now: Double) -> [String: UInt64] {
        lock.lock()
        defer { lock.unlock() }
        return writtenOver(window, now: now)
    }

    /// Each workload's writes over the folds of the last `window` seconds. Called under `lock`.
    func writtenOver(_ window: Double, now: Double) -> [String: UInt64] {
        var out: [String: UInt64] = [:]
        for fold in folds where fold.ts - fold.seconds >= coveredNow - window - 0.5 {
            for (key, load) in fold.workloads {
                guard let bytes = load.value?.writtenBytes else { continue }
                out[key, default: 0] &+= bytes
            }
        }
        return out
    }

    // Profiles (section 24).
    public static let quietLogLimit = 100
    /// The longest a fold waits to resolve one working directory's project.
    public static let projectLookupSeconds = 0.5
    let resolver: ProjectResolver
    private let measure: @Sendable (String) -> UInt64?
    private let persistRuns: ([ProjectRun]) -> Void
    /// Shared locations and spyder's devices (section 25), read at each fold.
    private let locationAlerts: @Sendable () -> [RetainedAlert]
    /// Walks run here, one at a time: a large project takes seconds.
    private let measureQueue: DispatchQueue
    private var profiles: ProfileBook
    /// The one project walker. The book says which sizes are owed; the walker only remembers
    /// what it is walking and what it will walk next, so a fold does not queue a walk twice.
    private enum Walker { case idle, walking(String, then: [String]) }
    private var walker = Walker.idle
    /// Last time each project's measure line was written, so a walk that cannot
    /// settle does not fill the log.
    private var measureLoggedAt: [String: Double] = [:]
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
                // Utility, as the census: at a load average in the hundreds a background-QoS walk got
                // no CPU for minutes, so a run stayed settling with its size owed (🎯T2.11).
                measureQueue: DispatchQueue = DispatchQueue(label: "com.marcelocantos.loadmon.measure", qos: .utility),
                persistRuns: @escaping ([ProjectRun]) -> Void = { _ in },
                locationAlerts: @escaping @Sendable () -> [RetainedAlert] = { [] },
                t3: T3Store? = nil,
                persistTimed: (([Incident], [IncidentEvent], Timing, FoldPoint?) -> Void)? = nil,
                persist: @escaping ([Incident], [IncidentEvent]) -> Void = { _, _ in }) {
        self.t3 = t3 ?? T3Store(directory: configFile.config.t3State)
        self.configFile = configFile
        self.development = development
        self.home = home
        self.ncpu = ncpu
        self.ramBytes = ramBytes
        self.tickSeconds = tickSeconds
        self.persist = persistTimed ?? { rows, events, _, _ in persist(rows, events) }
        hints = SentinelEvents(home: home)
        book = IncidentBook(open: stored.open, lastResolved: stored.lastResolved, nextID: stored.nextID)
        for incident in stored.open + stored.lastResolved where incident.rule == .memRunaway {
            for process in incident.processes where !process.id.isEmpty {
                runawayLeaked.insert(process.id)
            }
        }
        self.resolver = resolver ?? ProjectResolver(home: home)
        self.measure = measure
        self.measureQueue = measureQueue
        self.persistRuns = persistRuns
        self.locationAlerts = locationAlerts
        profiles = ProfileBook(runs: runs, historyRuns: configFile.config.profiles.historyRuns)
    }

    /// Seed per-name baselines from stored hourly footprints. Called at start and
    /// whenever the daemon refreshes the lookback. `hourly` maps a name to each
    /// long-lived instance's typical footprint, in MiB.
    public func seedRunawayBaselines(_ hourly: [String: [Int]]) {
        lock.lock()
        defer { lock.unlock() }
        var next = runawayBaselines
        for (name, values) in hourly {
            if let baseline = MemRunaway.baseline(of: values) { next[name] = baseline }
        }
        runawayBaselines = next
    }

    /// Seed instance typicals so a baseline can leave out the process being judged.
    public func seedRunawayTypicals(_ rows: [RunawayInstanceTypical], leaked: Set<String> = []) {
        lock.lock()
        defer { lock.unlock() }
        runawayTypicals = rows
        var indexed: [String: [RunawayInstanceTypical]] = [:]
        for row in rows { indexed[row.name, default: []].append(row) }
        runawayTypicalsByName = indexed
        runawayLeaked.formUnion(leaked)
        var byName: [String: [Int]] = [:]
        for row in rows where !runawayLeaked.contains(row.id) {
            byName[row.name, default: []].append(row.typicalMiB)
        }
        var next = runawayBaselines
        for (name, values) in byName {
            if let baseline = MemRunaway.baseline(of: values) { next[name] = baseline }
        }
        runawayBaselines = next
    }

    /// How many process ids the runaway rule is still holding history for.
    func runawayTrackedProcesses() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return Set(runawayHistory.keys)
            .union(runawayHourly.keys)
            .union(runawayHeld.keys)
            .union(runawaySeen.keys)
            .count
    }

    public func seedRunawayLeaked(_ ids: Set<String>) {
        lock.lock()
        defer { lock.unlock() }
        runawayLeaked.formUnion(ids)
    }

    /// Seed hourly minimum footprints so a long window survives a restart.
    public func seedRunawayHourly(_ hourly: [String: [FootprintPoint]]) {
        lock.lock()
        defer { lock.unlock() }
        for (id, series) in hourly where !series.isEmpty {
            let sorted = series.sorted { $0.ts < $1.ts }
            runawayHourly[id] = sorted
            if let last = sorted.last {
                runawayHourMin[id] = last
                if runawaySeen[id] == nil { runawaySeen[id] = last.ts }
            }
            if runawayBorn[id] == nil, let first = sorted.first { runawayBorn[id] = first.ts }
        }
    }

    /// Seed per-process footprint history from stored minute rows, so a restart
    /// does not forget an hour of rise or close a leak that is still above baseline.
    public func seedRunawayHistory(_ history: [String: [FootprintPoint]], held: [String: Double] = [:]) {
        lock.lock()
        defer { lock.unlock() }
        for (id, series) in history where !series.isEmpty {
            let sorted = series.sorted { $0.ts < $1.ts }
            runawayHistory[id] = sorted
            if let first = sorted.first { runawayBorn[id] = first.ts }
            if let last = sorted.last { runawaySeen[id] = last.ts }
        }
        for (id, seconds) in held { runawayHeld[id] = seconds }
    }

    /// Seeds the system history after a restart: the samples 0.14.0 seeded, which the daemon
    /// chooses. The level the folds hold, and its hold, are worked out again from them, a
    /// verdict at each fold they cover, so a restart does not repeat a hint or ask for another
    /// census (🎯T76). That level is the folds' own; readers get `pressure(at:)`.
    public func seed(_ points: [SysPoint], lastRead: Double? = nil) {
        let config = configFile.config
        lock.lock()
        defer { lock.unlock() }
        samples = points
        diskReadAt = lastRead ?? points.last { $0.diskMeasured }?.ts
        // The alarm's tier is worked out again from the history, so a restart in the middle of a
        // fall does not repeat the hints already sent.
        sampleLock.lock()
        alarm = DiskAlarm()
        for point in points where point.diskMeasured {
            _ = alarm.advance(free: Double(point.diskFreeBytes), floorGiB: config.rules.diskAlarmFreeGiB)
        }
        sampleLock.unlock()
        // Only folds that fell while the sampler was running: one closed for a moment nobody
        // was watching changes nothing.
        let fold = Double(config.foldSeconds)
        let gap = config.rules.diskGapSeconds
        var previous: Double?
        for sample in samples {
            defer { previous = sample.ts }
            guard let previous else { continue }
            var minute = (previous / fold).rounded(.down) * fold + fold
            while minute <= sample.ts {
                if minute - previous <= gap || minute == sample.ts { foldDisk(at: minute, rules: config.rules, dev: config.dev) }
                minute += fold
            }
        }
    }

    /// One fold's disk verdict from the history alone. Call with `lock` held.
    private func foldDisk(at minute: Double, rules: RuleConfig, dev: DevConfig) {
        var input = RuleInput(now: minute, samples: samples, folds: [], kinds: [:], drivers: [:],
                              ncpu: ncpu, ramBytes: ramBytes, tickSeconds: tickSeconds,
                              rules: rules, dev: dev,
                              previousDisk: diskLevel, diskClear: diskClear, diskReadAt: diskReadAt,
                              burstSustain: burstSustain, previousBasis: diskBasis)
        input.diskLower = diskLower
        input.diskCapacity = diskCapacity
        let state = Rules.systemState(input)
        guard state.diskWatched else { return }
        diskLevel = state.disk
        diskClear = state.diskClear
        burstSustain = state.burstSustain
        diskBasis = state.diskBasis
        diskLower = state.diskLower
    }

    /// The history is what 0.14.0 kept, by the clock: every sample older than the longest
    /// window and two folds behind the newest is dropped. The last disk reading gets no
    /// exemption and goes at that horizon like any other sample. What is published is judged
    /// on these samples, so keeping more (a reading from before a sleep, the last one a dead
    /// probe gave) is a level or a covered window the release did not have (🎯T76, the seventh
    /// review).
    public func record(_ sample: SysSample, at boundary: Double? = nil, awake: Double? = nil) {
        var point = SysPoint(ts: boundary ?? Double(sample.ts), cpu: sample.cpu, mem: sample.mem, memPressure: sample.memPressure,
                             swapBytes: sample.swapBytes, diskFreeBytes: sample.diskFreeBytes,
                             diskMeasured: sample.diskMeasured)
        let keep = configFile.config.rules.longestWindow + 2 * Double(configFile.config.foldSeconds)
        let rules = configFile.config.rules
        sampleLock.lock()
        _labelOffset = Double(sample.ts) - point.ts
        if let awake, let prior = _samples.last { point.awakeAt = prior.activeTime + awake }
        _samples.append(point)
        _unfoldedSeconds += awake ?? 0
        if point.diskMeasured { _diskReadAt = point.ts }
        let horizon = point.ts - keep
        if let first = _samples.first, first.ts < horizon {
            _samples.removeFirst(_samples.prefix { $0.ts < horizon }.count)
        }
        // Free space under the alarm floor hints at once, on the sample, whatever the level.
        let tiers = point.diskMeasured ? alarm.advance(free: Double(point.diskFreeBytes), floorGiB: rules.diskAlarmFreeGiB) : []
        sampleLock.unlock()
        guard !tiers.isEmpty else { return }
        let free = point.diskFreeBytes
        for tier in tiers {
            fputs("loadmon: disk alarm: \(Format.bytes(free)) free, under \(Format.bytes(UInt64(DiskAlarm.threshold(tier: tier, floorGiB: rules.diskAlarmFreeGiB))))\n", stderr)
        }
        let hints = tiers.map { DiskAlarm.hint(tier: $0, floorGiB: rules.diskAlarmFreeGiB) }
        self.hints.send(hints, senPath: configFile.config.senPath)
        diskAlarmFired?(tiers.last ?? 0, free)
    }

    /// Called, outside every lock, when the alarm fires: the deepest tier and the free bytes. The
    /// daemon records it and releases the reserve (`DiskReserve`) so the record can be written.
    public var diskAlarmFired: (@Sendable (Int, UInt64) -> Void)?

    /// The memory rule, on this sample. Opens or refreshes one incident within the sample that
    /// crossed, and reads the offender's arguments once while that pid is in the sample.
    /// `awake` is how long the monotonic clock moved since the previous reading. Wall time
    /// beyond that is sleep. Callers that do not know the monotonic clock leave it nil, and the
    /// sample gap stays the wall-clock one.
    public func observeMemory(_ processes: [MemoryProcess], unread: Set<String> = [], awake: Double? = nil, slept: Bool? = nil) {
        let config = configFile.config
        lock.lock()
        guard let now = samples.last?.ts else {
            lock.unlock()
            return
        }
        let previous = samples.dropLast().last?.ts
        let wallDelta = previous.map { max(0, now - $0) } ?? 0
        // Sleep is wall time the monotonic clock did not cover. A late tick was awake for the
        // whole span, so it is not a gap. Without that clock, a long wall jump still is.
        let asleep = awake.map { max(0, wallDelta - $0) }
        let sampleGap = slept ?? asleep.map { $0 > 1 } ?? (wallDelta > Detector.foldGapFactor * Double(config.foldSeconds))
        if sampleGap {
            resumed = true
            tickSettleRemaining = Detector.clearSettleSeconds
            settleRemaining = Detector.clearSettleSeconds
        }
        let tickCovered = awake ?? (sampleGap ? 0 : wallDelta)
        let accept = tickSettleRemaining <= 0
        tickSettleRemaining = max(0, tickSettleRemaining - tickCovered)
        let outcome = Rules.memoryOutcome(samples: samples, processes: processes, ramBytes: ramBytes,
                                          rules: config.rules, scope: config.scope, tickSeconds: tickSeconds, dev: config.dev)
        memoryExplainsPressure = outcome.finding != nil
        noteRunaway(processes, now: now, covered: accept ? tickCovered : 0, rules: config.rules)
        var holding: [String: Severity] = [:]
        for (pair, incident) in book.open where pair.rule == .memRunaway {
            if let workload = pair.workload { holding[workload] = incident.severity }
        }
        var baselines: [String: UInt64] = [:]
        for process in processes {
            let id = process.id.isEmpty ? "\(process.pid):\(process.name)" : process.id
            if let baseline = runawayBaseline(for: process.name, id: id) {
                baselines[id] = baseline
            }
        }
        let runaway = MemRunaway.outcome(now: now, processes: processes, history: runawayHistory,
                                         hourly: runawayHourly, baselines: baselines, held: runawayHeld,
                                         ramBytes: ramBytes, memPercent: samples.last?.mem ?? 0,
                                         rules: config.rules, scope: config.scope,
                                         tickSeconds: tickSeconds, holding: holding, born: runawayBorn)
        for finding in runaway.findings {
            if let offender = runaway.offenders.first(where: { $0.workload == finding.workload }) {
                let id = offender.id.isEmpty ? "\(offender.pid):\(offender.name)" : offender.id
                runawayLeaked.insert(id)
            }
        }
        var evaluation = Evaluation(system: system, findings: [], clears: [], loaded: [])
        mergeMemory(outcome, into: &evaluation)
        mergeRunaway(runaway, into: &evaluation, live: Set(processes.map(\.workload)), now: now)
        evaluation.clears = evaluation.clears.filter { !unread.contains($0.workload ?? "") }
        var only: Set<RuleName> = [.memory, .memRunaway]
        if outcome.finding != nil || !runaway.findings.isEmpty { only.insert(.unattributed) }
        let hadCooldown = book.hasCooldown
        var step = book.step(now: now + labelOffset, evaluation: evaluation, live: Set(processes.map(\.workload)).union(unread),
                             rules: config.rules, only: only, sampled: accept ? tickCovered : 0,
                             acceptClears: accept, covered: tickCovered)
        if let offender = outcome.offender {
            attachOffender(offender, rule: .memory, to: &step)
        }
        for offender in runaway.offenders {
            attachOffender(offender, rule: .memRunaway, to: &step)
        }
        let senPath = config.senPath
        let outgoing = step.changed.isEmpty ? [] : hintIncidents(&step, config: config, now: now + labelOffset)
        let checkpoint = timing
        lock.unlock()
        if !step.changed.isEmpty || !checkpoint.book.clearing.isEmpty || hadCooldown
            || !accept || sampleGap {
            persist(step.changed, step.events, checkpoint, nil)
        }
        guard !step.changed.isEmpty else { return }
        hints.send(outgoing, senPath: senPath)
    }

    // Fold, poll and driver() (🎯T58). gone of .some(nil) clears. archived and settled are not inputs.
    private static func driverReading(kind given: String?,
                                      entry: (thread: T3Thread?, polledAt: Double, idleSince: Double?)?,
                                      previous: (thread: T3Thread?, polledAt: Double, idleSince: Double?)? = nil,
                                      gone stored: Double?, agentLive: Bool, now: Double)
        -> (rules: DriverState?, label: (state: String, link: String?, title: String?)?, gone: Double??, idle: Double?) {
        let kind = given ?? (entry != nil ? "t3" : (stored != nil ? "agent" : ""))
        let idle: Double? = (kind == "t3" && entry?.thread?.running == false) ? ((previous?.thread?.running == false) ? (previous?.idleSince ?? now) : now) : nil
        switch kind {
        case "t3":
            guard let entry else { return (.unknown, nil, nil, idle) }
            guard let thread = entry.thread else { return (.unknown, ("unknown", nil, nil), nil, idle) }
            let state: DriverState = thread.running ? .active : .idle(since: entry.idleSince ?? entry.polledAt)
            return (state, (state.name, thread.link, thread.title.isEmpty ? nil : thread.title), nil, idle)
        case "claude", "owner", "agent":
            guard !agentLive else { return (.active, nil, .some(nil), nil) }
            let since = stored ?? now
            return (.gone(since: since), ("gone", nil, nil), .some(since), nil)
        default:
            return (nil, nil, nil, nil)
        }
    }

    private func resolveProjects(_ directories: [String: [String: Int]], config: DaemonConfig) -> [String: String] {
        // Projects (section 24.1). Resolving reads the disk, so it happens before the lock.
        var projectOf: [String: String] = [:]
        if config.profiles.enabled {
            // Scope covers projects too: a test daemon must not walk the owner's repositories.
            for (key, cwds) in directories {
                if let project = resolver.project(of: cwds, within: Detector.projectLookupSeconds),
                   config.scope.includes(ProjectKey.key(project)) {
                    projectOf[key] = project
                }
            }
        }
        return projectOf
    }

    /// A window can still hold a writer's bytes after its process exits. Judge
    /// them against the same project used to account for them. Never extend the
    /// cache lifetime on a miss or override a newly observed directory.
    private func profileViews(_ projects: [String: String], keys: [String: WorkloadFold].Keys,
                              directories: [String: [String: Int]], config pc: ProfileConfig) -> [String: ProfileView] {
        guard pc.enabled else { return [:] }
        var projectOf = projects
        for key in keys where directories[key] == nil {
            projectOf[key] = lastProject[key]?.project
        }
        var members: [String: [String]] = [:]
        for (key, project) in projectOf { members[project, default: []].append(key) }
        var views: [String: ProfileView] = [:]
        for (key, project) in projectOf {
            views[key] = ProfileView(project: project, members: members[project] ?? [key],
                                     envelope: profiles.envelope(project, config: pc),
                                     runSeconds: profiles.phase(project).run?.sampledSeconds)
        }
        return views
    }

    /// One measured counter interval, with no assumed distribution inside it. Reuse
    /// the fold rules for shares, thresholds, scope, driver state and profile limits.
    /// Only positive counter verdicts escape this pass. A short interval can
    /// contain enough work for a whole window even before its minute closes.
    func counterFindings(_ interval: LateSample, cpu: Double?, freeDrop: UInt64?, processes: [LiveProcess] = []) -> [Finding] {
        configFile.reload()
        let config = configFile.config
        // Avoid project lookups and a disk forecast for ordinary jitter. Even
        // the smallest applicable threshold must be reachable by one workload.
        let rules = config.rules
        let writeFloor = min(rules.diskWriterMinGiB, rules.diskWriterWrittenGiB) * Rules.gib
        var cpuFloor = min(rules.runawayCores * rules.runawaySeconds, rules.orphanMinCores * rules.orphanIdleSeconds)
        if let cpu, cpu >= rules.cpuBusyPercent {
            // Scoped shares compare directly against the other measured workloads.
            let busyCores = config.scope.only.isEmpty ? Double(ncpu) * rules.cpuBusyPercent / 100 : 0
            cpuFloor = min(cpuFloor, rules.contentionShare * rules.cpuBusySeconds * busyCores)
        }
        guard interval.loads.values.contains(where: {
            Double($0.writtenBytes) >= writeFloor || Double($0.cpuNs) / 1e9 >= cpuFloor
        }) else { return [] }
        var directories: [String: [String: Int]] = [:]
        if config.profiles.enabled {
            for p in processes where !p.cwd.isEmpty && config.scope.includes(p.workload) {
                directories[p.workload, default: [:]][p.cwd, default: 0] += 1
            }
        }
        let projectOf = resolveProjects(directories, config: config)
        let seconds = interval.awakeSeconds
        lock.lock()
        defer { lock.unlock() }
        guard let last = samples.last else { return [] }
        let views = profileViews(projectOf, keys: interval.loads.keys, directories: directories, config: config.profiles)
        let end = coveredNow + unfoldedSeconds
        let systemNs = UInt64((cpu ?? 0) / 100 * Double(ncpu) * seconds * 1e9)
        let point = FoldPoint(ts: end, seconds: seconds, systemCPUNs: systemNs, workloads: interval.loads)
        // A fresh T3 poll can supersede the last fold, including after restart.
        var drivers = idleCovered.filter { threads[$0.key]?.thread?.running == false }
            .mapValues { DriverState.idle(since: $0) }
        for (key, since) in goneCovered { drivers[key] = .gone(since: since) }
        var input = RuleInput(now: last.ts, samples: samples, folds: [point], kinds: interval.loads.mapValues { _ in "" },
                              drivers: drivers, ncpu: ncpu, ramBytes: ramBytes, tickSeconds: tickSeconds,
                              rules: config.rules, scope: config.scope, dev: config.dev,
                              profiles: views, profileConfig: config.profiles,
                              previousDisk: diskLevel, diskClear: diskClear, diskReadAt: diskReadAt,
                              burstSustain: burstSustain, previousBasis: diskBasis, clock: end)
        input.diskLower = diskLower
        input.diskCapacity = diskCapacity
        input.counterInterval = (cpu, freeDrop)
        return Rules.evaluate(input).findings
    }

    /// Counter deltas belong to the processes read at the end of the interval. A
    /// historical query would prorate them again and may have expired the first hour.
    func reportCounters(_ findings: [Finding], tick: LedgerTick) {
        let config = configFile.config
        lock.lock()
        let evaluation = Evaluation(system: system, findings: findings, clears: [], loaded: [])
        // The folds already advanced the clocks. This is evidence only.
        let live = Set(book.open.keys.compactMap(\.workload))
        var step = book.step(now: tick.ts, evaluation: evaluation, live: live, rules: config.rules,
                             sampled: 0, acceptClears: false)
        let processes = Dictionary(grouping: tick.processes.filter(\.measured), by: \.workload)
        for index in step.changed.indices {
            let incident = step.changed[index]
            guard let key = incident.workload else { continue }
            let rows = (processes[key] ?? []).map { p in
                EvidenceProcess(id: p.id.key.text, pid: p.id.pid, name: TextSafety.clean(p.name),
                                cpuCores: Double(p.usage.cpuNs &+ p.usage.reapedNs) / 1e9 / tick.elapsed,
                                memBytes: p.usage.memBytes, writtenBytes: p.usage.writtenBytes,
                                cwd: TextSafety.clean(p.cwd))
            }.sorted { a, b in
                if incident.rule == .diskWriter { return a.writtenBytes > b.writtenBytes }
                return a.cpuCores > b.cpuCores
            }
            let top = Array(rows.prefix(Detector.evidenceProcesses))
            step.changed[index].processes = top
            book.setProcesses(incident.id, top)
        }
        let outgoing = hintIncidents(&step, config: config, now: tick.ts)
        let checkpoint = timing
        lock.unlock()
        persist(step.changed, step.events, checkpoint, nil)
        hints.send(outgoing, senPath: config.senPath)
    }

    /// One fold: evaluate, step the incidents, hint Sentinel about what changed.
    /// `processes` gives a workload's heaviest processes over a window by a dimension.
    public func fold(now: Double, seconds: Double, batch: FoldBatch, label: Double? = nil,
                     processes: (String, Dimension, Double) -> [EvidenceProcess]) {
        configFile.reload()
        let config = configFile.config
        let systemCPUNs = UInt64(max(0, batch.ruleMinutes.first { $0.rule == 0 }?.cpuMs ?? 0)) * 1_000_000
        let sampled = batch.covered >= 0 ? batch.covered : seconds
        // Awake time sliced into this minute is covered time. A minute with none of it is the
        // gap: the machine was asleep, so the monotonic clock did not move. A late tick moves
        // that clock through every minute it spans, and those minutes are not gaps. Whether a
        // system-sample timestamp happens to fall inside the wall-clock minute does not decide.
        guard sampled > 0 else {
            lock.lock()
            settleRemaining = Detector.clearSettleSeconds
            resumed = true
            lock.unlock()
            return
        }
        let projectOf = resolveProjects(batch.cwds, config: config)

        lock.lock()
        // The minute that finishes the settle is still frozen: clears start on the sample after it.
        let freeze = settleRemaining > 0
        settleRemaining = max(0, settleRemaining - sampled)
        coveredNow += sampled
        sampleLock.lock()
        _unfoldedSeconds = max(0, _unfoldedSeconds - sampled)
        sampleLock.unlock()
        var point = FoldPoint(ts: coveredNow, seconds: sampled, systemCPUNs: systemCPUNs,
                              workloads: batch.detection, unobserved: batch.unobserved)
        point.resumed = resumed
        resumed = false
        folds.append(point)
        let horizon = coveredNow - config.rules.longestWindow - 2 * seconds
        if let first = folds.first, first.ts < horizon { folds.removeFirst(folds.prefix { $0.ts < horizon }.count) }
        let live = Set(batch.liveKinds.keys)

        // Driver state (section 7.5).
        var drivers: [String: DriverState] = [:]
        for (key, kind) in batch.liveKinds {
            let reading = Self.driverReading(kind: kind, entry: threads[key], gone: goneSince[key], agentLive: batch.agentLive.contains(key), now: now)
            if let rules = reading.rules { drivers[key] = rules }
            if case let since?? = reading.gone { goneSince[key] = since }
            else if reading.gone != nil { goneSince.removeValue(forKey: key) }
        }
        goneSince = goneSince.filter { live.contains($0.key) }
        // Rules see idle and gone on the covered clock. A sleep does not make a thread idle.
        for key in Array(drivers.keys) {
            switch drivers[key] {
            case .idle:
                if idleCovered[key] == nil { idleCovered[key] = coveredNow }
                goneCovered[key] = nil
                drivers[key] = .idle(since: idleCovered[key] ?? coveredNow)
            case .gone:
                if goneCovered[key] == nil { goneCovered[key] = coveredNow }
                idleCovered[key] = nil
                drivers[key] = .gone(since: goneCovered[key] ?? coveredNow)
            case .unknown:
                // A restart has no driver verdict until the first successful poll.
                continue
            default:
                idleCovered[key] = nil
                goneCovered[key] = nil
            }
        }
        idleCovered = idleCovered.filter { live.contains($0.key) }
        goneCovered = goneCovered.filter { live.contains($0.key) }

        // Profiles: this fold's load by project, then each workload's view of its project.
        let pc = config.profiles
        var activity: [String: WorkloadFold] = [:]
        var unreadProjects = Set<String>()
        var members: [String: [String]] = [:]
        for (key, project) in projectOf.sorted(by: { $0.key < $1.key }) {
            members[project, default: []].append(key)
            if batch.unobserved.contains(key), batch.detection[key] == nil {
                unreadProjects.insert(project)
                continue
            }
            guard let load = batch.detection[key] else { continue }
            var sum = activity[project] ?? WorkloadFold()
            sum.cpuNs &+= load.cpuNs
            sum.memBytes &+= load.memBytes
            sum.writtenBytes &+= load.writtenBytes
            sum.procs += load.procs
            activity[project] = sum
        }
        for (key, project) in projectOf { lastProject[key] = (project, coveredNow) }
        lastProject = lastProject.filter { coveredNow - $0.value.seen < Detector.lastProjectSeconds }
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
        let profileStep = pc.enabled ? profiles.observe(now: now, seconds: sampled, activity: activity, config: pc,
                                                                 writeWindow: config.rules.diskWriterSeconds,
                                                                 unread: unreadProjects) : ProfileBook.Step()
        let views = profileViews(projectOf, keys: batch.detection.keys, directories: batch.cwds, config: pc)
        let locationAlerts = self.locationAlerts()
        let alerts = (pc.enabled ? profiles.alerts.values.sorted { $0.project < $1.project } : []) + locationAlerts

        var input = RuleInput(now: now, samples: samples, folds: folds, kinds: batch.liveKinds, drivers: drivers,
                              ncpu: ncpu, ramBytes: ramBytes, tickSeconds: tickSeconds, rules: config.rules,
                              scope: config.scope, dev: config.dev, levelSince: levelSince,
                              profiles: views, profileConfig: pc, alerts: alerts,
                              previousDisk: diskLevel, diskClear: diskClear, diskReadAt: diskReadAt,
                              burstSustain: burstSustain, previousBasis: diskBasis, clock: coveredNow)
        input.diskLower = diskLower
        input.diskCapacity = diskCapacity
        var evaluation = Rules.evaluate(input)
        if !batch.pendingCounters.isEmpty {
            evaluation.findings.removeAll { batch.pendingCounters.contains($0.pair) }
            evaluation.clears.subtract(batch.pendingCounters)
            evaluation.holds.subtract(batch.pendingCounters)
        }
        // A measured cause remains an explanation through its clear period. Do
        // not issue a second "unexplained" alert on the next punctual minute.
        let explained = book.open.keys.contains { pair in
            switch pair.rule {
            case .diskWriter: return evaluation.system.disk != .ok
            case .cpuContention, .cpuRunaway: return evaluation.system.cpu == .busy
            case .orphan: return evaluation.system.cpu == .busy || evaluation.system.memory != .ok
            default: return false
            }
        }
        if memoryExplainsPressure || !batch.pendingCounters.isEmpty || explained {
            evaluation.findings.removeAll { $0.rule == .unattributed }
            evaluation.clears.insert(PairKey(workload: nil, rule: .unattributed))
        }
        // Only a tick judges the one-sample rule. A fold with no verdict would otherwise
        // reset its clear every minute. Memory still explains pressure to unattributed.
        let foldRules = Set(RuleName.allCases).subtracting(IncidentBook.tickRules)
        linkDirectories(&evaluation, batch: batch, now: label ?? now, window: config.rules.diskWriterSeconds)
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
        // A fold for a moment nobody was watching (closed after a sleep) carries the level
        // through: no change, no hint, and the hold does not move.
        if evaluation.system.diskWatched {
            if let previous = diskLevel, previous != evaluation.system.disk {
                var hint = SentinelHint(kind: .diskLevel, id: evaluation.system.disk.rawValue,
                                        basis: evaluation.system.diskBasis?.rawValue)
                if config.hintDetail != .off {
                    hint.detailJSON = HintPayload.disk(evaluation.system, previous: previous)
                    hint.detailDelivery = config.hintDetail
                }
                toSentinel.append(hint)
                if evaluation.system.disk == .critical || (evaluation.system.disk == .low && previous == .ok) {
                    worse = evaluation.system.disk
                }
            }
            diskLevel = evaluation.system.disk
            diskClear = evaluation.system.diskClear
            burstSustain = evaluation.system.burstSustain
            diskBasis = evaluation.system.diskBasis
            diskLower = evaluation.system.diskLower
        }
        system = evaluation.system
        if evaluation.system.level == .ok {
            levelSince = nil
        } else if levelSince == nil {
            levelSince = coveredNow
        }
        loaded = evaluation.loaded
        var step = book.step(now: label ?? now, evaluation: evaluation, live: live.union(projectKeys), rules: config.rules,
                             only: foldRules, sampled: freeze ? 0 : sampled, acceptClears: !freeze, covered: sampled)

        // Evidence: the heaviest processes, for incidents that opened or whose evidence was refreshed.
        for index in step.changed.indices where step.changed[index].isOpen {
            let incident = step.changed[index]
            guard let key = incident.workload else { continue }
            let rows = processes(key, incident.rule.dimension, incident.evidence.window)
            step.changed[index].processes = rows
            book.setProcesses(incident.id, rows)
        }
        let outgoing = hintIncidents(&step, config: config, now: label ?? now)
        let toPoll = pollCandidates(now: now)
        let worseCall = diskWorse
        let walk = assignWalks(profileStep.measure)
        let checkpoint = timing
        lock.unlock()

        persist(step.changed, step.events, checkpoint, point)
        hints.send(outgoing + toSentinel, senPath: config.senPath)
        if let worse { worseCall?(worse) }
        if !profileStep.completed.isEmpty { persistRuns(profileStep.completed) }
        if let walk { startWalker(walk) }
        for key in toPoll { poll(key) }
    }

    /// Records `last_hinted` for every incident hint this step sends, and counts the ones `notify` withholds.
    /// Call with `lock` held.
    private func hintIncidents(_ step: inout IncidentStep, config: DaemonConfig, now: Double) -> [SentinelHint] {
        let decision = book.decideHints(&step, distinctReopen: config.hintDistinctReopen, policy: config.notify,
                                        now: now, rules: config.rules, detail: config.hintDetail,
                                        titles: workloadTitles())
        hints.noteSuppressed(decision.suppressed)
        return decision.hints
    }

    /// Thread titles for the hint payload. Call with `lock` held.
    private func workloadTitles() -> [String: String] {
        var titles: [String: String] = [:]
        for (key, entry) in threads {
            let title = entry.thread?.title ?? ""
            if !title.isEmpty { titles[key] = title }
        }
        return titles
    }

    /// Puts the memory finding into a full evaluation, and clears `unattributed` while it fires
    /// so a one-sample runaway is not also reported as unexplained. Called under `lock`.
    private func mergeMemory(_ outcome: MemoryOutcome, into evaluation: inout Evaluation) {
        let openMemory = book.open.keys.filter { $0.rule == .memory }
        if let finding = outcome.finding {
            evaluation.findings.removeAll { $0.rule == .unattributed }
            evaluation.findings.append(finding)
            evaluation.clears.insert(PairKey(workload: nil, rule: .unattributed))
            for pair in openMemory where pair != finding.pair { evaluation.clears.insert(pair) }
        } else {
            for pair in openMemory { evaluation.clears.insert(pair) }
        }
    }

    /// Called under `lock`. Records this sample's footprints and how long each process
    /// has stayed at or above the hold line.
    private func noteRunaway(_ processes: [MemoryProcess], now: Double, covered: Double, rules: RuleConfig) {
        let hold = UInt64(rules.memRunawayHoldGiB * MemRunaway.gib)
        let keep = max(rules.memRunawayHoldSeconds, rules.memRunawayRiseSeconds) + 120
        let grace = max(tickSeconds * 2, 15)
        var live = Set<String>()
        for process in processes {
            let id = process.id.isEmpty ? "\(process.pid):\(process.name)" : process.id
            live.insert(id)
            var series = runawayHistory[id] ?? []
            series.append(FootprintPoint(ts: now, bytes: process.memBytes))
            series.removeAll { $0.ts < now - keep }
            runawayHistory[id] = series
            runawayOwner[id] = process.workload
            runawaySeen[id] = now
            if runawayBorn[id] == nil { runawayBorn[id] = series.first?.ts ?? now }
            var hourly = runawayHourly[id] ?? []
            if var current = runawayHourMin[id], now - current.ts < 3600 {
                if process.memBytes < current.bytes { current.bytes = process.memBytes }
                runawayHourMin[id] = current
                if hourly.isEmpty {
                    hourly.append(current)
                } else {
                    hourly[hourly.count - 1] = current
                }
            } else {
                if let current = runawayHourMin[id] {
                    if hourly.isEmpty || hourly.last?.ts != current.ts {
                        hourly.append(current)
                    } else {
                        hourly[hourly.count - 1] = current
                    }
                }
                let point = FootprintPoint(ts: now, bytes: process.memBytes)
                runawayHourMin[id] = point
                hourly.append(point)
            }
            hourly.removeAll { $0.ts < now - MemRunawayRule.hourlyKeepSeconds }
            runawayHourly[id] = hourly
            if hold > 0, process.memBytes >= hold {
                runawayHeld[id] = (runawayHeld[id] ?? 0) + covered
            } else {
                runawayHeld[id] = 0
            }
            // A never-seen name freezes its own typical after six hourly points,
            // so a later leak is judged against the size it had settled at.
            if runawayFrozen[id] == nil,
               hourly.filter({ $0.bytes > 0 }).count >= MemRunawayRule.baselineMinHours,
               runawayBaseline(for: process.name, id: id) == nil,
               let frozen = MemRunaway.baseline(of: hourly.map { Int($0.bytes >> 20) }) {
                runawayFrozen[id] = frozen
            }
        }
        // History, hourly seeds and held state can each name a process the
        // others do not: a restart seeds 65 h of hourly rows for processes that
        // have already exited, and those ids never appear in runawayHistory.
        let known = Set(runawayHistory.keys)
            .union(runawayHourly.keys)
            .union(runawayHeld.keys)
            .union(runawaySeen.keys)
            .union(runawayBorn.keys)
            .union(runawayFrozen.keys)
            .union(runawayHourMin.keys)
        for id in known where !live.contains(id) {
            let last = runawaySeen[id] ?? runawayHistory[id]?.last?.ts ?? runawayHourly[id]?.last?.ts ?? 0
            if now - last <= grace { continue }
            runawayHistory[id] = nil
            runawayHeld[id] = nil
            runawayOwner[id] = nil
            runawaySeen[id] = nil
            runawayHourly[id] = nil
            runawayHourMin[id] = nil
            runawayBorn[id] = nil
            runawayFrozen[id] = nil
        }
    }

    /// Baseline for one process: other long-lived instances of the name, leaving
    /// out this id and any instance that already ran away. A never-seen name
    /// uses the typical frozen after six hourly points. The name-level fallback
    /// is only for tests that seed no instance typicals: once typicals exist,
    /// a lone instance must not become its own baseline.
    private func runawayBaseline(for name: String, id: String) -> UInt64? {
        let named = runawayTypicalsByName[name] ?? []
        let peers = named.filter { $0.id != id && !runawayLeaked.contains($0.id) }.map(\.typicalMiB)
        if let baseline = MemRunaway.baseline(of: peers) { return baseline }
        if let frozen = runawayFrozen[id] { return frozen }
        if !named.isEmpty { return nil }
        return runawayBaselines[name]
    }

    /// Called under `lock`.
    private func mergeRunaway(_ outcome: MemRunawayOutcome, into evaluation: inout Evaluation,
                              live: Set<String>, now: Double) {
        let open = book.open.keys.filter { $0.rule == .memRunaway }
        let firing = Set(outcome.findings.map(\.pair))
        if !outcome.findings.isEmpty {
            evaluation.findings.removeAll { $0.rule == .unattributed }
            evaluation.findings.append(contentsOf: outcome.findings)
            evaluation.clears.insert(PairKey(workload: nil, rule: .unattributed))
        }
        let grace = max(tickSeconds * 2, 15)
        var missed = Set<String>()
        for (id, seen) in runawaySeen where now - seen <= grace {
            if let workload = runawayOwner[id], !live.contains(workload) { missed.insert(workload) }
        }
        for pair in open where !firing.contains(pair) {
            if let workload = pair.workload, missed.contains(workload) { continue }
            evaluation.clears.insert(pair)
        }
        evaluation.clears.formUnion(outcome.clears.filter { clear in
            guard let workload = clear.workload else { return true }
            return !missed.contains(workload)
        })
    }

    /// Called under `lock`.
    private func attachOffender(_ offender: MemoryProcess, rule: RuleName, to step: inout IncidentStep) {
        let args = arguments(for: offender)
        let row = EvidenceProcess(
            id: offender.id, pid: offender.pid, name: TextSafety.clean(offender.name),
            cpuCores: 0, memBytes: offender.memBytes, writtenBytes: 0,
            cwd: TextSafety.clean(offender.cwd), argv: args.arguments, argvTruncated: args.truncated)
        for index in step.changed.indices where step.changed[index].isOpen && step.changed[index].rule == rule
            && step.changed[index].workload == offender.workload {
            step.changed[index].processes = [row]
            book.setProcesses(step.changed[index].id, [row])
        }
    }

    /// The offender's arguments, read at most twice while the pid is alive. Called under `lock`.
    private func arguments(for offender: MemoryProcess) -> ProcessArguments {
        if let have = offenderArguments, have.pid == offender.pid, !have.value.arguments.isEmpty || have.reads >= 2 {
            return have.value
        }
        if let saved = book.open.values.lazy.compactMap({ incident -> EvidenceProcess? in
            guard incident.rule == .memory || incident.rule == .memRunaway else { return nil }
            return incident.processes.first { $0.pid == offender.pid && !$0.argv.isEmpty }
        }).first {
            let value = ProcessArguments(arguments: saved.argv, truncated: saved.argvTruncated)
            offenderArguments = (offender.pid, value, 1)
            return value
        }
        let value = readOffenderArguments(offender.pid) ?? ProcessArguments(arguments: [], truncated: false)
        let previous = offenderArguments?.pid == offender.pid ? offenderArguments?.reads ?? 0 : 0
        offenderArguments = (offender.pid, value, previous + 1)
        return value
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

    /// Called under `lock`. Hands the walker what the book owes. Returns the first project to
    /// walk when the walker was idle and must start.
    private func assignWalks(_ owed: [String]) -> String? {
        switch walker {
        case .idle:
            guard let first = owed.first else { return nil }
            walker = .walking(first, then: Array(owed.dropFirst()))
            return first
        case .walking(let current, var then):
            for project in owed where project != current && !then.contains(project) { then.append(project) }
            walker = .walking(current, then: then)
            return nil
        }
    }

    /// Walks projects on `measureQueue`, one at a time, and hands each size to the book.
    private func startWalker(_ first: String) {
        measureQueue.async { [weak self] in
            guard let self else { return }
            var project = first
            while true {
                let started = Date().timeIntervalSince1970
                let bytes = self.measure(project)
                let took = Date().timeIntervalSince1970 - started
                let config = self.configFile.config.profiles
                self.lock.lock()
                let lastLog = self.measureLoggedAt[project] ?? -.infinity
                if started - lastLog >= 60 {
                    fputs("loadmon: measured \(project): \(bytes.map { Format.bytes($0) } ?? "failed") in \(String(format: "%.1f", took)) s\n", stderr)
                    self.measureLoggedAt[project] = started
                }
                let step = self.profiles.measured(project, bytes: bytes, startedAt: started, config: config)
                var next: String?
                if case .walking(_, var then) = self.walker {
                    // A size that did not settle is retried on the next fold, not
                    // in a tight loop: fold clocks in tests can sit ahead of the
                    // wall clock the walker stamps, and spinning wrote gigabytes.
                    for again in step.measure where again != project && !then.contains(again) { then.append(again) }
                    if !then.isEmpty { next = then.removeFirst() }
                    self.walker = next.map { .walking($0, then: then) } ?? .idle
                } else {
                    self.walker = .idle
                }
                self.lock.unlock()
                if !step.completed.isEmpty { self.persistRuns(step.completed) }
                guard let next else { return }
                project = next
            }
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
                            runs: profiles.runs[project] ?? [], active: profiles.phase(project).run,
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

    /// Reads the thread from T3's state database: two keyed lookups, milliseconds, no process.
    /// `t3 thread show` did the same by starting T3's server bundle, which ran to its 20-second
    /// timeout and burned about a core each time on a saturated machine (🎯T31).
    private func poll(_ key: String) {
        let id = String(key.dropFirst("t3:".count))
        let store = t3
        pollQueue.async { [weak self] in
            let thread = store.thread(id)
            if thread == nil {
                // Without this the workload only ever shows as "unknown" and nobody learns why.
                FileHandle.standardError.write(Data("loadmon: T3's state has no readable thread \(id)\n".utf8))
            }
            let now = Date().timeIntervalSince1970
            guard let self else { return }
            self.lock.lock()
            defer { self.lock.unlock() }
            self.polling.remove(key)
            let previous = self.threads[key]
            let idleSince = Self.driverReading(kind: "t3", entry: (thread, now, nil), previous: previous,
                                               gone: nil, agentLive: false, now: now).idle
            self.threads[key] = (thread, now, idleSince)
        }
    }

    // MARK: Reads

    /// Section 9.1 from the samples so far, so it answers before the first fold. It is what
    /// 0.14.0 published: judged at the last sample, whenever the reader asks, and not held. The
    /// folds' hold de-duplicates hints and incidents and is never a published level (🎯T76, the
    /// seventh review). The reader's time `now` is used for one thing, how old the disk probe's
    /// last answer is, so a sampler that stopped is seen to have.
    public func pressure(at now: Double) -> SystemState {
        let config = configFile.config
        lock.lock()
        defer { lock.unlock() }
        guard let last = samples.last else { return system }
        var input = RuleInput(now: last.ts, samples: samples, folds: [], kinds: [:], drivers: [:], ncpu: ncpu,
                              ramBytes: ramBytes, tickSeconds: tickSeconds, rules: config.rules, dev: config.dev,
                              asked: now - labelOffset, diskReadAt: diskReadAt, burstSustain: burstSustain)
        input.diskCapacity = diskCapacity
        return Rules.systemState(input)
    }

    /// The disk level the folds hold: what de-duplicates hints and census requests (🎯T76). It
    /// is not published; readers get `pressure(at:)`.
    var heldDisk: SystemState.Disk? {
        lock.lock()
        defer { lock.unlock() }
        return diskLevel
    }

    /// Hints to Sentinel that went through, those dropped, and those `notify` withheld.
    public var hintCounts: (sent: Int, dropped: Int, suppressed: Int) { hints.counts }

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

    func healthIncidents(limit: Int) -> (open: Int, rows: [Incident]) {
        lock.lock()
        defer { lock.unlock() }
        let open = book.open.values.sorted { $0.id > $1.id }.prefix(limit)
        let resolved = book.lastResolved.values.sorted { ($0.resolved ?? 0) > ($1.resolved ?? 0) }.prefix(limit)
        return (book.open.count, Array(open) + resolved)
    }

    public func live(_ id: Int64) -> Incident? {
        lock.lock()
        defer { lock.unlock() }
        return book.incident(id)
    }

    public func driver(_ key: String) -> (state: String, link: String?, title: String?)? {
        lock.lock()
        defer { lock.unlock() }
        return Self.driverReading(kind: nil, entry: threads[key], gone: goneSince[key], agentLive: false, now: 0).label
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
