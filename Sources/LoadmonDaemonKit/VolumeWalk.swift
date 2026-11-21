// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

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
    var hardLinkInode: ino_t?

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
        var countedLinks = Set<ino_t>()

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
                // The walk stays on a single volume. Lexical traversal charges the first name.
                if let inode = entry.hardLinkInode, !countedLinks.insert(inode).inserted { continue }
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

    /// The walk runs on a thread that never returns, so its autorelease pool never drains on
    /// its own. Without a pool per directory, every URL and resource value of ten million files
    /// stayed alive after the walk: 11 GB on this host.
    func readDir(_ path: String) -> [VolumeEntry]? {
        autoreleasepool { readDirInPool(path) }
    }

    private func readDirInPool(_ path: String) -> [VolumeEntry]? {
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
            var entry = VolumeEntry(name: name, bytes: allocated ?? logical ?? 0, isDirectory: false)
            var info = stat()
            if lstat(item.path, &info) == 0, info.st_nlink > 1 {
                entry.hardLinkInode = info.st_ino
            }
            entries.append(entry)
        }
        return entries
    }
}

/// One directory in the occupancy tree the server keeps. `bytes` includes
/// descendants. `bytesPerSec` is recent I/O under this directory, already summed.
/// Census and I/O rates for the directory tree. The walk and the rate stamp
/// both happen on the server, away from whoever is drawing the tree.
public final class OccupancyTree: @unchecked Sendable {
    /// The overview's census excerpts (🎯T7.4): the Data volume's root and the home folder.
    public static let excerptDepth = 6
    public static let excerptRows = 20
    public static let dataVolume = "/System/Volumes/Data"
    public var excerptBases: [String] = [dataVolume, dataVolume + NSHomeDirectory()]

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

    public func setSettled(_ at: Double) {
        lock.lock()
        published.settledAt = at
        lock.unlock()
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
        let largest = DirectoryRanker.largest(census.observations, bases: excerptBases, depth: OccupancyTree.excerptDepth,
                                              limit: OccupancyTree.excerptRows)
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
        published.largest = largest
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
/// Once at start, then once a day, and on request when the disk level gets worse (🎯T11).
/// The menu bar does not walk.
public final class OccupancyWalker: @unchecked Sendable {
    public static let interval: TimeInterval = 24 * 60 * 60
    /// A requested walk starts at most this long after the previous one started.
    public nonisolated(unsafe) static var requestGap: TimeInterval = 30 * 60

    private let tree: OccupancyTree
    private let root: String
    private let volumeID: VolumeID
    private let fs: VolumeFS
    private var stopped = false
    private let lock = NSLock()
    private var requested: String?
    private var lastStarted: Date?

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

    /// Asks for a walk now. Ignored while one runs or within `requestGap` of the last start:
    /// the census then is fresh enough, and a walk costs minutes of disk.
    public func request(reason: String) {
        lock.lock()
        requested = reason
        lock.unlock()
    }

    private func takeRequest() -> String? {
        lock.lock()
        defer { lock.unlock() }
        guard let reason = requested else { return nil }
        requested = nil
        if let last = lastStarted, Date().timeIntervalSince(last) < Self.requestGap {
            fputs("loadmon: volume census not repeated for \(reason): the last one started \(Int(Date().timeIntervalSince(last))) s ago\n", stderr)
            return nil
        }
        return reason
    }

    private func loop() {
        // A full-volume walk is large. Keep it behind interactive reads and the menu.
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        var reason = "start"
        while !stopped {
            fputs("loadmon: volume census started (\(reason))\n", stderr)
            pass()
            let deadline = Date().addingTimeInterval(Self.interval)
            reason = "daily"
            while !stopped, Date() < deadline {
                if let asked = takeRequest() {
                    reason = asked
                    break
                }
                Thread.sleep(forTimeInterval: 1)
            }
        }
    }

    private func pass() {
        walk()
        // The census (millions of records) is freed when `walk` returns; that takes CPU too, so the
        // pass is settled only now. `selfcheck` waits for it (🎯T5).
        let settled = Date().timeIntervalSince1970
        tree.setSettled(settled)
        fputs(String(format: "loadmon: volume census settled %.1f s after it was published\n",
                     settled - (tree.view().measuredAt ?? settled)), stderr)
    }

    private func walk() {
        tree.setScanning(true)
        let started = Date()
        lock.lock()
        lastStarted = started
        requested = nil
        lock.unlock()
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
