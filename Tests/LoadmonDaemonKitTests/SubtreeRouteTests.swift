// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

@Test func subtreeRouteFoldsASwarmAndKeepsItsOrder() throws {
    let fixture = try SamplerFixture(config: #"{"locations":{"enabled":false},"profiles":{"enabled":false}}"#)
    defer { fixture.close() }
    let parent = fixture.pid
    let childCount = 40
    let childNs: UInt64 = 30_000_000
    for index in 1...childCount {
        fixture.kernel.spawn(Int32(100 + index), parent: parent, name: "sib")
    }
    let bulk: Int32 = 7
    fixture.kernel.spawn(bulk, parent: 1, name: "bulk")
    // The first tick is a baseline and counts no CPU. Burn, then tick again.
    fixture.tick(0)
    for index in 1...childCount {
        fixture.kernel.burn(Int32(100 + index), childNs)
    }
    fixture.kernel.burn(bulk, 8_800_000_000)
    fixture.tick(5)

    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    let now = fixture.start + 5
    for (target, error) in [
        ("/v1/subtrees?window=3601", "bad window"),
        ("/v1/subtrees?window=60&metric=gpu", "bad metric"),
        ("/v1/subtrees?window=60&threshold=0", "bad threshold"),
        ("/v1/subtrees?window=60&limit=0", "bad limit"),
        ("/v1/subtrees?window=60&workload=nope", "bad workload key"),
    ] {
        let refused = api.reply(method: "GET", target: target, now: now)
        let body = try #require(JSONSerialization.jsonObject(with: refused.body) as? [String: Any])
        #expect(refused.status == 400)
        #expect(body["error"] as? String == error)
    }

    let allowed = api.reply(method: "GET", target: "/v1/subtrees?window=3600&metric=cpu", now: now)
    #expect(allowed.status == 200)

    func load(_ target: String) throws -> [String: Any] {
        let reply = api.reply(method: "GET", target: target, now: now)
        #expect(reply.status == 200)
        return try #require(JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
    }
    let first = try load("/v1/subtrees?window=60&metric=cpu")
    let second = try load("/v1/subtrees?window=60&metric=cpu")
    #expect(first["metric"] as? String == "cpu")
    #expect(first["unit"] as? String == "cpu_seconds")
    #expect(first["total_is"] as? String == "exact")
    #expect(first["threshold"] as? Double == HeavySubtrees.defaultThreshold)
    #expect(first["truncated"] as? Bool == false)
    let rows = try #require(first["rows"] as? [[String: Any]])
    let again = try #require(second["rows"] as? [[String: Any]])
    func identity(_ row: [String: Any]) -> String { (row["id"] as? String) ?? HeavySubtrees.otherName }
    #expect(rows.map(identity) == again.map(identity))

    func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }
    func whole(_ value: Any?) -> Int? { (value as? NSNumber)?.intValue }
    let summary = rows.map {
        "\($0["name"] ?? "?"):pid=\(whole($0["pid"]) ?? -1):folded=\(whole($0["folded"]) ?? -1):value=\(number($0["value"]) ?? -1)"
    }
    let swarm = try #require(rows.first { whole($0["folded"]) == childCount + 1 }, "rows \(summary.joined(separator: " | "))")
    #expect(whole(swarm["pid"]) == Int(parent))
    #expect(swarm["name"] as? String == "worker")
    let total = try #require(number(first["total"]))
    let value = try #require(number(swarm["value"]))
    #expect(abs(value / total - 0.12) < 1e-9)
    let accounted = rows.reduce(0.0) { $0 + (number($1["value"]) ?? 0) }
    #expect(abs(accounted - total) < 1e-6)

    let memory = try load("/v1/subtrees?window=60&metric=mem")
    #expect(memory["unit"] as? String == "bytes")
    #expect(memory["total_is"] as? String == "upper_bound")

    let catalog = try load("/v1")
    let routes = try #require(catalog["routes"] as? [String])
    #expect(routes.contains("/v1/subtrees?window=&metric=&workload=&threshold=&limit="))
}
