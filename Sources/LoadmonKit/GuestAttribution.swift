// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// One process in a Windows collector frame. CPU is a cumulative 100 ns counter.
public struct GuestProcessSample: Equatable, Sendable, Decodable {
    public var pid: Int
    public var name: String
    public var startUtcTicks: Int64
    public var cpuTicks: Int64
    public var workingSetBytes: Int64

    public init(pid: Int, name: String, startUtcTicks: Int64, cpuTicks: Int64, workingSetBytes: Int64) {
        self.pid = pid
        self.name = name
        self.startUtcTicks = startUtcTicks
        self.cpuTicks = cpuTicks
        self.workingSetBytes = workingSetBytes
    }
}

/// One version-1 collector frame. The guest id is the mapping key, not a host process name.
public struct GuestFrame: Equatable, Sendable, Decodable {
    public var version: Int
    public var guestId: String
    public var sessionId: String
    public var logicalProcessors: Int
    public var sampledAtUnixMs: Int64
    public var processes: [GuestProcessSample]

    public init(version: Int, guestId: String, sessionId: String, logicalProcessors: Int,
                sampledAtUnixMs: Int64, processes: [GuestProcessSample]) {
        self.version = version
        self.guestId = guestId
        self.sessionId = sessionId
        self.logicalProcessors = logicalProcessors
        self.sampledAtUnixMs = sampledAtUnixMs
        self.processes = processes
    }

    public var sampledAt: Double { Double(sampledAtUnixMs) / 1000 }

    /// Collector JSON, snake_case. A frame that is not version 1 is not a report.
    public static func decode(_ data: Data) -> GuestFrame? {
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        guard let frame = try? decoder.decode(GuestFrame.self, from: data), frame.version == 1 else { return nil }
        return frame
    }
}

/// An explicit guest-to-host mapping. `runtimeKey` is the only host workload this guest may debit.
public struct GuestVM: Equatable, Sendable {
    public var id: String
    public var runtimeKey: String
    public var name: String
    public var iconFile: String?

    public init(id: String, runtimeKey: String, name: String, iconFile: String? = nil) {
        self.id = id
        self.runtimeKey = runtimeKey
        self.name = name
        self.iconFile = iconFile
    }
}

/// The icon named by a Parallels VM stub app. The filename comes from the bundle, not from this code.
public enum GuestVMIcon {
    public static func file(bundle: String) -> String? {
        let root = URL(fileURLWithPath: bundle, isDirectory: true)
        let plist = root.appendingPathComponent("Contents/Info.plist")
        guard let document = NSDictionary(contentsOf: plist),
              let named = document["CFBundleIconFile"] as? String else { return nil }
        return resourceFile(named, under: root)
    }

    /// `CFBundleIconFile` is a file name. A value with no extension also names the `.icns`.
    private static func resourceFile(_ named: String, under root: URL) -> String? {
        guard !named.isEmpty, named.count <= 255,
              !named.contains("/"), !named.contains("\\"), !named.contains(".."),
              !named.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }) else { return nil }
        let resources = root.appendingPathComponent("Contents/Resources", isDirectory: true)
        let names = named.contains(".") ? [named] : [named, named + ".icns"]
        let resolvedRoot = resources.resolvingSymlinksInPath().path
        for name in names {
            let url = resources.appendingPathComponent(name)
            guard url.lastPathComponent == name else { continue }
            let path = url.resolvingSymlinksInPath().path
            guard path == resolvedRoot || path.hasPrefix(resolvedRoot + "/") else { continue }
            if FileManager.default.fileExists(atPath: path) { return path }
        }
        return nil
    }
}

/// Moves a mapped guest's CPU and memory out of its host runtime. Anything not mapped is left alone.
public enum GuestAttribution {
    /// A frame older than this, or a gap this long between two frames, is not a CPU rate.
    public static let staleAfter = 30.0
    /// Windows `TotalProcessorTime` counts in 100 ns ticks.
    static let ticksPerSecond = 10_000_000.0

    public struct Sample: Equatable, Sendable {
        public var latest: GuestFrame
        public var prior: GuestFrame?

        public init(latest: GuestFrame, prior: GuestFrame? = nil) {
            self.latest = latest
            self.prior = prior
        }
    }

