// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import SwiftUI

struct NetworkTab: View {
    let endpoint: DaemonEndpoint
    @State private var network: HomeNetwork?
    @State private var changeError: String?
    @State private var revision = 0

    var body: some View {
        VStack(alignment: .leading) {
            if let changeError { Text(changeError).foregroundStyle(.red) }
            if let network {
                NetworkList(network: network, edit: endpoint == .local ? update : nil)
            } else {
                Text("Reading network…").foregroundStyle(.secondary)
            }
        }
        .task(id: revision) {
            while !Task.isCancelled {
                do {
                    guard let request = endpoint.request("/v1/network/devices") else { throw URLError(.badURL) }
                    let (data, response) = try await DaemonClient.session.data(for: request)
                    guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
                    let result = try JSONDecoder().decode(HomeNetwork.self, from: data)
                    guard !Task.isCancelled else { return }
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

    private func update(_ change: (inout NetworkChoices) -> Void) {
        let directory = URL.applicationSupportDirectory.appendingPathComponent("Loadmon")
        do {
            var choices = try NetworkChoices.read(in: directory)
            change(&choices)
            try choices.save(in: directory)
            changeError = nil
            revision += 1
        } catch {
            changeError = "Could not save the correction. Check access to Loadmon’s data folder."
        }
    }
}

struct NetworkList: View {
    let network: HomeNetwork
    var edit: (((inout NetworkChoices) -> Void) -> Void)?
    @State var expanded: String?
    @State private var label = ""
    @State private var unitLabel = ""

    private func time(_ value: Double) -> String {
        let date = Date(timeIntervalSince1970: value)
        return date.formatted(date: Calendar.current.isDateInToday(date) ? .omitted : .abbreviated, time: .shortened)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let problem = network.problem {
                Label(problem, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                if let sampled = network.sampled {
                    Text("Last successful reading · \(time(sampled))").foregroundStyle(.secondary)
                }
            }
            if let sampled = network.sampled {
                let online = network.devices.filter(\.online)
                let recent = network.devices.filter { !$0.online && sampled - $0.addresses[0].last < 7 * 86400 }
                let older = network.devices.filter { !$0.online && sampled - $0.addresses[0].last >= 7 * 86400 }
                HStack {
                    Text(network.problem == nil ? "Online now · \(online.count)" : "At last reading · \(online.count)")
                        .font(.headline)
                    Spacer()
                    if network.problem == nil { Text("Updated \(time(sampled))").foregroundStyle(.secondary) }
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
        }
        .padding(.vertical, 4)
    }

    private func rows(_ devices: [HomeDevice]) -> some View {
        ForEach(devices) { device in
            let address = device.addresses[0]
            Divider()
            Button {
                expanded = expanded == device.id ? nil : device.id
                label = device.name
                unitLabel = network.units[address.latest.unit] ?? ""
            } label: {
                HStack(spacing: 9) {
                    Image(systemName: expanded == device.id ? "chevron.down" : "chevron.right")
                        .font(.caption.bold()).frame(width: 10).foregroundStyle(.secondary)
                    Circle().fill(device.online && network.problem == nil ? Color.green : Color.secondary.opacity(0.4))
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 3) {
                        HStack {
                            Text(device.name).fontWeight(.semibold)
                            if device.isNew {
                                Text("NEW").font(.caption2.bold()).foregroundStyle(Color.accentColor)
                            }
                            if device.addresses.count > 1 {
                                Text("\(device.addresses.count) addresses").font(.caption).foregroundStyle(.secondary)
                            }
                        }
                        Text(description(address.latest)).foregroundStyle(.secondary).font(.callout)
                        if let possible = device.possible.first {
                            Text("Probably the same as …\(possible.suffix(5)) · Review").foregroundStyle(.orange)
                        }
                    }
                    Spacer(minLength: 4)
                    VStack(alignment: .trailing, spacing: 3) {
                        Text(address.since.map { "Since " + time($0) } ?? time(address.last))
                        Text(address.latest.ip.isEmpty ? "…\(address.id.suffix(5))" : address.latest.ip)
                            .monospacedDigit().font(.caption).foregroundStyle(.secondary)
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            if expanded == device.id { detail(device) }
        }
    }

    private func description(_ device: LoadmonKit.Attachment) -> String {
        var parts = [String]()
        if !device.unit.isEmpty { parts.append(network.units[device.unit] ?? "Orbi …\(device.unit.suffix(5))") }
        if !device.connection.isEmpty { parts.append(device.connection) }
        if !device.rate.isEmpty && device.rate != "0" {
            parts.append(Int(device.rate) == nil ? device.rate : "\(device.rate) Mb/s")
        }
        if let signal = device.signal, signal != 0 { parts.append("Signal \(signal)") }
        if device.access.lowercased().hasPrefix("block") { parts.append("Blocked") }
        return parts.isEmpty ? "Link details unavailable" : parts.joined(separator: " · ")
    }

    private func detail(_ device: HomeDevice) -> some View {
        let addresses = device.addresses.map(\.id)
        let latest = device.addresses[0].latest
        return VStack(alignment: .leading, spacing: 7) {
            Text(device.evidence).font(.callout)
            if !latest.model.isEmpty || !latest.access.isEmpty {
                Text([latest.model, latest.access].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let edit {
                HStack {
                    TextField("Device name", text: $label)
                    Button("Rename") { edit { $0.rename(addresses, to: label) } }
                    Menu("Join with…") {
                        ForEach(network.devices.filter { $0.id != device.id }) { other in
                            Button("\(other.name) · …\(other.addresses[0].id.suffix(5))") {
                                edit { $0.join(addresses + other.addresses.map(\.id)) }
                            }
                        }
                    }.fixedSize()
                }
                if !device.possible.isEmpty {
                    ForEach(network.devices.filter { other in
                        other.addresses.contains { device.possible.contains($0.id) }
                    }) { other in
                        HStack {
                            Text("\(other.name) · …\(other.addresses[0].id.suffix(5))")
                            Spacer()
                            Button("Same device") { edit { $0.join(addresses + other.addresses.map(\.id)) } }
                            Button("Keep separate") { edit { $0.keepApart(addresses, other.addresses.map(\.id)) } }
                        }
                    }
                }
                if !latest.unit.isEmpty {
                    HStack {
                        TextField("Orbi location · …\(latest.unit.suffix(5))", text: $unitLabel)
                        Button("Name unit") { edit { $0.units[latest.unit] = unitLabel.isEmpty ? nil : unitLabel } }
                    }
                }
            }
            ForEach(device.addresses) { address in
                HStack {
                    Text(address.id).monospaced()
                    Text(address.latest.isPrivate ? "Private" : "Hardware").foregroundStyle(.secondary)
                    Spacer()
                    Text(address.since == nil || network.problem != nil ? time(address.last) : "Connected")
                    if let edit, addresses.count > 1 {
                        Button("Separate") { edit { $0.separate(address.id, from: addresses) } }
                    }
                }.font(.caption)
            }
        }
        .controlSize(.small).padding(10)
        .background(.secondary.opacity(0.07), in: RoundedRectangle(cornerRadius: 7))
        .padding(.leading, 18)
    }
}
