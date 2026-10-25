// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

final class Sampler {
    private let probe = SystemProbe()
    private var previous: RawReading?
    private var previousNetAt: UInt64 = 0
    private var previousNet: [Int32: (rx: UInt64, tx: UInt64)] = [:]
    /// 0.6 was the per-second keep. A sample now covers `interval` seconds, so the
    /// same wall-clock memory is `0.6^interval`. A 5s counter delta is already smoothed;
    /// this only stops a process that just exited from sitting on the list.
    private var smoother = ProcessSmoother(decay: pow(0.6, TimeScale.interval))
    private let running = RunningTree()

    func processTree() -> [ProcessNode] {
        running.snapshot()
    }

    func deviceUtilization() -> Double {
        probe.deviceUtilization()
    }

    /// `gpuGauges` are Device Utilization reads taken during the interval. The
    /// registry value is a gauge, unlike the CPU, network, and disk counters.
    func poll(net: NettopCounters, dirs: DirectoryFeed, gpuGauges: [Double] = []) -> Tick? {
        let reading = probe.read()
        let directoryWindow = dirs.rotate(sliceSeconds: TimeScale.interval)
        guard let prior = previous else {
            previous = reading
            let snap = net.snapshot()
            previousNetAt = snap.at
            previousNet = snap.rows.mapValues { ($0.rx, $0.tx) }
            publishTree(reading: reading, smoothed: [])
            return nil
        }
        let wall = reading.mono > prior.mono ? reading.mono &- prior.mono : 0
        guard wall >= 200_000_000, wall <= 10_000_000_000 else {
            previous = reading
            return nil
        }
        let seconds = Double(wall) / 1e9

        let cpuDeltaTicks = reading.cpuTotal &- prior.cpuTotal
        let cpuBusyTicks = reading.cpuBusy &- prior.cpuBusy
        let cpu = cpuDeltaTicks == 0 ? 0 : clamp(100 * Double(cpuBusyTicks) / Double(cpuDeltaTicks))

        let gauges = [reading.gpuDevice] + gpuGauges
        let gpu = clamp(gauges.reduce(0, +) / Double(gauges.count))

        let rx = Double(reading.netRx &- prior.netRx)
        let tx = Double(reading.netTx &- prior.netTx)
        let netBytes = reading.wifi ? rx + tx : max(rx, tx)
        let capacity = reading.linkMbps * 1_000_000 / 8
        let netPercent = capacity > 1 ? clamp(100 * (netBytes / seconds) / capacity) : 0

        var disk = 0.0
        var diskBytes = 0.0
        if reading.diskDevice == prior.diskDevice, !reading.diskDevice.isEmpty,
           reading.diskReadTime >= prior.diskReadTime, reading.diskWriteTime >= prior.diskWriteTime {
            let service = (reading.diskReadTime - prior.diskReadTime) + (reading.diskWriteTime - prior.diskWriteTime)
            disk = clamp(100 * Double(service) / Double(wall))
            let bytes = (reading.diskReadBytes &- prior.diskReadBytes) + (reading.diskWriteBytes &- prior.diskWriteBytes)
            diskBytes = Double(bytes) / seconds
        }

        let netSnap = net.snapshot()
        let processNet = networkPercents(
            snap: netSnap,
            wifi: reading.wifi,
            capacity: capacity
        )

        var samples: [ProcessSample] = []
        var observations: [ProcessObservation] = []
        var pids = Set(reading.procCPU.keys)
        pids.formUnion(reading.procKey.keys)
        pids.formUnion(reading.gpuTimeByPid.keys)
        pids.formUnion(processNet.keys)
        for pid in pids {
            let cpuNs: UInt64
            if let now = reading.procCPU[pid], let then = prior.procCPU[pid], now >= then {
                cpuNs = probe.machToNanoseconds(now - then)
            } else {
                cpuNs = 0
            }
            let cpuPct = clamp(100 * Double(cpuNs) / Double(wall) / Double(probe.ncpu))
            let gpuNs: UInt64
            if let now = reading.gpuTimeByPid[pid], let then = prior.gpuTimeByPid[pid], now >= then {
                gpuNs = now - then
            } else {
                gpuNs = 0
            }
            let gpuPct = clamp(100 * Double(gpuNs) / Double(wall))
            let name = reading.procName[pid]
                ?? reading.gpuNameByPid[pid]
                ?? netSnap.rows[pid]?.name
                ?? "pid \(pid)"
            let identity = reading.procKey[pid].map { (key: $0, started: reading.procStarted[pid] ?? 0) }
                ?? probe.processIdentity(pid).map { (key: $0.key, started: $0.started) }
            let key = identity?.key
            let started = identity?.started ?? 0
            let ppid = reading.procPPID[pid] ?? 0
            if let key {
                observations.append(
                    ProcessObservation(
                        key: key,
                        pid: pid,
                        started: started,
                        name: name,
                        cpu: cpuPct,
                        gpu: gpuPct,
                        net: processNet[pid] ?? 0
                    )
                )
            }
            if cpuPct == 0, gpuPct == 0, (processNet[pid] ?? 0) == 0 { continue }
            samples.append(
                ProcessSample(
                    pid: pid,
                    name: name,
                    cpu: cpuPct,
                    gpu: gpuPct,
                    net: processNet[pid] ?? 0,
                    key: key ?? Data(),
                    started: started,
                    ppid: ppid
                )
            )
        }
        let scaled = scaleGPU(samples, device: gpu)
        let scaledGPU = Dictionary(uniqueKeysWithValues: scaled.map { ($0.pid, $0.gpu) })
        for index in observations.indices {
            if let gpu = scaledGPU[observations[index].pid] {
                observations[index].gpu = gpu
            }
        }
        let loads = withAncestors(smoother.push(scaled), reading: reading)
        publishTree(reading: reading, smoothed: loads)
        let ranked = ProcessRanker.rows(loads)

        let dirHits = DirectoryRanker.rank(directoryWindow.observations)
        let totalDirBytes = directoryWindow.observations.reduce(UInt64(0)) { $0 + $1.bytes }
        let windowSeconds = max(directoryWindow.seconds, 1)
        let directories: [DirectoryDemand] = dirHits.map { hit in
            let share = totalDirBytes > 0 ? 100 * Double(hit.bytes) / Double(totalDirBytes) : 0
            return DirectoryDemand(
                path: hit.path,
                bytesPerSec: Double(hit.bytes) / windowSeconds,
                share: share,
                scattered: hit.scattered,
                hottestFile: hit.hottestFile
            )
        }

        previous = reading
        return Tick(
            ts: Date().timeIntervalSince1970,
            cpu: cpu,
            gpu: gpu,
            net: netPercent,
            disk: disk,
            netBytesPerSec: netBytes / seconds,
            diskBytesPerSec: diskBytes,
            linkMbps: reading.linkMbps,
            interfaceName: reading.netIface,
            diskDevice: reading.diskDevice,
            root: geteuid() == 0,
            processes: ranked,
            directories: directories,
            series: observations,
            directoryObservations: directoryWindow.observations,
            directoryWindowSeconds: windowSeconds,
            processLoads: loads
        )
    }

