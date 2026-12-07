// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Log age axis. The right edge is `recentAge` seconds ago and the left edge is `distantAge`.
public enum TimeScale {
    /// Stored sample and the finest graph step. Finer than this is not drawn.
    public static let interval: Double = 5
    public static let recentAge: Double = interval
    public static let distantAge: Double = 7 * 24 * 60 * 60
    public static let columns = 320

    public static var logSpan: Double { log(distantAge / recentAge) }

    /// 0 at the distant edge, 1 at the recent edge.
    public static func fraction(age: Double) -> Double {
        let clamped = min(max(age, recentAge), distantAge)
        return 1 - log(clamped / recentAge) / logSpan
    }

    public static func age(fraction: Double) -> Double {
        let f = min(max(fraction, 0), 1)
        return recentAge * exp((1 - f) * logSpan)
    }

    /// One grid step, used from the previous boundary up to `until`.
    /// `label` is the caption at that boundary. Interior lines of the step are unlabeled.
    private struct GridBand {
        var step: Int
        var until: Int
        var label: String
    }

    /// Recent to old. Each band draws every multiple of its step, then the next band
    /// takes over at `until`. Labels sit on those handoffs, the 5s edge, and
    /// 15s, 30s, and 5m, where a band would otherwise be a long unlabeled stretch.
    private static let extraLabels: [Int: String] = [
        15: "15s",
        30: "30s",
        5 * 60: "5m",
    ]

    private static let bands: [GridBand] = [
        GridBand(step: 5, until: 60, label: "1m"),
        GridBand(step: 60, until: 10 * 60, label: "10m"),
        GridBand(step: 10 * 60, until: 60 * 60, label: "1h"),
        GridBand(step: 60 * 60, until: 6 * 60 * 60, label: "6h"),
        GridBand(step: 6 * 60 * 60, until: 24 * 60 * 60, label: "1d"),
        GridBand(step: 24 * 60 * 60, until: 7 * 24 * 60 * 60, label: "7d"),
    ]

    /// Vertical grid, old to recent.
    public static let ticks: [AxisTick] = {
        var marks: [(Int, String?)] = [(Int(recentAge), "5s")]
        var cursor = Int(recentAge)
        for band in bands {
            var age = cursor + band.step
            while age < band.until {
                marks.append((age, extraLabels[age]))
                age += band.step
            }
            marks.append((band.until, band.label))
            cursor = band.until
        }
        return marks.reversed().map {
            AxisTick(age: Double($0.0), label: $0.1, fraction: fraction(age: Double($0.0)))
        }
    }()
}

/// The caption beside the graph's hover line: how long ago that point is, and when it was.
public enum HoverCaption {
    /// Age to the precision a log axis can resolve: seconds under a minute, minutes and
    /// seconds under an hour, hours and minutes under a day, then days and hours.
    public static func age(_ seconds: Double) -> String {
        let s = max(0, Int(seconds.rounded()))
        let minute = 60, hour = 60 * minute, day = 24 * hour
        if s < minute { return "\(s)s ago" }
        if s < hour { return s % minute == 0 ? "\(s / minute)m ago" : "\(s / minute)m \(s % minute)s ago" }
        if s < day {
            let m = (s % hour) / minute
            return m == 0 ? "\(s / hour)h ago" : "\(s / hour)h \(m)m ago"
        }
        let h = (s % day) / hour
        return h == 0 ? "\(s / day)d ago" : "\(s / day)d \(h)h ago"
    }

    /// Wall-clock time of the point: with seconds while they mean something (under an
    /// hour back), and with the weekday once the point is on another day.
    public static func time(age seconds: Double, now: Date, calendar: Calendar = .current) -> String {
        let at = now.addingTimeInterval(-max(0, seconds))
        let formatter = DateFormatter()
        formatter.calendar = calendar
        formatter.timeZone = calendar.timeZone
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let clock = seconds < 60 * 60 ? "HH:mm:ss" : "HH:mm"
        formatter.dateFormat = calendar.isDate(at, inSameDayAs: now) ? clock : "EEE " + clock
        return formatter.string(from: at)
    }

    public static func text(age seconds: Double, now: Date, calendar: Calendar = .current) -> String {
        "\(age(seconds)) · \(time(age: seconds, now: now, calendar: calendar))"
    }
}

public enum DemandScore {
    /// Euclidean norm of the three percentages, divided by sqrt(3).
    ///
    /// Each input is already a percent of machine capacity. Dividing by sqrt(3)
    /// puts a process that is saturated on all three at 100. A process saturated
    /// on one dimension scores about 57.7, which still outranks a process sitting
    /// at 40 on all three (score 40). Equal weights: none of CPU, GPU, or network
    /// is treated as the "real" load.
    public static func process(cpu: Double, gpu: Double, net: Double) -> Double {
        let c = max(0, cpu)
        let g = max(0, gpu)
        let n = max(0, net)
        return ((c * c + g * g + n * n) / 3).squareRoot()
    }
}

