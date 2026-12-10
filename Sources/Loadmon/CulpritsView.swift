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

/// Where a graph hover lands in the culprit list. The rings keep an hour of five-second ticks;
/// past that the daemon answers from stored minute rows, as far back as the graph goes (🎯T65).
enum CulpritScrub {
    static let ringHorizon = 3600.0
    static let minute = 60.0
    static let horizon = TimeScale.distantAge

    /// Unix time of the sample under a hover: the 5-second tick inside the rings, the start of the
    /// minute beyond them, or nil when `age` is off the graph.
    static func instant(age: Double, now: Double) -> Double? {
        guard age.isFinite, age >= 0, age <= horizon else { return nil }
        if age <= ringHorizon { return ((now - age) / TimeScale.interval).rounded() * TimeScale.interval }
        return ((now - age) / minute).rounded(.down) * minute
    }
}

/// A click holds one sample. Without it, leaving the graph returns to the moving present.
enum CulpritPin {
    struct State: Equatable {
        var pinnedAt: Double?
        var scrubAt: Double?
        var unavailable = false
    }

    /// `age` nil means the pointer left the plot.
    static func hover(age: Double?, now: Double, state: State) -> State {
        if state.pinnedAt != nil { return state }
        var next = state
        guard let age else {
            next.scrubAt = nil
            next.unavailable = false
            return next
        }
        if let at = CulpritScrub.instant(age: age, now: now) {
            next.unavailable = false
            next.scrubAt = at
        } else {
            next.unavailable = true
            next.scrubAt = nil
        }
        return next
    }

