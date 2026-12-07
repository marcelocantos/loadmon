// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// A kernel whose process list can be made to hang, as `sysctl kern.proc.all` did for five
/// minutes on 2026-12-02 (🎯T31).
final class HangingKernel: ProcessSource, @unchecked Sendable {
    let inner: FakeKernel
    private let lock = NSLock()
    private var gate: DispatchSemaphore?
    private(set) var listCalls = 0
    private(set) var readsDuringHang = 0

    init(_ inner: FakeKernel) { self.inner = inner }

    /// The next listing waits until `release`.
    func hang() {
        lock.lock()
        gate = DispatchSemaphore(value: 0)
        lock.unlock()
    }

    func release() {
        lock.lock()
        let gate = self.gate
        self.gate = nil
        lock.unlock()
        gate?.signal()
    }

    func list() -> [KernelProc]? {
        lock.lock()
        listCalls += 1
        let gate = self.gate
        lock.unlock()
        gate?.wait()
        return inner.list()
    }

    func usage(_ pid: Int32) -> ProcUsage? { inner.usage(pid) }
    func facts(_ proc: KernelProc) -> ProcFacts { inner.facts(proc) }
    func cwd(_ pid: Int32) -> String? { inner.cwd(pid) }
}

private func object(_ api: DaemonAPI, _ target: String) throws -> [String: Any] {
    let reply = api.reply(method: "GET", target: target, now: Date().timeIntervalSince1970)
    return try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
}

/// Acceptance 1 and 2 of 🎯T31: a hung process list costs the tick a bounded wait, the system
/// is still sampled, the API answers while the reads are stuck, only one read is outstanding,
/// and the block is reported while it lasts and after it ends.
@Test func aHungProcessListLeavesTheSystemSampledAndTheAPIAnswering() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let kernel = HangingKernel(fixture.kernel)
    let wait = 0.2
    fixture.daemon.processWatch.waitSeconds = wait
    let api = DaemonAPI(daemon: fixture.daemon, disk: { nil })
    func tick(_ offset: UInt64) {
        let reading = SystemReading(mono: offset * 1_000_000_000, cpuBusy: 0, cpuTotal: 0,
                                    gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0, diskWriteTime: 0,
                                    diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                    netIface: "", linkMbps: 0, wifi: false)
        fixture.daemon.tick(reading: reading, now: fixture.start + Double(offset), source: kernel)
    }

    tick(0)
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    tick(5)
    let before = fixture.daemon.snapshot()
    let process = try #require(before.processes.values.first)
    #expect(try object(api, "/v1/health")["process_list"].flatMap { $0 as? [String: Any] }?["blocked"] as? Bool == false)

    // The list hangs. The tick waits about `wait`, then samples the system without it.
    kernel.hang()
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    let started = Date()
    tick(10)
    let took = Date().timeIntervalSince(started)
    #expect(took >= wait && took < wait + 2)
    let blocked = fixture.daemon.snapshot()
    #expect(blocked.tickAt == fixture.start + 10)
    #expect(blocked.processList.blockedSince == fixture.start + 10)
    #expect(blocked.processes[process.id] != nil)

    // Readers that take the ledger lock answer while the kernel read is stuck.
    let reading = Date()
    _ = fixture.daemon.workloadTotals(since: fixture.start)
    _ = fixture.daemon.workloadView(process.workload)
    #expect(fixture.daemon.resolve(pid: fixture.pid) == process.workload)
    let health = try object(api, "/v1/health")
    let pressure = try object(api, "/v1/pressure")
    #expect(Date().timeIntervalSince(reading) < 1)
    let reported = try #require(health["process_list"] as? [String: Any])
    #expect(reported["blocked"] as? Bool == true)
    #expect((reported["blocked_since"] as? NSNumber)?.doubleValue == fixture.start + 10)
    #expect((pressure["process_list"] as? [String: Any])?["blocked"] as? Bool == true)

    // Later ticks do not wait again and start no second read.
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    let again = Date()
    tick(15)
    #expect(Date().timeIntervalSince(again) < wait)
    #expect(fixture.daemon.snapshot().tickAt == fixture.start + 15)
    #expect(kernel.listCalls == 3)

    // The list answers. The next tick takes it, over the whole span since the last one.
    fixture.kernel.burn(fixture.pid, 5_000_000_000)
    kernel.release()
    Thread.sleep(forTimeInterval: 0.1)
    tick(20)
    let after = fixture.daemon.snapshot()
    #expect(after.processList.blockedSince == nil)
    #expect(after.processList.blocks == 1)
    #expect(after.processList.lastBlockAt == fixture.start + 10)
    #expect((after.processList.lastBlockSeconds ?? 0) >= wait)
    #expect(after.elapsed == 15)
    #expect(after.processes[process.id]?.usage.cpuNs == 15_000_000_000)
    let ended = try #require(try object(api, "/v1/health")["process_list"] as? [String: Any])
    #expect(ended["blocked"] as? Bool == false)
    #expect((ended["blocks"] as? NSNumber)?.intValue == 1)
    #expect((ended["last_block_at"] as? NSNumber)?.doubleValue == fixture.start + 10)
}

