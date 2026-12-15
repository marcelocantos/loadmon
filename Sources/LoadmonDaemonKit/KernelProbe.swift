// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// One process as the kernel lists it: its BSD info, readable for every process, whoever owns it.
public struct KernelProc: Equatable, Sendable {
    public var pid: Int32
    public var ppid: Int32
    public var uid: UInt32
    public var startUs: UInt64
    public var kname: String
    public var pgid: Int32
    public var tdev: Int32
    public var tpgid: Int32
    public var zombie: Bool

    public init(pid: Int32, ppid: Int32, uid: UInt32, startUs: UInt64, kname: String,
                pgid: Int32 = 0, tdev: Int32 = -1, tpgid: Int32 = 0, zombie: Bool = false) {
        self.pid = pid
        self.ppid = ppid
        self.uid = uid
        self.startUs = startUs
        self.kname = kname
        self.pgid = pgid
        self.tdev = tdev
        self.tpgid = tpgid
        self.zombie = zombie
    }
}

/// Cumulative counters from `proc_pid_rusage`. CPU is already in nanoseconds.
public struct ProcUsage: Equatable, Sendable {
    public var ownNs: UInt64
    public var childNs: UInt64
    public var footprint: UInt64
    public var readBytes: UInt64
    public var writtenBytes: UInt64

    public init(ownNs: UInt64, childNs: UInt64, footprint: UInt64, readBytes: UInt64, writtenBytes: UInt64) {
        self.ownNs = ownNs
        self.childNs = childNs
        self.footprint = footprint
        self.readBytes = readBytes
        self.writtenBytes = writtenBytes
    }
}

/// What the daemon keeps about a process besides its counters. Section 6.2 of docs/design.md.
public struct ProcFacts: Equatable, Sendable {
    public var exe: String
    public var invoked: String
    public var script: String
    public var cwd: String
    public var stamps: [String: String]
    public var responsible: Int32
    /// The AVD an Android emulator's qemu process was started with (`-avd <name>`), else empty (🎯T64).
    public var avd: String

    public init(exe: String = "", invoked: String = "", script: String = "", cwd: String = "",
                stamps: [String: String] = [:], responsible: Int32 = 0, avd: String = "") {
        self.exe = exe
        self.invoked = invoked
        self.script = script
        self.cwd = cwd
        self.stamps = stamps
        self.responsible = responsible
        self.avd = avd
    }
}

/// How an Android emulator's qemu process names its virtual device (🎯T64).
enum EmulatorArguments {
    static let programPrefix = "qemu-system"
    static let avdFlag = "-avd"
}

/// The kernel, or a fake of it in tests.
public protocol ProcessSource {
    /// Nil means the snapshot failed. An empty array is a successful listing.
    func list() -> [KernelProc]?
    func usage(_ pid: Int32) -> ProcUsage?
    func facts(_ proc: KernelProc) -> ProcFacts
    func cwd(_ pid: Int32) -> String?
}

/// Environment keys whose values may leave the kernel's buffer. Nothing else is copied.
public enum StampKeys {
    public static let owner = "LOADMON_OWNER"
    public static let t3Thread = "T3CODE_THREAD_ID"
    public static let claudeSession = "CLAUDE_CODE_SESSION_ID"
    public static let simulatorID = "SIMULATOR_UDID"
    public static let simulatorName = "SIMULATOR_DEVICE_NAME"
    public static let all = [owner, t3Thread, claudeSession, simulatorID, simulatorName]
    static let maxValueBytes = 200
}

/// Program names after which the first argument names the real program.
enum Interpreters {
    static let exact: Set<String> = ["Python", "node", "bun", "deno", "ruby", "perl", "sh", "bash", "zsh"]

    static func contains(_ name: String) -> Bool {
        exact.contains(name) || name.hasPrefix("python")
    }
}

public final class KernelProbe: ProcessSource {
    private let timebaseNumer: UInt64
    private let timebaseDenom: UInt64
    private typealias ResponsibleFn = @convention(c) (pid_t) -> pid_t
    private let responsibleFn: ResponsibleFn?

