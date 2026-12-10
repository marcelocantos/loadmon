// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
import SwiftUI

/// Owned by the app delegate, independently of the transient dashboard.
final class CulpritIncidentWindow {
    private(set) var window: NSWindow?

    @MainActor
    /// `machine` names a peer whose incidents these are (🎯T49); nil is this Mac.
    func show(_ load: WorkloadLoad, endpoint: DaemonEndpoint = .local, machine: String? = nil) {
        let window: NSWindow
        if let existing = self.window {
            window = existing
        } else {
            window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: 540, height: 420),
                styleMask: [.titled, .closable, .miniaturizable, .resizable],
                backing: .buffered, defer: false
            )
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.contentMinSize = NSSize(width: 345, height: 220)
            window.center()
            self.window = window
        }
        window.title = "Loadmon incidents — \(load.name)" + (machine.map { " on \($0)" } ?? "")
        window.contentViewController = NSHostingController(rootView:
            ScrollView {
                CulpritIncidentsView(workload: load.key, endpoint: endpoint)
                    .padding(16)
            }
        )
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }
}

struct CulpritIncidentPage: Decodable {
    var incidents: [CulpritIncident]
    var truncated: Bool

    static func requestURL(base: String, workload: String) -> URL? {
        guard var url = URLComponents(string: base + "/v1/incidents") else { return nil }
        url.queryItems = [URLQueryItem(name: "state", value: "open"), URLQueryItem(name: "workload", value: workload)]
        return url.url
    }
}

struct CulpritIncident: Decodable, Identifiable {
    struct Evidence: Decodable {
        var finding: String
        var window: Double
        var processes: [Process]
    }

    struct Process: Decodable, Identifiable {
        var id: String
        var pid: Int
        var name: String
        var cwd: String
        var cpuCores: Double
        var memBytes: Double
        var writtenBytes: Double

        var measurements: String {
            "\(CulpritFormat.cores(cpuCores)) cores · \(CulpritFormat.bytes(memBytes)) memory · \(CulpritFormat.bytes(writtenBytes)) written"
        }
    }

    var id: Int64
    var rule: String
    var severity: String
    var opened: Double
    var evidence: Evidence

    var title: String {
        let name = rule == "orphan" ? "Idle workload still using resources" : rule.replacingOccurrences(of: "_", with: " ").capitalized
        return "\(name) · #\(id)"
    }

    var inspectionCommand: String { "loadmonctl incident \(id)" }

    func clipboardReport(workload: String) -> CulpritClipboardReport {
        CulpritClipboardReport(
            title: "Loadmon incident — " + title,
            facts: [
                "Workload: \(workload)", "Rule: \(rule)", "Severity: \(severity)",
                "Opened: \(Date(timeIntervalSince1970: opened).formatted())",
                "Evidence window: \(evidence.window.formatted()) seconds",
                "Finding: \(evidence.finding)", "Inspect: \(inspectionCommand)",
            ],
            processes: evidence.processes.map { "\($0.name) (PID \($0.pid)) — \($0.measurements) — \($0.cwd)" }
        )
    }
}

struct CulpritIncidentsView: View {
    var workload: String
    var endpoint: DaemonEndpoint = .local
    @State private var page: CulpritIncidentPage?
    @State private var failed = false
    @State private var retry = 0

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let page {
                if page.incidents.isEmpty { Text("No open incidents for this workload.").foregroundStyle(.secondary) }
                ForEach(page.incidents) { incident in
                    VStack(alignment: .leading, spacing: 4) {
                        Text(incident.title).fontWeight(.semibold)
                        Text(incident.evidence.finding.isEmpty ? "No finding was recorded." : incident.evidence.finding)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                        Text("\(incident.severity.capitalized) · Opened \(Date(timeIntervalSince1970: incident.opened).formatted()) · \(incident.evidence.window.formatted()) s evidence window")
                            .foregroundStyle(.secondary)
                        if !incident.evidence.processes.isEmpty {
                            Text("Processes at detection").fontWeight(.medium)
                            ForEach(incident.evidence.processes) { process in
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(process.name) · PID \(process.pid) · \(process.measurements)")
                                    if !process.cwd.isEmpty {
                                        Text(process.cwd).foregroundStyle(.secondary)
                                            .lineLimit(1).truncationMode(.head)
                                    }
                                }
                                .textSelection(.enabled)
                            }
                        }
                        HStack {
                            Text(incident.inspectionCommand).font(.caption.monospaced()).textSelection(.enabled)
                            Button {
                                incident.clipboardReport(workload: workload).copy()
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Copy report for incident \(incident.id)")
                            .help("Copy incident report")
                        }
                    }
                }
                if page.truncated { Text("More incidents are available in loadmonctl.").foregroundStyle(.secondary) }
            } else if failed {
                HStack(spacing: 6) {
                    Text("Couldn’t load incidents.")
                    Button("Retry") { retry += 1 }.buttonStyle(.borderless)
                }
            } else {
                Text("Loading incidents…").foregroundStyle(.secondary)
            }
        }
        .font(.caption)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.06)))
        .task(id: retry) { await load() }
    }

    private func load() async {
        failed = false
        do {
            guard let url = CulpritIncidentPage.requestURL(base: endpoint.base, workload: workload) else {
                throw URLError(.badURL)
            }
            let (data, response) = try await DaemonClient.session.data(for: endpoint.request(url))
            guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
            let decoder = JSONDecoder()
            decoder.keyDecodingStrategy = .convertFromSnakeCase
            page = try decoder.decode(CulpritIncidentPage.self, from: data)
        } catch {
            if !Task.isCancelled { failed = true }
        }
    }
}
