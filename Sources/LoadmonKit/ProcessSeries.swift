// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Identity of one kernel process. The bytes are the pid and the kernel start
/// time, displayed like a UUID. A collector restart derives the same id, and a
/// reused pid does not, because the start time changed.
public struct ProcessKey: Hashable, Sendable {
    public var bytes: Data

    public init(bytes: Data) {
        self.bytes = bytes
    }

    public static func make(pid: Int32, startSeconds: UInt64, startMicroseconds: UInt64) -> ProcessKey {
        var raw = Data(count: 16)
        write32(UInt32(bitPattern: pid), into: &raw, at: 0)
        write64(startSeconds, into: &raw, at: 4)
        write32(UInt32(startMicroseconds & 0xffff_ffff), into: &raw, at: 12)
        return ProcessKey(bytes: raw)
    }

    public var text: String {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        guard hex.count == 32 else { return hex }
        let cuts = [8, 12, 16, 20]
        var out = ""
        var cursor = hex.startIndex
        for (index, cut) in cuts.enumerated() {
            let next = hex.index(hex.startIndex, offsetBy: cut)
            if index > 0 { out.append("-") }
            out.append(contentsOf: hex[cursor..<next])
            cursor = next
        }
        out.append("-")
        out.append(contentsOf: hex[cursor...])
        return out
    }

    /// Accepts the UUID-shaped text or the 32 hex digits without hyphens.
    public static func parse(_ text: String) -> ProcessKey? {
        let hex = text.replacingOccurrences(of: "-", with: "")
        guard hex.count == 32, hex.utf8.allSatisfy({ ($0 >= 48 && $0 <= 57) || ($0 >= 97 && $0 <= 102) || ($0 >= 65 && $0 <= 70) }) else {
            return nil
        }
        var raw = Data()
        raw.reserveCapacity(16)
        var index = hex.startIndex
        while index < hex.endIndex {
            let next = hex.index(index, offsetBy: 2)
            guard let byte = UInt8(hex[index..<next], radix: 16) else { return nil }
            raw.append(byte)
            index = next
        }
        return ProcessKey(bytes: raw)
    }

    private static func write64(_ value: UInt64, into data: inout Data, at offset: Int) {
        for index in 0..<8 {
            let shift = (7 - index) * 8
            data[offset + index] = UInt8((value >> shift) & 0xff)
        }
    }

    private static func write32(_ value: UInt32, into data: inout Data, at offset: Int) {
        for index in 0..<4 {
            let shift = (3 - index) * 8
            data[offset + index] = UInt8((value >> shift) & 0xff)
        }
    }
}

public struct ProcessObservation: Equatable, Sendable {
    public var key: Data
    public var pid: Int32
    public var started: Double
    public var name: String
    public var cpu: Double
    public var gpu: Double
    public var net: Double

    public init(key: Data, pid: Int32, started: Double, name: String, cpu: Double, gpu: Double, net: Double) {
        self.key = key
        self.pid = pid
        self.started = started
        self.name = name
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
    }
}

public struct ProcessChunkWrite: Equatable, Sendable {
    public var bucket: Int
    public var payload: Data

    public init(bucket: Int, payload: Data) {
        self.bucket = bucket
        self.payload = payload
    }
}

public struct ProcessFlush: Equatable, Sendable {
    public var key: Data
    public var pid: Int32
    public var started: Double
    public var name: String
    public var ended: Double?
    public var chunks: [ProcessChunkWrite]

    public init(key: Data, pid: Int32, started: Double, name: String, ended: Double?, chunks: [ProcessChunkWrite]) {
        self.key = key
        self.pid = pid
        self.started = started
        self.name = name
        self.ended = ended
        self.chunks = chunks
    }
}

/// One hour of fixed `TimeScale.interval` slots, run-length encoded.
/// The hour is a container. Every slot is still one five-second reading, and a
/// quiet stretch inside an active span is stored as zeros rather than dropped.
/// A process that never leaves zero stores no samples at all. The log graph
/// reads these slots and averages them into columns. A stored rollup, if one is
/// added so that draw is cheaper, is a cache of this grid and can be deleted.
public enum ProcessSeries {
    public static let bucketSeconds: Double = 3600
    public static var slots: Int { Int(bucketSeconds / TimeScale.interval) }

