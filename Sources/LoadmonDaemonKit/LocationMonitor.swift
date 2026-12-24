// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// What the detector knows about projects at a fold, for `LocationMonitor.fold`.
public struct LocationContext: Sendable {
    /// Projects in a run, with when the run started.
    public var active: [String: Double] = [:]
    /// Completed and running runs, for blaming a shared location's growth.
    public var runs: [RunSpan] = []
    /// Every project the detector knows.
    public var projects: [String] = []
    /// The processes of each project's live workloads: pid and executable name.
    public var processes: [String: [(pid: Int32, name: String)]] = [:]

    public init() {}
}

/// The IO side of section 25: loads the spec, resolves and walks locations, collects
/// candidates, and polls spyder. Walks, commands and fetches run on one background queue,
/// one at a time. The detector reads `alerts()` at each fold.
public final class LocationMonitor: @unchecked Sendable {
    public static let resolveSeconds = 3600.0
    /// The location book is small and saved hourly; the candidate book (up to about 1 MB) every six
    /// hours, so it stays a small part of the write budget (section 25.5).
    public static let saveSeconds = 3600.0
    public static let candidateSaveSeconds = 21600.0
    public static let commandTimeout = 15.0
    public static let fetchTimeout = 15.0
    static let stateKey = "locations_state"
    static let candidatesKey = "location_candidates"

    public struct Resolved: Sendable {
        public var entry: LocationEntry
        public var paths: [String]
        public var error: String?
    }

    public struct SpyderStatus: Sendable {
        public var inventory: SpyderInventory?
        public var fetchedAt: Double?
        public var error: String?
    }

    /// Who asked spyder for a leased device (🎯T64). Each part may be absent, and an older spyder sends none.
    struct LeaseRequester: Equatable, Sendable {
        let pid: Int32?
        let threadID: String?
        let name: String?

        static func parse(_ value: Any?) -> LeaseRequester? {
            guard let object = value as? [String: Any] else { return nil }
            let thread = (object["t3_thread_id"] as? String).map { TextSafety.clean($0) }.flatMap { $0.isEmpty ? nil : $0 }
            let name = (object["name"] as? String).map { TextSafety.clean($0) }.flatMap { $0.isEmpty ? nil : $0 }
            let requester = LeaseRequester(pid: SimulatorLease.pid(object["pid"]), threadID: thread, name: name)
            return requester.pid == nil && thread == nil && name == nil ? nil : requester
        }
    }

    struct SimulatorLease: Sendable {
        /// Spyder's free-form owner string. Empty when a lease names only its requester.
        let owner: String
        let project: String?
        let expires: Double
        let requester: LeaseRequester?
        /// The emulator's own pid, for an Android lease that does not name its AVD.
        let pid: Int32?

        static func pid(_ value: Any?) -> Int32? {
            guard let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let pid = Int32(exactly: number.int64Value), pid > 0 else { return nil }
            return pid
        }

        /// Leases by the device's workload key: `sim:<udid>`, `emu:<avd>`, or `pid:<n>` for an Android
        /// lease that names only the emulator's pid (matched to a workload later).
        static func parse(_ data: Data) -> [String: SimulatorLease] {
            guard data.count <= 256 * 1024,
                  let envelope = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  envelope["isError"] as? Bool != true,
                  let content = envelope["content"] as? [[String: Any]],
                  let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String,
                  let body = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
                  let leases = body["leases"] as? [[String: Any]] else { return [:] }
            return Dictionary(leases.compactMap { row in
                // Spyder's emulator boot record (`descriptive`) has no TTL and a zero `expires_at`:
                // it stands until spyder drops it, so it never expires here.
                let descriptive = row["descriptive"] as? Bool == true
                guard row["pending"] as? Bool != true,
                      let expires = descriptive ? .infinity : SpyderInventory.time(row["expires_at"]) else { return nil }
                let owner = (row["owner"] as? String).map { TextSafety.clean($0) } ?? ""
                let requester = LeaseRequester.parse(row["requester"])
                guard !owner.isEmpty || requester != nil else { return nil }
                let pid = pid(row["pid"])
                let key: String
                if let raw = row["udid"] as? String, let id = UUID(uuidString: raw) {
                    key = DeviceWorkload.simulatorPrefix + id.uuidString.lowercased()
                } else if let avd = (row["avd"] as? String).map({ TextSafety.clean($0) }), !avd.isEmpty {
                    key = DeviceWorkload.emulatorKey(avd: avd)
                } else if let pid {
                    key = pidKeyPrefix + String(pid)
                } else {
                    return nil
                }
                return (key, SimulatorLease(owner: owner, project: (row["project"] as? String).map { TextSafety.clean($0) },
                                            expires: expires, requester: requester, pid: pid))
            }, uniquingKeysWith: { first, _ in first })
        }

