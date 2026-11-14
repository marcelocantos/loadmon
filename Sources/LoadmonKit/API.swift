// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

public struct APIReply: Equatable, Sendable {
    public var status: Int
    public var contentType: String
    public var body: Data

    public init(status: Int, contentType: String, body: Data) {
        self.status = status
        self.contentType = contentType
        self.body = body
    }
}

public enum ServeError: Error, Equatable {
    case refusedHost(String)
    case socket(String)
    case alreadyStarted
}

/// Read API over the five-second samples. The log graph's column averages are not served.
public enum LoadmonAPI {
    public static let defaultHost = "127.0.0.1"
    public static let defaultPort: UInt16 = 18746
    public static let defaultWindow: Double = 3600
    public static let defaultSampleLimit = 720
    public static let maxSampleLimit = 4096
    public static let defaultLifeLimit = 100
    public static let maxLifeLimit = 1000

    public static func reply(
        method: String,
        target: String,
        store: Store?,
        tree: [ProcessNode]? = nil,
        disk: OccupancyView? = nil,
        now: Double
    ) -> APIReply {
        guard method == "GET" else {
            return APIReply(status: 405, contentType: jsonType, body: json(["error": "method not allowed"]))
        }
        guard target.count <= 512, target.unicodeScalars.allSatisfy({ allowedTarget.contains($0) }) else {
            return bad("bad request")
        }
        let path = pathOnly(target)
        guard path.hasPrefix("/"), !path.contains("//") else { return bad("bad request") }
        guard let query = queryItems(target) else { return bad("bad query") }

        switch path {
        case "/health":
            return health(store: store, now: now)
        case "/v1":
            return APIReply(status: 200, contentType: jsonType, body: json(catalog()))
        case "/v1/latest":
            return latest(store: store)
        case "/v1/samples":
            return systemSamples(store: store, query: query, now: now)
        case "/v1/processes":
            return processes(store: store)
        case "/v1/processes/tree":
            return processTree(store: store, tree: tree, query: query)
        case "/v1/lives":
            return lives(store: store, query: query)
        case "/v1/directories":
            return directories(store: store)
        case "/v1/directories/growth":
            return directoryGrowth(store: store, query: query)
        case "/v1/directories/problems":
            return directoryProblems(store: store, disk: disk, query: query)
        default:
            return processRoute(path: path, store: store, query: query, now: now)
        }
    }

    /// Path and query of a request target, or nil when the target is malformed.
    public static func parseTarget(_ target: String) -> (path: String, query: [String: String])? {
        guard target.count <= 512, target.unicodeScalars.allSatisfy({ allowedTarget.contains($0) }) else { return nil }
        let path = pathOnly(target)
        guard path.hasPrefix("/"), !path.contains("//") else { return nil }
        guard let query = queryItems(target) else { return nil }
        return (path, query)
    }

    public static func jsonOK(_ value: [String: Any]) -> APIReply { jsonReply(value) }
    public static func badRequest(_ message: String) -> APIReply { bad(message) }
    public static func notFound() -> APIReply { missing() }
    public static func notAllowed() -> APIReply {
        APIReply(status: 405, contentType: jsonType, body: json(["error": "method not allowed"]))
    }
    public static func text(_ line: String) -> APIReply {
        APIReply(status: 200, contentType: textType, body: Data(line.utf8))
    }

    public static func bytes(_ reply: APIReply) -> Data {
        var head = "HTTP/1.1 \(reply.status) \(reason(reply.status))\r\n"
        head += "Content-Type: \(reply.contentType)\r\n"
        head += "Content-Length: \(reply.body.count)\r\n"
        head += "Connection: close\r\n"
        head += "Cache-Control: no-store\r\n"
        if reply.status == 405 { head += "Allow: GET\r\n" }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(reply.body)
        return data
    }

    private static let jsonType = "application/json; charset=utf-8"
    private static let textType = "text/plain; charset=utf-8"
    private static let allowedTarget = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._/?=&%")

