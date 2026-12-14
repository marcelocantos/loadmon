// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

/// 🎯T57. The census walker is one phase (idle, walking, stopping) and a desired freshness.
/// Each scenario interrupts a walk, runs the walker again, and checks that it ends idle with
/// `scanning` false and either the previous snapshot or a newer one from the same volume.

private let volume = VolumeID(a: 7, b: 7)
private let directories = (0..<5).map { "d\($0)" }
private let gatePath = "/vol/d2"

/// A small volume whose `gatePath` read waits while the gate is shut, so a test can act
/// in the middle of a walk.
private final class GatedVolume: VolumeFS, @unchecked Sendable {
    private let lock = NSCondition()
    private var shut = false
    private var waiting = 0

    func volumeID(_ path: String) -> VolumeID? { volume }

    func readDir(_ path: String) -> [VolumeEntry]? {
        if path == "/vol" { return directories.map { VolumeEntry(name: $0, bytes: 0, isDirectory: true) } }
        if path == gatePath {
            lock.lock()
            waiting += 1
            lock.broadcast()
            while shut { lock.wait() }
            waiting -= 1
            lock.unlock()
        }
        return [VolumeEntry(name: "f", bytes: 4096, isDirectory: false)]
    }

    func shutGate() {
        lock.lock()
        shut = true
        lock.unlock()
    }

    func openGate() {
        lock.lock()
        shut = false
        lock.broadcast()
        lock.unlock()
    }

    /// Waits until a walk is held at the gate.
    func awaitHeld(seconds: Double = 30) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        lock.lock()
        defer { lock.unlock() }
        while waiting == 0 {
            if !lock.wait(until: deadline) { return false }
        }
        return true
    }
}

private final class Counter: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0
    func bump() { lock.withLock { value += 1 } }
    var count: Int { lock.withLock { value } }
}

private func until(seconds: Double = 30, _ done: () -> Bool) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !done() {
        if Date() > deadline { return false }
        usleep(5_000)
    }
    return true
}

private func tempCache(_ name: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t57-\(name)-\(UUID().uuidString)")
}

private func walker(_ tree: OccupancyTree, _ fs: VolumeFS, cache: URL, requestGap: Double = 0,
                    walks: Counter? = nil) -> OccupancyWalker {
    let walker = OccupancyWalker(tree: tree, root: "/vol", volumeID: volume, fs: fs, cacheDirectory: cache,
                                 checkpointSeconds: 0, requestGap: requestGap)
    if let walks { walker.onWalkStart = { _ in walks.bump() } }
    return walker
}

private func store(_ cache: URL) -> CensusStore {
    CensusStore(directory: cache, identity: .init(root: "/vol", volume: volume))
}

/// Runs a walker to its first census and stops it. Returns the snapshot it saved.
private func firstCensus(_ fs: GatedVolume, cache: URL) throws -> CensusStore.Snapshot {
    let first = walker(OccupancyTree(), fs, cache: cache)
    first.start()
    defer {
        first.stop()
        first.waitForStop(seconds: 30)
    }
    #expect(until { (try? store(cache).loadSnapshot()) != nil && first.phase == .idle })
    return try #require(try store(cache).loadSnapshot())
}

/// The rerun after an interruption: restores, resumes if it can, and settles idle.
private func rerun(cache: URL, fs: VolumeFS) -> (OccupancyTree, OccupancyWalker) {
    let tree = OccupancyTree()
    let again = walker(tree, fs, cache: cache, requestGap: OccupancyWalker.requestGap)
    again.start()
    return (tree, again)
}

@Test func stoppingDuringAWalkClearsScanningAtOnceAndTheRerunResumes() throws {
    let cache = tempCache("stop")
    defer { try? FileManager.default.removeItem(at: cache) }
    let fs = GatedVolume()
    let previous = try firstCensus(fs, cache: cache)

    let tree = OccupancyTree()
    let running = walker(tree, fs, cache: cache)
    fs.shutGate()
    running.start()
    // The snapshot is a day old for this walker only if it says so: ask for a walk instead.
    running.request(reason: "test")
    #expect(fs.awaitHeld())
    #expect(running.phase == .walking)
    #expect(tree.view().scanning == true)
    running.stop()
    // The walker thread is still inside a directory read, and the census already says so.
    #expect(running.phase == .stopping)
    #expect(tree.view().scanning == false)
    fs.openGate()
    #expect(running.waitForStop(seconds: 30))
    #expect(running.phase == .stopping)
    #expect(tree.view().scanning == false)
    #expect(tree.view().measuredAt == previous.view.measuredAt, "a cancelled walk does not publish")
    #expect(try store(cache).loadSnapshot()?.walkID == previous.walkID)
    #expect(try store(cache).loadWalk(completed: previous.walkID) != nil, "the cancelled walk left a checkpoint")

    let (again, resumed) = rerun(cache: cache, fs: fs)
    defer {
        resumed.stop()
        resumed.waitForStop(seconds: 30)
    }
    #expect(until { (try? store(cache).loadSnapshot())?.walkID != previous.walkID && resumed.phase == .idle })
    let newer = try #require(try store(cache).loadSnapshot())
    #expect(newer.identity == .init(root: "/vol", volume: volume))
    #expect((newer.view.measuredAt ?? 0) >= (previous.view.measuredAt ?? .infinity))
    #expect(again.view().scanning == false)
    #expect(again.view().measuredAt == newer.view.measuredAt)
}

