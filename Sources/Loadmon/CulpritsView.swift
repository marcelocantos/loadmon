// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
import SwiftUI

/// The windows the culprit list can cover. All are within the daemon's in-memory hour.
enum CulpritWindow {
    static let choices: [(label: String, seconds: Double)] = [
        ("1", 60), ("5", 300), ("10", 600), ("60", 3600),
    ]
    static let initial = 300.0
    static let rows = 12
}

private extension Resource {
    /// The graph's colour for the same quantity.
    var color: Color {
        switch self {
        case .cpu: return Palette.colors[0]
        case .memory: return Palette.colors[4]
        case .disk: return Palette.colors[3]
        }
    }
}

/// What is straining the machine, and the workloads behind it, heaviest first.
struct CulpritsView: View {
    var report: CulpritReport?
    @Binding var window: Double
    var home: String
    /// True while the optional root probe (`loadmond`) is connected to the daemon.
    var rootProbe = false
    /// Opens a T3 thread in T3 Code.
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @State private var expanded: Set<String>
    @State private var openIncidentWorkload: String?

    init(report: CulpritReport?, window: Binding<Double>, home: String, rootProbe: Bool = false,
         expanded: Set<String> = [], open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.report = report
        _window = window
        self.home = home
        self.rootProbe = rootProbe
        self.open = open
        _expanded = State(initialValue: expanded)
    }

    private static let column: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            WrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                windowPicker
                if let report {
                    if report.findings.isEmpty {
                        Text("Nothing is straining the machine.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .padding(.leading, 4)
                    } else {
                        ForEach(report.findings) { finding in
                            findingChip(finding, machine: report.machine)
                        }
                    }
                }
            }
            if let report {
                let scale = ColumnScale(workloads: report.workloads)
                columnHeads
                ForEach(report.workloads) { culprit in
                    row(culprit, machine: report.machine, scale: scale)
                }
                if report.machine.unobservedCores >= Culprits.minCores {
                    let tail = rootProbe
                        ? "cores went to the kernel."
                        : "cores went to the kernel and to processes loadmon cannot read."
                    Text("\(CulpritFormat.cores(report.machine.unobservedCores)) \(tail)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Measuring workloads…").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var windowPicker: some View {
        HStack(spacing: 4) {
            Picker("Window", selection: $window) {
                ForEach(CulpritWindow.choices, id: \.seconds) { choice in
                    Text(choice.label).tag(choice.seconds)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .fixedSize()
            Text("min")
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.trailing, 2)
    }

    private func findingChip(_ finding: Finding, machine: MachineLoad) -> some View {
        HStack(spacing: 5) {
            Text(finding.resource.label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(finding.resource.color))
            Text(CulpritFormat.alert(finding.resource, machine: machine))
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .frame(minHeight: 16)
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(finding.resource.color.opacity(0.12)))
        .help(findingTooltip(finding))
    }

    private func findingTooltip(_ finding: Finding) -> String {
        guard !finding.culprits.isEmpty else { return finding.headline }
        let names = finding.culprits.map { "\($0.name) \($0.amount)" }.joined(separator: " · ")
        return "\(finding.headline)\n\(names)"
    }

    private var columnHeads: some View {
        HStack(spacing: 6) {
            Text("Workload").frame(maxWidth: .infinity, alignment: .leading)
            Text("Cores").frame(width: Self.column, alignment: .trailing)
            Text("Memory").frame(width: Self.column, alignment: .trailing)
            Text("Written").frame(width: Self.column, alignment: .trailing)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.top, 2)
    }

    private func row(_ culprit: Culprit, machine: MachineLoad, scale: ColumnScale) -> some View {
        let load = culprit.load
        let isOpen = expanded.contains(load.key)
        let showsIncidents = openIncidentWorkload == load.key
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 8)
                        Text(load.kindLabel)
                            .font(.caption2.weight(.semibold))
                            .padding(.horizontal, 4)
                            .padding(.vertical, 1)
                            .background(Capsule().fill(Color.primary.opacity(0.1)))
                            .fixedSize()
                        Text(load.name).font(.callout).lineLimit(1).truncationMode(.middle)
                        ForEach(culprit.flagged, id: \.self) { resource in
                            Text(resource.label)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.white)
                                .padding(.horizontal, 4)
                                .padding(.vertical, 1)
                                .background(Capsule().fill(resource.color))
                                .fixedSize()
                        }
                        if load.incidentsOpen > 0 || showsIncidents {
                            Button {
                                openIncidentWorkload = showsIncidents ? nil : load.key
                            } label: {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .frame(width: 18, height: 18)
                                    .background {
                                        if showsIncidents {
                                            RoundedRectangle(cornerRadius: 4).fill(Color.orange.opacity(0.16))
                                        }
                                    }
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel(showsIncidents ? "Hide incidents for \(load.name)" : "Inspect incidents for \(load.name)")
                            .help(showsIncidents ? "Hide incident details" : "Inspect incident details")
                        }
                    }
                    Text(subtitle(culprit))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .padding(.leading, 13)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                HStack(spacing: 3) {
                    if let url = T3Link.app(fromWeb: load.link) {
                        Button {
                            open(url)
                        } label: {
                            Image(systemName: "arrow.up.forward.app")
                                .frame(width: 18, height: 18)
                        }
                        .accessibilityLabel("Open this thread in T3 Code")
                        .help("Open this thread in T3 Code")
                    }
                    Button {
                        CulpritClipboardReport(culprit, machine: machine).copy()
                    } label: {
                        Image(systemName: "doc.on.clipboard")
                            .frame(width: 18, height: 18)
                    }
                    .accessibilityLabel("Copy report for \(load.name)")
                    .help("Copy culprit report")
                }
                .font(.caption2)
                .buttonStyle(.borderless)
                .fixedSize()
                meter(CulpritFormat.cores(load.cores), scale.coresFraction(load.cores), .cpu)
                meter(CulpritFormat.bytes(load.memBytes), scale.memFraction(load.memBytes), .memory)
                meter(CulpritFormat.bytes(load.writtenBytes), scale.writtenFraction(load.writtenBytes), .disk)
            }
            .contentShape(Rectangle())
            .onTapGesture {
                if isOpen { expanded.remove(load.key) } else { expanded.insert(load.key) }
            }
            if showsIncidents { CulpritIncidentsView(workload: load.key) }
            if isOpen { processes(culprit) }
        }
        .padding(.vertical, 3)
    }

