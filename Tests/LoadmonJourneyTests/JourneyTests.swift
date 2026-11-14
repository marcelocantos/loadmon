// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import Testing

/// Journeys of docs/design.md section 19.3: the real daemon binary, the real kernel and the
/// real API, with only the outbound commands stubbed. Run with `make journey`.

private let enabled = ProcessInfo.processInfo.environment["LOADMON_JOURNEY"] == "1"
/// Each journey's own thread: every test daemon sees every process on the machine, so two
/// journeys running at once must not share a workload.
private func threadID(_ n: Int) -> String { String(format: "00000000-0000-4000-8000-%012d", n) }

private func binary(_ name: String) -> URL {
    for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
        let candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(name)
        if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
    }
    let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    return repo.appendingPathComponent(".build/debug/\(name)")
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

    /// `failT3`: the T3 command fails every call (poll and send); the owner stub still works.
    /// `thread`: the one T3 thread this journey's daemon may consider (its `scope.only`).
    /// `scope`: further `scope.only` globs, such as a test project's key. `{root}` stands for
    /// this journey's directory as the kernel reports it, so parallel journeys stay apart.
    init(config: [String: Any], thread: String = threadID(0), failT3: Bool = false, scope: [String] = []) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-journey-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        port = freePort()
        stubLog = root.appendingPathComponent("stub.log")
        // The stub records its argv and stdin; for `thread show` it prints an idle thread.
        let stub = root.appendingPathComponent("stub")
        // Each call writes its record in one append, so concurrent calls do not interleave.
        let script = """
            #!/bin/sh
            log='\(stubLog.path)'
            record=$(mktemp "${TMPDIR:-/tmp}/journey-stub.XXXXXX")
            printf 'argv:' >> "$record"
            for a in "$@"; do printf ' %s' "$a" >> "$record"; done
            printf '\\n' >> "$record"
            if [ "$1 $2" = "thread show" ]; then
              cat "$record" >> "$log"; rm -f "$record"
              printf '%s\\n' '{"thread":{"status":"idle","activeRunId":null,"archived":false,"settled":false,"title":"journey","link":""}}'
              exit 0
            fi
            cat >> "$record"
            printf '\\n--\\n' >> "$record"
            cat "$record" >> "$log"; rm -f "$record"
            """
        try script.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        var t3 = stub
        if failT3 {
            t3 = root.appendingPathComponent("t3-failing")
            let failing = """
                #!/bin/sh
                log='\(stubLog.path)'
                printf 't3fail:' >> "$log"
                for a in "$@"; do printf ' %s' "$a" >> "$log"; done
                printf '\\n' >> "$log"
                cat > /dev/null
                echo 'no such thread' >&2
                exit 1
                """
            try failing.write(to: t3, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: t3.path)
        }
        var full = config
        var timing: [String: Any] = ["tick_seconds": 1, "fold_seconds": 5]
        for (key, value) in config["timing"] as? [String: Any] ?? [:] { timing[key] = value }
        full["timing"] = timing
        let real = realpath(root.path, nil).map { pointer -> String in
            defer { free(pointer) }
            return String(cString: pointer)
        } ?? root.path
        full["scope"] = ["only": ["t3:\(thread)"] + scope.map { $0.replacingOccurrences(of: "{root}", with: real) }]
        if var locations = full["locations"] as? [String: Any], let spec = locations["spec"] as? String {
            locations["spec"] = spec.replacingOccurrences(of: "{root}", with: real)
            full["locations"] = locations
        }
        full["notify"] = ["t3_path": t3.path, "blurter_path": stub.path, "commands": ["test": [stub.path, "{id}"]]]
        let data = try JSONSerialization.data(withJSONObject: full, options: [.sortedKeys])
        try data.write(to: root.appendingPathComponent("config.json"))
    }

    func start() throws {
        let process = Process()
        process.executableURL = binary("loadmon-api")
        process.arguments = ["--addr", "127.0.0.1:\(port)", "--data-dir", root.path, "--no-disk-walk"]
        process.standardOutput = FileHandle.nullDevice
        process.standardError = try FileHandle(forWritingTo: {
            let url = root.appendingPathComponent("daemon.log")
            FileManager.default.createFile(atPath: url.path, contents: nil)
            return url
        }())
        try process.run()
        daemon = process
        #expect(waitUntil(60) { self.get("/health")?.hasPrefix("ok ") == true }, "the daemon did not come up")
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
        _ = done.wait(timeout: .now() + 5)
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
        _ = done.wait(timeout: .now() + 5)
        return status
    }

    var stubText: String { (try? String(contentsOf: stubLog, encoding: .utf8)) ?? "" }
    var notifyLog: String { (try? String(contentsOf: root.appendingPathComponent("notify.log"), encoding: .utf8)) ?? "" }
}

