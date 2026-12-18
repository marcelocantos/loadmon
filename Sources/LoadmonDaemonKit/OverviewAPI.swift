// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// `GET /v1/overview?window=`: what a host watcher asks each tick, in one bounded reply
/// (🎯T7.4, section 13.9). Every list has a fixed length and every string a fixed limit, so the
/// reply stays well under 64 KiB. Each section stands alone: one that has nothing to say
/// carries `unavailable` with the reason, and the rest still answer.
extension DaemonAPI {
    public enum Overview {
        public static let topWorkloads = 5
        public static let incidents = 40
        public static let locations = 16
        public static let census = 20
        public static let censusDepth = 4
        public static let textLimit = 400
        public static let titleLimit = 80
    }

    func overview(query: [String: String], now: Double) -> APIReply {
        var window = DaemonAPI.defaultWindowSeconds
        if let raw = query["window"] {
            guard let value = Double(raw), value >= 60, value <= DaemonAPI.ringWindow else {
                return LoadmonAPI.badRequest("bad window: 60 to 3600 seconds")
            }
            window = value
        }
        let censusBase = query["census_base"] ?? "volume"
        guard ["volume", "home"].contains(censusBase) else { return LoadmonAPI.badRequest("bad census_base: volume or home") }
        let snap = daemon.snapshot()
        let computed = totals(window: window, now: now)
        let accounting = freeAccounting(seconds: computed.seconds, rows: computed.rows, now: now)
        return LoadmonAPI.jsonOK([
            "generated_at": now,
            "window": window,
            "health": healthJSON(snap, now: now),
            "pressure": pressureJSON(now: now),
            "workloads": overviewWorkloads(computed, window: window, now: now, accounting: accounting),
            "incidents": overviewIncidents(),
            "disk": overviewDisk(accounting: accounting, censusBase: censusBase, now: now),
            "coverage": overviewCoverage(window: window, now: now),
        ])
    }

    static let defaultWindowSeconds = 3600.0

    static func cut(_ text: String, _ limit: Int = Overview.textLimit) -> String {
        text.count <= limit ? text : String(text.prefix(limit - 1)) + "…"
    }

    private func overviewWorkloads(_ computed: (rows: [[String: Any]], seconds: Double, storedSeconds: Double), window: Double,
                                   now: Double, accounting: FreeAccounting?) -> [String: Any] {
        func top(_ field: String) -> [[String: Any]] {
            computed.rows
                .filter { DaemonAPI.number($0, field) > 0 }
                .sorted { DaemonAPI.number($0, field) == DaemonAPI.number($1, field)
                    ? ($0["key"] as? String ?? "") < ($1["key"] as? String ?? "")
                    : DaemonAPI.number($0, field) > DaemonAPI.number($1, field) }
                .prefix(Overview.topWorkloads)
                .map { row in
                    [
                        "key": row["key"] ?? "",
                        "kind": row["kind"] ?? "",
                        "title": DaemonAPI.cut(row["title"] as? String ?? "", Overview.titleLimit),
                        "cpu_cores": row["cpu_cores"] ?? 0,
                        "mem_bytes": row["mem_bytes"] ?? 0,
                        "written_bytes": row["written_bytes"] ?? 0,
                        "live_processes": row["live_processes"] ?? NSNull(),
                        "incidents_open": row["incidents_open"] ?? 0,
                    ] as [String: Any]
                }
        }
        let system = daemon.systemTotals(since: now - computed.seconds)
        let seconds = computed.seconds
        let memorySeconds = max(system.seconds, daemon.tickSeconds)
        let measuredCores = computed.rows.reduce(0) { $0 + DaemonAPI.number($1, "cpu_cores") }
        let written = computed.rows.reduce(0.0) { $0 + DaemonAPI.number($1, "written_bytes") }
        var out: [String: Any] = [
            "seconds": computed.seconds,
            "stored_seconds": computed.storedSeconds,
            "count": computed.rows.count,
            "by_cpu": top("cpu_cores"),
            "by_mem": top("mem_bytes"),
            "by_written": top("written_bytes"),
            "system": ["cpu_cores": system.coreSeconds / seconds,
                       "mem_bytes": NSNumber(value: UInt64(system.memByteSeconds / memorySeconds)),
                       "written_bytes": NSNumber(value: UInt64(written))] as [String: Any],
            "unobserved": ["cpu_cores": max(0, system.coreSeconds / seconds - measuredCores)],
        ]
        if let accounting { out["disk"] = DaemonAPI.accountingJSON(accounting) }
        if computed.rows.isEmpty { out["unavailable"] = "no workload has been measured in the window" }
        return out
    }

