// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// The daemon's routes. Section 13 of docs/design.md.
public struct DaemonAPI {
    public static let apiVersion = 2
    public static let defaultWindow: Int64 = 3600
    public static let maxSampleLimit = 4096
    public static let defaultSampleLimit = 720
    public static let defaultLifeLimit = 100
    public static let maxLifeLimit = 1000
    public static let maxColumns = 2000
    /// Which workload started each container, by container id (🎯T46), in the data directory.
    static let dockerOwnersFile = "docker-owners.json"

    public let daemon: Daemon
    public let disk: () -> OccupancyView?
    let docker: DockerContainers
    let guests: GuestReports
    /// The incrementally maintained disk tree (section 16), when the daemon walks the disk.
    public var diskKeeper: DiskTreeKeeper?
    /// SSH forwards to other Macs' APIs (🎯T49). Nil lists no peers.
    public var peers: PeerTunnels?
    public var network: NetworkMonitor?

    public init(daemon: Daemon, disk: @escaping () -> OccupancyView?) {
        self.daemon = daemon
        self.disk = disk
        self.docker = DockerContainers(home: daemon.options.home, ownership: DockerOwnership(
            store: DockerOwnerStore(path: (daemon.options.dataDirectory as NSString).appendingPathComponent(DaemonAPI.dockerOwnersFile)),
            locator: DirectoryWorkloadLocator(
                home: daemon.options.home,
                live: { daemon.liveProcessDirectories() },
                worktreeThreads: { daemon.t3.threads(forWorktree: $0) }),
            clients: { paths in daemon.socketClients(of: paths).map { LaunchClient(pid: $0.pid, workload: $0.workload) } }))
        self.guests = GuestReports()
    }

    public func reply(_ request: HTTPRequest, now: Double = Date().timeIntervalSince1970) -> APIReply {
        return reply(method: request.method, target: request.target, now: now)
    }

    public func reply(method: String, target: String, now: Double = Date().timeIntervalSince1970) -> APIReply {
        guard method == "GET" else { return LoadmonAPI.notAllowed() }
        guard let parsed = LoadmonAPI.parseTarget(target) else { return LoadmonAPI.badRequest("bad request") }
        let path = parsed.path
        let query = parsed.query
        let snap = daemon.snapshot()
        switch path {
        case "/health":
            return LoadmonAPI.text(DaemonAPI.healthLine(snap, schema: daemon.database.schemaVersion, now: now))
        case "/v1":
            return LoadmonAPI.jsonOK(catalog())
        case "/v1/health":
            return LoadmonAPI.jsonOK(healthJSON(snap, now: now))
        case "/v1/overview":
            return overview(query: query, now: now)
        case "/v1/executables/evidence":
            return executableEvidence(query: query, snap: snap, now: now)
        case "/v1/paths/in-use":
            return pathsInUse(query: query, now: now)
        case "/v1/latest":
            return latest(snap)
        case "/v1/samples":
            return samples(query: query, now: now)
        case "/v1/processes":
            return LoadmonAPI.jsonOK(["processes": snap.ranked.map(processJSON)])
        case "/v1/processes/tree":
            return LoadmonAPI.reply(method: method, target: target, tree: snap.tree, now: now)
        case "/v1/containers":
            return LoadmonAPI.jsonOK(docker.snapshot())
        case "/v1/lives":
            return lives(query: query)
        case "/v1/graph":
            return graph(query: query, snap: snap, now: now)
        case "/v1/ui/status":
            return status(query: query, snap: snap, now: now)
        case "/v1/pressure":
            return pressure(now: now)
        case "/v1/network/devices":
            if let id = query["detail"], RouterResponse.address(id) != id {
                return LoadmonAPI.badRequest("invalid device")
            }
            let value = network?.snapshot(now: now, detail: query["detail"]) ?? .signedOut
            guard let data = try? JSONEncoder().encode(value) else {
                return APIReply(status: 500, contentType: "text/plain", body: Data("Invalid network data".utf8))
            }
            return APIReply(status: 200, contentType: "application/json", body: data)
        case "/v1/peers":
            return LoadmonAPI.jsonOK(["peers": (peers?.states() ?? []).map { $0.json() }])
        case "/v1/directories", "/v1/directories/growth", "/v1/directories/problems":
            if let reply = diskRoute(path: path, query: query, now: now) { return reply }
            return LoadmonAPI.reply(method: method, target: target,
                                    disk: path == "/v1/directories/problems" ? disk() : nil, now: now)
        default:
            if let reply = diskRoute(path: path, query: query, now: now) { return reply }
            if let reply = workloadRoute(path: path, query: query, now: now) { return reply }
            if let reply = incidentRoute(path: path, query: query, now: now) { return reply }
            if let reply = profileRoute(path: path, query: query) { return reply }
            if let reply = locationRoute(path: path, query: query) { return reply }
            return processRoute(path: path, query: query, snap: snap, now: now)
        }
    }

