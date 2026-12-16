// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

private func meshReply(_ payload: String) -> RouterResponse {
    RouterResponse(status: 200, cookie: "fixture=example; Path=/", body: Data("""
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
        \(payload)<ResponseCode>0</ResponseCode></s:Body></s:Envelope>
        """.utf8))
}

@Test func meshMappingUsesEstablishedSessionAndFollowsMoves() async throws {
    let satellite = "00:11:22:33:44:55", base = "00:11:22:33:44:56"
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try testEnrollment().write(to: dir.appendingPathComponent(RouterSetup.marker))
    var actions = [String]()
    var moved = false
    let reader = try Orbi(host: "10.0.0.1", credential: { "fixture" }) { request in
        let action = try #require(request.value(forHTTPHeaderField: "SOAPAction"))
        let name = String(action.dropFirst("urn:NETGEAR-ROUTER:service:".count))
        actions.append(name)
        if name == "DeviceConfig:1#SOAPLogin" { return meshReply("<SOAPLoginResponse/>") }
        #expect(request.value(forHTTPHeaderField: "Cookie") == "fixture=example")
        let xml = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(!xml.contains("Password"))
        switch name {
        case "DeviceInfo:1#GetAttachDevice2":
            return meshReply("""
                <GetAttachDevice2Response><NewAttachDevice>
                <Device><Name>Pat</Name><MAC>02:00:00:00:00:01</MAC><DeviceModel>iPhone</DeviceModel>
                <ConnectionType>5GHz+6GHz</ConnectionType><ConnAPMAC>\(moved ? base : satellite)</ConnAPMAC></Device>
                <Device><Name>Office</Name><MAC>00:00:00:00:00:02</MAC>
                <ConnectionType>Wired</ConnectionType><ConnAPMAC>\(base)</ConnAPMAC></Device>
                </NewAttachDevice></GetAttachDevice2Response>
                """)
        case "DeviceInfo:1#GetAllSatellites":
            return meshReply("""
                <GetAllSatellitesResponse><CurrentSatellites>
                <Satellite><Name>Study</Name><MAC>00-11-22-33-44-55</MAC><ParentMac>\(base)</ParentMac></Satellite>
                </CurrentSatellites></GetAllSatellitesResponse>
                """)
        case "DeviceInfo:1#GetInfo":
            return meshReply("<GetInfoResponse><DeviceName>Main</DeviceName></GetInfoResponse>")
        case "LANConfigSecurity:1#GetInfo":
            #expect(xml.contains("<m:GetInfo "))
            return meshReply("<GetInfoResponse><NewLANMACAddress>\(base)</NewLANMACAddress></GetInfoResponse>")
        default: throw RouterProblem.invalid
        }
    }
    let monitor = NetworkMonitor(directory: dir.path)
    func tick() async {
        await monitor.poll(gateway: { "10.0.0.1" }, observe: { _ in Data([1]) },
                           mesh: { await $0.meshDirectory() }) { _ in reader }
    }
    await tick()
    let initial = monitor.snapshot(now: Date().timeIntervalSince1970)
    #expect(initial.problem == nil && initial.meshProblem == nil)
    #expect(initial.nodeName(satellite) == "Study")
    #expect(initial.nodeName(base) == "Main · Base")
    #expect(initial.groups(by: .node).map(\.devices.count) == [1, 1])
    #expect(initial.devices.first?.addresses.first?.latest.connectionLabel == "Wired")
    let phone = try #require(initial.devices.first { $0.profile?.flavour == .phone })
    #expect(phone.addresses.first?.latest.connectionLabel == "5 GHz + 6 GHz")
    moved = true
    await tick()
    #expect(actions == ["DeviceConfig:1#SOAPLogin", "DeviceInfo:1#GetAttachDevice2",
                        "DeviceInfo:1#GetAllSatellites", "DeviceInfo:1#GetInfo",
                        "LANConfigSecurity:1#GetInfo", "DeviceInfo:1#GetAttachDevice2"])
    var choices = NetworkChoices()
    choices.units[satellite] = "Office"
    try choices.save(in: dir)
    let restored = NetworkMonitor(directory: dir.path).snapshot(now: Date().timeIntervalSince1970, detail: phone.id)
    #expect(restored.groups(by: .node).map(\.devices.count) == [2])
    #expect(restored.nodeName(satellite) == "Office")
    let detail = try #require(restored.devices.first { $0.id == phone.id })
    #expect(detail.addresses.first?.visits.map(\.attachment.unit) == [satellite, base])
    #expect(detail.addresses.first?.latest.unit == base)
}

@Test func meshDirectoryFailureKeepsKnownNamesAndNewAttachments() async throws {
    let id = "00:11:22:33:44:55"
    var history = NetworkHistory()
    var complete = MeshDirectory()
    complete.names[id] = "Study"
    let row = LoadmonKit.Attachment(mac: "02:00:00:00:00:02", name: "Pat", unit: id)
    history = try history.applying([row], at: 1, choices: NetworkChoices(), directory: complete) { _ in }
    let client = try Orbi(host: "10.0.0.1", credential: { "fixture" }) { request in
        if request.value(forHTTPHeaderField: "SOAPAction")?.hasSuffix("#SOAPLogin") == true {
            return meshReply("<SOAPLoginResponse/>")
        }
        throw RouterProblem.unavailable
    }
    try await client.login()
    let failed = await client.meshDirectory()
    let second = LoadmonKit.Attachment(mac: "02:00:00:00:00:04", name: "Jo", unit: id)
    let next = try history.applying([row, second], at: 61, choices: NetworkChoices(), directory: failed) { _ in }
    let view = next.view(choices: NetworkChoices(), now: 61)
    #expect(view.problem == nil && view.meshProblem != nil)
    #expect(view.units[id] == "Study" && view.devices.count == 2)
}

