// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import Security
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

func testEnrollment() throws -> Data {
    try JSONEncoder().encode(RouterEnrollment(host: "10.0.0.1", pin: Data([1])))
}

extension NetworkMonitor {
    func poll(open: () throws -> Orbi?) async {
        await poll(gateway: { "10.0.0.1" }, observe: { _ in Data([1]) }) { _ in try open() }
    }
}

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
    let client = try Orbi(host: "192.168.0.1", credential: { "x&<" }) { request in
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
    let client = try Orbi(host: "10.0.0.1", credential: { "sample" }) { _ in response("", code: "401") }
    await #expect(throws: RouterProblem.refused) { try await client.devices() }
    #expect(throws: RouterProblem.gateway) { try Orbi(host: "example.org", credential: { "" }) { _ in list("") } }
}

private final class StandIn: RouterVault {
    var value: RouterAccount?
    func load() throws -> RouterAccount? { value }
    func save(_ account: RouterAccount) throws { value = account }
}

@Test func routerFirstTrustAndReplacement() async throws {
    let method = NSURLAuthenticationMethodServerTrust
    let digest = Data([1])
    #expect(RouterTLS.verdict(method: method, expected: nil, presented: digest) == .changed)
    #expect(RouterTLS.verdict(method: method, expected: digest, presented: Data([2])) == .changed)
    #expect(RouterTLS.verdict(method: method, expected: digest, presented: digest) == nil)
    #expect(RouterTLS.verdict(method: NSURLAuthenticationMethodHTTPBasic, expected: digest, presented: nil) == .challenge)
    let vault = StandIn()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let secret = try RouterSetup.password(Data(" sample \r\n".utf8))
    #expect(secret == " sample ")
    #expect(throws: RouterProblem.credentials) { try RouterSetup.password(Data("a\nb\n".utf8)) }
    let host = "10.0.0.1"
    func attempt(_ now: Double, current: Data = Data([1]), gateway: String = "10.0.0.1") async throws {
        try await RouterSetup.register(password: secret, gateway: gateway, directory: directory, vault: vault,
                                       now: now, observe: { _ in current }) { expected, _, _ in
            #expect(expected == digest)
        }
    }
    for minute in 0...9 {
        try RouterWitness.record(host: host, digest: digest, at: Double(minute * 60), in: directory)
    }
    await #expect(throws: RouterProblem.waiting) { try await attempt(540) }
    try RouterWitness.record(host: host, digest: digest, at: 600, in: directory)
    await #expect(throws: RouterProblem.changed) { try await attempt(600, current: Data([2])) }
    await #expect(throws: RouterProblem.gateway) { try await attempt(600, gateway: "10.0.0.2") }
    #expect(vault.value == nil)
    try await attempt(600)
    #expect(vault.value?.password == secret)
    let marker = try Data(contentsOf: directory.appendingPathComponent(RouterSetup.marker))
    #expect(try JSONDecoder().decode(RouterEnrollment.self, from: marker).pin == digest)
    try RouterWitness.record(host: host, digest: Data([2]), at: 660, in: directory)
    await #expect(throws: RouterProblem.waiting) { try await attempt(660) }
    try RouterWitness.record(host: host, digest: digest, at: 1260, in: directory)
    await #expect(throws: RouterProblem.waiting) { try await attempt(1260) }
}

@Test func reviewH2MissingHistoryPreventsAuthentication() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    var sent = false
    await #expect(throws: (any Error).self) {
        try await RouterSetup.register(password: "sample", gateway: "10.0.0.1", directory: dir, vault: StandIn(),
                                       observe: { _ in Data([1]) }) {
            _, _, _ in sent = true
        }
    }
    #expect(!sent)
}

