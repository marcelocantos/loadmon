// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

/// A volume the tests change between passes.
private final class FakeVolume: VolumeFS, @unchecked Sendable {
    let id = VolumeID(a: 7, b: 7)
    var dirs: [String: [VolumeEntry]] = [:]

    func volumeID(_ path: String) -> VolumeID? { dirs[path] == nil ? nil : id }
    func readDir(_ path: String) -> [VolumeEntry]? { dirs[path] }

    /// Adds a directory and links it into its parent.
    func mkdir(_ path: String) {
        guard dirs[path] == nil else { return }
        dirs[path] = []
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        if dirs[parent] != nil, !(dirs[parent] ?? []).contains(where: { $0.name == name }) {
            dirs[parent]?.append(VolumeEntry(name: name, bytes: 0, isDirectory: true))
        }
    }

    func write(_ path: String, _ bytes: UInt64) {
        let dir = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        dirs[dir]?.removeAll { $0.name == name }
        dirs[dir]?.append(VolumeEntry(name: name, bytes: bytes, isDirectory: false))
    }

    func rmdir(_ path: String) {
        for key in dirs.keys where key == path || key.hasPrefix(path + "/") { dirs.removeValue(forKey: key) }
        let parent = (path as NSString).deletingLastPathComponent
        dirs[parent]?.removeAll { $0.name == (path as NSString).lastPathComponent }
    }
}

private let mib: UInt64 = 1 << 20
private let gib: UInt64 = 1 << 30

private func observations(_ rows: [(String, UInt64, UInt32)]) -> [DirectoryObservation] {
    rows.map { DirectoryObservation(directory: $0.0, bytes: $0.1, files: $0.2) }
}

// MARK: The tree

@Test func aBuiltTreeSumsSubtreesAndFoldsSmallOnes() {
    let tree = DiskTree.build(root: "/vol", observations: observations([
        ("/vol", 1, 1),
        ("/vol/big", 100 * mib, 3),
        ("/vol/big/deep", 50 * mib, 2),
        ("/vol/small", 2 * mib, 4),
        ("/vol/small/inner", 3 * mib, 4),
        ("/vol/many", 1 * mib, 3_000),
        ("/outside", 9 * gib, 1),
    ]))
    #expect(tree.totalBytes == 1 + 150 * mib + 5 * mib + 1 * mib)
    let small = tree.node(at: "/vol/small")
    #expect(small.map(tree.isFolded) == true, "a subtree under 16 MiB and 2,000 entries is one leaf")
    #expect(small.map(tree.bytes) == 5 * mib)
    #expect(tree.node(at: "/vol/small/inner") == nil)
    #expect(tree.locate("/vol/small/inner/x")?.node == small, "a path inside a folded leaf finds the leaf")
    #expect(tree.node(at: "/vol/many").map(tree.isFolded) == false, "too many entries to fold")
    #expect(tree.node(at: "/vol/big").map(tree.isFolded) == false)
    #expect(tree.node(at: "/vol/big/deep").map(tree.bytes) == 50 * mib)
}

@Test func theTreesCutMatchesTheCensusRankerAndCountsEveryChild() {
    let rows = observations([
        ("/vol/a", 600 * mib, 1),
        ("/vol/a/x", 300 * mib, 1),
        ("/vol/a/y", 200 * mib, 1),
        ("/vol/b", 500 * mib, 1),
        ("/vol/c", 300 * mib, 1),
        ("/vol/d", 100 * mib, 1),
    ])
    let tree = DiskTree.build(root: "/vol", observations: rows).problems(cutoff: DirectoryRanker.problemCutoff)
    let ranked = DirectoryRanker.problems(rows, cutoff: DirectoryRanker.problemCutoff)
    func shape(_ node: OccupancyNode) -> [String] { [node.path + ":\(node.bytes)"] + node.children.flatMap(shape) }
    func shape(_ node: DirectoryProblem) -> [String] { [node.path + ":\(node.bytes)"] + node.children.flatMap(shape) }
    #expect(shape(tree) == shape(ranked))
    let vol = tree.children.first
    #expect(vol?.path == "/vol")
    #expect(vol?.children.map(\.path) == ["/vol/a", "/vol/b"])
    #expect(vol?.childCount == 4, "child_count is the real number of children, not the kept ones")
    #expect(ranked.children.first?.childCount == 4, "DirectoryRanker.prune reports the real count too")
}

