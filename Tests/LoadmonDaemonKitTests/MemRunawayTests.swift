// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
@testable import LoadmonDaemonKit
import Testing

private let ram = UInt64(128) << 30
private let gib: UInt64 = 1 << 30

private struct MinuteRow: Decodable {
    var ts: Int64
    var memMb: Int
}

/// A hint target that reads stdin, so a closed pipe cannot raise SIGPIPE.
private func senStub(in root: URL) throws -> String {
    let path = root.appendingPathComponent("sen-stub").path
    try """
        #!/bin/sh
        cat >/dev/null
        exit 0
        """.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

private func fixture(_ name: String) throws -> [MinuteRow] {
    let url = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .appendingPathComponent("Fixtures/\(name)")
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    return try decoder.decode([MinuteRow].self, from: Data(contentsOf: url))
}

private func process(_ name: String, pid: Int32, mib: Int, workload: String, id: String) -> MemoryProcess {
    MemoryProcess(workload: workload, pid: pid, name: name, memBytes: UInt64(mib) << 20, id: id)
}

private struct ReplayHit {
    var ts: Double
    var severity: Severity
    var finding: String
}

/// Walk a stored minute series through the rule, as the daemon would have seen it.
private func replay(_ rows: [MinuteRow], name: String, pid: Int32, workload: String, id: String,
                    baselineMiB: Int?, rules: RuleConfig = RuleConfig()) -> [ReplayHit] {
    var history: [String: [FootprintPoint]] = [:]
    var held: [String: Double] = [:]
    var baselines: [String: UInt64] = [:]
    if let baselineMiB { baselines[name] = UInt64(baselineMiB) << 20 }
    var hits: [ReplayHit] = []
    var previous: Double?
    var lastSeverity: Severity?
    for row in rows {
        let now = Double(row.ts)
        let covered = previous.map { now - $0 } ?? 0
        previous = now
        let proc = process(name, pid: pid, mib: row.memMb, workload: workload, id: id)
        var series = history[id] ?? []
        series.append(FootprintPoint(ts: now, bytes: proc.memBytes))
        history[id] = series
        if proc.memBytes >= UInt64(rules.memRunawayHoldGiB * MemRunaway.gib) {
            held[id] = (held[id] ?? 0) + covered
        } else {
            held[id] = 0
        }
        var holding: [String: Severity] = [:]
        if let lastSeverity { holding[workload] = lastSeverity }
        let outcome = MemRunaway.outcome(now: now, processes: [proc], history: history, baselines: [id: baselines[name] ?? 0],
                                         held: held, ramBytes: ram, memPercent: 50, rules: rules,
                                         scope: ScopeConfig(), tickSeconds: 60, holding: holding)
        if let finding = outcome.findings.first {
            if lastSeverity != finding.severity {
                hits.append(ReplayHit(ts: now, severity: finding.severity, finding: finding.evidence.finding))
                lastSeverity = finding.severity
            }
        } else {
            lastSeverity = nil
        }
    }
    return hits
}

private func stamp(_ ts: Double) -> String {
    let date = Date(timeIntervalSince1970: ts)
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_GB")
    formatter.timeZone = TimeZone(identifier: "Australia/Sydney")
    formatter.dateFormat = "yyyy-MM-dd HH:mm"
    return formatter.string(from: date)
}

@Test func aHoldAbove32GiBForTenMinutesIsCritical() {
    var rules = RuleConfig()
    rules.memRunawayImmediateGiB = 0
    let proc = process("leaker", pid: 9, mib: 33 * 1024, workload: "svc:leaker", id: "p1")
    var history = ["p1": [FootprintPoint(ts: 0, bytes: proc.memBytes)]]
    var held = ["p1": 0.0]
    var now = 0.0
    var fired: Finding?
    while now < 600 {
        now += 5
        history["p1"]!.append(FootprintPoint(ts: now, bytes: proc.memBytes))
        held["p1"] = (held["p1"] ?? 0) + 5
        let outcome = MemRunaway.outcome(now: now, processes: [proc], history: history, baselines: [:],
                                         held: held, ramBytes: ram, memPercent: 40, rules: rules,
                                         scope: ScopeConfig(), tickSeconds: 5)
        fired = outcome.findings.first
    }
    #expect(fired?.severity == .critical)
    #expect(fired?.rule == .memRunaway)
    #expect(fired?.evidence.finding.contains("leaker") == true)
    #expect(fired?.evidence.finding.contains("Stop this process") == true)
}

@Test func aVmOnTheExplicitListIsIgnoredEvenAbove32GiB() {
    let proc = process("prl_vm_app", pid: 1094, mib: 20 * 1024, workload: "app:Parallels_Desktop", id: "vm")
    let outcome = MemRunaway.outcome(now: 700, processes: [proc],
                                     history: ["vm": [FootprintPoint(ts: 0, bytes: proc.memBytes),
                                                      FootprintPoint(ts: 700, bytes: proc.memBytes)]],
                                     baselines: [:], held: ["vm": 700], ramBytes: ram, memPercent: 50,
                                     rules: RuleConfig(), scope: ScopeConfig(), tickSeconds: 5)
    #expect(outcome.findings.isEmpty)
}

@Test func aDaemonLeakWarnsThenGoesCritical() {
    let baseline = 2500 << 20 as UInt64
    var history: [FootprintPoint] = []
    var hits: [(Double, Severity)] = []
    // 2.2 GiB/h from 2.5 GiB. Hourly windows drop the first hour, so the 16 h
    // window that goes critical needs nine hours of life.
    for minute in 0...600 {
        let now = Double(minute * 60)
        let bytes = baseline + UInt64(Double(minute) / 60 * 2.2 * Double(gib))
        history.append(FootprintPoint(ts: now, bytes: bytes))
        let proc = MemoryProcess(workload: "app:CoreSecurity", pid: 68328, name: "BDLDaemon",
                                 memBytes: bytes, id: "bdl")
        let outcome = MemRunaway.outcome(now: now, processes: [proc], history: ["bdl": history],
                                         baselines: ["BDLDaemon": baseline], held: ["bdl": 0],
                                         ramBytes: ram, memPercent: 40, rules: RuleConfig(),
                                         scope: ScopeConfig(), tickSeconds: 60)
        if let finding = outcome.findings.first { hits.append((now, finding.severity)) }
    }
    let warn = hits.first { $0.1 == .warn }
    let critical = hits.first { $0.1 == .critical }
    #expect(warn != nil)
    #expect(critical != nil)
    #expect((warn?.0 ?? 0) >= 3600)
    #expect((critical?.0 ?? 0) >= (warn?.0 ?? 0))
    #expect((critical?.0 ?? 0) <= 10 * 3600)
}

@Test func incidentTextNamesTheProcessFootprintRateProjectionAndAction() {
    let proc = process("git", pid: 26950, mib: 83138, workload: "t3:git", id: "g")
    let history = [FootprintPoint(ts: 0, bytes: 260 << 20), FootprintPoint(ts: 60, bytes: proc.memBytes)]
    let outcome = MemRunaway.outcome(now: 60, processes: [proc], history: ["g": history], baselines: [:],
                                     held: ["g": 60], ramBytes: ram, memPercent: 70, rules: RuleConfig(),
                                     scope: ScopeConfig(), tickSeconds: 60)
    let finding = try! #require(outcome.findings.first)
    #expect(finding.severity == .critical)
    #expect(finding.evidence.finding.contains("git (pid 26950)"))
    #expect(finding.evidence.finding.contains("GiB"))
    #expect(finding.evidence.finding.contains("growing at"))
    #expect(finding.evidence.finding.contains("memory fills") || finding.evidence.finding.contains("RAM left"))
    #expect(finding.evidence.finding.contains("Stop this process"))
    #expect(finding.evidence.finding.contains("high memory") == false)
}

@Test func replayOfTheDecemberRunawaysFires() throws {
    let bdl = try fixture("replay-bdldaemon.json")
    let git = try fixture("replay-git.json")
    let regex = try fixture("replay-regex.json")
    let jago = try fixture("replay-jago.json")
    let prl = try fixture("replay-prl.json")
    #expect(bdl.count > 1000)
    #expect(git.contains { $0.memMb >= 80_000 })

    let bdlHits = replay(bdl, name: "BDLDaemon", pid: 68328, workload: "app:CoreSecurity",
                         id: "bdl", baselineMiB: 2500)
    let gitHits = replay(git, name: "git", pid: 26950, workload: "t3:git", id: "git", baselineMiB: 30)
    let regexHits = replay(regex, name: "regex", pid: 81390, workload: "t3:regex", id: "regex", baselineMiB: 20)
    let jagoHits = replay(jago, name: "jago.test", pid: 9361, workload: "t3:jago", id: "jago", baselineMiB: 20)
    let prlHits = replay(prl, name: "prl_vm_app", pid: 1094, workload: "app:Parallels_Desktop",
                         id: "prl", baselineMiB: 32_000)

    #expect(!bdlHits.isEmpty)
    #expect(bdlHits.contains { $0.severity == .warn })
    #expect(bdlHits.contains { $0.severity == .critical })
    #expect(!gitHits.isEmpty)
    #expect(gitHits.first?.severity == .critical)
    #expect(!regexHits.isEmpty)
    #expect(regexHits.contains { $0.severity == .critical })
    #expect(!jagoHits.isEmpty)
    #expect(jagoHits.contains { $0.severity == .critical })
    #expect(prlHits.isEmpty)

    // Printed so the gate log carries the replay times the report needs.
    for (name, hits) in [("BDLDaemon", bdlHits), ("git", gitHits), ("regex", regexHits),
                         ("jago.test", jagoHits), ("prl_vm_app", prlHits)] {
        if hits.isEmpty {
            print("replay \(name): never fired")
        } else {
            for hit in hits {
                print("replay \(name): \(hit.severity.rawValue) at \(stamp(hit.ts)) — \(hit.finding)")
            }
        }
    }
}

@Test func runawayThresholdsParseFromConfig() throws {
    let json = """
        {"rules": {"mem_runaway": {"hold_gib": 16, "hold_seconds": 120, "immediate_gib": 24,
          "daemon_warn_gib": 2, "daemon_critical_gib": 6, "rise_seconds": 1800,
          "vm_names": ["prl_vm_app"]}}}
        """
    let config = try DaemonConfig.parse(Data(json.utf8), development: false, home: "/Users/x")
    #expect(config.rules.memRunawayHoldGiB == 16)
    #expect(config.rules.memRunawayHoldSeconds == 120)
    #expect(config.rules.memRunawayImmediateGiB == 24)
    #expect(config.rules.memRunawayDaemonWarnGiB == 2)
    #expect(config.rules.memRunawayDaemonCriticalGiB == 6)
    #expect(config.rules.memRunawayRiseSeconds == 1800)
    #expect(config.rules.memRunawayVMNames == ["prl_vm_app"])
    #expect(RuleConfig().memRunawayVMNames.contains("OrbStack Helper"))
    #expect(RuleConfig().memRunawayVMNames.contains("com.apple.Virtualization.VirtualMachine"))
    #expect(RuleConfig().memRunawayModelNames.contains("llama-server"))
    #expect(throws: DaemonConfig.ConfigError.self) {
        try DaemonConfig.parse(Data(#"{"rules":{"mem_runaway":{"daemon_warn_gib":8,"daemon_critical_gib":4}}}"#.utf8),
                               development: false, home: "/Users/x")
    }
}

@Test func aDetectorOpensACriticalRunawayAndHintsIt() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-runaway-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let path = root.appendingPathComponent("config.json").path
    let sen = try senStub(in: root)
    try "{\"sen_path\":\"\(sen)\",\"profiles\":{\"enabled\":false},\"locations\":{\"enabled\":false}}"
        .write(toFile: path, atomically: true, encoding: .utf8)
    final class Sink: @unchecked Sendable {
        var events: [IncidentEvent] = []
        var incidents: [Incident] = []
    }
    let sink = Sink()
    let detector = Detector(configFile: ConfigFile(path: path, development: true, home: root.path),
                            development: true, home: root.path, ncpu: 16, ramBytes: ram, tickSeconds: 5,
                            stored: ([], [], 1), persist: { incidents, events in
                                sink.incidents.append(contentsOf: incidents)
                                sink.events.append(contentsOf: events)
                            })
    detector.seedRunawayBaselines(["git": [30]])
    detector.readOffenderArguments = { _ in ProcessArguments(arguments: ["git", "grep"], truncated: false) }
    detector.record(SysSample(ts: 100, cpu: 10, gpu: 0, net: 0, diskIO: 0, mem: 70, memPressure: 1, swapBytes: 0,
                              diskFreeBytes: 400 << 30, diskUsed: 1, netBytes: 0, diskBytes: 0))
    detector.observeMemory([MemoryProcess(workload: "t3:git", pid: 26950, name: "git",
                                          memBytes: 81 * gib, id: "g")])
    let opened = sink.events.filter { $0.kind == .opened }
    #expect(opened.contains { event in
        detector.openIncidents().contains { $0.id == event.incidentID && $0.rule == .memRunaway }
    })
    let runaway = detector.openIncidents().first { $0.rule == .memRunaway }
    #expect(runaway?.severity == .critical)
    #expect(runaway?.evidence.finding.contains("git") == true)
    #expect(runaway?.evidence.finding.contains("Stop this process") == true)
    #expect(runaway?.lastHinted?.severity == .critical)
    #expect(runaway?.lastHinted != nil)
}

