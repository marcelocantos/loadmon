// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

/// Identity of one mounted file system. A walk does not enter a different one.
public struct VolumeID: Codable, Equatable, Sendable {
    public var a: Int32
    public var b: Int32

    public init(a: Int32, b: Int32) {
        self.a = a
        self.b = b
    }
}

public struct VolumeEntry: Codable, Equatable, Sendable {
    public var name: String
    public var bytes: UInt64
    public var isDirectory: Bool
    public var blocked: Bool
    var hardLinkInode: ino_t?
    /// Names of a hard-linked file, when it has more than one. Optional so older checkpoints decode.
    var linkCount: UInt32?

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
    /// False only when nothing is at the path. An unreadable directory exists.
    func exists(_ path: String) -> Bool
}

extension VolumeFS {
    public func exists(_ path: String) -> Bool { volumeID(path) != nil }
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
        var walk = Progress(root: root)
        while walk.advance(volumeID: volumeID, fs: fs) {}
        return walk.census
    }

    /// The active ancestors and their pending entries, in the same depth-first
    /// order used for hard links. A directory read need not be repeated to resume.
    struct Frame: Codable {
        var path: String
        var entries: [VolumeEntry]? = nil
        var next = 0
        var own: UInt64 = 0
        /// Optional so checkpoints written before it existed still resume.
        var files: UInt32? = nil
        /// Where this directory's observations begin, and what its finished children hold: their
        /// bytes and their entries as `DiskTree.build` counts them. A folding walk collapses a
        /// finished subtree small enough to be one leaf. Nil in checkpoints written before them,
        /// and such a frame is never collapsed.
        var start: Int? = nil
        var below: UInt64? = nil
        var belowEntries: UInt32? = nil
    }

    struct Cursor: Codable {
        var stack: [Frame]
        var blocked: [String] = []
        var blockedCount = 0
        var mounts: [String] = []
        var directories = 0
        var files = 0
    }

    struct Progress {
        var cursor: Cursor
        var observations: [DirectoryObservation] = []
        var countedLinks: Set<ino_t> = []
        var newLinks: [ino_t] = []
        /// Collapse each finished subtree that `DiskTree.build` would fold into one observation
        /// of its directory, so a census of the volume holds a few hundred thousand rows rather
        /// than one per directory (🎯T2.12). The tree built from either is the same. Only the
        /// disk tree's census folds: growth re-walks need every directory, and the census
        /// ranker without a tree reads the rows themselves.
        var folds = false
        /// Observations before this index are checkpointed and are never rewritten, so a resumed
        /// walk reads back exactly the rows its cursor refers to.
        var sealed = 0

        init(root: String) {
            cursor = Cursor(stack: [Frame(path: root)])
        }

        var census: VolumeCensus {
            VolumeCensus(observations: observations, blocked: cursor.blocked, blockedCount: cursor.blockedCount,
                         mounts: cursor.mounts.sorted(), directories: cursor.directories, files: cursor.files)
        }

        private mutating func noteBlocked(_ path: String) {
            cursor.blockedCount += 1
            if cursor.blocked.count < VolumeWalk.blockedSample {
                cursor.blocked.append(path)
            }
        }

        mutating func advance(volumeID: VolumeID, fs: VolumeFS) -> Bool {
            guard var frame = cursor.stack.popLast() else { return false }
            if frame.entries == nil {
                guard let id = fs.volumeID(frame.path) else {
                    noteBlocked(frame.path)
                    return true
                }
                if id != volumeID {
                    cursor.mounts.append(frame.path)
                    return true
                }
                guard let entries = fs.readDir(frame.path) else {
                    noteBlocked(frame.path)
                    return true
                }
                cursor.directories += 1
                frame.entries = entries.sorted { $0.name < $1.name }
                frame.start = observations.count
                frame.below = 0
                frame.belowEntries = 0
            }
            guard let entries = frame.entries else { return true }
            let prefix = frame.path == "/" ? "/" : frame.path + "/"
            while frame.next < entries.count {
                let entry = entries[frame.next]
                frame.next += 1
                if entry.blocked {
                    noteBlocked(prefix + entry.name)
                    continue
                }
                if entry.isDirectory {
                    cursor.stack.append(frame)
                    cursor.stack.append(Frame(path: prefix + entry.name))
                    return true
                }
                cursor.files += 1
                // Lexical traversal charges the first name of a hard link.
                if let inode = entry.hardLinkInode {
                    guard countedLinks.insert(inode).inserted else { continue }
                    newLinks.append(inode)
                }
                frame.own += entry.bytes
                frame.files = (frame.files ?? 0) &+ 1
            }
            if frame.own > 0 {
                observations.append(DirectoryObservation(directory: frame.path, bytes: frame.own, files: frame.files ?? 0))
            }
            finish(frame)
            return true
        }

        /// Hands a finished directory's totals to its parent and, in a folding walk, collapses
        /// it when `DiskTree.build` would fold it. Entries count as the tree counts them: a
        /// directory is a node only when it holds bytes, and then it is itself plus its files.
        private mutating func finish(_ frame: Frame) {
            guard let start = frame.start, let below = frame.below, let belowEntries = frame.belowEntries,
                  !cursor.stack.isEmpty else { return }
            let bytes = frame.own &+ below
            let entries: UInt32 = bytes == 0 ? 0 : (frame.own > 0 ? frame.files ?? 0 : 0) &+ 1 &+ belowEntries
            let parent = cursor.stack.count - 1
            if cursor.stack[parent].below != nil {
                cursor.stack[parent].below = (cursor.stack[parent].below ?? 0) &+ bytes
                cursor.stack[parent].belowEntries = (cursor.stack[parent].belowEntries ?? 0) &+ entries
            }
            guard folds, bytes > 0, bytes < DiskTree.foldBytes, entries <= DiskTree.foldEntries,
                  start >= sealed, observations.count - start > 1 || observations.last?.directory != frame.path
            else { return }
            observations.removeSubrange(start...)
            observations.append(DirectoryObservation(directory: frame.path, bytes: bytes, files: entries - 1))
        }
    }
}

