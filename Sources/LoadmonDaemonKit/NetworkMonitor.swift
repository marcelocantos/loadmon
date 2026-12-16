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
                await poll(open: RouterSetup.reader)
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
            var next = lock.withLock { history }
            next.observe(devices, at: Date().timeIntervalSince1970)
            do {
                try JSONEncoder().encode(next).write(to: file, options: .atomic)
            } catch { throw RouterProblem.storage }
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

    func snapshot(now: Double) -> HomeNetwork {
        let (history, problem) = lock.withLock { (self.history, self.problem) }
        do {
            return history.view(choices: try NetworkChoices.read(in: directory), now: now, problem: problem)
        } catch {
            return HomeNetwork(sampled: history.sampled, problem: "Cannot read saved device corrections")
        }
    }
}
