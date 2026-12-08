// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// Samples Docker's local Engine API independently of HTTP requests.
final class DockerContainers {
    private static let snapshotSeconds = 10
    static let maximumCPUGap = Double(3 * snapshotSeconds)
    private static let maxStats = 24
    private static let statsConcurrency = 8
    private static let responseLimit = 2 * 1024 * 1024
    private let home: String
    private let sockets: [String]
    private let lock = NSLock()
    private var latest: [String: Any] = ["available": false, "containers": []]
    private var cpu = DockerCPUHistory()
    private let ownership: DockerOwnership?
    private var events: DockerEventStream?
    /// What the Engine said about each listed container, kept while it is listed (🎯T46).
    private var inspected: [String: InspectedContainer] = [:]
    private var connectedSocket: String?
    private let timer = DispatchSource.makeTimerSource(
        queue: DispatchQueue(label: "loadmon-docker", qos: .utility)
    )

    /// `ownership`: finds and stores which workload started each container (🎯T46); nil attributes none.
    init(home: String, sockets: [String]? = nil, ownership: DockerOwnership? = nil) {
        self.home = home
        self.sockets = sockets ?? [
            "/var/run/docker.sock", home + "/.orbstack/run/docker.sock", home + "/.docker/run/docker.sock"
        ]
        self.ownership = ownership
        timer.schedule(deadline: .now(), repeating: .seconds(Self.snapshotSeconds), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.activate()
        if ownership != nil {
            events = DockerEventStream(socket: { [weak self] in self?.socket() },
                                       handler: { [weak self] in self?.launched($0) })
        }
    }

    deinit {
        timer.cancel()
        events?.stop()
    }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    static func validID(_ id: String) -> Bool {
        id.utf8.count == 64 && id.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private func socket() -> String? {
        lock.lock()
        defer { lock.unlock() }
        return connectedSocket
    }

    private func refresh() {
        let (reading, runtime) = read()
        var document = reading.document
        let rows = document["containers"] as? [[String: Any]] ?? []
        if let ownership, let socket = reading.socket {
            ownership.setRuntime(runtime)
            document["containers"] = assignOwners(rows, ownership: ownership, socket: socket)
        }
        lock.lock()
        connectedSocket = reading.socket
        latest = document
        let observations = rows.compactMap { row -> DockerCPUHistory.Observation? in
            guard let id = row["id"] as? String, let name = row["name"] as? String,
                  let stats = row["stats"] as? [String: Any], let ns = stats["cpu_total_ns"] as? UInt64,
                  let time = stats["sampled_at"] as? Double else { return nil }
            return .init(id: id, name: name, time: time, ns: ns, memory: stats["memory_bytes"] as? UInt64)
        }
        cpu.record(observations, listed: Set(rows.compactMap { $0["id"] as? String }),
                   runtime: runtime, now: Date().timeIntervalSince1970)
        lock.unlock()
    }

    /// Tries metadata for every listed container without an owner, then marks each row with its owner.
    private func assignOwners(_ rows: [[String: Any]], ownership: DockerOwnership, socket: String) -> [[String: Any]] {
        let now = Date().timeIntervalSince1970
        let ids = rows.compactMap { $0["id"] as? String }
        for id in ids where ownership.store.owner(id) == nil {
            let known = lock.withLock { inspected[id] }
            let details = known ?? inspect(id, socket: socket)
            if known == nil, let details { lock.withLock { inspected[id] = details } }
            ownership.establish(id, inspected: details, now: now)
        }
        let listed = Set(ids)
        lock.withLock { inspected = inspected.filter { listed.contains($0.key) } }
        ownership.store.seen(listed, now: now)
        return rows.map { row in
            var marked = row
            let owner = (row["id"] as? String).flatMap { ownership.store.owner($0) }
            marked["owner"] = owner.map { $0.workload as Any } ?? NSNull()
            marked["owner_source"] = owner.map { $0.source.rawValue as Any } ?? NSNull()
            return marked
        }
    }

    /// A container was just created or started: its launcher may still be connected (🎯T46). The
    /// clients are read first, before the Engine is asked anything, because a `docker run -d`
    /// exits within milliseconds of the start.
    private func launched(_ event: DockerEvent) {
        guard let ownership, let socket = socket(), ownership.store.owner(event.id) == nil else { return }
        let clients = ownership.connectedClients(socketPaths: socketPaths(socket))
        let details = inspect(event.id, socket: socket)
        if let details { lock.withLock { inspected[event.id] = details } }
        let owner = ownership.establish(event.id, inspected: details, launchClients: clients, now: Date().timeIntervalSince1970)
        if owner == nil {
            let seen = clients.map { "\($0.pid) \($0.workload ?? "unplaced")" }.joined(separator: ", ")
            FileHandle.standardError.write(Data("loadmon: docker \(event.action.rawValue) \(event.id.prefix(12)): no owner (clients: \(seen.isEmpty ? "none" : seen))\n".utf8))
        }
    }

    /// The socket as listed and as the kernel records it for a client (the real path).
    private func socketPaths(_ socket: String) -> Set<String> {
        var paths: Set<String> = []
        for path in sockets + [socket] where FileManager.default.fileExists(atPath: path) {
            paths.insert(path)
            paths.insert(URL(fileURLWithPath: path).resolvingSymlinksInPath().path)
        }
        return paths
    }

    private func inspect(_ id: String, socket: String) -> InspectedContainer? {
        guard Self.validID(id), let data = get("/containers/\(id)/json", socket: socket) else { return nil }
        return DockerInspect.parse(data)
    }

    func attributeCPU(_ loads: [WorkloadLoad], since: Double, until: Double) -> [WorkloadLoad] {
        lock.lock()
        let history = cpu
        lock.unlock()
        return history.attribute(loads, since: since, until: until, owners: ownership?.store.all() ?? [:])
    }

    private struct Container: Decodable {
        let Id: String
        let Names: [String]
        let Image: String
    }

    private struct Reading {
        var document: [String: Any]
        var socket: String?
    }

    private func read() -> (Reading, String?) {
        var connected: (socket: String, containers: [Container])?
        for socket in sockets where FileManager.default.fileExists(atPath: socket) {
            if let data = get("/containers/json", socket: socket),
               let containers = try? JSONDecoder().decode([Container].self, from: data) {
                connected = (socket, containers)
                break
            }
        }
        guard let (socket, inventory) = connected else {
            return (Reading(document: ["available": false, "containers": []], socket: nil), nil)
        }
        let rows = inventory.prefix(Self.maxStats).map { container -> [String: Any] in
            [
                "id": container.Id,
                "name": TextSafety.clean(container.Names.first.map { String($0.drop(while: { $0 == "/" })) } ?? container.Id),
                "image": TextSafety.clean(container.Image),
                "stats": NSNull()
            ]
        }
        var sampled = rows
        // Docker returns the two CPU observations about one second apart.
        // Bound concurrent Engine calls and let one vanished container fail independently.
        for start in stride(from: 0, to: rows.count, by: Self.statsConcurrency) {
            let count = min(Self.statsConcurrency, rows.count - start)
            let results = NSLock()
            DispatchQueue.concurrentPerform(iterations: count) { offset in
                let index = start + offset
                let id = inventory[index].Id
                guard Self.validID(id),
                      let data = get("/containers/\(id)/stats?stream=false", socket: socket),
                      var stats = Self.stats(data) else { return }
                stats["sampled_at"] = Date().timeIntervalSince1970
                results.lock()
                sampled[index]["stats"] = stats
                results.unlock()
            }
        }
        // The default socket may be a symlink into one of these runtimes.
        let resolved = URL(fileURLWithPath: socket).resolvingSymlinksInPath()
        let homeURL = URL(fileURLWithPath: home).resolvingSymlinksInPath()
        let runtime: String?
        switch resolved.path {
        case homeURL.appendingPathComponent(".orbstack/run/docker.sock").path: runtime = "app:OrbStack"
        case homeURL.appendingPathComponent(".docker/run/docker.sock").path: runtime = "app:Docker"
        default: runtime = nil
        }
        return (Reading(document: [
            "available": true, "sampled_at": Date().timeIntervalSince1970,
            "stats_limit": Self.maxStats, "container_count": inventory.count,
            "containers": sampled
        ], socket: socket), runtime)
    }

    private func get(_ path: String, socket: String) -> Data? {
        let result = CommandRunner.run(
            ["/usr/bin/curl", "--disable", "--fail", "--silent", "--max-time", "2",
             "--max-filesize", String(Self.responseLimit), "--unix-socket", socket, "http://localhost" + path],
            stdin: nil, timeout: 3, home: home, stdoutLimit: Self.responseLimit
        )
        return result.status == 0 && !result.timedOut ? Data(result.stdout.utf8) : nil
    }

    static func stats(_ data: Data) -> [String: Any]? {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        func counter(_ object: [String: Any]?, _ key: String) -> UInt64? {
            guard let number = object?[key] as? NSNumber else { return nil }
            return UInt64(number.stringValue)
        }
        func sum(_ values: [UInt64]) -> UInt64? {
            guard !values.isEmpty else { return nil }
            var total: UInt64 = 0
            for value in values {
                let (next, overflow) = total.addingReportingOverflow(value)
                guard !overflow else { return nil }
                total = next
            }
            return total
        }

        let cpu = body["cpu_stats"] as? [String: Any]
        let prior = body["precpu_stats"] as? [String: Any]
        var cores: Double?
        let online = counter(cpu, "online_cpus")
        let perCPU = (cpu?["cpu_usage"] as? [String: Any])?["percpu_usage"] as? [Any]
        let cpuCount = online.flatMap { $0 > 0 ? $0 : nil } ?? UInt64(perCPU?.count ?? 0)
        let total = counter(cpu?["cpu_usage"] as? [String: Any], "total_usage")
        if let total,
           let before = counter(prior?["cpu_usage"] as? [String: Any], "total_usage"),
           let system = counter(cpu, "system_cpu_usage"),
           let priorSystem = counter(prior, "system_cpu_usage"),
           total >= before, priorSystem > 0, system > priorSystem, cpuCount > 0 {
            cores = Double(total - before) / Double(system - priorSystem) * Double(cpuCount)
        }

        let memory = body["memory_stats"] as? [String: Any]
        let details = memory?["stats"] as? [String: Any]
        let cache = counter(details, "total_inactive_file") ?? counter(details, "inactive_file") ?? 0
        let used = counter(memory, "usage").map { $0 >= cache ? $0 - cache : $0 }
        let networks = body["networks"] as? [String: [String: Any]]
        let block = (body["blkio_stats"] as? [String: Any])?["io_service_bytes_recursive"] as? [[String: Any]]
        func blockBytes(_ operation: String) -> UInt64? {
            guard let block, !block.isEmpty else { return nil }
            let values = block.filter { ($0["op"] as? String)?.lowercased() == operation }
            return values.isEmpty ? 0 : sum(values.compactMap { counter($0, "value") })
        }

        return [
            "cpu_cores": cores as Any? ?? NSNull(),
            "cpu_total_ns": total as Any? ?? NSNull(),
            "memory_bytes": used as Any? ?? NSNull(),
            "memory_limit_bytes": counter(memory, "limit") as Any? ?? NSNull(),
            "network_rx_bytes": networks.flatMap { sum($0.values.compactMap { counter($0, "rx_bytes") }) } as Any? ?? NSNull(),
            "network_tx_bytes": networks.flatMap { sum($0.values.compactMap { counter($0, "tx_bytes") }) } as Any? ?? NSNull(),
            "block_read_bytes": blockBytes("read") as Any? ?? NSNull(),
            "block_write_bytes": blockBytes("write") as Any? ?? NSNull(),
            "pids": counter(body["pids_stats"] as? [String: Any], "current") as Any? ?? NSNull()
        ]
    }
}

struct DockerCPUHistory {
    struct Observation {
        let id: String
        let name: String
        let time: Double
        let ns: UInt64
        /// The container's memory in use, for crediting an owner with it (🎯T46).
        var memory: UInt64? = nil
    }

    private struct Slice {
        let sample: Observation
        let start: Double
        let coreSeconds: Double
    }

    private struct Level {
        let id: String
        let name: String
        let time: Double
        let bytes: UInt64
    }

    private var runtime: String?
    private var previous: [String: Observation] = [:]
    private var slices: [Slice] = []
    private var levels: [Level] = []

    mutating func record(_ observations: [Observation], listed: Set<String>, runtime: String?, now: Double) {
        if let runtime, runtime != self.runtime {
            self.runtime = runtime
            previous.removeAll()
            slices.removeAll()
            levels.removeAll()
        }
        // A cumulative counter can bridge a brief failed stats call for a
        // container still in the inventory. Drop baselines for departed rows.
        previous = previous.filter { id, sample in
            runtime != nil && listed.contains(id) && now - sample.time <= DockerContainers.maximumCPUGap
        }
        for sample in observations where runtime != nil {
            if let memory = sample.memory {
                levels.append(Level(id: sample.id, name: sample.name, time: sample.time, bytes: memory))
            }
            let before = previous.updateValue(sample, forKey: sample.id)
            guard let before, sample.ns > before.ns,
                  sample.time > before.time, sample.time - before.time <= DockerContainers.maximumCPUGap else { continue }
            slices.append(Slice(sample: sample, start: before.time, coreSeconds: Double(sample.ns - before.ns) / 1e9))
        }
        slices.removeAll { $0.sample.time <= now - DaemonAPI.ringWindow }
        levels.removeAll { $0.time <= now - DaemonAPI.ringWindow }
    }

    /// Moves the runtime's CPU into one row per container. A container with an owner (🎯T46)
    /// is not a row: its CPU, and its memory up to what the runtime holds, go to the owner's
    /// workload row, which lists the container in `containers`. An owner with no row yet gets one.
    func attribute(_ loads: [WorkloadLoad], since: Double, until: Double,
                   owners: [String: ContainerOwner] = [:]) -> [WorkloadLoad] {
        guard let runtime, let index = loads.firstIndex(where: { $0.key == runtime }),
              loads[index].cores > 0 || loads[index].memBytes > 0, until > since else { return loads }
        var cpuByContainer: [String: (name: String, cores: Double)] = [:]
        for slice in slices {
            let overlap = min(until, slice.sample.time) - max(since, slice.start)
            guard overlap > 0 else { continue }
            let cores = slice.coreSeconds * overlap / (slice.sample.time - slice.start) / (until - since)
            cpuByContainer[slice.sample.id] = (slice.sample.name, (cpuByContainer[slice.sample.id]?.cores ?? 0) + cores)
        }
        let total = cpuByContainer.values.reduce(0) { $0 + $1.cores }
        // Guest and host clocks measure different things. Transfer at most
        // the CPU that the host actually charged to this runtime.
        let transferred = total > 0 ? min(total, loads[index].cores) : 0
        let scale = total > 0 ? transferred / total : 0
        var result = loads
        result[index].cores -= transferred

        // Memory is a level: the most a container held in the window. Only owned containers move it.
        var memory: [String: (name: String, bytes: Double)] = [:]
        for level in levels where owners[level.id] != nil && level.time >= since && level.time <= until {
            if Double(level.bytes) >= memory[level.id]?.bytes ?? 0 { memory[level.id] = (level.name, Double(level.bytes)) }
        }
        let memoryTotal = memory.values.reduce(0) { $0 + $1.bytes }
        let memoryMoved = min(memoryTotal, result[index].memBytes)
        let memoryScale = memoryTotal > 0 ? memoryMoved / memoryTotal : 0
        result[index].memBytes -= memoryMoved

        var shares: [String: [ContainerShare]] = [:]
        var rows: [WorkloadLoad] = []
        for id in Set(cpuByContainer.keys).union(memory.keys).sorted() {
            let name = cpuByContainer[id]?.name ?? memory[id]?.name ?? id
            let cores = (cpuByContainer[id]?.cores ?? 0) * scale
            if let owner = owners[id] {
                let bytes = (memory[id]?.bytes ?? 0) * memoryScale
                guard cores > 0 || bytes > 0 else { continue }
                shares[owner.workload, default: []].append(
                    ContainerShare(id: id, name: name, cores: cores, memBytes: bytes, source: owner.source.rawValue))
            } else if transferred > 0 {
                rows.append(WorkloadLoad(key: "container:" + id, kind: "container", title: name, cores: cores))
            }
        }
        for (key, list) in shares.sorted(by: { $0.key < $1.key }) {
            let at = result.firstIndex { $0.key == key } ?? {
                let kind = key.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
                result.append(WorkloadLoad(key: key, kind: kind, title: String(key.dropFirst(kind.count + 1))))
                return result.count - 1
            }()
            result[at].cores += list.reduce(0) { $0 + $1.cores }
            result[at].memBytes += list.reduce(0) { $0 + $1.memBytes }
            result[at].containers = ((result[at].containers ?? []) + list).sorted { ($0.cores, $1.id) > ($1.cores, $0.id) }
        }
        return result + rows
    }
}
