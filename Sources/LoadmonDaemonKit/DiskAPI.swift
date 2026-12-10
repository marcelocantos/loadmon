// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// The disk tree's routes (section 16). Without a tree they fall through to the census-only
/// replies, so a daemon started with `--no-disk-walk` answers as before.
extension DaemonAPI {
    func diskRoute(path: String, query: [String: String], now: Double) -> APIReply? {
        guard let keeper = diskKeeper else { return nil }
        switch path {
        case "/v1/directories/growth":
            guard let cutoff = LoadmonAPI.growthCutoff(query) else { return LoadmonAPI.badRequest("bad query") }
            let growth = keeper.growthTree(now: now, cutoff: cutoff)
            return LoadmonAPI.growthReply(windowSeconds: growth.seconds, tree: growth.tree, query: query)
        case "/v1/directories/problems":
            // A `path=` the published cut left out is answered from the whole tree (section 16.6).
            guard let raw = query["path"], let wanted = raw.removingPercentEncoding, var view = disk(),
                  let published = view.tree, !Self.contains(published, wanted),
                  let below = keeper.problems(at: keeper.dataVolumeForm(wanted)) else { return nil }
            view.tree = below
            var rewritten = query
            rewritten["path"] = below.path
            return LoadmonAPI.reply(method: "GET", target: Self.target("/v1/directories/problems", rewritten),
                                    disk: view, now: now)
        case "/v1/directories":
            let growing = growingDirectories(now: now)
            return LoadmonAPI.jsonOK(["window_seconds": growing.seconds, "directories": growing.rows])
        case "/v1/directories/trend":
            return trend(keeper: keeper, query: query, now: now)
        case "/v1/directories/tree":
            return treeStats(keeper)
        default:
            return nil
        }
    }

    /// The directories that grew over the growth window, largest first (section 16.4): the rows
    /// of `/v1/directories` and of `/v1/latest`'s `directories`. Each keeps the fields the
    /// census-era rows had; `hottest_file` is null, as the tree does not track files.
    func growingDirectories(now: Double) -> (seconds: Double, rows: [[String: Any]]) {
        guard let snapshot = diskKeeper?.growing(now: now) else { return (0, []) }
        let total = snapshot.directories.reduce(UInt64(0)) { $0 &+ $1.bytes }
        let rows = snapshot.directories.map { dir -> [String: Any] in
            [
                "path": dir.path,
                "bytes": NSNumber(value: dir.bytes),
                "bytes_per_sec": snapshot.seconds > 0 ? Double(dir.bytes) / snapshot.seconds : 0,
                "share": total > 0 ? Double(dir.bytes) / Double(total) : 0,
                "scattered": false,
                "hottest_file": NSNull(),
            ]
        }
        return (snapshot.seconds, rows)
    }

    /// `/v1/workloads/{key}`'s `dirs`: the growing directories linked to this workload, each
    /// with its confidence (section 16.5). Every live workload is a candidate, so a directory
    /// goes to the one that wrote most; files open for writing are read for this workload only.
    func linkedDirectories(workload key: String, now: Double) -> [[String: Any]] {
        guard let snapshot = diskKeeper?.growing(now: now), !snapshot.directories.isEmpty else { return [] }
        let live = daemon.liveProcessCwds()
        var seen: [String: [String]] = [:]
        for process in live where !process.cwd.isEmpty { seen[process.workload, default: []].append(process.cwd) }
        let (cwds, anchors) = DiskLinks.candidates(seen, treeForm: snapshot.treeForm,
                                                   access: PathAccess(home: daemon.options.home))
        var writing: [String: [String]] = [:]
        for process in live where process.workload == key {
            writing[key, default: []].append(contentsOf: OpenFiles.writing(process.pid).map(snapshot.treeForm))
        }
        let written = daemon.detector.written(over: snapshot.seconds, now: now)
        return DiskLinks.link(snapshot.directories, cwds: cwds, anchors: anchors, writing: writing, written: written)
            .filter { $0.workload == key }
            .map { link -> [String: Any] in
                [
                    "path": link.path,
                    "bytes": NSNumber(value: link.bytes),
                    "bytes_per_sec": snapshot.seconds > 0 ? Double(link.bytes) / snapshot.seconds : 0,
                    "confidence": link.confidence.rawValue,
                ]
            }
    }

