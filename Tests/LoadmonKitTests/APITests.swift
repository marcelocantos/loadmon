// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

@Test func processKeyTextParsesBackToTheSameBytes() {
    let key = ProcessKey.make(pid: 42, startSeconds: 1_700_000_000, startMicroseconds: 25)
    let parsed = ProcessKey.parse(key.text)
    #expect(parsed == key)
    let compact = key.text.replacingOccurrences(of: "-", with: "")
    #expect(ProcessKey.parse(compact) == key)
    #expect(ProcessKey.parse("not-an-id") == nil)
    #expect(ProcessKey.parse(String(repeating: "zz", count: 16)) == nil)
}

@Test func writerLockIsExclusiveUntilReleased() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("loadmon-lock-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("writer.lock").path
    let first = WriterLock()
    let second = WriterLock()
    #expect(first.tryAcquire(path: path))
    #expect(!second.tryAcquire(path: path))
    #expect(first.isHeld)
    first.release()
    #expect(second.tryAcquire(path: path))
    second.release()
}

@Test func serverRefusesAPublicAddress() {
    let server = LoadmonServer { nil }
    var refused = false
    do {
        _ = try server.start(host: "0.0.0.0", port: 9)
    } catch ServeError.refusedHost {
        refused = true
    } catch {
        refused = false
    }
    #expect(refused)
}

@Test func healthLineQuotesTheLatestFiveSecondSample() throws {
    let store = try tempStore()
    let now = Date().timeIntervalSince1970
    try store.record(tick(ts: now, cpu: 42), retaining: Store.retention)
    let fresh = LoadmonAPI.reply(method: "GET", target: "/health", store: store, now: now)
    let text = String(decoding: fresh.body, as: UTF8.self)
    #expect(fresh.status == 200)
    #expect(text.hasPrefix("ok "))
    #expect(text.contains("cpu=42.0"))
    #expect(text.contains("gpu=2.0"))
    #expect(text.contains("disk=4.0"))
    #expect(text.contains("writer=user"))
    #expect(!text.contains("interval="))
    #expect(text.utf8.count < 512)

    let stale = LoadmonAPI.reply(method: "GET", target: "/health", store: store, now: now + 60)
    #expect(String(decoding: stale.body, as: UTF8.self).hasPrefix("stale "))

    let empty = LoadmonAPI.reply(method: "GET", target: "/health", store: nil, now: now)
    #expect(String(decoding: empty.body, as: UTF8.self) == "empty loadmon no database\n")
}

@Test func samplesStayOnTheFiveSecondGrid() throws {
    let store = try tempStore()
    let now = 1_800_000_000.0
    try store.record(tick(ts: now - 7200, cpu: 1), retaining: Store.retention)
    try store.record(tick(ts: now - 5, cpu: 10), retaining: Store.retention)
    try store.record(tick(ts: now, cpu: 90, name: "a\"b"), retaining: Store.retention)

    let page = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/samples?from=\(now - 30)&to=\(now)&limit=10",
        store: store,
        now: now
    )
    let object = try jsonObject(page.body)
    let samples = object["samples"] as? [[String: Any]]
    #expect(page.status == 200)
    #expect(samples?.count == 2)
    #expect(samples?[0]["cpu"] as? Double == 10)
    #expect(samples?[1]["cpu"] as? Double == 90)
    #expect(samples?[0]["disk"] as? Double == 4)
    #expect(object["truncated"] as? Bool == false)
    #expect(object["interval_seconds"] as? Double == 5)

    let catalog = try jsonObject(LoadmonAPI.reply(method: "GET", target: "/v1", store: store, now: now).body)
    let routes = catalog["routes"] as? [String]
    #expect(routes?.contains("/v1/samples") == true)
    #expect(routes?.contains(where: { $0.contains("bin") }) == false)

    let latest = try jsonObject(LoadmonAPI.reply(method: "GET", target: "/v1/latest", store: store, now: now).body)
    let processes = latest["processes"] as? [[String: Any]]
    #expect(processes?.first?["name"] as? String == "a\"b")

    let refused = LoadmonAPI.reply(method: "POST", target: "/v1/samples", store: store, now: now)
    #expect(refused.status == 405)
    let bad = LoadmonAPI.reply(method: "GET", target: "/v1/samples?from=later", store: store, now: now)
    #expect(bad.status == 400)
    let missing = LoadmonAPI.reply(method: "GET", target: "/v1/nope", store: store, now: now)
    #expect(missing.status == 404)
}

