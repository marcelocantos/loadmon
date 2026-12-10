// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import Loadmon
import LoadmonKit
import ServiceManagement
import SwiftUI
import Testing

private let gib = Double(1 << 30)
private let goKey = "t3:import:claudeAgent:d74036b6-2b0b-4cd3-a95c-27c09798dca1"

/// The machine on 2026-12-02, as `/v1/culprits` would have reported it.
private func badNight() -> CulpritReport {
    let machine = MachineLoad(seconds: 900, ncpu: 16, ramBytes: 128 * gib, usedCores: 15.2, unobservedCores: 2.9,
                              loadAverage: 368, cpuBusy: true, memPercent: 85, memState: "warn", swapBytes: 28 * gib,
                              diskBusyPercent: 100)
    let web = "https://app.t3.codes/threads/5181b969-5fe9-4f81-9157-c18f97ebedb1/"
    let loads = [
        WorkloadLoad(key: goKey, kind: "t3", title: "T3 thread d74036b6", threadTitle: "Go decimal types", driverState: "active",
                     link: web + "import%3AclaudeAgent%3Ad74036b6-2b0b-4cd3-a95c-27c09798dca1",
                     project: "/Users/m/work/github.com/golang/go", cores: 4.1, memBytes: 3.9 * gib,
                     writtenBytes: 18.1 * gib, readBytes: 5.5 * gib, liveProcesses: 14),
        WorkloadLoad(key: "t3:7b38366a-2202-4e96-acb7-59cce6dae6ad", kind: "t3", title: "T3 thread 7b38366a",
                     threadTitle: "Ideas for More Vivid Game Visuals", driverState: "active",
                     link: web + "7b38366a-2202-4e96-acb7-59cce6dae6ad", project: "/Users/m/work/github.com/squz/esfera2",
                     cores: 3.6, memBytes: 1.3 * gib, writtenBytes: 0.01 * gib, liveProcesses: 24),
        WorkloadLoad(key: "agent:claude:21860-1", kind: "agent", title: "claude pid 21860", cores: 2.3,
                     memBytes: 10.5 * gib, liveProcesses: 32, incidentsOpen: 1),
        WorkloadLoad(key: "app:T3_Code__Beta_", kind: "app", title: "T3 Code (Beta)", cores: 1.1, memBytes: 7.6 * gib,
                     writtenBytes: 5.3 * gib, liveProcesses: 87),
        WorkloadLoad(key: "app:Parallels_Desktop", kind: "app", title: "Parallels Desktop", cores: 0.05,
                     memBytes: 34.6 * gib, liveProcesses: 4, incidentsOpen: 1),
        WorkloadLoad(key: "svc:mnemo", kind: "svc", title: "mnemo", cores: 0.04, memBytes: 5.3 * gib, liveProcesses: 1),
    ]
    var report = Culprits.report(machine: machine, loads: loads, limit: 12)
    for index in report.workloads.indices where report.workloads[index].load.key == goKey {
        report.workloads[index].processes = [
            ProcessLoad(pid: 83518, name: "go", cwd: "/Volumes/Storage/worktrees/go-pin-allbash/src", live: true,
                        cores: 0.62, memBytes: 138 * 1024 * 1024, writtenBytes: 3.8 * gib),
            ProcessLoad(pid: 28017, name: "go.test", cwd: "/Volumes/Storage/worktrees/go-pin-allbash/src/cmd/go", live: false,
                        cores: 0.36, memBytes: 47 * 1024 * 1024, writtenBytes: 19 * 1024 * 1024),
        ]
    }
    return report
}

@MainActor
private func render(_ report: CulpritReport?, expanded: Set<String> = [], width: CGFloat = 528,
                    name: String) throws -> NSBitmapImageRep {
    let view = CulpritsView(report: report, window: .constant(600), home: "/Users/m", expanded: expanded)
        .frame(width: width)
        .fixedSize(horizontal: false, vertical: true)
        .padding(8)
        .background(Color.white)
        .environment(\.colorScheme, .light)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    let rep = NSBitmapImageRep(cgImage: try #require(renderer.cgImage))
    // LOADMON_RENDER_DIR keeps the images for a look.
    if let dir = ProcessInfo.processInfo.environment["LOADMON_RENDER_DIR"],
       let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }
    return rep
}

