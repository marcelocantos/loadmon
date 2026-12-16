// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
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

struct KeychainVault: RouterVault {
    static var attributes: [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: "com.marcelocantos.loadmon-api.router",
         kSecAttrAccount as String: "admin",
         kSecUseDataProtectionKeychain as String: false,
         kSecAttrSynchronizable as String: false]
    }

    // Separate the request dictionaries from Security calls so tests can use stand-ins.
    static func search(login: Any) -> [String: Any] {
        var query = attributes
        query[kSecMatchSearchList as String] = [login]
        return query
    }

    static func addition(login: Any, access: Any, data: Data) -> [String: Any] {
        var item = attributes
        item[kSecUseKeychain as String] = login
        item[kSecAttrAccess as String] = access
        item[kSecValueData as String] = data
        return item
    }

    /// Match scripts/sign.sh. A development binary must never become the item's creator.
    private func loginKeychain() throws -> SecKeychain {
        var code: SecCode?
        var requirement: SecRequirement?
        // Require the Developer ID intermediate and Developer ID Application leaf.
        let signed = """
        anchor apple generic and identifier "com.marcelocantos.loadmon-api"
        and certificate 1[field.1.2.840.113635.100.6.2.6] exists
        and certificate leaf[field.1.2.840.113635.100.6.1.13] exists
        and certificate leaf[subject.OU] = "N29CRQ669R"
        """
        guard getuid() != 0, SecCodeCopySelf([], &code) == errSecSuccess, let code,
              SecRequirementCreateWithString(signed as CFString, [], &requirement) == errSecSuccess,
              let requirement, SecCodeCheckValidity(code, [], requirement) == errSecSuccess
        else { throw RouterProblem.credentials }
        var info: CFDictionary?
        var codeOnDisk: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &codeOnDisk) == errSecSuccess, let codeOnDisk,
              SecCodeCopySigningInformation(codeOnDisk, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let details = info as? [String: Any],
              let flags = details[kSecCodeInfoFlags as String] as? UInt32,
              flags & SecCodeSignatureFlags.runtime.rawValue != 0
        else { throw RouterProblem.credentials }

        // The legacy APIs explicitly select the file-based login keychain. Neither
        // mode of loadmon-api may prompt or fall back to another search-list entry.
        let path = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Keychains/login.keychain-db").path
        var login: SecKeychain?
        var status: SecKeychainStatus = 0
        guard SecKeychainSetUserInteractionAllowed(false) == errSecSuccess,
              SecKeychainOpen(path, &login) == errSecSuccess, let login,
              SecKeychainGetStatus(login, &status) == errSecSuccess,
              status & kSecUnlockStateStatus != 0 else { throw RouterProblem.credentials }
        return login
    }

    func load() throws -> RouterAccount? {
        var q = Self.search(login: try loginKeychain())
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
        let login = try loginKeychain()
        let data = try JSONEncoder().encode(account)
        let update = [kSecValueData as String: data]
        let result = SecItemUpdate(Self.search(login: login) as CFDictionary, update as CFDictionary)
        if result == errSecItemNotFound {
            // A nil trusted list grants prompt-free access only to the creator.
            // Updating the value above preserves that item's ACL across rebuilds.
            var access: SecAccess?
            guard SecAccessCreate("Loadmon router password" as CFString, nil, &access) == errSecSuccess,
                  let access else { throw RouterProblem.credentials }
            let add = Self.addition(login: login, access: access, data: data)
            guard SecItemAdd(add as CFDictionary, nil) == errSecSuccess else { throw RouterProblem.credentials }
        } else if result != errSecSuccess { throw RouterProblem.credentials }
    }
}

struct RouterWitness: Codable {
    static let period: Double = 10 * 60
    static let maximumGap: Double = 2 * HomeNetwork.interval
    static let minimumSamples = 6
    static let filename = "router-observations.json"
    let host: String
    let digest: Data
    let first: Double
    var last: Double
    var count: Int

    static func read(_ directory: URL) throws -> Self? {
        do {
            return try JSONDecoder().decode(Self.self, from: Data(contentsOf: directory.appendingPathComponent(filename)))
        } catch CocoaError.fileReadNoSuchFile { return nil }
    }

    static func record(host: String, digest: Data, at now: Double, in directory: URL) throws {
        var sample = Self(host: host, digest: digest, first: now, last: now, count: 1)
        if var previous = try read(directory), previous.host == host, previous.digest == digest,
           now >= previous.last, now - previous.last <= maximumGap {
            previous.last = now
            previous.count += 1
            sample = previous
        }
        try NetworkFile.write(JSONEncoder().encode(sample), to: directory.appendingPathComponent(filename))
    }

    func ready(at now: Double) -> Bool {
        count >= Self.minimumSamples && last - first >= Self.period && now >= last && now - last <= Self.maximumGap
    }
}

