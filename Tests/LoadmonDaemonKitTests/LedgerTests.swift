// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// A kernel that reaps the way Darwin does: when a process is reaped, its own CPU
/// plus everything it had reaped is added to its reaper's child counter.
final class FakeKernel: ProcessSource {
    struct Proc {
        var proc: KernelProc
        var own: UInt64 = 0
        var child: UInt64 = 0
        var mem: UInt64 = 0
        var written: UInt64 = 0
        var readable = true
    }

    var procs: [Int32: Proc] = [:]
    var facts: [Int32: ProcFacts] = [:]
    var listingFailed = false
    /// Pids that `usage` reports as gone even though `list` still shows them.
    var reapBetweenListAndRead: Set<Int32> = []
    var clock: UInt64 = 1_000_000_000_000
    private(set) var burnt: UInt64 = 0

    @discardableResult
    func spawn(_ pid: Int32, parent: Int32, name: String = "proc", uid: UInt32 = 501) -> Int32 {
        clock += 1
        procs[pid] = Proc(proc: KernelProc(pid: pid, ppid: parent, uid: uid, startUs: clock, kname: name))
        return pid
    }

    func burn(_ pid: Int32, _ ns: UInt64) {
        procs[pid]!.own += ns
        burnt += ns
    }

    /// Exits and is reaped at once by its current kernel parent. Children are re-parented to pid 1.
    func exitAndReap(_ pid: Int32) {
        guard let dead = procs.removeValue(forKey: pid) else { return }
        let parent = dead.proc.ppid
        if procs[parent] != nil {
            procs[parent]!.child += dead.own + dead.child
        }
        for (other, var proc) in procs where proc.proc.ppid == pid {
            proc.proc.ppid = 1
            procs[other] = proc
        }
    }

    func zombify(_ pid: Int32) {
        procs[pid]!.proc.zombie = true
    }

    func list() -> [KernelProc]? { listingFailed ? nil : procs.values.map(\.proc) }

    func usage(_ pid: Int32) -> ProcUsage? {
        if reapBetweenListAndRead.contains(pid) {
            reapBetweenListAndRead.remove(pid)
            exitAndReap(pid)
            return nil
        }
        guard let proc = procs[pid], proc.readable else { return nil }
        return ProcUsage(ownNs: proc.own, childNs: proc.child, footprint: proc.mem, readBytes: 0, writtenBytes: proc.written)
    }

    func facts(_ proc: KernelProc) -> ProcFacts { facts[proc.pid] ?? ProcFacts(exe: "/bin/\(proc.kname)") }

    func cwd(_ pid: Int32) -> String? { nil }
}

/// Drives a ledger tick by tick and adds up what it attributed.
final class Harness {
    let kernel = FakeKernel()
    let ledger = Ledger()
    var now = 1_000_000.0
    var counted: UInt64 = 0
    var byPid: [Int32: (own: UInt64, reaped: UInt64)] = [:]

    init() {
        kernel.spawn(1, parent: 0, name: "launchd")
    }

    @discardableResult
    func tick() -> LedgerTick {
        now += 5
        // Processes started since the previous tick must look fresh.
        let result = ledger.tick(now: now, elapsed: 5, source: kernel)!
        for process in result.processes {
            counted += process.usage.cpuNs + process.usage.reapedNs
            var row = byPid[process.id.pid] ?? (0, 0)
            row.own += process.usage.cpuNs
            row.reaped += process.usage.reapedNs
            byPid[process.id.pid] = row
        }
        return result
    }

    /// Spawns so the kernel start time is after the previous tick.
    @discardableResult
    func spawn(_ pid: Int32, parent: Int32, name: String = "proc") -> Int32 {
        kernel.clock = UInt64((now + 1) * 1e6) + UInt64(pid)
        return kernel.spawn(pid, parent: parent, name: name)
    }
}

let ms: UInt64 = 1_000_000

