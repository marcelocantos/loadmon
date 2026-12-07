// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

private let gib = Double(1 << 30)
private let guestID = "8e693657-4e75-46f3-aad1-245d7f6b797b"

private func frame(atMs: Int64, ticks: Int64, bytes: Int64, id: String = guestID) -> String {
    """
    {"version":1,"guest_id":"\(id)","session_id":"aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",\
    "logical_processors":16,"sampled_at_unix_ms":\(atMs),"processes":[\
    {"pid":4120,"name":"sqlservr","start_utc_ticks":638000000000000000,"cpu_ticks":\(ticks),"working_set_bytes":\(bytes)}]}
    """
}

@Test func aGuestFrameFileIsTheOnlyReport() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-guests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root.appendingPathComponent("guests"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let bundle = root.appendingPathComponent("Windows 11.app")
    let resources = bundle.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let plist = """
    <?xml version="1.0" encoding="UTF-8"?>
    <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
    <plist version="1.0"><dict><key>CFBundleIconFile</key><string>VmStubIcon</string></dict></plist>
    """
    try plist.write(to: bundle.appendingPathComponent("Contents/Info.plist"), atomically: true, encoding: .utf8)
    try Data([1, 2, 3]).write(to: resources.appendingPathComponent("VmStubIcon.icns"))

    var config = DaemonConfig()
    config.guests = [GuestVMConfig(id: guestID, runtime: "app:Windows_11", name: "Windows 11", bundle: bundle.path)]
    let file = root.appendingPathComponent("guests").appendingPathComponent(guestID + ".json")
    try frame(atMs: 1_800_000_000_000, ticks: 1, bytes: Int64(40 * gib), id: "monkeyman").write(to: file, atomically: true, encoding: .utf8)
    try frame(atMs: 1_800_000_000_000, ticks: 9_000_000_000, bytes: Int64(40 * gib), id: "monkeyman")
        .write(to: root.appendingPathComponent("guests").appendingPathComponent("monkeyman.json"), atomically: true, encoding: .utf8)

    let peer = WorkloadLoad(key: "app:Monkeyman", kind: "app", title: "Monkeyman", cores: 1.5, memBytes: 8 * gib)
    let host = WorkloadLoad(key: "app:Windows_11", kind: "app", title: "Windows 11", cores: 2, memBytes: 36 * gib)
    let reports = GuestReports()
    let mismatched = reports.attribute([peer, host], config: config, dataDirectory: root.path, now: 1_800_000_000)
    #expect(mismatched == [peer, host])

    let t0: Int64 = 1_800_000_000_000
    try frame(atMs: t0, ticks: 1_000_000_000, bytes: Int64(34 * gib)).write(to: file, atomically: true, encoding: .utf8)
    let first = reports.attribute([peer, host], config: config, dataDirectory: root.path, now: Double(t0) / 1000)
    #expect(first.first { $0.key == peer.key } == peer)
    let opened = try #require(first.first { $0.kind == "guest" })
    #expect(opened.cores == 0)
    #expect(opened.memBytes == 34 * gib)
    #expect(opened.vmName == "Windows 11")
    #expect(opened.rowMark.label == "Windows 11")
    #expect(opened.rowMark.iconFile?.hasSuffix("VmStubIcon.icns") == true)
    #expect(first.first { $0.key == host.key }?.memBytes == 2 * gib)

    let ticks: Int64 = 1_000_000_000 + 75_000_000
    try frame(atMs: t0 + 5_000, ticks: ticks, bytes: Int64(34 * gib)).write(to: file, atomically: true, encoding: .utf8)
    let second = reports.attribute([peer, host], config: config, dataDirectory: root.path, now: Double(t0 + 5_000) / 1000)
    #expect(second.first { $0.key == peer.key } == peer)
    let row = try #require(second.first { $0.kind == "guest" })
    #expect(row.key == opened.key)
    #expect(row.cores == 1.5)
    #expect(row.memBytes == 34 * gib)
    #expect(second.first { $0.key == host.key }?.cores == 0.5)
}
