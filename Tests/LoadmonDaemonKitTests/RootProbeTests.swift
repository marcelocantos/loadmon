// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

private final class StubProcessSource: ProcessSource, @unchecked Sendable {
    var procs: [KernelProc] = []
    var usages: [Int32: ProcUsage] = [:]
    var factMap: [Int32: ProcFacts] = [:]
    var cwds: [Int32: String] = [:]
    var factsCalls: [Int32] = []

    func list() -> [KernelProc]? { procs }
    func usage(_ pid: Int32) -> ProcUsage? { usages[pid] }
    func facts(_ proc: KernelProc) -> ProcFacts {
        factsCalls.append(proc.pid)
        return factMap[proc.pid] ?? ProcFacts()
    }
    func cwd(_ pid: Int32) -> String? { cwds[pid] }
}

private func tempSocketPath(_ name: String) -> String {
    // Keep path short for sockaddr_un.sun_path (104 bytes on macOS).
    let dir = "/tmp/lm-probe-\(getpid())-\(UUID().uuidString.prefix(8))"
    try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return "\(dir)/\(name).sock"
}

@Test func rootProbeServesVersionSweepAndCwdOverUnixSocket() throws {
    let path = tempSocketPath("ok")
    defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

    let stub = StubProcessSource()
    stub.usages[10] = ProcUsage(ownNs: 5_000_000_000, childNs: 1_000_000, footprint: 64 << 20, readBytes: 4096, writtenBytes: 8192)
    stub.factMap[10] = ProcFacts(exe: "/System/Library/CoreServices/WindowServer", invoked: "WindowServer", cwd: "/")
    stub.cwds[10] = "/"

    let server = RootProbeServer(socketPath: path, source: stub, version: "0.3.0-test")
    try server.start()
    defer { server.stop() }

    let client = RootProbeClient(socketPath: path, retryInterval: 0, timeoutSeconds: 2)
    defer { client.disconnect() }

    #expect(client.version() == "0.3.0-test")
    #expect(client.isConnected)

    let sweep = try #require(client.sweep(pids: [10, 99], facts: [ProbeFactTarget(pid: 10, kname: "WindowServer")]))
    #expect(sweep.usage?["10"]?.procUsage == stub.usages[10])
    #expect(sweep.usage?["99"] == nil)
    #expect(sweep.facts?["10"]?.exe == "/System/Library/CoreServices/WindowServer")
    #expect(client.cwd(10) == "/")
}

@Test func rootProbeRejectsUnauthorizedPeerUID() throws {
    let path = tempSocketPath("deny")
    defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

    let otherUID = geteuid() &+ 1
    let server = RootProbeServer(socketPath: path, source: StubProcessSource(), version: "0.3.0", allowedUID: otherUID)
    try server.start()
    defer { server.stop() }

    let client = RootProbeClient(socketPath: path, retryInterval: 0, timeoutSeconds: 1)
    defer { client.disconnect() }

    #expect(client.version() == nil)
    #expect(!client.isConnected)
}