@Test func minuteSlicesConserveAllCountersAndKeepGauges() {
    var acc = MinuteAcc()
    let usage = TickUsage(cpuNs: 190_000_000_000, reapedNs: 95_000_000_000, memBytes: 128 << 20,
                          readBytes: 190 << 20, writtenBytes: 380 << 20, gpuNs: 95_000_000_000,
                          netBytes: 570 << 20)
    acc.add(usage, elapsed: 190, at: 195, procs: 3)
    let slices = [60.0, 120, 180, 240].map { acc.take(until: $0) }
    #expect(slices.map(\.cpuNs) == [55, 60, 60, 15].map { UInt64($0) * 1_000_000_000 })
    #expect(slices.reduce(0) { $0 + $1.cpuNs } == usage.cpuNs)
    #expect(slices.reduce(0) { $0 + $1.reapedNs } == usage.reapedNs)
    #expect(slices.reduce(0) { $0 + $1.readBytes } == usage.readBytes)
    #expect(slices.reduce(0) { $0 + $1.writtenBytes } == usage.writtenBytes)
    #expect(slices.reduce(0) { $0 + $1.gpuNs } == usage.gpuNs)
    #expect(slices.reduce(0) { $0 + $1.netBytes } == usage.netBytes)
    // Counters above are the whole 190s. Memory, the proc count and the peak are levels:
    // they hold only for the last minute of awake time, which is the third and fourth slices.
    #expect(slices.map(\.memMax) == [0, 0, usage.memBytes, usage.memBytes])
    #expect(slices.map(\.procs) == [0, 0, 3, 3])
    #expect(slices.map(\.peakMilliCores) == [0, 0, 1500, 1500])
    #expect(slices.map(\.levelObserved) == [false, false, true, true])
    #expect(slices.reduce(0) { $0 + $1.memMBSeconds } == 128 * LedgerLimits.levelHoldSeconds)
    #expect(acc.isEmpty)
}

@Test func ringWindowsClipEveryCounterAtBothEdges() throws {
    let kernel = FakeKernel()
    kernel.spawn(42, parent: 1)
    kernel.procs[42]!.mem = 128 << 20
    let ledger = Ledger()
    _ = ledger.tick(now: 0, elapsed: 5, source: kernel, gpu: [42: 0], net: [42: 0])
    kernel.burn(42, 75_000_000_000)
    kernel.procs[42]!.child = 75_000_000_000
    kernel.procs[42]!.written = 75 << 20
    _ = ledger.tick(now: 75, elapsed: 75, source: kernel, gpu: [42: 75_000_000_000], net: [42: 75 << 20])
    for from in [0.0, 5.25, 30, 60] {
        let until = 70.0
        let workload = try #require(ledger.workloadTotals(since: from, until: until).first)
        let process = try #require(ledger.processTotals(workload: nil, since: from, until: until).first)
        let seconds = until - from
        #expect(abs(Double(workload.cpuNs) / 1e9 - 2 * seconds) < 1e-8)
        #expect(abs(Double(process.cpuNs) / 1e9 - seconds) < 1e-8)
        #expect(process.reapedNs == process.cpuNs)
        #expect(process.gpuNs == process.cpuNs)
        #expect(workload.gpuNs == process.cpuNs)
        #expect(workload.writtenBytes == process.writtenBytes)
        #expect(workload.netBytes == process.writtenBytes)
        #expect(abs(Double(process.writtenBytes) - seconds * Double(1 << 20)) < 1)
        #expect(workload.memMax == 128 << 20)
        #expect(process.memMax == workload.memMax)
        #expect(workload.peakCPUCores == 2)
    }
}

