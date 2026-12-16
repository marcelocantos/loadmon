// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import CryptoKit
import Foundation
import LoadmonKit
import Security

enum RouterProblem: String, Error {
    case refused = "Router sign-in refused. Check the password and sign in again."
    case unreachable = "Router unreachable"
    case unavailable = "Router service temporarily unavailable"
    case changed = "Router certificate changed. Verify the router before reconnecting."
    case invalid = "Unexpected response from the router"
    case credentials = "Router login unavailable. Check the Developer ID signature, unlocked login keychain and password pipe."
    case gateway = "Not on the home network"
    case waiting = "Router certificate not ready. Stay on the home network for ten minutes before signing in."
    case challenge = "Router requested an unsupported authentication method"
    case throttled = "Router sign-in paused after recent attempts"
    case storage = "Could not read or save local network history"
}

enum RouterCall: String {
    case login = "SOAPLogin"
    case devices = "GetAttachDevice2"
    case satellites = "GetAllSatellites"
    case base = "GetInfo"
    case lan = "LANInfo"

    var method: String { self == .lan ? "GetInfo" : rawValue }

    func request(url: URL, session: String, password: String, cookie: String?) -> URLRequest {
        let service = "urn:NETGEAR-ROUTER:service:" +
            (self == .login ? "DeviceConfig:1" : self == .lan ? "LANConfigSecurity:1" : "DeviceInfo:1")
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue(service + "#" + method, forHTTPHeaderField: "SOAPAction")
        request.setValue("multipart/form-data", forHTTPHeaderField: "Content-Type")
        var parameters = ""
        switch self {
        case .login:
            let escaped = password.replacingOccurrences(of: "&", with: "&amp;")
                .replacingOccurrences(of: "<", with: "&lt;").replacingOccurrences(of: ">", with: "&gt;")
            parameters = "<Username>admin</Username><Password>\(escaped)</Password>"
        case .devices, .satellites, .base, .lan:
            request.setValue(cookie, forHTTPHeaderField: "Cookie")
        }
        request.httpBody = Data("""
            <?xml version="1.0" encoding="utf-8"?>
            <s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/">
            <s:Header><SessionID>\(session)</SessionID></s:Header>
            <s:Body><m:\(method) xmlns:m="\(service)">\(parameters)</m:\(method)></s:Body>
            </s:Envelope>
            """.utf8)
        return request
    }
}

struct RouterResponse {
    var status: Int
    var cookie: String?
    var body: Data

    func payload(_ call: RouterCall) throws -> XMLNode {
        guard body.count <= Self.maxBytes else { throw RouterProblem.invalid }
        guard status != 401 && status != 403 else { throw RouterProblem.refused }
        if (500...599).contains(status) { throw RouterProblem.unavailable }
        guard status == 200 else { throw RouterProblem.invalid }
        guard let xml = String(data: body, encoding: .utf8), !xml.contains("<!DOCTYPE"),
              let document = try? XMLDocument(xmlString: xml, options: [.nodeLoadExternalEntitiesNever]),
              let envelope = document.rootElement(), envelope.localName == "Envelope",
              let payload = envelope.child("Body"),
              let code = Int(payload.value("ResponseCode")) ?? Int(envelope.value("ResponseCode"))
        else { throw RouterProblem.invalid }
        if code == 503 { throw RouterProblem.unavailable }
        if code == 401 || code == 403 || (call == .login && code != 0) { throw RouterProblem.refused }
        guard code == 0 else { throw RouterProblem.invalid }
        return payload
    }

    func parse(_ call: RouterCall) throws -> [Attachment] {
        let payload = try payload(call)
        if call == .login { return [] }
        guard let list = payload.child("GetAttachDevice2Response")?.child("NewAttachDevice") else {
            throw RouterProblem.invalid
        }
        var rows = [Attachment]()
        var seen = Set<String>()
        for node in list.children ?? [] {
            if node.kind == .comment { continue }
            if node.kind == .text && (node.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                continue
            }
            guard rows.count < Self.maxDevices, node.localName == "Device", let mac = Self.address(node.value("MAC")),
                  seen.insert(mac).inserted else { throw RouterProblem.invalid }
            rows.append(Attachment(mac: mac, name: node.value("Name"), ip: node.value("IP"),
                                   connection: node.value("ConnectionType"), unit: Self.address(node.value("ConnAPMAC")) ?? "",
                                   signal: Int(node.value("SignalStrength")), rate: node.value("Linkspeed"),
                                   access: node.value("AllowOrBlock"), model: node.value("DeviceModel"),
                                   kind: node.value("DeviceType"), ssid: node.value("SSID")))
        }
        return rows
    }