@Test func changesCarryToEveryAncestorAndRemovalsSubtract() throws {
    var tree = DiskTree.build(root: "/vol", observations: observations([
        ("/vol/a", 100 * mib, 1), ("/vol/a/b", 100 * mib, 1),
    ]))
    let b = try #require(tree.node(at: "/vol/a/b"))
    #expect(tree.setOwn(b, bytes: 300 * mib, files: 2) == Int64(200 * mib))
    #expect(tree.totalBytes == 400 * mib)
    let made = tree.ensure(b, ["c", "d"])
    #expect(tree.path(of: made) == "/vol/a/b/c/d")
    tree.setOwn(made, bytes: 10 * mib, files: 1)
    #expect(tree.node(at: "/vol/a/b/c").map(tree.bytes) == 10 * mib)
    let a = try #require(tree.node(at: "/vol/a"))
    #expect(tree.remove(a) == -Int64(410 * mib))
    #expect(tree.totalBytes == 0)
    #expect(tree.node(at: "/vol/a/b") == nil)
}

@Test func aReWalkUnfoldsALeafThatGrewPastTheFoldLimit() throws {
    var tree = DiskTree.build(root: "/vol", observations: observations([("/vol/big", 100 * mib, 1), ("/vol/leaf", mib, 1)]))
    let leaf = try #require(tree.node(at: "/vol/leaf"))
    #expect(tree.isFolded(leaf))
    let delta = tree.replace(leaf, with: observations([
        ("/vol/leaf", mib, 1), ("/vol/leaf/new", 2 * gib, 1), ("/vol/leaf/tiny", mib, 1),
    ]))
    #expect(delta == Int64(2 * gib + mib))
    #expect(!tree.isFolded(leaf))
    #expect(tree.node(at: "/vol/leaf/new").map(tree.bytes) == 2 * gib)
    #expect(tree.node(at: "/vol/leaf/tiny").map(tree.isFolded) == true)
    #expect(tree.totalBytes == 100 * mib + 2 * gib + 2 * mib)
}

@Test func theEncodingRoundTrips() throws {
    var tree = DiskTree.build(root: "/System/Volumes/Data", observations: observations(
        (0..<300).map { ("/System/Volumes/Data/Users/u/p\($0)", UInt64($0 + 1) * 20 * mib, 1) } + [("/System/Volumes/Data/x", mib, 1)]
    ))
    let removed = try #require(tree.node(at: "/System/Volumes/Data/Users/u/p7"))
    tree.remove(removed)
    let copy = try DiskTree.decoded(tree.encoded())
    #expect(copy.root == tree.root)
    #expect(copy.nodeCount == tree.nodeCount)
    #expect(copy.totalBytes == tree.totalBytes)
    #expect(copy.node(at: "/System/Volumes/Data/Users/u/p299").map(copy.bytes) == 300 * 20 * mib)
    #expect(copy.node(at: "/System/Volumes/Data/Users/u/p7") == nil)
    #expect(copy.node(at: "/System/Volumes/Data/x").map(copy.isFolded) == true)
    #expect(throws: (any Error).self) { try DiskTree.decoded(Data([1, 2, 3])) }
}

// MARK: Display (section 16.6)

