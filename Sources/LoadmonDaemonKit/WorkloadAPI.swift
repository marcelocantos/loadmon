// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// `cpu` is own plus reaped CPU-seconds. `mem` is the highest footprint, and the
/// sum of those is an upper bound. `written` is bytes.
private enum SubtreeMetric: String {
    case cpu, mem, written

    var unit: String {
        switch self {
        case .cpu: return "cpu_seconds"
        case .mem, .written: return "bytes"
        }
    }

    var totalIs: String { self == .mem ? "upper_bound" : "exact" }
}

/// Workload routes. Section 13.5 of docs/design.md.
extension DaemonAPI {
    static let defaultWorkloadWindow = 900.0
    static let maxWorkloadWindow = 60.0 * 86_400
    static let ringWindow = LedgerLimits.ringSeconds
    static let defaultWorkloadLimit = 50
    static let maxWorkloadLimit = 500
    static let processRows = 20
    static let sorts: Set<String> = ["cpu", "mem", "written", "net", "gpu"]

    func workloadRoute(path: String, query: [String: String], now: Double) -> APIReply? {
        switch path {
        case "/v1/workloads":
            return workloads(query: query, now: now)
        case "/v1/culprits":
            return culprits(query: query, now: now)
        case "/v1/subtrees":
            return subtrees(query: query, now: now)
        case "/v1/resolve":
            return resolve(query: query)
        case "/v1/coverage":
            return coverage(query: query, now: now)
        default:
            break
        }
        let prefix = "/v1/workloads/"
        guard path.hasPrefix(prefix) else { return nil }
        let pieces = path.dropFirst(prefix.count).split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 1 || (pieces.count == 2 && pieces[1] == "series") else { return LoadmonAPI.notFound() }
        guard let key = pieces[0].removingPercentEncoding, Attributor.isValidKey(key) else {
            return LoadmonAPI.badRequest("bad workload key")
        }
        return pieces.count == 1 ? workload(key: key, query: query, now: now) : workloadSeries(key: key, query: query, now: now)
    }

    // MARK: Lists

    private func window(_ query: [String: String]) -> Double? {
        guard let raw = query["window"] else { return DaemonAPI.defaultWorkloadWindow }
        guard let value = Double(raw), value >= daemon.tickSeconds, value <= DaemonAPI.maxWorkloadWindow else { return nil }
        return value
    }

    /// Process totals live in the rings, so a subtree window stops at an hour.
    private func subtreeWindow(_ query: [String: String]) -> Double? {
        guard let raw = query["window"] else { return DaemonAPI.defaultWorkloadWindow }
        guard let value = Double(raw), value >= daemon.tickSeconds, value <= DaemonAPI.ringWindow else { return nil }
        return value
    }

    /// The span of a window that rows stored before this daemon started cover (🎯T7.1): from the
    /// window's start, or the first stored minute, up to the fold this daemon started in. The
    /// fold of the restart is left to the ring, so it is not counted twice.
    func storedSpan(requested: Double, now: Double) -> (from: Double, to: Double)? {
        let started = daemon.snapshot().started
        let fold = Double(daemon.foldSeconds)
        let to = (started / fold).rounded(.down) * fold
        guard let first = daemon.database.firstWorkloadMinute() else { return nil }
        let from = max(now - requested, Double(first))
        return to > from ? (from, to) : nil
    }

    struct Accumulated {
        var key: String
        var kind: String
        var rule: Int
        var title: String
        var view: WorkloadView?
        var cpuNs: UInt64 = 0
        var peakCores = 0.0
        var memMax: UInt64 = 0
        var readBytes: UInt64 = 0
        var writtenBytes: UInt64 = 0
        var netBytes: UInt64 = 0
        var gpuNs: UInt64 = 0
        var procs = 0
    }

