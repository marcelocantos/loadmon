// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

/// Wire types for newline-delimited JSON over the probe's Unix domain socket.
struct ProbeFactTarget: Codable, Equatable, Sendable {
    var pid: Int32
    var kname: String
}

struct ProbeRequest: Codable, Equatable, Sendable {
    var op: String
    var pids: [Int32]?
    var facts: [ProbeFactTarget]?
    var cwds: [Int32]?
}

struct ProbeUsage: Codable, Equatable, Sendable {
    var ownNs: UInt64
    var childNs: UInt64
    var footprint: UInt64
    var readBytes: UInt64
    var writtenBytes: UInt64

    init(_ usage: ProcUsage) {
        ownNs = usage.ownNs
        childNs = usage.childNs
        footprint = usage.footprint
        readBytes = usage.readBytes
        writtenBytes = usage.writtenBytes
    }

    var procUsage: ProcUsage {
        ProcUsage(ownNs: ownNs, childNs: childNs, footprint: footprint, readBytes: readBytes, writtenBytes: writtenBytes)
    }
}

struct ProbeFacts: Codable, Equatable, Sendable {
    var exe: String
    var invoked: String
    var script: String
    var cwd: String
    var stamps: [String: String]
    var responsible: Int32

    init(_ facts: ProcFacts) {
        exe = facts.exe
        invoked = facts.invoked
        script = facts.script
        cwd = facts.cwd
        stamps = facts.stamps
        responsible = facts.responsible
    }

    var procFacts: ProcFacts {
        ProcFacts(exe: exe, invoked: invoked, script: script, cwd: cwd, stamps: stamps, responsible: responsible)
    }
}

struct ProbeReply: Codable, Equatable, Sendable {
    var ok: Bool
    var version: String?
    var uid: UInt32?
    var usage: [String: ProbeUsage]?
    var facts: [String: ProbeFacts]?
    var cwds: [String: String]?
    var error: String?
}

enum ProbeSocket {
    static let maxLineBytes = 4 * 1024 * 1024

    static func makeAddress(_ path: String) -> sockaddr_un? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard !bytes.isEmpty, bytes.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            raw.initializeMemory(as: UInt8.self, repeating: 0)
            for (index, byte) in bytes.enumerated() { raw[index] = byte }
        }
        addr.sun_len = UInt8(MemoryLayout<sockaddr_un>.size)
        return addr
    }

    static func setTimeouts(_ fd: Int32, seconds: Double) {
        var tv = timeval(
            tv_sec: Int(seconds.rounded(.down)),
            tv_usec: __darwin_suseconds_t(((seconds - seconds.rounded(.down)) * 1_000_000).rounded())
        )
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        var one: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
    }

    static func peerUID(of fd: Int32) -> uid_t? {
        var cred = xucred()
        var len = socklen_t(MemoryLayout<xucred>.size)
        guard getsockopt(fd, SOL_LOCAL, LOCAL_PEERCRED, &cred, &len) == 0,
              cred.cr_version == XUCRED_VERSION else { return nil }
        return cred.cr_uid
    }

    static func consoleUID() -> uid_t? {
        var st = stat()
        guard stat("/dev/console", &st) == 0 else { return nil }
        return st.st_uid
    }

    static func writeAll(_ fd: Int32, data: Data) -> Bool {
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return true }
            var sent = 0
            while sent < raw.count {
                let n = Darwin.write(fd, base.advanced(by: sent), raw.count - sent)
                if n > 0 {
                    sent += n
                } else if n < 0, errno == EINTR {
                    continue
                } else {
                    return false
                }
            }
            return true
        }
    }

    /// Reads one `\n`-terminated line from `fd`, preserving any trailing bytes in `buffer`.
    static func readLine(_ fd: Int32, buffer: inout Data) -> Data? {
        var chunk = [UInt8](repeating: 0, count: 4096)
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = Data(buffer[..<nl])
                buffer.removeSubrange(...nl)
                return line
            }
            if buffer.count >= maxLineBytes { return nil }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n > 0 {
                buffer.append(contentsOf: chunk[..<n])
            } else if n < 0, errno == EINTR {
                continue
            } else {
                return nil
            }
        }
    }
}

