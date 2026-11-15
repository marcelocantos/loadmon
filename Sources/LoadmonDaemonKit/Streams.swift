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

    /// One complete `nettop -L 1` reply: its rows replace the previous set.
    public func ingest(snapshot lines: [String]) {
        var rows: [Int32: (rx: UInt64, tx: UInt64, name: String)] = [:]
        for line in lines {
            if let row = parseNettop(line) { rows[row.pid] = (row.rx, row.tx, row.name) }
        }
        guard !rows.isEmpty else { return }
        lock.lock()
        latest = rows
        latestAt = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        lock.unlock()
    }

    public static let snapshotArguments = ["-P", "-L", "1", "-x", "-t", "external", "-J", "bytes_in,bytes_out", "-n"]
    public static let snapshotTimeout = 5.0

    /// Runs one `nettop -L 1` and returns its lines; nil when it fails or overruns.
    public static func snapshotLines() -> [String]? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/nettop")
        process.arguments = snapshotArguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        do {
            try process.run()
        } catch {
            return nil
        }
        let timer = DispatchWorkItem { if process.isRunning { process.terminate() } }
        DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + snapshotTimeout, execute: timer)
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        timer.cancel()
        guard process.terminationStatus == 0 else { return nil }
        return String(decoding: data, as: UTF8.self).split(whereSeparator: \.isNewline).map(String.init)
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
