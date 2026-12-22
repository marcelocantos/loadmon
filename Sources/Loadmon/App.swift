// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
import ServiceManagement
import SwiftUI

private let version = "0.16.0"

enum Palette {
    /// Shared with the popover graph, the menu-bar meters, and the Jevons pad.
    /// Storage is `#408600` / `#8C7800`: similar weight on the graph plate.
    static let channels: [(name: String, r: CGFloat, g: CGFloat, b: CGFloat)] = [
        ("CPU", 0.30, 0.55, 1.0),
        ("GPU", 0.69, 0.42, 1.0),
        ("Net", 0.24, 0.72, 0.60),
        ("Int", 0.88, 0.64, 0.23),
        ("Mem", 0.93, 0.36, 0.45),
        ("Int", 64.0 / 255.0, 134.0 / 255.0, 0),
        ("Ext", 0.60, 0.30, 0.13),
        ("Ext", 140.0 / 255.0, 120.0 / 255.0, 0),
    ]
    /// Plain menu-bar meters, in the popover legend's order: CPU, GPU, memory, network.
    /// Disk I/O and storage follow as split bars. The pad widget uses the same order.
    static let meterChannels = [0, 1, memory, 2]
    /// Indexes into `channels` of memory and the two storage tones.
    static let memory = 4
    static let internalStorage = 5
    static let externalStorage = 7
    /// Indexes into `channels` of the two disk I/O lines: orange internal, brown external (🎯T32).
    static let internalDiskIO = 3
    static let externalDiskIO = 6

    static var nsColors: [NSColor] {
        channels.map { NSColor(srgbRed: $0.r, green: $0.g, blue: $0.b, alpha: 1) }
    }

    static var colors: [Color] {
        channels.map { Color(red: Double($0.r), green: Double($0.g), blue: Double($0.b)) }
    }

    static func resolvedAppearance(_ appearance: NSAppearance?) -> NSAppearance {
        appearance ?? NSAppearance.currentDrawing()
    }

    static func menuBarIsDark(_ appearance: NSAppearance?) -> Bool {
        resolvedAppearance(appearance).bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
    }

    /// The popover graph's fill: window background with the 3% primary wash
    /// `HistoryGraph` draws. Light `#F9F9F9`, dark `#242424`.
    static func graphBackground(for appearance: NSAppearance?) -> NSColor {
        let appearance = resolvedAppearance(appearance)
        var result = NSColor.white
        appearance.performAsCurrentDrawingAppearance {
            let base = NSColor.windowBackgroundColor.usingColorSpace(.sRGB)!
            let wash = NSColor.labelColor.usingColorSpace(.sRGB)!
            let alpha = wash.alphaComponent * 0.03
            result = NSColor(
                srgbRed: wash.redComponent * alpha + base.redComponent * (1 - alpha),
                green: wash.greenComponent * alpha + base.greenComponent * (1 - alpha),
                blue: wash.blueComponent * alpha + base.blueComponent * (1 - alpha),
                alpha: 1
            )
        }
        return result
    }

