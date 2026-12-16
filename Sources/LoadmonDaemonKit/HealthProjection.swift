// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import CSqlpipe
import Darwin
import Foundation
import Network

/// Read-only for subscribers. Both SQLite's session and the socket run on a separate
/// serial queue. A slow subscriber cannot hold up the sampler or the overview.
public final class HealthProjection: @unchecked Sendable {
    private static let historyLimit: Int64 = 120
    private static let incidentLimit = 64 // Each of open and recently resolved.
    private static let schema = """
        CREATE TABLE IF NOT EXISTS host (
            host_id INTEGER PRIMARY KEY, host_uid TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS capacity (
            host_id INTEGER PRIMARY KEY, logical_cpus INTEGER NOT NULL,
            memory_bytes INTEGER NOT NULL, volume_bytes INTEGER, tick_seconds REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS sample (
            host_id INTEGER PRIMARY KEY, observed_at REAL NOT NULL,
            cpu_percent REAL, memory_percent REAL, disk_free_bytes INTEGER,
            pressure TEXT NOT NULL, disk_state TEXT NOT NULL, open_incidents INTEGER NOT NULL,
            complete INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS sample_history (
            sample_id INTEGER PRIMARY KEY, host_id INTEGER NOT NULL, observed_at REAL NOT NULL,
            cpu_percent REAL, memory_percent REAL, disk_free_bytes INTEGER, complete INTEGER NOT NULL
        );
        CREATE TABLE IF NOT EXISTS incident (
            incident_id INTEGER PRIMARY KEY, host_id INTEGER NOT NULL, rule TEXT NOT NULL,
            severity TEXT NOT NULL, state TEXT NOT NULL, opened_at REAL NOT NULL, resolved_at REAL
        );
        """
    private let daemon: Daemon
    private let db: SQLiteDB
    private let master: OpaquePointer
    private let listener: NWListener
    private let queue = DispatchQueue(label: "com.marcelocantos.loadmon.health-pipe", qos: .utility)
    private let timer: DispatchSourceTimer
    private var clients: [ObjectIdentifier: Client] = [:]
    private var observedAt: Double?
    private var incidentRows: [Int64: IncidentFact] = [:]
    private var sentCapacity: UInt64?
    private var lastPublishError: String?

    public init(daemon: Daemon) throws {
        self.daemon = daemon
        let dir = URL(fileURLWithPath: daemon.options.dataDirectory).appendingPathComponent("health-pipe")
        var directoryInfo = stat()
        if lstat(dir.path, &directoryInfo) != 0 {
            guard errno == ENOENT else {
                daemon.noteHealthPipe("failed: cannot inspect health pipe directory")
                throw Failure("cannot inspect health pipe directory")
            }
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                daemon.noteHealthPipe("failed: \(error)")
                throw error
            }
            guard lstat(dir.path, &directoryInfo) == 0 else {
                daemon.noteHealthPipe("failed: health pipe directory was not created")
                throw Failure("health pipe directory was not created")
            }
        }
        guard directoryInfo.st_mode & S_IFMT == S_IFDIR, directoryInfo.st_uid == geteuid(),
              directoryInfo.st_mode & 0o077 == 0 else {
            daemon.noteHealthPipe("failed: health pipe directory must be private to the Loadmon user")
            throw Failure("health pipe directory must be private to the Loadmon user")
        }
        // The enclosing Loadmon writer lease ensures no other publisher owns this socket.
        let path = dir.appendingPathComponent("state.sock").path
        var info = stat()
        if lstat(path, &info) == 0 {
            guard info.st_mode & S_IFMT == S_IFSOCK, unlink(path) == 0 else {
                throw Failure("cannot replace stale health socket")
            }
        } else if errno != ENOENT {
            throw Failure("cannot inspect health socket")
        }