public enum VolumeMount {
    /// The file system holding `path`, without the mount-point string `containing` builds. The
    /// census asks this of every directory it enters.
    public static func id(of path: String) -> VolumeID? {
        var info = statfs()
        guard statfs(path, &info) == 0 else { return nil }
        return VolumeID(a: info.f_fsid.val.0, b: info.f_fsid.val.1)
    }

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
    /// Directories it may not open are left out of a listing, not reported as blocked: they
    /// are skipped on purpose (privacy-protected folders, volumes that would raise a prompt).
    let access: PathAccess

    init(access: PathAccess = PathAccess(home: NSHomeDirectory())) {
        self.access = access
    }

    func volumeID(_ path: String) -> VolumeID? {
        VolumeMount.id(of: path)
    }

    func exists(_ path: String) -> Bool {
        // Not asked about is not touched: a path that may not be opened is taken to exist.
        guard access.permits(path) else { return true }
        var info = stat()
        return lstat(path, &info) == 0 || errno != ENOENT
    }

    /// One `getattrlistbulk` pass over the directory (section 16.2): names, types, inode, link
    /// count and allocated size in one call per buffer, with no per-file `lstat` and no URL
    /// objects. The disk tree re-lists directories with it continuously, so its cost is the
    /// tree's cost. Symbolic links are skipped. Nil means the directory could not be read.
    func readDir(_ path: String) -> [VolumeEntry]? {
        guard access.permits(path) else { return nil }
        let fd = open(path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.commonattr = attrgroup_t(bitPattern: Int32(bitPattern: UInt32(ATTR_CMN_RETURNED_ATTRS)))
            | attrgroup_t(ATTR_CMN_NAME | ATTR_CMN_ERROR | ATTR_CMN_OBJTYPE | ATTR_CMN_FILEID)
        request.fileattr = attrgroup_t(ATTR_FILE_LINKCOUNT | ATTR_FILE_ALLOCSIZE)
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: OSVolumeFS.bulkBuffer, alignment: 8)
        defer { buffer.deallocate() }
        var entries: [VolumeEntry] = []
        while true {
            let count = getattrlistbulk(fd, &request, buffer, OSVolumeFS.bulkBuffer, 0)
            // A failure part way through would understate the directory: report it unread.
            if count < 0 { return nil }
            if count == 0 { break }
            var entry = buffer
            for _ in 0..<count {
                let length = Int(entry.loadUnaligned(as: UInt32.self))
                var field = entry + MemoryLayout<UInt32>.size
                let returned = field.loadUnaligned(as: attribute_set_t.self)
                field += MemoryLayout<attribute_set_t>.size
                var failed = false
                if returned.commonattr & attrgroup_t(ATTR_CMN_ERROR) != 0 {
                    failed = field.loadUnaligned(as: UInt32.self) != 0
                    field += MemoryLayout<UInt32>.size
                }
                var name = ""
                if returned.commonattr & attrgroup_t(ATTR_CMN_NAME) != 0 {
                    let reference = field.loadUnaligned(as: attrreference_t.self)
                    name = String(cString: (field + Int(reference.attr_dataoffset)).assumingMemoryBound(to: CChar.self))
                    field += MemoryLayout<attrreference_t>.size
                }
                var type = UInt32(VNON.rawValue)
                if returned.commonattr & attrgroup_t(ATTR_CMN_OBJTYPE) != 0 {
                    type = field.loadUnaligned(as: UInt32.self)
                    field += MemoryLayout<UInt32>.size
                }
                var inode: UInt64 = 0
                if returned.commonattr & attrgroup_t(ATTR_CMN_FILEID) != 0 {
                    inode = field.loadUnaligned(as: UInt64.self)
                    field += MemoryLayout<UInt64>.size
                }
                var links: UInt32 = 1
                if returned.fileattr & attrgroup_t(ATTR_FILE_LINKCOUNT) != 0 {
                    links = field.loadUnaligned(as: UInt32.self)
                    field += MemoryLayout<UInt32>.size
                }
                var allocated: Int64 = 0
                if returned.fileattr & attrgroup_t(ATTR_FILE_ALLOCSIZE) != 0 {
                    allocated = field.loadUnaligned(as: Int64.self)
                }
                entry += length
                guard !failed, !name.isEmpty, name != ".", name != ".." else { continue }
                if type == UInt32(VLNK.rawValue) { continue }
                if type == UInt32(VDIR.rawValue) {
                    entries.append(VolumeEntry(name: name, bytes: 0, isDirectory: true))
                    continue
                }
                var file = VolumeEntry(name: name, bytes: UInt64(max(0, allocated)), isDirectory: false)
                if links > 1 {
                    file.hardLinkInode = ino_t(inode)
                    file.linkCount = links
                }
                entries.append(file)
            }
        }
        let prefix = path == "/" ? "/" : path + "/"
        return entries.filter { !$0.isDirectory || access.permits(prefix + $0.name) }
    }

