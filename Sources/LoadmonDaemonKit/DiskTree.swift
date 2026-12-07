// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// The disk-use tree of section 16.2: one node per directory that holds bytes, below one
/// census root, in the data-volume form of its paths. A small subtree is one folded leaf.
/// Not thread-safe: `DiskTreeKeeper` owns it behind a lock.
public struct DiskTree: Sendable {
    public typealias Node = Int32
    public static let none: Node = -1
    public static let rootNode: Node = 0
    /// A subtree with less than this many bytes and at most `foldEntries` entries is stored as
    /// one leaf, re-walked whole when touched (section 16.2).
    public static let foldBytes: UInt64 = 16 << 20
    public static let foldEntries: UInt32 = 2_000
    /// A node with more children than this keeps a name index, so a lookup does not scan them.
    static let indexAt: UInt32 = 32

    public let root: String
    private(set) var name: [String] = []
    private(set) var parent: [Node] = []
    private var firstChild: [Node] = []
    private var nextSibling: [Node] = []
    /// Bytes of files directly in the directory. For a folded leaf, every byte below it.
    private(set) var own: [UInt64] = []
    private(set) var subtree: [UInt64] = []
    /// Files directly in the directory. For a folded leaf, every entry below it.
    private(set) var files: [UInt32] = []
    private(set) var folded: [Bool] = []
    private var childCount: [UInt32] = []
    private var index: [Node: [String: Node]] = [:]
    private var free: [Node] = []
    public private(set) var nodeCount = 0

    public init(root: String) {
        self.root = root
        _ = allocate(name: root, parent: DiskTree.none)
    }

    public var totalBytes: UInt64 { subtree[Int(DiskTree.rootNode)] }

    /// Room for `count` nodes in every column, so loading a saved tree does not leave each
    /// column up to twice the size it needs (the tree's memory budget is 150 MiB).
    private mutating func reserve(_ count: Int) {
        name.reserveCapacity(count)
        parent.reserveCapacity(count)
        firstChild.reserveCapacity(count)
        nextSibling.reserveCapacity(count)
        own.reserveCapacity(count)
        subtree.reserveCapacity(count)
        files.reserveCapacity(count)
        folded.reserveCapacity(count)
        childCount.reserveCapacity(count)
    }

    public func bytes(_ node: Node) -> UInt64 { subtree[Int(node)] }
    public func ownBytes(_ node: Node) -> UInt64 { own[Int(node)] }
    public func isFolded(_ node: Node) -> Bool { folded[Int(node)] }
    public func parentOf(_ node: Node) -> Node { parent[Int(node)] }

    // MARK: Structure

    private mutating func allocate(name label: String, parent up: Node) -> Node {
        let id: Node
        if let reused = free.popLast() {
            id = reused
            let i = Int(id)
            name[i] = label
            parent[i] = up
            firstChild[i] = DiskTree.none
            nextSibling[i] = DiskTree.none
            own[i] = 0
            subtree[i] = 0
            files[i] = 0
            folded[i] = false
            childCount[i] = 0
        } else {
            id = Node(name.count)
            name.append(label)
            parent.append(up)
            firstChild.append(DiskTree.none)
            nextSibling.append(DiskTree.none)
            own.append(0)
            subtree.append(0)
            files.append(0)
            folded.append(false)
            childCount.append(0)
        }
        nodeCount += 1
        if up != DiskTree.none {
            let p = Int(up)
            nextSibling[Int(id)] = firstChild[p]
            firstChild[p] = id
            childCount[p] += 1
            if index[up] != nil {
                index[up]?[label] = id
            } else if childCount[p] > DiskTree.indexAt {
                var names: [String: Node] = [:]
                for child in children(up) { names[name[Int(child)]] = child }
                index[up] = names
            }
        }
        return id
    }

    public func children(_ node: Node) -> [Node] {
        var out: [Node] = []
        var child = firstChild[Int(node)]
        while child != DiskTree.none {
            out.append(child)
            child = nextSibling[Int(child)]
        }
        return out
    }

    public func child(_ node: Node, named label: String) -> Node? {
        if let names = index[node] { return names[label] }
        var child = firstChild[Int(node)]
        while child != DiskTree.none {
            if name[Int(child)] == label { return child }
            child = nextSibling[Int(child)]
        }
        return nil
    }