    /// Own load from this sweep, including processes that measured zero. Parents
    /// were discovered with the same read. The totals are rolled up once, here.
    private func publishTree(reading: RawReading, smoothed: [ProcessDemand]) {
        var byPid: [Int32: ProcessDemand] = [:]
        let pids = Set(reading.procPPID.keys).union(reading.procName.keys)
        for pid in pids where pid > 0 {
            let parent = reading.procPPID[pid] ?? 0
            byPid[pid] = ProcessDemand(
                pid: pid,
                name: reading.procName[pid] ?? "pid \(pid)",
                cpu: 0,
                gpu: 0,
                net: 0,
                score: 0,
                id: reading.procKey[pid] ?? Data(),
                ppid: parent > 0 && parent != pid ? parent : 0
            )
        }
        for row in smoothed where row.pid > 0 {
            var base = byPid[row.pid] ?? row
            base.cpu = row.cpu
            base.gpu = row.gpu
            base.net = row.net
            base.score = row.score
            base.ownCPU = row.cpu
            base.ownGPU = row.gpu
            base.ownNet = row.net
            if !row.id.isEmpty { base.id = row.id }
            if !row.name.isEmpty { base.name = row.name }
            if row.ppid > 0 { base.ppid = row.ppid }
            byPid[row.pid] = base
        }
        running.update(Array(byPid.values))
    }

