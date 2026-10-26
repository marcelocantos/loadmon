// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Identity of one mounted file system. A walk does not enter a different one.
public struct VolumeID: Equatable, Sendable {
    public var a: Int32
    public var b: Int32

    public init(a: Int32, b: Int32) {
        self.a = a
        self.b = b
    }
}

public struct VolumeEntry: Equatable, Sendable {
    public var name: String
    public var bytes: UInt64
    public var isDirectory: Bool
    public var blocked: Bool

    public init(name: String, bytes: UInt64, isDirectory: Bool, blocked: Bool = false) {
        self.name = name
        self.bytes = bytes
        self.isDirectory = isDirectory
        self.blocked = blocked
    }
}

public protocol VolumeFS {
    func volumeID(_ path: String) -> VolumeID?
    /// Nil means the directory could not be read.
    func readDir(_ path: String) -> [VolumeEntry]?
}

/// One finished pass over a volume. `observations` are bytes of files that sit
/// directly in each directory. Child directories are not included; the problem
/// tree adds those up. `blocked` is a short sample, `blockedCount` is the full number.
public struct VolumeCensus: Equatable, Sendable {
    public var observations: [DirectoryObservation]
    public var blocked: [String]
    public var blockedCount: Int
    public var mounts: [String]
    public var directories: Int
    public var files: Int

    public init(
        observations: [DirectoryObservation],
        blocked: [String],
        blockedCount: Int,
        mounts: [String],
        directories: Int,
        files: Int
    ) {
        self.observations = observations
        self.blocked = blocked
        self.blockedCount = blockedCount
        self.mounts = mounts
        self.directories = directories
        self.files = files
    }
}

public enum VolumeWalk {
    public static let blockedSample = 32

    /// Lists `root` and stays on `volumeID`. A different id is a mount and is not entered.
    public static func list(root: String, volumeID: VolumeID, fs: VolumeFS) -> VolumeCensus {
        var observations: [DirectoryObservation] = []
        var blocked: [String] = []
        var blockedCount = 0
        var mounts: [String] = []
        var directories = 0
        var files = 0

        func noteBlocked(_ path: String) {
            blockedCount += 1
            if blocked.count < blockedSample {
                blocked.append(path)
            }
        }

        func walk(_ path: String) {
            guard let id = fs.volumeID(path) else {
                noteBlocked(path)
                return
            }
            if path != root, id != volumeID {
                mounts.append(path)
                return
            }
            guard let entries = fs.readDir(path) else {
                noteBlocked(path)
                return
            }
            directories += 1
            var own: UInt64 = 0
            for entry in entries.sorted(by: { $0.name < $1.name }) {
                let child = path == "/" ? "/" + entry.name : path + "/" + entry.name
                if entry.blocked {
                    noteBlocked(child)
                    continue
                }
                if entry.isDirectory {
                    walk(child)
                    continue
                }
                files += 1
                own += entry.bytes
            }
            if own > 0 {
                observations.append(DirectoryObservation(directory: path, bytes: own))
            }
        }

        walk(root)
        mounts.sort()
        return VolumeCensus(
            observations: observations,
            blocked: blocked,
            blockedCount: blockedCount,
            mounts: mounts,
            directories: directories,
            files: files
        )
    }
}

public enum VolumeMount {
    public static func containing(_ path: String) -> (mount: String, id: VolumeID)? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        let id = VolumeID(a: info.f_fsid.val.0, b: info.f_fsid.val.1)
        let mount = withUnsafePointer(to: info.f_mntonname) { pointer -> String in
            pointer.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: info.f_mntonname)) {
                String(cString: $0)
            }
        }
        guard !mount.isEmpty else { return nil }
        return (mount, id)
    }
}

struct OSVolumeFS: VolumeFS {
    func volumeID(_ path: String) -> VolumeID? {
        VolumeMount.containing(path)?.id
    }