@Test func aParentWhoseChildHoldsNinetyFivePercentIsShownAsThatChild() throws {
    let rows = observations([
        ("/vol/home", 1 * mib, 1),
        ("/vol/home/user", 1 * mib, 1),
        ("/vol/home/user/work", 96 * gib, 1),
        ("/vol/home/user/work/a", 60 * gib, 1),
        ("/vol/home/user/work/b", 50 * gib, 1),
        ("/vol/other", 4 * gib, 1),
    ])
    let tree = DiskTree.build(root: "/vol", observations: rows).problems(cutoff: DirectoryRanker.problemCutoff)
    let view = OccupancyView(scanning: false, measuredAt: 1, partial: false, blockedCount: 0, blocked: [], windowSeconds: 0, tree: tree)
    let reply = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems", disk: view, now: 1)
    let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    let root = try #require(body["tree"] as? [String: Any])
    #expect(root["path"] as? String == "/", "the root keeps its place")
    let row = try #require((root["children"] as? [[String: Any]])?.first)
    // /vol holds /vol/home at 97%, /vol/home holds user, user holds work: the row is work.
    #expect(row["path"] as? String == "/vol/home/user/work")
    #expect((row["bytes"] as? NSNumber)?.uint64Value == 206 * gib)
    let kids = try #require(row["children"] as? [[String: Any]])
    #expect(kids.map { $0["path"] as? String } == ["/vol/home/user/work/a", "/vol/home/user/work/b"])

    // A path= query ignores collapsing and answers for the real directory.
    let direct = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?path=/vol/home", disk: view, now: 1)
    let located = try #require(try JSONSerialization.jsonObject(with: direct.body) as? [String: Any])
    let node = try #require(located["tree"] as? [String: Any])
    #expect(node["path"] as? String == "/vol/home")
    #expect((node["children"] as? [[String: Any]])?.first?["path"] as? String == "/vol/home/user")
}

@Test func aChildUnderNinetyFivePercentKeepsItsParentRow() {
    let parent = OccupancyNode(path: "/a", bytes: 100, share: 1, bytesPerSec: 0, children: [
        OccupancyNode(path: "/a/b", bytes: 94, share: 0.94, bytesPerSec: 0, children: []),
    ])
    #expect(LoadmonAPI.collapseChain(parent).path == "/a")
    var heavy = parent
    heavy.children[0].bytes = 95
    let collapsed = LoadmonAPI.collapseChain(heavy)
    #expect(collapsed.path == "/a/b")
    #expect(collapsed.bytes == 95)
    #expect(abs(collapsed.share - 0.95) < 1e-9)
    // A cutoff that keeps the small sibling shows it: the parent row stays.
    heavy.children.append(OccupancyNode(path: "/a/c", bytes: 5, share: 0.05, bytesPerSec: 0, children: []))
    #expect(LoadmonAPI.collapseChain(heavy).path == "/a")
}

// MARK: Growth (section 16.4)

@Test func growthIsNetPerDirectoryOverTheCoveredSpan() {
    var growth = DiskGrowth()
    #expect(growth.window(now: 100).seconds == 0)
    growth.start(at: 1_000)
    growth.record("/vol/a/x", delta: Int64(3 * gib), at: 1_010, root: "/vol")
    growth.record("/vol/a/y", delta: -Int64(gib), at: 1_020, root: "/vol")
    growth.record("/vol/b", delta: -Int64(gib), at: 1_030, root: "/vol")
    let window = growth.window(now: 1_100)
    #expect(window.seconds == 100)
    let tree = DiskGrowth.tree(window.net, windowSeconds: window.seconds, cutoff: 0.6)
    #expect(tree.bytes == 3 * gib, "the directories that grew")
    let a = tree.children.first?.children.first
    #expect(a?.path == "/vol/a")
    #expect(a?.bytes == 3 * gib, "a sibling that shrank does not hide the one that grew")
    #expect(a?.children.map(\.path) == ["/vol/a/x"], "a directory that shrank is left out")
    #expect(tree.children.first?.children.map(\.path) == ["/vol/a"])
    #expect(DiskGrowth.growing(tree, limit: 3).map(\.path) == ["/vol/a/x"])
    // An hour after the last change it has left the window.
    #expect(growth.window(now: 1_030 + DiskGrowth.windowSeconds + 2 * DiskGrowth.bucketSeconds).net.isEmpty)
}

