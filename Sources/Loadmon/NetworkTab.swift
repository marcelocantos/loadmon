// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import SwiftUI

struct NetworkTab: View {
    let endpoint: DaemonEndpoint
    @State private var network: HomeNetwork?
    @State private var images = [UUID: NSImage]()
    @State private var changeError: String?
    @State private var revision = 0
    @State private var expanded: String?
    @AppStorage("network.grouping") private var grouping = NetworkGrouping.none

    var body: some View {
        VStack(alignment: .leading) {
            if let changeError { Text(changeError).foregroundStyle(.red) }
            if let network {
                NetworkList(network: network, edit: endpoint == .local ? update : nil, expanded: $expanded,
                            grouping: $grouping, images: endpoint == .local ? images : [:])
            } else {
                Text("Reading network…").foregroundStyle(.secondary)
            }
        }
        .task(id: "\(revision)/\(expanded ?? "")") {
            while !Task.isCancelled {
                do {
                    let path = "/v1/network/devices" + (expanded.map { "?detail=" + $0 } ?? "")
                    guard let request = endpoint.request(path) else { throw URLError(.badURL) }
                    let (data, response) = try await DaemonClient.session.data(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                    let result = try JSONDecoder().decode(HomeNetwork.self, from: data)
                    guard !Task.isCancelled else { return }
                    if endpoint == .local { images = DeviceIcons.local.load(result, reusing: images) }
                    network = result
                } catch {
                    guard !Task.isCancelled else { return }
                    var stale = network ?? HomeNetwork()
                    stale.problem = "Cannot read network data from Loadmon"
                    network = stale
                }
                do { try await Task.sleep(for: .seconds(10)) } catch { return }
            }
        }
    }

    private func update(_ additions: [UUID: Data], _ change: (inout NetworkChoices) -> Void) {
        do {
            let old = try NetworkChoices.read(in: DeviceIcons.local.directory)
            var choices = old
            change(&choices)
            try DeviceIcons.local.save(choices, replacing: old, additions: additions)
            changeError = nil
            revision += 1
        } catch {
            changeError = "Could not save the correction. Check access to Loadmon’s data folder."
        }
    }
}

struct FlavourIcon: View {
    let flavour: DeviceFlavour
    enum Source { case heading, automatic, owner }
    let source: Source
    var custom: NSImage?

    init(_ flavour: DeviceFlavour, source: Source = .heading) {
        self.flavour = flavour
        self.source = source
    }

    init(profile: DeviceProfile?, images: [UUID: NSImage] = [:]) {
        self.init(profile?.flavour ?? .other, source: profile?.owner?.flavour == nil ? .automatic : .owner)
        custom = profile?.owner?.icon.flatMap { images[$0] }
    }

    var symbol: String {
        switch flavour {
        case .desktop: "desktopcomputer"
        case .laptop: "laptopcomputer"
        case .phone: "iphone"
        case .tablet: "ipad.landscape"
        case .wearable: "applewatch"
        case .media: "play.tv"
        case .audio: "hifispeaker"
        case .console: "gamecontroller"
        case .camera: "camera"
        case .printer: "printer"
        case .network: "wifi.router"
        case .server: "server.rack"
        case .iot:
            if #available(macOS 15.1, *) { "bolt.house" } else { "house" }
        case .car: "car"
        case .other: "questionmark.circle"
        }
    }

    var label: String {
        switch source {
        case .heading: flavour.rawValue
        case .automatic: flavour.rawValue + (flavour == .other ? " (unclassified)" : " (inferred)")
        case .owner: flavour.rawValue + " (set by you)"
        }
    }

    @ViewBuilder private var artwork: some View {
        if let custom {
            Image(nsImage: custom).renderingMode(.original).resizable().interpolation(.high)
                .scaledToFit().frame(width: 52, height: 35)
        } else {
            standard
        }
    }

    private var standard: some View {
        Image(systemName: symbol)
            .font(.system(size: flavour == .other ? 14 : 17, weight: source == .owner ? .semibold : .regular))
            .overlay {
                if symbol == "house" {
                    Image(systemName: "bolt.fill").font(.system(size: 8)).offset(y: 2)
                }
            }
            .frame(width: 25, height: 24)
            .foregroundStyle(source == .automatic || flavour == .other ? Color.secondary : Color.primary)
    }

