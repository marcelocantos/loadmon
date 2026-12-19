// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let ram = UInt64(128) << 30
private let siblingMiB = 1

private struct MemoryFixture: Decodable {
    var ramBytes: UInt64
    var episodes: [Episode]
}

private struct Episode: Decodable {
    var name: String
    var workload: String
    var kind: String
    var process: Offender
    var samples: [Sample]
}

private struct Offender: Decodable {
    var pid: Int32
    var name: String
    var cwd: String
    var id: String
}

private struct Sample: Decodable {
    var ts: Int64
    var memPressure: Int
    var swapBytes: UInt64
    var workloadMemMib: Int
    var processMemMib: Int?
}

private final class MemorySink: @unchecked Sendable {
    let lock = NSLock()
    var incidents: [Incident] = []
    var events: [IncidentEvent] = []
    func add(_ incidents: [Incident], _ events: [IncidentEvent]) {
        lock.lock()
        self.incidents.append(contentsOf: incidents)
        self.events.append(contentsOf: events)
        lock.unlock()
    }
}

private final class Asked: @unchecked Sendable {
    let lock = NSLock()
    var pids: [Int32] = []
    func add(_ pid: Int32) {
        lock.lock()
        pids.append(pid)
        lock.unlock()
    }
}

private func fixture() throws -> MemoryFixture {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures/memory-runaway.json")
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode(MemoryFixture.self, from: Data(contentsOf: url))
}

private func detector(sink: MemorySink, asked: Asked, markerFor pid: Int32) throws -> Detector {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-memory-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let path = root.appendingPathComponent("config.json").path
    try #"{"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false}}"#.write(toFile: path, atomically: true, encoding: .utf8)
    let config = ConfigFile(path: path, development: true, home: root.path)
    let detector = Detector(configFile: config, development: true, home: root.path, ncpu: 16, ramBytes: ram,
                            tickSeconds: Defaults.tickSeconds, stored: ([], [], 1), persist: { sink.add($0, $1) })
    detector.readOffenderArguments = { askedPid in
        asked.add(askedPid)
        guard askedPid == pid else { return ProcessArguments(arguments: [], truncated: false) }
        return ProcessArguments(arguments: ["bin", "loadmon-t9-argv-marker"], truncated: false)
    }
    return detector
}

private func mib(_ value: Int) -> UInt64 { UInt64(value) << 20 }

private func play(_ episode: Episode, on detector: Detector) {
    for sample in episode.samples {
        detector.record(SysSample(ts: sample.ts, cpu: 20, gpu: 0, net: 0, diskIO: 0, mem: 80,
                                  memPressure: sample.memPressure, swapBytes: sample.swapBytes,
                                  diskFreeBytes: 400 << 30, diskUsed: 20, netBytes: 0, diskBytes: 0))
        var processes = [MemoryProcess(workload: "app:sibling", pid: 2, name: "sibling", memBytes: mib(siblingMiB))]
        if let held = sample.processMemMib {
            processes.append(MemoryProcess(workload: episode.workload, pid: episode.process.pid, name: episode.process.name,
                                           memBytes: mib(held), cwd: episode.process.cwd, id: episode.process.id))
        } else {
            processes.append(MemoryProcess(workload: episode.workload, pid: 3, name: "other", memBytes: mib(sample.workloadMemMib)))
        }
        detector.observeMemory(processes)
    }
}