    // MARK: Health and status

    /// Why the daemon is not fresh, or nil when it is. Shared by `/health` and `/v1/health`.
    static func staleReason(_ snap: DaemonSnapshot, now: Double) -> String? {
        guard let at = snap.tickAt else { return "no samples yet" }
        let foldLimit = Double(Defaults.staleFolds * snap.foldSeconds * Int64(Defaults.foldsPerWrite)) + snap.tickSeconds
        let lastWrite = snap.lastFoldAt ?? snap.started
        if now - at > 3 * snap.tickSeconds { return "the last sample is \(Int(now - at)) s old" }
        if let error = snap.foldError { return "the last write failed: \(error)" }
        if now - lastWrite > foldLimit { return "nothing was written for \(Int(now - lastWrite)) s" }
        return nil
    }

    /// One line under 512 bytes. The first seven fields keep the format Sentinel reads.
    public static func healthLine(_ snap: DaemonSnapshot, schema: Int, now: Double) -> String {
        guard let tick = snap.tick, let at = snap.tickAt else { return "empty loadmon no samples\n" }
        let age = max(0, Int((now - at).rounded(.down)))
        let fresh = staleReason(snap, now: now) == nil
        let installed = snap.installed.map { iso($0) } ?? "unknown"
        let sample = tick.sample
        var line = String(
            format: "%@ cpu=%.1f gpu=%.1f net=%.1f disk=%.1f age=%ds writer=user mem=%.1f schema=%d installed=%@ rows=%d level=%@ incidents=%d",
            fresh ? "ok" : "stale",
            sample.cpu, sample.gpu, sample.net, sample.diskIO, age,
            sample.mem, schema, installed, snap.lastFoldRows,
            snap.level.rawValue, snap.incidentsOpen
        )
        if snap.configError != nil { line += " config=bad" }
        return line + "\n"
    }

    /// `/v1/paths/in-use?path=DIR` (🎯T7.7): what to check before deleting a tree.
    func pathsInUse(query: [String: String], now: Double) -> APIReply {
        guard let raw = query["path"]?.removingPercentEncoding, raw.hasPrefix("/"), raw != "/" else {
            return LoadmonAPI.badRequest("path must be an absolute directory other than /")
        }
        // The kernel reports real paths (/private/var, not /var), so compare against the real one.
        var resolved = raw
        if PathAccess(home: daemon.options.home).permits(raw), let real = realpath(raw, nil) {
            resolved = String(cString: real)
            free(real)
        }
        let found = daemon.pathUsers(resolved)
        return LoadmonAPI.jsonOK([
            "path": raw,
            "resolved": resolved,
            "checked_at": now,
            "in_use": !found.users.isEmpty,
            "processes": found.users.prefix(200).map { user -> [String: Any] in
                ["pid": Int(user.pid), "name": user.name, "workload": user.workload,
                 "cwd": user.cwd.map { $0 as Any } ?? NSNull(), "exe": user.exe,
                 "matched": [user.cwdMatch ? "cwd" : nil, user.exeMatch ? "exe" : nil].compactMap { $0 }]
            },
            "count": found.users.count,
            "checked_processes": found.checked,
            "unreadable_processes": found.unreadable,
            "covers": "working directories (read now) and executables of the processes Loadmon sees; not open files, "
                + "mapped libraries, or processes whose cwd the kernel would not give (unreadable_processes)",
        ])
    }

    private func lateSampleJSON(_ sample: LateSample) -> [String: Any] {
        [
            "observed_at": sample.observedAt, "awake_seconds": sample.awakeSeconds,
            "written_bytes": sample.written, "cpu_seconds": Double(sample.cpuNs) / 1e9,
            "top_writer": sample.writer?.key as Any? ?? NSNull(), "top_writer_bytes": sample.writer?.value ?? 0,
            "top_cpu": sample.busiest?.key as Any? ?? NSNull(), "top_cpu_seconds": Double(sample.busiest?.value ?? 0) / 1e9,
            "top_memory": sample.largest?.key as Any? ?? NSNull(), "top_memory_bytes": sample.largest?.value as Any? ?? NSNull(),
        ]
    }

