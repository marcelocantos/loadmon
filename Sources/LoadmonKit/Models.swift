// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One stored system sample. `ts` is seconds since the Unix epoch.
public struct SamplePoint: Equatable, Sendable {
    public var ts: Double
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var disk: Double

    public init(ts: Double, cpu: Double, gpu: Double, net: Double, disk: Double) {
        self.ts = ts
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.disk = disk
    }
}

public struct SeriesBin: Equatable, Sendable {
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var disk: Double
    public var count: Int

    public init(cpu: Double = 0, gpu: Double = 0, net: Double = 0, disk: Double = 0, count: Int = 0) {
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.disk = disk
        self.count = count
    }

    public var isEmpty: Bool { count == 0 }
}

public struct ProcessSample: Equatable, Sendable {
    public var pid: Int32
    public var name: String
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var key: Data
    public var started: Double

    public init(
        pid: Int32,
        name: String,
        cpu: Double,
        gpu: Double,
        net: Double,
        key: Data = Data(),
        started: Double = 0
    ) {
        self.pid = pid
        self.name = name
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.key = key
        self.started = started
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

    public init(
        pid: Int32,
        name: String,
        cpu: Double,
        gpu: Double,
        net: Double,
        score: Double,
        id: Data = Data()
    ) {
        self.pid = pid
        self.name = name
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.score = score
        self.id = id
    }

    public var rowID: String {
        id.isEmpty ? "pid:\(pid)" : id.base64EncodedString()
    }
}

/// Bytes of file I/O charged to one directory over the ranking window.
public struct DirectoryObservation: Equatable, Sendable {
    public var directory: String
    public var bytes: UInt64
    public var hottestFile: String?
    public var hottestFileBytes: UInt64

    public init(directory: String, bytes: UInt64, hottestFile: String? = nil, hottestFileBytes: UInt64 = 0) {
        self.directory = directory
        self.bytes = bytes
        self.hottestFile = hottestFile
        self.hottestFileBytes = hottestFileBytes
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

    public init(path: String, bytes: UInt64, share: Double, children: [DirectoryProblem]) {
        self.path = path
        self.bytes = bytes
        self.share = share
        self.children = children
    }
}

public struct DirectoryDemand: Equatable, Sendable {
    public var path: String
    public var bytesPerSec: Double
    /// Share of attributed file I/O, 0–100.
    public var share: Double
    public var scattered: Bool
    public var hottestFile: String?

    public init(path: String, bytesPerSec: Double, share: Double, scattered: Bool, hottestFile: String?) {
        self.path = path
        self.bytesPerSec = bytesPerSec
        self.share = share
        self.scattered = scattered
        self.hottestFile = hottestFile
    }
}

public struct Tick: Equatable, Sendable {
    public var ts: Double
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var disk: Double
    public var netBytesPerSec: Double
    public var diskBytesPerSec: Double
    public var linkMbps: Double
    public var interfaceName: String
    public var diskDevice: String
    public var root: Bool
    public var processes: [ProcessDemand]
    public var directories: [DirectoryDemand]
    /// Every process we could identify this tick, including idle ones. Not the ranked list.
    public var series: [ProcessObservation]
    /// Directory I/O over the ranking window, before the popover's dominance cut.
    public var directoryObservations: [DirectoryObservation]
    /// Seconds `directoryObservations` covers. Zero when this tick has none.
    public var directoryWindowSeconds: Double

    public init(
        ts: Double,
        cpu: Double,
        gpu: Double,
        net: Double,
        disk: Double,
        netBytesPerSec: Double,
        diskBytesPerSec: Double,
        linkMbps: Double,
        interfaceName: String,
        diskDevice: String,
        root: Bool,
        processes: [ProcessDemand],
        directories: [DirectoryDemand],
        series: [ProcessObservation] = [],
        directoryObservations: [DirectoryObservation] = [],
        directoryWindowSeconds: Double = 0
    ) {
        self.ts = ts
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.disk = disk
        self.netBytesPerSec = netBytesPerSec
        self.diskBytesPerSec = diskBytesPerSec
        self.linkMbps = linkMbps
        self.interfaceName = interfaceName
        self.diskDevice = diskDevice
        self.root = root
        self.processes = processes
        self.directories = directories
        self.series = series
        self.directoryObservations = directoryObservations
        self.directoryWindowSeconds = directoryWindowSeconds
    }
}

public struct LatestReading: Equatable, Sendable {
    public var tick: Tick
    public var updatedAt: Double
    public var writerPID: Int32

    public init(tick: Tick, updatedAt: Double, writerPID: Int32) {
        self.tick = tick
        self.updatedAt = updatedAt
        self.writerPID = writerPID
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

/// A page of stored five-second samples. `truncated` means the query stopped at the limit
/// and older-to-newer rows remain after the last sample.
public struct SamplePage: Equatable, Sendable {
    public var samples: [SamplePoint]
    public var truncated: Bool

    public init(samples: [SamplePoint], truncated: Bool) {
        self.samples = samples
        self.truncated = truncated
    }
}

public struct ProcessLife: Equatable, Sendable {
    public var id: Data
    public var pid: Int32
    public var name: String
    public var started: Double
    public var ended: Double?

    public init(id: Data, pid: Int32, name: String, started: Double, ended: Double?) {
        self.id = id
        self.pid = pid
        self.name = name
        self.started = started
        self.ended = ended
    }
}

public struct ProcessRecord: Equatable, Sendable {
    public var life: ProcessLife?
    public var current: ProcessDemand?

    public init(life: ProcessLife?, current: ProcessDemand?) {
        self.life = life
        self.current = current
    }
}
