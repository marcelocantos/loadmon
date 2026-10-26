// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import SQLite3
import SystemConfiguration

public enum LoadmonPaths {
    public static let systemSupport = "/Library/Application Support/Loadmon"
    public static let helperBinary = systemSupport + "/loadmond"
    public static let launchDaemon = "/Library/LaunchDaemons/com.marcelocantos.loadmond.plist"

    public static func databasePath(home: String) -> String {
        (home as NSString).appendingPathComponent("Library/Application Support/Loadmon/metrics.sqlite")
    }

    /// Touched by the menu bar app while its popover is open. The root collector
    /// watches this so per-process network tracing does not run all day.
    public static func detailFlag(home: String) -> String {
        (home as NSString).appendingPathComponent("Library/Application Support/Loadmon/detail")
    }

    /// Exclusive writer lock beside the database. The holder is the only collector.
    public static func writerLock(database path: String) -> String {
        ((path as NSString).deletingLastPathComponent as NSString).appendingPathComponent("writer.lock")
    }

    /// True while the popover has touched the detail flag recently.
    public static func detailIsFresh(home: String, now: Date = Date(), within: TimeInterval = 3) -> Bool {
        let flag = detailFlag(home: home)
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: flag),
              let modified = attrs[.modificationDate] as? Date
        else { return false }
        return now.timeIntervalSince(modified) < within
    }

    /// Home directory the collector should write into. Root uses the console user,
    /// because a menu-bar app in that session has to be able to read the file.
    public static func homeDirectory() -> String? {
        if geteuid() == 0 {
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard let cfName = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) else { return nil }
            let name = cfName as String
            if name.isEmpty || name == "loginwindow" { return nil }
            guard let pwd = getpwnam(name) else { return nil }
            let dir = String(cString: pwd.pointee.pw_dir)
            return dir.isEmpty ? nil : dir
        }
        let home = NSHomeDirectory()
        return home.isEmpty ? nil : home
    }
}

public final class Store {
    public static let retention: Double = 8 * 24 * 60 * 60

    private var db: OpaquePointer?
    private let queue = DispatchQueue(label: "com.marcelocantos.loadmon.store")
    public let path: String

    public init(path: String, busyTimeoutMS: Int32 = 2000) throws {
        self.path = path
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE
        guard sqlite3_open_v2(path, &handle, flags, nil) == SQLITE_OK else {
            let message = handle.flatMap { String(cString: sqlite3_errmsg($0)) } ?? "open failed"
            if let handle { sqlite3_close(handle) }
            throw StoreError.open(message)
        }
        db = handle
        sqlite3_busy_timeout(handle, busyTimeoutMS)
        // Rollback journal, not WAL. A root writer and a user reader share this file,
        // and WAL needs a writable shared-memory file that fights mixed credentials.
        try exec("PRAGMA journal_mode=DELETE")
        try exec("PRAGMA synchronous=NORMAL")
        try exec(
            """
            CREATE TABLE IF NOT EXISTS sample (
              ts INTEGER PRIMARY KEY,
              cpu REAL NOT NULL,
              gpu REAL NOT NULL,
              net REAL NOT NULL,
              disk REAL NOT NULL
            )
            """
        )
        try exec(
            """
            CREATE TABLE IF NOT EXISTS proc_now (
              pid INTEGER PRIMARY KEY,
              name TEXT NOT NULL,
              cpu REAL NOT NULL,
              gpu REAL NOT NULL,
              net REAL NOT NULL,
              score REAL NOT NULL,
              id BLOB NOT NULL DEFAULT X'',
              ppid INTEGER NOT NULL DEFAULT 0
            )
            """
        )
        if !columnNames("proc_now").contains("id") {
            try exec("ALTER TABLE proc_now ADD COLUMN id BLOB NOT NULL DEFAULT X''")
        }
        if !columnNames("proc_now").contains("ppid") {
            try exec("ALTER TABLE proc_now ADD COLUMN ppid INTEGER NOT NULL DEFAULT 0")
        }
        try exec(
            """
            CREATE TABLE IF NOT EXISTS proc_life (
              id BLOB PRIMARY KEY,
              pid INTEGER NOT NULL,
              started REAL NOT NULL,
              ended REAL,
              name TEXT NOT NULL
            )
            """
        )
        try exec(
            """
            CREATE TABLE IF NOT EXISTS proc_chunk (
              id BLOB NOT NULL,
              bucket INTEGER NOT NULL,
              payload BLOB NOT NULL,
              PRIMARY KEY (id, bucket)
            )
            """
        )
        try exec(
            """
            CREATE TABLE IF NOT EXISTS dir_now (
              path TEXT PRIMARY KEY,
              bytes_per_sec REAL NOT NULL,
              share REAL NOT NULL,
              scattered INTEGER NOT NULL,
              hottest_file TEXT
            )
            """
        )
        try exec(
            """
            CREATE TABLE IF NOT EXISTS dir_obs (
              path TEXT PRIMARY KEY,
              bytes INTEGER NOT NULL,
              hottest_file TEXT,
              hottest_file_bytes INTEGER NOT NULL
            )
            """
        )
        try exec(
            """
            CREATE TABLE IF NOT EXISTS dir_size (
              path TEXT PRIMARY KEY,
              bytes INTEGER NOT NULL
            )
            """
        )
        try exec(
            """
            CREATE TABLE IF NOT EXISTS dir_blocked (
              path TEXT PRIMARY KEY
            )
            """
        )
        try exec(
            """
            CREATE TABLE IF NOT EXISTS meta (
              key TEXT PRIMARY KEY,
              value TEXT NOT NULL
            )
            """
        )
        if geteuid() == 0 {
            handToConsoleUser(directory: directory)
        }
    }