    func readDir(_ path: String) -> [VolumeEntry]? {
        let url = URL(fileURLWithPath: path, isDirectory: true)
        let keys: [URLResourceKey] = [.isSymbolicLinkKey, .isDirectoryKey, .totalFileAllocatedSizeKey, .fileSizeKey]
        let items: [URL]
        do {
            items = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: keys, options: [])
        } catch {
            return nil
        }
        var entries: [VolumeEntry] = []
        for item in items {
            let values = try? item.resourceValues(forKeys: Set(keys))
            if values?.isSymbolicLink == true {
                continue
            }
            let name = item.lastPathComponent
            if values?.isDirectory == true {
                entries.append(VolumeEntry(name: name, bytes: 0, isDirectory: true))
                continue
            }
            let allocated = values?.totalFileAllocatedSize.map { UInt64(max(0, $0)) }
            let logical = values?.fileSize.map { UInt64(max(0, $0)) }
            entries.append(VolumeEntry(name: name, bytes: allocated ?? logical ?? 0, isDirectory: false))
        }
        return entries
    }
}

/// One directory in the occupancy tree the server keeps. `bytes` includes
/// descendants. `bytesPerSec` is recent I/O under this directory, already summed.
public struct OccupancyNode: Equatable, Sendable {
    public var path: String
    public var bytes: UInt64
    public var share: Double
    public var bytesPerSec: Double
    public var children: [OccupancyNode]

    public init(path: String, bytes: UInt64, share: Double, bytesPerSec: Double, children: [OccupancyNode]) {
        self.path = path
        self.bytes = bytes
        self.share = share
        self.bytesPerSec = bytesPerSec
        self.children = children
    }
}

public struct OccupancyView: Equatable, Sendable {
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

/// Census and I/O rates for the directory tree. The walk and the rate stamp
/// both happen on the server, away from whoever is drawing the tree.
public final class OccupancyTree: @unchecked Sendable {
    private let lock = NSLock()
    private var growth: [DirectoryObservation] = []
    private var window: Double = 0
    private var measuredAt: Double?
    private var partial = false
    private var blocked: [String] = []
    private var blockedCount = 0
    private var published = OccupancyView(
        scanning: false,
        measuredAt: nil,
        partial: false,
        blockedCount: 0,
        blocked: [],
        windowSeconds: 0,
        tree: nil
    )

    public init() {}

    public func view() -> OccupancyView {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    public func setScanning(_ on: Bool) {
        lock.lock()
        published.scanning = on
        lock.unlock()
    }

    /// A finished pass replaces the tree. Ranking happens before the lock, so a reader
    /// keeps the previous tree instead of waiting. A cancelled pass must not call this.
    public func replace(census: VolumeCensus, at: Double) {
        lock.lock()
        let growth = self.growth
        let window = self.window
        lock.unlock()
        let ranked = stamp(
            DirectoryRanker.problems(census.observations, cutoff: DirectoryRanker.problemCutoff),
            growth: growth,
            window: window
        )
        lock.lock()
        measuredAt = at
        partial = census.blockedCount > 0
        blocked = census.blocked
        blockedCount = census.blockedCount
        published = OccupancyView(
            scanning: false,
            measuredAt: at,
            partial: partial,
            blockedCount: blockedCount,
            blocked: blocked,
            windowSeconds: window,
            tree: ranked
        )
        lock.unlock()
    }

    /// Recent file I/O under the directories already published. Does not rebuild the census.
    public func attach(growth rows: [DirectoryObservation], windowSeconds: Double) {
        lock.lock()
        growth = rows
        window = windowSeconds
        let base = published
        lock.unlock()
        guard base.measuredAt != nil, let existing = base.tree else { return }
        let stamped = rate(existing, growth: rows, window: windowSeconds)
        lock.lock()
        guard published.measuredAt == base.measuredAt else {
            lock.unlock()
            return
        }
        published = OccupancyView(
            scanning: published.scanning,
            measuredAt: published.measuredAt,
            partial: published.partial,
            blockedCount: published.blockedCount,
            blocked: published.blocked,
            windowSeconds: windowSeconds,
            tree: stamped
        )
        lock.unlock()
    }

    private func stamp(_ node: DirectoryProblem, growth: [DirectoryObservation], window: Double) -> OccupancyNode {
        let io = growth.reduce(UInt64(0)) { sum, row in
            let inside = node.path == "/" || row.directory == node.path || row.directory.hasPrefix(node.path + "/")
            return inside ? sum + row.bytes : sum
        }
        let rate = window > 0 ? Double(io) / window : 0
        return OccupancyNode(
            path: node.path,
            bytes: node.bytes,
            share: node.share,
            bytesPerSec: rate,
            children: node.children.map { stamp($0, growth: growth, window: window) }
        )
    }

    /// Same prefix sum as `stamp`, on the tree that is already published.
    private func rate(_ node: OccupancyNode, growth: [DirectoryObservation], window: Double) -> OccupancyNode {
        let io = growth.reduce(UInt64(0)) { sum, row in
            let inside = node.path == "/" || row.directory == node.path || row.directory.hasPrefix(node.path + "/")
            return inside ? sum + row.bytes : sum
        }
        let perSec = window > 0 ? Double(io) / window : 0
        return OccupancyNode(
            path: node.path,
            bytes: node.bytes,
            share: node.share,
            bytesPerSec: perSec,
            children: node.children.map { rate($0, growth: growth, window: window) }
        )
    }
}

/// Walks the home volume on a background thread and publishes into `OccupancyTree`.
/// Once at start, then once a day. The menu bar does not walk.
public final class OccupancyWalker {
    public static let interval: TimeInterval = 24 * 60 * 60