    private static func catalog() -> [String: Any] {
        [
            "service": "loadmon",
            "interval_seconds": TimeScale.interval,
            "source": "five-second samples",
            "routes": [
                "/health",
                "/v1/latest",
                "/v1/samples",
                "/v1/processes",
                "/v1/processes/tree",
                "/v1/processes/{id}",
                "/v1/processes/{id}/samples",
                "/v1/lives",
                "/v1/directories",
                "/v1/directories/growth",
                "/v1/directories/problems",
            ],
        ]
    }

    private static func health(store: Store?, now: Double) -> APIReply {
        guard let store else {
            return APIReply(status: 200, contentType: textType, body: Data("empty loadmon no database\n".utf8))
        }
        let probe = store.systemPulse()
        guard let latest = probe.reading else {
            let line = probe.busy ? "busy loadmon database locked\n" : "empty loadmon no samples\n"
            return APIReply(status: 200, contentType: textType, body: Data(line.utf8))
        }
        let age = max(0, Int((now - latest.updatedAt).rounded(.down)))
        let state = now - latest.updatedAt <= Store.writerStaleAfter ? "ok" : "stale"
        let writer = latest.tick.root ? "root" : "user"
        let line = String(
            format: "%@ cpu=%.1f gpu=%.1f net=%.1f disk=%.1f age=%ds writer=%@\n",
            state,
            finite(latest.tick.cpu),
            finite(latest.tick.gpu),
            finite(latest.tick.net),
            finite(latest.tick.disk),
            age,
            writer
        )
        return APIReply(status: 200, contentType: textType, body: Data(line.utf8))
    }

    private static func latest(store: Store?) -> APIReply {
        guard let store else { return unavailable() }
        guard let latest = store.latest() else { return jsonReply(["sample": NSNull()]) }
        return jsonReply(tickJSON(latest.tick))
    }

    private static func systemSamples(store: Store?, query: [String: String], now: Double) -> APIReply {
        guard let store else { return unavailable() }
        guard let window = sampleWindow(query: query, now: now) else { return bad("bad query") }
        let page = store.systemSamples(from: window.from, to: window.to, limit: window.limit)
        return jsonReply(samplePageJSON(page, from: window.from, to: window.to, limit: window.limit, disk: true))
    }

    private static func processes(store: Store?) -> APIReply {
        guard let store else { return unavailable() }
        let rows = store.latest()?.tick.processes ?? []
        return jsonReply(["processes": rows.map(processJSON)])
    }

    /// Cumulative load. Children stay, largest first, until they cover the cutoff of that level.
    /// A live sweep tree is already aggregated. The store path is only the fallback.
    private static func processTree(store: Store?, tree: [ProcessNode]?, query: [String: String]) -> APIReply {
        guard let cutoff = cutoff(from: query) else { return bad("bad query") }
        guard let depth = queryBound(query, "depth", min: 1, max: 8) else { return bad("bad query") }
        guard let limit = queryBound(query, "limit", min: 1, max: 80) else { return bad("bad query") }
        guard let pid = queryPid(query) else { return bad("bad query") }
        guard let hidden = queryFlag(query, "hidden") else { return bad("bad query") }
        let hiddenOnly = hidden == true
        let forest: [ProcessNode]
        if cutoff >= 1, let tree {
            forest = tree
        } else if let tree {
            forest = ProcessRanker.clip(tree, cutoff: cutoff)
        } else if let store {
            forest = ProcessRanker.tree(store.processLoads(), cutoff: cutoff)
        } else {
            return unavailable()
        }
        // One level: the nodes themselves, and how many children each has. No grandchildren.
        if pid != nil || depth == .some(1) || hiddenOnly {
            let level: (shown: [ProcessNode], omitted: Int)
            if let pid {
                guard let found = ProcessRanker.children(of: pid, in: forest, hiddenOnly: hiddenOnly) else {
                    return jsonReply(["measure": "process_subtree", "cutoff": cutoff, "omitted": 0, "processes": []])
                }
                level = found
            } else {
                level = ProcessRanker.oneLevel(forest, maxAfter: 0, hiddenOnly: hiddenOnly)
            }
            let childLimit = limit ?? 80
            let shown = Array(level.shown.prefix(childLimit))
            let omitted = level.omitted + max(0, level.shown.count - shown.count)
            return jsonReply([
                "measure": "process_subtree",
                "cutoff": cutoff,
                "omitted": omitted,
                "processes": shown.map(processNodeJSON),
            ])
        }
        var nodes = forest
        let childLimit = limit ?? 80
        let omittedRoots = (depth != nil || limit != nil) ? max(0, nodes.count - childLimit) : 0
        if depth != nil || limit != nil {
            nodes = ProcessRanker.window(nodes, depth: depth ?? 8, childLimit: childLimit)
        }
        return jsonReply([
            "measure": "process_subtree",
            "cutoff": cutoff,
            "omitted": omittedRoots,
            "processes": nodes.map(processNodeJSON),
        ])
    }