    /// `/v1/health`: the `/health` line's facts as JSON (🎯T7.5).
    func healthJSON(_ snap: DaemonSnapshot, now: Double) -> [String: Any] {
        let reason = DaemonAPI.staleReason(snap, now: now)
        let state = snap.tickAt == nil ? "empty" : (reason == nil ? "ok" : "stale")
        let census = disk()
        return [
            "state": state,
            "stale_reason": (snap.tickAt == nil ? nil : reason).map { $0 as Any } ?? NSNull(),
            "sample_age_seconds": snap.tickAt.map { max(0, now - $0) as Any } ?? NSNull(),
            "last_write_at": snap.lastFoldAt.map { $0 as Any } ?? NSNull(),
            "writer": "user",
            "root_probe": snap.rootProbe,
            "process_list": snap.processList.json(now: now),
            "pid": Int(getpid()),
            "started": snap.started,
            "installed": snap.installed.map { DaemonAPI.iso($0) as Any } ?? NSNull(),
            "schema": daemon.database.schemaVersion,
            "level": snap.level.rawValue,
            "incidents_open": snap.incidentsOpen,
            "config_ok": snap.configError == nil,
            "config_error": snap.configError.map { $0 as Any } ?? NSNull(),
            "sentinel_hints": ["sent": snap.hintsSent, "dropped": snap.hintsDropped, "suppressed": snap.hintsSuppressed],
            "health_pipe": snap.healthPipe,
            "last_late_sample": snap.lastLateSample.map(lateSampleJSON) as Any? ?? NSNull(),
            "sample_gaps": daemon.database.sampleGaps(limit: 5).map {
                ["ts": NSNumber(value: $0.ts), "seconds": $0.seconds] as [String: Any]
            },
            "census": ["scanning": census?.scanning ?? false,
                       "measured_at": census?.measuredAt.map { $0 as Any } ?? NSNull()] as [String: Any],
        ]
    }

    private func status(query: [String: String], snap: DaemonSnapshot, now: Double) -> APIReply {
        if let raw = query["detail"] {
            guard raw == "0" || raw == "1" else { return LoadmonAPI.badRequest("bad query") }
            if raw == "1" { daemon.requestDetail() }
        }
        var body: [String: Any] = ["api": DaemonAPI.apiVersion, "level": snap.level.rawValue,
                                   "incidents_open": snap.incidentsOpen]
        if let problem = snap.configError { body["config_error"] = problem }
        if let tick = snap.tick, let at = snap.tickAt {
            let sample = tick.sample
            body["ts"] = at
            body["cpu"] = sample.cpu
            body["gpu"] = sample.gpu
            body["net"] = sample.net
            body["disk_io"] = sample.diskIO
            body["external_disk_io"] = sample.externalDiskIO.map { $0 as Any } ?? NSNull()
            body["mem"] = sample.mem
            body["disk_used"] = sample.diskUsed
            body["internal_disk_used"] = sample.internalDiskUsed.map { $0 as Any } ?? NSNull()
            body["external_disk_used"] = sample.externalDiskUsed.map { $0 as Any } ?? NSNull()
            body["mem_pressure"] = sample.memPressure
            body["net_bytes_per_sec"] = tick.netBytesPerSec
            body["disk_bytes_per_sec"] = tick.diskBytesPerSec
            body["link_mbps"] = tick.linkMbps
            body["interface"] = tick.interface
            body["disk_device"] = tick.diskDevice
            body["external_volume_used"] = tick.externalVolume.map { $0.percent as Any } ?? NSNull()
            body["external_volume_name"] = tick.externalVolume.map { $0.name as Any } ?? NSNull()
        } else {
            body["ts"] = NSNull()
        }
        var me: [String: Any] = ["started": snap.started]
        if let usage = daemon.selfUsage() {
            me["cpu_ns"] = NSNumber(value: usage.ownNs)
            me["written_bytes"] = NSNumber(value: usage.writtenBytes)
            me["resident_bytes"] = NSNumber(value: usage.footprint)
        }
        if let logical = daemon.selfLogicalWrites() {
            me["logical_written_bytes"] = NSNumber(value: logical)
        }
        me["database_bytes"] = NSNumber(value: daemon.database.fileBytes())
        me["processes_recorded"] = snap.processesRecorded
        body["self"] = me
        if let view = disk() {
            body["disk"] = ["scanning": view.scanning, "measured_at": view.measuredAt ?? NSNull(),
                            "settled_at": view.settledAt ?? NSNull()] as [String: Any]
        } else {
            body["disk"] = ["scanning": false, "measured_at": NSNull()] as [String: Any]
        }
        body["detail"] = snap.detail
        body["root_probe"] = snap.rootProbe
        return LoadmonAPI.jsonOK(body)
    }

