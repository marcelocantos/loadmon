// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

private let gib = Double(1 << 30)

/// A 16-core, 128 GiB machine over 15 minutes.
private func machine(usedCores: Double = 2, loadAverage: Double? = 3, cpuBusy: Bool = false, memPercent: Double = 60,
                     memState: String = "ok", swap: Double = 0, diskIO: Double = 5) -> MachineLoad {
    MachineLoad(seconds: 900, ncpu: 16, ramBytes: 128 * gib, usedCores: usedCores, unobservedCores: 0,
                loadAverage: loadAverage, cpuBusy: cpuBusy, memPercent: memPercent, memState: memState,
                swapBytes: swap, diskBusyPercent: diskIO)
}

private func load(_ key: String, cores: Double = 0, mem: Double = 0, written: Double = 0, title: String? = nil) -> WorkloadLoad {
    WorkloadLoad(key: key, kind: String(key.prefix { $0 != ":" }), title: key, threadTitle: title,
                 cores: cores, memBytes: mem, writtenBytes: written, liveProcesses: 1)
}

/// The machine on 2026-12-02: CPU saturated with 368 threads queued, memory under pressure, disk flat out.
private let badNight = machine(usedCores: 15.2, loadAverage: 368, cpuBusy: true, memPercent: 85, memState: "warn",
                               swap: 28 * gib, diskIO: 100)
private let badNightLoads = [
    load("t3:import:claudeAgent:d74036b6", cores: 4.1, mem: 3.9 * gib, written: 18.1 * gib, title: "Go decimal types"),
    load("t3:7b38366a", cores: 3.6, mem: 1.3 * gib, written: 0.01 * gib, title: "Ideas for More Vivid Game Visuals"),
    load("agent:claude:21860-1", cores: 2.3, mem: 10.5 * gib),
    load("app:T3_Code__Beta_", cores: 1.1, mem: 7.6 * gib, written: 5.3 * gib),
    load("app:Parallels_Desktop", cores: 0.05, mem: 34.6 * gib),
    load("app:Google_Chrome", cores: 0.17, mem: 10.8 * gib, written: 0.06 * gib),
    load("svc:ytt", cores: 0.03, mem: 0.01 * gib),
]

@Test func aQuietMachineHasNoFindings() {
    let quiet = machine()
    #expect(Culprits.strained(quiet).isEmpty)
    #expect(Culprits.findings(machine: quiet, loads: badNightLoads).isEmpty)
}

@Test func eachStrainedResourceNamesTheWorkloadsBehindIt() throws {
    let findings = Culprits.findings(machine: badNight, loads: badNightLoads)
    #expect(findings.map(\.resource) == [.cpu, .memory, .disk])

    let cpu = try #require(findings.first { $0.resource == .cpu })
    #expect(cpu.headline == "CPU: 15 of 16 cores busy, 368 threads waiting to run")
    // Named heaviest first until they cover half of the cores in use.
    #expect(cpu.culprits.map(\.name) == ["Go decimal types", "Ideas for More Vivid Game Visuals"])
    #expect(cpu.culprits.first?.amount == "4.1 cores")

    let memory = try #require(findings.first { $0.resource == .memory })
    #expect(memory.headline == "Memory: 85% in use, pressure warn, 28 GiB swapped")
    #expect(memory.culprits.first?.key == "app:Parallels_Desktop")
    #expect(memory.culprits.first?.amount == "35 GiB")

    let disk = try #require(findings.first { $0.resource == .disk })
    #expect(disk.headline == "Disk: busy 100% of the time")
    #expect(disk.culprits.map(\.key) == ["t3:import:claudeAgent:d74036b6"])
    #expect(disk.culprits.first?.amount == "18 GiB written")
}

@Test func aQueueOfRunnableThreadsIsCPUStrainEvenBelowTheBusyThreshold() {
    let queued = machine(usedCores: 8, loadAverage: 40)
    #expect(Culprits.strained(queued) == [.cpu])
    #expect(Culprits.strained(machine(usedCores: 8, loadAverage: 20)).isEmpty)
    #expect(Culprits.strained(machine(usedCores: 12.5)) == [.cpu])
}

@Test func smallUsersAreNeverNamedAsACause() {
    let findings = Culprits.findings(machine: machine(usedCores: 14, cpuBusy: true),
                                     loads: [load("svc:a", cores: 0.2), load("svc:b", cores: 0.1)])
    #expect(findings.first?.culprits.isEmpty == true)
}

