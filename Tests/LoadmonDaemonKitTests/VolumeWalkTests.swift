// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

private struct MemVolume: VolumeFS {
    var id: [String: VolumeID]
    var entries: [String: [VolumeEntry]]
    var blocked: Set<String>

    func volumeID(_ path: String) -> VolumeID? {
        if blocked.contains(path) { return nil }
        return id[path]
    }

    func readDir(_ path: String) -> [VolumeEntry]? {
        if blocked.contains(path) { return nil }
        return entries[path]
    }
}

@Test func occupancyTreePublishesTheCensusAndStampsIoLater() {
    let tree = OccupancyTree()
    #expect(tree.view().tree == nil)
    tree.setScanning(true)
    #expect(tree.view().scanning == true)
    #expect(tree.view().tree == nil)
    tree.replace(
        census: VolumeCensus(
            observations: [
                DirectoryObservation(directory: "/disk/big", bytes: 800),
                DirectoryObservation(directory: "/disk/small", bytes: 200),
            ],
            blocked: ["/disk/secret"],
            blockedCount: 1,
            mounts: [],
            directories: 3,
            files: 2
        ),
        at: 10
    )
    let published = tree.view()
    #expect(published.scanning == false)
    #expect(published.partial == true)
    #expect(published.tree?.bytes == 1000)
    #expect(published.tree?.children.map(\.path) == ["/disk"])
    #expect(published.tree?.children.first?.children.map(\.path) == ["/disk/big"])
    tree.attach(
        growth: [DirectoryObservation(directory: "/disk/big/hot", bytes: 500)],
        windowSeconds: 10
    )
    let rated = tree.view().tree
    #expect(rated?.bytesPerSec == 50)
    #expect(rated?.children.first?.bytesPerSec == 50)
    #expect(rated?.children.first?.children.first?.bytesPerSec == 50)
}

@Test func volumeWalkStaysOnTheVolumeAndSumsFilesInPlace() {
    let here = VolumeID(a: 1, b: 1)
    let other = VolumeID(a: 2, b: 2)
    let fs = MemVolume(
        id: [
            "/vol": here,
            "/vol/big": here,
            "/vol/small": here,
            "/vol/mnt": other,
            "/vol/secret": here,
        ],
        entries: [
            "/vol": [
                VolumeEntry(name: "big", bytes: 0, isDirectory: true),
                VolumeEntry(name: "small", bytes: 0, isDirectory: true),
                VolumeEntry(name: "mnt", bytes: 0, isDirectory: true),
                VolumeEntry(name: "secret", bytes: 0, isDirectory: true),
                VolumeEntry(name: "note", bytes: 10, isDirectory: false),
            ],
            "/vol/big": [VolumeEntry(name: "file", bytes: 700, isDirectory: false)],
            "/vol/small": [VolumeEntry(name: "file", bytes: 200, isDirectory: false)],
            "/vol/mnt": [VolumeEntry(name: "file", bytes: 5000, isDirectory: false)],
        ],
        blocked: ["/vol/secret"]
    )
    let census = VolumeWalk.list(root: "/vol", volumeID: here, fs: fs)
    let bytes = Dictionary(uniqueKeysWithValues: census.observations.map { ($0.directory, $0.bytes) })
    #expect(bytes["/vol"] == 10)
    #expect(bytes["/vol/big"] == 700)
    #expect(bytes["/vol/small"] == 200)
    #expect(bytes["/vol/mnt"] == nil)
    #expect(census.mounts == ["/vol/mnt"])
    #expect(census.blocked == ["/vol/secret"])
    #expect(census.files == 3)
    let tree = DirectoryRanker.problems(census.observations, cutoff: 0.6)
    #expect(tree.children.map(\.path) == ["/vol"])
    #expect(tree.children[0].children.map(\.path) == ["/vol/big"])
}

