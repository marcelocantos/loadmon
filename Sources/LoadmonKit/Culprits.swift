// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// What `/v1/culprits` answers: what is straining the machine, and which workloads do it.
/// The daemon builds it and the menu-bar app draws it, so both share these types.
public struct CulpritReport: Codable, Equatable, Sendable {
    public var machine: MachineLoad
    public var findings: [Finding]
    /// Heaviest first, by `Culprits.rank`.
    public var workloads: [Culprit]
    /// Workloads measured in the window, including those not listed.
    public var workloadsTotal: Int
    /// How fine the answer is: `5s` from the daemon's rings, `minute` from stored minute rows (🎯T65).
    public var resolution: String?

    public init(machine: MachineLoad, findings: [Finding], workloads: [Culprit], workloadsTotal: Int,
                resolution: String? = nil) {
        self.machine = machine
        self.findings = findings
        self.workloads = workloads
        self.workloadsTotal = workloadsTotal
        self.resolution = resolution
    }

    public static let ringResolution = "5s"
    public static let minuteResolution = "minute"
}

/// Which physical drives a disk reading or alert covers (🎯T32): the laptop's internal drive, or
/// every external drive combined.
public enum DiskGroup: String, Codable, Sendable, CaseIterable {
    case `internal`, external

    public var label: String {
        switch self {
        case .internal: return "Int Disk"
        case .external: return "Ext Disk"
        }
    }
}

public enum Resource: String, Codable, Sendable, CaseIterable {
    case cpu, memory, disk

    public var label: String {
        switch self {
        case .cpu: return "CPU"
        case .memory: return "Memory"
        case .disk: return "Disk"
        }
    }
}

/// The machine over the window. Levels (memory, disk I/O, load average) are the latest reading.
public struct MachineLoad: Codable, Equatable, Sendable {
    public var seconds: Double
    public var ncpu: Int
    public var ramBytes: Double
    /// Cores busy on average over the window, and the part no measured workload accounts for.
    public var usedCores: Double
    public var unobservedCores: Double
    public var loadAverage: Double?
    public var cpuBusy: Bool
    public var memPercent: Double
    /// `ok`, `warn` or `critical`.
    public var memState: String
    public var swapBytes: Double
    /// The internal drive's I/O time as a percent of wall time.
    public var diskBusyPercent: Double
    /// The same for every external drive combined (🎯T32). Nil when it was not measured, which is
    /// also what an older daemon sends.
    public var externalDiskBusyPercent: Double?

    public init(seconds: Double, ncpu: Int, ramBytes: Double, usedCores: Double, unobservedCores: Double,
                loadAverage: Double?, cpuBusy: Bool, memPercent: Double, memState: String, swapBytes: Double,
                diskBusyPercent: Double, externalDiskBusyPercent: Double? = nil) {
        self.seconds = seconds
        self.ncpu = ncpu
        self.ramBytes = ramBytes
        self.usedCores = usedCores
        self.unobservedCores = unobservedCores
        self.loadAverage = loadAverage
        self.cpuBusy = cpuBusy
        self.memPercent = memPercent
        self.memState = memState
        self.swapBytes = swapBytes
        self.diskBusyPercent = diskBusyPercent
        self.externalDiskBusyPercent = externalDiskBusyPercent
    }

    /// The busy percent of one drive group. Without an external reading the internal figure stands
    /// for the whole disk and no group is named.
    public func diskBusy(_ group: DiskGroup) -> Double {
        switch group {
        case .internal: return diskBusyPercent
        case .external: return externalDiskBusyPercent ?? 0
        }
    }
}

/// A container credited to the workload that started it (🎯T46).
public struct ContainerShare: Codable, Equatable, Sendable {
    public var id: String
    public var name: String
    public var cores: Double
    public var memBytes: Double
    /// How the owner was found: `label`, `mount` or `launch`.
    public var source: String

    public init(id: String, name: String, cores: Double, memBytes: Double, source: String) {
        self.id = id
        self.name = name
        self.cores = cores
        self.memBytes = memBytes
        self.source = source
    }
}