@Test func growthStaysBoundedUnderAStormOfDirectories() {
    var growth = DiskGrowth()
    growth.start(at: 0)
    for index in 0..<(DiskGrowth.pathsPerBucket + 500) {
        growth.record("/vol/storm/d\(index)", delta: 1, at: 1, root: "/vol")
    }
    growth.record("/vol/build/out", delta: Int64(gib), at: 1, root: "/vol")
    for index in 0..<(DiskGrowth.pathsPerBucket + 500) {
        growth.record("/vol/storm2/d\(index)", delta: 1, at: 1, root: "/vol")
    }
    let net = growth.window(now: 2).net
    #expect(net.count <= DiskGrowth.pathsPerBucket)
    #expect(net.values.reduce(0, +) == Int64(2 * (DiskGrowth.pathsPerBucket + 500)) + Int64(gib), "nothing is lost, only coarsened")
    #expect(net["/vol/build/out"] == Int64(gib), "a large change keeps its own path through the storm")
}

// MARK: Keeping it current (section 16.3)

private func keeperFixture(store: URL? = nil) -> (FakeVolume, DiskTreeKeeper, OccupancyTree) {
    let fs = FakeVolume()
    fs.dirs["/vol"] = []
    fs.mkdir("/vol/work")
    fs.write("/vol/work/old", 100 * mib)
    fs.mkdir("/vol/work/small")
    fs.write("/vol/work/small/f", mib)
    let occupancy = OccupancyTree()
    let keeper = DiskTreeKeeper(root: "/vol", mount: "/vol", volumeID: fs.id, fs: fs, occupancy: occupancy, storeDirectory: store)
    return (fs, keeper, occupancy)
}

@Test func aWriteChangesTheTreeAndShowsAsGrowthWithoutAnyPopover() throws {
    let (fs, keeper, occupancy) = keeperFixture()
    keeper.censusFinished(VolumeWalk.list(root: "/vol", volumeID: fs.id, fs: fs), startedAt: Date(), at: 1_000)
    #expect(occupancy.view().measuredAt == 1_000)
    #expect(keeper.size?.bytes == 101 * mib)

    // 2 GiB into a directory the census found empty, then into an existing one.
    fs.mkdir("/vol/work/fresh")
    fs.mkdir("/vol/work/fresh/job")
    fs.write("/vol/work/fresh/job/blob", 2 * gib)
    keeper.enqueue("/vol/work/fresh/job")
    fs.write("/vol/work/old2", 50 * mib)
    keeper.enqueue("/vol/work")
    #expect(keeper.drainOnce(now: 1_060))
    #expect(keeper.size?.bytes == 101 * mib + 2 * gib + 50 * mib)

    let growth = keeper.growthTree(now: 1_090, cutoff: 0.6)
    #expect(growth.seconds == 90)
    #expect(growth.tree.bytes == 2 * gib + 50 * mib)
    #expect(DiskGrowth.growing(growth.tree, limit: 3).first?.path == "/vol/work/fresh/job", "the directory that holds the bytes")

    // The growth route answers from it, in the shape Sentinel reads.
    let reply = LoadmonAPI.growthReply(windowSeconds: growth.seconds, tree: growth.tree, query: [:])
    let body = try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    #expect(Set(body.keys) == ["measure", "window_seconds", "cutoff", "bytes", "bytes_per_sec", "tree"])
    #expect(body["window_seconds"] as? Double == 90)
    let row = try #require(((body["tree"] as? [String: Any])?["children"] as? [[String: Any]])?.first)
    #expect(row["path"] as? String == "/vol/work/fresh/job", "collapsed to the directory that grew")

    // A folded leaf is re-walked whole; a removed directory subtracts.
    fs.write("/vol/work/small/g", 3 * mib)
    keeper.enqueue("/vol/work/small/f")
    fs.rmdir("/vol/work/fresh")
    keeper.enqueue("/vol/work/fresh")
    keeper.drainOnce(now: 1_200)
    #expect(keeper.size?.bytes == 101 * mib + 50 * mib + 3 * mib)
    // Written and deleted inside the window, the 2 GiB nets to nothing; what grew still shows.
    let after = keeper.growthTree(now: 1_210, cutoff: 1)
    #expect(after.tree.bytes == 50 * mib + 3 * mib)
    #expect(DiskGrowth.growing(after.tree, limit: 3).map(\.path).sorted() == ["/vol/work", "/vol/work/small"])

    // A tree deleted beside a growing one does not hide it.
    fs.mkdir("/vol/work/next")
    fs.write("/vol/work/next/blob", gib)
    keeper.enqueue("/vol/work/next")
    fs.rmdir("/vol/work/small")
    keeper.enqueue("/vol/work/small")
    keeper.drainOnce(now: 1_300)
    let mixed = keeper.growthTree(now: 1_310, cutoff: 0.6)
    #expect(DiskGrowth.growing(mixed.tree, limit: 3).first?.path == "/vol/work/next")
}

