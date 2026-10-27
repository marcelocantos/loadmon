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
        popover.contentSize = NSSize(width: Panel.width, height: Panel.base)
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
        popover?.contentSize = NSSize(width: Panel.width, height: Panel.height(focused: model.focus != nil))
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
    /// History of the selected process. Empty when the system graph is the only one.
    @Published var focusBins: [SeriesBin] = []
    @Published var status = "Measuring…"
    @Published var installError: String?
    @Published var installing = false
    /// The installed LaunchDaemon, not the latest sample's root bit. That bit flips
    /// while the menu-bar app and loadmond both write, which flickered the banner.
    @Published var rootHelperRunning = false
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

    var onChange: (() -> Void)?
    private var store: Store?
    private var collector: Collector?
    private let writerLock = WriterLock()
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
    private var loadedDisk: Set<String> = []
    private var hiddenDisk: [String: [DirectoryProblem]] = [:]
    private var diskChildFetches: Set<String> = []
    private var treeEvery = 5
    private var diskEvery = 5
    private var nextTreeAt = 0.0
    private var nextDiskAt = 0.0
    private var diskMeasuredAt = -1.0
    /// A database read is in flight. The main thread does not wait for it.
    private var probeInFlight = false

    func open() throws {
        guard let home = LoadmonPaths.homeDirectory() else {
            throw StoreError.open("no home directory")
        }
        store = try Store(path: LoadmonPaths.databasePath(home: home))
    }

    func refresh() {
        let now = Date().timeIntervalSince1970
        // The tree does not wait on the database. A click schedules it before any sample read.
        if detail, now >= nextTreeAt {
            refreshProcessTree()
        }
        if diskWanted, detail, now >= nextDiskAt {
            refreshDiskTree()
        }
        if detail {
            collector?.setDetail(true)
            touchDetailFlag()
        }
        guard let store, !probeInFlight else { return }
        probeInFlight = true
        historyTick += 1
        let wantSample = historyTick % max(1, Int(TimeScale.interval.rounded())) == 1 || reading == nil
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let helper = RootHelper.isRunning()
            let writerLive = store.rootWriterIsLive(at: now)
            var sample: LatestReading?
            if wantSample, var latest = store.systemPulse().reading {
                if let mean = store.average(from: latest.tick.ts - TimeScale.interval, to: latest.tick.ts) {
                    latest.tick.cpu = mean.cpu
                    latest.tick.gpu = mean.gpu
                    latest.tick.net = mean.net
                    latest.tick.disk = mean.disk
                }
                sample = latest
            }
            DispatchQueue.main.async {
                guard let self else { return }
                self.probeInFlight = false
                self.applyProbe(helper: helper, writerLive: writerLive, sample: sample)
            }
        }
    }

    /// The supervised API and the root helper each hold the writer lock while
    /// they collect. This app writes only when neither of them is doing it.
    private func applyProbe(helper: Bool, writerLive: Bool, sample: LatestReading?) {
        rootHelperRunning = helper
        let yieldToRoot = helper || writerLive
        if yieldToRoot {
            if collector != nil {
                collector?.stop()
                collector = nil
            }
            writerLock.release()
        } else if collector == nil, let store {
            let lockPath = LoadmonPaths.writerLock(database: store.path)
            if writerLock.tryAcquire(path: lockPath) {
                let collector = Collector(store: store)
                collector.start()
                self.collector = collector
            }
        }
        if let sample {
            reading = sample
            values = [sample.tick.cpu, sample.tick.gpu, sample.tick.net, sample.tick.disk]
            status = ""
            refreshHistory()
        }
        onChange?()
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchProcessTree(pid: nil, hidden: false, limit: limit)
            let seconds = Date().timeIntervalSince(started)
            DispatchQueue.main.async {
                guard let self else { return }
                self.treeFetch = false
                if self.processHold {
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchProcessTree(pid: pid, hidden: hidden, limit: limit)
            DispatchQueue.main.async {
                guard let self else { return }
                self.childFetches.remove(key)
                guard let fetched else { return }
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

    private static func fetchProcessTree(pid: Int32?, hidden: Bool, limit: Int) -> ProcessFetch? {
        var address = "http://127.0.0.1:18746/v1/processes/tree?cutoff=1&depth=1&limit=\(limit)"
        if let pid { address += "&pid=\(pid)" }
        if hidden { address += "&hidden=1" }
        guard let url = URL(string: address) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.httpMethod = "GET"
        let done = DispatchSemaphore(value: 0)
        var body: Data?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            body = data
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + 2) == .success, let body,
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchDiskTree(path: path, depth: hidden ? 1 : 2, hidden: hidden)
            DispatchQueue.main.async {
                guard let self else { return }
                self.diskChildFetches.remove(key)
                guard let node = fetched?.tree else { return }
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
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let fetched = Self.fetchDiskTree(path: nil, depth: 1, hidden: false)
            DispatchQueue.main.async {
                guard let self else { return }
                self.diskFetch = false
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

    private static func fetchDiskTree(path: String?, depth: Int, hidden: Bool) -> DiskFetch? {
        var items = [
            URLQueryItem(name: "depth", value: String(depth)),
        ]
        if hidden { items.append(URLQueryItem(name: "hidden", value: "1")) }
        if let path { items.append(URLQueryItem(name: "path", value: path)) }
        var components = URLComponents(string: "http://127.0.0.1:18746/v1/directories/problems")
        components?.queryItems = items
        guard let url = components?.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 2)
        request.httpMethod = "GET"
        let done = DispatchSemaphore(value: 0)
        var body: Data?
        URLSession.shared.dataTask(with: request) { data, _, _ in
            body = data
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + 2) == .success, let body,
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
        guard let store else { return }
        historyGeneration += 1
        let generation = historyGeneration
        let now = Date().timeIntervalSince1970
        let focusID = focus?.id
        let sparkIDs = detail ? processIdentifiers(in: processTree, limit: 24) : []
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let bins = store.bins(now: now, columns: TimeScale.columns)
            let focused = focusID.map { store.seriesBins(id: $0, now: now, columns: TimeScale.columns) } ?? []
            var sparks: [Data: [SeriesBin]] = [:]
            for id in sparkIDs {
                sparks[id] = store.seriesBins(id: id, now: now, columns: 48)
            }
            DispatchQueue.main.async {
                guard let self, self.historyGeneration == generation else { return }
                self.bins = bins
                self.focusBins = focused
                self.sparklines = sparks
            }
        }
    }

    func setDetail(_ enabled: Bool) {
        detail = enabled
        collector?.setDetail(enabled)
        touchDetailFlag()
        if enabled {
            nextTreeAt = 0
            nextDiskAt = 0
            refreshProcessTree()
            if diskWanted { refreshDiskTree() }
        }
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

private enum BoardTab: Hashable {
    case processes
    case disk
}

struct Dashboard: View {
    @ObservedObject var model: DashboardModel
    @State private var tab = BoardTab.processes

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            graph
            if !model.rootHelperRunning {
                rootBanner
            }
            Picker("Section", selection: $tab) {
                Text("Processes").tag(BoardTab.processes)
                Text("Disk use").tag(BoardTab.disk)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .onChange(of: tab) { _, next in
                if next == .disk { model.watchDisk() }
            }
            ScrollView {
                Group {
                    if tab == .processes {
                        processSection
                    } else {
                        diskSection
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            footer
        }
        .padding(16)
        .frame(width: Panel.width, height: Panel.height(focused: model.focus != nil), alignment: .topLeading)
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
            HStack(spacing: 14) {
                ForEach(Array(Palette.channels.enumerated()), id: \.offset) { index, channel in
                    HStack(spacing: 4) {
                        Circle().fill(Palette.colors[index]).frame(width: 8, height: 8)
                        Text(channel.name).font(.caption)
                        Text(legendPercent(index))
                            .font(.caption.monospacedDigit())
                    }
                }
            }
            HistoryGraph(bins: model.bins, showsDisk: true)
                .frame(height: 200)
            timeAxis
            if let tick = model.reading?.tick {
                Text("Net \(RateFormat.bytesPerSecond(tick.netBytesPerSec)) of the link · Disk \(RateFormat.bytesPerSecond(tick.diskBytesPerSec)) on \(tick.diskDevice)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let focus = model.focus {
                processGraph(focus)
            }
        }
    }

    private func processGraph(_ focus: ProcessFocus) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Text("Process")
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(Capsule().fill(Color.accentColor.opacity(0.22)))
                Text(focus.name).lineLimit(1)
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
                        Text(focusPercent(focus, index))
                            .font(.caption.monospacedDigit())
                    }
                }
            }
            HistoryGraph(bins: model.focusBins, showsDisk: false, focused: true)
                .frame(height: 150)
            timeAxis
            Text("CPU, GPU, and network for this process. Select the row again to close this graph.")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .padding(.top, 8)
    }

    private func legendPercent(_ index: Int) -> String {
        model.reading.map { RateFormat.percent(value($0.tick, index)) } ?? "—"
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

    private var rootBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Other users' processes, and the disk census, need the root collector.")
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

    private func value(_ tick: Tick, _ index: Int) -> Double {
        switch index {
        case 0: return tick.cpu
        case 1: return tick.gpu
        case 2: return tick.net
        default: return tick.disk
        }
    }
}

private enum TreeIndent {
    static let step: CGFloat = 16
}

private enum Panel {
    static let width: CGFloat = 560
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
                        Text(node.name).lineLimit(1)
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