    /// Workload totals for a window, and the seconds the rates divide by. An hour or less comes
    /// from the rings, with the part before this daemon started filled from stored minute rows;
    /// longer windows come from stored rows alone. `ending` closes the window at a past sample
    /// and skips the stored fill: that path is one ring tick, not a span that crosses a restart.
    /// `storedOnly` reads the whole window from minute rows, for a minute the rings no longer hold (🎯T65).
    func totals(window requested: Double, now: Double, ending: Double? = nil,
                storedOnly: Bool = false) -> (rows: [[String: Any]], seconds: Double, storedSeconds: Double) {
        let started = daemon.snapshot().started
        let end = ending ?? now
        var openByKey: [String: Int] = [:]
        for incident in daemon.detector.openIncidents() where ending == nil || incident.opened <= end {
            if let key = incident.workload { openByKey[key, default: 0] += 1 }
        }
        var acc: [String: Accumulated] = [:]
        var seconds: Double
        var storedSeconds = 0.0
        func addStored(from: Double, to: Double, cached: Bool) {
            let stored = cached ? daemon.storedWorkloadTotals(from: from, to: to)
                : daemon.database.workloadTotals(from: Int64(from), to: Int64(to))
            for row in stored {
                var a = acc[row.key] ?? Accumulated(key: row.key, kind: row.kind, rule: row.rule, title: row.title)
                a.cpuNs &+= UInt64(max(0, row.cpuMs)) * 1_000_000
                a.peakCores = max(a.peakCores, Double(row.peak) / 1000)
                a.memMax = max(a.memMax, UInt64(max(0, row.memMB)) << 20)
                a.readBytes &+= UInt64(max(0, row.readKB)) << 10
                a.writtenBytes &+= UInt64(max(0, row.writtenKB)) << 10
                a.netBytes &+= UInt64(max(0, row.netKB)) << 10
                a.gpuNs &+= UInt64(max(0, row.gpuMs)) * 1_000_000
                a.procs = max(a.procs, Int(row.procs))
                acc[row.key] = a
            }
        }
        if storedOnly {
            addStored(from: end - requested, to: end, cached: false)
            seconds = requested
            storedSeconds = requested
        } else if requested <= DaemonAPI.ringWindow {
            let ringFrom = max(end - requested, started)
            for totals in daemon.workloadTotals(since: ringFrom, until: end) {
                let view = totals.view
                var a = acc[view.ref.key] ?? Accumulated(key: view.ref.key, kind: view.ref.kind, rule: view.ref.rule, title: view.title)
                a.view = view
                a.cpuNs &+= totals.cpuNs
                a.peakCores = max(a.peakCores, totals.peakCPUCores)
                a.memMax = max(a.memMax, totals.memMax)
                a.readBytes &+= totals.readBytes
                a.writtenBytes &+= totals.writtenBytes
                a.netBytes &+= totals.netBytes
                a.gpuNs &+= totals.gpuNs
                a.procs = max(a.procs, totals.procsMax)
                acc[view.ref.key] = a
            }
            // Unsampled time in the requested wall span contributes zero usage.
            // Keep this denominator independent of restart time or stored-row presence.
            seconds = requested
            if ending == nil, let span = storedSpan(requested: requested, now: now) {
                addStored(from: span.from, to: span.to, cached: true)
                storedSeconds = span.to - span.from
            }
        } else {
            seconds = min(requested, now - Double(daemon.database.firstWorkloadMinute() ?? Int64(started)))
            addStored(from: now - seconds, to: now, cached: false)
            storedSeconds = seconds
        }
        seconds = max(daemon.tickSeconds, seconds)
        let simulatorLeases = acc.keys.contains(where: DeviceWorkload.isDevice)
            ? daemon.locations.currentSimulatorLeases(now: now) : [:]
        let rows = acc.values.map { a -> [String: Any] in
            var row: [String: Any] = [
                "incidents_open": openByKey[a.key] ?? 0,
                "key": a.key,
                "kind": a.kind,
                "rule": a.rule,
                "title": a.view?.title ?? a.title,
                "cpu_cores": Double(a.cpuNs) / 1e9 / seconds,
                "cpu_peak_cores": a.peakCores,
                "mem_bytes": NSNumber(value: a.memMax),
                "read_bytes": NSNumber(value: a.readBytes),
                "written_bytes": NSNumber(value: a.writtenBytes),
                "net_bytes": NSNumber(value: a.netBytes),
                "gpu_cores": Double(a.gpuNs) / 1e9 / seconds,
                "procs": a.procs,
                "project": daemon.detector.project(of: a.key).map { $0 as Any } ?? NSNull(),
            ]
            if let lease = simulatorLeases[a.key] {
                if !lease.owner.isEmpty { row["simulator_owner"] = lease.owner }
                if let project = lease.project { row["project"] = project }
            }
            // A workload read only from stored rows has no view, but T3 may still know its thread.
            if a.view != nil || a.kind == "t3" {
                var driver: [String: Any] = ["state": NSNull()]
                let known = daemon.detector.driver(a.key)
                if let known {
                    driver = ["state": known.state, "link": known.link.map { $0 as Any } ?? NSNull(),
                              "title": known.title.map { $0 as Any } ?? NSNull()]
                }
                // T3's own files name the thread at once; `t3 thread show` may not have answered.
                if a.kind == "t3" {
                    let thread = String(a.key.dropFirst("t3:".count))
                    if known?.title == nil, let title = daemon.t3.title(thread, now: now) { driver["title"] = title }
                    if known?.link == nil, let link = daemon.t3.link(thread, now: now) { driver["link"] = link }
                }
                row["driver"] = driver
            }
            if let view = a.view {
                // A past sample's process count is the tick's, not how many are alive now.
                row["live_processes"] = ending == nil ? view.live : a.procs
                row["anchor"] = view.anchor.map { $0.key.text as Any } ?? NSNull()
                row["anchor_gone_at"] = view.anchorGoneAt.map { $0 as Any } ?? NSNull()
            }
            return row
        }
        return (rows, seconds, storedSeconds)
    }

