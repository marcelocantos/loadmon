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
    public var usage: TickUsage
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

    mutating func add(_ usage: TickUsage, elapsed: Double) {
        cpuNs &+= usage.cpuNs
        reapedNs &+= usage.reapedNs
        readBytes &+= usage.readBytes
        writtenBytes &+= usage.writtenBytes
        gpuNs &+= usage.gpuNs
        netBytes &+= usage.netBytes
        memMax = max(memMax, usage.memBytes)
        if elapsed > 0 {
            let cores = Double(usage.cpuNs &+ usage.reapedNs) / (elapsed * 1e9)
            peakMilliCores = max(peakMilliCores, Int64((cores * 1000).rounded()))
        }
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
    let firstSeen: Double
    var ticksSeen = 0
    var cwdReadAt: Double
    var zombie: Bool
    var tdev: Int32
    var tpgid: Int32
    var pgid: Int32
    /// Started after the previous tick, so its whole life is inside this tick.
    let fresh: Bool

    var measured = false
    var ownTotal: UInt64 = 0
    var childTotal: UInt64 = 0
    var readTotal: UInt64 = 0
    var writtenTotal: UInt64 = 0
    var gpuTotal: UInt64?
    var netTotal: UInt64?
    var pending: [(amount: UInt64, at: Double)] = []
    var usage = TickUsage()
    var minute = MinuteAcc()
    var dbID: Int64?
    var storedMemMB: Int64?
    var endedAt: Double?

    var lastTotal: UInt64 { ownTotal &+ childTotal }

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
}

public struct LedgerTick: Sendable {
    public var ts: Double
    public var elapsed: Double
    public var processes: [LiveProcess]
    public var measuredCPUNs: UInt64
    public var unmeasured: Int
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

public struct FoldBatch: Sendable {
    public var minute: Int64
    public var workloads: [WorkloadRow] = []
    public var procs: [ProcRow] = []
    public var minutes: [ProcMinuteRow] = []
    public var ended: [(id: Int64, at: Int64)] = []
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
    public static let pendingSeconds = 60.0
    public static let ringSeconds = 3600.0
    public static let ringMemStepBytes: UInt64 = 1 << 20
    public static let cwdRefreshSeconds = 60.0
    public static let factTicks = 3
    public static let maxChain = 64
    public static let notableCPUNs: UInt64 = 100_000_000
    public static let notableIOBytes: UInt64 = 1 << 20
    public static let notableNetBytes: UInt64 = 1 << 20
    public static let notableMemBytes: UInt64 = 64 << 20
    public static let notableMemChange = 0.10
}

/// The process table. Pure given a `ProcessSource`: no clock and no files.
/// Section 6 of docs/design.md. Not thread-safe; the daemon serialises calls.
public final class Ledger {
    private var entries: [ProcID: Entry] = [:]
    /// Gone from the kernel, waiting for the next fold to write their last minute.
    private var exited: [ProcID: Entry] = [:]
    private var rings: [ProcID: [RingPoint]] = [:]
    private var previousTick: Double?
    private var openFromDB: [ProcID: Int64]
    private var nextProcID: Int64
    private var workloadIDs: [String: Int64]
    private var nextWorkloadID: Int64
    private var pendingEnded: [(id: Int64, at: Int64)] = []

    public init(seed: LedgerSeed = LedgerSeed()) {
        openFromDB = seed.openProcs
        nextProcID = seed.nextProcID
        workloadIDs = seed.workloads
        nextWorkloadID = seed.nextWorkloadID
    }

