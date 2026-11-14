// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Runs a command with its stdout on a pseudo-terminal so stdio stays line-buffered.
public final class LinePump {
    private var process: Process?
    private var master: Int32 = -1
    private var thread: Thread?
    private let onLine: (String) -> Void

    public init(onLine: @escaping (String) -> Void) {
        self.onLine = onLine
    }

    public func start(executable: String, arguments: [String]) throws {
        let master = posix_openpt(O_RDWR | O_NOCTTY)
        guard master >= 0 else { throw StreamError.pty }
        grantpt(master)
        unlockpt(master)
        guard let nameC = ptsname(master) else {
            close(master)
            throw StreamError.pty
        }
        let slave = open(nameC, O_RDWR | O_NOCTTY)
        guard slave >= 0 else {
            close(master)
            throw StreamError.pty
        }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments
        // closeOnDealloc stays false: Process dups the fd, and we close slave ourselves after launch.
        let handle = FileHandle(fileDescriptor: slave, closeOnDealloc: false)
        process.standardOutput = handle
        process.standardError = FileHandle.nullDevice
        process.standardInput = FileHandle.nullDevice
        try process.run()
        close(slave)
        self.master = master
        self.process = process
        let thread = Thread { [weak self] in self?.readLoop() }
        thread.name = "loadmon-pty"
        thread.start()
        self.thread = thread
    }

    public func stop() {
        process?.terminate()
        let fd = master
        master = -1
        if fd >= 0 { close(fd) }
    }

    private func readLoop() {
        var chunk = [UInt8](repeating: 0, count: 8192)
        var buffer = Data()
        while true {
            let fd = master
            if fd < 0 { break }
            let n = Darwin.read(fd, &chunk, chunk.count)
            if n <= 0 { break }
            buffer.append(contentsOf: chunk.prefix(n))
            var lines: [String] = []
            while let nl = buffer.firstIndex(of: 0x0A) {
                let piece = buffer.prefix(upTo: nl)
                buffer.removeSubrange(0...nl)
                if let text = String(data: piece, encoding: .utf8) {
                    lines.append(text.trimmingCharacters(in: .newlines))
                }
            }
            for line in lines where !line.isEmpty {
                onLine(line)
            }
        }
    }
}

enum StreamError: Error {
    case pty
}

struct DirAccum {
    var bytes: UInt64 = 0
    var files: [String: UInt64] = [:]

    mutating func add(file: String, bytes n: UInt64) {
        bytes += n
        files[file, default: 0] += n
        if files.count > 64, let drop = files.min(by: { $0.value < $1.value })?.key {
            files.removeValue(forKey: drop)
        }
    }
}

final class DirectoryFeed {
    private let lock = NSLock()
    private var slices: [[String: DirAccum]] = []
    private var current: [String: DirAccum] = [:]
    /// Wall time the ranked list covers. Slice count follows the sample period.
    static let windowSeconds = 30.0

    func ingest(line: String) {
        guard let event = FsUsageLine.parse(line),
              let located = PathCanon.directory(ofFilePath: event.path)
        else { return }
        lock.lock()
        var accum = current[located.directory] ?? DirAccum()
        accum.add(file: located.file, bytes: event.bytes)
        current[located.directory] = accum
        lock.unlock()
    }

    /// Folds the open slice into the window. `sliceSeconds` is the sample period,
    /// so six slices at 5s are still the last 30 seconds. Returns directory totals
    /// and that window's length, which is what bytes/sec divides by.
    func rotate(sliceSeconds: Double) -> (observations: [DirectoryObservation], seconds: Double) {
        lock.lock()
        defer { lock.unlock() }
        let secondsEach = max(sliceSeconds, 0.1)
        let keep = max(1, Int((Self.windowSeconds / secondsEach).rounded()))
        if !current.isEmpty || !slices.isEmpty {
            slices.append(current)
            current = [:]
        }
        if slices.count > keep {
            slices.removeFirst(slices.count - keep)
        }
        guard !slices.isEmpty else { return ([], secondsEach) }
        var totals: [String: DirAccum] = [:]
        for slice in slices {
            for (directory, accum) in slice {
                var merged = totals[directory] ?? DirAccum()
                merged.bytes += accum.bytes
                for (file, bytes) in accum.files {
                    merged.files[file, default: 0] += bytes
                }
                totals[directory] = merged
            }
        }
        let observations = totals.map { directory, accum -> DirectoryObservation in
            let hot = accum.files.max { $0.value < $1.value }
            return DirectoryObservation(
                directory: directory,
                bytes: accum.bytes,
                hottestFile: hot?.key,
                hottestFileBytes: hot?.value ?? 0
            )
        }
        return (observations, Double(slices.count) * secondsEach)
    }
}

public final class NettopCounters {
    public init() {}

    private let lock = NSLock()
    private var building: [Int32: (UInt64, UInt64, String)] = [:]
    private var latest: [Int32: (rx: UInt64, tx: UInt64, name: String)] = [:]
    private var latestAt: UInt64 = 0

    public func ingest(line: String) {
        if line.hasPrefix(","), line.contains("bytes_in") {
            lock.lock()
            if !building.isEmpty {
                latest = building.mapValues { (rx: $0.0, tx: $0.1, name: $0.2) }
                latestAt = clock_gettime_nsec_np(CLOCK_MONOTONIC)
            }
            building = [:]
            lock.unlock()
            return
        }
        guard let row = parseNettop(line) else { return }
        lock.lock()
        building[row.pid] = (row.rx, row.tx, row.name)
        lock.unlock()
    }

    public func snapshot() -> (at: UInt64, rows: [Int32: (rx: UInt64, tx: UInt64, name: String)]) {
        lock.lock()
        defer { lock.unlock() }
        return (latestAt, latest)
    }
}

public func parseNettop(_ line: String) -> (pid: Int32, name: String, rx: UInt64, tx: UInt64)? {
    let parts = line.split(separator: ",", omittingEmptySubsequences: false)
    guard parts.count >= 3 else { return nil }
    let head = String(parts[0])
    guard let dot = head.lastIndex(of: ".") else { return nil }
    let pidPart = head[head.index(after: dot)...]
    guard let pid = Int32(pidPart), pid > 0 else { return nil }
    let name = String(head[..<dot])
    guard let rx = UInt64(parts[1]), let tx = UInt64(parts[2]) else { return nil }
    return (pid, name, rx, tx)
}