        db = try SQLiteDB(path: dir.appendingPathComponent("state.sqlite").path)
        try db.exec(Self.schema)
        try db.run("INSERT OR IGNORE INTO host (host_id, host_uid) VALUES (1, ?)", [.text(UUID().uuidString)])
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .unix(path: path)
        listener = try NWListener(using: parameters)
        var handle: OpaquePointer?
        try Self.check(sqlpipe_master_new(db.handle, sqlpipe_master_config(), &handle))
        guard let handle else { throw Failure("sqlpipe did not open the master") }
        master = handle
        timer = DispatchSource.makeTimerSource(queue: queue)
        listener.stateUpdateHandler = { state in
            if case .failed(let error) = state {
                fputs("loadmon: health pipe listener: \(error)\n", stderr)
                daemon.noteHealthPipe("failed: \(error)")
            }
        }
        listener.newConnectionHandler = { [weak self] in self?.accept($0) }
        listener.start(queue: queue)
        timer.setEventHandler { [weak self] in self?.publish() }
        timer.schedule(deadline: .now(), repeating: .seconds(1), leeway: .milliseconds(100))
        timer.resume()
        daemon.noteHealthPipe("ok")
    }

    deinit { sqlpipe_master_free(master) }

    public func stop() {
        queue.sync {
            timer.cancel()
            listener.cancel()
            for client in clients.values { client.connection.cancel() }
            clients.removeAll()
        }
    }

    private func publish() {
        let snap = daemon.snapshot()
        guard let tick = snap.tick, let at = snap.tickAt, at != observedAt else { return }
        let pressure = daemon.detector.pressure(at: at)
        let incidents = daemon.detector.healthIncidents(limit: Self.incidentLimit)
        let rows = Dictionary(uniqueKeysWithValues: incidents.rows.map { ($0.id, IncidentFact($0)) })
        let complete = tick.cpuMeasured && tick.memoryMeasured && tick.volumeMeasured
        let metrics: [SQLValue] = [
            .double(at),
            tick.cpuMeasured ? .double(tick.sample.cpu) : .null,
            tick.memoryMeasured ? .double(tick.sample.mem) : .null,
            tick.volumeMeasured ? .int(tick.sample.diskFreeBytes) : .null,
        ]
        do {
            try db.transaction {
                if sentCapacity != tick.volumeBytes {
                    try db.run("""
                        INSERT INTO capacity (host_id, logical_cpus, memory_bytes, volume_bytes, tick_seconds)
                        VALUES (1, ?, ?, ?, ?)
                        ON CONFLICT (host_id) DO UPDATE SET logical_cpus = excluded.logical_cpus,
                            memory_bytes = excluded.memory_bytes, volume_bytes = excluded.volume_bytes,
                            tick_seconds = excluded.tick_seconds
                        """, [.int(snap.ncpu), .int(ProcessInfo.processInfo.physicalMemory),
                              tick.volumeBytes == 0 ? .null : .int(tick.volumeBytes), .double(snap.tickSeconds)])
                }
                try db.run("""
                    INSERT INTO sample (host_id, observed_at, cpu_percent, memory_percent, disk_free_bytes,
                                        pressure, disk_state, open_incidents, complete)
                    VALUES (1, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (host_id) DO UPDATE SET observed_at = excluded.observed_at,
                        cpu_percent = excluded.cpu_percent, memory_percent = excluded.memory_percent,
                        disk_free_bytes = excluded.disk_free_bytes, pressure = excluded.pressure,
                        disk_state = excluded.disk_state, open_incidents = excluded.open_incidents,
                        complete = excluded.complete
                    """, metrics + [.text(pressure.level.rawValue), .text(pressure.diskReport),
                                    .int(incidents.open), .int(complete ? 1 : 0)])
                try db.run("""
                    INSERT INTO sample_history (host_id, observed_at, cpu_percent, memory_percent,
                                                disk_free_bytes, complete)
                    VALUES (1, ?, ?, ?, ?, ?)
                    """, metrics + [.int(complete ? 1 : 0)])
                try db.run("""
                    DELETE FROM sample_history
                    WHERE sample_id <= (SELECT sample_id FROM sample_history ORDER BY sample_id DESC LIMIT 1 OFFSET ?)
                    """, [.int(Self.historyLimit)])
                // On startup prune against the persisted rows. On ticks use the last
                // committed set. Ids never move between rows as the retention window slides.
                var previous = Set(incidentRows.keys)
                if observedAt == nil {
                    try db.run("SELECT incident_id FROM incident") { previous.insert($0.int(0)) }
                }
                for id in previous.subtracting(rows.keys) {
                    try db.run("DELETE FROM incident WHERE incident_id = ?", [.int(id)])
                }
                for (id, row) in rows where row != incidentRows[id] {
                    try db.run("""
                        INSERT INTO incident (incident_id, host_id, rule, severity, state, opened_at, resolved_at)
                        VALUES (?, 1, ?, ?, ?, ?, ?)
                        ON CONFLICT (incident_id) DO UPDATE SET severity = excluded.severity,
                            state = excluded.state, resolved_at = excluded.resolved_at
                        """, [.int(id), .text(row.rule), .text(row.severity), .text(row.state),
                              .double(row.opened), row.resolved.map(SQLValue.double) ?? .null])
                }
            }
            observedAt = at
            incidentRows = rows
            sentCapacity = tick.volumeBytes
            let wire = try serialized { sqlpipe_master_flush(master, $0) }
            for client in Array(clients.values) { send(wire, to: client) }
            lastPublishError = nil
        } catch {
            let message = String(describing: error)
            if message != lastPublishError {
                fputs("loadmon: publish health projection: \(message)\n", stderr)
                lastPublishError = message
            }
        }
    }

    private struct IncidentFact: Equatable {
        let rule, severity, state: String
        let opened: Double
        let resolved: Double?

        init(_ incident: Incident) {
            rule = incident.rule.rawValue
            severity = incident.severity.rawValue
            state = incident.state.rawValue
            opened = incident.opened
            resolved = incident.resolved
        }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func check(_ error: sqlpipe_error) throws {
        guard error.code == 0 else {
            defer { sqlpipe_free_error(error) }
            throw Failure(error.msg.map { String(cString: $0) } ?? "sqlpipe error \(error.code)")
        }
    }

    // The C API adds a u32 count and one delivery byte per native frame.
    // The Unix stream carries the frames in wire order, with all deliveries reliable.
    private func serialized(_ call: (UnsafeMutablePointer<sqlpipe_buf>) -> sqlpipe_error) throws -> Data {
        var buf = sqlpipe_buf()
        defer { sqlpipe_free_buf(buf) }
        try Self.check(call(&buf))
        guard let raw = buf.data, buf.len >= 4 else { return Data() }
        let data = UnsafeRawBufferPointer(start: raw, count: buf.len)
        let count = Int(UInt32(littleEndian: data.loadUnaligned(as: UInt32.self)))
        var result = Data()
        var start = 4
        for _ in 0..<count {
            guard data.count - start >= 5 else { throw Failure("truncated sqlpipe buffer") }
            let length = Int(UInt32(littleEndian: data.loadUnaligned(fromByteOffset: start, as: UInt32.self)))
            let end = start + 4 + length
            guard end < data.count else { throw Failure("truncated sqlpipe frame") }
            result.append(raw.advanced(by: start), count: end - start)
            start = end + 1
        }
        return result
    }

    private static let maxFrameBytes = 1 << 20
    private static let maxSubscribers = 8

    private final class Client: @unchecked Sendable {
        let connection: NWConnection
        var pendingBytes = 0
        // Start streaming changes only after the subscriber has started a round.
        var subscribed = false

        init(_ connection: NWConnection) { self.connection = connection }
    }

    private func accept(_ connection: NWConnection) {
        guard clients.count < Self.maxSubscribers else { connection.cancel(); return }
        let client = Client(connection)
        clients[ObjectIdentifier(connection)] = client
        connection.start(queue: queue)
        receive(client)
    }

    private func close(_ client: Client) {
        clients.removeValue(forKey: ObjectIdentifier(client.connection))
        client.connection.cancel()
    }

    private func receive(_ client: Client) {
        client.connection.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self, weak client] header, _, _, _ in
            guard let self, let client else { return }
            guard let header, header.count == 4 else { self.close(client); return }
            let length = header.withUnsafeBytes { Int(UInt32(littleEndian: $0.loadUnaligned(as: UInt32.self))) }
            guard length > 0, length <= Self.maxFrameBytes else { self.close(client); return }
            client.connection.receive(minimumIncompleteLength: length, maximumLength: length) {
                [weak self, weak client] body, _, _, _ in
                guard let self, let client else { return }
                guard let body, body.count == length else { self.close(client); return }
                do {
                    let wire = try (header + body).withUnsafeBytes { raw in
                        try self.serialized {
                            sqlpipe_master_handle_message(self.master, raw.bindMemory(to: UInt8.self).baseAddress, raw.count, $0)
                        }
                    }
                    client.subscribed = true
                    self.send(wire, to: client)
                    self.receive(client)
                } catch {
                    fputs("loadmon: health pipe subscriber: \(error)\n", stderr)
                    self.close(client)
                }
            }
        }
    }

    private func send(_ wire: Data, to client: Client) {
        guard client.subscribed, !wire.isEmpty else { return }
        let count = wire.count
        guard client.pendingBytes + count <= Self.maxFrameBytes else { close(client); return }
        client.pendingBytes += count
        client.connection.send(content: wire, completion: .contentProcessed { [weak self, weak client] error in
            guard let self, let client else { return }
            client.pendingBytes -= count
            if error != nil { self.close(client) }
        })
    }
}
