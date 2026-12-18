// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import Loadmon
import LoadmonKit
import SwiftUI
import Testing

private let gib = Double(1 << 30)

/// Drawn by AppKit in an offscreen window, not ImageRenderer, which leaves menus, pickers and
/// scroll views as placeholders. LOADMON_RENDER_DIR keeps the image for a look.
@MainActor
private func renderDashboard(_ model: DashboardModel, name: String) throws -> NSBitmapImageRep {
    let size = NSSize(width: Panel.width, height: Panel.height(focused: model.focus != nil))
    let host = NSHostingView(rootView: Dashboard(model: model).environment(\.colorScheme, .light))
    host.frame = NSRect(origin: .zero, size: size)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.backgroundColor = .windowBackgroundColor
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    RunLoop.main.run(until: Date().addingTimeInterval(0.2))
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    if let dir = ProcessInfo.processInfo.environment["LOADMON_RENDER_DIR"],
       let png = rep.representation(using: .png, properties: [:]) {
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
    }
    return rep
}

/// Port 1 refuses at once, so the fetches the selection starts end without touching a daemon.
private let monkeyMan = PeerInfo(id: "monkey-man", name: "Monkey Man", ssh: "monkey-man.local", localPort: 1,
                                 remotePort: 18746, state: "up")

@MainActor
@Test func selectingAPeerReadsOnlyThatPeerAndClearsThisMacsView() throws {
    let model = DashboardModel()
    model.culprits = Culprits.report(
        machine: MachineLoad(seconds: 900, ncpu: 16, ramBytes: 128 * gib, usedCores: 3, unobservedCores: 0, loadAverage: 4,
                             cpuBusy: false, memPercent: 40, memState: "ok", swapBytes: 0, diskBusyPercent: 2),
        loads: [WorkloadLoad(key: "app:Local", kind: "app", title: "Local", cores: 2)], limit: 12)
    model.meters.activity = [10, 20, 30, 40]
    model.peers = [monkeyMan]
    #expect(model.endpoint == .local)
    #expect(model.hostName == "This Mac")

    model.selectHost("monkey-man")
    #expect(model.host?.id == "monkey-man")
    #expect(model.hostName == "Monkey Man")
    #expect(model.endpoint == DaemonEndpoint(localPort: 1, remotePort: 18746))
    // Nothing of this Mac's view survives into the peer's.
    #expect(model.culprits == nil)
    #expect(model.reading == nil)
    #expect(model.bins.isEmpty)
    // The menu-bar meters stay this Mac's.
    #expect(model.meters.activity == [10, 20, 30, 40])
    // A peer's home is unknown, so its paths are not shortened with this Mac's.
    #expect(model.home == "")

    model.selectHost("nobody")
    #expect(model.host == nil)
    #expect(model.endpoint == .local)
    #expect(model.home == NSHomeDirectory())
}

@MainActor
@Test func thePeerViewNamesTheMachineAndShowsItsOwnCapacity() throws {
    let model = DashboardModel()
    model.peers = [monkeyMan]
    model.selectHost("monkey-man")
    model.reading = DaemonStatus(cpu: 31, gpu: 37, net: 0.2, diskIO: 4, mem: 82, diskUsed: 61, netBytesPerSec: 12_000,
                                 diskBytesPerSec: 300_000, linkMbps: 866, interface: "en0", diskDevice: "disk3", api: 2)
    model.bins = (0..<TimeScale.columns).map { index in
        SeriesBin(cpu: 20 + Double(index % 30), gpu: 30, net: 1, disk: 3, mem: 80, diskUsed: 61, count: 1)
    }
    model.culprits = Culprits.report(
        machine: MachineLoad(seconds: 900, ncpu: 8, ramBytes: 16 * gib, usedCores: 2.2, unobservedCores: 0.1,
                             loadAverage: 3, cpuBusy: false, memPercent: 82, memState: "warn", swapBytes: 3.3 * gib,
                             diskBusyPercent: 5),
        loads: [WorkloadLoad(key: "app:Firefox", kind: "app", title: "Firefox", cores: 0.9, memBytes: 17.2 * gib),
                WorkloadLoad(key: "app:ChatGPT", kind: "app", title: "ChatGPT", cores: 0.02, memBytes: 3.8 * gib)],
        limit: 12)
    let rep = try renderDashboard(model, name: "peer-dashboard")
    #expect(rep.pixelsWide == Int(Panel.width * 2))
}

/// Live: `LOADMON_PEER_ADDR` is a daemon whose config.json names peers (a development daemon on
/// another port is fine) and `LOADMON_PEER` one of them. Reads the peer through the forward the
/// way the app does and renders the popover with what came back.
@MainActor
@Test(.enabled(if: ProcessInfo.processInfo.environment["LOADMON_PEER_ADDR"] != nil))
func aLivePeerAnswersThroughItsForward() throws {
    let environment = ProcessInfo.processInfo.environment
    let addr = try #require(environment["LOADMON_PEER_ADDR"])
    let wanted = environment["LOADMON_PEER"] ?? "monkey-man"
    let local = DaemonEndpoint(port: try #require(UInt16(addr.split(separator: ":").last ?? "")))
    let peers = PeerInfo.decode(try #require(DaemonClient.get("/v1/peers", from: local)))
    let peer = try #require(peers.first { $0.matches(wanted) })
    #expect(peer.state == "up")
    let status = try #require(DaemonClient.status(detail: true, from: peer.endpoint))
    let bins = try #require(DaemonClient.graph(process: nil, columns: TimeScale.columns, hourOnly: false, from: peer.endpoint))
    let report = try #require(DaemonClient.culprits(window: 900, limit: CulpritWindow.rows, from: peer.endpoint))
    #expect(bins.contains { !$0.isEmpty })
    #expect(report.machine.ncpu > 0)
    print("peer \(peer.name): cpu \(status.cpu)% mem \(status.mem)% on \(status.interface); "
        + "\(report.machine.ncpu) cores, \(Int(report.machine.ramBytes / gib)) GiB RAM; "
        + "\(bins.filter { !$0.isEmpty }.count)/\(bins.count) graph columns; top workloads: "
        + report.workloads.prefix(3).map { $0.load.name }.joined(separator: ", "))

    let model = DashboardModel()
    model.peers = peers
    model.selectHost(peer.id)
    model.reading = status
    model.bins = bins
    model.culprits = report
    _ = try renderDashboard(model, name: "peer-dashboard-live")
}