@Test(.enabled(if: geteuid() != 0))
func aFailedCheckpointWriteLeavesThePreviousSnapshot() throws {
    let cache = tempCache("checkpoint")
    defer {
        _ = chmod(cache.path, 0o700)
        try? FileManager.default.removeItem(at: cache)
    }
    let fs = GatedVolume()
    let previous = try firstCensus(fs, cache: cache)

    // Nothing can be written under the cache while this walk runs.
    try #require(chmod(cache.path, 0o500) == 0)
    let tree = OccupancyTree()
    let running = walker(tree, fs, cache: cache)
    fs.shutGate()
    running.start()
    running.request(reason: "test")
    #expect(fs.awaitHeld())
    #expect(running.phase == .walking)
    running.stop()
    fs.openGate()
    #expect(running.waitForStop(seconds: 30))
    #expect(tree.view().scanning == false)
    try #require(chmod(cache.path, 0o700) == 0)
    #expect(try store(cache).loadWalk(completed: previous.walkID) == nil, "no checkpoint was written")

    let (again, rerunWalker) = rerun(cache: cache, fs: fs)
    defer {
        rerunWalker.stop()
        rerunWalker.waitForStop(seconds: 30)
    }
    // The previous census is a moment old: the rerun restores it and has nothing to walk.
    #expect(until { again.view().measuredAt != nil && rerunWalker.phase == .idle })
    #expect(rerunWalker.phase == .idle)
    #expect(again.view().scanning == false)
    #expect(again.view().measuredAt == previous.view.measuredAt)
    #expect(try store(cache).loadSnapshot()?.walkID == previous.walkID)
}

/// A walk whose checkpoints all fail still finishes, publishes, and settles idle. The
/// snapshot is the previous one, since saving it fails too.
@Test(.enabled(if: geteuid() != 0))
func aWalkWhoseCheckpointsFailStillPublishesAndSettles() throws {
    let cache = tempCache("checkpoint-finish")
    defer {
        _ = chmod(cache.path, 0o700)
        try? FileManager.default.removeItem(at: cache)
    }
    let fs = GatedVolume()
    let previous = try firstCensus(fs, cache: cache)
    try #require(chmod(cache.path, 0o500) == 0)
    let walks = Counter()
    let tree = OccupancyTree()
    let running = walker(tree, fs, cache: cache, walks: walks)
    defer {
        running.stop()
        running.waitForStop(seconds: 30)
    }
    running.start()
    running.request(reason: "test")
    #expect(until { walks.count == 1 && running.phase == .idle })
    #expect(tree.view().scanning == false)
    #expect((tree.view().measuredAt ?? 0) >= (previous.view.measuredAt ?? .infinity))
    try #require(chmod(cache.path, 0o700) == 0)
    #expect(try store(cache).loadSnapshot()?.walkID == previous.walkID)
}

@Test func aRequestDuringAWalkIsHeldToTheRequestGap() throws {
    // Inside the gap: the walk in progress answers the request, and the walker settles idle.
    do {
        let cache = tempCache("request-gap")
        defer { try? FileManager.default.removeItem(at: cache) }
        let fs = GatedVolume()
        let walks = Counter()
        let tree = OccupancyTree()
        let running = walker(tree, fs, cache: cache, requestGap: 3600, walks: walks)
        defer {
            running.stop()
            running.waitForStop(seconds: 30)
        }
        fs.shutGate()
        running.start()
        #expect(fs.awaitHeld())
        running.request(reason: "disk level low")
        fs.openGate()
        #expect(until { (try? store(cache).loadSnapshot()) != nil && running.phase == .idle })
        // Give a wrongly taken request time to start a second walk.
        usleep(200_000)
        #expect(walks.count == 1)
        #expect(running.phase == .idle)
        #expect(tree.view().scanning == false)
    }
    // Outside the gap: the request starts one more walk once this one ends, and that one
    // replaces the snapshot.
    let cache = tempCache("request")
    defer { try? FileManager.default.removeItem(at: cache) }
    let fs = GatedVolume()
    let walks = Counter()
    let tree = OccupancyTree()
    let running = walker(tree, fs, cache: cache, requestGap: 0, walks: walks)
    defer {
        running.stop()
        running.waitForStop(seconds: 30)
    }
    fs.shutGate()
    running.start()
    #expect(fs.awaitHeld())
    let first = walks.count
    running.request(reason: "disk level low")
    fs.openGate()
    #expect(until { walks.count == first + 1 && running.phase == .idle })
    #expect(tree.view().scanning == false)
    let snapshot = try #require(try store(cache).loadSnapshot())
    #expect(snapshot.identity == .init(root: "/vol", volume: volume))
    #expect(snapshot.view.measuredAt == tree.view().measuredAt)
}