    public func tick(
        now: Double,
        elapsed: Double,
        source: ProcessSource,
        gpu: [Int32: UInt64] = [:],
        net: [Int32: UInt64]? = nil
    ) -> LedgerTick {
        // 1. List. Ascending start time, so a parent is recorded before its child.
        let listed = source.list().sorted { ProcID(pid: $0.pid, startUs: $0.startUs) < ProcID(pid: $1.pid, startUs: $1.startUs) }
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
                if entry.ticksSeen < LedgerLimits.factTicks || entry.kname != proc.kname {
                    entry.kname = proc.kname
                    let facts = source.facts(proc)
                    if facts != entry.facts {
                        entry.facts = facts
                        entry.workload = Ledger.stubWorkload(entry)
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
                entry.workload = Ledger.stubWorkload(entry)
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
            var usage = TickUsage()
            let first = !entry.measured
            if let reading = source.usage(proc.pid) {
                if first {
                    if entry.fresh, entry.ticksSeen == 1 {
                        usage.cpuNs = reading.ownNs
                        usage.reapedDelta = reading.childNs
                        usage.readBytes = reading.readBytes
                        usage.writtenBytes = reading.writtenBytes
                    }
                    entry.measured = true
                } else {
                    usage.cpuNs = Ledger.rise(reading.ownNs, from: entry.ownTotal)
                    usage.reapedDelta = Ledger.rise(reading.childNs, from: entry.childTotal)
                    usage.readBytes = Ledger.rise(reading.readBytes, from: entry.readTotal)
                    usage.writtenBytes = Ledger.rise(reading.writtenBytes, from: entry.writtenTotal)
                }
                entry.ownTotal = reading.ownNs
                entry.childTotal = reading.childNs
                entry.readTotal = reading.readBytes
                entry.writtenTotal = reading.writtenBytes
                usage.memBytes = reading.footprint
            } else if entry.measured, !proc.zombie {
                // Reaped between the listing and this read.
                failed.append(id)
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
        var carried: [ProcID: UInt64] = [:]
        for child in vanished {
            let carry = child.lastTotal
                &+ child.pending.reduce(0) { $0 &+ $1.amount }
                &+ carried[child.id, default: 0]
            guard child.measured, child.kparent > 0,
                  let reaper = reaperOf(child, live: currentByPid, vanished: vanished)
            else { continue }
            if vanishedIDs.contains(reaper) {
                carried[reaper, default: 0] &+= carry
            } else if let parent = entries[reaper], parent.measured {
                parent.pending.append((carry, now))
            }
        }

        // 5. Match pending credit against each live process's reaped-children rise.
        for proc in listed {
            let id = ProcID(pid: proc.pid, startUs: proc.startUs)
            guard !vanishedIDs.contains(id), let entry = entries[id] else { continue }
            var rise = entry.usage.reapedDelta
            var reaped = rise
            var index = 0
            while rise > 0, index < entry.pending.count {
                let take = min(rise, entry.pending[index].amount)
                entry.pending[index].amount -= take
                rise -= take
                reaped -= take
                if entry.pending[index].amount == 0 { index += 1 }
            }
            entry.pending.removeFirst(index)
            entry.usage.reapedNs = reaped
            // 6. Unmatched credit expires.
            entry.pending.removeAll { now - $0.at > LedgerLimits.pendingSeconds }
        }

        for entry in vanished {
            entries.removeValue(forKey: entry.id)
            entry.endedAt = now
            exited[entry.id] = entry
        }

        // Rings and minute totals.
        var out: [LiveProcess] = []
        out.reserveCapacity(entries.count)
        var measuredCPU: UInt64 = 0
        var unmeasured = 0
        for proc in listed {
            let id = ProcID(pid: proc.pid, startUs: proc.startUs)
            guard let entry = entries[id] else { continue }
            let usage = entry.usage
            entry.minute.add(usage, elapsed: elapsed)
            if entry.measured {
                measuredCPU &+= usage.cpuNs &+ usage.reapedNs
                appendRing(id, usage: usage, at: now)
            } else {
                unmeasured += 1
            }
            let parentPid = entry.parent.flatMap { entries[$0] != nil ? $0.pid : nil } ?? 0
            out.append(LiveProcess(
                id: id,
                parentPid: parentPid,
                parent: entry.parent,
                uid: entry.uid,
                name: entry.displayName,
                exe: entry.facts.exe,
                cwd: entry.facts.cwd,
                workload: entry.workload,
                measured: entry.measured,
                firstSeen: entry.firstSeen,
                usage: usage
            ))
        }
        trimRings(now: now)
        previousTick = now
        return LedgerTick(ts: now, elapsed: elapsed, processes: out, measuredCPUNs: measuredCPU, unmeasured: unmeasured)
    }

    /// Closes the minute: notable processes get a row, exited ones are written as ended.
    public func fold(minute: Int64) -> FoldBatch {
        var batch = FoldBatch(minute: minute)
        batch.ended = pendingEnded
        pendingEnded = []
        let all = Array(entries.values) + Array(exited.values)
        for entry in all.sorted(by: { $0.id < $1.id }) {
            let acc = entry.minute
            entry.minute = MinuteAcc()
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
        for entry in exited.values {
            if let dbID = entry.dbID, let ended = entry.endedAt { batch.ended.append((dbID, Int64(ended))) }
        }
        exited.removeAll()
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

    /// Phase 1 attribution: every process is its own service, named after its program.
    static func stubWorkload(_ entry: Entry) -> String {
        "svc:" + WorkloadKey.sanitize(entry.displayName)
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

    private func appendRing(_ id: ProcID, usage: TickUsage, at now: Double) {
        var ring = rings[id] ?? []
        let memMoved = ring.last.map { last -> Bool in
            let delta = last.usage.memBytes > usage.memBytes ? last.usage.memBytes - usage.memBytes : usage.memBytes - last.usage.memBytes
            return delta >= LedgerLimits.ringMemStepBytes
        } ?? (usage.memBytes > 0)
        guard usage.isActive || memMoved else { return }
        ring.append(RingPoint(ts: now, usage: usage))
        rings[id] = ring
    }

    private func trimRings(now: Double) {
        let horizon = now - LedgerLimits.ringSeconds
        for (id, ring) in rings {
            guard let first = ring.first, first.ts < horizon else { continue }
            let kept = ring.drop { $0.ts < horizon }
            if kept.isEmpty {
                rings.removeValue(forKey: id)
            } else {
                rings[id] = Array(kept)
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
            firstSeen: Int64(entry.firstSeen)
        ))
        return id
    }

    private func workloadRow(_ entry: Entry, batch: inout FoldBatch) -> Int64 {
        if let id = workloadIDs[entry.workload] { return id }
        let id = nextWorkloadID
        nextWorkloadID += 1
        workloadIDs[entry.workload] = id
        let kind = String(entry.workload.prefix { $0 != ":" })
        batch.workloads.append(WorkloadRow(
            id: id,
            key: entry.workload,
            kind: kind,
            rule: 8,
            title: entry.displayName,
            firstSeen: Int64(entry.firstSeen)
        ))
        return id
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