/// Reserve before making the request. A timeout, crash or malformed response
/// therefore has the same cooling-off period as a failed authentication.
final class LoginBudget {
    static let perHour = 3
    static let hour: Double = 3600
    private struct State: Codable {
        var times = [Double]()
        var failures = 0
        var next: Double = 0
    }
    private var state = State()
    private let directory: URL?
    private let now: () -> Double
    init(directory: URL? = nil, now: @escaping () -> Double = { Date().timeIntervalSince1970 }) {
        self.directory = directory
        self.now = now
    }

    private func change(_ apply: (inout State) throws -> Void) throws {
        guard let directory else { try apply(&state); return }
        let file = directory.appendingPathComponent("router-login-times.json")
        let fd = open(directory.path, O_RDONLY | O_CLOEXEC)
        guard fd >= 0 else { throw RouterProblem.storage }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw RouterProblem.storage }
        do {
            state = try JSONDecoder().decode(State.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile { state = State() }
        try apply(&state)
        try NetworkFile.write(JSONEncoder().encode(state), to: file)
    }

    func reserve() throws {
        let at = now()
        try change { state in
            state.times.removeAll { at - $0 >= Self.hour }
            guard state.times.count < Self.perHour, at >= state.next else { throw RouterProblem.throttled }
            state.times.append(at)
            let minutes = [5, 15, 30, 60]
            state.next = at + Double(minutes[min(state.failures, minutes.count - 1)] * 60)
            state.failures += 1
        }
    }

    func success() throws {
        try change { $0.failures = 0; $0.next = 0 }
    }
}

struct RouterEnrollment: Codable {
    let host: String
    let pin: Data
    var generation = UUID()
}

public enum RouterSetup {
    static let marker = "router-generation"
    static let maximumInput = 1024

    static func gateway() throws -> String {
        guard let ipv4 = SCDynamicStoreCopyValue(nil, "State:/Network/Global/IPv4" as CFString) as? [String: Any],
              let host = ipv4[kSCPropNetIPv4Router as String] as? String else { throw RouterProblem.gateway }
        _ = try Orbi.endpoint(host)
        return host
    }

    static func password(_ input: Data) throws -> String {
        guard input.count <= maximumInput else { throw RouterProblem.credentials }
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
                         now: Double = Date().timeIntervalSince1970,
                         observe: (String) async throws -> Data,
                         authenticate: (Data, String, String) async throws -> Void) async throws {
        _ = try Orbi.endpoint(gateway)
        guard let witness = try RouterWitness.read(directory), witness.ready(at: now) else { throw RouterProblem.waiting }
        guard witness.host == gateway else { throw RouterProblem.gateway }
        guard try await observe(gateway) == witness.digest else { throw RouterProblem.changed }
        if let old = try vault.load() {
            guard old.host == gateway else { throw RouterProblem.gateway }
            guard old.pin == witness.digest else { throw RouterProblem.changed }
        }
        try await authenticate(witness.digest, gateway, password)
        try vault.save(RouterAccount(host: gateway, password: password, pin: witness.digest))
        let enrollment = RouterEnrollment(host: gateway, pin: witness.digest)
        try NetworkFile.write(JSONEncoder().encode(enrollment), to: directory.appendingPathComponent(marker))
    }

    public static func login() async -> Int32 {
        do {
            var info = stat()
            guard fstat(STDIN_FILENO, &info) == 0, info.st_mode & S_IFMT == S_IFIFO,
                  let home = LoadmonPaths.homeDirectory() else { throw RouterProblem.credentials }
            var input = Data()
            while input.count <= maximumInput,
                  let chunk = try FileHandle.standardInput.read(upToCount: maximumInput + 1 - input.count),
                  !chunk.isEmpty { input.append(chunk) }
            let secret = try password(input)
            let host = try gateway()
            let directory = URL(fileURLWithPath: LoadmonPaths.dataDirectory(home: home))
            try await register(password: secret, gateway: host, directory: directory, vault: KeychainVault(),
                               observe: RouterTLS.observe) { digest, host, password in
                let fingerprint = digest.map { String(format: "%02X", $0) }.joined(separator: ":")
                print("Router \(host), SHA-256 \(fingerprint)")
                fflush(stdout)
                let client = try Orbi(host: host, credential: { password }, attempts: LoginBudget(directory: directory),
                                      send: RouterTLS.pinned(host: host, digest: digest))
                try await client.login()
            }
            print("Router login saved. Network will refresh within a minute.")
            return 0
        } catch {
            fputs((error as? RouterProblem ?? .storage).rawValue + "\n", stderr)
            return 1
        }
    }

    static func reader(directory: URL, enrollment: RouterEnrollment, vault: RouterVault = KeychainVault()) throws -> Orbi {
        try Orbi(host: enrollment.host, credential: {
            guard let account = try vault.load() else { throw RouterProblem.credentials }
            guard account.host == enrollment.host, account.pin == enrollment.pin else { throw RouterProblem.credentials }
            return account.password
        }, attempts: LoginBudget(directory: directory),
           send: RouterTLS.pinned(host: enrollment.host, digest: enrollment.pin))
    }
}