    static let maxBytes = 4 * 1024 * 1024
    static let maxDevices = 512

    static func address(_ text: String) -> String? {
        let parts = text.replacingOccurrences(of: "-", with: ":").split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 6, parts.allSatisfy({ $0.count == 2 && $0.allSatisfy { $0.isASCII && $0.isHexDigit } }),
              let first = UInt8(parts[0], radix: 16), first & 1 == 0,
              parts.contains(where: { $0 != "00" }) else { return nil }
        return parts.joined(separator: ":").uppercased()
    }
}

extension XMLNode {
    func child(_ name: String) -> XMLNode? {
        children?.first { $0.kind == .element && $0.localName == name }
    }

    func value(_ name: String) -> String {
        let limit = name == "Name" ? 128 : 64
        var value = ""
        var space = false
        let scalars = (child(name)?.stringValue ?? "").unicodeScalars
        var index = scalars.startIndex
        // Bound scalars, too: a single grapheme can contain arbitrarily many marks.
        while index < scalars.endIndex {
            let scalar = scalars[index]
            scalars.formIndex(after: &index)
            if scalar == "<", let end = scalars[index...].firstIndex(where: { $0 == "<" || $0 == ">" }),
               scalars[end] == ">" {
                index = scalars.index(after: end)
                continue
            }
            if scalar.properties.isWhitespace { space = !value.isEmpty; continue }
            if [.control, .format].contains(scalar.properties.generalCategory) { continue }
            if value.unicodeScalars.count + (space ? 2 : 1) > limit {
                if ["IP", "MAC", "ConnAPMAC", "ResponseCode"].contains(name) { return "" }
                break
            }
            if space { value.append(" "); space = false }
            value.unicodeScalars.append(scalar)
        }
        if name == "IP" {
            var v4 = in_addr()
            var v6 = in6_addr()
            if inet_pton(AF_INET, value, &v4) != 1 && inet_pton(AF_INET6, value, &v6) != 1 { return "" }
        }
        return ["unknown", "&lt;unknown&gt;", "n/a", "--"].contains(value.lowercased()) ? "" : value
    }
}

/// One owner (the poller) serialises calls. No shared URL loading state or redirects.
final class Orbi {
    typealias Send = (URLRequest) async throws -> RouterResponse
    private let url: URL
    private let credential: () throws -> String
    private let send: Send
    private let session = String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(20))
    private var cookie: String?
    private let attempts: LoginBudget

    static func endpoint(_ host: String) throws -> URL {
        var ip = in_addr()
        guard inet_pton(AF_INET, host, &ip) == 1 else { throw RouterProblem.gateway }
        let bytes = ip.s_addr.bigEndian
        guard bytes >> 24 == 10 || bytes >> 20 == 0xac1 || bytes >> 16 == 0xc0a8,
              let url = URL(string: "https://\(host)/soap/server_sa/") else { throw RouterProblem.gateway }
        return url
    }

    init(host: String, credential: @escaping () throws -> String, attempts: LoginBudget = LoginBudget(),
         send: @escaping Send) throws {
        url = try Self.endpoint(host)
        self.credential = credential
        self.attempts = attempts
        self.send = send
    }

    func login() async throws {
        try attempts.reserve()
        let request = try RouterCall.login.request(url: url, session: session, password: credential(), cookie: nil)
        let reply = try await send(request)
        _ = try reply.parse(.login)
        guard let header = reply.cookie else { throw RouterProblem.invalid }
        let cookies = HTTPCookie.cookies(withResponseHeaderFields: ["Set-Cookie": header], for: url)
        guard !cookies.isEmpty, cookies.allSatisfy({ !$0.value.isEmpty && $0.domain == url.host }) else {
            throw RouterProblem.invalid
        }
        cookie = cookies.map { "\($0.name)=\($0.value)" }.joined(separator: "; ")
        try attempts.success()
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

    // Optional topology reads use the established session only. A failure here
    // cannot trigger another login or discard a successful device reading.
    func meshDirectory() async -> MeshDirectory {
        var result = MeshDirectory()
        guard let cookie else { result.incomplete = true; return result }
        for call in [RouterCall.satellites, .base, .lan] {
            do {
                let request = call.request(url: url, session: session, password: "", cookie: cookie)
                let reply = try await send(request)
                try result.read(reply, call: call)
            } catch {
                result.incomplete = true
            }
        }
        result.resolveBase()
        return result
    }

    private func fetch() async throws -> [Attachment] {
        let reply = try await send(RouterCall.devices.request(url: url, session: session, password: "", cookie: cookie))
        return try reply.parse(.devices)
    }
}