    private let tree: OccupancyTree
    private let root: String
    private let volumeID: VolumeID
    private let fs: VolumeFS
    private var stopped = false

    public init(tree: OccupancyTree, root: String, volumeID: VolumeID) {
        self.tree = tree
        self.root = root
        self.volumeID = volumeID
        self.fs = OSVolumeFS()
    }

    public func start() {
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "loadmon-volume"
        thread.qualityOfService = .utility
        thread.start()
    }

    public func stop() {
        stopped = true
    }

    private func loop() {
        // A full-volume walk is large. Keep it behind interactive reads and the menu.
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        while !stopped {
            pass()
            let deadline = Date().addingTimeInterval(Self.interval)
            while !stopped, Date() < deadline {
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    private func pass() {
        tree.setScanning(true)
        let started = Date()
        let census = VolumeWalk.list(root: root, volumeID: volumeID, fs: fs)
        if stopped {
            tree.setScanning(false)
            return
        }
        tree.replace(census: census, at: Date().timeIntervalSince1970)
        let bytes = census.observations.reduce(UInt64(0)) { $0 + $1.bytes }
        let duration = Date().timeIntervalSince(started)
        fputs(
            String(
                format: "loadmon: volume census root=%@ bytes=%llu dirs=%d files=%d blocked=%d mounts=%d duration=%.1fs\n",
                root,
                bytes,
                census.directories,
                census.files,
                census.blockedCount,
                census.mounts.count,
                duration
            ),
            stderr
        )
    }
}

/// Writes a census into SQLite. The running server keeps its own in-memory tree
/// and does not need this write.
public final class VolumeWalker {
    public static let interval: TimeInterval = 24 * 60 * 60

    private let store: Store
    private let root: String
    private let volumeID: VolumeID
    private let fs: VolumeFS
    private var stopped = false

    public init(store: Store, root: String, volumeID: VolumeID) {
        self.store = store
        self.root = root
        self.volumeID = volumeID
        self.fs = OSVolumeFS()
    }

    public func start() {
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "loadmon-volume"
        thread.start()
    }

    public func stop() {
        stopped = true
    }

    private func loop() {
        while !stopped {
            pass()
            let deadline = Date().addingTimeInterval(Self.interval)
            while !stopped, Date() < deadline {
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    private func pass() {
        let started = Date()
        let census = VolumeWalk.list(root: root, volumeID: volumeID, fs: fs)
        if stopped { return }
        let bytes = census.observations.reduce(UInt64(0)) { $0 + $1.bytes }
        do {
            try store.replaceVolume(
                observations: census.observations,
                blocked: census.blocked,
                blockedCount: census.blockedCount,
                measuredAt: Date().timeIntervalSince1970
            )
        } catch {
            fputs("loadmon: volume census: \(error)\n", stderr)
            return
        }
        let duration = Date().timeIntervalSince(started)
        fputs(
            String(
                format: "loadmon: volume census root=%@ bytes=%llu dirs=%d files=%d blocked=%d mounts=%d duration=%.1fs\n",
                root,
                bytes,
                census.directories,
                census.files,
                census.blockedCount,
                census.mounts.count,
                duration
            ),
            stderr
        )
    }
}
