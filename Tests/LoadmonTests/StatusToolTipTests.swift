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

/// Pixel columns: a meter every 10 from 5, then the storage halves at 52..55 and 56..59.
private let meterColumns = [5, 15, 25, 35, 45]
private let internalColumns = 52...55
private let externalColumns = 56...59

@MainActor
@Test func statusIconRendersSixMetersAtTheirMeasuredHeights() throws {
    let icon = MeterImage.make(Meters(activity: [20, 40, 60, 80], memory: 50, internalUsed: 90, externalUsed: 30))
    // CPU 20, GPU 40, memory 50, net 60, disk I/O 80: the popover legend's order.
    for (x, expected) in zip(meterColumns, [6, 11, 14, 17, 22]) {
        let height = try filled(icon, x)
        #expect(abs(height - expected) <= 1, "meter at \(x) rendered \(height) pixels")
    }
    // The split: each half has its own height, and they meet with no divider or blended column.
    for x in internalColumns { #expect(abs(try filled(icon, x) - 25) <= 1, "internal column \(x)") }
    for x in externalColumns { #expect(abs(try filled(icon, x) - 8) <= 1, "external column \(x)") }
    // 8 pixels against a meter's 6: a third thicker.
    #expect(try alpha(icon, 51) == 0)
    #expect(try alpha(icon, 60) == 0)
    #expect(icon.size.width == MeterImage.width)
}

@MainActor
@Test func statusIconFadesTheHalfWithNoVolume() throws {
    let icon = MeterImage.make(Meters(memory: 50, internalUsed: 90, externalUsed: nil))
    for x in externalColumns { #expect(try filled(icon, x) == 0) }
    #expect(try alpha(icon, 57) > 0)
    #expect(try alpha(icon, 57) < alpha(icon, 53))
    #expect(try alpha(icon, 57) < 0.15)
    #expect(try filled(icon, 53) > 20)
}

@MainActor
private func fillRGB(_ icon: NSImage, _ x: Int) throws -> (CGFloat, CGFloat, CGFloat) {
    let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
    for y in (0..<bitmap.pixelsHigh).reversed() {
        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
        let brightest = max(color.redComponent, color.greenComponent, color.blueComponent)
        let dimmest = min(color.redComponent, color.greenComponent, color.blueComponent)
        if color.alphaComponent > 0.5 && brightest - dimmest > 0.15 {
            return (color.redComponent, color.greenComponent, color.blueComponent)
        }
    }
    Issue.record("no fill in column \(x)")
    return (0, 0, 0)
}

@MainActor
@Test func darkMenuBarExternalStorageIsCreamAndLightBarKeepsOlive() throws {
    let meters = Meters(memory: 50, internalUsed: 90, externalUsed: 80)
    let dark = MeterImage.make(meters, appearance: NSAppearance(named: .darkAqua))
    let light = MeterImage.make(meters, appearance: NSAppearance(named: .aqua))
    let darkExt = try fillRGB(dark, 57)
    let lightExt = try fillRGB(light, 57)
    let darkInt = try fillRGB(dark, 53)
    // Cream #F3E9B5 on the dark bar; olive #5F7000 on the light bar. Internal stays lime.
    #expect(darkExt.0 > 0.90 && darkExt.1 > 0.85 && darkExt.2 > 0.60)
    #expect(lightExt.0 < 0.45 && lightExt.1 < 0.50 && lightExt.2 < 0.10)
    #expect(darkInt.1 > darkInt.0 && darkInt.2 < 0.10)
}

@MainActor
@Test func offlineStatusIconPaintsNoLevels() throws {
    let icon = MeterImage.make(Meters(activity: [90, 90, 90, 90], memory: 90, internalUsed: 90, externalUsed: 90),
                               offline: true)
    for x in meterColumns + Array(internalColumns) + Array(externalColumns) { #expect(try filled(icon, x) == 0) }
}

@Test func statusSummaryNamesTheExternalVolumeOrSaysThereIsNone() {
    var meters = Meters(memory: 76, internalUsed: 85, externalUsed: 92, externalName: "Storage")
    #expect(meters.summary.hasSuffix("External storage \(RateFormat.percent(92)) (Storage)"))
    #expect(meters.summary.hasPrefix("CPU "))
    #expect(meters.summary.contains("GPU "))
    let memoryAt = meters.summary.range(of: "Memory")!.lowerBound
    let netAt = meters.summary.range(of: "Net ")!.lowerBound
    #expect(memoryAt < netAt)
    meters.externalUsed = nil
    meters.externalName = nil
    #expect(meters.summary.hasSuffix("External storage —"))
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
