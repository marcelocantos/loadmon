// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// A process: its pid and kernel start time in microseconds.
public struct ProcID: Hashable, Comparable, Sendable {
    public var pid: Int32
    public var startUs: UInt64

    public init(pid: Int32, startUs: UInt64) {
        self.pid = pid
        self.startUs = startUs
    }

    public init?(key: ProcessKey) {
        let raw = [UInt8](key.bytes)
        guard raw.count == 16 else { return nil }
        func read(_ range: Range<Int>) -> UInt64 { raw[range].reduce(0) { $0 << 8 | UInt64($1) } }
        pid = Int32(bitPattern: UInt32(read(0..<4)))
        startUs = read(4..<12) * 1_000_000 + read(12..<16)
    }

    public var key: ProcessKey {
        ProcessKey.make(pid: pid, startSeconds: startUs / 1_000_000, startMicroseconds: startUs % 1_000_000)
    }

    public static func < (lhs: ProcID, rhs: ProcID) -> Bool {
        lhs.startUs == rhs.startUs ? lhs.pid < rhs.pid : lhs.startUs < rhs.startUs
    }
}

/// One process's usage over one tick.
public struct TickUsage: Equatable, Sendable {
    public var cpuNs: UInt64 = 0
    /// Rise of the kernel's reaped-children counter this tick, before matching.
    public var reapedDelta: UInt64 = 0
    /// CPU of exited children that the ledger had not already counted.
    public var reapedNs: UInt64 = 0
    public var memBytes: UInt64 = 0
    public var readBytes: UInt64 = 0
    public var writtenBytes: UInt64 = 0
    public var gpuNs: UInt64 = 0
    public var netBytes: UInt64 = 0

    var isActive: Bool {
        cpuNs > 0 || reapedNs > 0 || readBytes > 0 || writtenBytes > 0 || gpuNs > 0 || netBytes > 0
    }
}

/// A sparse ring entry: one tick in which something moved.
public struct RingPoint: Equatable, Sendable {
    public var ts: Double
    public var elapsed: Double
    public var usage: TickUsage
}

/// A tick measures (end - elapsed, end]. Counters are uniform within that interval;
/// gauges and peaks retain their measured values wherever the interval overlaps.
func intervalFraction(end: Double, elapsed: Double, from: Double, to: Double = .infinity) -> Double {
    guard elapsed > 0 else { return 0 }
    let start = end - elapsed
    if from <= start, to >= end { return 1 }
    return min(1, max(0, min(end, to) - max(start, from)) / elapsed)
}

func scaledCounter(_ value: UInt64, by fraction: Double) -> UInt64 {
    fraction >= 1 ? value : UInt64((Double(value) * max(0, fraction)).rounded())
}

/// Totals for the minute being folded.
struct MinuteAcc {
    var cpuNs: UInt64 = 0
    var reapedNs: UInt64 = 0
    var peakMilliCores: Int64 = 0
    var memMax: UInt64 = 0
    var readBytes: UInt64 = 0
    var writtenBytes: UInt64 = 0
    var gpuNs: UInt64 = 0
    var netBytes: UInt64 = 0
    var procs = 0
    var memMBSeconds = 0.0
    /// Seconds of the ticks drained into this slice.
    var covered = 0.0
    /// A tick in the slice had a real reading.
    var observed = false
    /// A tick in the slice could not be read.
    var unobserved = false
    /// A reading's memory is inside the level-hold bound for this slice.
    var levelObserved = false
    private var points: [(point: RingPoint, procs: Int, peak: Int64, observed: Bool)] = []

    var isEmpty: Bool { points.isEmpty }

    mutating func add(_ usage: TickUsage, elapsed: Double, at: Double, procs: Int = 0) {
        let cores = elapsed > 0 ? Double(usage.cpuNs &+ usage.reapedNs) / (elapsed * 1e9) : 0
        points.append((RingPoint(ts: at, elapsed: elapsed, usage: usage), procs, Int64((cores * 1000).rounded()), true))
    }

    /// A listed process whose counters could not be read. It occupies the interval and contributes no numbers.
    mutating func markUnobserved(elapsed: Double, at: Double) {
        guard elapsed > 0 else { return }
        points.append((RingPoint(ts: at, elapsed: elapsed, usage: TickUsage()), 0, 0, false))
    }

    /// Drain only the part before the fold's end. Keep the exact counter remainder
    /// for later folds, including when one tick spans several whole minutes.
    mutating func take(until: Double) -> MinuteAcc {
        var out = MinuteAcc()
        var remaining: [(point: RingPoint, procs: Int, peak: Int64, observed: Bool)] = []
        for (point, procs, peak, observed) in points {
            // No awake time: the whole counter belongs to the minute of the later reading.
            if point.elapsed <= 0 {
                if point.ts <= until {
                    out.include(point.usage, elapsed: 0, procs: procs, peak: peak, observed: observed,
                                levelSeconds: observed ? 0 : -1)
                } else {
                    remaining.append((point, procs, peak, observed))
                }
                continue
            }
            let fraction = intervalFraction(end: point.ts, elapsed: point.elapsed, from: -.infinity, to: until)
            let before = point.usage.scaled(by: fraction)
            // The level holds only across the last `levelHoldSeconds` of awake time.
            let held = min(point.elapsed, LedgerLimits.levelHoldSeconds)
            let levelFraction = intervalFraction(end: point.ts, elapsed: held, from: -.infinity, to: until)
            if fraction > 0 {
                let levelSeconds = levelFraction > 0 ? held * levelFraction : 0
                out.include(before, elapsed: point.elapsed * fraction, procs: procs, peak: peak,
                            observed: observed, levelSeconds: levelSeconds)
            }
            if fraction < 1 {
                var after = point.usage
                after.cpuNs -= before.cpuNs
                after.reapedNs -= before.reapedNs
                after.readBytes -= before.readBytes
                after.writtenBytes -= before.writtenBytes
                after.gpuNs -= before.gpuNs
                after.netBytes -= before.netBytes
                remaining.append((RingPoint(ts: point.ts, elapsed: point.elapsed * (1 - fraction), usage: after), procs, peak, observed))
            }
        }
        points = remaining
        return out
    }

    /// `levelSeconds` is how much of this slice is inside the level-hold bound. Negative means
    /// the reading was not observed at all.
    private mutating func include(_ usage: TickUsage, elapsed: Double, procs: Int, peak: Int64,
                                  observed pointObserved: Bool, levelSeconds: Double) {
        covered += elapsed
        if !pointObserved {
            unobserved = true
            return
        }
        observed = true
        cpuNs &+= usage.cpuNs
        reapedNs &+= usage.reapedNs
        readBytes &+= usage.readBytes
        writtenBytes &+= usage.writtenBytes
        gpuNs &+= usage.gpuNs
        netBytes &+= usage.netBytes
        // The peak is the tick's rate, the same on every slice the tick overlaps.
        peakMilliCores = max(peakMilliCores, peak)
        // Memory and the proc count are levels. They are known only inside the hold.
        guard levelSeconds >= 0 else { return }
        guard levelSeconds > 0 || elapsed == 0 else { return }
        levelObserved = true
        self.procs = max(self.procs, procs)
        memMax = max(memMax, usage.memBytes)
        memMBSeconds += Double(usage.memBytes >> 20) * levelSeconds
    }
}