    /// Components of `path` below the root, or nil when the path is not at or under it.
    public func components(_ path: String) -> [Substring]? {
        if path == root { return [] }
        let prefix = root == "/" ? "/" : root + "/"
        guard path.hasPrefix(prefix) else { return nil }
        return path.dropFirst(prefix.count).split(separator: "/")
    }

    /// The deepest node on `path`, and the components below it that have no node. The walk
    /// stops at a folded leaf, so a path inside one returns the leaf.
    public func locate(_ path: String) -> (node: Node, missing: [Substring])? {
        guard let parts = components(path) else { return nil }
        var node = DiskTree.rootNode
        for (depth, part) in parts.enumerated() {
            if folded[Int(node)] { return (node, Array(parts[depth...])) }
            guard let next = child(node, named: String(part)) else { return (node, Array(parts[depth...])) }
            node = next
        }
        return (node, [])
    }

    /// The node at exactly `path`, if it has one.
    public func node(at path: String) -> Node? {
        guard let found = locate(path), found.missing.isEmpty else { return nil }
        return found.node
    }

    public func path(of node: Node) -> String {
        var parts: [String] = []
        var current = node
        while current != DiskTree.rootNode, current != DiskTree.none {
            parts.append(name[Int(current)])
            current = parent[Int(current)]
        }
        guard !parts.isEmpty else { return root }
        return (root == "/" ? "" : root) + "/" + parts.reversed().joined(separator: "/")
    }

    private mutating func propagate(from node: Node, delta: Int64) {
        guard delta != 0 else { return }
        var current = node
        while current != DiskTree.none {
            let i = Int(current)
            subtree[i] = delta >= 0 ? subtree[i] &+ UInt64(delta) : subtree[i] - min(subtree[i], UInt64(-delta))
            current = parent[i]
        }
    }

    /// Sets a directory's own bytes and files and carries the change to its ancestors.
    @discardableResult
    public mutating func setOwn(_ node: Node, bytes: UInt64, files count: UInt32) -> Int64 {
        let i = Int(node)
        let delta = Int64(bitPattern: bytes) - Int64(bitPattern: own[i])
        own[i] = bytes
        files[i] = count
        propagate(from: node, delta: delta)
        return delta
    }

    /// Adds the missing directories `parts` below `node`, each empty, and returns the last.
    public mutating func ensure(_ node: Node, _ parts: [Substring]) -> Node {
        var current = node
        for part in parts {
            current = child(current, named: String(part)) ?? allocate(name: String(part), parent: current)
        }
        return current
    }

    /// Each directory at and below `node` with the bytes it holds itself (a folded leaf: all of
    /// its bytes), so a removal can be charged where the bytes were.
    public func ownBytes(below node: Node) -> [(path: String, bytes: UInt64)] {
        var out: [(path: String, bytes: UInt64)] = []
        var stack: [(Node, String)] = [(node, path(of: node))]
        while let (current, at) = stack.popLast() {
            if own[Int(current)] > 0 { out.append((at, own[Int(current)])) }
            for child in children(current) { stack.append((child, at + "/" + name[Int(child)])) }
        }
        return out
    }

    /// Removes a node and everything below it, and returns the change (zero or negative).
    @discardableResult
    public mutating func remove(_ node: Node) -> Int64 {
        guard node != DiskTree.rootNode else { return 0 }
        let delta = -Int64(bitPattern: subtree[Int(node)])
        let up = parent[Int(node)]
        propagate(from: up, delta: delta)
        unlink(node, from: up)
        release(node)
        return delta
    }

    private mutating func unlink(_ node: Node, from up: Node) {
        let p = Int(up)
        if firstChild[p] == node {
            firstChild[p] = nextSibling[Int(node)]
        } else {
            var child = firstChild[p]
            while child != DiskTree.none {
                if nextSibling[Int(child)] == node {
                    nextSibling[Int(child)] = nextSibling[Int(node)]
                    break
                }
                child = nextSibling[Int(child)]
            }
        }
        childCount[p] -= 1
        index[up]?.removeValue(forKey: name[Int(node)])
    }

