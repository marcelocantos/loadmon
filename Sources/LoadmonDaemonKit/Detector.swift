// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Runs the rules and the incident state machine at each fold, keeps the history they need,
/// polls T3 for driver state, and logs (in observe mode) what would be sent.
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

    public init(configFile: ConfigFile, development: Bool, home: String, dataDirectory: String, ncpu: Int,
                ramBytes: UInt64, tickSeconds: Double, stored: (open: [Incident], lastResolved: [Incident], nextID: Int64),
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

        lock.lock()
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

        let input = RuleInput(now: now, samples: samples, folds: folds, kinds: batch.liveKinds, drivers: drivers,
                              ncpu: ncpu, ramBytes: ramBytes, tickSeconds: tickSeconds, rules: config.rules,
                              scope: config.scope, dev: config.dev, levelSince: levelSince)
        let evaluation = Rules.evaluate(input)
        system = evaluation.system
        if evaluation.system.level == .ok {
            levelSince = nil
        } else if levelSince == nil {
            levelSince = now
        }
        loaded = evaluation.loaded
        let threadsNow = threads
        var step = book.step(now: now, evaluation: evaluation, live: live, tellable: { key in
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
            if let key = incident.workload, titles[key] == nil { titles[key] = title(key) }
            events.append(deliver(message, incident: incident, now: now, config: config))
        }
        let toPoll = pollCandidates(now: now)
        lock.unlock()

        persist(step.changed, events)
        for key in toPoll { poll(key, config: config) }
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

    /// In phase 4 every message is a dry run: a line in notify.log and an event.
    private func deliver(_ message: Outgoing, incident: Incident, now: Double, config: DaemonConfig) -> IncidentEvent {
        let key = incident.workload ?? ""
        let thread = threads[key]?.thread
        let context = MessageText.Context(incident: incident, system: system, workloadTitle: titles[key] ?? thread?.title ?? "",
                                          threadLink: thread?.link, now: now)
        var line: [String: Any] = [
            "ts": now,
            "dry_run": true,
            "incident": NSNumber(value: incident.id),
            "rule": incident.rule.rawValue,
            "workload": incident.workload.map { $0 as Any } ?? NSNull(),
            "kind": message.kind.rawValue,
        ]
        let adapter: String
        let eventKind: EventKind
        if message.toOwner {
            adapter = "owner"
            eventKind = .owner
            let owner = MessageText.owner(context, kind: message.kind, reason: message.reason)
            line["argv"] = [config.notify.blurterPath, "send", "--app", "loadmon", "--severity", message.kind.rawValue,
                            "--subject", owner.subject, "--body", "-", "--key", MessageText.ownerKey(incident, suffix: message.keySuffix),
                            "--link", "http://127.0.0.1:\(LoadmonPorts.live)/v1/incidents/\(incident.id)"]
            line["message"] = owner.body
        } else {
            eventKind = message.kind == .reminder ? .remind : .notify
            let text = message.kind == .reminder ? MessageText.reminder(context) : MessageText.notice(context)
            if key.hasPrefix("t3:") {
                adapter = "t3"
                line["argv"] = [config.notify.t3Path, "thread", "send", "--json", String(key.dropFirst(3)), "-"]
            } else {
                adapter = "command"
                let sub = key.dropFirst("owner:".count).split(separator: ":").first.map(String.init) ?? ""
                let id = key.split(separator: ":").dropFirst(2).joined(separator: ":")
                line["argv"] = (config.notify.commands[sub] ?? []).map { $0 == "{id}" ? id : $0 }
            }
            line["message"] = text
        }
        line["adapter"] = adapter
        log.append(line)
        return IncidentEvent(incidentID: incident.id, ts: now, kind: eventKind,
                             detail: ["adapter": .string(adapter), "dry_run": .bool(true), "message": .string(message.kind.rawValue)])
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
