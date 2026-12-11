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

    /// UUID-shaped lower-case hex, written straight from the bytes: `String(format:)` per byte
    /// took 95% of the CPU of `/v1/workloads`, which names hundreds of processes (🎯T5).
    public var text: String {
        let digits: [UInt8] = Array("0123456789abcdef".utf8)
        var out: [UInt8] = []
        out.reserveCapacity(bytes.count * 2 + 4)
        for (index, byte) in bytes.enumerated() {
            if bytes.count == 16, [4, 6, 8, 10].contains(index) { out.append(UInt8(ascii: "-")) }
            out.append(digits[Int(byte >> 4)])
            out.append(digits[Int(byte & 0x0f)])
        }
        return String(decoding: out, as: UTF8.self)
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
