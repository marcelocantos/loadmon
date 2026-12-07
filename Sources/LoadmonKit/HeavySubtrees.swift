// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One process that was alive in the window. `own` is that process alone:
/// CPU-seconds include reaped children, memory is the highest footprint,
/// writes are bytes. Section 15 of docs/design.md.
public struct SubtreeInput: Equatable, Sendable {
    public var id: String
    public var pid: Int
    public var name: String
    /// Recorded parent. Unknown, absent from the input, or this process itself
    /// means the virtual root.
    public var parent: String?
    public var workload: String
    public var own: UInt64

    public init(id: String, pid: Int, name: String, parent: String?, workload: String, own: UInt64) {
        self.id = id
        self.pid = pid
        self.name = name
        self.parent = parent
        self.workload = workload
        self.own = own
    }
}

/// A heavy subtree, or the `other` row (a nil id) for everything that reached
/// the virtual root unreported.
public struct SubtreeRow: Equatable, Sendable {
    public var id: String?
    public var pid: Int?
    public var name: String
    /// Own total plus every descendant that was not reported on its own.
    public var value: UInt64
    public var own: UInt64
    /// This process plus every descendant, reported or not.
    public var subtree: UInt64
    /// How many processes' own totals are inside `value`.
    public var folded: Int
    public var workload: String?
    /// Names from the tree root down to this process.
    public var path: [String]

    public init(id: String?, pid: Int?, name: String, value: UInt64, own: UInt64, subtree: UInt64,
                folded: Int, workload: String?, path: [String]) {
        self.id = id
        self.pid = pid
        self.name = name
        self.value = value
        self.own = own
        self.subtree = subtree
        self.folded = folded
        self.workload = workload
        self.path = path
    }
}

public struct SubtreeReport: Equatable, Sendable {
    public var total: UInt64
    public var threshold: Double
    /// Named rows past the limit were folded into `other`.
    public var truncated: Bool
    /// Heaviest `value` first. Equal values keep process-id order, so a row
    /// moves only when that ranking changes.
    public var rows: [SubtreeRow]

    public init(total: UInt64, threshold: Double, truncated: Bool, rows: [SubtreeRow]) {
        self.total = total
        self.threshold = threshold
        self.truncated = truncated
        self.rows = rows
    }
}

/// The heavy-subtree fold of section 15. A parent of many light children is
/// one row; a heavy leaf stays the leaf, with its chain in `path`.
public enum HeavySubtrees {
    /// A longer parent chain is cut here: that process becomes a child of the
    /// virtual root. The same bound as the ledger's parent walk.
    public static let maxDepth = 64
    public static let defaultThreshold = 0.02
    /// Named rows kept. The rest fold into `other`, so values still sum to `total`.
    public static let defaultRowLimit = 50
    public static let maxRowLimit = 200
    public static let otherName = "other"

    public static func report(_ processes: [SubtreeInput], threshold: Double = defaultThreshold,
                              limit: Int = defaultRowLimit) -> SubtreeReport {
        var ownByID: [String: SubtreeInput] = [:]
        var order: [String] = []
        var total: UInt64 = 0
        for process in processes {
            total &+= process.own
            if var existing = ownByID[process.id] {
                existing.own &+= process.own
                ownByID[process.id] = existing
            } else {
                ownByID[process.id] = process
                order.append(process.id)
            }
        }
        var nodes: [String: Node] = [:]
        for id in order {
            guard let process = ownByID[id] else { continue }
            var parent = process.parent
            if parent == id || parent.flatMap({ ownByID[$0] }) == nil { parent = nil }
            nodes[id] = Node(pid: process.pid, name: process.name, workload: process.workload,
                             own: process.own, parent: parent)
        }
        breakCycles(&nodes)
        cutLongChains(&nodes)

        var children: [String: [String]] = [:]
        var roots: [String] = []
        for id in order where nodes[id] != nil {
            if let parent = nodes[id]?.parent, nodes[parent] != nil {
                children[parent, default: []].append(id)
            } else {
                roots.append(id)
            }
        }
        for id in children.keys {
            children[id]?.sort()
        }
        roots.sort()

        var named: [SubtreeRow] = []
        var otherValue: UInt64 = 0
        var otherFolded = 0
        var seen = Set<String>()
        func visit(_ id: String, path: [String]) -> Bubble {
            guard seen.insert(id).inserted, let node = nodes[id] else {
                return Bubble(passed: 0, subtree: 0, folded: 0, reported: true)
            }
            let here = path + [node.name]
            var passed = node.own
            var subtree = node.own
            var folded = 1
            for child in children[id] ?? [] {
                let bubble = visit(child, path: here)
                subtree &+= bubble.subtree
                if !bubble.reported {
                    passed &+= bubble.passed
                    folded += bubble.folded
                }
            }
            if heavy(passed, total: total, threshold: threshold) {
                named.append(SubtreeRow(id: id, pid: node.pid, name: node.name, value: passed, own: node.own,
                                        subtree: subtree, folded: folded, workload: node.workload, path: here))
                return Bubble(passed: 0, subtree: subtree, folded: 0, reported: true)
            }
            return Bubble(passed: passed, subtree: subtree, folded: folded, reported: false)
        }
        for root in roots {
            let bubble = visit(root, path: [])
            if !bubble.reported {
                otherValue &+= bubble.passed
                otherFolded += bubble.folded
            }
        }

        let kept = max(0, limit)
        var truncated = false
        if named.count > kept {
            let ranked = ordered(named)
            for row in ranked.dropFirst(kept) {
                otherValue &+= row.value
                otherFolded += row.folded
            }
            named = Array(ranked.prefix(kept))
            truncated = true
        }
        if otherFolded > 0 {
            named.append(SubtreeRow(id: nil, pid: nil, name: otherName, value: otherValue, own: 0,
                                    subtree: otherValue, folded: otherFolded, workload: nil, path: [otherName]))
        }
        return SubtreeReport(total: total, threshold: threshold, truncated: truncated, rows: ordered(named))
    }

