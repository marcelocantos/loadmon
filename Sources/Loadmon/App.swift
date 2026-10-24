// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
import ServiceManagement
import SwiftUI

private let version = "0.1.0"

private enum Palette {
    static let channels: [(name: String, r: CGFloat, g: CGFloat, b: CGFloat)] = [
        ("CPU", 0.30, 0.55, 1.0),
        ("GPU", 0.69, 0.42, 1.0),
        ("Net", 0.24, 0.72, 0.60),
        ("Disk", 0.88, 0.64, 0.23),
    ]

    static var nsColors: [NSColor] {
        channels.map { NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1) }
    }

    static var colors: [Color] {
        channels.map { Color(red: Double($0.r), green: Double($0.g), blue: Double($0.b)) }
    }
}

@main
enum Main {
    static func main() {
        if CommandLine.arguments.contains("--version") {
            print(version)
            exit(0)
        }
        if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("--help-agent") {
            print(
                """
                Loadmon \(version)
                Menu-bar load monitor. Launch the app with no arguments.

                --help-agent:
                The status item is four meters: CPU, GPU, network, disk. Click opens an
                NSPopover. History is a SQLite file under ~/Library/Application Support/Loadmon.
                A root helper (loadmond) is required for other users' processes and for
                directory attribution. Install it from the popover; do not sudo the GUI.
                """
            )
            exit(0)
        }
        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.delegate = AppDelegate.shared
        app.run()
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    static let shared = AppDelegate()

    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    private let model = DashboardModel()
    private var timer: Timer?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            try model.open()
        } catch {
            fputs("loadmon: \(error)\n", stderr)
        }
        let item = NSStatusBar.system.statusItem(withLength: 28)
        item.button?.target = self
        item.button?.action = #selector(click)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: 560, height: 660)
        popover.contentViewController = NSHostingController(rootView: Dashboard(model: model))
        popover.delegate = self
        self.popover = popover

        model.onChange = { [weak self] in self?.redraw() }
        redraw()
        // One second, not the sample period. refresh() publishes numbers every
        // five seconds; this tick only keeps the detail flag and the helper check warm.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.model.refresh()
        }
        model.refresh()
        try? SMAppService.mainApp.register()
    }

    func popoverDidClose(_ notification: Notification) {
        model.setDetail(false)
    }

    @objc private func click() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            let menu = NSMenu()
            menu.addItem(withTitle: "Quit Loadmon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
            return
        }
        togglePopover()
    }

    private func togglePopover() {
        guard let button = statusItem?.button, let popover else { return }
        if popover.isShown {
            popover.performClose(nil)
            return
        }
        NSApp.activate()
        model.setDetail(true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        model.refreshHistory()
    }

    private func redraw() {
        let values = model.values
        statusItem?.button?.image = MeterImage.make(values: values)
        let text = zip(Palette.channels, values)
            .map { "\($0.0.name) \(RateFormat.percent($0.1))" }
            .joined(separator: ", ")
        statusItem?.button?.toolTip = text
        statusItem?.button?.setAccessibilityLabel("Loadmon")
        statusItem?.button?.setAccessibilityValue(text)
    }
}

enum MeterImage {
    static func make(values: [Double]) -> NSImage {
        let width: CGFloat = 22
        let height: CGFloat = 16
        let scale: CGFloat = 2
        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: Int(width * scale),
            pixelsHigh: Int(height * scale),
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            return NSImage(size: NSSize(width: width, height: height))
        }
        rep.size = NSSize(width: width, height: height)
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: width * scale, height: height * scale).fill()
        let transform = NSAffineTransform()
        transform.scale(by: scale)
        transform.concat()
        let barWidth: CGFloat = 3
        let gap: CGFloat = 2
        let maxH: CGFloat = 14
        let colors = Palette.nsColors
        for index in 0..<min(4, values.count) {
            let x = 1 + CGFloat(index) * (barWidth + gap)
            let track = NSBezierPath(roundedRect: NSRect(x: x, y: 1, width: barWidth, height: maxH), xRadius: 1, yRadius: 1)
            NSColor.white.withAlphaComponent(0.28).setFill()
            track.fill()
            let fraction = CGFloat(min(100, max(0, values[index])) / 100)
            let barH = fraction > 0 ? max(1, maxH * fraction) : 0
            if barH > 0 {
                let fill = NSBezierPath(roundedRect: NSRect(x: x, y: 1, width: barWidth, height: barH), xRadius: 1, yRadius: 1)
                colors[index].setFill()
                fill.fill()
            }
        }
        NSGraphicsContext.restoreGraphicsState()
        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }
}

