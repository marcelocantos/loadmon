// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

/// The independent oracle knows the physical owners from generation. It has
/// no address clustering, intervals, compatibility or name parser.
@Test func networkGeneratedHouseholds() throws {
    var seed: UInt64 = 0x59c0ffee
    func draw(_ n: Int) -> Int {
        seed = seed &* 6364136223846793005 &+ 1
        return Int(seed >> 32) % n
    }
    for household in 0..<100 {
        var history = NetworkHistory()
        var expected = [Int: Set<String>]()
        var latest = Set<String>()
        let count = 3 + draw(10)
        for minute in 0..<20 {
            var rows = [LoadmonKit.Attachment]()
            for owner in 0..<count {
                // A renamed stable device, two same-name phones, then rotating phones.
                let stable = owner == 0
                if owner > 2 && draw(5) == 0 { continue }
                let address = String(format: "%02X:00:%02X:00:%02X:%02X",
                                     stable ? 0 : 2, household, owner + 1, owner <= 2 ? 1 : draw(12))
                let name = stable ? (minute < 10 ? "Old" : "New") :
                    (owner <= 2 ? "Shared" : "Member-\(owner)")
                rows.append(Attachment(mac: address, name: name, ip: "192.0.2.\(draw(200))",
                                       unit: "Unit \(draw(3))", model: "Handset"))
                expected[owner, default: []].insert(address)
            }
            latest = Set(rows.map(\.mac))
            history.observe(rows, at: Double(minute * 60))
        }
        let devices = history.view(choices: NetworkChoices(), now: 1200).devices
        #expect(Set(devices.map { Set($0.addresses.map(\.id)) }) == Set(expected.values))
        #expect(Set(devices.flatMap(\.addresses).filter { $0.since != nil }.map(\.id)) == latest)
        #expect(devices.first { $0.name == "New" }?.addresses.first?.since == 0)
    }
}

@Test func networkIdentityEvidenceAndCorrections() throws {
    var history = NetworkHistory()
    func phoneAt(_ mac: String) -> LoadmonKit.Attachment {
        LoadmonKit.Attachment(mac: mac, name: "Rowan’s phone", model: "One")
    }
    var addresses = [String]()
    for n in 1...15 {
        let phone = phoneAt(String(format: "06:00:00:00:00:%02X", n))
        addresses.append(phone.mac)
        history.observe([phone], at: Double(n * 60))
    }
    var choices = NetworkChoices()
    func view() -> [HomeDevice] { history.view(choices: choices, now: 960).devices }
    #expect(view().count == 1)
    #expect(view().first?.addresses.count == 15)
    #expect(view().first?.isNew == false)
    let phone = phoneAt(addresses[14])
    choices.separate(phone.mac, from: addresses)
    #expect(view().count == 2)
    choices.join(addresses)
    choices.rename(addresses, to: "Office")
    let other = phoneAt(addresses[0])
    history.observe([other, phone], at: 960)
    #expect(view().count == 1)
    #expect(view().first?.name == "Office")
    choices = NetworkChoices()
    #expect(view().count == 15) // no transitive bridge around an overlap
    #expect(view().first?.possible.count == 13) // exclude the other phone seen alongside it
    #expect(view().filter(\.online).count == 2)
    history.observe([], at: 1020)
    #expect(view().allSatisfy { !$0.online })
}

@Test func networkWeakEvidenceStaysSeparate() throws {
    for (name, a, b) in [("Galaxy S26", "One", "One"), ("iPhone", "", ""),
                          ("Rowan", "One", "Two"), ("", "", "")] {
        var history = NetworkHistory()
        history.observe([Attachment(mac: "0A:10:20:30:40:50", name: name, model: a)], at: 0)
        history.observe([Attachment(mac: "0E:10:20:30:40:50", name: name, model: b)], at: 60)
        let devices = history.view(choices: NetworkChoices(), now: 60).devices
        #expect(devices.count == 2)
        #expect(devices[0].isNew)
        #expect(devices[0].addresses[0].latest.isPrivate)
        #expect(devices[0].possible.isEmpty == (name.isEmpty || a != b))
    }
}

@Test func networkPollKeepsLastGoodSampleAndRestoresCorrections() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let monitor = NetworkMonitor(directory: directory.path)
    await monitor.poll { Issue.record("signed out should not open the vault"); return nil }
    #expect(monitor.snapshot(now: 0).problem == HomeNetwork.signedOut.problem)
    try Data("first".utf8).write(to: directory.appendingPathComponent(RouterSetup.marker))
    var calls = 0
    let reader = try Orbi(host: "10.0.0.1", password: "sample") { _ in
        calls += 1
        if calls > 2 { throw RouterProblem.unreachable }
        let payload = calls == 1 ? "" : """
            <GetAttachDevice2Response><NewAttachDevice><Device><MAC>02:00:00:00:00:01</MAC>
            <Name>Sample</Name></Device></NewAttachDevice></GetAttachDevice2Response>
            """
        return RouterResponse(status: 200, cookie: "test=abc", body: Data("""
            <Envelope><Body>\(payload)<ResponseCode>0</ResponseCode></Body></Envelope>
            """.utf8))
    }
    await monitor.poll { reader }
    let now = Date().timeIntervalSince1970
    let good = monitor.snapshot(now: now)
    #expect(good.problem == nil)
    #expect(monitor.snapshot(now: now + 180).problem != nil)
    var choices = NetworkChoices()
    choices.rename([try #require(good.devices.first?.id)], to: "Office")
    try choices.save(in: directory)
    await monitor.poll { reader }
    let stale = monitor.snapshot(now: now)
    #expect(stale.problem == RouterProblem.unreachable.rawValue)
    #expect(stale.sampled == good.sampled)
    let restored = NetworkMonitor(directory: directory.path).snapshot(now: now)
    #expect(restored.devices.first?.name == "Office")
    #expect(restored.sampled == good.sampled)
}

@Test func networkRefusalWaitsForReplacementAndKeepsCorrections() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appendingPathComponent(RouterSetup.marker)
    try Data([1]).write(to: marker)
    let monitor = NetworkMonitor(directory: directory.path)
    var attempts = 0
    let rejected = try Orbi(host: "10.0.0.1", password: "dummy") { _ in
        attempts += 1
        return RouterResponse(status: 401, cookie: nil, body: Data())
    }
    await monitor.poll { rejected }
    await monitor.poll { rejected }
    #expect(attempts == 1)
    #expect(monitor.snapshot(now: 0).problem == RouterProblem.refused.rawValue)
    try Data([2]).write(to: marker)
    await monitor.poll { rejected }
    #expect(attempts == 2)

    var history = NetworkHistory()
    let a = Attachment(mac: "02:00:00:00:00:01", name: "Galaxy")
    let b = Attachment(mac: "02:00:00:00:00:02", name: "Galaxy")
    history.observe([a, b], at: 0)
    var choices = NetworkChoices()
    choices.keepApart([a.mac], [b.mac])
    choices.rename([a.mac], to: "Desk")
    try choices.save(in: directory)
    let restored = try NetworkChoices.read(in: directory)
    let view = history.view(choices: restored, now: 0)
    #expect(view.devices.map(\.name) == ["Desk", "Galaxy"])
    #expect(view.devices.allSatisfy { $0.possible.isEmpty })
}
