// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Runs the rules and the incident state machine at each fold, keeps the history they need,
/// polls T3 for driver state, applies the caps, and sends (in notify mode) or logs (in
/// observe mode) each message. Every message, sent or not, is a line in `notify.log`.
public final class Detector: @unchecked Sendable {
    public static let pollSeconds = 60.0
    public static let pollTimeout = 20.0
    public static let evidenceProcesses = 5

    public let configFile: ConfigFile
    public let development: Bool
    private let home: String
    private let ncpu: Int
    private let ramBytes: UInt64
    private let log: NotifyLog
    private let persist: ([Incident], [IncidentEvent]) -> Void
    private let lock = NSLock()
    private let pollQueue = DispatchQueue(label: "com.marcelocantos.loadmon.t3poll", qos: .utility)
    /// Sends run here, one at a time, never under `lock`: a command may take 30 seconds.
    private let sendQueue = DispatchQueue(label: "com.marcelocantos.loadmon.send", qos: .utility)

    private var book: IncidentBook
    private var samples: [SysPoint] = []
    private var folds: [FoldPoint] = []
    private var levelSince: Double?
    private var system = SystemState()
    private var loaded = Set<String>()
    private var goneSince: [String: Double] = [:]
    private var threads: [String: (thread: T3Thread?, polledAt: Double, idleSince: Double?)] = [:]
    private var polling = Set<String>()
    private var titles: [String: String] = [:]
    private var tickSeconds: Double
    private var caps: MessageCaps
    /// Owner messages that failed, retried at the next evaluations (section 11.1).
    private var ownerPending: [Send] = []
    private var ownerFailing = false

    // Profiles (section 24).
    public static let quietLogLimit = 100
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

    public init(configFile: ConfigFile, development: Bool, home: String, dataDirectory: String, ncpu: Int,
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
        log = NotifyLog(path: (dataDirectory as NSString).appendingPathComponent("notify.log"))
        book = IncidentBook(open: stored.open, lastResolved: stored.lastResolved, nextID: stored.nextID)
        caps = MessageCaps(configFile.config.notify)
        self.resolver = resolver ?? ProjectResolver(home: home)
        self.measure = measure
        self.persistRuns = persistRuns
        self.locationAlerts = locationAlerts
        profiles = ProfileBook(runs: runs, historyRuns: configFile.config.profiles.historyRuns)
    }

    public var mode: Mode { configFile.config.effectiveMode(development: development) }

    /// Seeds the system history after a restart.
    public func seed(_ points: [SysPoint]) {
        lock.lock()
        samples = points
        lock.unlock()
    }

    public func record(_ sample: SysSample) {
        let point = SysPoint(ts: Double(sample.ts), cpu: sample.cpu, mem: sample.mem, memPressure: sample.memPressure,
                             swapBytes: sample.swapBytes, diskFreeBytes: sample.diskFreeBytes)
        let keep = configFile.config.rules.longestWindow + 2 * Double(configFile.config.foldSeconds)
        lock.lock()
        samples.append(point)
        let horizon = point.ts - keep
        if let first = samples.first, first.ts < horizon {
            samples.removeFirst(samples.prefix { $0.ts < horizon }.count)
        }
        lock.unlock()
    }