    static var graphBackground: Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            graphBackground(for: appearance)
        })
    }

    /// Empty meter tracks and the offline slash, readable on the graph plate.
    static func meterTrack(for appearance: NSAppearance?, absent: Bool = false, offline: Bool = false) -> NSColor {
        let ink: NSColor = menuBarIsDark(appearance) ? .white : .black
        let alpha: CGFloat = offline ? 0.18 : absent ? 0.10 : 0.28
        return ink.withAlphaComponent(alpha)
    }

    static func meterSlash(for appearance: NSAppearance?) -> NSColor {
        (menuBarIsDark(appearance) ? NSColor.white : NSColor.black).withAlphaComponent(0.8)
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
                The status item is six meters: CPU, GPU, memory in use, network, disk I/O and
                storage. The last two are wider and split: the internal disk on the left and the
                external disk on the right. The right half of disk I/O is the busy share of all
                external drives; the right half of storage is the fullest non-backup volume. Each
                right half is faded when the daemon reports no external reading (null). Click
                opens an NSPopover. Every figure comes from the loadmon daemon's API on
                http://127.0.0.1:18746 (LaunchAgent com.marcelocantos.loadmon). The app reads no
                files and samples nothing itself. When config.json lists `peers`, the popover
                header has a host picker: choosing another Mac shows that Mac's own API through
                the SSH forward the daemon keeps (GET /v1/peers). The meters stay this Mac's.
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
    private let incidentWindow = CulpritIncidentWindow()
    private let model = DashboardModel()
    private let systemProbe = SystemProbeController()
    private var timer: Timer?
    private let toolTip = StatusToolTip()
    private var pendingURLs: [URL] = []
    private var appearanceObservation: NSKeyValueObservation?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let item = NSStatusBar.system.statusItem(withLength: MeterImage.width + 6)
        item.button?.target = self
        item.button?.action = #selector(click)
        item.button?.sendAction(on: [.leftMouseUp, .rightMouseUp])
        statusItem = item
        appearanceObservation = item.button?.observe(\.effectiveAppearance, options: [.new]) { [weak self] _, _ in
            self?.redraw()
        }

        let popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.contentSize = NSSize(width: Panel.width, height: Panel.base)
        // The dashboard view exists only while the popover is open (🎯T5): a hidden hosting view
        // still re-evaluated the whole SwiftUI tree on every status update.
        popover.delegate = self
        self.popover = popover

        model.onChange = { [weak self] in self?.redraw() }
        redraw()
        // One second, not the sample period. refresh() asks the daemon every five
        // seconds; the faster tick only lets an opened popover fetch at once.
        timer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.model.refresh()
        }
        model.refresh()
        try? SMAppService.mainApp.register()
        let urls = pendingURLs
        pendingURLs.removeAll()
        application(NSApp, open: urls)
    }

    func popoverDidShow(_ notification: Notification) {
        // Start keyboard navigation at the window rather than selecting a control on open.
        if let window = popover?.contentViewController?.view.window {
            window.makeFirstResponder(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        model.setDetail(false)
        popover?.contentViewController = nil
    }

    @objc private func click() {
        guard let event = NSApp.currentEvent else { return }
        if event.type == .rightMouseUp || event.modifierFlags.contains(.control) {
            let menu = NSMenu()
            let probeItem = NSMenuItem(title: "System-Wide Monitoring…", action: #selector(configureSystemProbe), keyEquivalent: "")
            probeItem.target = self
            let probeState = systemProbe.state(daemonConnected: model.localRootProbe)
            probeItem.state = probeState.isEnabled ? .on : .off
            menu.addItem(probeItem)
            menu.addItem(.separator())
            menu.addItem(withTitle: "Quit Loadmon", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
            statusItem?.menu = menu
            statusItem?.button?.performClick(nil)
            statusItem?.menu = nil
            return
        }
        togglePopover()
    }

    @objc private func configureSystemProbe() {
        MainActor.assumeIsolated {
            systemProbe.presentDialog(daemonConnected: model.localRootProbe, popover: popover) { [weak self] in
                self?.syncSystemProbeState()
                self?.model.refreshNow()
            }
        }
    }

    private func syncSystemProbeState() {
        MainActor.assumeIsolated {
            model.systemProbeState = systemProbe.state(daemonConnected: model.localRootProbe)
        }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        guard popover != nil else {
            pendingURLs.append(contentsOf: urls)
            return
        }
        for url in urls where url.scheme == "loadmon" {
            let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            switch url.host {
            case "open":
                showPopover()
            case "close":
                if popover?.isShown == true {
                    popover?.performClose(nil)
                }
            case "focus":
                guard let value = query.first(where: { $0.name == "pid" })?.value,
                      let pid = Int32(value), pid > 0 else { continue }
                showPopover()
                model.focusProcess(pid: pid)
            case "window":
                guard let value = query.first(where: { $0.name == "seconds" })?.value,
                      let seconds = Double(value),
                      CulpritWindow.choices.contains(where: { $0.seconds == seconds }) else { continue }
                model.culpritWindow = seconds
            default:
                break
            }
        }
    }

    private func togglePopover() {
        if popover?.isShown == true {
            popover?.performClose(nil)
        } else {
            showPopover()
        }
    }

    private func showPopover() {
        guard let button = statusItem?.button, let popover, !popover.isShown else { return }
        NSApp.activate()
        model.setDetail(true)
        syncSystemProbeState()
        if popover.contentViewController == nil {
            popover.contentViewController = NSHostingController(
                rootView: Dashboard(model: model, onConfigureSystemProbe: { [weak self] in
                    self?.configureSystemProbe()
                }, onInspectIncidents: { [weak self] load in
                    guard let self else { return }
                    self.popover?.performClose(nil)
                    self.incidentWindow.show(load, endpoint: self.model.endpoint,
                                             machine: self.model.host?.name)
                })
            )
        }
        popover.contentSize = NSSize(width: Panel.width, height: Panel.height(focused: model.focus != nil))
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        model.refreshHistory()
    }

    private func redraw() {
        syncSystemProbeState()
        if let popover, popover.isShown {
            popover.contentSize = NSSize(width: Panel.width, height: Panel.height(focused: model.focus != nil))
        }
        statusItem?.button?.image = MeterImage.make(
            model.meters, offline: model.localDown, appearance: statusItem?.button?.effectiveAppearance)
        let text = model.localDown ? "Loadmon daemon is not running" : model.meters.summary
        toolTip.text = text
        if let button = statusItem?.button {
            toolTip.attach(to: button)
            button.setAccessibilityLabel("Loadmon")
            button.setAccessibilityValue(text)
        }
    }
}

/// What the menu bar shows: always this Mac. A nil level has no reading.
struct Meters: Equatable {
    /// CPU, GPU, network and internal disk I/O, in `Palette.channels` order.
    var activity: [Double] = [0, 0, 0, 0]
    /// Busy percent of the external disks. Nil when the daemon measures none (JSON null); 0 is a
    /// mounted drive that is idle.
    var externalDiskIO: Double?
    var memory: Double?
    var internalUsed: Double?
    var externalUsed: Double?
    var externalName: String?

    var summary: String {
        var parts = [
            "CPU \(RateFormat.percent(activity[0]))",
            "GPU \(RateFormat.percent(activity[1]))",
            "Memory \(memory.map { RateFormat.percent($0) } ?? "—")",
            "Net \(RateFormat.percent(activity[2]))",
            "Internal disk I/O \(RateFormat.percent(activity[3]))",
            "External disk I/O \(externalDiskIO.map { RateFormat.percent($0) } ?? "—")",
        ]
        parts.append("Internal storage \(internalUsed.map { RateFormat.percent($0) } ?? "—")")
        parts.append("External storage \(Self.externalVolumeText(used: externalUsed, name: externalName))")
        return parts.joined(separator: ", ")
    }

    /// Percent and volume name as the menu-bar tooltip writes them. `—` when none is mounted.
    static func externalVolumeText(used: Double?, name: String?) -> String {
        let percent = used.map { RateFormat.percent($0) } ?? "—"
        return percent + (name.map { " (\($0))" } ?? "")
    }
}

enum MeterImage {
    static let height: CGFloat = 16
    private static let barWidth: CGFloat = 3
    private static let gap: CGFloat = 2
    /// About 30% thicker than a meter, and even so each half lands on whole Retina pixels.
    private static let splitWidth: CGFloat = 4
    private static let maxH: CGFloat = 14
    /// Four plain meters, then the two split bars (disk I/O, storage), with a point to either side.
    static let width: CGFloat = 2 + 4 * (barWidth + gap) + (splitWidth + gap) + splitWidth

    /// `offline` draws empty tracks with a slash: the daemon is not answering.
    /// `appearance` picks the graph plate: light or dark, matching the popover.
    static func make(_ meters: Meters, offline: Bool = false, appearance: NSAppearance? = nil) -> NSImage {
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
        NSGraphicsContext.saveGraphicsState()
        NSGraphicsContext.current = NSGraphicsContext(bitmapImageRep: rep)
        NSColor.clear.setFill()
        NSRect(x: 0, y: 0, width: width * scale, height: height * scale).fill()
        let transform = NSAffineTransform()
        transform.scale(by: scale)
        transform.concat()
        Palette.graphBackground(for: appearance).setFill()
        NSBezierPath(roundedRect: NSRect(x: 0, y: 0, width: width, height: height), xRadius: 3, yRadius: 3).fill()
        let colors = Palette.nsColors
        let track = Palette.meterTrack(for: appearance, offline: offline)
        let levels: [Double?] = [meters.activity[0], meters.activity[1], meters.memory, meters.activity[2]]
        for (index, (level, channel)) in zip(levels, Palette.meterChannels).enumerated() {
            let bar = NSRect(x: 1 + CGFloat(index) * (barWidth + gap), y: 1, width: barWidth, height: maxH)
            track.setFill()
            rounded(bar).fill()
            if !offline { fill(level, in: bar, color: colors[channel]) }
        }
        let ioX = 1 + 4 * (barWidth + gap)
        drawSplit(x: ioX, left: (meters.activity[3], colors[Palette.internalDiskIO]),
                  right: (meters.externalDiskIO, colors[Palette.externalDiskIO]),
                  offline: offline, appearance: appearance)
        drawSplit(x: ioX + splitWidth + gap, left: (meters.internalUsed, colors[Palette.internalStorage]),
                  right: (meters.externalUsed, colors[Palette.externalStorage]),
                  offline: offline, appearance: appearance)
        if offline {
            let slash = NSBezierPath()
            slash.move(to: NSPoint(x: 1, y: 1))
            slash.line(to: NSPoint(x: width - 1, y: maxH + 1))
            slash.lineWidth = 1.5
            Palette.meterSlash(for: appearance).setStroke()
            slash.stroke()
        }
        NSGraphicsContext.restoreGraphicsState()
        // Draw in pixel coordinates first. Setting the logical size before
        // creating the context would also scale its drawing coordinates.
        rep.size = NSSize(width: width, height: height)
        let image = NSImage(size: NSSize(width: width, height: height))
        image.addRepresentation(rep)
        image.isTemplate = false
        return image
    }

    private static func rounded(_ rect: NSRect) -> NSBezierPath {
        NSBezierPath(roundedRect: rect, xRadius: 1, yRadius: 1)
    }

    private static func fillHeight(_ level: Double) -> CGFloat {
        let fraction = CGFloat(min(100, max(0, level)) / 100)
        return fraction > 0 ? max(1, maxH * fraction) : 0
    }

    private static func fill(_ level: Double?, in track: NSRect, color: NSColor) {
        guard let level, fillHeight(level) > 0 else { return }
        color.setFill()
        rounded(NSRect(x: track.minX, y: track.minY, width: track.width, height: fillHeight(level))).fill()
    }

    /// One bar, internal on the left and external on the right, with no line between them. Disk I/O
    /// and storage are drawn the same way. A half with no reading (nothing external mounted) keeps
    /// only a faint track.
    private static func drawSplit(x: CGFloat, left: (Double?, NSColor), right: (Double?, NSColor),
                                  offline: Bool, appearance: NSAppearance?) {
        NSGraphicsContext.saveGraphicsState()
        rounded(NSRect(x: x, y: 1, width: splitWidth, height: maxH)).addClip()
        for (side, (level, color)) in [left, right].enumerated() {
            let half = NSRect(x: x + CGFloat(side) * splitWidth / 2, y: 1, width: splitWidth / 2, height: maxH)
            Palette.meterTrack(for: appearance, absent: level == nil, offline: offline).setFill()
            half.fill(using: .sourceOver)
            if !offline, let level {
                color.setFill()
                NSRect(x: half.minX, y: half.minY, width: half.width, height: fillHeight(level))
                    .fill(using: .sourceOver)
            }
        }
        NSGraphicsContext.restoreGraphicsState()
    }
}

final class DashboardModel: ObservableObject {
    /// The menu-bar meters. Always this Mac, whichever machine the popover shows.
    @Published var meters = Meters()
    /// This Mac's daemon did not answer the last status request. The meters draw offline.
    @Published var localDown = false
    /// This Mac's daemon reports a connected root probe.
    @Published var localRootProbe = false
    /// Other Macs the local daemon forwards to (🎯T49). Empty hides the host picker.
    @Published var peers: [PeerInfo] = []
    /// The machine the popover shows. Nil is this Mac.
    @Published private(set) var host: PeerInfo?
    /// The latest `/v1/ui/status` of the machine the popover shows. Nil until it has answered.
    @Published var reading: DaemonStatus?
    /// The machine the popover shows did not answer the last status request.
    @Published var daemonDown = false
    @Published var bins: [SeriesBin] = []
    /// History of the selected process. Empty when the system graph is the only one.
    @Published var focusBins: [SeriesBin] = []
    @Published var status = "Measuring…"
    /// Set when a process row is selected. Its graph is drawn under the system graph.
    @Published var focus: ProcessFocus?
    @Published var sparklines: [Data: [SeriesBin]] = [:]
    /// Full parent-child tree. Siblings are already ordered by cumulative load.
    @Published var processTree: [ProcessNode] = []
    /// Roots the last fetch left out. Widening the sibling limit brings them in.
    @Published var processOmitted = 0
    /// Occupancy tree for the home volume. Nil until a census exists.
    @Published var diskTree: DirectoryProblem?
    @Published var diskPartial = false
    @Published var diskLoading = false
    /// What is straining the machine and which workloads do it. Nil until the daemon answers.
    @Published var culprits: CulpritReport?
    /// The list is one sample under the graph pointer, not the selected window.
    @Published var culpritInstant = false
    /// Unix time held by a click. While set, leaving the graph does not return to the present.
    @Published var pinnedAt: Double?
    /// The pointer is off the graph. The list says it cannot follow.
    @Published var culpritUnavailable = false
    /// The daemon has no stored rows for the sample under the pointer (🎯T65).
    @Published var culpritNoRows = false
    /// Combined state of the persistent root probe (`SMAppService`) and daemon connection.
    @Published var systemProbeState: SystemProbeState = .disabled
    @Published var culpritWindow = CulpritWindow.initial {
        didSet {
            guard culpritWindow != oldValue else { return }
            nextCulpritsAt = 0
            refreshCulprits()
        }
    }

    var onChange: (() -> Void)?
    private var historyGeneration = 0
    private var historyTick = 0
    private var detail = false
    private var diskFetch = false
    private var treeFetch = false
    /// How many root rows the next fetch asks for.
    private var processLimit = 80
    /// Set when the user asks for more roots, so the next reply is fetched immediately.
    private var processHold = false
    /// Pids whose children have already been fetched. A refresh must not wipe those.
    private var loadedProcess: Set<Int32> = []
    private var hiddenProcess: [Int32: [ProcessNode]] = [:]
    private var childFetches: Set<Int32> = []
    /// The disk tab has been opened, so its top level is worth fetching.
    private var diskWanted = false
    /// The process tab has been opened. Until then its tree is not fetched: the culprit list is
    /// the first view, and the tree costs the daemon and the app CPU on a machine short of it.
    private var processWanted = false
    private var culpritFetch = false
    private var nextCulpritsAt = 0.0
    /// Sample unix time the next culprits reply must match. Nil is the live window.
    private var scrubAt: Double?
    private static let culpritEvery = 5.0
    private var loadedDisk: Set<String> = []
    private var hiddenDisk: [String: [DirectoryProblem]] = [:]
    private var diskChildFetches: Set<String> = []
    private var treeEvery = 5
    private var diskEvery = 5
    private var nextTreeAt = 0.0
    private var nextDiskAt = 0.0
    private var diskMeasuredAt = -1.0
    /// A status request is in flight. The main thread does not wait for it.
    private var probeInFlight = false
    /// This Mac's daemon has answered once. Until then the status is asked every tick.
    private var localAnswered = false

    /// Where every popover fetch goes. Replies from an endpoint that is no longer selected are dropped.
    var endpoint: DaemonEndpoint { host?.endpoint ?? .local }

    /// The name the popover shows for the machine it reads.
    var hostName: String { host?.name ?? "This Mac" }

    /// Shows another Mac's own API in the popover, or this Mac's for nil. Nothing is merged:
    /// every view is cleared and fetched again from the selected machine.
    func selectHost(_ id: String?) {
        let next = id.flatMap { id in peers.first { $0.id == id } }
        guard next?.id != host?.id else { return }
        host = next
        historyGeneration += 1
        focusRequest?.cancel()
        reading = nil
        daemonDown = false
        status = "Connecting to \(hostName)…"
        bins = []
        focus = nil
        focusBins = []
        sparklines = [:]
        processTree = []
        processOmitted = 0
        processLimit = 80
        loadedProcess = []
        hiddenProcess = [:]
        diskTree = nil
        diskPartial = false
        diskLoading = false
        diskMeasuredAt = -1
        loadedDisk = []
        hiddenDisk = [:]
        culprits = nil
        culpritInstant = false
        pinnedAt = nil
        scrubAt = nil
        culpritUnavailable = false
        treeEvery = 5
        diskEvery = 5
        refreshNow()
        if detail { setDetail(true) }
        onChange?()
    }

    /// Fresh peer rows keep the selection, which follows its peer to a new local port.
    private func applyPeers(_ fresh: [PeerInfo]) {
        if fresh != peers { peers = fresh }
        guard let host else { return }
        if let same = fresh.first(where: { $0.id == host.id }) {
            if same != host { self.host = same }
        } else {
            selectHost(nil)
        }
    }

    func refreshNow() {
        historyTick = 0
        nextCulpritsAt = 0
        refresh()
    }

    func refresh() {
        let now = Date().timeIntervalSince1970
        // The tree does not wait on the status. A click schedules it first.
        if detail, processWanted, now >= nextTreeAt {
            refreshProcessTree()
        }
        if detail, scrubAt == nil, !culpritUnavailable, now >= nextCulpritsAt {
            refreshCulprits()
        }
        if diskWanted, detail, now >= nextDiskAt {
            refreshDiskTree()
        }
        historyTick += 1
        let due = historyTick % max(1, Int(TimeScale.interval.rounded())) == 1 || !localAnswered || (detail && reading == nil)
        guard due, !probeInFlight else { return }
        probeInFlight = true
        let wantDetail = detail
        // A peer is asked only while the popover is open. The meters always ask this Mac.
        let remote = detail ? host?.endpoint : nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let local = DaemonClient.status(detail: wantDetail && remote == nil)
            let peers = wantDetail ? DaemonClient.peers() : nil
            let viewed = remote.map { DaemonClient.status(detail: true, from: $0) }
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                self.applyLocal(local)
                if let peers { self.applyPeers(peers) }
                if let remote {
                    guard remote == self.endpoint else { return }
                    self.applyStatus(viewed ?? nil)
                } else if self.host == nil {
                    self.applyStatus(local)
                }
                self.onChange?()
            }
        }
    }

    private func applyLocal(_ fetched: DaemonStatus?) {
        localDown = fetched == nil
        guard let fetched else { return }
        localAnswered = true
        localRootProbe = fetched.rootProbe
        meters = Meters(activity: [fetched.cpu, fetched.gpu, fetched.net, fetched.diskIO],
                        externalDiskIO: fetched.externalDiskIO, memory: fetched.mem,
                        internalUsed: fetched.internalDiskUsed, externalUsed: fetched.externalVolumeUsed,
                        externalName: fetched.externalVolumeName)
    }

    private func applyStatus(_ fetched: DaemonStatus?) {
        guard let fetched else {
            daemonDown = true
            if let host {
                let why = host.state == "up" ? "its loadmon API did not answer"
                    : host.error.map { "the SSH forward is \(host.state): \($0)" } ?? "the SSH forward is \(host.state)"
                status = "\(host.name) is not answering: \(why)."
            } else {
                status = "The loadmon daemon is not answering. Run make supervise in the loadmon repo."
            }
            return
        }
        daemonDown = false
        reading = fetched
        status = ""
        if detail { refreshHistory() }
    }

    private var focusRequest: URLSessionDataTask?

    /// `loadmon://focus?pid=` names a process on this Mac, so it shows this Mac.
    func focusProcess(pid: Int32) {
        selectHost(nil)
        focusRequest?.cancel()
        guard let request = DaemonEndpoint.local.request("/v1/processes") else { return }
        focusRequest = DaemonClient.session.dataTask(with: request) { [weak self] data, _, _ in
            guard let data,
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let rows = object["processes"] as? [[String: Any]],
                  let row = rows.first(where: { ($0["pid"] as? NSNumber)?.int32Value == pid }),
                  let node = Self.decodeNode(row) else { return }
            DispatchQueue.main.async {
                guard let self, self.focus?.id != node.id else { return }
                self.selectProcess(node)
            }
        }
        focusRequest?.resume()
    }

    func selectProcess(_ node: ProcessNode) {
        guard node.id.count == 16 else { return }
        if focus?.id == node.id {
            showSystem()
            return
        }
        focus = ProcessFocus(
            id: node.id,
            name: node.name,
            pid: node.pid,
            cpu: node.ownCPU,
            gpu: node.ownGPU,
            net: node.ownNet
        )
        refreshHistory()
        onChange?()
    }

    private func processNode(id: Data, in nodes: [ProcessNode]) -> ProcessNode? {
        if let found = findProcess(id: id, in: nodes) { return found }
        for hidden in hiddenProcess.values {
            if let found = findProcess(id: id, in: hidden) { return found }
        }
        return nil
    }

    private func findProcess(id: Data, in nodes: [ProcessNode]) -> ProcessNode? {
        for node in nodes {
            if node.id == id { return node }
            if let found = findProcess(id: id, in: node.children) { return found }
        }
        return nil
    }

    func widenProcessTree() {
        processHold = true
        processLimit = min(80, processLimit + 8)
        treeEvery = 5
        nextTreeAt = 0
        refreshProcessTree()
    }

    func processLoaded(_ pid: Int32) -> Bool { loadedProcess.contains(pid) }

    func hiddenProcesses(_ pid: Int32) -> [ProcessNode] { hiddenProcess[pid] ?? [] }

    /// Children of one process, one level, without their own children.
    func loadProcessChildren(_ pid: Int32) {
        loadProcess(pid, hidden: false)
    }

    /// The siblings that were left out because a heavier row sits below them.
    func loadHiddenProcesses(_ pid: Int32) {
        guard hiddenProcess[pid] == nil else { return }
        loadProcess(pid, hidden: true)
    }

    func diskLoaded(_ path: String) -> Bool { loadedDisk.contains(path) }

    func hiddenDirectories(_ path: String) -> [DirectoryProblem] { hiddenDisk[path] ?? [] }

    /// The disk tab is open. Fetch its top directory, not the whole census.
    func watchProcesses() {
        processWanted = true
        nextTreeAt = 0
        refreshProcessTree()
    }

    /// The graph pointer moved. One culprits fetch stays in flight; a newer sample waits for it.
    /// Leaving the plot returns to the present, unless a click is holding a sample.
    func scrubCulprits(age: Double?) {
        guard detail else { return }
        follow(CulpritPin.hover(age: age, now: Date().timeIntervalSince1970, state: pointer))
    }

    /// A click in the plot holds the sample under it, or releases a hold.
    func togglePin(age: Double) {
        guard detail else { return }
        follow(CulpritPin.click(age: age, now: Date().timeIntervalSince1970, state: pointer))
    }

    private var pointer: CulpritPin.State {
        CulpritPin.State(pinnedAt: pinnedAt, scrubAt: scrubAt, unavailable: culpritUnavailable)
    }

    private func follow(_ next: CulpritPin.State) {
        // A pinned sample ignores the pointer. Skip the publish so moving across the graph does not redraw.
        guard next != pointer else { return }
        let sampleChanged = next.scrubAt != scrubAt || next.unavailable != culpritUnavailable
        if next.scrubAt != scrubAt { culpritNoRows = false }
        pinnedAt = next.pinnedAt
        scrubAt = next.scrubAt
        culpritUnavailable = next.unavailable
        if next.scrubAt == nil || next.unavailable {
            culpritInstant = false
        } else if next.pinnedAt != nil {
            culpritInstant = true
        }
        guard sampleChanged else { return }
        refreshCulprits()
    }

    func refreshCulprits() {
        guard detail, !culpritFetch, !culpritUnavailable else { return }
        culpritFetch = true
        nextCulpritsAt = Date().timeIntervalSince1970 + DashboardModel.culpritEvery
        let window = culpritWindow
        let at = scrubAt
        let endpoint = endpoint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let reply = DaemonClient.culpritsReply(window: window, limit: CulpritWindow.rows, at: at, from: endpoint)
            DispatchQueue.main.async {
                guard let self else { return }
                self.culpritFetch = false
                // The pointer, the window or the machine moved. One follow-up uses whatever is current.
                guard window == self.culpritWindow, at == self.scrubAt, endpoint == self.endpoint,
                      !self.culpritUnavailable else {
                    self.refreshCulprits()
                    return
                }
                switch reply {
                case .report(let report):
                    self.culprits = report
                    self.culpritInstant = at != nil
                    self.culpritNoRows = false
                case .noStoredRows:
                    self.culpritNoRows = at != nil
                case .failed:
                    break
                }
            }
        }
    }

    func watchDisk() {
        diskWanted = true
        nextDiskAt = 0
        refreshDiskTree()
    }

    func loadDiskChildren(_ path: String) {
        loadDisk(path, hidden: false)
    }

    func loadHiddenDirectories(_ path: String) {
        guard hiddenDisk[path] == nil else { return }
        loadDisk(path, hidden: true)
    }

    /// Roots only. Children stay empty until that row is opened.
    private func refreshProcessTree() {
        guard !treeFetch else { return }
        treeFetch = true
        let hold = processHold
        processHold = false
        nextTreeAt = Date().timeIntervalSince1970 + Double(treeEvery)
        let limit = processLimit
        let started = Date()
        let open = loadedProcess
        let endpoint = endpoint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchProcessTree(pid: nil, hidden: false, limit: limit, from: endpoint)
            let seconds = Date().timeIntervalSince(started)
            DispatchQueue.main.async {
                guard let self else { return }
                self.treeFetch = false
                if self.processHold || endpoint != self.endpoint {
                    self.refreshProcessTree()
                    return
                }
                guard let fetched else {
                    // The roots are already in memory on the server. Try again on the next tick,
                    // instead of waiting out the steady refresh interval.
                    if self.detail { self.nextTreeAt = 0 }
                    return
                }
                self.adaptProcessFetch(seconds: seconds, count: fetched.nodes.count, hold: hold)
                self.nextTreeAt = Date().timeIntervalSince1970 + Double(self.treeEvery)
                self.applyProcessRoots(fetched.nodes, omitted: fetched.omitted)
                for pid in open where self.loadedProcess.contains(pid) {
                    self.loadProcess(pid, hidden: false)
                }
            }
        }
    }

    private func loadProcess(_ pid: Int32, hidden: Bool) {
        let key = hidden ? -pid : pid
        guard !childFetches.contains(key) else { return }
        childFetches.insert(key)
        let limit = processLimit
        let endpoint = endpoint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchProcessTree(pid: pid, hidden: hidden, limit: limit, from: endpoint)
            DispatchQueue.main.async {
                guard let self else { return }
                self.childFetches.remove(key)
                guard let fetched, endpoint == self.endpoint else { return }
                if hidden {
                    self.hiddenProcess[pid] = fetched.nodes
                } else {
                    self.installProcessChildren(fetched.nodes, omitted: fetched.omitted, pid: pid)
                }
            }
        }
    }

    /// A slow root list waits longer before the next refresh. The row count stays put.
    private func adaptProcessFetch(seconds: Double, count: Int, hold: Bool) {
        _ = count
        _ = hold
        if seconds > 0.3 {
            treeEvery = min(30, max(treeEvery * 2, 10))
        } else if seconds < 0.1, treeEvery > 5 {
            treeEvery = max(5, treeEvery / 2)
        }
    }

    private func applyProcessRoots(_ fresh: [ProcessNode], omitted: Int) {
        let previous = Dictionary(uniqueKeysWithValues: processTree.map { ($0.pid, $0) })
        processTree = fresh.map { node in
            guard loadedProcess.contains(node.pid), let old = previous[node.pid] else { return node }
            var copy = node
            copy.children = old.children
            copy.omitted = old.omitted
            return copy
        }
        processOmitted = omitted
        if let focus, let node = processNode(id: focus.id, in: processTree) {
            self.focus?.name = node.name
            self.focus?.pid = node.pid
            self.focus?.cpu = node.ownCPU
            self.focus?.gpu = node.ownGPU
            self.focus?.net = node.ownNet
        }
    }

    private func installProcessChildren(_ kids: [ProcessNode], omitted: Int, pid: Int32) {
        func merge(_ nodes: inout [ProcessNode]) -> Bool {
            for index in nodes.indices {
                if nodes[index].pid == pid {
                    var merged = kids
                    let old = Dictionary(uniqueKeysWithValues: nodes[index].children.map { ($0.pid, $0) })
                    for kid in merged.indices {
                        if loadedProcess.contains(merged[kid].pid), let previous = old[merged[kid].pid] {
                            merged[kid].children = previous.children
                            merged[kid].omitted = previous.omitted
                        }
                    }
                    nodes[index].children = merged
                    nodes[index].omitted = omitted
                    return true
                }
                if merge(&nodes[index].children) { return true }
            }
            return false
        }
        var tree = processTree
        if merge(&tree) {
            processTree = tree
            loadedProcess.insert(pid)
            return
        }
        for key in Array(hiddenProcess.keys) {
            var nodes = hiddenProcess[key] ?? []
            if merge(&nodes) {
                hiddenProcess[key] = nodes
                loadedProcess.insert(pid)
                return
            }
        }
    }

    private struct ProcessFetch {
        var nodes: [ProcessNode]
        var omitted: Int
    }

    private static func fetchProcessTree(pid: Int32?, hidden: Bool, limit: Int, from endpoint: DaemonEndpoint) -> ProcessFetch? {
        var path = "/v1/processes/tree?cutoff=1&depth=1&limit=\(limit)"
        if let pid { path += "&pid=\(pid)" }
        if hidden { path += "&hidden=1" }
        guard let body = DaemonClient.data(path, from: endpoint),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any],
              let rows = object["processes"] as? [[String: Any]]
        else { return nil }
        return ProcessFetch(
            nodes: rows.compactMap(decodeNode),
            omitted: (object["omitted"] as? NSNumber)?.intValue ?? 0
        )
    }

    private static func decodeNode(_ item: [String: Any]) -> ProcessNode? {
        guard let pid = (item["pid"] as? NSNumber)?.int32Value, let name = item["name"] as? String else { return nil }
        let children = (item["children"] as? [[String: Any]])?.compactMap(decodeNode) ?? []
        let id = (item["id"] as? String).flatMap { ProcessKey.parse($0)?.bytes } ?? Data()
        func num(_ key: String) -> Double { (item[key] as? NSNumber)?.doubleValue ?? 0 }
        return ProcessNode(
            pid: pid,
            ppid: (item["ppid"] as? NSNumber)?.int32Value ?? 0,
            name: name,
            id: id,
            cpu: num("cpu"),
            gpu: num("gpu"),
            net: num("net"),
            score: num("score"),
            ownCPU: num("own_cpu"),
            ownGPU: num("own_gpu"),
            ownNet: num("own_net"),
            share: num("share"),
            children: children,
            omitted: (item["omitted"] as? NSNumber)?.intValue ?? 0
        )
    }

    private func loadDisk(_ path: String, hidden: Bool) {
        let key = hidden ? "hidden:" + path : path
        guard !diskChildFetches.contains(key) else { return }
        diskChildFetches.insert(key)
        let endpoint = endpoint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchDiskTree(path: path, depth: hidden ? 1 : 2, hidden: hidden, from: endpoint)
            DispatchQueue.main.async {
                guard let self else { return }
                self.diskChildFetches.remove(key)
                guard let node = fetched?.tree, endpoint == self.endpoint else { return }
                if hidden {
                    self.hiddenDisk[path] = node.children
                } else {
                    self.installDiskChildren(node.children, omitted: node.omitted, childCount: node.childCount, path: path)
                }
            }
        }
    }

    /// The top directory only. Its children arrive when that row is opened.
    private func refreshDiskTree() {
        guard diskWanted, !diskFetch else { return }
        diskFetch = true
        nextDiskAt = Date().timeIntervalSince1970 + Double(diskEvery)
        let open = loadedDisk
        let endpoint = endpoint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchDiskTree(path: nil, depth: 1, hidden: false, from: endpoint)
            DispatchQueue.main.async {
                guard let self else { return }
                self.diskFetch = false
                guard endpoint == self.endpoint else {
                    self.nextDiskAt = 0
                    return
                }
                guard let fetched else { return }
                if fetched.scanning {
                    self.diskEvery = 5
                    self.nextDiskAt = Date().timeIntervalSince1970 + Double(self.diskEvery)
                } else if fetched.measuredAt == self.diskMeasuredAt, self.diskTree != nil {
                    self.diskEvery = 30
                    self.nextDiskAt = Date().timeIntervalSince1970 + Double(self.diskEvery)
                } else {
                    self.diskEvery = 30
                    self.nextDiskAt = Date().timeIntervalSince1970 + Double(self.diskEvery)
                }
                if !fetched.scanning || fetched.tree != nil {
                    self.diskMeasuredAt = fetched.measuredAt
                    self.applyDiskRoot(fetched.tree)
                    self.diskPartial = fetched.partial
                    self.diskLoading = fetched.tree == nil && fetched.scanning
                }
                for path in open where self.loadedDisk.contains(path) {
                    self.loadDisk(path, hidden: false)
                }
            }
        }
    }

    private func applyDiskRoot(_ fresh: DirectoryProblem?) {
        guard let fresh else {
            if !loadedDisk.isEmpty { return }
            diskTree = nil
            return
        }
        guard loadedDisk.contains(fresh.path), var existing = diskTree, existing.path == fresh.path else {
            diskTree = fresh
            if fresh.children.isEmpty, fresh.childCount == 1, fresh.omitted == 0 {
                loadDiskChildren(fresh.path)
            } else {
                followWrapper(fresh)
            }
            return
        }
        existing.bytes = fresh.bytes
        existing.share = fresh.share
        existing.childCount = max(existing.childCount, fresh.childCount)
        diskTree = existing
    }

    private func installDiskChildren(_ kids: [DirectoryProblem], omitted: Int, childCount: Int, path: String) {
        func merge(_ node: inout DirectoryProblem) -> Bool {
            if node.path == path {
                var merged = kids
                let old = Dictionary(uniqueKeysWithValues: node.children.map { ($0.path, $0) })
                for index in merged.indices {
                    if loadedDisk.contains(merged[index].path), let previous = old[merged[index].path] {
                        merged[index].children = previous.children
                        merged[index].omitted = previous.omitted
                        merged[index].childCount = previous.childCount
                    }
                }
                node.children = merged
                node.omitted = omitted
                node.childCount = childCount > 0 ? childCount : merged.count + omitted
                return true
            }
            for index in node.children.indices where merge(&node.children[index]) {
                return true
            }
            return false
        }
        guard var root = diskTree else { return }
        if merge(&root) {
            diskTree = root
            loadedDisk.insert(path)
            if let node = directoryNode(path, in: [root]) {
                followWrapper(node)
            }
            return
        }
        for key in Array(hiddenDisk.keys) {
            var nodes = hiddenDisk[key] ?? []
            for index in nodes.indices where merge(&nodes[index]) {
                hiddenDisk[key] = nodes
                loadedDisk.insert(path)
                if let node = directoryNode(path, in: nodes) {
                    followWrapper(node)
                }
                return
            }
        }
    }

    /// A directory that only contains another directory with the same bytes is a wrapper.
    /// Keep reading until the chain branches or the bytes change.
    private func followWrapper(_ node: DirectoryProblem) {
        guard node.omitted == 0, node.children.count == 1, let only = node.children.first else { return }
        guard only.bytes == node.bytes, !loadedDisk.contains(only.path) else { return }
        loadDiskChildren(only.path)
    }

    private func directoryNode(_ path: String, in nodes: [DirectoryProblem]) -> DirectoryProblem? {
        for node in nodes {
            if node.path == path { return node }
            if let found = directoryNode(path, in: node.children) { return found }
        }
        return nil
    }

    private struct DiskFetch {
        var tree: DirectoryProblem?
        var partial: Bool
        var scanning: Bool
        var measuredAt: Double
    }

    private static func fetchDiskTree(path: String?, depth: Int, hidden: Bool, from endpoint: DaemonEndpoint) -> DiskFetch? {
        var items = [
            URLQueryItem(name: "depth", value: String(depth)),
        ]
        if hidden { items.append(URLQueryItem(name: "hidden", value: "1")) }
        if let path { items.append(URLQueryItem(name: "path", value: path)) }
        var components = URLComponents(string: endpoint.base + "/v1/directories/problems")
        components?.queryItems = items
        guard let url = components?.url, let body = DaemonClient.data(endpoint.request(url)),
              let object = try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        else { return nil }
        let tree = (object["tree"] as? [String: Any]).flatMap(decodeDirectory)
        return DiskFetch(
            tree: tree,
            partial: (object["partial"] as? NSNumber)?.boolValue ?? false,
            scanning: (object["scanning"] as? NSNumber)?.boolValue ?? false,
            measuredAt: (object["measured_at"] as? NSNumber)?.doubleValue ?? 0
        )
    }

    private static func decodeDirectory(_ item: [String: Any]) -> DirectoryProblem? {
        guard let path = item["path"] as? String else { return nil }
        let children = (item["children"] as? [[String: Any]])?.compactMap(decodeDirectory) ?? []
        let bytes = (item["bytes"] as? NSNumber)?.uint64Value ?? 0
        let share = (item["share"] as? NSNumber)?.doubleValue ?? 0
        let childCount = (item["child_count"] as? NSNumber)?.intValue ?? children.count
        let omitted = (item["omitted"] as? NSNumber)?.intValue ?? 0
        return DirectoryProblem(
            path: path,
            bytes: bytes,
            share: share,
            children: children,
            childCount: childCount,
            omitted: omitted
        )
    }

    func showSystem() {
        focus = nil
        focusBins = []
        refreshHistory()
        onChange?()
    }

    func refreshHistory() {
        historyGeneration += 1
        let generation = historyGeneration
        let focusID = focus?.id
        let sparkIDs = detail ? processIdentifiers(in: processTree, limit: 24) : []
        let endpoint = endpoint
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let bins = DaemonClient.graph(process: nil, columns: TimeScale.columns, hourOnly: false, from: endpoint)
            let focused = focusID.flatMap {
                DaemonClient.graph(process: $0, columns: TimeScale.columns, hourOnly: false, from: endpoint)
            } ?? []
            var sparks: [Data: [SeriesBin]] = [:]
            for id in sparkIDs {
                sparks[id] = DaemonClient.graph(process: id, columns: 48, hourOnly: true, from: endpoint) ?? []
            }
            DispatchQueue.main.async {
                guard let self, self.historyGeneration == generation else { return }
                if let bins { self.bins = bins }
                self.focusBins = focused
                self.sparklines = sparks
            }
        }
    }

    func setDetail(_ enabled: Bool) {
        detail = enabled
        if !enabled {
            scrubAt = nil
            pinnedAt = nil
            culpritUnavailable = false
            culpritNoRows = false
            culpritInstant = false
            return
        }
        historyTick = 0
        nextTreeAt = 0
        nextDiskAt = 0
        nextCulpritsAt = 0
        refreshCulprits()
        if processWanted { refreshProcessTree() }
        if diskWanted { refreshDiskTree() }
    }

    /// Paths under it are shown from `~`. A peer's home is not known here, so its paths stay whole.
    var home: String { host == nil ? NSHomeDirectory() : "" }

    private func processIdentifiers(in nodes: [ProcessNode], limit: Int) -> [Data] {
        var ranked: [(Data, Double)] = []
        func walk(_ nodes: [ProcessNode]) {
            for node in nodes {
                if node.id.count == 16 { ranked.append((node.id, node.score)) }
                walk(node.children)
            }
        }
        walk(nodes)
        ranked.sort { $0.1 > $1.1 }
        return ranked.prefix(limit).map(\.0)
    }

}

