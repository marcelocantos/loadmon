// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

/// A thin client of the Loadmon daemon's loopback API. Section 14 of docs/design.md.

let version = "0.14.0"

enum Exit {
    static let ok: Int32 = 0
    static let fail: Int32 = 1
    static let critical: Int32 = 2
    static let unknown: Int32 = 3
    static let unreachable: Int32 = 4
    static let usage: Int32 = 64
}

/// The gates of section 19.4.
enum Gate {
    /// The daemon's own CPU, the disk tree's work aside: that has its own budget below.
    static let daemonCPUPercent = 1.0
    /// The disk tree's accepted budget (🎯T2.8): at most 5% of a core for each of its two
    /// workers. Rebased into its own gate on 2026-12-11 (🎯T5, owner decision); the 1% above
    /// predates the tree.
    static let diskTreeCPUPercent = 2 * 5.0
    /// The disk tree's resident cost per node, from 🎯T2.8's measurement (110 MiB for 704k
    /// nodes). The memory gate is `residentMiB` plus this for each node the tree holds.
    static let diskTreeBytesPerNode = 164.0
    static let appCPUPercent = 0.3
    static let residentMiB = 150.0
    static let writtenMiBPerHour = 5.0
    /// Each new process the daemon records costs about this much: its row, its minute rows and
    /// index entries in the WAL (0.6 KiB, measured on a copy of the live database on 2026-11-15),
    /// written again by the checkpoint. Writes follow process churn, so the gate allows for it.
    static let writtenKiBPerNewProcess = 1.2
    static let workloadsP95Ms = 20.0
    static let graphP95Ms = 10.0
    static let latencySamples = 40
    static let walkWaitSeconds = 1800.0
    /// How many times a window that a census interrupted starts again.
    static let censusRestarts = 3
}

let usage = """
    loadmonctl \(version)
    usage: loadmonctl [--addr 127.0.0.1:\(LoadmonAPI.defaultPort)] [--host PEER] [--json] <command> [args]

    --host PEER asks another Mac's own daemon through the SSH forward the local daemon keeps
    for it (config.json `peers`). PEER is its id, name or SSH host. `selfcheck`, `me`,
    `peers` and `test-alert` refuse --host. `test-alert` checks alert handoff on this Mac.

    Commands:
      status                              health line, pressure and open incidents
      peers                               the other Macs the local daemon forwards to
      culprits [--window 15m] [--limit N] what strains the machine and which workloads do it
      containers                          live Docker container resource usage
      executable-evidence [--history-seconds N] [--schedule-minutes N] [--forecast-minutes N [--forecast-slot-minutes M]]
                          [--services] <exe:PATH|root:PATH|keg:FORMULA> ...
      pressure                            machine pressure; exit 0 ok, 1 busy, 2 critical
      me                                  the workload this command runs in; exit 3 when unresolved
      workloads [--window 15m] [--sort cpu|mem|written|net|gpu] [--limit N]
      workload <key> [--window 15m]       one workload and its heaviest processes; exit 3 unknown
      incidents [--all]                   open incidents (or all)
      incident <id>                       one incident with evidence and events; exit 3 unknown
      test-alert                          labeled quiet test of the configured sen; exit 0 quiet receipt, 3 unknown, 1 failure. Blurter is not verified
      selfcheck [--minutes 10]            measure Loadmon's own cost against its gates; exit 1 on a failure
      profiles [--project PATH]           each project's usual runs, and what its profile keeps quiet
      locations [--candidates [--all] [--project PATH]]
                                          space kept outside project trees; --candidates: where runs write

    Durations take s, m or h. Exit 4 when the daemon does not answer.
    --help-agent explains incidents, and how to read a test alert.
    """

let agentHelp = """
    loadmonctl talks to Loadmon, which watches this Mac's load and attributes it to the
    workload that drives it: a T3 Code thread, a Claude session, an agent, an app or a service.

    Before heavy work (big builds, test matrices, simulators), run `loadmonctl pressure`.
    Exit 0 means go ahead; 1 means the machine is busy, so defer what you can; 2 means
    memory or disk is critical, so do not start heavy work.

    `loadmonctl me` prints the workload you are running in. `loadmonctl workload <key>`
    shows its heaviest processes.

    An incident is Loadmon recording that a workload's processes are creating excess load:
    for example a dev server or watcher left running after the work ended, a runaway
    process, memory growth, or a disk filling up. A memory incident includes the
    offending process's arguments. It names the rule, the evidence and the
    heaviest processes, and resolves by itself once the load is gone.

    Loadmon only records incidents. It messages no one, never kills processes and never
    deletes files. Sentinel reads them and decides who is told and what is done.

    `loadmonctl incident <id>` shows an incident's evidence and history.
    All commands accept --json for the raw API object. Exit 4: the daemon is not running.

    `loadmonctl executable-evidence [--history-seconds N] [--schedule-minutes N]
    [--forecast-minutes N] exe:PATH root:DIR keg:FORMULA ...` is the batch
    query for quiet upgrades (GET /v1/executables/evidence). Check `fresh`, then each
    scope's `instances` (a process running now), `file.differs_from_last_observed`, and
    `history.generations` (file generations; a binary replaced in place shows as
    several). `forecast.candidate_windows` are quiet slots; trust them only when
    `forecast.replay.assessment` is "supported" and recheck `instances` just before
    changing anything. `loadmon-api --help-agent` documents every field.

    `loadmonctl test-alert` checks alert handoff on this Mac. The daemon runs
    `sen event --source loadmon --kind test.alert --id <id> --ack` on the sen_path
    in config.json and waits. It opens no incident and changes no threshold.
    Exit 0: sen printed one JSON receipt for that id with paging false. That is
    handoff and sen's receipt. Exit 3: sen exited 0 but did not print that
    receipt, so delivery is unknown and paging is unknown. Exit 1: sen was
    missing, refused the call, timed out, or said paging is true; the failure
    line says which and what to do next. A receipt with paging true is a
    failure, not a quiet test. Blurter and any owner notification are not
    checked. sen exiting 0 is not their receipt. The sen installed today
    rejects --ack and exits 2 before it contacts Sentinel, which means nothing
    was sent. The command refuses --host. The report's ok field is true only
    on exit 0.
    """