/// One row of the popover forest. `other` stands in for siblings that were drawn
/// above something heavier and so were left out as a group.
public enum ProcessLine: Equatable, Sendable {
    case node(ProcessNode, children: [ProcessLine])
    /// Siblings left out because a heavier row sits below them, in their original order.
    case other([ProcessNode])

    public var id: String {
        switch self {
        case .node(let node, _):
            return "pid-\(node.pid)"
        case .other(let nodes):
            return "other-\(nodes.map { String($0.pid) }.joined(separator: ","))"
        }
    }
}

/// One process in the ranked tree. `cpu`, `gpu`, `net`, and `score` include descendants.
public struct ProcessNode: Equatable, Sendable {
    public var pid: Int32
    public var ppid: Int32
    public var name: String
    public var id: Data
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var score: Double
    public var ownCPU: Double
    public var ownGPU: Double
    public var ownNet: Double
    public var share: Double
    public var children: [ProcessNode]
    /// Children that exist but were not included in this view of the tree.
    public var omitted: Int

    public init(
        pid: Int32,
        ppid: Int32,
        name: String,
        id: Data,
        cpu: Double,
        gpu: Double,
        net: Double,
        score: Double,
        ownCPU: Double,
        ownGPU: Double,
        ownNet: Double,
        share: Double,
        children: [ProcessNode],
        omitted: Int = 0
    ) {
        self.pid = pid
        self.ppid = ppid
        self.name = name
        self.id = id
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.score = score
        self.ownCPU = ownCPU
        self.ownGPU = ownGPU
        self.ownNet = ownNet
        self.share = share
        self.children = children
        self.omitted = omitted
    }
}

/// Every process the last sweep saw. The sweep updates own metrics, then each
/// node adds its total (itself plus its children) into its parent, leaves first.
/// Readers take `snapshot()` and do not walk the kernel or add the totals again.
public final class RunningTree: @unchecked Sendable {
    private struct Slot {
        var pid: Int32
        var ppid: Int32
        var name: String
        var id: Data
        var ownCPU: Double
        var ownGPU: Double
        var ownNet: Double
        var cpu: Double
        var gpu: Double
        var net: Double
        var score: Double
        var children: [Int32]
    }

    private var slots: [Int32: Slot] = [:]
    private var published: [ProcessNode] = []
    private let lock = NSLock()

    public init() {}

    public func update(_ loads: [ProcessDemand]) {
        var seen = Set<Int32>()
        for load in loads where load.pid > 0 {
            seen.insert(load.pid)
            let ppid = !load.independentRoot && load.ppid > 0 && load.ppid != load.pid ? load.ppid : 0
            var slot = slots[load.pid] ?? Slot(
                pid: load.pid,
                ppid: ppid,
                name: load.name,
                id: load.id,
                ownCPU: 0,
                ownGPU: 0,
                ownNet: 0,
                cpu: 0,
                gpu: 0,
                net: 0,
                score: 0,
                children: []
            )
            slot.ppid = ppid
            slot.name = load.name
            if !load.id.isEmpty { slot.id = load.id }
            slot.ownCPU = load.cpu
            slot.ownGPU = load.gpu
            slot.ownNet = load.net
            slots[load.pid] = slot
        }
        for pid in slots.keys where !seen.contains(pid) {
            slots.removeValue(forKey: pid)
        }
        relink()
        aggregate()
        let forest = freeze()
        lock.lock()
        published = forest
        lock.unlock()
    }

    public func snapshot() -> [ProcessNode] {
        lock.lock()
        defer { lock.unlock() }
        return published
    }

    private func relink() {
        for pid in slots.keys {
            slots[pid]!.children = []
        }
        for pid in slots.keys {
            let parent = slots[pid]!.ppid
            guard parent > 0, slots[parent] != nil else { continue }
            slots[parent]!.children.append(pid)
        }
        var reachable = Set<Int32>()
        func mark(_ pid: Int32) {
            guard reachable.insert(pid).inserted else { return }
            for child in slots[pid]?.children ?? [] { mark(child) }
        }
        for pid in slots.keys where slots[pid]!.ppid == 0 || slots[slots[pid]!.ppid] == nil {
            mark(pid)
        }
        for pid in slots.keys.sorted() where !reachable.contains(pid) {
            let parent = slots[pid]!.ppid
            if slots[parent] != nil {
                slots[parent]!.children.removeAll { $0 == pid }
            }
            slots[pid]!.ppid = 0
            mark(pid)
        }
    }

