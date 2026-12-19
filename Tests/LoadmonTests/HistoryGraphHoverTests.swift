// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import Loadmon
import LoadmonKit
import SwiftUI
import Testing

private let size = CGSize(width: 520, height: 160)

@MainActor
private func render(hoverX: CGFloat?, bins: [SeriesBin]? = nil, hidden: Set<Int> = [],
                    pinnedAt: Double? = nil, now: Date = Date()) throws -> NSBitmapImageRep {
    let samples = bins ?? (0..<TimeScale.columns).map { i in
        SeriesBin(cpu: 30 + 20 * sin(Double(i) / 20), mem: 60, count: 1)
    }
    let view = HistoryGraph(bins: samples, hidden: hidden, hoverX: hoverX, pinnedAt: pinnedAt, now: now)
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .light)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    let image = try #require(renderer.cgImage)
    let rep = NSBitmapImageRep(cgImage: image)
    // LOADMON_RENDER_DIR keeps the images for a look.
    if bins == nil, pinnedAt == nil, let dir = ProcessInfo.processInfo.environment["LOADMON_RENDER_DIR"],
       let png = rep.representation(using: .png, properties: [:]) {
        let name = hoverX.map { "graph-hover-\(Int($0)).png" } ?? "graph.png"
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
        if hoverX == nil {
            let storage = (0..<TimeScale.columns).map { i in
                SeriesBin(cpu: 30 + 20 * sin(Double(i) / 20), mem: 60, count: 1,
                          internalDiskUsed: 84, externalDiskUsed: 92)
            }
            for (scheme, file) in [(ColorScheme.light, "graph-storage-light.png"),
                                   (.dark, "graph-storage-dark.png")] {
                let plated = HistoryGraph(bins: storage)
                    .frame(width: size.width, height: size.height)
                    .environment(\.colorScheme, scheme)
                let platedRenderer = ImageRenderer(content: plated)
                platedRenderer.scale = 2
                if let cg = platedRenderer.cgImage,
                   let platedPng = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) {
                    try platedPng.write(to: URL(fileURLWithPath: dir).appendingPathComponent(file))
                }
            }
        }
    }
    return rep
}

/// Columns in `xs` where any pixel between rows `y0` and `y1` differs between the two images.
private func changedColumns(_ a: NSBitmapImageRep, _ b: NSBitmapImageRep, xs: ClosedRange<Int>, rows: ClosedRange<Int>) -> Set<Int> {
    var out = Set<Int>()
    for x in xs {
        for y in rows where a.colorAt(x: x, y: y) != b.colorAt(x: x, y: y) {
            out.insert(x)
            break
        }
    }
    return out
}

@MainActor
@Test func groupedSystemLegendKeepsItsLayoutAsReadingsChange() throws {
    let model = DashboardModel()
    let width = Panel.width - 2 * Panel.padding
    func renderLegend(_ value: Double?, proposedWidth: CGFloat? = nil, volumeName: String = "Storage") throws -> CGImage {
        model.reading = value.map {
            DaemonStatus(cpu: $0, gpu: $0, net: $0, diskIO: $0, mem: $0, diskUsed: $0,
                         netBytesPerSec: 0, diskBytesPerSec: 0, linkMbps: 0, interface: "", diskDevice: "",
                         api: 2, externalDiskIO: $0, internalDiskUsed: $0, externalDiskUsed: $0,
                         externalVolumeUsed: $0, externalVolumeName: volumeName)
        }
        let legend = Dashboard(model: model).graphLegend
            .environment(\.colorScheme, .light)
            .background(Color.white)
        let renderer = ImageRenderer(content: legend)
        renderer.proposedSize = ProposedViewSize(width: proposedWidth, height: nil)
        renderer.scale = 2
        return try #require(renderer.cgImage)
    }
    func markerColumns(_ image: CGImage) -> [Int] {
        let bitmap = NSBitmapImageRep(cgImage: image)
        return (0..<image.width).filter { x in
            (0..<image.height).contains { y in
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
                let light = max(color.redComponent, color.greenComponent, color.blueComponent)
                let dark = min(color.redComponent, color.greenComponent, color.blueComponent)
                return light - dark > 0.12
            }
        }
    }
    let ideal = try renderLegend(0)
    let image = try renderLegend(0, proposedWidth: width)
    let markers = markerColumns(image)
    // The named volume and the distinct history label must stay inside the popover.
    #expect(image.width <= Int(width * 2))
    #expect(image.height >= ideal.height)
    #expect(!markers.isEmpty)
    for reading in [100.0, 20.0, 1.5] {
        let variant = try renderLegend(reading, proposedWidth: width)
        #expect(variant.width == image.width)
        #expect(variant.height == image.height)
        #expect(markerColumns(variant) == markers)
    }
    // No reading drops the volume name, so the legend may be narrower; it must still fit.
    let empty = try renderLegend(nil, proposedWidth: width)
    #expect(empty.width <= Int(width * 2))
    #expect(empty.height == image.height)
    // Volume names come from the system and can be far longer than "Storage".
    // Overflow started around 23 characters at the previous tip.
    for length in [25, 35, 80] {
        let longName = String(repeating: "N", count: length)
        let longIdeal = try renderLegend(0, volumeName: longName)
        let long = try renderLegend(0, proposedWidth: width, volumeName: longName)
        #expect(long.width <= Int(width * 2),
                "legend width \(long.width) px exceeds \(Int(width * 2)) px for a \(length)-character volume name")
        #expect(long.height >= longIdeal.height)
        for reading in [100.0, 20.0, 1.5] {
            let variant = try renderLegend(reading, proposedWidth: width, volumeName: longName)
            #expect(variant.width == long.width)
            #expect(variant.height == long.height)
        }
    }
    if let dir = ProcessInfo.processInfo.environment["LOADMON_RENDER_DIR"] {
        if let png = NSBitmapImageRep(cgImage: image).representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("system-legend.png"))
        }
        if let png = NSBitmapImageRep(cgImage: ideal).representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("system-legend-ideal.png"))
        }
        let long = try renderLegend(0, proposedWidth: width, volumeName: "Seagate Backup Plus Drive 5TB USB!!")
        if let png = NSBitmapImageRep(cgImage: long).representation(using: .png, properties: [:]) {
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("system-legend-long-name.png"))
        }
    }
}