    /// Idle parents stay in the stored set so a hot child still rolls up to the process that started it.
    private func withAncestors(_ loads: [ProcessDemand], reading: RawReading) -> [ProcessDemand] {
        var byPid: [Int32: ProcessDemand] = [:]
        for load in loads where load.pid > 0 {
            byPid[load.pid] = load
        }
        for load in loads where load.pid > 0 {
            var pid = load.ppid
            var steps = 0
            while pid > 0, steps < ProcessRanker.maxChain, byPid[pid] == nil {
                steps += 1
                let parent = reading.procPPID[pid] ?? 0
                let ppid = parent > 0 && parent != pid ? parent : 0
                byPid[pid] = ProcessDemand(
                    pid: pid,
                    name: reading.procName[pid] ?? "pid \(pid)",
                    cpu: 0,
                    gpu: 0,
                    net: 0,
                    score: 0,
                    id: reading.procKey[pid] ?? Data(),
                    ppid: ppid
                )
                pid = ppid
            }
        }
        return Array(byPid.values)
    }

    private func networkPercents(
        snap: (at: UInt64, rows: [Int32: (rx: UInt64, tx: UInt64, name: String)]),
        wifi: Bool,
        capacity: Double
    ) -> [Int32: Double] {
        guard previousNetAt > 0, snap.at > previousNetAt, capacity > 1 else {
            if snap.at > 0 {
                previousNetAt = snap.at
                previousNet = snap.rows.mapValues { ($0.rx, $0.tx) }
            }
            return [:]
        }
        let dt = Double(snap.at - previousNetAt) / 1e9
        guard dt > 0.2 else { return [:] }
        var out: [Int32: Double] = [:]
        for (pid, row) in snap.rows {
            let before = previousNet[pid]
            let rx = row.rx >= (before?.rx ?? row.rx) ? row.rx - (before?.rx ?? row.rx) : 0
            let tx = row.tx >= (before?.tx ?? row.tx) ? row.tx - (before?.tx ?? row.tx) : 0
            let used = wifi ? Double(rx + tx) : Double(max(rx, tx))
            let pct = clamp(100 * (used / dt) / capacity)
            if pct > 0 { out[pid] = pct }
        }
        previousNetAt = snap.at
        previousNet = snap.rows.mapValues { ($0.rx, $0.tx) }
        return out
    }

    /// Per-process GPU time is in the same unit as device utilization on Apple Silicon
    /// (about 1 second of accumulated time per second at 100%). If the sum overshoots
    /// the device reading, scale the processes back so the list cannot claim more GPU
    /// than the device is reporting.
    private func scaleGPU(_ samples: [ProcessSample], device: Double) -> [ProcessSample] {
        let sum = samples.reduce(0) { $0 + $1.gpu }
        guard sum > device + 5, sum > 0 else { return samples }
        let scale = device / sum
        return samples.map { sample in
            ProcessSample(
                pid: sample.pid,
                name: sample.name,
                cpu: sample.cpu,
                gpu: sample.gpu * scale,
                net: sample.net,
                key: sample.key,
                started: sample.started,
                ppid: sample.ppid
            )
        }
    }
}

private func clamp(_ value: Double) -> Double {
    min(100, max(0, value))
}

public final class Collector {
    public let store: Store
    private let sampler = Sampler()
    private let recordGate = NSLock()
    private var recording = true
    private var archive = ProcessArchive()
    private var occupancy: OccupancyTree?
    private let net = NettopCounters()
    private let dirs = DirectoryFeed()
    private var netPump: LinePump?
    private var fsPump: LinePump?
    private var thread: Thread?
    private var stopped = false

