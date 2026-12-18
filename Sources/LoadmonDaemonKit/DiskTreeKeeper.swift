// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import CoreServices
import Darwin
import Foundation
import LoadmonKit

/// Keeps the disk tree current (section 16.3). A census walk builds it; an FSEvents stream on
/// the census root, directory events only, names each directory that changed; a worker re-lists
/// that one directory (or re-walks a folded leaf) and carries the change to every ancestor.
/// Every change is also charged to `DiskGrowth`, which answers `/v1/directories/growth`.
/// The tree is saved on shutdown and once a day with the last event id applied, so a restart
/// resumes the stream instead of walking the volume again. No root privilege is needed.
public final class DiskTreeKeeper: @unchecked Sendable {
    public static let latencySeconds = 10.0
    public static let relistsPerSecond = 200
    /// Of each pass, this many directories are taken newest event first, so a write now is not
    /// queued behind a backlog; the rest are taken oldest first, so nothing waits for ever.
    public static let newestPerPass = 150
    /// A directory re-listed within this many seconds counts as busy and waits behind quiet ones.
    public static let recentSeconds = 600.0
    /// One directory is re-listed at most once in this many seconds; later events wait.
    public static let relistGapSeconds = 60.0
    /// More pending directories than this and the queue is dropped for a re-walk of their ancestors.
    public static let pendingLimit = 50_000
    /// An overflowing queue is reduced to at most this many ancestors to re-walk.
    public static let overflowAncestors = 64
    /// A re-list walks at most this many child directories the tree has not seen.
    public static let newChildWalks = 64
    /// Directories walked and found empty are remembered, up to this many, so a parent's re-list
    /// does not walk them again.
    public static let emptyMemo = 100_000
    public static let publishSeconds = 60.0
    /// The census excerpts (the largest directories by size alone) are re-ranked this often:
    /// ranking them visits most of the tree.
    public static let largestSeconds = 600.0
    public static let saveSeconds = 24 * 3600.0
    public static let idleSeconds = 0.5
    /// A re-walk that takes longer than this is logged with its path.
    public static let slowWalkSeconds = 5.0
    /// Dropped events for the whole volume are logged at most this often.
    public static let dropLogSeconds = 3600.0
    /// A stream is re-opened to replay events fseventsd dropped at most this often (🎯T2.12).
    /// Under a heavy build it drops many times a minute; each replay covers every drop before it.
    public static let replayGapSeconds = 60.0
    /// A re-list that cost `c` seconds of CPU waits at least `c` times this before the next.
    public static let costGapFactor = 100.0
    /// Each worker thread sleeps enough that its CPU stays under this share of one core.
    public static let workerCoreShare = 0.05
    /// A re-list pass or a re-walk slice stops once it has used this much CPU, so the sleep
    /// that keeps the share is seconds, not minutes, and a fresh event waits behind little.
    public static let passCPUSeconds = 0.25
    /// A single re-list or leaf re-walk slower than this is logged with its path.
    public static let slowListSeconds = 1.0
    /// The daily trend's change ranking keeps at most this many directories between snapshots.
    public static let dayPaths = 50_000
    public static let secondsPerDay = 86_400.0

    public struct Stats: Sendable {
        public var events = 0
        public var relists = 0
        public var walks = 0
        public var overflows = 0
        /// Must-scan events for the whole volume: FSEvents dropped events.
        public var rootDrops = 0
        /// Of `rootDrops`, those the kernel made. fseventsd never saw those events, so its
        /// history cannot give them back; a replay still recovers what it did record.
        public var kernelDrops = 0
        /// Streams re-opened from the last event before a drop, so fseventsd's history gives
        /// back what was dropped, and how many of those replays reached the end of the history.
        public var replays = 0
        public var repairs = 0
        /// For the last finished replay, seconds from the first drop it covered to the end of
        /// its history: from then on every dropped directory is queued like any other event.
        public var repairSeconds: Double?
        /// When the oldest drop not yet covered by a finished replay happened.
        public var unrepairedSince: Double?
        public var callbackNs: UInt64 = 0
        public var workerNs: UInt64 = 0
        /// The part of `workerNs` spent re-ranking the published cut and excerpts.
        public var publishNs: UInt64 = 0
        public var publishes = 0
        /// Worker CPU by kind of work: a directory re-listed, a directory the tree did not
        /// hold walked, a folded leaf re-walked, a whole subtree re-walked.
        public var costNs: [String: UInt64] = [:]
        public var counts: [String: Int] = [:]
        public var restored = false
        public var builtAt: Double?
        public var savedAt: Double?
        public var savedBytes = 0
        public var eventID: UInt64 = 0
    }

    /// What the FSEvents callback leaves for the workers. Directories are merged as they
    /// arrive, so a burst or a replayed history costs one entry per directory, not per event.
    /// Drops are judged here, in delivery order: a drop loses the events between the last one
    /// delivered before it and itself.
    struct Inbox {
        var paths: [String: (first: UInt64, last: UInt64, flags: UInt32)] = [:]
        var events = 0
        var ns: UInt64 = 0
        /// The latest id this stream delivered with nothing dropped since it opened, or since
        /// the replay that covers the drops before it.
        var good: UInt64 = 0
        /// The highest id seen before this stream opened. A drop at or below it, delivered
        /// before the history is done, is a record of an old one and is not replayed again.
        var seen: UInt64 = 0
        var historyDone = false
        /// The stream's good id at its first drop since the last pass.
        var dropFrom: UInt64?
        var drops = 0
        var kernelDrops = 0
        var wrapped = false

        static let dropFlags = UInt32(kFSEventStreamEventFlagUserDropped | kFSEventStreamEventFlagKernelDropped)

        mutating func take(_ path: String, flags: UInt32, id: UInt64) {
            events += 1
            if flags & UInt32(kFSEventStreamEventFlagHistoryDone) != 0 {
                historyDone = true
                return
            }
            if flags & UInt32(kFSEventStreamEventFlagEventIdsWrapped) != 0 { wrapped = true }
            if flags & Inbox.dropFlags != 0 {
                if !historyDone, id != 0, id <= seen { return }
                drops += 1
                if flags & UInt32(kFSEventStreamEventFlagKernelDropped) != 0 { kernelDrops += 1 }
                dropFrom = min(dropFrom ?? good, good)
                return
            }
            good = max(good, id)
            if let known = paths[path] {
                paths[path] = (min(known.first, id), max(known.last, id), known.flags | flags)
            } else {
                paths[path] = (id, id, flags)
            }
        }