    deinit {
        if let db { sqlite3_close(db) }
    }

    public func record(_ tick: Tick, series: [ProcessFlush] = [], retaining seconds: Double = Store.retention) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                try insertSample(tick)
                try replaceProcesses(tick.processLoads.isEmpty ? tick.processes : tick.processLoads)
                try replaceDirectories(tick.directories)
                try replaceDirectoryObservations(tick.directoryObservations)
                try putMeta(tick)
                try writeSeries(series)
                let cutoff = Int64((tick.ts - seconds) * 1000)
                try exec("DELETE FROM sample WHERE ts < \(cutoff)")
                let oldestBucket = Int((tick.ts - seconds) / ProcessSeries.bucketSeconds)
                try exec("DELETE FROM proc_chunk WHERE bucket < \(oldestBucket)")
                try exec("DELETE FROM proc_life WHERE ended IS NOT NULL AND ended < \(tick.ts - seconds) AND id NOT IN (SELECT id FROM proc_chunk)")
                try exec("COMMIT")
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    public func chunk(id: Data, bucket: Int) -> Data? {
        queue.sync {
            guard let db, id.count == 16 else { return nil }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT payload FROM proc_chunk WHERE id = ? AND bucket = ?", -1, &stmt, nil) == SQLITE_OK else {
                return nil
            }
            bindBlob(stmt, 1, id)
            sqlite3_bind_int(stmt, 2, Int32(bucket))
            guard sqlite3_step(stmt) == SQLITE_ROW else { return nil }
            return columnBlob(stmt, 0)
        }
    }

    /// Log-binned CPU, GPU, and network for one process. Disk stays empty.
    public func seriesBins(id: Data, now: Double, columns: Int) -> [SeriesBin] {
        queue.sync {
            guard let db, columns > 0, id.count == 16 else { return [] }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT bucket, payload FROM proc_chunk WHERE id = ? ORDER BY bucket", -1, &stmt, nil) == SQLITE_OK else {
                return []
            }
            bindBlob(stmt, 1, id)
            var samples: [SamplePoint] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                let bucket = Int(sqlite3_column_int(stmt, 0))
                guard let payload = columnBlob(stmt, 1) else { continue }
                samples.append(contentsOf: ProcessSeries.samples(in: payload, bucket: bucket))
            }
            return GraphSeries.bins(samples: samples, now: now, columns: columns)
        }
    }

    public func latest() -> LatestReading? {
        latestReading().reading
    }

    private func readSystemPulse() -> (reading: LatestReading?, busy: Bool) {
        guard let db else { return (nil, false) }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT ts, cpu, gpu, net, disk FROM sample ORDER BY ts DESC LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
              sqlite3_step(stmt) == SQLITE_ROW
        else {
            let code = sqlite3_errcode(db)
            return (nil, code == SQLITE_BUSY || code == SQLITE_LOCKED)
        }
        let ts = Double(sqlite3_column_int64(stmt, 0)) / 1000
        let meta = readMeta()
        let tick = Tick(
            ts: ts,
            cpu: sqlite3_column_double(stmt, 1),
            gpu: sqlite3_column_double(stmt, 2),
            net: sqlite3_column_double(stmt, 3),
            disk: sqlite3_column_double(stmt, 4),
            netBytesPerSec: Double(meta["net_bps"] ?? "") ?? 0,
            diskBytesPerSec: Double(meta["disk_bps"] ?? "") ?? 0,
            linkMbps: Double(meta["link_mbps"] ?? "") ?? 0,
            interfaceName: meta["iface"] ?? "",
            diskDevice: meta["disk"] ?? "",
            root: meta["root"] == "1",
            processes: [],
            directories: []
        )
        let writer = Int32(meta["pid"] ?? "") ?? 0
        return (LatestReading(tick: tick, updatedAt: ts, writerPID: writer), false)
    }

    /// The newest sample, plus whether the read lost the lock to the other writer.
    public func latestReading() -> (reading: LatestReading?, busy: Bool) {
        queue.sync {
            guard let db else { return (nil, false) }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT ts, cpu, gpu, net, disk FROM sample ORDER BY ts DESC LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW
            else {
                let code = sqlite3_errcode(db)
                return (nil, code == SQLITE_BUSY || code == SQLITE_LOCKED)
            }
            let ts = Double(sqlite3_column_int64(stmt, 0)) / 1000
            let meta = readMeta()
            let tick = Tick(
                ts: ts,
                cpu: sqlite3_column_double(stmt, 1),
                gpu: sqlite3_column_double(stmt, 2),
                net: sqlite3_column_double(stmt, 3),
                disk: sqlite3_column_double(stmt, 4),
                netBytesPerSec: Double(meta["net_bps"] ?? "") ?? 0,
                diskBytesPerSec: Double(meta["disk_bps"] ?? "") ?? 0,
                linkMbps: Double(meta["link_mbps"] ?? "") ?? 0,
                interfaceName: meta["iface"] ?? "",
                diskDevice: meta["disk"] ?? "",
                root: meta["root"] == "1",
                processes: ProcessRanker.rows(readProcessLoads()),
                directories: readDirectories()
            )
            let writer = Int32(meta["pid"] ?? "") ?? 0
            return (LatestReading(tick: tick, updatedAt: ts, writerPID: writer), false)
        }
    }

    /// System samples with `from < ts <= to`, oldest first, at most `limit` rows.
    /// One extra row is read so `truncated` means another sample follows the page.
    public func systemSamples(from: Double, to: Double, limit: Int) -> SamplePage {
        queue.sync {
            guard let db, limit > 0, to > from else { return SamplePage(samples: [], truncated: false) }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
                SELECT ts, cpu, gpu, net, disk FROM sample
                WHERE ts > ? AND ts <= ?
                ORDER BY ts
                LIMIT ?
                """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                return SamplePage(samples: [], truncated: false)
            }
            sqlite3_bind_int64(stmt, 1, Int64(from * 1000))
            sqlite3_bind_int64(stmt, 2, Int64(to * 1000))
            sqlite3_bind_int(stmt, 3, Int32(limit + 1))
            var rows: [SamplePoint] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                rows.append(
                    SamplePoint(
                        ts: Double(sqlite3_column_int64(stmt, 0)) / 1000,
                        cpu: sqlite3_column_double(stmt, 1),
                        gpu: sqlite3_column_double(stmt, 2),
                        net: sqlite3_column_double(stmt, 3),
                        disk: sqlite3_column_double(stmt, 4)
                    )
                )
            }
            let truncated = rows.count > limit
            if truncated { rows.removeLast() }
            return SamplePage(samples: rows, truncated: truncated)
        }
    }

    public func processRecord(id: Data) -> ProcessRecord {
        queue.sync {
            guard let db, id.count == 16 else { return ProcessRecord(life: nil, current: nil) }
            var lifeStmt: OpaquePointer?
            defer { sqlite3_finalize(lifeStmt) }
            var life: ProcessLife?
            if sqlite3_prepare_v2(db, "SELECT pid, name, started, ended FROM proc_life WHERE id = ?", -1, &lifeStmt, nil) == SQLITE_OK {
                bindBlob(lifeStmt, 1, id)
                if sqlite3_step(lifeStmt) == SQLITE_ROW {
                    let name = sqlite3_column_text(lifeStmt, 1).map { String(cString: $0) } ?? ""
                    let ended: Double? = sqlite3_column_type(lifeStmt, 3) == SQLITE_NULL ? nil : sqlite3_column_double(lifeStmt, 3)
                    life = ProcessLife(
                        id: id,
                        pid: sqlite3_column_int(lifeStmt, 0),
                        name: name,
                        started: sqlite3_column_double(lifeStmt, 2),
                        ended: ended
                    )
                }
            }
            var nowStmt: OpaquePointer?
            defer { sqlite3_finalize(nowStmt) }
            var current: ProcessDemand?
            let nowSQL = "SELECT pid, name, cpu, gpu, net, score FROM proc_now WHERE id = ?"
            if sqlite3_prepare_v2(db, nowSQL, -1, &nowStmt, nil) == SQLITE_OK {
                bindBlob(nowStmt, 1, id)
                if sqlite3_step(nowStmt) == SQLITE_ROW {
                    let name = sqlite3_column_text(nowStmt, 1).map { String(cString: $0) } ?? ""
                    current = ProcessDemand(
                        pid: sqlite3_column_int(nowStmt, 0),
                        name: name,
                        cpu: sqlite3_column_double(nowStmt, 2),
                        gpu: sqlite3_column_double(nowStmt, 3),
                        net: sqlite3_column_double(nowStmt, 4),
                        score: sqlite3_column_double(nowStmt, 5),
                        id: id
                    )
                }
            }
            return ProcessRecord(life: life, current: current)
        }
    }

    /// Five-second slots for one process. The hour chunk is only the container.
    public func processSamples(id: Data, from: Double, to: Double, limit: Int) -> SamplePage {
        queue.sync {
            guard let db, id.count == 16, limit > 0, to > from else {
                return SamplePage(samples: [], truncated: false)
            }
            let startBucket = max(0, ProcessSeries.bucket(of: from) - 1)
            let endBucket = ProcessSeries.bucket(of: to)
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
                SELECT bucket, payload FROM proc_chunk
                WHERE id = ? AND bucket >= ? AND bucket <= ?
                ORDER BY bucket
                """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                return SamplePage(samples: [], truncated: false)
            }
            bindBlob(stmt, 1, id)
            sqlite3_bind_int(stmt, 2, Int32(startBucket))
            sqlite3_bind_int(stmt, 3, Int32(endBucket))
            var rows: [SamplePoint] = []
            var truncated = false
            while sqlite3_step(stmt) == SQLITE_ROW {
                let bucket = Int(sqlite3_column_int(stmt, 0))
                guard let payload = columnBlob(stmt, 1) else { continue }
                for sample in ProcessSeries.samples(in: payload, bucket: bucket) {
                    guard sample.ts > from, sample.ts <= to else { continue }
                    if rows.count == limit {
                        truncated = true
                        break
                    }
                    rows.append(sample)
                }
                if truncated { break }
            }
            return SamplePage(samples: rows, truncated: truncated)
        }
    }

    /// Recent process lives, newest start first.
    public func processLives(limit: Int) -> (lives: [ProcessLife], truncated: Bool) {
        queue.sync {
            guard let db, limit > 0 else { return ([], false) }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = "SELECT id, pid, name, started, ended FROM proc_life ORDER BY started DESC LIMIT ?"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return ([], false) }
            sqlite3_bind_int(stmt, 1, Int32(limit + 1))
            var rows: [ProcessLife] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                guard let id = columnBlob(stmt, 0), id.count == 16 else { continue }
                let name = sqlite3_column_text(stmt, 2).map { String(cString: $0) } ?? ""
                let ended: Double? = sqlite3_column_type(stmt, 4) == SQLITE_NULL ? nil : sqlite3_column_double(stmt, 4)
                rows.append(
                    ProcessLife(
                        id: id,
                        pid: sqlite3_column_int(stmt, 1),
                        name: name,
                        started: sqlite3_column_double(stmt, 3),
                        ended: ended
                    )
                )
            }
            let truncated = rows.count > limit
            if truncated { rows.removeLast() }
            return (rows, truncated)
        }
    }

    /// Mean of the four percentages with `from < ts <= to`, in seconds.
    /// Nil when that window has no rows.
    public func average(from: Double, to: Double) -> SamplePoint? {
        queue.sync {
            guard let db else { return nil }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = """
                SELECT AVG(cpu), AVG(gpu), AVG(net), AVG(disk), COUNT(*)
                FROM sample WHERE ts > ? AND ts <= ?
                """
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return nil }
            sqlite3_bind_int64(stmt, 1, Int64(from * 1000))
            sqlite3_bind_int64(stmt, 2, Int64(to * 1000))
            guard sqlite3_step(stmt) == SQLITE_ROW, sqlite3_column_int(stmt, 4) > 0 else { return nil }
            return SamplePoint(
                ts: to,
                cpu: sqlite3_column_double(stmt, 0),
                gpu: sqlite3_column_double(stmt, 1),
                net: sqlite3_column_double(stmt, 2),
                disk: sqlite3_column_double(stmt, 3)
            )
        }
    }

    /// How long a 5s writer may go quiet before this process treats it as dead.
    /// One skipped period must not start a second writer.
    public static let writerStaleAfter: Double = TimeScale.interval * 2 + 2

    /// The newest system sample, without the process or directory ranking.
    /// Health and the menu bar call this every second. The ranking stays on `/v1/latest`.
    public func systemPulse() -> (reading: LatestReading?, busy: Bool) {
        queue.sync { readSystemPulse() }
    }

    /// True when a root collector has published a sample recently and is still alive.
    /// A root pid fails `kill(pid, 0)` with EPERM for this user, which still means the process exists.
    public func rootWriterIsLive(at now: Double, within: Double = Store.writerStaleAfter) -> Bool {
        guard let latest = systemPulse().reading, latest.tick.root, now - latest.updatedAt <= within else {
            return false
        }
        return ProcessPresence.isAlive(latest.writerPID)
    }

    public func bins(now: Double, columns: Int) -> [SeriesBin] {
        queue.sync {
            guard let db, columns > 0 else { return [] }
            let from = Int64((now - TimeScale.distantAge) * 1000)
            let to = Int64((now - TimeScale.recentAge) * 1000)
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            let sql = "SELECT ts, cpu, gpu, net, disk FROM sample WHERE ts >= ? AND ts <= ? ORDER BY ts"
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
            sqlite3_bind_int64(stmt, 1, from)
            sqlite3_bind_int64(stmt, 2, to)
            var samples: [SamplePoint] = []
            while sqlite3_step(stmt) == SQLITE_ROW {
                samples.append(
                    SamplePoint(
                        ts: Double(sqlite3_column_int64(stmt, 0)) / 1000,
                        cpu: sqlite3_column_double(stmt, 1),
                        gpu: sqlite3_column_double(stmt, 2),
                        net: sqlite3_column_double(stmt, 3),
                        disk: sqlite3_column_double(stmt, 4)
                    )
                )
            }
            return GraphSeries.bins(samples: samples, now: now, columns: columns)
        }
    }

    public func sampleCount() -> Int {
        queue.sync {
            guard let db else { return 0 }
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sample", -1, &stmt, nil) == SQLITE_OK,
                  sqlite3_step(stmt) == SQLITE_ROW
            else { return 0 }
            return Int(sqlite3_column_int(stmt, 0))
        }
    }

    public func isFresh(at now: Double, within: Double = Store.writerStaleAfter) -> Bool {
        guard let latest = latest() else { return false }
        return now - latest.updatedAt <= within
    }

    private func insertSample(_ tick: Tick) throws {
        let sql = "INSERT OR REPLACE INTO sample (ts, cpu, gpu, net, disk) VALUES (?, ?, ?, ?, ?)"
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.exec(lastError)
        }
        sqlite3_bind_int64(stmt, 1, Int64(tick.ts * 1000))
        sqlite3_bind_double(stmt, 2, tick.cpu)
        sqlite3_bind_double(stmt, 3, tick.gpu)
        sqlite3_bind_double(stmt, 4, tick.net)
        sqlite3_bind_double(stmt, 5, tick.disk)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
    }

    private func replaceProcesses(_ rows: [ProcessDemand]) throws {
        try exec("DELETE FROM proc_now")
        let sql = "INSERT INTO proc_now (pid, name, cpu, gpu, net, score, id, ppid) VALUES (?, ?, ?, ?, ?, ?, ?, ?)"
        for row in rows {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StoreError.exec(lastError)
            }
            sqlite3_bind_int(stmt, 1, row.pid)
            bindText(stmt, 2, row.name)
            sqlite3_bind_double(stmt, 3, row.cpu)
            sqlite3_bind_double(stmt, 4, row.gpu)
            sqlite3_bind_double(stmt, 5, row.net)
            sqlite3_bind_double(stmt, 6, row.score)
            bindBlob(stmt, 7, row.id)
            sqlite3_bind_int(stmt, 8, row.ppid)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
        }
    }

    private func writeSeries(_ rows: [ProcessFlush]) throws {
        for row in rows where row.key.count == 16 {
            var life: OpaquePointer?
            defer { sqlite3_finalize(life) }
            let lifeSQL = """
                INSERT INTO proc_life (id, pid, started, ended, name) VALUES (?, ?, ?, ?, ?)
                ON CONFLICT(id) DO UPDATE SET
                  pid = excluded.pid,
                  started = excluded.started,
                  ended = excluded.ended,
                  name = excluded.name
                """
            guard sqlite3_prepare_v2(db, lifeSQL, -1, &life, nil) == SQLITE_OK else {
                throw StoreError.exec(lastError)
            }
            bindBlob(life, 1, row.key)
            sqlite3_bind_int(life, 2, row.pid)
            sqlite3_bind_double(life, 3, row.started)
            if let ended = row.ended {
                sqlite3_bind_double(life, 4, ended)
            } else {
                sqlite3_bind_null(life, 4)
            }
            bindText(life, 5, row.name)
            guard sqlite3_step(life) == SQLITE_DONE else { throw StoreError.exec(lastError) }
            for chunk in row.chunks {
                var stmt: OpaquePointer?
                defer { sqlite3_finalize(stmt) }
                guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO proc_chunk (id, bucket, payload) VALUES (?, ?, ?)", -1, &stmt, nil) == SQLITE_OK else {
                    throw StoreError.exec(lastError)
                }
                bindBlob(stmt, 1, row.key)
                sqlite3_bind_int(stmt, 2, Int32(chunk.bucket))
                bindBlob(stmt, 3, chunk.payload)
                guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
            }
        }
    }

    public struct VolumeSnapshot: Equatable, Sendable {
        public var observations: [DirectoryObservation]
        public var blocked: [String]
        public var blockedCount: Int
        public var measuredAt: Double?
        public var partial: Bool
    }

    /// Unix time of the last finished census, without reading the directory rows.
    public func volumeMeasuredAt() -> Double? {
        queue.sync { Double(readMeta()["volume_measured_at"] ?? "") }
    }

    /// Stored sizes of files sitting directly in each directory. Nil `measuredAt` means no census yet.
    public func volumeSnapshot() -> VolumeSnapshot {
        queue.sync {
            let meta = readMeta()
            let measured = Double(meta["volume_measured_at"] ?? "")
            let count = Int(meta["volume_blocked_count"] ?? "") ?? 0
            return VolumeSnapshot(
                observations: readVolumeObservations(),
                blocked: readBlocked(),
                blockedCount: count,
                measuredAt: measured,
                partial: count > 0
            )
        }
    }

    public func replaceVolume(
        observations: [DirectoryObservation],
        blocked: [String],
        blockedCount: Int,
        measuredAt: Double
    ) throws {
        try queue.sync {
            try exec("BEGIN IMMEDIATE")
            do {
                try exec("DELETE FROM dir_size")
                try exec("DELETE FROM dir_blocked")
                let sql = "INSERT INTO dir_size (path, bytes) VALUES (?, ?)"
                for row in observations where row.bytes > 0 {
                    var stmt: OpaquePointer?
                    defer { sqlite3_finalize(stmt) }
                    guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                        throw StoreError.exec(lastError)
                    }
                    bindText(stmt, 1, row.directory)
                    sqlite3_bind_int64(stmt, 2, Int64(row.bytes))
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
                }
                let blockSQL = "INSERT OR IGNORE INTO dir_blocked (path) VALUES (?)"
                for path in blocked {
                    var stmt: OpaquePointer?
                    defer { sqlite3_finalize(stmt) }
                    guard sqlite3_prepare_v2(db, blockSQL, -1, &stmt, nil) == SQLITE_OK else {
                        throw StoreError.exec(lastError)
                    }
                    bindText(stmt, 1, path)
                    guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
                }
                try putMetaValue("volume_measured_at", String(measuredAt))
                try putMetaValue("volume_blocked_count", String(blockedCount))
                try exec("COMMIT")
            } catch {
                sqlite3_exec(db, "ROLLBACK", nil, nil, nil)
                throw error
            }
        }
    }

    /// Directory I/O over the ranking window, before the popover collapses it.
    public func directoryObservations() -> (observations: [DirectoryObservation], windowSeconds: Double) {
        queue.sync {
            let meta = readMeta()
            let window = Double(meta["dir_window_seconds"] ?? "") ?? 0
            return (readDirectoryObservations(), window)
        }
    }

    private func replaceDirectoryObservations(_ rows: [DirectoryObservation]) throws {
        try exec("DELETE FROM dir_obs")
        let sql = "INSERT INTO dir_obs (path, bytes, hottest_file, hottest_file_bytes) VALUES (?, ?, ?, ?)"
        for row in rows where row.bytes > 0 {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StoreError.exec(lastError)
            }
            bindText(stmt, 1, row.directory)
            sqlite3_bind_int64(stmt, 2, Int64(row.bytes))
            if let file = row.hottestFile {
                bindText(stmt, 3, file)
            } else {
                sqlite3_bind_null(stmt, 3)
            }
            sqlite3_bind_int64(stmt, 4, Int64(row.hottestFileBytes))
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
        }
    }

    private func readDirectoryObservations() -> [DirectoryObservation] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT path, bytes, hottest_file, hottest_file_bytes FROM dir_obs"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var rows: [DirectoryObservation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let file = sqlite3_column_type(stmt, 2) == SQLITE_NULL
                ? nil
                : sqlite3_column_text(stmt, 2).map { String(cString: $0) }
            rows.append(
                DirectoryObservation(
                    directory: path,
                    bytes: UInt64(sqlite3_column_int64(stmt, 1)),
                    hottestFile: file,
                    hottestFileBytes: UInt64(sqlite3_column_int64(stmt, 3))
                )
            )
        }
        return rows
    }

    private func replaceDirectories(_ rows: [DirectoryDemand]) throws {
        try exec("DELETE FROM dir_now")
        let sql = "INSERT INTO dir_now (path, bytes_per_sec, share, scattered, hottest_file) VALUES (?, ?, ?, ?, ?)"
        for row in rows {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else {
                throw StoreError.exec(lastError)
            }
            bindText(stmt, 1, row.path)
            sqlite3_bind_double(stmt, 2, row.bytesPerSec)
            sqlite3_bind_double(stmt, 3, row.share)
            sqlite3_bind_int(stmt, 4, row.scattered ? 1 : 0)
            if let file = row.hottestFile {
                bindText(stmt, 5, file)
            } else {
                sqlite3_bind_null(stmt, 5)
            }
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
        }
    }

    private func putMetaValue(_ key: String, _ value: String) throws {
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK else {
            throw StoreError.exec(lastError)
        }
        bindText(stmt, 1, key)
        bindText(stmt, 2, value)
        guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
    }

    private func readVolumeObservations() -> [DirectoryObservation] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT path, bytes FROM dir_size", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var rows: [DirectoryObservation] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            rows.append(DirectoryObservation(directory: path, bytes: UInt64(sqlite3_column_int64(stmt, 1))))
        }
        return rows
    }

    private func readBlocked() -> [String] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT path FROM dir_blocked ORDER BY path", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var rows: [String] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            rows.append(sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? "")
        }
        return rows
    }

    private func putMeta(_ tick: Tick) throws {
        let pairs: [(String, String)] = [
            ("net_bps", String(tick.netBytesPerSec)),
            ("disk_bps", String(tick.diskBytesPerSec)),
            ("link_mbps", String(tick.linkMbps)),
            ("iface", tick.interfaceName),
            ("disk", tick.diskDevice),
            ("root", tick.root ? "1" : "0"),
            ("pid", String(getpid())),
            ("dir_window_seconds", String(tick.directoryWindowSeconds)),
        ]
        for (key, value) in pairs {
            var stmt: OpaquePointer?
            defer { sqlite3_finalize(stmt) }
            guard sqlite3_prepare_v2(db, "INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)", -1, &stmt, nil) == SQLITE_OK else {
                throw StoreError.exec(lastError)
            }
            bindText(stmt, 1, key)
            bindText(stmt, 2, value)
            guard sqlite3_step(stmt) == SQLITE_DONE else { throw StoreError.exec(lastError) }
        }
    }

    private func readMeta() -> [String: String] {
        guard let db else { return [:] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT key, value FROM meta", -1, &stmt, nil) == SQLITE_OK else { return [:] }
        var out: [String: String] = [:]
        while sqlite3_step(stmt) == SQLITE_ROW {
            guard let keyC = sqlite3_column_text(stmt, 0), let valueC = sqlite3_column_text(stmt, 1) else { continue }
            out[String(cString: keyC)] = String(cString: valueC)
        }
        return out
    }

    /// Own load of each stored process. The ranked tree is derived from this.
    public func processLoads() -> [ProcessDemand] {
        queue.sync { readProcessLoads() }
    }

    private func readProcessLoads() -> [ProcessDemand] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "SELECT pid, name, cpu, gpu, net, score, id, ppid FROM proc_now", -1, &stmt, nil) == SQLITE_OK else {
            return []
        }
        var rows: [ProcessDemand] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let name = sqlite3_column_text(stmt, 1).map { String(cString: $0) } ?? ""
            let cpu = sqlite3_column_double(stmt, 2)
            let gpu = sqlite3_column_double(stmt, 3)
            let net = sqlite3_column_double(stmt, 4)
            rows.append(
                ProcessDemand(
                    pid: sqlite3_column_int(stmt, 0),
                    name: name,
                    cpu: cpu,
                    gpu: gpu,
                    net: net,
                    score: sqlite3_column_double(stmt, 5),
                    id: columnBlob(stmt, 6) ?? Data(),
                    ppid: sqlite3_column_int(stmt, 7),
                    ownCPU: cpu,
                    ownGPU: gpu,
                    ownNet: net
                )
            )
        }
        return rows
    }

    private func readDirectories() -> [DirectoryDemand] {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        let sql = "SELECT path, bytes_per_sec, share, scattered, hottest_file FROM dir_now ORDER BY bytes_per_sec DESC"
        guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK else { return [] }
        var rows: [DirectoryDemand] = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            let path = sqlite3_column_text(stmt, 0).map { String(cString: $0) } ?? ""
            let file = sqlite3_column_type(stmt, 4) == SQLITE_NULL
                ? nil
                : sqlite3_column_text(stmt, 4).map { String(cString: $0) }
            rows.append(
                DirectoryDemand(
                    path: path,
                    bytesPerSec: sqlite3_column_double(stmt, 1),
                    share: sqlite3_column_double(stmt, 2),
                    scattered: sqlite3_column_int(stmt, 3) != 0,
                    hottestFile: file
                )
            )
        }
        return rows
    }

    private func exec(_ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
            throw StoreError.exec(lastError)
        }
    }

    private var lastError: String {
        guard let db else { return "closed" }
        return String(cString: sqlite3_errmsg(db))
    }

    private func columnNames(_ table: String) -> Set<String> {
        guard let db else { return [] }
        var stmt: OpaquePointer?
        defer { sqlite3_finalize(stmt) }
        guard sqlite3_prepare_v2(db, "PRAGMA table_info(\(table))", -1, &stmt, nil) == SQLITE_OK else { return [] }
        var names: Set<String> = []
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let text = sqlite3_column_text(stmt, 1) {
                names.insert(String(cString: text))
            }
        }
        return names
    }

    private func bindBlob(_ stmt: OpaquePointer?, _ index: Int32, _ value: Data) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = value.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, index, raw.baseAddress, Int32(value.count), transient)
        }
    }

    private func columnBlob(_ stmt: OpaquePointer?, _ index: Int32) -> Data? {
        guard let bytes = sqlite3_column_blob(stmt, index) else { return nil }
        let count = Int(sqlite3_column_bytes(stmt, index))
        guard count > 0 else { return Data() }
        return Data(bytes: bytes, count: count)
    }

    private func bindText(_ stmt: OpaquePointer?, _ index: Int32, _ value: String) {
        let transient = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        sqlite3_bind_text(stmt, index, value, -1, transient)
    }

    private func handToConsoleUser(directory: String) {
        var uid: uid_t = 0
        var gid: gid_t = 0
        guard let cfName = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) else { return }
        let name = cfName as String
        guard !name.isEmpty, name != "loginwindow", let pwd = getpwnam(name) else { return }
        let user = pwd.pointee.pw_uid
        let group = pwd.pointee.pw_gid
        chown(directory, user, group)
        chmod(directory, 0o755)
        chown(path, user, group)
        chmod(path, 0o644)
    }
}