extension TickUsage {
    func scaled(by fraction: Double) -> TickUsage {
        var out = self
        out.cpuNs = scaledCounter(cpuNs, by: fraction)
        out.reapedNs = scaledCounter(reapedNs, by: fraction)
        out.readBytes = scaledCounter(readBytes, by: fraction)
        out.writtenBytes = scaledCounter(writtenBytes, by: fraction)
        out.gpuNs = scaledCounter(gpuNs, by: fraction)
        out.netBytes = scaledCounter(netBytes, by: fraction)
        return out
    }
}

/// CPU the ledger has already counted for a vanished process, waiting to be matched against
/// the rise of its reaper's reaped-children counter (section 6.4). A reference, because one
/// credit can wait on two reapers at once; whichever counter rises first consumes it.
final class Credit {
    var amount: UInt64
    let at: Double
    /// Also waiting on launchd, which reaps a child that outlives its parent.
    var offeredToLaunchd = false

    init(amount: UInt64, at: Double) {
        self.amount = amount
        self.at = at
    }
}

final class Entry {
    let id: ProcID
    var uid: UInt32
    var kname: String
    let parent: ProcID?
    var kparent: Int32
    var facts: ProcFacts
    var workload: String
    var workloadRef = WorkloadRef(key: "", kind: "", rule: 8)
    var jobTag: String?
    var jobRoot = false
    var presentationName: String { jobTag.map { "[\($0)] \(displayName)" } ?? displayName }
    /// The rule that assigned this process: its workload's rule when it created it, 5 when inherited.
    var ownRule = 8
    let firstSeen: Double
    var ticksSeen = 0
    var cwdReadAt: Double
    var zombie: Bool
    var tdev: Int32
    var tpgid: Int32
    var pgid: Int32
    /// Started after the previous tick, so its whole life is inside this tick.
    let fresh: Bool
    /// The executable's file when first observed, for processes under an executable history root.
    var generation: FileGeneration?

    var measured = false
    /// This tick's counters could not be read. The process is still listed.
    var usageUnread = false
    var ownTotal: UInt64 = 0
    var childTotal: UInt64 = 0
    var readTotal: UInt64 = 0
    var writtenTotal: UInt64 = 0
    var gpuTotal: UInt64?
    var netTotal: UInt64?
    var pending: [Credit] = []
    var usage = TickUsage()
    var minute = MinuteAcc()
    var dbID: Int64?
    var storedMemMB: Int64?
    var endedAt: Double?

    var lastTotal: UInt64 { ownTotal &+ childTotal }

    /// Every name the process goes by, for matching agent and transparent-parent lists.
    var names: [String] {
        var out: [String] = []
        for name in [kname, (facts.exe as NSString).lastPathComponent, facts.invoked, facts.script]
        where !name.isEmpty && !out.contains(name) {
            out.append(name)
        }
        return out
    }

    var displayName: String {
        if !facts.script.isEmpty { return facts.script }
        if !facts.invoked.isEmpty { return facts.invoked }
        let base = (facts.exe as NSString).lastPathComponent
        if !base.isEmpty { return base }
        return kname.isEmpty ? "pid \(id.pid)" : kname
    }

    init(proc: KernelProc, parent: ProcID?, facts: ProcFacts, now: Double, fresh: Bool) {
        id = ProcID(pid: proc.pid, startUs: proc.startUs)
        uid = proc.uid
        kname = proc.kname
        self.parent = parent
        kparent = proc.ppid
        self.facts = facts
        workload = ""
        firstSeen = now
        cwdReadAt = now
        zombie = proc.zombie
        tdev = proc.tdev
        tpgid = proc.tpgid
        pgid = proc.pgid
        self.fresh = fresh
    }
}

/// One tick of a workload: every measured process in it, added up.
public struct WorkloadPoint: Equatable, Sendable {
    public var ts: Double
    public var elapsed: Double = Defaults.tickSeconds
    public var cpuNs: UInt64 = 0
    public var memBytes: UInt64 = 0
    public var readBytes: UInt64 = 0
    public var writtenBytes: UInt64 = 0
    public var gpuNs: UInt64 = 0
    public var netBytes: UInt64 = 0
    public var procs: Int = 0

    var cpuCores: Double { Double(cpuNs) / 1e9 / elapsed }
}

final class WorkloadState {
    let ref: WorkloadRef
    var title: String
    let anchor: ProcID?
    let firstSeen: Double
    var lastSeen: Double
    var dbID: Int64?
    var live = 0
    var anchorGoneAt: Double?
    var endedAt: Double?
    var minute = MinuteAcc()
    var storedMemMB: Int64?
    /// When `last_seen` was last written, or nil to write it at the next notable minute (🎯T5).
    var seenWrittenAt: Double?
    var ring: [WorkloadPoint] = []
    var current = WorkloadPoint(ts: 0)

    init(ref: WorkloadRef, title: String, anchor: ProcID?, now: Double) {
        self.ref = ref
        self.title = title
        self.anchor = anchor
        firstSeen = now
        lastSeen = now
    }
}

/// A workload as the API sees it.
public struct WorkloadView: Equatable, Sendable {
    public var ref: WorkloadRef
    public var title: String
    public var anchor: ProcID?
    public var firstSeen: Double
    public var live: Int
    public var anchorGoneAt: Double?
    public var endedAt: Double?
}

/// A workload's totals over a window.
public struct WorkloadTotals: Equatable, Sendable {
    public var view: WorkloadView
    public var cpuNs: UInt64
    public var peakCPUCores: Double
    public var memMax: UInt64
    public var readBytes: UInt64
    public var writtenBytes: UInt64
    public var gpuNs: UInt64
    public var netBytes: UInt64
    public var procsMax: Int
}

/// A process's totals over a window.
public struct ProcessTotals: Equatable, Sendable {
    public var id: ProcID
    public var parent: ProcID?
    public var name: String
    public var cwd: String
    public var workload: String
    public var live: Bool
    public var cpuNs: UInt64
    public var reapedNs: UInt64
    public var memMax: UInt64
    public var writtenBytes: UInt64
    public var readBytes: UInt64
    public var gpuNs: UInt64
}

/// A live process as the API sees it after a tick.
public struct LiveProcess: Equatable, Sendable {
    public var id: ProcID
    public var parentPid: Int32
    public var parent: ProcID?
    public var uid: UInt32
    public var name: String
    public var exe: String
    public var cwd: String
    public var workload: String
    public var measured: Bool
    public var firstSeen: Double
    public var usage: TickUsage
    var jobRoot = false
}

public struct LedgerTick: Sendable {
    public var ts: Double
    public var elapsed: Double
    public var processes: [LiveProcess]
    public var measuredCPUNs: UInt64
    public var unmeasured: Int
    /// A listed workload with at least one missing process reading.
    public var unread: Set<String> = []
}