private func waitUntil(_ seconds: Double, _ condition: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        if condition() { return true }
        Thread.sleep(forTimeInterval: 0.5)
    }
    return condition()
}

private func burn(_ arguments: [String], environment: [String: String], in directory: URL? = nil) throws -> Process {
    let process = Process()
    process.executableURL = binary("loadmon-burn")
    process.arguments = arguments
    if let directory { process.currentDirectoryURL = directory }
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    return process
}

/// Journeys 1 and 2: a stamped burner opens a `cpu_runaway` incident, in observe mode
/// nothing is sent, and the incident resolves when the burner exits.
@Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
func journeyDetectAndResolveInObserveMode() throws {
    let thread = threadID(1)
    let journey = try Journey(config: [
        "mode": "observe",
        // 0.5 cores, not 2: on a host already at 100% the four burn threads get about one core.
        "rules": ["cpu_runaway": ["cores": 0.5, "seconds": 20], "clear_after_seconds": 5],
    ], thread: thread)
    defer { journey.stop() }
    try journey.start()
    let key = "t3:\(thread)"
    let burner = try burn(["--cpu", "4", "--seconds", "120"], environment: ["T3CODE_THREAD_ID": thread])
    defer { if burner.isRunning { burner.terminate() } }

    // The caller's own workload resolves through its stamp.
    let me = try journey.ctl(["me"], environment: ["T3CODE_THREAD_ID": thread])
    #expect(me.status == 0)
    #expect(me.output.trimmingCharacters(in: .whitespacesAndNewlines) == key)

    var incident: [String: Any]?
    #expect(waitUntil(90) {
        incident = journey.incidents(all: false).first { $0["workload"] as? String == key && $0["rule"] as? String == "cpu_runaway" }
        return incident != nil
    }, "no cpu_runaway incident for \(key); workloads: \(journey.get("/v1/workloads?window=60&limit=5") ?? "")")
    let id = (incident?["id"] as? NSNumber)?.intValue ?? 0
    #expect(incident?["driver"] as? String == "agent")
    #expect(incident?["owner_delivered"] as? Bool == false)
    #expect(journey.get("/health")?.contains("incidents=1 mode=observe") == true)
    let health = journey.object("/v1/health")
    #expect(health?["state"] as? String == "ok" && health?["mode"] as? String == "observe")
    #expect(health?["config_ok"] as? Bool == true && health?["owner_send_ok"] as? Bool == true)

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

    // Journey 2: observe sends nothing. The stub saw only read-only `thread show` polls, and
    // notify.log holds the would-be notice.
    // The driver poll is live (it is read-only): the stub must have been asked about the thread.
    #expect(waitUntil(20) { journey.stubText.contains("argv: thread show --json \(thread) --messages 0") },
            "T3 was never polled")
    let log = journey.notifyLog
    #expect(log.contains("\"dry_run\":true"))
    #expect(log.contains("\"kind\":\"notice\""))
    #expect(log.contains("Incident \(id) · rule cpu_runaway"))
    #expect(log.contains("loadmonctl ack \(id)"))
    for line in journey.stubText.split(separator: "\n") where line.hasPrefix("argv:") {
        #expect(line.hasPrefix("argv: thread show"), "a stub ran with \(line)")
    }

    // Stop the burner: the workload ends and the incident resolves.
    burner.terminate()
    burner.waitUntilExit()
    #expect(waitUntil(60) {
        journey.incidents(all: true).first { ($0["id"] as? NSNumber)?.intValue == id }?["state"] as? String == "resolved"
    }, "incident \(id) did not resolve")
    #expect(journey.incidents(all: false).isEmpty)
}

