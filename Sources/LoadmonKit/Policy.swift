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

public enum GraphSeries {
    /// Display only. Stored samples stay on `TimeScale.interval`. This averages the
    /// samples that overlap each log column so the stroke can be drawn. A column
    /// narrower than one interval repeats that interval's value.
    ///
    /// A sample timestamp is the end of the interval it measured. The window is
    /// `(ts - interval, ts]`. A timestamp that lands on a boundary belongs to the
    /// window that ends there.
    public static func bins(samples: [SamplePoint], now: Double, columns: Int) -> [SeriesBin] {
        guard columns > 0 else { return [] }
        struct Acc {
            var cpu = 0.0
            var gpu = 0.0
            var net = 0.0
            var disk = 0.0
            var count = 0
        }
        var buckets: [Int: Acc] = [:]
        for sample in samples {
            let age = now - sample.ts
            guard age >= TimeScale.recentAge, age <= TimeScale.distantAge else { continue }
            let key = Int(floor((sample.ts - 1e-9) / TimeScale.interval))
            var acc = buckets[key] ?? Acc()
            acc.cpu += sample.cpu
            acc.gpu += sample.gpu
            acc.net += sample.net
            acc.disk += sample.disk
            acc.count += 1
            buckets[key] = acc
        }
        for key in Array(buckets.keys) {
            guard var acc = buckets[key], acc.count > 0 else { continue }
            let n = Double(acc.count)
            acc.cpu /= n
            acc.gpu /= n
            acc.net /= n
            acc.disk /= n
            buckets[key] = acc
        }

        var edge = [Double](repeating: 0, count: columns + 1)
        for index in 0...columns {
            edge[index] = now - TimeScale.age(fraction: Double(index) / Double(columns))
        }
        var bins = [SeriesBin](repeating: SeriesBin(), count: columns)
        for index in 0..<columns {
            let start = edge[index]
            let end = edge[index + 1]
            let keyLo = Int(floor(start / TimeScale.interval)) - 1
            let keyHi = Int(floor((end - 1e-9) / TimeScale.interval))
            guard keyHi >= keyLo else { continue }
            var cpu = 0.0
            var gpu = 0.0
            var net = 0.0
            var disk = 0.0
            var count = 0
            for key in keyLo...keyHi {
                guard let acc = buckets[key], acc.count > 0 else { continue }
                let bucketStart = Double(key) * TimeScale.interval
                let bucketEnd = bucketStart + TimeScale.interval
                guard bucketEnd >= start, bucketStart < end else { continue }
                cpu += acc.cpu
                gpu += acc.gpu
                net += acc.net
                disk += acc.disk
                count += 1
            }
            guard count > 0 else { continue }
            let n = Double(count)
            bins[index].cpu = cpu / n
            bins[index].gpu = gpu / n
            bins[index].net = net / n
            bins[index].disk = disk / n
            bins[index].count = count
        }
        return bins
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

public struct ProcessSmoother {
    /// Weight kept from the previous value. The new sample gets `1 - decay`.
    public var decay: Double
    private var state: [Int32: ProcessSample] = [:]

    public init(decay: Double = 0.6) {
        self.decay = decay
    }

    public mutating func push(_ samples: [ProcessSample]) -> [ProcessDemand] {
        var seen = Set<Int32>()
        for sample in samples {
            seen.insert(sample.pid)
            if var previous = state[sample.pid], previous.name == sample.name {
                previous.cpu = previous.cpu * decay + sample.cpu * (1 - decay)
                previous.gpu = previous.gpu * decay + sample.gpu * (1 - decay)
                previous.net = previous.net * decay + sample.net * (1 - decay)
                state[sample.pid] = previous
            } else {
                state[sample.pid] = sample
            }
        }
        for pid in Array(state.keys) where !seen.contains(pid) {
            guard var previous = state[pid] else { continue }
            previous.cpu *= decay
            previous.gpu *= decay
            previous.net *= decay
            let score = DemandScore.process(cpu: previous.cpu, gpu: previous.gpu, net: previous.net)
            if score < 0.15 {
                state.removeValue(forKey: pid)
            } else {
                state[pid] = previous
            }
        }
        return state.values
            .map { sample in
                ProcessDemand(
                    pid: sample.pid,
                    name: sample.name,
                    cpu: sample.cpu,
                    gpu: sample.gpu,
                    net: sample.net,
                    score: DemandScore.process(cpu: sample.cpu, gpu: sample.gpu, net: sample.net),
                    id: sample.key
                )
            }
            .filter { $0.score >= 0.2 }
            .sorted { lhs, rhs in
                if lhs.score == rhs.score { return lhs.pid < rhs.pid }
                return lhs.score > rhs.score
            }
            .prefix(12)
            .map { $0 }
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
        return DirectoryProblem(path: path, bytes: node.subtree, share: share, children: children)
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
