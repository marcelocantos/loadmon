// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

@Test func logAxisPinsTheEdgesAndTheGeometricMiddle() {
    #expect(abs(TimeScale.fraction(age: TimeScale.recentAge) - 1) < 1e-9)
    #expect(abs(TimeScale.fraction(age: TimeScale.distantAge)) < 1e-9)
    let middle = (TimeScale.recentAge * TimeScale.distantAge).squareRoot()
    #expect(abs(TimeScale.fraction(age: middle) - 0.5) < 1e-9)
    #expect(TimeScale.logSpan / log(10) > 5)
}

@Test func timeGridFillsEachStepUntilTheNextUnitChange() {
    let ticks = TimeScale.ticks
    #expect(ticks.first?.age == TimeScale.distantAge)
    #expect(ticks.last?.age == TimeScale.recentAge)
    let ages = ticks.map(\.age)
    #expect(ages == ages.sorted(by: >))
    #expect(ticks.map(\.fraction) == ticks.map(\.fraction).sorted())

    #expect(covers(ages, from: 5, through: 60, by: 5))
    #expect(covers(ages, from: 60, through: 10 * 60, by: 60))
    #expect(covers(ages, from: 10 * 60, through: 60 * 60, by: 10 * 60))
    #expect(covers(ages, from: 60 * 60, through: 6 * 60 * 60, by: 60 * 60))
    #expect(covers(ages, from: 6 * 60 * 60, through: 24 * 60 * 60, by: 6 * 60 * 60))
    #expect(covers(ages, from: 24 * 60 * 60, through: 7 * 24 * 60 * 60, by: 24 * 60 * 60))

    // Minutes run through 10m. From there the step is 10m, so 15m is not a line and 20m is.
    #expect(ages.contains(6 * 60))
    #expect(ages.contains(9 * 60))
    #expect(!ages.contains(15 * 60))
    #expect(ages.contains(20 * 60))

    let labels = ticks.compactMap(\.label)
    #expect(labels == ["7d", "1d", "6h", "1h", "10m", "5m", "1m", "30s", "15s", "5s"])
    #expect(labels.allSatisfy { $0.range(of: #"^\d+[smhd]$"#, options: .regularExpression) != nil })
    let labeled = ticks.filter { $0.label != nil }.map(\.fraction)
    for pair in zip(labeled, labeled.dropFirst()) {
        #expect(pair.1 - pair.0 >= 0.05)
    }
}

@Test func graphBinsKeepRecentOnTheRightAndDropTheIncompleteEdge() {
    let now = 1_000_000.0
    let samples = [
        SamplePoint(ts: now - TimeScale.recentAge, cpu: 10, gpu: 0, net: 0, disk: 0),
        SamplePoint(ts: now - TimeScale.distantAge, cpu: 90, gpu: 0, net: 0, disk: 0),
        SamplePoint(ts: now - 1, cpu: 50, gpu: 0, net: 0, disk: 0),
    ]
    let bins = GraphSeries.bins(samples: samples, now: now, columns: 100)
    #expect(bins.last?.cpu == 10)
    #expect(bins.first?.cpu == 90)
    #expect(bins.allSatisfy { $0.cpu != 50 })
    // The sample at the right edge covers the 5s window that ends there, so more
    // than the last column is filled, and nothing else in between is.
    let recent = bins.dropFirst().filter { $0.count > 0 }
    #expect(recent.count > 1)
    #expect(recent.allSatisfy { $0.cpu == 10 })
}

@Test func graphBinsAverageASpikeIntoItsFiveSecondWindow() {
    let now = 1_000_000.0
    let samples = (0..<5).map { index in
        SamplePoint(ts: 999_991 + Double(index), cpu: index == 4 ? 100 : 0, gpu: 0, net: 0, disk: 0)
    }
    let bins = GraphSeries.bins(samples: samples, now: now, columns: 100)
    #expect(bins.contains { abs($0.cpu - 20) < 1e-9 })
    #expect(bins.allSatisfy { $0.count == 0 || abs($0.cpu - 20) < 1e-9 })
}

