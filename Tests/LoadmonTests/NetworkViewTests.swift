// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
@testable import Loadmon
import LoadmonKit
import SwiftUI
import Testing

@MainActor @Test func networkPresenceLabelsRequireEvidence() {
    let list = NetworkList(network: HomeNetwork(), expanded: .constant(nil))
    var address = NetworkAddress(latest: .init(mac: "02:00:00:00:00:01", name: "Desk"),
                                 first: 1000, last: 2000, since: 1500)
    #expect(list.presenceLabel(address).hasPrefix("Online by ")) // legacy checkpoint
    address.observedArrival = false
    #expect(list.presenceLabel(address).hasPrefix("Online by "))
    address.observedArrival = true
    #expect(list.presenceLabel(address).hasPrefix("Since "))
    address.since = nil
    #expect(!list.presenceLabel(address).hasPrefix("Since "))
}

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
        var result = HomeDevice(name: name, addresses: addresses, isNew: n == 3)
        if let row = addresses.first { result.profile = DeviceProfile(row.latest) }
        return result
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
    let path = ProcessInfo.processInfo.environment["LOADMON_NETWORK_PNG"]
    let compact = try render(report, mode: .none, path: path)
    #expect(compact.size.height < Panel.base)
    report.base = "a"
    report.devices[1].members = [report.devices[1].id]
    try render(report, mode: .node, path: path.map { $0 + "-edit.png" }, editing: report.devices[1].id)
    try render(report, mode: .flavour, path: path.map { $0 + "-flavour.png" })
}

@MainActor @Test func networkFlavourIconsInBothAppearances() throws {
    let flavours = DeviceFlavour.allCases
    let symbols = Set(flavours.map { FlavourIcon($0).symbol })
    #expect(symbols.count == flavours.count)
    for name in symbols.union(["house", "bolt.fill", "checkmark.circle.fill"]) {
        #expect(NSImage(systemSymbolName: name, accessibilityDescription: nil) != nil, "\(name)")
    }
    var notesOnly = DeviceEdits()
    notesOnly.notes = "By the desk"
    let printer = DeviceProfile(.init(mac: "02:00:00:00:00:01", name: "Printer"), owner: notesOnly)
    #expect(FlavourIcon(profile: printer).label == "Printer (inferred)")
    for flavour in flavours {
        var edits = DeviceEdits()
        edits.flavour = flavour
        let profile = DeviceProfile(.init(mac: "02:00:00:00:00:01", name: "Example"), owner: edits)
        #expect(FlavourIcon(profile: profile).label == "\(flavour.rawValue) (set by you)")
        let automatic = FlavourIcon(flavour, source: .automatic)
        #expect(automatic.label == flavour.rawValue + (flavour == .other ? " (unclassified)" : " (inferred)"))
    }
    let grid = VStack(spacing: 0) {
        ForEach(flavours, id: \.self) { flavour in
            HStack(spacing: 0) {
                FlavourIcon(flavour, source: .automatic)
                FlavourIcon(flavour, source: .owner)
                FlavourIcon(flavour)
            }
        }
    }
    for scheme in [ColorScheme.light, .dark] {
        let path = ProcessInfo.processInfo.environment["LOADMON_NETWORK_PNG"].map { $0 + "-\(scheme).png" }
        let image = try capture(grid, scheme: scheme, path: path)
        // Each cell must contain a visible glyph, even with no checkmark.
        let w = image.pixelsWide / 3, h = image.pixelsHigh / flavours.count
        for row in flavours.indices {
            for col in 0..<3 {
                var darkest: CGFloat = 1, lightest: CGFloat = 0
                for y in row * h..<(row + 1) * h {
                    for x in col * w..<(col + 1) * w {
                        if let colour = image.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) {
                            darkest = min(darkest, colour.brightnessComponent)
                            lightest = max(lightest, colour.brightnessComponent)
                        }
                    }
                }
                #expect(lightest - darkest > 0.25, "\(flavours[row]) \(scheme) column \(col)")
            }
        }
    }
}