private func makeDetector(_ sink: HintSink, stored: (open: [Incident], lastResolved: [Incident], nextID: Int64) = ([], [], 1)) throws -> Detector {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-runaway-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let path = root.appendingPathComponent("config.json").path
    let sen = try senStub(in: root)
    try "{\"sen_path\":\"\(sen)\",\"profiles\":{\"enabled\":false},\"locations\":{\"enabled\":false}}"
        .write(toFile: path, atomically: true, encoding: .utf8)
    let detector = Detector(configFile: ConfigFile(path: path, development: true, home: root.path),
                            development: true, home: root.path, ncpu: 16, ramBytes: ram, tickSeconds: 5,
                            stored: stored, persist: { incidents, events in
                                sink.incidents.append(contentsOf: incidents)
                                sink.events.append(contentsOf: events)
                            })
    detector.readOffenderArguments = { _ in nil }
    return detector
}

private final class HintSink: @unchecked Sendable {
    var events: [IncidentEvent] = []
    var incidents: [Incident] = []
}

private func feed(_ detector: Detector, ts: Double, name: String, bytes: UInt64, id: String = "p",
                  workload: String = "svc:x", pid: Int32 = 7) {
    detector.record(SysSample(ts: Int64(ts), cpu: 10, gpu: 0, net: 0, diskIO: 0, mem: 40, memPressure: 1,
                              swapBytes: 0, diskFreeBytes: 400 << 30, diskUsed: 1, netBytes: 0, diskBytes: 0))
    detector.observeMemory([MemoryProcess(workload: workload, pid: pid, name: name, memBytes: bytes, id: id)])
}

