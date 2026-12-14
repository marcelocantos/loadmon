// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import LoadmonDaemonKit
import Testing

/// Reads a real temporary tree and charges a fixed amount of thread CPU per directory.
/// The charge is larger than `passCPUSeconds`, so how many directories a slice reads does
/// not move when the host is busy: the cut compares the same clock this burn advances.
private final class ChargedVolume: VolumeFS, @unchecked Sendable {
    let inner = OSVolumeFS()
    let burn: Double
    var reads = 0
    var spin: UInt64 = 0

    init(burn: Double) { self.burn = burn }

    func volumeID(_ path: String) -> VolumeID? { inner.volumeID(path) }
    func exists(_ path: String) -> Bool { inner.exists(path) }

    func readDir(_ path: String) -> [VolumeEntry]? {
        reads += 1
        let start = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        while Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- start) / 1e9 < burn {
            spin &+= 1
        }
        guard var entries = inner.readDir(path) else { return nil }
        // The census counts allocated size. A sparse file preallocated to `foldBytes` can
        // still report far less, and the branch then folds into one leaf. One re-list of
        // that leaf reads every child, so the 0.25 s cut never gets a second directory.
        for index in entries.indices where entries[index].name == "big" && entries[index].bytes < DiskTree.foldBytes {
            entries[index].bytes = DiskTree.foldBytes
        }
        return entries
    }
}