@MainActor
@Test func theCulpritListLaysOutAndARowOpensToItsProcesses() throws {
    let report = badNight()
    #expect(report.findings.count == 3)
    let closed = try render(report, name: "culprits")
    let open = try render(report, expanded: [goKey], name: "culprits-open")
    // An opened row adds its process lines below it.
    #expect(open.pixelsHigh > closed.pixelsHigh + 40)
    #expect(open.pixelsWide == closed.pixelsWide)
    // Before the daemon answers there is one line, far shorter than the list.
    let waiting = try render(nil, name: "culprits-waiting")
    #expect(waiting.pixelsHigh < closed.pixelsHigh / 3)
}

@MainActor
@Test func aQuietMachineSaysSoAndStillListsTheHeaviest() throws {
    var report = badNight()
    report.findings = []
    let quiet = try render(report, name: "culprits-quiet")
    #expect(quiet.pixelsHigh < (try render(badNight(), name: "culprits")).pixelsHigh)
}

@MainActor
@Test func cpuAndDiskAlertsFitOnOneLineAndMoreWrap() throws {
    var two = badNight()
    two.machine.usedCores = 6.4
    two.machine.loadAverage = 136
    two.machine.diskBusyPercent = 61
    two.findings = two.findings.filter { $0.resource != .memory }
    #expect(two.findings.count == 2)

    var one = two
    one.findings = Array(two.findings.prefix(1))

    var quiet = two
    quiet.findings = []

    let zeroChips = try render(quiet, name: "culprits-quiet-row")
    let oneChip = try render(one, name: "culprits-one-alert")
    let twoChips = try render(two, name: "culprits-two-alerts")
    // The window selector, CPU chip and Disk chip all share one row.
    #expect(oneChip.pixelsHigh == zeroChips.pixelsHigh)
    #expect(twoChips.pixelsHigh == oneChip.pixelsHigh)

    // With three alerts alongside the window selector, the overflow wraps onto a second line.
    let threeWide = try render(badNight(), name: "culprits-three-alerts")
    #expect(threeWide.pixelsHigh > twoChips.pixelsHigh + 20)
}

@Test func columnBarsScaleRelativeToTheHeaviestWorkloadInEachColumn() {
    let report = badNight()
    let scale = ColumnScale(workloads: report.workloads)
    // Heaviest in each column fills 100%, others scale proportionally.
    #expect(scale.coresFraction(4.1) == 1.0)
    #expect(abs(scale.coresFraction(2.05) - 0.5) < 1e-9)
    #expect(scale.coresFraction(0) == 0)

    #expect(scale.memFraction(34.6 * gib) == 1.0)
    #expect(abs(scale.memFraction(17.3 * gib) - 0.5) < 1e-9)
    #expect(scale.memFraction(512) == 0)

    #expect(scale.writtenFraction(18.1 * gib) == 1.0)
    #expect(scale.writtenFraction(0) == 0)
    // Sub-KiB writes format as "0", so they do not draw a bar.
    #expect(scale.writtenFraction(512) == 0)
}

@Test func systemProbeStateReflectsServiceRegistrationAndDaemonConnection() {
    #expect(SystemProbeState.resolve(serviceStatus: .notRegistered, daemonConnected: false) == .disabled)
    #expect(SystemProbeState.resolve(serviceStatus: .notFound, daemonConnected: false) == .disabled)
    #expect(SystemProbeState.resolve(serviceStatus: .requiresApproval, daemonConnected: false) == .requiresApproval)
    #expect(SystemProbeState.resolve(serviceStatus: .enabled, daemonConnected: false) == .starting)
    #expect(SystemProbeState.resolve(serviceStatus: .enabled, daemonConnected: true) == .active)
    // If the daemon already sees a live probe socket, report active regardless of SMAppService cache lag.
    #expect(SystemProbeState.resolve(serviceStatus: .notRegistered, daemonConnected: true) == .active)
}