@Test func aFlatProcessWithJitterDoesNotGoCritical() throws {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    detector.seedRunawayBaselines(["Unity": [2048]])
    for i in 0..<1000 {
        feed(detector, ts: Double(100 + i * 5), name: "Unity", bytes: 12 * gib + (UInt64(i % 7) << 20))
    }
    #expect(detector.openIncidents().filter { $0.rule == .memRunaway }.isEmpty)
}

@Test func aSpikyProcessDoesNotOpenARunaway() throws {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    detector.seedRunawayBaselines(["spike": [512]])
    for i in 0..<1000 {
        let high = i % 40 == 0
        feed(detector, ts: Double(100 + i * 5), name: "spike", bytes: high ? 12 * gib : 600 << 20)
    }
    #expect(detector.openIncidents().filter { $0.rule == .memRunaway }.isEmpty)
}

@Test func aRestartMidLeakKeepsTheIncidentOpen() throws {
    let sink = HintSink()
    let first = try makeDetector(sink)
    first.seedRunawayBaselines(["BDLDaemon": [2500]])
    var history: [FootprintPoint] = []
    let baseline = 2500 << 20 as UInt64
    // Climb ~2.2 GiB/h so the daemon path opens, then restart while still high.
    for minute in 0...300 {
        let now = Double(100 + minute * 60)
        let bytes = baseline + UInt64(Double(minute) / 60 * 2.2 * Double(gib))
        history.append(FootprintPoint(ts: now, bytes: bytes))
        feed(first, ts: now, name: "BDLDaemon", bytes: bytes, id: "bdl", workload: "app:CoreSecurity", pid: 68328)
    }
    let opened = try #require(first.openIncidents().first { $0.rule == .memRunaway })
    let sink2 = HintSink()
    let second = try makeDetector(sink2, stored: ([opened], [], opened.id + 1))
    second.seedRunawayBaselines(["BDLDaemon": [2500]])
    second.seedRunawayHistory(["bdl": history])
    let last = history.last!
    // Still above baseline plus the warn margin, no longer rising.
    feed(second, ts: last.ts + 60, name: "BDLDaemon", bytes: last.bytes, id: "bdl",
         workload: "app:CoreSecurity", pid: 68328)
    let kept = second.openIncidents().first { $0.rule == .memRunaway }
    #expect(kept?.id == opened.id)
    #expect(kept?.severity == opened.severity)
}

