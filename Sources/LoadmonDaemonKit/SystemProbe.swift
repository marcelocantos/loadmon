// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import CoreWLAN
import Darwin
import Foundation
import IOKit
import SystemConfiguration

/// Whole-machine counters for one moment. Counters are cumulative; the caller takes deltas.
public struct SystemReading: Sendable {
    public var mono: UInt64
    public var cpuBusy: UInt32
    public var cpuTotal: UInt32
    public var gpuDevice: Double
    public var gpuTimeByPid: [Int32: UInt64]
    public var diskReadTime: UInt64
    public var diskWriteTime: UInt64
    public var diskReadBytes: UInt64
    public var diskWriteBytes: UInt64
    public var diskDevice: String
    public var netRx: UInt64
    public var netTx: UInt64
    public var netIface: String
    public var linkMbps: Double
    public var wifi: Bool
    var cpuMeasured = true
    var externalDiskServiceTime: [UInt64: UInt64]? = nil
    /// What tells a late tick from a sleep. Nil when not read.
    var wakefulness: Wakefulness? = nil
}

/// Two clocks read together, and the kernel's record of when the Mac last woke and booted.
/// Between two readings the continuous clock runs through a sleep and the awake one stops, so
/// their difference is the time slept; the kernel's record is a second witness. Both clocks
/// belong to the machine, not the process, so a reading kept from before a restart serves too.
struct Wakefulness: Equatable, Sendable {
    /// `CLOCK_MONOTONIC_RAW`, nanoseconds.
    var continuous: UInt64
    /// `CLOCK_UPTIME_RAW`, nanoseconds.
    var awake: UInt64
    /// `kern.waketime` as Unix seconds; 0 when the Mac has not slept since boot.
    var wokeAt: Double
    /// `kern.boottime` as Unix seconds.
    var bootedAt: Double

    static func read() -> Wakefulness? {
        func seconds(_ name: String) -> Double? {
            var value = timeval()
            var size = MemoryLayout<timeval>.size
            guard sysctlbyname(name, &value, &size, nil, 0) == 0 else { return nil }
            return Double(value.tv_sec) + Double(value.tv_usec) / 1e6
        }
        guard let woke = seconds("kern.waketime"), let booted = seconds("kern.boottime") else { return nil }
        return Wakefulness(continuous: clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW), awake: clock_gettime_nsec_np(CLOCK_UPTIME_RAW),
                           wokeAt: woke, bootedAt: booted)
    }

    /// What the time since `earlier`, read at the Unix time `at`, was. Awake needs both
    /// witnesses: the awake clock kept up with the continuous one to within `slack`
    /// nanoseconds, and the Mac neither woke nor booted after `at`. Anything else is a sleep.
    func since(_ earlier: Wakefulness, at: Double, slack: UInt64) -> Watching {
        guard bootedAt <= at, wokeAt <= at, continuous >= earlier.continuous, awake >= earlier.awake else { return .slept }
        let elapsed = continuous - earlier.continuous
        let up = awake - earlier.awake
        return elapsed <= up || elapsed - up < slack ? .awake : .slept
    }

    /// Kept in the database's `meta` between runs.
    var stored: String { "\(continuous) \(awake) \(wokeAt) \(bootedAt)" }

    init(continuous: UInt64, awake: UInt64, wokeAt: Double, bootedAt: Double = 0) {
        self.continuous = continuous
        self.awake = awake
        self.wokeAt = wokeAt
        self.bootedAt = bootedAt
    }

    init?(stored: String) {
        let parts = stored.split(separator: " ")
        guard parts.count == 4, let continuous = UInt64(parts[0]), let awake = UInt64(parts[1]),
              let woke = Double(parts[2]), let booted = Double(parts[3]) else { return nil }
        self.init(continuous: continuous, awake: awake, wokeAt: woke, bootedAt: booted)
    }
}

public final class SystemProbe {
    public let ncpu: Int
    private var diskBSD: String?

    public init() {
        ncpu = max(1, ProcessInfo.processInfo.processorCount)
    }

