// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import Testing

/// Journeys of docs/design.md section 19.3: the real daemon binary, the real kernel and the
/// real API, with only the outbound commands stubbed. Run with `make journey`.

private let enabled = ProcessInfo.processInfo.environment["LOADMON_JOURNEY"] == "1"
private let thread = "00000000-0000-4000-8000-000000000001"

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

    init(config: [String: Any]) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-journey-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        port = freePort()
        stubLog = root.appendingPathComponent("stub.log")
        // The stub records its argv and stdin; for `thread show` it prints an idle thread.
        let stub = root.appendingPathComponent("stub")
        let script = """
            #!/bin/sh
            log='\(stubLog.path)'
            printf 'argv:' >> "$log"
            for a in "$@"; do printf ' %s' "$a" >> "$log"; done
            printf '\\n' >> "$log"
            if [ "$1 $2" = "thread show" ]; then
              printf '%s\\n' '{"thread":{"status":"idle","activeRunId":null,"archived":false,"settled":false,"title":"journey","link":""}}'
              exit 0
            fi
            cat >> "$log"
            printf '\\n--\\n' >> "$log"
            """
        try script.write(to: stub, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub.path)
        var full = config
        full["timing"] = ["tick_seconds": 1, "fold_seconds": 5]
        full["scope"] = ["only": ["owner:test:*", "t3:00000000-*"]]
        full["notify"] = ["t3_path": stub.path, "blurter_path": stub.path, "commands": ["test": [stub.path, "{id}"]]]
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
        #expect(waitUntil(20) { self.get("/health")?.hasPrefix("ok ") == true }, "the daemon did not come up")
    }

    func stop() {
        if let daemon, daemon.isRunning {
            daemon.terminate()
            daemon.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: root)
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

private func burn(_ arguments: [String], environment: [String: String]) throws -> Process {
    let process = Process()
    process.executableURL = binary("loadmon-burn")
    process.arguments = arguments
    process.environment = ProcessInfo.processInfo.environment.merging(environment) { $1 }
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    return process
}

/// Journeys 1 and 2: a stamped burner opens a `cpu_runaway` incident, in observe mode
/// nothing is sent, and the incident resolves when the burner exits.
@Test(.enabled(if: enabled), .timeLimit(.minutes(3)))
func journeyDetectAndResolveInObserveMode() throws {
    let journey = try Journey(config: [
        "mode": "observe",
        // 0.5 cores, not 2: on a host already at 100% the four burn threads get about one core.
        "rules": ["cpu_runaway": ["cores": 0.5, "seconds": 20], "clear_after_seconds": 5],
    ])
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
    #expect(journey.get("/health")?.contains("incidents=1 mode=observe") == true)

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
    let journey = try Journey(config: ["mode": "notify"])
    defer { journey.stop() }
    try journey.start()
    let health = journey.get("/health") ?? ""
    #expect(health.contains("mode=observe"))
    #expect(health.contains("config=bad"))
}
