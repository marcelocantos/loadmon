// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
@testable import Loadmon
import Testing

/// Rows of a pixel column (2 pixels per point) painted in a series colour rather than a track.
@MainActor
private func filled(_ icon: NSImage, _ x: Int) throws -> Int {
    let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
    return (0..<bitmap.pixelsHigh).count { y in
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
        let brightest = max(color.redComponent, color.greenComponent, color.blueComponent)
        let dimmest = min(color.redComponent, color.greenComponent, color.blueComponent)
        return color.alphaComponent > 0.5 && brightest - dimmest > 0.15
    }
}

@MainActor
private func alpha(_ icon: NSImage, _ x: Int) throws -> CGFloat {
    let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
    return try #require(bitmap.colorAt(x: x, y: bitmap.pixelsHigh / 2)).alphaComponent
}

/// Pixel columns: a plain meter every 10 from 5, then two split bars: disk I/O halves at 42..45 and
/// 46..49, storage halves at 54..57 and 58..61.
private let meterColumns = [5, 15, 25, 35]
private let internalIOColumns = 42...45
private let externalIOColumns = 46...49
private let internalColumns = 54...57
private let externalColumns = 58...61

@MainActor
@Test func statusIconRendersSixMetersAtTheirMeasuredHeights() throws {
    let icon = MeterImage.make(Meters(activity: [20, 40, 60, 80], externalDiskIO: 10, memory: 50,
                                      internalUsed: 90, externalUsed: 30))
    // CPU 20, GPU 40, memory 50, net 60: the popover legend's order.
    for (x, expected) in zip(meterColumns, [6, 11, 14, 17]) {
        let height = try filled(icon, x)
        #expect(abs(height - expected) <= 1, "meter at \(x) rendered \(height) pixels")
    }
    // Disk I/O is split like storage: internal 80 on the left, external 10 on the right.
    for x in internalIOColumns { #expect(abs(try filled(icon, x) - 22) <= 1, "internal I/O column \(x)") }
    for x in externalIOColumns { #expect(abs(try filled(icon, x) - 3) <= 1, "external I/O column \(x)") }
    // The split: each half has its own height, and they meet with no divider or blended column.
    for x in internalColumns { #expect(abs(try filled(icon, x) - 25) <= 1, "internal column \(x)") }
    for x in externalColumns { #expect(abs(try filled(icon, x) - 8) <= 1, "external column \(x)") }
    // 8 pixels against a meter's 6: a third thicker. The plate fills the icon.
    #expect(try alpha(icon, 52) > 0.9)
    #expect(try alpha(icon, 62) > 0.9)
    #expect(icon.size.width == MeterImage.width)
}

@MainActor
@Test func statusIconFadesTheHalfWithNoVolume() throws {
    let icon = MeterImage.make(Meters(memory: 50, internalUsed: 90, externalUsed: nil))
    for x in externalColumns { #expect(try filled(icon, x) == 0) }
    #expect(try alpha(icon, 59) > 0.9)
    // The absent half is a fainter track than the filled internal half.
    let absent = try trackDistance(icon, 59)
    let present = try trackDistance(icon, 55)
    #expect(absent < present)
    #expect(try filled(icon, 55) > 20)
}

@MainActor
@Test func statusIconFadesTheIOHalfWithNoExternalDisk() throws {
    let icon = MeterImage.make(Meters(activity: [0, 0, 0, 60], externalDiskIO: nil, memory: 50, internalUsed: 90))
    for x in externalIOColumns { #expect(try filled(icon, x) == 0) }
    for x in internalIOColumns { #expect(try filled(icon, x) > 10) }
    #expect(try trackDistance(icon, 47) < trackDistance(icon, 43))
}

/// An idle external drive (0) and no external drive (nil) are different facts: only the second fades.
@MainActor
@Test func statusIconTellsAnIdleExternalDiskFromNone() throws {
    let idle = MeterImage.make(Meters(activity: [0, 0, 0, 60], externalDiskIO: 0, memory: 50, internalUsed: 90))
    let none = MeterImage.make(Meters(activity: [0, 0, 0, 60], externalDiskIO: nil, memory: 50, internalUsed: 90))
    #expect(try trackDistance(idle, 47) > trackDistance(none, 47))
    #expect(try trackDistance(idle, 47) == trackDistance(idle, 43))
    #expect(Meters(externalDiskIO: 0).summary.contains("External disk I/O \(RateFormat.percent(0)), "))
    #expect(Meters(externalDiskIO: nil).summary.contains("External disk I/O —, "))
}

@MainActor
@Test func menuBarDiskIOKeepsTheGraphsOrangeAndBrown() throws {
    let icon = MeterImage.make(Meters(activity: [0, 0, 0, 80], externalDiskIO: 70, memory: 50))
    let internalIO = try fillRGB(icon, 43)
    let externalIO = try fillRGB(icon, 47)
    #expect(abs(internalIO.0 - 0.88) < 0.04 && abs(internalIO.1 - 0.64) < 0.04 && abs(internalIO.2 - 0.23) < 0.04,
            "internal I/O \(internalIO)")
    #expect(abs(externalIO.0 - 0.60) < 0.04 && abs(externalIO.1 - 0.30) < 0.04 && abs(externalIO.2 - 0.13) < 0.04,
            "external I/O \(externalIO)")
}

@MainActor
private func trackDistance(_ icon: NSImage, _ x: Int) throws -> CGFloat {
    let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
    let plate = try #require(bitmap.colorAt(x: 40, y: 2)?.usingColorSpace(.sRGB))
    var farthest = CGFloat.zero
    for y in 0..<bitmap.pixelsHigh {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        let chroma = max(color.redComponent, color.greenComponent, color.blueComponent)
            - min(color.redComponent, color.greenComponent, color.blueComponent)
        if chroma > 0.15 { continue }
        let distance = abs(color.redComponent - plate.redComponent)
            + abs(color.greenComponent - plate.greenComponent)
            + abs(color.blueComponent - plate.blueComponent)
        farthest = max(farthest, distance)
    }
    return farthest
}

@MainActor
private func fillRGB(_ icon: NSImage, _ x: Int) throws -> (CGFloat, CGFloat, CGFloat) {
    let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
    var best: (CGFloat, CGFloat, CGFloat)?
    var bestChroma: CGFloat = 0.15
    for y in 0..<bitmap.pixelsHigh {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        let brightest = max(color.redComponent, color.greenComponent, color.blueComponent)
        let dimmest = min(color.redComponent, color.greenComponent, color.blueComponent)
        let chroma = brightest - dimmest
        if color.alphaComponent > 0.5 && chroma > bestChroma {
            bestChroma = chroma
            best = (color.redComponent, color.greenComponent, color.blueComponent)
        }
    }
    if let best { return best }
    Issue.record("no fill in column \(x)")
    return (0, 0, 0)
}

@MainActor
@Test func menuBarStorageMatchesTheGraphPaletteOnTheGraphPlate() throws {
    let meters = Meters(memory: 50, internalUsed: 90, externalUsed: 80)
    let dark = MeterImage.make(meters, appearance: NSAppearance(named: .darkAqua))
    let light = MeterImage.make(meters, appearance: NSAppearance(named: .aqua))
    let darkExt = try fillRGB(dark, 59)
    let lightExt = try fillRGB(light, 59)
    let darkInt = try fillRGB(dark, 55)
    let lightInt = try fillRGB(light, 55)
    // Internal #408600, external #8C7800, the same on both plates.
    #expect(abs(darkInt.0 - 64.0 / 255.0) < 0.04 && abs(darkInt.1 - 134.0 / 255.0) < 0.04 && darkInt.2 < 0.05,
            "dark internal \(darkInt)")
    #expect(abs(lightInt.0 - 64.0 / 255.0) < 0.04 && abs(lightInt.1 - 134.0 / 255.0) < 0.04 && lightInt.2 < 0.05,
            "light internal \(lightInt)")
    #expect(abs(darkExt.0 - 140.0 / 255.0) < 0.04 && abs(darkExt.1 - 120.0 / 255.0) < 0.04 && darkExt.2 < 0.05,
            "dark external \(darkExt)")
    #expect(abs(lightExt.0 - darkExt.0) < 0.03 && abs(lightExt.1 - darkExt.1) < 0.03,
            "light external \(lightExt) dark \(darkExt)")
    let darkPlate = try plateRGB(dark)
    let lightPlate = try plateRGB(light)
    #expect(darkPlate.0 < 0.20 && darkPlate.1 < 0.20 && darkPlate.2 < 0.20)
    #expect(lightPlate.0 > 0.90 && lightPlate.1 > 0.90 && lightPlate.2 > 0.90)
    if let dir = ProcessInfo.processInfo.environment["LOADMON_RENDER_DIR"] {
        for (name, icon) in [("menubar-dark", dark), ("menubar-light", light)] {
            let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
            let png = try #require(bitmap.representation(using: .png, properties: [:]))
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }
}

@MainActor
private func plateRGB(_ icon: NSImage) throws -> (CGFloat, CGFloat, CGFloat) {
    let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
    let color = try #require(bitmap.colorAt(x: 40, y: 2)?.usingColorSpace(.sRGB))
    return (color.redComponent, color.greenComponent, color.blueComponent)
}

@MainActor
@Test func offlineStatusIconPaintsNoLevels() throws {
    let icon = MeterImage.make(Meters(activity: [90, 90, 90, 90], externalDiskIO: 90, memory: 90,
                                      internalUsed: 90, externalUsed: 90), offline: true)
    for x in meterColumns + Array(internalIOColumns) + Array(externalIOColumns) + Array(internalColumns)
        + Array(externalColumns) { #expect(try filled(icon, x) == 0) }
}

@Test func statusSummaryNamesTheExternalVolumeOrSaysThereIsNone() {
    var meters = Meters(externalDiskIO: 4, memory: 76, internalUsed: 85, externalUsed: 92, externalName: "Storage")
    #expect(meters.summary.contains("External disk I/O \(RateFormat.percent(4)), "))
    #expect(meters.summary.hasSuffix("External storage \(RateFormat.percent(92)) (Storage)"))
    #expect(meters.summary.hasPrefix("CPU "))
    #expect(meters.summary.contains("GPU "))
    let memoryAt = meters.summary.range(of: "Memory")!.lowerBound
    let netAt = meters.summary.range(of: "Net ")!.lowerBound
    #expect(memoryAt < netAt)
    meters.externalUsed = nil
    meters.externalName = nil
    meters.externalDiskIO = nil
    #expect(meters.summary.hasSuffix("External storage —"))
    #expect(meters.summary.contains("External disk I/O —, "))
}

@MainActor
@Test func statusToolTipChangesTextWithoutTouchingTheView() {
    let button = NSButton(frame: NSRect(x: 0, y: 0, width: 28, height: 22))
    let tip = StatusToolTip()
    for value in 0..<5 {
        tip.text = "CPU \(value)%"
        tip.attach(to: button)
        // The view's own tooltip string stays unset: mutating it is what re-anchored a
        // visible tooltip at the cursor on every tick.
        #expect(button.toolTip == nil)
    }
    let shown = tip.view(button, stringForToolTip: 0, point: .zero, userData: nil)
    #expect(shown == "CPU 4%")
}

@MainActor
@Test func statusToolTipReregistersOnlyWhenTheBoundsChange() {
    let button = NSButton(frame: NSRect(x: 0, y: 0, width: 28, height: 22))
    button.toolTip = "stale"
    let tip = StatusToolTip()
    tip.attach(to: button)
    #expect(button.toolTip == nil)
    // A second attach with unchanged bounds must not clear anything set since.
    button.toolTip = "marker"
    tip.attach(to: button)
    #expect(button.toolTip == "marker")
    button.frame.size.width = 40
    tip.attach(to: button)
    #expect(button.toolTip == nil)
}
