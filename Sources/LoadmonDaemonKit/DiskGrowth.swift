// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// Section 16.4: every change the disk tree applies, kept per directory and per minute for an
/// hour. `/v1/directories/growth` is answered from it, so it needs neither `fs_usage` nor an
/// open popover (🎯T1.4.2). Not thread-safe: `DiskTreeKeeper` owns it behind its lock.
public struct DiskGrowth: Sendable {
    public static let windowSeconds = 3600.0
    public static let bucketSeconds = 60.0
    /// Distinct directories one minute keeps. Past it, a change is charged to the nearest
    /// ancestor the minute already holds, or to the root, so a storm of small directories
    /// stays bounded (at this many plus the root).
    public static let pathsPerBucket = 4_096

    private var buckets: [Int64: [String: Int64]] = [:]
    /// When the tree started applying changes. The window never reaches back before it.
    public private(set) var since: Double?

    public init() {}

    public mutating func start(at: Double) {
        if since == nil { since = at }
    }

    /// Charges `delta` bytes to `path` (a tree path) in the minute of `at`.
    public mutating func record(_ path: String, delta: Int64, at: Double, root: String) {
        guard delta != 0 else { return }
        let minute = Int64((at / DiskGrowth.bucketSeconds).rounded(.down))
        var bucket = buckets.removeValue(forKey: minute) ?? [:]
        var key = path
        if bucket[key] == nil, bucket.count >= DiskGrowth.pathsPerBucket {
            while bucket[key] == nil, key != root, key.count > 1 {
                key = (key as NSString).deletingLastPathComponent
            }
        }
        bucket[key, default: 0] += delta
        buckets[minute] = bucket
        let oldest = minute - Int64(DiskGrowth.windowSeconds / DiskGrowth.bucketSeconds)
        if buckets.count > Int(DiskGrowth.windowSeconds / DiskGrowth.bucketSeconds) + 1 {
            buckets = buckets.filter { $0.key > oldest }
        }
    }

    /// The span covered, up to an hour, and each directory's net change over it.
    public func window(now: Double) -> (seconds: Double, net: [String: Int64]) {
        guard let since else { return (0, [:]) }
        let seconds = min(DiskGrowth.windowSeconds, max(0, now - since))
        let from = now - seconds
        var net: [String: Int64] = [:]
        for (minute, bucket) in buckets where Double(minute + 1) * DiskGrowth.bucketSeconds > from {
            for (path, delta) in bucket { net[path, default: 0] += delta }
        }
        return (seconds, net.filter { $0.value != 0 })
    }

    /// Net growth as a tree from "/": a node's bytes are the net change of everything under it
    /// when that is positive; nodes that shrank or did not change are left out. At each level
    /// children are kept, largest first, until they cover `cutoff` of the level's growth.
    public static func tree(_ net: [String: Int64], windowSeconds: Double, cutoff: Double) -> OccupancyNode {
        final class Trie {
            var own: Int64 = 0
            var total: Int64 = 0
            var children: [String: Trie] = [:]
        }
        let root = Trie()
        for (path, delta) in net {
            var node = root
            for part in path.split(separator: "/") {
                let key = String(part)
                if let next = node.children[key] {
                    node = next
                } else {
                    let made = Trie()
                    node.children[key] = made
                    node = made
                }
            }
            node.own += delta
        }
        func sum(_ node: Trie) -> Int64 {
            node.total = node.children.values.reduce(node.own) { $0 + sum($1) }
            return node.total
        }
        _ = sum(root)
        func rate(_ bytes: UInt64) -> Double { windowSeconds > 0 ? Double(bytes) / windowSeconds : 0 }
        func prune(_ node: Trie, path: String, share: Double) -> OccupancyNode {
            let kids = node.children.filter { $0.value.total > 0 }
                .sorted { $0.value.total == $1.value.total ? $0.key < $1.key : $0.value.total > $1.value.total }
            let level = kids.reduce(Int64(0)) { $0 + $1.value.total }
            var shown: [OccupancyNode] = []
            var covered: Int64 = 0
            for (name, kid) in kids {
                let childPath = path == "/" ? "/" + name : path + "/" + name
                shown.append(prune(kid, path: childPath, share: level > 0 ? Double(kid.total) / Double(level) : 0))
                covered += kid.total
                if Double(covered) >= cutoff * Double(level) { break }
            }
            let bytes = UInt64(max(0, node.total))
            return OccupancyNode(path: path, bytes: bytes, share: share, bytesPerSec: rate(bytes), children: shown,
                                 childCount: kids.count)
        }
        return prune(root, path: "/", share: 1)
    }

    /// The directories at the tips of the cut tree after chain collapse, largest first: the
    /// specific places that grew.
    public static func growing(_ tree: OccupancyNode, limit: Int) -> [(path: String, bytes: UInt64)] {
        var out: [(path: String, bytes: UInt64)] = []
        var stack = [LoadmonAPI.collapseChain(tree)]
        while let node = stack.popLast() {
            if node.children.isEmpty {
                if node.bytes > 0, node.path != "/" { out.append((node.path, node.bytes)) }
            } else {
                stack.append(contentsOf: node.children)
            }
        }
        return Array(out.sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }.prefix(limit))
    }
}