/// Rows a minute fold hands to the database.
public struct ProcRow: Equatable, Sendable {
    public var id: Int64
    public var proc: ProcID
    public var parentID: Int64?
    public var workloadID: Int64
    public var uid: UInt32
    public var name: String
    public var exe: String
    public var cwd: String
    public var firstSeen: Int64
    /// The executable's file when first observed, for processes under an executable history root.
    public var generation: FileGeneration?
}

public struct ProcMinuteRow: Equatable, Sendable {
    public var procID: Int64
    public var cpuMs: Int64
    public var reapedMs: Int64
    public var cpuPeak: Int64
    public var memMB: Int64
    public var readKB: Int64
    public var writtenKB: Int64
    public var gpuMs: Int64
    public var netKB: Int64
}

public struct WorkloadRow: Equatable, Sendable {
    public var id: Int64
    public var key: String
    public var kind: String
    public var rule: Int
    public var title: String
    public var firstSeen: Int64
}

public struct WorkloadMinuteRow: Equatable, Sendable {
    public var workloadID: Int64
    public var cpuMs: Int64
    public var cpuPeak: Int64
    public var memMB: Int64
    public var readKB: Int64
    public var writtenKB: Int64
    public var gpuMs: Int64
    public var netKB: Int64
    public var procs: Int64
}

/// Everything measured in a minute, by the rule that created each workload. Exact, unlike the
/// notable-only workload rows, so coverage can be computed from it.
public struct RuleMinuteRow: Equatable, Sendable {
    public var rule: Int
    public var cpuMs: Int64
    public var writtenKB: Int64
    public var memMBSeconds: Int64
}

public struct FoldBatch: Sendable {
    public var minute: Int64
    public var workloads: [WorkloadRow] = []
    public var procs: [ProcRow] = []
    public var minutes: [ProcMinuteRow] = []
    public var ended: [(id: Int64, at: Int64)] = []
    public var workloadMinutes: [WorkloadMinuteRow] = []
    public var ruleMinutes: [RuleMinuteRow] = []
    public var workloadsSeen: [(id: Int64, at: Int64)] = []
    public var workloadsEnded: [(id: Int64, at: Int64)] = []
    /// Every workload that was measured this fold, including a small one. Not stored.
    public var detection: [String: WorkloadFold] = [:]
    /// Full measured totals being reported at the closing tick, outside the minute slices.
    var pendingCounters: Set<PairKey> = []
    /// Live workloads this fold could not read. Not a zero, and not an exit.
    public var unobserved: Set<String> = []
    /// Sampled seconds in the minute. Negative until the fold measures them; tests that build a
    /// batch by hand leave it negative and the detector treats the fold as fully sampled.
    public var covered: Double = -1
    /// Live workloads and their kinds.
    public var liveKinds: [String: String] = [:]
    /// The working directories of the live processes of each live workload, with how many
    /// processes sit in each: what a workload's project is found from (section 24.1). Every live
    /// workload, not only those that moved this fold: an idle editor still belongs to its project,
    /// and a rule judging its earlier writes needs that. Not stored.
    public var cwds: [String: [String: Int]] = [:]
    /// The live processes of each live workload, pid and name: whose open files are read for
    /// candidate locations (section 25.5). Not stored.
    public var pids: [String: [(pid: Int32, name: String)]] = [:]
    /// Live workloads whose anchor lives or that hold a process named in `agent_executables`:
    /// their driver is `active` (section 7.5).
    public var agentLive: Set<String> = []
}

/// Seed state read from the database at startup.
public struct LedgerSeed: Sendable {
    public var openProcs: [ProcID: Int64] = [:]
    public var nextProcID: Int64 = 1
    public var workloads: [String: Int64] = [:]
    public var nextWorkloadID: Int64 = 1

    public init() {}
}

public enum LedgerLimits {
    /// Faster than any volume on a Mac (the M4 Max's SSD reads about 7 GB/s): only a counter that
    /// went wrong exceeds it. It exists to stop a wrapped counter, not to measure.
    public static let maxBytesPerSecond = 1e12
    public static let pendingSeconds = 60.0
    public static let ringSeconds = 3600.0
    /// A live workload's `last_seen` is written at most this often (🎯T5).
    public static let seenWriteSeconds = 3600.0
    public static let ringMemStepBytes: UInt64 = 1 << 20
    public static let cwdRefreshSeconds = 60.0
    public static let factTicks = 3
    public static let maxChain = 64
    public static let notableCPUNs: UInt64 = 100_000_000
    public static let notableIOBytes: UInt64 = 1 << 20
    public static let notableNetBytes: UInt64 = 1 << 20
    public static let notableMemBytes: UInt64 = 64 << 20
    public static let notableMemChange = 0.10
    /// A workload below both of these in a fold is left out of the rules' history: no rule can fire on it.
    public static let detectionCPUNs: UInt64 = 10_000_000
    public static let detectionMemBytes: UInt64 = 64 << 20
    /// A level (memory) is known at a reading and is assumed to hold only this far back
    /// along the awake time before that reading. Further back it was not observed.
    public static let levelHoldSeconds = 60.0
}

/// The process table. Pure given a `ProcessSource`: no clock and no files.
/// Section 6 of docs/design.md. Not thread-safe; the daemon serialises calls.
public final class Ledger {
    private var entries: [ProcID: Entry] = [:]
    /// Gone from the kernel, waiting for the next fold to write their last minute.
    private var exited: [ProcID: Entry] = [:]
    private var rings: [ProcID: [RingPoint]] = [:]
    /// Name, cwd, workload and parent of every process with a ring, kept after it exits.
    private var ringOwners: [ProcID: (name: String, cwd: String, workload: String, parent: ProcID?)] = [:]
    private var workloads: [String: WorkloadState] = [:]
    private var ruleMinute: [Int: MinuteAcc] = [:]
    public var config: AttributionConfig
    /// File generations of executables under the history roots, read when a process is first observed.
    private let generations = GenerationReader()
    /// The executable history roots: set by the daemon, and by each fold's argument.
    public var historyRoots: [String] = []
    private var previousTick: Double?
    private var openFromDB: [ProcID: Int64]
    private var nextProcID: Int64
    private var workloadIDs: [String: Int64]
    private var nextWorkloadID: Int64
    private var pendingEnded: [(id: Int64, at: Int64)] = []

    /// The kernel re-parents an orphan to launchd, which then reaps it.
    static let launchdPid: Int32 = 1

    public init(seed: LedgerSeed = LedgerSeed(), config: AttributionConfig = AttributionConfig()) {
        self.config = config
        openFromDB = seed.openProcs
        nextProcID = seed.nextProcID
        workloadIDs = seed.workloads
        nextWorkloadID = seed.nextWorkloadID
    }