@Test func processSamplesAreTheStoredSlots() throws {
    let store = try tempStore()
    var archive = ProcessArchive()
    let key = ProcessKey.make(pid: 9, startSeconds: 10, startMicroseconds: 0)
    let when = 1_800_000_000.0
    let row = ProcessObservation(key: key.bytes, pid: 9, started: 10, name: "worker", cpu: 80, gpu: 10, net: 1)
    let flushed = archive.ingest([row], at: when, load: { _, _ in nil })
    var sample = tick(ts: when, cpu: 12, name: "worker", id: key.bytes)
    sample.directoryObservations = [
        DirectoryObservation(directory: "/vol/keep/big", bytes: 700),
        DirectoryObservation(directory: "/vol/keep/small", bytes: 200),
        DirectoryObservation(directory: "/vol/drop", bytes: 100),
    ]
    sample.directoryWindowSeconds = 30
    try store.record(sample, series: flushed, retaining: Store.retention)

    let one = LoadmonAPI.reply(method: "GET", target: "/v1/processes/\(key.text)", store: store, now: when)
    let record = try jsonObject(one.body)
    #expect(one.status == 200)
    #expect(record["present"] as? Bool == true)
    #expect(record["name"] as? String == "worker")
    #expect(record["cpu"] as? Double == 12)

    let series = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/processes/\(key.text)/samples?from=\(when - 60)&to=\(when + 5)",
        store: store,
        now: when
    )
    let page = try jsonObject(series.body)
    let samples = page["samples"] as? [[String: Any]]
    #expect(series.status == 200)
    #expect(samples?.contains { ($0["cpu"] as? Double) == 80 } == true)
    #expect(samples?.allSatisfy { $0["disk"] == nil } == true)

    let lives = try jsonObject(LoadmonAPI.reply(method: "GET", target: "/v1/lives?limit=10", store: store, now: when).body)
    let listed = lives["lives"] as? [[String: Any]]
    #expect(listed?.first?["id"] as? String == key.text)

    let growth = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/directories/growth?cutoff=0.6",
        store: store,
        now: when
    )
    let growing = try jsonObject(growth.body)
    #expect(growth.status == 200)
    #expect(growing["measure"] as? String == "directory_io_bytes")
    let growthTree = growing["tree"] as? [String: Any]
    let growthTop = growthTree?["children"] as? [[String: Any]]
    #expect(growthTop?.map { $0["path"] as? String } == ["/vol"])

    let unmeasured = try jsonObject(LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems", store: store, now: when).body)
    #expect(unmeasured["measure"] as? String == "directory_bytes")
    #expect(unmeasured["measured"] as? Bool == false)

    try store.replaceVolume(
        observations: [
            DirectoryObservation(directory: "/disk/big", bytes: 800),
            DirectoryObservation(directory: "/disk/small", bytes: 200),
        ],
        blocked: ["/disk/secret"],
        blockedCount: 1,
        measuredAt: when
    )
    let problems = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?cutoff=0.6", store: store, now: when)
    let problem = try jsonObject(problems.body)
    #expect(problems.status == 200)
    #expect(problem["measure"] as? String == "directory_bytes")
    #expect(problem["measured"] as? Bool == true)
    #expect(problem["partial"] as? Bool == true)
    #expect((problem["bytes"] as? NSNumber)?.uint64Value == 1000)
    let tree = problem["tree"] as? [String: Any]
    let top = tree?["children"] as? [[String: Any]]
    #expect(top?.map { $0["path"] as? String } == ["/disk"])
    let kept = top?.first?["children"] as? [[String: Any]]
    #expect(kept?.map { $0["path"] as? String } == ["/disk/big"])
    #expect((kept?.first?["bytes"] as? NSNumber)?.uint64Value == 800)
    #expect(routesContainTrees(store: store, now: when))

    let badCutoff = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?cutoff=2", store: store, now: when)
    #expect(badCutoff.status == 400)

    let unknown = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/processes/00000000-0000-0000-0000-000000000099",
        store: store,
        now: when
    )
    #expect(unknown.status == 404)
}

@Test func serverAnswersHealthOnLoopback() async throws {
    let store = try tempStore()
    let now = Date().timeIntervalSince1970
    try store.record(tick(ts: now, cpu: 7), retaining: Store.retention)
    let server = LoadmonServer { store }
    let port = try server.start(host: "127.0.0.1", port: 0)
    defer { server.stop() }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 2
    let session = URLSession(configuration: config)
    let url = URL(string: "http://127.0.0.1:\(port)/health")!
    let (data, response) = try await session.data(from: url)
    let http = response as? HTTPURLResponse
    #expect(http?.statusCode == 200)
    #expect(String(decoding: data, as: UTF8.self).contains("cpu=7.0"))
    let probe = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/v1/samples?from=\(now - 30)&to=\(now + 1)")!)
    let page = try jsonObject(probe.0)
    #expect((page["samples"] as? [[String: Any]])?.count == 1)
}