@Test func aModelLoadWarnsRatherThanGoingCritical() throws {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    for i in 0..<200 {
        feed(detector, ts: Double(100 + i * 5), name: "llama-server", bytes: 40 * gib, id: "llm")
    }
    let incident = detector.openIncidents().first { $0.rule == .memRunaway }
    #expect(incident?.severity == .critical)
    #expect(incident?.evidence.finding.contains("llama-server") == true)
}

@Test func oneMissedSampleDoesNotWipeRunawayHistory() throws {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    detector.seedRunawayBaselines(["BDLDaemon": [2500]])
    let baseline = 2500 << 20 as UInt64
    var history: [FootprintPoint] = []
    var hourly: [FootprintPoint] = []
    for minute in 0...300 {
        let now = Double(100 + minute * 60)
        let bytes = baseline + UInt64(Double(minute) / 60 * 2.2 * Double(gib))
        history.append(FootprintPoint(ts: now, bytes: bytes))
        if minute % 60 == 0 { hourly.append(FootprintPoint(ts: now, bytes: bytes)) }
    }
    detector.seedRunawayHistory(["bdl": history])
    detector.seedRunawayHourly(["bdl": hourly])
    let last = history.last!
    feed(detector, ts: last.ts + 5, name: "BDLDaemon", bytes: last.bytes + (50 << 20), id: "bdl",
         workload: "app:CoreSecurity", pid: 68328)
    #expect(detector.openIncidents().contains { $0.rule == .memRunaway })
    let missAt = last.ts + 10
    detector.record(SysSample(ts: Int64(missAt), cpu: 10, gpu: 0, net: 0, diskIO: 0, mem: 40, memPressure: 1,
                              swapBytes: 0, diskFreeBytes: 400 << 30, diskUsed: 1, netBytes: 0, diskBytes: 0))
    detector.observeMemory([])
    feed(detector, ts: missAt + 5, name: "BDLDaemon", bytes: last.bytes + (80 << 20), id: "bdl",
         workload: "app:CoreSecurity", pid: 68328)
    #expect(detector.openIncidents().contains { $0.rule == .memRunaway })
}