    /// Nil is an absent pid. A present pid that is not an integer fails the caller's guard.
    private static func queryPid(_ query: [String: String]) -> Int32?? {
        guard let raw = query["pid"] else { return .some(nil) }
        guard let value = Int32(raw), value > 0 else { return nil }
        return value
    }

    /// Nil is an absent flag. "1" is true and "0" is false. Anything else fails.
    private static func queryFlag(_ query: [String: String], _ key: String) -> Bool?? {
        guard let raw = query[key] else { return .some(nil) }
        if raw == "1" { return true }
        if raw == "0" { return false }
        return nil
    }

    private static func directories(store: Store?) -> APIReply {
        guard let store else { return unavailable() }
        let rows = store.latest()?.tick.directories ?? []
        return jsonReply(["directories": rows.map(directoryJSON)])
    }

    /// Nil means the key was absent. A present key that is not an integer in range fails the caller's guard.
    private static func queryBound(_ query: [String: String], _ key: String, min: Int, max: Int) -> Int?? {
        guard let raw = query[key] else { return .some(nil) }
        guard let value = Int(raw), value >= min, value <= max else { return nil }
        return value
    }

    private static func cutoff(from query: [String: String]) -> Double? {
        if let raw = query["cutoff"] {
            guard let value = Double(raw), value > 0, value <= 1 else { return nil }
            return value
        }
        return DirectoryRanker.problemCutoff
    }

    /// Recent file I/O. Useful when a tree is growing quickly. Not disk occupancy.
    private static func directoryGrowth(store: Store?, query: [String: String]) -> APIReply {
        guard let store else { return unavailable() }
        guard let cutoff = cutoff(from: query) else { return bad("bad query") }
        let stored = store.directoryObservations()
        let tree = DirectoryRanker.problems(stored.observations, cutoff: cutoff)
        let window = stored.windowSeconds
        return jsonReply([
            "measure": "directory_io_bytes",
            "window_seconds": window,
            "cutoff": cutoff,
            "bytes": NSNumber(value: tree.bytes),
            "bytes_per_sec": window > 0 ? Double(tree.bytes) / window : 0,
            "tree": growthJSON(tree, window: window),
        ])
    }

    /// Directories whose stored bytes cover the cutoff at each level.
    /// `bytes_per_sec` on a node is recent I/O under that directory, stamped by the sweep.
    private static func directoryProblems(store: Store?, disk: OccupancyView?, query: [String: String]) -> APIReply {
        guard let cutoff = cutoff(from: query) else { return bad("bad query") }
        guard let depth = queryBound(query, "depth", min: 1, max: 8) else { return bad("bad query") }
        guard let hidden = queryFlag(query, "hidden") else { return bad("bad query") }
        let hiddenOnly = hidden == true
        let wanted = query["path"]?.removingPercentEncoding
        if query["path"] != nil && wanted == nil { return bad("bad query") }
        if let disk {
            return occupancyReply(disk, cutoff: cutoff, depth: depth, path: wanted, hiddenOnly: hiddenOnly)
        }
        guard let store else { return unavailable() }
        let volume = store.volumeSnapshot()
        let growth = store.directoryObservations()
        let tree = DirectoryRanker.problems(volume.observations, cutoff: cutoff)
        let sliced = (hiddenOnly || depth != nil || wanted != nil)
            ? slicedDirectory(tree, depth: depth, path: wanted, hiddenOnly: hiddenOnly)
            : tree
        // A hidden reply is the left-out children, so it always includes that one level.
        let levels = hiddenOnly ? max(depth ?? 2, 2) : depth
        var body: [String: Any] = [
            "measure": "directory_bytes",
            "cutoff": cutoff,
            "measured": volume.measuredAt != nil,
            "partial": volume.partial,
            "blocked_count": volume.blockedCount,
            "blocked": volume.blocked,
            "bytes": NSNumber(value: sliced?.bytes ?? 0),
            "window_seconds": growth.windowSeconds,
            "tree": sliced.map { volumeJSON($0, growth: growth.observations, window: growth.windowSeconds, levels: levels) } ?? NSNull(),
        ]
        if let measuredAt = volume.measuredAt {
            body["measured_at"] = measuredAt
        } else {
            body["measured_at"] = NSNull()
        }
        return jsonReply(body)
    }