    /// Frees a detached node and its descendants.
    private mutating func release(_ node: Node) {
        var stack = [node]
        while let current = stack.popLast() {
            stack.append(contentsOf: children(current))
            index.removeValue(forKey: current)
            let i = Int(current)
            name[i] = ""
            parent[i] = DiskTree.none
            firstChild[i] = DiskTree.none
            nextSibling[i] = DiskTree.none
            free.append(current)
            nodeCount -= 1
        }
    }

    /// Replaces everything at and below `node` with a fresh walk of its directory and returns
    /// the change. Observations outside the node's path are ignored. The node folds when the
    /// walk is small enough, and its children fold by the same rule.
    @discardableResult
    public mutating func replace(_ node: Node, with observations: [DirectoryObservation]) -> Int64 {
        let base = path(of: node)
        let before = subtree[Int(node)]
        for child in children(node) {
            unlink(child, from: node)
            release(child)
        }
        index.removeValue(forKey: node)
        let i = Int(node)
        own[i] = 0
        files[i] = 0
        folded[i] = false
        // A scratch tree rooted at the node's path does the folding; it is grafted in below.
        let walked = DiskTree.build(root: base, observations: observations)
        own[i] = walked.own[0]
        files[i] = walked.files[0]
        if node != DiskTree.rootNode, walked.qualifiesAsLeaf(DiskTree.rootNode, entries: walked.entryTotal(DiskTree.rootNode)) {
            own[i] = walked.subtree[0]
            files[i] = walked.entryTotal(DiskTree.rootNode)
            folded[i] = true
        } else {
            graft(walked, from: DiskTree.rootNode, onto: node)
        }
        subtree[i] = folded[i] ? own[i] : walked.subtree[0]
        let delta = Int64(bitPattern: subtree[i]) - Int64(bitPattern: before)
        propagate(from: parent[i], delta: delta)
        return delta
    }

    /// Copies `source`'s children of `from` (already folded) below `onto`.
    private mutating func graft(_ source: DiskTree, from: Node, onto: Node) {
        var stack: [(Node, Node)] = [(from, onto)]
        while let (src, dst) = stack.popLast() {
            for child in source.children(src) {
                let c = Int(child)
                let made = allocate(name: source.name[c], parent: dst)
                let m = Int(made)
                own[m] = source.own[c]
                subtree[m] = source.subtree[c]
                files[m] = source.files[c]
                folded[m] = source.folded[c]
                stack.append((child, made))
            }
        }
    }

    /// Entries below and including a node: its files and directories.
    func entryTotal(_ node: Node) -> UInt32 {
        if folded[Int(node)] { return files[Int(node)] }
        var total: UInt32 = 0
        var stack = [node]
        while let current = stack.popLast() {
            let c = Int(current)
            total = total &+ (folded[c] ? files[c] : files[c] &+ 1)
            if !folded[c] { stack.append(contentsOf: children(current)) }
        }
        return total
    }

    func qualifiesAsLeaf(_ node: Node, entries: UInt32) -> Bool {
        subtree[Int(node)] < DiskTree.foldBytes && entries <= DiskTree.foldEntries
    }

    // MARK: Building