    /// Room for a few hundred entries per `getattrlistbulk` call.
    static let bulkBuffer = 128 * 1024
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

    func restore(_ view: OccupancyView) {
        lock.lock()
        defer { lock.unlock() }
        if published.updatedAt != nil, published.tree != nil {
            // The disk tree published first (section 16.3): keep its cut, take the census header.
            published.measuredAt = view.measuredAt
            published.settledAt = view.settledAt
            published.partial = view.partial
            published.blocked = view.blocked
            published.blockedCount = view.blockedCount
            measuredAt = view.measuredAt
            partial = view.partial
            blocked = view.blocked
            blockedCount = view.blockedCount
            return
        }
        published = view
        published.scanning = false
        published.windowSeconds = 0
        if let tree = view.tree {
            published.tree = rate(tree, under: [:], window: 0)
        }
        measuredAt = view.measuredAt
        partial = view.partial
        blocked = view.blocked
        blockedCount = view.blockedCount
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

    /// A finished census, ranked from the disk tree rather than from the observations.
    public func publish(problems: OccupancyNode, largest: [String: [DirectoryLargest]], census: VolumeCensus, at: Double) {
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
            tree: problems
        )
        published.largest = largest
        published.updatedAt = at
        lock.unlock()
    }

    /// The disk tree changed since the census (section 16.3). The census header stays; the
    /// cut and the excerpts are the tree's now. Growth rates are stamped by `attach`.
    /// Returns false when nothing could be published yet: no census header and no build time.
    @discardableResult
    public func update(problems: OccupancyNode, largest: [String: [DirectoryLargest]], at: Double, builtAt: Double?) -> Bool {
        lock.lock()
        if published.measuredAt == nil {
            // Restored before the census snapshot: the tree's own build time stands in.
            guard let builtAt else {
                lock.unlock()
                return false
            }
            published.measuredAt = builtAt
            measuredAt = builtAt
        }
        published.tree = problems
        published.largest = largest
        published.updatedAt = at
        lock.unlock()
        return true
    }