@Test func rankingFollowsWhatTheMachineIsShortOf() {
    let report = Culprits.report(machine: badNight, loads: badNightLoads, limit: 5)
    #expect(report.workloads.count == 5)
    #expect(report.workloadsTotal == 7)
    let order = report.workloads.map(\.load.key)
    // The Go build leads on CPU and is the only heavy writer.
    #expect(order.first == "t3:import:claudeAgent:d74036b6")
    #expect(report.workloads[0].flagged == [.cpu, .disk])
    #expect(report.workloads[0].dominant == .disk)
    // Under memory pressure the largest holder ranks ahead of light CPU users.
    let parallels = report.workloads.first { $0.load.key == "app:Parallels_Desktop" }
    #expect(parallels?.dominant == .memory)
    #expect(parallels?.flagged == [.memory])
    #expect(!order.contains("svc:ytt"))

    // With memory fine, the same holder drops below the CPU users.
    var calm = badNight
    calm.memState = "ok"
    calm.memPercent = 60
    let calmOrder = Culprits.report(machine: calm, loads: badNightLoads, limit: 7).workloads.map(\.load.key)
    #expect(calmOrder.firstIndex(of: "app:Parallels_Desktop")! > calmOrder.firstIndex(of: "t3:7b38366a")!)
}

@Test func sharesAreOfTheMachineAndASmallWriterOnAnIdleDiskIsNotAll() {
    let ranked = Culprits.rank(machine: machine(), loads: [load("svc:a", cores: 4, mem: 32 * gib, written: 100 * 1024 * 1024)], findings: [])
    #expect(abs(ranked[0].cpuShare - 0.25) < 1e-9)
    #expect(abs(ranked[0].memShare - 0.25) < 1e-9)
    // 100 MiB in 15 minutes against a floor of 10 MiB/s.
    #expect(ranked[0].diskShare < 0.02)
}

@Test func theReportSurvivesTheWire() throws {
    let report = Culprits.report(machine: badNight, loads: badNightLoads, limit: 12)
    let encoder = JSONEncoder()
    encoder.keyEncodingStrategy = .convertToSnakeCase
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let data = try encoder.encode(report)
    #expect(try decoder.decode(CulpritReport.self, from: data) == report)
    let text = String(decoding: data, as: UTF8.self)
    #expect(text.contains("\"thread_title\":\"Go decimal types\""))
    #expect(text.contains("\"disk_busy_percent\""))
}

@Test func aT3WebLinkBecomesTheDesktopAppsLink() {
    let web = "https://app.t3.codes/threads/5181b969-5fe9-4f81-9157-c18f97ebedb1/import%3AclaudeAgent%3Ad74036b6-2b0b-4cd3-a95c-27c09798dca1"
    #expect(T3Link.app(fromWeb: web)?.absoluteString
        == "t3code://threads/5181b969-5fe9-4f81-9157-c18f97ebedb1/import%3AclaudeAgent%3Ad74036b6-2b0b-4cd3-a95c-27c09798dca1")
    #expect(T3Link.app(fromWeb: nil) == nil)
    #expect(T3Link.app(fromWeb: "https://example.com/threads/a/b") == nil)
    #expect(T3Link.app(fromWeb: "https://app.t3.codes/threads/only-one") == nil)
    #expect(T3Link.app(fromWeb: "https://app.t3.codes/threads/a/b/c") == nil)
    #expect(T3Link.app(fromWeb: "https://app.t3.codes/threads/a/b?x=1") == nil)
}

@Test func placesAndAmountsReadShort() {
    #expect(CulpritFormat.place("/Users/m/work/github.com/squz/esfera2", home: "/Users/m") == "…/squz/esfera2")
    #expect(CulpritFormat.place("/Users/m/work/x", home: "/Users/m") == "~/work/x")
    #expect(CulpritFormat.place("/Users/mm/x", home: "/Users/m") == "/Users/mm/x")
    #expect(CulpritFormat.place("", home: "/Users/m") == "")
    #expect(CulpritFormat.cores(0.02) == "<0.1")
    #expect(CulpritFormat.cores(0) == "0.0")
    #expect(CulpritFormat.cores(15.2) == "15")
    #expect(CulpritFormat.bytes(4.2 * gib) == "4.2 GiB")
    #expect(CulpritFormat.bytes(14 * 1024 * 1024) == "14 MiB")
}