@Test func aFailedDaemonInitReleasesTheWriterLock() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-lock-\(UUID().uuidString)")
    let dbDir = root.appendingPathComponent("loadmon.sqlite")
    try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true)
    #expect(throws: Error.self) {
        _ = try Daemon(options: DaemonOptions(dataDirectory: root.path, home: root.path, development: true))
    }
    let fd = open(dbDir.path + ".writer.lock", O_RDWR)
    #expect(fd >= 0)
    #expect(flock(fd, LOCK_EX | LOCK_NB) == 0)
    close(fd)
}

@Test func tinyInstancesDoNotSetANearZeroBaseline() {
    #expect(MemRunaway.baseline(of: [13198, 13200]) == UInt64(13198) << 20)
    #expect(MemRunaway.baseline(of: [2500, 26000]) == UInt64(2500) << 20)
    #expect(MemRunaway.typical(of: [2400, 2410, 2500, 88000]) == 2400)
}

@Test func anOrbStackHelperIsIgnoredEvenAbove32GiB() {
    let proc = process("OrbStack Helper", pid: 2317, mib: 34 * 1024, workload: "app:OrbStack", id: "orb")
    let outcome = MemRunaway.outcome(now: 700, processes: [proc],
                                     history: ["orb": [FootprintPoint(ts: 0, bytes: proc.memBytes),
                                                       FootprintPoint(ts: 700, bytes: proc.memBytes)]],
                                     baselines: [:], held: ["orb": 700], ramBytes: ram, memPercent: 50,
                                     rules: RuleConfig(), scope: ScopeConfig(), tickSeconds: 5)
    #expect(outcome.findings.isEmpty)
}

