// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

private let gib = Double(1 << 30)
private let windowsID = "8e693657-4e75-46f3-aad1-245d7f6b797b"
private let sessionA = "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"
private let sqlPID = 4120
private let sqlStart: Int64 = 638_000_000_000_000_000
private let vmKey = "app:Windows_11"

private func rankMachine() -> MachineLoad {
    MachineLoad(seconds: 5, ncpu: 8, ramBytes: 64 * gib, usedCores: 4, unobservedCores: 0,
                loadAverage: nil, cpuBusy: false, memPercent: 80, memState: "ok",
                swapBytes: 0, diskBusyPercent: 0)
}

private func vm(cores: Double = 2, mem: Double = 36 * gib) -> WorkloadLoad {
    WorkloadLoad(key: vmKey, kind: "app", title: "Windows 11", cores: cores, memBytes: mem, liveProcesses: 40)
}

private func processJSON(pid: Int, name: String, start: Int64, ticks: Int64, bytes: Int64) -> String {
    #"{"pid":\#(pid),"name":"\#(name)","start_utc_ticks":\#(start),"cpu_ticks":\#(ticks),"working_set_bytes":\#(bytes)}"#
}

private func frame(id: String, session: String, atMs: Int64, processes: String, version: Int = 1) -> GuestFrame? {
    let json = """
    {"version":\(version),"guest_id":"\(id)","session_id":"\(session)","logical_processors":16,\
    "sampled_at_unix_ms":\(atMs),"processes":[\(processes)]}
    """
    return GuestFrame.decode(Data(json.utf8))
}

private func sql(atMs: Int64, ticks: Int64, bytes: Int64, session: String = sessionA, name: String = "sqlservr") throws -> GuestFrame {
    let body = processJSON(pid: sqlPID, name: name, start: sqlStart, ticks: ticks, bytes: bytes)
    return try #require(frame(id: windowsID, session: session, atMs: atMs, processes: body))
}

private func mapped(icon: String? = nil) -> GuestVM {
    GuestVM(id: windowsID, runtimeKey: vmKey, name: "Windows 11", iconFile: icon)
}

private func sum(_ loads: [WorkloadLoad], _ field: KeyPath<WorkloadLoad, Double>) -> Double {
    loads.reduce(0) { $0 + $1[keyPath: field] }
}

@Test func anUnmappedPeerDoesNotDebitALocalProcess() throws {
    let monkey = WorkloadLoad(key: "app:Monkeyman", kind: "app", title: "Monkeyman", cores: 1.5, memBytes: 8 * gib)
    let namesake = WorkloadLoad(key: "svc:sql", kind: "svc", title: "sqlservr", cores: 0.6, memBytes: 4 * gib)
    let desktop = WorkloadLoad(key: "app:Parallels_Desktop", kind: "app", title: "Parallels Desktop", cores: 0.4, memBytes: 2 * gib)
    let host = vm()
    let peerBody = processJSON(pid: 99, name: "sqlservr", start: 1, ticks: 9_000_000_000, bytes: Int64(40 * gib))
    let peer = try #require(frame(id: "monkeyman", session: sessionA, atMs: 1_800_000_000_000, processes: peerBody))
    let loads = [monkey, namesake, desktop, host]

    let ignored = GuestAttribution.apply(loads: loads, guests: [], frames: ["monkeyman": .init(latest: peer)], now: peer.sampledAt)
    #expect(ignored == loads)

    let unmapped = GuestAttribution.apply(
        loads: loads, guests: [mapped()], frames: ["monkeyman": .init(latest: peer)], now: peer.sampledAt)
    #expect(unmapped == loads)
    #expect(!unmapped.contains { $0.kind == "guest" })
}