        /// A new stream starts delivering after `from`.
        mutating func restart(from: UInt64) {
            seen = max(seen, good)
            good = from
            historyDone = false
            dropFrom = nil
        }
    }

    public let root: String
    let realRoot: String
    let mount: String
    let volumeID: VolumeID
    let fs: VolumeFS
    let occupancy: OccupancyTree
    let store: DiskTreeStore?
    /// Tests drive `enqueue` themselves and run without a stream.
    let watchesEvents: Bool

    private let lock = NSLock()
    private var tree: DiskTree?
    private var generation = 0
    private var growth = DiskGrowth()
    /// Directories to re-list, with the first event id not yet applied (what a save resumes from).
    private var pending: [String: UInt64] = [:]
    /// The latest event id seen for each pending directory, which orders the work.
    private var latest: [String: UInt64] = [:]
    private var deferred: [String: (due: Double, id: UInt64)] = [:]
    private var rewalk: [String: UInt64] = [:]
    /// Re-walks in progress, so a save resumes from before them.
    private var walking: [String: UInt64] = [:]
    /// The subtree re-walk a slice has not finished. The tree is replaced only when it finishes.
    private var openSubtree: OpenSubtree?
    /// When each recently re-listed directory may be re-listed again.
    private var nextList: [String: Double] = [:]
    /// When each directory was last re-listed, kept `recentSeconds`, to put quiet ones first.
    private var recentlyListed: [String: Double] = [:]
    private var empty = Set<String>()
    private var dayDelta: [String: Int64] = [:]
    private var lastEventID: UInt64 = 0
    private let inboxLock = NSLock()
    private var inbox = Inbox()
    /// Where a replay must start: the last event before the oldest drop not yet replayed.
    private var repairFrom: UInt64?
    private var repairSince: Double?
    /// The replay in progress, until its stream says the history is done.
    private var replaying: (from: UInt64, since: Double)?
    private var lastReplay = -Double.infinity
    private var lastDropLog = -Double.infinity
    private var lastLargest = 0.0
    private var largest: [String: [DirectoryLargest]] = [:]
    private var dirty = false
    private var lastPublish = 0.0
    private var lastSave = 0.0
    private var trendDay: Int64?
    private var stats = Stats()
    private var stopped = false
    private var stream: FSEventStreamRef?
    private let streamQueue = DispatchQueue(label: "com.marcelocantos.loadmon.disktree", qos: .utility)
    private let finished = DispatchGroup()
    private var walkRequest: (@Sendable (String) -> Void)?
    private var trendSink: (@Sendable (Int64, [(path: String, bytes: UInt64)]) -> Void)?

    public init(root: String, mount: String, volumeID: VolumeID, occupancy: OccupancyTree, storeDirectory: URL?,
                watchesEvents: Bool = true) {
        self.root = root
        self.realRoot = Self.resolved(root)
        self.mount = mount
        self.volumeID = volumeID
        self.fs = OSVolumeFS()
        self.occupancy = occupancy
        self.store = storeDirectory.map { DiskTreeStore(directory: $0, root: root, volume: volumeID) }
        self.watchesEvents = watchesEvents
    }

    init(root: String, mount: String, volumeID: VolumeID, fs: VolumeFS, occupancy: OccupancyTree, storeDirectory: URL?) {
        self.root = root
        self.realRoot = Self.resolved(root)
        self.mount = mount
        self.volumeID = volumeID
        self.fs = fs
        self.occupancy = occupancy
        self.store = storeDirectory.map { DiskTreeStore(directory: $0, root: root, volume: volumeID) }
        self.watchesEvents = false
    }

    /// Called when no stored tree can be resumed, so the walker starts a census now.
    public func onWalkNeeded(_ call: @escaping @Sendable (String) -> Void) {
        lock.lock()
        walkRequest = call
        lock.unlock()
    }

    /// Called once a day with that day's trend rows (section 16.4).
    public func onTrend(lastStoredDay: Int64?, _ call: @escaping @Sendable (Int64, [(path: String, bytes: UInt64)]) -> Void) {
        lock.lock()
        trendDay = lastStoredDay
        trendSink = call
        lock.unlock()
    }

    public var currentStats: Stats {
        lock.lock()
        defer { lock.unlock() }
        var out = stats
        out.eventID = lastEventID
        out.unrepairedSince = repairSince ?? replaying?.since
        return out
    }

    /// The tree's node count and bytes, and how many directories wait to be re-listed.
    public var size: (nodes: Int, bytes: UInt64, pending: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let tree else { return nil }
        return (tree.nodeCount, tree.totalBytes, pending.count + deferred.count + rewalk.count)
    }

    public var hasTree: Bool {
        lock.lock()
        defer { lock.unlock() }
        return tree != nil
    }

    // MARK: Lifecycle

    /// Restores the saved tree and resumes its stream, or asks for a walk.
    public func start() {
        var restored = false
        do {
            if let (saved, meta) = try store?.load() {
                if let reason = resumeRefusal(meta) {
                    fputs("loadmon: disk tree not resumed: \(reason)\n", stderr)
                } else {
                    install(saved, since: meta.eventID, at: Date().timeIntervalSince1970)
                    lock.lock()
                    stats.restored = true
                    stats.savedAt = meta.savedAt
                    stats.builtAt = meta.builtAt
                    lastSave = meta.savedAt
                    lock.unlock()
                    restored = true
                    fputs("loadmon: disk tree restored: \(saved.nodeCount) nodes, \(saved.totalBytes) bytes, resuming events after \(meta.eventID)\n", stderr)
                }
            }
        } catch {
            fputs("loadmon: cannot restore disk tree: \(error)\n", stderr)
        }
        if !restored {
            lock.lock()
            let request = walkRequest
            lock.unlock()
            request?("no disk tree")
        }
        // Re-lists and whole-subtree re-walks run on separate threads: a re-walk can take
        // minutes, and the directories behind it must not wait that long to show growth.
        for (name, walks) in [("loadmon-disktree", false), ("loadmon-disktree-walk", true)] {
            finished.enter()
            let thread = Thread { [weak self, finished] in
                defer { finished.leave() }
                self?.work(walks: walks)
            }
            thread.name = name
            thread.qualityOfService = .utility
            thread.start()
        }
    }

    /// Stops the stream and the worker and saves the tree with the last event applied.
    public func stop() {
        lock.lock()
        stopped = true
        let current = stream
        stream = nil
        lock.unlock()
        if let current { close(current) }
        _ = finished.wait(timeout: .now() + 2)
        save(now: Date().timeIntervalSince1970)
    }