@Test func oneSaturatedDimensionOutranksAMildSpread() {
    let peg = DemandScore.process(cpu: 100, gpu: 0, net: 0)
    let spread = DemandScore.process(cpu: 40, gpu: 40, net: 40)
    let full = DemandScore.process(cpu: 100, gpu: 100, net: 100)
    #expect(abs(full - 100) < 1e-9)
    #expect(abs(peg - (100 / 3.squareRoot())) < 1e-9)
    #expect(peg > spread)
    #expect(DemandScore.process(cpu: -5, gpu: 0, net: 0) == 0)
}

@Test func smootherHoldsAProcessThenDecaysIt() {
    var smoother = ProcessSmoother(decay: 0.5)
    let first = smoother.push([ProcessSample(pid: 1, name: "a", cpu: 100, gpu: 0, net: 0)])
    #expect(first.count == 1)
    #expect(abs(first[0].score - DemandScore.process(cpu: 100, gpu: 0, net: 0)) < 1e-6)
    let second = smoother.push([ProcessSample(pid: 1, name: "a", cpu: 0, gpu: 0, net: 0)])
    #expect(abs(second[0].cpu - 50) < 1e-6)
}

@Test func problemTreeStopsOnceTheLevelCoversTheCutoff() {
    let tree = DirectoryRanker.problems([
        DirectoryObservation(directory: "/Users/marcelo/proj/hot", bytes: 700),
        DirectoryObservation(directory: "/Users/marcelo/proj/warm", bytes: 200),
        DirectoryObservation(directory: "/Users/marcelo/other", bytes: 100),
    ], cutoff: 0.6)
    #expect(tree.bytes == 1000)
    #expect(tree.children.map(\.path) == ["/Users"])
    let proj = tree.children[0].children[0].children[0]
    #expect(proj.path == "/Users/marcelo/proj")
    #expect(proj.children.map(\.path) == ["/Users/marcelo/proj/hot"])
    #expect(proj.children[0].bytes == 700)
}

@Test func processWindowKeepsTheHeaviestChildrenAndCountsTheRest() {
    func leaf(_ pid: Int32, _ score: Double) -> ProcessNode {
        ProcessNode(
            pid: pid, ppid: 1, name: "p\(pid)", id: Data(),
            cpu: score, gpu: 0, net: 0, score: score,
            ownCPU: score, ownGPU: 0, ownNet: 0, share: 0, children: []
        )
    }
    let parent = ProcessNode(
        pid: 1, ppid: 0, name: "parent", id: Data(),
        cpu: 30, gpu: 0, net: 0, score: 30,
        ownCPU: 0, ownGPU: 0, ownNet: 0, share: 1,
        children: [leaf(2, 20), leaf(3, 8), leaf(4, 2)]
    )
    let top = ProcessRanker.window([parent], depth: 1, childLimit: 8)
    #expect(top[0].children.isEmpty)
    #expect(top[0].omitted == 3)
    let opened = ProcessRanker.window([parent], depth: 2, childLimit: 2)
    #expect(opened[0].children.map(\.pid) == [2, 3])
    #expect(opened[0].omitted == 1)
}

@Test func quieterNodesAboveAHeavierOneCollapseToOther() {
    func node(_ pid: Int32, _ score: Double, _ children: [ProcessNode] = []) -> ProcessNode {
        ProcessNode(
            pid: pid, ppid: 0, name: "p\(pid)", id: Data(),
            cpu: score, gpu: 0, net: 0, score: score,
            ownCPU: score, ownGPU: 0, ownNet: 0, share: 0, children: children
        )
    }
    let lines = ProcessRanker.visible([
        node(1, 9, [node(2, 8), node(3, 0), node(4, 0)]),
        node(5, 6),
        node(6, 0),
    ])
    guard case .node(let launchd, let kids) = lines[0] else {
        Issue.record("missing launchd")
        return
    }
    #expect(launchd.pid == 1)
    guard case .node(let python, let pythonKids) = kids[0] else {
        Issue.record("missing python")
        return
    }
    #expect(python.pid == 2)
    #expect(pythonKids.isEmpty)
    guard case .other(let hiddenChildren) = kids[1] else {
        Issue.record("missing other")
        return
    }
    #expect(hiddenChildren.map(\.pid) == [3, 4])
    guard case .node(let window, _) = lines[1], case .node(let idle, _) = lines[2] else {
        Issue.record("roots changed")
        return
    }
    #expect(window.pid == 5)
    #expect(idle.pid == 6)

    let swapped = ProcessRanker.visible([node(1, 1), node(2, 9)])
    guard case .node(let heavy, _) = swapped[0], case .other(let above) = swapped[1] else {
        Issue.record("heavier later node did not sink the quieter one")
        return
    }
    #expect(heavy.pid == 2)
    #expect(above.map(\.pid) == [1])
}