/// A simulator or emulator credited to the workload that leased it (🎯T64).
public struct DeviceShare: Codable, Equatable, Sendable {
    /// The device's own workload key: `sim:<udid>` or `emu:<avd>`.
    public var key: String
    public var name: String
    public var cores: Double
    public var memBytes: Double
    /// How the owner was found: `lease_thread` or `lease_pid`.
    public var source: String

    public init(key: String, name: String, cores: Double, memBytes: Double, source: String) {
        self.key = key
        self.name = name
        self.cores = cores
        self.memBytes = memBytes
        self.source = source
    }
}

/// One workload's use over the window.
public struct WorkloadLoad: Codable, Equatable, Sendable {
    public var key: String
    /// `t3`, `claude`, `agent`, `owner`, `app`, `svc`, `container`, `simulator`, `emulator` or `guest`.
    public var kind: String
    public var title: String
    /// The T3 thread's own title, once T3 has been asked.
    public var threadTitle: String?
    /// `active`, `idle`, `gone` or `unknown`, where the daemon knows the driver.
    public var driverState: String?
    /// The web link T3 gives for the thread.
    public var link: String?
    /// The repository its processes work in.
    public var project: String?
    public var cores: Double
    public var peakCores: Double
    public var memBytes: Double
    public var writtenBytes: Double
    public var readBytes: Double
    public var liveProcesses: Int
    public var incidentsOpen: Int
    public var simulatorOwner: String?
    /// Icon file the culprit row draws before a guest process's name.
    public var iconFile: String?
    /// The VM a guest process runs in.
    public var vmName: String?
    /// The containers whose CPU and memory are counted in this workload, heaviest first.
    public var containers: [ContainerShare]?
    /// The simulators and emulators whose CPU and memory are counted in this workload, heaviest first.
    public var devices: [DeviceShare]?

    public init(key: String, kind: String, title: String, threadTitle: String? = nil, driverState: String? = nil,
                link: String? = nil, project: String? = nil, cores: Double = 0, peakCores: Double = 0,
                memBytes: Double = 0, writtenBytes: Double = 0, readBytes: Double = 0, liveProcesses: Int = 0,
                incidentsOpen: Int = 0, simulatorOwner: String? = nil, iconFile: String? = nil, vmName: String? = nil,
                containers: [ContainerShare]? = nil, devices: [DeviceShare]? = nil) {
        self.key = key
        self.kind = kind
        self.title = title
        self.threadTitle = threadTitle
        self.driverState = driverState
        self.link = link
        self.project = project
        self.cores = cores
        self.peakCores = peakCores
        self.memBytes = memBytes
        self.writtenBytes = writtenBytes
        self.readBytes = readBytes
        self.liveProcesses = liveProcesses
        self.incidentsOpen = incidentsOpen
        self.simulatorOwner = simulatorOwner
        self.iconFile = iconFile
        self.vmName = vmName
        self.containers = containers
        self.devices = devices
    }

    /// What a person calls it: the thread's title where there is one.
    public var name: String { threadTitle ?? title }

    public var kindLabel: String {
        switch kind {
        case JobWorkload.kind: return JobWorkload.tag(in: key).map { "[\($0)]" } ?? "Job"
        case "t3": return "T3"
        case "claude": return "Claude"
        case "agent": return "Agent"
        case "owner": return "Owner"
        case "app": return "App"
        case "container": return "Container"
        case "simulator": return "Simulator"
        case "emulator": return "Emulator"
        case "guest": return vmName ?? "VM"
        default: return "Service"
        }
    }

    /// What the culprit row draws before the workload name: an icon file, if any, and the capsule label.
    public var rowMark: (iconFile: String?, label: String) {
        if kind == "guest" { return (iconFile, vmName ?? kindLabel) }
        return (nil, kindLabel)
    }
}

/// A heavy process inside a workload.
public struct ProcessLoad: Codable, Equatable, Sendable {
    public var pid: Int
    public var name: String
    public var cwd: String
    public var live: Bool
    public var cores: Double
    public var memBytes: Double
    public var writtenBytes: Double

    public init(pid: Int, name: String, cwd: String, live: Bool, cores: Double, memBytes: Double, writtenBytes: Double) {
        self.pid = pid
        self.name = name
        self.cwd = cwd
        self.live = live
        self.cores = cores
        self.memBytes = memBytes
        self.writtenBytes = writtenBytes
    }
}