        static let pidKeyPrefix = "pid:"
    }

    public struct FetchFailure: Error, Sendable {
        public var text: String
        public init(_ text: String) { self.text = text }
    }

    struct Saved: Codable {
        var states: [String: LocationState]
        var alerts: [String: RetainedAlert]
        var spyderAlerts: [String: RetainedAlert]
        var lastChanged: [String: Double]?
    }

    private let configFile: ConfigFile
    private let home: String
    private let dataDirectory: String
    private let resolver: ProjectResolver
    private let walk: @Sendable (String) -> UInt64?
    private let runCommand: @Sendable ([String]) -> String?
    private let fetch: @Sendable (String) -> Result<Data, FetchFailure>
    private let openFiles: @Sendable (Int32) -> [String]
    private let load: (String) -> String?
    private let save: @Sendable (String, String) -> Void
    private let watchRoot: String
    /// Utility, with throttled disk reads in its walks: at background QoS a host at a load average
    /// in the hundreds left the spec unresolved for minutes (🎯T2.11).
    private let queue = DispatchQueue(label: "com.marcelocantos.loadmon.locations", qos: .utility)
    /// Spyder's polls are quick HTTP calls. On `queue` they waited behind walks that can take
    /// half an hour, and leased devices stopped folding into their requesters (🎯T64).
    private let spyderQueue = DispatchQueue(label: "com.marcelocantos.loadmon.spyder", qos: .utility)
    private let lock = NSLock()

    private var spec = LocationSpec()
    private var specKey: String?
    private var specPresent = false
    private var specError: String?
    private var specPath = ""
    private var resolved: [String: Resolved] = [:]
    private var resolvedAt = -Double.infinity
    private var resolving = false
    private var book = LocationBook()
    private var candidates = CandidateBook()
    private var spyder = SpyderStatus()
    private var simulatorLeases: [String: SimulatorLease] = [:]
    private var simulatorLeasesAt = -Double.infinity
    private static let simulatorLeasePollSeconds = 60.0
    /// How long a lease reading stays current. The poll rides the location fold, which runs about
    /// every two minutes, so twice the poll interval dropped the leases between most polls (🎯T64).
    private static let simulatorLeaseStaleSeconds = 5 * simulatorLeasePollSeconds
    private var spyderAlerts: [String: RetainedAlert] = [:]
    private var inFlight = Set<String>()
    private var watch: DirectoryWatch?
    private var lastRuns: [RunSpan] = []
    private var savedAt: Double
    private var candidatesSavedAt: Double
    private var droppedEvents = 0
    /// CPU spent in `fold` since start, and how many folds: the cost of watching (🎯T5).
    private var foldCPUNs: UInt64 = 0
    private var foldCount = 0
    private var candidateScanAt = -Double.infinity
    public static let candidateScanSeconds = 600.0
    /// Matching changes to locations, reading open files, resolving roots (🎯T5).
    private var stageNs: [UInt64] = [0, 0, 0]
    private var stageDirs = 0
    /// When FSEvents last reported a change under each location (🎯T7.8).
    private var lastChanged: [String: Double] = [:]