@Test func replayingTheNovemberRunawaysOpensOneMemoryIncidentEach() throws {
    let rows = try fixture()
    #expect(rows.ramBytes == ram)
    let git = try #require(rows.episodes.first { $0.name == "git" })
    let spyder = try #require(rows.episodes.first { $0.name == "spyder" })
    #expect(git.process.pid == 59639)
    #expect(git.samples.map(\.processMemMib) == [nil, 217765, 553664, nil])
    #expect(git.samples.map(\.memPressure) == [1, 1, 2, 1])
    #expect(git.samples.map(\.swapBytes) == [188350464, 188350464, 35476078592, 35450912768])
    #expect(spyder.process.pid == 77940)
    #expect(spyder.samples.map(\.processMemMib) == [48621, 75314, 81134, nil])

    let gitSink = MemorySink()
    let gitAsked = Asked()
    let gitDetector = try detector(sink: gitSink, asked: gitAsked, markerFor: git.process.pid)
    play(git, on: gitDetector)
    let opened = gitSink.events.filter { $0.kind == .opened }
    let memoryOpened = opened.filter { gitDetector.live($0.incidentID)?.rule == .memory }
    let openedEvent = try #require(memoryOpened.first)
    #expect(memoryOpened.count == 1)
    #expect(opened.contains { gitDetector.live($0.incidentID)?.rule == .memRunaway })
    #expect(openedEvent.ts == 1794887520)
    let incident = gitDetector.live(openedEvent.incidentID)
    #expect(incident?.rule == .memory)
    #expect(incident?.workload == git.workload)
    #expect(incident?.severity == .critical)
    #expect(incident?.state == .open)
    #expect(incident?.clearSince == 1794887640)
    let firstWritten = try #require(gitSink.incidents.first { $0.rule == .memory })
    #expect(firstWritten.evidence.numbers["mem_bytes"] == Double(mib(217765)))
    #expect(firstWritten.evidence.numbers["pid"] == 59639)
    #expect(incident?.evidence.numbers["pid"] == 59639)
    #expect(incident?.evidence.numbers["mem_bytes"] == Double(mib(553664)) || incident?.evidence.numbers["mem_bytes"] == Double(mib(217765)))
    let named = try #require(incident?.processes.first { $0.pid == 59639 })
    #expect(named.argv == ["bin", "loadmon-t9-argv-marker"])
    #expect(gitAsked.pids == [59639])

    // The fold's process list has no arguments. The ones captured on the tick stay.
    var batch = FoldBatch(minute: 1794887640)
    batch.liveKinds = [git.workload: git.kind, "app:sibling": "app"]
    gitDetector.fold(now: 1794887640, seconds: 60, batch: batch, processes: { _, _, _ in
        [EvidenceProcess(id: git.process.id, pid: git.process.pid, name: git.process.name, cpuCores: 0,
                         memBytes: mib(217765), writtenBytes: 0, cwd: git.process.cwd)]
    })
    let afterFold = gitDetector.live(openedEvent.incidentID)
    #expect(afterFold?.processes.first { $0.pid == 59639 }?.argv == ["bin", "loadmon-t9-argv-marker"])
    #expect(gitAsked.pids == [59639])

    let spyderSink = MemorySink()
    let spyderAsked = Asked()
    let spyderDetector = try detector(sink: spyderSink, asked: spyderAsked, markerFor: spyder.process.pid)
    play(Episode(name: spyder.name, workload: spyder.workload, kind: spyder.kind, process: spyder.process,
                 samples: [spyder.samples[0]]), on: spyderDetector)
    #expect(spyderSink.events.isEmpty)
    #expect(spyderDetector.openCount == 0)
    play(Episode(name: spyder.name, workload: spyder.workload, kind: spyder.kind, process: spyder.process,
                 samples: Array(spyder.samples.dropFirst())), on: spyderDetector)
    let spyderOpened = spyderSink.events.filter { $0.kind == .opened }
    let spyderMemory = spyderOpened.filter { spyderDetector.live($0.incidentID)?.rule == .memory }
    let spyderEvent = try #require(spyderMemory.first)
    #expect(spyderMemory.count == 1)
    #expect(spyderOpened.contains { spyderDetector.live($0.incidentID)?.rule == .memRunaway })
    #expect(spyderEvent.ts == 1794696480)
    let spyderIncident = spyderDetector.live(spyderEvent.incidentID)
    #expect(spyderIncident?.workload == "svc:spyder")
    #expect(spyderIncident?.severity == .warn)
    #expect(spyderIncident?.evidence.numbers["pid"] == 77940)
    #expect(spyderIncident?.evidence.numbers["mem_bytes"] == Double(mib(75314)) || spyderIncident?.evidence.numbers["mem_bytes"] == Double(mib(81134)))
    #expect(spyderIncident?.processes.contains { $0.pid == 77940 && $0.argv.contains("loadmon-t9-argv-marker") } == true)
    #expect(spyderAsked.pids == [77940])
}

@Test func aMemorySampleLeavesOtherRulesClearTimersAlone() throws {
    let evidence = Evidence(window: 5, finding: "seeded", numbers: [:])
    let cpu = try #require(Incident(id: 7, workload: threadKey, rule: .cpuRunaway, severity: .warn, opened: 10,
                                   clearSince: 50, evidence: evidence))
    let unexplained = try #require(Incident(id: 8, workload: nil, rule: .unattributed, severity: .info, opened: 10,
                                           clearSince: nil, evidence: evidence))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-memory-seed-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let path = root.appendingPathComponent("config.json").path
    try #"{"sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false}}"#.write(toFile: path, atomically: true, encoding: .utf8)
    let firing = Detector(configFile: ConfigFile(path: path, development: true, home: root.path), development: true,
                          home: root.path, ncpu: 16, ramBytes: ram, tickSeconds: 5, stored: ([cpu, unexplained], [], 9),
                          persist: { _, _ in })
    firing.readOffenderArguments = { _ in ProcessArguments(arguments: ["git"], truncated: false) }
    firing.record(SysSample(ts: 100, cpu: 10, gpu: 0, net: 0, diskIO: 0, mem: 50, memPressure: 1, swapBytes: 0,
                            diskFreeBytes: 400 << 30, diskUsed: 1, netBytes: 0, diskBytes: 0))
    firing.observeMemory([MemoryProcess(workload: "t3:runaway", pid: 9, name: "git", memBytes: 90 * (1 << 30))])
    #expect(firing.live(7)?.clearSince == 50)
    #expect(firing.live(8)?.clearSince == 100)
    #expect(firing.openIncidents().contains { $0.rule == .memory })

    let stillUnexplained = try #require(Incident(id: 8, workload: nil, rule: .unattributed, severity: .info, opened: 10,
                                               clearSince: 40, evidence: evidence))
    let quiet = Detector(configFile: ConfigFile(path: path, development: true, home: root.path), development: true,
                         home: root.path, ncpu: 16, ramBytes: ram, tickSeconds: 5,
                         stored: ([cpu, stillUnexplained], [], 9), persist: { _, _ in })
    quiet.record(SysSample(ts: 100, cpu: 10, gpu: 0, net: 0, diskIO: 0, mem: 50, memPressure: 1, swapBytes: 0,
                          diskFreeBytes: 400 << 30, diskUsed: 1, netBytes: 0, diskBytes: 0))
    quiet.observeMemory([MemoryProcess(workload: "t3:runaway", pid: 9, name: "git", memBytes: 1 << 20)])
    #expect(quiet.live(7)?.clearSince == 50)
    #expect(quiet.live(8)?.clearSince == 40)
    #expect(!quiet.openIncidents().contains { $0.rule == .memory })
}

