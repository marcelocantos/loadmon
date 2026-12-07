// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One graph column. `disk` is disk I/O service time; `diskUsed` is occupancy.
public struct SeriesBin: Equatable, Sendable {
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var disk: Double
    public var mem: Double
    public var diskUsed: Double
    public var externalDiskIO: Double?
    public var internalDiskUsed: Double?
    public var externalDiskUsed: Double?
    public var count: Int

    public init(cpu: Double = 0, gpu: Double = 0, net: Double = 0, disk: Double = 0,
                mem: Double = 0, diskUsed: Double = 0, count: Int = 0, externalDiskIO: Double? = nil,
                internalDiskUsed: Double? = nil, externalDiskUsed: Double? = nil) {
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.disk = disk
        self.mem = mem
        self.diskUsed = diskUsed
        self.externalDiskIO = externalDiskIO
        self.internalDiskUsed = internalDiskUsed
        self.externalDiskUsed = externalDiskUsed
        self.count = count
    }

    public var isEmpty: Bool { count == 0 }
}

public enum JobWorkload {
    public static let kind = "job"

    public static func key(tag: String, pid: Int32, startUs: UInt64) -> String {
        "job:\(tag):\(pid)-\(startUs)"
    }

    public static func tag(in key: String) -> Substring? {
        guard key.hasPrefix("job:") else { return nil }
        let remainder = key.dropFirst("job:".count)
        guard let end = remainder.firstIndex(of: ":"), end != remainder.startIndex else { return nil }
        return remainder[..<end]
    }
}

public struct ProcessDemand: Equatable, Sendable {
    public var pid: Int32
    public var name: String
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var score: Double
    /// Durable process identity. Empty when the kernel start time could not be read.
    public var id: Data
    /// Parent pid. Zero when the parent is init, missing, or this process itself.
    public var ppid: Int32
    /// Draw the root of a supervised job independently of its kernel parent.
    public var independentRoot: Bool
    /// Indent of this row in the ranked tree. Zero for a stored own-load row.
    public var depth: Int
    /// This process alone. `cpu`, `gpu`, `net`, and `score` on a ranked row include descendants.
    public var ownCPU: Double
    public var ownGPU: Double
    public var ownNet: Double
    /// Fraction of the sibling scores at this level, or 1 when this row is the only one.
    public var share: Double

    public init(
        pid: Int32,
        name: String,
        cpu: Double,
        gpu: Double,
        net: Double,
        score: Double,
        id: Data = Data(),
        ppid: Int32 = 0,
        depth: Int = 0,
        ownCPU: Double = 0,
        ownGPU: Double = 0,
        ownNet: Double = 0,
        share: Double = 1,
        independentRoot: Bool = false
    ) {
        self.pid = pid
        self.name = name
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.score = score
        self.id = id
        self.ppid = ppid
        self.independentRoot = independentRoot
        self.depth = depth
        self.ownCPU = ownCPU
        self.ownGPU = ownGPU
        self.ownNet = ownNet
        self.share = share
    }

    public var rowID: String {
        id.isEmpty ? "pid:\(pid)" : id.base64EncodedString()
    }
}

/// Bytes of file I/O charged to one directory over the ranking window.
public struct DirectoryObservation: Codable, Equatable, Sendable {
    public var directory: String
    public var bytes: UInt64
    public var hottestFile: String?
    public var hottestFileBytes: UInt64
    /// Files directly in the directory, when a census counted them. Folding the disk tree uses it.
    public var files: UInt32?

    public init(directory: String, bytes: UInt64, hottestFile: String? = nil, hottestFileBytes: UInt64 = 0,
                files: UInt32? = nil) {
        self.directory = directory
        self.bytes = bytes
        self.hottestFile = hottestFile
        self.hottestFileBytes = hottestFileBytes
        self.files = files
    }
}

public struct DirectoryHit: Equatable, Sendable {
    public var path: String
    public var bytes: UInt64
    /// True when this row is the leftover share of a directory whose hot children are listed separately.
    public var scattered: Bool
    public var hottestFile: String?

    public init(path: String, bytes: UInt64, scattered: Bool, hottestFile: String?) {
        self.path = path
        self.bytes = bytes
        self.scattered = scattered
        self.hottestFile = hottestFile
    }
}

/// One directory in the agent-facing I/O tree. `bytes` includes every descendant.
/// `share` is this directory's fraction of its parent's child bytes, or 1 at the root.
public struct DirectoryProblem: Equatable, Sendable {
    public var path: String
    public var bytes: UInt64
    public var share: Double
    public var children: [DirectoryProblem]
    /// Direct children, including ones left out of `children`.
    public var childCount: Int
    /// Children that were not included because a heavier directory sits below them.
    public var omitted: Int

    public init(
        path: String,
        bytes: UInt64,
        share: Double,
        children: [DirectoryProblem],
        childCount: Int = 0,
        omitted: Int = 0
    ) {
        self.path = path
        self.bytes = bytes
        self.share = share
        self.children = children
        self.childCount = childCount
        self.omitted = omitted
    }
}

public struct AxisTick: Equatable, Sendable {
    public var age: Double
    /// Nil marks a grid line with no caption. Labels use one letter and no space, as in `5s` or `4h`.
    public var label: String?
    public var fraction: Double

    public init(age: Double, label: String?, fraction: Double) {
        self.age = age
        self.label = label
        self.fraction = fraction
    }
}

public struct OccupancyNode: Codable, Equatable, Sendable {
    public var path: String
    public var bytes: UInt64
    public var share: Double
    public var bytesPerSec: Double
    public var children: [OccupancyNode]
    /// Direct children before the cut, when the server knows it. Nil reads as `children.count`.
    public var childCount: Int?

    public init(path: String, bytes: UInt64, share: Double, bytesPerSec: Double, children: [OccupancyNode],
                childCount: Int? = nil) {
        self.path = path
        self.bytes = bytes
        self.share = share
        self.bytesPerSec = bytesPerSec
        self.children = children
        self.childCount = childCount
    }
}

/// One row of a census excerpt ranked by size alone.
public struct DirectoryLargest: Codable, Equatable, Sendable {
    public var path: String
    public var bytes: UInt64
    /// Levels below the excerpt's base.
    public var depth: Int

    public init(path: String, bytes: UInt64, depth: Int) {
        self.path = path
        self.bytes = bytes
        self.depth = depth
    }
}

public struct OccupancyView: Codable, Equatable, Sendable {
    /// The largest directories below each base, unpruned, computed once per walk.
    public var largest: [String: [DirectoryLargest]] = [:]
    /// When the last walk's memory was freed, after it was published.
    public var settledAt: Double?
    /// When the incrementally maintained tree was last published (section 16.3).
    public var updatedAt: Double?
    public var scanning: Bool
    public var measuredAt: Double?
    public var partial: Bool
    public var blockedCount: Int
    public var blocked: [String]
    public var windowSeconds: Double
    public var tree: OccupancyNode?

    public init(
        scanning: Bool,
        measuredAt: Double?,
        partial: Bool,
        blockedCount: Int,
        blocked: [String],
        windowSeconds: Double,
        tree: OccupancyNode?
    ) {
        self.scanning = scanning
        self.measuredAt = measuredAt
        self.partial = partial
        self.blockedCount = blockedCount
        self.blocked = blocked
        self.windowSeconds = windowSeconds
        self.tree = tree
    }
}