// MARK: Arguments

var arguments = Array(CommandLine.arguments.dropFirst())
if arguments.contains("--version") {
    print(version)
    exit(Exit.ok)
}
if arguments.contains("--help-agent") {
    print(usage)
    print(agentHelp)
    exit(Exit.ok)
}
if arguments.isEmpty || arguments.contains("--help") || arguments.contains("-h") {
    print(usage)
    exit(arguments.isEmpty ? Exit.usage : Exit.ok)
}

func take(_ name: String) -> String? {
    guard let index = arguments.firstIndex(of: name) else { return nil }
    guard index + 1 < arguments.count else {
        fputs("loadmonctl: \(name) needs a value\n", stderr)
        exit(Exit.usage)
    }
    let value = arguments[index + 1]
    arguments.removeSubrange(index...(index + 1))
    return value
}

func flag(_ name: String) -> Bool {
    guard let index = arguments.firstIndex(of: name) else { return false }
    arguments.remove(at: index)
    return true
}

func fail(_ message: String, _ code: Int32 = Exit.usage) -> Never {
    fputs("loadmonctl: \(message)\n", stderr)
    exit(code)
}

/// `true` or `false` only when sen's receipt named paging. Otherwise it is unknown.
func pagingText(_ value: Any?) -> String {
    guard let number = value as? NSNumber, CFGetTypeID(number) == CFBooleanGetTypeID() else { return "unknown" }
    return number.boolValue ? "true" : "false"
}

/// `90`, `90s`, `15m`, `2h` in seconds.
func duration(_ text: String) -> Double? {
    let units: [Character: Double] = ["s": 1, "m": 60, "h": 3600]
    var number = text
    var scale = 1.0
    if let last = text.last, let unit = units[last] {
        number = String(text.dropLast())
        scale = unit
    }
    guard let value = Double(number), value.isFinite, value > 0 else { return nil }
    return value * scale
}

func durationOption(_ name: String, default value: Double) -> Double {
    guard let raw = take(name) else { return value }
    guard let seconds = duration(raw) else { fail("bad \(name)") }
    return seconds
}

func intOption(_ name: String, default value: Int) -> Int {
    guard let raw = take(name) else { return value }
    guard let number = Int(raw), number > 0 else { fail("bad \(name)") }
    return number
}

let addr = take("--addr") ?? "\(LoadmonAPI.defaultHost):\(LoadmonAPI.defaultPort)"
guard addr.hasPrefix("127.0.0.1:") || addr.hasPrefix("localhost:"), UInt16(addr.split(separator: ":").last ?? "") != nil else {
    fail("--addr must be 127.0.0.1:<port>")
}
let json = flag("--json")
/// The local daemon. `--host` swaps in a peer's forward once the local daemon has named it.
var endpoint = DaemonEndpoint(port: UInt16(addr.split(separator: ":").last ?? "") ?? LoadmonAPI.defaultPort)
let hostArgument = take("--host")
/// The peer `--host` named, for messages and the machine line.
var peer: PeerInfo?

// MARK: HTTP

/// How long one request may take. `selfcheck` waits longer: it runs for ten minutes on a host
/// that may be at a load average in the hundreds, where a kernel process-list stall makes any
/// one answer slow, and one slow answer must not end the measurement (🎯T5).
let requestSeconds: TimeInterval = CommandLine.arguments.contains("selfcheck") ? 60 : 15

let session: URLSession = {
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = requestSeconds
    config.urlCache = nil
    return URLSession(configuration: config)
}()

struct Response {
    var status: Int
    var data: Data
    /// The daemon's CPU time for the reply (`X-Loadmon-CPU-Ms`), when it sent one.
    var cpuMs: Double? = nil
    var object: [String: Any]? { (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] }
    var text: String { String(decoding: data, as: UTF8.self) }
}

/// GET a path; exits 4 when the daemon does not answer.
func loadAverage() -> Double {
    var loads = [Double](repeating: 0, count: 3)
    return getloadavg(&loads, 3) == 3 ? loads[0] : 0
}

func get(_ path: String) -> Response {
    guard let request = endpoint.request(path, timeout: requestSeconds) else { fail("bad path \(path)") }
    let done = DispatchSemaphore(value: 0)
    var result: Response?
    session.dataTask(with: request) { data, response, _ in
        if let response = response as? HTTPURLResponse {
            result = Response(status: response.statusCode, data: data ?? Data(),
                              cpuMs: (response.value(forHTTPHeaderField: "X-Loadmon-CPU-Ms")).flatMap(Double.init))
        }
        done.signal()
    }.resume()
    _ = done.wait(timeout: .now() + requestSeconds)
    guard let result else {
        if let peer {
            fail("\(peer.name) does not answer through its SSH forward (\(peer.state)\(peer.error.map { ": " + $0 } ?? ""))",
                 Exit.unreachable)
        }
        fail("the daemon at \(endpoint.base) does not answer", Exit.unreachable)
    }
    return result
}