public enum StoreError: Error, Equatable {
    case open(String)
    case exec(String)
}

public enum WriterLockError: Error, Equatable {
    case open(String)
}

/// Exclusive advisory lock. The process that holds it is the only collector.
/// The lock dies with the process, including when Supervisor kills it.
public final class WriterLock: @unchecked Sendable {
    private let gate = NSLock()
    private var fd: Int32 = -1

    public init() {}

    deinit { release() }

    public var isHeld: Bool {
        gate.lock()
        defer { gate.unlock() }
        return fd >= 0
    }

    public func tryAcquire(path: String) -> Bool {
        gate.lock()
        defer { gate.unlock() }
        if fd >= 0 { return true }
        guard let opened = openLock(path) else { return false }
        if flock(opened, LOCK_EX | LOCK_NB) == 0 {
            fd = opened
            return true
        }
        close(opened)
        return false
    }

    public func acquire(path: String) throws {
        gate.lock()
        defer { gate.unlock() }
        if fd >= 0 { return }
        guard let opened = openLock(path) else {
            throw WriterLockError.open(String(cString: strerror(errno)))
        }
        while flock(opened, LOCK_EX) != 0 {
            if errno != EINTR {
                let message = String(cString: strerror(errno))
                close(opened)
                throw WriterLockError.open(message)
            }
        }
        fd = opened
    }