@Test func oneLevelReturnsTheRowsThatClearTheNextScore() {
    func node(_ pid: Int32, _ score: Double, _ children: [ProcessNode] = []) -> ProcessNode {
        ProcessNode(
            pid: pid, ppid: 0, name: "p\(pid)", id: Data(),
            cpu: score, gpu: 0, net: 0, score: score,
            ownCPU: score, ownGPU: 0, ownNet: 0, share: 0, children: children
        )
    }
    let forest = [
        node(1, 9, [node(2, 8), node(3, 0), node(4, 0)]),
        node(5, 6),
    ]
    let roots = ProcessRanker.oneLevel(forest, maxAfter: 0, hiddenOnly: false)
    #expect(roots.shown.map(\.pid) == [1, 5])
    #expect(roots.shown[0].children.isEmpty)
    #expect(roots.shown[0].omitted == 3)
    #expect(roots.omitted == 0)

    let kids = ProcessRanker.children(of: 1, in: forest, hiddenOnly: false)
    #expect(kids?.shown.map(\.pid) == [2])
    #expect(kids?.omitted == 2)
    #expect(kids?.shown.first?.children.isEmpty == true)
    #expect(kids?.shown.first?.omitted == 0)
    let hidden = ProcessRanker.children(of: 1, in: forest, hiddenOnly: true)
    #expect(hidden?.shown.map(\.pid) == [3, 4])
    #expect(ProcessRanker.children(of: 9, in: forest, hiddenOnly: false) == nil)

    let sunk = ProcessRanker.oneLevel([node(1, 1), node(2, 9)], maxAfter: 0, hiddenOnly: false)
    #expect(sunk.shown.map(\.pid) == [2])
    #expect(sunk.omitted == 1)
}

@Test func singleChildWrappersCollapseToTheDirectoryThatHoldsTheBytes() {
    func dir(_ path: String, _ bytes: UInt64, _ children: [DirectoryProblem] = []) -> DirectoryProblem {
        DirectoryProblem(path: path, bytes: bytes, share: 0, children: children)
    }
    let users = dir("/System/Volumes/Data/Users", 1200, [dir("/System/Volumes/Data/Users/marcelo", 1100)])
    let data = dir("/System/Volumes/Data", 1500, [users])
    let root = dir("/", 1500, [
        dir("/System", 1500, [
            dir("/System/Volumes", 1500, [data]),
        ]),
    ])
    let shown = DirectoryRanker.collapseChain(root)
    #expect(shown.path == "/System/Volumes/Data")
    #expect(shown.children.map(\.path) == ["/System/Volumes/Data/Users"])
    #expect(DirectoryRanker.collapseChain(users).path == "/System/Volumes/Data/Users")
}

@Test func oneLevelDropsADirectoryThatSitsAboveAHeavierOne() {
    func dir(_ path: String, _ bytes: UInt64, _ children: [DirectoryProblem] = []) -> DirectoryProblem {
        DirectoryProblem(path: path, bytes: bytes, share: 0, children: children)
    }
    let root = dir("/", 1100, [
        dir("/vol", 900, [dir("/vol/tiny", 10), dir("/vol/big", 800)]),
        dir("/other", 200),
    ])
    let kids = DirectoryRanker.children(of: "/vol", in: root, hiddenOnly: false)
    #expect(kids?.shown.map(\.path) == ["/vol/big"])
    #expect(kids?.omitted == 1)
    #expect(kids?.shown.first?.children.isEmpty == true)
    #expect(kids?.shown.first?.childCount == 0)
    let hidden = DirectoryRanker.children(of: "/vol", in: root, hiddenOnly: true)
    #expect(hidden?.shown.map(\.path) == ["/vol/tiny"])
    #expect(DirectoryRanker.children(of: "/missing", in: root, hiddenOnly: false) == nil)
}