/// A development run without `scope.only` stays in observe mode, and a config asking for a
/// mode this build does not have is reported as bad.
@Test(.enabled(if: enabled), .timeLimit(.minutes(1)))
func journeyAModeThisBuildLacksIsRefused() throws {
    let unscoped = try Journey(config: ["mode": "notify"])
    defer { unscoped.stop() }
    // Journey sets scope.only; remove it to see the development guard.
    let path = unscoped.root.appendingPathComponent("config.json")
    var object = (try JSONSerialization.jsonObject(with: Data(contentsOf: path))) as? [String: Any] ?? [:]
    object.removeValue(forKey: "scope")
    try JSONSerialization.data(withJSONObject: object).write(to: path)
    try unscoped.start()
    let health = unscoped.get("/health") ?? ""
    #expect(health.contains("mode=observe"))
    #expect(!health.contains("config=bad"))

    let act = try Journey(config: ["mode": "act"])
    defer { act.stop() }
    try act.start()
    let refused = act.get("/health") ?? ""
    #expect(refused.contains("mode=observe"))
    #expect(refused.contains("config=bad"))
}

/// The journeys of phase 5 share this config: `cpu_runaway` at 0.5 cores over 20 seconds, a
/// 15-second grace, and no other rule able to fire within the run.
private func notifyConfig(_ extra: [String: Any] = [:]) -> [String: Any] {
    var config: [String: Any] = [
        "mode": "notify",
        "rules": ["cpu_runaway": ["cores": 0.5, "seconds": 20], "clear_after_seconds": 5, "grace_seconds": 15,
                  "cpu_busy_seconds": 100_000],
    ]
    for (key, value) in extra { config[key] = value }
    return config
}

private func openIncident(_ journey: Journey, _ key: String) -> Int {
    var incident: [String: Any]?
    #expect(waitUntil(90) {
        incident = journey.incidents(all: false).first { $0["workload"] as? String == key && $0["rule"] as? String == "cpu_runaway" }
        return incident != nil
    }, "no cpu_runaway incident for \(key)")
    return (incident?["id"] as? NSNumber)?.intValue ?? 0
}

private func threadSend(_ thread: String) -> String { "thread send --json \(thread) -" }

/// Journey 3, first run: notify mode sends exactly one notice with the incident, the key and
/// the three commands; an ack stops the reminder; escalate tells the owner and applies nothing.
@Test(.enabled(if: enabled), .timeLimit(.minutes(4)))
func journeyNotifyThenAckStopsTheReminder() throws {
    let thread = threadID(3)
    let journey = try Journey(config: notifyConfig(), thread: thread)
    defer { journey.stop() }
    try journey.start()
    let key = "t3:\(thread)"
    let burner = try burn(["--cpu", "4", "--seconds", "240"], environment: ["T3CODE_THREAD_ID": thread])
    defer { if burner.isRunning { burner.terminate() } }
    let id = openIncident(journey, key)
    #expect(journey.get("/health")?.contains("mode=notify") == true)

    #expect(waitUntil(20) { journey.calls(threadSend(thread)).count == 1 }, "no notice; stub: \(journey.stubText.suffix(2000))")
    let notice = journey.calls(threadSend(thread)).first ?? ""
    #expect(notice.contains("[loadmon] This workload's processes are creating excess load on this machine."))
    #expect(notice.contains("Incident \(id) · rule cpu_runaway"))
    #expect(notice.contains("loadmonctl workload \(key)"))
    #expect(notice.contains("loadmonctl ack \(id) --for 30m"))
    #expect(notice.contains("loadmonctl escalate \(id) --reason"))
    #expect(journey.notifyLog.contains("\"dry_run\":false"))

    // The POST rules of section 13.1, on the real listener.
    let ack = "/v1/incidents/\(id)/ack"
    let body = #"{"for_seconds": 1800, "reason": "x"}"#
    #expect(journey.post(ack, body, headers: ["Content-Type": "application/json"]) == 403)
    #expect(journey.post(ack, body, headers: ["Content-Type": "application/json", "X-Loadmon": "1",
                                               "Origin": "http://example.com"]) == 403)
    #expect(journey.post(ack, body, headers: ["Content-Type": "text/plain", "X-Loadmon": "1"]) == 415)

    let acked = try journey.ctl(["ack", "\(id)", "--for", "30m", "--reason", "the journey needs this load", "--json"])
    #expect(acked.status == 0)
    #expect(acked.output.contains("acked_until"))
    #expect(try journey.ctl(["ack", "99999", "--for", "1m", "--reason", "x"]).status == 3)
    #expect(try journey.ctl(["ack", "\(id)", "--for", "1m", "--reason", "   "]).status == 1)

    // Twice the grace: no reminder, still notified.
    Thread.sleep(forTimeInterval: 35)
    #expect(journey.calls(threadSend(thread)).count == 1, "a reminder went out despite the ack")
    let state = journey.incidents(all: false).first { ($0["id"] as? NSNumber)?.intValue == id }?["state"] as? String
    #expect(state == "notified")

    // Escalate hands it to the owner with a problem keyed /agent, once.
    #expect(try journey.ctl(["escalate", "\(id)", "--reason", "the fix would delete the journey's data"]).status == 0)
    #expect(try journey.ctl(["escalate", "\(id)", "--reason", "again"]).status == 0)
    #expect(waitUntil(10) { journey.calls("send --app loadmon --severity problem").count == 1 })
    Thread.sleep(forTimeInterval: 2)
    let problems = journey.calls("send --app loadmon --severity problem")
    #expect(problems.count == 1)
    #expect(problems.first?.contains("--key \(key)/cpu_runaway/\(id)/agent") == true)
    #expect(problems.first?.contains("The agent says: the fix would delete the journey's data") == true)
    #expect(burner.isRunning, "escalate must not touch the processes")
}