    /// The server already cut and stamped this tree. `cutoff` was checked so a bad query still fails.
    /// `depth` of 1 is the node alone. `depth` of 2 adds its children and not their children.
    private static func occupancyReply(
        _ disk: OccupancyView,
        cutoff: Double,
        depth: Int?,
        path: String?,
        hiddenOnly: Bool
    ) -> APIReply {
        _ = cutoff
        let tree: Any
        if let root = disk.tree {
            tree = occupancyJSON(root, levels: depth, path: path, hiddenOnly: hiddenOnly) ?? NSNull()
        } else {
            tree = NSNull()
        }
        var body: [String: Any] = [
            "measure": "directory_bytes",
            "cutoff": DirectoryRanker.problemCutoff,
            "measured": disk.measuredAt != nil,
            "scanning": disk.scanning,
            "partial": disk.partial,
            "blocked_count": disk.blockedCount,
            "blocked": disk.blocked,
            "bytes": NSNumber(value: disk.tree?.bytes ?? 0),
            "window_seconds": disk.windowSeconds,
            "tree": tree,
        ]
        if let measuredAt = disk.measuredAt {
            body["measured_at"] = measuredAt
        } else {
            body["measured_at"] = NSNull()
        }
        return jsonReply(body)
    }

    /// `levels` counts the node itself. Nil walks the whole tree. A path selects that
    /// directory first. `hiddenOnly` returns the children that sit above a heavier row.
    private static func occupancyJSON(
        _ root: OccupancyNode,
        levels: Int?,
        path: String?,
        hiddenOnly: Bool
    ) -> [String: Any]? {
        if hiddenOnly || path != nil {
            guard let located = locateDirectory(path ?? root.path, in: [root], maxAfter: 0) else { return nil }
            if hiddenOnly {
                let hidden = directoryLevel(located.node.children, maxAfter: located.after, hiddenOnly: true)
                var node = located.node
                node.children = hidden.shown
                return occupancyNodeJSON(node, levels: 2)
            }
            if levels == 1 {
                return occupancyNodeJSON(located.node, levels: 1)
            }
            let kept = directoryLevel(located.node.children, maxAfter: located.after, hiddenOnly: false)
            var node = located.node
            node.children = kept.shown
            node = OccupancyNode(
                path: node.path,
                bytes: node.bytes,
                share: node.share,
                bytesPerSec: node.bytesPerSec,
                children: kept.shown
            )
            var json = occupancyNodeJSON(node, levels: 2)
            json["omitted"] = kept.omitted
            json["child_count"] = located.node.children.count
            return json
        }
        return occupancyNodeJSON(root, levels: levels)
    }

    private static func occupancyNodeJSON(_ node: OccupancyNode, levels: Int?) -> [String: Any] {
        let includeChildren = levels == nil || (levels ?? 0) > 1
        let children: [[String: Any]]
        if includeChildren {
            let next = levels.map { $0 - 1 }
            children = node.children.map { occupancyNodeJSON($0, levels: next) }
        } else {
            children = []
        }
        return [
            "path": node.path,
            "bytes": NSNumber(value: node.bytes),
            "share": node.share,
            "bytes_per_sec": node.bytesPerSec,
            "child_count": node.children.count,
            "omitted": 0,
            "children": children,
        ]
    }