@Test func runningTreeRollsTotalsUpFromTheLeaves() {
    let tree = RunningTree()
    tree.update([
        ProcessDemand(pid: 1, name: "parent", cpu: 5, gpu: 0, net: 0, score: 0),
        ProcessDemand(pid: 3, name: "child", cpu: 40, gpu: 0, net: 0, score: 0, ppid: 1),
        ProcessDemand(pid: 4, name: "quiet", cpu: 0, gpu: 0, net: 0, score: 0, ppid: 1),
    ])
    let forest = tree.snapshot()
    #expect(forest.map(\.name) == ["parent"])
    #expect(forest[0].cpu == 45)
    #expect(forest[0].ownCPU == 5)
    #expect(forest[0].children.map(\.name) == ["child", "quiet"])
    #expect(forest[0].children[0].cpu == 40)
    tree.update([
        ProcessDemand(pid: 1, name: "parent", cpu: 5, gpu: 0, net: 0, score: 0),
    ])
    #expect(tree.snapshot()[0].children.isEmpty)
    #expect(tree.snapshot()[0].cpu == 5)
}

@Test func processTreeSortsEachLevelByCumulativeLoad() {
    let tree = ProcessRanker.tree([
        ProcessDemand(pid: 1, name: "parent", cpu: 0, gpu: 0, net: 0, score: 0),
        ProcessDemand(pid: 2, name: "light", cpu: 10, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 3, name: "heavy", cpu: 5, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 4, name: "child", cpu: 40, gpu: 0, net: 0, score: 1, ppid: 3),
    ], cutoff: 1)
    #expect(tree[0].children.map(\.name) == ["heavy", "light"])
    #expect(tree[0].children[0].cpu == 45)
    #expect(tree[0].children[0].children.map(\.name) == ["child"])
}

@Test func byteSizesUseDiskUnits() {
    #expect(RateFormat.bytes(500) == "500 B")
    #expect(RateFormat.bytes(1536) == "1.5 KB")
    #expect(RateFormat.bytes(1024 * 1024 * 1024) == "1.0 GB")
}

@Test func processTreeRollsChildrenIntoTheParentAndStopsAtTheCutoff() {
    let tree = ProcessRanker.tree([
        ProcessDemand(pid: 1, name: "launchd", cpu: 0, gpu: 0, net: 0, score: 0),
        ProcessDemand(pid: 2, name: "chrome", cpu: 10, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 3, name: "helper", cpu: 70, gpu: 0, net: 0, score: 1, ppid: 2),
        ProcessDemand(pid: 4, name: "plugin", cpu: 20, gpu: 0, net: 0, score: 1, ppid: 2),
    ])
    #expect(tree.map(\.name) == ["launchd"])
    #expect(tree[0].cpu == 100)
    #expect(tree[0].children.map(\.name) == ["chrome"])
    let chrome = tree[0].children[0]
    #expect(chrome.cpu == 100)
    #expect(chrome.ownCPU == 10)
    #expect(chrome.children.map(\.name) == ["helper"])
    #expect(chrome.children[0].cpu == 70)
    #expect(chrome.children[0].ownCPU == 70)
}

@Test func processTreeKeepsTheSiblingThatCrossesTheCutoff() {
    let tree = ProcessRanker.tree([
        ProcessDemand(pid: 1, name: "parent", cpu: 0, gpu: 0, net: 0, score: 0),
        ProcessDemand(pid: 2, name: "a", cpu: 50, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 3, name: "b", cpu: 30, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 4, name: "c", cpu: 20, gpu: 0, net: 0, score: 1, ppid: 1),
    ])
    #expect(tree[0].children.map(\.name) == ["a", "b"])
    #expect(abs(tree[0].children[0].share - 0.5) < 1e-9)
    #expect(abs(tree[0].children[1].share - 0.3) < 1e-9)
}

@Test func processCycleIsShownOnceAndStillAddsBothLoads() {
    let tree = ProcessRanker.tree([
        ProcessDemand(pid: 2, name: "b", cpu: 30, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 1, name: "a", cpu: 10, gpu: 0, net: 0, score: 1, ppid: 2),
    ])
    #expect(tree.map(\.name) == ["a"])
    #expect(tree[0].cpu == 40)
    #expect(tree[0].children.map(\.name) == ["b"])
    #expect(tree[0].children[0].children.isEmpty)
}