/// A ranked workload: its use, its share of each resource, and why it ranks where it does.
public struct Culprit: Codable, Equatable, Sendable, Identifiable {
    public var load: WorkloadLoad
    /// 0 to 1: of all cores, of RAM, and of the bytes every workload moved on disk.
    public var cpuShare: Double
    public var memShare: Double
    public var diskShare: Double
    public var score: Double
    /// The resource its score comes from.
    public var dominant: Resource
    /// The findings that name it.
    public var flagged: [Resource]
    /// Its heaviest processes, by CPU.
    public var processes: [ProcessLoad]

    public var id: String { load.key }
}

/// One strained resource and the workloads most responsible.
public struct Finding: Codable, Equatable, Sendable, Identifiable {
    public struct Share: Codable, Equatable, Sendable {
        public var key: String
        public var name: String
        public var amount: String
    }

    public var resource: Resource
    public var headline: String
    public var culprits: [Share]
    /// For a disk finding when the machine reports the two drive groups separately.
    public var diskGroup: DiskGroup?

    public init(resource: Resource, headline: String, culprits: [Share], diskGroup: DiskGroup? = nil) {
        self.resource = resource
        self.headline = headline
        self.culprits = culprits
        self.diskGroup = diskGroup
    }

    public var id: String { diskGroup.map { resource.rawValue + ":" + $0.rawValue } ?? resource.rawValue }

    /// The chip's name: `Int Disk` or `Ext Disk` for a grouped disk finding, else the resource's.
    public var label: String { diskGroup?.label ?? resource.label }
}

public enum Culprits {
    /// CPU is strained from this share of all cores, or when runnable threads queue this deep per core.
    public static let cpuStrainShare = 0.75
    public static let loadPerCoreStrain = 2.0
    /// Memory use at which macOS is normally compressing and swapping.
    public static let memStrainPercent = 90.0
    public static let diskStrainPercent = 60.0
    /// A finding names workloads until they cover this much of what is used, at most `namedLimit`.
    public static let coverage = 0.5
    public static let namedLimit = 3
    /// Less than this is never named as a cause.
    public static let minCores = 0.25
    public static let minMemBytes = Double(1 << 30)
    public static let minDiskBytes = Double(256 << 20)
    /// Disk shares are of at least this rate, so one small writer on an idle disk is not 100%.
    public static let diskFloorBytesPerSecond = Double(10 << 20)
    /// A resource nobody is short of still counts this much toward a workload's score.
    public static let idleWeight = 0.3

    /// 0 to 1: how strained each resource is.
    public static func strain(_ machine: MachineLoad) -> [Resource: Double] {
        let ncpu = Double(max(1, machine.ncpu))
        let queue = (machine.loadAverage ?? 0) / ncpu / loadPerCoreStrain
        let cpu = machine.cpuBusy ? 1 : min(1, max(machine.usedCores / ncpu, queue))
        // Memory in use is high on a healthy Mac, so the level alone counts half.
        let memory = machine.memState == "ok" ? min(1, machine.memPercent / 100) / 2 : 1
        let disk = max(machine.diskBusyPercent, machine.externalDiskBusyPercent ?? 0)
        return [.cpu: cpu, .memory: memory, .disk: min(1, max(0, disk / 100))]
    }

    public static func strained(_ machine: MachineLoad) -> Set<Resource> {
        let ncpu = Double(max(1, machine.ncpu))
        var out = Set<Resource>()
        if machine.cpuBusy || machine.usedCores / ncpu >= cpuStrainShare
            || (machine.loadAverage ?? 0) / ncpu >= loadPerCoreStrain {
            out.insert(.cpu)
        }
        if machine.memState != "ok" || machine.memPercent >= memStrainPercent { out.insert(.memory) }
        if !strainedDiskGroups(machine).isEmpty { out.insert(.disk) }
        return out
    }

    /// The drive groups busy for at least `diskStrainPercent` of the time, internal first.
    public static func strainedDiskGroups(_ machine: MachineLoad) -> [DiskGroup] {
        DiskGroup.allCases.filter { machine.diskBusy($0) >= diskStrainPercent }
    }

