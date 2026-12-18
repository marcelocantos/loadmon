// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Space held back for the moment the disk is full (work laptop feedback, 18 Dec 2026, item 2.4).
/// On 17 Dec the disk reached 0.11 GiB free, the incident store failed with "database or disk is
/// full in COMMIT", and the monitor said nothing: the record of the alarm needed the space the
/// alarm was about. A file of real blocks sits in the data directory, and the first write that
/// fails for want of space deletes it and tries again, so the alarm, the incident rows and the
/// samples of that hour are recorded in the megabytes it frees. It is made again once the disk
/// has room. The alarm's hint is sent from memory, before anything is written.
public final class DiskReserve: @unchecked Sendable {
    public static let defaultBytes = 16 << 20
    /// The disk must have this many times the reserve free before it is made again.
    static let headroomFactor: UInt64 = 64

    private let path: String
    private let bytes: Int
    private let lock = NSLock()
    private var armed = false
    private(set) var released = 0

    public init(directory: String, bytes: Int = DiskReserve.defaultBytes) {
        path = (directory as NSString).appendingPathComponent("reserve.bin")
        self.bytes = bytes
        armed = FileManager.default.fileExists(atPath: path)
    }

    public var isArmed: Bool {
        lock.lock()
        defer { lock.unlock() }
        return armed
    }

    /// Makes the reserve when it is missing and `free` leaves room for it. Writes the blocks, not
    /// a sparse file: a hole holds no space to give back.
    public func maintain(free: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard !armed, free >= UInt64(bytes) * DiskReserve.headroomFactor else { return }
        let fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0o600)
        guard fd >= 0 else { return }
        defer { close(fd) }
        var chunk = [UInt8](repeating: 0x5A, count: 1 << 20)
        chunk.withUnsafeMutableBytes { _ = $0 }
        var written = 0
        while written < bytes {
            let n = chunk.withUnsafeBytes { write(fd, $0.baseAddress, min(chunk.count, bytes - written)) }
            guard n > 0 else {
                unlink(path)
                return
            }
            written += n
        }
        fsync(fd)
        armed = true
    }

    /// Deletes the reserve. True when there was one to give: the caller then retries its write.
    @discardableResult
    public func release() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard armed else { return false }
        armed = false
        released += 1
        return unlink(path) == 0
    }

    /// Whether `error` is the disk being out of space, as SQLite or a file write reports it.
    public static func isFull(_ error: Error) -> Bool {
        let text = "\(error)"
        return text.contains("database or disk is full") || text.contains("No space left on device")
            || (error as NSError).code == Int(ENOSPC)
    }
}