    /// `residual >= threshold × total`. A zero total reports nothing.
    static func heavy(_ residual: UInt64, total: UInt64, threshold: Double) -> Bool {
        guard residual > 0, total > 0, threshold.isFinite, threshold > 0 else { return false }
        return Double(residual) >= threshold * Double(total)
    }

    private struct Node {
        var pid: Int
        var name: String
        var workload: String
        var own: UInt64
        var parent: String?
    }

    private struct Bubble {
        var passed: UInt64
        var subtree: UInt64
        var folded: Int
        var reported: Bool
    }

    /// Heavier first. Equal values stay in process-id order; `other` follows any process.
    private static func ordered(_ rows: [SubtreeRow]) -> [SubtreeRow] {
        rows.sorted { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value > rhs.value }
            switch (lhs.id, rhs.id) {
            case let (left?, right?): return left < right
            case (.some, nil): return true
            case (nil, .some): return false
            default: return lhs.name < rhs.name
            }
        }
    }

    private static func setParent(_ nodes: inout [String: Node], _ id: String, _ parent: String?) {
        guard var node = nodes[id] else { return }
        node.parent = parent
        nodes[id] = node
    }

    /// One back edge per component. The lowest id on the cycle becomes a child of the virtual root.
    private static func breakCycles(_ nodes: inout [String: Node]) {
        var color: [String: Int] = [:]
        func walk(_ id: String) {
            color[id] = 1
            if let parent = nodes[id]?.parent, nodes[parent] != nil {
                if color[parent] == 1 {
                    var cycle = [id]
                    var cursor = parent
                    var steps = 0
                    while cursor != id, steps <= nodes.count, nodes[cursor] != nil {
                        cycle.append(cursor)
                        guard let next = nodes[cursor]?.parent else { break }
                        cursor = next
                        steps += 1
                    }
                    if let victim = cycle.min() { setParent(&nodes, victim, nil) }
                } else if color[parent] == nil {
                    walk(parent)
                }
            }
            color[id] = 2
        }
        for id in nodes.keys.sorted() where color[id] == nil {
            walk(id)
        }
    }

    /// No process stays more than `maxDepth` links from a root. The process that
    /// would sit one past the limit becomes a child of the virtual root, and its
    /// descendants stay under it. A longer chain is cut again on the next pass.
    private static func cutLongChains(_ nodes: inout [String: Node]) {
        guard !nodes.isEmpty else { return }
        for _ in 0...nodes.count {
            let depth = depths(nodes)
            let edge = nodes.keys.filter { (depth[$0] ?? 0) == maxDepth + 1 }
            if edge.isEmpty { return }
            for id in edge { setParent(&nodes, id, nil) }
        }
    }

    private static func depths(_ nodes: [String: Node]) -> [String: Int] {
        var depth: [String: Int] = [:]
        var visiting = Set<String>()
        func walk(_ id: String) -> Int {
            if let known = depth[id] { return known }
            if !visiting.insert(id).inserted { return 0 }
            let hops: Int
            if let parent = nodes[id]?.parent, nodes[parent] != nil {
                hops = walk(parent) + 1
            } else {
                hops = 0
            }
            visiting.remove(id)
            depth[id] = hops
            return hops
        }
        for id in nodes.keys { _ = walk(id) }
        return depth
    }
}
