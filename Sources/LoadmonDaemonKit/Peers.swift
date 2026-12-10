// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

/// Another Mac whose own loadmon API this daemon reaches through an SSH local forward (🎯T49).
/// The peer's API stays on its loopback. Nothing from it enters this daemon's accounting or store:
/// the forward only gives the app and `loadmonctl` a local port that is the peer's API.
public struct PeerConfig: Equatable, Sendable {
    /// Shown in the app's host picker.
    public var name: String
    /// SSH destination, as `ssh` takes it: a host name, alias or `user@host`.
    public var ssh: String
    /// The peer's API port on its own loopback.
    public var remotePort: UInt16

    public init(name: String, ssh: String, remotePort: UInt16 = LoadmonAPI.defaultPort) {
        self.name = name
        self.ssh = ssh
        self.remotePort = remotePort
    }

    /// Lower-case name with runs of anything but letters and digits as one `-`: "Monkey Man" is
    /// `monkey-man`. `loadmonctl --host` takes it.
    public var id: String { PeerConfig.slug(name) }

    public static func slug(_ text: String) -> String {
        var out = ""
        var dash = false
        for scalar in text.lowercased().unicodeScalars {
            if CharacterSet.alphanumerics.contains(scalar), scalar.isASCII {
                if dash, !out.isEmpty { out.append("-") }
                dash = false
                out.unicodeScalars.append(scalar)
            } else {
                dash = true
            }
        }
        return out
    }

    /// An SSH destination that cannot be read as an option or carry anything but a host.
    static func validDestination(_ text: String) -> Bool {
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789.-_@")
        return !text.isEmpty && text.count <= 255 && !text.hasPrefix("-")
            && text.unicodeScalars.allSatisfy { allowed.contains($0) }
    }
}

extension DaemonConfig {
    static let peerLimit = 8

    static func peerList(_ list: [Any]) throws -> [PeerConfig] {
        guard list.count <= peerLimit else { throw ConfigError.bad("peers") }
        var seen = Set<String>()
        var peers: [PeerConfig] = []
        for item in list {
            guard let object = item as? [String: Any] else { throw ConfigError.bad("peers") }
            let reader = Reader(object, path: "peers")
            guard let name = try reader.string("name"), !name.isEmpty, name.count <= 64,
                  !name.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) }),
                  !PeerConfig.slug(name).isEmpty, seen.insert(PeerConfig.slug(name)).inserted
            else { throw ConfigError.bad("peers.name") }
            guard let ssh = try reader.string("ssh"), PeerConfig.validDestination(ssh) else {
                throw ConfigError.bad("peers.ssh")
            }
            var port = Double(LoadmonAPI.defaultPort)
            try reader.number("port", &port)
            guard port >= 1, port <= Double(UInt16.max), port == port.rounded() else { throw ConfigError.bad("peers.port") }
            peers.append(PeerConfig(name: name, ssh: ssh, remotePort: UInt16(port)))
        }
        return peers
    }
}

/// One peer's forward as `/v1/peers` reports it.
public struct PeerState: Equatable, Sendable {
    public var peer: PeerConfig
    /// The local loopback port that is the peer's API while the forward is up.
    public var localPort: UInt16
    /// `up`: the forward accepts connections. `connecting`: ssh is running but not forwarding yet.
    /// `down`: ssh is not running; it is started again after `retryAt`.
    public var state: String
    /// The last line ssh wrote to stderr, when it ended.
    public var error: String?
    public var retryAt: Double?

    public func json() -> [String: Any] {
        var out: [String: Any] = [
            "id": peer.id, "name": peer.name, "ssh": peer.ssh, "remote_port": Int(peer.remotePort),
            "local_port": Int(localPort), "state": state,
        ]
        if let error { out["error"] = error }
        if let retryAt { out["retry_at"] = retryAt }
        return out
    }
}