    private func resumeRefusal(_ meta: DiskTreeStore.Meta) -> String? {
        guard watchesEvents else { return nil }
        guard let uuid = Self.volumeUUID(root) else { return "the volume has no FSEvents identity" }
        if uuid != meta.volumeUUID { return "the volume's event store changed" }
        if meta.eventID == 0 { return "no event id was saved" }
        if meta.eventID > FSEventsGetCurrentEventId() { return "the saved event id is ahead of the volume's" }
        return nil
    }

    static func volumeUUID(_ path: String) -> String? {
        var info = stat()
        guard stat(path, &info) == 0, let uuid = FSEventsCopyUUIDForDevice(info.st_dev) else { return nil }
        return CFUUIDCreateString(nil, uuid) as String?
    }

    /// A walk began (or resumed). The volume's event id then is kept with the walk's start, so
    /// the tree it builds replays everything that changed while it walked. A resumed walk keeps
    /// the id its first start recorded. `FSEventsGetLastEventIdForDeviceBeforeTime` would answer
    /// this from the start time alone, but it returns 0 on this host (checked 2026-12-07), and
    /// a stream started from 0 replays the volume's whole history.
    public func walkStarted(_ startedAt: Date) {
        guard watchesEvents, let store else { return }
        if let known = store.walkStart(), known.matches(startedAt) { return }
        do {
            try store.saveWalkStart(.init(startedAt: startedAt.timeIntervalSince1970, eventID: FSEventsGetCurrentEventId()))
        } catch {
            fputs("loadmon: cannot record the disk walk's event id: \(error)\n", stderr)
        }
    }

    /// A finished census replaces the tree. Called on the walker's thread.
    public func censusFinished(_ census: VolumeCensus, startedAt: Date, at: Double) {
        autoreleasepool { finishCensus(census, startedAt: startedAt, at: at) }
    }

    private func finishCensus(_ census: VolumeCensus, startedAt: Date, at: Double) {
        let built = DiskTree.build(root: root, observations: census.observations)
        var since: UInt64?
        if watchesEvents, let known = store?.walkStart(), known.matches(startedAt), known.eventID > 0 {
            since = known.eventID
        } else if watchesEvents {
            fputs("loadmon: disk tree: no event id for this walk's start; changes made during it wait for the next walk\n", stderr)
        }
        install(built, since: since, at: at)
        lock.lock()
        stats.builtAt = at
        lock.unlock()
        let view = publishable(now: at)
        if let view {
            occupancy.publish(problems: view.problems, largest: view.largest, census: census, at: at)
            occupancy.attach(growth: view.growth, windowSeconds: view.window)
        }
        fputs("loadmon: disk tree built: \(built.nodeCount) nodes, \(built.totalBytes) bytes, events from \(since.map(String.init) ?? "now")\n", stderr)
        save(now: at)
    }

    func install(_ next: DiskTree, since: UInt64?, at: Double) {
        lock.lock()
        let old = stream
        stream = nil
        lock.unlock()
        if let old { close(old) }
        // The new stream replays from `since`; what the old one left in the inbox is stale.
        let start = since ?? (watchesEvents ? FSEventsGetCurrentEventId() : 0)
        inboxLock.lock()
        inbox.paths = [:]
        inbox.restart(from: start)
        inboxLock.unlock()
        lock.lock()
        tree = next
        repairFrom = nil
        repairSince = nil
        replaying = nil
        generation += 1
        pending = [:]
        latest = [:]
        deferred = [:]
        rewalk = [:]
        walking = [:]
        lastLargest = 0
        nextList = [:]
        recentlyListed = [:]
        empty = []
        dirty = true
        growth.start(at: at)
        if let since { lastEventID = max(lastEventID, since) }
        // Never save 0: a stream started from 0 replays the volume's whole history.
        if watchesEvents { lastEventID = max(lastEventID, since ?? FSEventsGetCurrentEventId()) }
        let stopping = stopped
        lock.unlock()
        guard watchesEvents, !stopping else { return }
        let started = openStream(since: since)
        lock.lock()
        stream = started
        lock.unlock()
    }

    // MARK: Events