@Test func routerAwayAndHomeUsesSameEnrollment() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try testEnrollment().write(to: dir.appendingPathComponent(RouterSetup.marker))
    let monitor = NetworkMonitor(directory: dir.path)
    var observations = 0, sent = 0, opened = 0
    func visit(_ host: String, _ pin: UInt8) async {
        await monitor.poll(gateway: { host }, observe: { _ in
            observations += 1
            return Data([pin])
        }) { enrollment in
            opened += 1
            return try Orbi(host: enrollment.host, credential: { "fixture" }) { _ in
                sent += 1
                return list("")
            }
        }
    }
    await visit("10.0.0.2", 2)
    #expect(monitor.snapshot(now: 0).problem == "Not on the home network")
    #expect(observations == 0 && opened == 0)
    await visit("10.0.0.1", 1)
    #expect(sent == 2)
    await visit("10.0.0.2", 1)
    #expect(monitor.snapshot(now: 0).problem == RouterProblem.gateway.rawValue)
    #expect(sent == 2 && observations == 1)
    await visit("10.0.0.1", 2)
    #expect(monitor.snapshot(now: 0).problem == RouterProblem.changed.rawValue)
    #expect(sent == 2)
    await visit("10.0.0.1", 1)
    #expect(monitor.snapshot(now: Date().timeIntervalSince1970).problem == nil)
    #expect(opened == 1 && sent == 3)
    // Route changed between the observation and the actual request.
    let request = URLRequest(url: try Orbi.endpoint("10.0.0.1"))
    #expect(throws: RouterProblem.gateway) {
        try RouterTLS.checkRoute(request, host: "10.0.0.1", gateway: "10.0.0.2")
    }
}

@Test func routerPollRecoversAfterRestoringCertificateAndHistory() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("network-history.json")
    let enrollment = RouterEnrollment(host: "10.0.0.1", pin: Data([1]))
    try JSONEncoder().encode(enrollment).write(to: dir.appendingPathComponent(RouterSetup.marker))
    var changed = false
    let reader = try Orbi(host: enrollment.host, credential: { "fixture" }) { _ in
        if changed { throw RouterProblem.changed }
        return list("")
    }
    let monitor = NetworkMonitor(directory: dir.path)
    await monitor.poll { reader }
    changed = true
    await monitor.poll { reader }
    #expect(monitor.snapshot(now: 0).problem == RouterProblem.changed.rawValue)
    changed = false
    await monitor.poll { reader }
    #expect(monitor.snapshot(now: Date().timeIntervalSince1970).problem == nil)

    try Data("broken".utf8).write(to: file)
    let repaired = NetworkMonitor(directory: dir.path)
    await repaired.poll { Issue.record("must not overwrite damaged history"); return nil }
    #expect(repaired.snapshot(now: 0).problem == RouterProblem.storage.rawValue)
    #expect(try Data(contentsOf: file) == Data("broken".utf8))
    try JSONEncoder().encode(NetworkHistory()).write(to: file)
    await repaired.poll { reader }
    #expect(repaired.snapshot(now: Date().timeIntervalSince1970).problem == nil)
}

@Test func reviewH3BoundsAndLiteralText() throws {
    let literal = try list("<Device><MAC>02:00:00:00:00:01</MAC><Name>A &lt; B &lt;b&gt;C&lt;/b&gt;</Name></Device>")
        .parse(.devices)
    #expect(literal.first?.name == "A < B C")
    let long = String(repeating: "x", count: 180)
    let result = try list("""
        <Device><MAC>02:00:00:00:00:01</MAC><Name> A \n   B\u{202e} \(long)</Name>
        <DeviceModel>\(long)</DeviceModel><IP>nonsense</IP></Device>
        """).parse(.devices)
    let row = try #require(result.first)
    #expect(row.name == "A B " + String(long.prefix(124)))
    #expect(row.model.count == 64)
    #expect(row.ip.isEmpty)
    let rows = (1...513).map { String(format: "<Device><MAC>02:00:00:00:%02X:%02X</MAC></Device>", $0 / 256, $0 % 256) }
    #expect(throws: RouterProblem.invalid) { _ = try list(rows.joined()).parse(.devices) }
    #expect(try list("<!-- sample -->").parse(.devices).isEmpty)
}

@Test func reviewM6SecretLifetimeAndLimit() throws {
    #expect(throws: RouterProblem.credentials) { _ = try RouterSetup.password(Data(repeating: 65, count: 1025)) }
    let client = try Orbi(host: "10.0.0.1", credential: { "fixture" }) { _ in list("") }
    #expect(!Mirror(reflecting: client).children.contains { ($0.value as? String) == "fixture" })
}