@Test func exitedProcessesAndCoverageRetainEveryMinuteSlice() throws {
    let kernel = FakeKernel()
    kernel.spawn(42, parent: 1)
    let ledger = Ledger()
    _ = ledger.tick(now: 0, elapsed: 5, source: kernel)
    kernel.burn(42, 195_000_000_000)
    kernel.procs[42]!.written = 195 << 20
    _ = ledger.tick(now: 195, elapsed: 195, source: kernel)
    ledger.recordSystem(cpuNs: 195_000_000_000, memBytes: 128 << 20, elapsed: 195)
    kernel.exitAndReap(42)
    _ = ledger.tick(now: 200, elapsed: 5, source: kernel)
    var ended = 0
    for (minute, expected) in [(Int64(0), Int64(60_000)), (60, 60_000), (120, 60_000), (180, 15_000)] {
        let batch = ledger.fold(minute: minute, until: Double(minute + 60))
        let process = try #require(batch.minutes.first)
        #expect(process.cpuMs == expected)
        #expect(process.cpuPeak == 1000)
        #expect(batch.workloadMinutes.first?.cpuMs == expected)
        #expect(batch.ruleMinutes.first { $0.rule == 0 }?.cpuMs == expected)
        #expect(batch.ruleMinutes.filter { $0.rule != 0 }.reduce(0) { $0 + $1.cpuMs } == expected)
        if minute < 180 { #expect(batch.ended.isEmpty) }
        ended += batch.ended.count
    }
    #expect(ended == 1)
}

@Test func cpuOfAProcessSeenWholeIsCountedOnce() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.kernel.burn(10, 300 * ms)
    h.tick()
    h.kernel.burn(10, 200 * ms)
    h.tick()
    #expect(h.counted == 500 * ms)
}

@Test func aChildNeverSeenIsCreditedToItsParent() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.tick()
    // Lives and dies between two ticks.
    h.spawn(11, parent: 10)
    h.kernel.burn(11, 400 * ms)
    h.kernel.exitAndReap(11)
    h.tick()
    #expect(h.counted == 400 * ms)
    #expect(h.byPid[10]?.reaped == 400 * ms)
}

@Test func aChildSeenForPartOfItsLifeIsNotCountedTwice() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.spawn(11, parent: 10)
    h.kernel.burn(11, 100 * ms)
    h.tick()
    h.kernel.burn(11, 250 * ms)
    h.kernel.exitAndReap(11)
    h.tick()
    #expect(h.counted == 350 * ms)
    // The last 250 ms were never sampled on the child, so they arrive as reaped CPU on the parent.
    #expect(h.byPid[10]?.reaped == 250 * ms)
}

@Test func parentAndChildVanishingInTheSameTickCarryToTheGrandparent() {
    // make -> sh -> cc, all sampled, sh and cc exit in one tick.
    let h = Harness()
    h.spawn(10, parent: 1, name: "make")
    h.tick()
    h.spawn(11, parent: 10, name: "sh")
    h.spawn(12, parent: 11, name: "cc")
    h.kernel.burn(11, 10 * ms)
    h.kernel.burn(12, 300 * ms)
    h.tick()
    h.kernel.burn(12, 200 * ms)
    h.kernel.burn(11, 5 * ms)
    h.kernel.exitAndReap(12)
    h.kernel.exitAndReap(11)
    h.tick()
    h.tick()
    #expect(h.counted == 515 * ms)
    // make is credited only the tails nobody sampled: cc's last 200 ms and sh's last 5 ms.
    #expect(h.byPid[10]?.reaped == 205 * ms)
}

@Test func threeLevelsVanishingTogetherLoseNothing() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.spawn(11, parent: 10)
    h.spawn(12, parent: 11)
    h.spawn(13, parent: 12)
    h.tick()
    h.kernel.burn(13, 100 * ms)
    h.kernel.burn(12, 100 * ms)
    h.kernel.burn(11, 100 * ms)
    // An unseen grandchild too.
    h.spawn(14, parent: 13)
    h.kernel.burn(14, 70 * ms)
    h.kernel.exitAndReap(14)
    h.kernel.exitAndReap(13)
    h.kernel.exitAndReap(12)
    h.kernel.exitAndReap(11)
    h.tick()
    h.tick()
    #expect(h.counted == 370 * ms)
    #expect(h.byPid[10]?.reaped == 370 * ms)
}

@Test func anOrphanReapedByLaunchdIsNotCountedTwice() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.spawn(11, parent: 10)
    h.spawn(12, parent: 11)
    h.tick()
    h.kernel.burn(12, 100 * ms)
    h.kernel.exitAndReap(11)
    h.tick()
    h.kernel.burn(12, 50 * ms)
    h.kernel.exitAndReap(12)
    h.tick()
    #expect(h.counted == 150 * ms)
    #expect(h.byPid[10]?.reaped == 0)
    // launchd reaps the orphan and is credited only its unsampled tail.
    #expect(h.byPid[1]?.reaped == 50 * ms)
}

