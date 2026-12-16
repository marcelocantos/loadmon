// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

private func response(_ body: String, code: String = "000") -> RouterResponse {
    RouterResponse(status: 200, cookie: "sample=abc; Path=/; Secure", body: Data("""
        <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body>
        \(body)<ResponseCode>\(code)</ResponseCode></s:Body></s:Envelope>
        """.utf8))
}

private func list(_ devices: String) -> RouterResponse {
    response("""
        <m:GetAttachDevice2Response xmlns:m="urn:NETGEAR-ROUTER:service:DeviceInfo:1">
        <NewAttachDevice>\(devices)</NewAttachDevice></m:GetAttachDevice2Response>
        """)
}

@Test func routerOnlySignsInAndReadsAttachments() async throws {
    let login = response("<SOAPLoginResponse/>")
    let rows = list("""
        <Device><IP>192.0.2.20</IP><Name>A &amp; B</Name><MAC>02:00:00:00:00:ab</MAC>
        <SignalStrength>82</SignalStrength><ConnectionType>5GHz</ConnectionType>
        <Linkspeed>480</Linkspeed><AllowOrBlock>Allow</AllowOrBlock><DeviceType>5</DeviceType>
        <DeviceModel>Phone</DeviceModel><SSID>Sample</SSID><ConnAPMAC>00:00:00:00:00:11</ConnAPMAC></Device>
        """)
    var replies = [login, rows, response("", code: "401"), login, list("")]
    var actions = [String]()
    let client = try Orbi(host: "192.168.0.1", password: "x&<") { request in
        let action = try #require(request.value(forHTTPHeaderField: "SOAPAction"))
        actions.append(String(action.split(separator: "#").last!))
        let xml = String(decoding: try #require(request.httpBody), as: UTF8.self)
        #expect(request.url?.absoluteString == "https://192.168.0.1/soap/server_sa/")
        let cookie = request.value(forHTTPHeaderField: "Cookie")
        if action.hasSuffix("#SOAPLogin") {
            #expect(xml.contains("<Password>x&amp;&lt;</Password>"))
            #expect(cookie == nil)
        } else {
            #expect(!xml.contains("Password"))
            #expect(cookie == "sample=abc")
        }
        try #require(!replies.isEmpty)
        return replies.removeFirst()
    }
    let devices = try await client.devices()
    #expect(devices == [Attachment(mac: "02:00:00:00:00:AB", name: "A & B", ip: "192.0.2.20", connection: "5GHz",
                                   unit: "00:00:00:00:00:11", signal: 82, rate: "480", access: "Allow",
                                   model: "Phone", kind: "5", ssid: "Sample")])
    #expect(try await client.devices().isEmpty)
    #expect(actions == ["SOAPLogin", "GetAttachDevice2", "GetAttachDevice2", "SOAPLogin", "GetAttachDevice2"])
}

@Test func routerInvalidDataCannotLookLikeAnEmptyHouse() async throws {
    for reply in [list("<Device><MAC>bad</MAC></Device>"), list("broken"), response(""),
                  list("<Other/>"), response("<Fault/>", code: "501")] {
        #expect(throws: RouterProblem.invalid) { try reply.parse(.devices) }
    }
    let client = try Orbi(host: "10.0.0.1", password: "sample") { _ in response("", code: "401") }
    await #expect(throws: RouterProblem.refused) { try await client.devices() }
    #expect(throws: RouterProblem.gateway) { try Orbi(host: "example.org", password: "") { _ in list("") } }
}

private final class StandIn: RouterVault {
    var value: RouterAccount?
    func load() throws -> RouterAccount? { value }
    func save(_ account: RouterAccount) throws { value = account }
}

@Test func routerFirstTrustAndReplacement() async throws {
    var pin = RouterPin(host: "example")
    #expect((!pin.accept(host: "wrong", certificate: Data([1]))) == true)
    #expect((pin.accept(host: "example", certificate: Data([1]))) == true)
    #expect((!pin.accept(host: "example", certificate: Data([2]))) == true)
    #expect((pin.accept(host: "example", certificate: Data([1]))) == true)
    let vault = StandIn()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let secret = try RouterSetup.password(Data(" sample \r\n".utf8))
    #expect(secret == " sample ")
    #expect(throws: RouterProblem.credentials) { try RouterSetup.password(Data("a\nb\n".utf8)) }
    try await RouterSetup.register(password: secret, gateway: "example", directory: directory, vault: vault) {
        _, _, _ in Data([1])
    }
    await #expect(throws: RouterProblem.changed) {
        try await RouterSetup.register(password: "other", gateway: "example", directory: directory, vault: vault) {
            _, _, _ in Data([2])
        }
    }
    #expect(vault.value?.password == secret)
    let marker = try String(contentsOf: directory.appendingPathComponent(RouterSetup.marker), encoding: .utf8)
    #expect(UUID(uuidString: marker) != nil)
}