    /// State, where it runs, and its heaviest process.
    private func subtitle(_ culprit: Culprit) -> String {
        let load = culprit.load
        var parts: [String] = []
        if let state = load.driverState, state != "unknown" { parts.append(state) }
        let top = culprit.processes.first
        if let project = load.project, !project.isEmpty {
            parts.append(CulpritFormat.place(project, home: home))
        } else if let cwd = top?.cwd, !cwd.isEmpty, cwd != "/" {
            parts.append(CulpritFormat.place(cwd, home: home))
        }
        if let top { parts.append("mostly \(top.name)") }
        if load.kind != "container" {
            parts.append("\(load.liveProcesses) process\(load.liveProcesses == 1 ? "" : "es")")
        }
        return parts.joined(separator: " · ")
    }

    private func meter(_ text: String, _ share: Double, _ resource: Resource) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            Text(text).font(.caption.monospacedDigit()).lineLimit(1)
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.primary.opacity(0.08))
                    Capsule().fill(resource.color)
                        .frame(width: share > 0 ? max(2, geo.size.width * CGFloat(min(1, share))) : 0)
                }
            }
            .frame(height: 3)
        }
        .frame(width: Self.column)
    }

    private func processes(_ culprit: Culprit) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if culprit.processes.isEmpty {
                Text("No process of this workload used anything in the window.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(culprit.processes, id: \.pid) { process in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: "\(process.name)  pid \(process.pid)\(process.live ? "" : " (ended)")")
                            .font(.caption.monospaced())
                            .lineLimit(1)
                        Text(CulpritFormat.place(process.cwd, home: home))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.head)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Group {
                        Text(CulpritFormat.cores(process.cores))
                        Text(CulpritFormat.bytes(process.memBytes))
                        Text(CulpritFormat.bytes(process.writtenBytes))
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: Self.column, alignment: .trailing)
                }
            }
        }
        .padding(.leading, 13)
        .padding(.vertical, 4)
        .padding(.trailing, 0)
        .background(RoundedRectangle(cornerRadius: 6).fill(Color.primary.opacity(0.04)))
    }
}

/// Peak values across the displayed workloads so each column's heaviest bar fills 100%.
struct ColumnScale: Equatable {
    var cores: Double
    var memBytes: Double
    var writtenBytes: Double

    static let minDisplayedBytes = 1024.0

    init(workloads: [Culprit]) {
        cores = workloads.map(\.load.cores).max() ?? 0
        memBytes = workloads.map(\.load.memBytes).max() ?? 0
        writtenBytes = workloads.map(\.load.writtenBytes).max() ?? 0
    }

    func coresFraction(_ value: Double) -> Double {
        guard value > 0, cores > 0 else { return 0 }
        return min(1, value / cores)
    }

    func memFraction(_ value: Double) -> Double {
        guard value >= Self.minDisplayedBytes, memBytes >= Self.minDisplayedBytes else { return 0 }
        return min(1, value / memBytes)
    }

    func writtenFraction(_ value: Double) -> Double {
        guard value >= Self.minDisplayedBytes, writtenBytes >= Self.minDisplayedBytes else { return 0 }
        return min(1, value / writtenBytes)
    }
}

/// Flows subviews left-to-right and wraps onto additional lines when a row runs out of width.
/// Items on the same row are centered vertically so controls and chips line up cleanly.
private struct WrapLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    private struct Row {
        var items: [(subview: LayoutSubview, size: CGSize)] = []
        var width: CGFloat = 0
        var height: CGFloat = 0
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let rows = layoutRows(subviews: subviews, maxWidth: proposal.width ?? .infinity)
        let width = rows.map(\.width).max() ?? 0
        let height = rows.reduce(CGFloat(0)) { $0 + $1.height }
            + CGFloat(max(0, rows.count - 1)) * verticalSpacing
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let rows = layoutRows(subviews: subviews, maxWidth: bounds.width)
        var y = bounds.minY
        for row in rows {
            var x = bounds.minX
            for item in row.items {
                let itemY = y + (row.height - item.size.height) / 2
                item.subview.place(at: CGPoint(x: x, y: itemY), proposal: ProposedViewSize(item.size))
                x += item.size.width + horizontalSpacing
            }
            y += row.height + verticalSpacing
        }
    }

    private func layoutRows(subviews: Subviews, maxWidth: CGFloat) -> [Row] {
        var rows: [Row] = []
        var current = Row()
        for subview in subviews {
            let size = measured(subview, maxWidth: maxWidth)
            let needed = current.items.isEmpty ? size.width : current.width + horizontalSpacing + size.width
            if !current.items.isEmpty, needed > maxWidth {
                rows.append(current)
                current = Row()
            }
            if !current.items.isEmpty { current.width += horizontalSpacing }
            current.items.append((subview, size))
            current.width += size.width
            current.height = max(current.height, size.height)
        }
        if !current.items.isEmpty { rows.append(current) }
        return rows
    }

    private func measured(_ subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard ideal.width > maxWidth else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }
}
