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
    private let timer = DispatchSource.makeTimerSource(
        queue: DispatchQueue(label: "loadmon-docker", qos: .utility)
    )

    init(home: String, sockets: [String]? = nil) {
        self.home = home
        self.sockets = sockets ?? [
            "/var/run/docker.sock", home + "/.orbstack/run/docker.sock", home + "/.docker/run/docker.sock"
        ]
        timer.schedule(deadline: .now(), repeating: .seconds(Self.snapshotSeconds), leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.refresh() }
        timer.activate()
    }

    deinit { timer.cancel() }

    func snapshot() -> [String: Any] {
        lock.lock()
        defer { lock.unlock() }
        return latest
    }

    private func refresh() {
        let (document, runtime) = read()
        lock.lock()
        latest = document
        let rows = document["containers"] as? [[String: Any]] ?? []
        let observations = rows.compactMap { row -> DockerCPUHistory.Observation? in
            guard let id = row["id"] as? String, let name = row["name"] as? String,
                  let stats = row["stats"] as? [String: Any], let ns = stats["cpu_total_ns"] as? UInt64,
                  let time = stats["sampled_at"] as? Double else { return nil }
            return .init(id: id, name: name, time: time, ns: ns)
        }
        cpu.record(observations, listed: Set(rows.compactMap { $0["id"] as? String }),
                   runtime: runtime, now: Date().timeIntervalSince1970)
        lock.unlock()
    }

    func attributeCPU(_ loads: [WorkloadLoad], since: Double, until: Double) -> [WorkloadLoad] {
        lock.lock()
        let history = cpu
        lock.unlock()
        return history.attribute(loads, since: since, until: until)
    }

    private struct Container: Decodable {
        let Id: String
        let Names: [String]
        let Image: String
    }

    private func read() -> ([String: Any], String?) {
        var connected: (socket: String, containers: [Container])?
        for socket in sockets where FileManager.default.fileExists(atPath: socket) {
            if let data = get("/containers/json", socket: socket),
               let containers = try? JSONDecoder().decode([Container].self, from: data) {
                connected = (socket, containers)
                break
            }
        }
        guard let (socket, inventory) = connected else {
            return (["available": false, "containers": []], nil)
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
                guard id.utf8.count == 64, id.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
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
        return ([
            "available": true, "sampled_at": Date().timeIntervalSince1970,
            "stats_limit": Self.maxStats, "container_count": inventory.count,
            "containers": sampled
        ], runtime)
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
    }

    private struct Slice {
        let sample: Observation
        let start: Double
        let coreSeconds: Double
    }

    private var runtime: String?
    private var previous: [String: Observation] = [:]
    private var slices: [Slice] = []

    mutating func record(_ observations: [Observation], listed: Set<String>, runtime: String?, now: Double) {
        if let runtime, runtime != self.runtime {
            self.runtime = runtime
            previous.removeAll()
            slices.removeAll()
        }
        // A cumulative counter can bridge a brief failed stats call for a
        // container still in the inventory. Drop baselines for departed rows.
        previous = previous.filter { id, sample in
            runtime != nil && listed.contains(id) && now - sample.time <= DockerContainers.maximumCPUGap
        }
        for sample in observations where runtime != nil {
            let before = previous.updateValue(sample, forKey: sample.id)
            guard let before, sample.ns > before.ns,
                  sample.time > before.time, sample.time - before.time <= DockerContainers.maximumCPUGap else { continue }
            slices.append(Slice(sample: sample, start: before.time, coreSeconds: Double(sample.ns - before.ns) / 1e9))
        }
        slices.removeAll { $0.sample.time <= now - DaemonAPI.ringWindow }
    }

    func attribute(_ loads: [WorkloadLoad], since: Double, until: Double) -> [WorkloadLoad] {
        guard let runtime, let index = loads.firstIndex(where: { $0.key == runtime }),
              loads[index].cores > 0, until > since else { return loads }
        var containers: [String: WorkloadLoad] = [:]
        for slice in slices {
            let overlap = min(until, slice.sample.time) - max(since, slice.start)
            guard overlap > 0 else { continue }
            let key = "container:" + slice.sample.id
            var load = containers[key] ?? WorkloadLoad(key: key, kind: "container", title: slice.sample.name)
            load.title = slice.sample.name
            load.cores += slice.coreSeconds * overlap / (slice.sample.time - slice.start) / (until - since)
            containers[key] = load
        }
        let total = containers.values.reduce(0) { $0 + $1.cores }
        guard total > 0 else { return loads }
        // Guest and host clocks measure different things. Transfer at most
        // the CPU that the host actually charged to this runtime.
        let transferred = min(total, loads[index].cores)
        var result = loads
        result[index].cores -= transferred
        result += containers.values.map { value in
            var load = value
            load.cores *= transferred / total
            return load
        }
        return result
    }
}