    /// The whole machine over this tick, for coverage's rule-0 row: CPU from the host counters
    /// (core-nanoseconds) and memory in use (bytes).
    public func recordSystem(cpuNs: UInt64, memBytes: UInt64, elapsed: Double, minuteAt: Double? = nil) {
        guard let now = minuteAt ?? previousTick else { return }
        ruleMinute[0, default: MinuteAcc()].add(TickUsage(cpuNs: cpuNs, memBytes: memBytes), elapsed: elapsed, at: now)
    }

    /// A known process is read again for its first few ticks and after an exec renames it.
    private static func wantsFacts(_ entry: Entry, _ proc: KernelProc) -> Bool {
        entry.ticksSeen < LedgerLimits.factTicks || entry.kname != proc.kname
    }

    /// The pids whose facts, and whose working directory alone, `tick` will ask the source for
    /// at `now`. The sampler reads them from the kernel before it takes the ledger lock (🎯T31).
    public func plannedReads(_ procs: [KernelProc], now: Double) -> (facts: Set<Int32>, cwd: Set<Int32>) {
        var facts = Set<Int32>()
        var cwd = Set<Int32>()
        for proc in procs {
            guard let entry = entries[ProcID(pid: proc.pid, startUs: proc.startUs)] else {
                facts.insert(proc.pid)
                continue
            }
            if Ledger.wantsFacts(entry, proc) {
                facts.insert(proc.pid)
            } else if now - entry.cwdReadAt >= LedgerLimits.cwdRefreshSeconds {
                cwd.insert(proc.pid)
            }
        }
        return (facts, cwd)
    }

