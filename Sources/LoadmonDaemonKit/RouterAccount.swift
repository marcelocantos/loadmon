// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LocalAuthentication
import Security
import SystemConfiguration

struct RouterAccount: Codable {
    let host: String
    let password: String
    let pin: Data
}

protocol RouterVault {
    func load() throws -> RouterAccount?
    func save(_ account: RouterAccount) throws
}

private struct KeychainVault: RouterVault {
    /// Match scripts/sign.sh. A development binary must never become the item's creator.
    func query() throws -> [String: Any] {
        var code: SecCode?
        var requirement: SecRequirement?
        let signed = #"anchor apple generic and identifier "com.marcelocantos.loadmon-api" and certificate leaf[subject.OU] = "N29CRQ669R""#
        guard getuid() != 0, SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(signed as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        else { throw RouterProblem.credentials }
        let context = LAContext()
        context.interactionNotAllowed = true
        return [kSecClass as String: kSecClassGenericPassword,
                kSecAttrService as String: "com.marcelocantos.loadmon-api.router",
                kSecAttrAccount as String: "admin",
                kSecUseAuthenticationContext as String: context]
    }

    func load() throws -> RouterAccount? {
        var q = try query()
        q[kSecReturnData as String] = true
        var item: CFTypeRef?
        let status = SecItemCopyMatching(q as CFDictionary, &item)
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = item as? Data,
              let account = try? JSONDecoder().decode(RouterAccount.self, from: data),
              !account.pin.isEmpty else { throw RouterProblem.credentials }
        return account
    }

    func save(_ account: RouterAccount) throws {
        let q = try query()
        let data = try JSONEncoder().encode(account)
        let update = [kSecValueData as String: data]
        let result = SecItemUpdate(q as CFDictionary, update as CFDictionary)
        if result == errSecItemNotFound {
            var add = q
            add[kSecValueData as String] = data
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw RouterProblem.credentials }
        } else if result != errSecSuccess { throw RouterProblem.credentials }
    }
}

public enum RouterSetup {
    static let marker = "router-generation"

    static func password(_ input: Data) throws -> String {
        var bytes = input
        if bytes.last == 10 {
            bytes.removeLast()
            if bytes.last == 13 { bytes.removeLast() }
        }
        guard !bytes.isEmpty, let text = String(data: bytes, encoding: .utf8),
              !text.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
        else { throw RouterProblem.credentials }
        return text
    }

    static func register(password: String, gateway: String, directory: URL, vault: RouterVault,
                         authenticate: (RouterAccount?, String, String) async throws -> Data) async throws {
        let old = try vault.load()
        if let old, old.host != gateway { throw RouterProblem.changed }
        let pin = try await authenticate(old, gateway, password)
        guard !pin.isEmpty, old == nil || old?.pin == pin else { throw RouterProblem.changed }
        try vault.save(RouterAccount(host: gateway, password: password, pin: pin))
        // Only a change signal, never credentials, cookies or the identity of the network.
        try Data(UUID().uuidString.utf8).write(to: directory.appendingPathComponent(marker), options: .atomic)
    }

    public static func login() async -> Int32 {
        do {
            var info = stat()
            guard fstat(STDIN_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
                  let home = LoadmonPaths.homeDirectory() else { throw RouterProblem.credentials }
            let secret = try password(FileHandle.standardInput.readDataToEndOfFile())
            guard let ipv4 = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
                  let host = ipv4[kSCPropNetIPv4Router as String] as? String else { throw RouterProblem.gateway }
            let directory = URL(fileURLWithPath: LoadmonPaths.dataDirectory(home: home))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            try await register(password: secret, gateway: host, directory: directory, vault: KeychainVault()) { old, host, password in
                let tls = RouterTLS(host: host, digest: old?.pin)
                let client = try Orbi(host: host, password: password, send: tls.send)
                try await client.login()
                guard let pin = tls.digest else { throw RouterProblem.changed }
                return pin
            }
            print("Router login saved. Network will refresh within a minute.")
            return 0
        } catch {
            fputs((error as? RouterProblem ?? .storage).rawValue + "\n", stderr)
            return 1
        }
    }

    static func reader() throws -> Orbi? {
        guard let account = try KeychainVault().load() else { return nil }
        let tls = RouterTLS(host: account.host, digest: account.pin)
        return try Orbi(host: account.host, password: account.password, send: tls.send)
    }
}