    public init(configFile: ConfigFile, home: String, dataDirectory: String, resolver: ProjectResolver,
                watchRoot: String? = nil,
                walk: @escaping @Sendable (String) -> UInt64? = { ProjectSize.directory($0) },
                runCommand: (@Sendable ([String]) -> String?)? = nil,
                fetch: (@Sendable (String) -> Result<Data, FetchFailure>)? = nil,
                openFiles: @escaping @Sendable (Int32) -> [String] = { OpenFiles.writing($0) },
                load: @escaping (String) -> String? = { _ in nil },
                save: @escaping @Sendable (String, String) -> Void = { _, _ in }) {
        self.configFile = configFile
        self.home = home
        self.dataDirectory = dataDirectory
        self.resolver = resolver
        self.watchRoot = watchRoot ?? home
        self.walk = walk
        self.runCommand = runCommand ?? { argv in LocationMonitor.command(argv, home: home) }
        self.fetch = fetch ?? { url in LocationMonitor.post(url) }
        self.openFiles = openFiles
        self.load = load
        self.save = save
        savedAt = Date().timeIntervalSince1970
        candidatesSavedAt = savedAt
        let decoder = JSONDecoder()
        if let text = load(LocationMonitor.stateKey), let saved = try? decoder.decode(Saved.self, from: Data(text.utf8)) {
            book = LocationBook(states: saved.states)
            book.restore(saved.alerts)
            spyderAlerts = saved.spyderAlerts
            lastChanged = saved.lastChanged ?? [:]
        }
        if let text = load(LocationMonitor.candidatesKey),
           var saved = try? decoder.decode(CandidateBook.self, from: Data(text.utf8)) {
            saved.keepRoots(home: home)
            candidates = saved
        }
    }

    // MARK: Fold

    public func fold(now: Double, context: LocationContext, hasSimulators: Bool = false) {
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        defer {
            let spent = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- started
            lock.lock()
            foldCPUNs &+= spent
            foldCount += 1
            lock.unlock()
        }
        let config = configFile.config
        let lc = config.locations
        guard lc.enabled else {
            stopWatch()
            return
        }
        reloadSpec(lc)
        let scope = config.scope
        if lc.watch { startWatch() } else { stopWatch() }

        // Gather outside the lock: reading open files and resolving projects touch the kernel and the disk.
        let drained: (paths: Set<String>, dropped: Int) = watch?.drain() ?? ([], 0)
        lock.lock()
        let locationPaths = resolved.flatMap { name, have in have.paths.map { (path: $0, name: name) } }
        lock.unlock()
        let clock = { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) }
        let t0 = clock()
        var touchedLocations = Set<String>()
        for dir in drained.paths {
            for location in locationPaths where !touchedLocations.contains(location.name) && CandidateRoot.covers(location.path, dir) {
                touchedLocations.insert(location.name)
            }
        }
        let t1 = clock()
        var writes: [(project: String, path: String, writer: String)] = []
        if lc.watch {
            var budget = lc.sampleProcesses
            for project in context.active.keys.sorted() {
                for process in context.processes[project] ?? [] {
                    guard budget > 0 else { break }
                    budget -= 1
                    for path in openFiles(process.pid) { writes.append((project, path, process.name)) }
                }
            }
        }
        let t2 = clock()
        let known = context.projects.sorted()
        func excluded(_ dir: String) -> Bool {
            if CandidateRoot.covers(dataDirectory, dir) { return true }
            if known.contains(where: { CandidateRoot.covers($0, dir) }) { return true }
            return resolver.project(dir) != nil
        }
        var memo: [String: String?] = [:]
        func root(_ dir: String) -> String? {
            if let hit = memo[dir] { return hit }
            let found = excluded(dir) ? nil : CandidateRoot.root(dir, home: home)
            memo[dir] = .some(found)
            return found
        }
        var changed = Set<String>()
        for dir in drained.paths { if let r = root(dir) { changed.insert(r) } }
        var bookWrites: [CandidateBook.Write] = []
        for write in writes {
            let dir = (write.path as NSString).deletingLastPathComponent
            if let r = root(dir) { bookWrites.append(CandidateBook.Write(project: write.project, root: r, writer: write.writer)) }
        }