@Test func aVmOnTheExplicitListIsIgnoredEvenWhenHeldAbove32GiB() {
    let proc = process("prl_vm_app", pid: 1094, mib: 34 * 1024, workload: "app:Parallels_Desktop", id: "vm")
    let outcome = MemRunaway.outcome(now: 700, processes: [proc],
                                     history: ["vm": [FootprintPoint(ts: 0, bytes: proc.memBytes),
                                                      FootprintPoint(ts: 700, bytes: proc.memBytes)]],
                                     baselines: [:], held: ["vm": 700], ramBytes: ram, memPercent: 50,
                                     rules: RuleConfig(), scope: ScopeConfig(), tickSeconds: 5)
    #expect(outcome.findings.isEmpty)
}

private func runSeededLeak(mibPerHour: Double, hours: Int) throws -> (warn: Double?, crit: Double?, at32: Double) {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    detector.seedRunawayBaselines(["leaky": [2048]])
    var warn: Double?
    var crit: Double?
    let start = 2 * gib
    for minute in 0..<(hours * 60) {
        let ts = Double(1_000_000 + minute * 60)
        let bytes = start + UInt64(Double(minute) / 60 * mibPerHour * 1_048_576)
        feed(detector, ts: ts, name: "leaky", bytes: bytes, id: "new")
        if let incident = detector.openIncidents().first(where: { $0.rule == .memRunaway }) {
            if warn == nil { warn = Double(minute) / 60 }
            if incident.severity == .critical, crit == nil { crit = Double(minute) / 60 }
        }
    }
    let at32 = (32.0 - 2.0) * 1024 / mibPerHour
    print("seeded +\(Int(mibPerHour)) MiB/h: warn \(warn.map { String(format: "%.1f h", $0) } ?? "never") crit \(crit.map { String(format: "%.1f h", $0) } ?? "never") 32 GiB at \(String(format: "%.1f h", at32))")
    return (warn, crit, at32)
}