/// Keeps one `ssh -N -L` child per configured peer, restarting it with backoff when it ends.
/// It reads `peers` from the config on every tick, so adding or removing one needs no restart.
public final class PeerTunnels: @unchecked Sendable {
    public static let ssh = "/usr/bin/ssh"
    static let tickSeconds = 5.0
    static let firstRetrySeconds = 5.0
    static let maxRetrySeconds = 300.0
    /// A forward that lasted this long resets the backoff.
    static let steadySeconds = 60.0

    private final class Tunnel {
        let peer: PeerConfig
        var localPort: UInt16
        var process: Process?
        /// The tail of what ssh wrote to stderr, read as it arrives.
        var errors = Data()
        var startedAt = 0.0
        var retryAt = 0.0
        var backoff = PeerTunnels.firstRetrySeconds
        var lastError: String?

        init(peer: PeerConfig, localPort: UInt16) {
            self.peer = peer
            self.localPort = localPort
        }
    }

    private let peers: () -> [PeerConfig]
    private let lock = NSLock()
    private var tunnels: [String: Tunnel] = [:]
    private var order: [String] = []
    private var timer: DispatchSourceTimer?
    private let queue = DispatchQueue(label: "loadmon-peers", qos: .utility)
    private var stopped = false

    public init(peers: @escaping () -> [PeerConfig]) {
        self.peers = peers
    }