    private func catalog() -> [String: Any] {
        [
            "service": "loadmon",
            "api": DaemonAPI.apiVersion,
            "interval_seconds": daemon.tickSeconds,
            "source": "five-second samples",
            "routes": [
                "/health",
                "/v1/health",
                "/v1/overview?window=",
                "/v1/paths/in-use?path=",
                "/v1/executables/evidence?exe.0=|root.0=|keg.0=",
                "/v1/latest",
                "/v1/samples",
                "/v1/graph",
                "/v1/ui/status",
                "/v1/processes",
                "/v1/processes/tree",
                "/v1/processes/{id}",
                "/v1/processes/{id}/samples",
                "/v1/lives",
                "/v1/containers",
                "/v1/culprits?window=&limit=&at=",
                "/v1/subtrees?window=&metric=&workload=&threshold=&limit=",
                "/v1/workloads?window=&sort=&limit=",
                "/v1/workloads/{key}?window=",
                "/v1/workloads/{key}/series?from=&to=",
                "/v1/resolve?pid=|thread=",
                "/v1/coverage?window=",
                "/v1/pressure",
                "/v1/network/devices",
                "/v1/peers",
                "/v1/incidents?state=open|all&workload=&limit=",
                "/v1/incidents/{id}",
                "/v1/profiles?project=",
                "/v1/profiles/seed",
                "/v1/locations",
                "/v1/locations/candidates?project=&all=1",
                "/v1/directories",
                "/v1/directories/growth",
                "/v1/directories/problems",
                "/v1/directories/trend?path=&days=",
                "/v1/directories/tree",
            ],
        ]
    }

    // MARK: System

    private func latest(_ snap: DaemonSnapshot) -> APIReply {
        guard let tick = snap.tick, let at = snap.tickAt else { return LoadmonAPI.jsonOK(["sample": NSNull()]) }
        return LoadmonAPI.jsonOK([
            "ts": at,
            "cpu": tick.sample.cpu,
            "gpu": tick.sample.gpu,
            "net": tick.sample.net,
            "disk": tick.sample.diskIO,
            "external_disk_io": tick.sample.externalDiskIO.map { $0 as Any } ?? NSNull(),
            "mem": tick.sample.mem,
            "mem_pressure": tick.sample.memPressure,
            "swap_bytes": NSNumber(value: tick.sample.swapBytes),
            "swap_allocated_bytes": tick.sample.swapAllocatedBytes.map { NSNumber(value: $0) as Any } ?? NSNull(),
            "disk_free_bytes": NSNumber(value: tick.sample.diskFreeBytes),
            "disk_used": tick.sample.diskUsed,
            "internal_disk_used": tick.sample.internalDiskUsed.map { $0 as Any } ?? NSNull(),
            "external_disk_used": tick.sample.externalDiskUsed.map { $0 as Any } ?? NSNull(),
            "net_bytes_per_sec": tick.netBytesPerSec,
            "disk_bytes_per_sec": tick.diskBytesPerSec,
            "link_mbps": tick.linkMbps,
            "interface": tick.interface,
            "disk_device": tick.diskDevice,
            "root": snap.rootProbe,
            "processes": snap.ranked.map(processJSON),
            "directories": growingDirectories(now: at).rows,
        ])
    }