    /// Children finish first. A parent total is its own load plus each child's total.
    private func aggregate() {
        var done = Set<Int32>()
        func visit(_ pid: Int32) {
            guard done.insert(pid).inserted else { return }
            var cpu = max(0, slots[pid]!.ownCPU)
            var gpu = max(0, slots[pid]!.ownGPU)
            var net = max(0, slots[pid]!.ownNet)
            for child in slots[pid]!.children {
                visit(child)
                cpu += slots[child]!.cpu
                gpu += slots[child]!.gpu
                net += slots[child]!.net
            }
            slots[pid]!.cpu = cpu
            slots[pid]!.gpu = gpu
            slots[pid]!.net = net
            slots[pid]!.score = DemandScore.process(cpu: cpu, gpu: gpu, net: net)
        }
        for pid in slots.keys { visit(pid) }
    }

    private func freeze() -> [ProcessNode] {
        func heavier(_ lhs: Int32, _ rhs: Int32) -> Bool {
            let left = slots[lhs]!.score
            let right = slots[rhs]!.score
            if left == right { return lhs < rhs }
            return left > right
        }
        func node(_ pid: Int32, level: Double) -> ProcessNode {
            let slot = slots[pid]!
            let ordered = slot.children.sorted(by: heavier)
            let childLevel = ordered.reduce(0) { $0 + slots[$1]!.score }
            return ProcessNode(
                pid: slot.pid,
                ppid: slot.ppid,
                name: slot.name,
                id: slot.id,
                cpu: slot.cpu,
                gpu: slot.gpu,
                net: slot.net,
                score: slot.score,
                ownCPU: max(0, slot.ownCPU),
                ownGPU: max(0, slot.ownGPU),
                ownNet: max(0, slot.ownNet),
                share: level > 0 ? slot.score / level : 0,
                children: ordered.map { node($0, level: childLevel) }
            )
        }
        let roots = slots.keys.filter { slots[$0]!.ppid == 0 || slots[slots[$0]!.ppid] == nil }
        let level = roots.reduce(0) { $0 + slots[$1]!.score }
        return roots.sorted(by: heavier).map { node($0, level: level) }
    }
}

public enum ProcessRanker {
    /// Same sibling cut as the directory trees.
    public static let cutoff = DirectoryRanker.problemCutoff
    public static let maxRows = DirectoryRanker.maxRows
    /// Parent walks stop here. A longer chain is treated as a cycle.
    static let maxChain = 64

    /// The sweep already stored each total. This only hides the lighter siblings.
    public static func clip(_ nodes: [ProcessNode], cutoff: Double) -> [ProcessNode] {
        let ordered = nodes.sorted { lhs, rhs in
            if lhs.score == rhs.score { return lhs.pid < rhs.pid }
            return lhs.score > rhs.score
        }
        let pool = cutoff >= 1 ? ordered : ordered.filter { $0.score > 0 }
        let level = pool.reduce(0) { $0 + $1.score }
        var chosen: [ProcessNode] = []
        var covered = 0.0
        for node in pool {
            chosen.append(node)
            covered += node.score
            if cutoff < 1, level > 0, covered >= cutoff * level { break }
        }
        return chosen.map { node in
            var copy = node
            copy.children = clip(node.children, cutoff: cutoff)
            return copy
        }
    }

    /// Keeps the heaviest `childLimit` nodes at this level and stops after `depth` levels.
    /// `omitted` on a node is how many of its own children were not included. Depth 1 keeps
    /// the nodes and none of their children.
    public static func window(_ nodes: [ProcessNode], depth: Int, childLimit: Int) -> [ProcessNode] {
        let kept = Array(nodes.prefix(max(0, childLimit)))
        if depth <= 1 {
            return kept.map { node in
                var copy = node
                copy.omitted = node.children.count
                copy.children = []
                return copy
            }
        }
        return kept.map { node in
            var copy = node
            copy.children = window(node.children, depth: depth - 1, childLimit: childLimit)
            copy.omitted = node.children.count - copy.children.count
            return copy
        }
    }

    /// Drops any node that would sit above a node with a higher score, in preorder
    /// across the whole forest. Hidden siblings become one `other` at the end of
    /// the ones that remain. A node's own descendants cannot outscore it, so a
    /// parent stays and the quieter children are the ones that fold away.
    public static func visible(_ nodes: [ProcessNode]) -> [ProcessLine] {
        fold(nodes, maxAfter: 0).rows
    }

    private static func fold(_ nodes: [ProcessNode], maxAfter: Double) -> (rows: [ProcessLine], peak: Double) {
        var maxBelow = maxAfter
        var peak = 0.0
        var hidden: [ProcessNode] = []
        var stack: [ProcessLine] = []
        for node in nodes.reversed() {
            let nested = fold(node.children, maxAfter: maxBelow)
            let below = max(maxBelow, nested.peak)
            if below > node.score {
                hidden.append(node)
            } else {
                stack.append(.node(node, children: nested.rows))
            }
            peak = max(peak, node.score, nested.peak)
            maxBelow = max(below, node.score)
        }
        var rows = Array(stack.reversed())
        if !hidden.isEmpty {
            rows.append(.other(Array(hidden.reversed())))
        }
        return (rows, peak)
    }

