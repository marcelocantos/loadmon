// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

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

    /// Workload totals for a window: the rings for an hour or less, minute rows beyond.
    /// Rates divide by the part of the window the daemon has actually been running.
    private func totals(window requested: Double, now: Double) -> [[String: Any]] {
        let window = max(daemon.tickSeconds, min(requested, now - daemon.snapshot().started))
        var openByKey: [String: Int] = [:]
        for incident in daemon.detector.openIncidents() {
            if let key = incident.workload { openByKey[key, default: 0] += 1 }
        }
        if requested <= DaemonAPI.ringWindow {
            return daemon.workloadTotals(since: now - window).map { totals in
                let view = totals.view
                var driver: [String: Any] = ["state": NSNull()]
                if let known = daemon.detector.driver(view.ref.key) {
                    driver = ["state": known.state, "link": known.link.map { $0 as Any } ?? NSNull()]
                }
                return [
                    "driver": driver,
                    "incidents_open": openByKey[view.ref.key] ?? 0,
                    "key": view.ref.key,
                    "kind": view.ref.kind,
                    "rule": view.ref.rule,
                    "title": view.title,
                    "live_processes": view.live,
                    "anchor": view.anchor.map { $0.key.text as Any } ?? NSNull(),
                    "anchor_gone_at": view.anchorGoneAt.map { $0 as Any } ?? NSNull(),
                    "cpu_cores": Double(totals.cpuNs) / 1e9 / window,
                    "cpu_peak_cores": Double(totals.peakCPUNsPerTick) / 1e9 / daemon.tickSeconds,
                    "mem_bytes": NSNumber(value: totals.memMax),
                    "read_bytes": NSNumber(value: totals.readBytes),
                    "written_bytes": NSNumber(value: totals.writtenBytes),
                    "net_bytes": NSNumber(value: totals.netBytes),
                    "gpu_cores": Double(totals.gpuNs) / 1e9 / window,
                    "procs": totals.procsMax,
                ]
            }
        }
        return daemon.database.workloadTotals(from: Int64(now - window), to: Int64(now)).map { row in
            [
                "key": row.key,
                "kind": row.kind,
                "rule": row.rule,
                "title": row.title,
                "cpu_cores": Double(row.cpuMs) / 1000 / window,
                "cpu_peak_cores": Double(row.peak) / 1000,
                "mem_bytes": NSNumber(value: row.memMB << 20),
                "read_bytes": NSNumber(value: row.readKB << 10),
                "written_bytes": NSNumber(value: row.writtenKB << 10),
                "net_bytes": NSNumber(value: row.netKB << 10),
                "gpu_cores": Double(row.gpuMs) / 1000 / window,
                "procs": row.procs,
            ]
        }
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

    private static func number(_ row: [String: Any], _ key: String) -> Double {
        (row[key] as? NSNumber)?.doubleValue ?? (row[key] as? Double) ?? 0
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
        let rows = totals(window: window, now: now).sorted { lhs, rhs in
            let left = DaemonAPI.number(lhs, field)
            let right = DaemonAPI.number(rhs, field)
            if left == right { return (lhs["key"] as? String ?? "") < (rhs["key"] as? String ?? "") }
            return left > right
        }
        let measuredCores = rows.reduce(0) { $0 + DaemonAPI.number($1, "cpu_cores") }
        var system: [String: Any] = [:]
        var unobserved: [String: Any] = [:]
        if window <= DaemonAPI.ringWindow {
            let totals = daemon.systemTotals(since: now - window)
            let seconds = max(totals.seconds, daemon.tickSeconds)
            system["cpu_cores"] = totals.coreSeconds / seconds
            system["mem_bytes"] = NSNumber(value: UInt64(totals.memByteSeconds / seconds))
            unobserved["cpu_cores"] = max(0, totals.coreSeconds / seconds - measuredCores)
        }
        return LoadmonAPI.jsonOK([
            "window": window,
            "sort": sort,
            "system": system,
            "unobserved": unobserved,
            "truncated": rows.count > limit,
            "workloads": Array(rows.prefix(limit)),
        ])
    }

    private func workload(key: String, query: [String: String], now: Double) -> APIReply {
        guard let window = window(query) else { return LoadmonAPI.badRequest("bad window") }
        let rows = totals(window: min(window, DaemonAPI.ringWindow), now: now)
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
        let processes = daemon.processTotals(workload: key, since: now - min(window, DaemonAPI.ringWindow))
            .sorted { lhs, rhs in
                let left = lhs.cpuNs &+ lhs.reapedNs
                let right = rhs.cpuNs &+ rhs.reapedNs
                if left == right { return lhs.memMax > rhs.memMax }
                return left > right
            }
        let seconds = max(daemon.tickSeconds, min(window, DaemonAPI.ringWindow, now - daemon.snapshot().started))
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
        return LoadmonAPI.jsonOK(body)
    }

    private func workloadSeries(key: String, query: [String: String], now: Double) -> APIReply {
        var to = now
        var from = now - DaemonAPI.ringWindow
        if let raw = query["to"] {
            guard let value = Double(raw), value.isFinite else { return LoadmonAPI.badRequest("bad query") }
            to = value
        }
        if let raw = query["from"] {
            guard let value = Double(raw), value.isFinite else { return LoadmonAPI.badRequest("bad query") }
            from = value
        }
        guard from < to else { return LoadmonAPI.badRequest("bad query") }
        var rows: [[Any]] = []
        let step: Int
        if from >= now - DaemonAPI.ringWindow {
            step = Int(daemon.tickSeconds)
            for point in daemon.workloadRing(key) where point.ts > from && point.ts <= to {
                rows.append([point.ts, Double(point.cpuNs) / 1e9 / daemon.tickSeconds, NSNumber(value: point.memBytes),
                             NSNumber(value: point.writtenBytes), point.procs])
            }
        } else {
            let hourly = from < now - Double(Retention.wl1m)
            step = hourly ? Int(Defaults.hourSeconds) : Int(daemon.foldSeconds)
            for row in daemon.database.workloadSeries(key: key, from: Int64(from), to: Int64(to), hourly: hourly) {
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
        return LoadmonAPI.jsonOK([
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
        ])
    }
}