    /// A click on a pinned graph releases it and follows the pointer. Otherwise it holds that sample.
    static func click(age: Double, now: Double, state: State) -> State {
        if state.pinnedAt != nil {
            var released = state
            released.pinnedAt = nil
            return hover(age: age, now: now, state: released)
        }
        guard let at = CulpritScrub.instant(age: age, now: now) else {
            return hover(age: age, now: now, state: state)
        }
        var next = state
        next.pinnedAt = at
        next.scrubAt = at
        next.unavailable = false
        return next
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

extension Finding {
    /// The chip's colour: the graph's orange for the internal drive and brown for external drives.
    var color: Color {
        guard resource == .disk, let diskGroup else { return resource.color }
        return Palette.colors[diskGroup == .external ? Palette.externalDiskIO : Palette.internalDiskIO]
    }
}

/// What is straining the machine, and the workloads behind it, heaviest first.
struct CulpritsView: View {
    var report: CulpritReport?
    @Binding var window: Double
    var home: String
    /// The list is the sample under the graph pointer, not the selected window.
    var instant = false
    /// Unix time of a click-held sample. Nil while the list follows the pointer or the present.
    var pinnedAt: Double?
    /// The sample under the pointer has no stored rows. The list cannot follow it.
    var unavailable = false
    /// True while the optional root probe (`loadmond`) is connected to the daemon.
    var rootProbe = false
    /// Opens a T3 thread in T3 Code.
    var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
    var inspectIncidents: @MainActor (WorkloadLoad) -> Void = { _ in }
    @State private var expanded: Set<String>

    init(report: CulpritReport?, window: Binding<Double>, home: String, instant: Bool = false,
         pinnedAt: Double? = nil, unavailable: Bool = false, rootProbe: Bool = false,
         expanded: Set<String> = [], open: @escaping (URL) -> Void = { NSWorkspace.shared.open($0) },
         inspectIncidents: @escaping @MainActor (WorkloadLoad) -> Void = { _ in }) {
        self.report = report
        _window = window
        self.home = home
        self.instant = instant
        self.pinnedAt = pinnedAt
        self.unavailable = unavailable
        self.rootProbe = rootProbe
        self.open = open
        self.inspectIncidents = inspectIncidents
        _expanded = State(initialValue: expanded)
    }

    private static let column: CGFloat = 64

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            WrapLayout(horizontalSpacing: 6, verticalSpacing: 6) {
                if unavailable {
                    Text("No stored rows for this moment.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                } else if let pinnedAt {
                    Text("Pinned · \(HoverCaption.age(Date().timeIntervalSince1970 - pinnedAt))")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                } else if instant {
                    Text(report?.resolution == CulpritReport.minuteResolution ? "This minute" : "This sample")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.leading, 4)
                } else {
                    windowPicker
                }
                if !unavailable, let report {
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
            if !unavailable {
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
            Text(finding.label)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
                .background(Capsule().fill(finding.color))
            Text(CulpritFormat.alert(finding.resource, machine: machine, diskGroup: finding.diskGroup))
                .font(.caption.weight(.medium))
                .lineLimit(1)
        }
        .frame(minHeight: 16)
        .padding(.leading, 4)
        .padding(.trailing, 8)
        .padding(.vertical, 3)
        .background(RoundedRectangle(cornerRadius: 6).fill(finding.color.opacity(0.12)))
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
        let mark = load.rowMark
        let isOpen = expanded.contains(load.key)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(alignment: .top, spacing: 6) {
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Image(systemName: isOpen ? "chevron.down" : "chevron.right")
                            .font(.system(size: 8, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 8)
                        if let path = mark.iconFile, let image = NSImage(contentsOfFile: path) {
                            Image(nsImage: image)
                                .resizable()
                                .frame(width: 12, height: 12)
                                .accessibilityHidden(true)
                        }
                        Text(mark.label)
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
                            Button {
                                inspectIncidents(load)
                            } label: {
                                Image(systemName: "exclamationmark.triangle.fill")
                                    .font(.caption2)
                                    .foregroundStyle(.orange)
                                    .frame(width: 18, height: 18)
                            }
                            .buttonStyle(.borderless)
                            .accessibilityLabel("Inspect incidents for \(load.name)")
                            .help("Open incident window")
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
            if isOpen { processes(culprit) }
        }
        .padding(.vertical, 3)
    }

    /// State, where it runs, and its heaviest process.
    private func subtitle(_ culprit: Culprit) -> String {
        let load = culprit.load
        var parts: [String] = []
        if let owner = load.simulatorOwner, !owner.isEmpty { parts.append("leased to \(owner)") }
        if let state = load.driverState, state != "unknown" { parts.append(state) }
        let top = culprit.processes.first
        if let project = load.project, !project.isEmpty {
            parts.append(CulpritFormat.place(project, home: home))
        } else if let cwd = top?.cwd, !cwd.isEmpty, cwd != "/" {
            parts.append(CulpritFormat.place(cwd, home: home))
        }
        if let top { parts.append("mostly \(top.name)") }
        if load.kind != "container" && load.kind != "guest" {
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
            if culprit.processes.isEmpty && (culprit.load.containers ?? []).isEmpty && (culprit.load.devices ?? []).isEmpty {
                Text("No process of this workload used anything in the window.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            ForEach(culprit.load.containers ?? [], id: \.id) { container in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: "container \(container.name)")
                            .font(.caption.monospaced())
                            .lineLimit(1)
                        Text("started by this workload (\(container.source))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Group {
                        Text(CulpritFormat.cores(container.cores))
                        Text(CulpritFormat.bytes(container.memBytes))
                        Text("")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: Self.column, alignment: .trailing)
                }
            }
            ForEach(culprit.load.devices ?? [], id: \.key) { device in
                HStack(spacing: 6) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(verbatim: "\(device.key.hasPrefix("emu:") ? "emulator" : "simulator") \(device.name)")
                            .font(.caption.monospaced())
                            .lineLimit(1)
                        Text("leased by this workload (\(device.source))")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    Group {
                        Text(CulpritFormat.cores(device.cores))
                        Text(CulpritFormat.bytes(device.memBytes))
                        Text("")
                    }
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .frame(width: Self.column, alignment: .trailing)
                }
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