@Test func aDirectoryIsReListedAtMostOncePerGap() {
    let (fs, keeper, _) = keeperFixture()
    keeper.censusFinished(VolumeWalk.list(root: "/vol", volumeID: fs.id, fs: fs), startedAt: Date(), at: 1_000)
    keeper.enqueue("/vol/work")
    keeper.drainOnce(now: 1_000)
    let first = keeper.currentStats.relists
    fs.write("/vol/work/more", 10 * mib)
    keeper.enqueue("/vol/work")
    keeper.drainOnce(now: 1_010)
    #expect(keeper.currentStats.relists == first, "inside the gap it waits")
    keeper.drainOnce(now: 1_000 + DiskTreeKeeper.relistGapSeconds)
    #expect(keeper.currentStats.relists == first + 1)
    #expect(keeper.size?.bytes == 111 * mib)
}

@Test func eventsInsideOneFoldedLeafShareOneReWalkAMinute() {
    let (fs, keeper, _) = keeperFixture()
    keeper.censusFinished(VolumeWalk.list(root: "/vol", volumeID: fs.id, fs: fs), startedAt: Date(), at: 1_000)
    fs.mkdir("/vol/work/small/a")
    fs.mkdir("/vol/work/small/b")
    fs.write("/vol/work/small/a/x", mib)
    keeper.enqueue("/vol/work/small/a")
    keeper.enqueue("/vol/work/small/b")
    let before = keeper.currentStats.walks
    keeper.drainOnce(now: 1_000)
    #expect(keeper.currentStats.walks == before + 1, "the second path waits for the leaf's next turn")
    #expect(keeper.size?.bytes == 102 * mib)
    keeper.drainOnce(now: 1_000 + DiskTreeKeeper.relistGapSeconds)
    #expect(keeper.currentStats.walks == before + 2)
}

@Test func droppedEventsForTheWholeVolumeAreCountedNotReWalked() {
    let (fs, keeper, _) = keeperFixture()
    keeper.censusFinished(VolumeWalk.list(root: "/vol", volumeID: fs.id, fs: fs), startedAt: Date(), at: 1_000)
    let asked = Flag()
    keeper.onWalkNeeded { _ in asked.set() }
    let walks = keeper.currentStats.walks
    keeper.enqueue("/vol", scanSubdirectories: true)
    keeper.drainOnce(now: 1_010)
    #expect(!asked.value, "the daily census corrects the tree; a census per drop would walk all day")
    #expect(keeper.currentStats.rootDrops == 1)
    #expect(keeper.currentStats.walks == walks)
    // Below the root, a must-scan event re-walks that subtree.
    fs.write("/vol/work/small/new", 20 * mib)
    keeper.enqueue("/vol/work", scanSubdirectories: true)
    keeper.drainOnce(now: 1_020)
    #expect(keeper.currentStats.counts["subtree"] == 1)
    #expect(keeper.size?.bytes == 121 * mib)
}