@MainActor
@Test func sharedHistoryRendersBothDiskLinesIndependently() throws {
    let bins = Array(repeating: SeriesBin(disk: 29, count: 1, externalDiskIO: 71), count: TimeScale.columns)
    let both = try render(hoverX: nil, bins: bins)
    let internalOnly = try render(hoverX: nil, bins: bins, hidden: [6])
    let externalOnly = try render(hoverX: nil, bins: bins, hidden: [3])
    let external = changedColumns(both, internalOnly, xs: 50...470, rows: 20...75)
    let internalDisk = changedColumns(both, externalOnly, xs: 50...470, rows: 85...140)
    #expect(external.count > 400)
    #expect(internalDisk.count > 400)
}

@MainActor
@Test func hoveringDrawsALineAndACaptionBesideIt() throws {
    let plain = try render(hoverX: nil)
    let hovered = try render(hoverX: 200)
    // The line spans the plot's height: rows well below the caption change at x = 200.
    #expect(changedColumns(plain, hovered, xs: 199...201, rows: 100...140).isEmpty == false)
    // Away from the line, the lower plot is untouched.
    #expect(changedColumns(plain, hovered, xs: 300...320, rows: 100...140).isEmpty)
    // The caption sits to the right of the line near the top.
    #expect(changedColumns(plain, hovered, xs: 210...260, rows: 14...28).isEmpty == false)
    #expect(changedColumns(plain, hovered, xs: 140...190, rows: 14...28).isEmpty)
}

@MainActor
@Test func nearTheRightEdgeTheCaptionMovesLeftOfTheLine() throws {
    let plain = try render(hoverX: nil)
    let hovered = try render(hoverX: 505)
    #expect(changedColumns(plain, hovered, xs: 440...495, rows: 14...28).isEmpty == false)
}

@MainActor
@Test func outsideThePlotNothingIsDrawn() throws {
    let plain = try render(hoverX: nil)
    let hovered = try render(hoverX: 10)
    #expect(changedColumns(plain, hovered, xs: 0...519, rows: 0...159).isEmpty)
}

@Test func thePinnedLineStaysOnTheSampleWhileThePointerMoves() throws {
    let plot = HistoryGraph.plotRect(size)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    #expect(HistoryGraph.markerX(pinnedAt: nil, hoverX: nil, plot: plot, now: now) == nil)
    #expect(HistoryGraph.markerX(pinnedAt: nil, hoverX: 10, plot: plot, now: now) == nil)
    #expect(HistoryGraph.markerX(pinnedAt: nil, hoverX: 200, plot: plot, now: now) == 200)
    let age = TimeScale.age(fraction: Double((200 - plot.minX) / plot.width))
    let at = now.timeIntervalSince1970 - age
    let pinned = HistoryGraph.markerX(pinnedAt: at, hoverX: 400, plot: plot, now: now)
    let x = try #require(pinned)
    #expect(abs(x - 200) < 0.05)
    let later = try #require(HistoryGraph.markerX(pinnedAt: at, hoverX: nil, plot: plot, now: now.addingTimeInterval(120)))
    #expect(later < x)
}