    private static func directoryLevel(
        _ nodes: [OccupancyNode],
        maxAfter: UInt64,
        hiddenOnly: Bool
    ) -> (shown: [OccupancyNode], omitted: Int) {
        var maxBelow = maxAfter
        var hidden: [OccupancyNode] = []
        var shown: [OccupancyNode] = []
        for node in nodes.reversed() {
            let below = max(maxBelow, directoryPeak(node.children))
            let shallow = OccupancyNode(
                path: node.path,
                bytes: node.bytes,
                share: node.share,
                bytesPerSec: node.bytesPerSec,
                children: node.children
            )
            if below > node.bytes {
                hidden.append(shallow)
            } else {
                shown.append(shallow)
            }
            maxBelow = max(below, node.bytes)
        }
        if hiddenOnly {
            return (Array(hidden.reversed()), 0)
        }
        return (Array(shown.reversed()), hidden.count)
    }

    private static func locateDirectory(_ path: String, in nodes: [OccupancyNode], maxAfter: UInt64) -> (node: OccupancyNode, after: UInt64)? {
        var maxBelow = maxAfter
        var hit: (node: OccupancyNode, after: UInt64)?
        for node in nodes.reversed() {
            if node.path == path {
                hit = (node, maxBelow)
            }
            if let nested = locateDirectory(path, in: node.children, maxAfter: maxBelow) {
                hit = nested
            }
            maxBelow = max(maxBelow, node.bytes, directoryPeak(node.children))
        }
        return hit
    }

    private static func directoryPeak(_ nodes: [OccupancyNode]) -> UInt64 {
        var best: UInt64 = 0
        for node in nodes {
            best = max(best, node.bytes, directoryPeak(node.children))
        }
        return best
    }

    private static func slicedDirectory(
        _ root: DirectoryProblem,
        depth: Int?,
        path: String?,
        hiddenOnly: Bool
    ) -> DirectoryProblem? {
        if hiddenOnly || path != nil {
            guard let located = DirectoryRanker.children(of: path ?? root.path, in: root, hiddenOnly: hiddenOnly) else {
                return nil
            }
            return DirectoryProblem(
                path: path ?? root.path,
                bytes: root.bytes,
                share: root.share,
                children: located.shown,
                childCount: located.shown.count + located.omitted,
                omitted: located.omitted
            )
        }
        if depth == 1 {
            var copy = root
            copy.childCount = root.children.count
            copy.children = []
            return copy
        }
        return root
    }