@Test func probedSourceTransitionsCleanlyBetweenOfflineAndOnline() throws {
    let path = tempSocketPath("ledger")
    defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

    let myUID: UInt32 = 501
    let ownProc = KernelProc(pid: 100, ppid: 1, uid: myUID, startUs: 1_000_000, kname: "myapp")
    let rootProc = KernelProc(pid: 50, ppid: 1, uid: 0, startUs: 500_000, kname: "WindowServer")

    let local = StubProcessSource()
    local.procs = [rootProc, ownProc]
    local.usages[100] = ProcUsage(ownNs: 1_000_000_000, childNs: 0, footprint: 32 << 20, readBytes: 0, writtenBytes: 0)
    local.factMap[100] = ProcFacts(exe: "/Applications/MyApp.app/Contents/MacOS/MyApp", invoked: "myapp")

    let root = StubProcessSource()
    root.usages[50] = ProcUsage(ownNs: 10_000_000_000, childNs: 0, footprint: 512 << 20, readBytes: 1024, writtenBytes: 2048)
    root.factMap[50] = ProcFacts(exe: "/System/Library/CoreServices/WindowServer", invoked: "WindowServer", cwd: "/")

    let client = RootProbeClient(socketPath: path, retryInterval: 0, timeoutSeconds: 2)
    let source = ProbedProcessSource(local: local, client: client, myUID: myUID)
    let ledger = Ledger()

    // 1. Probe offline: foreign root process stays unmeasured, local process is measured.
    let tick1 = try #require(ledger.tick(now: 100, elapsed: 5, source: source))
    #expect(!source.isConnected)
    #expect(tick1.unmeasured == 1)
    #expect(tick1.processes.first { $0.id.pid == 50 }?.measured == false)
    #expect(tick1.processes.first { $0.id.pid == 100 }?.measured == true)

    // 2. Start the probe: foreign process becomes measured and gains facts & CPU delta.
    let server = RootProbeServer(socketPath: path, source: root, version: "0.3.0")
    try server.start()
    defer { server.stop() }

    let tick2 = try #require(ledger.tick(now: 105, elapsed: 5, source: source))
    #expect(source.isConnected)
    #expect(tick2.unmeasured == 0)
    let ws2 = try #require(tick2.processes.first { $0.id.pid == 50 })
    #expect(ws2.measured)
    #expect(ws2.exe == "/System/Library/CoreServices/WindowServer")

    // Advance CPU on WindowServer and run several ticks; facts stop being polled after factTicks.
    root.usages[50] = ProcUsage(ownNs: 12_500_000_000, childNs: 0, footprint: 520 << 20, readBytes: 1024, writtenBytes: 4096)
    let tick3 = try #require(ledger.tick(now: 110, elapsed: 5, source: source))
    let ws3 = try #require(tick3.processes.first { $0.id.pid == 50 })
    #expect(ws3.usage.cpuNs == 2_500_000_000)
    #expect(ws3.usage.writtenBytes == 2048)

    _ = try #require(ledger.tick(now: 115, elapsed: 5, source: source))
    let callsAfterThree = root.factsCalls.count
    _ = try #require(ledger.tick(now: 120, elapsed: 5, source: source))
    #expect(root.factsCalls.count == callsAfterThree)

    // 3. Stop the probe: daemon falls back cleanly to unmeasured without crashing.
    server.stop()
    client.disconnect()
    _ = try #require(ledger.tick(now: 125, elapsed: 5, source: source))
    #expect(!source.isConnected)
    let tickAfter = try #require(ledger.tick(now: 130, elapsed: 5, source: source))
    #expect(tickAfter.unmeasured == 1)
    #expect(tickAfter.processes.first { $0.id.pid == 50 }?.measured == false)
}

@Test func kernelTaskIsListedOnlyWhileTheProbeMeasuresIt() throws {
    let path = tempSocketPath("kernel")
    defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }

    let myUID: UInt32 = 501
    let kernel = KernelProc(pid: 0, ppid: 0, uid: 0, startUs: 100_000, kname: "kernel_task")
    let local = StubProcessSource()
    local.procs = [
        KernelProc(pid: 1, ppid: 0, uid: 0, startUs: 200_000, kname: "launchd"),
        KernelProc(pid: 100, ppid: 1, uid: myUID, startUs: 1_000_000, kname: "myapp"),
    ]
    local.usages[100] = ProcUsage(ownNs: 0, childNs: 0, footprint: 0, readBytes: 0, writtenBytes: 0)
    let root = StubProcessSource()
    root.usages[1] = ProcUsage(ownNs: 0, childNs: 0, footprint: 0, readBytes: 0, writtenBytes: 0)
    root.usages[0] = ProcUsage(ownNs: 4_000_000_000, childNs: 0, footprint: 0, readBytes: 0, writtenBytes: 0)

    let client = RootProbeClient(socketPath: path, retryInterval: 0, timeoutSeconds: 2)
    let source = ProbedProcessSource(local: local, client: client, myUID: myUID, kernelTask: { kernel })
    let ledger = Ledger()

    // No probe: nothing is added, so the daemon without the helper is unchanged.
    let offline = try #require(ledger.tick(now: 100, elapsed: 5, source: source))
    #expect(!offline.processes.contains { $0.id.pid == 0 })
    #expect(ProbedProcessSource(local: local, myUID: myUID, kernelTask: { kernel }).list()?.contains { $0.pid == 0 } == false)

    let server = RootProbeServer(socketPath: path, source: root, version: "test")
    try server.start()
    defer { server.stop() }
    _ = try #require(ledger.tick(now: 105, elapsed: 5, source: source))
    root.usages[0] = ProcUsage(ownNs: 6_500_000_000, childNs: 0, footprint: 0, readBytes: 0, writtenBytes: 0)
    let online = try #require(ledger.tick(now: 110, elapsed: 5, source: source))
    let task = try #require(online.processes.first { $0.id.pid == 0 })
    #expect(task.measured)
    #expect(task.usage.cpuNs == 2_500_000_000)
    // launchd's parent stays unset: pid 0 is never anyone's recorded parent.
    #expect(online.processes.first { $0.id.pid == 1 }?.parent == nil)

    // A probe that cannot read it leaves it out rather than listing it unmeasured.
    root.usages[0] = nil
    let unread = try #require(ledger.tick(now: 115, elapsed: 5, source: source))
    #expect(!unread.processes.contains { $0.id.pid == 0 })
    #expect(unread.unmeasured == 0)
}