/// The block is logged when it begins and when it ends, with how long it lasted.
@Test func aProcessListBlockIsLoggedWhenItStartsAndEnds() {
    let lines = LockedLines()
    let watch = ProcessListWatch(waitSeconds: 0.2) { lines.append($0) }
    let gate = DispatchSemaphore(value: 0)
    let at = 1_796_134_036.0
    guard case .blocked(let since) = watch.take(now: at, work: { gate.wait(); return GatheredSource(procs: []) }) else {
        Issue.record("the read should have been blocked")
        return
    }
    #expect(since == at)
    #expect(watch.isBlocked)
    guard case .blocked = watch.take(now: at + 5, work: { Issue.record("a second read started"); return nil }) else {
        Issue.record("still blocked")
        return
    }
    gate.signal()
    Thread.sleep(forTimeInterval: 0.1)
    guard case .listed = watch.take(now: at + 10, work: { nil }) else {
        Issue.record("the read should have answered")
        return
    }
    #expect(!watch.isBlocked)
    #expect(watch.health.blocks == 1)
    #expect(watch.health.lastBlockAt == at)
    let logged = lines.all
    #expect(logged.count == 2)
    #expect(logged.first?.contains("process list blocked: no answer for 0.2 s, since 2026-12-01T") == true)
    #expect(logged.last?.hasPrefix("loadmon: process list blocked for ") == true)
    #expect(logged.last?.hasSuffix(" s from 2026-12-01T14:07:16Z") == true)
}

/// A failed listing is not a block.
@Test func aFailedProcessListIsNotABlock() {
    let watch = ProcessListWatch(waitSeconds: 1) { _ in Issue.record("nothing to log") }
    guard case .failed = watch.take(now: 0, work: { nil }) else {
        Issue.record("a nil listing is a failure")
        return
    }
    #expect(watch.health == ProcessListHealth())
}

/// The ledger's plan names every read its tick makes, so a gathered tick reads nothing under
/// the ledger lock: new processes get facts, known ones after `factTicks` only their cwd.
@Test func gatheredReadsCoverEverythingTheLedgerAsksFor() throws {
    let kernel = FakeKernel()
    let ledger = Ledger()
    kernel.spawn(10, parent: 1, name: "a")
    kernel.spawn(11, parent: 10, name: "b")
    var now = 1_000.0
    for tick in 0..<(LedgerLimits.factTicks + 3) {
        let gathered = try #require(GatheredSource.gather(kernel) { ledger.plannedReads($0, now: now) })
        #expect(ledger.tick(now: now, elapsed: 5, source: gathered) != nil)
        #expect(gathered.misses == 0, "tick \(tick)")
        now += LedgerLimits.cwdRefreshSeconds
        if tick == 1 { kernel.spawn(12, parent: 10, name: "c") }
    }
    // An exec renames a known process: its facts are read again, and planned.
    kernel.procs[11]!.proc.kname = "renamed"
    #expect(ledger.plannedReads(kernel.list()!, now: now).facts == [11])
}

final class LockedLines: @unchecked Sendable {
    private let lock = NSLock()
    private var lines: [String] = []
    func append(_ line: String) {
        lock.lock()
        lines.append(line)
        lock.unlock()
    }
    var all: [String] {
        lock.lock()
        defer { lock.unlock() }
        return lines
    }
}

/// A list that hangs before the first tick ever succeeds is reported too.
@Test func aProcessListHungFromTheStartIsReported() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    let kernel = HangingKernel(fixture.kernel)
    fixture.daemon.processWatch.waitSeconds = 0.1
    kernel.hang()
    defer { kernel.release() }
    let reading = SystemReading(mono: 0, cpuBusy: 0, cpuTotal: 0, gpuDevice: 0, gpuTimeByPid: [:], diskReadTime: 0,
                                diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0, diskDevice: "", netRx: 0, netTx: 0,
                                netIface: "", linkMbps: 0, wifi: false)
    fixture.daemon.tick(reading: reading, now: fixture.start, source: kernel)
    #expect(fixture.daemon.snapshot().processList.blockedSince == fixture.start)
}