    public func tick(
        now: Double,
        elapsed: Double,
        source: ProcessSource,
        gpu: [Int32: UInt64] = [:],
        net: [Int32: UInt64]? = nil,
        minuteAt: Double? = nil
    ) -> LedgerTick? {
        // 1. List. Ascending start time, so a parent is recorded before its child.
        guard let snapshot = source.list() else { return nil }
        let listed = snapshot.sorted { ProcID(pid: $0.pid, startUs: $0.startUs) < ProcID(pid: $1.pid, startUs: $1.startUs) }
        var listedIDs = Set<ProcID>()
        var currentByPid: [Int32: ProcID] = [:]
        for proc in listed {
            let id = ProcID(pid: proc.pid, startUs: proc.startUs)
            listedIDs.insert(id)
            if let entry = entries[id] {
                entry.kparent = proc.ppid
                entry.zombie = proc.zombie
                entry.tdev = proc.tdev
                entry.tpgid = proc.tpgid
                entry.pgid = proc.pgid
                entry.uid = proc.uid
                if Ledger.wantsFacts(entry, proc) {
                    entry.kname = proc.kname
                    let facts = source.facts(proc)
                    if facts != entry.facts {
                        entry.facts = facts
                        // An exec may give the process a stamp or an agent name. It moves at most once,
                        // and only from an inherited or program-named workload to an agent one.
                        let result = attribute(entry, live: currentByPid)
                        let gainedDevice = DeviceWorkload.kinds.contains(result.workload.kind)
                            && entry.workloadRef.kind != result.workload.kind
                        if gainedDevice || (entry.jobTag == nil && result.creates && result.workload.rule <= 4 && entry.ownRule >= 5),
                           result.workload.key != entry.workload {
                            leave(entry)
                            join(entry, result, now: now)
                        }
                    }
                    entry.cwdReadAt = now
                } else if now - entry.cwdReadAt >= LedgerLimits.cwdRefreshSeconds {
                    if let cwd = source.cwd(proc.pid) { entry.facts.cwd = cwd }
                    entry.cwdReadAt = now
                }
            } else {
                var parent: ProcID?
                if proc.ppid > 0, proc.ppid != proc.pid, let candidate = currentByPid[proc.ppid],
                   candidate.startUs <= proc.startUs {
                    parent = candidate
                }
                let fresh = previousTick.map { Double(proc.startUs) / 1e6 > $0 } ?? false
                let entry = Entry(proc: proc, parent: parent, facts: source.facts(proc), now: now, fresh: fresh)
                if historyRoots.contains(where: { CandidateRoot.covers($0, entry.facts.exe) }) {
                    entry.generation = generations.read(path: entry.facts.exe)
                }
                join(entry, attribute(entry, live: currentByPid), now: now)
                if let stored = openFromDB.removeValue(forKey: id) { entry.dbID = stored }
                entries[id] = entry
            }
            currentByPid[proc.pid] = id
        }
        if previousTick == nil {
            // Rows the database still had open belong to processes that ended while the daemon was down.
            for (_, dbID) in openFromDB { pendingEnded.append((dbID, Int64(now))) }
            openFromDB.removeAll()
        }

        // 2. Measure every listed process, ascending.
        var failed: [ProcID] = []
        for proc in listed {
            let id = ProcID(pid: proc.pid, startUs: proc.startUs)
            guard let entry = entries[id] else { continue }
            entry.ticksSeen += 1
            entry.usageUnread = false
            var usage = TickUsage()
            let first = !entry.measured
            if let reading = source.usage(proc.pid) {
                if first {
                    if entry.fresh, entry.ticksSeen == 1 {
                        usage.cpuNs = reading.ownNs
                        usage.reapedDelta = reading.childNs
                        // A fresh process's lifetime counters are what it did since it started,
                        // which cannot exceed what a volume does in the time since.
                        let age = max(elapsed, 1)
                        usage.readBytes = Ledger.plausibleBytes(reading.readBytes, over: age) ? reading.readBytes : 0
                        usage.writtenBytes = Ledger.plausibleBytes(reading.writtenBytes, over: age) ? reading.writtenBytes : 0
                    }
                    entry.measured = true
                } else {
                    usage.cpuNs = Ledger.rise(reading.ownNs, from: entry.ownTotal)
                    usage.reapedDelta = Ledger.rise(reading.childNs, from: entry.childTotal)
                    usage.readBytes = Ledger.byteRise(reading.readBytes, from: entry.readTotal, elapsed: elapsed)
                    usage.writtenBytes = Ledger.byteRise(reading.writtenBytes, from: entry.writtenTotal, elapsed: elapsed)
                }
                entry.ownTotal = reading.ownNs
                entry.childTotal = reading.childNs
                entry.readTotal = reading.readBytes
                entry.writtenTotal = reading.writtenBytes
                usage.memBytes = reading.footprint
            } else if entry.measured {
                // A zombie whose counters can no longer be read was reaped between the listing
                // and this read: its CPU belongs to its parent. A live process that cannot be
                // read (a VM during a dark wake) is still here.
                if entry.zombie {
                    failed.append(id)
                } else {
                    entry.usageUnread = true
                }
                continue
            }
            if let total = gpu[proc.pid] {
                if let before = entry.gpuTotal {
                    usage.gpuNs = Ledger.rise(total, from: before)
                } else if entry.fresh, entry.ticksSeen == 1 {
                    usage.gpuNs = total
                }
                entry.gpuTotal = total
            }
            if let net {
                if let total = net[proc.pid] {
                    if let before = entry.netTotal { usage.netBytes = Ledger.rise(total, from: before) }
                    entry.netTotal = total
                }
            } else {
                entry.netTotal = nil
            }
            entry.usage = usage
        }

        // 3. What vanished: gone from the list, or reaped mid-tick.
        var vanished = entries.values.filter { !listedIDs.contains($0.id) }
        for id in failed { if let entry = entries[id] { vanished.append(entry) } }
        let vanishedIDs = Set(vanished.map(\.id))

        // 4. Carry each vanished process's known CPU to the process that will reap it.
        vanished.sort { $1.id < $0.id }
        let launchd = currentByPid[Ledger.launchdPid].flatMap { entries[$0] }.flatMap { $0.measured && !vanishedIDs.contains($0.id) ? $0 : nil }
        var carried: [ProcID: [Credit]] = [:]
        for child in vanished {
            var credits = child.pending + carried[child.id, default: []]
            if child.measured, child.lastTotal > 0 { credits.append(Credit(amount: child.lastTotal, at: now)) }
            guard child.kparent > 0, !credits.isEmpty,
                  let reaper = reaperOf(child, live: currentByPid, vanished: vanished)
            else { continue }
            if vanishedIDs.contains(reaper) {
                // Its parent died this tick too. It was reaped by that parent, whose own reaper's
                // counter will include it, or it outlived the parent and launchd reaped it. Offer
                // the credit to both; the counter that rises first consumes it.
                for credit in credits where !credit.offeredToLaunchd {
                    credit.offeredToLaunchd = true
                    launchd?.pending.append(credit)
                }
                carried[reaper, default: []] += credits
            } else if let parent = entries[reaper], parent.measured {
                parent.pending += parent === launchd ? credits.filter { !$0.offeredToLaunchd } : credits
            }
        }

        // 5. Match pending credit against each live process's reaped-children rise. launchd goes
        // last, so a credit it shares is consumed first by the reaper it most likely belongs to.
        var reapers: [Entry] = []
        reapers.reserveCapacity(listed.count)
        for proc in listed {
            let id = ProcID(pid: proc.pid, startUs: proc.startUs)
            guard !vanishedIDs.contains(id), let entry = entries[id], entry !== launchd else { continue }
            reapers.append(entry)
        }
        if let launchd { reapers.append(launchd) }
        for entry in reapers {
            var rise = entry.usage.reapedDelta
            // Credits only this reaper can match go before those launchd may match instead.
            for shared in [false, true] {
                for credit in entry.pending where rise > 0 && credit.offeredToLaunchd == shared {
                    let take = min(rise, credit.amount)
                    credit.amount -= take
                    rise -= take
                }
            }
            // 6. Unmatched credit expires.
            entry.pending.removeAll { $0.amount == 0 || now - $0.at > LedgerLimits.pendingSeconds }
            // A supervisor's unmatched reaped CPU could belong to any job.
            // Keep it in the machine's unobserved share instead of charging the supervisor.
            entry.usage.reapedNs = rise > 0 && config.orchestratorTag(in: entry.names) != nil ? 0 : rise
        }

        for entry in vanished {
            entries.removeValue(forKey: entry.id)
            entry.endedAt = now
            exited[entry.id] = entry
            leave(entry)
        }
        for state in workloads.values {
            state.current = WorkloadPoint(ts: now, elapsed: elapsed)
            if let anchor = state.anchor, state.anchorGoneAt == nil, entries[anchor] == nil {
                state.anchorGoneAt = now
            }
            if state.live == 0, state.endedAt == nil { state.endedAt = now }
        }

        // Process identities and history use calendar dates. Bucket boundaries must
        // advance even when the system date moves backwards.
        let boundary = minuteAt ?? now
        var out: [LiveProcess] = []
        out.reserveCapacity(entries.count)
        var measuredCPU: UInt64 = 0
        var unmeasured = 0
        var unread = Set<String>()
        for proc in listed {
            let id = ProcID(pid: proc.pid, startUs: proc.startUs)
            guard let entry = entries[id] else { continue }
            if entry.usageUnread || !entry.measured {
                unread.insert(entry.workload)
                unmeasured += 1
                let parentPid = entry.parent.flatMap { entries[$0] != nil ? $0.pid : nil } ?? 0
                out.append(LiveProcess(
                    id: id, parentPid: parentPid, parent: entry.parent, uid: entry.uid,
                    name: entry.presentationName, exe: entry.facts.exe, cwd: entry.facts.cwd,
                    workload: entry.workload, measured: false, firstSeen: entry.firstSeen,
                    usage: TickUsage(), jobRoot: entry.jobRoot
                ))
                continue
            }
            let usage = entry.usage
            entry.minute.add(usage, elapsed: elapsed, at: boundary)
            measuredCPU &+= usage.cpuNs &+ usage.reapedNs
            appendRing(id, point: RingPoint(ts: now, elapsed: elapsed, usage: usage))
            ringOwners[id] = (entry.presentationName, entry.facts.cwd, entry.workload, entry.parent)
            if let state = workloads[entry.workload] {
                state.current.cpuNs &+= usage.cpuNs &+ usage.reapedNs
                state.current.memBytes &+= usage.memBytes
                state.current.readBytes &+= usage.readBytes
                state.current.writtenBytes &+= usage.writtenBytes
                state.current.gpuNs &+= usage.gpuNs
                state.current.netBytes &+= usage.netBytes
                state.current.procs += 1
            }
            ruleMinute[entry.workloadRef.rule, default: MinuteAcc()].add(usage, elapsed: elapsed, at: boundary)
            let parentPid = entry.parent.flatMap { entries[$0] != nil ? $0.pid : nil } ?? 0
            out.append(LiveProcess(
                id: id,
                parentPid: parentPid,
                parent: entry.parent,
                uid: entry.uid,
                name: entry.presentationName,
                exe: entry.facts.exe,
                cwd: entry.facts.cwd,
                workload: entry.workload,
                measured: entry.measured,
                firstSeen: entry.firstSeen,
                usage: usage,
                jobRoot: entry.jobRoot
            ))
        }
        for state in workloads.values where state.live > 0 || state.current.procs > 0 {
            let point = state.current
            state.lastSeen = now
            if unread.contains(state.ref.key) {
                state.minute.markUnobserved(elapsed: elapsed, at: boundary)
                // An incomplete total is no memory level. Keep measured counters.
                guard point.procs > 0 else { continue }
            }
            state.minute.add(TickUsage(cpuNs: point.cpuNs, memBytes: point.memBytes, readBytes: point.readBytes,
                                       writtenBytes: point.writtenBytes, gpuNs: point.gpuNs, netBytes: point.netBytes),
                             elapsed: elapsed, at: boundary, procs: point.procs)
            let moved = state.ring.last.map { last in
                (last.memBytes > point.memBytes ? last.memBytes - point.memBytes : point.memBytes - last.memBytes)
                    >= LedgerLimits.ringMemStepBytes || last.procs != point.procs
            } ?? true
            if point.cpuNs > 0 || point.writtenBytes > 0 || point.readBytes > 0 || point.gpuNs > 0
                || point.netBytes > 0 || moved {
                state.ring.append(point)
            }
        }
        trimRings(now: now)
        previousTick = now
        return LedgerTick(ts: now, elapsed: elapsed, processes: out, measuredCPUNs: measuredCPU,
                          unmeasured: unmeasured, unread: unread)
    }

