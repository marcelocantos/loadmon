// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import CryptoKit
import Foundation
import LoadmonKit
import Security

enum RouterProblem: String, Error {
    case refused = "Router sign-in refused. Check the password and sign in again."
    case unreachable = "Router unreachable"
    case changed = "Router certificate changed. Verify the router before reconnecting."
    case invalid = "Unexpected response from the router"
    case credentials = "Router login unavailable. Check the signed installation and unlocked keychain."
    case gateway = "No private IPv4 router on this connection"
    case storage = "Could not read or save local network history"
}

enum RouterCall: String {
    case login = "SOAPLogin"
    case devices = "GetAttachDevice2"

    func request(url: URL, session: String, password: String, cookie: String?) -> URLRequest {
        let service = "urn:NETGEAR-ROUTER:service:" + (self == .login ? "DeviceConfig:1" : "DeviceInfo:1")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(service + "#" + rawValue, forHTTPHeaderField: "SOAPAction")
        request.setValue("multipart/form-data", forHTTPHeaderField: "Content-Type")
        var parameters = ""
        switch self {
        case .login:
            let escaped = password.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            parameters = "<Username>admin</Username><Password>\(escaped)</Password>"
        case .devices:
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
            <s:Header><SessionID>\(session)</SessionID></s:Header>
            <s:Body><m:\(rawValue) xmlns:m="\(service)">\(parameters)</m:\(rawValue)></s:Body>
            </s:Envelope>
            """.utf8)
        return request
    }
}

struct RouterResponse {
    var status: Int
    var cookie: String?
    var body: Data

    func parse(_ call: RouterCall) throws -> [Attachment] {
        guard status != 401 && status != 403 else { throw RouterProblem.refused }
        guard status == 200 else { throw RouterProblem.unreachable }
        guard let xml = String(data: body, encoding: .utf8), !xml.contains("<!DOCTYPE"),
              let document = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]),
              let envelope = document.rootElement(), envelope.localName == "Envelope",
              let payload = envelope.child("Body"),
              let code = Int(payload.value("ResponseCode")) ?? Int(envelope.value("ResponseCode"))
        else { throw RouterProblem.invalid }
        if code == 503 { throw RouterProblem.unreachable }
        if code == 401 || code == 403 || (call == .login && code != 0) { throw RouterProblem.refused }
        guard code == 0 else { throw RouterProblem.invalid }
        if call == .login { return [] }
        guard let list = payload.child("GetAttachDevice2Response")?.child("NewAttachDevice") else {
            throw RouterProblem.invalid
        }
        var rows = [Attachment]()
        var seen = Set<String>()
        for node in list.children ?? [] {
            if node.kind == .text && (node.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            guard node.localName == "Device", let mac = Self.address(node.value("MAC")),
                  seen.insert(mac).inserted else { throw RouterProblem.invalid }
            rows.append(Attachment(mac: mac, name: node.value("Name"), ip: node.value("IP"),
                                   connection: node.value("ConnectionType"), unit: Self.address(node.value("ConnAPMAC")) ?? "",
                                   signal: Int(node.value("SignalStrength")), rate: node.value("Linkspeed"),
                                   access: node.value("AllowOrBlock"), model: node.value("DeviceModel"),
                                   kind: node.value("DeviceType"), ssid: node.value("SSID")))
        }
        return rows
    }

    static func address(_ text: String) -> String? {
        let parts = text.replacingOccurrences(of: "-", with: ":").split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy(\.isHexDigit) }),
              let first = UInt8(parts[0], radix: 16), first & 1 == 0,
              parts.contains(where: { $0 != "00" }) else { return nil }
        return parts.joined(separator: ":").uppercased()
    }
}

private extension XMLNode {
    func child(_ name: String) -> XMLNode? {
        children?.first { $0.kind == .element && $0.localName == name }
    }

    func value(_ name: String) -> String {
        let value = child(name)?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return ["unknown", "<unknown>", "&lt;unknown&gt;", "n/a", "--"].contains(value.lowercased()) ? "" : value
    }
}

/// One owner (the poller) serialises calls. No shared URL loading state or redirects.
final class Orbi {
    typealias Send = (URLRequest) async throws -> RouterResponse
    private let url: URL
    private let password: String
    private let send: Send
    private let session = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))
    private var cookie: String?

    init(host: String, password: String, send: @escaping Send) throws {
        var ip = in_addr()
        guard inet_pton(AF_INET, host, &ip) == 1 else { throw RouterProblem.gateway }
        let bytes = ip.s_addr.bigEndian
        guard bytes >> 24 == 10 || bytes >> 20 == 0xac1 || bytes >> 16 == 0xc0a8,
              let url = URL(string: "https://\(host)/soap/server_sa/") else { throw RouterProblem.gateway }
        self.url = url
        self.password = password
        self.send = send
    }

    func login() async throws {
        let reply = try await send(RouterCall.login.request(url: url, session: session, password: password, cookie: nil))
        _ = try reply.parse(.login)
        guard let header = reply.cookie, let field = header.components(separatedBy: ";").first,
              let pair = field.firstIndex(of: "="), pair != field.startIndex, field.index(after: pair) < field.endIndex,
              field.utf8.allSatisfy({ (33...126).contains($0) }) else { throw RouterProblem.invalid }
        cookie = field
    }

    func devices() async throws -> [Attachment] {
        let renewing = cookie != nil
        if !renewing { try await login() }
        do {
            return try await fetch()
        } catch RouterProblem.refused where renewing {
            cookie = nil
            try await login()
            return try await fetch()
        }
    }

    private func fetch() async throws -> [Attachment] {
        let reply = try await send(RouterCall.devices.request(url: url, session: session, password: "", cookie: cookie))
        return try reply.parse(.devices)
    }
}

struct RouterPin {
    let host: String
    var digest: Data?

    mutating func accept(host: String, certificate: Data) -> Bool {
        guard host == self.host, !certificate.isEmpty else { return false }
        let value = Data(SHA256.hash(data: certificate))
        if let digest { return value == digest }
        digest = value
        return true
    }
}

final class RouterTLS: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let lock = NSLock()
    private var pin: RouterPin
    private var rejected = false
    var digest: Data? { lock.withLock { pin.digest } }

    init(host: String, digest: Data?) { pin = RouterPin(host: host, digest: digest) }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        guard space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
              space.protocol == "https", space.port == 443, let trust = space.serverTrust,
              let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first,
              lock.withLock({ pin.accept(host: space.host, certificate: SecCertificateCopyData(leaf) as Data) }) else {
            lock.withLock { rejected = true }
            completionHandler(.cancelAuthenticationChallenge, nil)
            return
        }
        completionHandler(.useCredential, URLCredential(trust: trust))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func send(_ request: URLRequest) async throws -> RouterResponse {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 15
        let client = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { client.invalidateAndCancel() }
        do {
            let (bytes, response) = try await client.bytes(for: request)
            guard let http = response as? HTTPURLResponse else { throw RouterProblem.invalid }
            var data = Data()
            // A household inventory, never a file download.
            let maximum = 4 * 1024 * 1024
            for try await byte in bytes {
                guard data.count < maximum else { throw RouterProblem.invalid }
                data.append(byte)
            }
            return RouterResponse(status: http.statusCode, cookie: http.value(forHTTPHeaderField: "Set-Cookie"), body: data)
        } catch let problem as RouterProblem { throw problem }
        catch { throw lock.withLock { rejected } ? RouterProblem.changed : RouterProblem.unreachable }
    }
}
