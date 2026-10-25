// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import CoreWLAN
import Darwin
import Foundation
import IOKit
import SystemConfiguration

struct RawReading {
    var mono: UInt64
    var cpuBusy: UInt32
    var cpuTotal: UInt32
    var gpuDevice: Double
    var gpuTimeByPid: [Int32: UInt64]
    var gpuNameByPid: [Int32: String]
    var diskReadTime: UInt64
    var diskWriteTime: UInt64
    var diskReadBytes: UInt64
    var diskWriteBytes: UInt64
    var diskDevice: String
    var netRx: UInt32
    var netTx: UInt32
    var netIface: String
    var linkMbps: Double
    var wifi: Bool
    var procCPU: [Int32: UInt64]
    var procName: [Int32: String]
    var procKey: [Int32: Data]
    var procStarted: [Int32: Double]
    var procPPID: [Int32: Int32]
}

final class SystemProbe {
    let ncpu: Int
    private let ticksToNsNumer: UInt64
    private let ticksToNsDenom: UInt64
    private var diskBSD: String?

    init() {
        ncpu = max(1, ProcessInfo.processInfo.processorCount)
        var timebase = mach_timebase_info_data_t(numer: 1, denom: 1)
        mach_timebase_info(&timebase)
        ticksToNsNumer = UInt64(timebase.numer)
        ticksToNsDenom = UInt64(max(1, timebase.denom))
    }

    /// `proc_taskinfo` CPU times are mach absolute ticks, not nanoseconds.
    func machToNanoseconds(_ ticks: UInt64) -> UInt64 {
        ticks * ticksToNsNumer / ticksToNsDenom
    }

    func read() -> RawReading {
        let cpu = readCPU()
        let gpu = readGPU()
        let disk = readDisk()
        let net = readNet()
        let procs = readProcesses()
        return RawReading(
            mono: clock_gettime_nsec_np(CLOCK_MONOTONIC),
            cpuBusy: cpu.busy,
            cpuTotal: cpu.total,
            gpuDevice: gpu.device,
            gpuTimeByPid: gpu.timeByPid,
            gpuNameByPid: gpu.nameByPid,
            diskReadTime: disk.readTime,
            diskWriteTime: disk.writeTime,
            diskReadBytes: disk.readBytes,
            diskWriteBytes: disk.writeBytes,
            diskDevice: disk.device,
            netRx: net.rx,
            netTx: net.tx,
            netIface: net.iface,
            linkMbps: net.linkMbps,
            wifi: net.wifi,
            procCPU: procs.cpu,
            procName: procs.names,
            procKey: procs.keys,
            procStarted: procs.started,
            procPPID: procs.ppid
        )
    }

    /// Pid plus kernel start time. The same call after this pid has been reused returns a new key.
    func processIdentity(_ pid: Int32) -> (key: Data, started: Double, ppid: Int32)? {
        guard let row = kernelProcess(pid) else { return nil }
        return (row.key, row.started, row.ppid)
    }