    /// Closes the minute: notable processes get a row, exited ones are written as ended.
    public func fold(minute: Int64, until: Double = .infinity, historyRoots: [String] = []) -> FoldBatch {
        var batch = FoldBatch(minute: minute)
        batch.covered = 0
        self.historyRoots = historyRoots
        generations.resetBudget()
        batch.ended = pendingEnded
        pendingEnded = []
        let all = Array(entries.values) + Array(exited.values)
        for entry in all.sorted(by: { $0.id < $1.id }) {
            let acc = entry.minute.take(until: until)
            if entry.dbID == nil, entry.firstSeen <= until,
               historyRoots.contains(where: { CandidateRoot.covers($0, entry.facts.exe) }) {
                _ = store(entry, batch: &batch, depth: 0)
            }
            guard notable(entry, acc) else { continue }
            guard let dbID = store(entry, batch: &batch, depth: 0) else { continue }
            let memMB = Int64(acc.memMax >> 20)
            entry.storedMemMB = memMB
            batch.minutes.append(ProcMinuteRow(
                procID: dbID,
                cpuMs: Int64(acc.cpuNs / 1_000_000),
                reapedMs: Int64(acc.reapedNs / 1_000_000),
                cpuPeak: acc.peakMilliCores,
                memMB: memMB,
                readKB: Int64(acc.readBytes >> 10),
                writtenKB: Int64(acc.writtenBytes >> 10),
                gpuMs: Int64(acc.gpuNs / 1_000_000),
                netKB: Int64(acc.netBytes >> 10)
            ))
        }
        for entry in exited.values where entry.minute.isEmpty {
            if let dbID = entry.dbID, let ended = entry.endedAt { batch.ended.append((dbID, Int64(ended))) }
        }
        exited = exited.filter { !$0.value.minute.isEmpty }

        var agentLive = Set<String>()
        for entry in entries.values where !agentLive.contains(entry.workload) {
            if let state = workloads[entry.workload], state.anchor == entry.id
                || entry.names.contains(where: { config.agentExecutables.contains($0) }) {
                agentLive.insert(entry.workload)
            }
        }
        batch.agentLive = agentLive
        for state in workloads.values.sorted(by: { $0.ref.key < $1.ref.key }) {
            let acc = state.minute.take(until: until)
            if state.live > 0 { batch.liveKinds[state.ref.key] = state.ref.kind }
            // A measured 20 MiB is observed and small. Leaving it out makes it look unobserved,
            // and an open incident then never clears and never alerts again.
            if acc.observed {
                batch.detection[state.ref.key] = WorkloadFold(cpuNs: acc.cpuNs,
                                                              memBytes: acc.levelObserved ? acc.memMax : 0,
                                                              writtenBytes: acc.writtenBytes, procs: acc.procs,
                                                              memObserved: acc.levelObserved && !acc.unobserved, complete: !acc.unobserved)
            } else if state.live > 0 || acc.unobserved {
                batch.unobserved.insert(state.ref.key)
            }
            if notable(state, acc) {
                let id = workloadID(state, batch: &batch)
                let memMB = Int64(acc.memMax >> 20)
                state.storedMemMB = memMB
                batch.workloadMinutes.append(WorkloadMinuteRow(
                    workloadID: id,
                    cpuMs: Int64(acc.cpuNs / 1_000_000),
                    cpuPeak: acc.peakMilliCores,
                    memMB: memMB,
                    readKB: Int64(acc.readBytes >> 10),
                    writtenKB: Int64(acc.writtenBytes >> 10),
                    gpuMs: Int64(acc.gpuNs / 1_000_000),
                    netKB: Int64(acc.netBytes >> 10),
                    procs: Int64(acc.procs)
                ))
                // Nothing queries last_seen to the minute, and rewriting it each minute dirtied about
                // 15 pages a batch; once an hour is enough. It is written at once after an end was
                // stored, because the same update clears `ended` for a workload that came back.
                if state.seenWrittenAt.map({ state.lastSeen - $0 >= LedgerLimits.seenWriteSeconds }) ?? true {
                    batch.workloadsSeen.append((id, Int64(state.lastSeen)))
                    state.seenWrittenAt = state.lastSeen
                }
            }
            if let ended = state.endedAt, state.live == 0 {
                if let id = state.dbID {
                    batch.workloadsEnded.append((id, Int64(ended)))
                    state.seenWrittenAt = nil
                }
                // Agent keys include process identity and will not recur. Retire the key
                // after its last references and ended marker have joined the ordered folds.
                if state.ref.kind == "agent", let previousTick, ended < previousTick - LedgerLimits.ringSeconds {
                    workloads.removeValue(forKey: state.ref.key)
                    workloadIDs.removeValue(forKey: state.ref.key)
                }
            }
        }
        for entry in entries.values where batch.liveKinds[entry.workload] != nil {
            if !entry.facts.cwd.isEmpty { batch.cwds[entry.workload, default: [:]][entry.facts.cwd, default: 0] += 1 }
            if !entry.zombie { batch.pids[entry.workload, default: []].append((entry.id.pid, entry.displayName)) }
        }
        for rule in ruleMinute.keys.sorted() {
            let acc = ruleMinute[rule]!.take(until: until)
            if rule == 0 { batch.covered = acc.covered }
            batch.ruleMinutes.append(RuleMinuteRow(
                rule: rule,
                cpuMs: Int64((acc.cpuNs &+ acc.reapedNs) / 1_000_000),
                writtenKB: Int64(acc.writtenBytes >> 10),
                memMBSeconds: Int64(acc.memMBSeconds.rounded())
            ))
        }
        ruleMinute = ruleMinute.filter { !$0.value.isEmpty }
        return batch
    }

    public func ring(_ id: ProcID) -> [RingPoint] {
        rings[id] ?? []
    }

    public func isLive(_ id: ProcID) -> Bool { entries[id] != nil }

    public func dbID(_ id: ProcID) -> Int64? { entries[id]?.dbID ?? exited[id]?.dbID }

    // MARK: -

    static func rise(_ now: UInt64, from before: UInt64) -> UInt64 {
        now >= before ? now - before : 0
    }

    /// The rise of a cumulative byte counter over `elapsed` seconds. A decrease is a reset (pid
    /// reuse, exec), never a wrap; and a rise no disk could have written in the time is a counter
    /// read back as unsigned after a reset, which stored a Chrome helper at 2^64 bytes written
    /// (17 Dec 2026). Either gives 0: nothing is known to have been written.
    static func byteRise(_ now: UInt64, from before: UInt64, elapsed: Double) -> UInt64 {
        let step = rise(now, from: before)
        return plausibleBytes(step, over: elapsed) ? step : 0
    }

    /// Whether `bytes` could have been written or read in `elapsed` seconds.
    static func plausibleBytes(_ bytes: UInt64, over elapsed: Double) -> Bool {
        Double(bytes) <= LedgerLimits.maxBytesPerSecond * max(elapsed, 1)
    }