    var body: some View {
        artwork
            .overlay(alignment: .bottomTrailing) {
                if source == .owner {
                    Image(systemName: "checkmark.circle.fill").font(.system(size: 9).bold())
                        .foregroundStyle(Color.accentColor).padding(1).background(.background, in: Circle())
                        .offset(x: 3, y: 1)
                }
            }
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(verbatim: label))
            .help(flavour == .iot ? label + "\nSmart home and energy, including solar Wi-Fi modules" : label)
    }
}

struct NetworkList: View {
    let network: HomeNetwork
    var edit: (([UUID: Data], (inout NetworkChoices) -> Void) -> Void)?
    @Binding var expanded: String?
    var grouping: Binding<NetworkGrouping> = .constant(.none)
    var images = [UUID: NSImage]()
    @State private var pendingIcon: Data?
    @State private var iconError: String?
    @State private var metadata = DeviceEdits()
    @State private var label = ""
    @State private var unitLabel = ""

    private func time(_ value: Double) -> String {
        let date = Date(timeIntervalSince1970: value)
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }

    func presenceLabel(_ address: NetworkAddress) -> String {
        guard let since = address.since else { return time(address.last) }
        return (address.observedArrival == true ? "Since " : "Online by ") + time(since)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem = network.problem {
                if problem == HomeNetwork.connecting.problem {
                    Label(problem, systemImage: "wifi").foregroundStyle(.secondary)
                } else {
                    Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if problem == HomeNetwork.signedOut.problem {
                    Text("On your home network, wait ten minutes, then pipe the password to loadmon-api router login.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                if let sampled = network.sampled {
                    Text("Last successful reading · \(time(sampled))").foregroundStyle(.secondary)
                }
            }
            if let sampled = network.sampled {
                HStack {
                    Picker("Group by", selection: grouping) {
                        ForEach(NetworkGrouping.allCases, id: \.self) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }.pickerStyle(.segmented).fixedSize()
                    Spacer()
                    if network.problem == nil { Text("Updated \(time(sampled))").foregroundStyle(.secondary) }
                }
                if let problem = network.meshProblem {
                    Text(verbatim: problem).font(.callout).foregroundStyle(.orange)
                }
                ForEach(network.groups(by: grouping.wrappedValue)) { group in
                    if grouping.wrappedValue != .none {
                        HStack {
                            if grouping.wrappedValue == .flavour {
                                FlavourIcon(group.devices.first?.profile?.flavour ?? .other)
                            }
                            Text(verbatim: group.title).lineLimit(2)
                                .accessibilityHidden(grouping.wrappedValue == .flavour)
                            Spacer()
                            if group.devices.allSatisfy(\.online) && network.problem == nil {
                                Text("\(group.devices.count) online now").monospacedDigit().foregroundStyle(.secondary)
                            } else {
                                Text("\(group.devices.count) total").monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                        .font(.headline).padding(.horizontal, 8).padding(.vertical, 5)
                        .background(.secondary.opacity(0.09), in: RoundedRectangle(cornerRadius: 6))
                    }
                    section(group.devices, sampled: sampled)
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func section(_ devices: [HomeDevice], sampled: Double) -> some View {
        let online = devices.filter(\.online)
        let week: Double = 7 * 86400
        let recent = devices.filter { !$0.online && sampled - ($0.addresses.first?.last ?? 0) < week }
        let older = devices.filter { !$0.online && sampled - ($0.addresses.first?.last ?? 0) >= week }
        if grouping.wrappedValue == .none || (!online.isEmpty && (network.problem != nil || online.count < devices.count)) {
            Text(network.problem == nil ? "Online now · \(online.count)" : "At last reading · \(online.count)")
                .font(.headline)
        }
        rows(online)
        if !recent.isEmpty {
            Text("Seen this week · \(recent.count)").font(.headline).padding(.top, 6)
            rows(recent)
        }
        if !older.isEmpty {
            DisclosureGroup("Older devices · \(older.count)") { rows(older) }.padding(.top, 6)
        }
    }

    private func rows(_ devices: [HomeDevice]) -> some View {
        ForEach(devices) { device in
            if let address = device.addresses.first { row(device, address) }
        }
    }

    @ViewBuilder
    private func row(_ device: HomeDevice, _ address: NetworkAddress) -> some View {
        Divider()
        Button {
            expanded = expanded == device.id ? nil : device.id
            label = device.name
            metadata = device.profile?.owner ?? DeviceEdits()
            pendingIcon = nil
            iconError = nil
            unitLabel = network.units[address.latest.unit] ?? ""
        } label: {
            HStack(spacing: 9) {
                Image(systemName: expanded == device.id ? "chevron.down" : "chevron.right")
                    .font(.caption.bold()).frame(width: 10).foregroundStyle(.secondary)
                Circle().fill(device.online && network.problem == nil ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                FlavourIcon(profile: device.profile, images: images)
                    .frame(width: images.isEmpty ? 25 : 52)
                VStack(alignment: .leading, spacing: 3) {
                    HStack {
                        Text(verbatim: device.name).fontWeight(.semibold).lineLimit(2)
                        if device.isNew {
                            Text("NEW").fixedSize().font(.caption2.bold()).foregroundStyle(Color.accentColor)
                        }
                        if device.addressCount > 1 {
                            Text("\(device.addressCount) addresses").fixedSize().font(.caption).foregroundStyle(.secondary)
                        }
                        if device.newAddress {
                            Text("New address today").fixedSize().font(.caption.bold()).foregroundStyle(Color.accentColor)
                        }
                    }
                    Text(verbatim: description(address.latest)).lineLimit(2).foregroundStyle(.secondary).font(.callout)
                    if let possible = device.possible.first {
                        Text("Probably the same as …\(possible.suffix(5)) · Review").foregroundStyle(.orange)
                    }
                }
                Spacer(minLength: 4)
                VStack(alignment: .trailing, spacing: 3) {
                    Text(presenceLabel(address)).multilineTextAlignment(.trailing)
                    Text(verbatim: address.latest.ip.isEmpty ? "…\(address.id.suffix(5))" : address.latest.ip)
                        .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        if expanded == device.id {
            if device.members != nil && device.addresses.count == device.addressCount {
                detail(device, latest: address.latest)
            } else if network.problem == nil {
                Text("Reading addresses…").foregroundStyle(.secondary)
            }
        }
    }

    private func description(_ device: LoadmonKit.Attachment) -> String {
        var parts = [network.nodeName(device.unit)]
        if !device.connection.isEmpty { parts.append(device.connectionLabel) }
        if !device.rate.isEmpty && device.rate != "0" {
            parts.append(Int(device.rate) == nil ? device.rate : "\(device.rate) Mb/s")
        }
        if let signal = device.signal, signal != 0 { parts.append("Signal \(signal)") }
        if device.access.lowercased().hasPrefix("block") { parts.append("Blocked") }
        return parts.joined(separator: " · ")
    }

    @ViewBuilder
    private func facts(_ device: HomeDevice, latest: LoadmonKit.Attachment) -> some View {
        let owner = device.profile?.owner
        let model = owner?.model ?? ""
        let manufacturer = device.profile?.manufacturer.map {
            $0 + (owner?.manufacturer.isEmpty == false ? "" : " (inferred)")
        }
        let description = [FlavourIcon(profile: device.profile).label, manufacturer, model.isEmpty ? nil : model,
                           latest.model.isEmpty ? nil : latest.model + " (reported)",
                           latest.access.isEmpty ? nil : latest.access].compactMap { $0 }.joined(separator: " · ")
        if !description.isEmpty {
            Text(verbatim: description).lineLimit(3).foregroundStyle(.secondary)
        }
        if let first = device.firstSeen {
            Text("First seen \(Date(timeIntervalSince1970: first).formatted(date: .abbreviated, time: .shortened))")
                .foregroundStyle(.secondary)
        }
        if let notes = owner?.notes, !notes.isEmpty, edit == nil {
            Text(verbatim: notes).lineLimit(8)
        }
        let visits = device.addresses.flatMap(\.visits).sorted { $0.at > $1.at }.prefix(4)
        if visits.count > 1 {
            Text("Recent connections").fontWeight(.medium)
            ForEach(Array(visits.enumerated()), id: \.offset) { _, visit in
                HStack {
                    Text(time(visit.at)).monospacedDigit().foregroundStyle(.secondary)
                    Text(verbatim: network.nodeName(visit.attachment.unit)).lineLimit(2)
                    Text(verbatim: visit.attachment.connectionLabel).lineLimit(1).foregroundStyle(.secondary)
                }
            }
        }
    }

    private func chooseIcon(_ urls: [URL]) {
        do {
            guard urls.count == 1, let url = urls.first else { throw CocoaError(.fileReadUnknown) }
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }
            pendingIcon = try DeviceIcons.prepare(url)
            metadata.icon = UUID()
            iconError = nil
        } catch {
            iconError = "Choose one local PNG, JPEG or HEIC image up to 16 MB."
        }
    }

    @ViewBuilder private var iconEditor: some View {
        HStack(spacing: 12) {
            if let id = metadata.icon {
                if let image = pendingIcon.flatMap({ NSImage(data: $0) }) ?? images[id] {
                    Image(nsImage: image).resizable().scaledToFit().frame(width: 52, height: 35)
                        .accessibilityLabel("Custom device icon")
                } else {
                    Text("Icon unavailable").foregroundStyle(.orange)
                }
            }
            Text("Drop an icon here or copy a file in Finder")
            PasteButton(payloadType: URL.self, onPaste: chooseIcon)
            if metadata.icon != nil {
                Button("Use flavour icon") {
                    metadata.icon = nil
                    pendingIcon = nil
                    iconError = nil
                }.fixedSize()
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
        .dropDestination(for: URL.self) { urls, _ in
            chooseIcon(urls)
            return iconError == nil
        }
        if let iconError { Text(iconError).foregroundStyle(.orange) }
    }

    private func detail(_ device: HomeDevice, latest: LoadmonKit.Attachment) -> some View {
        let addresses = device.addresses.map(\.id)
        return VStack(alignment: .leading, spacing: 7) {
            Text(device.evidence).font(.callout)
            facts(device, latest: latest)
            if let save = edit {
                let edit: ((inout NetworkChoices) -> Void) -> Void = { save([:], $0) }
                HStack {
                    TextField("Device name", text: $label)
                    Button("Rename") { edit { $0.rename(addresses, to: label) } }
                    Menu("Join with…") {
                        ForEach(network.devices.filter { $0.id != device.id }) { other in
                            Button {
                                edit { $0.join(addresses + (other.members ?? [])) }
                            } label: {
                                Text(verbatim: "\(other.name) · …\(other.id.suffix(5))").lineLimit(2)
                            }
                        }
                    }.fixedSize()
                }
                HStack {
                    Picker("Flavour", selection: $metadata.flavour) {
                        Text("Automatic").tag(DeviceFlavour?.none)
                        ForEach(DeviceFlavour.allCases, id: \.self) { flavour in
                            Text(flavour.rawValue).tag(Optional(flavour))
                        }
                    }.fixedSize()
                    TextField("Manufacturer", text: $metadata.manufacturer)
                    TextField("Model", text: $metadata.model)
                }
                iconEditor
                HStack(spacing: 12) {
                    TextField("Notes", text: $metadata.notes, axis: .vertical).lineLimit(1...4)
                    Button("Save details") {
                        var additions = [UUID: Data]()
                        if let id = metadata.icon, let pendingIcon { additions[id] = pendingIcon }
                        save(additions) { $0.apply(metadata, to: addresses) }
                    }
                    .fixedSize().disabled(metadata == (device.profile?.owner ?? DeviceEdits()))
                }
                if !device.possible.isEmpty {
                    ForEach(network.devices.filter { other in
                        other.members?.contains(where: { device.possible.contains($0) }) == true
                    }) { other in
                        HStack(spacing: 20) {
                            Text(verbatim: "\(other.name) · …\(other.id.suffix(5))").lineLimit(2)
                            Spacer()
                            Button("Same device") { edit { $0.join(addresses + (other.members ?? [])) } }
                            Button("Keep separate") { edit { $0.keepApart(addresses, other.members ?? []) } }
                        }.lineLimit(nil).fixedSize(horizontal: false, vertical: true)
                    }
                }
                if !latest.unit.isEmpty {
                    HStack {
                        TextField("Orbi location · …\(latest.unit.suffix(5))", text: $unitLabel)
                        Button("Name unit") {
                            let value = unitLabel.trimmingCharacters(in: .whitespacesAndNewlines)
                            edit { $0.units[latest.unit] = value.isEmpty ? nil : String(value.prefix(64)) }
                        }
                    }
                    .onChange(of: latest.unit) { _, unit in unitLabel = network.units[unit] ?? "" }
                }
            }
            ForEach(device.addresses) { address in
                HStack {
                    Text(address.id).monospaced()
                    Text(address.latest.isPrivate ? "Private" : "Hardware").foregroundStyle(.secondary)
                    Spacer()
                    Text(address.since == nil || network.problem != nil ? time(address.last) : "Connected")
                    if let edit, addresses.count > 1 {
                        Button("Separate") { edit([:]) { $0.separate(address.id, from: addresses) } }
                    }
                }.font(.caption)
            }
        }
        .controlSize(.small).padding(10)
        .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        .padding(.leading, 18)
    }
}