    /// One level of `nodes`. Each returned node has an empty `children` and `omitted`
    /// set to how many children it has. A node is left out when a later row, anywhere
    /// below it, has a higher score. `hiddenOnly` returns those left-out nodes instead.
    public static func oneLevel(
        _ nodes: [ProcessNode],
        maxAfter: Double,
        hiddenOnly: Bool
    ) -> (shown: [ProcessNode], omitted: Int) {
        var maxBelow = maxAfter
        var hidden: [ProcessNode] = []
        var shown: [ProcessNode] = []
        for node in nodes.reversed() {
            let below = max(maxBelow, scorePeak(node.children))
            var copy = node
            copy.omitted = node.children.count
            copy.children = []
            if below > node.score {
                hidden.append(copy)
            } else {
                shown.append(copy)
            }
            maxBelow = max(below, node.score)
        }
        if hiddenOnly {
            return (Array(hidden.reversed()), 0)
        }
        return (Array(shown.reversed()), hidden.count)
    }

    /// Direct children of `pid`, one level deep. Nil when that pid is not in the forest.
    public static func children(of pid: Int32, in nodes: [ProcessNode], hiddenOnly: Bool) -> (shown: [ProcessNode], omitted: Int)? {
        guard let located = locate(pid, in: nodes, maxAfter: 0) else { return nil }
        return oneLevel(located.node.children, maxAfter: located.after, hiddenOnly: hiddenOnly)
    }

    private static func locate(_ pid: Int32, in nodes: [ProcessNode], maxAfter: Double) -> (node: ProcessNode, after: Double)? {
        var maxBelow = maxAfter
        var hit: (node: ProcessNode, after: Double)?
        for node in nodes.reversed() {
            if node.pid == pid {
                hit = (node, maxBelow)
            }
            if let nested = locate(pid, in: node.children, maxAfter: maxBelow) {
                hit = nested
            }
            maxBelow = max(maxBelow, node.score, scorePeak(node.children))
        }
        return hit
    }

    private static func scorePeak(_ nodes: [ProcessNode]) -> Double {
        var best = 0.0
        for node in nodes {
            best = max(best, node.score, scorePeak(node.children))
        }
        return best
    }

    /// Own-load rows become a forest. `cpu` on each input is that process alone.
    /// Children are ordered by cumulative score and kept until they cover `cutoff`.
    public static func tree(_ loads: [ProcessDemand], cutoff: Double = cutoff) -> [ProcessNode] {
        let members = link(loads)
        guard !members.isEmpty else { return [] }
        let scores = rollup(members)
        let roots = members.keys
            .filter { parent in
                let ppid = members[parent]!.ppid
                return ppid == 0 || members[ppid] == nil
            }
            .sorted { compare($0, $1, scores: scores) }
        return prune(pids: roots, members: members, scores: scores, cutoff: cutoff, depth: 0)
    }

    /// Preorder rows for the popover. `limit` stops the list; the parent score still includes the omitted children.
    public static func rows(_ loads: [ProcessDemand], cutoff: Double = cutoff, limit: Int = maxRows) -> [ProcessDemand] {
        var flat: [ProcessDemand] = []
        flatten(tree(loads, cutoff: cutoff), depth: 0, limit: limit, into: &flat)
        return flat
    }

    private struct Linked {
        var load: ProcessDemand
        var ppid: Int32
        var children: [Int32]
    }

    private struct Rolled {
        var cpu: Double
        var gpu: Double
        var net: Double
        var score: Double
    }

    private static func link(_ loads: [ProcessDemand]) -> [Int32: Linked] {
        var members: [Int32: Linked] = [:]
        for load in loads where load.pid > 0 {
            let own = load.cpu + load.gpu + load.net
            if let existing = members[load.pid] {
                let previous = existing.load.cpu + existing.load.gpu + existing.load.net
                if own < previous { continue }
            }
            let ppid = load.ppid > 0 && load.ppid != load.pid ? load.ppid : 0
            members[load.pid] = Linked(load: load, ppid: ppid, children: [])
        }
        for pid in Array(members.keys) {
            let parent = members[pid]!.ppid
            guard parent > 0, members[parent] != nil else { continue }
            members[parent]!.children.append(pid)
        }
        breakCycles(in: &members)
        return members
    }

