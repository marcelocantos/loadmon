// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Running outbound commands, the T3 driver poll, and `notify.log`. Section 11 of docs/design.md.
/// Every message, sent or not, is also a line in `notify.log`; in observe mode it is `dry_run`.

public struct CommandResult: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
}

public enum CommandRunner {
    public static let outputLimit = 2048

    /// Runs an argv (never a shell string) with a reduced environment, the message on stdin,
    /// and a timeout. Output is cut to 2 KiB.
    /// `extraPath`: directories searched after the standard ones.
    public static func run(_ argv: [String], stdin input: String?, timeout: Double, home: String,
                           extraPath: [String] = []) -> CommandResult {
        guard let executable = argv.first else { return CommandResult(status: -1, stdout: "", stderr: "empty argv", timedOut: false) }
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = Array(argv.dropFirst())
        var environment = ["HOME": home, "PATH": (["/opt/homebrew/bin", "/usr/local/bin", "/usr/bin", "/bin", "/usr/sbin", "/sbin"] + extraPath)
            .joined(separator: ":")]
        if let user = ProcessInfo.processInfo.environment["USER"] { environment["USER"] = user }
        process.environment = environment
        let inPipe = Pipe()
        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardInput = inPipe
        process.standardOutput = outPipe
        process.standardError = errPipe
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do {
            try process.run()
        } catch {
            return CommandResult(status: -1, stdout: "", stderr: "\(error)", timedOut: false)
        }
        if let input { inPipe.fileHandleForWriting.write(Data(input.utf8)) }
        try? inPipe.fileHandleForWriting.close()
        // Read output concurrently so a chatty child cannot block on a full pipe.
        var out = Data()
        var err = Data()
        let group = DispatchGroup()
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            out = outPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        group.enter()
        DispatchQueue.global(qos: .utility).async {
            err = errPipe.fileHandleForReading.readDataToEndOfFile()
            group.leave()
        }
        var timedOut = false
        if done.wait(timeout: .now() + timeout) == .timedOut {
            timedOut = true
            process.terminate()
            if done.wait(timeout: .now() + 2) == .timedOut { kill(process.processIdentifier, SIGKILL) }
            _ = done.wait(timeout: .now() + 2)
        }
        _ = group.wait(timeout: .now() + 2)
        func cut(_ data: Data) -> String { String(decoding: data.prefix(outputLimit), as: UTF8.self) }
        return CommandResult(status: process.isRunning ? -1 : process.terminationStatus, stdout: cut(out),
                             stderr: cut(err), timedOut: timedOut)
    }
}

/// What `t3 thread show --json` says about a thread (section 7.5).
public struct T3Thread: Equatable, Sendable {
    public var status: String
    public var activeRunID: String?
    public var archived: Bool
    public var settled: Bool
    public var title: String
    public var link: String

    public var running: Bool { status == "running" || activeRunID != nil }
    /// A thread that may be sent a message.
    public var tellable: Bool { !archived && !settled }

    public static func parse(_ text: String) -> T3Thread? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let thread = object["thread"] as? [String: Any],
              let status = thread["status"] as? String
        else { return nil }
        return T3Thread(
            status: status,
            activeRunID: thread["activeRunId"] as? String,
            archived: thread["archived"] as? Bool ?? false,
            settled: thread["settled"] as? Bool ?? false,
            title: thread["title"] as? String ?? "",
            link: thread["link"] as? String ?? ""
        )
    }
}

/// `notify.log` in the data directory: JSON lines, rotated at 10 MiB with one previous file kept.
public final class NotifyLog: @unchecked Sendable {
    public static let rotateBytes: UInt64 = 10 << 20
    public let path: String
    private let lock = NSLock()

    public init(path: String) {
        self.path = path
    }

    public func append(_ object: [String: Any]) {
        guard JSONSerialization.isValidJSONObject(object),
              var data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return }
        data.append(0x0A)
        lock.lock()
        defer { lock.unlock() }
        let manager = FileManager.default
        if let size = (try? manager.attributesOfItem(atPath: path))?[.size] as? UInt64, size >= NotifyLog.rotateBytes {
            let previous = path + ".1"
            try? manager.removeItem(atPath: previous)
            do {
                try manager.moveItem(atPath: path, toPath: previous)
            } catch {
                fputs("loadmon: rotate notify.log: \(error)\n", stderr)
            }
        }
        if !manager.fileExists(atPath: path) {
            guard manager.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
                fputs("loadmon: cannot create \(path)\n", stderr)
                return
            }
        }
        guard let handle = FileHandle(forWritingAtPath: path) else {
            fputs("loadmon: cannot open \(path)\n", stderr)
            return
        }
        defer { try? handle.close() }
        do {
            try handle.seekToEnd()
            try handle.write(contentsOf: data)
        } catch {
            fputs("loadmon: write notify.log: \(error)\n", stderr)
        }
    }
}