    private func openStream(since: UInt64?) -> FSEventStreamRef? {
        let context = Unmanaged.passUnretained(self).toOpaque()
        var streamContext = FSEventStreamContext(version: 0, info: context, retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, flags, ids in
            guard let info else { return }
            let keeper = Unmanaged<DiskTreeKeeper>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self)
            var batch: [(String, UInt32, UInt64)] = []
            batch.reserveCapacity(count)
            for index in 0..<count {
                guard let path = list[index] as? String else { continue }
                batch.append((path, flags[index], ids[index]))
            }
            keeper.received(batch)
        }
        // Directory events, not file events. The daemon's own writes are kept: they change the disk too.
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes)
        let start = since.map { FSEventStreamEventId($0) } ?? FSEventStreamEventId(kFSEventStreamEventIdSinceNow)
        guard let created = FSEventStreamCreate(nil, callback, &streamContext, [root] as CFArray, start,
                                                DiskTreeKeeper.latencySeconds, flags)
        else {
            fputs("loadmon: disk tree: cannot create the FSEvents stream\n", stderr)
            return nil
        }
        FSEventStreamSetDispatchQueue(created, streamQueue)
        guard FSEventStreamStart(created) else {
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
            fputs("loadmon: disk tree: cannot start the FSEvents stream\n", stderr)
            return nil
        }
        return created
    }

    /// Stops a stream and waits out a callback already running, so nothing it delivers lands
    /// in the inbox after the caller resets it. Never called on the stream's queue.
    private func close(_ stream: FSEventStreamRef) {
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        streamQueue.sync {}
    }

    /// FSEvents reports `/System/Volumes/Data` paths in their firmlinked form (`/Users/…`,
    /// fact R4, checked 2026-12-07). A path outside the root is tried again with the mount prefixed.
    /// A root given through a symlink (`/var/folders/…`) is reported by its real path
    /// (`/private/var/folders/…`); such a path is put back in the root's form.
    func treePath(_ eventPath: String) -> String? {
        var path = eventPath
        while path.count > 1, path.hasSuffix("/") { path.removeLast() }
        func under(_ base: String, _ candidate: String) -> String? {
            let prefix = base == "/" ? "/" : base + "/"
            guard candidate == base || candidate.hasPrefix(prefix) else { return nil }
            return root + candidate.dropFirst(base.count)
        }
        if let found = under(root, path) ?? under(realRoot, path) { return found }
        guard mount != "/", !path.hasPrefix(mount + "/") else { return nil }
        var mapped = path == "/" ? mount : mount + path
        while mapped.count > 1, mapped.hasSuffix("/") { mapped.removeLast() }
        return under(root, mapped) ?? under(realRoot, mapped)
    }

    static func resolved(_ path: String) -> String {
        guard let real = realpath(path, nil) else { return path }
        defer { free(real) }
        return String(cString: real)
    }

    /// The FSEvents callback only appends to an inbox under its own lock. Taking the tree's
    /// lock here made the callback wait behind the worker, the client's queue backed up, and
    /// fseventsd dropped events for the whole volume many times a minute.
    private func received(_ batch: [(path: String, flags: UInt32, id: UInt64)]) {
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        inboxLock.lock()
        for event in batch { inbox.take(event.path, flags: event.flags, id: event.id) }
        inbox.ns &+= clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- started
        inboxLock.unlock()
    }

    /// Moves the inbox into the queue. Called by each worker pass.
    private func absorb(now: Double) {
        inboxLock.lock()
        let paths = inbox.paths
        let events = inbox.events
        let drops = inbox.drops
        let kernelDrops = inbox.kernelDrops
        let dropFrom = inbox.dropFrom
        let historyDone = inbox.historyDone
        let wrapped = inbox.wrapped
        inbox.paths = [:]
        inbox.events = 0
        inbox.drops = 0
        inbox.kernelDrops = 0
        inbox.dropFrom = nil
        inbox.wrapped = false
        let callback = inbox.ns
        inboxLock.unlock()
        lock.lock()
        stats.callbackNs = callback
        stats.events += events
        for (eventPath, event) in paths {
            lastEventID = max(lastEventID, event.last)
            guard let path = treePath(eventPath) else { continue }
            if event.flags & UInt32(kFSEventStreamEventFlagMustScanSubDirs) != 0 {
                if path == root {
                    // A must-scan for the whole volume with no drop behind it: re-walking it
                    // would be a census (371 s here); the daily census corrects the tree.
                    stats.rootDrops += 1
                } else {
                    rewalk[path] = min(rewalk[path] ?? event.first, event.first)
                }
            } else {
                pending[path] = min(pending[path] ?? event.first, event.first)
                latest[path] = max(latest[path] ?? event.last, event.last)
            }
        }
        if let dropFrom {
            // Events were dropped for the whole volume. fseventsd keeps them in its history, so
            // a stream re-opened from the last event before the drop gives them back (checked
            // 2026-12-10: a write lost to a drop came back in the replay). Re-walking the volume
            // instead would be a census each time.
            stats.rootDrops += drops
            stats.kernelDrops += kernelDrops
            dropStamps.append(now)
            repairFrom = min(repairFrom ?? dropFrom, dropFrom)
            if repairSince == nil { repairSince = now }
            if now - lastDropLog >= DiskTreeKeeper.dropLogSeconds {
                lastDropLog = now
                let cause = kernelDrops > 0 ? "the kernel" : "fseventsd"
                fputs("loadmon: disk tree: \(cause) dropped events for the whole volume (\(stats.rootDrops) times so far, \(stats.kernelDrops) by the kernel); replaying from event \(repairFrom ?? dropFrom)\n", stderr)
            }
        }
        if historyDone, let replay = replaying {
            replaying = nil
            stats.repairs += 1
            stats.repairSeconds = now - replay.since
        }
        if pending.count > DiskTreeKeeper.pendingLimit { overflow() }
        let request = walkRequest
        lock.unlock()
        if wrapped { request?("event ids wrapped") }
    }

    /// Queues a directory as if FSEvents had named it. For tests and development. `dropped`
    /// makes it the drop fseventsd reports for the whole stream; `historyDone` the marker a
    /// stream sends when it has replayed its history.
    func enqueue(_ path: String, id: UInt64 = 0, scanSubdirectories: Bool = false, dropped: Bool = false,
                 historyDone: Bool = false) {
        var flags: UInt32 = 0
        if scanSubdirectories || dropped { flags |= UInt32(kFSEventStreamEventFlagMustScanSubDirs) }
        if dropped { flags |= UInt32(kFSEventStreamEventFlagUserDropped) }
        if historyDone { flags |= UInt32(kFSEventStreamEventFlagHistoryDone) }
        received([(path, flags, id)])
    }

    /// Re-opens the stream from the last event before the oldest unreplayed drop. Its history
    /// gives back what was dropped; events delivered twice cost one more re-list at most.
    private func replay(now: Double) {
        lock.lock()
        guard let from = repairFrom, !stopped, tree != nil, now - lastReplay >= DiskTreeKeeper.replayGapSeconds else {
            lock.unlock()
            return
        }
        let old = stream
        stream = nil
        lastReplay = now
        replaying = (from, repairSince ?? now)
        repairFrom = nil
        repairSince = nil
        stats.replays += 1
        lock.unlock()
        if let old { close(old) }
        // What the old stream delivered stays queued. Its drops after `from` are covered.
        inboxLock.lock()
        let lateDrops = inbox.drops
        let lateKernel = inbox.kernelDrops
        inbox.drops = 0
        inbox.kernelDrops = 0
        inbox.restart(from: from)
        inboxLock.unlock()
        lock.lock()
        stats.rootDrops += lateDrops
        stats.kernelDrops += lateKernel
        let stopping = stopped
        lock.unlock()
        guard watchesEvents, !stopping else { return }
        let started = openStream(since: from)
        lock.lock()
        stream = started
        if started == nil, let current = replaying {
            // Try again at the next gap.
            replaying = nil
            repairFrom = min(repairFrom ?? current.from, current.from)
            repairSince = min(repairSince ?? current.since, current.since)
        }
        lock.unlock()
    }

    /// Too many directories queued: replace them with a bounded set of ancestors to re-walk.
    /// Called under the lock.
    private func overflow() {
        stats.overflows += 1
        var firstID = UInt64.max
        var paths = Set<String>()
        for (path, id) in pending {
            paths.insert(path)
            firstID = min(firstID, id)
        }
        for (path, entry) in deferred {
            paths.insert(path)
            firstID = min(firstID, entry.id)
        }
        paths = Self.ancestors(of: paths, root: root, limit: DiskTreeKeeper.overflowAncestors)
        pending = [:]
        latest = [:]
        deferred = [:]
        for path in paths { rewalk[path] = min(rewalk[path] ?? firstID, firstID) }
        fputs("loadmon: disk tree queue overflowed; re-walking \(paths.count) directories\n", stderr)
    }

    /// The paths replaced by ancestors until at most `limit` remain, none inside another.
    static func ancestors(of paths: Set<String>, root: String, limit: Int) -> Set<String> {
        var set = paths
        while set.count > limit {
            let longest = set.map { $0.count }.max() ?? 0
            set = Set(set.map { $0.count == longest && $0 != root ? ($0 as NSString).deletingLastPathComponent : $0 })
            set = set.filter { $0 == root || $0.hasPrefix(root == "/" ? "/" : root + "/") }
            if set.isEmpty { return [root] }
        }
        let sorted = set.sorted()
        var out = Set<String>()
        var kept: [String] = []
        for path in sorted {
            if kept.contains(where: { path == $0 || path.hasPrefix($0 == "/" ? "/" : $0 + "/") }) { continue }
            kept.append(path)
            out.insert(path)
        }
        return out
    }

    /// The id to resume from: just before the oldest event not yet applied.
    private var resumeID: UInt64 {
        var oldest = UInt64.max
        for id in pending.values { oldest = min(oldest, id) }
        for entry in deferred.values { oldest = min(oldest, entry.id) }
        for id in rewalk.values { oldest = min(oldest, id) }
        for id in walking.values { oldest = min(oldest, id) }
        // Dropped events not yet replayed, or a replay whose history has not all arrived.
        if let repairFrom { oldest = min(oldest, repairFrom &+ 1) }
        if let replaying { oldest = min(oldest, replaying.from &+ 1) }
        guard oldest != UInt64.max else { return lastEventID }
        return oldest > 0 ? oldest - 1 : 0
    }

    // MARK: Worker

    /// How long a worker sleeps after a pass that used `cpu` seconds of thread CPU across
    /// `wall` seconds, so the pass and the sleep take `cpu / workerCoreShare` seconds.
    static func pause(afterCPU cpu: Double, wall: Double, share: Double = workerCoreShare) -> Double {
        let rest = cpu / share - wall
        return rest > 0 ? rest : 0
    }

    /// How much slower the workers go while fseventsd is dropping events (18 Dec 2026 feedback,
    /// item 2.3). A drop means the machine is writing faster than the stream can be read, and the
    /// walker is the thing that was competing for it: each drop in the last `dropBackoffSeconds`
    /// divides its CPU share a step further, up to `maxDropBackoff` times.
    public static let dropBackoffSeconds = 600.0
    public static let maxDropBackoff = 10.0

    static func backoff(drops: Int) -> Double { min(maxDropBackoff, 1 + Double(max(0, drops))) }

    private var dropStamps: [Double] = []

    private func currentBackoff(now: Double) -> Double {
        lock.lock()
        defer { lock.unlock() }
        dropStamps.removeAll { now - $0 > DiskTreeKeeper.dropBackoffSeconds }
        return Self.backoff(drops: dropStamps.count)
    }

    private func work(walks: Bool) {
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        while true {
            lock.lock()
            let stopping = stopped
            lock.unlock()
            if stopping { return }
            let now = Date().timeIntervalSince1970
            let cpuBefore = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
            let wallBefore = ProcessInfo.processInfo.systemUptime
            // These threads never return, so their autorelease pools never drain on their own;
            // path handling through NSString autoreleases, and without a pool per pass the
            // full-volume daemon grew from 157 to 897 MB in ten minutes.
            let worked = autoreleasepool { walks ? drainWalk(now: now) : drainLists(now: now) }
            if !worked {
                Thread.sleep(forTimeInterval: DiskTreeKeeper.idleSeconds)
                continue
            }
            // The CPU bound: a pass that used c seconds is followed by enough sleep that the
            // pass and the sleep together take c / workerCoreShare seconds.
            let cpu = Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- cpuBefore) / 1e9
            let wall = ProcessInfo.processInfo.systemUptime - wallBefore
            let rest = Self.pause(afterCPU: cpu, wall: wall, share: Self.workerCoreShare / currentBackoff(now: now))
            if rest > 0 { Thread.sleep(forTimeInterval: rest) }
        }
    }

    /// One pass of both workers, in order. For tests.
    @discardableResult
    func drainOnce(now: Double) -> Bool {
        let walked = drainWalk(now: now)
        return drainLists(now: now) || walked
    }

    /// One slice of a subtree re-walk, stopped at `passCPUSeconds` the way a re-list pass is.
    /// The tree is replaced only on the slice that finishes the walk. Returns whether there was work.
    @discardableResult
    func drainWalk(now: Double) -> Bool {
        let startedNs = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        absorb(now: now)
        if openSubtree == nil {
            if !beginSubtree(now: now, startedNs: startedNs) { return false }
            guard openSubtree != nil else { return true }
        }
        guard var open = openSubtree else { return false }
        if !fs.exists(open.path) {
            openSubtree = nil
            if open.newName == nil {
                installReplacement(open.node, path: open.path, gen: open.gen, now: now, census: nil)
            }
            chargeSubtree(startedNs: startedNs, finishedKey: open.key)
            return true
        }
        var finished = false
        while Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- startedNs) / 1e9 < DiskTreeKeeper.passCPUSeconds {
            if !open.progress.advance(volumeID: volumeID, fs: fs) {
                finished = true
                break
            }
        }
        if !finished {
            openSubtree = open
            chargeSubtree(startedNs: startedNs, finishedKey: nil)
            return true
        }
        openSubtree = nil
        if let name = open.newName {
            installNew(parent: open.node, name: name, path: open.path, gen: open.gen, now: now, census: open.progress.census)
        } else {
            let census = fs.exists(open.path) ? open.progress.census : nil
            installReplacement(open.node, path: open.path, gen: open.gen, now: now, census: census)
        }
        let took = ProcessInfo.processInfo.systemUptime - open.startedWall
        if took >= DiskTreeKeeper.slowWalkSeconds {
            fputs(String(format: "loadmon: disk tree re-walked %@ in %.1f s\n", open.key, took), stderr)
        }
        chargeSubtree(startedNs: startedNs, finishedKey: open.key)
        return true
    }

    /// A subtree listing that has not been installed. `newName` is set when the directory
    /// is not in the tree yet and `node` is the parent it will hang from.
    private struct OpenSubtree {
        var key: String
        var path: String
        var gen: Int
        var node: DiskTree.Node
        var newName: String?
        var progress: VolumeWalk.Progress
        var startedWall: Double
    }

    /// Takes the next queued subtree and starts its listing. Returns false when there was nothing to do.
    private func beginSubtree(now: Double, startedNs: UInt64) -> Bool {
        lock.lock()
        guard tree != nil, let next = rewalk.min(by: { $0.value < $1.value }) else {
            lock.unlock()
            return false
        }
        rewalk.removeValue(forKey: next.key)
        walking[next.key] = next.value
        lock.unlock()
        guard let found = lookup(next.key, id: next.value, now: now, listing: false) else {
            lock.lock()
            walking.removeValue(forKey: next.key)
            stats.workerNs &+= clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- startedNs
            lock.unlock()
            return true
        }
        let walkPath: String
        let newName: String?
        if found.folded || found.missing.isEmpty {
            walkPath = found.nodePath
            newName = nil
        } else {
            let first = found.missing[0]
            walkPath = (found.nodePath == "/" ? "" : found.nodePath) + "/" + first
            newName = String(first)
            lock.lock()
            empty.remove(walkPath)
            lock.unlock()
        }
        guard fs.exists(walkPath) else {
            if newName == nil {
                installReplacement(found.node, path: walkPath, gen: found.gen, now: now, census: nil)
            }
            chargeSubtree(startedNs: startedNs, finishedKey: next.key)
            return true
        }
        lock.lock()
        stats.walks += 1
        lock.unlock()
        openSubtree = OpenSubtree(key: next.key, path: walkPath, gen: found.gen, node: found.node, newName: newName,
                                  progress: VolumeWalk.Progress(root: walkPath),
                                  startedWall: ProcessInfo.processInfo.systemUptime)
        return true
    }

    private func chargeSubtree(startedNs: UInt64, finishedKey: String?) {
        let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- startedNs
        lock.lock()
        stats.costNs["subtree", default: 0] &+= cpu
        stats.workerNs &+= cpu
        if let finishedKey {
            stats.counts["subtree", default: 0] += 1
            walking.removeValue(forKey: finishedKey)
        }
        lock.unlock()
    }

    /// At most one second's worth of re-lists, then the periodic publish, save and trend.
    /// Returns whether there was work.
    @discardableResult
    func drainLists(now: Double) -> Bool {
        absorb(now: now)
        let startedNs = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let startedAt = ProcessInfo.processInfo.systemUptime
        var batch: [(path: String, id: UInt64)] = []
        lock.lock()
        if tree != nil {
            for (path, entry) in deferred where entry.due <= now {
                deferred.removeValue(forKey: path)
                pending[path] = min(pending[path] ?? entry.id, entry.id)
            }
            // Directories not re-listed lately come first: new or quiet directories are where a
            // large write shows, while temporary and cache directories change all the time.
            let byLatest = pending.keys.sorted { (latest[$0] ?? 0) > (latest[$1] ?? 0) }
            let quiet = byLatest.filter { recentlyListed[$0] == nil }
            let busy = byLatest.filter { recentlyListed[$0] != nil }
            let oldest = pending.sorted { $0.value < $1.value }.map(\.key)
            var taken = 0
            for path in quiet + busy.prefix(DiskTreeKeeper.newestPerPass) + oldest {
                guard taken < DiskTreeKeeper.relistsPerSecond else { break }
                guard let id = pending.removeValue(forKey: path) else { continue }
                latest.removeValue(forKey: path)
                taken += 1
                if let due = nextList[path], now < due {
                    deferred[path] = (due, min(deferred[path]?.id ?? id, id))
                } else {
                    batch.append((path, id))
                }
            }
        }
        lock.unlock()
        for (index, item) in batch.enumerated() {
            if Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- startedNs) / 1e9 >= DiskTreeKeeper.passCPUSeconds {
                // Over this pass's CPU: the rest go back to the queue, in order.
                lock.lock()
                for rest in batch[index...] {
                    pending[rest.path] = min(pending[rest.path] ?? rest.id, rest.id)
                    latest[rest.path] = max(latest[rest.path] ?? lastEventID, lastEventID)
                }
                lock.unlock()
                break
            }
            apply(item.path, id: item.id, now: now, wholeSubtree: false)
        }
        housekeeping(now: now)
        replay(now: now)
        lock.lock()
        stats.workerNs &+= clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- startedNs
        lock.unlock()
        if !batch.isEmpty {
            // At most `relistsPerSecond` re-lists in any second.
            let left = 1 - (ProcessInfo.processInfo.systemUptime - startedAt)
            if left > 0, watchesEvents { Thread.sleep(forTimeInterval: left) }
        }
        return !batch.isEmpty
    }

    /// Brings one directory up to date. `wholeSubtree` re-walks everything below it.
    private func apply(_ path: String, id: UInt64, now: Double, wholeSubtree: Bool) {
        guard let found = lookup(path, id: id, now: now, listing: !wholeSubtree) else { return }
        let gen = found.gen
        let nodePath = found.nodePath
        let folded = found.folded

        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        let kind = wholeSubtree ? "subtree" : folded ? "leaf" : found.missing.isEmpty ? "relist" : "new"
        let startedWall = ProcessInfo.processInfo.systemUptime
        defer {
            let wall = ProcessInfo.processInfo.systemUptime - startedWall
            if !wholeSubtree, wall >= DiskTreeKeeper.slowListSeconds {
                fputs(String(format: "loadmon: disk tree %@ of %@ took %.2f s\n", kind, nodePath, wall), stderr)
            }
            let cpu = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- started
            lock.lock()
            if !wholeSubtree {
                // A directory that is costly to re-list waits in proportion: none costs more
                // than 1/costGapFactor of a core however often it changes.
                let wait = max(DiskTreeKeeper.relistGapSeconds, Double(cpu) / 1e9 * DiskTreeKeeper.costGapFactor)
                for key in Set([path, nodePath]) { nextList[key] = max(nextList[key] ?? 0, now + wait) }
            }
            stats.costNs[kind, default: 0] &+= cpu
            stats.counts[kind, default: 0] += 1
            lock.unlock()
        }
        if folded || (wholeSubtree && found.missing.isEmpty) {
            walkReplace(found.node, path: nodePath, gen: gen, now: now)
        } else if let first = found.missing.first {
            let firstPath = (nodePath == "/" ? "" : nodePath) + "/" + first
            lock.lock()
            empty.remove(firstPath)
            lock.unlock()
            walkNew(parent: found.node, name: String(first), path: firstPath, gen: gen, now: now)
        } else {
            relist(found.node, path: nodePath, gen: gen, now: now)
        }
    }

    /// Where `path` sits in the tree. No reference to the tree outlives the lock, so the
    /// mutations that follow do not copy it.
    private func lookup(_ path: String, id: UInt64, now: Double, listing: Bool)
        -> (node: DiskTree.Node, missing: [Substring], nodePath: String, folded: Bool, gen: Int)? {
        lock.lock()
        defer { lock.unlock() }
        guard let found = tree?.locate(path), let nodePath = tree?.path(of: found.node),
              let folded = tree?.isFolded(found.node) else { return nil }
        if listing {
            if folded, nodePath != path {
                // Events inside one folded leaf share its re-walk and its one-a-minute limit.
                if let due = nextList[nodePath], now < due {
                    deferred[nodePath] = (due, min(deferred[nodePath]?.id ?? id, id))
                    return nil
                }
                nextList[nodePath] = now + DiskTreeKeeper.relistGapSeconds
            }
            nextList[path] = now + DiskTreeKeeper.relistGapSeconds
            recentlyListed[path] = now
        }
        return (found.node, found.missing, nodePath, folded, generation)
    }

    private func record(_ path: String, _ delta: Int64, now: Double) {
        guard delta != 0 else { return }
        growth.record(path, delta: delta, at: now, root: root)
        dayDelta[path, default: 0] += delta
        if dayDelta.count > DiskTreeKeeper.dayPaths { DiskGrowth.compact(&dayDelta, root: root, cap: DiskTreeKeeper.dayPaths) }
        dirty = true
    }

    private func walk(_ path: String) -> VolumeCensus {
        lock.lock()
        stats.walks += 1
        lock.unlock()
        return VolumeWalk.list(root: path, volumeID: volumeID, fs: fs)
    }

    private func walkReplace(_ node: DiskTree.Node, path: String, gen: Int, now: Double) {
        let gone = !fs.exists(path)
        installReplacement(node, path: path, gen: gen, now: now, census: gone ? nil : walk(path))
    }

    private func installReplacement(_ node: DiskTree.Node, path: String, gen: Int, now: Double, census: VolumeCensus?) {
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, var current = tree, current.node(at: path) == node else { return }
        tree = nil
        let wasFolded = current.isFolded(node)
        let before = current.bytes(node)
        let removed = census == nil ? current.ownBytes(below: node) : []
        let delta = census.map { current.replace(node, with: $0.observations) } ?? current.remove(node)
        tree = current
        if census == nil {
            for entry in removed { record(entry.path, -Int64(bitPattern: entry.bytes), now: now) }
        } else if let census, wasFolded {
            // A folded leaf's old bytes have no breakdown, but its new ones do: charge each
            // directory what it holds now and the leaf what it held, so growth names the place.
            record(path, -Int64(bitPattern: before), now: now)
            for observation in census.observations { record(observation.directory, Int64(bitPattern: observation.bytes), now: now) }
        } else {
            record(path, delta, now: now)
        }
    }

    private func walkNew(parent: DiskTree.Node, name: String, path: String, gen: Int, now: Double) {
        guard fs.exists(path) else { return }
        installNew(parent: parent, name: name, path: path, gen: gen, now: now, census: walk(path))
    }

    private func installNew(parent: DiskTree.Node, name: String, path: String, gen: Int, now: Double, census: VolumeCensus) {
        let bytes = census.observations.reduce(UInt64(0)) { $0 &+ $1.bytes }
        lock.lock()
        defer { lock.unlock() }
        guard gen == generation, var current = tree else { return }
        guard bytes > 0 else {
            if empty.count >= DiskTreeKeeper.emptyMemo { empty.removeAll(keepingCapacity: true) }
            empty.insert(path)
            return
        }
        tree = nil
        let node = current.ensure(parent, [Substring(name)])
        current.replace(node, with: census.observations)
        tree = current
        // Everything below was absent: each directory grew by what it holds.
        for observation in census.observations { record(observation.directory, Int64(bitPattern: observation.bytes), now: now) }
    }

    private func relist(_ node: DiskTree.Node, path: String, gen: Int, now: Double) {
        lock.lock()
        stats.relists += 1
        lock.unlock()
        guard let entries = fs.readDir(path) else {
            if !fs.exists(path) {
                lock.lock()
                defer { lock.unlock() }
                guard gen == generation, var current = tree, current.node(at: path) == node else { return }
                tree = nil
                let removed = current.ownBytes(below: node)
                current.remove(node)
                tree = current
                for entry in removed { record(entry.path, -Int64(bitPattern: entry.bytes), now: now) }
            }
            return
        }
        var bytes: UInt64 = 0
        var count: UInt32 = 0
        var directories = Set<String>()
        for entry in entries where !entry.blocked {
            if entry.isDirectory {
                directories.insert(entry.name)
                continue
            }
            count &+= 1
            // A hard link's bytes are split between its names: a re-list cannot know which name
            // the census charged (it charges the first in walk order), and must not count it twice.
            bytes &+= entry.bytes / UInt64(max(1, entry.linkCount ?? 1))
        }
        let prefix = path == "/" ? "/" : path + "/"
        var unseen: [String] = []
        lock.lock()
        guard gen == generation, var current = tree, current.node(at: path) == node else {
            lock.unlock()
            return
        }
        tree = nil
        for child in current.children(node) {
            let label = current.name[Int(child)]
            guard !directories.contains(label) else { continue }
            // Charged where the bytes were, so each directory's own net change is right.
            let removed = current.ownBytes(below: child)
            current.remove(child)
            for entry in removed { record(entry.path, -Int64(bitPattern: entry.bytes), now: now) }
        }
        for label in directories.sorted() where current.child(node, named: label) == nil && !empty.contains(prefix + label) {
            unseen.append(label)
        }
        let delta = current.setOwn(node, bytes: bytes, files: count)
        tree = current
        record(path, delta, now: now)
        lock.unlock()
        // A directory moved in from elsewhere brings no events from inside it.
        for label in unseen.prefix(DiskTreeKeeper.newChildWalks) {
            walkNew(parent: node, name: label, path: prefix + label, gen: gen, now: now)
        }
    }

    // MARK: Publishing, saving, trend

    struct Publishable {
        var problems: OccupancyNode
        var largest: [String: [DirectoryLargest]]
        var growth: [DirectoryObservation]
        var window: Double
        var builtAt: Double?
    }

    private func publishable(now: Double) -> Publishable? {
        let bases = occupancy.excerptBases
        lock.lock()
        defer { lock.unlock() }
        guard let current = tree else { return nil }
        dirty = false
        lastPublish = now
        let window = growth.window(now: now)
        if now - lastLargest >= DiskTreeKeeper.largestSeconds || largest.isEmpty {
            largest = current.largest(bases: bases, depth: OccupancyTree.excerptDepth, limit: OccupancyTree.excerptRows)
            lastLargest = now
        }
        return Publishable(
            problems: current.problems(cutoff: DirectoryRanker.problemCutoff),
            largest: largest,
            growth: window.net.filter { $0.value > 0 }.map { DirectoryObservation(directory: $0.key, bytes: UInt64($0.value)) },
            window: window.seconds,
            builtAt: stats.builtAt
        )
    }

    func housekeeping(now: Double) {
        lock.lock()
        let due = tree != nil && now - lastPublish >= DiskTreeKeeper.publishSeconds
        let saveDue = tree != nil && now - lastSave >= DiskTreeKeeper.saveSeconds
        nextList = nextList.filter { $0.value > now }
        recentlyListed = recentlyListed.filter { now - $0.value < DiskTreeKeeper.recentSeconds }
        lock.unlock()
        let publishStarted = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        if due, let view = publishable(now: now) {
            if occupancy.update(problems: view.problems, largest: view.largest, at: now, builtAt: view.builtAt) {
                occupancy.attach(growth: view.growth, windowSeconds: view.window)
            } else {
                // The census header is not restored yet: try again on the next pass.
                lock.lock()
                lastPublish = 0
                lock.unlock()
            }
            lock.lock()
            stats.publishNs &+= clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- publishStarted
            stats.publishes += 1
            lock.unlock()
        }
        if saveDue { save(now: now) }
        trend(now: now)
    }

    /// Writes the tree and the id to resume from. The id is taken first: an event that arrives
    /// while the tree is encoded is replayed after a restart rather than lost.
    func save(now: Double) {
        guard let store else { return }
        lock.lock()
        guard let current = tree else {
            lock.unlock()
            return
        }
        let resume = resumeID
        let builtAt = stats.builtAt
        lastSave = now
        lock.unlock()
        do {
            let size = try store.save(current, meta: DiskTreeStore.Meta(
                root: root, volume: volumeID, savedAt: now, eventID: resume,
                volumeUUID: watchesEvents ? (Self.volumeUUID(root) ?? "") : "", nodes: current.nodeCount,
                bytes: current.totalBytes, builtAt: builtAt))
            lock.lock()
            stats.savedAt = now
            stats.savedBytes = size
            lock.unlock()
            fputs("loadmon: disk tree saved: \(current.nodeCount) nodes in \(size) bytes, resume after event \(resume)\n", stderr)
        } catch {
            fputs("loadmon: cannot save disk tree: \(error)\n", stderr)
        }
    }

    private func trend(now: Double) {
        let day = Int64((now / DiskTreeKeeper.secondsPerDay).rounded(.down))
        lock.lock()
        guard let current = tree, let sink = trendSink, trendDay.map({ $0 < day }) ?? true else {
            lock.unlock()
            return
        }
        trendDay = day
        let rows = DiskTrend.select(current, changes: dayDelta)
        dayDelta = [:]
        lock.unlock()
        sink(day, rows)
    }

    // MARK: Reads

    /// The growth window: its span and the cut tree of net growth (section 16.4).
    public func growthTree(now: Double, cutoff: Double) -> (seconds: Double, tree: OccupancyNode) {
        lock.lock()
        let window = growth.window(now: now)
        lock.unlock()
        return (window.seconds, DiskGrowth.tree(window.net, windowSeconds: window.seconds, cutoff: cutoff))
    }

    /// The specific directories that grew over the window, for `disk_writer` (section 16.5).
    public func growing(now: Double) -> GrowthSnapshot? {
        let window = growthTree(now: now, cutoff: DirectoryRanker.problemCutoff)
        let dirs = DiskGrowth.growing(window.tree, limit: DiskLinks.growingLimit)
            .map { GrowingDirectory(path: $0.path, bytes: $0.bytes) }
        return GrowthSnapshot(seconds: window.seconds, directories: dirs) { [weak self] path in
            self?.treePath(path) ?? path
        }
    }

    /// The problems cut below any directory the tree holds, for `path=` queries on directories
    /// the published cut left out.
    public func problems(at path: String) -> OccupancyNode? {
        lock.lock()
        defer { lock.unlock() }
        guard let current = tree, let node = current.node(at: path) else { return nil }
        return current.problems(cutoff: DirectoryRanker.problemCutoff, from: node)
    }

    /// Converts a kernel path (`/Users/…`) to the tree's data-volume form.
    public func dataVolumeForm(_ path: String) -> String {
        treePath(path) ?? path
    }
}