@Test func anOverflowingQueueBecomesABoundedSetOfAncestors() {
    var paths = Set<String>()
    for a in 0..<100 { for b in 0..<10 { paths.insert("/vol/a\(a)/b\(b)/c") } }
    let reduced = DiskTreeKeeper.ancestors(of: paths, root: "/vol", limit: DiskTreeKeeper.overflowAncestors)
    #expect(reduced.count <= DiskTreeKeeper.overflowAncestors)
    for path in paths { #expect(reduced.contains { path == $0 || path.hasPrefix($0 + "/") }) }
}

@Test func firmlinkedEventPathsMapToTheDataVolume() {
    let occupancy = OccupancyTree()
    let keeper = DiskTreeKeeper(root: "/System/Volumes/Data", mount: "/System/Volumes/Data", volumeID: VolumeID(a: 1, b: 1),
                                occupancy: occupancy, storeDirectory: nil, watchesEvents: false)
    #expect(keeper.treePath("/Users/me/work/") == "/System/Volumes/Data/Users/me/work")
    #expect(keeper.treePath("/private/tmp") == "/System/Volumes/Data/private/tmp")
    #expect(keeper.treePath("/System/Volumes/Data/Users/me") == "/System/Volumes/Data/Users/me")
    #expect(keeper.treePath("/") == "/System/Volumes/Data")
    let sub = DiskTreeKeeper(root: "/Volumes/Storage/x", mount: "/Volumes/Storage", volumeID: VolumeID(a: 1, b: 1),
                             occupancy: occupancy, storeDirectory: nil, watchesEvents: false)
    #expect(sub.treePath("/Volumes/Storage/x/y/") == "/Volumes/Storage/x/y")
    #expect(sub.treePath("/Volumes/Storage/z") == nil)
}

@Test func aRestartResumesTheSavedTreeWithoutAWalk() throws {
    let store = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-disktree-\(UUID())")
    defer { try? FileManager.default.removeItem(at: store) }
    let (fs, keeper, _) = keeperFixture(store: store)
    keeper.censusFinished(VolumeWalk.list(root: "/vol", volumeID: fs.id, fs: fs), startedAt: Date(), at: 1_000)
    fs.write("/vol/work/later", 30 * mib)
    keeper.enqueue("/vol/work", id: 41)
    keeper.drainOnce(now: 1_100)
    keeper.stop()
    #expect(FileManager.default.fileExists(atPath: store.appendingPathComponent("tree.bin").path))

    let occupancy = OccupancyTree()
    let again = DiskTreeKeeper(root: "/vol", mount: "/vol", volumeID: fs.id, fs: fs, occupancy: occupancy, storeDirectory: store)
    let asked = Flag()
    again.onWalkNeeded { _ in asked.set() }
    again.start()
    defer { again.stop() }
    #expect(!asked.value, "no walk is requested when the saved tree resumes")
    #expect(again.currentStats.restored)
    #expect(again.size?.bytes == 131 * mib)
    #expect(again.currentStats.eventID == 41, "the stream resumes after the last event applied")

    // A different volume's saved tree is not used.
    let other = DiskTreeKeeper(root: "/vol", mount: "/vol", volumeID: VolumeID(a: 9, b: 9), fs: fs, occupancy: OccupancyTree(),
                               storeDirectory: store)
    let otherAsked = Flag()
    other.onWalkNeeded { _ in otherAsked.set() }
    other.start()
    other.stop()
    #expect(otherAsked.value)
}

@Test func aRestoredCensusSnapshotDoesNotHideTheTreesNewerCut() {
    let occupancy = OccupancyTree()
    let fresh = OccupancyNode(path: "/", bytes: 9, share: 1, bytesPerSec: 0, children: [])
    occupancy.update(problems: fresh, largest: [:], at: 200, builtAt: 100)
    #expect(occupancy.view().measuredAt == 100, "the tree's build time stands in until the snapshot arrives")
    let stale = OccupancyView(scanning: false, measuredAt: 150, partial: true, blockedCount: 2, blocked: ["/x"], windowSeconds: 0,
                              tree: OccupancyNode(path: "/", bytes: 1, share: 1, bytesPerSec: 0, children: []))
    occupancy.restore(stale)
    #expect(occupancy.view().tree?.bytes == 9)
    #expect(occupancy.view().measuredAt == 150)
    #expect(occupancy.view().blockedCount == 2)
}

private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var on = false
    func set() { lock.lock(); on = true; lock.unlock() }
    var value: Bool { lock.lock(); defer { lock.unlock() }; return on }
}

// MARK: Trend (section 16.4)