/// POST a JSON body with the headers the daemon requires (section 13.1).
func postJSON(_ path: String, _ body: Data) -> Response {
    guard let url = URL(string: endpoint.base + path) else { fail("bad path \(path)") }
    var request = URLRequest(url: url, timeoutInterval: requestSeconds)
    request.httpMethod = "POST"
    request.httpBody = body
    request.setValue("application/json", forHTTPHeaderField: "Content-Type")
    request.setValue("1", forHTTPHeaderField: "X-Loadmon")
    let done = DispatchSemaphore(value: 0)
    var result: Response?
    session.dataTask(with: request) { data, response, _ in
        if let response = response as? HTTPURLResponse {
            result = Response(status: response.statusCode, data: data ?? Data(),
                              cpuMs: (response.value(forHTTPHeaderField: "X-Loadmon-CPU-Ms")).flatMap(Double.init))
        }
        done.signal()
    }.resume()
    _ = done.wait(timeout: .now() + requestSeconds)
    guard let result else {
        fail("the daemon at \(endpoint.base) does not answer", Exit.unreachable)
    }
    return result
}

func getObject(_ path: String) -> [String: Any] {
    let response = get(path)
    guard response.status == 200, let object = response.object else {
        fail("GET \(path): \(response.status) \(response.text.prefix(200))", Exit.fail)
    }
    return object
}

func printJSON(_ object: Any) {
    guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]) else { return }
    print(String(decoding: data, as: UTF8.self))
}

func number(_ value: Any?) -> Double { (value as? NSNumber)?.doubleValue ?? 0 }

func bytes(_ value: Any?) -> String {
    let v = number(value)
    let gib = Double(1 << 30)
    let mib = Double(1 << 20)
    if v >= gib { return String(format: "%.1f GiB", v / gib) }
    if v >= mib { return String(format: "%.0f MiB", v / mib) }
    return String(format: "%.0f KiB", v / 1024)
}

func pad(_ text: String, _ width: Int) -> String {
    text.count >= width ? text : text + String(repeating: " ", count: width - text.count)
}

func clock(_ value: Any?) -> String {
    guard let ts = (value as? NSNumber)?.doubleValue else { return "-" }
    let formatter = DateFormatter()
    formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
    return formatter.string(from: Date(timeIntervalSince1970: ts))
}

/// Workload keys pass the daemon's target filter as they are; anything else is percent-encoded.
func segment(_ text: String) -> String {
    text.addingPercentEncoding(withAllowedCharacters: .alphanumerics.union(CharacterSet(charactersIn: "-._:@"))) ?? text
}

func incidentRows(_ incidents: [[String: Any]]) {
    guard !incidents.isEmpty else {
        print("no incidents")
        return
    }
    print(pad("ID", 6) + pad("STATE", 11) + pad("SEVERITY", 10) + pad("RULE", 16) + pad("OPENED", 21) + "WORKLOAD")
    for incident in incidents {
        print(pad("\(Int(number(incident["id"])))", 6) + pad(incident["state"] as? String ?? "", 11)
            + pad(incident["severity"] as? String ?? "", 10) + pad(incident["rule"] as? String ?? "", 16)
            + pad(clock(incident["opened"]), 21) + (incident["workload"] as? String ?? "(machine)"))
    }
}

/// The menu-bar app's pid, by process name.
func appProcess() -> pid_t? {
    let count = proc_listallpids(nil, 0)
    guard count > 0 else { return nil }
    var pids = [pid_t](repeating: 0, count: Int(count) * 2)
    let filled = proc_listallpids(&pids, Int32(pids.count * MemoryLayout<pid_t>.size))
    guard filled > 0 else { return nil }
    for pid in pids.prefix(Int(filled)) where pid > 0 {
        var name = [CChar](repeating: 0, count: 64)
        guard proc_name(pid, &name, UInt32(name.count)) > 0 else { continue }
        if String(cString: name) == "Loadmon", getuid() == processUID(pid) { return pid }
    }
    return nil
}

func processUID(_ pid: pid_t) -> uid_t? {
    var info = proc_bsdshortinfo()
    let size = Int32(MemoryLayout<proc_bsdshortinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, size) == size else { return nil }
    return info.pbsi_uid
}

/// User plus system CPU of a process, in nanoseconds.
func cpuNs(_ pid: pid_t) -> UInt64? {
    var usage = rusage_info_v4()
    let ok = withUnsafeMutablePointer(to: &usage) { pointer in
        pointer.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) { proc_pid_rusage(pid, RUSAGE_INFO_V4, $0) }
    }
    guard ok == 0 else { return nil }
    var timebase = mach_timebase_info_data_t()
    mach_timebase_info(&timebase)
    let ticks = usage.ri_user_time &+ usage.ri_system_time
    return ticks * UInt64(timebase.numer) / UInt64(timebase.denom)
}

// MARK: Commands

guard !arguments.isEmpty else { fail("no command") }
let command = arguments.removeFirst()

if let hostArgument {
    guard command != "selfcheck", command != "me", command != "peers", command != "test-alert" else {
        fail("\(command) does not take --host")
    }
    let peers = PeerInfo.decode(getObject("/v1/peers"))
    guard let found = peers.first(where: { $0.matches(hostArgument) }) else {
        fail("no peer \(hostArgument); the local daemon forwards to: "
             + (peers.isEmpty ? "none (config.json peers)" : peers.map(\.id).joined(separator: ", ")))
    }
    peer = found
    endpoint = found.endpoint
    if !json { print("machine: \(found.name) (ssh \(found.ssh), forward \(found.state))") }
}

