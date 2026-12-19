// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Finds the processes connected to a Unix socket, for the one moment a container is launched
/// (🎯T46). A connected client socket records the path it connected to (`unsi_caddr`); the
/// listener's accepted sockets record none. Readable for the user's own processes without root.
enum DockerSocketClients {
    /// Descriptors read per process. A process with more is not a Docker client we need to find.
    static let fdLimit = 1024
    static let processLimit = 4096
    /// The whole scan gives up after this long, keeping what it found.
    static let budgetSeconds = 1.0
    /// Only these programs count as launchers. Anything else connected to the socket (a `curl`
    /// that polls stats, an IDE's Docker plugin, another monitor) says nothing about who created
    /// a container, and a lone one of them must not be mistaken for the launcher that was missed.
    /// A program that uses the Engine API directly is not found this way; the label and mount
    /// metadata cover what they can of it.
    static let launcherNames: Set<String> = ["docker", "docker-compose", "com.docker.cli"]

    /// The pids that may have launched a container: docker CLI processes, not this daemon or its children.
    static func launchers(in processes: [KernelProc], ownPid: Int32) -> [Int32] {
        processes.filter { launcherNames.contains($0.kname) && $0.pid != ownPid && $0.ppid != ownPid }.map(\.pid)
    }

    /// The pids among `processes` with a socket connected to one of `paths`, in the order given.
    static func connected(to paths: Set<String>, among processes: [Int32],
                          budget: Double = budgetSeconds, descriptors: Int = fdLimit) -> [Int32] {
        guard !paths.isEmpty else { return [] }
        let deadline = DispatchTime.now() + budget
        var found: [Int32] = []
        for pid in processes.prefix(processLimit) where pid > 0 {
            if DispatchTime.now() > deadline { break }
            if holdsConnection(pid, to: paths, descriptors: descriptors) { found.append(pid) }
        }
        return found
    }

    private static func holdsConnection(_ pid: Int32, to paths: Set<String>, descriptors: Int) -> Bool {
        let stride = MemoryLayout<proc_fdinfo>.stride
        let needed = proc_pidinfo(pid, PROC_PIDLISTFDS, 0, nil, 0)
        guard needed > 0 else { return false }
        let capacity = min(Int(needed) / stride + 8, descriptors)
        var fds = [proc_fdinfo](repeating: proc_fdinfo(), count: capacity)
        let got = fds.withUnsafeMutableBytes { buffer in
            proc_pidinfo(pid, PROC_PIDLISTFDS, 0, buffer.baseAddress, Int32(buffer.count))
        }
        guard got > 0 else { return false }
        let size = Int32(MemoryLayout<socket_fdinfo>.size)
        for fd in fds.prefix(Int(got) / stride) where fd.proc_fdtype == UInt32(PROX_FDTYPE_SOCKET) {
            var info = socket_fdinfo()
            guard proc_pidfdinfo(pid, fd.proc_fd, PROC_PIDFDSOCKETINFO, &info, size) == size,
                  info.psi.soi_family == AF_UNIX else { continue }
            let peer = withUnsafeBytes(of: info.psi.soi_proto.pri_un.unsi_caddr.ua_sun.sun_path) { raw in
                String(cString: raw.bindMemory(to: CChar.self).baseAddress!)
            }
            if paths.contains(peer) { return true }
        }
        return false
    }
}

/// A long-lived `curl` on the Engine's `/events`, restarted when it ends. Calls `handler` for
/// each container create and start, one at a time on its own thread. Events missed while the
/// stream is down are not replayed: a replay would look for launchers long after they left.
final class DockerEventStream {
    static let reconnectSeconds = 10.0
    static let idleSeconds = 2.0
    static let lineLimit = 64 * 1024

    private let socket: () -> String?
    private let handler: (DockerEvent) -> Void
    private let lock = NSLock()
    private var stopped = false
    private var process: Process?

    init(socket: @escaping () -> String?, handler: @escaping (DockerEvent) -> Void) {
        self.socket = socket
        self.handler = handler
        let thread = Thread { [weak self] in self?.run() }
        thread.name = "loadmon-docker-events"
        thread.qualityOfService = .utility
        thread.start()
    }

    func stop() {
        lock.lock()
        stopped = true
        let running = process
        lock.unlock()
        running?.terminate()
    }

    private var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }

    private func run() {
        while !isStopped {
            guard let socket = socket() else {
                Thread.sleep(forTimeInterval: Self.idleSeconds)
                continue
            }
            stream(socket: socket)
            if !isStopped { Thread.sleep(forTimeInterval: Self.reconnectSeconds) }
        }
    }

    private func stream(socket: String) {
        let curl = Process()
        curl.executableURL = URL(fileURLWithPath: "/usr/bin/curl")
        let filter = DockerEvent.filter.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? ""
        curl.arguments = ["--disable", "--fail", "--silent", "--no-buffer", "--unix-socket", socket,
                          "http://localhost/events?filters=" + filter]
        let pipe = Pipe()
        curl.standardOutput = pipe
        curl.standardError = FileHandle.nullDevice
        curl.standardInput = FileHandle.nullDevice
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        do { try curl.run() } catch {
            lock.unlock()
            return
        }
        process = curl
        lock.unlock()
        defer {
            curl.terminate()
            lock.lock()
            process = nil
            lock.unlock()
        }
        var pending = Data()
        let newline = UInt8(ascii: "\n")
        while true {
            let chunk = pipe.fileHandleForReading.availableData
            if chunk.isEmpty { return }
            pending.append(chunk)
            while let end = pending.firstIndex(of: newline) {
                let line = pending[pending.startIndex..<end]
                pending.removeSubrange(pending.startIndex...end)
                if let event = DockerEvent.parse(String(decoding: line, as: UTF8.self)) { handler(event) }
            }
            // A line that never ends is not the Engine's. Drop it rather than grow.
            if pending.count > Self.lineLimit { pending.removeAll() }
        }
    }
}
