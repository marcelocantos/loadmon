// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

// Section 19.2 of docs/design.md: the real kernel, read through the real probe.

import Darwin
import Foundation
@testable import LoadmonDaemonKit
import Testing

private let mib: UInt64 = 1 << 20
private let second: UInt64 = 1_000_000_000

/// A running `loadmon-burn` and the lines it has printed.
final class Burn {
    let process = Process()
    private let pipe = Pipe()
    private var lines: [String] = []
    private var partialLine = Data()
    private let lock = NSLock()

    init(_ arguments: [String]) throws {
        process.executableURL = Burn.binary()
        process.arguments = arguments
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        pipe.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let data = handle.availableData
            guard let self, !data.isEmpty else { return }
            self.lock.lock()
            self.partialLine.append(data)
            while let newline = self.partialLine.firstIndex(of: 0x0a) {
                self.lines.append(String(decoding: self.partialLine[..<newline], as: UTF8.self))
                self.partialLine.removeSubrange(...newline)
            }
            self.lock.unlock()
        }
        try process.run()
    }

    var pid: Int32 { process.processIdentifier }

    /// Waits for a line starting with `prefix` and returns it.
    @discardableResult
    func wait(for prefix: String, timeout: Double = 20) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        while true {
            lock.lock()
            let hit = lines.first { $0.hasPrefix(prefix) }
            lock.unlock()
            if let hit { return hit }
            if Date() >= deadline { return nil }
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    func finish() {
        if process.isRunning { process.terminate() }
        process.waitUntilExit()
        pipe.fileHandleForReading.readabilityHandler = nil
    }

    static func binary() -> URL {
        for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
            let candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent("loadmon-burn")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        let repo = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        for configuration in ["debug", "release"] {
            let candidate = repo.appendingPathComponent(".build/\(configuration)/loadmon-burn")
            if FileManager.default.isExecutableFile(atPath: candidate.path) { return candidate }
        }
        return repo.appendingPathComponent(".build/debug/loadmon-burn")
    }
}

/// The "done cpu_ns=… child_ns=…" figures the burn tool reports from getrusage.
func selfReport(_ line: String?) -> (own: Double, children: Double)? {
    guard let line else { return nil }
    var own: Double?
    var children: Double?
    for field in line.split(separator: " ") {
        let pair = field.split(separator: "=")
        guard pair.count == 2, let value = Double(pair[1]) else { continue }
        if pair[0] == "cpu_ns" { own = value / 1e9 }
        if pair[0] == "child_ns" { children = value / 1e9 }
    }
    guard let own, let children else { return nil }
    return (own, children)
}

/// The real kernel, limited to one process and its descendants so a test does not sweep the machine.
final class SubtreeSource: ProcessSource {
    let root: Int32
    let kernel = KernelProbe()

    init(root: Int32) { self.root = root }

    func list() -> [KernelProc]? {
        guard let all = kernel.list() else { return nil }
        var keep: Set<Int32> = [root]
        var grew = true
        while grew {
            grew = false
            for proc in all where !keep.contains(proc.pid) && keep.contains(proc.ppid) {
                keep.insert(proc.pid)
                grew = true
            }
        }
        return all.filter { keep.contains($0.pid) }
    }

    func usage(_ pid: Int32) -> ProcUsage? { kernel.usage(pid) }
    func facts(_ proc: KernelProc) -> ProcFacts { kernel.facts(proc) }
    func cwd(_ pid: Int32) -> String? { kernel.cwd(pid) }
}

@Test func calibrationCPUOfAOneSecondBurn() throws {
    // Burn a fixed CPU budget even when the process is descheduled, then compare
    // the probe to the process's own getrusage to verify the unit conversion.
    let burn = try Burn(["--cpu", "1", "--cpu-seconds", "1", "--seconds", "0", "--hold", "5"])
    defer { burn.finish() }
    let reported = try #require(selfReport(burn.wait(for: "done", timeout: 120)))
    let usage = try #require(KernelProbe().usage(burn.pid))
    let seconds = Double(usage.ownNs) / Double(second)
    #expect(reported.own > 0.2, "the burn used only \(reported.own) s")
    #expect(abs(seconds - reported.own) <= 0.1 * reported.own + 0.01, "probe \(seconds) s, getrusage \(reported.own) s")
}

@Test func calibrationMemoryFootprint() throws {
    let base = try Burn(["--seconds", "0", "--hold", "5"])
    defer { base.finish() }
    let loaded = try Burn(["--mem", "256", "--seconds", "0", "--hold", "5"])
    defer { loaded.finish() }
    #expect(base.wait(for: "done") != nil)
    #expect(loaded.wait(for: "done") != nil)
    let probe = KernelProbe()
    let before = try #require(probe.usage(base.pid)).footprint
    let after = try #require(probe.usage(loaded.pid)).footprint
    let delta = after > before ? (after - before) / mib : 0
    #expect(delta >= 250 && delta <= 270, "footprint rose \(delta) MiB")
}

@Test func calibrationDiskWrites() throws {
    let burn = try Burn(["--write", "64", "--seconds", "0", "--hold", "5"])
    defer { burn.finish() }
    #expect(burn.wait(for: "done") != nil)
    let written = try #require(KernelProbe().usage(burn.pid)).writtenBytes / mib
    #expect(written >= 64 && written <= 70, "wrote \(written) MiB")
}