/// Narrow, read-only root probe server (`loadmond`). Holds no database, no rules, and no TCP listener.
/// Accepts connections only from the allowed UID verified by the kernel via `LOCAL_PEERCRED`.
public final class RootProbeServer: @unchecked Sendable {
    public let socketPath: String
    public let version: String
    private let source: ProcessSource
    private let explicitAllowedUID: uid_t?
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var stopping = false
    private var acceptThread: Thread?

    public init(socketPath: String = RootProbe.defaultSocketPath, source: ProcessSource = KernelProbe(),
                version: String = "0.12.0", allowedUID: uid_t? = nil) {
        self.socketPath = socketPath
        self.source = source
        self.version = version
        self.explicitAllowedUID = allowedUID
    }

    deinit {
        stop()
    }

    public func start() throws {
        guard var addr = ProbeSocket.makeAddress(socketPath) else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENAMETOOLONG),
                          userInfo: [NSLocalizedDescriptionKey: "socket path too long: \(socketPath)"])
        }
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        _ = unlink(socketPath)
        let bound = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard bound == 0 else {
            let code = Int(errno)
            close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: code)
        }
        // When running as root, allow the console user to connect; LOCAL_PEERCRED enforces UID on accept.
        let mode: mode_t = geteuid() == 0 ? 0o666 : 0o600
        _ = chmod(socketPath, mode)
        guard Darwin.listen(fd, 8) == 0 else {
            let code = Int(errno)
            close(fd)
            _ = unlink(socketPath)
            throw NSError(domain: NSPOSIXErrorDomain, code: code)
        }

        lock.lock()
        listenFD = fd
        stopping = false
        lock.unlock()

        let thread = Thread { [weak self] in self?.acceptLoop(fd) }
        thread.name = "loadmond-accept"
        thread.start()
        acceptThread = thread
    }

    public func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        stopping = true
        lock.unlock()
        if fd >= 0 {
            _ = Darwin.shutdown(fd, SHUT_RDWR)
            _ = close(fd)
            _ = unlink(socketPath)
        }
    }

    private func isStopping() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopping
    }

    func permits(peerUID: uid_t) -> Bool {
        if let explicitAllowedUID { return peerUID == explicitAllowedUID }
        let euid = geteuid()
        if euid != 0 { return peerUID == euid }
        if peerUID == 0 { return true }
        if let console = ProbeSocket.consoleUID(), console != 0 { return peerUID == console }
        return false
    }

    private func acceptLoop(_ fd: Int32) {
        while !isStopping() {
            let client = Darwin.accept(fd, nil, nil)
            if client < 0 {
                if errno == EINTR { continue }
                if isStopping() { break }
                usleep(50_000)
                continue
            }
            guard let peer = ProbeSocket.peerUID(of: client), permits(peerUID: peer) else {
                _ = close(client)
                continue
            }
            ProbeSocket.setTimeouts(client, seconds: 30)
            let worker = Thread { [weak self] in self?.serve(client) }
            worker.name = "loadmond-client"
            worker.start()
        }
    }

    private func serve(_ fd: Int32) {
        defer { _ = close(fd) }
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        var buffer = Data()
        while !isStopping() {
            guard let line = ProbeSocket.readLine(fd, buffer: &buffer) else { break }
            guard !line.isEmpty else { continue }
            let reply: ProbeReply
            do {
                let request = try decoder.decode(ProbeRequest.self, from: line)
                reply = handle(request)
            } catch {
                reply = ProbeReply(ok: false, error: "bad request")
            }
            guard var payload = try? encoder.encode(reply) else { break }
            payload.append(0x0A)
            if !ProbeSocket.writeAll(fd, data: payload) { break }
        }
    }

    func handle(_ request: ProbeRequest) -> ProbeReply {
        switch request.op {
        case "version":
            return ProbeReply(ok: true, version: version, uid: geteuid())
        case "sweep":
            var usageOut: [String: ProbeUsage] = [:]
            if let pids = request.pids {
                usageOut.reserveCapacity(pids.count)
                for pid in pids {
                    if let reading = source.usage(pid) {
                        usageOut[String(pid)] = ProbeUsage(reading)
                    }
                }
            }
            var factsOut: [String: ProbeFacts] = [:]
            if let targets = request.facts {
                factsOut.reserveCapacity(targets.count)
                for target in targets {
                    let stub = KernelProc(pid: target.pid, ppid: 0, uid: 0, startUs: 0, kname: target.kname)
                    factsOut[String(target.pid)] = ProbeFacts(source.facts(stub))
                }
            }
            var cwdsOut: [String: String] = [:]
            if let cwds = request.cwds {
                cwdsOut.reserveCapacity(cwds.count)
                for pid in cwds {
                    if let dir = source.cwd(pid) { cwdsOut[String(pid)] = dir }
                }
            }
            return ProbeReply(ok: true, usage: usageOut, facts: factsOut, cwds: cwdsOut)
        default:
            return ProbeReply(ok: false, error: "unknown op")
        }
    }
}