@MainActor
@Test func culpritReportCopiesMarkdownHTMLAndRTFOnOneItem() throws {
    let report = badNight()
    var culprit = try #require(report.workloads.first { $0.load.key == goKey })
    culprit.load.threadTitle = "Go <decimal> & types"
    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }

    try #require(CulpritClipboardReport(culprit, machine: report.machine).copy(to: pasteboard))
    let items = try #require(pasteboard.pasteboardItems)
    try #require(items.count == 1)
    let item = try #require(items.first)
    let markdown = try #require(item.string(forType: CulpritClipboardReport.markdownType))
    #expect(item.string(forType: .string) == markdown)
    #expect(markdown.contains("## Top processes"))
    #expect(markdown.contains("PID 28017, ended"))
    #expect(markdown.contains("Thread: https://app.t3.codes/"))
    let html = try #require(item.string(forType: .html))
    #expect(html.contains("Go &lt;decimal&gt; &amp; types"))
    #expect(html.contains("<h2>Top processes</h2>"))
    let rtf = try #require(item.data(forType: .rtf))
    let decoded = try NSAttributedString(data: rtf, options: [.documentType: NSAttributedString.DocumentType.rtf],
                                         documentAttributes: nil)
    #expect(decoded.string.contains("Go <decimal> & types"))
    #expect(decoded.string.contains("PID 28017, ended"))
}

@MainActor
@Test func culpritIncidentEvidenceCanBeCopiedForInvestigation() throws {
    let data = Data("""
        {"truncated":false,"incidents":[{
          "id":222,"rule":"orphan","severity":"warn","opened":1796471160,
          "evidence":{"finding":"An idle workload still used CPU.","window":600,"processes":[
            {"id":"process-key","pid":9926,"name":"Unity","cwd":"/work/example","cpu_cores":0.25,
             "mem_bytes":1048576,"written_bytes":4096}
          ]}
        }]}
        """.utf8)
    let decoder = JSONDecoder()
    decoder.keyDecodingStrategy = .convertFromSnakeCase
    let incident = try #require(try decoder.decode(CulpritIncidentPage.self, from: data).incidents.first)
    #expect(incident.title.contains("#222"))
    let url = try #require(CulpritIncidentPage.requestURL(base: "http://127.0.0.1:18746",
                                                       workload: "t3:import:example&state=all"))
    let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
    #expect(items == [.init(name: "state", value: "open"), .init(name: "workload", value: "t3:import:example&state=all")])

    let pasteboard = NSPasteboard.withUniqueName()
    defer { pasteboard.releaseGlobally() }
    try #require(incident.clipboardReport(workload: "t3:example").copy(to: pasteboard))
    let text = try #require(pasteboard.string(forType: .string))
    #expect(text.contains("An idle workload still used CPU."))
    #expect(text.contains("loadmonctl incident 222"))
    #expect(text.contains("Unity (PID 9926)"))
    #expect(text.contains("/work/example"))
}

@Test func aHoverSnapsToAFiveSecondSampleInsideTheHourAndAMinuteBeyondIt() throws {
    let now = 1_800_000_000.0
    #expect(CulpritScrub.instant(age: 0, now: now) == now)
    #expect(CulpritScrub.instant(age: 2, now: now) == now)
    #expect(CulpritScrub.instant(age: 3, now: now) == now - 5)
    #expect(CulpritScrub.instant(age: CulpritScrub.ringHorizon, now: now) == now - CulpritScrub.ringHorizon)
    // Past the rings the daemon has minute rows: the sample is the start of the minute under the pointer.
    let threeDays = 3 * 86_400.0
    let minute = try #require(CulpritScrub.instant(age: threeDays, now: now + 17))
    #expect(minute.truncatingRemainder(dividingBy: 60) == 0)
    #expect(minute <= now + 17 - threeDays && minute > now + 17 - threeDays - 60)
    #expect(CulpritScrub.instant(age: CulpritScrub.horizon, now: now) != nil)
    #expect(CulpritScrub.instant(age: CulpritScrub.horizon + 1, now: now) == nil)
    #expect(CulpritScrub.instant(age: .infinity, now: now) == nil)
}