@Test func theDailyTrendKeepsLargeAndChangedNodesWithinItsBudget() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-trend-\(UUID())")
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Database(path: root.appendingPathComponent("loadmon.sqlite").path)
    defer { db.close() }

    // A tree shaped like this host's: thousands of directories over 16 MiB, hundreds over 1 GiB.
    var rows: [(String, UInt64, UInt32)] = []
    for user in 0..<4 {
        for project in 0..<60 {
            for part in 0..<12 {
                rows.append(("/System/Volumes/Data/Users/user\(user)/work/github.com/org\(project % 7)/project-\(project)/build/part-\(part)",
                             UInt64(project * 13 + part + 1) * 40 * mib, 10))
            }
        }
    }
    var tree = DiskTree.build(root: "/System/Volumes/Data", observations: observations(rows))
    let picked = DiskTrend.select(tree, changes: ["/System/Volumes/Data/Users/user1/work/github.com/org3/project-3/build/part-0": Int64(gib)])
    #expect(picked.count <= DiskTrend.maxRows)
    #expect(picked.contains { $0.path == "/System/Volumes/Data/Users/user1/work/github.com/org3/project-3/build/part-0" },
            "a changed node is kept though it is small")
    #expect(picked.filter { $0.bytes >= DiskTrend.minBytes }.count == {
        var count = 0
        tree.forEach { _, bytes in if bytes >= DiskTrend.minBytes { count += 1 } }
        return min(count, DiskTrend.maxRows)
    }())

    func fileBytes() -> UInt64 {
        var pages: Int64 = 0
        var size: Int64 = 0
        try? db.writer.run("PRAGMA page_count") { pages = $0.int(0) }
        try? db.writer.run("PRAGMA page_size") { size = $0.int(0) }
        return UInt64(pages * size)
    }
    try db.writer.exec("PRAGMA wal_checkpoint(TRUNCATE)")
    let before = fileBytes()
    let day: Int64 = 20_000
    try db.saveTrend(day: day, rows: picked)
    let firstDay = fileBytes() - before
    // The next day the same tree has moved a little.
    let node = try #require(tree.node(at: "/System/Volumes/Data/Users/user2/work/github.com/org1/project-8/build/part-3"))
    tree.setOwn(node, bytes: 9 * gib, files: 10)
    try db.saveTrend(day: day + 1, rows: DiskTrend.select(tree, changes: [tree.path(of: node): Int64(8 * gib)]))
    let secondDay = fileBytes() - before - firstDay
    let budget: UInt64 = 100 << 10
    print("disk trend: \(picked.count) rows; first day \(firstDay) bytes, second day \(secondDay) bytes")
    #expect(firstDay <= budget, "first day grew \(firstDay) bytes")
    #expect(secondDay <= budget, "second day grew \(secondDay) bytes")

    let found = try #require(db.trend(path: "/System/Volumes/Data/Users/user2/work/github.com/org1/project-8/build/part-3/not-stored",
                                      since: day - 10))
    #expect(found.path == "/System/Volumes/Data/Users/user2/work/github.com/org1/project-8/build/part-3")
    #expect(found.days.map(\.day) == [day + 1], "nearest stored ancestor-or-self; it was not stored the first day")
    #expect(found.days.last?.bytes == 9 * gib)
    #expect(db.lastTrendDay() == day + 1)
    #expect(db.trend(path: "/nowhere", since: 0) == nil)
}

// MARK: Linking (section 16.5)