    /// `frames` keyed by guest id. An id with no `GuestVM` is a peer and debits nothing, even when a
    /// host workload has the same title. A mapping whose runtime is absent adds no row: that would
    /// invent capacity the Mac did not charge.
    public static func apply(loads: [WorkloadLoad], guests: [GuestVM], frames: [String: Sample], now: Double) -> [WorkloadLoad] {
        guard !guests.isEmpty else { return loads }
        var result = loads
        var seen = Set<String>()
        var groups: [String: [GuestVM]] = [:]
        var order: [String] = []
        for guest in guests {
            let id = canonical(guest.id)
            guard !id.isEmpty, seen.insert(id).inserted else { continue }
            if groups[guest.runtimeKey] == nil { order.append(guest.runtimeKey) }
            groups[guest.runtimeKey, default: []].append(
                GuestVM(id: id, runtimeKey: guest.runtimeKey, name: guest.name, iconFile: guest.iconFile))
        }
        var extras: [WorkloadLoad] = []
        for runtime in order {
            guard let index = result.firstIndex(where: { $0.key == runtime }), let group = groups[runtime] else { continue }
            var rows: [WorkloadLoad] = []
            for guest in group {
                guard let sample = sample(for: guest.id, in: frames), fresh(sample.latest, id: guest.id, now: now) else { continue }
                rows.append(contentsOf: charges(guest: guest, sample: sample))
            }
            let sumCores = rows.reduce(0.0) { $0 + $1.cores }
            let sumMem = rows.reduce(0.0) { $0 + $1.memBytes }
            let hostCores = max(0, result[index].cores)
            let hostMem = max(0, result[index].memBytes)
            // The guest and the host do not measure the same thing. Never move more than the host charged.
            let movedCores = min(sumCores, hostCores)
            let movedMem = min(sumMem, hostMem)
            let cpuScale = sumCores > 0 ? movedCores / sumCores : 0
            let memScale = sumMem > 0 ? movedMem / sumMem : 0
            result[index].cores = hostCores - movedCores
            result[index].memBytes = hostMem - movedMem
            for var row in rows {
                row.cores *= cpuScale
                row.peakCores = row.cores
                row.memBytes *= memScale
                guard row.cores >= Culprits.minCores || row.memBytes >= Culprits.minMemBytes else { continue }
                extras.append(row)
            }
        }
        extras.sort { $0.key < $1.key }
        result.append(contentsOf: extras)
        return result
    }

    public static func canonical(_ id: String) -> String { id.lowercased() }

    private static func sample(for id: String, in frames: [String: Sample]) -> Sample? {
        if let found = frames[id] { return found }
        return frames.first { canonical($0.key) == id }?.value
    }

    /// A future frame, or one older than `staleAfter`, is not a report about `now`.
    private static func fresh(_ frame: GuestFrame, id: String, now: Double) -> Bool {
        guard frame.version == 1, canonical(frame.guestId) == id else { return false }
        let age = now - frame.sampledAt
        return age >= 0 && age <= staleAfter
    }

    /// Memory is the latest working set. CPU needs the previous frame of the same session:
    /// the counter is cumulative, and a restarted collector must not smear the gap.
    private static func charges(guest: GuestVM, sample: Sample) -> [WorkloadLoad] {
        let latest = sample.latest
        let prior: GuestFrame? = {
            guard let earlier = sample.prior, earlier.version == 1,
                  canonical(earlier.guestId) == guest.id, earlier.sessionId == latest.sessionId else { return nil }
            return earlier
        }()
        let elapsed = prior.map { latest.sampledAt - $0.sampledAt }
        let cpuOK = elapsed.map { $0 > 0 && $0 <= staleAfter } ?? false
        var baseline: [String: Int64] = [:]
        if cpuOK, let prior {
            for process in prior.processes {
                baseline["\(process.pid):\(process.startUtcTicks)"] = process.cpuTicks
            }
        }
        var byKey: [String: WorkloadLoad] = [:]
        for process in latest.processes {
            let identity = "\(process.pid):\(process.startUtcTicks)"
            let key = "guest:\(guest.id):\(identity)"
            var cores = 0.0
            if cpuOK, let elapsed, let before = baseline[identity], process.cpuTicks >= before {
                cores = Double(process.cpuTicks - before) / ticksPerSecond / elapsed
            }
            let mem = Double(max(0, process.workingSetBytes))
            var row = byKey[key] ?? WorkloadLoad(
                key: key, kind: "guest", title: clean(process.name), cores: 0, peakCores: 0,
                memBytes: 0, liveProcesses: 1, iconFile: guest.iconFile, vmName: guest.name)
            row.cores = max(row.cores, cores)
            row.peakCores = row.cores
            row.memBytes = max(row.memBytes, mem)
            row.title = clean(process.name)
            byKey[key] = row
        }
        return Array(byKey.values)
    }

    private static func clean(_ name: String) -> String {
        let text = String(String.UnicodeScalarView(name.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) }))
        if text.count <= 128 { return text }
        return String(text.prefix(128))
    }
}
