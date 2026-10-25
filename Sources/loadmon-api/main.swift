// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

let version = "0.1.0"

if CommandLine.arguments.contains("--version") {
    print(version)
    exit(0)
}
if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("--help-agent") {
    print(
        """
        loadmon-api \(version)
        usage: loadmon-api [--addr 127.0.0.1:\(LoadmonAPI.defaultPort)]

        Local read API for the Loadmon database. Binds loopback only.
        GET /health is one plain-text line. GET /v1 lists the JSON routes.
        Samples are the stored five-second readings. This process writes them
        when loadmond is not running, and only reads while that root helper is
        alive. The process tree and the disk-use tree are kept in memory
        either way. The disk walk runs here, not in the menu bar.

        --help-agent:
        Other agents should use this API instead of opening metrics.sqlite.
        Sentinel probes GET http://127.0.0.1:\(LoadmonAPI.defaultPort)/health and keeps 512 bytes.
        Explore with /v1/latest, /v1/samples, /v1/processes, /v1/processes/tree,
        /v1/processes/{id}/samples, /v1/lives, /v1/directories,
        /v1/directories/problems, and /v1/directories/growth.
        /v1/processes/tree is the sweep's tree. Totals are already rolled up
        from the leaves. cutoff (default 0.6) only hides lighter siblings.
        /v1/processes/{id} is that process alone. problems is stored size, the
        same cutoff on directory bytes. growth is recent file I/O, and the same
        bytes-per-second figure is on each problem node.
        The disk-use tree is this process's in-memory census of the home volume.
        Do not start a second writer.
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

func parseAddress(_ text: String) -> (host: String, port: UInt16)? {
    guard let colon = text.lastIndex(of: ":") else { return nil }
    let host = String(text[..<colon])
    guard host == LoadmonAPI.defaultHost, let port = UInt16(text[text.index(after: colon)...]), port != 0 else {
        return nil
    }
    return (host, port)
}

let addressText = argumentValue("--addr") ?? "\(LoadmonAPI.defaultHost):\(LoadmonAPI.defaultPort)"
guard let address = parseAddress(addressText) else {
    fputs("loadmon-api: --addr must be \(LoadmonAPI.defaultHost):<port>\n", stderr)
    exit(1)
}

guard let home = LoadmonPaths.homeDirectory() else {
    fputs("loadmon-api: no home directory\n", stderr)
    exit(1)
}

let store: Store
do {
    store = try Store(path: LoadmonPaths.databasePath(home: home), busyTimeoutMS: 400)
} catch {
    fputs("loadmon-api: \(error)\n", stderr)
    exit(1)
}

let collector = Collector(store: store)
let occupancy = OccupancyTree()
collector.trackOccupancy(occupancy)
collector.setRecording(false)
collector.start()
let walker: OccupancyWalker?
if let volume = VolumeMount.containing(home) {
    let started = OccupancyWalker(tree: occupancy, root: volume.mount, volumeID: volume.id)
    started.start()
    walker = started
} else {
    walker = nil
    fputs("loadmon-api: no volume for \(home)\n", stderr)
}
_ = walker
let server = LoadmonServer(
    store: { store },
    tree: { collector.processTree() },
    disk: { occupancy.view() }
)
let port: UInt16
do {
    port = try server.start(host: address.host, port: address.port)
} catch {
    fputs("loadmon-api: \(error)\n", stderr)
    exit(1)
}
fputs("loadmon-api listening on \(address.host):\(port)\n", stderr)

let lock = WriterLock()
let lockPath = LoadmonPaths.writerLock(database: store.path)
var collecting = false
var reportedYield = false
while true {
    let now = Date().timeIntervalSince1970
    let yield = RootHelper.isRunning() || store.rootWriterIsLive(at: now)
    if yield {
        if collecting || !reportedYield {
            collector.setRecording(false)
            fputs("loadmon-api reading only; root collector is live\n", stderr)
            collecting = false
            reportedYield = true
        }
        lock.release()
    } else if !collecting, lock.tryAcquire(path: lockPath) {
        collector.setRecording(true)
        collecting = true
        reportedYield = false
        fputs("loadmon-api collecting\n", stderr)
    }
    collector.setDetail(LoadmonPaths.detailIsFresh(home: home))
    Thread.sleep(forTimeInterval: 1)
}
