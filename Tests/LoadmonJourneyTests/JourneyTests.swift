// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import SQLite3
import Testing

/// Journeys of docs/design.md section 19.3: the real daemon binary, the real kernel and the
/// real API, with only Sentinel's `sen event` stubbed and T3's state a fixture database. Run with `make journey`.

private let enabled = ProcessInfo.processInfo.environment["LOADMON_JOURNEY"] == "1"
/// Each journey's own thread: every test daemon sees every process on the machine, so two
/// journeys running at once must not share a workload.
private func threadID(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }

private func builtBinary(_ name: String) -> URL {
    for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
        let candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
    }
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return repo.appendingPathComponent(".build/debug/\(name)")
}

/// Where the journeys' helper binaries run from, and their working directory: a directory on
/// the internal disk (`$TMPDIR`), whatever volume the checkout is on. A freshly built binary
/// run from, or working in, a removable volume (an external worktree) raises a macOS privacy
/// prompt that nobody answers, and the journey stalls until it times out.
///
/// The directory is new for every test process and removed when it exits. It was named for
/// the pid and never removed, so a later process given the same pid ran the binaries an
/// earlier build had left there.
private let stagedBinaries: URL = {
    let parent = FileManager.default.temporaryDirectory
    sweepAbandonedStaging(in: parent)
    let directory = parent.appendingPathComponent("\(stagingPrefix)\(UUID().uuidString)", isDirectory: true)
    do {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    } catch {
        Issue.record("could not create the journeys' staging directory: \(error)")
    }
    let path = canonical(directory).path
    atexit_b { try? FileManager.default.removeItem(atPath: path) }
    return canonical(directory)
}()

private let stagingPrefix = "loadmon-journey-bin-"
/// A staging directory this old was left by a test process that was killed: no gate runs a day.
private let abandonedStagingSeconds: TimeInterval = 24 * 60 * 60

private func sweepAbandonedStaging(in parent: URL) {
    let fm = FileManager.default
    let entries = (try? fm.contentsOfDirectory(at: parent, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
    for entry in entries where entry.lastPathComponent.hasPrefix(stagingPrefix) {
        guard let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
              Date().timeIntervalSince(modified) > abandonedStagingSeconds else { continue }
        try? fm.removeItem(at: entry)
    }
}

/// The path the kernel reports for a file: `realpath`, which keeps `/private`. Foundation's
/// `resolvingSymlinksInPath` drops it, so `$TMPDIR` would not match a process's executable.
private func canonical(_ url: URL) -> URL {
    guard let resolved = realpath(url.path, nil) else { return url }
    defer { free(resolved) }
    return URL(fileURLWithPath: String(cString: resolved))
}
private let stagingLock = NSLock()

private func binary(_ name: String) -> URL {
    stagingLock.lock()
    defer { stagingLock.unlock() }
    let staged = stagedBinaries.appendingPathComponent(name)
    if !FileManager.default.fileExists(atPath: staged.path) {
        do {
            try FileManager.default.copyItem(at: builtBinary(name), to: staged)
        } catch {
            Issue.record("could not stage \(name) on the internal disk: \(error)")
            return builtBinary(name)
        }
    }
    return staged
}

private func freePort() -> UInt16 {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    defer { close(fd) }
    var addr = sockaddr_in()
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_addr.s_addr = inet_addr("127.0.0.1")
    addr.sin_port = 0
    var length = socklen_t(MemoryLayout<sockaddr_in>.size)
    withUnsafeMutablePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = bind(fd, $0, length) }
    }
    withUnsafeMutablePointer(to: &addr) { pointer in
        pointer.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = getsockname(fd, $0, &length) }
    }
    return UInt16(bigEndian: addr.sin_port)
}

/// One development daemon with its own data directory and stubbed outbound commands.
private final class Journey {
    let root: URL
    let port: UInt16
    let stubLog: URL
    var daemon: Process?

    /// `thread`: the one T3 thread this journey's daemon may consider (its `scope.only`).
    /// `scope`: further `scope.only` globs, such as a test project's key. `{root}` stands for
    /// this journey's directory as the kernel reports it, so parallel journeys stay apart.
    init(config: [String: Any], thread: String = threadID(0), scope: [String] = []) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-journey-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        port = freePort()
        stubLog = root.appendingPathComponent("stub.log")
        // T3's state directory: this journey's thread, idle, as T3 Code's tables hold it (🎯T31).
        let state = root.appendingPathComponent("t3-state")
        try FileManager.default.createDirectory(at: state, withIntermediateDirectories: true)
        try "5181b969-5fe9-4f81-9157-c18f97ebedb1\n".write(to: state.appendingPathComponent("environment-id"),
                                                          atomically: true, encoding: .utf8)
        var db: OpaquePointer?
        guard sqlite3_open(state.appendingPathComponent("statev2.sqlite").path, &db) == SQLITE_OK else {
            sqlite3_close(db)
            throw POSIXError(.EIO)
        }
        let schema = """
            PRAGMA journal_mode = WAL;
            CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL,
              archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL DEFAULT '{}');
            CREATE TABLE orchestration_v2_projection_runs (run_id TEXT PRIMARY KEY, thread_id TEXT NOT NULL,
              ordinal INTEGER NOT NULL, status TEXT NOT NULL);
            INSERT INTO orchestration_v2_projection_threads (thread_id, title) VALUES ('\(thread)', 'journey');
            INSERT INTO orchestration_v2_projection_runs VALUES ('run-1', '\(thread)', 1, 'completed');
            """
        let created = sqlite3_exec(db, schema, nil, nil, nil)
        sqlite3_close(db)
        guard created == SQLITE_OK else { throw POSIXError(.EIO) }
        // The stub records its argv and stdin.
        let stub = root.appendingPathComponent("stub")
        // Each call writes its record in one append, so concurrent calls do not interleave.
        let script = """
            #!/bin/sh
            log='\(stubLog.path)'
            record=$(mktemp "${TMPDIR:-/tmp}/journey-stub.XXXXXX")
            printf 'argv:' >> "$record"
            for a in "$@"; do printf ' %s' "$a" >> "$record"; done
            printf '\\n' >> "$record"
            cat >> "$record"
            printf '\\n--\\n' >> "$record"
            cat "$record" >> "$log"; rm -f "$record"
            """
        try script.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        var full = config
        var timing: [String: Any] = ["tick_seconds": 1, "fold_seconds": 5]
        for (key, value) in config["timing"] as? [String: Any] ?? [:] { timing[key] = value }
        full["timing"] = timing
        // The host's own memory pressure is not the journey's: pinned `ok`, the memory rule names
        // a process only by its footprint, so a loaded host cannot open incidents a journey does
        // not expect against its burner. A journey may pin something else.
        var dev: [String: Any] = ["force_memory_state": "ok"]
        dev.merge(config["dev"] as? [String: Any] ?? [:]) { _, configured in configured }
        full["dev"] = dev
        let real = realpath(root.path, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? root.path
        full["scope"] = ["only": ["t3:\(thread)"] + scope.map { $0.replacingOccurrences(of: "{root}", with: real) }]
        // Keep location lookups off the owner's spec, filesystem watch, and Spyder service.
        var locations: [String: Any] = ["spec": "{root}/locations.json", "builtin": false, "watch": false,
                                        "spyder": ["enabled": false]]
        locations.merge(full["locations"] as? [String: Any] ?? [:]) { _, configured in configured }
        if let spec = locations["spec"] as? String {
            locations["spec"] = spec.replacingOccurrences(of: "{root}", with: real)
        }
        full["locations"] = locations
        // The stub stands in for Sentinel's `sen`.
        full["t3_state"] = state.path
        full["sen_path"] = stub.path
        let data = try JSONSerialization.data(withJSONObject: full, options: [.sortedKeys])
        try data.write(to: root.appendingPathComponent("config.json"))
    }