/// Persistent Unix-socket client used by `loadmon-api` to talk to `loadmond` when present.
public final class RootProbeClient: @unchecked Sendable {
    public let socketPath: String
    private let retryInterval: Double
    private let timeoutSeconds: Double
    private let lock = NSLock()
    private var fd: Int32 = -1
    private var readBuffer = Data()
    private var lastAttempt: Double = 0
    private var connectedState = false
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(socketPath: String = RootProbe.defaultSocketPath, retryInterval: Double = 4.0, timeoutSeconds: Double = 2.0) {
        self.socketPath = socketPath
        self.retryInterval = retryInterval
        self.timeoutSeconds = timeoutSeconds
    }

    deinit {
        disconnect()
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connectedState
    }

    public func disconnect() {
        lock.lock()
        closeLocked()
        lock.unlock()
    }

    private func closeLocked() {
        if fd >= 0 {
            _ = close(fd)
            fd = -1
        }
        readBuffer.removeAll(keepingCapacity: false)
        connectedState = false
    }

    private func ensureConnectedLocked(now: Double) -> Bool {
        if fd >= 0 { return true }
        if retryInterval > 0, now - lastAttempt < retryInterval { return false }
        lastAttempt = now
        guard var addr = ProbeSocket.makeAddress(socketPath) else { return false }
        let sock = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        ProbeSocket.setTimeouts(sock, seconds: timeoutSeconds)
        let ok = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.connect(sock, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard ok == 0 else {
            _ = close(sock)
            connectedState = false
            return false
        }
        fd = sock
        readBuffer.removeAll(keepingCapacity: false)
        connectedState = true
        return true
    }

    func send(_ request: ProbeRequest, now: Double = Date().timeIntervalSince1970) -> ProbeReply? {
        lock.lock()
        defer { lock.unlock() }
        for attempt in 0..<2 {
            let hadSocket = fd >= 0
            guard ensureConnectedLocked(now: now) else { return nil }
            guard var payload = try? encoder.encode(request) else { return nil }
            payload.append(0x0A)
            if ProbeSocket.writeAll(fd, data: payload),
               let line = ProbeSocket.readLine(fd, buffer: &readBuffer),
               let reply = try? decoder.decode(ProbeReply.self, from: line),
               reply.ok {
                connectedState = true
                return reply
            }
            closeLocked()
            // Retry once immediately only if an existing persistent connection broke mid-request.
            if !hadSocket || attempt == 1 { return nil }
            lastAttempt = 0
        }
        return nil
    }

    public func version() -> String? {
        send(ProbeRequest(op: "version"))?.version
    }

    func sweep(pids: [Int32], facts: [ProbeFactTarget] = [], cwds: [Int32] = []) -> ProbeReply? {
        send(ProbeRequest(op: "sweep", pids: pids, facts: facts.isEmpty ? nil : facts, cwds: cwds.isEmpty ? nil : cwds))
    }

    public func cwd(_ pid: Int32) -> String? {
        send(ProbeRequest(op: "sweep", cwds: [pid]))?.cwds?[String(pid)]
    }
}

/// Combines local unprivileged `KernelProbe` reads with one batched root-probe sweep per tick
/// for processes belonging to other UIDs. When the probe is absent, behaves identically to `local`.
public final class ProbedProcessSource: ProcessSource, @unchecked Sendable {
    private let local: ProcessSource
    private let client: RootProbeClient?
    private let myUID: UInt32
    private let lock = NSLock()
    private var usageCache: [Int32: ProcUsage] = [:]
    private var factsCache: [Int32: ProcFacts] = [:]
    private var foreignSeen: [ProcID: (kname: String, ticks: Int)] = [:]
    private var connectedState = false
    static let kernelPid: Int32 = 0
    /// kernel_task, pid 0. Only root can measure it, so it is listed only in a tick whose sweep
    /// measured it: its CPU (VM compressor, I/O, interrupts) is several percent of a busy machine.
    private let kernelTask: () -> KernelProc?