    public init() {
        var timebase = mach_timebase_info_data_t(numer: 1, denom: 1)
        mach_timebase_info(&timebase)
        timebaseNumer = UInt64(timebase.numer)
        timebaseDenom = UInt64(max(1, timebase.denom))
        // Private symbol. Rule 6 of attribution is skipped when it is missing.
        let handle = UnsafeMutableRawPointer(bitPattern: -2)
        responsibleFn = dlsym(handle, "responsibility_get_pid_responsible_for_pid")
            .map { unsafeBitCast($0, to: ResponsibleFn.self) }
    }

    /// Every process, from `proc_listallpids` and one lookup per pid (🎯T31).
    ///
    /// Not `sysctl kern.proc.all`: XNU answers that by visiting every process in turn and
    /// waiting, uninterruptibly, for any process in the middle of an exec to finish it
    /// (`proc_iterate` takes `proc_find`, which waits on `P_REF_IN_EXEC`, then `proc_transwait`,
    /// which sleeps while `P_LINTRANSIT` is set from the start of an exec until its image is
    /// loaded). One stalled exec stops every such caller. `proc_listallpids` copies the pid
    /// table under the list lock without waiting on any process, and a per-pid lookup can wait
    /// only on that one pid. The sampler bounds even that wait (`ProcessListWatch`).
    public func list() -> [KernelProc]? {
        guard let pids = KernelProbe.allPids() else { return nil }
        var out: [KernelProc] = []
        out.reserveCapacity(pids.count)
        for pid in pids where pid > 0 {
            if let proc = KernelProbe.bsdInfo(pid) ?? KernelProbe.kinfo(pid) { out.append(proc) }
        }
        return out
    }

    /// Room for processes that start between counting and copying.
    static let pidHeadroom = 256
    static let pidListAttempts = 4
    /// The kernel's `p_comm` holds MAXCOMLEN characters.
    static let commBytes = Int(MAXCOMLEN)

    /// The pid table. `proc_listallpids(nil, 0)` gives a count; the filled call returns how many
    /// pids it copied, which equals the capacity when the buffer was too small.
    static func allPids(list: (UnsafeMutableRawPointer?, Int32) -> Int32 = { proc_listallpids($0, $1) }) -> [Int32]? {
        let counted = list(nil, 0)
        guard counted > 0 else { return nil }
        var capacity = Int(counted) + pidHeadroom
        for _ in 0..<pidListAttempts {
            var pids = [Int32](repeating: 0, count: capacity)
            let bytes = Int32(capacity * MemoryLayout<Int32>.stride)
            let copied = pids.withUnsafeMutableBytes { list($0.baseAddress, bytes) }
            guard copied > 0 else { return nil }
            if Int(copied) < capacity { return Array(pids.prefix(Int(copied))) }
            capacity *= 2
        }
        return nil
    }