@Test func anOrphanOutlivingItsParentInTheSameTickIsNotCountedTwice() {
    // zsh -> sh -> cc. sh dies, cc outlives it by a moment, and launchd reaps cc,
    // all between two ticks. cc's last known parent is sh, so its credit first travels
    // towards zsh, whose counter never receives it.
    let h = Harness()
    h.spawn(10, parent: 1, name: "zsh")
    h.tick()
    h.spawn(11, parent: 10, name: "sh")
    h.spawn(12, parent: 11, name: "cc")
    h.kernel.burn(11, 10 * ms)
    h.kernel.burn(12, 300 * ms)
    h.tick()
    h.kernel.burn(12, 40 * ms)
    h.kernel.exitAndReap(11)
    h.kernel.exitAndReap(12)
    h.tick()
    // Later genuine work zsh reaps must not be cancelled by the stale credit.
    h.spawn(13, parent: 10)
    h.kernel.burn(13, 500 * ms)
    h.kernel.exitAndReap(13)
    h.tick()
    #expect(h.counted == h.kernel.burnt)
    #expect(h.byPid[1]?.reaped == 40 * ms)
    #expect(h.byPid[10]?.reaped == 500 * ms)
}

@Test func launchdDoesNotTakeACreditItsRealReaperClaims() {
    // make -> sh -> cc all reaped up the chain, while launchd reaps an unrelated
    // child it never saw in the same tick. make keeps its tails; launchd keeps its own.
    let h = Harness()
    h.spawn(10, parent: 1, name: "make")
    h.tick()
    h.spawn(11, parent: 10, name: "sh")
    h.spawn(12, parent: 11, name: "cc")
    h.kernel.burn(12, 300 * ms)
    h.tick()
    h.kernel.burn(12, 200 * ms)
    h.kernel.exitAndReap(12)
    h.kernel.exitAndReap(11)
    h.spawn(20, parent: 1, name: "xpcservice")
    h.kernel.burn(20, 700 * ms)
    h.kernel.exitAndReap(20)
    h.tick()
    #expect(h.counted == h.kernel.burnt)
    #expect(h.byPid[10]?.reaped == 200 * ms)
    #expect(h.byPid[1]?.reaped == 700 * ms)
}

@Test func aChildOfAnUnmeasuredParentIsNotCountedTwiceWhenBothExit() {
    // A measured child under a parent the daemon cannot read (another user's, no probe).
    let h = Harness()
    h.spawn(10, parent: 1, name: "zsh")
    h.tick()
    h.spawn(11, parent: 10, name: "sudo")
    h.kernel.procs[11]!.readable = false
    h.spawn(12, parent: 11, name: "cc")
    h.kernel.burn(12, 300 * ms)
    h.tick()
    h.kernel.burn(12, 60 * ms)
    h.kernel.burn(11, 20 * ms)
    h.kernel.exitAndReap(12)
    h.kernel.exitAndReap(11)
    h.tick()
    // sudo's own 20 ms was never measured and arrives as reaped CPU on zsh, with cc's tail.
    #expect(h.counted == h.kernel.burnt)
    #expect(h.byPid[10]?.reaped == 80 * ms)
}

@Test func aRestartDoesNotDumpAChildsPastOntoItsParent() {
    let h = Harness()
    h.kernel.spawn(10, parent: 1)
    h.kernel.spawn(11, parent: 10)
    // 100 s of CPU before the daemon started.
    h.kernel.burn(11, 100_000 * ms)
    h.tick()
    h.kernel.burn(11, 10_000 * ms)
    h.tick()
    h.kernel.exitAndReap(11)
    h.tick()
    #expect(h.counted == 10_000 * ms)
    #expect(h.byPid[10]?.reaped == 0)
}