    /// A tree from a census walk of `root`, folded. Observations outside the root are ignored.
    public static func build(root: String, observations: [DirectoryObservation]) -> DiskTree {
        // Unfolded first. Every node is created after its parent, so a reverse pass sums subtrees.
        var raw = DiskTree(root: root)
        for observation in observations {
            guard let parts = raw.components(observation.directory) else { continue }
            let node = raw.ensure(DiskTree.rootNode, parts)
            let i = Int(node)
            raw.own[i] &+= observation.bytes
            raw.files[i] &+= observation.files ?? 0
        }
        var entries = [UInt32](repeating: 0, count: raw.name.count)
        for i in 0..<raw.name.count {
            raw.subtree[i] = raw.own[i]
            entries[i] = raw.files[i] &+ 1
        }
        for i in stride(from: raw.name.count - 1, to: 0, by: -1) {
            let up = Int(raw.parent[i])
            raw.subtree[up] &+= raw.subtree[i]
            entries[up] &+= entries[i]
        }
        // Then copied top-down, stopping at each subtree small enough to fold.
        // Count what survives folding first, so the columns are allocated once at their size.
        var expands = [Bool](repeating: false, count: raw.name.count)
        expands[0] = true
        var kept = 1
        for i in 1..<max(1, raw.name.count) where expands[Int(raw.parent[i])] {
            kept += 1
            expands[i] = !(raw.subtree[i] < foldBytes && entries[i] <= foldEntries)
        }
        var out = DiskTree(root: root)
        out.reserve(kept)
        out.own[0] = raw.own[0]
        out.files[0] = raw.files[0]
        out.subtree[0] = raw.subtree[0]
        var queue: [(Node, Node)] = [(DiskTree.rootNode, DiskTree.rootNode)]
        var head = 0
        while head < queue.count {
            let (src, dst) = queue[head]
            head += 1
            for child in raw.children(src) {
                let c = Int(child)
                let made = out.allocate(name: raw.name[c], parent: dst)
                let m = Int(made)
                out.subtree[m] = raw.subtree[c]
                if raw.subtree[c] < foldBytes && entries[c] <= foldEntries {
                    out.own[m] = raw.subtree[c]
                    out.files[m] = entries[c]
                    out.folded[m] = true
                } else {
                    out.own[m] = raw.own[c]
                    out.files[m] = raw.files[c]
                    queue.append((child, made))
                }
            }
        }
        return out
    }

    // MARK: Views

    /// The cumulative-share cut of section 16.6 as the problems route draws it: at each level
    /// children are kept, largest first, until they cover `cutoff` of that level's bytes.
    /// The tree starts at "/", so the census root's ancestors appear as single-child rows.
    public func problems(cutoff: Double, from start: Node = DiskTree.rootNode) -> OccupancyNode {
        let startPath = path(of: start)
        var top = prune(start, path: startPath, cutoff: cutoff, share: 1)
        guard start == DiskTree.rootNode, root != "/" else { return top }
        var ancestor = (root as NSString).deletingLastPathComponent
        while true {
            top = OccupancyNode(path: ancestor, bytes: top.bytes, share: 1, bytesPerSec: 0, children: [top], childCount: 1)
            if ancestor == "/" { break }
            ancestor = (ancestor as NSString).deletingLastPathComponent
        }
        return top
    }

    private func prune(_ node: Node, path: String, cutoff: Double, share: Double) -> OccupancyNode {
        let kids = children(node)
            .filter { subtree[Int($0)] > 0 }
            .sorted { lhs, rhs in
                let l = subtree[Int(lhs)]
                let r = subtree[Int(rhs)]
                return l == r ? name[Int(lhs)] < name[Int(rhs)] : l > r
            }
        let level = kids.reduce(UInt64(0)) { $0 &+ subtree[Int($1)] }
        var chosen: [Node] = []
        var covered: UInt64 = 0
        for kid in kids {
            chosen.append(kid)
            covered &+= subtree[Int(kid)]
            if level == 0 || Double(covered) >= cutoff * Double(level) { break }
        }
        let prefix = path == "/" ? "/" : path + "/"
        let shown = chosen.map { kid in
            prune(kid, path: prefix + name[Int(kid)], cutoff: cutoff,
                  share: level > 0 ? Double(subtree[Int(kid)]) / Double(level) : 0)
        }
        return OccupancyNode(path: path, bytes: subtree[Int(node)], share: share, bytesPerSec: 0, children: shown,
                             childCount: kids.count)
    }

