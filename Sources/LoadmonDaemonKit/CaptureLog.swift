// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonCRC

/// One file per independent SQLite projection. The writer lease excludes other daemon processes.
final class CaptureLog {
    enum Failure: Error {
        case invalidFrame
        case unsupportedVersion
        case sequenceGap
        case oversizedFrame
    }

    struct Record {
        let sequence: UInt64
        let payload: Data
    }

    private static let version: UInt32 = 1
    private static let headerSize = 16
    private static let trailerSize = 4
    private static let maxPayload = 16 * 1024 * 1024
    private static let reclaimBytes = 4 * 1024 * 1024
    private let file: FileHandle
    private let lock = NSLock()
    private var end: UInt64 = 0
    private var sequence: UInt64
    private var repairTail = false
    private var pending: [Record] = []

    init(path: String, committed: UInt64) throws {
        let fd = open(path, O_RDWR | O_CREAT | O_APPEND | O_CLOEXEC | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        sequence = committed
        var previous: UInt64?
        while let header = try file.read(upToCount: Self.headerSize), header.count == Self.headerSize {
            let version: UInt32 = header.word(at: 0)
            let length = Int(header.word(at: 4) as UInt32)
            let next: UInt64 = header.word(at: 8)
            guard length <= Self.maxPayload,
                  let rest = try file.read(upToCount: length + Self.trailerSize),
                  rest.count == length + Self.trailerSize else { break }
            var frame = header
            frame.append(rest.prefix(length))
            let crc: UInt32 = rest.word(at: length)
            guard frame.withUnsafeBytes({ loadmon_crc32c($0.baseAddress, $0.count) }) == crc else { break }
            guard version == Self.version else { throw Failure.unsupportedVersion }
            if let previous, next != previous + 1 { throw Failure.sequenceGap }
            if next > committed {
                guard next == sequence + 1 else { throw Failure.sequenceGap }
                pending.append(Record(sequence: next, payload: Data(rest.prefix(length))))
                sequence = next
            }
            previous = next
            end += UInt64(frame.count + Self.trailerSize)
        }
        if let previous, previous < committed {
            // A damaged tail can end before the acknowledged cursor. None of this
            // prefix is needed, and keeping it would leave a gap before the next append.
            end = 0
        }
        if try file.seekToEnd() != end {
            fputs("loadmon: discarded incomplete capture tail in \(path) at byte \(end)\n", stderr)
            try file.truncate(atOffset: end)
        }
    }

    func records() -> [Record] {
        lock.lock()
        defer { lock.unlock() }
        return pending
    }

    func didIndex(through committed: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        pending.removeFirst(pending.prefix { $0.sequence <= committed }.count)
    }

    func append(_ payload: Data) throws -> UInt64 {
        guard payload.count <= Self.maxPayload else { throw Failure.oversizedFrame }
        lock.lock()
        defer { lock.unlock() }
        if repairTail {
            try file.truncate(atOffset: end)
            repairTail = false
        }
        let next = sequence + 1
        var frame = Data(capacity: Self.headerSize + payload.count + Self.trailerSize)
        frame.put(Self.version)
        frame.put(UInt32(payload.count))
        frame.put(next)
        frame.append(payload)
        let crc = frame.withUnsafeBytes { loadmon_crc32c($0.baseAddress, $0.count) }
        frame.put(crc)
        do {
            try file.write(contentsOf: frame)
        } catch {
            // A short write must never hide a later successful append behind its bad tail.
            repairTail = true
            throw error
        }
        end += UInt64(frame.count)
        sequence = next
        pending.append(Record(sequence: next, payload: payload))
        return next
    }

    /// Called only after the consuming transaction and its checkpoint reached the database file.
    func reclaim(through committed: UInt64) throws {
        lock.lock()
        defer { lock.unlock() }
        guard sequence == committed, end >= Self.reclaimBytes else { return }
        try file.truncate(atOffset: 0)
        end = 0
    }

    func canReclaim(through committed: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return sequence == committed && end >= Self.reclaimBytes
    }
}

private extension Data {
    mutating func put<T: FixedWidthInteger>(_ value: T) {
        Swift.withUnsafeBytes(of: value.littleEndian) { append(contentsOf: $0) }
    }