@Test func volumeMountOfARealDirectoryIsStable() {
    let path = URL(fileURLWithPath: FileManager.default.temporaryDirectory.path).resolvingSymlinksInPath().path
    let found = VolumeMount.containing(path)
    let again = VolumeMount.containing(path)
    #expect(found?.mount.isEmpty == false)
    #expect(found?.id == again?.id)
}

@Test func theCensusCapsTheBlockedSampleButCountsEveryEntry() {
    let volume = VolumeID(a: 1, b: 1)
    let count = VolumeWalk.blockedSample + 1
    let entries = (0..<count).map { VolumeEntry(name: "blocked-\($0)", bytes: 0, isDirectory: false, blocked: true) }
    let census = VolumeWalk.list(root: "/vol", volumeID: volume, fs: MemVolume(id: ["/vol": volume], entries: ["/vol": entries], blocked: []))
    #expect(census.blocked.count == VolumeWalk.blockedSample)
    #expect(census.blockedCount == count)
}

@Test func censusChargesHardLinkedBlocksOnce() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-links-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let original = root.appendingPathComponent("a")
    try Data(repeating: 0x5a, count: 64 * 1024).write(to: original)
    let fs = OSVolumeFS()
    let volume = try #require(fs.volumeID(root.path))
    let first = VolumeWalk.list(root: root.path, volumeID: volume, fs: fs)
    let allocated = try #require(first.observations.first?.bytes)
    #expect(allocated > 0)

    try FileManager.default.linkItem(at: original, to: root.appendingPathComponent("b"))
    let linked = VolumeWalk.list(root: root.path, volumeID: volume, fs: fs)
    #expect(linked.files == 2)
    #expect(linked.observations.map(\.bytes) == [allocated])
}

@Test func aCheckpointResumesAtTheNextDirectoryAndRemembersHardLinks() throws {
    let cache = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-census-\(UUID())")
    defer { try? FileManager.default.removeItem(at: cache) }
    let volume = VolumeID(a: 1, b: 1)
    var hardLink = VolumeEntry(name: "shared", bytes: 128, isDirectory: false)
    hardLink.hardLinkInode = 42
    let fs = MemVolume(
        id: ["/vol": volume, "/vol/a": volume, "/vol/b": volume],
        entries: ["/vol": [
            VolumeEntry(name: "a", bytes: 0, isDirectory: true),
            VolumeEntry(name: "b", bytes: 0, isDirectory: true),
            VolumeEntry(name: "note", bytes: 8, isDirectory: false),
        ], "/vol/a": [hardLink], "/vol/b": [hardLink]],
        blocked: []
    )
    let store = CensusStore(directory: cache, identity: .init(root: "/vol", volume: volume))
    var walk = CensusStore.Walk(startedAt: Date(), progress: VolumeWalk.Progress(root: "/vol"))
    let entered = walk.progress.advance(volumeID: volume, fs: fs)
    #expect(entered)
    try store.checkpoint(&walk)
    let visited = walk.progress.advance(volumeID: volume, fs: fs)
    let queued = walk.progress.advance(volumeID: volume, fs: fs)
    #expect(visited && queued)
    try store.checkpoint(&walk)
    let saved = try store.loadWalk(completed: nil)
    var resumed = try #require(saved)
    let different = CensusStore(directory: cache, identity: .init(root: "/vol", volume: VolumeID(a: 2, b: 2)))
    #expect(try different.loadWalk(completed: nil) == nil)
    #expect(resumed.progress.cursor.stack.last?.path == "/vol/b")
    var remaining = fs
    remaining.blocked = ["/vol", "/vol/a"]
    while resumed.progress.advance(volumeID: volume, fs: remaining) {}
    let complete = VolumeWalk.list(root: "/vol", volumeID: volume, fs: fs)
    #expect(resumed.progress.census == complete)
    let tree = OccupancyTree()
    tree.replace(census: resumed.progress.census, at: 30)
    try store.saveSnapshot(tree.view(), walkID: resumed.id, startedAt: resumed.startedAt)
    #expect(try store.loadSnapshot()?.view == tree.view())
    #expect(try store.loadWalk(completed: resumed.id) == nil)
}