    /// `walk`: the volume census walks this directory instead of being off.
    func start(walk: URL? = nil) throws {
        let process = Process()
        process.executableURL = binary("loadmon-api")
        process.currentDirectoryURL = root
        // --data-dir isolates the database and disables background collection
        // from the router. Home-relative lookups (including LaunchAgents)
        // must also see only this journey's fixtures.
        process.environment = ProcessInfo.processInfo.environment.merging(
            ["HOME": root.path, "CFFIXED_USER_HOME": root.path]) { _, fixture in fixture }
        process.arguments = ["--addr", "127.0.0.1:\(port)", "--data-dir", root.path]
            + (walk.map { ["--disk-walk-root", $0.path, "--census-request-gap", "0"] } ?? ["--no-disk-walk"])
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: {
            let url = root.appendingPathComponent("daemon.log")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return url
        }())
        try process.run()
        daemon = process
        #expect(waitUntil(60) { self.get("/health")?.hasPrefix("ok ") == true }, "the daemon did not come up: \(daemonLog)")
    }

    func stop() {
        halt()
        try? FileManager.default.removeItem(at: root)
    }

    /// Stops the daemon (SIGTERM, so it writes what it buffered) and keeps its data.
    func halt() {
        if let daemon, daemon.isRunning {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        daemon = nil
    }

    func get(_ path: String) -> String? {
        guard let url = URL(string: "http://127.0.0.1:\(port)\(path)") else { return nil }
        let done = DispatchSemaphore(value: 0)
        var text: String?
        URLSession.shared.dataTask(with: url) { data, response, _ in
            if (response as? HTTPURLResponse)?.statusCode == 200, let data { text = String(decoding: data, as: UTF8.self) }
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + requestSeconds)
        return text
    }

    func object(_ path: String) -> [String: Any]? {
        get(path).flatMap { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) as? [String: Any] }
    }

    func incidents(all: Bool) -> [[String: Any]] {
        object("/v1/incidents?state=\(all ? "all" : "open")")?["incidents"] as? [[String: Any]] ?? []
    }

    func ctl(_ arguments: [String], environment: [String: String] = [:]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = binary("loadmonctl")
        process.currentDirectoryURL = stagedBinaries
        process.arguments = ["--addr", "127.0.0.1:\(port)"] + arguments
        process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    /// The stub's calls whose argv starts with `prefix`, each with the stdin it was given.
    func calls(_ prefix: String) -> [String] {
        stubText.components(separatedBy: "\n--\n").compactMap { record -> String? in
            guard let start = record.range(of: "argv: \(prefix)") else { return nil }
            return String(record[start.lowerBound...])
        }
    }

    func post(_ path: String, _ body: String, headers: [String: String]) -> Int {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = "POST"
        request.httpBody = Data(body.utf8)
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let done = DispatchSemaphore(value: 0)
        var status = 0
        URLSession.shared.dataTask(with: request) { _, response, _ in
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        _ = done.wait(timeout: .now() + requestSeconds)
        return status
    }

    /// The hints Sentinel was sent, as `kind id`.
    var hints: [String] {
        stubText.split(separator: "\n").compactMap { line -> String? in
            let prefix = "argv: event --source loadmon --kind "
            guard line.hasPrefix(prefix) else { return nil }
            return line.dropFirst(prefix.count).replacingOccurrences(of: " --id ", with: " ")
        }
    }

    /// True once the daemon has committed a fold, which is when its detector has evaluated at
    /// least once: a change of the disk level before that is its first reading, not a change.
    var hasFolded: Bool {
        guard let line = get("/health"), let range = line.range(of: " rows=") else { return false }
        return (Int(line[range.upperBound...].prefix { $0.isNumber }) ?? 0) > 0
    }

    var daemonLog: String { (try? String(contentsOf: root.appendingPathComponent("daemon.log"), encoding: .utf8)) ?? "" }

    var stubText: String { (try? String(contentsOf: stubLog, encoding: .utf8)) ?? "" }
}

/// Every deadline below is the one that holds on a quiet host. A host at a load average of
/// several hundred schedules the daemon, its folds and the test's own processes late, so a
/// deadline is stretched by this factor. A condition is polled, so a quiet host still returns
/// the moment it holds; the factor only bounds how long a broken product is waited for.
private let loadStretch = 4.0
/// An API call on a loaded host can take far longer than on a quiet one before it answers.
private let requestSeconds = 30.0

private func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = ProcessInfo.processInfo.systemUptime + seconds * loadStretch
    while ProcessInfo.processInfo.systemUptime < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return condition()
}

private func burn(_ arguments: [String], environment: [String: String], in directory: URL? = nil) throws -> Process {
    let process = Process()
    process.executableURL = binary("loadmon-burn")
    process.arguments = arguments
    process.currentDirectoryURL = directory ?? stagedBinaries
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    return process
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyNetworkSignedOutLeavesTheMonitorRunning() throws {
    let journey = try Journey(config: ["locations": ["enabled": false]])
    defer { journey.stop() }
    try journey.start()
    let report = try #require(journey.object("/v1/network/devices"))
    #expect(report["problem"] as? String == "Not signed in to the router")
    #expect((report["devices"] as? [Any])?.isEmpty == true)
    #expect(journey.get("/health")?.hasPrefix("ok ") == true)
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyRejectsOutOfRangeTimestampsAndKeepsServing() async throws {
    let journey = try Journey(config: ["locations": ["enabled": false]])
    defer { journey.stop() }
    try journey.start()
    let processSamples = "/v1/processes/00000001-0000-0000-0000-000100000000/samples"
    let workloadSeries = "/v1/workloads/svc:worker/series"
    let queries = [
        "/v1/samples?to=1e20",
        "/v1/samples?to=-9223372036854775808",
        "/v1/samples?from=-1e20",
        "\(processSamples)?from=-1e20",
        "\(workloadSeries)?from=-1e20",
        "\(workloadSeries)?from=1&to=1e20",
        "\(workloadSeries)?to=1e20",
    ]
    for path in queries {
        let url = try #require(URL(string: "http://127.0.0.1:\(journey.port)\(path)"))
        let result = try? await URLSession.shared.data(from: url)
        let status = (result?.1 as? HTTPURLResponse)?.statusCode
        try #require(status == 400, "\(path) yielded HTTP \(status.map(String.init) ?? "no response"); \(journey.daemonLog)")
    }
    let valid = try #require(journey.object("/v1/samples?from=1.9&to=5.1"))
    #expect(valid["from"] as? Int == 1)
    #expect(valid["to"] as? Int == 5)
    #expect(journey.get("/health")?.hasPrefix("ok ") == true)
}

/// Journeys 1 and 2: a stamped burner opens a `cpu_runaway` incident, Sentinel is hinted and
/// no one else is told, and the incident resolves when the burner exits.
@Test(.enabled(if: enabled), .timeLimit(.minutes(12)))
func journeyDetectHintAndResolve() throws {
    let thread = threadID(1)
    let journey = try Journey(config: [
        // cpu_runaway wants the threshold in every fold of its window. A host at a load average of
        // hundreds gives each runnable thread a few thousandths of a core, so the burner has many
        // threads and the threshold is a fraction of a core: 32 threads at a load of 1000 still
        // get about half a core between them, and on a quiet host they get all of it.
        "rules": ["cpu_runaway": ["cores": 0.2, "seconds": 20], "clear_after_seconds": 5],
    ], thread: thread)
    defer { journey.stop() }
    try journey.start()
    let key = "t3:\(thread)"
    let burner = try burn(["--cpu", "32", "--seconds", "900"], environment: ["T3CODE_THREAD_ID": thread])
    defer { if burner.isRunning { burner.terminate() } }

    // The caller's own workload resolves through its stamp.
    let me = try journey.ctl(["me"], environment: ["T3CODE_THREAD_ID": thread])
    #expect(me.status == 0)
    #expect(me.output.trimmingCharacters(in: .whitespacesAndNewlines) == key)

    var incident: [String: Any]?
    try #require(waitUntil(90) {
        incident = journey.incidents(all: false).first { $0["workload"] as? String == key && $0["rule"] as? String == "cpu_runaway" }
        return incident != nil
    }, "no cpu_runaway incident for \(key); workload: \(journey.get("/v1/workloads/\(key)?window=60") ?? "")")
    let id = (incident?["id"] as? NSNumber)?.intValue ?? 0
    #expect(incident?["state"] as? String == "open")
    #expect(waitUntil(20) { journey.get("/health")?.contains("incidents=1") == true }, "health: \(journey.get("/health") ?? "none")")
    let health = journey.object("/v1/health")
    #expect(health?["state"] as? String == "ok" && health?["config_ok"] as? Bool == true)
    #expect(waitUntil(15) { journey.hints.contains("incident.opened \(id)") }, "Sentinel was not hinted: \(journey.stubText)")
    #expect(waitUntil(10) {
        ((journey.object("/v1/health")?["sentinel_hints"] as? [String: Any])?["sent"] as? NSNumber)?.intValue ?? 0 >= 1
    })
    // The ack and escalate routes are gone: Loadmon takes no instructions about incidents.
    #expect(journey.post("/v1/incidents/\(id)/ack", #"{"for_seconds": 60, "reason": "x"}"#,
                         headers: ["Content-Type": "application/json", "X-Loadmon": "1"]) == 405)

    // loadmonctl sees it, with its evidence.
    let listed = try journey.ctl(["incidents"])
    #expect(listed.status == 0)
    #expect(listed.output.contains(key))
    let shown = try journey.ctl(["incident", "\(id)", "--json"])
    #expect(shown.status == 0)
    let detail = (try? JSONSerialization.jsonObject(with: Data(shown.output.utf8))) as? [String: Any]
    let processes = (detail?["evidence"] as? [String: Any])?["processes"] as? [[String: Any]] ?? []
    #expect(processes.contains { ($0["pid"] as? NSNumber)?.int32Value == burner.processIdentifier })
    let pressure = try journey.ctl(["pressure"])
    #expect([0, 1, 2].contains(pressure.status))
    #expect(try journey.ctl(["workload", key]).status == 0)
    #expect(try journey.ctl(["incident", "99999"]).status == 3)

    // Journey 2: Loadmon tells no one but Sentinel, and starts no `t3`. The driver poll is
    // live: the thread's state is read from T3's database, which says idle (🎯T31).
    #expect(waitUntil(20) {
        let rows = journey.object("/v1/workloads?window=60")?["workloads"] as? [[String: Any]] ?? []
        let driver = rows.first { $0["key"] as? String == key }?["driver"] as? [String: Any]
        return driver?["state"] as? String == "idle" && driver?["title"] as? String == "journey"
    }, "T3's state was never read: \(journey.get("/v1/workloads?window=60") ?? "")")
    for line in journey.stubText.split(separator: "\n") where line.hasPrefix("argv:") {
        #expect(line.hasPrefix("argv: event --source loadmon --kind "), "a stub ran with \(line)")
    }

    // Stop the burner: the workload ends and the incident resolves.
    burner.terminate()
    burner.waitUntilExit()
    #expect(waitUntil(60) {
        journey.incidents(all: true).first { ($0["id"] as? NSNumber)?.intValue == id }?["state"] as? String == "resolved"
    }, "incident \(id) did not resolve")
    #expect(journey.incidents(all: false).isEmpty)
    #expect(waitUntil(15) { journey.hints.contains("incident.closed \(id)") }, "no closing hint: \(journey.hints)")
}

