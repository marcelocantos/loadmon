// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import CoreServices
import Darwin
import Foundation

/// Directories that changed under a root, from FSEvents, drained once a fold. No root needed,
/// but no pid either: who changed them is guessed from which projects were running (section 25.5).
public final class DirectoryWatch: @unchecked Sendable {
    /// Distinct directories kept between drains. A build touches thousands; the rest are dropped and counted.
    public static let pendingLimit = 50_000
    public static let latencySeconds = 5.0

    private let lock = NSLock()
    private var pending = Set<String>()
    private var dropped = 0
    private var stream: FSEventStreamRef?
    private let queue = DispatchQueue(label: "com.marcelocantos.loadmon.fsevents", qos: .background)

    public init?(root: String) {
        let context = Unmanaged.passUnretained(self).toOpaque()
        var streamContext = FSEventStreamContext(version: 0, info: context, retain: nil, release: nil, copyDescription: nil)
        let callback: FSEventStreamCallback = { _, info, count, paths, _, _ in
            guard let info else { return }
            let watch = Unmanaged<DirectoryWatch>.fromOpaque(info).takeUnretainedValue()
            let list = unsafeBitCast(paths, to: NSArray.self)
            var batch: [String] = []
            batch.reserveCapacity(count)
            for case let path as String in list { batch.append(path) }
            watch.add(batch)
        }
        // Directory events, not file events: one per directory per latency window is cheap.
        // IgnoreSelf keeps the daemon's own database writes out.
        let flags = FSEventStreamCreateFlags(kFSEventStreamCreateFlagUseCFTypes | kFSEventStreamCreateFlagIgnoreSelf)
        guard let stream = FSEventStreamCreate(nil, callback, &streamContext, [root] as CFArray,
                                               FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
                                               DirectoryWatch.latencySeconds, flags)
        else { return nil }
        self.stream = stream
        FSEventStreamSetDispatchQueue(stream, queue)
        guard FSEventStreamStart(stream) else {
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
            return nil
        }
    }

    deinit { stop() }

    public func stop() {
        guard let stream else { return }
        FSEventStreamStop(stream)
        FSEventStreamInvalidate(stream)
        FSEventStreamRelease(stream)
        self.stream = nil
    }

    /// CPU spent in the FSEvents callback since start (🎯T5).
    public var callbackCPUNs: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return callbackNs
    }
    private var callbackNs: UInt64 = 0

    private func add(_ paths: [String]) {
        let started = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)
        lock.lock()
        defer {
            callbackNs &+= clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) &- started
            lock.unlock()
        }
        for path in paths {
            var dir = path
            while dir.count > 1, dir.hasSuffix("/") { dir.removeLast() }
            if pending.count >= DirectoryWatch.pendingLimit, !pending.contains(dir) {
                dropped += 1
                continue
            }
            pending.insert(dir)
        }
    }

    /// The directories since the last drain, and how many were dropped.
    public func drain() -> (paths: Set<String>, dropped: Int) {
        lock.lock()
        defer { lock.unlock() }
        let out = (pending, dropped)
        pending = []
        dropped = 0
        return out
    }
}

/// The files a process has open for writing (section 25.5). Readable for the user's own
/// processes without root. Lossy: a file opened and closed between samples is missed.
public enum OpenFiles {
    /// `FWRITE` in `fi_openflags`.
    static let writeFlag: UInt32 = 0x0002
    public static let fdLimit = 4096

    public static func writing(_ pid: Int32) -> [String] {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return [] }
        let capacity = min(Int(needed) / stride + 16, fdLimit)
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let got = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard got > 0 else { return [] }
        var out: [String] = []
        let size = Int32(MemoryLayout<vnode_fdinfowithpath>.size)
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_VNODE) {
            var info = vnode_fdinfowithpath()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDVNODEPATHINFO, &info, size) == size else { continue }
            guard info.pfi.fi_openflags & writeFlag != 0 else { continue }
            let path = withUnsafePointer(to: info.pvip.vip_path) { ptr in
                ptr.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            if path.hasPrefix("/") { out.append(path) }
        }
        return out
    }
}