@Test func aMappedGuestKeepsItsIdentityAndOnlyReducesItsRuntime() throws {
    let monkey = WorkloadLoad(key: "app:Monkeyman", kind: "app", title: "Monkeyman", cores: 1.5, memBytes: 8 * gib)
    let namesake = WorkloadLoad(key: "svc:sql", kind: "svc", title: "sqlservr", cores: 0.6, memBytes: 4 * gib)
    let desktop = WorkloadLoad(key: "app:Parallels_Desktop", kind: "app", title: "Parallels Desktop", cores: 0.4, memBytes: 2 * gib)
    let host = vm()
    let loads = [monkey, namesake, desktop, host]
    let t0: Int64 = 1_800_000_000_000
    let prior = try sql(atMs: t0, ticks: 1_000_000_000, bytes: Int64(30 * gib))
    let latest = try sql(atMs: t0 + 5_000, ticks: 1_000_000_000 + 75_000_000, bytes: Int64(34 * gib))
    let peerBody = processJSON(pid: 99, name: "sqlservr", start: 1, ticks: 9_000_000_000, bytes: Int64(40 * gib))
    let peer = try #require(frame(id: "monkeyman", session: sessionA, atMs: t0 + 5_000, processes: peerBody))
    let frames = [
        "monkeyman": GuestAttribution.Sample(latest: peer),
        windowsID.uppercased(): GuestAttribution.Sample(latest: latest, prior: prior),
    ]

    let first = GuestAttribution.apply(loads: loads, guests: [mapped()], frames: [windowsID: .init(latest: latest)], now: latest.sampledAt)
    let opened = try #require(first.first { $0.kind == "guest" })
    #expect(opened.cores == 0)
    #expect(opened.memBytes == 34 * gib)

    let out = GuestAttribution.apply(loads: loads, guests: [mapped()], frames: frames, now: latest.sampledAt)
    #expect(out.first { $0.key == monkey.key } == monkey)
    #expect(out.first { $0.key == namesake.key } == namesake)
    #expect(out.first { $0.key == desktop.key } == desktop)
    let residual = try #require(out.first { $0.key == vmKey })
    #expect(residual.kind == "app")
    #expect(residual.cores == 0.5)
    #expect(residual.memBytes == 2 * gib)
    let row = try #require(out.first { $0.kind == "guest" })
    #expect(row.key == "guest:\(windowsID):\(sqlPID):\(sqlStart)")
    #expect(row.title == "sqlservr")
    #expect(row.vmName == "Windows 11")
    #expect(row.cores == 1.5)
    #expect(row.memBytes == 34 * gib)
    #expect(out.filter { $0.kind == "guest" }.count == 1)
    let report = Culprits.report(machine: rankMachine(), loads: out, limit: 12)
    #expect(report.machine.ncpu == 8)
    #expect(report.machine.ramBytes == 64 * gib)
    #expect(report.machine.usedCores == 4)

    let again = GuestAttribution.apply(loads: loads, guests: [mapped()], frames: frames, now: latest.sampledAt)
    #expect(again.first { $0.kind == "guest" }?.key == row.key)
    #expect(again.first { $0.kind == "guest" }?.vmName == "Windows 11")

    let restarted = try sql(atMs: t0 + 10_000, ticks: 50_000_000_000, bytes: Int64(10 * gib),
                            session: "bbbbbbbb-bbbb-bbbb-bbbb-bbbbbbbbbbbb")
    let afterRestart = GuestAttribution.apply(
        loads: loads, guests: [mapped()],
        frames: [windowsID: .init(latest: restarted, prior: latest)], now: restarted.sampledAt)
    let held = try #require(afterRestart.first { $0.kind == "guest" })
    #expect(held.key == row.key)
    #expect(held.cores == 0)
    #expect(held.memBytes == 10 * gib)
}

@Test func sqlServerAt34Of36OutranksTheResidual() throws {
    let host = vm()
    let latest = try sql(atMs: 1_800_000_005_000, ticks: 0, bytes: Int64(34 * gib))
    let out = GuestAttribution.apply(loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: latest)], now: latest.sampledAt)
    let residual = try #require(out.first { $0.key == vmKey })
    let row = try #require(out.first { $0.kind == "guest" })
    #expect(residual.memBytes == 2 * gib)
    #expect(row.memBytes == 34 * gib)
    #expect(row.vmName == "Windows 11")
    let order = Culprits.rank(machine: rankMachine(), loads: out, findings: []).map(\.load.key)
    #expect(order.first == row.key)
    #expect(order.firstIndex(of: row.key)! < order.firstIndex(of: vmKey)!)
}