    /// Everything except the per-process sweep. The daemon measures processes itself.
    public func readSystem() -> SystemReading {
        let cpu = readCPU()
        let gpu = readGPU()
        let disk = readDisk()
        let net = readNet()
        return SystemReading(
            mono: clock_gettime_nsec_np(CLOCK_MONOTONIC),
            cpuBusy: cpu?.busy ?? 0,
            cpuTotal: cpu?.total ?? 0,
            gpuDevice: gpu.device,
            gpuTimeByPid: gpu.timeByPid,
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
            cpuMeasured: cpu != nil,
            externalDiskServiceTime: readExternalDiskServiceTime(),
            wakefulness: Wakefulness.read()
        )
    }

    private func readCPU() -> (busy: UInt32, total: UInt32)? {
        var info = host_cpu_load_info()
        var count = mach_msg_type_number_t(MemoryLayout<host_cpu_load_info>.size / MemoryLayout<integer_t>.size)
        let kr: kern_return_t = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { intPtr in
                host_statistics(mach_host_self(), HOST_CPU_LOAD_INFO, intPtr, &count)
            }
        }
        guard kr == KERN_SUCCESS else { return nil }
        let user = info.cpu_ticks.0
        let system = info.cpu_ticks.1
        let idle = info.cpu_ticks.2
        let nice = info.cpu_ticks.3
        let busy = user &+ system &+ nice
        return (busy, busy &+ idle)
    }

    /// Instantaneous device gauge. Cheap enough to read several times inside one
    /// sample period; the per-process client walk stays on the period itself.
    /// The accelerator the once-a-second gauge reads, found once and kept (🎯T5).
    private var accelerator: io_service_t = 0

    /// Called every second. It reads one property of a kept service: copying every property of
    /// every accelerator each second was a third of the daemon's sampling cost.
    public func deviceUtilization() -> Double {
        if accelerator != 0, let util = utilization(accelerator) { return min(100, max(0, util)) }
        if accelerator != 0 {
            IOObjectRelease(accelerator)
            accelerator = 0
        }
        for className in ["AGXAccelerator", "IOAccelerator"] {
            var iter: io_iterator_t = 0
            guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching(className), &iter) == KERN_SUCCESS else {
                continue
            }
            defer { IOObjectRelease(iter) }
            var service = IOIteratorNext(iter)
            while service != 0 {
                if accelerator == 0, utilization(service) != nil {
                    accelerator = service
                } else {
                    IOObjectRelease(service)
                }
                service = IOIteratorNext(iter)
            }
            if accelerator != 0 { break }
        }
        guard accelerator != 0, let util = utilization(accelerator) else { return 0 }
        return min(100, max(0, util))
    }

    private func utilization(_ service: io_service_t) -> Double? {
        guard let raw = IORegistryEntryCreateCFProperty(service, "PerformanceStatistics" as CFString, kCFAllocatorDefault, 0),
              let stats = raw.takeRetainedValue() as? NSDictionary,
              let util = stats["Device Utilization %"] as? NSNumber else { return nil }
        return util.doubleValue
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
                if let util = utilization(service) { device = max(device, util) }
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
            if let creator = registryProperty(child, "IOUserClientCreator") as? String,
               let parsed = parseCreator(creator) {
                var sum: UInt64 = 0
                if let usage = registryProperty(child, "AppUsage") as? [NSDictionary] {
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
        defer { IOObjectRelease(entry) }
        for _ in 0..<8 {
            if IOObjectConformsTo(entry, "IOBlockStorageDriver") != 0 {
                if Self.storageLocation(entry) == "External" {
                    diskBSD = largestBlockDevice() ?? ""
                    return (0, 0, 0, 0, "")
                }
                guard let stats = registryProperty(entry, "Statistics") as? NSDictionary else {
                    return (0, 0, 0, 0, bsd)
                }
                func u(_ key: String) -> UInt64 { (stats[key] as? NSNumber)?.uint64Value ?? 0 }
                return (u("Total Time (Read)"), u("Total Time (Write)"), u("Bytes (Read)"), u("Bytes (Write)"), bsd)
            }
            var parent: io_registry_entry_t = 0
            guard IORegistryEntryGetParentEntry(entry, kIOServicePlane, &parent) == KERN_SUCCESS else { break }
            IOObjectRelease(entry)
            entry = parent
        }
        return (0, 0, 0, 0, bsd)
    }

    static func storageLocation(_ driver: io_registry_entry_t) -> String? {
        let protocolInfo = IORegistryEntrySearchCFProperty(
            driver, kIOServicePlane, "Protocol Characteristics" as CFString, kCFAllocatorDefault,
            IOOptionBits(kIORegistryIterateRecursively | kIORegistryIterateParents)
        ) as? NSDictionary
        return protocolInfo?["Physical Interconnect Location"] as? String
    }

    private func readExternalDiskServiceTime() -> [UInt64: UInt64]? {
        var iter: io_iterator_t = 0
        guard IOServiceGetMatchingServices(kIOMainPortDefault, IOServiceMatching("IOBlockStorageDriver"), &iter) == KERN_SUCCESS else {
            return nil
        }
        defer { IOObjectRelease(iter) }
        var result: [UInt64: UInt64] = [:]
        while case let driver = IOIteratorNext(iter), driver != 0 {
            defer { IOObjectRelease(driver) }
            var id: UInt64 = 0
            guard Self.storageLocation(driver) == "External",
                  IORegistryEntryGetRegistryEntryID(driver, &id) == KERN_SUCCESS,
                  let stats = registryProperty(driver, "Statistics") as? NSDictionary,
                  let read = stats["Total Time (Read)"] as? NSNumber,
                  let write = stats["Total Time (Write)"] as? NSNumber else { continue }
            result[id] = read.uint64Value &+ write.uint64Value
        }
        return result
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
            if Self.storageLocation(service) == "Internal", let props = registryProperties(service),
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

    private func readNet() -> (rx: UInt64, tx: UInt64, iface: String, linkMbps: Double, wifi: Bool) {
        let iface = primaryInterface() ?? "en0"
        let counters = interfaceCounters(iface)
        let rx = counters?.rx ?? 0
        let tx = counters?.tx ?? 0
        let baud = counters?.baud ?? 0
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

    /// 64-bit byte counters from the routing socket. `getifaddrs` reports 32-bit counters that wrap at 4 GiB.
    private func interfaceCounters(_ name: String) -> (rx: UInt64, tx: UInt64, baud: UInt64)? {
        let index = if_nametoindex(name)
        guard index != 0 else { return nil }
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, 0, NET_RT_IFLIST2, Int32(index)]
        var size = 0
        guard sysctl(&mib, UInt32(mib.count), nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, UInt32(mib.count), &buffer, &size, nil, 0) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw -> (UInt64, UInt64, UInt64)? in
            var offset = 0
            while offset + MemoryLayout<if_msghdr>.size <= size {
                let header = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr.self)
                let length = Int(header.ifm_msglen)
                guard length > 0, offset + length <= size else { return nil }
                if Int32(header.ifm_type) == RTM_IFINFO2,
                   length >= MemoryLayout<if_msghdr2>.size {
                    let info = raw.loadUnaligned(fromByteOffset: offset, as: if_msghdr2.self)
                    if info.ifm_index == UInt16(index) {
                        return (info.ifm_data.ifi_ibytes, info.ifm_data.ifi_obytes, UInt64(info.ifm_data.ifi_baudrate))
                    }
                }
                offset += length
            }
            return nil
        }
    }

    private func primaryInterface() -> String? {
        guard let store = SCDynamicStoreCreate(nil, "loadmon" as CFString, nil, nil),
              let value = SCDynamicStoreCopyValue(store, "State:/Network/Global/IPv4" as CFString) as? NSDictionary,
              let name = value["PrimaryInterface"] as? String,
              !name.isEmpty
        else { return nil }
        return name
    }
}

/// One property, not the whole dictionary: the per-tick reads need one or two keys (🎯T5).
private func registryProperty(_ entry: io_registry_entry_t, _ key: String) -> Any? {
    IORegistryEntryCreateCFProperty(entry, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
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