        let t3 = clock()
        lock.lock()
        stageNs[0] &+= t1 &- t0
        stageNs[1] &+= t2 &- t1
        stageNs[2] &+= t3 &- t2
        stageDirs &+= drained.paths.count
        for name in touchedLocations { lastChanged[name] = now }
        droppedEvents += drained.dropped
        lastRuns = context.runs
        if lc.watch, !(changed.isEmpty && bookWrites.isEmpty) {
            candidates.fold(now: now, changed: changed, writes: bookWrites, active: context.active)
        }
        var jobs: [() -> Void] = []
        var spyderJobs: [() -> Void] = []
        if !resolving, now - resolvedAt >= LocationMonitor.resolveSeconds {
            resolving = true
            // Scope covers locations too: a test daemon must not run the owner's tools or walk their caches.
            let entries = spec.entries.filter { entry in
                scope.includes(entry.key) || (entry.project.map { scope.includes(ProjectKey.key($0)) } ?? false)
            }
            jobs.append { [weak self] in self?.resolve(entries) }
        }
        for entry in spec.entries where entry.scope == .shared && scope.includes(entry.key) {
            guard let target = resolved[entry.name], target.error == nil, !target.paths.isEmpty,
                  book.due(entry.name, now: now, config: lc, remeasureSeconds: config.profiles.remeasureSeconds),
                  inFlight.insert(entry.key).inserted else { continue }
            jobs.append { [weak self] in self?.measureLocation(entry, paths: target.paths) }
        }
        // Which candidates to walk changes slowly; scanning them all each fold cost about 60 ms (🎯T5).
        if now - candidateScanAt >= LocationMonitor.candidateScanSeconds {
            candidateScanAt = now
            let covered = coveredRoots()
            for path in candidates.toMeasure(now: now, config: lc, excluding: covered) where inFlight.insert("candidate:" + path).inserted {
                jobs.append { [weak self] in self?.measureCandidate(path) }
            }
        }
        let spyderKeys = [LocationKey.spyderDevices, LocationKey.spyderRuntimes].map(LocationKey.key)
        if lc.spyder.enabled, spyderKeys.contains(where: scope.includes),
           now - (spyder.fetchedAt ?? -Double.infinity) >= lc.spyder.pollSeconds, inFlight.insert("spyder").inserted {
            let url = lc.spyder.url
            let spyderConfig = lc.spyder
            spyderJobs.append { [weak self] in self?.pollSpyder(url, config: spyderConfig) }
        }
        if hasSimulators, lc.spyder.enabled, spyderKeys.contains(where: scope.includes),
           now - simulatorLeasesAt >= Self.simulatorLeasePollSeconds,
           var endpoint = URLComponents(string: lc.spyder.url), endpoint.path.hasSuffix("/sim_inventory"),
           inFlight.insert("simulator-leases").inserted {
            endpoint.path = String(endpoint.path.dropLast("sim_inventory".count)) + "sim_leases"
            let url = endpoint.string ?? ""
            spyderJobs.append { [weak self] in self?.pollSimulatorLeases(url) }
        }
        let persist = now - savedAt >= LocationMonitor.saveSeconds
        let persistCandidates = now - candidatesSavedAt >= LocationMonitor.candidateSaveSeconds
        if persist { savedAt = now }
        if persistCandidates { candidatesSavedAt = now }
        lock.unlock()