private func tempStore() throws -> Store {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("loadmon-api-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    return try Store(path: root.appendingPathComponent("metrics.sqlite").path)
}

private func tick(ts: Double, cpu: Double, name: String = "worker", id: Data = Data()) -> Tick {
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
        root: false,
        processes: [ProcessDemand(pid: 9, name: name, cpu: cpu, gpu: 0, net: 0, score: 10, id: id)],
        directories: [DirectoryDemand(path: "/Users/marcelo/proj", bytesPerSec: 50, share: 100, scattered: false, hottestFile: nil)]
    )
}

private func routesContainTrees(store: Store, now: Double) -> Bool {
    let catalog = (try? jsonObject(LoadmonAPI.reply(method: "GET", target: "/v1", store: store, now: now).body)) ?? [:]
    let routes = catalog["routes"] as? [String]
    return routes?.contains("/v1/directories/problems") == true
        && routes?.contains("/v1/directories/growth") == true
        && routes?.contains("/v1/processes/tree") == true
}

@Test func processTreeRouteRollsAChildIntoItsParent() throws {
    let store = try tempStore()
    let when = 1_800_000_000.0
    var sample = tick(ts: when, cpu: 1)
    sample.processes = [
        ProcessDemand(pid: 1, name: "launchd", cpu: 0, gpu: 0, net: 0, score: 0),
        ProcessDemand(pid: 2, name: "chrome", cpu: 10, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 3, name: "helper", cpu: 70, gpu: 0, net: 0, score: 1, ppid: 2),
        ProcessDemand(pid: 4, name: "plugin", cpu: 20, gpu: 0, net: 0, score: 1, ppid: 2),
    ]
    try store.record(sample, retaining: Store.retention)

    let listed = try jsonObject(LoadmonAPI.reply(method: "GET", target: "/v1/processes", store: store, now: when).body)
    let rows = listed["processes"] as? [[String: Any]]
    #expect(rows?.map { $0["name"] as? String } == ["launchd", "chrome", "helper"])
    #expect((rows?[1]["cpu"] as? NSNumber)?.doubleValue == 100)
    #expect((rows?[1]["own_cpu"] as? NSNumber)?.doubleValue == 10)
    #expect((rows?[1]["depth"] as? NSNumber)?.intValue == 1)

    let treeReply = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree", store: store, now: when)
    let tree = try jsonObject(treeReply.body)
    #expect(treeReply.status == 200)
    #expect(tree["measure"] as? String == "process_subtree")
    let top = tree["processes"] as? [[String: Any]]
    let chrome = (top?.first?["children"] as? [[String: Any]])?.first
    let helper = (chrome?["children"] as? [[String: Any]])?.first
    #expect(chrome?["name"] as? String == "chrome")
    #expect(helper?["name"] as? String == "helper")
    let badCutoff = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?cutoff=2", store: store, now: when)
    #expect(badCutoff.status == 400)

    let windowed = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?cutoff=1&depth=3&limit=1", store: store, now: when)
    let window = try jsonObject(windowed.body)
    #expect(windowed.status == 200)
    #expect((window["omitted"] as? NSNumber)?.intValue == 0)
    let root = (window["processes"] as? [[String: Any]])?.first
    let child = (root?["children"] as? [[String: Any]])?.first
    #expect(child?["name"] as? String == "chrome")
    #expect((child?["omitted"] as? NSNumber)?.intValue == 1)
    #expect((child?["children"] as? [[String: Any]])?.first?["name"] as? String == "helper")
    let badDepth = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?depth=9", store: store, now: when)
    #expect(badDepth.status == 400)

    let shallow = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/processes/tree?cutoff=1&depth=1",
        store: nil,
        tree: levelForest(),
        now: when
    )
    let shallowBody = try jsonObject(shallow.body)
    #expect(shallow.status == 200)
    let shallowRoots = shallowBody["processes"] as? [[String: Any]]
    #expect(shallowRoots?.map { ($0["pid"] as? NSNumber)?.intValue } == [1, 5])
    #expect((shallowRoots?.first?["children"] as? [[String: Any]])?.isEmpty == true)
    #expect((shallowRoots?.first?["omitted"] as? NSNumber)?.intValue == 3)

    let opened = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/processes/tree?cutoff=1&depth=1&pid=1",
        store: nil,
        tree: levelForest(),
        now: when
    )
    let openedBody = try jsonObject(opened.body)
    let openedRows = openedBody["processes"] as? [[String: Any]]
    #expect(openedRows?.map { ($0["pid"] as? NSNumber)?.intValue } == [2])
    #expect((openedBody["omitted"] as? NSNumber)?.intValue == 2)
    #expect((openedRows?.first?["children"] as? [[String: Any]])?.isEmpty == true)

    let hiddenRows = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/processes/tree?cutoff=1&pid=1&hidden=1",
        store: nil,
        tree: levelForest(),
        now: when
    )
    let hiddenBody = try jsonObject(hiddenRows.body)
    #expect((hiddenBody["processes"] as? [[String: Any]])?.map { ($0["pid"] as? NSNumber)?.intValue } == [3, 4])
    let badHidden = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/processes/tree?hidden=2",
        store: nil,
        tree: levelForest(),
        now: when
    )
    #expect(badHidden.status == 400)
}

