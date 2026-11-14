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