    private func samples(query: [String: String], now: Double) -> APIReply {
        guard let window = DaemonAPI.window(query, now: now) else { return LoadmonAPI.badRequest("bad query") }
        let page = daemon.database.sysSamples(from: window.from, to: window.to, limit: window.limit)
        var body: [String: Any] = [
            "interval_seconds": daemon.tickSeconds,
            "step": Int(daemon.tickSeconds),
            "from": window.from,
            "to": window.to,
            "limit": window.limit,
            "truncated": page.truncated,
            "samples": page.rows.map { row -> [String: Any] in
                [
                    "ts": row.ts,
                    "cpu": row.cpu,
                    "gpu": row.gpu,
                    "net": row.net,
                    "disk": row.diskIO,
                    "mem": row.mem,
                    "mem_pressure": row.memPressure,
                    "swap_bytes": NSNumber(value: row.swapBytes),
                    "swap_allocated_bytes": row.swapAllocatedBytes.map { NSNumber(value: $0) as Any } ?? NSNull(),
                    "disk_free_bytes": NSNumber(value: row.diskFreeBytes),
                    "disk_measured": row.diskMeasured,
                ]
            },
        ]
        if page.truncated, let last = page.rows.last { body["next_from"] = last.ts }
        return LoadmonAPI.jsonOK(body)
    }

    private func graph(query: [String: String], snap: DaemonSnapshot, now: Double) -> APIReply {
        var columns = TimeScale.columns
        if let raw = query["columns"] {
            guard let value = Int(raw), value >= 1, value <= DaemonAPI.maxColumns else { return LoadmonAPI.badRequest("bad query") }
            columns = value
        }
        guard query["workload"] == nil else { return LoadmonAPI.badRequest("workload graphs arrive in phase 3") }
        let series: [String: [Double?]]
        if let raw = query["process"] {
            guard let key = ProcessKey.parse(raw), let id = ProcID(key: key) else {
                return LoadmonAPI.badRequest("bad process id")
            }
            let history = query["history"] ?? "all"
            guard history == "all" || history == "hour" else { return LoadmonAPI.badRequest("bad query") }
            series = daemon.processGraph(id, columns: columns, hourOnly: history == "hour")
        } else {
            series = daemon.graph(columns: columns)
        }
        var out: [String: Any] = [:]
        for (name, values) in series {
            out[name] = values.map { value -> Any in value.map { $0 } ?? NSNull() }
        }
        return LoadmonAPI.jsonOK([
            "columns": columns,
            "newest_age": TimeScale.recentAge,
            "oldest_age": TimeScale.distantAge,
            "ts": snap.tickAt ?? now,
            "series": out,
        ])
    }

    // MARK: Processes