private func levelNode(_ pid: Int32, _ score: Double, _ children: [ProcessNode] = []) -> ProcessNode {
    ProcessNode(
        pid: pid, ppid: 0, name: "p\(pid)", id: Data(),
        cpu: score, gpu: 0, net: 0, score: score,
        ownCPU: score, ownGPU: 0, ownNet: 0, share: 0, children: children
    )
}

private func levelForest() -> [ProcessNode] {
    [
        levelNode(1, 9, [levelNode(2, 8), levelNode(3, 0), levelNode(4, 0)]),
        levelNode(5, 6),
    ]
}

@Test func directoryLevelFetchesOneLevelAtATime() throws {
    func dir(_ path: String, _ bytes: UInt64, _ children: [OccupancyNode] = []) -> OccupancyNode {
        OccupancyNode(path: path, bytes: bytes, share: 0, bytesPerSec: 0, children: children)
    }
    let view = OccupancyView(
        scanning: false,
        measuredAt: 10,
        partial: false,
        blockedCount: 0,
        blocked: [],
        windowSeconds: 30,
        tree: dir("/", 1100, [
            dir("/vol", 900, [dir("/vol/tiny", 10), dir("/vol/big", 800)]),
            dir("/other", 200),
        ])
    )
    let top = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?depth=1", store: nil, disk: view, now: 10)
    let topBody = try jsonObject(top.body)
    let topTree = topBody["tree"] as? [String: Any]
    #expect(top.status == 200)
    #expect((topTree?["children"] as? [[String: Any]])?.isEmpty == true)
    #expect((topTree?["child_count"] as? NSNumber)?.intValue == 2)

    let opened = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/directories/problems?depth=2&path=/vol",
        store: nil,
        disk: view,
        now: 10
    )
    let openedTree = try jsonObject(opened.body)["tree"] as? [String: Any]
    let children = openedTree?["children"] as? [[String: Any]]
    #expect(children?.map { $0["path"] as? String } == ["/vol/big"])
    #expect((openedTree?["omitted"] as? NSNumber)?.intValue == 1)
    #expect((openedTree?["child_count"] as? NSNumber)?.intValue == 2)
    #expect((children?.first?["children"] as? [[String: Any]])?.isEmpty == true)
    #expect((children?.first?["child_count"] as? NSNumber)?.intValue == 0)

    let hidden = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/directories/problems?path=/vol&hidden=1",
        store: nil,
        disk: view,
        now: 10
    )
    let hiddenTree = try jsonObject(hidden.body)["tree"] as? [String: Any]
    #expect((hiddenTree?["children"] as? [[String: Any]])?.map { $0["path"] as? String } == ["/vol/tiny"])

    let missing = LoadmonAPI.reply(
        method: "GET",
        target: "/v1/directories/problems?path=/missing",
        store: nil,
        disk: view,
        now: 10
    )
    #expect(try jsonObject(missing.body)["tree"] is NSNull)

    let store = try tempStore()
    let when = 1_800_000_000.0
    try store.replaceVolume(
        observations: [
            DirectoryObservation(directory: "/disk/big", bytes: 800),
            DirectoryObservation(directory: "/disk/small", bytes: 200),
        ],
        blocked: [],
        blockedCount: 0,
        measuredAt: when
    )
    let stored = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?cutoff=0.6&depth=1", store: store, now: when)
    let storedTree = try jsonObject(stored.body)["tree"] as? [String: Any]
    #expect((storedTree?["children"] as? [[String: Any]])?.isEmpty == true)
    #expect((storedTree?["child_count"] as? NSNumber)?.intValue == 1)
}

private func jsonObject(_ data: Data) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: data)
    return object as? [String: Any] ?? [:]
}