    public init(local: ProcessSource = KernelProbe(), client: RootProbeClient? = nil, myUID: UInt32 = geteuid(),
                kernelTask: (() -> KernelProc?)? = nil) {
        self.local = local
        self.client = client
        self.myUID = myUID
        self.kernelTask = kernelTask ?? { KernelProbe.kinfo(ProbedProcessSource.kernelPid) }
    }

    public var isConnected: Bool {
        lock.lock()
        defer { lock.unlock() }
        return connectedState
    }

    public func list() -> [KernelProc]? {
        guard var procs = local.list() else { return nil }
        var foreignPids: [Int32] = []
        var factTargets: [ProbeFactTarget] = []
        var liveForeign = Set<ProcID>()

        lock.lock()
        usageCache.removeAll(keepingCapacity: true)
        factsCache.removeAll(keepingCapacity: true)
        if client != nil {
            for proc in procs where proc.uid != myUID {
                let id = ProcID(pid: proc.pid, startUs: proc.startUs)
                liveForeign.insert(id)
                foreignPids.append(proc.pid)
                let seen = foreignSeen[id]
                if seen == nil || seen!.ticks < LedgerLimits.factTicks || seen!.kname != proc.kname {
                    factTargets.append(ProbeFactTarget(pid: proc.pid, kname: proc.kname))
                }
            }
        }
        lock.unlock()

        guard let client, !foreignPids.isEmpty else {
            lock.lock()
            if client == nil { connectedState = false }
            foreignSeen = foreignSeen.filter { liveForeign.contains($0.key) }
            lock.unlock()
            return procs
        }

        let kernel = procs.contains { $0.pid == ProbedProcessSource.kernelPid } ? nil : kernelTask()
        if kernel != nil { foreignPids.append(ProbedProcessSource.kernelPid) }
        if let reply = client.sweep(pids: foreignPids, facts: factTargets) {
            var nextUsage: [Int32: ProcUsage] = [:]
            if let rawUsage = reply.usage {
                nextUsage.reserveCapacity(rawUsage.count)
                for (key, value) in rawUsage {
                    if let pid = Int32(key) { nextUsage[pid] = value.procUsage }
                }
            }
            var nextFacts: [Int32: ProcFacts] = [:]
            if let rawFacts = reply.facts {
                nextFacts.reserveCapacity(rawFacts.count)
                for (key, value) in rawFacts {
                    if let pid = Int32(key) { nextFacts[pid] = value.procFacts }
                }
            }
            lock.lock()
            usageCache = nextUsage
            factsCache = nextFacts
            connectedState = true
            var updated: [ProcID: (kname: String, ticks: Int)] = [:]
            updated.reserveCapacity(liveForeign.count)
            for proc in procs where proc.uid != myUID {
                let id = ProcID(pid: proc.pid, startUs: proc.startUs)
                let prev = foreignSeen[id]
                let ticks = (prev?.kname == proc.kname ? (prev?.ticks ?? 0) : 0) + 1
                updated[id] = (proc.kname, ticks)
            }
            foreignSeen = updated
            lock.unlock()
            if let kernel, nextUsage[ProbedProcessSource.kernelPid] != nil { procs.append(kernel) }
        } else {
            lock.lock()
            connectedState = false
            // Clear so all foreign processes get fresh facts on the first tick after reconnect.
            foreignSeen.removeAll(keepingCapacity: false)
            lock.unlock()
        }
        return procs
    }

    public func usage(_ pid: Int32) -> ProcUsage? {
        lock.lock()
        let cached = usageCache[pid]
        lock.unlock()
        if let cached { return cached }
        return local.usage(pid)
    }

    public func facts(_ proc: KernelProc) -> ProcFacts {
        lock.lock()
        let cached = factsCache[proc.pid]
        lock.unlock()
        if let cached { return cached }
        return local.facts(proc)
    }

    public func cwd(_ pid: Int32) -> String? {
        if let dir = local.cwd(pid) { return dir }
        guard isConnected, let client else { return nil }
        return client.cwd(pid)
    }
}