@Test func sqlServerAt4Of36LeavesTheVmAt32() throws {
    let host = vm()
    let latest = try sql(atMs: 1_800_000_005_000, ticks: 0, bytes: Int64(4 * gib))
    let out = GuestAttribution.apply(loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: latest)], now: latest.sampledAt)
    let residual = try #require(out.first { $0.key == vmKey })
    let row = try #require(out.first { $0.kind == "guest" })
    #expect(row.memBytes == 4 * gib)
    #expect(residual.memBytes == 32 * gib)
    let order = Culprits.rank(machine: rankMachine(), loads: out, findings: []).map(\.load.key)
    #expect(order.first == vmKey)
    #expect(order.firstIndex(of: vmKey)! < order.firstIndex(of: row.key)!)
}

@Test func guestUseIsCappedAtTheHostCharge() throws {
    let host = vm()
    let beforeCores = sum([host], \.cores)
    let beforeMem = sum([host], \.memBytes)
    let heavy = processJSON(pid: sqlPID, name: "sqlservr", start: sqlStart, ticks: 0, bytes: Int64(30 * gib))
    let other = processJSON(pid: 80, name: "other", start: 7, ticks: 0, bytes: Int64(30 * gib))
    let latest = try #require(frame(id: windowsID, session: sessionA, atMs: 1_800_000_005_000, processes: "\(heavy),\(other)"))
    // CPU over the host charge: give the prior a baseline and a delta larger than the VM's cores.
    let priorHeavy = processJSON(pid: sqlPID, name: "sqlservr", start: sqlStart, ticks: 0, bytes: 0)
    let priorOther = processJSON(pid: 80, name: "other", start: 7, ticks: 0, bytes: 0)
    let prior = try #require(frame(id: windowsID, session: sessionA, atMs: 1_800_000_000_000, processes: "\(priorHeavy),\(priorOther)"))
    let laterHeavy = processJSON(pid: sqlPID, name: "sqlservr", start: sqlStart, ticks: 25_000_000, bytes: Int64(30 * gib))
    let laterOther = processJSON(pid: 80, name: "other", start: 7, ticks: 225_000_000, bytes: Int64(30 * gib))
    let later = try #require(frame(id: windowsID, session: sessionA, atMs: 1_800_000_005_000, processes: "\(laterHeavy),\(laterOther)"))
    let out = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: later, prior: prior)], now: later.sampledAt)
    let residual = try #require(out.first { $0.key == vmKey })
    #expect(residual.cores == 0)
    #expect(residual.memBytes == 0)
    let guests = out.filter { $0.kind == "guest" }
    #expect(guests.count == 2)
    #expect(abs(sum(guests, \.cores) - 2) < 1e-9)
    #expect(sum(guests, \.memBytes) == 36 * gib)
    #expect(sum(out, \.cores) == beforeCores)
    #expect(sum(out, \.memBytes) == beforeMem)
    #expect(latest.guestId == windowsID)
}

