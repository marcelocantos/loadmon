// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import Loadmon
import LoadmonKit
import SwiftUI
import Testing

private let size = CGSize(width: 520, height: 160)

@MainActor
private func render(hoverX: CGFloat?) throws -> NSBitmapImageRep {
    let bins = (0..<TimeScale.columns).map { i in
        SeriesBin(cpu: 30 + 20 * sin(Double(i) / 20), mem: 60, count: 1)
    }
    let view = HistoryGraph(bins: bins, hoverX: hoverX)
        .frame(width: size.width, height: size.height)
        .environment(\.colorScheme, .light)
    let renderer = ImageRenderer(content: view)
    renderer.scale = 1
    let image = try #require(renderer.cgImage)
    let rep = NSBitmapImageRep(cgImage: image)
    // LOADMON_RENDER_DIR keeps the images for a look.
    if let dir = ProcessInfo.processInfo.environment["LOADMON_RENDER_DIR"],
       let png = rep.representation(using: .png, properties: [:]) {
        let name = hoverX.map { "graph-hover-\(Int($0)).png" } ?? "graph.png"
        try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent(name))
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
