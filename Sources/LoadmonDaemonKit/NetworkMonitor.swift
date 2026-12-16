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
    private var problem: String? = HomeNetwork.signedOut.problem
    private var file: URL { directory.appendingPathComponent("network-history.json") }

    public init(directory: String) {
        self.directory = URL(fileURLWithPath: directory)
        do {
            history = try JSONDecoder().decode(NetworkHistory.self, from: Data(contentsOf: file))
        } catch CocoaError.fileReadNoSuchFile {
            // First use.
        } catch {
            problem = RouterProblem.storage.rawValue
            canWrite = false
        }
    }

    private var canWrite = true
    private var generation: Data?
    private var reader: Orbi?
    private var refused = false

    public func start() {
        guard canWrite else { return }
        Task.detached(priority: .utility) { [self] in
            while !Task.isCancelled {
                let next = ContinuousClock.now + .seconds(HomeNetwork.interval)
                do {
                    let host = try RouterSetup.gateway()
                    let digest = try await RouterTLS.observe(host)
                    try RouterWitness.record(host: host, digest: digest, at: Date().timeIntervalSince1970, in: directory)
                    await poll {
                        let data = try Data(contentsOf: self.directory.appendingPathComponent(RouterSetup.marker))
                        let enrollment = try JSONDecoder().decode(RouterEnrollment.self, from: data)
                        guard enrollment.host == host && enrollment.pin == digest else { throw RouterProblem.changed }
                        return try RouterSetup.reader(directory: self.directory, enrollment: enrollment)
                    }
                } catch {
                    lock.withLock { problem = (error as? RouterProblem ?? .storage).rawValue }
                }
                do { try await Task.sleep(until: next, clock: .continuous) } catch { return }
            }
        }
    }

    func poll(open: () throws -> Orbi?) async {
        guard canWrite else { return }
        do {
            let marker = try Data(contentsOf: directory.appendingPathComponent(RouterSetup.marker))
            if generation != marker {
                reader = try open()
                generation = marker
                refused = false
            }
            guard !refused else { return }
            guard let reader else {
                lock.withLock { problem = HomeNetwork.signedOut.problem }
                return
            }
            let devices = try await reader.devices()
            let current = lock.withLock { history }
            let choices = try NetworkChoices.read(in: directory)
            let next = try current.applying(devices, at: Date().timeIntervalSince1970, choices: choices) {
                try NetworkFile.write($0, to: file)
            }
            lock.withLock {
                history = next
                problem = nil
            }
        } catch CocoaError.fileReadNoSuchFile {
            generation = nil
            reader = nil
            lock.withLock { problem = HomeNetwork.signedOut.problem }
        } catch {
            let failure = error as? RouterProblem ?? (error is URLError ? .unreachable : .storage)
            // A rejected password should never become a minute-by-minute login attempt.
            refused = failure == .refused || failure == .changed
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