@Test func anUnrankedGuestStillReducesTheResidual() throws {
    let host = vm()
    let sqlBody = processJSON(pid: sqlPID, name: "sqlservr", start: sqlStart, ticks: 50_000_000, bytes: Int64(34 * gib))
    let helper = processJSON(pid: 50, name: "helper", start: 3, ticks: 5_000_000, bytes: 200 << 20)
    let priorSQL = processJSON(pid: sqlPID, name: "sqlservr", start: sqlStart, ticks: 0, bytes: 0)
    let priorHelper = processJSON(pid: 50, name: "helper", start: 3, ticks: 0, bytes: 0)
    let prior = try #require(frame(id: windowsID, session: sessionA, atMs: 1_800_000_000_000, processes: "\(priorSQL),\(priorHelper)"))
    let latest = try #require(frame(id: windowsID, session: sessionA, atMs: 1_800_000_005_000, processes: "\(sqlBody),\(helper)"))
    let out = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: latest, prior: prior)], now: latest.sampledAt)
    let residual = try #require(out.first { $0.key == vmKey })
    #expect(residual.memBytes == 36 * gib - 34 * gib - Double(200 << 20))
    #expect(abs(residual.cores - 0.9) < 1e-9)
    #expect(out.contains { $0.title == "sqlservr" })
    #expect(!out.contains { $0.title == "helper" })
    // The helper is not a row, so the listed total is the host charge minus that helper.
    #expect(sum(out, \.memBytes) == 36 * gib - Double(200 << 20))
    #expect(abs(sum(out, \.cores) - 1.9) < 1e-9)
}

@Test func aMissingOrStaleFrameLeavesTheHostChargeOnTheVm() throws {
    let host = vm()
    let missing = GuestAttribution.apply(loads: [host], guests: [mapped()], frames: [:], now: 1_800_000_000)
    #expect(missing == [host])

    let stale = try sql(atMs: 1_800_000_000_000, ticks: 0, bytes: Int64(34 * gib))
    let tooOld = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: stale)], now: stale.sampledAt + 31)
    #expect(tooOld == [host])

    let held = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: stale)], now: stale.sampledAt + GuestAttribution.staleAfter)
    #expect(held.contains { $0.kind == "guest" && $0.memBytes == 34 * gib })

    let ahead = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: stale)], now: stale.sampledAt - 1)
    #expect(ahead == [host])

    let other = #"{"version":2,"guest_id":"\#(windowsID)","session_id":"\#(sessionA)","logical_processors":16,"sampled_at_unix_ms":1800000000000,"processes":[]}"#
    #expect(GuestFrame.decode(Data(other.utf8)) == nil)
    let built = GuestFrame(version: 2, guestId: windowsID, sessionId: sessionA, logicalProcessors: 16,
                           sampledAtUnixMs: 1_800_000_000_000, processes: [])
    let rejected = GuestAttribution.apply(loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: built)], now: built.sampledAt)
    #expect(rejected == [host])

    let absent = GuestAttribution.apply(loads: [namesakeHost()], guests: [mapped()], frames: [windowsID: .init(latest: stale)], now: stale.sampledAt)
    #expect(absent == [namesakeHost()])
    #expect(!absent.contains { $0.kind == "guest" })
}

private func namesakeHost() -> WorkloadLoad {
    WorkloadLoad(key: "app:NotTheVm", kind: "app", title: "Windows 11", cores: 2, memBytes: 36 * gib)
}