    public func release() {
        gate.lock()
        defer { gate.unlock() }
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }

    private func openLock(_ path: String) -> Int32? {
        var opened = open(path, O_RDWR | O_CLOEXEC)
        if opened < 0 {
            opened = open(path, O_RDWR | O_CREAT | O_CLOEXEC, 0o644)
        }
        if opened < 0 {
            opened = open(path, O_RDONLY | O_CLOEXEC)
        }
        guard opened >= 0 else { return nil }
        return opened
    }
}

/// `proc_listallpids(nil, 0)` returns a pid count. The filled call returns how many
/// pids it wrote, and that equals the capacity when the buffer was too small.
func listAllPids() -> [pid_t] {
    var count = max(Int(proc_listallpids(nil, 0)), 256)
    for _ in 0..<5 {
        var pids = [pid_t](repeating: 0, count: count)
        let placed = proc_listallpids(&pids, Int32(MemoryLayout<pid_t>.size * count))
        if placed < 0 { return [] }
        if placed < Int32(count) {
            return Array(pids.prefix(Int(placed)))
        }
        count *= 2
    }
    return []
}

public enum ProcessPresence {
    /// `kill(pid, 0)` returns EPERM for a live process the caller may not signal.
    /// A root LaunchDaemon looks dead to the menu-bar app if that is treated as absence.
    public static func isAlive(_ pid: pid_t) -> Bool {
        guard pid > 0 else { return false }
        errno = 0
        if kill(pid, 0) == 0 { return true }
        return errno == EPERM
    }
}

public enum RootHelper {
    private static let lock = NSLock()
    private static var cachedPID: pid_t = 0
    private static var cachedPath = ""

    /// True when `binary` is a live process. The default is the installed loadmond.
    public static func isRunning(binary: String = LoadmonPaths.helperBinary) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cachedPath == binary, ProcessPresence.isAlive(cachedPID), executablePath(cachedPID) == binary {
            return true
        }
        cachedPID = 0
        cachedPath = ""
        for pid in listAllPids() where pid > 0 {
            if executablePath(pid) == binary {
                cachedPID = pid
                cachedPath = binary
                return true
            }
        }
        return false
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        let n = proc_pidpath(pid, &buf, UInt32(buf.count))
        guard n > 0 else { return nil }
        return String(cString: buf)
    }
}