    /// A process whose parent chain loops back is shown at the top instead of disappearing.
    private static func breakCycles(in members: inout [Int32: Linked]) {
        var reachable = Set<Int32>()
        func mark(_ pid: Int32) {
            guard reachable.insert(pid).inserted else { return }
            for child in members[pid]?.children ?? [] {
                mark(child)
            }
        }
        for pid in members.keys where members[pid]!.ppid == 0 || members[members[pid]!.ppid] == nil {
            mark(pid)
        }
        var leftover = members.keys.filter { !reachable.contains($0) }.sorted()
        while let start = leftover.first {
            var path: [Int32] = []
            var index: [Int32: Int] = [:]
            var pid = start
            var steps = 0
            while steps < maxChain {
                steps += 1
                if reachable.contains(pid) { break }
                if let at = index[pid] {
                    let cut = path[at...].min() ?? pid
                    let parent = members[cut]!.ppid
                    if members[parent] != nil {
                        members[parent]!.children.removeAll { $0 == cut }
                    }
                    members[cut]!.ppid = 0
                    mark(cut)
                    break
                }
                index[pid] = path.count
                path.append(pid)
                let parent = members[pid]!.ppid
                guard parent > 0, members[parent] != nil else {
                    mark(pid)
                    break
                }
                pid = parent
            }
            if steps >= maxChain, !reachable.contains(start) {
                members[start]!.ppid = 0
                mark(start)
            }
            leftover = members.keys.filter { !reachable.contains($0) }.sorted()
        }
    }

    private static func rollup(_ members: [Int32: Linked]) -> [Int32: Rolled] {
        var scores: [Int32: Rolled] = [:]
        var visiting = Set<Int32>()
        func visit(_ pid: Int32) -> Rolled {
            if let done = scores[pid] { return done }
            if !visiting.insert(pid).inserted {
                return Rolled(cpu: 0, gpu: 0, net: 0, score: 0)
            }
            let own = members[pid]!.load
            var cpu = max(0, own.cpu)
            var gpu = max(0, own.gpu)
            var net = max(0, own.net)
            for child in members[pid]!.children where !visiting.contains(child) {
                let sub = visit(child)
                cpu += sub.cpu
                gpu += sub.gpu
                net += sub.net
            }
            let rolled = Rolled(cpu: cpu, gpu: gpu, net: net, score: DemandScore.process(cpu: cpu, gpu: gpu, net: net))
            scores[pid] = rolled
            visiting.remove(pid)
            return rolled
        }
        for pid in members.keys {
            _ = visit(pid)
        }
        return scores
    }

    private static func compare(_ lhs: Int32, _ rhs: Int32, scores: [Int32: Rolled]) -> Bool {
        let left = scores[lhs]?.score ?? 0
        let right = scores[rhs]?.score ?? 0
        if left == right { return lhs < rhs }
        return left > right
    }

    private static func prune(
        pids: [Int32],
        members: [Int32: Linked],
        scores: [Int32: Rolled],
        cutoff: Double,
        depth: Int
    ) -> [ProcessNode] {
        let ordered = pids
            .filter { (scores[$0]?.score ?? 0) > 0 }
            .sorted { compare($0, $1, scores: scores) }
        let level = ordered.reduce(0) { $0 + (scores[$1]?.score ?? 0) }
        var chosen: [Int32] = []
        var covered = 0.0
        for pid in ordered {
            chosen.append(pid)
            covered += scores[pid]?.score ?? 0
            if level == 0 || covered >= cutoff * level { break }
        }
        let nodes = chosen.map { pid -> ProcessNode in
            let load = members[pid]!.load
            let rolled = scores[pid]!
            let childShareLevel = members[pid]!.children
            let below = depth + 1 < maxChain
                ? prune(pids: childShareLevel, members: members, scores: scores, cutoff: cutoff, depth: depth + 1)
                : []
            let share = level > 0 ? rolled.score / level : 0
            return ProcessNode(
                pid: pid,
                ppid: members[pid]!.ppid,
                name: load.name,
                id: load.id,
                cpu: rolled.cpu,
                gpu: rolled.gpu,
                net: rolled.net,
                score: rolled.score,
                ownCPU: max(0, load.cpu),
                ownGPU: max(0, load.gpu),
                ownNet: max(0, load.net),
                share: share,
                children: below
            )
        }
        return nodes
    }

    private static func flatten(_ nodes: [ProcessNode], depth: Int, limit: Int, into rows: inout [ProcessDemand]) {
        for node in nodes {
            if rows.count >= limit { return }
            rows.append(
                ProcessDemand(
                    pid: node.pid,
                    name: node.name,
                    cpu: node.cpu,
                    gpu: node.gpu,
                    net: node.net,
                    score: node.score,
                    id: node.id,
                    ppid: node.ppid,
                    depth: depth,
                    ownCPU: node.ownCPU,
                    ownGPU: node.ownGPU,
                    ownNet: node.ownNet,
                    share: node.share
                )
            )
            flatten(node.children, depth: depth + 1, limit: limit, into: &rows)
        }
    }
}