@Test func aClickHoldsTheSampleAndLeavingReturnsToNow() {
    let now = 1_800_000_000.0
    var state = CulpritPin.State()

    state = CulpritPin.hover(age: 12, now: now, state: state)
    #expect(state.pinnedAt == nil)
    #expect(state.scrubAt == now - 10)

    // An old moment is a sample too, not an "unavailable" pointer.
    state = CulpritPin.hover(age: 2 * 86_400, now: now, state: state)
    #expect(state.scrubAt == CulpritScrub.instant(age: 2 * 86_400, now: now))
    #expect(!state.unavailable)
    state = CulpritPin.hover(age: 12, now: now, state: state)
    #expect(!state.unavailable)

    state = CulpritPin.hover(age: nil, now: now, state: state)
    #expect(state == CulpritPin.State())

    state = CulpritPin.click(age: 12, now: now, state: state)
    #expect(state.pinnedAt == now - 10)
    #expect(state.scrubAt == now - 10)

    let held = state
    state = CulpritPin.hover(age: 40, now: now, state: state)
    #expect(state == held)
    state = CulpritPin.hover(age: nil, now: now, state: state)
    #expect(state == held)

    state = CulpritPin.click(age: 40, now: now, state: state)
    #expect(state.pinnedAt == nil)
    #expect(state.scrubAt == now - 40)
    #expect(!state.unavailable)
    state = CulpritPin.hover(age: nil, now: now, state: state)
    #expect(state == CulpritPin.State())

    // A click on a three-day-old moment holds that minute.
    state = CulpritPin.click(age: 3 * 86_400, now: now, state: state)
    let old = CulpritScrub.instant(age: 3 * 86_400, now: now)
    #expect(old != nil)
    #expect(state.pinnedAt == old)
    #expect(state.scrubAt == old)
    state = CulpritPin.click(age: 3 * 86_400, now: now, state: state)
    #expect(state.pinnedAt == nil)
    state = CulpritPin.hover(age: nil, now: now, state: state)

    state = CulpritPin.click(age: CulpritScrub.horizon + 1, now: now, state: state)
    #expect(state.pinnedAt == nil)
    #expect(state.scrubAt == nil)
    #expect(state.unavailable)
    state = CulpritPin.hover(age: nil, now: now, state: state)
    #expect(state == CulpritPin.State())

    let pinned = CulpritPin.click(age: 12, now: now, state: .init())
    let released = CulpritPin.click(age: CulpritScrub.horizon + 1, now: now, state: pinned)
    #expect(released.pinnedAt == nil)
    #expect(released.unavailable)
    #expect(released.scrubAt == nil)
}

@MainActor
@Test func diskAlertChipsUseTheGraphsOrangeForInternalAndBrownForExternal() throws {
    var report = badNight()
    report.machine.diskBusyPercent = 82
    report.machine.externalDiskBusyPercent = 71
    report.findings = Culprits.findings(machine: report.machine, loads: report.workloads.map(\.load))
        .filter { $0.resource == .disk }
    #expect(report.findings.map(\.diskGroup) == [.internal, .external])
    #expect(report.findings[0].color == Palette.colors[3])
    #expect(report.findings[1].color == Palette.colors[6])
    #expect(Palette.channels[3].name == "Int")
    #expect(Palette.channels[6].name == "Ext")
    // The brown is a much darker orange: same hue family, far lower brightness.
    let orange = Palette.channels[3], brown = Palette.channels[6]
    #expect(brown.r < orange.r && brown.g < orange.g && brown.b < orange.b)
    #expect(brown.r > brown.g && brown.g > brown.b)
    let image = try render(report, name: "culprits-disk-groups")
    // Both chips share the row with the window selector.
    let one = { () -> CulpritReport in var r = report; r.findings = [report.findings[0]]; return r }()
    #expect(image.pixelsHigh == (try render(one, name: "culprits-disk-int-only")).pixelsHigh)
}