        for job in jobs { queue.async(execute: job) }
        for job in spyderJobs { spyderQueue.async(execute: job) }
        if persist || persistCandidates { saveState(candidates: persistCandidates) }
    }

    /// Standing alerts for the rules: shared locations that grew, and spyder's.
    public func alerts() -> [RetainedAlert] {
        lock.lock()
        defer { lock.unlock() }
        return (Array(book.alerts.values) + Array(spyderAlerts.values)).sorted { $0.key < $1.key }
    }

    /// A project's own locations outside its tree, for its size (section 25.2).
    public func projectRoots(_ project: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        return spec.entries.filter { $0.scope == .project && $0.project == project }
            .flatMap { resolved[$0.name]?.paths ?? [] }
    }

    /// Writes the books to the database now (also called at stop).
    public func saveState(candidates includeCandidates: Bool = true) {
        lock.lock()
        let saved = Saved(states: book.states, alerts: book.alerts, spyderAlerts: spyderAlerts, lastChanged: lastChanged)
        let candidateData = includeCandidates ? try? JSONEncoder().encode(candidates) : nil
        lock.unlock()
        if let data = try? JSONEncoder().encode(saved) { save(LocationMonitor.stateKey, String(decoding: data, as: UTF8.self)) }
        if let data = candidateData { save(LocationMonitor.candidatesKey, String(decoding: data, as: UTF8.self)) }
    }

    /// Waits for queued walks, commands and fetches. For tests.
    public func settle() {
        queue.sync {}
        spyderQueue.sync {}
    }

    // MARK: Spec

    private func reloadSpec(_ config: LocationConfig) {
        let path = DaemonConfig.expandTilde(config.specPath, home: home)
        let attributes = try? FileManager.default.attributesOfItem(atPath: path)
        let modified = (attributes?[.modificationDate] as? Date)?.timeIntervalSince1970
        let key = "\(path)|\(modified.map { String($0) } ?? "absent")|\(config.builtin)"
        lock.lock()
        defer { lock.unlock() }
        guard key != specKey else { return }
        specKey = key
        specPath = path
        specPresent = attributes != nil
        let builtins = config.builtin ? LocationSpec.builtins : []
        let ignores = config.builtin ? LocationSpec.builtinIgnores : []
        guard attributes != nil else {
            apply(LocationSpec(entries: builtins, ignores: ignores))
            specError = nil
            return
        }
        do {
            let data = try Data(contentsOf: URL(fileURLWithPath: path))
            apply(try LocationSpec.parse(data, builtins: builtins, builtinIgnores: ignores))
            specError = nil
        } catch {
            // The last good spec stays in force.
            specError = "\(error)"
            fputs("loadmon: \(error)\n", stderr)
        }
    }

    /// Called under `lock`.
    private func apply(_ next: LocationSpec) {
        guard next != spec else { return }
        spec = next
        book.keep(Set(next.entries.filter { $0.scope == .shared }.map(\.name)))
        resolved = resolved.filter { name, have in next.entries.contains { $0 == have.entry && $0.name == name } }
        resolvedAt = -Double.infinity
    }

    // Each job clears its flag in a `defer` that opens its body, so no return path can leave it
    // set; a stuck flag stops the fold from scheduling that job again until restart (🎯T60).
    private func resolve(_ entries: [LocationEntry]) {
        defer { lock.lock(); resolving = false; lock.unlock() }
        var out: [String: Resolved] = [:]
        for entry in entries {
            if let command = entry.command {
                if let line = runCommand(command)?.split(whereSeparator: \.isNewline).first.map(String.init), line.hasPrefix("/") {
                    out[entry.name] = Resolved(entry: entry, paths: LocationMonitor.expand(line, home: home), error: nil)
                } else {
                    out[entry.name] = Resolved(entry: entry, paths: [], error: "`\(command.joined(separator: " "))` gave no path")
                }
            } else if let path = entry.path {
                let paths = LocationMonitor.expand(DaemonConfig.expandTilde(path, home: home), home: home)
                out[entry.name] = Resolved(entry: entry, paths: paths, error: paths.isEmpty ? "nothing at \(path)" : nil)
            }
        }
        // A failed command or path returns before the success write. The flag
        // clear stays in the opening defer, or this return would stick `resolving`.
        if out.values.contains(where: { $0.error != nil }) {
            lock.lock()
            resolved = out.filter { name, have in spec.entries.contains { $0 == have.entry && $0.name == name } }
            resolvedAt = Date().timeIntervalSince1970
            lock.unlock()
            return
        }
        lock.lock()
        resolved = out.filter { name, have in spec.entries.contains { $0 == have.entry && $0.name == name } }
        resolvedAt = Date().timeIntervalSince1970
        lock.unlock()
    }

    /// Existing paths matching a path that may contain `*`.
    static func expand(_ pattern: String, home: String) -> [String] {
        guard pattern.contains("*") || pattern.contains("?") || pattern.contains("[") else {
            return FileManager.default.fileExists(atPath: pattern) ? [pattern] : []
        }
        var result = glob_t()
        defer { globfree(&result) }
        guard glob(pattern, 0, nil, &result) == 0 else { return [] }
        var out: [String] = []
        for index in 0..<Int(result.gl_pathc) {
            if let raw = result.gl_pathv[index] { out.append(String(cString: raw)) }
        }
        return out.sorted()
    }

    // MARK: Walks and fetches (on `queue`)

    private func measureLocation(_ entry: LocationEntry, paths: [String]) {
        defer { lock.lock(); inFlight.remove(entry.key); lock.unlock() }
        let started = Date().timeIntervalSince1970
        var total: UInt64 = 0
        for path in paths {
            guard let bytes = walk(path) else {
                fputs("loadmon: measured location \(entry.name): failed in "
                      + "\(String(format: "%.1f", Date().timeIntervalSince1970 - started)) s\n", stderr)
                return
            }
            total &+= bytes
        }
        let config = configFile.config.locations
        fputs("loadmon: measured location \(entry.name): \(Format.bytes(total)) in "
              + "\(String(format: "%.1f", Date().timeIntervalSince1970 - started)) s\n", stderr)
        lock.lock()
        book.measured(entry, paths: paths, bytes: total, at: started, runs: lastRuns, config: config, home: home)
        lock.unlock()
    }

    private func measureCandidate(_ root: String) {
        defer { lock.lock(); inFlight.remove("candidate:" + root); lock.unlock() }
        let started = Date().timeIntervalSince1970
        guard let bytes = walk(root) else { return }
        lock.lock()
        candidates.measured(root, bytes: bytes, at: started)
        lock.unlock()
    }

    private func pollSpyder(_ url: String, config: SpyderConfig) {
        defer { lock.lock(); inFlight.remove("spyder"); lock.unlock() }
        let now = Date().timeIntervalSince1970
        switch fetch(url) {
        case let .failure(failure):
            lock.lock()
            spyder.fetchedAt = now
            spyder.error = failure.text
            lock.unlock()
            return
        case let .success(data):
            lock.lock()
            defer { lock.unlock() }
            spyder.fetchedAt = now
            do {
                let inventory = try SpyderInventory.parse(data)
                spyder.inventory = inventory
                spyder.error = nil
                spyderAlerts = inventory.alerts(now: now, config: config, standing: spyderAlerts)
            } catch {
                // Unknown is not zero: the alerts that stand keep standing.
                spyder.error = "\(error)"
                return
            }
        }
    }

    private func pollSimulatorLeases(_ url: String) {
        defer { lock.lock(); inFlight.remove("simulator-leases"); lock.unlock() }
        let now = Date().timeIntervalSince1970
        guard case let .success(data) = fetch(url) else {
            lock.lock()
            simulatorLeases = [:]
            simulatorLeasesAt = now
            lock.unlock()
            return
        }
        let leases = SimulatorLease.parse(data)
        lock.lock()
        simulatorLeases = leases
        simulatorLeasesAt = now
        lock.unlock()
    }

    static func command(_ argv: [String], home: String) -> String? {
        var argv = argv
        // A bare name is looked up on the runner's PATH.
        if let first = argv.first, !first.hasPrefix("/") { argv = ["/usr/bin/env"] + argv }
        // Tools a spec names often live in the owner's own bin directories, not just Homebrew's.
        let personal = ["go/bin", ".local/bin", ".cargo/bin", ".bun/bin", ".py/bin", ".npm-global/bin"]
            .map { (home as NSString).appendingPathComponent($0) }
        let result = CommandRunner.run(argv, stdin: nil, timeout: commandTimeout, home: home,
                                       extraPath: personal)
        guard result.status == 0, !result.timedOut else { return nil }
        return result.stdout
    }

    static let spyderAuthHeader = "X-Spyder-Local-Auth"

    /// spyder's owner gate refuses `sim_inventory` and `sim_leases` from a caller that does not show its
    /// local credential: the contents of `$SPYDER_DATA_DIR/local-auth`, else `~/.spyder/local-auth`
    /// (mode 0600). Read at each call, sent only to this Mac, and nil when the file is missing or malformed,
    /// so spyder's own refusal is what the status line shows.
    static func spyderCredential(for url: URL, environment: [String: String] = ProcessInfo.processInfo.environment,
                                 home: String = NSHomeDirectory()) -> String? {
        guard let host = url.host, ["127.0.0.1", "localhost", "::1"].contains(host) else { return nil }
        let base = environment["SPYDER_DATA_DIR"].flatMap { $0.isEmpty ? nil : $0 }
            ?? (home as NSString).appendingPathComponent(".spyder")
        guard let text = try? String(contentsOfFile: (base as NSString).appendingPathComponent("local-auth"), encoding: .utf8)
        else { return nil }
        let credential = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return credential.range(of: "^[0-9a-f]{64}$", options: .regularExpression) == nil ? nil : credential
    }

    static func post(_ url: String) -> Result<Data, FetchFailure> {
        guard let endpoint = URL(string: url) else { return .failure(FetchFailure("bad url \(url)")) }
        var request = URLRequest(url: endpoint, timeoutInterval: fetchTimeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if let credential = spyderCredential(for: endpoint) { request.setValue(credential, forHTTPHeaderField: spyderAuthHeader) }
        request.httpBody = Data("{}".utf8)
        let done = DispatchSemaphore(value: 0)
        var outcome: Result<Data, FetchFailure> = .failure(FetchFailure("no answer"))
        let task = URLSession.shared.dataTask(with: request) { data, response, error in
            defer { done.signal() }
            if let error {
                outcome = .failure(FetchFailure("\(error.localizedDescription)"))
                return
            }
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200, let data else {
                outcome = .failure(FetchFailure(status == 403
                    ? "HTTP 403: spyder wants its local-auth credential (`spyder local-auth`)" : "HTTP \(status)"))
                return
            }
            outcome = .success(data)
        }
        task.resume()
        if done.wait(timeout: .now() + fetchTimeout + 1) == .timedOut {
            task.cancel()
            return .failure(FetchFailure("timed out"))
        }
        return outcome
    }

    // MARK: Watch

    private func startWatch() {
        lock.lock()
        defer { lock.unlock() }
        guard watch == nil else { return }
        watch = DirectoryWatch(root: watchRoot)
    }

    private func stopWatch() {
        lock.lock()
        let old = watch
        watch = nil
        lock.unlock()
        old?.stop()
    }

    // MARK: Reads

    /// Called under `lock`. A root is covered when a resolved location or an ignore entry contains it or sits inside it.
    private func coveredRoots() -> (String) -> Bool {
        let paths = resolved.values.flatMap(\.paths)
        let ignores = spec.ignores.map { DaemonConfig.expandTilde($0.path, home: home) }
        return { root in
            // Covered means a location or ignore contains the root. A location inside a wider root
            // covers only part of it, and the rest is still worth a walk.
            paths.contains { CandidateRoot.covers($0, root) }
                || ignores.contains { CandidateRoot.covers($0, root) || Glob.matches($0, root) }
        }
    }

    public struct CandidateView: Sendable {
        public var candidate: Candidate
        public var listed: Bool
        public var covered: String?
    }

    public struct Snapshot: Sendable {
        public var config: LocationConfig
        public var specPath: String
        public var specPresent: Bool
        public var specError: String?
        public var entries: [(entry: LocationEntry, resolved: Resolved?, state: LocationState?, alert: RetainedAlert?)]
        public var ignores: [IgnoreEntry]
        public var spyder: SpyderStatus
        public var spyderAlerts: [RetainedAlert]
        public var droppedEvents: Int
        public var lastChanged: [String: Double]
        public var foldCPUNs: UInt64
        public var foldCount: Int
        public var stageNs: [UInt64]
        public var callbackNs: UInt64
        public var stageDirs: Int
    }

    public func snapshot() -> Snapshot {
        let config = configFile.config.locations
        lock.lock()
        defer { lock.unlock() }
        let entries = spec.entries.map { entry in
            (entry, resolved[entry.name], book.states[entry.name], book.alerts[entry.name])
        }
        return Snapshot(config: config, specPath: specPath, specPresent: specPresent, specError: specError, entries: entries,
                        ignores: spec.ignores, spyder: spyder, spyderAlerts: spyderAlerts.values.sorted { $0.key < $1.key },
                        droppedEvents: droppedEvents, lastChanged: lastChanged, foldCPUNs: foldCPUNs &+ (watch?.callbackCPUNs ?? 0),
                        foldCount: foldCount, stageNs: stageNs, callbackNs: watch?.callbackCPUNs ?? 0, stageDirs: stageDirs)
    }

    /// What a lease poll would have stored, for tests of the routes that read leases.
    func storeSimulatorLeases(_ leases: [String: SimulatorLease], at time: Double) {
        lock.lock()
        simulatorLeases = leases
        simulatorLeasesAt = time
        lock.unlock()
    }

    func currentSimulatorLeases(now: Double) -> [String: SimulatorLease] {
        lock.lock()
        defer { lock.unlock() }
        guard now - simulatorLeasesAt <= Self.simulatorLeaseStaleSeconds else { return [:] }
        return simulatorLeases.filter { now < $0.value.expires }
    }

    /// Candidates, with which location or ignore entry covers each. `all` includes those that do not qualify.
    public func candidateViews(all: Bool) -> [CandidateView] {
        let config = configFile.config.locations
        lock.lock()
        defer { lock.unlock() }
        let paths = resolved.values.flatMap { have in have.paths.map { ($0, have.entry.name) } }
        let ignores = spec.ignores.map { (DaemonConfig.expandTilde($0.path, home: home), $0.reason) }
        return candidates.roots.values.sorted { $0.root < $1.root }.compactMap { candidate in
            let listed = CandidateBook.qualifies(candidate, config: config)
            guard all || listed else { return nil }
            var covered: String?
            if let hit = paths.first(where: { CandidateRoot.covers($0.0, candidate.root) }) {
                covered = "location " + hit.1
            } else if let hit = ignores.first(where: { CandidateRoot.covers($0.0, candidate.root) || Glob.matches($0.0, candidate.root) }) {
                covered = "ignore: " + hit.1
            } else {
                let inside = paths.filter { CandidateRoot.covers(candidate.root, $0.0) }.map(\.1)
                if !inside.isEmpty { covered = "partly, by location " + Set(inside).sorted().joined(separator: ", ") }
            }
            return CandidateView(candidate: candidate, listed: listed, covered: covered)
        }
    }
}

extension LocationBook {
    /// Alerts saved before a restart stand again until the next walk.
    mutating func restore(_ saved: [String: RetainedAlert]) {
        for (name, alert) in saved where states[name] != nil { setAlert(name, alert) }
    }
}