switch command {
case "peers":
    let object = getObject("/v1/peers")
    if json {
        printJSON(object)
        exit(Exit.ok)
    }
    let rows = object["peers"] as? [[String: Any]] ?? []
    if rows.isEmpty { print("no peers (config.json peers)") }
    for row in rows {
        print(pad(row["id"] as? String ?? "", 16) + pad(row["state"] as? String ?? "", 12)
            + pad("127.0.0.1:\(Int(number(row["local_port"])))", 18) + (row["ssh"] as? String ?? "")
            + ((row["error"] as? String).map { "  " + $0 } ?? ""))
    }
    exit(Exit.ok)

case "culprits":
    let window = durationOption("--window", default: 900)
    let limit = intOption("--limit", default: 8)
    let response = get("/v1/culprits?window=\(Int(window))&limit=\(limit)")
    guard response.status == 200 else { fail("GET /v1/culprits: \(response.status) \(response.text.prefix(200))", Exit.fail) }
    if json {
        print(response.text)
        exit(Exit.ok)
    }
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    guard let report = try? decoder.decode(CulpritReport.self, from: response.data) else {
        fail("GET /v1/culprits: the reply does not decode as a culprit report", Exit.fail)
    }
    let machine = report.machine
    print(String(format: "machine: %.1f of %d cores busy, memory %.0f%% of %@ (%@), disk busy %.0f%% over %.0f s",
                 machine.usedCores, machine.ncpu, machine.memPercent, bytes(machine.ramBytes), machine.memState,
                 machine.diskBusyPercent, machine.seconds))
    for finding in report.findings { print("finding: \(finding.headline)") }
    print(pad("CORES", 8) + pad("MEMORY", 10) + pad("WRITTEN", 10) + pad("KIND", 10) + "WORKLOAD")
    for load in report.workloads.map(\.load) {
        print(pad(String(format: "%.2f", load.cores), 8) + pad(bytes(load.memBytes), 10) + pad(bytes(load.writtenBytes), 10)
            + pad(load.kindLabel, 10) + load.name)
    }
    print("\(report.workloads.count) of \(report.workloadsTotal) workloads")
    exit(Exit.ok)

case "status":
    let health = get("/health")
    let pressure = getObject("/v1/pressure")
    let incidents = getObject("/v1/incidents")
    if json {
        printJSON(["health": health.text.trimmingCharacters(in: .newlines), "pressure": pressure, "incidents": incidents])
    } else {
        print(health.text.trimmingCharacters(in: .newlines))
        print("pressure: \(pressure["level"] as? String ?? "?") — \(pressure["advice"] as? String ?? "")")
        incidentRows(incidents["incidents"] as? [[String: Any]] ?? [])
    }
    exit(health.status == 200 ? Exit.ok : Exit.fail)

case "executable-evidence":
    let services = arguments.contains("--services")
    if services { arguments.removeAll { $0 == "--services" } }
    var history = ""
    var schedules = ""
    var forecast = ""
    if let index = arguments.firstIndex(of: "--forecast-minutes") {
        guard index + 1 < arguments.count, let minutes = Int(arguments[index + 1]),
              (1...1440).contains(minutes) else { fail("expected --forecast-minutes 1 through 1440") }
        forecast = "&forecast_minutes=\(minutes)"
        arguments.removeSubrange(index...index + 1)
    }
    if let index = arguments.firstIndex(of: "--forecast-slot-minutes") {
        guard index + 1 < arguments.count, let minutes = Int(arguments[index + 1]),
              (5...120).contains(minutes) else { fail("expected --forecast-slot-minutes 5 through 120") }
        forecast += "&forecast_slot_minutes=\(minutes)"
        arguments.removeSubrange(index...index + 1)
    }
    if let index = arguments.firstIndex(of: "--schedule-minutes") {
        guard index + 1 < arguments.count, let minutes = Int(arguments[index + 1]),
              (1...1440).contains(minutes) else { fail("expected --schedule-minutes 1 through 1440") }
        schedules = "&schedule_minutes=\(minutes)"
        arguments.removeSubrange(index...index + 1)
    }
    if let index = arguments.firstIndex(of: "--history-seconds") {
        guard index + 1 < arguments.count, let seconds = Int(arguments[index + 1]),
              (1...604800).contains(seconds) else { fail("expected --history-seconds 1 through 604800") }
        history = "&history_seconds=\(seconds)"
        arguments.removeSubrange(index...index + 1)
    }
    let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/")
    guard (1...8).contains(arguments.count) else { fail("expected 1 to 8 scopes") }
    let query = arguments.enumerated().map { index, argument -> String in
        let parts = argument.split(separator: ":", maxSplits: 1)
        guard parts.count == 2, parts[0] == "exe" || parts[0] == "root" || parts[0] == "keg",
              let path = parts[1].addingPercentEncoding(withAllowedCharacters: allowed) else {
            fail("expected exe:PATH, root:PATH or keg:FORMULA")
        }
        return "\(parts[0]).\(index)=\(path)"
    }.joined(separator: "&")
    let target = "/v1/executables/evidence?" + query + history + schedules + forecast + (services ? "&services=1" : "")
    guard target.count <= 512 else { fail("scope query exceeds 512 characters") }
    printJSON(getObject(target))
case "containers":
    let snapshot = getObject("/v1/containers")
    if json {
        printJSON(snapshot)
    } else if snapshot["available"] as? Bool != true {
        print("Docker Engine unavailable")
    } else {
        let rows = snapshot["containers"] as? [[String: Any]] ?? []
        if rows.isEmpty { print("No running Docker containers") }
        for row in rows {
            let name = row["name"] as? String ?? "?"
            let id = String((row["id"] as? String ?? "").prefix(12))
            guard let stats = row["stats"] as? [String: Any] else {
                print("\(name) [\(id)]  stats unavailable")
                continue
            }
            func size(_ key: String) -> String { stats[key] is NSNumber ? bytes(stats[key]) : "—" }
            let cpu = (stats["cpu_cores"] as? NSNumber).map { String(format: "%.2f", $0.doubleValue) } ?? "—"
            let pids = (stats["pids"] as? NSNumber)?.stringValue ?? "—"
            print("\(name) [\(id)]  CPU \(cpu) cores  Mem \(size("memory_bytes")) / \(size("memory_limit_bytes"))  "
                  + "Net ↓ \(size("network_rx_bytes")) ↑ \(size("network_tx_bytes"))  "
                  + "Block R \(size("block_read_bytes")) W \(size("block_write_bytes"))  PIDs \(pids)")
        }
        if Int(number(snapshot["container_count"])) > rows.count {
            print("Showing \(rows.count) of \(Int(number(snapshot["container_count"]))) containers")
        }
    }
    exit(Exit.ok)

case "pressure":
    let pressure = getObject("/v1/pressure")
    if json {
        printJSON(pressure)
    } else {
        let cpu = pressure["cpu"] as? [String: Any] ?? [:]
        let mem = pressure["memory"] as? [String: Any] ?? [:]
        let disk = pressure["disk"] as? [String: Any] ?? [:]
        print("level: \(pressure["level"] as? String ?? "?")")
        print(String(format: "cpu: %@ %.0f%%", cpu["state"] as? String ?? "?", number(cpu["percent"])))
        print(String(format: "memory: %@ %.0f%% pressure %d swap %@", mem["state"] as? String ?? "?", number(mem["percent"]),
                     Int(number(mem["pressure"])), bytes(mem["swap_bytes"])))
        var line = "disk: \(disk["state"] as? String ?? "?") \(bytes(disk["free_bytes"])) free"
        if let hours = disk["hours_to_full"] as? NSNumber { line += String(format: ", full in %.1f h", hours.doubleValue) }
        print(line)
        print(pressure["advice"] as? String ?? "")
    }
    switch pressure["level"] as? String {
    case "ok": exit(Exit.ok)
    case "busy": exit(Exit.fail)
    default: exit(Exit.critical)
    }

case "me":
    let response = get("/v1/resolve?pid=\(getpid())")
    guard response.status == 200, let key = response.object?["workload"] as? String else {
        if json { printJSON(["workload": NSNull()]) } else { print("unresolved") }
        exit(Exit.unknown)
    }
    if json { printJSON(["workload": key]) } else { print(key) }
    exit(Exit.ok)

case "workloads":
    let window = durationOption("--window", default: 900)
    let sort = take("--sort") ?? "cpu"
    let limit = intOption("--limit", default: 25)
    let object = getObject("/v1/workloads?window=\(Int(window))&sort=\(segment(sort))&limit=\(limit)")
    if json {
        printJSON(object)
        exit(Exit.ok)
    }
    let system = object["system"] as? [String: Any] ?? [:]
    let unobserved = object["unobserved"] as? [String: Any] ?? [:]
    print(String(format: "window %.0f s · machine %.1f cores · unobserved %.1f cores", window,
                 number(system["cpu_cores"]), number(unobserved["cpu_cores"])))
    print(pad("CORES", 8) + pad("MEM", 11) + pad("WRITTEN", 11) + pad("PROCS", 7) + "WORKLOAD")
    for row in object["workloads"] as? [[String: Any]] ?? [] {
        let title = row["title"] as? String ?? ""
        let key = row["key"] as? String ?? ""
        let cores: String = pad(String(format: "%.2f", number(row["cpu_cores"])), 8)
        let sizes: String = pad(bytes(row["mem_bytes"]), 11) + pad(bytes(row["written_bytes"]), 11)
        let procs: String = pad("\(Int(number(row["procs"])))", 7)
        let suffix: String = title.isEmpty || key.hasSuffix(title) ? "" : "  (\(title))"
        print(cores + sizes + procs + key + suffix)
    }
    exit(Exit.ok)

case "workload":
    guard let key = arguments.first(where: { !$0.hasPrefix("--") }) else { fail("workload needs a key") }
    arguments.removeAll { $0 == key }
    let window = durationOption("--window", default: 900)
    let response = get("/v1/workloads/\(segment(key))?window=\(Int(window))")
    if response.status == 404 { fail("no workload \(key)", Exit.unknown) }
    guard response.status == 200, let object = response.object else { fail("\(response.status) \(response.text.prefix(200))", Exit.fail) }
    if json {
        printJSON(object)
        exit(Exit.ok)
    }
    print("\(key)  \(object["title"] as? String ?? "")")
    print(String(format: "%.2f cores · %@ memory · %@ written · %d live processes · window %.0f s",
                 number(object["cpu_cores"]), bytes(object["mem_bytes"]), bytes(object["written_bytes"]),
                 Int(number(object["live_processes"])), number(object["window"])))
    print(pad("PID", 8) + pad("CORES", 8) + pad("MEM", 11) + pad("WRITTEN", 11) + pad("NAME", 24) + "CWD")
    for row in object["processes"] as? [[String: Any]] ?? [] {
        print(pad("\(Int(number(row["pid"])))", 8) + pad(String(format: "%.2f", number(row["cpu_cores"])), 8)
            + pad(bytes(row["mem_bytes"]), 11) + pad(bytes(row["written_bytes"]), 11)
            + pad(row["name"] as? String ?? "", 24) + (row["cwd"] as? String ?? ""))
    }
    exit(Exit.ok)

case "incidents":
    let all = flag("--all")
    let object = getObject("/v1/incidents?state=\(all ? "all" : "open")")
    if json { printJSON(object) } else { incidentRows(object["incidents"] as? [[String: Any]] ?? []) }
    exit(Exit.ok)

case "incident":
    guard let raw = arguments.first, let id = Int(raw), id > 0 else { fail("incident needs an id") }
    let response = get("/v1/incidents/\(id)")
    if response.status == 404 { fail("no incident \(id)", Exit.unknown) }
    guard response.status == 200, let object = response.object else { fail("\(response.status) \(response.text.prefix(200))", Exit.fail) }
    if json {
        printJSON(object)
        exit(Exit.ok)
    }
    let evidence = object["evidence"] as? [String: Any] ?? [:]
    print("Incident \(id) · \(object["rule"] as? String ?? "") · \(object["severity"] as? String ?? "") · \(object["state"] as? String ?? "")")
    print("Workload: \(object["workload"] as? String ?? "(machine)")")
    print("Opened: \(clock(object["opened"]))" + ((object["resolved"] as? NSNumber).map { "  Resolved: \(clock($0))" } ?? ""))
    print(evidence["finding"] as? String ?? "")
    let processes = evidence["processes"] as? [[String: Any]] ?? []
    if !processes.isEmpty {
        print("")
        print(pad("PID", 8) + pad("CORES", 8) + pad("MEM", 11) + pad("WRITTEN", 11) + pad("NAME", 24) + "CWD")
        for row in processes {
            print(pad("\(Int(number(row["pid"])))", 8) + pad(String(format: "%.2f", number(row["cpu_cores"])), 8)
                + pad(bytes(row["mem_bytes"]), 11) + pad(bytes(row["written_bytes"]), 11)
                + pad(row["name"] as? String ?? "", 24) + (row["cwd"] as? String ?? ""))
        }
    }
    let events = object["events"] as? [[String: Any]] ?? []
    if !events.isEmpty {
        print("")
        for event in events {
            let detail = (event["detail"] as? [String: Any] ?? [:]).sorted { $0.key < $1.key }
                .map { "\($0.key)=\($0.value)" }.joined(separator: " ")
            print("\(clock(event["ts"]))  \(pad(event["kind"] as? String ?? "", 10))\(detail)")
        }
    }
    exit(Exit.ok)

case "profiles":
    let project = take("--project")
    let response = get("/v1/profiles" + (project.map { "?project=" + segment($0) } ?? ""))
    if response.status == 404 { fail("no profile for \(project ?? "")", Exit.unknown) }
    guard response.status == 200, let object = response.object else { fail("\(response.status) \(response.text.prefix(200))", Exit.fail) }
    if json {
        printJSON(object)
        exit(Exit.ok)
    }
    let projects = object["projects"] as? [[String: Any]] ?? []
    let window = Int(number(object["write_window_seconds"]) / 60)
    if projects.isEmpty { print("no projects yet") }
    for p in projects {
        let envelope = p["envelope"] as? [String: Any]
        let runs = Int(number(envelope?["runs"]))
        let trained = (p["trained"] as? Bool) == true
        print("\(p["name"] as? String ?? "") · \(p["project"] as? String ?? "") · \(runs) runs\(trained ? "" : " (learning)")")
        if let e = envelope {
            print("  usual peak: \(bytes(e["peak_written_window_bytes"])) written in \(window) min · \(String(format: "%.1f", number(e["peak_cores"]))) cores · "
                + "\(bytes(e["peak_mem_bytes"])) memory · longest run \(Int(number(e["longest_seconds"]) / 60)) min · "
                + "keeps up to \(bytes(e["peak_retained_bytes"])) (\(Int(number(e["measured_runs"]))) measured)")
        }
        if let size = p["size"] as? [String: Any] { print("  size: \(bytes(size["bytes"])) at \(clock(size["measured_at"]))") }
        if let run = p["running"] as? [String: Any] {
            print("  running since \(clock(run["started"])): \(bytes(run["written_bytes"])) written, peak \(bytes(run["peak_written_window_bytes"])) in \(window) min")
        }
        if let alert = p["alert"] as? [String: Any] { print("  ALERT: \(alert["finding"] as? String ?? "")") }
        if let members = p["workloads"] as? [String], !members.isEmpty { print("  workloads now: " + members.joined(separator: ", ")) }
    }
    let quiet = object["quiet"] as? [[String: Any]] ?? []
    if !quiet.isEmpty {
        print("")
        print("Kept quiet now:")
        for q in quiet {
            print("  \(q["rule"] as? String ?? "") on \(q["workload"] as? String ?? "") since \(clock(q["since"])): "
                + "\(q["measure"] as? String ?? "") \(String(format: "%.3g", number(q["value"]))) within \(String(format: "%.3g", number(q["limit"])))")
        }
    }
    exit(Exit.ok)

case "locations":
    let candidates = flag("--candidates")
    if candidates {
        let all = flag("--all")
        let project = take("--project")
        var query: [String] = []
        if all { query.append("all=1") }
        if let project { query.append("project=" + segment(project)) }
        let response = get("/v1/locations/candidates" + (query.isEmpty ? "" : "?" + query.joined(separator: "&")))
        guard response.status == 200, let object = response.object else { fail("\(response.status) \(response.text.prefix(200))", Exit.fail) }
        if json {
            printJSON(object)
            exit(Exit.ok)
        }
        let list = object["candidates"] as? [[String: Any]] ?? []
        if list.isEmpty { print("no candidates yet") }
        for c in list {
            let gained = c["gained_bytes"] is NSNull || c["gained_bytes"] == nil ? "" : " · gained \(bytes(c["gained_bytes"]))"
            let covered = (c["covered"] as? String).map { " · covered by \($0)" } ?? ""
            print("\(c["root"] as? String ?? "") · changed in \(Int(number(c["changed_folds"]))) folds\(gained)\(covered)")
            for p in c["projects"] as? [[String: Any]] ?? [] {
                let writers = (p["writers"] as? [[String: Any]] ?? []).prefix(4).map { "\($0["executable"] as? String ?? "")×\(Int(number($0["samples"])))" }
                let mark = (p["listed"] as? Bool) == true ? "" : " (not listed)"
                print("  \(p["project"] as? String ?? ""): \(Int(number(p["runs"]))) runs, \(Int(number(p["active_folds"]))) folds during them"
                    + (writers.isEmpty ? "" : " · writers " + writers.joined(separator: ", ")) + mark)
            }
        }
        exit(Exit.ok)
    }
    let response = get("/v1/locations")
    guard response.status == 200, let object = response.object else { fail("\(response.status) \(response.text.prefix(200))", Exit.fail) }
    if json {
        printJSON(object)
        exit(Exit.ok)
    }
    if let spec = object["spec"] as? [String: Any] {
        let state = (spec["present"] as? Bool) == true ? "" : " (absent: built-ins only)"
        print("spec: \(spec["path"] as? String ?? "")\(state)")
        if let error = spec["error"] as? String { print("  ERROR (the last good spec stays in force): \(error)") }
    }
    for l in object["locations"] as? [[String: Any]] ?? [] {
        let scope = l["scope"] as? String == "project" ? "project \(l["project"] as? String ?? "")" : "shared"
        var line = "\(l["name"] as? String ?? "") · \(l["tool"] as? String ?? "") · \(scope)"
        if let size = l["size"] as? [String: Any] {
            line += " · \(bytes(size["bytes"])) at \(clock(size["measured_at"])) (low point \(bytes(size["baseline_bytes"])))"
        }
        print(line)
        let paths = l["paths"] as? [String] ?? []
        if !paths.isEmpty { print("  " + paths.joined(separator: ", ")) }
        if let error = l["error"] as? String { print("  unresolved: \(error)") }
        if let alert = l["alert"] as? [String: Any] { print("  ALERT: \(alert["finding"] as? String ?? "")") }
    }
    if let spyder = object["spyder"] as? [String: Any] {
        print("")
        if let inventory = spyder["inventory"] as? [String: Any] {
            let idle = inventory["idle_unowned"] as? [String: Any] ?? [:]
            let unused = inventory["unused_runtimes"] as? [String: Any] ?? [:]
            print("spyder: \(Int(number(inventory["devices"]))) devices (\(bytes(inventory["device_bytes"]))), "
                + "\(Int(number(inventory["runtimes"]))) runtimes (\(bytes(inventory["runtime_bytes"]))); "
                + "\(Int(number(idle["count"]))) idle unowned (\(bytes(idle["bytes"]))), "
                + "\(Int(number(unused["count"]))) unused runtimes (\(bytes(unused["bytes"])))")
        } else {
            print("spyder: unknown" + ((spyder["error"] as? String).map { " (\($0))" } ?? ""))
        }
        for alert in spyder["alerts"] as? [[String: Any]] ?? [] { print("  ALERT: \(alert["finding"] as? String ?? "")") }
    }
    exit(Exit.ok)

case "selfcheck":
    let minutes = Double(intOption("--minutes", default: 10))
    func status() -> [String: Any] { getObject("/v1/ui/status") }
    // The gates are for steady state: wait until the disk walk has finished and its memory is
    // freed (settled_at), which costs a minute of CPU after each walk (🎯T5).
    func walking(_ s: [String: Any]) -> Bool {
        let disk = s["disk"] as? [String: Any] ?? [:]
        if disk["scanning"] as? Bool == true { return true }
        guard let measured = disk["measured_at"] as? Double else { return false }
        return ((disk["settled_at"] as? Double) ?? 0) < measured
    }
    func settle(_ current: inout [String: Any], _ why: String) {
        guard walking(current) else { return }
        fputs("loadmonctl: \(why); measuring starts when it has finished and settled\n", stderr)
        let deadline = Date().addingTimeInterval(Gate.walkWaitSeconds)
        while walking(current), Date() < deadline {
            Thread.sleep(forTimeInterval: 5)
            current = status()
        }
    }
    // The disk tree's work and size, from its own counters, so it is gated against its budget.
    func treeCPUMs(_ tree: [String: Any]) -> Double {
        number(tree["worker_cpu_ms"]) + number(tree["callback_cpu_ms"]) + number(tree["publish_cpu_ms"])
    }
    // The app's own CPU, read from the kernel: its workload is whatever launched it (a T3 thread,
    // a terminal), so no workload key names it.
    let appPid = appProcess()
    var first = status()
    settle(&first, "the disk walk is running")
    var treeFirst = getObject("/v1/directories/tree")
    var appStart = appPid.flatMap(cpuNs)
    var started = Date()
    var last = first
    // A census that starts inside the window is not steady state: at 48% of a core and ~700 MiB/h
    // it swamped whole windows on 2026-12-12 (🎯T5). The window starts again once it settles.
    var restarts = 0
    if !json { print("measuring for \(Int(minutes)) minutes…") }
    while true {
        let end = started.addingTimeInterval(minutes * 60)
        var interrupted = false
        while Date() < end {
            Thread.sleep(forTimeInterval: min(15, max(0, end.timeIntervalSinceNow)))
            last = status()
            if walking(last) { interrupted = true; break }
        }
        guard interrupted, restarts < Gate.censusRestarts else { break }
        restarts += 1
        settle(&last, "a census started during the window")
        first = last
        treeFirst = getObject("/v1/directories/tree")
        appStart = appPid.flatMap(cpuNs)
        started = Date()
        if !json { print("measuring again for \(Int(minutes)) minutes…") }
    }
    let treeLast = getObject("/v1/directories/tree")
    let seconds = Date().timeIntervalSince(started)
    let a = first["self"] as? [String: Any] ?? [:]
    let b = last["self"] as? [String: Any] ?? [:]
    let treeCPU = max(0, 100 * (treeCPUMs(treeLast) - treeCPUMs(treeFirst)) / 1000 / seconds)
    let cpu = 100 * (number(b["cpu_ns"]) - number(a["cpu_ns"])) / 1e9 / seconds - treeCPU
    let residentLimit = Gate.residentMiB + number(treeLast["nodes"]) * Gate.diskTreeBytesPerNode / Double(1 << 20)
    let written = (number(b["logical_written_bytes"]) - number(a["logical_written_bytes"])) / Double(1 << 20) / seconds * 3600
    let resident = number(b["resident_bytes"]) / Double(1 << 20)
    let growth = (number(b["database_bytes"]) - number(a["database_bytes"])) / Double(1 << 20) / seconds * 86_400
    var appCPU = Double.infinity
    if let appPid, let before = appStart, let after = cpuNs(appPid), after >= before {
        appCPU = 100 * Double(after - before) / 1e9 / seconds
    } else {
        fputs("loadmonctl: the Loadmon app is not running, so its gate fails\n", stderr)
    }

    /// The p95 of the daemon's own CPU time per reply (the gate), and of the wall time (information).
    func latency(_ path: String) -> (cpu: Double, wall: Double) {
        var cpu: [Double] = []
        var wall: [Double] = []
        for _ in 0..<Gate.latencySamples {
            let t0 = Date()
            let response = get(path)
            wall.append(Date().timeIntervalSince(t0) * 1000)
            cpu.append(response.cpuMs ?? .infinity)
        }
        func p95(_ values: [Double]) -> Double {
            let sorted = values.sorted()
            return sorted[min(sorted.count - 1, Int(Double(sorted.count) * 0.95))]
        }
        return (p95(cpu), p95(wall))
    }
    let workloadsLatency = latency("/v1/workloads?window=900")
    let graphLatency = latency("/v1/graph")
    let workloadsMs = workloadsLatency.cpu
    let graphMs = graphLatency.cpu

    let processes = (number(b["processes_recorded"]) - number(a["processes_recorded"])) / seconds * 3600
    let writtenLimit = Gate.writtenMiBPerHour + max(0, processes) * Gate.writtenKiBPerNewProcess / 1024
    let gates: [(String, Double, Double, String)] = [
        ("daemon_cpu_percent", cpu, Gate.daemonCPUPercent, "% of one core, disk tree aside"),
        ("disk_tree_cpu_percent", treeCPU, Gate.diskTreeCPUPercent, "% of one core"),
        ("app_cpu_percent", appCPU, Gate.appCPUPercent, "% of one core"),
        ("daemon_resident_mib", resident, residentLimit, "MiB"),
        ("daemon_written_mib_per_hour", written, writtenLimit, "MiB/h"),
        ("workloads_cpu_p95_ms", workloadsMs, Gate.workloadsP95Ms, "ms of the daemon's CPU"),
        ("graph_cpu_p95_ms", graphMs, Gate.graphP95Ms, "ms of the daemon's CPU"),
    ]
    let passed = gates.allSatisfy { $0.1 <= $0.2 }
    if json {
        var out: [String: Any] = ["seconds": seconds, "passed": passed,
                                  "database_growth_mib_per_day": growth]
        out["gates"] = gates.map { ["name": $0.0, "value": $0.1, "limit": $0.2, "pass": $0.1 <= $0.2] as [String: Any] }
        out["workloads_wall_p95_ms"] = workloadsLatency.wall
        out["graph_wall_p95_ms"] = graphLatency.wall
        out["load_average"] = loadAverage()
        out["new_processes_per_hour"] = processes
        printJSON(out)
    } else {
        for gate in gates {
            print(String(format: "%@ %@ %.2f %@ (limit %.2f)", gate.1 <= gate.2 ? "pass" : "FAIL", pad(gate.0, 30),
                         gate.1, gate.3, gate.2))
        }
        print(String(format: "info database growth %.1f MiB/day over %.0f s (the gate is over a week)", growth, seconds))
        print(String(format: "info %.0f new processes an hour recorded: the write gate is %.1f MiB/h plus %.1f KiB each",
                     processes, Gate.writtenMiBPerHour, Gate.writtenKiBPerNewProcess))
        print(String(format: "info wall-clock p95: workloads %.1f ms, graph %.1f ms, at a load average of %.1f "
                     + "(the gates use the daemon's CPU time, which waiting to be scheduled does not inflate)",
                     workloadsLatency.wall, graphLatency.wall, loadAverage()))
    }
    exit(passed ? Exit.ok : Exit.fail)

case "test-alert":
    guard arguments.isEmpty else { fail("test-alert takes no arguments") }
    let response = postJSON("/v1/test-alert", Data("{}".utf8))
    guard response.status == 200, let object = response.object else {
        fail("POST /v1/test-alert: \(response.status) \(response.text.prefix(400))", Exit.fail)
    }
    if json {
        print(response.text, terminator: response.text.hasSuffix("\n") ? "" : "\n")
    } else {
        print("outcome: \(object["outcome"] as? String ?? "?")")
        print("handoff: \(object["handoff"] as? String ?? "?")")
        print("receipt: \(object["receipt"] as? String ?? "?")")
        print("paging: \(pagingText(object["paging"]))")
        print("incident_opened: \((object["incident_opened"] as? Bool) == true ? "true" : "false")")
        print("id: \(object["id"] as? String ?? "?")")
        if let failure = object["failure"] as? String, !failure.isEmpty {
            print("failure: \(failure)")
        }
        if let note = object["note"] as? String {
            print(note)
        }
    }
    switch object["outcome"] as? String {
    case "handed_off": exit(Exit.ok)
    case "unknown": exit(Exit.unknown)
    default: exit(Exit.fail)
    }

default:
    fail("unknown command \(command); see --help")
}