@Test func missingParentStaysARoot() {
    let tree = ProcessRanker.tree([
        ProcessDemand(pid: 9, name: "orphan", cpu: 15, gpu: 0, net: 0, score: 1, ppid: 99),
    ])
    #expect(tree.map(\.name) == ["orphan"])
    #expect(tree[0].ppid == 99)
}

@Test func problemTreeIncludesTheChildThatCrossesTheCutoff() {
    let tree = DirectoryRanker.problems([
        DirectoryObservation(directory: "/a", bytes: 40),
        DirectoryObservation(directory: "/b", bytes: 30),
        DirectoryObservation(directory: "/c", bytes: 20),
        DirectoryObservation(directory: "/d", bytes: 10),
    ], cutoff: 0.6)
    #expect(tree.children.map(\.path) == ["/a", "/b"])
    #expect(abs(tree.children[0].share - 0.4) < 1e-9)
    #expect(abs(tree.children[1].share - 0.3) < 1e-9)
}

@Test func wideForestCollapsesToTheParentDirectory() {
    let observations = (0..<10).map { index in
        DirectoryObservation(directory: "/Users/marcelo/Library/Caches/app/bucket\(index)", bytes: 100)
    }
    let hits = DirectoryRanker.rank(observations)
    #expect(hits.count == 1)
    #expect(hits[0].path == "/Users/marcelo/Library/Caches/app")
    #expect(hits[0].bytes == 1000)
    #expect(!hits[0].scattered)
}

@Test func dominantChildIsDrilledAndSmallSiblingsStayAsAResidual() {
    var observations = [
        DirectoryObservation(directory: "/Users/marcelo/proj/hot", bytes: 800),
    ]
    observations += (0..<10).map { index in
        DirectoryObservation(directory: "/Users/marcelo/proj/dust\(index)", bytes: 20)
    }
    let hits = DirectoryRanker.rank(observations)
    #expect(hits.contains { $0.path == "/Users/marcelo/proj/hot" && $0.bytes == 800 })
    #expect(hits.contains { $0.path == "/Users/marcelo/proj" && $0.scattered && $0.bytes == 200 })
    #expect(!hits.contains { $0.path == "/Users" || $0.path == "/" })
}

@Test func aSingleHotLeafIsShownInsteadOfItsGenericParents() {
    let hits = DirectoryRanker.rank([
        DirectoryObservation(directory: "/Users/marcelo/code/huge/build", bytes: 500),
    ])
    #expect(hits.map(\.path) == ["/Users/marcelo/code/huge/build"])
}

@Test func aFileThatIsMostOfADirectoryIsNamed() {
    let hits = DirectoryRanker.rank([
        DirectoryObservation(
            directory: "/Users/marcelo/proj",
            bytes: 100,
            hottestFile: "big.dat",
            hottestFileBytes: 80
        ),
    ])
    #expect(hits.count == 1)
    #expect(hits[0].path == "/Users/marcelo/proj")
    #expect(hits[0].hottestFile == "big.dat")
}

@Test func pathsOnTheDataVolumeAndPrivatePrefixesCollapse() {
    let data = PathCanon.directory(ofFilePath: "/System/Volumes/Data/Users/marcelo/My Files/a.dat")
    #expect(data?.directory == "/Users/marcelo/My Files")
    #expect(data?.file == "a.dat")
    let log = PathCanon.directory(ofFilePath: "/private/var/log/system.log")
    #expect(log?.directory == "/var/log")
    #expect(PathCanon.directory(ofFilePath: "/Volumes/External/a") == nil)
    #expect(PathCanon.directory(ofFilePath: "/dev/disk0s2") == nil)
}

@Test func fsUsageLineKeepsAPathThatContainsSpaces() {
    let line = "14:56:52.386 RdData[A] D=0x1 B=0x1000 /Users/marcelo/My Files/a.dat 0.000234 W TextEdit.1"
    let parsed = FsUsageLine.parse(line)
    #expect(parsed?.bytes == 0x1000)
    #expect(parsed?.path == "/Users/marcelo/My Files/a.dat")
    #expect(FsUsageLine.parse("no bytes here") == nil)
}