    public static func bucket(of ts: Double) -> Int {
        Int(ts / bucketSeconds)
    }

    public static func quantize(_ value: Double) -> UInt16 {
        let centi = min(100, max(0, value)) * 100
        return UInt16(centi.rounded())
    }

    public static func dequantize(_ raw: UInt16) -> Double {
        Double(raw) / 100
    }

    public static func samples(in payload: Data, bucket: Int) -> [SamplePoint] {
        guard let span = Span(payload) else { return [] }
        let origin = Double(bucket) * bucketSeconds
        var out: [SamplePoint] = []
        out.reserveCapacity(span.hi - span.lo + 1)
        for slot in span.lo...span.hi {
            out.append(
                SamplePoint(
                    ts: origin + Double(slot + 1) * TimeScale.interval,
                    cpu: dequantize(span.cpu[slot]),
                    gpu: dequantize(span.gpu[slot]),
                    net: dequantize(span.net[slot]),
                    disk: 0
                )
            )
        }
        return out
    }

    struct Span {
        var lo: Int
        var hi: Int
        var cpu: [UInt16]
        var gpu: [UInt16]
        var net: [UInt16]

        init?(_ data: Data) {
            guard data.count >= 5, data[0] == 1 else { return nil }
            let lo = Int(readU16(data, 1))
            let hi = Int(readU16(data, 3))
            guard lo >= 0, hi >= lo, hi < ProcessSeries.slots else { return nil }
            var cpu = [UInt16](repeating: 0, count: ProcessSeries.slots)
            var gpu = [UInt16](repeating: 0, count: ProcessSeries.slots)
            var net = [UInt16](repeating: 0, count: ProcessSeries.slots)
            var cursor = 5
            var slot = lo
            while slot <= hi {
                guard cursor + 8 <= data.count else { return nil }
                let len = Int(readU16(data, cursor))
                let c = readU16(data, cursor + 2)
                let g = readU16(data, cursor + 4)
                let n = readU16(data, cursor + 6)
                cursor += 8
                guard len > 0, slot + len - 1 <= hi else { return nil }
                for offset in 0..<len {
                    cpu[slot + offset] = c
                    gpu[slot + offset] = g
                    net[slot + offset] = n
                }
                slot += len
            }
            guard slot == hi + 1 else { return nil }
            self.lo = lo
            self.hi = hi
            self.cpu = cpu
            self.gpu = gpu
            self.net = net
        }

        func encode() -> Data {
            var data = Data([1])
            appendU16(UInt16(lo), to: &data)
            appendU16(UInt16(hi), to: &data)
            var slot = lo
            while slot <= hi {
                let c = cpu[slot]
                let g = gpu[slot]
                let n = net[slot]
                var end = slot + 1
                while end <= hi, cpu[end] == c, gpu[end] == g, net[end] == n {
                    end += 1
                }
                appendU16(UInt16(end - slot), to: &data)
                appendU16(c, to: &data)
                appendU16(g, to: &data)
                appendU16(n, to: &data)
                slot = end
            }
            return data
        }
    }
}

public struct ProcessArchive {
    private struct Live {
        var pid: Int32
        var started: Double
        var name: String
        var ended: Double?
        var hot = false
        var hours: [Int: ProcessSeries.Span] = [:]
        var dirty: Set<Int> = []
        var announced = false
        var lookedUp = false
    }

    private var lives: [Data: Live] = [:]

    public init() {}

