// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonDaemonKit
import LoadmonKit

let version = "0.16.0"

if CommandLine.arguments.dropFirst().first == "router" {
    guard Array(CommandLine.arguments.dropFirst()) == ["router", "login"] else {
        fputs("usage: pipe the password to loadmon-api router login\n", stderr)
        exit(2)
    }
    Task { exit(await RouterSetup.login()) }
    dispatchMain()
}

if CommandLine.arguments.contains("--version") {
    print(version)
    exit(0)
}
if CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("--help-agent") {
    print(
        """
        loadmon-api \(version)
        usage: loadmon-api [--addr 127.0.0.1:\(LoadmonAPI.defaultPort)] [--data-dir DIR] [--no-disk-walk]

        loadmon-api router login   read the router password from a pipe on stdin
        GET /v1/network/devices    latest attached devices and recent history

        The Loadmon daemon. Samples CPU, GPU, network, disk I/O, memory and disk
        space, and every process the user can read, every five seconds. Writes
        loadmon.sqlite in the data directory and serves a loopback HTTP API.

        --addr          listen address; loopback only
        --data-dir DIR  use DIR instead of ~/Library/Application Support/Loadmon.
                        A run with --data-dir is a development run.
        --no-disk-walk  do not build the disk-use census
        --health-pipe   publish the local sqlpipe health projection (enabled in production)

        GET /health is one plain-text line. GET /v1 lists the JSON routes.

        --help-agent:
        Other agents should use this API instead of opening the database.
        Sentinel probes GET http://127.0.0.1:\(LoadmonAPI.defaultPort)/health and keeps 512 bytes.
        /v1/samples are stored five-second system rows. /v1/processes/tree is the
        latest tick's process tree, totals rolled up from the leaves.
        /v1/processes/{id}/samples is one process: five-second rows for the last
        hour, minute rows for eight days, hourly rows after that.
        /v1/directories/problems is the disk-use census of the Data volume.
        Before heavy work, check GET /v1/pressure (level ok, busy or critical).
        The disk level (disk.state ok, low, critical) is the highest of its signals, and
        disk.basis says whose: time_to_full (the forecast) or free_floor (a free-space
        floor); null when ok. Defaults, all under config.json rules.disk: floors scale to
        the volume (critical 3% of capacity, low 10%, never above 25 and 60 GiB nor below
        10 GiB) unless rules.disk_critical_gib / disk_low_gib are set; a floor clears only
        after free space stays 2 GiB above it for 300 s (floor_margin_gib,
        floor_clear_seconds); low_hours_to_full 24, critical_hours_to_full 3; time to
        full sets critical only after free space fell 10 GiB or 25% of free in 15 min
        (critical_fall_gib, critical_fall_share); a burst needs 12 consecutive samples
        (rules.disk_burst.min_samples); the folds' level, which drives hints, drops from
        critical only after 600 s (critical_downgrade_seconds). alarm_free_gib (10) sends a
        disk.level hint with id alarm-<GiB> when free space first falls under it and at
        each halving below, whatever the level. disk_writer.free_share (0.5) names a
        workload, or one project's workloads together, that wrote half the free space.
        /v1/culprits names what is straining the machine and ranks the workloads
        behind it. `at=<unix>` is the nearest sample in the last hour instead of the window.
        /v1/subtrees lists the heavy process subtrees over a window of at most an
        hour (default 900 s). metric is cpu, mem or written (default cpu). A swarm
        of light children is one row. Rows stay in rank order of that window total,
        ties broken by process id. threshold defaults to 0.02; limit defaults to 50
        and stops at 200, and the rest folds into a row named other.
        /v1/peers lists the other Macs in config.json `peers` and the local port of each
        one's SSH forward. That port is the peer's own API; send `Host: 127.0.0.1:<its
        remote_port>`, because the peer accepts only loopback Host headers.
        /v1/overview is the one-call summary; /v1/workloads and
        /v1/incidents say who drives the load and what has been flagged.
        /v1/executables/evidence assesses executable use for quiet upgrades. One call
        takes up to eight scopes: exe.N=PATH (an exact executable; a symlink resolves),
        root.N=DIR (everything under DIR, e.g. a keg root) or keg.N=FORMULA (every
        installed version of a Homebrew formula under <prefix>/Cellar/FORMULA). Read
        `fresh` and `stale_reason` first; a stale reply says nothing about now. Each
        scope lists `instances` (live processes: id, pid, workload, `keg`
        {formula, version, keg_root}, and `file_now`, whose `modified_after_start`
        true means the file was replaced while the process kept running), `match_count`
        and, for an exe scope, `file` (current file identity against the generation
        last seen running). `coverage` names what is unknown: unresolved executable
        paths (`unresolved_other_user_processes` of them belong to other users),
        scripts, open files, mapped libraries, future starts. A scope with no instances
        is not proof of no use. history_seconds=N adds persisted sampled lifetimes and
        `history.generations` (per path: file generations by device, inode, size, mtime
        and cdhash; `changed` and `changes[].kind` replaced_by_new_file or
        rewritten_in_place; exact `observations`, `distinct_generations`, and
        `observations_without_generation`), valid only where `history.collection` is
        full and from `history.coverage_start`, i.e. under executable_history_roots.
        schedule_minutes=N adds user LaunchAgent and crontab entries.
        forecast_minutes=N (1-1440, with optional forecast_slot_minutes 5-120, default 15)
        adds `forecast` per scope: `slots` classed quiet (no process in the same local
        clock slot on at least 3 covered earlier days and none nominally scheduled), mixed,
        busy or unknown; merged `candidate_windows`; `uncertainty` codes; and `replay`,
        the same rule run at earlier origins and scored on what followed
        (`predicted_quiet.hit_rate_lower_95`, `base_rate_quiet`, `assessment`
        insufficient_evidence|weak|supported). A window is a candidate, not a promise:
        use it only when assessment is supported, and recheck `instances` immediately
        before upgrading. `loadmonctl executable-evidence --help` shows the flags.
        GET /v1 lists the rest.
        Run development builds with --data-dir and another --addr port. Never
        point a second daemon at the live data directory.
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

let liveDirectory = LoadmonPaths.dataDirectory(home: home)
let development = argumentValue("--data-dir") != nil
let dataDirectory = argumentValue("--data-dir").map { ($0 as NSString).expandingTildeInPath } ?? liveDirectory
let probeSocket: String? = if CommandLine.arguments.contains("--no-root-probe") {
    nil
} else if let explicit = argumentValue("--probe-socket") {
    explicit
} else {
    development ? nil : RootProbe.defaultSocketPath
}

let daemon: Daemon
do {
    daemon = try Daemon(options: DaemonOptions(dataDirectory: dataDirectory, home: home,
                                               development: development, probeSocket: probeSocket))
} catch {
    fputs("loadmon-api: \(error)\n", stderr)
    exit(1)
}

let healthProjection: HealthProjection?
if !development || CommandLine.arguments.contains("--health-pipe") {
    do {
        healthProjection = try HealthProjection(daemon: daemon)
    } catch {
        fputs("loadmon: health projection unavailable: \(error)\n", stderr)
        daemon.noteHealthPipe("failed: \(error)")
        healthProjection = nil
    }
} else {
    healthProjection = nil
}

let occupancy = OccupancyTree()
var walker: OccupancyWalker?
var keeper: DiskTreeKeeper?
let walkRoot = argumentValue("--disk-walk-root")
if !CommandLine.arguments.contains("--no-disk-walk") {
    // `--disk-walk-root` and `--census-request-gap` are for the journeys: a small tree, and a
    // requested census that is not held back by the one at start.
    if let gap = argumentValue("--census-request-gap").flatMap(Double.init), gap >= 0 {
        OccupancyWalker.requestGap = gap
        OccupancyWalker.forecastGap = gap
    }
    if let volume = VolumeMount.containing(walkRoot ?? home) {
        let cache = URL(fileURLWithPath: dataDirectory, isDirectory: true).appendingPathComponent("census", isDirectory: true)
        let root = walkRoot ?? volume.mount
        let started = OccupancyWalker(tree: occupancy, root: root, volumeID: volume.id, cacheDirectory: cache)
        walker = started
        // The forecast is noisy and a walk is dear: it may ask for one only every `forecastGap` (🎯T76).
        daemon.detector.onDiskWorse { level in
            started.request(reason: "disk level \(level.rawValue)", gap: OccupancyWalker.forecastGap)
        }
        // Section 16: the census builds a tree that FSEvents keeps current between walks.
        let tree = DiskTreeKeeper(root: root, mount: volume.mount, volumeID: volume.id, occupancy: occupancy,
                                  storeDirectory: cache)
        started.onCensus = { census, startedAt, at in tree.censusFinished(census, startedAt: startedAt, at: at) }
        started.onWalkStart = { startedAt in tree.walkStarted(startedAt) }
        tree.onWalkNeeded { reason in started.request(reason: reason) }
        tree.onTrend(lastStoredDay: daemon.database.lastTrendDay()) { day, rows in daemon.saveTrend(day: day, rows: rows) }
        daemon.detector.onGrowth { now in tree.growing(now: now) }
        keeper = tree
    } else {
        fputs("loadmon-api: no volume for \(home)\n", stderr)
    }
}
let walking = walker != nil

// SSH forwards to the peers in config.json, so the app can show another Mac's own API (🎯T49).
let peerTunnels = PeerTunnels(peers: { daemon.configFile.config.peers })
var api = DaemonAPI(daemon: daemon, disk: { walking ? occupancy.view() : nil })
api.diskKeeper = keeper
api.peers = peerTunnels
api.network = NetworkMonitor(directory: dataDirectory)
let routes = api
let server = LoadmonServer(request: { request in routes.reply(request) })
let port: UInt16
do {
    port = try server.start(host: address.host, port: address.port)
} catch {
    fputs("loadmon-api: \(error)\n", stderr)
    exit(1)
}
daemon.start()
if !development { routes.network?.start() }
if walking, !development, walkRoot == nil {
    // Ask now, on probe threads, for the folders the census must read, so that no prompt
    // arrives mid-walk. Photos and Music libraries, other apps' containers and every volume
    // under /Volumes are not asked about: the census skips them (PrivacyPaths, VolumeAccess),
    // and a prompt for one stalls readers of that volume until it is answered (🎯T27, 🎯T28).
    let access = PathAccess(home: home)
    let homeFolders = ["Desktop", "Documents", "Downloads", "Library/Mobile Documents/com~apple~CloudDocs"]
    let paths = homeFolders.map { home + "/" + $0 }.filter { access.permits($0) }
    // Each prompt can hold its directory read until the user answers. Give
    // every location its own thread so one prompt cannot delay the others.
    let probePaths = Set(paths)
    fputs("loadmon-api: requesting directory access at startup for \(probePaths.count) locations\n", stderr)
    for path in probePaths {
        let probe = Thread {
            guard let directory = opendir(path) else { return }
            defer { closedir(directory) }
            // Request directory access without retaining names or reading files.
            _ = readdir(directory)
        }
        probe.name = "loadmon-privacy-probe"
        probe.qualityOfService = .utility
        probe.start()
    }
}
keeper?.start()
walker?.start()
peerTunnels.start()
fputs("loadmon-api \(version) listening on \(address.host):\(port) data \(dataDirectory)\(development ? " (development)" : "")\n", stderr)

var signalSources: [DispatchSourceSignal] = []
for number in [SIGTERM, SIGINT] {
    signal(number, SIG_IGN)
    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
    source.setEventHandler {
        healthProjection?.stop()
        server.stop()
        peerTunnels.stop()
        walker?.stop()
        keeper?.stop()
        daemon.stop()
        walker?.waitForStop()
        exit(0)
    }
    source.resume()
    signalSources.append(source)
}
dispatchMain()