/// A change of the disk level is a hint to Sentinel; a level that holds is not.
@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyADiskLevelChangeHintsSentinel() throws {
    // Pinned at ok, not the host's own level, which moves with other work's write bursts and
    // would itself be a change (and a hint) during the journey.
    let journey = try Journey(config: ["dev": ["force_disk_state": "ok"]])
    defer { journey.stop() }
    try journey.start()
    // Two folds at ok, then force it low.
    try #require(waitUntil(30) { journey.hasFolded }, "no fold was committed: \(journey.daemonLog)")
    Thread.sleep(forTimeInterval: 12)
    let path = journey.root.appendingPathComponent("config.json")
    var object = (try JSONSerialization.jsonObject(with: Data(contentsOf: path))) as? [String: Any] ?? [:]
    let forced = "low"
    object["dev"] = ["force_disk_state": forced, "force_memory_state": "ok"]
    try JSONSerialization.data(withJSONObject: object).write(to: path)
    // The hint is sent on the next fold, which can be almost a minute away.
    #expect(waitUntil(70) { journey.hints.contains("disk.level \(forced)") }, "no disk hint: \(journey.stubText)")
    Thread.sleep(forTimeInterval: 12)
    #expect(journey.hints.filter { $0.hasPrefix("disk.level") } == ["disk.level \(forced)"], "\(journey.hints)")
}

/// A disk level that gets worse starts a fresh census, so an alert is not read against
/// yesterday's (🎯T11).
@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyAWorseDiskLevelStartsACensus() throws {
    // The level starts pinned at ok: the host's own level moves with other work's write bursts,
    // so reading it and forcing the next level up raced it on a loaded host.
    let journey = try Journey(config: ["dev": ["force_disk_state": "ok"]])
    defer { journey.stop() }
    let tree = journey.root.appendingPathComponent("walked/a")
    try FileManager.default.createDirectory(at: tree, withIntermediateDirectories: true)
    try Data(count: 1 << 20).write(to: tree.appendingPathComponent("blob"))
    try journey.start(walk: journey.root.appendingPathComponent("walked"))
    func measuredAt() -> Double? {
        let census = (journey.object("/v1/overview")?["disk"] as? [String: Any])?["census"] as? [String: Any]
        return (census?["measured_at"] as? NSNumber)?.doubleValue
    }
    #expect(waitUntil(20) { measuredAt() != nil }, "no census at start: \(journey.daemonLog)")
    let first = measuredAt() ?? 0
    try #require(waitUntil(30) { journey.hasFolded }, "no fold was committed: \(journey.daemonLog)")
    Thread.sleep(forTimeInterval: 12)
    let path = journey.root.appendingPathComponent("config.json")
    var object = (try JSONSerialization.jsonObject(with: Data(contentsOf: path))) as? [String: Any] ?? [:]
    let forced = "low"
    object["dev"] = ["force_disk_state": forced, "force_memory_state": "ok"]
    try JSONSerialization.data(withJSONObject: object).write(to: path)
    #expect(waitUntil(30) { (measuredAt() ?? 0) > first }, "no census after the level rose: \(journey.daemonLog)")
    #expect(journey.daemonLog.contains("volume census started (disk level \(forced))"), "\(journey.daemonLog)")
    // The pressure route carries both projections and names the one the level used.
    let disk = journey.object("/v1/pressure")?["disk"] as? [String: Any]
    #expect(disk?["projection"] as? String == "hour")
    #expect((disk?["burst"] as? [String: Any])?["projection_seconds"] as? NSNumber == 300)
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyRestartKeepsTheLastDiskCensus() throws {
    let journey = try Journey(config: [:])
    defer { journey.stop() }
    let walked = journey.root.appendingPathComponent("walked")
    try FileManager.default.createDirectory(at: walked, withIntermediateDirectories: true)
    try Data(repeating: 0x5a, count: 1 << 20).write(to: walked.appendingPathComponent("first"))
    try journey.start(walk: walked)
    try #require(waitUntil(20) { journey.daemonLog.contains("volume census settled") })
    let before = try #require(journey.object("/v1/directories/problems"))
    let measuredAt = try #require(before["measured_at"] as? Double)
    journey.halt()

    // A repeat walk would count a different tree and set a new timestamp.
    try Data(repeating: 0x5a, count: 2 << 20).write(to: walked.appendingPathComponent("second"))
    try journey.start(walk: walked)
    try #require(waitUntil(10) { journey.daemonLog.contains("restored volume census") })
    let after = try #require(journey.object("/v1/directories/problems"))
    #expect(after["measured_at"] as? Double == measuredAt)
    // The disk tree replays what changed while the daemon was down (section 16.3), so the
    // bytes may already include "second"; they never go back.
    #expect(((after["bytes"] as? NSNumber)?.uint64Value ?? 0) >= ((before["bytes"] as? NSNumber)?.uint64Value ?? 0))
    #expect(after["scanning"] as? Bool == false)
    #expect(!journey.daemonLog.contains("volume census started"))
}

/// Journey 5 (section 19.3): a write under the walked tree shows in the growth window from
/// FSEvents alone, with no popover and no root helper; a restart resumes the saved tree from
/// its event id without walking, and replays a write made while it was down.
@Test(.enabled(if: enabled), .timeLimit(.minutes(15)))
func journeyTheDiskTreeKeepsGrowthCurrentAndSurvivesARestart() throws {
    let journey = try Journey(config: [:])
    defer { journey.stop() }
    let walked = journey.root.appendingPathComponent("walked")
    try FileManager.default.createDirectory(at: walked, withIntermediateDirectories: true)
    try Data(repeating: 0x5a, count: 1 << 20).write(to: walked.appendingPathComponent("first"))
    try journey.start(walk: walked)
    try #require(waitUntil(20) { journey.daemonLog.contains("disk tree built") })

    // The disk is nearly full on this host, so the journey writes 256 MiB, not 2 GiB.
    let job = walked.appendingPathComponent("job/out")
    try FileManager.default.createDirectory(at: job, withIntermediateDirectories: true)
    let blob = Data(repeating: 0x5a, count: 256 << 20)
    try blob.write(to: job.appendingPathComponent("blob"))
    func grown() -> (window: Double, paths: [String])? {
        guard let growth = journey.object("/v1/directories/growth"),
              let tree = growth["tree"] as? [String: Any] else { return nil }
        var paths: [String] = []
        var stack = [tree]
        while let node = stack.popLast() {
            if let path = node["path"] as? String { paths.append(path) }
            stack.append(contentsOf: node["children"] as? [[String: Any]] ?? [])
        }
        return ((growth["window_seconds"] as? NSNumber)?.doubleValue ?? 0, paths)
    }
    #expect(waitUntil(120) { grown()?.paths.contains { $0.hasSuffix("/walked/job/out") } == true },
            "growth never named the directory: \(journey.object("/v1/directories/growth") ?? [:]) \(journey.daemonLog)")
    #expect((grown()?.window ?? 0) > 0)
    journey.halt()

    try Data(repeating: 0x5a, count: 4 << 20).write(to: walked.appendingPathComponent("while-down"))
    try journey.start(walk: walked)
    try #require(waitUntil(20) { journey.daemonLog.contains("disk tree restored") })
    #expect(!journey.daemonLog.contains("volume census started"), "a restart must not walk: \(journey.daemonLog)")
    let expected = UInt64(1 << 20) + UInt64(256 << 20) + UInt64(4 << 20)
    func treeBytes() -> UInt64 { (journey.object("/v1/directories/tree")?["bytes"] as? NSNumber)?.uint64Value ?? 0 }
    #expect(waitUntil(60) { treeBytes() >= expected }, "the write made while it was down was not replayed: \(treeBytes())")
    #expect(journey.object("/v1/directories/tree")?["restored"] as? Bool == true)
}