    /// The largest directories within `depth` levels below each base, by size alone (🎯T7.4).
    public func largest(bases: [String], depth maxDepth: Int, limit: Int) -> [String: [DirectoryLargest]] {
        var out: [String: [DirectoryLargest]] = [:]
        for base in bases {
            guard let start = node(at: base) else { continue }
            var rows: [DirectoryLargest] = []
            var stack: [(path: String, node: Node, depth: Int)] = [(base, start, 0)]
            while let (current, node, depth) = stack.popLast() {
                if depth > 0 { rows.append(DirectoryLargest(path: current, bytes: subtree[Int(node)], depth: depth)) }
                guard depth < maxDepth else { continue }
                for child in children(node) where subtree[Int(child)] > 0 {
                    stack.append(((current == "/" ? "" : current) + "/" + name[Int(child)], child, depth + 1))
                }
            }
            out[base] = Array(rows.sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }.prefix(limit))
        }
        return out
    }

    /// Every node with its path and bytes, for a caller that ranks them (the daily trend).
    public func forEach(_ body: (Node, UInt64) -> Void) {
        var stack = [DiskTree.rootNode]
        while let node = stack.popLast() {
            body(node, subtree[Int(node)])
            stack.append(contentsOf: children(node))
        }
    }

    // MARK: Persistence

    enum CodingError: Error, Equatable {
        case truncated
        case badVersion(UInt32)
        case badParent
        case compression
    }

    static let formatVersion: UInt32 = 1

    /// A compact, zlib-compressed encoding: nodes in breadth-first order, each with its parent's
    /// position, so decoding rebuilds the links and sums the subtrees again.
    public func encoded() throws -> Data {
        var data = Data()
        func put<T: FixedWidthInteger>(_ value: T) {
            withUnsafeBytes(of: value.littleEndian) { data.append(contentsOf: $0) }
        }
        func putString(_ text: String) {
            let bytes = Array(text.utf8)
            put(UInt32(bytes.count))
            data.append(contentsOf: bytes)
        }
        put(DiskTree.formatVersion)
        putString(root)
        var order: [Node] = [DiskTree.rootNode]
        var position: [Node: UInt32] = [DiskTree.rootNode: 0]
        var head = 0
        while head < order.count {
            let node = order[head]
            head += 1
            for child in children(node).reversed() {
                position[child] = UInt32(order.count)
                order.append(child)
            }
        }
        put(UInt32(order.count))
        for node in order {
            let i = Int(node)
            put(node == DiskTree.rootNode ? UInt32.max : position[parent[i]] ?? UInt32.max)
            put(own[i])
            put(files[i])
            put(UInt8(folded[i] ? 1 : 0))
            putString(node == DiskTree.rootNode ? "" : name[i])
        }
        guard let compressed = try? (data as NSData).compressed(using: .zlib) as Data else { throw CodingError.compression }
        return compressed
    }

    public static func decoded(_ compressed: Data) throws -> DiskTree {
        guard let data = try? (compressed as NSData).decompressed(using: .zlib) as Data else { throw CodingError.compression }
        var offset = 0
        func get<T: FixedWidthInteger>(_: T.Type) throws -> T {
            let size = MemoryLayout<T>.size
            guard offset + size <= data.count else { throw CodingError.truncated }
            var value: T = 0
            withUnsafeMutableBytes(of: &value) { target in
                data.copyBytes(to: target.bindMemory(to: UInt8.self), from: (data.startIndex + offset)..<(data.startIndex + offset + size))
            }
            offset += size
            return T(littleEndian: value)
        }
        func getString() throws -> String {
            let count = Int(try get(UInt32.self))
            guard count >= 0, offset + count <= data.count else { throw CodingError.truncated }
            let text = String(decoding: data[(data.startIndex + offset)..<(data.startIndex + offset + count)], as: UTF8.self)
            offset += count
            return text
        }
        let version = try get(UInt32.self)
        guard version == formatVersion else { throw CodingError.badVersion(version) }
        let root = try getString()
        let count = Int(try get(UInt32.self))
        var tree = DiskTree(root: root)
        tree.reserve(count)
        for position in 0..<count {
            let up = try get(UInt32.self)
            let bytes = try get(UInt64.self)
            let fileCount = try get(UInt32.self)
            let isFolded = try get(UInt8.self) != 0
            let label = try getString()
            let node: Node
            if position == 0 {
                guard up == UInt32.max else { throw CodingError.badParent }
                node = DiskTree.rootNode
            } else {
                // Breadth-first order: a parent always comes before its children.
                guard up != UInt32.max, Int(up) < position else { throw CodingError.badParent }
                node = tree.allocate(name: label, parent: Node(up))
            }
            let i = Int(node)
            tree.own[i] = bytes
            tree.files[i] = fileCount
            tree.folded[i] = isFolded
        }
        for i in 0..<tree.name.count { tree.subtree[i] = tree.own[i] }
        for i in stride(from: tree.name.count - 1, to: 0, by: -1) {
            tree.subtree[Int(tree.parent[i])] &+= tree.subtree[i]
        }
        return tree
    }
}