    /// Recent file I/O under the directories already published. Does not rebuild the census.
    public func attach(growth rows: [DirectoryObservation], windowSeconds: Double) {
        lock.lock()
        growth = rows
        window = windowSeconds
        let base = published
        lock.unlock()
        guard base.measuredAt != nil, let existing = base.tree else { return }
        let stamped = rate(existing, under: OccupancyTree.sums(rows), window: windowSeconds)
        lock.lock()
        guard published.measuredAt == base.measuredAt, published.updatedAt == base.updatedAt else {
            lock.unlock()
            return
        }
        published.windowSeconds = windowSeconds
        published.tree = stamped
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
            children: node.children.map { stamp($0, growth: growth, window: window) },
            childCount: node.childCount
        )
    }

    /// Each row's bytes added to the row's directory and every ancestor: one pass, so stamping
    /// a tree is a lookup per node rather than a scan of every row.
    static func sums(_ rows: [DirectoryObservation]) -> [String: UInt64] {
        var out: [String: UInt64] = [:]
        for row in rows {
            var path = row.directory
            while true {
                out[path, default: 0] &+= row.bytes
                if path == "/" || path.isEmpty { break }
                path = (path as NSString).deletingLastPathComponent
            }
        }
        return out
    }

    /// Same prefix sum as `stamp`, on the tree that is already published.
    private func rate(_ node: OccupancyNode, under sums: [String: UInt64], window: Double) -> OccupancyNode {
        let io = sums[node.path] ?? 0
        let perSec = window > 0 ? Double(io) / window : 0
        return OccupancyNode(
            path: node.path,
            bytes: node.bytes,
            share: node.share,
            bytesPerSec: perSec,
            children: node.children.map { rate($0, under: sums, window: window) },
            childCount: node.childCount
        )
    }
}

/// Walks the home volume on a background thread and publishes into `OccupancyTree`.
/// Reuses its last census on start, then walks daily or when disk pressure worsens (🎯T11).
/// The menu bar does not walk.
///
/// The walker is in one phase at a time, and the census's `scanning` is that phase: true
/// exactly while `walking`. What it owes is a desired freshness: the daily census is due at a
/// time, and a request asks for one sooner. `CensusStore` checkpoints let a stopped walk resume.
public final class OccupancyWalker: @unchecked Sendable {
    public enum Phase: Equatable, Sendable {
        /// Waiting until a census is owed.
        case idle
        case walking
        /// Asked to stop. The walk, if any, ends at its next directory without publishing.
        case stopping
    }

    /// The census the walker owes. The daily one is due at `due`; `request` asks for one now,
    /// and is dropped when taken within `requestGap` of the last walk's start.
    struct Freshness {
        var due: Date
        var request: String?
        /// How soon after the last walk started this request may start another, if not `requestGap`.
        var gap: TimeInterval?

        /// One slot. A longer gap does not replace a shorter one already waiting: a forecast
        /// must not impose its wait on a disk-tree request. Returns whether this offer is now pending.
        mutating func offer(reason: String, gap: TimeInterval?, defaultGap: TimeInterval) -> Bool {
            let incoming = gap ?? defaultGap
            if request != nil, incoming > (self.gap ?? defaultGap) { return false }
            request = reason
            self.gap = gap
            return true
        }