    public init(store: Store) {
        self.store = store
    }

    public func processTree() -> [ProcessNode] {
        sampler.processTree()
    }

    /// Directory totals are published here. The sample thread stamps I/O onto them.
    public func trackOccupancy(_ tree: OccupancyTree) {
        occupancy = tree
    }

    /// When false, the sweep still updates the in-memory tree and skips the database.
    public func setRecording(_ enabled: Bool) {
        recordGate.lock()
        recording = enabled
        recordGate.unlock()
    }

    private func isRecording() -> Bool {
        recordGate.lock()
        defer { recordGate.unlock() }
        return recording
    }

    public func start() {
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "loadmon-sample"
        thread.start()
        self.thread = thread
    }

    public func stop() {
        stopped = true
        setDetail(false)
        let running = thread
        thread = nil
        let deadline = Date().addingTimeInterval(3)
        while let running, running.isExecuting, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    /// Per-process network (and, as root, directory I/O) is expensive. Callers turn it
    /// on while the popover is open and off otherwise.
    public func setDetail(_ enabled: Bool) {
        if enabled {
            if netPump == nil { startNettop() }
            if fsPump == nil, geteuid() == 0 { startFsUsage() }
        } else {
            netPump?.stop()
            netPump = nil
            fsPump?.stop()
            fsPump = nil
        }
    }

    /// Two samples, one short gap apart, for a smoke check. The first sample only arms the deltas.
    public func sampleOnce() -> Tick? {
        setDetail(true)
        defer { stop() }
        _ = sampler.poll(net: net, dirs: dirs)
        // nettop needs two sealed snapshots before per-process network rates exist.
        Thread.sleep(forTimeInterval: 2.4)
        return sampler.poll(net: net, dirs: dirs)
    }

    private func startNettop() {
        let netPump = LinePump { [net] line in net.ingest(line: line) }
        do {
            try netPump.start(
                executable: "/usr/bin/nettop",
                arguments: ["-P", "-L", "0", "-x", "-c", "-s", "1", "-t", "external", "-J", "bytes_in,bytes_out", "-n"]
            )
            self.netPump = netPump
        } catch {
            fputs("loadmon: nettop: \(error)\n", stderr)
        }
    }

    private func startFsUsage() {
        let fsPump = LinePump { [dirs] line in dirs.ingest(line: line) }
        try? fsPump.start(
            executable: "/usr/bin/fs_usage",
            arguments: ["-w", "-f", "diskio", "-e", String(getpid())]
        )
        self.fsPump = fsPump
    }

    private func loop() {
        let period = UInt64(TimeScale.interval * 1_000_000_000)
        let slice = period / UInt64(max(1, Int(TimeScale.interval)))
        var gauges: [Double] = []
        while !stopped {
            let started = clock_gettime_nsec_np(CLOCK_MONOTONIC)
            if let tick = sampler.poll(net: net, dirs: dirs, gpuGauges: gauges) {
                occupancy?.attach(growth: tick.directoryObservations, windowSeconds: tick.directoryWindowSeconds)
                if isRecording() {
                    let series = archive.ingest(tick.series, at: tick.ts) { id, bucket in
                        store.chunk(id: id, bucket: bucket)
                    }
                    do {
                        try store.record(tick, series: series)
                    } catch {
                        fputs("loadmon: \(error)\n", stderr)
                    }
                }
            }
            gauges = []
            // One device-utilization read per second. The other counters integrate
            // across the whole period, so they are sampled once, at the end.
            var elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC) &- started
            while !stopped, elapsed + slice < period {
                usleep(useconds_t(slice / 1000))
                gauges.append(sampler.deviceUtilization())
                elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC) &- started
            }
            if !stopped, elapsed < period {
                usleep(useconds_t((period - elapsed) / 1000))
            }
        }
    }
}