private struct BudgetTree {
    let root: URL
    let children: Int
    /// `branch` plus each child. The keeper's own root is not part of the re-walk:
    /// a must-scan of that root is counted as a drop, not queued.
    var directories: Int { children + 1 }
    var path: String { root.path }
    var branch: String { root.appendingPathComponent("branch").path }
    func child(_ index: Int) -> String { root.appendingPathComponent("branch/d\(index)").path }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

/// Each child is its own directory with an allocated file, so the census keeps the
/// directory and a re-list of it is one directory read.
private func budgetTree(children: Int) throws -> BudgetTree {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-rewalk-\(UUID().uuidString)")
    let branch = root.appendingPathComponent("branch")
    try FileManager.default.createDirectory(at: branch, withIntermediateDirectories: true)
    let bytes = Int64(DiskTree.foldBytes)
    for child in 0..<children {
        let dir = branch.appendingPathComponent("d\(child)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(dir.appendingPathComponent("big").path, O_CREAT | O_WRONLY | O_CLOEXEC, 0o644)
        try #require(fd >= 0)
        defer { close(fd) }
        var store = fstore_t(fst_flags: UInt32(F_ALLOCATECONTIG), fst_posmode: F_PEOFPOSMODE, fst_offset: 0,
                             fst_length: bytes, fst_bytesalloc: 0)
        if fcntl(fd, F_PREALLOCATE, &store) == -1 {
            store.fst_flags = UInt32(F_ALLOCATEALL)
            try #require(fcntl(fd, F_PREALLOCATE, &store) != -1)
        }
        try #require(ftruncate(fd, bytes) == 0)
    }
    return BudgetTree(root: root, children: children)
}

/// Records the re-walk slice and the re-list cut. One slice reads one directory: the
/// re-walk yields at the same 0.25 s cut as a re-list, and the tree changes only when
/// the walk finishes. Both numbers are directory reads, not a share of a core.
@Test func reWalkSliceAndRelistCutStayPut() throws {
    #expect(DiskTreeKeeper.workerCoreShare == 0.05, "worker-core-share")
    #expect(DiskTreeKeeper.passCPUSeconds == 0.25, "pass-cpu-seconds")
    let cpu = 1.0
    let wall = 0.25
    let pause = DiskTreeKeeper.pause(afterCPU: cpu, wall: wall)
    #expect(pause == cpu / 0.05 - wall, "pass-and-sleep")
    #expect(wall + pause == cpu / 0.05, "pass-and-sleep")
    #expect(DiskTreeKeeper.pause(afterCPU: 0.05, wall: 2) == 0, "pass-and-sleep")
    let readme = try String(contentsOfFile: URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("README.md").path, encoding: .utf8)
    #expect(readme.contains("Each of its two worker threads keeps under 5% of a core."), "readme-worker-share")

    let children = 3
    let tree = try budgetTree(children: children)
    defer { tree.remove() }
    let mounted = try #require(VolumeMount.containing(tree.path))
    // Above the 0.25 s cut, so a pass that still has the cut reads one directory.
    // The census uses the same reader: it is what keeps each child at `foldBytes`.
    let fs = ChargedVolume(burn: 0.30)
    let census = VolumeWalk.list(root: tree.path, volumeID: mounted.id, fs: fs)
    fs.reads = 0
    let keeper = DiskTreeKeeper(root: tree.path, mount: mounted.mount, volumeID: mounted.id, fs: fs,
                                occupancy: OccupancyTree(), storeDirectory: nil)
    keeper.censusFinished(census, startedAt: Date(), at: 1_000)
    #expect(census.directories == tree.directories + 1, "uncapped-subtree-entries")

    let before = try #require(keeper.size).bytes
    try Data(repeating: 0x61, count: 1 << 20).write(to: URL(fileURLWithPath: tree.child(0) + "/extra"))
    keeper.enqueue(tree.branch, scanSubdirectories: true)
    // Re-locked from the whole subtree (every directory in one slice) when the re-walk
    // started yielding at passCPUSeconds.
    #expect(keeper.drainWalk(now: 2_000), "subtree-slice-entries")
    #expect(fs.reads == 1, "subtree-slice-entries")
    #expect(try #require(keeper.size).bytes == before, "subtree-published-once")
    var slices = 1
    var previousReads = fs.reads
    while (keeper.size?.bytes ?? 0) == before {
        #expect(keeper.drainWalk(now: 2_000 + Double(slices)), "subtree-slice-entries")
        #expect(fs.reads - previousReads <= 1, "subtree-slice-entries")
        previousReads = fs.reads
        slices += 1
        if slices > tree.directories + 2 { break }
    }
    #expect(slices <= tree.directories + 2, "subtree-slice-entries")
    #expect(try #require(keeper.size).bytes > before, "subtree-published-once")
    #expect(fs.reads == tree.directories, "subtree-slice-entries")
    // Yielding must not change what is reported: the sliced walk and one uncapped walk agree.
    let uncapped = VolumeWalk.list(root: tree.path, volumeID: mounted.id, fs: fs)
    let expected = uncapped.observations.reduce(UInt64(0)) { $0 &+ $1.bytes }
    #expect(try #require(keeper.size).bytes == expected, "subtree-sizes-unchanged")

    fs.reads = 0
    for child in 0..<children { keeper.enqueue(tree.child(child)) }
    #expect(keeper.drainLists(now: 3_000), "relist-slice-entries")
    #expect(fs.reads == 1, "relist-slice-entries")
    #expect(try #require(keeper.size).pending == children - 1, "relist-slice-entries")
}

/// A tree that keeps changing while it is re-walked still finishes: each slice reads one
/// directory and the walk never restarts, so the slice count is bounded by the directory count.
@Test func aSubtreeThatKeepsChangingStillFinishes() throws {
    let children = 3
    let tree = try budgetTree(children: children)
    defer { tree.remove() }
    let mounted = try #require(VolumeMount.containing(tree.path))
    let fs = ChargedVolume(burn: 0.30)
    let census = VolumeWalk.list(root: tree.path, volumeID: mounted.id, fs: fs)
    let keeper = DiskTreeKeeper(root: tree.path, mount: mounted.mount, volumeID: mounted.id, fs: fs,
                                occupancy: OccupancyTree(), storeDirectory: nil)
    keeper.censusFinished(census, startedAt: Date(), at: 1_000)
    let before = try #require(keeper.size).bytes
    keeper.enqueue(tree.branch, scanSubdirectories: true)
    var slices = 0
    while (keeper.size?.bytes ?? 0) == before, slices <= tree.directories + 2 {
        // A new file and a fresh re-walk request for the same subtree before every slice.
        try Data(repeating: 0x62, count: 1 << 20).write(to: URL(fileURLWithPath: tree.child(slices % children) + "/churn\(slices)"))
        keeper.enqueue(tree.branch, scanSubdirectories: true)
        _ = keeper.drainWalk(now: 2_000 + Double(slices))
        slices += 1
    }
    #expect(slices <= tree.directories + 2, "subtree-finishes-under-churn")
    #expect(try #require(keeper.size).bytes > before, "subtree-finishes-under-churn")
}