    func word<T: FixedWidthInteger>(at offset: Int) -> T {
        withUnsafeBytes { T(littleEndian: $0.loadUnaligned(fromByteOffset: offset, as: T.self)) }
    }
}

extension SysSample {
    func capturePayload() -> Data {
        let optional = [swapAllocatedBytes, externalDiskIO?.bitPattern, internalDiskUsed?.bitPattern,
                        externalDiskUsed?.bitPattern]
        var payload = Data(capacity: 17 * MemoryLayout<UInt64>.size)
        var mask: UInt64 = 0
        for (index, value) in optional.enumerated() where value != nil { mask |= 1 << index }
        if !diskMeasured { mask |= SysSample.diskUnmeasuredBit }
        mask |= UInt64(since.rawValue) << SysSample.sinceShift
        for value in [UInt64(bitPattern: ts), cpu.bitPattern, gpu.bitPattern, net.bitPattern, diskIO.bitPattern,
                      mem.bitPattern, UInt64(bitPattern: Int64(memPressure)), swapBytes, diskFreeBytes,
                      diskUsed.bitPattern, netBytes, diskBytes, mask] {
            payload.put(value)
        }
        for value in optional { payload.put(value ?? 0) }
        return payload
    }

    init(capture payload: Data) throws {
        let size = MemoryLayout<UInt64>.size
        guard payload.count == 17 * size else { throw CaptureLog.Failure.invalidFrame }
        func word(_ index: Int) -> UInt64 { payload.word(at: index * size) }
        let mask = word(12)
        func optional(_ index: Int) -> UInt64? {
            mask & (1 << index) != 0 ? word(13 + index) : nil
        }
        self.init(ts: Int64(bitPattern: word(0)), cpu: Double(bitPattern: word(1)), gpu: Double(bitPattern: word(2)),
                  net: Double(bitPattern: word(3)), diskIO: Double(bitPattern: word(4)), mem: Double(bitPattern: word(5)),
                  memPressure: Int(Int64(bitPattern: word(6))), swapBytes: word(7), swapAllocatedBytes: optional(0),
                  diskFreeBytes: word(8), diskUsed: Double(bitPattern: word(9)), netBytes: word(10), diskBytes: word(11),
                  externalDiskIO: optional(1).map(Double.init(bitPattern:)),
                  internalDiskUsed: optional(2).map(Double.init(bitPattern:)),
                  externalDiskUsed: optional(3).map(Double.init(bitPattern:)),
                  diskMeasured: mask & SysSample.diskUnmeasuredBit == 0)
        since = Watching(rawValue: Int((mask >> SysSample.sinceShift) & 3)) ?? .plain
        // A captured sample is one this build or 0.14 took, and both capture a failed probe
        // as such or not at all: a zero here was read.
        zeroIsReading = diskMeasured && diskFreeBytes == 0
    }

    /// Set in the frame's mask when the volume probe did not answer. The bits below it mark the
    /// optional words. Frames from before 🎯T76 never set it: every stored sample was a reading.
    static let diskUnmeasuredBit: UInt64 = 1 << 4
    /// Two bits above it hold `since`.
    static let sinceShift: UInt64 = 5
}

private struct FoldCaptureReader {
    let data: Data
    var offset = 0

    mutating func word<T: FixedWidthInteger>() throws -> T {
        let size = MemoryLayout<T>.size
        guard data.count - offset >= size else { throw CaptureLog.Failure.invalidFrame }
        defer { offset += size }
        return data.word(at: offset)
    }

    mutating func string() throws -> String {
        let length = Int(try word() as UInt32)
        guard length <= data.count - offset,
              let value = String(bytes: data[offset..<(offset + length)], encoding: .utf8) else {
            throw CaptureLog.Failure.invalidFrame
        }
        offset += length
        return value
    }

    mutating func rows<T>(_ read: (inout Self) throws -> T) throws -> [T] {
        let count = Int(try word() as UInt32)
        guard count <= (data.count - offset) / MemoryLayout<Int64>.size else {
            throw CaptureLog.Failure.invalidFrame
        }
        var rows: [T] = []
        rows.reserveCapacity(count)
        for _ in 0..<count { rows.append(try read(&self)) }
        return rows
    }
}

private extension Data {
    mutating func put(_ value: String) {
        put(UInt32(value.utf8.count))
        append(contentsOf: value.utf8)
    }