/// The saved tree and the stream position it was saved at. Two files in the census directory:
/// the compressed tree, then its metadata. A tree without matching metadata is not used.
struct DiskTreeStore {
    struct Meta: Codable, Equatable {
        var root: String
        var volume: VolumeID
        var savedAt: Double
        var eventID: UInt64
        var volumeUUID: String
        var nodes: Int
        var bytes: UInt64
        /// When the census the tree was built from finished. Optional for files saved before it.
        var builtAt: Double?
    }

    struct WalkStart: Codable, Equatable {
        /// A start time read back from a checkpoint can differ in its last bits.
        static let sameStartSeconds = 0.001

        var startedAt: Double
        var eventID: UInt64

        func matches(_ date: Date) -> Bool { abs(startedAt - date.timeIntervalSince1970) < WalkStart.sameStartSeconds }
    }

    let directory: URL
    let root: String
    let volume: VolumeID

    var treeURL: URL { directory.appendingPathComponent("tree.bin") }
    var metaURL: URL { directory.appendingPathComponent("tree.plist") }
    var walkStartURL: URL { directory.appendingPathComponent("walk-start.plist") }

    func walkStart() -> WalkStart? {
        guard let data = try? Data(contentsOf: walkStartURL) else { return nil }
        return try? PropertyListDecoder().decode(WalkStart.self, from: data)
    }

    func saveWalkStart(_ start: WalkStart) throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(start).write(to: walkStartURL, options: .atomic)
    }

    func load() throws -> (DiskTree, Meta)? {
        guard FileManager.default.fileExists(atPath: metaURL.path),
              FileManager.default.fileExists(atPath: treeURL.path) else { return nil }
        let meta = try PropertyListDecoder().decode(Meta.self, from: Data(contentsOf: metaURL))
        guard meta.root == root, meta.volume == volume else { return nil }
        let tree = try DiskTree.decoded(Data(contentsOf: treeURL))
        guard tree.root == root, tree.nodeCount == meta.nodes else { return nil }
        return (tree, meta)
    }

    /// Returns the compressed size.
    func save(_ tree: DiskTree, meta: Meta) throws -> Int {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let data = try tree.encoded()
        try data.write(to: treeURL, options: .atomic)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(meta).write(to: metaURL, options: .atomic)
        return data.count
    }
}