private let threadKey = "t3:00000000-0000-4000-8000-000000000001"

@Test func argumentVectorsRoundTripAndStopBeforeTheEnvironment() throws {
    var incident = try #require(Incident(id: 1, workload: "t3:x", rule: .memory, severity: .warn, opened: 1,
                                        evidence: Evidence(window: 5, finding: "git (pid 1)", numbers: ["pid": 1])))
    incident.processes = [EvidenceProcess(id: "p", pid: 1, name: "git", cpuCores: 0, memBytes: 1, writtenBytes: 0,
                                          cwd: "/tmp", argv: ["git", "grep"], argvTruncated: true)]
    let parsed = IncidentJSON.parseEvidence(IncidentJSON.text(IncidentJSON.evidence(incident)))
    #expect(parsed.processes.first?.argv == ["git", "grep"])
    #expect(parsed.processes.first?.argvTruncated == true)
    let bare = #"{"window":5,"finding":"x","numbers":{},"processes":[{"id":"a","pid":1,"name":"git","cpu_cores":0,"mem_bytes":1,"written_bytes":0,"cwd":"/tmp"}]}"#
    let missing = IncidentJSON.parseEvidence(bare)
    #expect(missing.processes.first?.argv.isEmpty == true)
    #expect(missing.processes.first?.argvTruncated == false)

    var block = Data()
    var argc = Int32(3)
    block.append(Data(bytes: &argc, count: 4))
    func add(_ text: String) { block.append(Data(text.utf8)); block.append(0) }
    add("/opt/homebrew/bin/git")
    block.append(contentsOf: [0, 0, 0])
    add("git")
    add("grep")
    add("loadmon-t9-argv-marker")
    add("SECRET=hunter2")
    block.append(0)
    let arguments = block.withUnsafeBytes { KernelProbe.parseArgumentList($0) }
    #expect(arguments?.arguments == ["git", "grep", "loadmon-t9-argv-marker"])
    #expect(arguments?.truncated == false)
    #expect(arguments?.arguments.contains { $0.contains("hunter2") } == false)

    var many = Data()
    var manyArgc = Int32(100)
    many.append(Data(bytes: &manyArgc, count: 4))
    func addTo(_ data: inout Data, _ text: String) { data.append(Data(text.utf8)); data.append(0) }
    addTo(&many, "/bin/git")
    many.append(0)
    for index in 0..<100 { addTo(&many, "arg\(index)") }
    let capped = many.withUnsafeBytes { KernelProbe.parseArgumentList($0) }
    #expect(capped?.arguments.count == MemoryRule.maxArguments)
    #expect(capped?.truncated == true)

    var long = Data()
    var one: Int32 = 1
    long.append(Data(bytes: &one, count: 4))
    addTo(&long, "/bin/git")
    long.append(0)
    addTo(&long, String(repeating: "a", count: 5000))
    let cut = long.withUnsafeBytes { KernelProbe.parseArgumentList($0) }
    #expect(cut?.arguments.first?.utf8.count == MemoryRule.maxArgumentBytes)
    #expect(cut?.truncated == true)

    #expect(KernelProbe.argumentList(pid: 0) == nil)
    #expect(KernelProbe.argumentList(pid: -1) == nil)
}

@Test func argumentListReadsOneLiveProcess() throws {
    let process = Process()
    // bash keeps the extra words and sleeps. /bin/sleep rejects a non-numeric word, prints
    // its usage and exits, so a runner that is late (the gate at load 305) reads a dead pid.
    process.executableURL = URL(fileURLWithPath: "/bin/bash")
    process.arguments = ["-c", "sleep 30", "loadmon-t9-argv-marker", "120"]
    try process.run()
    defer { process.terminate() }
    let deadline = Date().addingTimeInterval(5)
    var read: ProcessArguments?
    while Date() < deadline {
        if let got = KernelProbe.argumentList(pid: process.processIdentifier),
           got.arguments.contains("loadmon-t9-argv-marker") {
            read = got
            break
        }
        Thread.sleep(forTimeInterval: 0.05)
    }
    #expect(read?.arguments.contains("120") == true)
    #expect(read?.arguments.contains("loadmon-t9-argv-marker") == true)
    #expect(read?.truncated == false)
    #expect((read?.arguments.count ?? 0) >= 4)
}
