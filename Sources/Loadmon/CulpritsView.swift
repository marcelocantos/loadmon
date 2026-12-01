// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
import SwiftUI

/// The windows the culprit list can cover. All are within the daemon's in-memory hour.
enum CulpritWindow {
    static let choices: [(label: String, seconds: Double)] = [
        ("1 min", 60), ("5 min", 300), ("15 min", 900), ("1 hour", 3600),
    ]
    static let initial = 300.0
    static let rows = 12

    static func phrase(_ seconds: Double) -> String {
        choices.first { $0.seconds == seconds }.map { "the last \($0.label)" } ?? "the last \(Int(seconds)) s"
    }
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
    /// Opens a T3 thread in T3 Code.
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    @State private var expanded: Set<String>

    init(report: CulpritReport?, window: Binding<Double>, home: String, expanded: Set<String> = [],
         open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) }) {
        self.report = report
        _window = window
        self.home = home
        self.open = open
        _expanded = State(initialValue: expanded)
    }

    private static let column: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Picker("Window", selection: $window) {
                    ForEach(CulpritWindow.choices, id: \.seconds) { choice in
                        Text(choice.label).tag(choice.seconds)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .fixedSize()
                Spacer()
                if let report {
                    Text("\(report.workloads.count) of \(report.workloadsTotal) workloads")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if let report {
                if report.findings.isEmpty {
                    Text("Nothing is straining the machine. The heaviest workloads over \(CulpritWindow.phrase(window)):")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    WrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                        ForEach(report.findings) { finding in
                            findingChip(finding, machine: report.machine)
                        }
                    }
                }
                columnHeads
                ForEach(report.workloads) { culprit in
                    row(culprit, machine: report.machine)
                }
                if report.machine.unobservedCores >= Culprits.minCores {
                    Text("\(CulpritFormat.cores(report.machine.unobservedCores)) cores went to the kernel and to processes loadmon cannot read.")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            } else {
                Text("Measuring workloads…").font(.caption).foregroundStyle(.secondary)
            }
        }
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

    private func row(_ culprit: Culprit, machine: MachineLoad) -> some View {
        let load = culprit.load
        let isOpen = expanded.contains(load.key)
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
                        if load.incidentsOpen > 0 {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption2)
                                .foregroundStyle(.orange)
                                .help("\(load.incidentsOpen) open incident\(load.incidentsOpen == 1 ? "" : "s")")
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
                if let url = T3Link.app(fromWeb: load.link) {
                    Button {
                        open(url)
                    } label: {
                        Image(systemName: "arrow.up.forward.app")
                    }
                    .buttonStyle(.borderless)
                    .help("Open this thread in T3 Code")
                }
                meter(CulpritFormat.cores(load.cores), culprit.cpuShare, .cpu)
                meter(CulpritFormat.bytes(load.memBytes), culprit.memShare, .memory)
                meter(CulpritFormat.bytes(load.writtenBytes), culprit.diskShare, .disk)
            }
            if isOpen { processes(culprit) }
        }
        .padding(.vertical, 3)
        .contentShape(Rectangle())
        .onTapGesture {
            if isOpen { expanded.remove(load.key) } else { expanded.insert(load.key) }
        }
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
        parts.append("\(load.liveProcesses) process\(load.liveProcesses == 1 ? "" : "es")")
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

/// Flows subviews left-to-right and wraps onto additional lines when a row runs out of width.
private struct WrapLayout: Layout {
    var horizontalSpacing: CGFloat = 6
    var verticalSpacing: CGFloat = 6

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var x: CGFloat = 0
        var y: CGFloat = 0
        var rowHeight: CGFloat = 0
        var usedWidth: CGFloat = 0

        for subview in subviews {
            let size = measured(subview, maxWidth: maxWidth)
            if x > 0, x + horizontalSpacing + size.width > maxWidth {
                x = 0
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if x > 0 { x += horizontalSpacing }
            x += size.width
            usedWidth = max(usedWidth, x)
            rowHeight = max(rowHeight, size.height)
        }
        return CGSize(width: usedWidth, height: y + rowHeight)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        let maxWidth = bounds.width
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0

        for subview in subviews {
            let size = measured(subview, maxWidth: maxWidth)
            if x > bounds.minX, x + horizontalSpacing + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + verticalSpacing
                rowHeight = 0
            }
            if x > bounds.minX { x += horizontalSpacing }
            subview.place(at: CGPoint(x: x, y: y), proposal: ProposedViewSize(size))
            x += size.width
            rowHeight = max(rowHeight, size.height)
        }
    }

    private func measured(_ subview: LayoutSubview, maxWidth: CGFloat) -> CGSize {
        let ideal = subview.sizeThatFits(.unspecified)
        guard ideal.width > maxWidth else { return ideal }
        return subview.sizeThatFits(ProposedViewSize(width: maxWidth, height: nil))
    }
}
