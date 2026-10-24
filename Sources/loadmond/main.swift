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
        loadmond \(version)
        usage: loadmond [--once]

        Root collector for Loadmon. Samples CPU, GPU, network, and the main volume
        every five seconds and writes them to the console user's Loadmon database.
        --once prints a single sample and exits. Directory attribution starts only
        when this process is root (fs_usage).

        --help-agent:
        Run from launchd as a system daemon, not from a shell. The menu bar app
        reads the same SQLite file. Holds the writer lock beside that file so the
        menu bar app and loadmon-api do not write at the same time.
        """
    )
    exit(0)
}

func openStore() throws -> Store {
    while true {
        if let home = LoadmonPaths.homeDirectory() {
            return try Store(path: LoadmonPaths.databasePath(home: home))
        }
        if CommandLine.arguments.contains("--once") {
            fputs("loadmond: no console user\n", stderr)
            exit(1)
        }
        sleep(2)
    }
}

let store: Store
do {
    store = try openStore()
} catch {
    fputs("loadmond: \(error)\n", stderr)
    exit(1)
}

let collector = Collector(store: store)
if CommandLine.arguments.contains("--once") {
    guard let tick = collector.sampleOnce() else {
        fputs("loadmond: no sample\n", stderr)
        exit(1)
    }
    print(String(format: "cpu %.1f gpu %.1f net %.1f disk %.1f", tick.cpu, tick.gpu, tick.net, tick.disk))
    print("iface \(tick.interfaceName) \(String(format: "%.0f", tick.linkMbps)) Mbps  disk \(tick.diskDevice)  root \(tick.root)")
    print("net \(RateFormat.bytesPerSecond(tick.netBytesPerSec))  disk \(RateFormat.bytesPerSecond(tick.diskBytesPerSec))")
    for process in tick.processes.prefix(8) {
        let name = process.name.padding(toLength: 22, withPad: " ", startingAt: 0)
        print(String(format: "proc \(name) %5.1f  cpu %5.1f gpu %5.1f net %5.1f", process.score, process.cpu, process.gpu, process.net))
    }
    for directory in tick.directories.prefix(8) {
        print("dir \(directory.path) \(RateFormat.bytesPerSecond(directory.bytesPerSec))")
    }
    exit(0)
}

let lock = WriterLock()
do {
    try lock.acquire(path: LoadmonPaths.writerLock(database: store.path))
} catch {
    fputs("loadmond: writer lock: \(error)\n", stderr)
    exit(1)
}
collector.start()
let home = LoadmonPaths.homeDirectory()
if geteuid() == 0, let home, let volume = VolumeMount.containing(home) {
    VolumeWalker(store: store, root: volume.mount, volumeID: volume.id).start()
}
while true {
    let detail = home.map { LoadmonPaths.detailIsFresh(home: $0) } ?? false
    collector.setDetail(detail)
    Thread.sleep(forTimeInterval: 1)
}