public enum PathCanon {
    /// Parent directory of a file path on the main volume, or nil when the path
    /// is another volume, a device node, or the volume root itself.
    public static func directory(ofFilePath raw: String) -> (directory: String, file: String)? {
        var path = raw
        let dataPrefix = "/System/Volumes/Data"
        if path == dataPrefix { return nil }
        if path.hasPrefix(dataPrefix + "/") {
            path = String(path.dropFirst(dataPrefix.count))
        }
        if path.hasPrefix("/private/var/") || path == "/private/var" {
            path = "/var" + path.dropFirst("/private/var".count)
        } else if path.hasPrefix("/private/tmp/") || path == "/private/tmp" {
            path = "/tmp" + path.dropFirst("/private/tmp".count)
        } else if path.hasPrefix("/private/etc/") || path == "/private/etc" {
            path = "/etc" + path.dropFirst("/private/etc".count)
        }
        guard path.hasPrefix("/"), !path.hasPrefix("/dev/"), !path.hasPrefix("/Volumes/") else {
            return nil
        }
        guard path != "/" else { return nil }
        let url = URL(fileURLWithPath: path)
        let file = url.lastPathComponent
        let parent = url.deletingLastPathComponent().path
        guard !file.isEmpty, parent.hasPrefix("/") else { return nil }
        return (parent, file)
    }
}

public enum FsUsageLine {
    public static func parse(_ line: String) -> (bytes: UInt64, path: String)? {
        guard let regex = parser else { return nil }
        guard let match = regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) else {
            return nil
        }
        guard let bytesRange = Range(match.range(at: 1), in: line),
              let pathRange = Range(match.range(at: 2), in: line),
              let bytes = UInt64(line[bytesRange], radix: 16),
              bytes > 0
        else { return nil }
        let path = String(line[pathRange])
        guard path.hasPrefix("/") else { return nil }
        return (bytes, path)
    }

    private static let parser: NSRegularExpression? = {
        // Wide fs_usage rows end the pathname at the elapsed-time column (`0.000234 W`).
        // The pathname may contain spaces, so the elapsed time is the anchor.
        try? NSRegularExpression(pattern: #"B=0x([0-9A-Fa-f]+)\s+(/.*?)\s+\d+\.\d{3,}\s"#)
    }()
}

public enum DirectoryRanker {
    /// Agent-facing trees keep children until they cover this share of the level.
    public static let problemCutoff = 0.6
    /// Hottest child must hold at least this share of its parent before we drill in.
    /// Below it, the parent is the demand: a wide forest of small leaves.
    public static let dominance = 0.25
    /// While drilling, ignore children smaller than this share of the parent.
    public static let childFloor = 0.08
    public static let maxDepth = 8
    public static let maxRows = 12
    /// A file is named on the row only when it is at least half of that row's bytes.
    public static let fileCallout = 0.5
    /// A row whose largest child holds at least this share of its bytes is shown as that child (16.6).
    public static let chainShare = 0.95

    /// Prefixes that are never a useful answer by themselves.
    public static let alwaysExpand: Set<String> = [
        "/",
        "/System",
        "/System/Volumes",
        "/Users",
        "/private",
        "/var",
        "/tmp",
        "/Library",
        "/Applications",
        "/usr",
        "/opt",
    ]

    public static func rank(_ observations: [DirectoryObservation]) -> [DirectoryHit] {
        let root = Node()
        for observation in observations where observation.bytes > 0 {
            insert(observation, into: root)
        }
        bubble(root)
        guard root.subtree > 0 else { return [] }
        let hits = collect(path: "/", node: root, depth: 0)
        return hits.sorted { lhs, rhs in
            if lhs.bytes == rhs.bytes { return lhs.path < rhs.path }
            return lhs.bytes > rhs.bytes
        }
        .prefix(maxRows)
        .map { $0 }
    }

    /// Children that cover `cutoff` of the sibling bytes, then the same cut downward.
    /// A child is kept when adding it reaches the cutoff. The largest child is always kept.
    public static func problems(_ observations: [DirectoryObservation], cutoff: Double) -> DirectoryProblem {
        let root = Node()
        for observation in observations where observation.bytes > 0 {
            insert(observation, into: root)
        }
        bubble(root)
        return prune(path: "/", node: root, cutoff: cutoff, share: 1)
    }