    private static func contains(_ node: OccupancyNode, _ path: String) -> Bool {
        if node.path == path { return true }
        let prefix = node.path == "/" ? "/" : node.path + "/"
        guard path.hasPrefix(prefix) else { return false }
        return node.children.contains { contains($0, path) }
    }

    /// A request target for the shared renderer, with each value percent-encoded.
    private static func target(_ path: String, _ query: [String: String]) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._/")
        let items = query.sorted { $0.key < $1.key }.map { key, value in
            key + "=" + (value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value)
        }
        return items.isEmpty ? path : path + "?" + items.joined(separator: "&")
    }

    /// `GET /v1/directories/trend?path=&days=`: the daily bytes of the nearest stored
    /// ancestor-or-self of `path` (section 16.4).
    private func trend(keeper: DiskTreeKeeper, query: [String: String], now: Double) -> APIReply {
        guard let raw = query["path"]?.removingPercentEncoding, raw.hasPrefix("/") else {
            return LoadmonAPI.badRequest("path must be an absolute directory")
        }
        var days = DiskTrend.defaultDays
        if let text = query["days"] {
            guard let value = Int(text), value >= 1, value <= DiskTrend.maxDays else {
                return LoadmonAPI.badRequest("days must be 1 to \(DiskTrend.maxDays)")
            }
            days = value
        }
        let today = Int64((now / DiskTreeKeeper.secondsPerDay).rounded(.down))
        guard let found = daemon.database.trend(path: keeper.dataVolumeForm(raw), since: today - Int64(days) + 1) else {
            return LoadmonAPI.notFound()
        }
        return LoadmonAPI.jsonOK([
            "path": found.path,
            "days": found.days.map { [NSNumber(value: $0.day), NSNumber(value: $0.bytes)] },
        ])
    }

    /// `GET /v1/directories/tree`: the tree's size and what keeping it current has cost.
    private func treeStats(_ keeper: DiskTreeKeeper) -> APIReply {
        let stats = keeper.currentStats
        let size = keeper.size
        return LoadmonAPI.jsonOK([
            "root": keeper.root,
            "present": size != nil,
            "nodes": size?.nodes ?? 0,
            "bytes": NSNumber(value: size?.bytes ?? 0),
            "restored": stats.restored,
            "built_at": stats.builtAt.map { $0 as Any } ?? NSNull(),
            "saved_at": stats.savedAt.map { $0 as Any } ?? NSNull(),
            "saved_bytes": stats.savedBytes,
            "event_id": NSNumber(value: stats.eventID),
            "events": stats.events,
            "relists": stats.relists,
            "walks": stats.walks,
            "overflows": stats.overflows,
            "root_drops": stats.rootDrops,
            "kernel_drops": stats.kernelDrops,
            "replays": stats.replays,
            "repairs": stats.repairs,
            "repair_seconds": stats.repairSeconds.map { $0 as Any } ?? NSNull(),
            "unrepaired_since": stats.unrepairedSince.map { $0 as Any } ?? NSNull(),
            "pending": size?.pending ?? 0,
            "callback_cpu_ms": Double(stats.callbackNs) / 1e6,
            "worker_cpu_ms": Double(stats.workerNs) / 1e6,
            "publish_cpu_ms": Double(stats.publishNs) / 1e6,
            "publishes": stats.publishes,
            "work_cpu_ms": stats.costNs.mapValues { Double($0) / 1e6 },
            "work_count": stats.counts,
        ])
    }
}