        /// Drops the pending request and the gap it carried. A walk that starts for another
        /// reason (the daily one, a resume) must not leave the forecast's gap behind.
        mutating func clearRequest() {
            request = nil
            gap = nil
        }

        /// Takes the pending request and always clears its gap. Nil when nothing is waiting,
        /// or the gap since `lastStarted` has not elapsed.
        mutating func take(lastStarted: Date?, now: Date, defaultGap: TimeInterval) -> String? {
            guard let reason = request else {
                gap = nil
                return nil
            }
            let wait = gap ?? defaultGap
            request = nil
            gap = nil
            if let last = lastStarted, now.timeIntervalSince(last) < wait { return nil }
            return reason
        }
    }

    public static let interval: TimeInterval = 24 * 60 * 60
    static let checkpointSeconds: TimeInterval = 30
    /// A requested walk starts at most this long after the previous one started.
    public nonisolated(unsafe) static var requestGap: TimeInterval = 30 * 60
    /// The same for a walk the disk forecast asks for. The forecast flaps with every write
    /// burst and a walk costs minutes of CPU and millions of reads, so it buys at most a few a
    /// day, and the disk tree's event stream keeps the facts current between them (🎯T76).
    public nonisolated(unsafe) static var forecastGap: TimeInterval = 6 * 60 * 60
    /// The share of one core a walk may use, averaged over its slices. A walk that has used
    /// `cpu` seconds in a slice rests until `cpu / coreShare` seconds have passed, so the
    /// walker cannot occupy a core however long the volume takes, and a long census is a
    /// small, steady load rather than a core held for half an hour (🎯T76).
    public nonisolated(unsafe) static var coreShare = 0.25
    /// Thread CPU a walk takes between rests.
    static let sliceCPUSeconds = 0.05
    /// The longest an idle walker sleeps before it looks at the clock again.
    private static let idleSeconds: TimeInterval = 60

    private let tree: OccupancyTree
    private let root: String
    private let volumeID: VolumeID
    private let fs: VolumeFS
    private let store: CensusStore?
    private let checkpointSeconds: TimeInterval
    private let requestGap: TimeInterval
    private let coreShare: Double
    /// Guards `state`, `wanted` and `lastStarted`, and wakes an idle walker.
    private let condition = NSCondition()
    private var state = Phase.idle
    private var wanted = Freshness(due: .distantPast)
    private var lastStarted: Date?
    private let completion = DispatchGroup()
    /// Receives each finished census instead of the observation ranking: the disk tree
    /// (section 16) builds from it and publishes. Set before `start`.
    public var onCensus: (@Sendable (VolumeCensus, Date, Double) -> Void)?
    /// Told when a walk starts or resumes, with the walk's original start.
    public var onWalkStart: (@Sendable (Date) -> Void)?
    /// The duty cycle's wall clock, and its rest. A test replaces both to check the cycle
    /// itself: on a host with no core to spare, the waits for a core cover the rests, and no
    /// wall clock can tell a walk that rests from one that never does. Set before `start`.
    var uptime: @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    var resting: (@Sendable (TimeInterval) -> Void)?

    public convenience init(tree: OccupancyTree, root: String, volumeID: VolumeID, cacheDirectory: URL? = nil) {
        self.init(tree: tree, root: root, volumeID: volumeID, fs: OSVolumeFS(), cacheDirectory: cacheDirectory)
    }

    init(tree: OccupancyTree, root: String, volumeID: VolumeID, fs: VolumeFS, cacheDirectory: URL?,
         checkpointSeconds: TimeInterval = OccupancyWalker.checkpointSeconds,
         requestGap: TimeInterval = OccupancyWalker.requestGap,
         coreShare: Double = OccupancyWalker.coreShare) {
        self.tree = tree
        self.root = root
        self.volumeID = volumeID
        self.fs = fs
        self.store = cacheDirectory.map { CensusStore(directory: $0, identity: .init(root: root, volume: volumeID)) }
        self.checkpointSeconds = checkpointSeconds
        self.requestGap = requestGap
        self.coreShare = coreShare
    }

    public var phase: Phase {
        condition.lock()
        defer { condition.unlock() }
        return state
    }