// MARK: Profiles (section 22)

/// A directory that is a git repository's main working tree, as the kernel reports cwds.
private func testRepository(_ journey: Journey) throws -> URL {
    let repo = journey.root.appendingPathComponent("repo")
    try FileManager.default.createDirectory(at: repo.appendingPathComponent(".git"), withIntermediateDirectories: true)
    // realpath, not resolvingSymlinksInPath: the kernel reports /private/var/..., and Foundation drops /private.
    guard let real = realpath(repo.path, nil) else { return repo }
    defer { free(real) }
    return URL(fileURLWithPath: String(cString: real), isDirectory: true)
}

private func project(_ journey: Journey, _ path: String) -> [String: Any]? {
    let projects = journey.object("/v1/profiles")?["projects"] as? [[String: Any]] ?? []
    return projects.first { $0["project"] as? String == path }
}

private func runs(_ journey: Journey, _ path: String) -> [[String: Any]] {
    project(journey, path)?["runs"] as? [[String: Any]] ?? []
}

private func incidents(_ journey: Journey, _ key: String, _ rule: String) -> [[String: Any]] {
    journey.incidents(all: true).filter { $0["workload"] as? String == key && $0["rule"] as? String == rule }
}

/// Journey 6: a project learns its runs. A burst the size of its last one stays quiet; the same
/// burst with the disk below the floor fires.
@Test(.enabled(if: enabled), .timeLimit(.minutes(20)))
func journeyAProjectsUsualBurstStaysQuietUnlessTheDiskIsLow() throws {
    let thread = threadID(6)
    let key = "t3:\(thread)"
    let window = 20
    func config(disk: String) -> [String: Any] {
        [
            "rules": ["disk_writer": ["seconds": window, "min_gib": 0.05, "written_gib": 1000],
                      "clear_after_seconds": 3, "cooldown_seconds": 0],
            "dev": ["force_disk_state": disk, "force_memory_state": "ok"],
            // One run trains the profile; a burst within twice its peak is usual. The floor is
            // far above this host's free space only when the test asks for it.
            // `floor_gib` 0: the host's own free space must not set the profile aside (the default
            // floor, 60 GiB, is above a nearly full disk); only the forced critical level does.
            "profiles": ["min_runs": 1, "margin": 2, "run_quiet_seconds": 8, "run_min_cores": 50,
                         "run_min_written_mib": 60, "measure_reuse_seconds": 0, "retained_min_gib": 100,
                         "floor_gib": 0],
        ]
    }
    let journey = try Journey(config: config(disk: "low"), thread: thread, scope: ["project:{root}/*"])
    defer { journey.stop() }
    let repo = try testRepository(journey)
    try journey.start()
    let environment = ["T3CODE_THREAD_ID": thread]
    // disk_writer's share clause needs a whole window of history first.
    Thread.sleep(forTimeInterval: Double(window) + 6)

    // First burst: no profile yet, so disk_writer fires and Sentinel is hinted.
    let first = try burn(["--delay", "5", "--write", "400", "--hold", "12"], environment: environment, in: repo)
    #expect(waitUntil(60) { !incidents(journey, key, "disk_writer").isEmpty }, "the first burst opened no disk_writer incident: workload \(journey.get("/v1/workloads/\(key)?window=120") ?? "none"); profiles \(journey.get("/v1/profiles") ?? ""); pressure \(journey.get("/v1/pressure") ?? ""); burner exit \(first.isRunning ? "running" : String(first.terminationStatus)); daemon log \((try? String(contentsOf: journey.root.appendingPathComponent("daemon.log"), encoding: .utf8)) ?? "")")
    first.waitUntilExit()
    // On a loaded host the burner's write can stall past `clear_after_seconds`, so the first
    // burst may open, clear and reopen. Each phase is judged against what the one before it left.
    // Only disk_writer's hints: the memory rule also names the burner while the host itself is
    // under memory pressure, which is not what this journey is about.
    func opened() -> Int {
        let ids = Set(incidents(journey, key, "disk_writer").compactMap { ($0["id"] as? NSNumber)?.intValue })
        return journey.hints.filter { hint in
            hint.hasPrefix("incident.opened ") && Int(hint.dropFirst("incident.opened ".count)).map(ids.contains) == true
        }.count
    }
    #expect(waitUntil(60) { opened() >= 1 }, "the first hint was not sent")
    // The run ends after its quiet spell and is filed with its sizes; the incident clears.
    #expect(waitUntil(60) { runs(journey, repo.path).count == 1 }, "the first run was not recorded: \(journey.get("/v1/profiles") ?? "")")
    let learned = runs(journey, repo.path).first
    #expect((learned?["peak_written_window_bytes"] as? NSNumber)?.doubleValue ?? 0 >= 300 * 1_048_576)
    #expect(learned?["size_after_bytes"] is NSNumber)
    #expect(project(journey, repo.path)?["trained"] as? Bool == true)
    #expect(waitUntil(60) { journey.incidents(all: false).isEmpty }, "the first incident did not resolve")
    let openedByFirst = opened()
    let firstIncidents = incidents(journey, key, "disk_writer").count

    // Second burst, the same size: within the envelope, so quiet. No incident, no hint, and
    // the decision is readable on /v1/profiles and in the daemon's log.
    let second = try burn(["--delay", "5", "--write", "400", "--hold", "12"], environment: environment, in: repo)
    #expect(waitUntil(60) {
        let log = journey.object("/v1/profiles")?["quiet_log"] as? [[String: Any]] ?? []
        return log.contains { $0["workload"] as? String == key && $0["rule"] as? String == "disk_writer" }
    }, "the usual burst was not recorded as quiet: \(journey.get("/v1/profiles") ?? "")")
    second.waitUntilExit()
    #expect(waitUntil(60) { runs(journey, repo.path).count == 2 }, "the second run was not recorded: \(journey.get("/v1/profiles") ?? "")")
    #expect(incidents(journey, key, "disk_writer").count == firstIncidents, "the usual burst opened an incident: \(incidents(journey, key, "disk_writer").map { incident -> String in let id = (incident["id"] as? NSNumber)?.intValue ?? 0; return "\(id) \((journey.object("/v1/incidents/\(id)")?["evidence"] as? [String: Any])?["finding"] ?? "?")" }); runs \(runs(journey, repo.path).map { "\($0["peak_written_window_bytes"] ?? "?") \($0["started"] ?? "?")-\($0["ended"] ?? "?")" })")
    #expect(opened() == openedByFirst, "the usual burst sent a hint: hints \(journey.hints); incidents \(journey.incidents(all: true).map { "\($0["id"] ?? "?") \($0["rule"] ?? "?") \($0["workload"] ?? "?") \($0["severity"] ?? "?")" })")
    #expect(journey.daemonLog.contains("loadmon: quiet disk_writer on \(key)"))
    let shown = try journey.ctl(["profiles"])
    #expect(shown.status == 0)
    #expect(shown.output.contains("repo · \(repo.path) · 2 runs"))

    // The disk is now critical, so below the floor: the same burst fires, and says why the
    // profile did not apply.
    let critical = try JSONSerialization.data(withJSONObject: { () -> [String: Any] in
        var c = config(disk: "critical")
        c["timing"] = ["tick_seconds": 1, "fold_seconds": 5]
        c["scope"] = (try? JSONSerialization.jsonObject(with: Data(contentsOf: journey.root.appendingPathComponent("config.json")))
            as? [String: Any])?["scope"]
        let current = (try? JSONSerialization.jsonObject(with: Data(contentsOf: journey.root.appendingPathComponent("config.json")))
            as? [String: Any]) ?? [:]
        c["t3_state"] = current["t3_state"]
        c["sen_path"] = current["sen_path"]
        c["locations"] = current["locations"]
        return c
    }(), options: [.sortedKeys])
    let before = incidents(journey, key, "disk_writer").compactMap { ($0["id"] as? NSNumber)?.intValue }.max() ?? 0
    try critical.write(to: journey.root.appendingPathComponent("config.json"))
    let third = try burn(["--delay", "5", "--write", "400", "--hold", "12"], environment: environment, in: repo)
    defer { if third.isRunning { third.terminate() } }
    var fired: [String: Any]?
    #expect(waitUntil(60) {
        fired = incidents(journey, key, "disk_writer").first { ($0["id"] as? NSNumber)?.intValue ?? 0 > before }
        return fired != nil
    }, "a burst with the disk below the floor opened no incident")
    let id = (fired?["id"] as? NSNumber)?.intValue ?? 0
    let detail = journey.object("/v1/incidents/\(id)")
    let finding = (detail?["evidence"] as? [String: Any])?["finding"] as? String ?? ""
    #expect(finding.contains("its profile does not apply"), "finding: \(finding)")
    #expect(detail?["severity"] as? String == "critical")
}