// 🎯T76. The disk forecast flaps with every write burst, and a census of this Mac is a walk of
// 2.0 M directories and 15.8 M files. A request the forecast makes is held to a long gap; one
// the disk tree makes (no tree, wrapped event ids) is not, and neither is the daily walk.
@Test func aForecastRequestWaitsForTheForecastGapAndATreeRequestDoesNot() throws {
    let cache = tempCache("forecast-gap")
    defer { try? FileManager.default.removeItem(at: cache) }
    let fs = GatedVolume()
    let walks = Counter()
    let running = walker(OccupancyTree(), fs, cache: cache, requestGap: 0, walks: walks)
    defer {
        running.stop()
        running.waitForStop(seconds: 30)
    }
    running.start()
    #expect(until { walks.count == 1 && running.phase == .idle })

    // Eight forecast requests over a few seconds, all well inside six hours of the walk above.
    for level in ["low", "critical", "low", "low", "critical", "low", "low", "low"] {
        running.request(reason: "disk level \(level)", gap: 6 * 3600)
        usleep(30_000)
    }
    usleep(300_000)
    #expect(walks.count == 1, "a forecast request started a walk inside the forecast gap")
    #expect(running.phase == .idle)

    // The disk tree's request, with no gap of its own, is held only to `requestGap` (here 0).
    running.request(reason: "no disk tree")
    #expect(until { walks.count == 2 && running.phase == .idle })
}

/// A walk that starts for another reason drops the request and the gap it carried.
/// Leaving the gap would make the next tree request wait out a forecast.
@Test func aWalkStartClearsAForecastGap() {
    var wanted = OccupancyWalker.Freshness(due: .distantPast)
    let treeGap: TimeInterval = 30 * 60
    let queued = wanted.offer(reason: "no disk tree", gap: nil, defaultGap: treeGap)
    #expect(queued)
    let forecast = wanted.offer(reason: "disk level low", gap: 6 * 3600, defaultGap: treeGap)
    #expect(!forecast, "a forecast replaced a waiting disk-tree request")
    #expect(wanted.gap == nil)
    wanted.clearRequest()

    let critical = wanted.offer(reason: "disk level low", gap: 6 * 3600, defaultGap: treeGap)
    #expect(critical)
    #expect(wanted.gap == TimeInterval(6 * 3600))
    wanted.clearRequest()
    #expect(wanted.request == nil)
    #expect(wanted.gap == nil)
    let again = wanted.offer(reason: "no disk tree", gap: nil, defaultGap: treeGap)
    #expect(again)
    #expect(wanted.request == "no disk tree")
    #expect(wanted.gap == nil)
    let started = Date(timeIntervalSince1970: 1_000)
    let taken = wanted.take(lastStarted: started, now: started.addingTimeInterval(1), defaultGap: treeGap)
    #expect(taken == nil, "a tree request inside its gap still started")
    #expect(wanted.request == nil)
    #expect(wanted.gap == nil)
}

/// One pending slot. A forecast queued while a disk-tree request is waiting must not
/// impose the forecast gap on it, and a tree request must still replace a waiting forecast.
@Test func aForecastRequestDoesNotEraseAPendingTreeRequest() throws {
    func pending(treeFirst: Bool) throws -> Int {
        let cache = tempCache(treeFirst ? "coalesce-tree" : "coalesce-forecast")
        defer { try? FileManager.default.removeItem(at: cache) }
        let fs = GatedVolume()
        let walks = Counter()
        let running = walker(OccupancyTree(), fs, cache: cache, requestGap: 0, walks: walks)
        defer {
            running.stop()
            running.waitForStop(seconds: 30)
        }
        fs.shutGate()
        running.start()
        #expect(fs.awaitHeld())
        if treeFirst {
            running.request(reason: "no disk tree")
            running.request(reason: "disk level low", gap: 6 * 3600)
        } else {
            running.request(reason: "disk level low", gap: 6 * 3600)
            running.request(reason: "no disk tree")
        }
        fs.openGate()
        #expect(until { walks.count >= 1 && running.phase == .idle })
        usleep(300_000)
        return walks.count
    }
    #expect(try pending(treeFirst: true) == 2, "a forecast replaced a waiting disk-tree request")
    #expect(try pending(treeFirst: false) == 2, "a disk-tree request did not replace a waiting forecast")
}

