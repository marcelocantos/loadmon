// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Everything one tick reads from the kernel about processes, read before the ledger lock is
/// taken (🎯T31). The ledger then works from memory, so a reader of the API never waits behind
/// a kernel call.
public final class GatheredSource: ProcessSource {
    public let procs: [KernelProc]
    private let usages: [Int32: ProcUsage]
    private let factsByPid: [Int32: ProcFacts]
    private let cwds: [Int32: String]
    /// Answers what was not gathered. The plan covers every read `Ledger.tick` makes, so this
    /// is only a guard; `misses` counts its use.
    private let fallback: ProcessSource?
    public private(set) var misses = 0

    public init(procs: [KernelProc], usages: [Int32: ProcUsage] = [:], facts: [Int32: ProcFacts] = [:],
                cwds: [Int32: String] = [:], fallback: ProcessSource? = nil) {
        self.procs = procs
        self.usages = usages
        factsByPid = facts
        self.cwds = cwds
        self.fallback = fallback
    }

    /// Lists `source`, then reads usage for every process and the facts and working directories
    /// `plan` asks for.
    public static func gather(_ source: ProcessSource,
                              plan: ([KernelProc]) -> (facts: Set<Int32>, cwd: Set<Int32>)) -> GatheredSource? {
        guard let procs = source.list() else { return nil }
        let wanted = plan(procs)
        var usages: [Int32: ProcUsage] = [:]
        var facts: [Int32: ProcFacts] = [:]
        var cwds: [Int32: String] = [:]
        usages.reserveCapacity(procs.count)
        for proc in procs {
            if wanted.facts.contains(proc.pid) {
                facts[proc.pid] = source.facts(proc)
            } else if wanted.cwd.contains(proc.pid), let cwd = source.cwd(proc.pid) {
                cwds[proc.pid] = cwd
            }
        }
        // Usage after facts, as `Ledger.tick` reads them: a fresh process's first reading
        // should not predate its facts.
        for proc in procs {
            if let usage = source.usage(proc.pid) { usages[proc.pid] = usage }
        }
        return GatheredSource(procs: procs, usages: usages, facts: facts, cwds: cwds, fallback: source)
    }

    public func list() -> [KernelProc]? { procs }

    public func usage(_ pid: Int32) -> ProcUsage? { usages[pid] }

    public func facts(_ proc: KernelProc) -> ProcFacts {
        if let facts = factsByPid[proc.pid] { return facts }
        misses += 1
        return fallback?.facts(proc) ?? ProcFacts()
    }

    /// A cwd that was planned but unreadable stays nil, as the kernel's answer would be.
    public func cwd(_ pid: Int32) -> String? {
        if let cwd = cwds[pid] { return cwd }
        return nil
    }
}

/// How the process list has behaved: whether it is blocked now, and the blocks that ended.
public struct ProcessListHealth: Equatable, Sendable {
    /// When the listing still outstanding began, once it has run past the wait.
    public var blockedSince: Double?
    /// The latest block that ended: when it began and how long it lasted.
    public var lastBlockAt: Double?
    public var lastBlockSeconds: Double?
    public var longestBlockSeconds = 0.0
    /// Blocks that ended since the daemon started.
    public var blocks = 0

    public init() {}

    /// Seconds the current block has lasted at `now`, or nil.
    public func blockedSeconds(now: Double) -> Double? { blockedSince.map { max(0, now - $0) } }

    public func json(now: Double) -> [String: Any] {
        [
            "blocked": blockedSince != nil,
            "blocked_since": blockedSince.map { $0 as Any } ?? NSNull(),
            "blocked_seconds": blockedSeconds(now: now).map { $0 as Any } ?? NSNull(),
            "last_block_at": lastBlockAt.map { $0 as Any } ?? NSNull(),
            "last_block_seconds": lastBlockSeconds.map { $0 as Any } ?? NSNull(),
            "longest_block_seconds": longestBlockSeconds,
            "blocks": blocks,
        ]
    }
}

/// Runs each tick's process reads on a thread of their own and waits a bounded time for them
/// (🎯T31). A read that outlasts the wait is a block: the tick goes on without process data,
/// no second read starts while the first is outstanding, and the block is logged and kept in
/// `health` when it starts and when it ends. Used from the sampler thread only.
public final class ProcessListWatch {
    /// How long a tick waits for its process reads. A whole listing with usage takes about
    /// 25 ms for 1,300 processes; this is two orders of magnitude above that.
    public static let defaultWaitSeconds = 2.0

    public enum Outcome {
        case listed(GatheredSource)
        case failed
        case blocked(since: Double)
    }

    private final class Job: @unchecked Sendable {
        let startedAt: Double
        let startedMono: UInt64
        let done = DispatchSemaphore(value: 0)
        var result: GatheredSource?
        var finishedMono: UInt64 = 0

        init(startedAt: Double, startedMono: UInt64) {
            self.startedAt = startedAt
            self.startedMono = startedMono
        }
    }

    public var waitSeconds: Double
    public private(set) var health = ProcessListHealth()
    private var pending: Job?
    private let log: (String) -> Void

    public init(waitSeconds: Double = ProcessListWatch.defaultWaitSeconds,
                log: @escaping (String) -> Void = { FileHandle.standardError.write(Data(($0 + "\n").utf8)) }) {
        self.waitSeconds = waitSeconds
        self.log = log
    }

    /// True while a read is outstanding past the wait.
    public var isBlocked: Bool { health.blockedSince != nil }

    /// Starts `work` unless a read is still outstanding, then waits for the outstanding read:
    /// up to `waitSeconds` for a new one, not at all for one an earlier tick started.
    public func take(now: Double, work: @escaping () -> GatheredSource?) -> Outcome {
        let job: Job
        var wait = waitSeconds
        if let pending {
            job = pending
            wait = 0
        } else {
            job = Job(startedAt: now, startedMono: clock_gettime_nsec_np(CLOCK_MONOTONIC))
            pending = job
            let thread = Thread {
                job.result = work()
                job.finishedMono = clock_gettime_nsec_np(CLOCK_MONOTONIC)
                job.done.signal()
            }
            thread.name = "loadmon-process-list"
            thread.start()
        }
        if job.done.wait(timeout: .now() + wait) == .timedOut {
            if health.blockedSince == nil {
                health.blockedSince = job.startedAt
                log("loadmon: process list blocked: no answer for \(Self.format(waitSeconds)) s, since \(Self.iso(job.startedAt)); "
                    + "sampling the system without per-process data")
            }
            return .blocked(since: job.startedAt)
        }
        pending = nil
        if let since = health.blockedSince {
            let seconds = Double(job.finishedMono &- job.startedMono) / 1e9
            health.blockedSince = nil
            health.lastBlockAt = since
            health.lastBlockSeconds = seconds
            health.longestBlockSeconds = max(health.longestBlockSeconds, seconds)
            health.blocks += 1
            log("loadmon: process list blocked for \(Self.format(seconds)) s from \(Self.iso(since))")
        }
        guard let result = job.result else { return .failed }
        return .listed(result)
    }

    static func iso(_ at: Double) -> String {
        ISO8601DateFormatter().string(from: Date(timeIntervalSince1970: at))
    }

    static func format(_ seconds: Double) -> String { String(format: "%.1f", seconds) }
}