@Test func meshFlavoursUseEvidenceWithoutGuessingPrivateVendors() {
    let cases: [(String, String, String, DeviceFlavour)] = [
        ("TaylorsLaptop", "", "24", .laptop), ("Office9Laptop12", "", "", .laptop),
        ("USBPrinter", "", "", .printer), ("BRW001122AABBCC", "", "", .printer),
        ("brn001122aabbcc", "", "", .printer), ("BRW123", "", "", .other),
        ("BRN001122AABBCZ", "", "", .other), ("Mac", "", "", .other),
        ("WiFi Kit", "", "", .iot), ("Solar-WiFi", "", "", .iot), ("GoodWe-123456", "", "", .iot),
        ("OfficeMacBookPro16", "", "", .laptop), ("PS5", "", "", .console),
        ("Study", "Mac mini", "24", .desktop), ("Laptop-01", "", "", .laptop),
        ("Sam", "Galaxy S26", "24", .phone), ("Ann", "iPad Pro", "", .tablet),
        ("Fitness", "Apple Watch", "", .wearable), ("Screen", "Chromecast", "", .media),
        ("Back room", "HomePod mini", "", .audio), ("", "Nintendo Switch", "", .console),
        ("Driveway", "", "Camera", .camera), ("Study LaserJet", "", "", .printer),
        ("", "Orbi RBE", "", .network), ("Files", "", "Server", .server),
        ("Solar Wi-Fi module", "", "", .iot), ("Tesla Powerwall", "", "", .iot),
        ("Tesla", "", "", .car), ("Random", "", "24", .other), ("Watchmaker", "", "24", .other)
    ]
    for (name, model, kind, expected) in cases {
        let row = LoadmonKit.Attachment(mac: "02:27:02:00:00:01", name: name, model: model, kind: kind)
        let profile = DeviceProfile(row)
        #expect(profile.flavour == expected, "\(name) \(model) \(kind)")
        #expect(profile.owner == nil)
        if expected == .other { #expect(profile.manufacturer == nil) }
    }
    let printer = LoadmonKit.Attachment(mac: "02:00:00:00:00:01", name: "BRN112233445566")
    #expect(DeviceProfile(printer).manufacturer == "Brother")
    var owner = DeviceEdits()
    owner.flavour = .other
    owner.manufacturer = "Custom"
    #expect(DeviceProfile(printer, owner: owner).flavour == .other)
    #expect(DeviceProfile(printer, owner: owner).manufacturer == "Custom")
    let module = DeviceProfile(.init(mac: "00:27:02:00:00:01", name: "Module"))
    #expect(module.manufacturer == "SolarEdge" && module.flavour == .iot)
    let mixed = DeviceProfile(.init(mac: "00:03:93:00:00:01", name: "Pat"))
    #expect(mixed.manufacturer == "Apple" && mixed.flavour == .other)
}

@Test func meshMetadataSurvivesRotationOverridesAndOldFiles() throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    var choices = try JSONDecoder().decode(NetworkChoices.self, from: Data("""
        {"groups":{},"separated":{},"labels":{},"units":{}}
        """.utf8))
    let first = LoadmonKit.Attachment(mac: "02:00:00:00:00:01", name: "Pat", unit: "a", model: "iPhone")
    let rotated = LoadmonKit.Attachment(mac: "06:00:00:00:00:02", name: "Pat", unit: "b", model: "iPhone")
    let other = LoadmonKit.Attachment(mac: "02:00:00:00:00:03", name: "Study", unit: "b", model: "Laptop")
    var history = NetworkHistory()
    history.observe([first, other], at: 1)
    var edits = DeviceEdits()
    edits.flavour = .laptop
    edits.manufacturer = "  Example  "
    edits.model = "Air"
    edits.notes = "Shared"
    let icon = UUID()
    edits.icon = icon
    choices.apply(edits, to: [first.mac])
    try choices.save(in: directory)
    choices = try NetworkChoices.read(in: directory)
    history.observe([rotated], at: 61, choices: choices)
    let view = history.view(choices: choices, now: 61)
    #expect(view.devices.first?.profile?.flavour == .laptop)
    #expect(view.devices.first?.profile?.manufacturer == "Example")
    #expect(view.devices.first?.profile?.owner?.notes == "Shared")
    let restarted = try JSONDecoder().decode(NetworkHistory.self, from: JSONEncoder().encode(history))
    let restored = restarted.view(choices: try NetworkChoices.read(in: directory), now: 62)
    #expect(restored.devices.first?.addresses.first?.id == rotated.mac)
    #expect(restored.devices.first?.profile?.owner?.icon == icon)
    #expect(restored.devices.last?.profile?.owner?.icon == nil)
    #expect(view.devices.first?.profile?.owner?.model == "Air")
    #expect(view.devices.first?.firstSeen == 1)
    for mode in NetworkGrouping.allCases {
        let groups = view.groups(by: mode)
        #expect(groups.count == 1)
        #expect(groups.first?.devices.map(\.online) == [true, false])
    }
    choices.apply(DeviceEdits(), to: [first.mac, rotated.mac])
    let reset = history.view(choices: choices, now: 61)
    #expect(reset.groups(by: .flavour).count == 2)
    #expect(reset.devices.first?.profile?.flavour == .phone)
}
