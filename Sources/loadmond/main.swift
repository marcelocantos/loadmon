// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonDaemonKit
import LoadmonKit

let version = "0.12.0"

if CommandLine.arguments.contains("--version") {
    print(version)
    exit(0)
}
if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("--help-agent") {
    print(
        """
        loadmond \(version)
        usage: loadmond [--socket PATH] [--uid UID]

        Narrow, read-only root probe for Loadmon (docs/design.md section 5.4).
        Holds no database, no rules, and no network listener. Serves per-process
        usage, facts, and working directory over a Unix domain socket to the
        console user only (verified by LOCAL_PEERCRED).

        --socket PATH   Unix socket path (default \(RootProbe.defaultSocketPath))
        --uid UID       allow only this peer UID (default: console user when root,
                        otherwise own effective UID)
        """
    )
    exit(0)
}

signal(SIGPIPE, SIG_IGN)

func argumentValue(_ name: String) -> String? {
    let args = CommandLine.arguments
    guard let index = args.firstIndex(of: name), index + 1 < args.count else { return nil }
    return args[index + 1]
}

let socketPath = argumentValue("--socket") ?? RootProbe.defaultSocketPath
var allowedUID: uid_t?
if let raw = argumentValue("--uid") {
    guard let parsed = uid_t(raw) else {
        fputs("loadmond: invalid --uid \(raw)\n", stderr)
        exit(2)
    }
    allowedUID = parsed
}

let server = RootProbeServer(socketPath: socketPath, source: KernelProbe(), version: version, allowedUID: allowedUID)
do {
    try server.start()
} catch {
    fputs("loadmond: \(error)\n", stderr)
    exit(1)
}
fputs("loadmond \(version) listening on \(socketPath) euid \(geteuid())\n", stderr)

var signalSources: [DispatchSourceSignal] = []
for number in [SIGTERM, SIGINT] {
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        server.stop()
        exit(0)
    }
    source.resume()
    signalSources.append(source)
}
dispatchMain()