    /// `PROC_PIDTBSDINFO`: this user's processes. The kernel refuses it for another user's.
    static func bsdInfo(_ pid: Int32) -> KernelProc? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        // `pbi_comm` keeps one byte fewer than the kernel's `p_comm` (15, not 16). `pbi_name` is
        // the same exec'd name kept longer, so its first 16 bytes are `p_comm` whenever it
        // extends `pbi_comm`. Matched `KERN_PROC_PID` for all 936 readable processes.
        let comm = withUnsafeBytes(of: info.pbi_comm) { Array($0.prefix { $0 != 0 }) }
        let name = withUnsafeBytes(of: info.pbi_name) { Array($0.prefix { $0 != 0 }) }
        let kname = String(decoding: name.starts(with: comm) && !name.isEmpty ? Array(name.prefix(KernelProbe.commBytes)) : comm,
                           as: UTF8.self)
        return KernelProc(
            pid: Int32(info.pbi_pid),
            ppid: Int32(info.pbi_ppid),
            uid: info.pbi_uid,
            startUs: info.pbi_start_tvsec * 1_000_000 + info.pbi_start_tvusec,
            kname: kname,
            pgid: Int32(info.pbi_pgid),
            tdev: Int32(bitPattern: info.e_tdev),
            tpgid: Int32(bitPattern: info.e_tpgid),
            zombie: info.pbi_status == UInt32(SZOMB)
        )
    }

    /// `KERN_PROC_PID`: readable for every process and every state, zombies included. It waits
    /// only on this pid's own exec, never on another process.
    static func kinfo(_ pid: Int32) -> KernelProc? {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, pid]
        var row = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, UInt32(mib.count), &row, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.stride,
              row.kp_proc.p_pid == pid else { return nil }
        return KernelProbe.row(row)
    }

    static func row(_ row: kinfo_proc) -> KernelProc {
        let start = row.kp_proc.p_un.__p_starttime
        let startUs = UInt64(max(0, start.tv_sec)) * 1_000_000 + UInt64(max(0, Int64(start.tv_usec)))
        let kname = withUnsafePointer(to: row.kp_proc.p_comm) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: row.kp_proc.p_comm)) {
                String(cString: $0)
            }
        }
        return KernelProc(
            pid: row.kp_proc.p_pid,
            ppid: row.kp_eproc.e_ppid,
            uid: row.kp_eproc.e_ucred.cr_uid,
            startUs: startUs,
            kname: kname,
            pgid: row.kp_eproc.e_pgid,
            tdev: row.kp_eproc.e_tdev,
            tpgid: row.kp_eproc.e_tpgid,
            zombie: row.kp_proc.p_stat == CChar(SZOMB)
        )
    }

    public func usage(_ pid: Int32) -> ProcUsage? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        guard result == 0 else { return nil }
        return ProcUsage(
            ownNs: nanoseconds(info.ri_user_time &+ info.ri_system_time),
            childNs: nanoseconds(info.ri_child_user_time &+ info.ri_child_system_time),
            footprint: info.ri_phys_footprint,
            readBytes: info.ri_diskio_bytesread,
            writtenBytes: info.ri_diskio_byteswritten
        )
    }

    /// Bytes this process has written through the file system, whether or not they have reached the disk yet.
    /// `ri_diskio_byteswritten` misses a SQLite WAL that the kernel flushes later on nobody's account.
    public func logicalWrites(_ pid: Int32) -> UInt64? {
        var info = rusage_info_v4()
        let result = withUnsafeMutablePointer(to: &info) { ptr in
            ptr.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid, RUSAGE_INFO_V4, $0)
            }
        }
        return result == 0 ? info.ri_logical_writes : nil
    }

    public func facts(_ proc: KernelProc) -> ProcFacts {
        var facts = ProcFacts()
        facts.exe = executablePath(proc.pid) ?? ""
        if let args = KernelProbe.readArguments(pid: proc.pid, kname: proc.kname) {
            facts.invoked = args.invoked
            facts.script = args.script
            facts.stamps = args.stamps
            facts.avd = args.avd
        }
        facts.cwd = cwd(proc.pid) ?? ""
        if let responsibleFn {
            let responsible = responsibleFn(proc.pid)
            facts.responsible = responsible > 0 && responsible != proc.pid ? responsible : 0
        }
        return facts
    }

    public func cwd(_ pid: Int32) -> String? {
        var info = proc_vnodepathinfo()
        let size = Int32(MemoryLayout<proc_vnodepathinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, size) == size else { return nil }
        let path = withUnsafePointer(to: info.pvi_cdir.vip_path) { ptr in
            ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
        }
        return path.isEmpty ? nil : path
    }

    func executablePath(_ pid: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN) * 4)
        let count = proc_pidpath(pid, &buffer, UInt32(buffer.count))
        guard count > 0 else { return nil }
        return String(cString: buffer)
    }

    private func nanoseconds(_ ticks: UInt64) -> UInt64 {
        // Split to avoid overflow: ticks * numer can exceed 64 bits after months of CPU.
        let whole = ticks / timebaseDenom
        let rest = ticks % timebaseDenom
        return whole * timebaseNumer + rest * timebaseNumer / timebaseDenom
    }

    /// Reads `KERN_PROCARGS2` for `pid` and keeps only what section 7.2 allows.
    static func readArguments(pid: Int32, kname: String) -> (invoked: String, script: String, stamps: [String: String], avd: String)? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0 else { return nil }
        return buffer.withUnsafeBytes { raw in
            parseArguments(UnsafeRawBufferPointer(rebasing: raw.prefix(size)), kname: kname)
        }
    }

    /// The block is: argc, the exec path, padding NULs, argc arguments, then the environment.
    /// Only the exec path, one argument when the program is an interpreter, and the values
    /// of `StampKeys.all` become Swift strings. Every other byte stays in the kernel's copy.
    static func parseArguments(_ raw: UnsafeRawBufferPointer, kname: String) -> (invoked: String, script: String, stamps: [String: String], avd: String)? {
        let count = raw.count
        guard count > 4 else { return nil }
        let argc = Int(raw.loadUnaligned(fromByteOffset: 0, as: Int32.self))
        guard argc >= 0, argc < 1 << 20 else { return nil }
        var index = 4
        func stringEnd(from start: Int) -> Int {
            var end = start
            while end < count, raw[end] != 0 { end += 1 }
            return end
        }
        let execEnd = stringEnd(from: index)
        let execPath = String(decoding: UnsafeRawBufferPointer(rebasing: raw[index..<execEnd]), as: UTF8.self)
        index = execEnd
        while index < count, raw[index] == 0 { index += 1 }
        let invoked = (execPath as NSString).lastPathComponent

        var script = ""
        var avd = ""
        var afterAVDFlag = false
        let isEmulator = invoked.hasPrefix(EmulatorArguments.programPrefix) || kname.hasPrefix(EmulatorArguments.programPrefix)
        var argumentIndex = 0
        while argumentIndex < argc, index < count {
            let end = stringEnd(from: index)
            if isEmulator, avd.isEmpty {
                // The value of `-avd` is the one other argument that becomes a Swift string.
                let text = String(decoding: UnsafeRawBufferPointer(rebasing: raw[index..<min(end, index + WorkloadKey.maxID)]), as: UTF8.self)
                if afterAVDFlag { avd = text }
                afterAVDFlag = text == EmulatorArguments.avdFlag
            }
            if argumentIndex == 1, Interpreters.contains(invoked) || Interpreters.contains(kname),
               end > index, raw[index] != UInt8(ascii: "-") {
                let text = String(decoding: UnsafeRawBufferPointer(rebasing: raw[index..<min(end, index + Int(MAXPATHLEN))]), as: UTF8.self)
                let base = (text as NSString).lastPathComponent
                script = (base as NSString).deletingPathExtension
            }
            index = end + 1
            argumentIndex += 1
        }

        var stamps: [String: String] = [:]
        let wanted: [(name: [UInt8], key: String)] = StampKeys.all.map { (Array(($0 + "=").utf8), $0) }
        while index < count {
            let end = stringEnd(from: index)
            if end == index { break }
            for candidate in wanted where end - index > candidate.name.count {
                var matches = true
                for (offset, byte) in candidate.name.enumerated() where raw[index + offset] != byte {
                    matches = false
                    break
                }
                if matches {
                    let valueStart = index + candidate.name.count
                    let valueEnd = min(end, valueStart + StampKeys.maxValueBytes)
                    stamps[candidate.key] = String(decoding: UnsafeRawBufferPointer(rebasing: raw[valueStart..<valueEnd]), as: UTF8.self)
                }
            }
            index = end + 1
        }
        return (invoked, script, stamps, avd)
    }

    /// The argument vector of one pid, from `KERN_PROCARGS2`. The environment is not copied.
    /// A pid that is already gone, or a block larger than `MemoryRule.maxProbeBytes`, returns nil.
    static func argumentList(pid: Int32) -> ProcessArguments? {
        guard pid > 0 else { return nil }
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > MemoryLayout<Int32>.size,
              size <= MemoryRule.maxProbeBytes else { return nil }
        var buffer = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buffer, &size, nil, 0) == 0, size <= buffer.count else { return nil }
        return buffer.withUnsafeBytes { raw in
            parseArgumentList(UnsafeRawBufferPointer(rebasing: raw.prefix(size)))
        }
    }

    /// argc, the exec path, padding NULs, then argc argument strings. Stops before the environment.
    static func parseArgumentList(_ raw: UnsafeRawBufferPointer) -> ProcessArguments? {
        let count = raw.count
        guard count > MemoryLayout<Int32>.size else { return nil }
        let argc = Int(raw.loadUnaligned(fromByteOffset: 0, as: Int32.self))
        guard argc >= 0, argc < 1 << 20 else { return nil }
        var index = MemoryLayout<Int32>.size
        func stringEnd(from start: Int) -> Int {
            var end = start
            while end < count, raw[end] != 0 { end += 1 }
            return end
        }
        index = stringEnd(from: index)
        while index < count, raw[index] == 0 { index += 1 }

        var arguments: [String] = []
        var truncated = false
        var used = 0
        var seen = 0
        while seen < argc, seen < MemoryRule.maxArguments {
            if index >= count { truncated = true; break }
            let end = stringEnd(from: index)
            let rawCount = end - index
            if rawCount > MemoryRule.maxArgumentBytes { truncated = true }
            let sliceEnd = min(end, index + MemoryRule.maxArgumentBytes)
            let text = TextSafety.clean(
                String(decoding: UnsafeRawBufferPointer(rebasing: raw[index..<sliceEnd]), as: UTF8.self),
                limit: MemoryRule.maxArgumentBytes)
            let bytes = text.utf8.count
            if used + bytes > MemoryRule.maxArgumentListBytes {
                truncated = true
                break
            }
            arguments.append(text)
            used += bytes
            seen += 1
            if end >= count {
                if seen < argc { truncated = true }
                break
            }
            index = end + 1
        }
        if seen < argc { truncated = true }
        return ProcessArguments(arguments: arguments, truncated: truncated)
    }
}