    mutating func putRows<T>(_ rows: [T], _ encode: (inout Data, T) -> Void) {
        put(UInt32(rows.count))
        for row in rows { encode(&self, row) }
    }
}

extension FoldBatch {
    func capturePayload() -> Data {
        var data = Data()
        data.put(minute)
        data.putRows(workloads) { data, row in
            data.put(row.id)
            data.put(row.key)
            data.put(row.kind)
            data.put(Int64(row.rule))
            data.put(row.title)
            data.put(row.firstSeen)
        }
        data.putRows(procs) { data, row in
            data.put(row.id)
            data.put(row.proc.pid)
            data.put(row.proc.startUs)
            data.put(row.parentID ?? 0)
            data.put(row.workloadID)
            data.put(row.uid)
            data.put(row.name)
            data.put(row.exe)
            data.put(row.cwd)
            data.put(row.firstSeen)
        }
        data.putRows(minutes) { data, row in
            data.put(row.procID)
            data.put(row.cpuMs)
            data.put(row.reapedMs)
            data.put(row.cpuPeak)
            data.put(row.memMB)
            data.put(row.readKB)
            data.put(row.writtenKB)
            data.put(row.gpuMs)
            data.put(row.netKB)
        }
        data.putRows(workloadMinutes) { data, row in
            data.put(row.workloadID)
            data.put(row.cpuMs)
            data.put(row.cpuPeak)
            data.put(row.memMB)
            data.put(row.readKB)
            data.put(row.writtenKB)
            data.put(row.gpuMs)
            data.put(row.netKB)
            data.put(row.procs)
        }
        data.putRows(ruleMinutes) { data, row in
            data.put(Int64(row.rule))
            data.put(row.cpuMs)
            data.put(row.writtenKB)
            data.put(row.memMBSeconds)
        }
        data.putRows(ended) { data, row in
            data.put(row.id)
            data.put(row.at)
        }
        data.putRows(workloadsSeen) { data, row in
            data.put(row.id)
            data.put(row.at)
        }
        data.putRows(workloadsEnded) { data, row in
            data.put(row.id)
            data.put(row.at)
        }
        // File generations (🎯T50) trail the version 1 rows, so frames written before them still decode.
        data.putRows(procs.filter { $0.generation != nil }) { data, row in
            guard let generation = row.generation else { return }
            data.put(row.id)
            data.put(generation.dev)
            data.put(generation.ino)
            data.put(generation.size)
            data.put(generation.mtimeNs)
            data.put(generation.cdhash ?? "")
        }
        return data
    }

    init(capture payload: Data) throws {
        var reader = FoldCaptureReader(data: payload)
        self.init(minute: try reader.word())
        workloads = try reader.rows { row in
            WorkloadRow(
                id: try row.word(),
                key: try row.string(),
                kind: try row.string(),
                rule: Int(try row.word() as Int64),
                title: try row.string(),
                firstSeen: try row.word()
            )
        }
        procs = try reader.rows { row in
            let id: Int64 = try row.word()
            let proc = ProcID(pid: try row.word(), startUs: try row.word())
            let parentID: Int64 = try row.word()
            return ProcRow(
                id: id,
                proc: proc,
                parentID: parentID == 0 ? nil : parentID,
                workloadID: try row.word(),
                uid: try row.word(),
                name: try row.string(),
                exe: try row.string(),
                cwd: try row.string(),
                firstSeen: try row.word()
            )
        }
        minutes = try reader.rows { row in
            ProcMinuteRow(
                procID: try row.word(),
                cpuMs: try row.word(),
                reapedMs: try row.word(),
                cpuPeak: try row.word(),
                memMB: try row.word(),
                readKB: try row.word(),
                writtenKB: try row.word(),
                gpuMs: try row.word(),
                netKB: try row.word()
            )
        }
        workloadMinutes = try reader.rows { row in
            WorkloadMinuteRow(
                workloadID: try row.word(),
                cpuMs: try row.word(),
                cpuPeak: try row.word(),
                memMB: try row.word(),
                readKB: try row.word(),
                writtenKB: try row.word(),
                gpuMs: try row.word(),
                netKB: try row.word(),
                procs: try row.word()
            )
        }
        ruleMinutes = try reader.rows { row in
            RuleMinuteRow(
                rule: Int(try row.word() as Int64),
                cpuMs: try row.word(),
                writtenKB: try row.word(),
                memMBSeconds: try row.word()
            )
        }
        ended = try reader.rows { row in
            (
                id: try row.word(),
                at: try row.word()
            )
        }
        workloadsSeen = try reader.rows { row in
            (
                id: try row.word(),
                at: try row.word()
            )
        }
        workloadsEnded = try reader.rows { row in
            (
                id: try row.word(),
                at: try row.word()
            )
        }
        if reader.offset < payload.count {
            let generations: [(id: Int64, generation: FileGeneration)] = try reader.rows { row in
                let id: Int64 = try row.word()
                let dev: Int64 = try row.word()
                let ino: Int64 = try row.word()
                let size: Int64 = try row.word()
                let mtime: Int64 = try row.word()
                let hash = try row.string()
                return (id, FileGeneration(dev: dev, ino: ino, size: size, mtimeNs: mtime,
                                           cdhash: hash.isEmpty ? nil : hash))
            }
            for entry in generations {
                if let index = procs.firstIndex(where: { $0.id == entry.id }) { procs[index].generation = entry.generation }
            }
        }
        guard reader.offset == payload.count else { throw CaptureLog.Failure.invalidFrame }
    }
}
