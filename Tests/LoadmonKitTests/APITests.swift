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

@Test func serverRefusesAPublicAddress() {
    let server = LoadmonServer { _, _ in LoadmonAPI.text("ok\n") }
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

@Test func serverAnswersOnLoopbackThroughItsHandler() async throws {
    let server = LoadmonServer { method, target in
        method == "GET" && target == "/health" ? LoadmonAPI.text("ok cpu=7.0\n") : LoadmonAPI.notFound()
    }
    let port = try server.start(host: "127.0.0.1", port: 0)
    defer { server.stop() }
    let config = URLSessionConfiguration.ephemeral
    config.timeoutIntervalForRequest = 2
    let session = URLSession(configuration: config)
    let (data, response) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
    #expect((response as? HTTPURLResponse)?.statusCode == 200)
    #expect(String(decoding: data, as: UTF8.self) == "ok cpu=7.0\n")
    let (_, missing) = try await session.data(from: URL(string: "http://127.0.0.1:\(port)/nope")!)
    #expect((missing as? HTTPURLResponse)?.statusCode == 404)
}

@Test func requestsAreRefusedUnlessTheyNameThisListenerAndPostsCarryTheirHeaders() {
    let port: UInt16 = 18746
    func request(_ method: String, _ headers: [String: String]) -> HTTPRequest {
        HTTPRequest(method: method, target: "/v1/incidents/1/ack", headers: headers)
    }
    let host = ["host": "127.0.0.1:18746"]
    #expect(LoadmonServer.refusal(request("GET", host), port: port) == nil)
    #expect(LoadmonServer.refusal(request("GET", ["host": "localhost:18746"]), port: port) == nil)
    #expect(LoadmonServer.refusal(request("GET", [:]), port: port)?.status == 403)
    #expect(LoadmonServer.refusal(request("GET", ["host": "evil.example:18746"]), port: port)?.status == 403)
    #expect(LoadmonServer.refusal(request("GET", ["host": "127.0.0.1:9"]), port: port)?.status == 403)
    let post = host.merging(["x-loadmon": "1", "content-type": "application/json; charset=utf-8"]) { $1 }
    #expect(LoadmonServer.refusal(request("POST", post), port: port) == nil)
    #expect(LoadmonServer.refusal(request("POST", post.merging(["origin": "http://127.0.0.1:18746"]) { $1 }), port: port)?.status == 403)
    #expect(LoadmonServer.refusal(request("POST", post.filter { $0.key != "x-loadmon" }), port: port)?.status == 403)
    #expect(LoadmonServer.refusal(request("POST", post.merging(["content-type": "text/plain"]) { $1 }), port: port)?.status == 415)
}

@Test func serverReadsAPostBodyAndRefusesAnOversizedOne() async throws {
    let server = LoadmonServer(request: { request in
        LoadmonAPI.text("\(request.method) \(String(decoding: request.body, as: UTF8.self))\n")
    })
    let port = try server.start(host: "127.0.0.1", port: 0)
    defer { server.stop() }
    let session = URLSession(configuration: .ephemeral)
    func post(_ body: Data, headers: [String: String]) async throws -> (Int, String) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/x")!)
        request.httpMethod = "POST"
        request.httpBody = body
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }
    let good = ["Content-Type": "application/json", "X-Loadmon": "1"]
    let body = Data(#"{"reason":"needed"}"#.utf8)
    let ok = try await post(body, headers: good)
    #expect(ok.0 == 200)
    #expect(ok.1 == #"POST {"reason":"needed"}"# + "\n")
    #expect(try await post(body, headers: ["Content-Type": "application/json"]).0 == 403)
    #expect(try await post(Data(repeating: 0x20, count: LoadmonServer.bodyLimit + 1), headers: good).0 == 413)
}

@Test func targetsAreParsedOrRefused() {
    #expect(LoadmonAPI.parseTarget("/v1/samples?from=1&to=2")?.query == ["from": "1", "to": "2"])
    #expect(LoadmonAPI.parseTarget("/v1//x") == nil)
    #expect(LoadmonAPI.parseTarget("/v1/x?a=1&a=2") == nil)
    #expect(LoadmonAPI.parseTarget("/v1/<script>") == nil)
    #expect(LoadmonAPI.reply(method: "POST", target: "/v1/processes/tree", now: 0).status == 405)
    #expect(LoadmonAPI.reply(method: "GET", target: "/v1/nope", now: 0).status == 404)
}

@Test func processTreeRouteRollsAChildIntoItsParent() throws {
    let when = 1_800_000_000.0
    let loads = [
        ProcessDemand(pid: 1, name: "launchd", cpu: 0, gpu: 0, net: 0, score: 0),
        ProcessDemand(pid: 2, name: "chrome", cpu: 10, gpu: 0, net: 0, score: 1, ppid: 1),
        ProcessDemand(pid: 3, name: "helper", cpu: 70, gpu: 0, net: 0, score: 1, ppid: 2),
        ProcessDemand(pid: 4, name: "plugin", cpu: 20, gpu: 0, net: 0, score: 1, ppid: 2),
    ]
    let running = RunningTree()
    running.update(loads)
    let forest = running.snapshot()

    let treeReply = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree", tree: forest, now: when)
    let tree = try jsonObject(treeReply.body)
    #expect(treeReply.status == 200)
    #expect(tree["measure"] as? String == "process_subtree")
    let top = tree["processes"] as? [[String: Any]]
    let chrome = (top?.first?["children"] as? [[String: Any]])?.first
    let helper = (chrome?["children"] as? [[String: Any]])?.first
    #expect(chrome?["name"] as? String == "chrome")
    #expect((chrome?["cpu"] as? NSNumber)?.doubleValue == 100)
    #expect(helper?["name"] as? String == "helper")
    #expect(LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?cutoff=2", tree: forest, now: when).status == 400)
    #expect(LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree", tree: nil, now: when).status == 503)

    let windowed = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?cutoff=1&depth=3&limit=1", tree: forest, now: when)
    let window = try jsonObject(windowed.body)
    #expect(windowed.status == 200)
    let root = (window["processes"] as? [[String: Any]])?.first
    let child = (root?["children"] as? [[String: Any]])?.first
    #expect(child?["name"] as? String == "chrome")
    #expect((child?["omitted"] as? NSNumber)?.intValue == 1)
    #expect((child?["children"] as? [[String: Any]])?.first?["name"] as? String == "helper")
    #expect(LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?depth=9", tree: forest, now: when).status == 400)

    let shallow = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?cutoff=1&depth=1", tree: levelForest(), now: when)
    let shallowBody = try jsonObject(shallow.body)
    let shallowRoots = shallowBody["processes"] as? [[String: Any]]
    #expect(shallowRoots?.map { ($0["pid"] as? NSNumber)?.intValue } == [1, 5])
    #expect((shallowRoots?.first?["children"] as? [[String: Any]])?.isEmpty == true)
    #expect((shallowRoots?.first?["omitted"] as? NSNumber)?.intValue == 3)

    let opened = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?cutoff=1&depth=1&pid=1", tree: levelForest(), now: when)
    let openedBody = try jsonObject(opened.body)
    let openedRows = openedBody["processes"] as? [[String: Any]]
    #expect(openedRows?.map { ($0["pid"] as? NSNumber)?.intValue } == [2])
    #expect((openedBody["omitted"] as? NSNumber)?.intValue == 2)

    let hiddenRows = LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?cutoff=1&pid=1&hidden=1", tree: levelForest(), now: when)
    let hiddenBody = try jsonObject(hiddenRows.body)
    #expect((hiddenBody["processes"] as? [[String: Any]])?.map { ($0["pid"] as? NSNumber)?.intValue } == [3, 4])
    #expect(LoadmonAPI.reply(method: "GET", target: "/v1/processes/tree?hidden=2", tree: levelForest(), now: when).status == 400)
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
    let top = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?depth=1", disk: view, now: 10)
    let topTree = try jsonObject(top.body)["tree"] as? [String: Any]
    #expect(top.status == 200)
    #expect((topTree?["children"] as? [[String: Any]])?.isEmpty == true)
    #expect((topTree?["child_count"] as? NSNumber)?.intValue == 2)

    let opened = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?depth=2&path=/vol", disk: view, now: 10)
    let openedTree = try jsonObject(opened.body)["tree"] as? [String: Any]
    let children = openedTree?["children"] as? [[String: Any]]
    #expect(children?.map { $0["path"] as? String } == ["/vol/big"])
    #expect((openedTree?["omitted"] as? NSNumber)?.intValue == 1)
    #expect((openedTree?["child_count"] as? NSNumber)?.intValue == 2)

    let hidden = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?path=/vol&hidden=1", disk: view, now: 10)
    let hiddenTree = try jsonObject(hidden.body)["tree"] as? [String: Any]
    #expect((hiddenTree?["children"] as? [[String: Any]])?.map { $0["path"] as? String } == ["/vol/tiny"])

    let missing = LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems?path=/missing", disk: view, now: 10)
    #expect(try jsonObject(missing.body)["tree"] is NSNull)

    // Before a census exists the shape holds and says so.
    let unmeasured = try jsonObject(LoadmonAPI.reply(method: "GET", target: "/v1/directories/problems", now: 10).body)
    #expect(unmeasured["measured"] as? Bool == false)
    #expect(unmeasured["tree"] is NSNull)
}

/// Sentinel reads this shape. Until phase 8 it is an empty window.
@Test func directoryGrowthIsAnEmptyWindowUntilTheDiskTreeRecordsIt() throws {
    let reply = LoadmonAPI.reply(method: "GET", target: "/v1/directories/growth", now: 10)
    let body = try jsonObject(reply.body)
    #expect(reply.status == 200)
    #expect(body["measure"] as? String == "directory_io_bytes")
    #expect((body["window_seconds"] as? NSNumber)?.doubleValue == 0)
    #expect((body["tree"] as? [String: Any])?["children"] as? [Any] != nil)
}

private func jsonObject(_ data: Data) throws -> [String: Any] {
    let object = try JSONSerialization.jsonObject(with: data)
    return object as? [String: Any] ?? [:]
}