/// Journey 3, second run: without an ack the driver gets exactly one reminder, then the owner
/// one escalation, and nothing more.
@Test(.enabled(if: enabled), .timeLimit(.minutes(5)))
func journeyNoAckRemindsOnceThenTellsTheOwner() throws {
    let thread = threadID(4)
    let journey = try Journey(config: notifyConfig(), thread: thread)
    defer { journey.stop() }
    try journey.start()
    let key = "t3:\(thread)"
    let burner = try burn(["--cpu", "4", "--seconds", "280"], environment: ["T3CODE_THREAD_ID": thread])
    defer { if burner.isRunning { burner.terminate() } }
    let id = openIncident(journey, key)
    #expect(waitUntil(20) { journey.calls(threadSend(thread)).count == 1 }, "no notice")
    #expect(waitUntil(40) { journey.calls(threadSend(thread)).count == 2 }, "no reminder")
    #expect(journey.calls(threadSend(thread)).last?.contains("[loadmon] Reminder: incident \(id) is unchanged.") == true)
    let escalation = "send --app loadmon --severity info"
    #expect(waitUntil(40) { journey.calls(escalation).count == 1 }, "no escalation to the owner")
    #expect(journey.calls(escalation).first?.contains("--key \(key)/cpu_runaway/\(id) ") == true)

    Thread.sleep(forTimeInterval: 60)
    #expect(journey.calls(threadSend(thread)).count == 2, "a third driver message went out")
    #expect(journey.calls(escalation).count == 1)
    #expect(journey.calls("send --app loadmon").count == 1)
    #expect(journey.incidents(all: false).first { ($0["id"] as? NSNumber)?.intValue == id }?["state"] as? String == "escalated")
}