    private func lives(query: [String: String]) -> APIReply {
        var limit = DaemonAPI.defaultLifeLimit
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return LoadmonAPI.badRequest("bad query") }
            limit = min(value, DaemonAPI.maxLifeLimit)
        }
        let page = daemon.database.lives(limit: limit)
        return LoadmonAPI.jsonOK([
            "limit": limit,
            "truncated": page.truncated,
            "lives": page.rows.map { row -> [String: Any] in
                [
                    "id": row.proc.key.text,
                    "pid": Int(row.proc.pid),
                    "name": row.name,
                    "started": Double(row.proc.startUs) / 1e6,
                    "ended": row.ended.map { $0 as Any } ?? NSNull(),
                ]
            },
        ])
    }

    private func processRoute(path: String, query: [String: String], snap: DaemonSnapshot, now: Double) -> APIReply {
        let prefix = "/v1/processes/"
        guard path.hasPrefix(prefix) else { return LoadmonAPI.notFound() }
        let pieces = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 1 || (pieces.count == 2 && pieces[1] == "samples") else { return LoadmonAPI.notFound() }
        guard let key = ProcessKey.parse(pieces[0]), let id = ProcID(key: key) else {
            return LoadmonAPI.badRequest("bad process id")
        }
        let live = snap.processes[id]
        let stored = daemon.database.storedProc(id)
        if pieces.count == 1 {
            guard live != nil || stored != nil else { return LoadmonAPI.notFound() }
            var body: [String: Any] = [
                "id": id.key.text,
                "pid": Int(id.pid),
                "started": Double(id.startUs) / 1e6,
                "present": live != nil,
                "ended": stored?.ended.map { $0 as Any } ?? NSNull(),
                "name": live?.name ?? stored?.name ?? "",
            ]
            if let live {
                let load = snap.loads.first { $0.id == id.key.bytes }
                body["cpu"] = load?.cpu ?? 0
                body["gpu"] = load?.gpu ?? 0
                body["net"] = load?.net ?? 0
                body["score"] = load?.score ?? 0
                body["mem_bytes"] = NSNumber(value: live.usage.memBytes)
                body["written_bytes"] = NSNumber(value: live.usage.writtenBytes)
                body["read_bytes"] = NSNumber(value: live.usage.readBytes)
                body["reaped_cpu_ns"] = NSNumber(value: live.usage.reapedNs)
                body["parent"] = live.parent.map { $0.key.text as Any } ?? NSNull()
                body["exe"] = live.exe
                body["cwd"] = live.cwd
                body["workload"] = live.workload
                body["measured"] = live.measured
            }
            return LoadmonAPI.jsonOK(body)
        }
        guard let window = DaemonAPI.window(query, now: now) else { return LoadmonAPI.badRequest("bad query") }
        let ncpu = Double(snap.ncpu)
        var rows: [[String: Any]] = []
        var step = Int(daemon.tickSeconds)
        if window.from >= Int64(now) - Int64(LedgerLimits.ringSeconds), snap.processes[id] != nil || !daemon.ring(id).isEmpty {
            for point in daemon.ring(id) where Int64(point.ts) > window.from && Int64(point.ts) <= window.to {
                let ns = point.elapsed * 1e9
                rows.append([
                    "ts": point.ts,
                    "cpu": clamp(100 * Double(point.usage.cpuNs &+ point.usage.reapedNs) / ns / ncpu),
                    "gpu": clamp(100 * Double(point.usage.gpuNs) / ns),
                    "net": 0.0,
                    "mem_bytes": NSNumber(value: point.usage.memBytes),
                    "written_bytes": NSNumber(value: point.usage.writtenBytes),
                ])
            }
        } else if let stored {
            let hourly = window.from < Int64(now) - Retention.proc1m
            step = hourly ? Int(Defaults.hourSeconds) : Int(daemon.foldSeconds)
            let seconds = Double(step)
            for row in daemon.database.procSeries(dbID: stored.dbID, from: window.from, to: window.to, hourly: hourly, limit: window.limit + 1) {
                rows.append([
                    "ts": row.ts,
                    "cpu": clamp(100 * Double(row.cpuMs + row.reapedMs) / 1000 / seconds / ncpu),
                    "gpu": clamp(100 * Double(row.gpuMs) / 1000 / seconds),
                    "net": 0.0,
                    "mem_bytes": NSNumber(value: row.memMB << 20),
                    "written_bytes": NSNumber(value: row.writtenKB << 10),
                ])
            }
        } else if live == nil {
            return LoadmonAPI.notFound()
        }
        let truncated = rows.count > window.limit
        return LoadmonAPI.jsonOK([
            "id": id.key.text,
            "interval_seconds": step,
            "step": step,
            "from": window.from,
            "to": window.to,
            "limit": window.limit,
            "truncated": truncated,
            "samples": Array(rows.prefix(window.limit)),
        ])
    }

    private func processJSON(_ row: ProcessDemand) -> [String: Any] {
        [
            "id": row.id.count == 16 ? ProcessKey(bytes: row.id).text : NSNull(),
            "pid": Int(row.pid),
            "ppid": Int(row.ppid),
            "name": row.name,
            "cpu": row.cpu,
            "gpu": row.gpu,
            "net": row.net,
            "score": row.score,
            "own_cpu": row.ownCPU,
            "own_gpu": row.ownGPU,
            "own_net": row.ownNet,
            "depth": row.depth,
            "share": row.share,
        ]
    }

    // MARK: Helpers

    struct Window {
        var from: Int64
        var to: Int64
        var limit: Int
    }

    /// Keep fractional seconds for ring queries and check the rounded value used by SQLite queries.
    static func queryTimestamp(_ raw: String) -> (seconds: Double, whole: Int64)? {
        guard let seconds = Double(raw), let whole = Int64(exactly: seconds.rounded(.towardZero)) else { return nil }
        return (seconds, whole)
    }

    static func window(_ query: [String: String], now: Double) -> Window? {
        var to = Int64(now)
        if let raw = query["to"] {
            guard let value = queryTimestamp(raw) else { return nil }
            to = value.whole
        }
        let from: Int64
        if let raw = query["from"] {
            guard let value = queryTimestamp(raw) else { return nil }
            from = value.whole
        } else {
            let (value, overflow) = to.subtractingReportingOverflow(defaultWindow)
            guard !overflow else { return nil }
            from = value
        }
        guard from < to else { return nil }
        var limit = defaultSampleLimit
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return nil }
            limit = min(value, maxSampleLimit)
        }
        return Window(from: from, to: to, limit: limit)
    }

    static func iso(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }
}
