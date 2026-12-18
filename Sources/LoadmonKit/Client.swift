// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Constants shared by the root probe (`loadmond`), the daemon (`loadmon-api`), and the app.
public enum RootProbe {
    public static let label = "com.marcelocantos.loadmon.probe"
    public static let plistName = "com.marcelocantos.loadmon.probe.plist"
    public static let defaultSocketPath = "/var/run/loadmon-probe.sock"
}

/// What `/v1/ui/status` reports.
public struct DaemonStatus: Equatable, Sendable {
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var diskIO: Double
    public var externalDiskIO: Double?
    public var internalDiskUsed: Double?
    public var externalDiskUsed: Double?
    /// The fullest external volume other than a backup one. Nil when none is mounted.
    public var externalVolumeUsed: Double?
    public var externalVolumeName: String?
    public var mem: Double
    public var diskUsed: Double
    public var netBytesPerSec: Double
    public var diskBytesPerSec: Double
    public var linkMbps: Double
    public var interface: String
    public var diskDevice: String
    public var api: Int
    public var rootProbe: Bool

    public init(cpu: Double, gpu: Double, net: Double, diskIO: Double, mem: Double, diskUsed: Double,
                netBytesPerSec: Double, diskBytesPerSec: Double, linkMbps: Double, interface: String,
                diskDevice: String, api: Int, rootProbe: Bool = false, externalDiskIO: Double? = nil,
                internalDiskUsed: Double? = nil, externalDiskUsed: Double? = nil,
                externalVolumeUsed: Double? = nil, externalVolumeName: String? = nil) {
        self.externalVolumeUsed = externalVolumeUsed
        self.externalVolumeName = externalVolumeName
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.diskIO = diskIO
        self.externalDiskIO = externalDiskIO
        self.internalDiskUsed = internalDiskUsed
        self.externalDiskUsed = externalDiskUsed
        self.mem = mem
        self.diskUsed = diskUsed
        self.netBytesPerSec = netBytesPerSec
        self.diskBytesPerSec = diskBytesPerSec
        self.linkMbps = linkMbps
        self.interface = interface
        self.diskDevice = diskDevice
        self.api = api
        self.rootProbe = rootProbe
    }
}

/// Where a loadmon API answers, and the Host header it expects. The local daemon is
/// `127.0.0.1:18746`. A peer (🎯T49) is a local SSH forward to the peer's own loopback API,
/// which accepts only its own loopback Host header, so the header names the far port.
public struct DaemonEndpoint: Equatable, Hashable, Sendable {
    public var base: String
    public var hostHeader: String

    public init(port: UInt16) {
        base = "http://127.0.0.1:\(port)"
        hostHeader = "127.0.0.1:\(port)"
    }

    /// A forward listening on `localPort` to a daemon on its own machine's `remotePort`.
    public init(localPort: UInt16, remotePort: UInt16) {
        base = "http://127.0.0.1:\(localPort)"
        hostHeader = "127.0.0.1:\(remotePort)"
    }

    public static let local = DaemonEndpoint(port: LoadmonAPI.defaultPort)

    /// A GET for `path` (which includes any query).
    public func request(_ path: String, timeout: TimeInterval = DaemonClient.timeout) -> URLRequest? {
        guard let url = URL(string: base + path) else { return nil }
        return request(url, timeout: timeout)
    }

    public func request(_ url: URL, timeout: TimeInterval = DaemonClient.timeout) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        request.setValue(hostHeader, forHTTPHeaderField: "Host")
        return request
    }
}

/// Another Mac the local daemon forwards to, as `/v1/peers` lists it (🎯T49).
public struct PeerInfo: Equatable, Hashable, Sendable, Identifiable {
    public var id: String
    public var name: String
    public var ssh: String
    public var localPort: UInt16
    public var remotePort: UInt16
    /// `up`, `connecting` or `down`.
    public var state: String
    public var error: String?

    public init(id: String, name: String, ssh: String, localPort: UInt16, remotePort: UInt16, state: String, error: String? = nil) {
        self.id = id
        self.name = name
        self.ssh = ssh
        self.localPort = localPort
        self.remotePort = remotePort
        self.state = state
        self.error = error
    }