/// Journey 7: a run that leaves space behind in its project opens an incident and hints
/// Sentinel; the incident resolves when the space is freed.
@Test(.enabled(if: enabled), .timeLimit(.minutes(20)))
func journeySpaceAProjectKeepsAfterARunIsAnIncident() throws {
    let thread = threadID(7)
    let journey = try Journey(config: [
        "rules": ["clear_after_seconds": 3, "cpu_busy_seconds": 100_000],
        "profiles": ["run_quiet_seconds": 8, "run_min_cores": 0.05, "run_min_written_mib": 100_000,
                     "measure_reuse_seconds": 0, "retained_min_gib": 0.05, "remeasure_seconds": 3],
    ], thread: thread, scope: ["project:{root}/*"])
    defer { journey.stop() }
    let repo = try testRepository(journey)
    try journey.start()
    let projectKey = "project:\(repo.path)"

    // Keep the workload alive through the daemon's before-size measurement and
    // the output write. The wall-clock limit bounds the fixture if either fails.
    let burner = try burn(["--cpu", "32", "--seconds", "900"], environment: ["T3CODE_THREAD_ID": thread], in: repo)
    defer { if burner.isRunning { burner.terminate() } }
    // Once the size before the run is known, the run leaves 160 MiB behind.
    try #require(waitUntil(60) {
        (project(journey, repo.path)?["running"] as? [String: Any])?["size_before_bytes"] is NSNumber
    }, "the run never started or was never measured: \(journey.get("/v1/profiles") ?? "")")
    let output = repo.appendingPathComponent("build-output.bin")
    try Data(repeating: 7, count: 160 << 20).write(to: output)
    try #require(burner.isRunning, "the burner exited before the output was written")
    burner.terminate()
    burner.waitUntilExit()

    var incident: [String: Any]?
    try #require(waitUntil(90) {
        incident = journey.incidents(all: false).first { $0["workload"] as? String == projectKey }
        return incident != nil
    }, "no incident for the space kept: \(journey.get("/v1/profiles") ?? "")")
    #expect(incident?["rule"] as? String == "disk_retained")
    let id = (incident?["id"] as? NSNumber)?.intValue ?? 0
    let finding = ((incident?["evidence"] as? [String: Any])?["finding"] as? String) ?? ""
    #expect(finding.contains("Project repo kept 160 MiB more on disk after its run ended"), "finding: \(finding)")
    #expect(waitUntil(15) { journey.hints.contains("incident.opened \(id)") }, "Sentinel was not hinted: \(journey.hints)")

    // Freed: the next measurement clears the alert and the incident resolves.
    try FileManager.default.removeItem(at: output)
    #expect(waitUntil(60) { journey.incidents(all: false).isEmpty }, "the incident did not resolve after the space was freed")
    #expect(waitUntil(15) { journey.hints.contains("incident.closed \(id)") }, "no closing hint: \(journey.hints)")
}