@Test func calibrationReapedChildrenAreCountedOnce() throws {
    let burn = try Burn(["--children", "10", "--child-seconds", "0.2", "--seconds", "0", "--hold", "3"])
    defer { burn.finish() }
    #expect(burn.wait(for: "ready") != nil)
    let source = SubtreeSource(root: burn.pid)
    let ledger = Ledger()
    var counted: UInt64 = 0
    var reaped: UInt64 = 0
    var last = Date().timeIntervalSince1970
    _ = ledger.tick(now: last, elapsed: 1, source: source)
    var report: (own: Double, children: Double)?
    // The children run for fixed CPU time. On a saturated host it can take
    // substantially longer than their CPU budget to schedule all ten.
    let deadline = ContinuousClock.now + .seconds(120)
    while ContinuousClock.now < deadline {
        Thread.sleep(forTimeInterval: 1)
        let now = Date().timeIntervalSince1970
        let result = try #require(ledger.tick(now: now, elapsed: now - last, source: source))
        last = now
        for process in result.processes {
            counted += process.usage.cpuNs + process.usage.reapedNs
            reaped += process.usage.reapedNs
        }
        if report != nil { break }
        report = selfReport(burn.wait(for: "done", timeout: 0))
    }
    let truth = try #require(report)
    let seconds = Double(counted) / Double(second)
    let expected = truth.own + truth.children
    // The baseline tick misses the burn's own start-up, so allow a little below.
    #expect(truth.children >= 1.0, "children used only \(truth.children) s")
    #expect(abs(seconds - expected) <= 0.1 * expected, "counted \(seconds) s, getrusage \(expected) s")
    #expect(reaped > 0, "at least one child must have been too short to sample")
}

@Test func calibrationStartTimesMatchTheKernelRecord() throws {
    let burn = try Burn(["--seconds", "0", "--hold", "3"])
    defer { burn.finish() }
    #expect(burn.wait(for: "ready") != nil)
    let row = try #require(KernelProbe().list()?.first { $0.pid == burn.pid })
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    #expect(proc_pidinfo(burn.pid, PROC_PIDTBSDINFO, 0, &info, size) == size)
    #expect(row.startUs == info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec)
    #expect(row.ppid == getpid())
}

@Test func calibrationAZombieStaysListedAndReadable() throws {
    let burn = try Burn(["--zombie", "3"])
    defer { burn.finish() }
    let line = try #require(burn.wait(for: "ready"))
    let zombie = try #require(Int32(line.split(separator: " ").last ?? ""))
    Thread.sleep(forTimeInterval: 0.5)
    let probe = KernelProbe()
    let row = try #require(probe.list()?.first { $0.pid == zombie })
    #expect(row.zombie)
    // Fact R3 of docs/design.md: the final counters stay readable until the reap.
    #expect(probe.usage(zombie) != nil)
}

@Test func calibrationStampsAreReadFromTheEnvironment() throws {
    let process = Process()
    process.executableURL = Burn.binary()
    process.arguments = ["--seconds", "0", "--hold", "3"]
    var environment = ProcessInfo.processInfo.environment
    environment["LOADMON_OWNER"] = "test:cal"
    environment["LOADMON_CANARY_SECRET"] = "CANARY_7f3a"
    process.environment = environment
    process.standardOutput = FileHandle.nullDevice
    try process.run()
    defer {
        process.terminate()
        process.waitUntilExit()
    }
    Thread.sleep(forTimeInterval: 0.5)
    let probe = KernelProbe()
    let row = try #require(probe.list()?.first { $0.pid == process.processIdentifier })
    let facts = probe.facts(row)
    #expect(facts.stamps["LOADMON_OWNER"] == "test:cal")
    #expect(facts.invoked == "loadmon-burn")
    #expect(!String(describing: facts).contains("CANARY"))
}

@Test func calibrationAStampedChildKeepsItsWorkloadAfterItsParentExits() throws {
    // sh starts the burn in the background and exits at once; the burn is re-parented to launchd.
    let shell = Process()
    shell.executableURL = URL(fileURLWithPath: "/bin/sh")
    shell.arguments = ["-c", "\"$0\" --cpu 1 --seconds 2 --hold 2 >/dev/null & echo $!", Burn.binary().path]
    var environment = ProcessInfo.processInfo.environment
    environment["LOADMON_OWNER"] = "test:cal"
    shell.environment = environment
    let pipe = Pipe()
    shell.standardOutput = pipe
    let ledger = Ledger()
    let probe = KernelProbe()
    try shell.run()
    let pid = try #require(Int32(String(decoding: pipe.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self)
        .trimmingCharacters(in: .whitespacesAndNewlines)))
    shell.waitUntilExit()
    defer { kill(pid, SIGTERM) }
    let source = SubtreeSource(root: pid)
    Thread.sleep(forTimeInterval: 0.3)
    let first = try #require(ledger.tick(now: Date().timeIntervalSince1970, elapsed: 1, source: source))
    #expect(first.processes.first { $0.id.pid == pid }?.workload == "owner:test:cal")
    #expect(probe.list()?.first { $0.pid == pid }?.ppid == 1)
    Thread.sleep(forTimeInterval: 1)
    let second = try #require(ledger.tick(now: Date().timeIntervalSince1970, elapsed: 1, source: source))
    let row = second.processes.first { $0.id.pid == pid }
    #expect(row?.workload == "owner:test:cal")
    #expect((row?.usage.cpuNs ?? 0) > 0)
}

@Test func processListingErrorsAreDistinctFromAnEmptySnapshot() {
    let probe = KernelProbe()
    #expect(probe.list { _, _, _ in -1 } == nil)

    #expect(probe.list { _, output, _ in
        guard output != nil else { return 0 }
        errno = EIO
        return -1
    } == nil)

    var copies = 0
    #expect(probe.list { _, output, _ in
        guard output != nil else { return 0 }
        copies += 1
        errno = ENOMEM
        return -1
    } == nil)
    #expect(copies == 4)

    let empty = probe.list { _, _, size in size = 0; return 0 }
    #expect(empty?.isEmpty == true)
}