/// Section 11.1: a driver send that fails is retried once, then its content goes to the owner.
@Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
func journeyAnUndeliverableNoticeGoesToTheOwner() throws {
    let thread = threadID(5)
    let journey = try Journey(config: notifyConfig(["timing": ["retry_seconds": 2]]), thread: thread, failT3: true)
    defer { journey.stop() }
    try journey.start()
    let key = "t3:\(thread)"
    let burner = try burn(["--cpu", "4", "--seconds", "150"], environment: ["T3CODE_THREAD_ID": thread])
    defer { if burner.isRunning { burner.terminate() } }
    let id = openIncident(journey, key)
    let undelivered = "send --app loadmon --severity info"
    #expect(waitUntil(30) { journey.calls(undelivered).contains { $0.contains("/undelivered") } },
            "the owner never got the undelivered notice; stub: \(journey.stubText.suffix(2000))")
    let sends = journey.stubText.split(separator: "\n").filter { $0.hasPrefix("t3fail: thread send") }
    #expect(sends.count == 2, "expected one send and one retry, got \(sends.count)")
    let owner = journey.calls(undelivered).first { $0.contains("/undelivered") } ?? ""
    #expect(owner.contains("Incident \(id) · rule cpu_runaway"))
    let detail = journey.object("/v1/incidents/\(id)")
    let events = detail?["events"] as? [[String: Any]] ?? []
    #expect(waitUntil(10) {
        (journey.object("/v1/incidents/\(id)")?["events"] as? [[String: Any]] ?? []).filter { $0["kind"] as? String == "send_failed" }.count == 2
    }, "events: \(events)")
    #expect(journey.get("/health")?.contains("owner_send=failing") == false)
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
@Test(.enabled(if: enabled), .timeLimit(.minutes(5)))
func journeyAProjectsUsualBurstStaysQuietUnlessTheDiskIsLow() throws {
    let thread = threadID(6)
    let key = "t3:\(thread)"
    let window = 20
    func config(disk: String) -> [String: Any] {
        [
            "mode": "notify",
            "rules": ["disk_writer": ["seconds": window, "min_gib": 0.05, "written_gib": 1000],
                      "clear_after_seconds": 3, "cooldown_seconds": 0, "grace_seconds": 600],
            "dev": ["force_disk_state": disk],
            // One run trains the profile; a burst within twice its peak is usual. The floor is
            // far above this host's free space only when the test asks for it.
            "profiles": ["min_runs": 1, "margin": 2, "run_quiet_seconds": 8, "run_min_cores": 50,
                         "run_min_written_mib": 60, "measure_reuse_seconds": 0, "retained_min_gib": 100],
        ]
    }
    let journey = try Journey(config: config(disk: "low"), thread: thread, scope: ["project:{root}/*"])
    defer { journey.stop() }
    let repo = try testRepository(journey)
    try journey.start()
    let environment = ["T3CODE_THREAD_ID": thread]
    // disk_writer's share clause needs a whole window of history first.
    Thread.sleep(forTimeInterval: Double(window) + 6)

    // First burst: no profile yet, so disk_writer fires and the thread is told.
    let first = try burn(["--delay", "5", "--write", "400", "--hold", "12"], environment: environment, in: repo)
    #expect(waitUntil(60) { !incidents(journey, key, "disk_writer").isEmpty }, "the first burst opened no disk_writer incident: workload \(journey.get("/v1/workloads/\(key)?window=120") ?? "none"); profiles \(journey.get("/v1/profiles") ?? ""); pressure \(journey.get("/v1/pressure") ?? ""); notify.log \(journey.notifyLog); burner exit \(first.isRunning ? "running" : String(first.terminationStatus)); daemon log \((try? String(contentsOf: journey.root.appendingPathComponent("daemon.log"), encoding: .utf8)) ?? "")")
    first.waitUntilExit()
    #expect(waitUntil(60) { journey.calls("thread send --json \(thread)").count == 1 }, "the first notice was not sent")
    // The run ends after its quiet spell and is filed with its sizes; the incident clears.
    #expect(waitUntil(60) { runs(journey, repo.path).count == 1 }, "the first run was not recorded: \(journey.get("/v1/profiles") ?? "")")
    let learned = runs(journey, repo.path).first
    #expect((learned?["peak_written_window_bytes"] as? NSNumber)?.doubleValue ?? 0 >= 300 * 1_048_576)
    #expect(learned?["size_after_bytes"] is NSNumber)
    #expect(project(journey, repo.path)?["trained"] as? Bool == true)
    #expect(waitUntil(60) { journey.incidents(all: false).isEmpty }, "the first incident did not resolve")

    // Second burst, the same size: within the envelope, so quiet. No incident, no message, and
    // the decision is readable on /v1/profiles and in notify.log.
    let second = try burn(["--delay", "5", "--write", "400", "--hold", "12"], environment: environment, in: repo)
    #expect(waitUntil(60) {
        let log = journey.object("/v1/profiles")?["quiet_log"] as? [[String: Any]] ?? []
        return log.contains { $0["workload"] as? String == key && $0["rule"] as? String == "disk_writer" }
    }, "the usual burst was not recorded as quiet: \(journey.get("/v1/profiles") ?? "")")
    second.waitUntilExit()
    #expect(waitUntil(60) { runs(journey, repo.path).count == 2 }, "the second run was not recorded: \(journey.get("/v1/profiles") ?? "")")
    #expect(incidents(journey, key, "disk_writer").count == 1, "the usual burst opened an incident")
    #expect(journey.calls("thread send --json \(thread)").count == 1, "the usual burst sent a message")
    #expect(journey.notifyLog.contains("\"quiet\":true"))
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
        c["notify"] = (try? JSONSerialization.jsonObject(with: Data(contentsOf: journey.root.appendingPathComponent("config.json")))
            as? [String: Any])?["notify"]
        return c
    }(), options: [.sortedKeys])
    try critical.write(to: journey.root.appendingPathComponent("config.json"))
    let third = try burn(["--delay", "5", "--write", "400", "--hold", "12"], environment: environment, in: repo)
    defer { if third.isRunning { third.terminate() } }
    var fired: [String: Any]?
    #expect(waitUntil(60) {
        fired = incidents(journey, key, "disk_writer").first { ($0["id"] as? NSNumber)?.intValue ?? 0 > 1 }
        return fired != nil
    }, "a burst with the disk below the floor opened no incident")
    let id = (fired?["id"] as? NSNumber)?.intValue ?? 0
    let detail = journey.object("/v1/incidents/\(id)")
    let finding = (detail?["evidence"] as? [String: Any])?["finding"] as? String ?? ""
    #expect(finding.contains("its profile does not apply"), "finding: \(finding)")
    #expect(detail?["severity"] as? String == "critical")
}