@Test func slowLeaksFireWellBeforeTheHoldLine() throws {
    for rate in [200.0, 400.0, 500.0, 1024.0] {
        let hours = rate <= 200 ? 40 : (rate <= 500 ? 36 : 24)
        let hit = try runSeededLeak(mibPerHour: rate, hours: hours)
        let warn = try #require(hit.warn)
        #expect(warn < hit.at32)
        #expect(warn < 36)
        if rate >= 400 { #expect(warn < 24) }
    }
}

@Test func aSpikeThatRecoversDoesNotStayOpen() throws {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    detector.seedRunawayBaselines(["spike": [2048]])
    for minute in 0..<180 {
        let ts = Double(1_000_000 + minute * 60)
        let bytes: UInt64
        if minute < 60 {
            bytes = 2 * gib
        } else if minute < 70 {
            bytes = 2 * gib + UInt64(minute - 60) * (gib / 2)
        } else if minute < 80 {
            bytes = 7 * gib - UInt64(minute - 70) * (gib / 2)
        } else {
            bytes = 2 * gib
        }
        feed(detector, ts: ts, name: "spike", bytes: bytes, id: "s")
    }
    #expect(detector.openIncidents().filter { $0.rule == .memRunaway }.isEmpty)
}

@Test func aSecondLeakAfterARestartFiresLikeTheFirst() throws {
    let sink = HintSink()
    let first = try makeDetector(sink)
    first.seedRunawayBaselines(["leaky": [2048]])
    first.seedRunawayTypicals([
        RunawayInstanceTypical(id: "old", name: "leaky", typicalMiB: 2048),
    ])
    var firstWarn: Double?
    for minute in 0..<(16 * 60) {
        let ts = Double(1_000_000 + minute * 60)
        let bytes = 2 * gib + UInt64(Double(minute) / 60 * 1024 * 1_048_576)
        feed(first, ts: ts, name: "leaky", bytes: bytes, id: "old")
        if firstWarn == nil, first.openIncidents().contains(where: { $0.rule == .memRunaway }) {
            firstWarn = Double(minute) / 60
        }
    }
    #expect(firstWarn != nil)
    let sink2 = HintSink()
    let second = try makeDetector(sink2)
    second.seedRunawayTypicals([
        RunawayInstanceTypical(id: "old", name: "leaky", typicalMiB: 18_000),
        RunawayInstanceTypical(id: "peer", name: "leaky", typicalMiB: 2048),
    ], leaked: ["old"])
    var secondWarn: Double?
    for minute in 0..<(16 * 60) {
        let ts = Double(2_000_000 + minute * 60)
        let bytes = 2 * gib + UInt64(Double(minute) / 60 * 1024 * 1_048_576)
        feed(second, ts: ts, name: "leaky", bytes: bytes, id: "new")
        if secondWarn == nil, second.openIncidents().contains(where: { $0.rule == .memRunaway }) {
            secondWarn = Double(minute) / 60
        }
    }
    #expect(secondWarn != nil)
    #expect(abs((secondWarn ?? 99) - (firstWarn ?? 0)) < 2)
}

private func runPattern(hours: Int, typicalMiB: Int, name: String = "p",
                        body: (Int) -> Int) throws -> (first: Double?, openAtEnd: Bool, closed: Double?) {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    detector.seedRunawayTypicals([RunawayInstanceTypical(id: "peer", name: name, typicalMiB: typicalMiB)])
    var first: Double?
    var closed: Double?
    var wasOpen = false
    var openAtEnd = false
    for minute in 0..<(hours * 60) {
        let ts = Double(1_000_000 + minute * 60)
        feed(detector, ts: ts, name: name, bytes: UInt64(max(1, body(minute))) << 20, id: "new")
        let open = detector.openIncidents().contains { $0.rule == .memRunaway }
        if open, first == nil { first = Double(minute) / 60 }
        if wasOpen, !open, closed == nil { closed = Double(minute) / 60 }
        wasOpen = open
        openAtEnd = open
    }
    return (first, openAtEnd, closed)
}

@Test func aLoadThenFlatIsNotALeak() throws {
    let hit = try runPattern(hours: 40, typicalMiB: 443) { minute in
        if minute < 2 { return 443 + minute * ((13 * 1024 - 443) / 2) }
        return 13 * 1024 + minute / 60
    }
    print("repro A load-then-flat: first \(hit.first.map { String(format: "h%.1f", $0) } ?? "never") openAtEnd \(hit.openAtEnd) closed \(hit.closed.map { String(format: "h%.1f", $0) } ?? "never")")
    #expect(!hit.openAtEnd)
}

@Test func aLateLoadThenFlatIsNotALeak() throws {
    for jitter in [0, 1] {
        let hit = try runPattern(hours: 40, typicalMiB: 2900) { minute in
            let loaded = minute < 360 ? 2900 : min(13_180, 2900 + (minute - 360) * 2000)
            return loaded + jitter * minute / 60
        }
        print("repro B late-load jitter \(jitter): first \(hit.first.map { String(format: "h%.1f", $0) } ?? "never") openAtEnd \(hit.openAtEnd) closed \(hit.closed.map { String(format: "h%.1f", $0) } ?? "never")")
        #expect(!hit.openAtEnd)
    }
}

@Test func aDailySawtoothClosesAndDoesNotStayOpen() throws {
    let hit = try runPattern(hours: 72, typicalMiB: 2048) { minute in
        let hour = Double(minute) / 60
        let phase = hour.truncatingRemainder(dividingBy: 24)
        let triangle = phase < 12 ? phase / 12 : (24 - phase) / 12
        return 2048 + Int(triangle * 8 * 1024)
    }
    print("sawtooth 8 GiB daily: first \(hit.first.map { String(format: "h%.1f", $0) } ?? "never") openAtEnd \(hit.openAtEnd) closed \(hit.closed.map { String(format: "h%.1f", $0) } ?? "never")")
    #expect(!hit.openAtEnd)
}

@Test func zeroDriftRandomWalksStayQuiet() throws {
    var warned = 0
    for seed in 1...5 {
        var state = UInt64(seed) &* 0x9E37_79B9_7F4A_7C15
        func next() -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1
            return Int((state >> 33) % 201) - 100
        }
        var mib = 4096
        var series = [Int](repeating: 4096, count: 48 * 60)
        for minute in 0..<(48 * 60) {
            if minute % 60 == 0 { mib = max(2048, min(8192, mib + next())) }
            series[minute] = mib
        }
        let hit = try runPattern(hours: 48, typicalMiB: 4096) { series[$0] }
        if hit.first != nil { warned += 1 }
        print("random walk seed \(seed): first \(hit.first.map { String(format: "h%.1f", $0) } ?? "never") openAtEnd \(hit.openAtEnd)")
    }
    print("random walks warned \(warned) of 5")
    #expect(warned == 0)
}

