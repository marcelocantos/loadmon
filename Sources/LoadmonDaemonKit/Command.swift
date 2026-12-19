// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Running outbound commands (spec commands, the T3 driver poll, `sen event`), and the
/// T3 thread state that the `orphan` rule reads (section 7.5 of docs/design.md).

public struct CommandResult: Sendable {
    public var status: Int32
    public var stdout: String
    public var stderr: String
    public var timedOut: Bool
}

public enum CommandRunner {
    public static let outputLimit = 2048

    /// Runs an argv (never a shell string) with a reduced environment, the message on stdin,
    /// and a timeout. Output defaults to 2 KiB.
    /// `extraPath`: directories searched after the standard ones.
    public static func run(_ argv: [String], stdin input: String?, timeout: Double, home: String,
                           extraPath: [String] = [], stdoutLimit: Int = outputLimit) -> CommandResult {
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
        // A child that never reads its stdin (`sen event` ignores it) may be gone before this write.
        // The throwing form reports the broken pipe; the old `write(_:)` raised an Objective-C exception.
        // The test process does not ignore SIGPIPE, so a closed pipe must not kill it either.
        let writeFD = inPipe.fileHandleForWriting.fileDescriptor
        _ = fcntl(writeFD, F_SETNOSIGPIPE, 1)
        if let input { try? inPipe.fileHandleForWriting.write(contentsOf: Data(input.utf8)) }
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
        return CommandResult(status: process.isRunning ? -1 : process.terminationStatus,
                             stdout: String(decoding: out.prefix(stdoutLimit), as: UTF8.self),
                             stderr: String(decoding: err.prefix(outputLimit), as: UTF8.self), timedOut: timedOut)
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

/// Values from processes go into evidence cleaned: control characters and newlines removed,
/// cut to `limit` characters.
public enum TextSafety {
    public static let fieldLimit = 120

    public static func clean(_ text: String, limit: Int = fieldLimit) -> String {
        let kept = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        var out = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        if out.count > limit { out = String(out.prefix(limit)) }
        return out
    }
}