/// Journey 7: a run that leaves space behind in its project is the owner's to decide; the
/// incident resolves when the space is freed.
@Test(.enabled(if: enabled), .timeLimit(.minutes(5)))
func journeySpaceAProjectKeepsAfterARunGoesToTheOwner() throws {
    let thread = threadID(7)
    let journey = try Journey(config: [
        "mode": "notify",
        "rules": ["clear_after_seconds": 3, "cpu_busy_seconds": 100_000],
        "profiles": ["run_quiet_seconds": 8, "run_min_cores": 0.3, "run_min_written_mib": 100_000,
                     "measure_reuse_seconds": 0, "retained_min_gib": 0.05, "remeasure_seconds": 3],
    ], thread: thread, scope: ["project:{root}/*"])
    defer { journey.stop() }
    let repo = try testRepository(journey)
    try journey.start()
    let projectKey = "project:\(repo.path)"

    let burner = try burn(["--cpu", "2", "--seconds", "12"], environment: ["T3CODE_THREAD_ID": thread], in: repo)
    defer { if burner.isRunning { burner.terminate() } }
    // Once the size before the run is known, the run leaves 160 MiB behind.
    #expect(waitUntil(60) {
        (project(journey, repo.path)?["running"] as? [String: Any])?["size_before_bytes"] is NSNumber
    }, "the run never started or was never measured: \(journey.get("/v1/profiles") ?? "")")
    let output = repo.appendingPathComponent("build-output.bin")
    try Data(repeating: 7, count: 160 << 20).write(to: output)
    burner.waitUntilExit()

    var incident: [String: Any]?
    #expect(waitUntil(90) {
        incident = journey.incidents(all: false).first { $0["workload"] as? String == projectKey }
        return incident != nil
    }, "no incident for the space kept: \(journey.get("/v1/profiles") ?? "")")
    #expect(incident?["rule"] as? String == "disk_retained")
    #expect(incident?["driver"] as? String == "owner")
    #expect(waitUntil(30) { journey.calls("send --app loadmon --severity info").contains { $0.contains("disk_retained on repo") } },
            "the owner was not told: \(journey.stubText)")
    let told = journey.calls("send --app loadmon --severity info").first { $0.contains("disk_retained on repo") } ?? ""
    #expect(told.contains("Project repo kept 160 MiB more on disk after its run ended"))
    // The send went through, so the incident says so (🎯T7.3).
    #expect(waitUntil(15) {
        journey.incidents(all: false).first { $0["workload"] as? String == projectKey }?["owner_delivered"] as? Bool == true
    }, "owner_delivered never became true: \(journey.incidents(all: false))")

    // Freed: the next measurement clears the alert, the incident resolves, and the owner gets an ok.
    try FileManager.default.removeItem(at: output)
    #expect(waitUntil(60) { journey.incidents(all: false).isEmpty }, "the incident did not resolve after the space was freed")
    #expect(waitUntil(30) { journey.calls("send --app loadmon --severity ok").contains { $0.contains("Resolved: disk_retained on repo") } },
            "the owner got no ok")
}