/// One process's argument vector, bounded. `truncated` is set when the kernel's vector did not fit.
public struct ProcessArguments: Equatable, Sendable {
    public var arguments: [String]
    public var truncated: Bool
}

/// Whole-machine memory and disk figures that `SystemProbe` does not read.
public struct HostMemory: Equatable, Sendable {
    public var usedPercent: Double
    public var pressure: Int
    /// Swap in use: memory paged out to the swap files. Not disk space.
    public var swapUsed: UInt64
    /// Swap allocated: the size of the swap files on the VM volume, which shares the APFS
    /// container's free space with the Data volume. Nil when the kernel would not say.
    public var swapAllocated: UInt64?
    var measured = true
}

public struct VolumeSpace: Equatable, Sendable {
    public var freeBytes: UInt64
    public var totalBytes: UInt64
    public var usedPercent: Double
}

public enum HostProbe {
    public static func memory() -> HostMemory {
        var stats = vm_statistics64()
        var count = mach_msg_type_number_t(MemoryLayout<vm_statistics64>.size / MemoryLayout<integer_t>.size)
        let kr = withUnsafeMutablePointer(to: &stats) { ptr in
            ptr.withMemoryRebound(to: integer_t.self, capacity: Int(count)) {
                host_statistics64(mach_host_self(), HOST_VM_INFO64, $0, &count)
            }
        }
        var used = 0.0
        if kr == KERN_SUCCESS {
            let page = UInt64(vm_kernel_page_size)
            let anonymous = UInt64(stats.internal_page_count)
            let purgeable = UInt64(stats.purgeable_count)
            let pages = (anonymous > purgeable ? anonymous - purgeable : 0)
                + UInt64(stats.wire_count) + UInt64(stats.compressor_page_count)
            let total = ProcessInfo.processInfo.physicalMemory
            if total > 0 { used = min(100, 100 * Double(pages * page) / Double(total)) }
        }
        var level: Int32 = 1
        var size = MemoryLayout<Int32>.size
        let pressureRead = sysctlbyname("kern.memorystatus_vm_pressure_level", &level, &size, nil, 0) == 0
            && [1, 2, 4].contains(Int(level))
        let pressure = pressureRead ? Int(level) : 1
        var swap = xsw_usage()
        size = MemoryLayout<xsw_usage>.size
        let swapRead = sysctlbyname("vm.swapusage", &swap, &size, nil, 0) == 0
        return HostMemory(usedPercent: used, pressure: pressure, swapUsed: swapRead ? swap.xsu_used : 0,
                          swapAllocated: swapRead ? swap.xsu_total : nil, measured: kr == KERN_SUCCESS && pressureRead)
    }

    public static func volume(_ path: String) -> VolumeSpace? {
        var info = statfs()
        guard statfs(path, &info) == 0, info.f_blocks > 0 else { return nil }
        let block = UInt64(info.f_bsize)
        let free = UInt64(info.f_bavail) * block
        let total = UInt64(info.f_blocks) * block
        let used = total > free ? 100 * Double(total - free) / Double(total) : 0
        return VolumeSpace(freeBytes: free, totalBytes: total, usedPercent: used)
    }
}