    /// The process the kernel will hand `child` to: its last known kernel parent, if that
    /// pid still means a process at least as old as the child.
    private func reaperOf(_ child: Entry, live: [Int32: ProcID], vanished: [Entry]) -> ProcID? {
        let pid = child.kparent
        if let candidate = live[pid], candidate.startUs <= child.id.startUs { return candidate }
        for other in vanished where other.id.pid == pid && other.id.startUs <= child.id.startUs {
            return other.id
        }
        return nil
    }

    private func appendRing(_ id: ProcID, point: RingPoint) {
        var ring = rings[id] ?? []
        let usage = point.usage
        let memMoved = ring.last.map { last -> Bool in
            let delta = last.usage.memBytes > usage.memBytes ? last.usage.memBytes - usage.memBytes : usage.memBytes - last.usage.memBytes
            return delta >= LedgerLimits.ringMemStepBytes
        } ?? (usage.memBytes > 0)
        guard usage.isActive || memMoved else { return }
        ring.append(point)
        rings[id] = ring
    }

    private func trimRings(now: Double) {
        let horizon = now - LedgerLimits.ringSeconds
        for (id, ring) in rings {
            guard let first = ring.first, first.ts < horizon else { continue }
            let kept = ring.drop { $0.ts < horizon }
            if kept.isEmpty {
                rings.removeValue(forKey: id)
                ringOwners.removeValue(forKey: id)
            } else {
                rings[id] = Array(kept)
            }
        }
        for (key, state) in workloads {
            if let first = state.ring.first, first.ts < horizon {
                // Keep the newest point that is older than the horizon, so a quiet workload still has its memory.
                let drop = state.ring.prefix { $0.ts < horizon }.count
                state.ring.removeFirst(max(0, min(drop, state.ring.count - 1)))
            }
            if state.ref.kind != "agent", state.live == 0, let ended = state.endedAt, ended < horizon {
                workloads.removeValue(forKey: key)
            }
        }
    }

    private func notable(_ entry: Entry, _ acc: MinuteAcc) -> Bool {
        if acc.cpuNs &+ acc.reapedNs >= LedgerLimits.notableCPUNs { return true }
        if acc.readBytes &+ acc.writtenBytes >= LedgerLimits.notableIOBytes { return true }
        if acc.netBytes >= LedgerLimits.notableNetBytes { return true }
        if acc.memMax >= LedgerLimits.notableMemBytes {
            guard let stored = entry.storedMemMB, stored > 0 else { return true }
            let now = Double(acc.memMax >> 20)
            return abs(now - Double(stored)) / Double(stored) >= LedgerLimits.notableMemChange
        }
        return false
    }

    /// Assigns a row to `entry`, and first to each recorded ancestor, so the tree can be rebuilt.
    private func store(_ entry: Entry, batch: inout FoldBatch, depth: Int) -> Int64? {
        if let existing = entry.dbID { return existing }
        guard depth < LedgerLimits.maxChain else { return nil }
        var parentID: Int64?
        if let parent = entry.parent, let parentEntry = entries[parent] ?? exited[parent] {
            parentID = store(parentEntry, batch: &batch, depth: depth + 1)
        }
        let workloadID = workloadRow(entry, batch: &batch)
        let id = nextProcID
        nextProcID += 1
        // Reserve the ID while this batch is pending. The writer retries this batch
        // before committing any later batch that uses the ID.
        entry.dbID = id
        batch.procs.append(ProcRow(
            id: id,
            proc: entry.id,
            parentID: parentID,
            workloadID: workloadID,
            uid: entry.uid,
            name: entry.displayName,
            exe: entry.facts.exe,
            cwd: entry.facts.cwd,
            firstSeen: Int64(entry.firstSeen),
            generation: entry.generation
        ))
        return id
    }

    private func workloadRow(_ entry: Entry, batch: inout FoldBatch) -> Int64 {
        if let state = workloads[entry.workload] { return workloadID(state, batch: &batch) }
        // A process that exited after its workload was dropped: keep the key.
        if let id = workloadIDs[entry.workload] { return id }
        let state = WorkloadState(ref: entry.workloadRef, title: entry.displayName, anchor: nil, now: entry.firstSeen)
        return workloadID(state, batch: &batch)
    }

    private func workloadID(_ state: WorkloadState, batch: inout FoldBatch) -> Int64 {
        if let id = state.dbID { return id }
        if let id = workloadIDs[state.ref.key] {
            state.dbID = id
            return id
        }
        let id = nextWorkloadID
        nextWorkloadID += 1
        workloadIDs[state.ref.key] = id
        state.dbID = id
        batch.workloads.append(WorkloadRow(
            id: id,
            key: state.ref.key,
            kind: state.ref.kind,
            rule: state.ref.rule,
            title: state.title,
            firstSeen: Int64(state.firstSeen)
        ))
        return id
    }

    private func notable(_ state: WorkloadState, _ acc: MinuteAcc) -> Bool {
        if acc.cpuNs >= LedgerLimits.notableCPUNs { return true }
        if acc.readBytes &+ acc.writtenBytes >= LedgerLimits.notableIOBytes { return true }
        if acc.netBytes >= LedgerLimits.notableNetBytes { return true }
        if acc.memMax >= LedgerLimits.notableMemBytes {
            guard let stored = state.storedMemMB, stored > 0 else { return true }
            let now = Double(acc.memMax >> 20)
            return abs(now - Double(stored)) / Double(stored) >= LedgerLimits.notableMemChange
        }
        return false
    }

    // MARK: Attribution

    private func attribute(_ entry: Entry, live: [Int32: ProcID]) -> Attribution {
        func relative(_ id: ProcID?) -> AttributionInput.Relative? {
            guard let id, let other = entries[id], !other.workload.isEmpty else { return nil }
            return AttributionInput.Relative(pid: other.id.pid, names: other.names, workload: other.workloadRef,
                                             jobTag: other.jobTag)
        }
        let responsible = entry.facts.responsible > 0 ? live[entry.facts.responsible] : nil
        let input = AttributionInput(
            pid: entry.id.pid,
            startUs: entry.id.startUs,
            names: entry.names,
            displayName: entry.displayName,
            exe: entry.facts.exe,
            stamps: entry.facts.stamps,
            parent: relative(entry.parent),
            responsible: responsible == entry.id ? nil : relative(responsible),
            avd: entry.facts.avd
        )
        return Attributor.attribute(input, config: config)
    }

    private func join(_ entry: Entry, _ result: Attribution, now: Double) {
        entry.workload = result.workload.key
        entry.workloadRef = result.workload
        entry.jobTag = result.jobTag
        entry.jobRoot = result.jobRoot
        entry.ownRule = result.creates ? result.workload.rule : 5
        let state: WorkloadState
        if let existing = workloads[result.workload.key] {
            state = existing
            if result.workload.kind == "simulator", result.creates,
               entry.names.contains("launchd_sim"), !result.title.isEmpty {
                state.title = result.title
            }
        } else {
            state = WorkloadState(ref: result.workload, title: result.title.isEmpty ? entry.displayName : result.title,
                                  anchor: result.creates ? entry.id : nil, now: now)
            workloads[result.workload.key] = state
        }
        state.live += 1
        state.endedAt = nil
    }