    /// Free space now against the first stored sample of the window, and every workload's writes.
    func freeAccounting(seconds: Double, rows: [[String: Any]], now: Double) -> FreeAccounting? {
        guard let tick = daemon.snapshot().tick, tick.volumeMeasured,
              let first = daemon.database.windowStart(atOrAfter: Int64(now - seconds)) else { return nil }
        let sample = tick.sample
        let written = rows.reduce(UInt64(0)) { $0 &+ UInt64(DaemonAPI.number($1, "written_bytes")) }
        return FreeAccounting(seconds: max(daemon.tickSeconds, now - Double(first.ts)),
                              fellBytes: Int64(clamping: first.freeBytes) - Int64(clamping: sample.diskFreeBytes),
                              writtenBytes: written,
                              swapAllocated: (first.swapAllocatedBytes, sample.swapAllocatedBytes),
                              swapUsed: (first.swapUsedBytes, sample.swapBytes))
    }

    static func accountingJSON(_ a: FreeAccounting) -> [String: Any] {
        func number(_ value: Int64?) -> Any { value.map { NSNumber(value: $0) as Any } ?? NSNull() }
        func number(_ value: UInt64?) -> Any { value.map { NSNumber(value: $0) as Any } ?? NSNull() }
        var out: [String: Any] = [
            "seconds": a.seconds, "free_fell_bytes": NSNumber(value: a.fellBytes), "written_bytes": NSNumber(value: a.writtenBytes),
            "swap_allocated_delta_bytes": number(a.swapAllocatedDeltaBytes), "swap_allocated_bytes": number(a.swapAllocatedBytes),
            "swap_used_delta_bytes": number(a.swapUsedDeltaBytes), "swap_used_bytes": number(a.swapUsedBytes),
            "unexplained_bytes": NSNumber(value: a.unexplainedBytes), "text": a.text,
        ]
        if a.swapAllocatedDeltaBytes == nil {
            out["swap_unavailable"] = "swap allocation was not recorded at the start of the window"
        }
        return out
    }

    private static func sortKey(_ sort: String) -> String {
        switch sort {
        case "mem": return "mem_bytes"
        case "written": return "written_bytes"
        case "net": return "net_bytes"
        case "gpu": return "gpu_cores"
        default: return "cpu_cores"
        }
    }

    static func number(_ row: [String: Any], _ key: String) -> Double {
        (row[key] as? NSNumber)?.doubleValue ?? (row[key] as? Double) ?? 0
    }