@MainActor
@Test func aPinnedSampleDrawsItsLineAfterThePointerLeaves() throws {
    let plain = try render(hoverX: nil)
    let now = Date(timeIntervalSince1970: 1_800_000_000)
    let plot = HistoryGraph.plotRect(size)
    let fraction = Double((200 - plot.minX) / plot.width)
    let age = TimeScale.age(fraction: fraction)
    let pinned = try render(hoverX: nil, pinnedAt: now.timeIntervalSince1970 - age, now: now)
    #expect(changedColumns(plain, pinned, xs: 198...202, rows: 100...140).isEmpty == false)
    #expect(changedColumns(plain, pinned, xs: 300...320, rows: 100...140).isEmpty)
    #expect(changedColumns(plain, pinned, xs: 210...280, rows: 14...36).isEmpty == false)
}

@Test func gaussianPreviewConservesElapsedTimeAreaWithoutJoiningGaps() {
    let weights = HistoryGraph.gaussianWeights(sigma: 1)
    let values: [Double?] = [0, 100, 0, nil, 50, 50]
    let durations = HistoryGraph.columnDurations(count: values.count)
    let smoothed = HistoryGraph.smoothed(values, weights: weights, durations: durations)
    func area(_ curve: [Double?]) -> Double {
        zip(curve, durations).reduce(0) { $0 + ($1.0 ?? 0) * $1.1 }
    }
    #expect(abs(area(smoothed) - area(values)) <= area(values) * 1e-12)
    #expect(smoothed.compactMap { $0 }.allSatisfy { (0...100).contains($0) })
    #expect((smoothed[0] ?? 0) > 0)
    #expect((smoothed[1] ?? 100) < 100)
    #expect(smoothed[3] == nil)
    #expect(smoothed[4] == 50)
    #expect(smoothed[5] == 50)
    #expect(HistoryGraph.smoothed(values, weights: HistoryGraph.gaussianWeights(sigma: 0), durations: durations) == values)
}

/// Pixels that are `channel`'s palette colour over white at half coverage or more. A thin line
/// is antialiased, so a pixel matches when it lies on the blend between white and the colour.
private func pixels(near channel: Int, in rep: NSBitmapImageRep, residual limit: CGFloat = 0.06) -> Int {
    let want = Palette.channels[channel]
    let d = [1 - want.r, 1 - want.g, 1 - want.b]
    let dd = d.reduce(0) { $0 + $1 * $1 }
    var count = 0
    for x in 0..<rep.pixelsWide {
        for y in 0..<rep.pixelsHigh {
            guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
            let v = [1 - color.redComponent, 1 - color.greenComponent, 1 - color.blueComponent]
            let alpha = (zip(v, d).reduce(0) { $0 + $1.0 * $1.1 }) / dd
            let off = zip(v, d).reduce(0) { $0 + ($1.0 - alpha * $1.1) * ($1.0 - alpha * $1.1) }.squareRoot()
            if alpha >= 0.5, off < limit { count += 1 }
        }
    }
    return count
}

@MainActor
@Test func internalDiskIsDrawnOrangeAndExternalBrownOnTheSharedChart() throws {
    // Internal disk busy 20%, external 70%: two flat lines, nothing else.
    let bins = (0..<TimeScale.columns).map { _ in SeriesBin(disk: 20, count: 1, externalDiskIO: 70) }
    let both = try render(hoverX: nil, bins: bins)
    #expect(pixels(near: Palette.internalDiskIO, in: both) > 200)
    #expect(pixels(near: Palette.externalDiskIO, in: both) > 200)

    // Hiding one group removes only its line.
    let noExternal = try render(hoverX: nil, bins: bins, hidden: [Palette.externalDiskIO])
    #expect(pixels(near: Palette.externalDiskIO, in: noExternal) == 0)
    #expect(pixels(near: Palette.internalDiskIO, in: noExternal) > 200)
    let noInternal = try render(hoverX: nil, bins: bins, hidden: [Palette.internalDiskIO])
    #expect(pixels(near: Palette.internalDiskIO, in: noInternal) == 0)
    #expect(pixels(near: Palette.externalDiskIO, in: noInternal) > 200)
}
