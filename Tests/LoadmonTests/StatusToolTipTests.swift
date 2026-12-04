// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import Loadmon
import Testing

@MainActor
@Test func statusIconRendersFourMetersAtTheirMeasuredHeights() throws {
    let icon = MeterImage.make(values: [20, 40, 60, 80])
    let bitmap = try #require(icon.representations.first as? NSBitmapImageRep)
    for (index, expectedHeight) in [6, 11, 17, 22].enumerated() {
        let x = 5 + 10 * index
        let height = (0..<bitmap.pixelsHigh).count { y in
            guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { return false }
            let brightest = max(color.redComponent, color.greenComponent, color.blueComponent)
            let dimmest = min(color.redComponent, color.greenComponent, color.blueComponent)
            return color.alphaComponent > 0.5 && brightest - dimmest > 0.15
        }
        #expect(abs(height - expectedHeight) <= 1, "meter \(index) rendered \(height) pixels")
    }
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