    private func leave(_ entry: Entry) {
        guard let state = workloads[entry.workload] else { return }
        state.live = max(0, state.live - 1)
    }

    // MARK: Queries

    public func workloadKey(pid: Int32) -> String? {
        entries.values.first { $0.id.pid == pid }?.workload
    }

    public func workloadView(_ key: String) -> WorkloadView? {
        workloads[key].map(Ledger.view)
    }

    static func view(_ state: WorkloadState) -> WorkloadView {
        WorkloadView(ref: state.ref, title: state.title, anchor: state.anchor, firstSeen: state.firstSeen,
                     live: state.live, anchorGoneAt: state.anchorGoneAt, endedAt: state.endedAt)
    }

    /// Every workload with a ring point after `since`, with its totals over that span.
    public func workloadTotals(since: Double, until: Double = .infinity) -> [WorkloadTotals] {
        var out: [WorkloadTotals] = []
        for state in workloads.values {
            var totals = WorkloadTotals(view: Ledger.view(state), cpuNs: 0, peakCPUCores: 0, memMax: 0,
                                        readBytes: 0, writtenBytes: 0, gpuNs: 0, netBytes: 0, procsMax: 0)
            var any = false
            for point in state.ring where point.ts > since {
                let fraction = intervalFraction(end: point.ts, elapsed: point.elapsed, from: since, to: until)
                guard fraction > 0 else { continue }
                any = true
                totals.cpuNs &+= scaledCounter(point.cpuNs, by: fraction)
                totals.peakCPUCores = max(totals.peakCPUCores, point.cpuCores)
                totals.memMax = max(totals.memMax, point.memBytes)
                totals.readBytes &+= scaledCounter(point.readBytes, by: fraction)
                totals.writtenBytes &+= scaledCounter(point.writtenBytes, by: fraction)
                totals.gpuNs &+= scaledCounter(point.gpuNs, by: fraction)
                totals.netBytes &+= scaledCounter(point.netBytes, by: fraction)
                totals.procsMax = max(totals.procsMax, point.procs)
            }
            // A workload whose memory never moved has one early point; it still holds that memory.
            if !any, state.live > 0, let last = state.ring.last(where: { $0.ts <= until }) {
                any = true
                totals.memMax = last.memBytes
                totals.procsMax = last.procs
            }
            if any { out.append(totals) }
        }
        return out
    }

    /// Processes of one workload (or all, when nil) with ring points after `since`.
    public func processTotals(workload: String?, since: Double, until: Double = .infinity) -> [ProcessTotals] {
        var out: [ProcessTotals] = []
        for (id, ring) in rings {
            guard let owner = ringOwners[id], workload == nil || owner.workload == workload else { continue }
            var totals = ProcessTotals(id: id, parent: owner.parent, name: owner.name, cwd: owner.cwd,
                                       workload: owner.workload, live: entries[id] != nil, cpuNs: 0, reapedNs: 0,
                                       memMax: 0, writtenBytes: 0, readBytes: 0, gpuNs: 0)
            var any = false
            for point in ring where point.ts > since {
                let fraction = intervalFraction(end: point.ts, elapsed: point.elapsed, from: since, to: until)
                guard fraction > 0 else { continue }
                any = true
                totals.cpuNs &+= scaledCounter(point.usage.cpuNs, by: fraction)
                totals.reapedNs &+= scaledCounter(point.usage.reapedNs, by: fraction)
                totals.memMax = max(totals.memMax, point.usage.memBytes)
                totals.writtenBytes &+= scaledCounter(point.usage.writtenBytes, by: fraction)
                totals.readBytes &+= scaledCounter(point.usage.readBytes, by: fraction)
                totals.gpuNs &+= scaledCounter(point.usage.gpuNs, by: fraction)
            }
            if !any, totals.live, let last = ring.last(where: { $0.ts <= until }) {
                any = true
                totals.memMax = last.usage.memBytes
            }
            if any { out.append(totals) }
        }
        return out
    }

    /// Every live process: pid, name, workload, executable, and the cwd as last read (🎯T7.7).
    public func liveProcesses() -> [(pid: Int32, name: String, workload: String, exe: String, cwd: String, cwdReadAt: Double)] {
        entries.values.filter { !$0.zombie }.map { ($0.id.pid, $0.displayName, $0.workload, $0.facts.exe, $0.facts.cwd, $0.cwdReadAt) }
    }

    /// The workload of a pid the ledger has not seen yet: attribute it and its unseen ancestors now,
    /// the same way a tick would, without adding them to the table.
    public func resolve(pid: Int32, source: ProcessSource) -> String? {
        if let key = workloadKey(pid: pid) { return key }
        guard let listed = source.list() else { return nil }
        let byPid = Dictionary(listed.map { ($0.pid, $0) }, uniquingKeysWith: { first, _ in first })
        var chain: [KernelProc] = []
        var cursor = byPid[pid]
        var known: Entry?
        while let proc = cursor, chain.count < LedgerLimits.maxChain {
            if let entry = entries[ProcID(pid: proc.pid, startUs: proc.startUs)] {
                known = entry
                break
            }
            chain.append(proc)
            guard proc.ppid > 0, proc.ppid != proc.pid else { break }
            cursor = byPid[proc.ppid]
        }
        guard !chain.isEmpty else { return known?.workload }
        var parent: AttributionInput.Relative? = known.map {
            AttributionInput.Relative(pid: $0.id.pid, names: $0.names, workload: $0.workloadRef, jobTag: $0.jobTag)
        }
        var result: Attribution?
        for proc in chain.reversed() {
            let entry = Entry(proc: proc, parent: nil, facts: source.facts(proc), now: 0, fresh: false)
            let input = AttributionInput(pid: proc.pid, startUs: proc.startUs, names: entry.names,
                                         displayName: entry.displayName, exe: entry.facts.exe,
                                         stamps: entry.facts.stamps, parent: parent, responsible: nil)
            let attributed = Attributor.attribute(input, config: config)
            result = attributed
            parent = AttributionInput.Relative(pid: proc.pid, names: entry.names, workload: attributed.workload,
                                               jobTag: attributed.jobTag)
        }
        return result?.workload.key
    }

    public func workloadRing(_ key: String) -> [WorkloadPoint] {
        workloads[key]?.ring ?? []
    }
}

/// Section 7.2 of docs/design.md.
public enum WorkloadKey {
    static let allowed = Set("ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._@-")
    static let maxID = 160

    /// A name made safe to be the id part of a key: anything else becomes `_`.
    public static func sanitize(_ name: String) -> String {
        let cleaned = String(name.prefix(maxID).map { allowed.contains($0) ? $0 : "_" })
        return cleaned.isEmpty ? "_" : cleaned
    }
}
