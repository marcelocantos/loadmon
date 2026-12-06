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
                internalDiskUsed: Double? = nil, externalDiskUsed: Double? = nil) {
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

/// A blocking client of the daemon's loopback API. Call it off the main thread.
public enum DaemonClient {
    public static var base = "http://127.0.0.1:\(LoadmonAPI.defaultPort)"
    public static let apiVersion = 2
    static let timeout: TimeInterval = 2
    /// Ephemeral: no cookie store and no on-disk response cache for loopback JSON.
    public static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.urlCache = nil
        return URLSession(configuration: config)
    }()

    /// The decoded JSON object at `path` (which includes any query), or nil on any failure.
    public static func get(_ path: String) -> [String: Any]? {
        guard let body = data(path) else { return nil }
        return (try? JSONSerialization.jsonObject(with: body)) as? [String: Any]
    }

    /// What is straining the machine over the last `window` seconds, and which workloads do it.
    /// `at` asks for the one sample nearest that unix time instead of the window.
    public static func culprits(window: Double, limit: Int, at: Double? = nil) -> CulpritReport? {
        var path = "/v1/culprits?window=\(Int(window))&limit=\(limit)"
        if let at { path += "&at=\(Int(at.rounded()))" }
        guard let body = data(path) else { return nil }
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try? decoder.decode(CulpritReport.self, from: body)
    }

    /// The body of a 200 reply at `path`, or nil on any failure.
    public static func data(_ path: String) -> Data? {
        guard let url = URL(string: base + path) else { return nil }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "GET"
        let done = DispatchSemaphore(value: 0)
        var body: Data?
        var status = 0
        session.dataTask(with: request) { data, response, _ in
            body = data
            status = (response as? HTTPURLResponse)?.statusCode ?? 0
            done.signal()
        }.resume()
        guard done.wait(timeout: .now() + timeout) == .success, status == 200, let body else { return nil }
        return body
    }

    /// Nil when the daemon does not answer, has no sample yet, or speaks another API version.
    public static func status(detail: Bool) -> DaemonStatus? {
        guard let object = get("/v1/ui/status" + (detail ? "?detail=1" : "")),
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
            externalDiskUsed: (object["external_disk_used"] as? NSNumber)?.doubleValue
        )
    }

    /// Graph columns, oldest first. `process` is a 16-byte process id; nil is the whole machine.
    /// `hourOnly` reads only the daemon's in-memory last hour, which is cheap enough for sparklines.
    public static func graph(process: Data?, columns: Int, hourOnly: Bool) -> [SeriesBin]? {
        var path = "/v1/graph?columns=\(columns)"
        if let process {
            path += "&process=" + ProcessKey(bytes: process).text
            if hourOnly { path += "&history=hour" }
        }
        guard let object = get(path), let series = object["series"] as? [String: Any] else { return nil }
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