    static func diskBytes(_ load: WorkloadLoad) -> Double { load.writtenBytes + load.readBytes }

    /// The workloads that explain a resource's use: heaviest first, until they cover half of it.
    static func named(_ resource: Resource, _ machine: MachineLoad, _ loads: [WorkloadLoad]) -> [WorkloadLoad] {
        let amount: (WorkloadLoad) -> Double
        let floor: Double
        let total: Double
        switch resource {
        case .cpu:
            amount = { $0.cores }
            floor = minCores
            total = max(machine.usedCores, loads.reduce(0) { $0 + $1.cores })
        case .memory:
            amount = { $0.memBytes }
            floor = minMemBytes
            total = loads.reduce(0) { $0 + $1.memBytes }
        case .disk:
            amount = diskBytes
            floor = minDiskBytes
            total = loads.reduce(0) { $0 + diskBytes($1) }
        }
        var out: [WorkloadLoad] = []
        var covered = 0.0
        for load in loads.sorted(by: { (amount($0), $1.key) > (amount($1), $0.key) }) {
            guard amount(load) >= floor, out.count < namedLimit else { break }
            out.append(load)
            covered += amount(load)
            if covered >= coverage * total { break }
        }
        return out
    }

    public static func findings(machine: MachineLoad, loads: [WorkloadLoad]) -> [Finding] {
        let hot = strained(machine)
        var out: [Finding] = []
        if hot.contains(.cpu) {
            var headline = "CPU: \(CulpritFormat.cores(machine.usedCores)) of \(machine.ncpu) cores busy"
            if let load = machine.loadAverage, load >= Double(machine.ncpu) {
                headline += ", \(Int(load.rounded())) threads waiting to run"
            }
            out.append(Finding(resource: .cpu, headline: headline, culprits: named(.cpu, machine, loads).map {
                Finding.Share(key: $0.key, name: $0.name, amount: CulpritFormat.cores($0.cores) + " cores")
            }))
        }
        if hot.contains(.memory) {
            var headline = "Memory: \(Int(machine.memPercent.rounded()))% in use"
            if machine.memState != "ok" { headline += ", pressure \(machine.memState)" }
            if machine.swapBytes >= minMemBytes { headline += ", \(CulpritFormat.bytes(machine.swapBytes)) swapped" }
            out.append(Finding(resource: .memory, headline: headline, culprits: named(.memory, machine, loads).map {
                Finding.Share(key: $0.key, name: $0.name, amount: CulpritFormat.bytes($0.memBytes))
            }))
        }
        if hot.contains(.disk) {
            // Per-process rusage has no volume breakdown, so a group's finding names the workloads that
            // moved the most bytes overall, not those that wrote to that group (design.md section 21).
            let shares = named(.disk, machine, loads).map {
                Finding.Share(key: $0.key, name: $0.name, amount: CulpritFormat.bytes($0.writtenBytes) + " written")
            }
            if machine.externalDiskBusyPercent == nil {
                let headline = "Disk: busy \(Int(machine.diskBusyPercent.rounded()))% of the time"
                out.append(Finding(resource: .disk, headline: headline, culprits: shares))
            } else {
                for group in strainedDiskGroups(machine) {
                    let name = group == .internal ? "Internal disk" : "External disks"
                    let headline = "\(name): busy \(Int(machine.diskBusy(group).rounded()))% of the time"
                    out.append(Finding(resource: .disk, headline: headline, culprits: shares, diskGroup: group))
                }
            }
        }
        return out
    }