@Test func aGrowingDirectoryIsLinkedToTheWorkloadThatWroteMostWithAConfidence() {
    let dirs = [
        GrowingDirectory(path: "/data/repo/out", bytes: 2 * gib),
        GrowingDirectory(path: "/data/tmp/cache", bytes: gib),
        GrowingDirectory(path: "/data/elsewhere", bytes: gib),
    ]
    let links = DiskLinks.link(dirs,
                               cwds: ["t3:a": ["/data/repo/src"], "t3:b": ["/data/repo"], "svc:c": ["/data/home"]],
                               anchors: ["t3:a": ["/data/repo"], "t3:b": ["/data/repo"], "svc:c": ["/data/home"]],
                               writing: ["svc:c": ["/data/tmp/cache/blob"]],
                               written: ["t3:a": 5 * gib, "t3:b": gib, "svc:c": 1])
    #expect(links[0].workload == "t3:a", "the anchor holds the directory; t3:a wrote most")
    #expect(links[0].confidence == .cwd)
    #expect(links[1].workload == "svc:c")
    #expect(links[1].confidence == .direct)
    #expect(links[2].workload == nil)
    #expect(links[2].confidence == LinkConfidence.none)
    #expect(DiskLinks.anchor("/r/a/b", isRepository: { $0 == "/r" }) == "/r")
    #expect(DiskLinks.anchor("/r/a/b", isRepository: { _ in false }) == "/r/a/b")
    #expect(DiskLinks.sentence(Array(links.prefix(1)), seconds: 3600).contains("/data/repo/out (+2.0 GiB, confidence cwd)"))
}

private final class Persisted: @unchecked Sendable {
    let lock = NSLock()
    var incidents: [Incident] = []
}

@Test func theDiskWriterRuleNamesTheGrowingDirectoryBehindTheWorkload() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-link-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let configPath = root.appendingPathComponent("config.json").path
    try """
    {"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},"scope":{"only":["owner:*"]},
     "rules":{"disk_writer":{"written_gib":1,"free_drop_gib":0}}}
    """.write(toFile: configPath, atomically: true, encoding: .utf8)
    let config = ConfigFile(path: configPath, development: true, home: root.path)
    let sink = Persisted()
    let detector = Detector(configFile: config, development: true, home: root.path, ncpu: 8, ramBytes: 16 * gib,
                            tickSeconds: 5, stored: ([], [], 1), persist: { changed, _ in
                                sink.lock.lock()
                                sink.incidents.append(contentsOf: changed)
                                sink.lock.unlock()
                            })
    detector.onGrowth { _ in
        GrowthSnapshot(seconds: 600, directories: [GrowingDirectory(path: "/data/work/repo/out", bytes: 2 * gib)]) { "/data" + $0 }
    }
    var batch = FoldBatch(minute: 0)
    batch.liveKinds = ["owner:build": "owner"]
    batch.detection = ["owner:build": WorkloadFold(cpuNs: 0, memBytes: 0, writtenBytes: 3 * gib, procs: 1)]
    batch.cwds = ["owner:build": ["/work/repo": 1]]
    detector.fold(now: 10_000, seconds: 60, batch: batch, processes: { _, _, _ in [] })
    sink.lock.lock()
    let finding = sink.incidents.last { $0.rule == .diskWriter }?.evidence
    sink.lock.unlock()
    let evidence = try #require(finding)
    #expect(evidence.finding.contains("/data/work/repo/out (+2.0 GiB, confidence cwd)"), "\(evidence.finding)")
    #expect(evidence.numbers["linked_directories"] == 1)
}

@Test func theBulkDirectoryReadMatchesLstatAndSkipsLinks() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-bulk-\(UUID())")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("sub"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for index in 0..<600 {
        try Data(repeating: 0x5a, count: (index % 7) * 5_000).write(to: root.appendingPathComponent("file-\(index) with space"))
    }
    try FileManager.default.linkItem(at: root.appendingPathComponent("file-1 with space"), to: root.appendingPathComponent("hard"))
    try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("soft"), withDestinationURL: root.appendingPathComponent("sub"))
    let entries = try #require(OSVolumeFS().readDir(root.path))
    #expect(entries.count == 602, "600 files, the hard link and the directory; not the symlink")
    #expect(entries.filter(\.isDirectory).map(\.name) == ["sub"])
    for entry in entries where !entry.isDirectory {
        var info = stat()
        #expect(lstat(root.appendingPathComponent(entry.name).path, &info) == 0)
        #expect(entry.bytes == UInt64(info.st_blocks) * 512, "\(entry.name)")
    }
    let hard = try #require(entries.first { $0.name == "hard" })
    #expect(hard.linkCount == 2)
    #expect(hard.hardLinkInode != nil)
    #expect(OSVolumeFS().readDir(root.appendingPathComponent("missing").path) == nil)
}