    public var endpoint: DaemonEndpoint { DaemonEndpoint(localPort: localPort, remotePort: remotePort) }

    /// Whether `text` names this peer: its id, name or SSH destination, or that destination's
    /// first label (`monkey-man` for `monkey-man.local`). Case does not matter.
    public func matches(_ text: String) -> Bool {
        let wanted = text.lowercased()
        let host = ssh.split(separator: "@").last.map(String.init) ?? ssh
        return [id, name.lowercased(), ssh.lowercased(), host.lowercased(),
                host.split(separator: ".").first.map { $0.lowercased() } ?? ""].contains(wanted)
    }

    public static func decode(_ object: [String: Any]) -> [PeerInfo] {
        guard let rows = object["peers"] as? [[String: Any]] else { return [] }
        return rows.compactMap { row in
            guard let id = row["id"] as? String, let name = row["name"] as? String,
                  let local = (row["local_port"] as? NSNumber)?.intValue, let port = UInt16(exactly: local),
                  let remote = (row["remote_port"] as? NSNumber)?.intValue, let far = UInt16(exactly: remote)
            else { return nil }
            return PeerInfo(id: id, name: name, ssh: row["ssh"] as? String ?? "", localPort: port, remotePort: far,
                            state: row["state"] as? String ?? "down", error: row["error"] as? String)
        }
    }
}