    /// `/v1/subtrees`: which subtree is responsible over the window (section 15).
    /// A swarm of light children is one row. Order is the rank of those window totals.
    private func subtrees(query: [String: String], now: Double) -> APIReply {
        guard let window = subtreeWindow(query) else { return LoadmonAPI.badRequest("bad window") }
        let metric: SubtreeMetric
        if let raw = query["metric"] {
            guard let parsed = SubtreeMetric(rawValue: raw) else { return LoadmonAPI.badRequest("bad metric") }
            metric = parsed
        } else {
            metric = .cpu
        }
        let threshold: Double
        if let raw = query["threshold"] {
            guard let value = Double(raw), value.isFinite, value > 0, value <= 1 else {
                return LoadmonAPI.badRequest("bad threshold")
            }
            threshold = value
        } else {
            threshold = HeavySubtrees.defaultThreshold
        }
        var limit = HeavySubtrees.defaultRowLimit
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return LoadmonAPI.badRequest("bad limit") }
            limit = min(value, HeavySubtrees.maxRowLimit)
        }
        let workload = query["workload"]
        if let workload, !Attributor.isValidKey(workload) {
            return LoadmonAPI.badRequest("bad workload key")
        }
        // Rings keep a process only once it does something. An idle parent of a busy
        // swarm was still alive, and the fold needs it or the children become roots.
        var input: [SubtreeInput] = []
        var seen = Set<String>()
        for process in daemon.processTotals(workload: workload, since: now - window, until: now) {
            let own: UInt64
            switch metric {
            case .cpu: own = process.cpuNs &+ process.reapedNs
            case .mem: own = process.memMax
            case .written: own = process.writtenBytes
            }
            let id = process.id.key.text
            seen.insert(id)
            input.append(SubtreeInput(id: id, pid: Int(process.id.pid), name: process.name,
                                      parent: process.parent?.key.text, workload: process.workload, own: own))
        }
        for process in daemon.snapshot().processes.values {
            let id = process.id.key.text
            guard seen.insert(id).inserted else { continue }
            guard workload == nil || process.workload == workload else { continue }
            input.append(SubtreeInput(id: id, pid: Int(process.id.pid), name: process.name,
                                      parent: process.parent?.key.text, workload: process.workload, own: 0))
        }
        let report = HeavySubtrees.report(input, threshold: threshold, limit: limit)
        func quantity(_ value: UInt64) -> Any {
            switch metric {
            case .cpu: return Double(value) / 1e9
            case .mem, .written: return NSNumber(value: value)
            }
        }
        let rows = report.rows.map { row -> [String: Any] in
            [
                "id": row.id.map { $0 as Any } ?? NSNull(),
                "pid": row.pid.map { $0 as Any } ?? NSNull(),
                "name": row.name,
                "value": quantity(row.value),
                "own": quantity(row.own),
                "subtree": quantity(row.subtree),
                "folded": row.folded,
                "workload": row.workload.map { $0 as Any } ?? NSNull(),
                "path": row.path,
            ]
        }
        return LoadmonAPI.jsonOK([
            "window": window,
            "metric": metric.rawValue,
            "unit": metric.unit,
            "threshold": threshold,
            "total": quantity(report.total),
            "total_is": metric.totalIs,
            "limit": limit,
            "truncated": report.truncated,
            "workload": workload.map { $0 as Any } ?? NSNull(),
            "rows": rows,
        ])
    }

    private func workloads(query: [String: String], now: Double) -> APIReply {
        guard let window = window(query) else { return LoadmonAPI.badRequest("bad window") }
        let sort = query["sort"] ?? "cpu"
        guard DaemonAPI.sorts.contains(sort) else { return LoadmonAPI.badRequest("bad sort") }
        var limit = DaemonAPI.defaultWorkloadLimit
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return LoadmonAPI.badRequest("bad limit") }
            limit = min(value, DaemonAPI.maxWorkloadLimit)
        }
        let field = DaemonAPI.sortKey(sort)
        let computed = totals(window: window, now: now)
        let rows = computed.rows.sorted { lhs, rhs in
            let left = DaemonAPI.number(lhs, field)
            let right = DaemonAPI.number(rhs, field)
            if left == right { return (lhs["key"] as? String ?? "") < (rhs["key"] as? String ?? "") }
            return left > right
        }
        let measuredCores = rows.reduce(0) { $0 + DaemonAPI.number($1, "cpu_cores") }
        var loads = [Double](repeating: 0, count: 3)
        var system: [String: Any] = [
            "ncpu": daemon.ncpu,
            "ram_bytes": NSNumber(value: ProcessInfo.processInfo.physicalMemory),
            "load_average": getloadavg(&loads, 3) == 3 ? loads[0] : NSNull() as Any,
        ]
        var unobserved: [String: Any] = [:]
        if window <= DaemonAPI.ringWindow {
            let totals = daemon.systemTotals(since: now - computed.seconds)
            let seconds = computed.seconds
            system["cpu_cores"] = totals.coreSeconds / seconds
            // Memory is a level. Average it over the samples' own time; the wall span
            // above counts unsampled time as zero CPU and must not dilute the level.
            let memorySeconds = max(totals.seconds, daemon.tickSeconds)
            system["mem_bytes"] = NSNumber(value: UInt64(totals.memByteSeconds / memorySeconds))
            unobserved["cpu_cores"] = max(0, totals.coreSeconds / seconds - measuredCores)
        }
        return LoadmonAPI.jsonOK([
            "disk": freeAccounting(seconds: computed.seconds, rows: computed.rows, now: now).map(DaemonAPI.accountingJSON) ?? NSNull(),
            "window": window,
            "seconds": computed.seconds,
            "stored_seconds": computed.storedSeconds,
            "sort": sort,
            "system": system,
            "unobserved": unobserved,
            "truncated": rows.count > limit,
            "workloads": Array(rows.prefix(limit)),
        ])
    }

    static let defaultCulpritLimit = 12
    static let maxCulpritLimit = 50
    static let culpritProcesses = 5

    /// `/v1/culprits`: what is straining the machine and which workloads do it, ranked
    /// (`Culprits` in LoadmonKit). The windows are the rings': an hour at most.
    /// `at` is one sample instead of a window ending now: the nearest five-second tick while the
    /// rings hold it, and otherwise (up to `TimeScale.distantAge` back) the stored minute that
    /// contains it (🎯T65). The reply's `resolution` says which. A moment with nothing stored is a 404.
    private func culprits(query: [String: String], now: Double) -> APIReply {
        let instant: GraphInstant?
        var minute: Int64?
        let requested: Double
        if query.keys.contains("at") {
            guard let value = query["at"].flatMap(Double.init), value.isFinite else { return LoadmonAPI.badRequest("bad at") }
            // The graph history is restored from the database at startup, but the rings start
            // empty, so a moment before this run began is read from the stored minute instead.
            if value >= daemon.snapshot().started,
               let sample = daemon.graphSample(nearest: value, now: now, within: DaemonAPI.ringWindow) {
                instant = sample
                requested = sample.elapsed
            } else {
                guard value >= now - TimeScale.distantAge, value <= now + daemon.tickSeconds else {
                    return DaemonAPI.noStoredRows
                }
                let fold = Double(daemon.foldSeconds)
                instant = nil
                minute = Int64((value / fold).rounded(.down) * fold)
                requested = fold
            }
        } else {
            guard let window = window(query), window <= DaemonAPI.ringWindow else { return LoadmonAPI.badRequest("bad window") }
            instant = nil
            requested = window
        }
        let historical = instant != nil || minute != nil
        var limit = DaemonAPI.defaultCulpritLimit
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return LoadmonAPI.badRequest("bad limit") }
            limit = min(value, DaemonAPI.maxCulpritLimit)
        }
        let end = instant?.ts ?? minute.map { Double($0) + requested } ?? now
        let computed = totals(window: requested, now: now, ending: historical ? end : nil, storedOnly: minute != nil)
        let seconds = computed.seconds
        let hostLoads = computed.rows.map { row -> WorkloadLoad in
            let driver = row["driver"] as? [String: Any]
            return WorkloadLoad(
                key: row["key"] as? String ?? "", kind: row["kind"] as? String ?? "", title: row["title"] as? String ?? "",
                threadTitle: driver?["title"] as? String, driverState: driver?["state"] as? String,
                link: driver?["link"] as? String, project: row["project"] as? String,
                cores: DaemonAPI.number(row, "cpu_cores"), peakCores: DaemonAPI.number(row, "cpu_peak_cores"),
                memBytes: DaemonAPI.number(row, "mem_bytes"), writtenBytes: DaemonAPI.number(row, "written_bytes"),
                readBytes: DaemonAPI.number(row, "read_bytes"),
                liveProcesses: (row["live_processes"] as? Int) ?? 0, incidentsOpen: (row["incidents_open"] as? Int) ?? 0,
                simulatorOwner: row["simulator_owner"] as? String)
        }
        let measured = Set(hostLoads.map(\.key))
        let contained = docker.attributeCPU(hostLoads, since: end - seconds, until: end)
        // Leases are read now. A past sample's device was leased to whoever held it then, so it is not folded.
        let deviceOwners = !historical
            ? DeviceOwnership.owners(devices: contained.map(\.key).filter(DeviceWorkload.isDevice),
                                     leases: daemon.locations.currentSimulatorLeases(now: now),
                                     resolve: { daemon.resolve(pid: $0) })
            : [:]
        let split = DeviceOwnership.apply(contained, owners: deviceOwners).map { load -> WorkloadLoad in
            measured.contains(load.key) || (load.containers == nil && load.devices == nil) ? load : containerOwnerRow(load, now: now)
        }
        // `end` is the sample's time. A frame from the present is not a report about an older sample.
        let loads = guests.attribute(split, config: daemon.configFile.config,
                                     dataDirectory: daemon.options.dataDirectory, now: end)
        let machine: MachineLoad
        if let minute {
            // The minute's own system rows: the levels it averaged, not today's.
            let stored = daemon.database.sysSamples(from: minute - 1, to: minute + Int64(requested) - 1, limit: 100).rows
            guard !stored.isEmpty || !computed.rows.isEmpty else { return DaemonAPI.noStoredRows }
            let rules = daemon.configFile.config.rules
            let pressure = stored.map(\.memPressure).max() ?? 0
            let count = Double(max(1, stored.count))
            let usedCores = stored.reduce(0) { $0 + $1.cpu } / count / 100 * Double(daemon.ncpu)
            machine = MachineLoad(
                seconds: seconds, ncpu: daemon.ncpu, ramBytes: Double(ProcessInfo.processInfo.physicalMemory),
                usedCores: usedCores, unobservedCores: max(0, usedCores - loads.reduce(0) { $0 + $1.cores }),
                loadAverage: nil, cpuBusy: false, memPercent: stored.reduce(0) { $0 + $1.mem } / count,
                memState: pressure >= rules.memCriticalLevel ? "critical" : pressure >= rules.memWarnLevel ? "warn" : "ok",
                swapBytes: Double(stored.map(\.swapBytes).max() ?? 0),
                diskBusyPercent: stored.reduce(0) { $0 + $1.diskIO } / count)
        } else if let instant {
            // The sample already recorded the levels. Today's load average and pressure are not that moment.
            let ncpu = Double(daemon.ncpu)
            let usedCores = instant.cpuPercent / 100 * ncpu
            machine = MachineLoad(
                seconds: seconds, ncpu: daemon.ncpu, ramBytes: Double(ProcessInfo.processInfo.physicalMemory),
                usedCores: usedCores, unobservedCores: max(0, usedCores - loads.reduce(0) { $0 + $1.cores }),
                loadAverage: nil, cpuBusy: false, memPercent: instant.memPercent, memState: "ok",
                swapBytes: 0, diskBusyPercent: instant.diskBusyPercent,
                externalDiskBusyPercent: instant.externalDiskBusyPercent)
        } else {
            let system = daemon.systemTotals(since: now - seconds)
            let usedCores = system.coreSeconds / seconds
            let state = daemon.detector.pressure(at: now)
            var averages = [Double](repeating: 0, count: 3)
            machine = MachineLoad(
                seconds: seconds, ncpu: daemon.ncpu, ramBytes: Double(ProcessInfo.processInfo.physicalMemory),
                usedCores: usedCores, unobservedCores: max(0, usedCores - loads.reduce(0) { $0 + $1.cores }),
                loadAverage: getloadavg(&averages, 3) == 3 ? averages[0] : nil,
                cpuBusy: state.cpu != .ok, memPercent: state.memPercent, memState: state.memory.rawValue,
                swapBytes: Double(state.swapBytes), diskBusyPercent: daemon.snapshot().tick?.sample.diskIO ?? 0,
                externalDiskBusyPercent: daemon.snapshot().tick?.sample.externalDiskIO)
        }
        var report = Culprits.report(machine: machine, loads: loads, limit: limit)
        report.resolution = minute == nil ? CulpritReport.ringResolution : CulpritReport.minuteResolution

        // One pass over the process rings serves every listed workload.
        let shown = Set(report.workloads.map(\.load.key))
        if let minute {
            var byKey: [String: [Database.StoredProcessTotals]] = [:]
            for process in daemon.database.processTotals(from: minute, to: minute + Int64(requested)) where shown.contains(process.workload) {
                byKey[process.workload, default: []].append(process)
            }
            for index in report.workloads.indices {
                let heaviest = (byKey[report.workloads[index].load.key] ?? []).sorted {
                    let left = $0.cpuMs &+ $0.reapedMs
                    let right = $1.cpuMs &+ $1.reapedMs
                    return left == right ? ($0.memMB, $0.pid) > ($1.memMB, $1.pid) : left > right
                }
                report.workloads[index].processes = heaviest.prefix(DaemonAPI.culpritProcesses).map {
                    ProcessLoad(pid: Int($0.pid), name: $0.name, cwd: $0.cwd, live: false,
                                cores: Double($0.cpuMs &+ $0.reapedMs) / 1000 / seconds,
                                memBytes: Double($0.memMB << 20), writtenBytes: Double($0.writtenKB << 10))
                }
            }
            return DaemonAPI.encodeCulprits(report)
        }
        var byWorkload: [String: [ProcessTotals]] = [:]
        for process in daemon.processTotals(workload: nil, since: end - seconds, until: end) where shown.contains(process.workload) {
            byWorkload[process.workload, default: []].append(process)
        }
        for index in report.workloads.indices {
            let heaviest = (byWorkload[report.workloads[index].load.key] ?? []).sorted {
                let left = $0.cpuNs &+ $0.reapedNs
                let right = $1.cpuNs &+ $1.reapedNs
                return left == right ? ($0.memMax, $0.id.pid) > ($1.memMax, $1.id.pid) : left > right
            }
            report.workloads[index].processes = heaviest.prefix(DaemonAPI.culpritProcesses).map {
                ProcessLoad(pid: Int($0.id.pid), name: $0.name, cwd: $0.cwd, live: $0.live,
                            cores: Double($0.cpuNs &+ $0.reapedNs) / 1e9 / seconds,
                            memBytes: Double($0.memMax), writtenBytes: Double($0.writtenBytes))
            }
        }
        return DaemonAPI.encodeCulprits(report)
    }

    private static func encodeCulprits(_ report: CulpritReport) -> APIReply {
        let encoder = JSONEncoder()
        encoder.keyEncodingStrategy = .convertToSnakeCase
        encoder.outputFormatting = [.sortedKeys]
        guard let body = try? encoder.encode(report) else { return LoadmonAPI.badRequest("could not encode") }
        return APIReply(status: 200, contentType: "application/json; charset=utf-8", body: body)
    }

    /// A moment older than the stored minutes, or one with no row in them (🎯T65).
    static let noStoredRows = APIReply(
        status: 404, contentType: "application/json; charset=utf-8", body: Data(#"{"error":"no stored rows"}"#.utf8))

    /// A workload with no measured process in the window that owns containers or devices (🎯T46,
    /// 🎯T64): the row `DockerCPUHistory` or `DeviceOwnership` made for it carries only a key. Name it as the measured rows are named.
    private func containerOwnerRow(_ load: WorkloadLoad, now: Double) -> WorkloadLoad {
        var row = load
        if let title = daemon.workloadView(load.key)?.title { row.title = title }
        if load.kind == "t3" {
            let thread = String(load.key.dropFirst("t3:".count))
            let known = daemon.detector.driver(load.key)
            row.threadTitle = known?.title ?? daemon.t3.title(thread, now: now)
            row.link = known?.link ?? daemon.t3.link(thread, now: now)
            row.driverState = known?.state
        }
        return row
    }

    private func workload(key: String, query: [String: String], now: Double) -> APIReply {
        guard let window = window(query) else { return LoadmonAPI.badRequest("bad window") }
        let computed = totals(window: min(window, DaemonAPI.ringWindow), now: now)
        let rows = computed.rows
        let view = daemon.workloadView(key)
        guard view != nil || daemon.database.workloadExists(key) else { return LoadmonAPI.notFound() }
        var body = rows.first { $0["key"] as? String == key } ?? [
            "key": key,
            "cpu_cores": 0.0,
            "mem_bytes": 0,
            "written_bytes": 0,
        ]
        if let view {
            body["kind"] = view.ref.kind
            body["rule"] = view.ref.rule
            body["title"] = view.title
            body["live_processes"] = view.live
            body["first_seen"] = view.firstSeen
            body["ended_at"] = view.endedAt.map { $0 as Any } ?? NSNull()
        }
        body["window"] = min(window, DaemonAPI.ringWindow)
        body["seconds"] = computed.seconds
        body["stored_seconds"] = computed.storedSeconds
        let processes = daemon.processTotals(workload: key, since: now - min(window, DaemonAPI.ringWindow), until: now)
            .sorted { lhs, rhs in
                let left = lhs.cpuNs &+ lhs.reapedNs
                let right = rhs.cpuNs &+ rhs.reapedNs
                if left == right { return lhs.memMax > rhs.memMax }
                return left > right
            }
        let seconds = computed.seconds
        body["processes"] = processes.prefix(DaemonAPI.processRows).map { process -> [String: Any] in
            [
                "id": process.id.key.text,
                "pid": Int(process.id.pid),
                "parent": process.parent.map { $0.key.text as Any } ?? NSNull(),
                "name": process.name,
                "cwd": process.cwd,
                "live": process.live,
                "cpu_cores": Double(process.cpuNs &+ process.reapedNs) / 1e9 / seconds,
                "reaped_cpu_cores": Double(process.reapedNs) / 1e9 / seconds,
                "mem_bytes": NSNumber(value: process.memMax),
                "written_bytes": NSNumber(value: process.writtenBytes),
                "read_bytes": NSNumber(value: process.readBytes),
            ]
        }
        body["processes_total"] = processes.count
        body["dirs"] = linkedDirectories(workload: key, now: now)
        return LoadmonAPI.jsonOK(body)
    }

    private func workloadSeries(key: String, query: [String: String], now: Double) -> APIReply {
        let to: (seconds: Double, whole: Int64)
        let from: (seconds: Double, whole: Int64)
        if let raw = query["to"] {
            guard let value = DaemonAPI.queryTimestamp(raw) else { return LoadmonAPI.badRequest("bad query") }
            to = value
        } else {
            to = (now, Int64(now))
        }
        if let raw = query["from"] {
            guard let value = DaemonAPI.queryTimestamp(raw) else { return LoadmonAPI.badRequest("bad query") }
            from = value
        } else {
            let since = now - DaemonAPI.ringWindow
            from = (since, Int64(since))
        }
        guard from.seconds < to.seconds else { return LoadmonAPI.badRequest("bad query") }
        var rows: [[Any]] = []
        let step: Int
        if from.seconds >= now - DaemonAPI.ringWindow {
            step = Int(daemon.tickSeconds)
            let points = daemon.workloadRing(key)
            // Keep the existing five columns and fixed step. Spread a late tick over
            // the buckets it measured, including partial buckets at either query edge.
            var start = from.seconds
            while start < min(to.seconds, now) {
                let end = min(start + Double(step), to.seconds, now)
                var cpuSeconds = 0.0
                var written = 0.0
                var memory: UInt64 = 0
                var procs = 0
                var any = false
                for point in points {
                    let fraction = intervalFraction(end: point.ts, elapsed: point.elapsed, from: start, to: end)
                    guard fraction > 0 else { continue }
                    any = true
                    cpuSeconds += Double(point.cpuNs) / 1e9 * fraction
                    written += Double(point.writtenBytes) * fraction
                    memory = max(memory, point.memBytes)
                    procs = max(procs, point.procs)
                }
                if any { rows.append([end, cpuSeconds / Double(step), NSNumber(value: memory), written, procs]) }
                start = end
            }
        } else {
            let hourly = from.seconds < now - Double(Retention.wl1m)
            step = hourly ? Int(Defaults.hourSeconds) : Int(daemon.foldSeconds)
            for row in daemon.database.workloadSeries(key: key, from: from.whole, to: to.whole, hourly: hourly) {
                rows.append([row.ts, Double(row.cpuMs) / 1000 / Double(step), NSNumber(value: row.memMB << 20),
                             NSNumber(value: row.writtenKB << 10), row.procs])
            }
        }
        if rows.isEmpty, daemon.workloadView(key) == nil, !daemon.database.workloadExists(key) {
            return LoadmonAPI.notFound()
        }
        return LoadmonAPI.jsonOK([
            "key": key,
            "step": step,
            "columns": ["ts", "cpu_cores", "mem_bytes", "written_bytes", "procs"],
            "rows": rows,
        ])
    }

    // MARK: Resolve and coverage

    private func resolve(query: [String: String]) -> APIReply {
        if let raw = query["pid"] {
            guard let pid = Int32(raw), pid > 0, query["thread"] == nil else { return LoadmonAPI.badRequest("bad pid") }
            guard let key = daemon.resolve(pid: pid) else { return LoadmonAPI.notFound() }
            return LoadmonAPI.jsonOK(["workload": key])
        }
        if let raw = query["thread"] {
            guard let id = Attributor.validStamp(StampKeys.t3Thread, raw) else { return LoadmonAPI.badRequest("bad thread") }
            let key = "t3:" + id
            guard daemon.workloadView(key) != nil || daemon.database.workloadExists(key) else { return LoadmonAPI.notFound() }
            return LoadmonAPI.jsonOK(["workload": key])
        }
        return LoadmonAPI.badRequest("pass pid or thread")
    }

    /// Section 7.6: how much of what the machine did belongs to workloads of each rule.
    private func coverage(query: [String: String], now: Double) -> APIReply {
        var window = 86_400.0
        if let raw = query["window"] {
            guard let value = Double(raw), value >= 60, value <= DaemonAPI.maxWorkloadWindow else {
                return LoadmonAPI.badRequest("bad window")
            }
            window = value
        }
        return LoadmonAPI.jsonOK(coverageJSON(window: window, now: now))
    }

    func coverageJSON(window: Double, now: Double) -> [String: Any] {
        var data = daemon.database.coverage(from: Int64(now - window), to: Int64(now))
        let machine = data.byRule.removeValue(forKey: 0)
        let systemCPU = Double(machine?.cpuMs ?? 0) / 1000
        let systemMem = Double(machine?.memMBSeconds ?? 0)
        let measuredCPU = data.byRule.values.reduce(0.0) { $0 + Double($1.cpuMs) / 1000 }
        let measuredMem = data.byRule.values.reduce(0.0) { $0 + Double($1.memMBSeconds) }
        let measuredWritten = data.byRule.values.reduce(0.0) { $0 + Double($1.writtenKB) }
        let agentRules: Set<Int> = [1, 2, 3, 4]
        func share(_ value: Double, _ total: Double) -> Double { total > 0 ? value / total : 0 }
        var cpuByRule: [String: Double] = [:]
        var memByRule: [String: Double] = [:]
        var writtenByRule: [String: Double] = [:]
        var agentCPU = 0.0
        var agentMem = 0.0
        var agentWritten = 0.0
        for (rule, row) in data.byRule {
            cpuByRule[String(rule)] = share(Double(row.cpuMs) / 1000, systemCPU)
            memByRule[String(rule)] = share(Double(row.memMBSeconds), systemMem)
            writtenByRule[String(rule)] = share(Double(row.writtenKB), measuredWritten)
            if agentRules.contains(rule) {
                agentCPU += Double(row.cpuMs) / 1000
                agentMem += Double(row.memMBSeconds)
                agentWritten += Double(row.writtenKB)
            }
        }
        return [
            "window": window,
            "minutes": data.minutes,
            "cpu": [
                "total_core_seconds": systemCPU,
                "by_rule": cpuByRule,
                "unobserved": systemCPU > 0 ? max(0, 1 - measuredCPU / systemCPU) : 0,
                "agent_share_of_measured": share(agentCPU, measuredCPU),
            ] as [String: Any],
            "written": [
                "total_bytes": measuredWritten * 1024,
                "by_rule": writtenByRule,
                "unobserved": NSNull(),
                "agent_share_of_measured": share(agentWritten, measuredWritten),
            ] as [String: Any],
            "memory": [
                "by_rule": memByRule,
                "unobserved": systemMem > 0 ? max(0, 1 - measuredMem / systemMem) : 0,
                "agent_share_of_measured": share(agentMem, measuredMem),
            ] as [String: Any],
        ]
    }
}
