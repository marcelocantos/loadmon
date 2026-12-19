// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// One five-second system row. Percentages are 0-100.
public struct SysSample: Equatable, Sendable {
    public var ts: Int64
    public var cpu: Double
    public var gpu: Double
    public var net: Double
    public var diskIO: Double
    public var externalDiskIO: Double?
    public var internalDiskUsed: Double?
    public var externalDiskUsed: Double?
    public var mem: Double
    public var memPressure: Int
    public var swapBytes: UInt64
    /// The swap files' size (`vm.swapusage` total). Nil in rows from before schema 7.
    public var swapAllocatedBytes: UInt64?
    public var diskFreeBytes: UInt64
    /// False when the volume probe did not answer on this sample: `diskFreeBytes` and `diskUsed`
    /// are then the last reading carried forward, not a reading (🎯T76).
    public var diskMeasured: Bool
    /// A stored zero that is a reading. Zero in a row from before 🎯T76 may be a failed probe.
    public var zeroIsReading = false
    public var diskUsed: Double
    public var netBytes: UInt64
    public var diskBytes: UInt64

    public init(ts: Int64, cpu: Double, gpu: Double, net: Double, diskIO: Double, mem: Double, memPressure: Int,
                swapBytes: UInt64, swapAllocatedBytes: UInt64? = nil, diskFreeBytes: UInt64, diskUsed: Double,
                netBytes: UInt64, diskBytes: UInt64, externalDiskIO: Double? = nil,
                internalDiskUsed: Double? = nil, externalDiskUsed: Double? = nil, diskMeasured: Bool = true) {
        self.diskMeasured = diskMeasured
        self.ts = ts
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
        self.diskIO = diskIO
        self.externalDiskIO = externalDiskIO
        self.internalDiskUsed = internalDiskUsed
        self.externalDiskUsed = externalDiskUsed
        self.mem = mem
        self.memPressure = memPressure
        self.swapBytes = swapBytes
        self.swapAllocatedBytes = swapAllocatedBytes
        self.diskFreeBytes = diskFreeBytes
        self.diskUsed = diskUsed
        self.netBytes = netBytes
        self.diskBytes = diskBytes
    }
}

/// `sys_5s.storage_writable_space`: what a stored system row means. The column began as a flag
/// for the storage figures (schema 12) and is the row's format: 0 for figures from before then,
/// and otherwise 1 plus the flags below. They are values in an existing column, not a schema
/// step, so a build from before 🎯T76 still opens the database: it reads a flagged row as one
/// without storage figures. Ordinary rows stay 1.
struct SysRowFormat: Equatable {
    /// Storage figures from before schema 12, which counted APFS reservations as occupied.
    static let legacy: Int64 = 0
    static let current: Int64 = 1
    /// The volume probe did not answer: free space is the last reading carried forward.
    static let unmeasured: Int64 = 1
    /// Free space of zero is a reading. Rows from before 🎯T76 used zero for a failed probe too.
    static let zeroRead: Int64 = 2

    var flags: Int64

    init(stored: Int64) { flags = stored <= SysRowFormat.legacy ? 0 : stored - SysRowFormat.current }

    init(_ sample: SysSample) {
        flags = 0
        if !sample.diskMeasured { flags |= SysRowFormat.unmeasured }
        if sample.diskMeasured, sample.diskFreeBytes == 0 { flags |= SysRowFormat.zeroRead }
    }

    var stored: Int64 { SysRowFormat.current + flags }
    var measured: Bool { flags & SysRowFormat.unmeasured == 0 }
    var zeroIsReading: Bool { flags & SysRowFormat.zeroRead != 0 }

    /// SQL that is true for a row whose free space is a reading, not one carried forward.
    static let measuredSQL = "(storage_writable_space = 0 OR ((storage_writable_space - 1) & 1) = 0)"
}

public struct StoredProc: Equatable, Sendable {
    public var dbID: Int64
    public var proc: ProcID
    public var name: String
    public var firstSeen: Int64
    public var ended: Int64?
}

/// One stored process row at a resolution: `step` seconds per row.
public struct ProcSeriesRow: Equatable, Sendable {
    public var ts: Int64
    public var cpuMs: Int64
    public var reapedMs: Int64
    public var memMB: Int64
    public var writtenKB: Int64
    public var gpuMs: Int64
    public var netKB: Int64
}

public enum Retention {
    public static let executableHistory: Int64 = 7 * 86_400
    public static let sys5s: Int64 = 8 * 86_400
    public static let sys1m: Int64 = 60 * 86_400
    public static let proc1m: Int64 = 8 * 86_400
    public static let proc1h: Int64 = 90 * 86_400
    public static let wl1m: Int64 = 60 * 86_400
}

/// The daemon's SQLite file. One writer connection and one reader connection,
/// each behind its own lock, so a slow API read never holds up a fold.
public final class Database: @unchecked Sendable {
    public let path: String
    let writer: SQLiteDB
    let reader: SQLiteDB
    let writeLock = NSLock()
    let readLock = NSLock()
    /// Names and paths repeat across thousands of process rows, so each distinct one is stored once.
    private var textIDs: [String: Int64] = [:]

    public init(path: String) throws {
        self.path = path
        let directory = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        writer = try SQLiteDB(path: path)
        try writer.exec("PRAGMA journal_mode = WAL")
        try writer.exec("PRAGMA synchronous = NORMAL")
        try writer.exec("PRAGMA foreign_keys = ON")
        try Schema.migrate(writer)
        try writer.exec("PRAGMA optimize = 0x10002")
        reader = try SQLiteDB(path: path, readOnly: true)
    }

    public var schemaVersion: Int { Schema.version }

    public func close() {
        writeLock.lock()
        try? writer.exec("PRAGMA optimize")
        writer.close()
        writeLock.unlock()
        readLock.lock()
        reader.close()
        readLock.unlock()
    }

    // MARK: Writes

    public func seed() throws -> LedgerSeed {
        writeLock.lock()
        defer { writeLock.unlock() }
        var seed = LedgerSeed()
        try writer.run("SELECT id, pid, start_us FROM proc WHERE ended IS NULL") { row in
            seed.openProcs[ProcID(pid: Int32(truncatingIfNeeded: row.int(1)), startUs: UInt64(row.int(2)))] = row.int(0)
        }
        seed.nextProcID = (try writer.scalarInt("SELECT max(id) FROM proc") ?? 0) + 1
        try writer.run("SELECT id, key FROM workload WHERE kind <> 'agent' OR ended IS NULL") { row in
            seed.workloads[row.text(1)] = row.int(0)
        }
        seed.nextWorkloadID = (try writer.scalarInt("SELECT max(id) FROM workload") ?? 0) + 1
        return seed
    }

    /// One minute in its own transaction. Returns the number of rows written.
    @discardableResult
    public func writeMinute(samples: [SysSample], batch: FoldBatch) throws -> Int {
        try writeMinutes([(samples, batch)])
    }