    public func start() {
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now(), repeating: PeerTunnels.tickSeconds, leeway: .seconds(1))
        timer.setEventHandler { [weak self] in self?.tick(now: Date().timeIntervalSince1970) }
        timer.activate()
        self.timer = timer
    }

    /// Ends every ssh child. Called on SIGTERM.
    public func stop() {
        timer?.cancel()
        lock.lock()
        stopped = true
        let all = Array(tunnels.values)
        tunnels.removeAll()
        order.removeAll()
        lock.unlock()
        for tunnel in all { tunnel.process?.terminate() }
    }

    public func states() -> [PeerState] {
        lock.lock()
        let rows = order.compactMap { tunnels[$0] }.map { tunnel in
            (peer: tunnel.peer, port: tunnel.localPort, running: tunnel.process?.isRunning == true,
             error: tunnel.lastError, retryAt: tunnel.retryAt)
        }
        lock.unlock()
        return rows.map { row in
            let state = row.running ? (PeerTunnels.accepts(port: row.port) ? "up" : "connecting") : "down"
            return PeerState(peer: row.peer, localPort: row.port, state: state,
                             error: row.running ? nil : row.error, retryAt: row.running ? nil : row.retryAt)
        }
    }

    private func tick(now: Double) {
        let wanted = peers()
        lock.lock()
        guard !stopped else {
            lock.unlock()
            return
        }
        var ended: [Process] = []
        let ids = Set(wanted.map(\.id))
        for (id, tunnel) in tunnels where !ids.contains(id) || tunnel.peer != wanted.first(where: { $0.id == id }) {
            if let process = tunnel.process { ended.append(process) }
            tunnels[id] = nil
        }
        order = wanted.map(\.id)
        var launch: [Tunnel] = []
        for peer in wanted {
            let tunnel: Tunnel
            if let existing = tunnels[peer.id] {
                tunnel = existing
            } else {
                guard let port = PeerTunnels.freePort() else { continue }
                tunnel = Tunnel(peer: peer, localPort: port)
                tunnels[peer.id] = tunnel
            }
            if let process = tunnel.process, !process.isRunning {
                let ran = now - tunnel.startedAt
                tunnel.lastError = PeerTunnels.lastLine(tunnel.errors) ?? "ssh exited with status \(process.terminationStatus)"
                tunnel.errors = Data()
                tunnel.backoff = ran >= PeerTunnels.steadySeconds
                    ? PeerTunnels.firstRetrySeconds
                    : min(PeerTunnels.maxRetrySeconds, tunnel.backoff * 2)
                tunnel.retryAt = now + tunnel.backoff
                tunnel.process = nil
                fputs("loadmon: peer \(peer.id): \(tunnel.lastError ?? ""); retrying in \(Int(tunnel.backoff)) s\n", stderr)
            }
            if tunnel.process == nil, now >= tunnel.retryAt { launch.append(tunnel) }
        }
        lock.unlock()
        for process in ended { process.terminate() }
        for tunnel in launch { open(tunnel, now: now) }
    }

    /// The ssh command for one forward. `BatchMode` never prompts: a missing key or an unknown host
    /// key ends ssh, and the error is reported instead.
    public static func arguments(peer: PeerConfig, localPort: UInt16) -> [String] {
        [
            "-N", "-T",
            "-o", "BatchMode=yes",
            "-o", "ExitOnForwardFailure=yes",
            "-o", "ConnectTimeout=10",
            "-o", "ServerAliveInterval=15",
            "-o", "ServerAliveCountMax=3",
            "-o", "ControlMaster=no",
            "-o", "ControlPath=none",
            "-L", "127.0.0.1:\(localPort):127.0.0.1:\(peer.remotePort)",
            "--", peer.ssh,
        ]
    }

    private func open(_ tunnel: Tunnel, now: Double) {
        lock.lock()
        var port = tunnel.localPort
        lock.unlock()
        // The port may have been taken since it was chosen.
        if !PeerTunnels.portFree(port), let free = PeerTunnels.freePort() { port = free }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: PeerTunnels.ssh)
        process.arguments = PeerTunnels.arguments(peer: tunnel.peer, localPort: port)
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        let errors = Pipe()
        process.standardError = errors
        errors.fileHandleForReading.readabilityHandler = { [weak self, weak tunnel] handle in
            let chunk = handle.availableData
            if chunk.isEmpty {
                handle.readabilityHandler = nil
                return
            }
            guard let self, let tunnel else { return }
            self.lock.lock()
            tunnel.errors.append(chunk)
            if tunnel.errors.count > 4096 { tunnel.errors = tunnel.errors.suffix(4096) }
            self.lock.unlock()
        }
        do {
            try process.run()
        } catch {
            lock.lock()
            tunnel.lastError = "\(error)"
            tunnel.retryAt = now + tunnel.backoff
            lock.unlock()
            return
        }
        lock.lock()
        if stopped {
            lock.unlock()
            process.terminate()
            return
        }
        tunnel.localPort = port
        tunnel.process = process
        tunnel.startedAt = now
        lock.unlock()
    }

    /// The last non-empty line ssh wrote to stderr.
    static func lastLine(_ data: Data) -> String? {
        let lines = String(decoding: data, as: UTF8.self)
            .split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        return lines.last.map { String($0.prefix(240)) }
    }

    /// A loopback port nothing listens on, chosen by the kernel.
    static func freePort() -> UInt16? {
        withLoopbackSocket(port: 0) { fd in
            var addr = sockaddr_in()
            var length = socklen_t(MemoryLayout<sockaddr_in>.size)
            let named = withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(fd, $0, &length) }
            }
            return named == 0 ? UInt16(bigEndian: addr.sin_port) : nil
        }
    }

    static func portFree(_ port: UInt16) -> Bool {
        withLoopbackSocket(port: port) { _ in true } ?? false
    }

    /// Binds a socket to 127.0.0.1:`port` and hands it to `body`, then closes it. Nil when the bind fails.
    private static func withLoopbackSocket<T>(port: UInt16, _ body: (Int32) -> T?) -> T? {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var addr = loopback(port)
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return nil }
        return body(fd)
    }

    /// Whether something accepts a connection on 127.0.0.1:`port`. Loopback answers at once.
    static func accepts(port: UInt16) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var one: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, socklen_t(MemoryLayout<Int32>.size))
        var addr = loopback(port)
        let connected = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        return connected == 0
    }

    private static func loopback(_ port: UInt16) -> sockaddr_in {
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = in_port_t(port).bigEndian
        addr.sin_addr.s_addr = inet_addr(LoadmonAPI.defaultHost)
        return addr
    }
}
