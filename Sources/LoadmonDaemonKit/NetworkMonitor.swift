// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// Poll independently of the sampler. Neither the HTTP server nor the sampler
/// waits on the router. A development daemon never accesses the keychain.
public final class NetworkMonitor {
    private let directory: URL
    private let lock = NSLock()
    private var history = NetworkHistory()
    private var problem: String? = HomeNetwork.connecting.problem
    private var file: URL { directory.appendingPathComponent("network-history.json") }

    public init(directory: String) {
        self.directory = URL(fileURLWithPath: directory)
        do {
            try restoreHistory()
            // Development monitors never poll. Only a missing enrollment
            // warrants sign-in instructions before the first reading.
            let marker = self.directory.appendingPathComponent(RouterSetup.marker)
            _ = try FileManager.default.attributesOfItem(atPath: marker.path)
        } catch CocoaError.fileReadNoSuchFile {
            problem = HomeNetwork.signedOut.problem
        } catch { problem = RouterProblem.storage.rawValue }
    }

    private var historyLoaded = false
    private var generation: Data?
    private var reader: Orbi?
    private var refused = false
    private var refreshMeshAt = Date.distantPast

    // A failed read must never be followed by overwriting a recoverable history.
    private func restoreHistory() throws {
        do {
            let saved = try JSONDecoder().decode(NetworkHistory.self, from: Data(contentsOf: file))
            lock.withLock { history = saved }
        } catch CocoaError.fileReadNoSuchFile {
            // First use.
        }
        historyLoaded = true
    }

    public func start() {
        Task.detached(priority: .utility) { [self] in
            while !Task.isCancelled {
                let next = ContinuousClock.now + .seconds(HomeNetwork.interval)
                await poll(gateway: RouterSetup.gateway, observe: RouterTLS.observe,
                           mesh: { await $0.meshDirectory() }) { enrollment in
                    try RouterSetup.reader(directory: directory, enrollment: enrollment)
                }
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            }
        }
    }

    func poll(gateway: () throws -> String, observe: (String) async throws -> Data,
              mesh: ((Orbi) async -> MeshDirectory)? = nil,
              open: (RouterEnrollment) throws -> Orbi?) async {
        do {
            if !historyLoaded { try restoreHistory() }
            let marker: Data?
            do { marker = try Data(contentsOf: directory.appendingPathComponent(RouterSetup.marker)) }
            catch CocoaError.fileReadNoSuchFile { marker = nil }
            if generation != marker {
                reader = nil
                generation = marker
                refreshMeshAt = .distantPast
                refused = false
            }
            let enrollment = try marker.map { try JSONDecoder().decode(RouterEnrollment.self, from: $0) }
            // Check the route before observing, even with a cached session.
            let host = try gateway()
            if let enrollment, enrollment.host != host { throw RouterProblem.gateway }
            let digest = try await observe(host)
            try RouterWitness.record(host: host, digest: digest, at: Date().timeIntervalSince1970, in: directory)
            guard let enrollment else {
                lock.withLock { problem = HomeNetwork.signedOut.problem }
                return
            }
            guard enrollment.pin == digest else { throw RouterProblem.changed }
            guard !refused else { throw RouterProblem.refused }
            if reader == nil { reader = try open(enrollment) }
            guard let reader else { throw RouterProblem.credentials }
            let devices = try await reader.devices()
            let directoryUpdate = Date() >= refreshMeshAt ? await mesh?(reader) : nil
            let current = lock.withLock { history }
            let choices = try NetworkChoices.read(in: directory)
            let next = try current.applying(devices, at: Date().timeIntervalSince1970, choices: choices,
                                            directory: directoryUpdate) {
                try NetworkFile.write($0, to: file)
            }
            if directoryUpdate != nil { refreshMeshAt = Date().addingTimeInterval(MeshDirectory.refreshInterval) }
            lock.withLock {
                history = next
                problem = nil
            }
        } catch {
            let failure = error as? RouterProblem ?? (error is URLError ? .unreachable : .storage)
            // A rejected password should never become a minute-by-minute login attempt.
            if failure == .refused { refused = true }
            lock.withLock { problem = failure.rawValue }
        }
    }

    func snapshot(now: Double, detail: String? = nil) -> HomeNetwork {
        let (history, problem) = lock.withLock { (self.history, self.problem) }
        do {
            var result = history.view(choices: try NetworkChoices.read(in: directory), now: now, problem: problem, detail: detail)
            for i in result.devices.indices where result.devices[i].id != detail {
                result.devices[i].addresses = Array(result.devices[i].addresses.prefix(1))
                if var address = result.devices[i].addresses.first {
                    address.latest.ssid = ""
                    address.latest.model = ""
                    address.latest.kind = ""
                    result.devices[i].addresses = [address]
                }
                result.devices[i].possible = Array(result.devices[i].possible.prefix(1))
            }
            return result
        } catch {
            return HomeNetwork(sampled: history.sampled, problem: "Cannot read saved device corrections")
        }
    }
}