    private func readCPU() -> (busy: UInt32, total: UInt32) {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return (0, 0) }
        let user = info.cpu_ticks.0
        let system = info.cpu_ticks.1
        let idle = info.cpu_ticks.2
        let nice = info.cpu_ticks.3
        let busy = user &+ system &+ nice
        return (busy, busy &+ idle)
    }

    /// Instantaneous device gauge. Cheap enough to read several times inside one
    /// sample period; the per-process client walk stays on the period itself.
    func deviceUtilization() -> Double {
        var device = 0.0
        for className in ["AGXAccelerator", "IOAccelerator"] {
            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iter) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iter) }
            var service = IOIteratorNext(iter)
            while service != 0 {
                if let props = registryProperties(service),
                   let stats = props["PerformanceStatistics"] as? NSDictionary,
                   let util = stats["Device Utilization %"] as? NSNumber {
                    device = max(device, util.doubleValue)
                }
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            if device > 0 { break }
        }
        return min(100, max(0, device))
    }

    private func readGPU() -> (device: Double, timeByPid: [Int32: UInt64], nameByPid: [Int32: String]) {
        var device = 0.0
        var timeByPid: [Int32: UInt64] = [:]
        var nameByPid: [Int32: String] = [:]
        for className in ["AGXAccelerator", "IOAccelerator"] {
            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iter) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iter) }
            var service = IOIteratorNext(iter)
            while service != 0 {
                if let props = registryProperties(service),
                   let stats = props["PerformanceStatistics"] as? NSDictionary,
                   let util = stats["Device Utilization %"] as? NSNumber {
                    device = max(device, util.doubleValue)
                }
                accumulateGPUClients(of: service, time: &timeByPid, names: &nameByPid)
                IOObjectRelease(service)
                service = IOIteratorNext(iter)
            }
            if device > 0 || !timeByPid.isEmpty { break }
        }
        return (min(100, max(0, device)), timeByPid, nameByPid)
    }

    private func accumulateGPUClients(
        of parent: io_registry_entry_t,
        time: inout [Int32: UInt64],
        names: inout [Int32: String]
    ) {
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(parent, kIOServicePlane, &iter) == KERN_SUCCESS else { return }
        defer { IOObjectRelease(iter) }
        var child = IOIteratorNext(iter)
        while child != 0 {
            if let props = registryProperties(child),
               let creator = props["IOUserClientCreator"] as? String,
               let parsed = parseCreator(creator) {
                var sum: UInt64 = 0
                if let usage = props["AppUsage"] as? [NSDictionary] {
                    for item in usage {
                        if let n = item["accumulatedGPUTime"] as? NSNumber {
                            sum &+= n.uint64Value
                        }
                    }
                }
                time[parsed.pid, default: 0] &+= sum
                if names[parsed.pid] == nil, !parsed.name.isEmpty {
                    names[parsed.pid] = parsed.name
                }
            }
            IOObjectRelease(child)
            child = IOIteratorNext(iter)
        }
    }

    private func readDisk() -> (readTime: UInt64, writeTime: UInt64, readBytes: UInt64, writeBytes: UInt64, device: String) {
        let bsd = resolveDiskBSD()
        guard !bsd.isEmpty else { return (0, 0, 0, 0, "") }
        let media = IOServiceGetMatchingService(kIOMainPortDefault, IOBSDNameMatching(kIOMainPortDefault, 0, bsd))
        guard media != 0 else { return (0, 0, 0, 0, bsd) }
        var entry = media
        var driver: io_registry_entry_t = 0
        for _ in 0..<8 {
            if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0 {
                driver = entry
                break
            }
            var parent: io_registry_entry_t = 0
            let kr = IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent)
            if entry != media { IOObjectRelease(entry) }
            guard kr == KERN_SUCCESS else { return (0, 0, 0, 0, bsd) }
            entry = parent
        }
        guard driver != 0 else { return (0, 0, 0, 0, bsd) }
        defer { IOObjectRelease(driver) }
        guard let props = registryProperties(driver),
              let stats = props["Statistics"] as? NSDictionary else {
            return (0, 0, 0, 0, bsd)
        }
        func u(_ key: String) -> UInt64 { (stats[key] as? NSNumber)?.uint64Value ?? 0 }
        return (u("Total Time (Read)"), u("Total Time (Write)"), u("Bytes (Read)"), u("Bytes (Write)"), bsd)
    }

    private func resolveDiskBSD() -> String {
        if let diskBSD { return diskBSD }
        if let found = diskutilPhysicalStore() ?? largestBlockDevice() {
            diskBSD = found
            return found
        }
        return ""
    }

    private func diskutilPhysicalStore() -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
        process.arguments = ["info", "-plist", "/"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        guard process.terminationStatus == 0,
              let plist = try? PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let stores = plist["APFSPhysicalStores"] as? [[String: Any]],
              let name = stores.first?["APFSPhysicalStore"] as? String,
              !name.isEmpty
        else { return nil }
        return name
    }

    private func largestBlockDevice() -> String? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }
        var bestBytes: UInt64 = 0
        var best: String?
        var service = IOIteratorNext(iter)
        while service != 0 {
            if let props = registryProperties(service),
               let stats = props["Statistics"] as? NSDictionary {
                let bytes = ((stats["Bytes (Read)"] as? NSNumber)?.uint64Value ?? 0)
                    &+ ((stats["Bytes (Write)"] as? NSNumber)?.uint64Value ?? 0)
                if bytes > bestBytes {
                    bestBytes = bytes
                    best = bsdName(near: service)
                }
            }
            IOObjectRelease(service)
            service = IOIteratorNext(iter)
        }
        return best
    }

    private func bsdName(near entry: io_registry_entry_t) -> String? {
        if let props = registryProperties(entry), let name = props["BSD Name"] as? String, !name.isEmpty {
            return name
        }
        var iter: io_iterator_t = 0
        guard IORegistryEntryGetChildIterator(entry, kIOServicePlane, &iter) == KERN_SUCCESS else { return nil }
        defer { IOObjectRelease(iter) }
        var child = IOIteratorNext(iter)
        while child != 0 {
            let name = (registryProperties(child)?["BSD Name"] as? String)
            IOObjectRelease(child)
            if let name, !name.isEmpty { return name }
            child = IOIteratorNext(iter)
        }
        return nil
    }

    private func readNet() -> (rx: UInt32, tx: UInt32, iface: String, linkMbps: Double, wifi: Bool) {
        let iface = primaryInterface() ?? "en0"
        var rx: UInt32 = 0
        var tx: UInt32 = 0
        var baud: UInt32 = 0
        var head: UnsafeMutablePointer<ifaddrs>?
        if getifaddrs(&head) == 0, let head {
            defer { freeifaddrs(head) }
            var cursor: UnsafeMutablePointer<ifaddrs>? = head
            while let current = cursor {
                let name = String(cString: current.pointee.ifa_name)
                if name == iface,
                   let addr = current.pointee.ifa_addr,
                   addr.pointee.sa_family == sa_family_t(AF_LINK),
                   let data = current.pointee.ifa_data {
                    let stats = data.assumingMemoryBound(to: if_data.self).pointee
                    rx = stats.ifi_ibytes
                    tx = stats.ifi_obytes
                    baud = stats.ifi_baudrate
                }
                cursor = current.pointee.ifa_next
            }
        }
        let wifi = CWWiFiClient.shared().interface(withName: iface)
        let txRate = wifi?.transmitRate() ?? 0
        let mbps: Double
        let isWifi: Bool
        if txRate > 1 {
            mbps = txRate
            isWifi = true
        } else if baud > 1_000_000 {
            mbps = Double(baud) / 1_000_000
            isWifi = false
        } else {
            mbps = 1000
            isWifi = false
        }
        return (rx, tx, iface, mbps, isWifi)
    }

    private func primaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "loadmon" as CFString, nil, nil),
              let value = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? NSDictionary,
              let name = value["PrimaryInterface"] as? String,
              !name.isEmpty
        else { return nil }
        return name
    }

    private func readProcesses() -> (cpu: [Int32: UInt64], names: [Int32: String], keys: [Int32: Data], started: [Int32: Double], ppid: [Int32: Int32]) {
        let pids = listAllPids()
        var cpu: [Int32: UInt64] = [:]
        var names: [Int32: String] = [:]
        var keys: [Int32: Data] = [:]
        var started: [Int32: Double] = [:]
        var ppid: [Int32: Int32] = [:]
        cpu.reserveCapacity(pids.count)
        for pid in pids where pid > 0 {
            if let identity = processIdentity(pid) {
                keys[pid] = identity.key
                started[pid] = identity.started
                ppid[pid] = identity.ppid
            }
            if let name = processName(pid) {
                names[pid] = name
            }
            var info = proc_taskinfo()
            let got = proc_pidinfo(pid, PROC_PIDTASKINFO, 0, &info, Int32(MemoryLayout<proc_taskinfo>.size))
            guard got == Int32(MemoryLayout<proc_taskinfo>.size) else { continue }
            cpu[pid] = info.pti_total_user &+ info.pti_total_system
        }
        return (cpu, names, keys, started, ppid)
    }

    private func processName(_ pid: Int32) -> String? {
        var buf = [CChar](repeating: 0, count: 256)
        let n = proc_name(pid, &buf, UInt32(buf.count))
        if n > 0 {
            let name = String(cString: buf)
            if !name.isEmpty { return name }
        }
        var path = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let pn = proc_pidpath(pid, &path, UInt32(path.count))
        guard pn > 0 else { return nil }
        let full = String(cString: path)
        let base = URL(fileURLWithPath: full).lastPathComponent
        return base.isEmpty ? nil : base
    }
}