    public func start() {
        completion.enter()
        let thread = Thread { [weak self, completion] in
            defer { completion.leave() }
            self?.loop()
        }
        thread.name = "loadmon-volume"
        thread.qualityOfService = .utility
        thread.start()
    }

    /// Stops for good. The census stops scanning at once, even while a volume read is stuck.
    public func stop() {
        condition.lock()
        enter(.stopping)
        condition.unlock()
    }

    /// Give a cooperative stop time to save its latest chunk, but let launchd
    /// finish stopping even when a volume read is stuck. True when the walker finished.
    @discardableResult
    public func waitForStop(seconds: TimeInterval = 2) -> Bool {
        completion.wait(timeout: .now() + seconds) == .success
    }

    /// Asks for a walk now. Ignored while one runs or within `gap` (default `requestGap`) of the
    /// last start: the census then is fresh enough, and a walk costs minutes of disk. A request
    /// the disk forecast makes passes `forecastGap`, because that signal is noisy (🎯T76).
    public func request(reason: String, gap: TimeInterval? = nil) {
        condition.lock()
        if wanted.offer(reason: reason, gap: gap, defaultGap: requestGap) {
            condition.broadcast()
        }
        condition.unlock()
    }

    /// Called with `condition` held. The only place the phase changes, so `scanning` follows it.
    private func enter(_ next: Phase) {
        guard state != .stopping else { return }
        state = next
        tree.setScanning(next == .walking)
        condition.broadcast()
    }

    private var isStopping: Bool {
        condition.lock()
        defer { condition.unlock() }
        return state == .stopping
    }

    /// Called with `condition` held.
    private func takeRequest() -> String? {
        let pending = wanted.request
        let gap = wanted.gap ?? requestGap
        let now = Date()
        let age = lastStarted.map { now.timeIntervalSince($0) }
        guard let reason = wanted.take(lastStarted: lastStarted, now: now, defaultGap: requestGap) else {
            if pending != nil, let age, age < gap {
                fputs("loadmon: volume census not repeated for \(pending!): the last one started \(Int(age)) s ago, and this reason waits \(Int(gap)) s\n", stderr)
            }
            return nil
        }
        return reason
    }

    /// Waits, idle, until a census is owed: a walk to resume, the daily one, or a request taken
    /// outside `requestGap`. Enters `walking` and returns why, or nil once stopping.
    private func awaitWalk(resuming: Bool, scheduled: String) -> String? {
        condition.lock()
        defer { condition.unlock() }
        while state != .stopping {
            if resuming || Date() >= wanted.due {
                enter(.walking)
                return scheduled
            }
            if let asked = takeRequest() {
                enter(.walking)
                return asked
            }
            _ = condition.wait(until: min(wanted.due, Date().addingTimeInterval(Self.idleSeconds)))
        }
        return nil
    }

    private func loop() {
        // A full-volume walk is large. Keep it behind interactive reads and the menu.
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        let snapshot: CensusStore.Snapshot?
        do {
            snapshot = try store?.loadSnapshot()
        } catch {
            snapshot = nil
            fputs("loadmon: cannot restore census: \(error)\n", stderr)
        }
        condition.lock()
        wanted.due = Date()
        if let snapshot, let measuredAt = snapshot.view.measuredAt {
            tree.restore(snapshot.view)
            lastStarted = snapshot.startedAt
            wanted.due = Date(timeIntervalSince1970: measuredAt).addingTimeInterval(Self.interval)
            fputs("loadmon: restored volume census\n", stderr)
        }
        condition.unlock()
        var resume: CensusStore.Walk?
        do {
            resume = try store?.loadWalk(completed: snapshot?.walkID)
        } catch {
            fputs("loadmon: cannot resume census: \(error)\n", stderr)
        }
        var scheduled = snapshot == nil ? "start" : "daily"
        if resume != nil { scheduled = "resume" }
        while let reason = awaitWalk(resuming: resume != nil, scheduled: scheduled) {
            fputs("loadmon: volume census started (\(reason))\n", stderr)
            guard let completed = walk(resuming: &resume) else { break }
            // The observations are freed when walk returns. Keep the published
            // result once that work has settled.
            let settled = Date().timeIntervalSince1970
            tree.setSettled(settled)
            let view = tree.view()
            do {
                try store?.saveSnapshot(view, walkID: completed.id, startedAt: completed.startedAt)
            } catch {
                fputs("loadmon: cannot save census: \(error)\n", stderr)
            }
            fputs(String(format: "loadmon: volume census settled %.1f s after it was published\n",
                         settled - (view.measuredAt ?? settled)), stderr)
            condition.lock()
            wanted.due = Date(timeIntervalSince1970: view.measuredAt ?? settled).addingTimeInterval(Self.interval)
            enter(.idle)
            condition.unlock()
            scheduled = "daily"
        }
    }