@Test func aHeavyReportThenAStoppedOneRaisesTheResidualWithoutGrowingTheMac() throws {
    let machine = rankMachine()
    let host = vm()
    let t0: Int64 = 1_800_000_000_000
    let base: Int64 = 1_000_000_000
    let heavyTicks = base + 75_000_000
    let idleTicks = heavyTicks + 2_500_000
    let prior = try sql(atMs: t0, ticks: base, bytes: Int64(20 * gib))
    let heavy = try sql(atMs: t0 + 5_000, ticks: heavyTicks, bytes: Int64(34 * gib))
    let idle = try sql(atMs: t0 + 10_000, ticks: idleTicks, bytes: Int64(4 * gib))
    let stopped = try #require(frame(id: windowsID, session: sessionA, atMs: t0 + 15_000, processes: ""))

    let heavyLoads = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: heavy, prior: prior)], now: heavy.sampledAt)
    let idleLoads = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: idle, prior: heavy)], now: idle.sampledAt)
    let stoppedLoads = GuestAttribution.apply(
        loads: [host], guests: [mapped()], frames: [windowsID: .init(latest: stopped, prior: idle)], now: stopped.sampledAt)

    let heavySQL = try #require(heavyLoads.first { $0.kind == "guest" })
    let heavyVM = try #require(heavyLoads.first { $0.key == vmKey })
    #expect(heavySQL.memBytes == 34 * gib)
    #expect(heavySQL.cores == 1.5)
    #expect(heavyVM.memBytes == 2 * gib)
    #expect(heavyVM.cores == 0.5)

    let idleSQL = try #require(idleLoads.first { $0.kind == "guest" })
    let idleVM = try #require(idleLoads.first { $0.key == vmKey })
    #expect(idleSQL.key == heavySQL.key)
    #expect(idleSQL.vmName == heavySQL.vmName)
    #expect(idleSQL.memBytes == 4 * gib)
    #expect(abs(idleSQL.cores - 0.05) < 1e-9)
    #expect(idleVM.memBytes == 32 * gib)
    #expect(abs(idleVM.cores - 1.95) < 1e-9)

    #expect(!stoppedLoads.contains { $0.kind == "guest" })
    let stoppedVM = try #require(stoppedLoads.first { $0.key == vmKey })
    #expect(stoppedVM.memBytes == 36 * gib)
    #expect(stoppedVM.cores == 2)

    for loads in [heavyLoads, idleLoads, stoppedLoads] {
        let report = Culprits.report(machine: machine, loads: loads, limit: 12)
        #expect(report.machine == machine)
        #expect(sum(loads, \.memBytes) == 36 * gib)
        #expect(abs(sum(loads, \.cores) - 2) < 1e-9)
    }
    let ranked = Culprits.rank(machine: machine, loads: heavyLoads, findings: [])
    #expect(ranked.first { $0.load.kind == "guest" }?.processes.isEmpty == true)
    #expect(ranked.contains { $0.load.key == vmKey && $0.load.kind == "app" })
}

@Test func theRowPrefixUsesTheStubAppsIconAndTheVmName() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-vm-icon-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    let bare = try iconBundle(root: root, folder: "Bare.app", plistName: "VmStubIcon", file: "VmStubIcon.icns")
    let explicit = try iconBundle(root: root, folder: "Named.app", plistName: "OtherIcon.icns", file: "OtherIcon.icns")
    #expect(URL(fileURLWithPath: bare).lastPathComponent == "VmStubIcon.icns")
    #expect(URL(fileURLWithPath: explicit).lastPathComponent == "OtherIcon.icns")
    #expect(!bare.contains("WinAppHelper"))

    let latest = try sql(atMs: 1_800_000_005_000, ticks: 0, bytes: Int64(34 * gib))
    let out = GuestAttribution.apply(
        loads: [vm()], guests: [mapped(icon: bare)], frames: [windowsID: .init(latest: latest)], now: latest.sampledAt)
    let row = try #require(out.first { $0.kind == "guest" })
    #expect(row.rowMark.iconFile == bare)
    #expect(row.rowMark.label == "Windows 11")
    #expect(row.name == "sqlservr")
    let vmRow = try #require(out.first { $0.key == vmKey })
    #expect(vmRow.rowMark.iconFile == nil)
    #expect(vmRow.rowMark.label == "App")

    let escaped = root.appendingPathComponent("Escape.app")
    try FileManager.default.createDirectory(at: escaped.appendingPathComponent("Contents/Resources"), withIntermediateDirectories: true)
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>CFBundleIconFile</key><string>../secret.icns</string></dict></plist>
    """
    try plist.write(to: escaped.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
    #expect(GuestVMIcon.file(bundle: escaped.path) == nil)
}

private func iconBundle(root: URL, folder: String, plistName: String, file: String) throws -> String {
    let bundle = root.appendingPathComponent(folder)
    let resources = bundle.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>CFBundleIconFile</key><string>\(plistName)</string></dict></plist>
    """
    try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
    try Data([0, 1, 2, 3]).write(to: resources.appendingPathComponent(file))
    try Data([9]).write(to: resources.appendingPathComponent("WinAppHelper.icns"))
    return try #require(GuestVMIcon.file(bundle: bundle.path))
}