    /// Several minutes in one transaction, so the tail pages of each table are written once.
    @discardableResult
    public func writeMinutes(_ minutes: [(samples: [SysSample], batch: FoldBatch)]) throws -> Int {
        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            return try writer.transaction {
                var rows = 0
                for minute in minutes {
                    rows += try writeMinuteRows(samples: minute.samples, batch: minute.batch)
                }
                return rows
            }
        } catch {
            // The transaction may have cached IDs for rows SQLite just rolled back.
            textIDs.removeAll(keepingCapacity: true)
            throw error
        }
    }

    func indexSystemCapture(_ records: [CaptureLog.Record]) throws -> Int {
        try indexCapture(records, key: "capture_system") { records in
            let samples = try records.map { try SysSample(capture: $0.payload) }
            let byMinute = Dictionary(grouping: samples) { $0.ts / 60 * 60 }
            return try byMinute.keys.sorted().reduce(0) { total, minute in
                total + (try writeSystemRows(samples: byMinute[minute, default: []], minute: minute))
            }
        }
    }

    func indexWorkloadCapture(_ records: [CaptureLog.Record]) throws -> (rows: Int, procs: Int) {
        var procs = 0
        let rows = try indexCapture(records, key: "capture_workload") { records in
            try records.reduce(0) { total, record in
                let batch = try FoldBatch(capture: record.payload)
                procs += batch.procs.count
                return total + (try writeWorkloadRows(batch))
            }
        }
        return (rows, procs)
    }

    private func indexCapture(_ records: [CaptureLog.Record], key: String,
                              write: ([CaptureLog.Record]) throws -> Int) throws -> Int {
        guard let last = records.last else { return 0 }
        writeLock.lock()
        defer { writeLock.unlock() }
        do {
            return try writer.transaction {
                let applied = try writer.scalarInt("SELECT CAST(value AS INTEGER) FROM meta WHERE key = ?", [.text(key)]) ?? 0
                let remaining = Array(records.drop(while: { $0.sequence <= UInt64(applied) }))
                guard !remaining.isEmpty else { return 0 }
                guard remaining.first?.sequence == UInt64(applied) + 1 else { throw CaptureLog.Failure.sequenceGap }
                let rows = try write(remaining)
                try writer.run("INSERT INTO meta VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
                               [.text(key), .text(String(last.sequence))])
                return rows
            }
        } catch {
            textIDs.removeAll(keepingCapacity: true)
            throw error
        }
    }

    func checkpointCapture() throws -> Bool {
        writeLock.lock()
        defer { writeLock.unlock() }
        var complete = false
        try writer.run("PRAGMA wal_checkpoint(FULL)") { row in complete = row.int(0) == 0 }
        return complete
    }

    private func writeSystemRows(samples: [SysSample], minute: Int64) throws -> Int {
        var rows = 0
        for sample in samples {
            try writer.run(
                """
                INSERT INTO sys_5s (ts, cpu, gpu, net, disk_io, mem, mem_pressure, swap_bytes, disk_free_bytes, net_bytes, disk_bytes,
                                    swap_allocated_bytes, external_disk_io, internal_disk_used, external_disk_used,
                                    storage_writable_space)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (ts) DO UPDATE SET
                    cpu = excluded.cpu, gpu = excluded.gpu, net = excluded.net, disk_io = excluded.disk_io,
                    mem = excluded.mem, mem_pressure = excluded.mem_pressure, swap_bytes = excluded.swap_bytes,
                    disk_free_bytes = excluded.disk_free_bytes, swap_allocated_bytes = excluded.swap_allocated_bytes,
                    external_disk_io = excluded.external_disk_io,
                    internal_disk_used = excluded.internal_disk_used, external_disk_used = excluded.external_disk_used,
                    storage_writable_space = excluded.storage_writable_space,
                    net_bytes = sys_5s.net_bytes + excluded.net_bytes, disk_bytes = sys_5s.disk_bytes + excluded.disk_bytes
                """,
                [.int(sample.ts), .double(sample.cpu), .double(sample.gpu), .double(sample.net), .double(sample.diskIO),
                 .double(sample.mem), .int(sample.memPressure), .int(sample.swapBytes), .int(sample.diskFreeBytes),
                 .int(sample.netBytes), .int(sample.diskBytes), sample.swapAllocatedBytes.map { .int($0) } ?? .null,
                 sample.externalDiskIO.map { .double($0) } ?? .null,
                 sample.internalDiskUsed.map { .double($0) } ?? .null, sample.externalDiskUsed.map { .double($0) } ?? .null,
                 .int(SysRowFormat(sample).stored)]
            )
            rows += 1
        }
        if !samples.isEmpty {
            try writer.run(
                """
                INSERT INTO sys_1m (ts, cpu_avg, cpu_max, gpu_avg, gpu_max, net_avg, net_max, disk_io_avg, disk_io_max,
                                    mem_avg, mem_max, mem_pressure_max, swap_bytes_max, disk_free_bytes_min, net_bytes, disk_bytes)
                SELECT ?, avg(cpu), max(cpu), avg(gpu), max(gpu), avg(net), max(net), avg(disk_io), max(disk_io),
                       avg(mem), max(mem), max(mem_pressure), max(swap_bytes),
                       coalesce(min(CASE WHEN \(SysRowFormat.measuredSQL) THEN disk_free_bytes END), min(disk_free_bytes)),
                       sum(net_bytes), sum(disk_bytes)
                FROM sys_5s
                WHERE ts >= ? AND ts < ?
                HAVING count(*) > 0
                ON CONFLICT (ts) DO UPDATE SET
                    cpu_avg = excluded.cpu_avg, cpu_max = excluded.cpu_max,
                    gpu_avg = excluded.gpu_avg, gpu_max = excluded.gpu_max,
                    net_avg = excluded.net_avg, net_max = excluded.net_max,
                    disk_io_avg = excluded.disk_io_avg, disk_io_max = excluded.disk_io_max,
                    mem_avg = excluded.mem_avg, mem_max = excluded.mem_max,
                    mem_pressure_max = excluded.mem_pressure_max, swap_bytes_max = excluded.swap_bytes_max,
                    disk_free_bytes_min = excluded.disk_free_bytes_min,
                    net_bytes = excluded.net_bytes, disk_bytes = excluded.disk_bytes
                """,
                [.int(minute), .int(minute), .int(minute + 60)]
            )
            rows += writer.changes
        }
        return rows
    }

    private func writeMinuteRows(samples: [SysSample], batch: FoldBatch) throws -> Int {
        let system = try writeSystemRows(samples: samples, minute: batch.minute)
        return system + (try writeWorkloadRows(batch))
    }

    private func writeWorkloadRows(_ batch: FoldBatch) throws -> Int {
        var rows = 0
        for workload in batch.workloads {
            try writer.run(
                """
                INSERT INTO workload (id, key, kind, rule, title, first_seen, last_seen)
                VALUES (?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (key) DO NOTHING
                """,
                [.int(workload.id), .text(workload.key), .text(workload.kind), .int(workload.rule),
                 .text(workload.title), .int(workload.firstSeen), .int(workload.firstSeen)]
            )
            rows += 1
        }
        for proc in batch.procs {
            var generationID: Int64?
            if let generation = proc.generation {
                try writer.run(
                    """
                    INSERT INTO exe_gen (dev, ino, size, mtime_ns, cdhash, first_seen, last_seen)
                    VALUES (?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (dev, ino, size, mtime_ns) DO UPDATE SET
                        cdhash = coalesce(exe_gen.cdhash, excluded.cdhash),
                        first_seen = min(exe_gen.first_seen, excluded.first_seen),
                        last_seen = max(exe_gen.last_seen, excluded.last_seen)
                    """,
                    [.int(generation.dev), .int(generation.ino), .int(generation.size), .int(generation.mtimeNs),
                     generation.cdhash.map { .text($0) } ?? .null, .int(proc.firstSeen), .int(proc.firstSeen)]
                )
                generationID = try writer.scalarInt(
                    "SELECT id FROM exe_gen WHERE dev = ? AND ino = ? AND size = ? AND mtime_ns = ?",
                    [.int(generation.dev), .int(generation.ino), .int(generation.size), .int(generation.mtimeNs)])
                rows += 1
            }
            try writer.run(
                """
                INSERT INTO proc (id, pid, start_us, parent_id, workload_id, uid, name_id, exe_id, cwd_id, first_seen, gen_id)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (start_us, pid) DO NOTHING
                """,
                [.int(proc.id), .int(proc.proc.pid), .int(proc.proc.startUs), .optionalInt(proc.parentID),
                 .int(proc.workloadID), .int(proc.uid), .int(try textID(proc.name)), .int(try textID(proc.exe)),
                 .int(try textID(proc.cwd)), .int(proc.firstSeen), .optionalInt(generationID)]
            )
            rows += 1
        }
        for minute in batch.minutes {
            try writer.run(
                """
                INSERT INTO proc_1m (ts, proc_id, cpu_ms, reaped_ms, cpu_peak, mem_mb, read_kb, written_kb, gpu_ms, net_kb)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (ts, proc_id) DO UPDATE SET
                    cpu_ms = proc_1m.cpu_ms + excluded.cpu_ms, reaped_ms = proc_1m.reaped_ms + excluded.reaped_ms,
                    cpu_peak = max(proc_1m.cpu_peak, excluded.cpu_peak), mem_mb = max(proc_1m.mem_mb, excluded.mem_mb),
                    read_kb = proc_1m.read_kb + excluded.read_kb, written_kb = proc_1m.written_kb + excluded.written_kb,
                    gpu_ms = proc_1m.gpu_ms + excluded.gpu_ms, net_kb = proc_1m.net_kb + excluded.net_kb
                """,
                [.int(batch.minute), .int(minute.procID), .int(minute.cpuMs), .int(minute.reapedMs), .int(minute.cpuPeak),
                 .int(minute.memMB), .int(minute.readKB), .int(minute.writtenKB), .int(minute.gpuMs), .int(minute.netKB)]
            )
            rows += 1
        }
        for row in batch.workloadMinutes {
            try writer.run(
                """
                INSERT INTO wl_1m (ts, workload_id, cpu_ms, cpu_peak, mem_mb, read_kb, written_kb, gpu_ms, net_kb, procs)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT (ts, workload_id) DO UPDATE SET
                    cpu_ms = wl_1m.cpu_ms + excluded.cpu_ms, cpu_peak = max(wl_1m.cpu_peak, excluded.cpu_peak),
                    mem_mb = max(wl_1m.mem_mb, excluded.mem_mb), procs = max(wl_1m.procs, excluded.procs),
                    read_kb = wl_1m.read_kb + excluded.read_kb, written_kb = wl_1m.written_kb + excluded.written_kb,
                    gpu_ms = wl_1m.gpu_ms + excluded.gpu_ms, net_kb = wl_1m.net_kb + excluded.net_kb
                """,
                [.int(batch.minute), .int(row.workloadID), .int(row.cpuMs), .int(row.cpuPeak), .int(row.memMB),
                 .int(row.readKB), .int(row.writtenKB), .int(row.gpuMs), .int(row.netKB), .int(row.procs)]
            )
            rows += 1
        }
        for row in batch.ruleMinutes {
            try writer.run(
                """
                INSERT INTO rule_1m (ts, rule, cpu_ms, written_kb, mem_mb_seconds)
                VALUES (?, ?, ?, ?, ?)
                ON CONFLICT (ts, rule) DO UPDATE SET
                    cpu_ms = rule_1m.cpu_ms + excluded.cpu_ms, written_kb = rule_1m.written_kb + excluded.written_kb,
                    mem_mb_seconds = rule_1m.mem_mb_seconds + excluded.mem_mb_seconds
                """,
                [.int(batch.minute), .int(row.rule), .int(row.cpuMs), .int(row.writtenKB), .int(row.memMBSeconds)]
            )
            rows += 1
        }
        for seen in batch.workloadsSeen {
            try writer.run("UPDATE workload SET last_seen = ?, ended = NULL WHERE id = ?", [.int(seen.at), .int(seen.id)])
        }
        for ended in batch.workloadsEnded {
            try writer.run("UPDATE workload SET ended = ? WHERE id = ? AND ended IS NULL", [.int(ended.at), .int(ended.id)])
        }
        for ended in batch.ended {
            try writer.run("UPDATE proc SET ended = ? WHERE id = ? AND ended IS NULL", [.int(ended.at), .int(ended.id)])
            rows += writer.changes
        }
        return rows
    }

    /// Id of a stored string, adding it if new. Call inside the writer's transaction.
    private func textID(_ value: String) throws -> Int64 {
        if let id = textIDs[value] { return id }
        try writer.run("INSERT INTO text_value (value) VALUES (?) ON CONFLICT (value) DO NOTHING", [.text(value)])
        guard let id = try writer.scalarInt("SELECT id FROM text_value WHERE value = ?", [.text(value)]) else {
            throw SQLiteError.statement("text_value lost \(value.prefix(40))", sql: "")
        }
        textIDs[value] = id
        return id
    }

    /// Drops ended processes nothing refers to. Runs with foreign keys off (`prune`): the
    /// parent, name and cwd columns have no index (schema step seventeen), so the checks are
    /// set-based, never a scan per row, which once held every write for over 10 minutes (20 Nov).
    static let pruneEndedProcs = """
        DELETE FROM proc
        WHERE ended IS NOT NULL
          AND ended < ?
          AND id NOT IN (SELECT proc_id FROM proc_1m)
          AND NOT EXISTS (SELECT 1 FROM proc_1h WHERE proc_1h.proc_id = proc.id)
          AND id NOT IN (SELECT parent_id FROM proc WHERE ended IS NULL AND parent_id IS NOT NULL)
        """

    /// What `ON DELETE SET NULL` did for a pruned parent, in one pass.
    static let clearPrunedParents = """
        UPDATE proc SET parent_id = NULL
        WHERE parent_id IS NOT NULL AND parent_id NOT IN (SELECT id FROM proc)
        """

    /// Drops file generations no process row refers to (schema step fifteen indexes the lookup).
    static let pruneGenerations = """
        DELETE FROM exe_gen
        WHERE NOT EXISTS (SELECT 1 FROM proc WHERE proc.gen_id = exe_gen.id)
        """

    /// Drops text values no process names, against one set of the ids in use per column. Runs with
    /// foreign keys off, like `pruneEndedProcs`: the referring columns are not indexed.
    static let pruneTextValues = """
        DELETE FROM text_value
        WHERE id NOT IN (SELECT name_id FROM proc)
          AND id NOT IN (SELECT exe_id FROM proc)
          AND id NOT IN (SELECT cwd_id FROM proc)
        """

    /// Rolls complete hours into the hourly tables, then applies retention. Safe to repeat.
    public func hourly(now: Int64) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        let currentHour = now / 3600 * 3600
        let folded = try writer.scalarInt("SELECT CAST(value AS INTEGER) FROM meta WHERE key = 'hour_folded_until'")
        let earliest = try writer.scalarInt("""
            SELECT min(ts)
            FROM (
                SELECT min(ts) AS ts FROM sys_1m
                UNION ALL SELECT min(ts) AS ts FROM proc_1m
                UNION ALL SELECT min(ts) AS ts FROM wl_1m
            )
            """) ?? currentHour
        // Process hours outlive system minutes. Catch them up before deleting their source rows.
        var hour = max(folded ?? (earliest / 3600 * 3600), currentHour - Retention.proc1h)
        try writer.transaction {
            while hour < currentHour {
                let end = hour + 3600
                try writer.run(
                    """
                    INSERT INTO sys_1h (ts, cpu_avg, cpu_max, gpu_avg, gpu_max, net_avg, net_max, disk_io_avg, disk_io_max,
                                        mem_avg, mem_max, mem_pressure_max, swap_bytes_max, disk_free_bytes_min, net_bytes, disk_bytes)
                    SELECT ?, avg(cpu_avg), max(cpu_max), avg(gpu_avg), max(gpu_max), avg(net_avg), max(net_max),
                           avg(disk_io_avg), max(disk_io_max), avg(mem_avg), max(mem_max), max(mem_pressure_max),
                           max(swap_bytes_max), min(disk_free_bytes_min), sum(net_bytes), sum(disk_bytes)
                    FROM sys_1m
                    WHERE ts >= ? AND ts < ?
                    HAVING count(*) > 0
                    ON CONFLICT (ts) DO NOTHING
                    """,
                    [.int(hour), .int(hour), .int(end)]
                )
                try writer.run(
                    """
                    INSERT INTO proc_1h (ts, proc_id, cpu_ms, reaped_ms, cpu_peak, mem_mb, read_kb, written_kb, gpu_ms, net_kb)
                    SELECT ?, proc_id, sum(cpu_ms), sum(reaped_ms), max(cpu_peak), max(mem_mb), sum(read_kb),
                           sum(written_kb), sum(gpu_ms), sum(net_kb)
                    FROM proc_1m
                    WHERE ts >= ? AND ts < ?
                    GROUP BY proc_id
                    ON CONFLICT (ts, proc_id) DO NOTHING
                    """,
                    [.int(hour), .int(hour), .int(end)]
                )
                try writer.run(
                    """
                    INSERT INTO wl_1h (ts, workload_id, cpu_ms, cpu_peak, mem_mb, read_kb, written_kb, gpu_ms, net_kb, procs)
                    SELECT ?, workload_id, sum(cpu_ms), max(cpu_peak), max(mem_mb), sum(read_kb), sum(written_kb),
                           sum(gpu_ms), sum(net_kb), max(procs)
                    FROM wl_1m
                    WHERE ts >= ? AND ts < ?
                    GROUP BY workload_id
                    ON CONFLICT (ts, workload_id) DO NOTHING
                    """,
                    [.int(hour), .int(hour), .int(end)]
                )
                hour = end
            }
            try writer.run(
                "INSERT INTO meta (key, value) VALUES ('hour_folded_until', ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
                [.text(String(currentHour))]
            )
        }
        try writer.transaction { try writer.run("DELETE FROM sys_5s WHERE ts < ?", [.int(now - Retention.sys5s)]) }
        try writer.transaction { try writer.run("DELETE FROM sys_1m WHERE ts < ?", [.int(now - Retention.sys1m)]) }
        try writer.transaction { try writer.run("DELETE FROM proc_1m WHERE ts < ?", [.int(now - Retention.proc1m)]) }
        try writer.transaction { try writer.run("DELETE FROM proc_1h WHERE ts < ?", [.int(now - Retention.proc1h)]) }
        try writer.transaction { try writer.run("DELETE FROM wl_1m WHERE ts < ?", [.int(now - Retention.wl1m)]) }
        try writer.transaction { try writer.run("DELETE FROM rule_1m WHERE ts < ?", [.int(now - Retention.wl1m)]) }
        // Foreign keys off for the prune: their checks would scan the unindexed columns once per
        // deleted row. The statements keep the references whole themselves.
        try writer.exec("PRAGMA foreign_keys = OFF")
        defer { try? writer.exec("PRAGMA foreign_keys = ON") }
        try writer.transaction {
            try writer.run(Database.pruneEndedProcs, [.int(now - Retention.executableHistory)])
            try writer.run(Database.clearPrunedParents)
        }
        try writer.transaction { try writer.run(Database.pruneGenerations) }
        try writer.transaction { try writer.run(Database.pruneTextValues) }
        textIDs.removeAll()
        try writer.exec("PRAGMA optimize")
    }

    // MARK: Reads

    public func sysSamples(from: Int64, to: Int64, limit: Int) -> (rows: [SysSample], truncated: Bool) {
        var rows: [SysSample] = []
        read { db in
            try db.run(
                """
                SELECT ts, cpu, gpu, net, disk_io, mem, mem_pressure, swap_bytes, disk_free_bytes, net_bytes, disk_bytes,
                       swap_allocated_bytes, external_disk_io, internal_disk_used, external_disk_used, storage_writable_space
                FROM sys_5s
                WHERE ts > ? AND ts <= ?
                ORDER BY ts
                LIMIT ?
                """,
                [.int(from), .int(to), .int(limit + 1)]
            ) { row in rows.append(Database.sample(row)) }
        }
        let truncated = rows.count > limit
        return (Array(rows.prefix(limit)), truncated)
    }

    /// Recent system rows for the graph cache at startup.
    public func recentSamples(since: Int64) -> [SysSample] {
        var rows: [SysSample] = []
        read { db in
            try db.run(
                """
                SELECT ts, cpu, gpu, net, disk_io, mem, mem_pressure, swap_bytes, disk_free_bytes, net_bytes, disk_bytes,
                       swap_allocated_bytes, external_disk_io, internal_disk_used, external_disk_used, storage_writable_space
                FROM sys_5s
                WHERE ts > ?
                ORDER BY ts
                """,
                [.int(since)]
            ) { row in rows.append(Database.sample(row)) }
        }
        return rows
    }

    public func storedProc(_ proc: ProcID) -> StoredProc? {
        var out: StoredProc?
        read { db in
            try db.run(
                """
                SELECT proc.id, text_value.value, proc.first_seen, proc.ended
                FROM proc
                JOIN text_value ON text_value.id = proc.name_id
                WHERE proc.pid = ? AND proc.start_us = ?
                """,
                [.int(proc.pid), .int(proc.startUs)]
            ) { row in
                out = StoredProc(dbID: row.int(0), proc: proc, name: row.text(1), firstSeen: row.int(2),
                                 ended: row.isNull(3) ? nil : row.int(3))
            }
        }
        return out
    }

    public func lives(limit: Int) -> (rows: [StoredProc], truncated: Bool) {
        var rows: [StoredProc] = []
        read { db in
            try db.run(
                """
                SELECT proc.id, proc.pid, proc.start_us, text_value.value, proc.first_seen, proc.ended
                FROM proc
                JOIN text_value ON text_value.id = proc.name_id
                ORDER BY proc.first_seen DESC, proc.id DESC
                LIMIT ?
                """,
                [.int(limit + 1)]
            ) { row in
                rows.append(StoredProc(
                    dbID: row.int(0),
                    proc: ProcID(pid: Int32(truncatingIfNeeded: row.int(1)), startUs: UInt64(row.int(2))),
                    name: row.text(3),
                    firstSeen: row.int(4),
                    ended: row.isNull(5) ? nil : row.int(5)
                ))
            }
        }
        return (Array(rows.prefix(limit)), rows.count > limit)
    }

    /// Slash-delimited SQL filter for one path or the tree under it, in SQLite's BINARY collation.
    private static func pathFilter(_ paths: [String], root: Bool) -> (sql: String, args: [SQLValue]) {
        var clauses: [String] = []
        var args: [SQLValue] = []
        for path in paths {
            if root {
                let prefix = path.hasSuffix("/") ? String(path.dropLast()) : path
                clauses.append("(exe.value = ? OR (exe.value >= ? AND exe.value < ?))")
                args += [.text(prefix), .text(prefix + "/"), .text(prefix + "0")]
            } else {
                clauses.append("exe.value = ?")
                args.append(.text(path))
            }
        }
        return ("(" + (clauses.isEmpty ? "0" : clauses.joined(separator: " OR ")) + ")", args)
    }

    /// First observations only. NULL ended is not proof the process still exists.
    func executableLives(paths: [String], root: Bool, since: Int64, until: Int64,
                         limit: Int) -> (rows: [[String: Any]], truncated: Bool)? {
        var result: (rows: [[String: Any]], truncated: Bool)?
        let (filter, args) = Self.pathFilter(paths, root: root)
        read { db in
            var rows: [[String: Any]] = []
            try db.run("""
                SELECT p.pid, p.start_us, p.first_seen, p.ended, exe.value, p.gen_id
                FROM text_value AS exe JOIN proc AS p ON p.exe_id = exe.id
                WHERE \(filter) AND p.first_seen >= ? AND p.first_seen <= ?
                ORDER BY p.first_seen DESC, p.id DESC LIMIT ?
                """, args + [.int(since), .int(until), .int(limit + 1)]) { row in
                let process = ProcID(pid: Int32(truncatingIfNeeded: row.int(0)), startUs: UInt64(row.int(1)))
                rows.append([
                    "id": process.key.text, "pid": process.pid, "executable": row.text(4),
                    "started_at": Double(process.startUs) / 1e6, "first_observed_at": row.int(2),
                    "first_missing_at_or_restart": row.isNull(3) ? NSNull() as Any : row.int(3),
                    "generation_id": row.isNull(5) ? NSNull() as Any : row.int(5),
                ])
            }
            result = (Array(rows.prefix(limit)), rows.count > limit)
        }
        return result
    }

    struct GenerationSummary {
        /// Exact counts over the window, whatever the item limit.
        var observations = 0
        var withGeneration = 0
        var distinctGenerations = 0
        var distinctPaths = 0
        var items: [(path: String, id: Int64?, generation: FileGeneration?, count: Int, firstObserved: Int64,
                     lastObserved: Int64)] = []
        var truncated = false
    }

    /// Process observations grouped by path and file generation, oldest generation of a path first.
    /// Rows without a generation (collected before generations, or the file could not be read) group
    /// under a nil id.
    func executableGenerations(paths: [String], root: Bool, since: Int64, until: Int64, limit: Int) -> GenerationSummary? {
        var summary: GenerationSummary?
        let (filter, args) = Self.pathFilter(paths, root: root)
        read { db in
            var out = GenerationSummary()
            let window: [SQLValue] = [.int(since), .int(until)]
            try db.run("""
                SELECT count(*), count(p.gen_id), count(DISTINCT p.gen_id), count(DISTINCT p.exe_id)
                FROM text_value AS exe JOIN proc AS p ON p.exe_id = exe.id
                WHERE \(filter) AND p.first_seen >= ? AND p.first_seen <= ?
                """, args + window) { row in
                out.observations = Int(row.int(0))
                out.withGeneration = Int(row.int(1))
                out.distinctGenerations = Int(row.int(2))
                out.distinctPaths = Int(row.int(3))
            }
            try db.run("""
                SELECT exe.value, g.id, g.dev, g.ino, g.size, g.mtime_ns, g.cdhash,
                       count(*), min(p.first_seen), max(p.first_seen)
                FROM text_value AS exe JOIN proc AS p ON p.exe_id = exe.id
                LEFT JOIN exe_gen AS g ON g.id = p.gen_id
                WHERE \(filter) AND p.first_seen >= ? AND p.first_seen <= ?
                GROUP BY exe.value, g.id
                ORDER BY exe.value, min(p.first_seen), g.id
                LIMIT ?
                """, args + window + [.int(limit + 1)]) { row in
                let generation: FileGeneration? = row.isNull(1) ? nil : FileGeneration(
                    dev: row.int(2), ino: row.int(3), size: row.int(4), mtimeNs: row.int(5),
                    cdhash: row.isNull(6) ? nil : row.text(6))
                out.items.append((row.text(0), row.isNull(1) ? nil : row.int(1), generation,
                                  Int(row.int(7)), row.int(8), row.int(9)))
            }
            out.truncated = out.items.count > limit
            out.items = Array(out.items.prefix(limit))
            summary = out
        }
        return summary
    }

    /// Observed lifetimes overlapping the window, for forecasting. `ended` is nil while the process
    /// was last seen alive or its end was lost to a restart.
    func executableIntervals(paths: [String], root: Bool, since: Int64, until: Int64,
                             limit: Int) -> (rows: [(id: ProcID, first: Int64, ended: Int64?)], truncated: Bool)? {
        var result: (rows: [(id: ProcID, first: Int64, ended: Int64?)], truncated: Bool)?
        let (filter, args) = Self.pathFilter(paths, root: root)
        read { db in
            var rows: [(id: ProcID, first: Int64, ended: Int64?)] = []
            try db.run("""
                SELECT p.pid, p.start_us, p.first_seen, p.ended
                FROM text_value AS exe JOIN proc AS p ON p.exe_id = exe.id
                WHERE \(filter) AND p.first_seen <= ? AND (p.ended IS NULL OR p.ended >= ?)
                ORDER BY p.first_seen DESC, p.id DESC LIMIT ?
                """, args + [.int(until), .int(since), .int(limit + 1)]) { row in
                rows.append((ProcID(pid: Int32(truncatingIfNeeded: row.int(0)), startUs: UInt64(row.int(1))),
                             row.int(2), row.isNull(3) ? nil : row.int(3)))
            }
            result = (Array(rows.prefix(limit)), rows.count > limit)
        }
        return result
    }

    /// `hourly` false reads minute rows, true reads hour rows.
    public func procSeries(dbID: Int64, from: Int64, to: Int64, hourly: Bool, limit: Int) -> [ProcSeriesRow] {
        var rows: [ProcSeriesRow] = []
        let table = hourly ? "proc_1h" : "proc_1m"
        var from = from
        var to = to
        read { db in
            // proc_1m has no (proc_id, ts) index (schema step eighteen): its key is (ts, proc_id),
            // so the range read is bounded by the process's own life, a few minutes for most.
            if !hourly {
                try db.run("SELECT first_seen, ended FROM proc WHERE id = ?", [.int(dbID)]) { row in
                    from = max(from, row.int(0) / 60 * 60)
                    if !row.isNull(1) { to = min(to, row.int(1) + 60) }
                }
            }
            guard from < to else { return }
            try db.run(
                """
                SELECT ts, cpu_ms, reaped_ms, mem_mb, written_kb, gpu_ms, net_kb
                FROM \(table)
                WHERE ts >= ? AND ts < ? AND proc_id = ?
                ORDER BY ts
                LIMIT ?
                """,
                [.int(from), .int(to), .int(dbID), .int(limit)]
            ) { row in
                rows.append(ProcSeriesRow(ts: row.int(0), cpuMs: row.int(1), reapedMs: row.int(2), memMB: row.int(3),
                                          writtenKB: row.int(4), gpuMs: row.int(5), netKB: row.int(6)))
            }
        }
        return rows
    }

    /// Per-instance typical hourly footprints by process name, for the runaway-memory
    /// baseline. Each value is one long-lived instance's 25th percentile; short-lived
    /// copies of the same name are left out so they cannot pull the baseline to zero.
    public func hourlyFootprintsByName(from: Int64, to: Int64) -> [String: [Int]] {
        var out: [String: [Int]] = [:]
        for row in runawayInstanceTypicals(from: from, to: to) {
            out[row.name, default: []].append(row.typicalMiB)
        }
        return out
    }

    /// Long-lived instance typicals, keyed by process id text, so a baseline can
    /// leave out the instance being judged.
    public func runawayInstanceTypicals(from: Int64, to: Int64) -> [RunawayInstanceTypical] {
        var byInstance: [Int64: (id: String, name: String, hours: [Int])] = [:]
        read { db in
            try db.run(
                """
                SELECT n.value, p.id, p.pid, p.start_us, s.mem_mb
                FROM proc_1h AS s
                JOIN proc AS p ON p.id = s.proc_id
                JOIN text_value AS n ON n.id = p.name_id
                WHERE s.ts >= ? AND s.ts < ?
                """,
                [.int(from), .int(to)]
            ) { row in
                let procID = row.int(1)
                if byInstance[procID] == nil {
                    let startUs = UInt64(row.int(3))
                    let key = ProcessKey.make(pid: Int32(truncatingIfNeeded: row.int(2)),
                                              startSeconds: startUs / 1_000_000,
                                              startMicroseconds: startUs % 1_000_000).text
                    byInstance[procID] = (key, row.text(0), [])
                }
                byInstance[procID]?.hours.append(Int(row.int(4)))
            }
        }
        var out: [RunawayInstanceTypical] = []
        for (_, instance) in byInstance where instance.hours.filter({ $0 > 0 }).count >= MemRunawayRule.baselineMinHours {
            if let typical = MemRunaway.typical(of: instance.hours) {
                out.append(RunawayInstanceTypical(id: instance.id, name: instance.name, typicalMiB: typical))
            }
        }
        return out
    }

    /// Hourly minimum footprints, keyed by process id text. Used to seed the
    /// long projection windows after a restart.
    public func hourlyMinFootprints(from: Int64, to: Int64) -> [String: [FootprintPoint]] {
        var buckets: [String: [Int64: Int]] = [:]
        read { db in
            try db.run(
                """
                SELECT p.pid, p.start_us, s.ts, s.mem_mb
                FROM proc_1m AS s
                JOIN proc AS p ON p.id = s.proc_id
                WHERE s.ts >= ? AND s.ts < ?
                """,
                [.int(from), .int(to)]
            ) { row in
                let startUs = UInt64(row.int(1))
                let key = ProcessKey.make(pid: Int32(truncatingIfNeeded: row.int(0)),
                                          startSeconds: startUs / 1_000_000,
                                          startMicroseconds: startUs % 1_000_000).text
                let hour = row.int(2) / 3600 * 3600
                let mb = Int(row.int(3))
                if let have = buckets[key]?[hour] {
                    buckets[key]?[hour] = min(have, mb)
                } else {
                    buckets[key, default: [:]][hour] = mb
                }
            }
        }
        var out: [String: [FootprintPoint]] = [:]
        for (id, hours) in buckets {
            out[id] = hours.keys.sorted().map { hour in
                FootprintPoint(ts: Double(hour), bytes: UInt64(max(0, hours[hour] ?? 0)) << 20)
            }
        }
        return out
    }

    /// Process ids named on a stored `mem_runaway` incident.
    public func runawayLeakedProcessIDs() -> Set<String> {
        var out = Set<String>()
        for incident in incidents(openOnly: false, workload: nil, limit: 10_000) where incident.rule == .memRunaway {
            for process in incident.processes where !process.id.isEmpty {
                out.insert(process.id)
            }
        }
        return out
    }

    /// Minute footprints of processes seen in `[from, to)`, keyed by process id text.
    /// Used to seed runaway history after a restart so an hour-long leak is still visible.
    public func recentProcFootprints(from: Int64, to: Int64) -> [String: [FootprintPoint]] {
        var out: [String: [FootprintPoint]] = [:]
        read { db in
            try db.run(
                """
                SELECT p.pid, p.start_us, s.ts, s.mem_mb
                FROM proc_1m AS s
                JOIN proc AS p ON p.id = s.proc_id
                WHERE s.ts >= ? AND s.ts < ?
                ORDER BY s.ts
                """,
                [.int(from), .int(to)]
            ) { row in
                let startUs = UInt64(row.int(1))
                let key = ProcessKey.make(pid: Int32(truncatingIfNeeded: row.int(0)),
                                          startSeconds: startUs / 1_000_000,
                                          startMicroseconds: startUs % 1_000_000).text
                let bytes = UInt64(max(0, row.int(3))) << 20
                out[key, default: []].append(FootprintPoint(ts: Double(row.int(2)), bytes: bytes))
            }
        }
        return out
    }

    /// Workload totals from minute rows (or hour rows for spans past their retention).
    public func workloadTotals(from: Int64, to: Int64) -> [(key: String, kind: String, rule: Int, title: String,
                                                           cpuMs: Int64, peak: Int64, memMB: Int64, readKB: Int64,
                                                           writtenKB: Int64, gpuMs: Int64, netKB: Int64, procs: Int64)] {
        let table = from < Int64(Date().timeIntervalSince1970) - Retention.wl1m ? "wl_1h" : "wl_1m"
        var out: [(key: String, kind: String, rule: Int, title: String, cpuMs: Int64, peak: Int64, memMB: Int64,
                   readKB: Int64, writtenKB: Int64, gpuMs: Int64, netKB: Int64, procs: Int64)] = []
        read { db in
            try db.run(
                """
                SELECT workload.key, workload.kind, workload.rule, workload.title,
                       sum(series.cpu_ms), max(series.cpu_peak), max(series.mem_mb), sum(series.read_kb),
                       sum(series.written_kb), sum(series.gpu_ms), sum(series.net_kb), max(series.procs)
                FROM \(table) AS series
                JOIN workload ON workload.id = series.workload_id
                WHERE series.ts >= ? AND series.ts < ?
                GROUP BY workload.id
                """,
                [.int(from), .int(to)]
            ) { row in
                out.append((row.text(0), row.text(1), Int(row.int(2)), row.text(3), row.int(4), row.int(5), row.int(6),
                            row.int(7), row.int(8), row.int(9), row.int(10), row.int(11)))
            }
        }
        return out
    }

    /// One process's use over a span of stored minute rows (🎯T65).
    public struct StoredProcessTotals: Equatable, Sendable {
        public var workload: String
        public var pid: Int64
        public var name: String
        public var cwd: String
        public var cpuMs: Int64
        public var reapedMs: Int64
        public var memMB: Int64
        public var writtenKB: Int64
    }

    /// Every process's totals from the minute rows in `[from, to)`, with its workload's key.
    public func processTotals(from: Int64, to: Int64) -> [StoredProcessTotals] {
        var out: [StoredProcessTotals] = []
        read { db in
            try db.run(
                """
                SELECT workload.key, proc.pid, name.value, cwd.value,
                       sum(series.cpu_ms), sum(series.reaped_ms), max(series.mem_mb), sum(series.written_kb)
                FROM proc_1m AS series
                JOIN proc ON proc.id = series.proc_id
                JOIN workload ON workload.id = proc.workload_id
                JOIN text_value AS name ON name.id = proc.name_id
                JOIN text_value AS cwd ON cwd.id = proc.cwd_id
                WHERE series.ts >= ? AND series.ts < ?
                GROUP BY series.proc_id
                """,
                [.int(from), .int(to)]
            ) { row in
                out.append(StoredProcessTotals(workload: row.text(0), pid: row.int(1), name: row.text(2), cwd: row.text(3),
                                               cpuMs: row.int(4), reapedMs: row.int(5), memMB: row.int(6),
                                               writtenKB: row.int(7)))
            }
        }
        return out
    }

    /// The free bytes of the first stored sample at or after `ts`, and its time.
    /// The first stored sample at or after `ts` with a free-space reading: free bytes, and the
    /// swap figures taken at the same tick (allocated is nil in rows from before schema 7).
    public func windowStart(atOrAfter ts: Int64) -> WindowStart? {
        var out: WindowStart?
        read { db in
            try db.run(
                """
                SELECT ts, disk_free_bytes, swap_bytes, swap_allocated_bytes FROM sys_5s
                WHERE ts >= ? AND disk_free_bytes > 0 AND \(SysRowFormat.measuredSQL) ORDER BY ts LIMIT 1
                """,
                [.int(ts)]
            ) { row in
                out = WindowStart(ts: row.int(0), freeBytes: UInt64(max(0, row.int(1))), swapUsedBytes: UInt64(max(0, row.int(2))),
                                  swapAllocatedBytes: row.isNull(3) ? nil : UInt64(max(0, row.int(3))))
            }
        }
        return out
    }

    public struct WindowStart: Equatable, Sendable {
        public var ts: Int64
        public var freeBytes: UInt64
        public var swapUsedBytes: UInt64
        public var swapAllocatedBytes: UInt64?
    }

    /// The first stored workload minute, or nil when there is none.
    public func firstWorkloadMinute() -> Int64? {
        var out: Int64?
        read { db in
            try db.run("SELECT min(ts) FROM wl_1m") { row in out = row.isNull(0) ? nil : row.int(0) }
        }
        return out
    }

    /// One workload's rows: minute rows, or hour rows when `hourly`.
    public func workloadSeries(key: String, from: Int64, to: Int64, hourly: Bool) -> [(ts: Int64, cpuMs: Int64, memMB: Int64, writtenKB: Int64, procs: Int64)] {
        let table = hourly ? "wl_1h" : "wl_1m"
        var out: [(ts: Int64, cpuMs: Int64, memMB: Int64, writtenKB: Int64, procs: Int64)] = []
        read { db in
            try db.run(
                """
                SELECT series.ts, series.cpu_ms, series.mem_mb, series.written_kb, series.procs
                FROM \(table) AS series
                JOIN workload ON workload.id = series.workload_id
                WHERE series.ts >= ? AND series.ts < ? AND workload.key = ?
                ORDER BY series.ts
                """,
                [.int(from), .int(to), .text(key)]
            ) { row in out.append((row.int(0), row.int(1), row.int(2), row.int(3), row.int(4))) }
        }
        return out
    }

    public func workloadExists(_ key: String) -> Bool {
        var found = false
        read { db in
            try db.run("SELECT 1 FROM workload WHERE key = ?", [.text(key)]) { _ in found = true }
        }
        return found
    }

    /// Coverage inputs for a span: measured totals by rule, and the system's CPU-seconds and memory.
    /// Totals by rule for a span. Rule 0 is the whole machine over the same ticks.
    public func coverage(from: Int64, to: Int64) -> (byRule: [Int: (cpuMs: Int64, writtenKB: Int64, memMBSeconds: Int64)], minutes: Int) {
        var byRule: [Int: (cpuMs: Int64, writtenKB: Int64, memMBSeconds: Int64)] = [:]
        var minutes = 0
        read { db in
            try db.run(
                """
                SELECT rule, sum(cpu_ms), sum(written_kb), sum(mem_mb_seconds), count(*)
                FROM rule_1m
                WHERE ts >= ? AND ts < ?
                GROUP BY rule
                """,
                [.int(from), .int(to)]
            ) { row in
                byRule[Int(row.int(0))] = (row.int(1), row.int(2), row.int(3))
                if row.int(0) == 0 { minutes = Int(row.int(4)) }
            }
        }
        return (byRule, minutes)
    }

    public func fileBytes() -> UInt64 {
        var total: UInt64 = 0
        for suffix in ["", "-wal", "-shm"] {
            if let attrs = try? FileManager.default.attributesOfItem(atPath: path + suffix),
               let size = attrs[.size] as? NSNumber {
                total += size.uint64Value
            }
        }
        return total
    }

    // MARK: Incidents

    private static let incidentColumns = "id, workload, rule, severity, state, opened, resolved, clear_since, evidence, last_hinted"

    /// Only the detector's bounded rolling window. The reporting tables omit small
    /// workloads, round counters and cannot distinguish an unread minute from a zero.
    func incidentFolds() throws -> [FoldPoint] {
        writeLock.lock()
        defer { writeLock.unlock() }
        var history: [FoldPoint] = []
        try writer.run("SELECT value FROM meta WHERE key GLOB 'incident_fold:*' ORDER BY key") { row in
            guard let data = NSData(base64Encoded: row.text(0), options: []) else { throw CocoaError(.fileReadCorruptFile) }
            let json = try data.decompressed(using: .lzfse)
            history.append(try JSONDecoder().decode(FoldPoint.self, from: json as Data))
        }
        return history
    }

    /// Nonnegative sampled times have the same order as their unsigned bit patterns.
    private func foldKey(_ seconds: Double) -> String {
        String(format: "incident_fold:%016llx", seconds.bitPattern)
    }

    /// Incidents and their events, in one transaction.
    public func saveIncidents(_ incidents: [Incident], events: [IncidentEvent], timing: Detector.Timing? = nil,
                              fold: FoldPoint? = nil) throws {
        guard !incidents.isEmpty || !events.isEmpty || timing != nil else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try writer.transaction {
            if let timing {
                let value = String(decoding: try JSONEncoder().encode(timing), as: UTF8.self)
                try writer.run("INSERT OR REPLACE INTO meta (key, value) VALUES ('incident_timing', ?)", [.text(value)])
                // Append one compressed bucket per fold. Never rewrite a whole window on a tick.
                if let fold, let oldest = timing.oldestFold {
                    let bytes = try (JSONEncoder().encode(fold) as NSData).compressed(using: .lzfse)
                    try writer.run("DELETE FROM meta WHERE key GLOB 'incident_fold:*' AND key < ?", [.text(foldKey(oldest))])
                    try writer.run("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                                   [.text(foldKey(fold.ts)), .text(bytes.base64EncodedString())])
                }
            }
            for i in incidents {
                func time(_ value: Double?) -> SQLValue { value.map { .integer(Int64($0.rounded(.down))) } ?? .null }
                try writer.run(
                    """
                    INSERT INTO incident (\(Database.incidentColumns))
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    ON CONFLICT (id) DO UPDATE SET
                      severity = excluded.severity, state = excluded.state, resolved = excluded.resolved,
                      clear_since = excluded.clear_since, evidence = excluded.evidence,
                      last_hinted = excluded.last_hinted
                    """,
                    [
                        .integer(i.id), i.workload.map { .text($0) } ?? .null, .text(i.rule.rawValue),
                        .text(i.severity.rawValue), .text(i.state.rawValue), time(i.opened), time(i.resolved),
                        time(i.clearSince), .text(IncidentJSON.text(IncidentJSON.evidence(i))),
                        i.lastHinted.map { .text(IncidentJSON.lastHintedText($0)) } ?? .null,
                    ]
                )
            }
            for event in events {
                try writer.run(
                    "INSERT INTO incident_event (incident_id, ts, kind, detail) VALUES (?, ?, ?, ?)",
                    [.integer(event.incidentID), .integer(Int64(event.ts.rounded(.down))), .text(event.kind.rawValue),
                     .text(IncidentJSON.text(event.detail.mapValues(\.json)))]
                )
            }
        }
    }

    /// The unresolved incidents, and the latest resolved one of each (workload, rule).
    public func loadIncidents() throws -> (open: [Incident], lastResolved: [Incident], nextID: Int64) {
        writeLock.lock()
        defer { writeLock.unlock() }
        var open: [Incident] = []
        var resolved: [Incident] = []
        try writer.run("SELECT \(Database.incidentColumns) FROM incident WHERE state <> 'resolved'") { row in
            if let incident = Database.incident(row) { open.append(incident) }
        }
        // Newest legal resolved row per pair. An illegal newer row is skipped,
        // so it does not hide the previous legal one.
        try writer.run(
            """
            SELECT \(Database.incidentColumns)
            FROM incident
            WHERE state = 'resolved'
            ORDER BY id
            """
        ) { row in
            guard let incident = Database.incident(row) else { return }
            if let index = resolved.firstIndex(where: { $0.pair == incident.pair }) {
                resolved[index] = incident
            } else {
                resolved.append(incident)
            }
        }
        let next = (try writer.scalarInt("SELECT max(id) FROM incident") ?? 0) + 1
        return (open, resolved, next)
    }

    /// Stored incidents, newest first.
    public func incidents(openOnly: Bool, workload: String?, limit: Int) -> [Incident] {
        var out: [Incident] = []
        read { db in
            var sql = "SELECT \(Database.incidentColumns) FROM incident WHERE 1 = 1"
            var args: [SQLValue] = []
            if openOnly { sql += " AND state <> 'resolved'" }
            if let workload {
                sql += " AND workload = ?"
                args.append(.text(workload))
            }
            sql += " ORDER BY id DESC LIMIT ?"
            args.append(.int(limit))
            try db.run(sql, args) { row in
                if let incident = Database.incident(row) { out.append(incident) }
            }
        }
        return out
    }

    /// Ids of stored incident rows that cannot load: an unknown rule, severity or state, or a phase
    /// combination outside the three legal ones. The rows stay in the table and are skipped by every
    /// reader, so the daemon logs these at start rather than letting them vanish without a trace.
    public func unloadableIncidentIDs() -> [Int64] {
        var out: [Int64] = []
        read { db in
            try db.run("SELECT \(Database.incidentColumns) FROM incident ORDER BY id") { row in
                if Database.incident(row) == nil { out.append(row.int(0)) }
            }
        }
        return out
    }

    public func storedIncident(_ id: Int64) -> Incident? {
        var out: Incident?
        read { db in
            try db.run("SELECT \(Database.incidentColumns) FROM incident WHERE id = ?", [.integer(id)]) { row in
                out = Database.incident(row)
            }
        }
        return out
    }

    public func incidentEvents(_ id: Int64) -> [IncidentEvent] {
        var out: [IncidentEvent] = []
        read { db in
            try db.run("SELECT ts, kind, detail FROM incident_event WHERE incident_id = ? ORDER BY id", [.integer(id)]) { row in
                guard let kind = EventKind(rawValue: row.text(1)) else { return }
                out.append(IncidentEvent(incidentID: id, ts: Double(row.int(0)), kind: kind,
                                         detail: IncidentJSON.detail(row.text(2))))
            }
        }
        return out
    }

    private static func incident(_ row: Row) -> Incident? {
        guard let rule = RuleName(rawValue: row.text(2)),
              let severity = Severity(rawValue: row.text(3)),
              let state = IncidentState(rawValue: row.text(4))
        else { return nil }
        func time(_ column: Int32) -> Double? { row.isNull(column) ? nil : Double(row.int(column)) }
        let resolved = time(6)
        let clearSince = time(7)
        // Illegal rows stay in the table. Returning nil keeps this one out of
        // the open set and out of the reopen candidate without dropping the
        // other rows or aborting the load.
        guard Incident.legalPhase(state: state, resolved: resolved, clearSince: clearSince) else { return nil }
        let stored = IncidentJSON.parseEvidence(row.text(8))
        guard var incident = Incident(id: row.int(0), workload: row.isNull(1) ? nil : row.text(1), rule: rule,
                                      severity: severity, state: state, opened: Double(row.int(5)), resolved: resolved,
                                      clearSince: clearSince, evidence: stored.evidence) else { return nil }
        incident.processes = stored.processes
        if !row.isNull(9), let hinted = IncidentJSON.lastHinted(from: row.text(9)) {
            incident.lastHinted = hinted
        }
        return incident
    }

    // MARK: Profiles (section 24)

    public func meta(_ key: String) -> String? {
        writeLock.lock()
        defer { writeLock.unlock() }
        var value: String?
        try? writer.run("SELECT value FROM meta WHERE key = ?", [.text(key)]) { row in value = row.text(0) }
        return value
    }

    public func setMeta(_ key: String, _ value: String) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try writer.run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
                       [.text(key), .text(value)])
    }

    // MARK: Sampler gaps (18 Dec 2026 feedback, item 2.3)

    private static let gapKey = "sample_gap:"
    static let gapsKept = 200

    /// A late sample: the sampler's awake clock moved `seconds` between two ticks. Kept in `meta`,
    /// not a table, so a database a rollback opens needs no schema step. The newest
    /// `gapsKept` stay.
    public func recordSampleGap(ts: Int64, seconds: Double) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        try writer.run("INSERT OR REPLACE INTO meta (key, value) VALUES (?, ?)",
                       [.text(String(format: "%@%012lld", Database.gapKey, ts)), .text(String(format: "%.1f", seconds))])
        try writer.run("""
            DELETE FROM meta WHERE key GLOB 'sample_gap:*' AND key NOT IN
              (SELECT key FROM meta WHERE key GLOB 'sample_gap:*' ORDER BY key DESC LIMIT ?)
            """, [.integer(Int64(Database.gapsKept))])
    }

    /// The newest late samples, newest first: when each was noticed and how long it was late.
    public func sampleGaps(limit: Int) -> [(ts: Int64, seconds: Double)] {
        writeLock.lock()
        defer { writeLock.unlock() }
        var out: [(Int64, Double)] = []
        try? writer.run("SELECT key, value FROM meta WHERE key GLOB 'sample_gap:*' ORDER BY key DESC LIMIT ?",
                        [.integer(Int64(limit))]) { row in
            if let ts = Int64(row.text(0).dropFirst(Database.gapKey.count)), let seconds = Double(row.text(1)) {
                out.append((ts, seconds))
            }
        }
        return out
    }

    // MARK: Executable history coverage (🎯T50)

    private static let historyRootKey = "exe_history_root:"

    /// Records when each configured history root began being collected. A root dropped from the
    /// configuration forgets its start, so adding it back again starts a new coverage period.
    public func syncHistoryRoots(_ roots: [String], now: Int64) throws {
        writeLock.lock()
        defer { writeLock.unlock() }
        var known: [String: Int64] = [:]
        try writer.run("SELECT key, value FROM meta WHERE key LIKE 'exe_history_root:%'") { row in
            known[String(row.text(0).dropFirst(Self.historyRootKey.count))] = Int64(row.text(1))
        }
        try writer.transaction {
            for (root, _) in known where !roots.contains(root) {
                try writer.run("DELETE FROM meta WHERE key = ?", [.text(Self.historyRootKey + root)])
            }
            for root in roots where known[root] == nil {
                // Collection may predate this record (schema 15 added it): a process under the root
                // that has no minute row was stored only because the root was configured, so the
                // earliest such process is when collection began.
                let prefix = root.hasSuffix("/") ? root : root + "/"
                let earliest = try writer.scalarInt("""
                    SELECT min(proc.first_seen) FROM proc JOIN text_value ON text_value.id = proc.exe_id
                    WHERE substr(text_value.value, 1, length(?1)) = ?1
                      AND proc.id NOT IN (SELECT proc_id FROM proc_1m)
                      AND NOT EXISTS (SELECT 1 FROM proc_1h WHERE proc_1h.proc_id = proc.id)
                    """, [.text(prefix)])
                let start = earliest.map { min($0, now) } ?? now
                try writer.run("INSERT INTO meta (key, value) VALUES (?, ?) ON CONFLICT (key) DO NOTHING",
                               [.text(Self.historyRootKey + root), .text(String(start))])
            }
        }
    }

    /// Root path to the time collection of it began, as of the last `syncHistoryRoots`.
    func historyRootStarts() -> [String: Int64] {
        writeLock.lock()
        defer { writeLock.unlock() }
        var known: [String: Int64] = [:]
        try? writer.run("SELECT key, value FROM meta WHERE key LIKE 'exe_history_root:%'") { row in
            known[String(row.text(0).dropFirst(Self.historyRootKey.count))] = Int64(row.text(1))
        }
        return known
    }

    public func insertRuns(_ runs: [ProjectRun]) throws {
        guard !runs.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try writer.transaction {
            for run in runs {
                try writer.run(
                    """
                    INSERT INTO project_run (project, source, started, ended, written_kb, peak_written_hour_kb,
                                             peak_cores, peak_mem_mb, size_before_kb, size_after_kb)
                    VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                    """,
                    [.text(run.project), .text(run.source.rawValue), .integer(Int64(run.started.rounded(.down))),
                     .integer(Int64(run.ended.rounded(.down))), .int(run.writtenBytes >> 10),
                     .int(run.peakWrittenHourBytes >> 10), .double(run.peakCores), .int(run.peakMemBytes >> 20),
                     .optionalInt(run.sizeBefore.map { $0 >> 10 }), .optionalInt(run.sizeAfter.map { $0 >> 10 })]
                )
            }
        }
    }

    /// The latest `perProject` runs of each project, oldest first; `source` limits them to seed or live runs.
    public func loadRuns(perProject: Int, source: ProjectRun.Source? = nil) -> [ProjectRun] {
        var out: [ProjectRun] = []
        read { db in
            try db.run(
                """
                SELECT project, source, started, ended, written_kb, peak_written_hour_kb, peak_cores, peak_mem_mb,
                       size_before_kb, size_after_kb
                FROM (SELECT *, row_number() OVER (PARTITION BY project ORDER BY ended DESC, id DESC) AS n
                      FROM project_run WHERE ? IS NULL OR source = ?)
                WHERE n <= ?
                ORDER BY ended, id
                """,
                [source.map { .text($0.rawValue) } ?? .null, source.map { .text($0.rawValue) } ?? .null, .int(perProject)]
            ) { row in
                func kb(_ column: Int32) -> UInt64 { UInt64(max(0, row.int(column))) << 10 }
                out.append(ProjectRun(
                    project: row.text(0), source: ProjectRun.Source(rawValue: row.text(1)) ?? .live,
                    started: Double(row.int(2)), ended: Double(row.int(3)), writtenBytes: kb(4),
                    peakWrittenHourBytes: kb(5), peakCores: row.double(6), peakMemBytes: UInt64(max(0, row.int(7))) << 20,
                    sizeBefore: row.isNull(8) ? nil : kb(8), sizeAfter: row.isNull(9) ? nil : kb(9)
                ))
            }
        }
        return out
    }

    /// Every stored workload minute before `until`, for seeding.
    public func seedMinutes(until: Int64) -> [ProfileSeed.Minute] {
        var out: [ProfileSeed.Minute] = []
        read { db in
            try db.run(
                """
                SELECT series.ts, workload.key, series.cpu_ms, series.mem_mb, series.written_kb, series.procs
                FROM wl_1m AS series
                JOIN workload ON workload.id = series.workload_id
                WHERE series.ts < ?
                ORDER BY series.ts, workload.key
                """,
                [.int(until)]
            ) { row in
                out.append(ProfileSeed.Minute(
                    ts: Double(row.int(0)), workload: row.text(1),
                    fold: WorkloadFold(cpuNs: UInt64(max(0, row.int(2))) * 1_000_000, memBytes: UInt64(max(0, row.int(3))) << 20,
                                       writtenBytes: UInt64(max(0, row.int(4))) << 10, procs: Int(row.int(5)))
                ))
            }
        }
        return out
    }

    /// The working directories of each workload's stored processes, with how many sat in each.
    public func workloadCwds() -> [String: [String: Int]] {
        var out: [String: [String: Int]] = [:]
        read { db in
            try db.run(
                """
                SELECT workload.key, text_value.value, count(*)
                FROM proc
                JOIN workload ON workload.id = proc.workload_id
                JOIN text_value ON text_value.id = proc.cwd_id
                GROUP BY workload.key, text_value.value
                """
            ) { row in out[row.text(0), default: [:]][row.text(1)] = Int(row.int(2)) }
        }
        return out
    }

    func read(_ body: (SQLiteDB) throws -> Void) {
        readLock.lock()
        defer { readLock.unlock() }
        do {
            try body(reader)
        } catch {
            fputs("loadmon: read: \(error)\n", stderr)
        }
    }

    private static func sample(_ row: Row) -> SysSample {
        let format = SysRowFormat(stored: row.int(15))
        var sample = SysSample(
            ts: row.int(0), cpu: row.double(1), gpu: row.double(2), net: row.double(3), diskIO: row.double(4),
            mem: row.double(5), memPressure: Int(row.int(6)), swapBytes: UInt64(max(0, row.int(7))),
            swapAllocatedBytes: row.isNull(11) ? nil : UInt64(max(0, row.int(11))),
            diskFreeBytes: UInt64(max(0, row.int(8))), diskUsed: 0, netBytes: UInt64(max(0, row.int(9))),
            diskBytes: UInt64(max(0, row.int(10))),
            externalDiskIO: row.isNull(12) ? nil : row.double(12),
            internalDiskUsed: row.int(15) != SysRowFormat.legacy && !row.isNull(13) ? row.double(13) : nil,
            externalDiskUsed: row.int(15) != SysRowFormat.legacy && !row.isNull(14) ? row.double(14) : nil,
            diskMeasured: format.measured
        )
        sample.zeroIsReading = format.zeroIsReading
        return sample
    }
}