/// Journey 8: a run that leaves space in its project's own location outside the tree (its
/// DerivedData folder, named in the curator's spec) is counted, and the owner is told.
@Test(.enabled(if: enabled), .timeLimit(.minutes(5)))
func journeySpaceKeptInAProjectsLocationOutsideItsTreeGoesToTheOwner() throws {
    let thread = threadID(8)
    let journey = try Journey(config: [
        "mode": "notify",
        "rules": ["clear_after_seconds": 3, "cpu_busy_seconds": 100_000],
        "profiles": ["run_quiet_seconds": 8, "run_min_cores": 0.3, "run_min_written_mib": 100_000,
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

    let burner = try burn(["--cpu", "2", "--seconds", "12"], environment: ["T3CODE_THREAD_ID": thread], in: repo)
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
    #expect(waitUntil(60) {
        (project(journey, repo.path)?["running"] as? [String: Any])?["size_before_bytes"] is NSNumber
    }, "the run never started or was never measured: \(journey.get("/v1/profiles") ?? "")")
    // The run's output lands outside the repository, where only the spec says it belongs.
    let output = derived.appendingPathComponent("Build/output.bin")
    try FileManager.default.createDirectory(at: output.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data(repeating: 7, count: 160 << 20).write(to: output)
    burner.waitUntilExit()

    var incident: [String: Any]?
    #expect(waitUntil(90) {
        incident = journey.incidents(all: false).first { $0["workload"] as? String == projectKey }
        return incident != nil
    }, "no incident for the space kept: \(journey.get("/v1/profiles") ?? "")")
    #expect(incident?["rule"] as? String == "disk_retained")
    #expect(incident?["driver"] as? String == "owner")
    #expect(waitUntil(30) { journey.calls("send --app loadmon --severity info").contains { $0.contains("disk_retained on repo") } },
            "the owner was not told: \(journey.stubText)")
    let told = journey.calls("send --app loadmon --severity info").first { $0.contains("disk_retained on repo") } ?? ""
    #expect(told.contains("Project repo kept 160 MiB more on disk after its run ended"))

    try FileManager.default.removeItem(at: output)
    #expect(waitUntil(60) { journey.incidents(all: false).isEmpty }, "the incident did not resolve after the space was freed")
}

/// Journey 9: a workload's hour of writes survives a restart of the daemon (🎯T7.1). After the
/// restart the in-memory hour is empty; stored rows fill the part before it.
@Test(.enabled(if: enabled), .timeLimit(.minutes(4)))
func journeyAWorkloadsHourSurvivesARestart() throws {
    let thread = threadID(9)
    let journey = try Journey(config: ["mode": "observe"], thread: thread)
    defer { journey.stop() }
    try journey.start()
    let key = "t3:\(thread)"
    func written() -> Double {
        let list = journey.object("/v1/workloads?window=3600&sort=written&limit=500")?["workloads"] as? [[String: Any]] ?? []
        return (list.first { $0["key"] as? String == key }?["written_bytes"] as? NSNumber)?.doubleValue ?? 0
    }
    let burner = try burn(["--delay", "3", "--write", "300", "--hold", "8"], environment: ["T3CODE_THREAD_ID": thread],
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
    #expect((overview["health"] as? [String: Any])?["state"] as? String == "ok")
    #expect(journey.get("/v1/overview?window=5") == nil)
}
