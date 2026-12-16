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

@Test func networkPresenceSurvivesRestartFromQuietCheckpoint() throws {
    let row = LoadmonKit.Attachment(mac: "02:00:00:00:00:01", name: "Desk")
    var history = NetworkHistory()
    var checkpoint = Data()
    func sample(_ rows: [LoadmonKit.Attachment], _ time: Double) throws {
        history = try history.applying(rows, at: time, choices: NetworkChoices()) { checkpoint = $0 }
    }
    try sample([row], 1000)
    for time in stride(from: 1060.0, through: 1600.0, by: HomeNetwork.interval) {
        try sample([row], time)
    }
    // No changes for ten minutes. Disk has the last change, not the last poll.
    history = try JSONDecoder().decode(NetworkHistory.self, from: checkpoint)
    #expect(history.sampled == 1000)
    try sample([row], 1660)
    #expect(history.records[row.mac]?.address.since == 1000)
    #expect(history.records[row.mac]?.address.observedArrival == false)
    #expect(history.records[row.mac]?.address.visits.count == 1)
    try sample([], 1720)
    #expect(history.records[row.mac]?.address.since == nil)
    try sample([row], 1780)
    history = try JSONDecoder().decode(NetworkHistory.self, from: checkpoint)
    try sample([row], 2440)
    #expect(history.records[row.mac]?.address.since == 1780)
    #expect(history.records[row.mac]?.address.observedArrival == true)
    #expect(history.records[row.mac]?.address.visits.count == 2)
    try sample([], 2500)
    try sample([row], 3100)
    #expect(history.records[row.mac]?.address.observedArrival == false)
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
    let first = try #require(view().first)
    let expanded = history.view(choices: choices, now: 960, detail: first.id)
    #expect(expanded.devices.first?.possible.count == 13) // exclude the other phone seen alongside it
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
    #expect(monitor.snapshot(now: 0).problem == HomeNetwork.signedOut.problem)
    await monitor.poll { Issue.record("signed out should not open the vault"); return nil }
    #expect(monitor.snapshot(now: 0).problem == HomeNetwork.signedOut.problem)
    try testEnrollment().write(to: directory.appendingPathComponent(RouterSetup.marker))
    func makeReader() throws -> Orbi {
        var calls = 0
        return try Orbi(host: "10.0.0.1", credential: { "sample" }) { _ in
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
    }
    let reader = try makeReader()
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
    let restarted = NetworkMonitor(directory: directory.path)
    let restored = restarted.snapshot(now: now)
    #expect(restored.problem == "Connecting to the router…")
    #expect(restored.devices.first?.name == "Office")
    #expect(restored.sampled == good.sampled)
    await restarted.poll { try makeReader() }
    let fresh = restarted.snapshot(now: Date().timeIntervalSince1970)
    #expect(fresh.problem == nil)
    #expect(fresh.devices.first?.addresses.first?.since == good.devices.first?.addresses.first?.since)
}

@Test func networkRefusalWaitsForReplacementAndKeepsCorrections() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appendingPathComponent(RouterSetup.marker)
    try testEnrollment().write(to: marker)
    let monitor = NetworkMonitor(directory: directory.path)
    var attempts = 0
    let rejected = try Orbi(host: "10.0.0.1", credential: { "dummy" }) { _ in
        attempts += 1
        return RouterResponse(status: 401, cookie: nil, body: Data())
    }
    await monitor.poll { rejected }
    await monitor.poll { rejected }
    await monitor.poll(gateway: { "10.0.0.2" }, observe: { _ in Data([1]) }) { _ in rejected }
    #expect(monitor.snapshot(now: 0).problem == RouterProblem.gateway.rawValue)
    await monitor.poll { rejected }
    #expect(attempts == 1)
    #expect(monitor.snapshot(now: 0).problem == RouterProblem.refused.rawValue)
    try testEnrollment().write(to: marker)
    await monitor.poll { try Orbi(host: "10.0.0.1", credential: { "new" }) { _ in
        attempts += 1
        return RouterResponse(status: 401, cookie: nil, body: Data())
    } }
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


private func handsets(_ name: String, count: Int = 3) -> [LoadmonKit.Attachment] {
    (1...count).map { Attachment(mac: String(format: "02:00:00:00:00:%02X", $0), name: name) }
}

@Test func reviewH5GenericNamesAndOwnerJoins() throws {
    for name in ["My iPhone", "Apple Watch", "TV", "Guest", "Z", "Samsung Galaxy S26",
                 "Chromecast", "Google Nest Hub", "Kindle", "Echo Dot", "Fire TV Stick", "Roku",
                 "HomePod", "AirPods", "Nintendo Switch", "PlayStation", "Xbox", "Surface Pro",
                 "MacBookPro", "iMac", "Chromebook", "Galaxy Tab", "OnePlus", "Sonos", "AppleTV"] {
        var history = NetworkHistory()
        for (i, row) in handsets(name).enumerated() { history.observe([row], at: Double(i)) }
        #expect(history.view(choices: NetworkChoices(), now: 5).devices.count == 3)
    }
    let rows = handsets("Drew S26")
    var history = NetworkHistory()
    for (i, row) in rows.enumerated() { history.observe([row], at: Double(i)) }
    var choices = NetworkChoices()
    let inferred = try #require(history.view(choices: choices, now: 5).devices.first)
    #expect(inferred.evidence.contains("New address"))
    choices.join(rows.prefix(2).map(\.mac))
    let split = history.view(choices: choices, now: 5).devices
    #expect(split.count == 2)
    #expect(split.first?.possible.isEmpty == false)
}

@Test func reviewM7CorrectionsAreIndependent() throws {
    let rows = handsets("Drew S26", count: 4)
    var history = NetworkHistory()
    var choices = NetworkChoices()
    var old = rows[0]
    old.name = "Different"
    history.observe([old], at: 0)
    for (i, row) in rows.enumerated() { history.observe([row], at: Double(i + 1)) }
    #expect(history.view(choices: choices, now: 6).devices.count == 1)
    choices.separate(rows[0].mac, from: rows.prefix(2).map(\.mac))
    let devices = history.view(choices: choices, now: 6).devices
    #expect(devices.count == 2)
    #expect(!devices.contains { $0.evidence == "Grouped by you" })
}

@Test func reviewH4YearOfHouseholdChanges() throws {
    var history = NetworkHistory()
    let household = handsets("Device", count: 20)
    for day in 0..<365 {
        var rows = household
        for i in rows.indices {
            rows[i].name = "Room \(i)"
            rows[i].unit = "Unit \(day % 2)"
        }
        history.observe(rows, at: Double(day * 86400))
    }
    let disk = try JSONEncoder().encode(history).count
    let wire = try JSONEncoder().encode(history.view(choices: NetworkChoices(), now: 364 * 86400)).count
    print("year: disk \(disk), list \(wire)")
    #expect(disk < 100_000)
    #expect(wire < 20_000)
    #expect(history.records.values.allSatisfy { $0.address.visits.count <= 4 })
}


@Test func reviewH4EveryMinuteForAYear() throws {
    var history = NetworkHistory()
    let choices = NetworkChoices()
    let household = handsets("Device", count: 20)
    var writes = 0
    var peak = 0
    var rows = household
    let minutesPerDay = 24 * 60
    let changeEvery = 6 * 60
    for minute in 0..<(365 * minutesPerDay) {
        if minute.isMultiple(of: changeEvery) {
            for i in rows.indices {
                rows[i].name = "Room \(i)"
                rows[i].unit = "Unit \(minute / changeEvery % 2)"
            }
        }
        history = try history.applying(rows, at: Double(minute * 60), choices: choices) { data in
            writes += 1
            peak = max(peak, data.count)
        }
    }
    let sampled = try #require(history.sampled)
    let list = history.view(choices: choices, now: sampled)
    let wire = try JSONEncoder().encode(list).count
    print("year: polls \(365 * minutesPerDay), writes \(writes), peak \(peak), list \(wire)")
    #expect(peak < 100_000)
    #expect(wire < 20_000)
    #expect(writes == 365 * minutesPerDay / changeEvery)
    #expect(list.devices.count == household.count)
    #expect(list.devices.allSatisfy { $0.addresses.first?.last == sampled })
    rows[0].signal = 42
    history = try history.applying(rows.reversed(), at: sampled + 60, choices: choices) { _ in
        Issue.record("Changing signal or order alone should not rewrite the inventory")
    }
    #expect(history.records[rows[0].mac]?.address.latest.signal == 42)
}

@Test func reviewH4ExpiryAndDetails() throws {
    var history = NetworkHistory()
    let rows = handsets("Drew S26", count: 4)
    let choices = NetworkChoices()
    for (i, row) in rows.enumerated() { history.observe([row], at: Double(i * 60)) }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appendingPathComponent("network-history.json")
    try NetworkFile.write(JSONEncoder().encode(history), to: file)
    let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? Int
    #expect(mode == 0o600)
    let monitor = NetworkMonitor(directory: directory.path)
    let summary = try #require(monitor.snapshot(now: 180).devices.first)
    #expect(summary.addressCount == 4)
    #expect(summary.addresses.count == 1)
    let detail = try #require(monitor.snapshot(now: 180, detail: summary.id).devices.first)
    #expect(detail.addresses.count == 4)
    #expect(detail.addresses.allSatisfy { $0.visits.count == 1 })
    var kept = choices
    kept.rename([rows[0].mac], to: "Office")
    kept.join([rows[1].mac, rows[2].mac])
    history.observe([], at: 240, choices: kept)
    history.observe([], at: 240 + NetworkHistory.retention, choices: kept)
    #expect(Set(history.records.keys) == Set(rows.prefix(3).map(\.mac)))
}