    /// `load` supplies an existing hour so a restarted collector does not replace it.
    public mutating func ingest(
        _ rows: [ProcessObservation],
        at ts: Double,
        load: (Data, Int) -> Data?
    ) -> [ProcessFlush] {
        var seen = Set<Data>()
        let slot = slotIndex(ts)
        let bucket = ProcessSeries.bucket(of: ts)
        for row in rows where row.key.count == 16 {
            seen.insert(row.key)
            var live = lives[row.key] ?? Live(pid: row.pid, started: row.started, name: row.name, ended: nil)
            live.pid = row.pid
            live.started = row.started
            if live.name != row.name {
                live.name = row.name
                live.announced = false
            }
            if live.ended != nil {
                live.ended = nil
                live.announced = false
            }
            let active = row.cpu > 0 || row.gpu > 0 || row.net > 0
            if !live.hot, !active, !live.lookedUp {
                live.lookedUp = true
                if let payload = load(row.key, bucket), let span = ProcessSeries.Span(payload), span.hi >= span.lo {
                    live.hot = true
                    var hour = span
                    hour.write(slot: slot, cpu: 0, gpu: 0, net: 0)
                    live.hours[bucket] = hour
                    live.dirty.insert(bucket)
                }
            }
            if active || live.hot {
                live.hot = true
                var hour = live.hours[bucket] ?? ProcessSeries.Span.empty()
                if live.hours[bucket] == nil, let payload = load(row.key, bucket), let span = ProcessSeries.Span(payload) {
                    hour = span
                }
                hour.write(
                    slot: slot,
                    cpu: ProcessSeries.quantize(row.cpu),
                    gpu: ProcessSeries.quantize(row.gpu),
                    net: ProcessSeries.quantize(row.net)
                )
                live.hours[bucket] = hour
                live.dirty.insert(bucket)
            }
            lives[row.key] = live
        }
        for key in lives.keys where !seen.contains(key) {
            if lives[key]?.ended == nil {
                lives[key]?.ended = ts
                lives[key]?.announced = false
            }
        }

        var flushed: [ProcessFlush] = []
        var finished: [Data] = []
        for key in lives.keys {
            guard var live = lives[key] else { continue }
            let chunks = live.dirty.sorted().compactMap { hour -> ProcessChunkWrite? in
                guard let span = live.hours[hour], span.hi >= span.lo else { return nil }
                return ProcessChunkWrite(bucket: hour, payload: span.encode())
            }
            if !live.announced || !chunks.isEmpty {
                flushed.append(
                    ProcessFlush(
                        key: key,
                        pid: live.pid,
                        started: live.started,
                        name: live.name,
                        ended: live.ended,
                        chunks: chunks
                    )
                )
                live.announced = true
                live.dirty.removeAll()
            }
            lives[key] = live
            if live.ended != nil {
                finished.append(key)
            }
        }
        for key in finished {
            lives[key] = nil
        }
        return flushed
    }

    private func slotIndex(_ ts: Double) -> Int {
        let origin = Double(ProcessSeries.bucket(of: ts)) * ProcessSeries.bucketSeconds
        let slot = Int((ts - origin) / TimeScale.interval)
        return min(ProcessSeries.slots - 1, max(0, slot))
    }
}

private func readU16(_ data: Data, _ offset: Int) -> UInt16 {
    UInt16(data[offset]) | (UInt16(data[offset + 1]) << 8)
}

private func appendU16(_ value: UInt16, to data: inout Data) {
    data.append(UInt8(value & 0xff))
    data.append(UInt8(value >> 8))
}

extension ProcessSeries.Span {
    static func empty() -> ProcessSeries.Span {
        ProcessSeries.Span(
            lo: nil,
            hi: nil,
            cpu: [UInt16](repeating: 0, count: ProcessSeries.slots),
            gpu: [UInt16](repeating: 0, count: ProcessSeries.slots),
            net: [UInt16](repeating: 0, count: ProcessSeries.slots)
        )
    }

    fileprivate init(lo: Int?, hi: Int?, cpu: [UInt16], gpu: [UInt16], net: [UInt16]) {
        self.lo = lo ?? 0
        self.hi = hi ?? -1
        self.cpu = cpu
        self.gpu = gpu
        self.net = net
    }

    var loBound: Int? { hi >= lo ? lo : nil }

    mutating func write(slot: Int, cpu: UInt16, gpu: UInt16, net: UInt16) {
        guard slot >= 0, slot < ProcessSeries.slots else { return }
        self.cpu[slot] = cpu
        self.gpu[slot] = gpu
        self.net[slot] = net
        if hi < lo {
            lo = slot
            hi = slot
        } else {
            lo = min(lo, slot)
            hi = max(hi, slot)
        }
    }
}