@Test func nettopRowSplitsThePidFromTheTruncatedName() {
    let row = parseNettop("CoreDeviceServi.3393,383657,20581,")
    #expect(row?.pid == 3393)
    #expect(row?.name == "CoreDeviceServi")
    #expect(row?.rx == 383657)
    #expect(row?.tx == 20581)
    #expect(parseNettop(",bytes_in,bytes_out,") == nil)
}

@Test func storeKeepsRecentSamplesAndDropsRowsPastRetention() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("loadmon-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Store(path: root.appendingPathComponent("metrics.sqlite").path)
    let now = Date().timeIntervalSince1970
    try store.record(sample(ts: now - 10 * 24 * 60 * 60, cpu: 1), retaining: Store.retention)
    try store.record(sample(ts: now, cpu: 42), retaining: Store.retention)
    #expect(store.sampleCount() == 1)
    let latest = store.latest()
    #expect(latest?.tick.cpu == 42)
    #expect(latest?.tick.processes.first?.name == "worker")
    #expect(latest?.tick.directories.first?.path == "/Users/marcelo/proj")
    #expect(store.rootWriterIsLive(at: now) == false)
    try store.record(sample(ts: now, cpu: 7, root: true), retaining: Store.retention)
    #expect(store.rootWriterIsLive(at: now))
    try store.record(sample(ts: now - 4, cpu: 0), retaining: Store.retention)
    try store.record(sample(ts: now - 3, cpu: 0), retaining: Store.retention)
    try store.record(sample(ts: now - 2, cpu: 0), retaining: Store.retention)
    try store.record(sample(ts: now - 1, cpu: 0), retaining: Store.retention)
    try store.record(sample(ts: now, cpu: 100, root: true), retaining: Store.retention)
    let mean = store.average(from: now - 5, to: now)
    #expect(abs((mean?.cpu ?? -1) - 20) < 1e-6)
}

@Test func launchdCountsAsAliveEvenThoughThisUserCannotSignalIt() {
    #expect(ProcessPresence.isAlive(1))
    #expect(ProcessPresence.isAlive(getpid()))
    #expect(!ProcessPresence.isAlive(0))
    var pid: pid_t = 2_000_000
    var foundDead = false
    while pid > 100_000 {
        errno = 0
        if kill(pid, 0) != 0, errno == ESRCH {
            #expect(!ProcessPresence.isAlive(pid))
            foundDead = true
            break
        }
        pid -= 997
    }
    #expect(foundDead)
}

@Test func rootHelperTracksALiveExecutable() throws {
    let binary = "/bin/sleep"
    let already = RootHelper.isRunning(binary: binary)
    let proc = Process()
    proc.executableURL = URL(fileURLWithPath: binary)
    proc.arguments = ["30"]
    try proc.run()
    #expect(RootHelper.isRunning(binary: binary))
    #expect(ProcessPresence.isAlive(proc.processIdentifier))
    proc.terminate()
    proc.waitUntilExit()
    #expect(!ProcessPresence.isAlive(proc.processIdentifier))
    if !already {
        #expect(!RootHelper.isRunning(binary: binary))
    }
}

private func covers(_ ages: [Double], from start: Int, through end: Int, by step: Int) -> Bool {
    stride(from: start, through: end, by: step).allSatisfy { ages.contains(Double($0)) }
}

private func sample(ts: Double, cpu: Double, root: Bool = false) -> Tick {
    Tick(
        ts: ts,
        cpu: cpu,
        gpu: 2,
        net: 3,
        disk: 4,
        netBytesPerSec: 1000,
        diskBytesPerSec: 2000,
        linkMbps: 2401,
        interfaceName: "en0",
        diskDevice: "disk0s2",
        root: root,
        processes: [ProcessDemand(pid: 9, name: "worker", cpu: cpu, gpu: 0, net: 0, score: 10)],
        directories: [DirectoryDemand(path: "/Users/marcelo/proj", bytesPerSec: 50, share: 100, scattered: false, hottestFile: nil)]
    )
}