@Test func aChildReapedBetweenListingAndReadingIsMatchedInTheSameTick() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.spawn(11, parent: 10)
    h.kernel.burn(11, 100 * ms)
    h.tick()
    h.kernel.burn(11, 40 * ms)
    // Measured after its parent, so the parent's counter has not risen yet on this read.
    h.kernel.reapBetweenListAndRead = [11]
    h.tick()
    h.tick()
    #expect(h.counted == 140 * ms)
}

@Test func aZombieStaysUntilReapedAndItsCPUIsNotLost() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.spawn(11, parent: 10)
    h.kernel.burn(11, 120 * ms)
    h.tick()
    h.kernel.burn(11, 30 * ms)
    h.kernel.zombify(11)
    h.tick()
    #expect(h.ledger.isLive(ProcID(pid: 11, startUs: h.kernel.procs[11]!.proc.startUs)))
    h.tick()
    h.tick()
    h.kernel.exitAndReap(11)
    h.tick()
    #expect(h.counted == 150 * ms)
    #expect(h.byPid[10]?.reaped == 0)
}

@Test func unreadableProcessesHaveIdentityButNoUsage() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.kernel.procs[10]!.readable = false
    h.tick()
    let result = h.tick()
    let row = result.processes.first { $0.id.pid == 10 }
    #expect(row != nil)
    #expect(row?.measured == false)
    #expect(result.unmeasured >= 1)
}

@Test func aReusedPidIsANewProcess() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    let first = ProcID(pid: 10, startUs: h.kernel.procs[10]!.proc.startUs)
    h.kernel.exitAndReap(10)
    h.spawn(10, parent: 1)
    h.kernel.burn(10, 80 * ms)
    h.tick()
    let second = ProcID(pid: 10, startUs: h.kernel.procs[10]!.proc.startUs)
    #expect(first != second)
    #expect(!h.ledger.isLive(first))
    #expect(h.ledger.isLive(second))
    #expect(h.counted == 80 * ms)
}

@Test func theRecordedParentSurvivesReparenting() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.tick()
    h.spawn(11, parent: 10)
    h.spawn(12, parent: 11)
    h.tick()
    h.kernel.exitAndReap(11)
    let result = h.tick()
    let grandchild = result.processes.first { $0.id.pid == 12 }!
    #expect(grandchild.parent?.pid == 11)
    // For display, a parent that has gone is no parent.
    #expect(grandchild.parentPid == 0)
}

@Test func aMinuteFoldStoresNotableProcessesWithTheirAncestors() {
    let h = Harness()
    h.spawn(10, parent: 1, name: "make")
    h.spawn(11, parent: 10, name: "cc")
    h.spawn(12, parent: 10, name: "idle")
    h.tick()
    h.kernel.burn(11, 150 * ms)
    h.kernel.burn(12, 1 * ms)
    h.tick()
    let batch = h.ledger.fold(minute: 0)
    let names = Set(batch.procs.map(\.name))
    #expect(names.contains("cc"))
    #expect(names.contains("make"))
    #expect(!names.contains("idle"))
    #expect(batch.minutes.count == 1)
    #expect(batch.minutes.first?.cpuMs == 150)
    let cc = batch.procs.first { $0.name == "cc" }!
    let make = batch.procs.first { $0.name == "make" }!
    #expect(cc.parentID == make.id)
    // A parent row comes before its child so the foreign key holds inside the transaction.
    #expect(batch.procs.firstIndex { $0.name == "make" }! < batch.procs.firstIndex { $0.name == "cc" }!)
    #expect(!batch.workloads.isEmpty)

    // Exited processes with a row are closed at the next fold.
    h.kernel.exitAndReap(11)
    h.tick()
    let next = h.ledger.fold(minute: 60)
    #expect(next.ended.contains { $0.id == cc.id })
    #expect(!next.procs.contains { $0.name == "cc" })
}