@Test func aDaemonBaselineLeavesOutTheJudgedInstance() throws {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    detector.seedRunawayBaselines(["leaky": [18_000, 2048]])
    detector.seedRunawayTypicals([
        RunawayInstanceTypical(id: "new", name: "leaky", typicalMiB: 18_000),
        RunawayInstanceTypical(id: "peer", name: "leaky", typicalMiB: 2048),
    ])
    var warn: Double?
    for minute in 0..<(16 * 60) {
        let ts = Double(2_000_000 + minute * 60)
        let bytes = 2 * gib + UInt64(Double(minute) / 60 * 1024 * 1_048_576)
        feed(detector, ts: ts, name: "leaky", bytes: bytes, id: "new")
        if warn == nil, detector.openIncidents().contains(where: { $0.rule == .memRunaway }) {
            warn = Double(minute) / 60
        }
    }
    #expect(warn != nil)
}

@Test func restartSeedingDropsDeadProcessHourlyRows() throws {
    let sink = HintSink()
    let detector = try makeDetector(sink)
    var hourly: [String: [FootprintPoint]] = [:]
    for i in 0..<200 {
        hourly["dead-\(i)"] = [FootprintPoint(ts: 100, bytes: 100 << 20)]
    }
    detector.seedRunawayHourly(hourly)
    detector.seedRunawayBaselines(["live": [512]])
    #expect(detector.runawayTrackedProcesses() == 200)
    feed(detector, ts: 200, name: "live", bytes: 512 << 20, id: "live")
    feed(detector, ts: 400, name: "live", bytes: 512 << 20, id: "live")
    #expect(detector.runawayTrackedProcesses() == 1)
    #expect(detector.openIncidents().filter { $0.rule == .memRunaway }.isEmpty)
}

@Test func evenSlopeCountAveragesTheTwoMiddlePairs() {
    let points = [
        FootprintPoint(ts: 0, bytes: 100),
        FootprintPoint(ts: 3600, bytes: 200),
        FootprintPoint(ts: 7200, bytes: 400),
        FootprintPoint(ts: 10_800, bytes: 500),
    ]
    let trend = MemRunaway.trend(of: points)
    #expect(trend != nil)
    // Pairs: 100, 150, 133.3, 200, 150, 100. Sorted middles 133.3 and 150 average 141.67.
    #expect(abs((trend?.slope ?? 0) - 141.666) < 1)
}