@MainActor @Test func networkDeviceIconPersistsRendersAndResets() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: dir) }
    let store = DeviceIcons(directory: dir)
    let source = dir.appendingPathComponent("example.png")
    try Data("invalid".utf8).write(to: source)
    #expect(throws: (any Error).self) { try DeviceIcons.prepare(source) }
    let nonFile = try #require(URL(string: "https://example.invalid/icon.png"))
    #expect(throws: (any Error).self) { try DeviceIcons.prepare(nonFile) }
    _ = try capture(Color(nsColor: .magenta).frame(width: 600, height: 400), scheme: .light, path: source.path)
    let png = try DeviceIcons.prepare(source)
    let bitmap = try #require(NSBitmapImageRep(data: png))
    #expect(bitmap.pixelsWide == DeviceIcons.maxSide)
    try FileManager.default.removeItem(at: source)

    let id = UUID()
    let row = LoadmonKit.Attachment(mac: "02:00:00:00:00:01", name: "Example")
    let second = "02:00:00:00:00:02"
    var edits = DeviceEdits()
    edits.icon = id
    edits.flavour = .car
    var choices = NetworkChoices()
    choices.apply(edits, to: [row.mac, second])
    try store.save(choices, replacing: NetworkChoices(), additions: [id: png])
    let saved = try NetworkChoices.read(in: dir)
    let attrs = try FileManager.default.attributesOfItem(atPath: store.file(id).path)
    #expect(attrs[.posixPermissions] as? Int == 0o600)

    var device = HomeDevice(name: row.name, addresses: [.init(latest: row, first: 1, last: 2, since: 1)])
    device.profile = DeviceProfile(row, owner: saved.metadata?[row.mac])
    let report = HomeNetwork(sampled: 2, devices: [device])
    let images = DeviceIcons(directory: dir).load(report)
    #expect(images[id] != nil)
    #expect(FlavourIcon(profile: device.profile, images: images).label == "Car (set by you)")
    #expect(report.groups(by: .flavour).first?.title == "Car")
    for mode in NetworkGrouping.allCases {
        for scheme in [ColorScheme.light, .dark] {
            let rep = try render(report, mode: mode, path: nil, scheme: scheme, images: images)
            // The fixture's custom artwork is the only magenta object in the row.
            let visible = stride(from: 0, to: rep.pixelsHigh, by: 4).contains { y in
                let x = Int(75 * CGFloat(rep.pixelsWide) / rep.size.width)
                guard let pixel = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return min(pixel.redComponent, pixel.blueComponent) - pixel.greenComponent > 0.45
            }
            #expect(visible, "\(mode) \(scheme)")
        }
    }

    let nextID = UUID()
    edits.icon = nextID
    choices.apply(edits, to: [row.mac])
    try store.save(choices, replacing: saved, additions: [nextID: png])
    #expect(FileManager.default.fileExists(atPath: store.file(id).path))
    let replaced = choices
    edits.icon = nil
    choices.apply(edits, to: [row.mac, second])
    try store.save(choices, replacing: replaced, additions: [:])
    #expect(!FileManager.default.fileExists(atPath: store.file(id).path))
    #expect(!FileManager.default.fileExists(atPath: store.file(nextID).path))
    #expect(store.load(report).isEmpty)
    #expect(FlavourIcon(profile: device.profile, images: store.load(report)).custom == nil)
    let reset = try NetworkChoices.read(in: dir)
    #expect(reset.metadata?[row.mac]?.flavour == .car)
    #expect(reset.metadata?[row.mac]?.icon == nil)
}

// Explicit local opt-in. A normal test or gate never reads the owner's inventory.
@MainActor @Test(.enabled(if: ProcessInfo.processInfo.environment["LOADMON_LOCAL_PICTURES"] != nil))
func networkLocalPictures() throws {
    guard let prefix = ProcessInfo.processInfo.environment["LOADMON_LOCAL_PICTURES"] else { return }
    let data = try #require(DaemonClient.data("/v1/network/devices"))
    var report = try JSONDecoder().decode(HomeNetwork.self, from: data)
    try #require(report.problem == nil && !report.devices.isEmpty)
    for i in report.devices.indices where report.devices[i].profile == nil {
        // The pre-upgrade daemon includes models only when a row is expanded.
        let id = report.devices[i].id
        let detail = try #require(DaemonClient.data("/v1/network/devices?detail=" + id))
        let full = try JSONDecoder().decode(HomeNetwork.self, from: detail)
        let row = try #require(full.devices.first { $0.id == id }?.addresses.first?.latest)
        report.devices[i].profile = DeviceProfile(row)
    }
    let images = DeviceIcons.local.load(report)
    for mode in NetworkGrouping.allCases {
        let key = mode == .none ? "none" : mode == .node ? "node" : "flavour"
        for scheme in [ColorScheme.light, .dark] {
            let tone = scheme == .light ? "light" : "dark"
            try render(report, mode: mode, path: "\(prefix)-\(key)-\(tone).png", scheme: scheme, images: images)
        }
    }
}

@discardableResult
@MainActor private func render(_ report: HomeNetwork, mode: NetworkGrouping, path: String?,
                               editing: String? = nil, scheme: ColorScheme = .light,
                               images: [UUID: NSImage] = [:]) throws -> NSBitmapImageRep {
    let view = NetworkList(network: report, edit: editing == nil ? nil : { _, _ in },
                           expanded: .constant(editing), grouping: .constant(mode), images: images)
        .frame(width: Panel.width - Panel.padding * 2)
        .padding(Panel.padding)
    let image = try capture(view, scheme: scheme, path: path)
    #expect(image.size.width == Panel.width)
    return image
}

@MainActor private func capture(_ view: some View, scheme: ColorScheme, path: String?) throws -> NSBitmapImageRep {
    let host = NSHostingView(rootView: view.background(Color(nsColor: .windowBackgroundColor))
        .environment(\.colorScheme, scheme))
    host.frame = NSRect(origin: .zero, size: host.fittingSize)
    let window = NSWindow(contentRect: host.frame, styleMask: [.borderless], backing: .buffered, defer: false)
    window.appearance = NSAppearance(named: scheme == .light ? .aqua : .darkAqua)
    window.backgroundColor = .windowBackgroundColor
    window.contentView = host
    host.layoutSubtreeIfNeeded()
    let rep = try #require(host.bitmapImageRepForCachingDisplay(in: host.bounds))
    host.cacheDisplay(in: host.bounds, to: rep)
    if let path {
        let png = try #require(rep.representation(using: .png, properties: [:]))
        try NetworkFile.write(png, to: URL(fileURLWithPath: path))
    }
    return rep
}
