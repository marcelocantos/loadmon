// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import Loadmon
import LoadmonKit
import SwiftUI
import Testing

@MainActor @Test func networkViewRendersAtPopoverWidth() throws {
    let now = Date().timeIntervalSince1970
    func device(_ name: String, _ n: Int, _ unit: String, _ link: String, _ rate: String,
                count: Int = 1, online: Bool = true) -> HomeDevice {
        var addresses = [NetworkAddress]()
        for i in 1...count {
            let mac = String(format: "02:00:00:00:%02X:%02X", n, i)
            let row = LoadmonKit.Attachment(mac: mac, name: name, ip: "192.0.2.\(n)", connection: link, unit: unit,
                                            signal: link == "Wired" ? nil : 85 - n, rate: rate)
            let at = now - Double(i * n * 600)
            addresses.append(NetworkAddress(latest: row, first: at, last: online && i == 1 ? now : at,
                                            since: online && i == 1 ? at : nil))
        }
        return HomeDevice(name: name, addresses: addresses, isNew: n == 3)
    }
    var report = HomeNetwork(sampled: now, devices: [
        device(String(repeating: "Long phone name ", count: 8), 9, "a", "5 GHz", "866", count: 15),
        device("Kitchen speaker", 7, "b", "2.4 GHz", "72"),
        device("Studio Mac", 12, "a", "Wired", "1000"),
        device("Tablet", 3, "c", "6 GHz", "1200"),
        device("Reading light", 15, "b", "2.4 GHz", "54", online: false),
        device("Travel laptop", 28, "c", "5 GHz", "433", online: false)
    ])
    report.devices[0].newAddress = true
    report.units = ["a": "Study", "b": "Kitchen", "c": "Upstairs"]
    let view = NetworkList(network: report, expanded: .constant(nil)).frame(width: Panel.width - Panel.padding * 2)
        .padding(Panel.padding).background(Color(nsColor: .windowBackgroundColor)).environment(\.colorScheme, .light)
    let host = NSHostingView(rootView: view)
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: .aqua)
    window.backgroundColor = .windowBackgroundColor
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    #expect(host.bounds.width == Panel.width)
    #expect(host.bounds.height < Panel.base)
    if let path = ProcessInfo.processInfo.environment["LOADMON_NETWORK_PNG"] {
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try png.write(to: URL(fileURLWithPath: path))
    }
}