@Test func reviewM8LoginFailuresAreLimited() async throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    try testEnrollment().write(to: dir.appendingPathComponent(RouterSetup.marker))
    var count = 0
    let client = try Orbi(host: "10.0.0.1", credential: { "sample" }) { _ in
        count += 1
        return RouterResponse(status: 500, cookie: nil, body: Data())
    }
    let monitor = NetworkMonitor(directory: dir.path)
    await monitor.poll { client }
    #expect(monitor.snapshot(now: 0).problem == RouterProblem.unavailable.rawValue)
    for _ in 1..<10 { await monitor.poll { client } }
    #expect(count == 1)
}

@Test func reviewM9RejectsBrowserRequestsBeforeRouting() throws {
    for path in ["/health", "/v1/network/devices", "/v1/pressure"] {
        for (key, value) in [("origin", "null"), ("sec-fetch-site", "cross-site")] {
            let request = HTTPRequest(method: "GET", target: path, headers: ["host": "localhost:8000", key: value])
            #expect(LoadmonServer.refusal(request, port: 8000)?.status == 403)
        }
    }
    let reply = APIReply(status: 200, contentType: "application/json", body: Data())
    let wire = String(decoding: LoadmonAPI.bytes(reply), as: UTF8.self)
    #expect(wire.contains("X-Content-Type-Options: nosniff"))
    #expect(wire.contains("charset=utf-8"))
}


@Test func reviewH1ProtectionAttributes() {
    let query = KeychainVault.search(login: "login")
    #expect(query[kSecMatchSearchList as String] as? [String] == ["login"])
    let item = KeychainVault.addition(login: "login", access: "creator", data: Data([1]))
    #expect(item[kSecUseKeychain as String] as? String == "login")
    #expect(item[kSecAttrAccess as String] as? String == "creator")
    #expect(item[kSecMatchSearchList as String] == nil)
    #expect(item[kSecAttrSynchronizable as String] as? Bool == false)
    #expect(item[kSecUseDataProtectionKeychain as String] as? Bool == false)
    #expect(query[kSecUseDataProtectionKeychain as String] as? Bool == false)
    #expect(query[kSecAttrSynchronizable as String] as? Bool == false)
    #expect(query[kSecAttrAccessGroup as String] == nil)
    #expect(query[kSecAttrAccessible as String] == nil)
    #expect(query[kSecAttrAccessControl as String] == nil)
}

@Test func reviewM8BudgetSurvivesRestarts() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    var allowed = [Int]()
    for minute in 0..<120 {
        let budget = LoginBudget(directory: dir, now: { Double(minute * 60) })
        do {
            try budget.reserve()
            allowed.append(minute)
        } catch RouterProblem.throttled { continue }
    }
    #expect(allowed == [0, 5, 20, 60])
}

@Test func reviewM6LoadsOnlyWhenSigningIn() async throws {
    var reads = 0
    var requests = 0
    let client = try Orbi(host: "10.0.0.1", credential: { reads += 1; return "fixture" }) { request in
        requests += 1
        if requests == 1 {
            var login = response("<SOAPLoginResponse/>")
            login.cookie = "one=a; Path=/, two=b; Path=/"
            return login
        }
        let cookie = try #require(request.value(forHTTPHeaderField: "Cookie"))
        #expect(cookie.contains("one=a") && cookie.contains("two=b"))
        return list("")
    }
    #expect(reads == 0)
    _ = try await client.devices()
    _ = try await client.devices()
    #expect(reads == 1)
}


@Test func reviewM9NativeClientStillWorks() async throws {
    let server = LoadmonServer(request: { _ in LoadmonAPI.text("native") })
    let port = try server.start(port: 0)
    defer { server.stop() }
    let endpoint = DaemonEndpoint(port: port)
    var request = try #require(endpoint.request("/health"))
    let (body, response) = try await DaemonClient.session.data(for: request)
    let http = try #require(response as? HTTPURLResponse)
    #expect(http.statusCode == 200)
    #expect(String(decoding: body, as: UTF8.self) == "native")
    #expect(http.value(forHTTPHeaderField: "X-Content-Type-Options") == "nosniff")
    request.setValue("null", forHTTPHeaderField: "Origin")
    let (_, refused) = try await DaemonClient.session.data(for: request)
    #expect((refused as? HTTPURLResponse)?.statusCode == 403)
}