    private static func prune(path: String, node: Node, cutoff: Double, share: Double) -> DirectoryProblem {
        let kids = node.children
            .map { (name: $0.key, node: $0.value) }
            .filter { $0.node.subtree > 0 }
            .sorted { lhs, rhs in
                if lhs.node.subtree == rhs.node.subtree { return lhs.name < rhs.name }
                return lhs.node.subtree > rhs.node.subtree
            }
        let level = kids.reduce(UInt64(0)) { $0 + $1.node.subtree }
        var chosen: [(name: String, node: Node)] = []
        var covered: UInt64 = 0
        for kid in kids {
            chosen.append(kid)
            covered += kid.node.subtree
            if level == 0 || Double(covered) >= cutoff * Double(level) {
                break
            }
        }
        let children = chosen.map { kid in
            let childPath = path == "/" ? "/" + kid.name : path + "/" + kid.name
            let childShare = level > 0 ? Double(kid.node.subtree) / Double(level) : 0
            return prune(path: childPath, node: kid.node, cutoff: cutoff, share: childShare)
        }
        return DirectoryProblem(path: path, bytes: node.subtree, share: share, children: children, childCount: kids.count)
    }

    /// The last directory in a run of single-child wrappers. A wrapper has one child,
    /// nothing left out, and the same stored bytes as that child.
    public static func collapseChain(_ node: DirectoryProblem) -> DirectoryProblem {
        var current = node
        while current.omitted == 0,
              current.children.count == 1,
              let only = current.children.first,
              only.bytes == current.bytes {
            current = only
        }
        return current
    }

    /// One level of directories. Same rule as `ProcessRanker.oneLevel`, using stored bytes.
    public static func oneLevel(
        _ nodes: [DirectoryProblem],
        maxAfter: UInt64,
        hiddenOnly: Bool
    ) -> (shown: [DirectoryProblem], omitted: Int) {
        var maxBelow = maxAfter
        var hidden: [DirectoryProblem] = []
        var shown: [DirectoryProblem] = []
        for node in nodes.reversed() {
            let below = max(maxBelow, bytePeak(node.children))
            var copy = node
            copy.childCount = node.children.count
            copy.omitted = 0
            copy.children = []
            if below > node.bytes {
                hidden.append(copy)
            } else {
                shown.append(copy)
            }
            maxBelow = max(below, node.bytes)
        }
        if hiddenOnly {
            return (Array(hidden.reversed()), 0)
        }
        return (Array(shown.reversed()), hidden.count)
    }

    /// Direct children of `path`, one level deep. Nil when that directory is not in the tree.
    public static func children(of path: String, in root: DirectoryProblem, hiddenOnly: Bool) -> (shown: [DirectoryProblem], omitted: Int)? {
        guard let located = locate(path, in: [root], maxAfter: 0) else { return nil }
        return oneLevel(located.node.children, maxAfter: located.after, hiddenOnly: hiddenOnly)
    }

    private static func locate(_ path: String, in nodes: [DirectoryProblem], maxAfter: UInt64) -> (node: DirectoryProblem, after: UInt64)? {
        var maxBelow = maxAfter
        var hit: (node: DirectoryProblem, after: UInt64)?
        for node in nodes.reversed() {
            if node.path == path {
                hit = (node, maxBelow)
            }
            if let nested = locate(path, in: node.children, maxAfter: maxBelow) {
                hit = nested
            }
            maxBelow = max(maxBelow, node.bytes, bytePeak(node.children))
        }
        return hit
    }

    private static func bytePeak(_ nodes: [DirectoryProblem]) -> UInt64 {
        var best: UInt64 = 0
        for node in nodes {
            best = max(best, node.bytes, bytePeak(node.children))
        }
        return best
    }

    /// The largest directories within `depth` levels below each base, by size alone, from the
    /// whole census: nothing is pruned or hidden (🎯T7.4). A base the census lacks is left out.
    public static func largest(_ observations: [DirectoryObservation], bases: [String], depth maxDepth: Int,
                               limit: Int) -> [String: [DirectoryLargest]] {
        let root = Node()
        for observation in observations where observation.bytes > 0 {
            insert(observation, into: root)
        }
        bubble(root)
        var out: [String: [DirectoryLargest]] = [:]
        for base in bases {
            var node = root
            var found = true
            for part in base.split(separator: "/").map(String.init) {
                guard let next = node.children[part] else {
                    found = false
                    break
                }
                node = next
            }
            guard found else { continue }
            var rows: [DirectoryLargest] = []
            var stack: [(path: String, node: Node, depth: Int)] = [(base == "/" ? "" : base, node, 0)]
            while let (path, current, depth) = stack.popLast() {
                if depth > 0 { rows.append(DirectoryLargest(path: path, bytes: current.subtree, depth: depth)) }
                guard depth < maxDepth else { continue }
                for (name, child) in current.children where child.subtree > 0 {
                    stack.append((path + "/" + name, child, depth + 1))
                }
            }
            out[base] = Array(rows.sorted { $0.bytes == $1.bytes ? $0.path < $1.path : $0.bytes > $1.bytes }.prefix(limit))
        }
        return out
    }