    /// Every workload scored by its largest share of a resource, each share weighted by how
    /// strained that resource is. Heaviest first; `processes` is filled in by the caller.
    public static func rank(machine: MachineLoad, loads: [WorkloadLoad], findings: [Finding]) -> [Culprit] {
        let strains = strain(machine)
        let ncpu = Double(max(1, machine.ncpu))
        let ram = max(1, machine.ramBytes)
        let moved = max(loads.reduce(0) { $0 + diskBytes($1) }, diskFloorBytesPerSecond * max(1, machine.seconds))
        var flags: [String: [Resource]] = [:]
        for finding in findings {
            for share in finding.culprits where !(flags[share.key]?.contains(finding.resource) ?? false) {
                flags[share.key, default: []].append(finding.resource)
            }
        }
        let ranked = loads.map { load -> Culprit in
            let shares: [(Resource, Double)] = [
                (.cpu, min(1, load.cores / ncpu)),
                (.memory, min(1, load.memBytes / ram)),
                (.disk, min(1, diskBytes(load) / moved)),
            ]
            var best = (resource: Resource.cpu, score: -1.0)
            for (resource, share) in shares {
                let score = share * (idleWeight + (1 - idleWeight) * (strains[resource] ?? 0))
                if score > best.score { best = (resource, score) }
            }
            return Culprit(load: load, cpuShare: shares[0].1, memShare: shares[1].1, diskShare: shares[2].1,
                           score: best.score, dominant: best.resource, flagged: flags[load.key] ?? [], processes: [])
        }
        return ranked.sorted { ($0.score, $1.load.key) > ($1.score, $0.load.key) }
    }

    public static func report(machine: MachineLoad, loads: [WorkloadLoad], limit: Int) -> CulpritReport {
        let found = findings(machine: machine, loads: loads)
        let ranked = rank(machine: machine, loads: loads, findings: found)
        return CulpritReport(machine: machine, findings: found, workloads: Array(ranked.prefix(max(1, limit))),
                             workloadsTotal: loads.count)
    }
}

public enum CulpritFormat {
    public static func cores(_ value: Double) -> String {
        if value > 0, value < 0.05 { return "<0.1" }
        return String(format: value >= 10 ? "%.0f" : "%.1f", value)
    }

    /// Binary units, as the rest of loadmon reports sizes.
    public static func bytes(_ value: Double) -> String {
        let v = max(0, value)
        let kib = 1024.0, mib = kib * 1024, gib = mib * 1024
        if v >= gib { return String(format: v >= 10 * gib ? "%.0f GiB" : "%.1f GiB", v / gib) }
        if v >= mib { return String(format: "%.0f MiB", v / mib) }
        if v >= kib { return String(format: "%.0f KiB", v / kib) }
        return "0"
    }

    /// `~/work/x` for a path under `home`; the last two components of a long one.
    public static func place(_ path: String, home: String) -> String {
        guard !path.isEmpty else { return "" }
        var text = path
        if !home.isEmpty, text == home || text.hasPrefix(home + "/") { text = "~" + text.dropFirst(home.count) }
        let parts = text.split(separator: "/", omittingEmptySubsequences: true)
        if parts.count > 4 { return "…/" + parts.suffix(2).joined(separator: "/") }
        return text
    }

    /// Compact alert text for the popover chip: just the numbers, without the resource prefix.
    public static func alert(_ resource: Resource, machine: MachineLoad, diskGroup: DiskGroup? = nil) -> String {
        switch resource {
        case .cpu:
            var text = "\(cores(machine.usedCores))/\(machine.ncpu) busy"
            if let load = machine.loadAverage, load >= Double(machine.ncpu) {
                text += ", \(Int(load.rounded()))🧵 waiting"
            }
            return text
        case .memory:
            var parts = ["\(Int(machine.memPercent.rounded()))% used"]
            if machine.memState != "ok" { parts.append(machine.memState) }
            if machine.swapBytes >= Culprits.minMemBytes { parts.append("\(bytes(machine.swapBytes)) swap") }
            return parts.joined(separator: ", ")
        case .disk:
            return "\(Int(machine.diskBusy(diskGroup ?? .internal).rounded()))% busy"
        }
    }
}

public enum T3Link {
    static let webPrefix = "https://app.t3.codes/threads/"

    /// The desktop app's own link for the thread a T3 web link names, or nil if it is not one.
    /// `t3code://threads/<environment>/<thread>` opens that thread in T3 Code.
    public static func app(fromWeb link: String?) -> URL? {
        guard let link, link.hasPrefix(webPrefix) else { return nil }
        let rest = link.dropFirst(webPrefix.count)
        let parts = rest.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ !$0.isEmpty && !$0.contains("?") && !$0.contains("#") }) else { return nil }
        return URL(string: "t3code://threads/" + rest)
    }
}