private enum BoardTab: Hashable {
    case culprits
    case processes
    case disk
    case network
}

struct Dashboard: View {
    @ObservedObject var model: DashboardModel
    var onConfigureSystemProbe: () -> Void = {}
    var onInspectIncidents: @MainActor (WorkloadLoad) -> Void = { _ in }
    @State private var tab = BoardTab.culprits
    private static let historySmoothingPixels = 2.5
    /// Series switched off in the legend, by index into `Palette.channels`.
    @State private var hidden: Set<Int> = []

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            if tab != .network { graph }
            Picker("Section", selection: $tab) {
                Text("Culprits").tag(BoardTab.culprits)
                Text("Processes").tag(BoardTab.processes)
                Text("Disk use").tag(BoardTab.disk)
                Text("Network").tag(BoardTab.network)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: tab) { _, next in
                if next == .disk { model.watchDisk() }
                if next == .processes { model.watchProcesses() }
            }
            ScrollView {
                Group {
                    switch tab {
                    case .culprits:
                        CulpritsView(report: model.culprits, window: $model.culpritWindow, home: model.home,
                                     instant: model.culpritInstant, pinnedAt: model.pinnedAt,
                                     unavailable: model.culpritUnavailable || model.culpritNoRows,
                                     rootProbe: model.reading?.rootProbe ?? false, inspectIncidents: onInspectIncidents)
                    case .processes:
                        processSection
                    case .disk:
                        diskSection
                    case .network:
                        NetworkTab(endpoint: model.endpoint).id(model.endpoint)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer
        }
        .padding(Panel.padding)
        .frame(width: Panel.width, height: Panel.height(focused: model.focus != nil), alignment: .topLeading)
    }

    private var header: some View {
        HStack(alignment: .center, spacing: 8) {
            Text("Loadmon").font(.headline)
            if !model.peers.isEmpty || model.host != nil {
                hostPicker
            }
            if model.host == nil {
                systemProbeBadge
            }
            Spacer()
            if let reading = model.reading, !model.daemonDown {
                Text(reading.interface.isEmpty ? "" : "\(reading.interface) \(Int(reading.linkMbps)) Mbps")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text(model.status).font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
                    .help(model.status)
            }
        }
    }

    /// Which machine the popover reads (🎯T49). A peer is tinted so it is never mistaken for this Mac.
    var hostPicker: some View {
        Menu {
            Button {
                model.selectHost(nil)
            } label: {
                Label("This Mac", systemImage: model.host == nil ? "checkmark" : "laptopcomputer")
            }
            Divider()
            ForEach(model.peers) { peer in
                Button {
                    model.selectHost(peer.id)
                } label: {
                    Label(peer.name + (peer.state == "up" ? "" : " (\(peer.state))"),
                          systemImage: model.host?.id == peer.id ? "checkmark" : "network")
                }
            }
        } label: {
            Label(model.hostName, systemImage: model.host == nil ? "laptopcomputer" : "network")
                .font(.caption.weight(.semibold))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.visible)
        .tint(model.host == nil ? Color.secondary : Color.accentColor)
        .fixedSize()
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(Capsule().fill(model.host == nil ? Color.primary.opacity(0.07) : Color.accentColor.opacity(0.22)))
        .accessibilityLabel("Machine")
        .accessibilityValue(model.hostName)
        .help(model.host.map { "Showing \($0.name) through ssh \($0.ssh). Its own figures, history and capacity; nothing is merged with this Mac." }
              ?? "Showing this Mac. Choose another machine to see its own load.")
    }

    private var systemProbeBadge: some View {
        HStack(spacing: 0) {
            Button(action: onConfigureSystemProbe) {
                HStack(spacing: 4) {
                    Image(systemName: model.systemProbeState.symbolName)
                        .font(.caption2.weight(.semibold))
                    Text(model.systemProbeState.badgeTitle)
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(model.systemProbeState.tint)
                .padding(.horizontal, 6)
                .padding(.vertical, 2)
                .background(
                    Capsule().fill(
                        model.systemProbeState == .disabled || model.systemProbeState == .starting
                            ? Color.primary.opacity(0.07)
                            : model.systemProbeState.tint.opacity(0.14)
                    )
                )
            }
            .buttonStyle(.plain)
            .help(model.systemProbeState.tooltip)
        }
    }

    private var graph: some View {
        VStack(alignment: .leading, spacing: 4) {
            graphLegend
            HistoryGraph(bins: model.bins, hidden: hidden, smoothingPixels: Self.historySmoothingPixels,
                         pinnedAt: model.pinnedAt,
                         onHoverAge: { model.scrubCulprits(age: $0) },
                         onTogglePin: { model.togglePin(age: $0) })
                .frame(height: 200)
            timeAxis
            if let reading = model.reading, !model.daemonDown {
                Text("Net \(RateFormat.bytesPerSecond(reading.netBytesPerSec)) · Internal \(RateFormat.bytesPerSecond(reading.diskBytesPerSec)) · Disk lines show I/O time")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let focus = model.focus {
                processGraph(focus)
            }
        }
    }

    var graphLegend: some View {
        ViewThatFits(in: .horizontal) {
            HStack(alignment: .bottom, spacing: 10) {
                computeAndSystemLegend
                driveLegendPairs
            }
            VStack(alignment: .leading, spacing: 4) {
                computeAndSystemLegend
                driveLegendPairs
            }
        }
    }

    private var computeAndSystemLegend: some View {
        HStack(alignment: .bottom, spacing: 10) {
            legendPair("Compute") {
                legendButton(0)
                legendButton(1)
            }
            legendButton(4)
            legendButton(2)
        }
    }

    private var driveLegendPairs: some View {
        HStack(alignment: .bottom, spacing: 10) {
            legendPair("Disk I/O") {
                legendButton(3, label: "Internal Disk I/O")
                legendButton(6, label: "External Disk I/O")
            }
            legendPair("Storage", flexible: true) {
                legendButton(5, label: "Internal Storage")
                liveExternalStorageLegend
                // History stores the drive blend, not the fullest volume, so this series
                // cannot share the live External Storage name.
                legendButton(7, label: Self.historyExternalDriveLabel, name: Self.historyExternalDriveLabel,
                             percent: historyExternalDrivePercent)
            }
        }
    }

    /// Live fullest external volume, named as the menu-bar tooltip names it.
    /// The volume name comes from the system and is truncated in the middle so the
    /// legend stays inside the popover; help and accessibility keep the full name.
    private var liveExternalStorageLegend: some View {
        let text = liveExternalStorageReading
        let name = model.daemonDown ? nil : model.reading?.externalVolumeName
        return HStack(spacing: 3) {
            // Hollow: this reading is live, not a history series with a line on the graph.
            Circle()
                .strokeBorder(Palette.colors[Palette.externalStorage], lineWidth: 1.25)
                .frame(width: 7, height: 7)
            Text("Ext").font(.caption).fixedSize()
            legendReading(legendPercent(Palette.externalStorage))
                .fixedSize()
            if let name {
                Text("(\(name))")
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .help(name)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("External Storage")
        .accessibilityValue(text)
        .help("External storage \(text)")
    }

    private func legendButton(_ index: Int, label: String? = nil, name: String? = nil,
                              percent: String? = nil) -> some View {
        let name = name ?? Palette.channels[index].name
        let percent = percent ?? legendPercent(index)
        return Button {
            if hidden.contains(index) { hidden.remove(index) } else { hidden.insert(index) }
        } label: {
            HStack(spacing: 3) {
                Circle()
                    .fill(hidden.contains(index) ? Color.secondary.opacity(0.3) : Palette.colors[index])
                    .frame(width: 7, height: 7)
                Text(name).font(.caption)
                legendReading(percent)
            }
            .fixedSize()
            .opacity(hidden.contains(index) ? 0.45 : 1)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label ?? name)
        .accessibilityValue(percent)
        .help(label ?? "Show or hide \(name)")
    }

    private func legendReading(_ percent: String) -> some View {
        Text("0.00%")
            .hidden()
            .overlay(alignment: .trailing) { Text(percent) }
            .font(.caption.monospacedDigit())
            .accessibilityLabel(percent)
    }

    private func legendPair<Content: View>(_ heading: String, flexible: Bool = false,
                                          @ViewBuilder buttons: () -> Content) -> some View {
        VStack(spacing: 2) {
            Text(heading).font(.caption2.weight(.medium)).foregroundStyle(.secondary)
            Rectangle().fill(Color.secondary.opacity(0.35)).frame(height: 1)
            HStack(spacing: 6, content: buttons)
        }
        .fixedSize(horizontal: !flexible, vertical: true)
    }

    private func processGraph(_ focus: ProcessFocus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Process")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.22)))
                Text(focus.name).lineLimit(1).truncationMode(.middle)
                Text("pid \(focus.pid)").font(.caption).foregroundStyle(.secondary)
            }
            Text(ProcessKey(bytes: focus.id).text)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack(spacing: 14) {
                ForEach(Array(Palette.channels.prefix(3).enumerated()), id: \.offset) { index, channel in
                    HStack(spacing: 4) {
                        Circle().fill(Palette.colors[index]).frame(width: 8, height: 8)
                        Text(channel.name).font(.caption)
                        legendReading(focusPercent(focus, index))
                    }
                }
            }
            HistoryGraph(bins: model.focusBins, hidden: [2, 3, 5, 6, 7], focused: true,
                         smoothingPixels: Self.historySmoothingPixels)
                .frame(height: 150)
            timeAxis
            Text("CPU (including children it reaped), GPU and memory for this process. Select the row again to close this graph.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }

    /// History series for the whole external drive. Distinct from live External Storage.
    static let historyExternalDriveLabel = "External drive (all volumes)"

    func legendPercent(_ index: Int) -> String {
        guard let reading = model.reading, !model.daemonDown else { return "—" }
        let values: [Double?] = [
            reading.cpu, reading.gpu, reading.net, reading.diskIO, reading.mem, reading.internalDiskUsed,
            reading.externalDiskIO, reading.externalVolumeUsed,
        ]
        return values[index].map { RateFormat.percent($0) } ?? "—"
    }

    /// Live External Storage: fullest non-backup volume, named as the tooltip names it.
    var liveExternalStorageReading: String {
        guard let reading = model.reading, !model.daemonDown else { return "—" }
        return Meters.externalVolumeText(used: reading.externalVolumeUsed, name: reading.externalVolumeName)
    }

    /// Live blend of every external volume, matching the history series.
    var historyExternalDrivePercent: String {
        guard let reading = model.reading, !model.daemonDown else { return "—" }
        return reading.externalDiskUsed.map { RateFormat.percent($0) } ?? "—"
    }

    private func focusPercent(_ focus: ProcessFocus, _ index: Int) -> String {
        let value: Double
        switch index {
        case 0: value = focus.cpu
        case 1: value = focus.gpu
        default: value = focus.net
        }
        return RateFormat.percent(value)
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

    private var processSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("A row is that process plus the ones it started. Heaviest first at each level. Open a row to load the next level. Select a row to add its graph, and select it again to remove it.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if model.processTree.isEmpty {
                Text("No measurable process load yet.").font(.caption).foregroundStyle(.secondary)
            } else {
                ProcessOutline(model: model, nodes: model.processTree)
                if model.processOmitted > 0 {
                    Button("\(model.processOmitted) more") { model.widenProcessTree() }
                        .buttonStyle(.borderless)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private var diskSection: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Space used, including everything inside the folder. Largest first at each level. Open a folder to load the next level.")
                .font(.caption2)
                .foregroundStyle(.secondary)
            if model.diskPartial {
                Text("Some directories could not be read, so this total is short.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let tree = model.diskTree {
                DiskOutline(model: model, home: model.home, nodes: [tree])
            } else if model.diskLoading {
                Text("Reading the disk census…").font(.caption).foregroundStyle(.secondary)
            } else {
                Text("Total disk use appears when the server finishes its census of the home volume.")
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
}

private enum TreeIndent {
    static let step: CGFloat = 16
}

enum Panel {
    static let width: CGFloat = 608
    static let padding: CGFloat = 16
    static let base: CGFloat = 660
    /// The process graph added under the system graph: title, legend, plot, axis, caption.
    static let focusExtra: CGFloat = 250
    static func height(focused: Bool) -> CGFloat {
        focused ? base + focusExtra : base
    }
}

private struct ProcessOutline: View {
    @ObservedObject var model: DashboardModel
    var nodes: [ProcessNode]
    var depth = 0
    @State private var opened: Set<Int32> = []
    @State private var closed: Set<Int32> = []
    @State private var otherOpen: Set<Int32> = []

    var body: some View {
        ForEach(nodes, id: \.pid) { node in
            row(node)
                .padding(.leading, CGFloat(depth) * TreeIndent.step)
            if isOpen(node) {
                ProcessOutline(model: model, nodes: node.children, depth: depth + 1)
                if model.processLoaded(node.pid), node.omitted > 0 {
                    otherRow(node)
                        .padding(.leading, CGFloat(depth + 1) * TreeIndent.step)
                    if otherOpen.contains(node.pid) {
                        ProcessOutline(model: model, nodes: model.hiddenProcesses(node.pid), depth: depth + 1)
                    }
                }
            }
        }
    }

    private func otherRow(_ node: ProcessNode) -> some View {
        let open = otherOpen.contains(node.pid)
        let count = node.omitted
        return Button {
            if open {
                otherOpen.remove(node.pid)
            } else {
                otherOpen.insert(node.pid)
                model.loadHiddenProcesses(node.pid)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.caption2)
                    .frame(width: TreeIndent.step, height: TreeIndent.step)
                VStack(alignment: .leading, spacing: 0) {
                    Text("other…")
                    Text(count == 1 ? "1 process" : "\(count) processes")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .accessibilityLabel(open ? "Collapse other" : "Expand other")
    }

    private func isOpen(_ node: ProcessNode) -> Bool {
        if node.children.isEmpty && node.omitted == 0 { return false }
        if opened.contains(node.pid) { return true }
        if closed.contains(node.pid) { return false }
        return false
    }

    private func toggle(_ node: ProcessNode) {
        if isOpen(node) {
            opened.remove(node.pid)
            closed.insert(node.pid)
            return
        }
        closed.remove(node.pid)
        opened.insert(node.pid)
        if !model.processLoaded(node.pid), node.omitted > 0 {
            model.loadProcessChildren(node.pid)
        }
    }

    private func row(_ node: ProcessNode) -> some View {
        HStack(spacing: 4) {
            disclosure(node)
            Button {
                model.selectProcess(node)
            } label: {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 0) {
                        Text(node.name).lineLimit(1).truncationMode(.middle)
                        HStack(spacing: 4) {
                            Text("pid \(node.pid)").font(.caption2).foregroundStyle(.secondary)
                            if includesChildren(node) {
                                Text("includes children").font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                    }
                    Sparkline(bins: model.sparklines[node.id] ?? [])
                        .frame(width: 72, height: 16)
                    Spacer(minLength: 4)
                    HStack(spacing: 2) {
                        MiniBar(value: node.cpu, color: Palette.colors[0])
                        MiniBar(value: node.gpu, color: Palette.colors[1])
                        MiniBar(value: node.net, color: Palette.colors[2])
                    }
                    Text(String(format: "%.0f", node.score))
                        .font(.body.monospacedDigit())
                        .frame(width: 32, alignment: .trailing)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
        .background(
            RoundedRectangle(cornerRadius: 4)
                .fill(model.focus?.id == node.id ? Color.accentColor.opacity(0.16) : Color.clear)
        )
    }

    @ViewBuilder
    private func disclosure(_ node: ProcessNode) -> some View {
        if node.children.isEmpty && node.omitted == 0 {
            Color.clear.frame(width: TreeIndent.step, height: TreeIndent.step)
        } else {
            Button {
                toggle(node)
            } label: {
                Image(systemName: isOpen(node) ? "chevron.down" : "chevron.right")
                    .font(.caption2)
                    .frame(width: TreeIndent.step, height: TreeIndent.step)
            }
            .buttonStyle(.borderless)
            .accessibilityLabel(isOpen(node) ? "Collapse" : "Expand")
        }
    }

    private func includesChildren(_ node: ProcessNode) -> Bool {
        let own = DemandScore.process(cpu: node.ownCPU, gpu: node.ownGPU, net: node.ownNet)
        return node.score > own + 0.5
    }
}

private struct DiskOutline: View {
    @ObservedObject var model: DashboardModel
    var home: String
    var nodes: [DirectoryProblem]
    var depth = 0
    @State private var expanded: Set<String> = []
    @State private var otherOpen: Set<String> = []

    var body: some View {
        ForEach(nodes, id: \.path) { node in
            let shown = presented(node)
            row(shown, expandKey: node.path)
                .padding(.leading, CGFloat(depth) * TreeIndent.step)
            if expanded.contains(node.path), !chainPending(node) {
                DiskOutline(model: model, home: home, nodes: shown.children, depth: depth + 1)
                if model.diskLoaded(shown.path), shown.omitted > 0 {
                    diskOther(shown)
                        .padding(.leading, CGFloat(depth + 1) * TreeIndent.step)
                    if otherOpen.contains(shown.path) {
                        DiskOutline(model: model, home: home, nodes: model.hiddenDirectories(shown.path), depth: depth + 1)
                    }
                }
            }
        }
    }

    private func diskOther(_ node: DirectoryProblem) -> some View {
        let open = otherOpen.contains(node.path)
        let count = node.omitted
        return Button {
            if open {
                otherOpen.remove(node.path)
            } else {
                otherOpen.insert(node.path)
                model.loadHiddenDirectories(node.path)
            }
        } label: {
            HStack(spacing: 4) {
                Image(systemName: open ? "chevron.down" : "chevron.right")
                    .font(.caption2)
                    .frame(width: TreeIndent.step, height: TreeIndent.step)
                VStack(alignment: .leading, spacing: 0) {
                    Text("other…")
                    Text(count == 1 ? "1 directory" : "\(count) directories")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
    }

    /// Walk wrappers whose children are already loaded. Until the chain is known, keep the first row.
    private func presented(_ node: DirectoryProblem) -> DirectoryProblem {
        var current = node
        while current.omitted == 0,
              current.children.count == 1,
              let only = current.children.first,
              only.bytes == current.bytes {
            guard model.diskLoaded(only.path) else { return node }
            current = only
        }
        return current
    }

    private func chainPending(_ node: DirectoryProblem) -> Bool {
        guard node.omitted == 0, node.children.count == 1, let only = node.children.first, only.bytes == node.bytes else {
            return false
        }
        return !model.diskLoaded(only.path) || chainPending(only)
    }

    private func hasChildren(_ node: DirectoryProblem) -> Bool {
        if model.diskLoaded(node.path) {
            return !node.children.isEmpty || node.omitted > 0
        }
        return node.childCount > 0 || !node.children.isEmpty
    }

    private func row(_ node: DirectoryProblem, expandKey: String) -> some View {
        HStack(spacing: 4) {
            if !hasChildren(node) {
                Color.clear.frame(width: TreeIndent.step, height: TreeIndent.step)
            } else {
                Button {
                    if expanded.contains(expandKey) {
                        expanded.remove(expandKey)
                    } else {
                        expanded.insert(expandKey)
                        if !model.diskLoaded(node.path) {
                            model.loadDiskChildren(node.path)
                        }
                    }
                } label: {
                    Image(systemName: expanded.contains(expandKey) ? "chevron.down" : "chevron.right")
                        .font(.caption2)
                        .frame(width: TreeIndent.step, height: TreeIndent.step)
                }
                .buttonStyle(.borderless)
                .accessibilityLabel(expanded.contains(expandKey) ? "Collapse" : "Expand")
            }
            Text(title(node.path)).lineLimit(1)
            Spacer(minLength: 8)
            Text(RateFormat.bytes(node.bytes))
                .font(.body.monospacedDigit())
        }
        .padding(.vertical, 2)
        .padding(.horizontal, 4)
    }

    private func title(_ path: String) -> String {
        if path == "/" { return "Volume" }
        let shown = RateFormat.displayPath(path, home: home)
        if shown == "~" { return "Home" }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name.isEmpty ? shown : name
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
    /// Indexes into `Palette.channels` that are not drawn.
    var hidden: Set<Int> = []
    var focused = false
    var smoothingPixels: Double
    /// Unix time of a click-held sample. The line stays there after the pointer leaves.
    var pinnedAt: Double?
    /// Clock for the pinned line. Tests pass a fixed instant.
    var now: Date
    /// Age of the pointer, in seconds, or nil when it has left the plot.
    var onHoverAge: ((Double?) -> Void)?
    /// A click in the plot, with the age of that point.
    var onTogglePin: ((Double) -> Void)?
    @Environment(\.displayScale) private var displayScale
    /// Pointer x while it is over the graph.
    @State private var hoverX: CGFloat?

    /// `hoverX` places the hover line at once, for rendering the graph without a pointer.
    init(bins: [SeriesBin], hidden: Set<Int> = [], focused: Bool = false,
         smoothingPixels: Double = 0, hoverX: CGFloat? = nil, pinnedAt: Double? = nil,
         now: Date = Date(), onHoverAge: ((Double?) -> Void)? = nil,
         onTogglePin: ((Double) -> Void)? = nil) {
        self.bins = bins
        self.hidden = hidden
        self.focused = focused
        self.smoothingPixels = smoothingPixels
        self.pinnedAt = pinnedAt
        self.now = now
        self.onHoverAge = onHoverAge
        self.onTogglePin = onTogglePin
        _hoverX = State(initialValue: hoverX)
    }

    // Weights are indexed by distance from the centre in graph columns.
    static func gaussianWeights(sigma: Double) -> [Double] {
        guard sigma > 0, sigma.isFinite else { return [1] }
        return (0...Int(ceil(3 * sigma))).map { offset in
            let distance = Double(offset) / sigma
            return exp(-0.5 * distance * distance)
        }
    }

    static func columnDurations(count: Int) -> [Double] {
        (0..<count).map { index in
            TimeScale.age(fraction: Double(index) / Double(count))
                - TimeScale.age(fraction: Double(index + 1) / Double(count))
        }
    }

    static func smoothed(_ samples: [Double?], weights: [Double], durations: [Double]) -> [Double?] {
        guard weights.count > 1 else { return samples }
        let normalization = weights[0] + 2 * weights.dropFirst().reduce(0, +)
        var transfers = Array(repeating: 0.0, count: samples.count)
        for index in samples.indices {
            guard let centre = samples[index] else { continue }
            for offset in 1..<weights.count {
                let neighbor = index + offset
                guard samples.indices.contains(neighbor), let value = samples[neighbor] else { break }

                // Exchange equal amounts of elapsed-time area. A shared time span
                // bounds the exchange so both columns stay within their input range.
                let sharedDuration = min(durations[index], durations[neighbor])
                let area = (value - centre) * sharedDuration * weights[offset] / normalization
                transfers[index] += area
                transfers[neighbor] -= area
            }
        }
        return samples.indices.map { index in
            samples[index].map { $0 + transfers[index] / durations[index] }
        }
    }

    /// Vertical inset keeps the 0 and 100 captions inside the rounded clip.
    static func plotRect(_ size: CGSize) -> CGRect {
        CGRect(x: 28, y: 12, width: size.width - 32, height: size.height - 24)
    }

    /// X of the marker. A pin wins over the pointer and stays on that sample as time moves.
    /// Nil when nothing is pinned and the pointer is outside the plot.
    static func markerX(pinnedAt: Double?, hoverX: CGFloat?, plot: CGRect, now: Date) -> CGFloat? {
        guard plot.width > 0 else { return nil }
        if let pinnedAt {
            let age = now.timeIntervalSince1970 - pinnedAt
            return plot.minX + plot.width * CGFloat(TimeScale.fraction(age: age))
        }
        guard let hoverX, hoverX >= plot.minX, hoverX <= plot.maxX else { return nil }
        return hoverX
    }

    var body: some View {
        GeometryReader { geo in
        Canvas { context, size in
            let plot = Self.plotRect(size)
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
            let pixelsPerColumn = Double(max(1, plot.width) * displayScale) / Double(bins.count)
            let weights = Self.gaussianWeights(sigma: smoothingPixels / pixelsPerColumn)
            let durations = weights.count > 1 ? Self.columnDurations(count: bins.count) : []
            // Drawn back to front, so CPU ends on top.
            let values: [(SeriesBin) -> Double?] = [
                { $0.cpu }, { $0.gpu }, { $0.net }, { $0.disk }, { $0.mem }, { $0.internalDiskUsed },
                { $0.externalDiskIO }, { $0.externalDiskUsed },
            ]
            for channel in values.indices.reversed() where !hidden.contains(channel) {
                let color = Palette.colors[channel]
                var path = Path()
                var drawing = false
                let channelValues = bins.map { $0.isEmpty ? nil : values[channel]($0) }
                let curve = Self.smoothed(channelValues, weights: weights, durations: durations)
                for index in curve.indices {
                    let x = plot.minX + plot.width * (CGFloat(index) + 0.5) / CGFloat(curve.count)
                    guard let value = curve[index] else {
                        drawing = false
                        continue
                    }
                    let y = plot.maxY - plot.height * min(100, max(0, value)) / 100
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
            let markerX = Self.markerX(pinnedAt: pinnedAt, hoverX: hoverX, plot: plot, now: now)
            if let markerX {
                var line = Path()
                line.move(to: CGPoint(x: markerX, y: plot.minY))
                line.addLine(to: CGPoint(x: markerX, y: plot.maxY))
                context.stroke(line, with: .color(.primary.opacity(pinnedAt == nil ? 0.6 : 1)),
                               lineWidth: pinnedAt == nil ? 1 : 2)
                let age = pinnedAt.map { now.timeIntervalSince1970 - $0 }
                    ?? TimeScale.age(fraction: Double((markerX - plot.minX) / plot.width))
                let caption = context.resolve(
                    Text(HoverCaption.text(age: age, now: now))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.primary)
                )
                let textSize = caption.measure(in: CGSize(width: plot.width, height: plot.height))
                let pad: CGFloat = 3
                // The caption sits beside the line on whichever side has room.
                let onRight = markerX + 4 + textSize.width + 2 * pad <= plot.maxX
                let box = CGRect(
                    x: onRight ? markerX + 4 : markerX - 4 - textSize.width - 2 * pad,
                    y: plot.minY + 2,
                    width: textSize.width + 2 * pad,
                    height: textSize.height + 2 * pad
                )
                context.fill(Path(roundedRect: box, cornerRadius: 4), with: .color(Color(nsColor: .windowBackgroundColor).opacity(0.9)))
                context.draw(caption, at: CGPoint(x: box.minX + pad, y: box.minY + pad), anchor: .topLeading)
            }
        }
        .contentShape(Rectangle())
        .onContinuousHover { phase in
            // Always reported. The model drops these while a click is holding a sample, including a
            // leave that arrives before this view has redrawn an unpin.
            let plot = Self.plotRect(geo.size)
            switch phase {
            case .active(let location):
                let inside = plot.width > 0 && location.x >= plot.minX && location.x <= plot.maxX
                if pinnedAt == nil { hoverX = location.x }
                onHoverAge?(inside ? TimeScale.age(fraction: Double((location.x - plot.minX) / plot.width)) : nil)
            case .ended:
                hoverX = nil
                onHoverAge?(nil)
            }
        }
        .pinControl(enabled: onTogglePin != nil, pinned: pinnedAt != nil) { location in
            let plot = Self.plotRect(geo.size)
            let x = location.x
            guard plot.width > 0, x >= plot.minX, x <= plot.maxX else { return }
            hoverX = x
            onTogglePin?(TimeScale.age(fraction: Double((x - plot.minX) / plot.width)))
        }
        .background(focused ? Color.accentColor.opacity(0.08) : Palette.graphBackground)
        .clipShape(RoundedRectangle(cornerRadius: 8))
        }
    }
}

private extension View {
    /// A click inside a graph that asked for one toggles the held sample.
    @ViewBuilder func pinControl(enabled: Bool, pinned: Bool, onTap: @escaping (CGPoint) -> Void) -> some View {
        if enabled {
            simultaneousGesture(SpatialTapGesture().onEnded { onTap($0.location) })
                .help(pinned ? "Click again to follow the present" : "Click to pin this moment")
        } else {
            self
        }
    }
}