    private final class Node {
        var selfBytes: UInt64 = 0
        var subtree: UInt64 = 0
        var hotName: String?
        var hotBytes: UInt64 = 0
        var children: [String: Node] = [:]
    }

    private static func insert(_ observation: DirectoryObservation, into root: Node) {
        let parts = observation.directory.split(separator: "/").map(String.init)
        var node = root
        for part in parts {
            if node.children[part] == nil { node.children[part] = Node() }
            node = node.children[part]!
        }
        node.selfBytes += observation.bytes
        if observation.hottestFileBytes > node.hotBytes {
            node.hotBytes = observation.hottestFileBytes
            node.hotName = observation.hottestFile
        }
    }

    private static func bubble(_ node: Node) {
        var subtree = node.selfBytes
        var hotName = node.hotName
        var hotBytes = node.hotBytes
        for child in node.children.values {
            bubble(child)
            subtree += child.subtree
            if child.hotBytes > hotBytes {
                hotBytes = child.hotBytes
                hotName = child.hotName
            }
        }
        node.subtree = subtree
        node.hotName = hotName
        node.hotBytes = hotBytes
    }

    private static func collect(path: String, node: Node, depth: Int) -> [DirectoryHit] {
        guard node.subtree > 0 else { return [] }
        let kids = node.children
            .map { (name: $0.key, node: $0.value) }
            .filter { $0.node.subtree > 0 }
            .sorted { lhs, rhs in
                if lhs.node.subtree == rhs.node.subtree { return lhs.name < rhs.name }
                return lhs.node.subtree > rhs.node.subtree
            }
        let topShare = kids.first.map { Double($0.node.subtree) / Double(node.subtree) } ?? 0
        let force = alwaysExpand.contains(path)
        let stop = kids.isEmpty
            || depth >= maxDepth
            || (!force && topShare < dominance)
            || (force && topShare < childFloor)
        if stop {
            return [row(path: path, bytes: node.subtree, node: node, scattered: false)]
        }

        var hits: [DirectoryHit] = []
        var covered: UInt64 = 0
        for kid in kids {
            let share = Double(kid.node.subtree) / Double(node.subtree)
            if share < childFloor { break }
            let childPath = path == "/" ? "/" + kid.name : path + "/" + kid.name
            hits.append(contentsOf: collect(path: childPath, node: kid.node, depth: depth + 1))
            covered += kid.node.subtree
        }
        let residual = node.subtree > covered ? node.subtree - covered : 0
        if residual > 0, Double(residual) / Double(node.subtree) >= childFloor {
            hits.append(DirectoryHit(path: path, bytes: residual, scattered: true, hottestFile: nil))
        }
        return hits
    }

    private static func row(path: String, bytes: UInt64, node: Node, scattered: Bool) -> DirectoryHit {
        let file: String?
        if !scattered, bytes > 0, Double(node.hotBytes) / Double(bytes) >= fileCallout {
            file = node.hotName
        } else {
            file = nil
        }
        return DirectoryHit(path: path, bytes: bytes, scattered: scattered, hottestFile: file)
    }
}

public enum RateFormat {
    public static func percent(_ value: Double) -> String {
        if value < 1 {
            return String(format: "%.2f%%", value)
        }
        if value < 10 {
            return String(format: "%.1f%%", value)
        }
        return String(format: "%.0f%%", value)
    }

    public static func bytes(_ value: UInt64) -> String {
        let v = Double(value)
        if v < 1024 {
            return String(format: "%.0f B", v)
        }
        if v < 1024 * 1024 {
            return String(format: "%.1f KB", v / 1024)
        }
        if v < 1024 * 1024 * 1024 {
            return String(format: "%.1f MB", v / (1024 * 1024))
        }
        if v < 1024 * 1024 * 1024 * 1024 {
            return String(format: "%.1f GB", v / (1024 * 1024 * 1024))
        }
        return String(format: "%.2f TB", v / (1024 * 1024 * 1024 * 1024))
    }

    public static func bytesPerSecond(_ value: Double) -> String {
        let sign = value < 0 ? -1.0 : 1.0
        let v = abs(value)
        let text: String
        if v < 1024 {
            text = String(format: "%.0f B/s", v)
        } else if v < 1024 * 1024 {
            text = String(format: "%.1f KB/s", v / 1024)
        } else if v < 1024 * 1024 * 1024 {
            text = String(format: "%.1f MB/s", v / (1024 * 1024))
        } else {
            text = String(format: "%.2f GB/s", v / (1024 * 1024 * 1024))
        }
        return sign < 0 ? "-" + text : text
    }

    public static func displayPath(_ path: String, home: String) -> String {
        guard !home.isEmpty, home != "/" else { return path }
        if path == home { return "~" }
        if path.hasPrefix(home + "/") {
            return "~" + path.dropFirst(home.count)
        }
        return path
    }
}