    private func overviewIncidents() -> [String: Any] {
        let open = daemon.detector.openIncidents()
        return [
            "open": open.count,
            "truncated": open.count > Overview.incidents,
            "list": open.prefix(Overview.incidents).map { i -> [String: Any] in
                [
                    "id": NSNumber(value: i.id),
                    "rule": i.rule.rawValue,
                    "severity": i.severity.rawValue,
                    "state": i.state.rawValue,
                    "workload": i.workload.map { $0 as Any } ?? NSNull(),
                    "opened": i.opened,
                    "finding": DaemonAPI.cut(i.evidence.finding),
                ]
            },
        ]
    }

    private func overviewDisk(accounting: FreeAccounting?, censusBase: String, now: Double) -> [String: Any] {
        var out: [String: Any] = [:]
        let state = daemon.detector.pressure(at: now)
        out["state"] = state.diskReport
        out["probe"] = state.diskProbe.rawValue
        out["basis"] = state.diskBasis?.rawValue ?? NSNull()
        out["reading_age_seconds"] = state.diskReadingAgeSeconds.map { $0 as Any } ?? NSNull()
        out["free_bytes"] = NSNumber(value: state.freeBytes)
        out["fill_bytes_per_hour"] = state.fillBytesPerHour.map { $0 as Any } ?? NSNull()
        out["raw_fill_bytes_per_hour"] = state.rawFillBytesPerHour.map { $0 as Any } ?? NSNull()
        out["hours_to_full"] = state.hoursToFull.map { $0 as Any } ?? NSNull()
        out["projection_seconds"] = state.projectionSeconds
        out["burst"] = ["fill_bytes_per_hour": state.burstFillBytesPerHour.map { $0 as Any } ?? NSNull(),
                        "hours_to_full": state.burstHoursToFull.map { $0 as Any } ?? NSNull(),
                        "fell_bytes": state.burstFellBytes,
                        "window_seconds": state.burstSpanSeconds,
                        "fall_bytes_per_hour": state.burstFallBytesPerHour.map { $0 as Any } ?? NSNull(),
                        "confirmed": state.burstConfirmed,
                        "projection_seconds": state.burstSeconds] as [String: Any]
        out["projection"] = state.projection.rawValue
        if let accounting {
            out["accounting"] = DaemonAPI.accountingJSON(accounting)
            out["text"] = accounting.text
        } else {
            out["accounting"] = ["unavailable": "no stored sample in the window yet"]
            out["text"] = NSNull()
        }

        // Locations, largest first, with stable ids (🎯T7.8).
        let snap = daemon.locations.snapshot()
        if !snap.config.enabled {
            out["locations"] = ["unavailable": "locations are disabled in config.json"]
        } else {
            let measured = snap.entries.sorted { ($0.state?.bytes ?? 0) > ($1.state?.bytes ?? 0) }
            out["locations"] = [
                "spec_error": snap.specError.map { DaemonAPI.cut($0) as Any } ?? NSNull(),
                "count": snap.entries.count,
                "list": measured.prefix(Overview.locations).map { item -> [String: Any] in
                    [
                        "id": item.entry.name,
                        "tool": item.entry.tool,
                        "scope": item.entry.scope.rawValue,
                        "project": item.entry.project.map { $0 as Any } ?? NSNull(),
                        "paths": Array((item.resolved?.paths ?? []).prefix(3)),
                        "bytes": item.state.map { NSNumber(value: $0.bytes) as Any } ?? NSNull(),
                        "measured_at": item.state.map { $0.at as Any } ?? NSNull(),
                        "baseline_bytes": item.state.map { NSNumber(value: $0.baseline) as Any } ?? NSNull(),
                        "last_changed_at": snap.lastChanged[item.entry.name].map { $0 as Any } ?? NSNull(),
                        "clean": item.entry.clean.map { DaemonAPI.cut($0, 160) as Any } ?? NSNull(),
                        "clean_safe": item.entry.cleanSafe,
                        "alert": item.alert.map { DaemonAPI.cut($0.finding) as Any } ?? NSNull(),
                    ]
                },
            ] as [String: Any]
            var spyder: [String: Any] = [
                "reachable": snap.spyder.inventory != nil && snap.spyder.error == nil,
                "error": snap.spyder.error.map { DaemonAPI.cut($0, 200) as Any } ?? NSNull(),
                "alerts": snap.spyderAlerts.map { ["id": String($0.key.dropFirst(LocationKey.prefix.count)),
                                                   "bytes": NSNumber(value: $0.sizeBytes), "count": $0.runs,
                                                   "finding": DaemonAPI.cut($0.finding)] as [String: Any] },
            ]
            if let inventory = snap.spyder.inventory {
                let idle = inventory.idleUnowned(now: Date().timeIntervalSince1970, config: snap.config.spyder)
                spyder["idle_unowned"] = ["count": idle.count, "bytes": NSNumber(value: idle.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) })]
                spyder["unused_runtimes"] = ["count": inventory.unusedRuntimes.count,
                                             "bytes": NSNumber(value: inventory.unusedRuntimes.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) })]
            }
            out["spyder"] = spyder
        }

        // Projects' retained-space alerts (section 24.4).
        let profiles = daemon.detector.profilesSnapshot()
        out["projects"] = profiles.projects.compactMap { p -> [String: Any]? in
            guard let alert = p.alert else { return nil }
            return ["project": p.project, "key": alert.key, "kind": alert.kind.rawValue,
                    "retained_bytes": NSNumber(value: alert.retainedBytes), "finding": DaemonAPI.cut(alert.finding)]
        }

        // The census: header and the largest directories by size alone.
        if let view = disk() {
            var census: [String: Any] = [
                "scanning": view.scanning,
                "measured_at": view.measuredAt.map { $0 as Any } ?? NSNull(),
                "partial": view.partial,
                "blocked_count": view.blockedCount,
            ]
            // What fills is the volume (temporary copies under /private/tmp filled it on 26 Oct), so the
            // volume's root is the default base; `census_base=home` starts at the home folder. The rows
            // come from the whole census, ranked once per walk: the tree below is pruned to 60% a level.
            let wanted = censusBase == "home" ? OccupancyTree.dataVolume + daemon.options.home : OccupancyTree.dataVolume
            if let rows = view.largest[wanted] {
                census["base"] = wanted
                census["largest"] = rows.prefix(Overview.census).map {
                    ["path": $0.path, "bytes": NSNumber(value: $0.bytes), "depth": $0.depth] as [String: Any]
                }
            } else if let tree = view.tree {
                let excerpt = CensusExcerpt.largest(tree, limit: Overview.census, maxDepth: Overview.censusDepth,
                                                    base: censusBase == "home" ? daemon.options.home : CensusExcerpt.dataVolume)
                census["base"] = excerpt.base
                census["pruned"] = true
                census["largest"] = excerpt.rows.map {
                    ["path": $0.path, "bytes": NSNumber(value: $0.bytes), "depth": $0.depth] as [String: Any]
                }
            } else {
                census["largest"] = [] as [Any]
                census["unavailable"] = view.scanning ? "the first walk is still running" : "no walk has finished"
            }
            out["census"] = census
        } else {
            out["census"] = ["unavailable": "the volume walk is off in this daemon"]
        }
        return out
    }

    private func overviewCoverage(window: Double, now: Double) -> [String: Any] {
        let full = coverageJSON(window: window, now: now)
        let cpu = full["cpu"] as? [String: Any] ?? [:]
        let memory = full["memory"] as? [String: Any] ?? [:]
        let written = full["written"] as? [String: Any] ?? [:]
        var out: [String: Any] = [
            "window": window,
            "minutes": full["minutes"] ?? 0,
            "cpu_unobserved": cpu["unobserved"] ?? NSNull(),
            "cpu_agent_share": cpu["agent_share_of_measured"] ?? NSNull(),
            "memory_unobserved": memory["unobserved"] ?? NSNull(),
            "memory_agent_share": memory["agent_share_of_measured"] ?? NSNull(),
            "written_bytes": written["total_bytes"] ?? NSNull(),
            "written_agent_share": written["agent_share_of_measured"] ?? NSNull(),
        ]
        if (full["minutes"] as? Int ?? 0) == 0 { out["unavailable"] = "no stored minutes in the window yet" }
        return out
    }
}

