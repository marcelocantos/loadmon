// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

public struct APIReply: Equatable, Sendable {
    public var status: Int
    public var contentType: String
    public var body: Data
    /// CPU time the handling thread spent on this reply, sent as `X-Loadmon-CPU-Ms` (🎯T5).
    public var cpuMs: Double?
    /// `Allow` on a 405. Nil means GET, which is what every route but the test alert accepts.
    public var allow: String?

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

/// Request parsing, JSON replies, and the process-tree and directory renderers the daemon shares.
public enum LoadmonAPI {
    public static let defaultHost = "127.0.0.1"
    public static let defaultPort: UInt16 = 18746
    public static let defaultWindow: Double = 3600
    public static let defaultSampleLimit = 720
    public static let maxSampleLimit = 4096
    public static let defaultLifeLimit = 100
    public static let maxLifeLimit = 1000

    /// The routes this module renders. Everything else belongs to the daemon.
    /// Without a disk tree, `/v1/directories/growth` and `/v1/directories` answer an
    /// empty window; with one, the daemon answers them from the tree.
    public static func reply(
        method: String,
        target: String,
        tree: [ProcessNode]? = nil,
        disk: OccupancyView? = nil,
        now: Double
    ) -> APIReply {
        _ = now
        guard method == "GET" else { return notAllowed() }
        guard let parsed = parseTarget(target) else { return bad("bad request") }
        let query = parsed.query
        switch parsed.path {
        case "/v1/processes/tree":
            return processTree(tree: tree, query: query)
        case "/v1/directories":
            return jsonReply(["directories": []])
        case "/v1/directories/growth":
            return directoryGrowth(query: query)
        case "/v1/directories/problems":
            return directoryProblems(disk: disk, query: query)
        default:
            return missing()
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

    /// A 405 that names the method the route does accept.
    public static func methodNotAllowed(allow: String, message: String) -> APIReply {
        var reply = APIReply(status: 405, contentType: jsonType, body: json(["error": message]))
        reply.allow = allow
        return reply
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
        if reply.status == 405 { head += "Allow: \(reply.allow ?? "GET")\r\n" }
        if let cpu = reply.cpuMs { head += String(format: "X-Loadmon-CPU-Ms: %.3f\r\n", cpu) }
        head += "\r\n"
        var data = Data(head.utf8)
        data.append(reply.body)
        return data
    }

    private static let jsonType = "application/json; charset=utf-8"
    private static let textType = "text/plain; charset=utf-8"
    /// `:` and `@` appear in workload keys, which are one path segment each.
    private static let allowedTarget = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._/?=&%:@")

    /// Cumulative load. Children stay, largest first, until they cover the cutoff of that level.
    /// A live sweep tree is already aggregated. The store path is only the fallback.
    private static func processTree(tree: [ProcessNode]?, query: [String: String]) -> APIReply {
        guard let cutoff = cutoff(from: query) else { return bad("bad query") }
        guard let depth = queryBound(query, "depth", min: 1, max: 8) else { return bad("bad query") }
        guard let limit = queryBound(query, "limit", min: 1, max: 80) else { return bad("bad query") }
        guard let pid = queryPid(query) else { return bad("bad query") }
        guard let hidden = queryFlag(query, "hidden") else { return bad("bad query") }
        let hiddenOnly = hidden == true
        guard let tree else { return unavailable() }
        let forest = cutoff >= 1 ? tree : ProcessRanker.clip(tree, cutoff: cutoff)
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

    /// Recent file I/O. Empty until the disk tree records growth again (phase 8).
    /// The shape is what Sentinel reads: `window_seconds` 0 means no recent window.
    private static func directoryGrowth(query: [String: String]) -> APIReply {
        guard let cutoff = cutoff(from: query) else { return bad("bad query") }
        return jsonReply([
            "measure": "directory_io_bytes",
            "window_seconds": 0,
            "cutoff": cutoff,
            "bytes": 0,
            "bytes_per_sec": 0,
            "tree": ["path": "/", "bytes": 0, "bytes_per_sec": 0, "share": 1, "children": []] as [String: Any],
        ])
    }

    /// Net growth by directory over the window the disk tree covers (section 16.4), in the
    /// shape Sentinel reads. Rows below the root collapse as in `/v1/directories/problems`.
    public static func growthReply(windowSeconds: Double, tree: OccupancyNode, query: [String: String]) -> APIReply {
        guard let cutoff = cutoff(from: query) else { return bad("bad query") }
        var rows = tree
        rows.children = tree.children.map(collapseChain)
        func node(_ item: OccupancyNode) -> [String: Any] {
            [
                "path": item.path,
                "bytes": NSNumber(value: item.bytes),
                "bytes_per_sec": item.bytesPerSec,
                "share": item.share,
                "child_count": item.childCount ?? item.children.count,
                "children": item.children.map(node),
            ]
        }
        return jsonReply([
            "measure": "directory_io_bytes",
            "window_seconds": windowSeconds,
            "cutoff": cutoff,
            "bytes": NSNumber(value: tree.bytes),
            "bytes_per_sec": tree.bytesPerSec,
            "tree": node(rows),
        ])
    }

    /// The `cutoff` a growth query asks for, or nil when it is malformed.
    public static func growthCutoff(_ query: [String: String]) -> Double? { cutoff(from: query) }

    /// Directories whose stored bytes cover the cutoff at each level.
    /// `bytes_per_sec` on a node is recent I/O under that directory, stamped by the sweep.
    private static func directoryProblems(disk: OccupancyView?, query: [String: String]) -> APIReply {
        guard let cutoff = cutoff(from: query) else { return bad("bad query") }
        guard let depth = queryBound(query, "depth", min: 1, max: 8) else { return bad("bad query") }
        guard let hidden = queryFlag(query, "hidden") else { return bad("bad query") }
        let hiddenOnly = hidden == true
        let wanted = query["path"]?.removingPercentEncoding
        if query["path"] != nil && wanted == nil { return bad("bad query") }
        let view = disk ?? OccupancyView(scanning: false, measuredAt: nil, partial: false, blockedCount: 0,
                                         blocked: [], windowSeconds: 0, tree: nil)
        return occupancyReply(view, cutoff: cutoff, depth: depth, path: wanted, hiddenOnly: hiddenOnly)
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
        if let updatedAt = disk.updatedAt { body["updated_at"] = updatedAt }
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
            json["child_count"] = located.node.childCount ?? located.node.children.count
            return json
        }
        var rows = root
        rows.children = root.children.map(collapseChain)
        return occupancyNodeJSON(rows, levels: levels)
    }

    /// Section 16.6: while a row has a child holding at least `chainShare` of its bytes, the row
    /// shown is that child, with its real path and its own bytes. The share scales with it, so it
    /// stays the row's fraction of its parent's level. Applied to every row below the root. Only
    /// a lone kept child replaces its parent: with the default cutoff a child that large is
    /// always the only one kept, and a larger cutoff that keeps its siblings must show them.
    public static func collapseChain(_ node: OccupancyNode) -> OccupancyNode {
        var current = node
        while current.bytes > 0, current.children.count == 1, let top = current.children.first,
              Double(top.bytes) >= DirectoryRanker.chainShare * Double(current.bytes) {
            let share = current.share * Double(top.bytes) / Double(current.bytes)
            current = top
            current.share = share
        }
        current.children = current.children.map(collapseChain)
        return current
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
            "child_count": node.childCount ?? node.children.count,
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
                children: node.children,
                childCount: node.childCount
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
        APIReply(status: 503, contentType: jsonType, body: json(["error": "not ready"]))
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

/// One HTTP request as the server read it. Header names are lowercased.
public struct HTTPRequest: Sendable {
    public var method: String
    public var target: String
    public var headers: [String: String]
    public var body: Data

    public init(method: String, target: String, headers: [String: String] = [:], body: Data = Data()) {
        self.method = method
        self.target = target
        self.headers = headers
        self.body = body
    }
}

/// One loopback HTTP listener. Each connection is answered on its own queue item.
/// Request safety (section 13.1 of docs/design.md) is enforced here, before the handler runs:
/// the Host header must name this listener, and a POST must carry JSON, `X-Loadmon: 1`,
/// no `Origin`, and at most 4 KiB of body.
public final class LoadmonServer: @unchecked Sendable {
    public typealias Handler = (_ request: HTTPRequest) -> APIReply
    public static let bodyLimit = 4096
    public static let headerLimit = 8192
    private let handler: Handler
    private let state = NSLock()
    private var stopFlag = false
    private var listenFD: Int32 = -1
    private var boundPort: UInt16 = 0
    private var thread: Thread?

    public init(request handler: @escaping Handler) {
        self.handler = handler
    }

    /// A GET-only handler that sees only the method and target.
    public convenience init(handler: @escaping (_ method: String, _ target: String) -> APIReply) {
        self.init(request: { handler($0.method, $0.target) })
    }

    /// Why a request is refused before it reaches the handler, or nil.
    public static func refusal(_ request: HTTPRequest, port: UInt16) -> APIReply? {
        let host = request.headers["host"] ?? ""
        guard host == "127.0.0.1:\(port)" || host == "localhost:\(port)" else {
            return refuse(403, "bad host")
        }
        guard request.method == "POST" else { return nil }
        guard request.headers["origin"] == nil else { return refuse(403, "cross-origin request") }
        guard request.headers["x-loadmon"] == "1" else { return refuse(403, "missing X-Loadmon: 1") }
        let type = request.headers["content-type"]?.split(separator: ";").first.map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        guard type == "application/json" else { return refuse(415, "content type must be application/json") }
        return nil
    }

    private static func refuse(_ status: Int, _ message: String) -> APIReply {
        let body = (try? JSONSerialization.data(withJSONObject: ["error": message], options: [.sortedKeys])) ?? Data()
        return APIReply(status: status, contentType: "application/json; charset=utf-8", body: body + Data("\n".utf8))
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
        boundPort = chosen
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
        var reply: APIReply
        switch readRequest(fd) {
        case let .success(request):
            state.lock()
            let port = boundPort
            state.unlock()
            // This thread's CPU clock, not the wall clock: on a saturated machine the wall clock
            // mostly measures the wait to be scheduled, which is not this code's cost.
            let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            reply = LoadmonServer.refusal(request, port: port) ?? handler(request)
            reply.cpuMs = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start) / 1e6
        case let .failure(refused):
            reply = refused.reply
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

    struct Refused: Error {
        var reply: APIReply
    }

    private func readRequest(_ fd: Int32) -> Result<HTTPRequest, Refused> {
        let badRequest = Refused(reply: LoadmonServer.refuse(400, "bad request"))
        var buffer = Data()
        var chunk = [UInt8](repeating: 0, count: 1024)
        let marker = Data("\r\n\r\n".utf8)
        func fill() -> Bool {
            let n = chunk.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return read(fd, base, raw.count)
            }
            if n <= 0 { return false }
            buffer.append(contentsOf: chunk.prefix(n))
            return true
        }
        while buffer.count < LoadmonServer.headerLimit, buffer.range(of: marker) == nil {
            if !fill() { break }
        }
        guard let headerEnd = buffer.range(of: marker),
              let text = String(data: buffer.subdata(in: 0..<headerEnd.lowerBound), encoding: .utf8)
        else { return .failure(badRequest) }
        let lines = text.split(separator: "\r\n", omittingEmptySubsequences: false)
        guard let line = lines.first else { return .failure(badRequest) }
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 2 else { return .failure(badRequest) }
        var headers: [String: String] = [:]
        for header in lines.dropFirst() {
            guard let colon = header.firstIndex(of: ":") else { return .failure(badRequest) }
            let name = header[..<colon].trimmingCharacters(in: .whitespaces).lowercased()
            let value = header[header.index(after: colon)...].trimmingCharacters(in: .whitespaces)
            // A repeated Host or Content-Length is ambiguous; refuse it.
            if headers[name] != nil, name == "host" || name == "content-length" { return .failure(badRequest) }
            headers[name] = value
        }
        if headers["transfer-encoding"] != nil {
            return .failure(Refused(reply: LoadmonServer.refuse(411, "chunked bodies are not accepted")))
        }
        var length = 0
        if let raw = headers["content-length"] {
            guard let value = Int(raw), value >= 0 else { return .failure(badRequest) }
            length = value
        }
        guard length <= LoadmonServer.bodyLimit else {
            return .failure(Refused(reply: LoadmonServer.refuse(413, "body over 4 KiB")))
        }
        var body = buffer.subdata(in: headerEnd.upperBound..<buffer.count)
        while body.count < length {
            let before = buffer.count
            if !fill() { break }
            body.append(buffer.subdata(in: before..<buffer.count))
        }
        guard body.count >= length else { return .failure(badRequest) }
        return .success(HTTPRequest(method: String(parts[0]), target: String(parts[1]), headers: headers,
                                    body: body.prefix(length)))
    }
}