/// Journey 8: a run that leaves space in its project's own location outside the tree (its
/// DerivedData folder, named in the curator's spec) is counted, and Sentinel is hinted.
@Test(.enabled(if: enabled), .timeLimit(.minutes(20)))
func journeySpaceKeptInAProjectsLocationOutsideItsTreeIsAnIncident() throws {
    let thread = threadID(8)
    let journey = try Journey(config: [
        "rules": ["clear_after_seconds": 3, "cpu_busy_seconds": 100_000],
        "profiles": ["run_quiet_seconds": 8, "run_min_cores": 0.05, "run_min_written_mib": 100_000,
                     "measure_reuse_seconds": 0, "retained_min_gib": 0.05, "remeasure_seconds": 3],
        "locations": ["spec": "{root}/locations.json", "builtin": false, "watch": false, "spyder": ["enabled": false]],
    ], thread: thread, scope: ["project:{root}/*"])
    defer { journey.stop() }
    let repo = try testRepository(journey)
    let real = repo.deletingLastPathComponent()
    let derived = real.appendingPathComponent("DerivedData/Repo-abcdef")
    try FileManager.default.createDirectory(at: derived, withIntermediateDirectories: true)
    let spec: [String: Any] = ["locations": [[
        "name": "repo-derived-data", "tool": "xcode", "path": real.path + "/DerivedData/Repo-*",
        "scope": "project", "project": repo.path, "clean": "delete it; Xcode rebuilds it", "clean_safe": true,
    ]]]
    try JSONSerialization.data(withJSONObject: spec).write(to: real.appendingPathComponent("locations.json"))
    try journey.start()
    let projectKey = "project:\(repo.path)"
    #expect(waitUntil(30) {
        let list = journey.object("/v1/locations")?["locations"] as? [[String: Any]] ?? []
        return list.contains { ($0["paths"] as? [String]) == [derived.path] }
    }, "the spec's location was not resolved: \(journey.get("/v1/locations") ?? "")")

    let burner = try burn(["--cpu", "32", "--seconds", "900"], environment: ["T3CODE_THREAD_ID": thread], in: repo)
    defer { if burner.isRunning { burner.terminate() } }
    // 🎯T7.7: the burner works in the repository, so the repository is in use, under either spelling of the path.
    for spelling in [repo.path, journey.root.appendingPathComponent("repo").path] {
        let encoded = spelling.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "/-_."))) ?? spelling
        var inUse: [String: Any]?
        // The ledger sees the burner at its next tick.
        #expect(waitUntil(15) {
            inUse = journey.object("/v1/paths/in-use?path=\(encoded)")
            let users = inUse?["processes"] as? [[String: Any]] ?? []
            return users.contains { ($0["pid"] as? NSNumber)?.int32Value == burner.processIdentifier && ($0["matched"] as? [String]) == ["cwd"] }
        }, "\(spelling): \(inUse ?? [:])")
    }
    let unused = journey.object("/v1/paths/in-use?path=\(derived.path)")
    #expect(unused?["in_use"] as? Bool == false, "\(unused ?? [:])")
    try #require(waitUntil(60) {
        (project(journey, repo.path)?["running"] as? [String: Any])?["size_before_bytes"] is NSNumber
    }, "the run never started or was never measured: \(journey.get("/v1/profiles") ?? "")")
    // The run's output lands outside the repository, where only the spec says it belongs.
    let output = derived.appendingPathComponent("Build/output.bin")
    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 7, count: 160 << 20).write(to: output)
    try #require(burner.isRunning, "the burner exited before the output was written")
    burner.terminate()
    burner.waitUntilExit()

    var incident: [String: Any]?
    try #require(waitUntil(90) {
        incident = journey.incidents(all: false).first { $0["workload"] as? String == projectKey }
        return incident != nil
    }, "no incident for the space kept: \(journey.get("/v1/profiles") ?? "")")
    #expect(incident?["rule"] as? String == "disk_retained")
    let finding = ((incident?["evidence"] as? [String: Any])?["finding"] as? String) ?? ""
    #expect(finding.contains("Project repo kept 160 MiB more on disk after its run ended"), "finding: \(finding)")
    #expect(waitUntil(15) { journey.hints.contains("incident.opened \((incident?["id"] as? NSNumber)?.intValue ?? 0)") },
            "Sentinel was not hinted: \(journey.hints)")

    try FileManager.default.removeItem(at: output)
    #expect(waitUntil(60) { journey.incidents(all: false).isEmpty }, "the incident did not resolve after the space was freed")
}

/// Journey 9: a workload's hour of writes survives a restart of the daemon (🎯T7.1). After the
/// restart the in-memory hour is empty; stored rows fill the part before it.
@Test(.enabled(if: enabled), .timeLimit(.minutes(15)))
func journeyAWorkloadsHourSurvivesARestart() throws {
    let thread = threadID(9)
    let journey = try Journey(config: [:], thread: thread)
    defer { journey.stop() }
    try journey.start()
    let key = "t3:\(thread)"
    func written() -> Double {
        let list = journey.object("/v1/workloads?window=3600&sort=written&limit=500")?["workloads"] as? [[String: Any]] ?? []
        return (list.first { $0["key"] as? String == key }?["written_bytes"] as? NSNumber)?.doubleValue ?? 0
    }
    let burner = try burn(["--delay", "3", "--write", "300", "--hold", "30"], environment: ["T3CODE_THREAD_ID": thread],
                          in: journey.root)
    burner.waitUntilExit()
    #expect(waitUntil(60) { written() >= 290 * 1_048_576 }, "the writes were never counted: \(written())")
    let before = written()
    // Let the fold that holds the writes reach the database, then restart.
    Thread.sleep(forTimeInterval: 12)
    journey.halt()
    try journey.start()
    let after = written()
    let reply = journey.object("/v1/workloads?window=3600&sort=written&limit=5")
    #expect(after >= before * 0.95, "before \(before), after \(after): \(reply ?? [:])")
    #expect(((reply?["stored_seconds"] as? NSNumber)?.doubleValue ?? 0) > 0)

    // The overview (🎯T7.4): every section, the writer in its top list, and well under 64 KiB.
    let raw = journey.get("/v1/overview?window=3600") ?? ""
    #expect(raw.utf8.count > 0 && raw.utf8.count < 64 * 1024, "overview is \(raw.utf8.count) bytes")
    let overview = (try? JSONSerialization.jsonObject(with: Data(raw.utf8))) as? [String: Any] ?? [:]
    for section in ["health", "pressure", "workloads", "incidents", "disk", "coverage"] {
        #expect(overview[section] is [String: Any], "no \(section) section: \(raw.prefix(500))")
    }
    let workloads = overview["workloads"] as? [String: Any] ?? [:]
    let byWritten = workloads["by_written"] as? [[String: Any]] ?? []
    #expect(byWritten.first { $0["key"] as? String == key } != nil, "\(byWritten)")
    let disk = overview["disk"] as? [String: Any] ?? [:]
    #expect(disk["fill_bytes_per_hour"] != nil && disk["text"] != nil)
    // 🎯T10: swap allocation is measured at both ends of the window, so its change is a number
    // (a fresh database has no pre-schema-7 rows), and swap in use is reported beside it.
    let accounting = disk["accounting"] as? [String: Any] ?? [:]
    #expect(accounting["swap_allocated_delta_bytes"] is NSNumber, "\(accounting)")
    #expect(accounting["swap_allocated_bytes"] is NSNumber && accounting["swap_used_delta_bytes"] is NSNumber, "\(accounting)")
    #expect(accounting["swap_unavailable"] == nil)
    #expect((disk["text"] as? String ?? "").contains("swap allocation"), "\(disk["text"] ?? "")")
    #expect((overview["health"] as? [String: Any])?["state"] as? String == "ok")
    #expect(journey.get("/v1/overview?window=5") == nil)
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(12)))
func journeyRecoversCapturedSystemTickAfterKill() throws {
    let journey = try Journey(config: ["timing": ["fold_seconds": 120]])
    defer { journey.stop() }
    try journey.start()
    let capture = journey.root.appendingPathComponent("loadmon.sqlite.system-capture")
    let path = "/v1/samples?limit=1000"
    func samples() -> [[String: Any]] {
        journey.object(path)?["samples"] as? [[String: Any]] ?? []
    }
    let captured: Int64 = try #require({
        let deadline = Date().addingTimeInterval(20 * loadStretch)
        while Date() < deadline {
            if let bytes = try? Data(contentsOf: capture), bytes.count >= 156 {
                let ts = bytes.withUnsafeBytes { Int64(littleEndian: $0.loadUnaligned(fromByteOffset: 16, as: Int64.self)) }
                if !samples().contains(where: { ($0["ts"] as? NSNumber)?.int64Value == ts }) { return ts }
            }
            Thread.sleep(forTimeInterval: 0.1)
        }
        return nil
    }())
    let daemon = try #require(journey.daemon)
    try #require(kill(daemon.processIdentifier, SIGKILL) == 0)
    daemon.waitUntilExit()
    journey.daemon = nil
    let writer = try FileHandle(forWritingTo: capture)
    try writer.seekToEnd()
    try writer.write(contentsOf: Data(repeating: 0xff, count: 9))
    try writer.close()

    for _ in 0..<2 {
        try journey.start()
        #expect(samples().filter { ($0["ts"] as? NSNumber)?.int64Value == captured }.count == 1)
        journey.halt()
    }
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["LOADMON_SIMULATOR_JOURNEY"] == "1"),
      .timeLimit(.minutes(6)))
func journeyLoadmonReportsEachBootedCoreSimulator() throws {
    let simctl = Process()
    simctl.executableURL = URL(fileURLWithPath: "/usr/bin/xcrun")
    simctl.arguments = ["simctl", "list", "devices", "booted", "--json"]
    let output = Pipe()
    simctl.standardOutput = output
    try simctl.run()
    let data = output.fileHandleForReading.readDataToEndOfFile()
    simctl.waitUntilExit()
    try #require(simctl.terminationStatus == 0)
    let inventory = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    let runtimes = try #require(inventory["devices"] as? [String: [[String: Any]]])
    let keys = runtimes.values.flatMap { $0 }.compactMap { row in
        (row["udid"] as? String).map { "sim:" + $0.lowercased() }
    }
    try #require(!keys.isEmpty, "Keep at least one simulator booted for this journey")
    let journey = try Journey(config: [:], scope: keys)
    defer { journey.stop() }
    try journey.start()
    #expect(waitUntil(25) {
        keys.allSatisfy { key in
            let rows = journey.object("/v1/workloads/\(key)?window=60")?["processes"] as? [[String: Any]] ?? []
            return rows.contains { $0["name"] as? String == "launchd_sim" }
                && rows.contains { $0["name"] as? String == "backboardd" }
        }
    }, "Expected a bootstrap and a simulator service in each of \(keys)")
}