@Test func memoryIsNotableOnceAndAgainOnlyAfterATenPercentMove() {
    let h = Harness()
    h.spawn(10, parent: 1)
    h.kernel.procs[10]!.mem = 100 << 20
    h.tick()
    h.tick()
    #expect(h.ledger.fold(minute: 0).minutes.count == 1)
    h.tick()
    #expect(h.ledger.fold(minute: 60).minutes.isEmpty)
    h.kernel.procs[10]!.mem = 120 << 20
    h.tick()
    #expect(h.ledger.fold(minute: 120).minutes.count == 1)
}

@Test func argumentParsingKeepsOnlyAllowListedValues() {
    var block = Data()
    var argc = Int32(4)
    block.append(Data(bytes: &argc, count: 4))
    func add(_ text: String) { block.append(Data(text.utf8)); block.append(0) }
    add("/opt/homebrew/bin/python3.13")
    block.append(contentsOf: [0, 0, 0])
    add("python3")
    add("/opt/homebrew/bin/supervisord")
    add("-c")
    add("CANARY_ARGUMENT_9d1f")
    add("PATH=/usr/bin")
    add("SECRET_TOKEN=CANARY_VALUE_4c2e")
    add("T3CODE_THREAD_ID=7506a10e-3d28-4a8b-9d57-e6599b2561d7")
    add("LOADMON_OWNER=test:cal")
    block.append(0)
    let parsed = block.withUnsafeBytes { KernelProbe.parseArguments($0, kname: "Python") }
    #expect(parsed?.invoked == "python3.13")
    #expect(parsed?.script == "supervisord")
    #expect(parsed?.stamps["T3CODE_THREAD_ID"] == "7506a10e-3d28-4a8b-9d57-e6599b2561d7")
    #expect(parsed?.stamps["LOADMON_OWNER"] == "test:cal")
    #expect(parsed?.stamps.count == 2)
    let everything = String(describing: parsed as Any)
    #expect(!everything.contains("CANARY"))
}

@Test func argumentParsingSurvivesTruncatedBlocks() {
    var block = Data()
    var argc = Int32(9)
    block.append(Data(bytes: &argc, count: 4))
    block.append(Data("/bin/sh".utf8))
    for cut in 0...block.count {
        let piece = block.prefix(cut)
        _ = piece.withUnsafeBytes { KernelProbe.parseArguments($0, kname: "sh") }
    }
}

@Test func workloadKeysAreSanitised() {
    #expect(WorkloadKey.sanitize("Google Chrome") == "Google_Chrome")
    #expect(WorkloadKey.sanitize("a/b:c") == "a_b_c")
    #expect(WorkloadKey.sanitize("") == "_")
}

@Test func nettopRowSplitsThePidFromTheTruncatedName() {
    let row = parseNettop("Google Chrome H.4242,1024,2048,")
    #expect(row?.pid == 4242)
    #expect(row?.name == "Google Chrome H")
    #expect(row?.rx == 1024)
    #expect(row?.tx == 2048)
    #expect(parseNettop("time,bytes_in,bytes_out") == nil)
}

@Test func aOneShotNettopReplyReplacesTheCounters() {
    let net = NettopCounters()
    net.ingest(snapshot: [",bytes_in,bytes_out,", "remoted.582,58348,10491,", "apsd.605,261114,754591,", "garbage", ""])
    let first = net.snapshot()
    #expect(first.at > 0)
    #expect(first.rows[582]?.rx == 58348 && first.rows[605]?.tx == 754591 && first.rows[605]?.name == "apsd")
    // The next reply replaces the set: a process that has gone drops out.
    net.ingest(snapshot: [",bytes_in,bytes_out,", "apsd.605,300000,800000,"])
    #expect(net.snapshot().rows.keys.sorted() == [605])
    // An empty or failed reply keeps the last good one.
    net.ingest(snapshot: [",bytes_in,bytes_out,"])
    #expect(net.snapshot().rows[605]?.rx == 300000)
    #expect(NettopCounters.snapshotArguments.contains("-L") && NettopCounters.snapshotArguments.contains("1"))
}