    private static func lives(store: Store?, query: [String: String]) -> APIReply {
        guard let store else { return unavailable() }
        let limit: Int
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return bad("bad query") }
            limit = min(value, maxLifeLimit)
        } else {
            limit = defaultLifeLimit
        }
        let page = store.processLives(limit: limit)
        return jsonReply([
            "limit": limit,
            "truncated": page.truncated,
            "lives": page.lives.map(lifeJSON),
        ])
    }

    private static func processRoute(path: String, store: Store?, query: [String: String], now: Double) -> APIReply {
        let prefix = "/v1/processes/"
        guard path.hasPrefix(prefix) else { return missing() }
        let rest = String(path.dropFirst(prefix.count))
        let pieces = rest.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard pieces.count == 1 || (pieces.count == 2 && pieces[1] == "samples") else { return missing() }
        guard let id = ProcessKey.parse(pieces[0])?.bytes else { return bad("bad process id") }
        guard let store else { return unavailable() }
        if pieces.count == 1 {
            let record = store.processRecord(id: id)
            guard record.life != nil || record.current != nil else { return missing() }
            var body: [String: Any] = ["id": ProcessKey(bytes: id).text]
            if let life = record.life {
                body["pid"] = Int(life.pid)
                body["name"] = life.name
                body["started"] = life.started
                body["ended"] = life.ended ?? NSNull()
            }
            if let current = record.current {
                body["present"] = true
                body["cpu"] = current.cpu
                body["gpu"] = current.gpu
                body["net"] = current.net
                body["score"] = current.score
                if body["name"] == nil { body["name"] = current.name }
                if body["pid"] == nil { body["pid"] = Int(current.pid) }
            } else {
                body["present"] = false
            }
            return jsonReply(body)
        }
        guard let window = sampleWindow(query: query, now: now) else { return bad("bad query") }
        let record = store.processRecord(id: id)
        let page = store.processSamples(id: id, from: window.from, to: window.to, limit: window.limit)
        guard record.life != nil || record.current != nil || !page.samples.isEmpty else { return missing() }
        var body = samplePageJSON(page, from: window.from, to: window.to, limit: window.limit, disk: false)
        body["id"] = ProcessKey(bytes: id).text
        return jsonReply(body)
    }

    private struct Window {
        var from: Double
        var to: Double
        var limit: Int
    }

    private static func sampleWindow(query: [String: String], now: Double) -> Window? {
        let to: Double
        if let raw = query["to"] {
            guard let value = Double(raw), value.isFinite else { return nil }
            to = value
        } else {
            to = now
        }
        let from: Double
        if let raw = query["from"] {
            guard let value = Double(raw), value.isFinite else { return nil }
            from = value
        } else {
            from = to - defaultWindow
        }
        guard from < to else { return nil }
        let appliedFrom = to - from > Store.retention ? to - Store.retention : from
        let limit: Int
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return nil }
            limit = min(value, maxSampleLimit)
        } else {
            limit = defaultSampleLimit
        }
        return Window(from: appliedFrom, to: to, limit: limit)
    }

    private static func samplePageJSON(_ page: SamplePage, from: Double, to: Double, limit: Int, disk: Bool) -> [String: Any] {
        var body: [String: Any] = [
            "interval_seconds": TimeScale.interval,
            "from": from,
            "to": to,
            "limit": limit,
            "truncated": page.truncated,
            "samples": page.samples.map { sampleJSON($0, disk: disk) },
        ]
        if page.truncated, let last = page.samples.last {
            body["next_from"] = last.ts
        }
        return body
    }

    private static func sampleJSON(_ sample: SamplePoint, disk: Bool) -> [String: Any] {
        var item: [String: Any] = [
            "ts": sample.ts,
            "cpu": sample.cpu,
            "gpu": sample.gpu,
            "net": sample.net,
        ]
        if disk { item["disk"] = sample.disk }
        return item
    }

    private static func processJSON(_ row: ProcessDemand) -> [String: Any] {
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

    private static func processNodeJSON(_ node: ProcessNode) -> [String: Any] {
        [
            "id": node.id.count == 16 ? ProcessKey(bytes: node.id).text : NSNull(),
            "pid": Int(node.pid),
            "ppid": Int(node.ppid),
            "name": node.name,
            "cpu": node.cpu,
            "gpu": node.gpu,
            "net": node.net,
            "score": node.score,
            "own_cpu": node.ownCPU,
            "own_gpu": node.ownGPU,
            "own_net": node.ownNet,
            "share": node.share,
            "omitted": node.omitted,
            "children": node.children.map(processNodeJSON),
        ]
    }

    private static func lifeJSON(_ life: ProcessLife) -> [String: Any] {
        [
            "id": ProcessKey(bytes: life.id).text,
            "pid": Int(life.pid),
            "name": life.name,
            "started": life.started,
            "ended": life.ended ?? NSNull(),
        ]
    }

    private static func growthBytes(under path: String, observations: [DirectoryObservation]) -> UInt64 {
        observations.reduce(0) { sum, row in
            let inside = path == "/" || row.directory == path || row.directory.hasPrefix(path + "/")
            return inside ? sum + row.bytes : sum
        }
    }

    private static func volumeJSON(
        _ node: DirectoryProblem,
        growth: [DirectoryObservation],
        window: Double,
        levels: Int? = nil
    ) -> [String: Any] {
        let io = growthBytes(under: node.path, observations: growth)
        let includeChildren = levels == nil || (levels ?? 0) > 1
        let next = levels.map { $0 - 1 }
        let children: [[String: Any]] = includeChildren
            ? node.children.map { volumeJSON($0, growth: growth, window: window, levels: next) }
            : []
        return [
            "path": node.path,
            "bytes": NSNumber(value: node.bytes),
            "share": node.share,
            "bytes_per_sec": window > 0 ? Double(io) / window : 0,
            "child_count": node.childCount > 0 ? node.childCount : node.children.count,
            "omitted": node.omitted,
            "children": children,
        ]
    }

    private static func growthJSON(_ node: DirectoryProblem, window: Double) -> [String: Any] {
        [
            "path": node.path,
            "bytes": NSNumber(value: node.bytes),
            "bytes_per_sec": window > 0 ? Double(node.bytes) / window : 0,
            "share": node.share,
            "children": node.children.map { growthJSON($0, window: window) },
        ]
    }

    private static func directoryJSON(_ row: DirectoryDemand) -> [String: Any] {
        [
            "path": row.path,
            "bytes_per_sec": row.bytesPerSec,
            "share": row.share,
            "scattered": row.scattered,
            "hottest_file": row.hottestFile ?? NSNull(),
        ]
    }

    private static func tickJSON(_ tick: Tick) -> [String: Any] {
        [
            "ts": tick.ts,
            "cpu": tick.cpu,
            "gpu": tick.gpu,
            "net": tick.net,
            "disk": tick.disk,
            "net_bytes_per_sec": tick.netBytesPerSec,
            "disk_bytes_per_sec": tick.diskBytesPerSec,
            "link_mbps": tick.linkMbps,
            "interface": tick.interfaceName,
            "disk_device": tick.diskDevice,
            "root": tick.root,
            "processes": tick.processes.map(processJSON),
            "directories": tick.directories.map(directoryJSON),
        ]
    }

    private static func pathOnly(_ target: String) -> String {
        guard let query = target.firstIndex(of: "?") else { return target }
        return String(target[..<query])
    }

    private static func queryItems(_ target: String) -> [String: String]? {
        guard let mark = target.firstIndex(of: "?") else { return [:] }
        let raw = target[target.index(after: mark)...]
        var out: [String: String] = [:]
        if raw.isEmpty { return out }
        for part in raw.split(separator: "&", omittingEmptySubsequences: false) {
            let pair = part.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            let key = String(pair[0])
            guard !key.isEmpty, out[key] == nil else { return nil }
            out[key] = pair.count > 1 ? String(pair[1]) : ""
        }
        return out
    }

    private static func finite(_ value: Double) -> Double {
        value.isFinite ? value : 0
    }

    private static func json(_ value: Any) -> Data {
        let raw = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys])) ?? Data("{}".utf8)
        return raw + Data([0x0A])
    }

    private static func jsonReply(_ value: [String: Any]) -> APIReply {
        APIReply(status: 200, contentType: jsonType, body: json(value))
    }

    private static func bad(_ message: String) -> APIReply {
        APIReply(status: 400, contentType: jsonType, body: json(["error": message]))
    }

    private static func missing() -> APIReply {
        APIReply(status: 404, contentType: jsonType, body: json(["error": "not found"]))
    }

    private static func unavailable() -> APIReply {
        APIReply(status: 503, contentType: jsonType, body: json(["error": "no database"]))
    }

    private static func reason(_ status: Int) -> String {
        switch status {
        case 200: return "OK"
        case 400: return "Bad Request"
        case 404: return "Not Found"
        case 405: return "Method Not Allowed"
        case 503: return "Service Unavailable"
        default: return "Error"
        }
    }
}