@Test(.enabled(if: ProcessInfo.processInfo.environment["LOADMON_DOCKER_JOURNEY"] == "1"),
      .timeLimit(.minutes(6)))
func journeyLoadmonReportsRealOrbStackContainerCounters() throws {
    let socket = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent(".orbstack/run/docker.sock").path
    func docker(_ arguments: [String]) throws -> (status: Int32, output: String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["docker", "--host", "unix://\(socket)"] + arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        try process.run()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        return (process.terminationStatus, String(decoding: data, as: UTF8.self).trimmingCharacters(in: .newlines))
    }

    let name = "loadmon-journey-\(UUID().uuidString.lowercased())"
    let started = try docker([
        "run", "--detach", "--pull", "never", "--name", name, "--label", "com.marcelocantos.loadmon.test=docker-stats",
        "--cpus", "0.5", "--memory", "64m", "ubuntu:24.04", "sh", "-c",
        "dd if=/dev/zero of=/tmp/loadmon-probe bs=1M count=16 conv=fsync && exec yes > /dev/null"
    ])
    try #require(started.status == 0)
    let id = started.output
    var removed = false
    defer { if !removed { _ = try? docker(["rm", "-f", id]) } }
    let journey = try Journey(config: [:])
    defer { journey.stop() }
    // This opt-in journey needs only the socket from the real home.
    let run = journey.root.appendingPathComponent(".orbstack/run")
    try FileManager.default.createDirectory(at: run, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(atPath: run.appendingPathComponent("docker.sock").path,
                                              withDestinationPath: socket)
    try journey.start()

    func rows() throws -> [[String: Any]] {
        let reply = try journey.ctl(["--json", "containers"])
        try #require(reply.status == 0)
        let object = try #require(JSONSerialization.jsonObject(with: Data(reply.output.utf8)) as? [String: Any])
        guard object["available"] as? Bool == true else { throw URLError(.resourceUnavailable) }
        return try #require(object["containers"] as? [[String: Any]])
    }
    var lastContainer: [String: Any]?
    let countersReported = waitUntil(25) {
        guard let row = (try? rows())?.first(where: { $0["id"] as? String == id }),
              row["name"] as? String == name, let stats = row["stats"] as? [String: Any] else { return false }
        lastContainer = row
        return (stats["cpu_cores"] as? Double ?? 0) > 0
            && (stats["memory_bytes"] as? Int ?? 0) > 0
            && stats["memory_limit_bytes"] as? Int == 64 << 20
            && stats["network_rx_bytes"] is NSNumber && stats["network_tx_bytes"] is NSNumber
            && (stats["block_write_bytes"] as? Int ?? 0) >= 16 << 20
            && (stats["pids"] as? Int ?? 0) >= 1
    }
    try #require(countersReported, "Loadmon did not report the live workload's container counters: \(String(describing: lastContainer))")
    try #require(waitUntil(25) {
        let workloads = journey.object("/v1/culprits?window=60&limit=100")?["workloads"] as? [[String: Any]]
        return workloads?.contains { row in
            guard let load = row["load"] as? [String: Any] else { return false }
            return load["key"] as? String == "container:" + id
                && load["title"] as? String == name && (load["cores"] as? Double ?? 0) > 0
        } == true
    }, "The busy container did not appear in Culprits")
    let stopped = try docker(["rm", "-f", id])
    try #require(stopped.status == 0)
    removed = true
    try #require(waitUntil(20) {
        (try? rows())?.allSatisfy { $0["id"] as? String != id } == true
    }, "Loadmon did not refresh the inventory after removal")
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyExecutableEvidenceMatchesLiveAliasAndKegWithoutBasenameCollision() throws {
    let journey = try Journey(config: [:])
    defer { journey.stop() }
    try journey.start()
    let alias = journey.root.appendingPathComponent("probe")
    let executable = binary("loadmon-burn")
    try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: executable)
    let process = try burn(["--hold", "300"], environment: [:])
    defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
    let args = ["executable-evidence", "exe:\(alias.path)", "root:\(executable.deletingLastPathComponent().path)",
                "exe:/missing/loadmon-burn"]
    try #require(waitUntil(15) {
        guard let reply = try? journey.ctl(args), reply.status == 0,
              let object = (try? JSONSerialization.jsonObject(with: Data(reply.output.utf8))) as? [String: Any],
              object["fresh"] as? Bool == true,
              let scopes = object["scopes"] as? [[String: Any]], scopes.count == 3 else { return false }
        let pid = Int(process.processIdentifier)
        return scopes.prefix(2).allSatisfy { scope in
            (scope["instances"] as? [[String: Any]])?.contains { $0["pid"] as? Int == pid && $0["id"] is String } == true
        } && scopes[2]["match_count"] as? Int == 0
    })
    #expect(journey.get("/v1/executables/evidence?exe.0=%2F%00") == nil)
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeySampledExecutableHistorySurvivesDaemonRestart() throws {
    let executable = canonical(binary("loadmon-burn"))
    let journey = try Journey(config: ["executable_history_roots": [executable.deletingLastPathComponent().path]])
    defer { journey.stop() }
    try journey.start()
    var observedPids = Set<Int>()
    for _ in 0..<2 {
        let process = try burn(["--hold", "120"], environment: [:])
        let pid = Int(process.processIdentifier)
        defer { if process.isRunning { process.terminate(); process.waitUntilExit() } }
        try #require(waitUntil(6) {
            let reply = try? journey.ctl(["executable-evidence", "exe:\(executable.path)"])
            let object = reply.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.output.utf8))) as? [String: Any] }
            let scopes = object?["scopes"] as? [[String: Any]]
            return (scopes?.first?["instances"] as? [[String: Any]])?.contains { $0["pid"] as? Int == pid } == true
        })
        observedPids.insert(pid)
        process.terminate()
        process.waitUntilExit()
    }
    journey.halt()
    try journey.start()
    let reply = try journey.ctl(["executable-evidence", "--history-seconds", "3600", "exe:\(executable.path)"])
    try #require(reply.status == 0)
    let object = try #require(JSONSerialization.jsonObject(with: Data(reply.output.utf8)) as? [String: Any])
    let scopes = try #require(object["scopes"] as? [[String: Any]])
    let history = try #require(scopes.first?["history"] as? [String: Any])
    let observations = try #require(history["observations"] as? [[String: Any]])
    #expect(observedPids.isSubset(of: Set(observations.compactMap { $0["pid"] as? Int })))
    #expect(history["exact_invocation_count"] is NSNull)
    #expect(history["coverage_start"] is Double || history["coverage_start"] is Int)
    #expect(history["collection"] as? String == "full")
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyExecutableEvidenceIdentifiesLaunchdManagedJob() throws {
    let journey = try Journey(config: [:])
    defer { journey.stop() }
    try journey.start()
    let executable = canonical(binary("loadmon-burn"))
    let label = "com.marcelocantos.loadmon-test." + UUID().uuidString.lowercased()
    func launchctl(_ arguments: [String]) throws -> Int32 {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        command.arguments = arguments
        try command.run()
        command.waitUntilExit()
        return command.terminationStatus
    }
    let status = try launchctl(["submit", "-l", label, "--", executable.path, "--hold", "300"])
    try #require(status == 0)
    defer { _ = try? launchctl(["remove", label]) }
    try #require(waitUntil(15) {
        let reply = try? journey.ctl(["executable-evidence", "--services", "exe:\(executable.path)"])
        let object = reply.flatMap { (try? JSONSerialization.jsonObject(with: Data($0.output.utf8))) as? [String: Any] }
        let scopes = object?["scopes"] as? [[String: Any]]
        return (scopes?.first?["instances"] as? [[String: Any]])?.contains {
            $0["role"] as? String == "managed_job_candidate" && ($0["launchd_labels"] as? [String]) == [label]
        } == true
    })
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyExecutableEvidenceFindsLiveLaunchAgentCalendar() throws {
    let journey = try Journey(config: [:])
    defer { journey.stop() }
    try journey.start()
    let label = "com.marcelocantos.loadmon-schedule-test." + UUID().uuidString.lowercased()
    let directory = journey.root.appendingPathComponent("Library/LaunchAgents")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    let plist = directory.appendingPathComponent(label + ".plist")
    let executable = "/usr/bin/true"
    let marker = "loadmon-fixture-argument-not-for-api"
    let next = Date(timeIntervalSince1970: (floor(Date().timeIntervalSince1970 / 60) + 30) * 60)
    let parts = Calendar.current.dateComponents([.minute, .hour], from: next)
    let job: [String: Any] = [
        "Label": label, "ProgramArguments": [executable, marker],
        "StartCalendarInterval": ["Minute": try #require(parts.minute), "Hour": try #require(parts.hour)],
    ]
    try PropertyListSerialization.data(fromPropertyList: job, format: .xml, options: 0).write(to: plist)
    defer { try? FileManager.default.removeItem(at: plist) }
    let domain = "gui/\(getuid())"
    func launchctl(_ arguments: [String]) throws -> Int32 {
        let command = Process()
        command.executableURL = URL(fileURLWithPath: "/bin/launchctl")
        command.arguments = arguments
        try command.run()
        command.waitUntilExit()
        return command.terminationStatus
    }
    let status = try launchctl(["bootstrap", domain, plist.path])
    try #require(status == 0)
    defer { _ = try? launchctl(["bootout", "\(domain)/\(label)"]) }

    let reply = try journey.ctl(["executable-evidence", "--schedule-minutes", "45", "exe:\(executable)"])
    try #require(reply.status == 0)
    #expect(!reply.output.contains(marker))
    let object = try #require(JSONSerialization.jsonObject(with: Data(reply.output.utf8)) as? [String: Any])
    let scopes = try #require(object["scopes"] as? [[String: Any]])
    let schedules = try #require(scopes.first?["schedules"] as? [String: Any])
    let entries = try #require(schedules["entries"] as? [[String: Any]])
    let entry = try #require(entries.first { $0["id"] as? String == label })
    #expect(entry["loaded"] as? Bool == true)
    #expect(entry["next_nominal_at"] as? Double == next.timeIntervalSince1970)
}

private func json(_ output: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(output.utf8)) as? [String: Any])
}