/// The census's largest directories, ranked by size alone (🎯T7.4). Unlike the popover's
/// levels, no row is hidden because a heavier one covers it: ancestors and their children
/// both appear, each with its depth below `base`, and the reader decides. `base` is the end of
/// the spine from the volume root down through any child holding `spineShare` of its parent
/// (`/System/Volumes/Data/Users/<me>` on this host); ranking those would fill the list with
/// one chain of ancestors.
public enum CensusExcerpt {
    public static let spineShare = 0.9

    public struct Row: Equatable, Sendable {
        public var path: String
        public var bytes: UInt64
        public var depth: Int
        public var bytesPerSec: Double
    }

    /// `base`: start at this directory when the tree has it, under any firmlink prefix
    /// (`/System/Volumes/Data/Users/me` for `/Users/me`); otherwise at the end of the spine.
    public static func largest(_ root: OccupancyNode, limit: Int, maxDepth: Int, base wanted: String? = nil) -> (base: String, rows: [Row]) {
        var base = root
        if let wanted, let found = find(root, suffix: wanted) {
            base = found
        } else {
            base = spine(root)
        }
        return (base.path, rank(base, limit: limit, maxDepth: maxDepth))
    }

    /// The Data volume's firmlink: the walk may see `/Users/me` as `/System/Volumes/Data/Users/me`.
    public static let dataVolume = "/System/Volumes/Data"