/// A blocking client of a loadmon API. Call it off the main thread. Every call takes the
/// endpoint to ask; the default is the local daemon.
public enum DaemonClient {
    public static let apiVersion = 2
    public static let timeout: TimeInterval = 2
    /// Ephemeral: no cookie store and no on-disk response cache for loopback JSON.
    public static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// The decoded JSON object at `path` (which includes any query), or nil on any failure.
    public static func get(_ path: String, from endpoint: DaemonEndpoint = .local) -> [String: Any]? {
        guard let body = data(path, from: endpoint) else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// The peers the local daemon forwards to. Empty when it has none or predates `/v1/peers`.
    public static func peers() -> [PeerInfo]? {
        get("/v1/peers").map(PeerInfo.decode)
    }

    /// What is straining the machine over the last `window` seconds, and which workloads do it.
    /// `at` asks for the one sample nearest that unix time instead of the window.
    public static func culprits(window: Double, limit: Int, at: Double? = nil,
                                from endpoint: DaemonEndpoint = .local) -> CulpritReport? {
        if case .report(let report) = culpritsReply(window: window, limit: limit, at: at, from: endpoint) { return report }
        return nil
    }

    /// What `/v1/culprits` answered. A moment the daemon stores nothing for is not a failure (🎯T65).
    public enum CulpritsReply: Equatable, Sendable {
        case report(CulpritReport)
        case noStoredRows
        case failed
    }

    public static func culpritsReply(window: Double, limit: Int, at: Double? = nil,
                                     from endpoint: DaemonEndpoint = .local) -> CulpritsReply {
        var path = "/v1/culprits?window=\(Int(window))&limit=\(limit)"
        if let at { path += "&at=\(Int(at.rounded()))" }
        let (status, body) = response(path, from: endpoint)
        if status == 404 { return .noStoredRows }
        guard status == 200, let body else { return .failed }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return (try? decoder.decode(CulpritReport.self, from: body)).map(CulpritsReply.report) ?? .failed
    }

    /// The body of a 200 reply at `path`, or nil on any failure.
    public static func data(_ path: String, from endpoint: DaemonEndpoint = .local) -> Data? {
        let (status, body) = response(path, from: endpoint)
        return status == 200 ? body : nil
    }

    /// The body of a 200 reply to `request`, or nil on any failure. Waits at most its timeout.
    public static func data(_ request: URLRequest) -> Data? {
        let (status, body) = response(request)
        return status == 200 ? body : nil
    }

    /// The status (0 when there was no reply) and body of a GET at `path`.
    static func response(_ path: String, from endpoint: DaemonEndpoint = .local) -> (status: Int, body: Data?) {
        guard let request = endpoint.request(path) else { return (0, nil) }
        return response(request)
    }

    /// The status (0 when there was no reply) and body of `request`. Waits at most its timeout.
    static func response(_ request: URLRequest) -> (status: Int, body: Data?) {
        let done = DispatchSemaphore(value: 0)
        var body: Data?
        var status = 0
        session.dataTask(with: request) { data, response, _ in
            body = data
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + request.timeoutInterval) == .success else { return (0, nil) }
        return (status, body)
    }

    /// Nil when the daemon does not answer, has no sample yet, or speaks another API version.
    public static func status(detail: Bool, from endpoint: DaemonEndpoint = .local) -> DaemonStatus? {
        guard let object = get("/v1/ui/status" + (detail ? "?detail=1" : ""), from: endpoint),
              let api = (object["api"] as? NSNumber)?.intValue, api == apiVersion,
              object["cpu"] != nil
        else { return nil }
        func num(_ key: String) -> Double { (object[key] as? NSNumber)?.doubleValue ?? 0 }
        return DaemonStatus(
            cpu: num("cpu"),
            gpu: num("gpu"),
            net: num("net"),
            diskIO: num("disk_io"),
            mem: num("mem"),
            diskUsed: num("disk_used"),
            netBytesPerSec: num("net_bytes_per_sec"),
            diskBytesPerSec: num("disk_bytes_per_sec"),
            linkMbps: num("link_mbps"),
            interface: object["interface"] as? String ?? "",
            diskDevice: object["disk_device"] as? String ?? "",
            api: api,
            rootProbe: object["root_probe"] as? Bool ?? false,
            externalDiskIO: (object["external_disk_io"] as? NSNumber)?.doubleValue,
            internalDiskUsed: (object["internal_disk_used"] as? NSNumber)?.doubleValue,
            externalDiskUsed: (object["external_disk_used"] as? NSNumber)?.doubleValue,
            externalVolumeUsed: (object["external_volume_used"] as? NSNumber)?.doubleValue,
            externalVolumeName: object["external_volume_name"] as? String
        )
    }

    /// Graph columns, oldest first. `process` is a 16-byte process id; nil is the whole machine.
    /// `hourOnly` reads only the daemon's in-memory last hour, which is cheap enough for sparklines.
    public static func graph(process: Data?, columns: Int, hourOnly: Bool,
                             from endpoint: DaemonEndpoint = .local) -> [SeriesBin]? {
        var path = "/v1/graph?columns=\(columns)"
        if let process {
            path += "&process=" + ProcessKey(bytes: process).text
            if hourOnly { path += "&history=hour" }
        }
        guard let object = get(path, from: endpoint), let series = object["series"] as? [String: Any] else { return nil }
        return bins(series, columns: columns)
    }

    /// Turns named series of nullable numbers into columns. A column is empty when CPU is null.
    public static func bins(_ series: [String: Any], columns: Int) -> [SeriesBin] {
        func values(_ name: String) -> [Double?] {
            guard let raw = series[name] as? [Any] else { return [] }
            return raw.map { ($0 as? NSNumber)?.doubleValue }
        }
        let cpu = values("cpu")
        let gpu = values("gpu")
        let net = values("net")
        let disk = values("disk_io")
        let mem = values("mem")
        let used = values("disk_used")
        let externalDisk = values("external_disk_io")
        let internalUsed = values("internal_disk_used")
        let externalUsed = values("external_disk_used")
        func at(_ list: [Double?], _ index: Int) -> Double { index < list.count ? (list[index] ?? 0) : 0 }
        return (0..<columns).map { index in
            guard index < cpu.count, cpu[index] != nil else { return SeriesBin() }
            return SeriesBin(
                cpu: at(cpu, index),
                gpu: at(gpu, index),
                net: at(net, index),
                disk: at(disk, index),
                mem: at(mem, index),
                diskUsed: at(used, index),
                count: 1,
                externalDiskIO: externalDisk.indices.contains(index) ? externalDisk[index] : nil,
                internalDiskUsed: internalUsed.indices.contains(index) ? internalUsed[index] : nil,
                externalDiskUsed: externalUsed.indices.contains(index) ? externalUsed[index] : nil
            )
        }
    }
}