@Test(.enabled(if: enabled), .timeLimit(.minutes(6)))
func journeyExecutableEvidenceNamesKegRootAndFileGenerationChange() throws {
    let fm = FileManager.default
    let prefix = fm.temporaryDirectory.appendingPathComponent("loadmon-keg-journey-\(UUID().uuidString)")
    let bin = prefix.appendingPathComponent("Cellar/burnfake/1.0/bin")
    try fm.createDirectory(at: bin, withIntermediateDirectories: true)
    // realpath, not resolvingSymlinksInPath: Foundation drops the /private of /private/var, and the
    // daemon reports the kernel's path.
    let resolved = URL(fileURLWithPath: try #require(realpath(prefix.path, nil).map { pointer in
        defer { free(pointer) }
        return String(cString: pointer)
    }))
    defer { try? fm.removeItem(at: prefix) }
    let tool = resolved.appendingPathComponent("Cellar/burnfake/1.0/bin/burnfake")
    try fm.copyItem(at: binary("loadmon-burn"), to: tool)
    let kegRoot = resolved.appendingPathComponent("Cellar/burnfake/1.0").path

    let journey = try Journey(config: ["executable_history_roots": [resolved.path]])
    defer { journey.stop() }
    try journey.start()

    func run(_ executable: URL, _ arguments: [String]) throws -> Process {
        let process = Process()
        process.executableURL = executable
        process.arguments = arguments
        process.currentDirectoryURL = stagedBinaries
        process.standardOutput = FileHandle.nullDevice
        try process.run()
        return process
    }
    var lastReply = ""
    func observed(_ process: Process) -> Bool {
        let pid = Int(process.processIdentifier)
        let reply = try? journey.ctl(["executable-evidence", "root:\(kegRoot)"])
        lastReply = "status \(reply?.status ?? -1): \(reply?.output.prefix(1500) ?? "")"
        guard let reply, reply.status == 0,
              let object = try? json(reply.output), object["fresh"] as? Bool == true,
              let scope = (object["scopes"] as? [[String: Any]])?.first,
              let instance = (scope["instances"] as? [[String: Any]])?.first(where: { $0["pid"] as? Int == pid }),
              let keg = instance["keg"] as? [String: Any] else { return false }
        return keg["formula"] as? String == "burnfake" && keg["version"] as? String == "1.0"
            && keg["keg_root"] as? String == kegRoot && instance["file_now"] is [String: Any]
    }

    let first = try run(tool, ["--hold", "40"])
    defer { if first.isRunning { first.terminate(); first.waitUntilExit() } }
    try #require(waitUntil(25) { observed(first) }, "pid \(first.processIdentifier) keg \(kegRoot): \(lastReply)")
    first.terminate()
    first.waitUntilExit()

    // Replace the binary the way a package manager does: stage a new file and rename it over. A
    // fresh copy is a new file (inode) that still runs; a copied platform binary such as
    // /bin/sleep is killed at launch outside its system path.
    let staged = tool.deletingLastPathComponent().appendingPathComponent(".burnfake.new")
    try fm.copyItem(at: binary("loadmon-burn"), to: staged)
    try #require(rename(staged.path, tool.path) == 0)
    let second = try run(tool, ["--hold", "40"])
    defer { if second.isRunning { second.terminate(); second.waitUntilExit() } }
    try #require(waitUntil(25) { observed(second) }, "pid \(second.processIdentifier) keg \(kegRoot): \(lastReply)")
    second.terminate()
    second.waitUntilExit()

    journey.halt()
    try journey.start()
    let reply = try journey.ctl(["executable-evidence", "--history-seconds", "3600", "--forecast-minutes", "120",
                                 "--forecast-slot-minutes", "30", "exe:\(tool.path)", "root:\(kegRoot)",
                                 "keg:loadmon-no-such-formula"])
    try #require(reply.status == 0)
    let object = try json(reply.output)
    let scopes = try #require(object["scopes"] as? [[String: Any]])
    try #require(scopes.count == 3)
    let history = try #require(scopes[0]["history"] as? [String: Any])
    let generations = try #require(history["generations"] as? [String: Any])
    #expect(generations["distinct_generations"] as? Int == 2)
    #expect((generations["observations"] as? Int ?? 0) >= 2)
    let path = try #require((generations["paths"] as? [[String: Any]])?.first)
    #expect(path["changed"] as? Bool == true)
    let change = try #require((path["changes"] as? [[String: Any]])?.first)
    #expect(change["kind"] as? String == "replaced_by_new_file")
    #expect((change["differs"] as? [String])?.contains("inode") == true)
    let file = try #require(scopes[0]["file"] as? [String: Any])
    #expect(file["differs_from_last_observed"] as? Bool == false)
    #expect((scopes[1]["keg"] as? [String: Any])?["formula"] as? String == "burnfake")
    #expect(scopes[2]["state"] as? String == "formula_not_installed")

    let forecast = try #require(scopes[0]["forecast"] as? [String: Any])
    #expect(forecast["state"] as? String == "available")
    // Slots are aligned to the local clock and must end within the 120-minute horizon, so a query
    // that is not on a half hour gets 3 whole 30-minute slots, and one exactly on it gets 4.
    #expect([3, 4].contains((forecast["slots"] as? [[String: Any]])?.count ?? 0))
    let replay = try #require(forecast["replay"] as? [String: Any])
    #expect(replay["assessment"] as? String == "insufficient_evidence")
    // Not collected: the third scope names no installed root.
    #expect((scopes[2]["forecast"] as? [String: Any])?["state"] as? String == "unavailable")
}