private func kernelProcess(_ pid: Int32) -> (key: Data, started: Double, name: String, ppid: Int32)? {
    guard pid > 0 else { return nil }
    var info = proc_bsdinfo()
    let size = Int32(MemoryLayout<proc_bsdinfo>.size)
    guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size, info.pbi_start_tvsec > 0 else {
        return nil
    }
    let started = Double(info.pbi_start_tvsec) + Double(info.pbi_start_tvusec) / 1_000_000
    let key = ProcessKey.make(pid: pid, startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec).bytes
    let parent = Int32(truncatingIfNeeded: info.pbi_ppid)
    let ppid: Int32 = parent > 0 && parent != pid ? parent : 0
    let raw = withUnsafePointer(to: info.pbi_comm) { ptr in
        ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: info.pbi_comm)) { String(cString: $0) }
    }
    let name = raw.isEmpty ? "pid \(pid)" : raw
    return (key, started, name, ppid)
}

private func registryProperties(_ entry: io_registry_entry_t) -> NSDictionary? {
    var raw: Unmanaged<CFMutableDictionary>?
    guard IORegistryEntryCreateCFProperties(entry, &raw, kCFAllocatorDefault, 0) == KERN_SUCCESS, let raw else {
        return nil
    }
    return raw.takeRetainedValue() as NSDictionary
}

private func parseCreator(_ text: String) -> (pid: Int32, name: String)? {
    guard let range = text.range(of: "pid ") else { return nil }
    let rest = text[range.upperBound...]
    let digits = rest.prefix { $0.isNumber }
    guard let pid = Int32(digits), pid > 0 else { return nil }
    var name = ""
    if let comma = rest.firstIndex(of: ",") {
        name = rest[rest.index(after: comma)...].trimmingCharacters(in: .whitespaces)
    }
    return (pid, name)
}