    private func walk(resuming resume: inout CensusStore.Walk?) -> (id: UUID, startedAt: Date)? {
        var cache = store
        if resume == nil {
            do {
                try cache?.clearProgress()
            } catch {
                cache = nil
                fputs("loadmon: cannot reset census progress: \(error)\n", stderr)
            }
        }
        var walk = resume ?? CensusStore.Walk(startedAt: Date(), progress: VolumeWalk.Progress(root: root))
        walk.progress.folds = onCensus != nil
        resume = nil
        onWalkStart?(walk.startedAt)
        condition.lock()
        lastStarted = walk.startedAt
        wanted.clearRequest()
        condition.unlock()
        var nextCheckpoint = ProcessInfo.processInfo.systemUptime + checkpointSeconds
        var slice = Slice(uptime: uptime)
        while !isStopping, walk.progress.advance(volumeID: volumeID, fs: fs) {
            if cache != nil, ProcessInfo.processInfo.systemUptime >= nextCheckpoint {
                checkpoint(&walk, cache: cache)
                nextCheckpoint = ProcessInfo.processInfo.systemUptime + checkpointSeconds
            }
            if let rest = slice.rest(share: coreShare) {
                if let resting { resting(rest) } else { sleep(rest) }
            }
        }
        // The final cursor is also useful if shutdown interrupts ranking.
        checkpoint(&walk, cache: cache)
        // A cancelled walk does not publish. `stop` already cleared `scanning`.
        if isStopping { return nil }
        let census = walk.progress.census
        if let onCensus {
            onCensus(census, walk.startedAt, Date().timeIntervalSince1970)
        } else {
            tree.replace(census: census, at: Date().timeIntervalSince1970)
        }
        let bytes = census.observations.reduce(UInt64(0)) { $0 + $1.bytes }
        let duration = Date().timeIntervalSince(walk.startedAt)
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
        return (walk.id, walk.startedAt)
    }

    /// Thread CPU and wall time since the last rest, so a walk can be held to `coreShare`.
    struct Slice {
        private let uptime: @Sendable () -> TimeInterval
        private var cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        private var wall: TimeInterval

        init(uptime: @escaping @Sendable () -> TimeInterval) {
            self.uptime = uptime
            wall = uptime()
        }

        /// How long to rest now, once a slice has used `sliceCPUSeconds` of CPU; nil while it has not.
        /// The slice then starts over from the end of the rest.
        mutating func rest(share: Double) -> TimeInterval? {
            let used = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpu) / 1e9
            guard share < 1, used >= OccupancyWalker.sliceCPUSeconds else { return nil }
            let elapsed = uptime() - wall
            let owed = DiskTreeKeeper.pause(afterCPU: used, wall: elapsed, share: share)
            cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            wall = uptime() + owed
            return owed > 0 ? owed : nil
        }
    }

    /// Rests for `seconds`, or until the walker is told to stop.
    private func sleep(_ seconds: TimeInterval) {
        let until = Date().addingTimeInterval(seconds)
        condition.lock()
        defer { condition.unlock() }
        while state != .stopping, Date() < until {
            _ = condition.wait(until: until)
        }
    }

    private func checkpoint(_ walk: inout CensusStore.Walk, cache: CensusStore?) {
        do {
            try cache?.checkpoint(&walk)
        } catch {
            fputs("loadmon: cannot checkpoint census: \(error)\n", stderr)
        }
    }
}
