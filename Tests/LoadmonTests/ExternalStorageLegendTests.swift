// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
@testable import Loadmon
import SwiftUI
import Testing

private func sample(blend: Double?, volume: Double?, name: String?) -> DaemonStatus {
    DaemonStatus(
        cpu: 1, gpu: 1, net: 1, diskIO: 1, mem: 1, diskUsed: 1,
        netBytesPerSec: 0, diskBytesPerSec: 0, linkMbps: 0, interface: "", diskDevice: "",
        api: 2, externalDiskIO: 1, internalDiskUsed: 50,
        externalDiskUsed: blend, externalVolumeUsed: volume, externalVolumeName: name
    )
}

/// One full external volume and a drive blend well short of full: the bar and the
/// popover's live External Storage figure must be the same number.
@MainActor
@Test func popoverLiveExternalStorageMatchesTheBarWhenOneVolumeIsFull() throws {
    let blend = 40.0
    let volume = 100.0
    let name = "Storage"
    let model = DashboardModel()
    model.reading = sample(blend: blend, volume: volume, name: name)
    let dashboard = Dashboard(model: model)
    let meters = Meters(memory: 1, internalUsed: 50, externalUsed: volume, externalName: name)

    #expect(meters.summary.hasSuffix("External storage \(RateFormat.percent(volume)) (\(name))"))
    #expect(dashboard.legendPercent(Palette.externalStorage) == RateFormat.percent(volume))
    #expect(dashboard.legendPercent(Palette.externalStorage) != RateFormat.percent(blend))
    #expect(dashboard.liveExternalStorageReading == "\(RateFormat.percent(volume)) (\(name))")
    #expect(dashboard.liveExternalStorageReading == Meters.externalVolumeText(used: volume, name: name))
    #expect(dashboard.historyExternalDrivePercent == RateFormat.percent(blend))
    #expect(Dashboard.historyExternalDriveLabel != "External Storage")

    let longName = "Seagate Backup Plus Drive 5TB USB!!"
    #expect(longName.count == 35)
    let long = DashboardModel()
    long.reading = sample(blend: blend, volume: volume, name: longName)
    #expect(Dashboard(model: long).liveExternalStorageReading == "\(RateFormat.percent(volume)) (\(longName))")

    if let dir = ProcessInfo.processInfo.environment["LOADMON_RENDER_DIR"] {
        model.bins = legendBins(blend: blend)
        try renderPopover(model, name: "popover-external-storage", dir: dir)
        long.bins = legendBins(blend: blend)
        try renderPopover(long, name: "popover-external-storage-long-name", dir: dir)
    }
}

private func legendBins(blend: Double) -> [SeriesBin] {
    (0..<TimeScale.columns).map { _ in
        SeriesBin(cpu: 12, gpu: 8, net: 2, disk: 4, mem: 40, diskUsed: 50, count: 1,
                  externalDiskIO: 3, internalDiskUsed: 50, externalDiskUsed: blend)
    }
}

/// ImageRenderer draws the legend text; the AppKit offscreen path left this Dashboard black.
@MainActor
private func renderPopover(_ model: DashboardModel, name: String, dir: String) throws {
    let view = Dashboard(model: model)
        .environment(\.colorScheme, .light)
        .background(Color.white)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 2
    let image = try #require(renderer.cgImage)
    let png = try #require(NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]))
    try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name + ".png"))
}

@MainActor
@Test func popoverLiveExternalStorageSaysNoneTheSameWayTheTooltipDoes() {
    let model = DashboardModel()
    model.reading = sample(blend: 40, volume: nil, name: nil)
    let dashboard = Dashboard(model: model)
    var meters = Meters(memory: 1, internalUsed: 50, externalUsed: 92, externalName: "Storage")
    meters.externalUsed = nil
    meters.externalName = nil

    #expect(meters.summary.hasSuffix("External storage —"))
    #expect(dashboard.legendPercent(Palette.externalStorage) == "—")
    #expect(dashboard.liveExternalStorageReading == "—")
    #expect(dashboard.liveExternalStorageReading == Meters.externalVolumeText(used: nil, name: nil))
    #expect(dashboard.historyExternalDrivePercent == RateFormat.percent(40))
}