@Test func aZeroShareWalkStillStops() throws {
    #expect(DiskTreeKeeper.pause(afterCPU: 0.05, wall: 0, share: 0).isInfinite)
    #expect(DiskTreeKeeper.pause(afterCPU: 0.05, wall: 0, share: -1) == 0)
    let cache = tempCache("zero-share")
    defer { try? FileManager.default.removeItem(at: cache) }
    let started = Counter()
    let running = OccupancyWalker(tree: OccupancyTree(), root: "/vol", volumeID: volume,
                                  fs: SpinVolume(directories: 40, spin: 0.01), cacheDirectory: cache,
                                  checkpointSeconds: 0, requestGap: 0, coreShare: 0)
    running.onWalkStart = { _ in started.bump() }
    running.start()
    #expect(until { started.count == 1 })
    usleep(200_000)
    let begin = Date()
    running.stop()
    #expect(running.waitForStop(seconds: 2))
    #expect(Date().timeIntervalSince(begin) < 1, "a zero share rested forever and ignored stop")
}

/// Spends thread CPU in every directory read, so a walk has a cost to be held to.
private final class SpinVolume: VolumeFS, @unchecked Sendable {
    let directories: Int
    let spin: Double
    init(directories: Int, spin: Double) {
        self.directories = directories
        self.spin = spin
    }

    func volumeID(_ path: String) -> VolumeID? { volume }

    func readDir(_ path: String) -> [VolumeEntry]? {
        if path == "/vol" { return (0..<directories).map { VolumeEntry(name: "d\($0)", bytes: 0, isDirectory: true) } }
        let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + UInt64(spin * 1e9)
        while clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) < end {}
        return [VolumeEntry(name: "f", bytes: 4096, isDirectory: false)]
    }
}

/// Seconds as a lock-guarded sum, for a clock a test owns.
private final class Seconds: @unchecked Sendable {
    private let lock = NSLock()
    private var value = 0.0
    func add(_ seconds: Double) { lock.withLock { value += seconds } }
    var total: Double { lock.withLock { value } }
}

@Test func aWalkIsHeldToItsShareOfACore() throws {
    // 80 directories at 5 ms of CPU each is 0.4 s of work. The walker's wall clock here is its
    // own thread's CPU time plus the rests it took, and a rest only adds to that clock. So the
    // rests are the ones the duty cycle owes, the same on an idle host and on one with no core
    // to spare, where the waits for a core would cover them and a wall-clock bound passes
    // whether the walker rests or not (🎯T2.11).
    let work = 0.4
    func rested(share: Double) throws -> Double {
        let cache = tempCache("duty")
        defer { try? FileManager.default.removeItem(at: cache) }
        let started = Counter()
        let rests = Seconds()
        let running = OccupancyWalker(tree: OccupancyTree(), root: "/vol", volumeID: volume,
                                      fs: SpinVolume(directories: 80, spin: work / 80), cacheDirectory: cache,
                                      checkpointSeconds: 0, requestGap: 0, coreShare: share)
        running.uptime = { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 + rests.total }
        running.resting = { rests.add($0) }
        running.onWalkStart = { _ in started.bump() }
        defer {
            running.stop()
            running.waitForStop(seconds: 30)
        }
        running.start()
        #expect(until { started.count == 1 && running.phase == .idle })
        return rests.total
    }
    #expect(try rested(share: 1) == 0, "a walk with a whole core does not rest")
    // At a quarter of a core, three seconds of rest for each second of work. The last slice
    // ends with the walk and is not rested, and the walker's own bookkeeping is CPU too.
    let held = try rested(share: 0.25)
    let owed = work * (1 / 0.25 - 1)
    #expect(held >= owed - 3 * OccupancyWalker.sliceCPUSeconds && held <= owed * 1.5, "rested \(held) s for \(work) s of work")
}

@Test func aRestingWalkStopsAtOnce() throws {
    let cache = tempCache("duty-stop")
    defer { try? FileManager.default.removeItem(at: cache) }
    let running = OccupancyWalker(tree: OccupancyTree(), root: "/vol", volumeID: volume,
                                  fs: SpinVolume(directories: 400, spin: 0.01), cacheDirectory: cache,
                                  checkpointSeconds: 0, requestGap: 0, coreShare: 0.05)
    let started = Counter()
    running.onWalkStart = { _ in started.bump() }
    running.start()
    #expect(until { started.count == 1 })
    usleep(400_000)
    let begin = Date()
    running.stop()
    #expect(running.waitForStop(seconds: 5))
    #expect(Date().timeIntervalSince(begin) < 1, "a walk resting for a second or more kept the daemon from stopping")
}