@Test func compactAlertFormattingCoversEachResource() {
    let busy = machine(usedCores: 6.4, loadAverage: 136, cpuBusy: true, memPercent: 85, memState: "warn",
                       swap: 28 * gib, diskIO: 61)
    #expect(CulpritFormat.alert(.cpu, machine: busy) == "6.4/16 busy, 136🧵 waiting")
    #expect(CulpritFormat.alert(.memory, machine: busy) == "85% used, warn, 28 GiB swap")
    #expect(CulpritFormat.alert(.disk, machine: busy) == "61% busy")

    let calmQueue = machine(usedCores: 13.0, loadAverage: 8, cpuBusy: true, memPercent: 92, memState: "ok", swap: 0)
    #expect(CulpritFormat.alert(.cpu, machine: calmQueue) == "13/16 busy")
    #expect(CulpritFormat.alert(.memory, machine: calmQueue) == "92% used")
}

@Test func internalAndExternalDiskAlertsAreSeparateFindingsWhenBothAreMeasured() throws {
    var both = machine(diskIO: 80)
    both.externalDiskBusyPercent = 75
    #expect(Culprits.strainedDiskGroups(both) == [.internal, .external])
    let findings = Culprits.findings(machine: both, loads: badNightLoads)
    #expect(findings.map(\.diskGroup) == [.internal, .external])
    #expect(findings.map(\.headline) == ["Internal disk: busy 80% of the time", "External disks: busy 75% of the time"])
    #expect(findings.map(\.label) == ["Int Disk", "Ext Disk"])
    #expect(Set(findings.map(\.id)).count == 2)
    #expect(CulpritFormat.alert(.disk, machine: both, diskGroup: .internal) == "80% busy")
    #expect(CulpritFormat.alert(.disk, machine: both, diskGroup: .external) == "75% busy")

    // Only the external drives are busy: one finding, for them.
    var external = machine(diskIO: 5)
    external.externalDiskBusyPercent = 90
    #expect(Culprits.strained(external) == [.disk])
    #expect(Culprits.findings(machine: external, loads: badNightLoads).map(\.diskGroup) == [.external])
    #expect(Culprits.strain(external)[.disk] == 0.9)

    // A workload named by both findings is flagged for disk once.
    let report = Culprits.report(machine: both, loads: badNightLoads, limit: 5)
    let flagged = try #require(report.workloads.first { $0.load.key == "t3:import:claudeAgent:d74036b6" })
    #expect(flagged.flagged.filter { $0 == .disk }.count == 1)
}

@Test func anExternalDriveAtRestRaisesNoAlertAndAnUnmeasuredOneKeepsTheOldFinding() {
    var quiet = machine(diskIO: 5)
    quiet.externalDiskBusyPercent = 3
    #expect(Culprits.findings(machine: quiet, loads: badNightLoads).isEmpty)
    // No external reading: the legacy single finding, with no group.
    let legacy = Culprits.findings(machine: machine(diskIO: 70), loads: badNightLoads)
    #expect(legacy.map(\.diskGroup) == [nil])
    #expect(legacy.first?.headline == "Disk: busy 70% of the time")
    #expect(legacy.first?.id == "disk")
}

@Test func theReportKeepsDecodingWithoutTheExternalFields() throws {
    var both = machine(diskIO: 80)
    both.externalDiskBusyPercent = 75
    let report = Culprits.report(machine: both, loads: badNightLoads, limit: 3)
    let round = try JSONDecoder().decode(CulpritReport.self, from: JSONEncoder().encode(report))
    #expect(round == report)
    // An older daemon's reply has neither `externalDiskBusyPercent` nor `diskGroup`.
    let old = Culprits.report(machine: machine(diskIO: 70), loads: badNightLoads, limit: 3)
    var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(old)) as? [String: Any])
    var m = try #require(json["machine"] as? [String: Any])
    m.removeValue(forKey: "externalDiskBusyPercent")
    json["machine"] = m
    let decoded = try JSONDecoder().decode(CulpritReport.self, from: JSONSerialization.data(withJSONObject: json))
    #expect(decoded.machine.externalDiskBusyPercent == nil)
    #expect(decoded.findings.first?.diskGroup == nil)
}