final class DashboardModel: ObservableObject {
    @Published var values: [Double] = [0, 0, 0, 0]
    @Published var reading: LatestReading?
    @Published var bins: [SeriesBin] = []
    @Published var status = "Measuring…"
    @Published var installError: String?
    @Published var installing = false
    /// The installed LaunchDaemon, not the latest sample's root bit. That bit flips
    /// while the menu-bar app and loadmond both write, which flickered the banner.
    @Published var rootHelperRunning = false
    /// Set when a process row is selected. The top graph then shows that process.
    @Published var focus: ProcessFocus?
    @Published var sparklines: [Data: [SeriesBin]] = [:]

    var onChange: (() -> Void)?
    private var store: Store?
    private var collector: Collector?
    private let writerLock = WriterLock()
    private var binning = false
    private var historyTick = 0
    private var detail = false

    func open() throws {
        guard let home = LoadmonPaths.homeDirectory() else {
            throw StoreError.open("no home directory")
        }
        store = try Store(path: LoadmonPaths.databasePath(home: home))
    }

    func refresh() {
        guard let store else { return }
        let now = Date().timeIntervalSince1970
        let helper = RootHelper.isRunning()
        rootHelperRunning = helper
        // The supervised API and the root helper each hold the writer lock while
        // they collect. This app writes only when neither of them is doing it.
        let yieldToRoot = helper || store.rootWriterIsLive(at: now)
        if yieldToRoot {
            if collector != nil {
                collector?.stop()
                collector = nil
            }
            writerLock.release()
        } else if collector == nil {
            let lockPath = LoadmonPaths.writerLock(database: store.path)
            if writerLock.tryAcquire(path: lockPath) {
                let collector = Collector(store: store)
                collector.start()
                self.collector = collector
            }
        }
        // The timer stays at 1s so the detail flag and the helper check do not
        // go stale. The numbers and the graph publish once per sample interval.
        historyTick += 1
        if historyTick % max(1, Int(TimeScale.interval.rounded())) == 1 || reading == nil {
            if var latest = store.latest() {
                if let mean = store.average(from: latest.tick.ts - TimeScale.interval, to: latest.tick.ts) {
                    latest.tick.cpu = mean.cpu
                    latest.tick.gpu = mean.gpu
                    latest.tick.net = mean.net
                    latest.tick.disk = mean.disk
                }
                reading = latest
                values = [latest.tick.cpu, latest.tick.gpu, latest.tick.net, latest.tick.disk]
                status = ""
                if let focus, let row = latest.tick.processes.first(where: { $0.id == focus.id }) {
                    self.focus?.name = row.name
                    self.focus?.pid = row.pid
                    self.focus?.cpu = row.ownCPU
                    self.focus?.gpu = row.ownGPU
                    self.focus?.net = row.ownNet
                }
            }
            refreshHistory()
        }
        if detail {
            collector?.setDetail(true)
            touchDetailFlag()
        }
        onChange?()
    }

    func selectProcess(_ row: ProcessDemand) {
        guard row.id.count == 16 else { return }
        focus = ProcessFocus(
            id: row.id,
            name: row.name,
            pid: row.pid,
            cpu: row.ownCPU,
            gpu: row.ownGPU,
            net: row.ownNet
        )
        refreshHistory()
    }

    func showSystem() {
        focus = nil
        refreshHistory()
    }