    /// One fold: evaluate, step the incidents, log what would be sent.
    /// `processes` gives a workload's heaviest processes over a window by a dimension.
    public func fold(now: Double, seconds: Double, batch: FoldBatch, title: (String) -> String?,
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
                if let project = resolver.project(of: cwds), config.scope.includes(ProjectKey.key(project)) {
                    projectOf[key] = project
                }
            }
        }

        lock.lock()
        caps.update(config.notify)
        let retries = ownerPending
        ownerPending = []
        folds.append(point)
        let horizon = now - config.rules.longestWindow - 2 * seconds
        if let first = folds.first, first.ts < horizon { folds.removeFirst(folds.prefix { $0.ts < horizon }.count) }
        let live = Set(batch.liveKinds.keys)
        let openKeys = Set(book.open.values.compactMap(\.workload))
        titles = titles.filter { live.contains($0.key) || openKeys.contains($0.key) }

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
        for alert in locationAlerts where titles[alert.key] == nil {
            titles[alert.key] = String(alert.key.dropFirst(LocationKey.prefix.count))
        }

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
        system = evaluation.system
        if evaluation.system.level == .ok {
            levelSince = nil
        } else if levelSince == nil {
            levelSince = now
        }
        loaded = evaluation.loaded
        let threadsNow = threads
        var step = book.step(now: now, evaluation: evaluation, live: live.union(projectKeys), tellable: { key in
            Detector.tellable(key, threads: threadsNow, config: config)
        }, rules: config.rules)

        // Evidence: the heaviest processes, for incidents that opened or whose evidence was refreshed.
        for index in step.changed.indices where step.changed[index].isOpen {
            let incident = step.changed[index]
            guard let key = incident.workload else { continue }
            let rows = processes(key, incident.rule.dimension, incident.evidence.window)
            step.changed[index].processes = rows
            book.setProcesses(incident.id, rows)
        }
        let byID = Dictionary(step.changed.map { ($0.id, $0) }, uniquingKeysWith: { $1 })
        var events = step.events
        for message in step.messages {
            guard let incident = byID[message.incidentID] ?? book.incident(message.incidentID) else { continue }
            if let key = incident.workload, titles[key] == nil, key.hasPrefix(LocationKey.prefix) {
                titles[key] = String(key.dropFirst(LocationKey.prefix.count))
            } else if let key = incident.workload, titles[key] == nil {
                titles[key] = key.hasPrefix(ProjectKey.prefix) ? ProjectKey.name(String(key.dropFirst(ProjectKey.prefix.count))) : title(key)
            }
            events += deliver(message, incident: incident, now: now, config: config)
        }
        let toPoll = pollCandidates(now: now)
        lock.unlock()

        persist(step.changed, events)
        if !profileStep.completed.isEmpty { persistRuns(profileStep.completed) }
        for project in profileStep.measure { startMeasure(project) }
        for send in retries { sendQueue.async { [weak self] in self?.run(send) } }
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
            log.append(["ts": now, "quiet": true, "rule": q.rule.rawValue, "workload": q.workload, "project": q.project,
                        "measure": q.measure, "value": q.value, "limit": q.limit, "runs": NSNumber(value: q.runs)])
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

    // MARK: Ack and escalate (section 10.3)

    public func ack(id: Int64, forSeconds: Double, reason: String, now: Double) -> Result<Incident, IncidentError> {
        let config = configFile.config
        return apply(now: now, config: config) { book in
            try book.ack(id: id, forSeconds: forSeconds, reason: reason, now: now, rules: config.rules)
        }
    }

    public func escalate(id: Int64, reason: String, now: Double) -> Result<Incident, IncidentError> {
        apply(now: now, config: configFile.config) { book in try book.escalate(id: id, reason: reason, now: now) }
    }

    private func apply(now: Double, config: DaemonConfig,
                       _ change: (inout IncidentBook) throws -> IncidentStep) -> Result<Incident, IncidentError> {
        lock.lock()
        let step: IncidentStep
        do {
            step = try change(&book)
        } catch {
            lock.unlock()
            return .failure(error as? IncidentError ?? .unknown)
        }
        guard let incident = step.changed.first else {
            lock.unlock()
            return .failure(.unknown)
        }
        var events = step.events
        for message in step.messages { events += deliver(message, incident: incident, now: now, config: config) }
        lock.unlock()
        persist(step.changed, events)
        return .success(incident)
    }

    static func tellable(_ key: String, threads: [String: (thread: T3Thread?, polledAt: Double, idleSince: Double?)],
                         config: DaemonConfig) -> Bool {
        if key.hasPrefix("t3:") {
            // An unknown poll counts as tellable; a failed send then falls back to the owner (section 10.1).
            return threads[key]?.thread?.tellable ?? true
        }
        if key.hasPrefix("owner:") {
            let sub = key.dropFirst("owner:".count).split(separator: ":").first.map(String.init) ?? ""
            return config.notify.commands[sub] != nil
        }
        return false
    }

    /// One outbound command (section 11.1).
    struct Send: Sendable {
        var incidentID: Int64
        var rule: RuleName
        var workload: String?
        var kind: MessageKind
        /// `t3`, `command` or `owner`.
        var adapter: String
        var argv: [String]
        var stdin: String
        var eventKind: EventKind
        var attempt = 1
        /// For a driver message: what goes to the owner if both attempts fail.
        var fallback: [Send] = []
    }

    /// Caps, then send or log. Called under `lock`. Returns the events known now; a real
    /// send records its own event when it finishes.
    private func deliver(_ message: Outgoing, incident: Incident, now: Double, config: DaemonConfig) -> [IncidentEvent] {
        var events: [IncidentEvent] = []
        let admitted = caps.admit(message.kind, workload: incident.workload, now: now)
        if admitted.tripped {
            let body = "More than \(caps.perHour) agent notices and reminders went out in an hour. Loadmon has stopped "
                + "sending them for an hour; incidents still open, and problems still reach you.\n"
            events += dispatch(ownerSend(incident, kind: .info, subject: "Loadmon has paused agent messages for an hour",
                                         body: body, keySuffix: "/capped", config: config), now: now, config: config)
        }
        if case let .capped(cap) = admitted.decision {
            log.append(["ts": now, "dry_run": mode == .observe, "incident": NSNumber(value: incident.id),
                        "rule": incident.rule.rawValue, "workload": incident.workload.map { $0 as Any } ?? NSNull(),
                        "kind": message.kind.rawValue, "capped": cap])
            events.append(IncidentEvent(incidentID: incident.id, ts: now, kind: .capped,
                                        detail: ["message": .string(message.kind.rawValue), "cap": .string(cap)]))
            return events
        }
        return events + dispatch(compose(message, incident: incident, now: now, config: config), now: now, config: config)
    }

    private func compose(_ message: Outgoing, incident: Incident, now: Double, config: DaemonConfig) -> Send {
        let key = incident.workload ?? ""
        let thread = threads[key]?.thread
        let context = MessageText.Context(incident: incident, system: system, workloadTitle: titles[key] ?? thread?.title ?? "",
                                          threadLink: thread?.link, now: now)
        if message.toOwner {
            let owner = MessageText.owner(context, kind: message.kind, reason: message.reason)
            return ownerSend(incident, kind: message.kind, subject: owner.subject, body: owner.body,
                             keySuffix: message.keySuffix, config: config)
        }
        let text = message.kind == .reminder ? MessageText.reminder(context) : MessageText.notice(context)
        let adapter: String
        let argv: [String]
        if key.hasPrefix("t3:") {
            adapter = "t3"
            argv = [config.notify.t3Path, "thread", "send", "--json", String(key.dropFirst(3)), "-"]
        } else {
            adapter = "command"
            let sub = key.dropFirst("owner:".count).split(separator: ":").first.map(String.init) ?? ""
            let id = key.split(separator: ":").dropFirst(2).joined(separator: ":")
            argv = (config.notify.commands[sub] ?? []).map { $0 == "{id}" ? id : $0 }
        }
        // Undeliverable: the same content goes to the owner (section 11.1).
        let fallback = ownerSend(incident, kind: .info,
                                 subject: MessageText.clean("Could not reach the agent: \(incident.rule.rawValue) on \(key)", limit: 200),
                                 body: text, keySuffix: "/undelivered", config: config)
        return Send(incidentID: incident.id, rule: incident.rule, workload: incident.workload, kind: message.kind,
                    adapter: adapter, argv: argv, stdin: text, eventKind: message.kind == .reminder ? .remind : .notify,
                    fallback: [fallback])
    }

    private func ownerSend(_ incident: Incident, kind: MessageKind, subject: String, body: String, keySuffix: String,
                           config: DaemonConfig) -> Send {
        let argv = [config.notify.blurterPath, "send", "--app", "loadmon", "--severity", kind.rawValue,
                    "--subject", subject, "--body", "-", "--key", MessageText.ownerKey(incident, suffix: keySuffix),
                    "--link", "http://127.0.0.1:\(LoadmonPorts.live)/v1/incidents/\(incident.id)"]
        return Send(incidentID: incident.id, rule: incident.rule, workload: incident.workload, kind: kind,
                    adapter: "owner", argv: argv, stdin: body, eventKind: .owner)
    }

    /// Logs the message and, in notify mode, queues the send. Called under `lock`.
    private func dispatch(_ send: Send, now: Double, config: DaemonConfig) -> [IncidentEvent] {
        let dryRun = mode == .observe
        log.append(["ts": now, "dry_run": dryRun, "incident": NSNumber(value: send.incidentID), "rule": send.rule.rawValue,
                    "workload": send.workload.map { $0 as Any } ?? NSNull(), "kind": send.kind.rawValue,
                    "adapter": send.adapter, "argv": send.argv, "message": send.stdin])
        guard !dryRun else {
            return [IncidentEvent(incidentID: send.incidentID, ts: now, kind: send.eventKind,
                                  detail: ["adapter": .string(send.adapter), "dry_run": .bool(true),
                                           "message": .string(send.kind.rawValue)])]
        }
        let retry = config.retrySeconds
        sendQueue.async { [weak self] in self?.run(send, retrySeconds: retry) }
        return []
    }

    /// Runs one send on `sendQueue` and records how it went.
    private func run(_ send: Send, retrySeconds: Double = Defaults.sendRetrySeconds) {
        let result = CommandRunner.run(send.argv, stdin: send.stdin, timeout: Defaults.sendTimeoutSeconds, home: home)
        let now = Date().timeIntervalSince1970
        let ok = result.status == 0 && !result.timedOut
        var detail: [String: DetailValue] = [
            "adapter": .string(send.adapter), "dry_run": .bool(false), "message": .string(send.kind.rawValue),
            "status": .number(Double(result.status)), "attempt": .number(Double(send.attempt)),
        ]
        if !result.stdout.isEmpty { detail["stdout"] = .string(result.stdout) }
        if !result.stderr.isEmpty { detail["stderr"] = .string(result.stderr) }
        if result.timedOut { detail["timed_out"] = .bool(true) }
        persist([], [IncidentEvent(incidentID: send.incidentID, ts: now, kind: ok ? send.eventKind : .sendFailed, detail: detail)])
        if send.adapter == "owner" {
            lock.lock()
            if ok {
                ownerFailing = false
            } else {
                ownerFailing = true
                if send.attempt <= Defaults.ownerRetries {
                    var again = send
                    again.attempt += 1
                    ownerPending.append(again)
                }
            }
            lock.unlock()
            return
        }
        guard !ok else { return }
        if send.attempt == 1 {
            var again = send
            again.attempt = 2
            sendQueue.asyncAfter(deadline: .now() + retrySeconds) { [weak self] in self?.run(again, retrySeconds: retrySeconds) }
        } else {
            for fallback in send.fallback { run(fallback) }
        }
    }

    /// An owner message has failed and not yet gone through (`owner_send=failing` on /health).
    public var ownerSendFailing: Bool {
        lock.lock()
        defer { lock.unlock() }
        return ownerFailing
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
        let argv = [config.notify.t3Path, "thread", "show", "--json", id, "--messages", "0"]
        let home = self.home
        pollQueue.async { [weak self] in
            let result = CommandRunner.run(argv, stdin: nil, timeout: Detector.pollTimeout, home: home)
            let thread = result.status == 0 ? T3Thread.parse(result.stdout) : nil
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

    public func driver(_ key: String) -> (state: String, link: String?)? {
        lock.lock()
        defer { lock.unlock() }
        if let entry = threads[key] {
            guard let thread = entry.thread else { return ("unknown", nil) }
            return (thread.running ? "active" : "idle", thread.link)
        }
        if goneSince[key] != nil { return ("gone", nil) }
        return nil
    }
}

public enum LoadmonPorts {
    public static let live = 18746
}