/// One loopback HTTP listener. Each connection is answered on its own queue item.
public final class LoadmonServer: @unchecked Sendable {
    public typealias Handler = (_ method: String, _ target: String) -> APIReply
    private let handler: Handler
    private let state = NSLock()
    private var stopFlag = false
    private var listenFD: Int32 = -1
    private var thread: Thread?

    public init(handler: @escaping Handler) {
        self.handler = handler
    }

    public convenience init(
        store: @escaping () -> Store?,
        tree: @escaping () -> [ProcessNode]? = { nil },
        disk: @escaping () -> OccupancyView? = { nil }
    ) {
        self.init { method, target in
            LoadmonAPI.reply(
                method: method,
                target: target,
                store: store(),
                tree: tree(),
                disk: target.contains("/directories") ? disk() : nil,
                now: Date().timeIntervalSince1970
            )
        }
    }

    deinit { stop() }

    /// Binds `host` and returns the port the kernel chose. `host` must be the loopback address.
    public func start(host: String = LoadmonAPI.defaultHost, port: UInt16 = LoadmonAPI.defaultPort) throws -> UInt16 {
        guard host == LoadmonAPI.defaultHost else { throw ServeError.refusedHost(host) }
        state.lock()
        if listenFD >= 0 {
            state.unlock()
            throw ServeError.alreadyStarted
        }
        state.unlock()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw ServeError.socket(String(cString: strerror(errno))) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(LoadmonAPI.defaultHost)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bound == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw ServeError.socket(message)
        }
        guard listen(fd, 16) == 0 else {
            let message = String(cString: strerror(errno))
            close(fd)
            throw ServeError.socket(message)
        }
        var actual = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &actual) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &length)
            }
        }
        guard named == 0, actual.sin_addr.s_addr == inet_addr(LoadmonAPI.defaultHost) else {
            close(fd)
            throw ServeError.socket("bound address is not loopback")
        }
        let chosen = UInt16(bigEndian: actual.sin_port)
        state.lock()
        stopFlag = false
        listenFD = fd
        state.unlock()
        let thread = Thread { [weak self] in self?.serve(fd) }
        thread.name = "loadmon-api"
        thread.start()
        self.thread = thread
        return chosen
    }

    public func stop() {
        state.lock()
        stopFlag = true
        let fd = listenFD
        listenFD = -1
        state.unlock()
        if fd >= 0 {
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
        let deadline = Date().addingTimeInterval(2)
        while let thread, thread.isExecuting, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.01)
        }
        thread = nil
    }

    private func stopped() -> Bool {
        state.lock()
        defer { state.unlock() }
        return stopFlag
    }

    private func serve(_ fd: Int32) {
        while !stopped() {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let client = withUnsafeMutablePointer(to: &clientAddr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    accept(fd, $0, &clientLen)
                }
            }
            if client < 0 {
                if stopped() || errno == EBADF || errno == EINVAL { break }
                continue
            }
            var one: Int32 = 1
            setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
            var timeout = timeval(tv_sec: 2, tv_usec: 0)
            setsockopt(client, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(client, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            if clientAddr.sin_addr.s_addr == inet_addr(LoadmonAPI.defaultHost) {
                // One slow route must not hold the next one. The process list is a memory read.
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    self?.answer(client)
                    close(client)
                }
            } else {
                close(client)
            }
        }
    }

    private func answer(_ fd: Int32) {
        let reply: APIReply
        if let request = readRequest(fd) {
            reply = handler(request.method, request.target)
        } else {
            reply = APIReply(status: 400, contentType: "application/json; charset=utf-8", body: Data("{\"error\":\"bad request\"}\n".utf8))
        }
        let bytes = LoadmonAPI.bytes(reply)
        bytes.withUnsafeBytes { raw in
            guard let base = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            var sent = 0
            while sent < bytes.count {
                let n = write(fd, base + sent, bytes.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }

    private func readRequest(_ fd: Int32) -> (method: String, target: String)? {
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        let marker = Data("\r\n\r\n".utf8)
        while buffer.count < 8192 {
            let n = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, raw.count)
            }
            if n <= 0 { break }
            buffer.append(contentsOf: chunk.prefix(n))
            if buffer.range(of: marker) != nil { break }
        }
        guard let headerEnd = buffer.range(of: marker) else { return nil }
        let header = buffer.subdata(in: 0..<headerEnd.lowerBound)
        guard let text = String(data: header, encoding: .utf8),
              let line = text.split(separator: "\r\n", omittingEmptySubsequences: false).first
        else { return nil }
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return nil }
        return (String(parts[0]), String(parts[1]))
    }
}