    func refreshHistory() {
        guard let store, !binning else { return }
        binning = true
        let now = Date().timeIntervalSince1970
        let focusID = focus?.id
        let sparkIDs = (reading?.tick.processes ?? []).map(\.id).filter { $0.count == 16 }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let bins: [SeriesBin]
            if let focusID {
                bins = store.seriesBins(id: focusID, now: now, columns: TimeScale.columns)
            } else {
                bins = store.bins(now: now, columns: TimeScale.columns)
            }
            var sparks: [Data: [SeriesBin]] = [:]
            for id in sparkIDs {
                sparks[id] = store.seriesBins(id: id, now: now, columns: 48)
            }
            DispatchQueue.main.async {
                self?.bins = bins
                self?.sparklines = sparks
                self?.binning = false
            }
        }
    }

    func setDetail(_ enabled: Bool) {
        detail = enabled
        collector?.setDetail(enabled)
        touchDetailFlag()
    }

    private func touchDetailFlag() {
        guard let path = detailFlagPath() else { return }
        if detail {
            FileManager.default.createFile(atPath: path, contents: Data("1".utf8))
        } else {
            try? FileManager.default.removeItem(atPath: path)
        }
    }

    func installRoot() {
        installing = true
        installError = nil
        DispatchQueue.global(qos: .userInitiated).async {
            let error = RootInstaller.install()
            DispatchQueue.main.async {
                self.installing = false
                self.installError = error
            }
        }
    }

    var home: String { NSHomeDirectory() }

    private func detailFlagPath() -> String? {
        guard let home = LoadmonPaths.homeDirectory() else { return nil }
        return LoadmonPaths.detailFlag(home: home)
    }
}

enum RootInstaller {
    /// Returns an error string, or nil on success.
    static func install() -> String? {
        let helper = Bundle.main.executableURL?
            .deletingLastPathComponent()
            .appendingPathComponent("loadmond")
            .path ?? ""
        guard FileManager.default.isExecutableFile(atPath: helper) else {
            return "loadmond is not next to the app."
        }
        let plist = NSTemporaryDirectory() + "com.marcelocantos.loadmond.plist"
        let body = """
        <?xml version="1.0" encoding="UTF-8"?>
        <!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
        <plist version="1.0"><dict>
        <key>Label</key><string>com.marcelocantos.loadmond</string>
        <key>ProgramArguments</key><array>
        <string>\(LoadmonPaths.helperBinary)</string>
        </array>
        <key>RunAtLoad</key><true/>
        <key>KeepAlive</key><true/>
        </dict></plist>
        """
        do {
            try body.write(toFile: plist, atomically: true, encoding: .utf8)
        } catch {
            return error.localizedDescription
        }
        let shell = """
        set -e
        mkdir -p \(quote(LoadmonPaths.systemSupport))
        cp \(quote(helper)) \(quote(LoadmonPaths.helperBinary))
        chmod 755 \(quote(LoadmonPaths.helperBinary))
        cp \(quote(plist)) \(quote(LoadmonPaths.launchDaemon))
        chmod 644 \(quote(LoadmonPaths.launchDaemon))
        launchctl bootout system/com.marcelocantos.loadmond || true
        launchctl bootstrap system \(quote(LoadmonPaths.launchDaemon))
        """
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        process.arguments = [
            "-e", "on run argv\ndo shell script (item 1 of argv) with administrator privileges\nend run",
            "--", shell,
        ]
        let pipe = Pipe()
        process.standardError = pipe
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return error.localizedDescription
        }
        process.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        if process.terminationStatus != 0 {
            let trimmed = output.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? "Administrator install failed." : trimmed
        }
        return nil
    }

    private static func quote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