    static func find(_ root: OccupancyNode, suffix path: String) -> OccupancyNode? {
        let targets = path.hasPrefix(dataVolume) ? [path] : [path, dataVolume + path]
        var node = root
        while !targets.contains(node.path) {
            guard let next = node.children.first(where: { child in
                targets.contains { $0 == child.path || $0.hasPrefix(child.path + "/") }
            }) else { return nil }
            node = next
        }
        return node
    }

    static func spine(_ root: OccupancyNode) -> OccupancyNode {
        var base = root
        while let heaviest = base.children.max(by: { $0.bytes < $1.bytes }), base.bytes > 0,
              Double(heaviest.bytes) >= spineShare * Double(base.bytes) {
            base = heaviest
        }
        return base
    }

    static func rank(_ base: OccupancyNode, limit: Int, maxDepth: Int) -> [Row] {
        var rows: [Row] = []
        var stack: [(OccupancyNode, Int)] = [(base, 0)]
        while let (node, depth) = stack.popLast() {
            // The base itself: every row sits under it.
            if depth > 0 { rows.append(Row(path: node.path, bytes: node.bytes, depth: depth, bytesPerSec: node.bytesPerSec)) }
            if depth < maxDepth { for child in node.children { stack.append((child, depth + 1)) } }
        }
        return Array(rows.sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }.prefix(limit))
    }
}