@Test func aCumulativeCounterResetDoesNotInventActivity() {
    let harness = Harness()
    let worker = harness.spawn(42, parent: 1)
    harness.tick()
    harness.kernel.burn(worker, 800 * ms)
    harness.tick()

    harness.kernel.procs[worker]!.own = 100 * ms
    #expect(harness.tick().measuredCPUNs == 0)
    harness.kernel.burn(worker, 150 * ms)
    #expect(harness.tick().measuredCPUNs == 150 * ms)
}

@Test func aMemoryStepAtTheRingThresholdIsRecorded() throws {
    let harness = Harness()
    let worker = harness.spawn(42, parent: 1)
    harness.kernel.procs[worker]!.mem = LedgerLimits.ringMemStepBytes
    let tick = harness.tick()
    let id = try #require(tick.processes.first { $0.id.pid == worker }?.id)

    harness.kernel.procs[worker]!.mem *= 2
    harness.tick()
    #expect(harness.ledger.ring(id).map(\.usage.memBytes) == [1 << 20, 2 << 20])
}

@Test func workloadRingIncludesReapedCPUThatWasNeverSeen() throws {
    let harness = Harness()
    let parent = harness.spawn(42, parent: 1)
    harness.tick()
    let child = harness.spawn(43, parent: parent)
    harness.kernel.burn(child, 800 * ms)
    harness.kernel.exitAndReap(child)

    let tick = harness.tick()
    let key = try #require(tick.processes.first { $0.id.pid == parent }?.workload)
    #expect(harness.ledger.workloadRing(key).last?.cpuNs == 800 * ms)
}

@Test func aZombieReapedAfterListingDoesNotDoubleCountItsCPU() {
    let h = Harness()
    let parent = h.spawn(42, parent: 1)
    h.tick()
    let child = h.spawn(43, parent: parent)
    h.kernel.burn(child, 120 * ms)
    h.tick()
    h.kernel.zombify(child)
    // The listing still has the zombie. Its parent has already collected it by the first usage read.
    h.kernel.procs[parent]!.child = 120 * ms
    h.kernel.procs[child]!.readable = false
    #expect(h.tick().measuredCPUNs == 0)

    h.kernel.procs.removeValue(forKey: child)
    h.kernel.procs[parent]!.child += 40 * ms
    #expect(h.tick().measuredCPUNs == 40 * ms)
}

@Test func endedAgentsReleaseIDsWhileOrdinaryWorkloadsKeepThem() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-agent-\(UUID())")
    let db = try Database(path: root.appendingPathComponent("loadmon.sqlite").path)
    defer { db.close(); try? FileManager.default.removeItem(at: root) }
    let h = Harness()
    h.tick()
    let agent = h.spawn(42, parent: 1, name: "codex")
    let tool = h.spawn(43, parent: 1, name: "tool")
    h.kernel.burn(agent, 500 * ms)
    h.kernel.burn(tool, 500 * ms)
    let live = h.tick()
    let agentKey = try #require(live.processes.first { $0.id.pid == agent }?.workload)
    let toolKey = try #require(live.processes.first { $0.id.pid == tool }?.workload)
    let initial = h.ledger.fold(minute: Int64(h.now))
    let agentRow = try #require(initial.workloads.first { $0.key == agentKey })
    try db.writeMinute(samples: [], batch: initial)
    #expect(try db.seed().workloads[agentKey] == agentRow.id)
    h.kernel.exitAndReap(agent)
    h.kernel.exitAndReap(tool)
    h.tick()
    h.now += LedgerLimits.ringSeconds + 60
    h.tick()
    let ended = h.ledger.fold(minute: Int64(h.now))
    #expect(ended.workloadsEnded.contains { $0.id == agentRow.id })
    #expect(h.ledger.workloadView(agentKey) == nil)

    // The private ID cache is the retained allocation this regression protects.
    let ids = try #require(Mirror(reflecting: h.ledger).descendant("workloadIDs") as? [String: Int64])
    #expect(ids[agentKey] == nil)
    #expect(ids[toolKey] != nil)

    try db.writeMinute(samples: [], batch: ended)
    #expect(db.workloadExists(agentKey))
    #expect(try db.seed().workloads[agentKey] == nil)
    #expect(try db.seed().workloads[toolKey] != nil)
}