struct Dashboard: View {
    @ObservedObject var model: DashboardModel

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            graph
            if !model.rootHelperRunning {
                rootBanner
            }
            ScrollView {
                VStack(alignment: .leading, spacing: 8) {
                    processSection
                    directorySection
                }
            }
            footer
        }
        .padding(16)
        .frame(width: 560, height: 660, alignment: .topLeading)
    }

    private var header: some View {
        HStack(alignment: .firstTextBaseline) {
            Text("Loadmon").font(.headline)
            Spacer()
            if let tick = model.reading?.tick {
                Text(tick.interfaceName.isEmpty ? "" : "\(tick.interfaceName) \(Int(tick.linkMbps)) Mbps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(model.status).font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var graph: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let focus = model.focus {
                HStack(spacing: 8) {
                    Text("Process")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Capsule().fill(Color.accentColor.opacity(0.22)))
                    Text(focus.name).lineLimit(1)
                    Text("pid \(focus.pid)").font(.caption).foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Button("System") { model.showSystem() }
                        .buttonStyle(.borderless)
                        .font(.caption)
                }
                Text(ProcessKey(bytes: focus.id).text)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Text("This graph is \(focus.name), not the whole machine.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            HStack(spacing: 14) {
                let channels = model.focus == nil ? Array(Palette.channels.enumerated()) : Array(Palette.channels.prefix(3).enumerated())
                ForEach(channels, id: \.offset) { index, channel in
                    HStack(spacing: 4) {
                        Circle().fill(Palette.colors[index]).frame(width: 8, height: 8)
                        Text(channel.name).font(.caption)
                        Text(legendPercent(index))
                            .font(.caption.monospacedDigit())
                    }
                }
            }
            HistoryGraph(bins: model.bins, showsDisk: model.focus == nil, focused: model.focus != nil)
                .frame(height: 200)
            timeAxis
            if model.focus == nil, let tick = model.reading?.tick {
                Text("Net \(RateFormat.bytesPerSecond(tick.netBytesPerSec)) of the link · Disk \(RateFormat.bytesPerSecond(tick.diskBytesPerSec)) on \(tick.diskDevice)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } else if model.focus != nil {
                Text("CPU, GPU, and network for this process. Disk stays on the system graph.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func legendPercent(_ index: Int) -> String {
        if let focus = model.focus {
            let value: Double
            switch index {
            case 0: value = focus.cpu
            case 1: value = focus.gpu
            default: value = focus.net
            }
            return RateFormat.percent(value)
        }
        return model.reading.map { RateFormat.percent(value($0.tick, index)) } ?? "—"
    }

    /// Captions share the plot inset of `HistoryGraph` so they sit on the grid lines.
    private var timeAxis: some View {
        GeometryReader { geo in
            let plotLeft: CGFloat = 28
            let plotWidth = max(0, geo.size.width - 32)
            ZStack(alignment: .topLeading) {
                ForEach(TimeScale.ticks, id: \.age) { tick in
                    if let label = tick.label {
                        Text(label)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .fixedSize()
                            .frame(width: 0, height: 14, alignment: timeLabelAlignment(tick.fraction))
                            .offset(x: plotLeft + plotWidth * CGFloat(tick.fraction))
                    }
                }
            }
        }
        .frame(height: 14)
    }

    private func timeLabelAlignment(_ fraction: Double) -> Alignment {
        if fraction < 0.02 { return .leading }
        if fraction > 0.98 { return .trailing }
        return .center
    }

    private var rootBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Other users' processes and directory I/O need the root collector.")
                .font(.caption)
            HStack {
                Button(model.installing ? "Waiting for approval…" : "Enable full monitoring") {
                    model.installRoot()
                }
                .disabled(model.installing)
                if let error = model.installError {
                    Text(error).font(.caption2).foregroundStyle(.red).lineLimit(2)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.primary.opacity(0.05))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }

    private var processSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Processes").font(.subheadline.weight(.semibold))
            Text("A row is that process plus the ones it started. The largest children stay listed until they cover 60% of the level. Select a row to graph that process alone.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if let rows = model.reading?.tick.processes, !rows.isEmpty {
                ForEach(rows, id: \.rowID) { row in
                    Button {
                        model.selectProcess(row)
                    } label: {
                        HStack(spacing: 8) {
                            Color.clear.frame(width: CGFloat(min(row.depth, 8)) * 12)
                            VStack(alignment: .leading, spacing: 0) {
                                Text(row.name).lineLimit(1)
                                HStack(spacing: 4) {
                                    Text("pid \(row.pid)").font(.caption2).foregroundStyle(.secondary)
                                    if includesChildren(row) {
                                        Text("includes children").font(.caption2).foregroundStyle(.secondary)
                                    }
                                }
                            }
                            Sparkline(bins: model.sparklines[row.id] ?? [])
                                .frame(width: 72, height: 16)
                            Spacer(minLength: 4)
                            HStack(spacing: 2) {
                                MiniBar(value: row.cpu, color: Palette.colors[0])
                                MiniBar(value: row.gpu, color: Palette.colors[1])
                                MiniBar(value: row.net, color: Palette.colors[2])
                            }
                            Text(String(format: "%.0f", row.score))
                                .font(.body.monospacedDigit())
                                .frame(width: 32, alignment: .trailing)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.vertical, 2)
                    .padding(.horizontal, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(model.focus?.id == row.id ? Color.accentColor.opacity(0.16) : Color.clear)
                    )
                }
            } else {
                Text("No measurable process load yet.").font(.caption).foregroundStyle(.secondary)
            }
        }
    }

    private var directorySection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Directories").font(.subheadline.weight(.semibold))
                .padding(.top, 8)
            Text("Main volume, last 30 seconds. A folder stays collapsed while its I/O is spread out, and opens while one child holds at least a quarter of it.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if !model.rootHelperRunning {
                Text("Directory attribution starts once the root collector is running.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else if let rows = model.reading?.tick.directories, !rows.isEmpty {
                ForEach(rows, id: \.path) { row in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 0) {
                            Text(directoryTitle(row))
                                .lineLimit(1)
                                .truncationMode(.middle)
                            if let file = row.hottestFile {
                                Text(file).font(.caption2).foregroundStyle(.secondary).lineLimit(1)
                            }
                        }
                        Spacer(minLength: 8)
                        Text(RateFormat.bytesPerSecond(row.bytesPerSec))
                            .font(.body.monospacedDigit())
                    }
                }
            } else {
                Text("No attributed disk I/O in the last 30 seconds.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var footer: some View {
        HStack {
            Text("Loadmon \(version)").font(.caption2).foregroundStyle(.secondary)
            Spacer()
            Button("Quit") { NSApp.terminate(nil) }
                .buttonStyle(.borderless)
                .font(.caption)
        }
    }

    private func value(_ tick: Tick, _ index: Int) -> Double {
        switch index {
        case 0: return tick.cpu
        case 1: return tick.gpu
        case 2: return tick.net
        default: return tick.disk
        }
    }

    private func includesChildren(_ row: ProcessDemand) -> Bool {
        let own = DemandScore.process(cpu: row.ownCPU, gpu: row.ownGPU, net: row.ownNet)
        return row.score > own + 0.5
    }

    private func directoryTitle(_ row: DirectoryDemand) -> String {
        let path = RateFormat.displayPath(row.path, home: model.home)
        if row.scattered { return "other in \(path)" }
        return path
    }
}

struct MiniBar: View {
    var value: Double
    var color: Color

    var body: some View {
        ZStack(alignment: .bottom) {
            RoundedRectangle(cornerRadius: 1)
                .fill(Color.primary.opacity(0.12))
            RoundedRectangle(cornerRadius: 1)
                .fill(color)
                .frame(height: max(0, 14 * value / 100))
        }
        .frame(width: 4, height: 14)
    }
}

struct ProcessFocus: Equatable {
    var id: Data
    var name: String
    var pid: Int32
    var cpu: Double
    var gpu: Double
    var net: Double
}

struct Sparkline: View {
    var bins: [SeriesBin]

    var body: some View {
        Canvas { context, size in
            var baseline = Path()
            baseline.move(to: CGPoint(x: 0, y: size.height - 1))
            baseline.addLine(to: CGPoint(x: size.width, y: size.height - 1))
            context.stroke(baseline, with: .color(.primary.opacity(0.15)), lineWidth: 1)
            let series: [(KeyPath<SeriesBin, Double>, Color)] = [
                (\.net, Palette.colors[2]),
                (\.gpu, Palette.colors[1]),
                (\.cpu, Palette.colors[0]),
            ]
            for (key, color) in series {
                var path = Path()
                var drawing = false
                for index in bins.indices {
                    let bin = bins[index]
                    let x = size.width * (CGFloat(index) + 0.5) / CGFloat(max(bins.count, 1))
                    if bin.isEmpty {
                        drawing = false
                        continue
                    }
                    let y = size.height - size.height * CGFloat(min(100, max(0, bin[keyPath: key]))) / 100
                    if drawing {
                        path.addLine(to: CGPoint(x: x, y: y))
                    } else {
                        path.move(to: CGPoint(x: x, y: y))
                        drawing = true
                    }
                }
                context.stroke(path, with: .color(color), lineWidth: 1)
            }
        }
    }
}

struct HistoryGraph: View {
    var bins: [SeriesBin]
    var showsDisk = true
    var focused = false

    var body: some View {
        Canvas { context, size in
            // Vertical inset keeps the 0 and 100 captions inside the rounded clip.
            let plot = CGRect(x: 28, y: 12, width: size.width - 32, height: size.height - 24)
            for mark in [0.0, 0.25, 0.5, 0.75, 1.0] {
                let y = plot.maxY - plot.height * mark
                var line = Path()
                line.move(to: CGPoint(x: plot.minX, y: y))
                line.addLine(to: CGPoint(x: plot.maxX, y: y))
                context.stroke(line, with: .color(.primary.opacity(0.12)), lineWidth: 1)
                let label = Text("\(Int(mark * 100))").font(.system(size: 9)).foregroundStyle(.secondary)
                context.draw(label, at: CGPoint(x: 3, y: y), anchor: .leading)
            }
            for tick in TimeScale.ticks {
                let x = plot.minX + plot.width * CGFloat(tick.fraction)
                var line = Path()
                line.move(to: CGPoint(x: x, y: plot.minY))
                line.addLine(to: CGPoint(x: x, y: plot.maxY))
                context.stroke(line, with: .color(.primary.opacity(0.16)), lineWidth: 1)
            }
            guard !bins.isEmpty else { return }
            var series: [(KeyPath<SeriesBin, Double>, Color)] = [
                (\.net, Palette.colors[2]),
                (\.gpu, Palette.colors[1]),
                (\.cpu, Palette.colors[0]),
            ]
            if showsDisk {
                series.insert((\.disk, Palette.colors[3]), at: 0)
            }
            for (key, color) in series {
                var path = Path()
                var drawing = false
                for index in bins.indices {
                    let bin = bins[index]
                    let x = plot.minX + plot.width * (CGFloat(index) + 0.5) / CGFloat(bins.count)
                    if bin.isEmpty {
                        drawing = false
                        continue
                    }
                    let value = min(100, max(0, bin[keyPath: key]))
                    let y = plot.maxY - plot.height * value / 100
                    if drawing {
                        path.addLine(to: CGPoint(x: x, y: y))
                    } else {
                        path.move(to: CGPoint(x: x, y: y))
                        drawing = true
                    }
                }
                context.stroke(path, with: .color(color), lineWidth: 1.5)
            }
            if bins.allSatisfy(\.isEmpty) {
                let note = Text(focused ? "No history for this process yet" : "Collecting history")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                context.draw(note, at: CGPoint(x: plot.midX, y: plot.midY), anchor: .center)
            }
        }
        .background(focused ? Color.accentColor.opacity(0.08) : Color.primary.opacity(0.03))
        .clipShape(RoundedRectangle(cornerRadius: 8))
    }
}
