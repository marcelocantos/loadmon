// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Hints to Sentinel that something changed (section 11 of docs/design.md, Sentinel 🎯T17.5).
/// A hint carries only a kind and an id; Sentinel reads `/v1/overview` for the facts.
/// Fire and forget: no retry and no queue beyond a small backlog. A missing `sen`, a Sentinel
/// that is not running, or a timeout drops the hint; Sentinel catches up from the overview.
public struct SentinelHint: Equatable, Sendable {
    public enum Kind: String, Sendable {
        case incidentOpened = "incident.opened"
        /// A reopen within `cooldown_seconds`. Sent only when `hints.distinct_reopen` is set;
        /// otherwise a reopen stays `incident.opened`, so a config with no new keys is unchanged.
        case incidentReopened = "incident.reopened"
        case incidentChanged = "incident.changed"
        case incidentClosed = "incident.closed"
        case diskLevel = "disk.level"
    }

    public var kind: Kind
    public var id: String
    /// Why a `disk.level` hint is what it is (🎯T94). Not part of the argv.
    public var basis: String?
    /// Facts a consumer opted into (🎯T93). Nil leaves the argv and stdin as they are today.
    public var detailJSON: String?
    public var detailDelivery: HintDetailMode?

    public init(kind: Kind, id: String, basis: String? = nil, detailJSON: String? = nil,
                detailDelivery: HintDetailMode? = nil) {
        self.kind = kind
        self.id = id
        self.basis = basis
        self.detailJSON = detailJSON
        self.detailDelivery = detailDelivery
    }

    /// The `sen event` argv. `--detail` is added only when the consumer opted into the flag.
    func argv(senPath: String) -> [String] {
        var argv = [senPath, "event", "--source", "loadmon", "--kind", kind.rawValue, "--id", id]
        if detailDelivery == .flag, let detailJSON { argv += ["--detail", detailJSON] }
        return argv
    }

    /// The hints for one incident step: an incident that opened or reopened, changed severity,
    /// or resolved. A refresh of the evidence alone is not a hint; it happens every fold.
    /// `distinctReopen` is `hints.distinct_reopen`. Off, a reopen is `incident.opened`, the
    /// argv a consumer sees today.
    public static func hints(for events: [IncidentEvent], distinctReopen: Bool = false) -> [SentinelHint] {
        var out: [SentinelHint] = []
        var seen = Set<String>()
        for event in events {
            let kind: Kind
            switch event.kind {
            case .opened: kind = .incidentOpened
            case .reopened: kind = distinctReopen ? .incidentReopened : .incidentOpened
            case .severity: kind = .incidentChanged
            case .resolve: kind = .incidentClosed
            }
            let hint = SentinelHint(kind: kind, id: String(event.incidentID))
            // One hint per incident and kind per step.
            if seen.insert("\(hint.kind.rawValue) \(hint.id)").inserted { out.append(hint) }
        }
        return out
    }
}

public final class SentinelEvents: @unchecked Sendable {
    public static let timeoutSeconds = 2.0
    /// Hints waiting behind a slow `sen`; past this, new ones are dropped.
    public static let backlogLimit = 16

    private let home: String
    private let queue = DispatchQueue(label: "com.marcelocantos.loadmon.sentinel", qos: .utility)
    private let lock = NSLock()
    private var pending = 0
    private var sentCount = 0
    private var droppedCount = 0
    private var suppressedCount = 0

    public init(home: String) {
        self.home = home
    }

    public var counts: (sent: Int, dropped: Int, suppressed: Int) {
        lock.lock()
        defer { lock.unlock() }
        return (sentCount, droppedCount, suppressedCount)
    }

    /// A hint the lifecycle would have sent that `notify` withheld. It is counted, never dropped quietly.
    public func noteSuppressed(_ count: Int) {
        guard count > 0 else { return }
        lock.lock()
        suppressedCount += count
        lock.unlock()
    }

    /// `senPath` empty: the hints are counted as dropped and nothing runs.
    public func send(_ hints: [SentinelHint], senPath: String) {
        guard !hints.isEmpty else { return }
        // Root never runs another user's tool, and a missing `sen` costs no fork.
        guard !senPath.isEmpty, getuid() != 0, FileManager.default.isExecutableFile(atPath: senPath) else {
            note(dropped: hints.count)
            return
        }
        for hint in hints {
            lock.lock()
            guard pending < SentinelEvents.backlogLimit else {
                droppedCount += 1
                lock.unlock()
                continue
            }
            pending += 1
            lock.unlock()
            let argv = hint.argv(senPath: senPath)
            let stdin = hint.detailDelivery == .stdin ? hint.detailJSON : nil
            let home = self.home
            queue.async { [weak self] in
                let result = CommandRunner.run(argv, stdin: stdin, timeout: SentinelEvents.timeoutSeconds, home: home)
                guard let self else { return }
                self.lock.lock()
                self.pending -= 1
                if result.status == 0, !result.timedOut { self.sentCount += 1 } else { self.droppedCount += 1 }
                self.lock.unlock()
            }
        }
    }

    private func note(dropped: Int) {
        lock.lock()
        droppedCount += dropped
        lock.unlock()
    }
}