/// A fresh, serial delegate for each request. Certificate observation has
/// no request body or cookies and cancels at the TLS challenge. Only a
/// pre-existing matching digest can allow an HTTP request to proceed.
final class RouterTLS: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let host: String
    private let expected: Data?
    private var observed: Data?
    private var failure: RouterProblem?
    private var body = Data()
    private var continuation: CheckedContinuation<RouterResponse, Error>?

    private init(host: String, expected: Data?) {
        self.host = host
        self.expected = expected
    }

    static func observe(_ host: String) async throws -> Data {
        let transport = RouterTLS(host: host, expected: nil)
        var request = URLRequest(url: try Orbi.endpoint(host))
        request.httpMethod = "HEAD"
        do { _ = try await transport.run(request) }
        catch {
            if let digest = transport.observed { return digest }
            throw error
        }
        throw RouterProblem.invalid
    }

    static func checkRoute(_ request: URLRequest, host: String, gateway: String) throws {
        guard gateway == host, request.url == (try Orbi.endpoint(host)) else { throw RouterProblem.gateway }
    }

    static func pinned(host: String, digest: Data) -> Orbi.Send {
        { request in
            try checkRoute(request, host: host, gateway: RouterSetup.gateway())
            guard !digest.isEmpty else { throw RouterProblem.credentials }
            return try await RouterTLS(host: host, expected: digest).run(request)
        }
    }

    static func verdict(method: String, expected: Data?, presented: Data?) -> RouterProblem? {
        guard method == NSURLAuthenticationMethodServerTrust else { return .challenge }
        guard let expected, !expected.isEmpty, expected == presented else { return .changed }
        return nil
    }

    private func handle(_ challenge: URLAuthenticationChallenge,
                        _ completion: (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        let space = challenge.protectionSpace
        if space.authenticationMethod == NSURLAuthenticationMethodServerTrust,
           space.host == host, space.protocol == "https", space.port == 443, let trust = space.serverTrust,
           let chain = SecTrustCopyCertificateChain(trust) as? [SecCertificate], let leaf = chain.first {
            observed = Data(SHA256.hash(data: SecCertificateCopyData(leaf) as Data))
            if Self.verdict(method: space.authenticationMethod, expected: expected, presented: observed) == nil {
                completion(.useCredential, URLCredential(trust: trust))
                return
            }
        }
        failure = Self.verdict(method: space.authenticationMethod, expected: expected, presented: nil)
        completion(.cancelAuthenticationChallenge, nil)
    }

    func urlSession(_ session: URLSession, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didReceive challenge: URLAuthenticationChallenge,
                    completionHandler: @escaping (URLSession.AuthChallengeDisposition, URLCredential?) -> Void) {
        handle(challenge, completionHandler)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard data.count <= RouterResponse.maxBytes - body.count else {
            failure = .invalid
            dataTask.cancel()
            return
        }
        body.append(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        defer { continuation = nil }
        if let failure { continuation?.resume(throwing: failure); return }
        guard error == nil, let http = task.response as? HTTPURLResponse else {
            continuation?.resume(throwing: RouterProblem.unreachable)
            return
        }
        continuation?.resume(returning: RouterResponse(status: http.statusCode,
            cookie: http.value(forHTTPHeaderField: "Set-Cookie"), body: body))
    }

    private func run(_ request: URLRequest) async throws -> RouterResponse {
        let config = URLSessionConfiguration.ephemeral
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.httpCookieStorage = nil
        config.connectionProxyDictionary = [:]
        config.timeoutIntervalForResource = 15
        let client = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { client.invalidateAndCancel() }
        return try await withCheckedThrowingContinuation { result in
            continuation = result
            client.dataTask(with: request).resume()
        }
    }
}
