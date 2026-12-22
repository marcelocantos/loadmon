// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

/// Every default threshold and period of the daemon. Section 18 of docs/design.md.
public enum Defaults {
    public static let tickSeconds = 5.0
    public static let foldSeconds: Int64 = 60
    /// Minute folds are written to the database this many at a time, in one transaction.
    /// Writing every minute rewrote the same tail pages each time: 6.8 MiB an hour.
    public static let foldsPerWrite = 5
    public static let hourSeconds: Int64 = 3600
    public static let graphSeconds = TimeScale.distantAge
    public static let detailRequestSeconds = 10.0
    public static let detailNetPercent = 50.0
    /// No committed capture index for this many write batches means the writer is broken.
    public static let staleFolds: Int64 = 2
}

/// The system figures of the latest tick, and what they were measured on.
public struct SystemTick: Equatable, Sendable {
    public var sample: SysSample
    public var netBytesPerSec: Double
    public var diskBytesPerSec: Double
    public var linkMbps: Double
    public var interface: String
    public var diskDevice: String
    public var wifi: Bool
    var volumeMeasured = true
    var cpuMeasured = true
    var memoryMeasured = true
    var volumeBytes: UInt64 = 0
    /// Live only, for the menu bar and the popover's External Storage. History keeps the whole drive's `externalDiskUsed`.
    var externalVolume: DriveOccupancy.Volume?
}

/// Counter deltas survive a late sweep, but the shape of a burst within it is unknown.
/// Retain just the last such sample and its leaders, even after punctual sampling resumes.
struct LateSample: Sendable {
    let observedAt: Double
    let awakeSeconds: Double
    var loads: [String: WorkloadFold] = [:]
    var written: UInt64 = 0
    var cpuNs: UInt64 = 0
    var writer: (key: String, value: UInt64)?
    var busiest: (key: String, value: UInt64)?
    var largest: (key: String, value: UInt64)?

    init(_ tick: LedgerTick) {
        observedAt = tick.ts
        awakeSeconds = tick.elapsed
        for process in tick.processes where process.measured {
            let usage = process.usage
            let key = process.workload
            var load = loads[key] ?? WorkloadFold()
            load.writtenBytes &+= usage.writtenBytes
            load.cpuNs &+= usage.cpuNs &+ usage.reapedNs
            load.memBytes &+= usage.memBytes
            loads[key] = load
        }
        for key in tick.unread { loads[key]?.complete = false }
        for (key, load) in loads {
            written &+= load.writtenBytes
            cpuNs &+= load.cpuNs
            if load.writtenBytes > (writer?.value ?? 0) { writer = (key, load.writtenBytes) }
            if load.cpuNs > (busiest?.value ?? 0) { busiest = (key, load.cpuNs) }
            if !tick.unread.contains(key), load.memBytes > (largest?.value ?? 0) { largest = (key, load.memBytes) }
        }
    }
}

/// What API readers see. Replaced whole after each tick; never mutated.
public struct DaemonSnapshot: Sendable {
    public var started: Double
    public var installed: Date?
    public var tick: SystemTick?
    public var tickAt: Double?
    public var elapsed: Double
    public var ncpu: Int
    public var processes: [ProcID: LiveProcess]
    public var loads: [ProcessDemand]
    public var ranked: [ProcessDemand]
    public var tree: [ProcessNode]
    public var lastFoldAt: Double?
    public var lastFoldRows: Int
    /// Process rows written since start: what `selfcheck`'s write allowance scales with (🎯T5).
    public var processesRecorded = 0
    public var foldError: String?
    public var detail: Bool
    public var tickSeconds: Double = Defaults.tickSeconds
    public var foldSeconds: Int64 = Defaults.foldSeconds
    public var level: Level = .ok
    public var incidentsOpen = 0
    public var configError: String?
    /// Hints to Sentinel that went through, those dropped, and those `notify` withheld (🎯T91).
    public var hintsSent = 0
    public var hintsDropped = 0
    public var hintsSuppressed = 0
    /// True while the optional root probe (`loadmond`) answered the latest tick.
    public var rootProbe = false
    /// Whether the process list is blocked now, and the blocks that ended (🎯T31).
    public var processList = ProcessListHealth()
    /// `ok` while the health projection is publishing, `off` when it is not in use, or
    /// `failed: …` when it could not start or the listener stopped. HTTP keeps serving either way.
    public var healthPipe = "off"
    var lastLateSample: LateSample?
}

public struct DaemonOptions: Sendable {
    public var dataDirectory: String
    public var home: String
    public var development: Bool
    /// Unix socket for the optional root probe (`loadmond`), or nil to disable probing.
    public var probeSocket: String?

    public init(dataDirectory: String, home: String, development: Bool,
                probeSocket: String? = nil) {
        self.dataDirectory = dataDirectory
        self.home = home
        self.development = development
        self.probeSocket = probeSocket
    }

    public var databasePath: String {
        (dataDirectory as NSString).appendingPathComponent("loadmon.sqlite")
    }
}

/// One point of the in-memory graph history.
struct GraphPoint {
    var ts: Double
    var values: [Double]
    var elapsed: Double? = nil
}

/// The system sample nearest a moment: CPU and disk busy are percents, memory is a percent of RAM.
struct GraphInstant {
    var ts: Double
    var elapsed: Double
    var cpuPercent: Double
    var diskBusyPercent: Double
    var externalDiskBusyPercent: Double?
    var memPercent: Double
}

public enum GraphSeriesName {
    static let legacy = ["cpu", "gpu", "net", "disk_io", "mem", "disk_used"]
    public static let system = legacy + ["external_disk_io", "internal_disk_used", "external_disk_used"]
}

public final class Daemon: @unchecked Sendable {
    public let options: DaemonOptions
    public let database: Database
    public let configFile: ConfigFile
    public let detector: Detector
    /// Thread titles and links, read from T3 Code's files.
    public let t3: T3Store
    /// Space kept outside project trees (section 25).
    public let locations: LocationMonitor
    private let locationQueue = DispatchQueue(label: "com.marcelocantos.loadmon.locationfold", qos: .utility)
    /// From the config in a development run; the defaults otherwise. Read once at start.
    public let tickSeconds: Double
    public let foldSeconds: Int64
    private let ledger: Ledger
    private let kernelProbe = KernelProbe()
    private let probeClient: RootProbeClient?
    private let probe: ProbedProcessSource
    private let system: SystemProbe
    private let tree = RunningTree()
    private let net = NettopCounters()
    /// One `nettop -L 1` at a time (🎯T6): a 10 ms snapshot each tick while detail is wanted.
    /// The streaming `nettop -L 0` cost about 1.5 cores whatever its interval.
    private let netQueue = DispatchQueue(label: "com.marcelocantos.loadmon.nettop", qos: .utility)
    private var netPolling = false
    private let dbQueue: DispatchQueue
    /// The writer lock's descriptor. Kept as a raw fd so `stop` can close it and drop the flock
    /// before a successor starts; a FileHandle close left the lock held under load.
    private var writerFD: Int32 = -1
    private let ledgerLock = NSLock()
    private let stateLock = NSLock()
    private var published: DaemonSnapshot
    private var history: [GraphPoint] = []
    private var graphCache: (at: Double, columns: Int, series: [String: [Double?]])?
    private let systemCapture: CaptureLog
    private let workloadCapture: CaptureLog
    /// An epoch for monotonic bucket boundaries. Civil time is only a label.
    private var origin: (raw: UInt64, date: Double)?
    private var foldCount = 0
    private var captureError: String?
    /// Space to give back when the disk is full (`DiskReserve`).
    let reserve: DiskReserve
    private var workloadIndexError: String?
    private var pendingHourlyAt: Int64?
    private var currentMinute: Int64?
    /// The history roots last recorded with `Database.syncHistoryRoots`; nil before the first fold.
    private var syncedHistoryRoots: [String]?
    private var currentHour: Int64?
    private var detailRequestedAt = 0.0
    private var previous: SystemReading?
    /// The reading's clock at the last tick the ledger took; it differs from `previous` after
    /// ticks the process list was blocked for.
    private var ledgerMono: UInt64?
    // Match the free-space and CPU deltas to the same two successful process sweeps.
    private var ledgerVolume: UInt64?
    private var ledgerCPU: (busy: UInt32, total: UInt32)?
    /// The last free-space reading and usage, carried into samples whose probe failed.
    private var lastVolumeReading: VolumeSpace?
    /// Bounds the process reads (🎯T31). The sampler thread alone uses it.
    let processWatch = ProcessListWatch()
    private var previousCPU: (busy: UInt32, total: UInt32)?
    private var thread: Thread?
    private var driveOccupancyTimer: DispatchSourceTimer?
    private var driveOccupancy = DriveOccupancy()
    private var stopping = false
    private var volumeTotal: UInt64 = 0
    private let resolver: ProjectResolver
    static let seededKey = "profiles_seeded_until"

    /// `startedAt` is the wall clock at start, which decides how much stored history is seeded;
    /// tests that restart a daemon at a made-up time pass it.
    public init(options: DaemonOptions, startedAt: Double? = nil) throws {
        self.options = options
        try FileManager.default.createDirectory(atPath: options.dataDirectory, withIntermediateDirectories: true)
        let leasePath = options.databasePath + ".writer.lock"
        let fd = open(leasePath, O_RDWR | O_CREAT | O_CLOEXEC | O_NOFOLLOW, mode_t(S_IRUSR | S_IWUSR))
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else {
            Darwin.close(fd)
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        writerFD = fd
        var writerReady = false
        var openedDatabase: Database?
        defer {
            if !writerReady {
                openedDatabase?.close()
                flock(fd, LOCK_UN)
                Darwin.close(fd)
            }
        }
        let opened = try Database(path: options.databasePath)
        openedDatabase = opened
        database = opened
        configFile = ConfigFile(path: (options.dataDirectory as NSString).appendingPathComponent("config.json"),
                                development: options.development, home: options.home)
        let config = configFile.config
        tickSeconds = config.tickSeconds
        foldSeconds = config.foldSeconds
        systemCapture = try CaptureLog(path: options.databasePath + ".system-capture",
                                       committed: UInt64(database.meta("capture_system") ?? "") ?? 0)
        workloadCapture = try CaptureLog(path: options.databasePath + ".workload-capture",
                                         committed: UInt64(database.meta("capture_workload") ?? "") ?? 0)
        let recoveredSystem = systemCapture.records()
        if let last = recoveredSystem.last {
            _ = try database.indexSystemCapture(recoveredSystem)
            systemCapture.didIndex(through: last.sequence)
        }
        let recoveredWorkload = workloadCapture.records()
        var replayError: String?
        if let last = recoveredWorkload.last {
            do {
                _ = try database.indexWorkloadCapture(recoveredWorkload)
                workloadCapture.didIndex(through: last.sequence)
            } catch {
                replayError = String(describing: error)
                fputs("loadmon: workload replay: \(error)\n", stderr)
            }
        }
        var seed = try database.seed()
        if replayError != nil {
            // Keep IDs allocated by unindexed folds reserved across a restart.
            var openByID = Dictionary(uniqueKeysWithValues: seed.openProcs.map { ($0.value, $0.key) })
            for record in recoveredWorkload {
                let batch = try FoldBatch(capture: record.payload)
                for workload in batch.workloads {
                    seed.workloads[workload.key] = workload.id
                    seed.nextWorkloadID = max(seed.nextWorkloadID, workload.id + 1)
                }
                for proc in batch.procs {
                    openByID[proc.id] = proc.proc
                    seed.nextProcID = max(seed.nextProcID, proc.id + 1)
                }
                for ended in batch.ended { openByID.removeValue(forKey: ended.id) }
            }
            seed.openProcs = Dictionary(uniqueKeysWithValues: openByID.map { ($0.value, $0.key) })
        }
        workloadIndexError = replayError
        ledger = Ledger(seed: seed, config: config.attribution)
        let client = options.probeSocket.map { RootProbeClient(socketPath: $0) }
        probeClient = client
        probe = ProbedProcessSource(local: kernelProbe, client: client)
        let now = startedAt ?? Date().timeIntervalSince1970
        let database = self.database
        let dbQueue = DispatchQueue(label: "com.marcelocantos.loadmon.db")
        self.dbQueue = dbQueue
        let reserve = DiskReserve(directory: options.dataDirectory)
        self.reserve = reserve
        reserve.maintain(free: HostProbe.volume(options.home)?.freeBytes ?? 0)
        let unsaved = UnsavedIncidents()
        let system = SystemProbe()
        self.system = system
        // Profiles (section 24): seeded once from the stored minutes, then learned live.
        let resolver = ProjectResolver(home: options.home)
        self.resolver = resolver
        if database.meta(Daemon.seededKey) == nil {
            let until = Int64(now)
            try database.insertRuns(Daemon.seedRuns(database, resolver: resolver, until: until, config: config))
            try database.setMeta(Daemon.seededKey, String(until))
        }
        let locations = LocationMonitor(
            configFile: configFile, home: options.home, dataDirectory: options.dataDirectory, resolver: resolver,
            load: { key in database.meta(key) },
            save: { key, value in
                dbQueue.async {
                    do {
                        try database.setMeta(key, value)
                    } catch {
                        fputs("loadmon: locations: \(error)\n", stderr)
                    }
                }
            }
        )
        self.locations = locations
        let t3 = T3Store(directory: config.t3State)
        self.t3 = t3
        let unloadable = database.unloadableIncidentIDs()
        if !unloadable.isEmpty {
            fputs("loadmon: skipped \(unloadable.count) stored incident rows that cannot load (ids \(unloadable.map(String.init).joined(separator: ", "))); they stay in the database\n", stderr)
        }
        detector = Detector(
            configFile: configFile, development: options.development, home: options.home,
            ncpu: system.ncpu, ramBytes: ProcessInfo.processInfo.physicalMemory,
            tickSeconds: config.tickSeconds, stored: try database.loadIncidents(),
            runs: database.loadRuns(perProject: config.profiles.historyRuns), resolver: resolver,
            measure: { project in ProjectSize.bytes(project, resolver: resolver, extra: locations.projectRoots(project)) },
            persistRuns: { runs in
                dbQueue.async {
                    do {
                        try database.insertRuns(runs)
                    } catch {
                        fputs("loadmon: runs: \(error)\n", stderr)
                    }
                }
            },
            locationAlerts: { locations.alerts() },
            t3: t3,
            persistTimed: { incidents, events, timing, fold in
                dbQueue.async {
                    // What could not be committed stays queued, in order, and goes first with the
                    // next step: "database or disk is full in COMMIT" lost the incident store's
                    // record of the 17 Dec 2026 disk. A full disk gives back the reserve first.
                    unsaved.add(incidents, events, timing, fold)
                    unsaved.flush { rows, rowEvents, rowTiming, rowFold in
                        while true {
                            do {
                                try database.saveIncidents(rows, events: rowEvents, timing: rowTiming, fold: rowFold)
                                return true
                            } catch {
                                if DiskReserve.isFull(error), reserve.release() {
                                    fputs("loadmon: disk full; released the reserve and retrying the incident store\n", stderr)
                                    continue
                                }
                                fputs("loadmon: incidents: \(error)\n", stderr)
                                return false
                            }
                        }
                    }
                }
            }
        )
        detector.diskAlarmFired = { tier, free in
            let record = "{\"tier\":\(tier),\"free_bytes\":\(free),\"ts\":\(Int64(Date().timeIntervalSince1970))}"
            dbQueue.async {
                while true {
                    do {
                        try database.setMeta("disk_alarm", record)
                        return
                    } catch {
                        if DiskReserve.isFull(error), reserve.release() { continue }
                        fputs("loadmon: cannot record the disk alarm: \(error)\n", stderr)
                        return
                    }
                }
            }
        }
        if let saved = database.meta("incident_timing") {
            do {
                detector.restoreTiming(try JSONDecoder().decode(Detector.Timing.self, from: Data(saved.utf8)))
                detector.restoreFolds(try database.incidentFolds())
            } catch {
                fputs("loadmon: cannot restore incident timers: \(error)\n", stderr)
            }
        } else if let imported = detector.importReleaseTiming(at: now) {
            // Pin the ages even if we stop again before the first sample.
            try database.saveIncidents([], events: [], timing: imported)
        }
        published = DaemonSnapshot(
            started: now,
            installed: Daemon.installTime(),
            tick: nil,
            tickAt: nil,
            elapsed: config.tickSeconds,
            ncpu: system.ncpu,
            processes: [:],
            loads: [],
            ranked: [],
            tree: [],
            lastFoldAt: nil,
            lastFoldRows: 0,
            foldError: replayError,
            detail: false,
            tickSeconds: config.tickSeconds,
            foldSeconds: config.foldSeconds,
            incidentsOpen: detector.openCount,
            configError: configFile.error
        )
        volumeTotal = HostProbe.volume(options.home)?.totalBytes ?? 0
        detector.setDiskCapacity(volumeTotal)
        refreshRunawayBaselines(now: now)
        seedRunawayHistory(now: now)
        let since = Int64(now - Defaults.graphSeconds)
        let recent = database.recentSamples(since: since)
        history = recent.map { sample in
            GraphPoint(ts: Double(sample.ts), values: Daemon.graphValues(sample, total: volumeTotal))
        }
        // The detector is seeded with what 0.14.0 seeded (🎯T76, the seventh review): the rows
        // of the last `longestWindow` by the clock, and of those only the ones with a disk
        // reading, because 0.14.0 stored no row for a sample whose probe failed. Seeding more is
        // a level, or a covered CPU window, the release would not have had after a restart.
        // One difference is kept: a zero that was read is a reading. 0.14.0 stored zero for it
        // and read it back as none.
        let ruleHorizon = now - config.rules.longestWindow
        let read = recent.last { $0.diskMeasured && ($0.diskFreeBytes > 0 || $0.zeroIsReading) }
        detector.seed(recent.filter { Double($0.ts) >= ruleHorizon && $0.diskMeasured }.map { sample in
            SysPoint(ts: Double(sample.ts), cpu: sample.cpu, mem: sample.mem, memPressure: sample.memPressure,
                     swapBytes: sample.swapBytes, diskFreeBytes: sample.diskFreeBytes,
                     diskMeasured: sample.diskFreeBytes > 0 || sample.zeroIsReading)
        }, lastRead: read.map { Double($0.ts) })
        // The reading a failed probe's row is stored with carries over from the last run, for
        // the graphs.
        if let read {
            let used = volumeTotal > read.diskFreeBytes ? 100 * Double(volumeTotal - read.diskFreeBytes) / Double(volumeTotal) : 0
            lastVolumeReading = VolumeSpace(freeBytes: read.diskFreeBytes, totalBytes: volumeTotal, usedPercent: used)
        }
        writerReady = true
    }

    /// Rebuild per-name runaway baselines from the stored lookback. Called at start
    /// and after each hourly rollup, matching `Detector.seedRunawayBaselines`.
    private func refreshRunawayBaselines(now: Double) {
        let until = Int64(now)
        let lookback = max(configFile.config.rules.memRunawayBaselineSeconds, MemRunawayRule.baselineLookbackSeconds)
        let from = until - Int64(lookback)
        detector.seedRunawayBaselines(database.hourlyFootprintsByName(from: from, to: until))
        detector.seedRunawayTypicals(database.runawayInstanceTypicals(from: from, to: until),
                                     leaked: database.runawayLeakedProcessIDs())
    }

    /// Restore the last rise-window of minute footprints so a restart does not
    /// close a leak that is still above its baseline.
    private func seedRunawayHistory(now: Double) {
        let rise = configFile.config.rules.memRunawayRiseSeconds
        let until = Int64(now) + 60
        let from = Int64(now - max(rise, configFile.config.rules.memRunawayHoldSeconds) - 120)
        let history = database.recentProcFootprints(from: from, to: until)
        var held: [String: Double] = [:]
        let holdBytes = UInt64(configFile.config.rules.memRunawayHoldGiB * MemRunaway.gib)
        for (id, series) in history {
            var seconds = 0.0
            var previous: Double?
            for point in series {
                if holdBytes > 0, point.bytes >= holdBytes {
                    seconds += previous.map { min(60, max(0, point.ts - $0)) } ?? 0
                } else {
                    seconds = 0
                }
                previous = point.ts
            }
            if seconds > 0 { held[id] = seconds }
        }
        detector.seedRunawayHistory(history, held: held)
        let hourlyFrom = Int64(now - MemRunawayRule.hourlyKeepSeconds)
        detector.seedRunawayHourly(database.hourlyMinFootprints(from: hourlyFrom, to: until))
        detector.seedRunawayLeaked(database.runawayLeakedProcessIDs())
    }

    /// Records when collection of each history root began, once per configuration change.
    private func syncHistoryRoots() {
        let roots = configFile.config.executableHistoryRoots
        guard roots != syncedHistoryRoots else { return }
        syncedHistoryRoots = roots
        ledgerLock.lock()
        ledger.historyRoots = roots
        ledgerLock.unlock()
        try? database.syncHistoryRoots(roots, now: Int64(Date().timeIntervalSince1970))
    }

    public func start() {
        syncHistoryRoots()
        // Disk Arbitration can wait on devices. Keep its reads off the sampler.
        let timer = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "loadmon-drive-occupancy", qos: .utility))
        timer.schedule(deadline: .now(), repeating: .seconds(60), leeway: .seconds(5))
        timer.setEventHandler { [weak self] in
            guard let self else { return }
            let measured = DriveOccupancy.measure(home: self.options.home)
            self.stateLock.lock()
            self.driveOccupancy = measured
            self.stateLock.unlock()
        }
        timer.activate()
        driveOccupancyTimer = timer
        dbQueue.async { [database] in
            do {
                try database.hourly(now: Int64(Date().timeIntervalSince1970))
            } catch {
                fputs("loadmon: hourly: \(error)\n", stderr)
            }
        }
        let thread = Thread { [weak self] in self?.loop() }
        thread.name = "loadmon-sample"
        // The tick is cheap (milliseconds) and is the measurement itself, so it must keep its
        // period when the host is saturated, which is when it matters most. At utility QoS it
        // lost to the default-QoS emulators and builds it measures and missed minutes of ticks
        // at a load average of 500 (2026-12-14). Walks and the census stay at utility.
        thread.qualityOfService = .userInitiated
        thread.start()
        self.thread = thread
    }

    /// Writes what is buffered and closes the database. Called on SIGTERM.
    public func stop() {
        driveOccupancyTimer?.cancel()
        stateLock.lock()
        stopping = true
        stateLock.unlock()
        probeClient?.disconnect()
        let deadline = Date().addingTimeInterval(3)
        while let thread, thread.isExecuting, Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
        }
        ledgerLock.lock()
        if let minute = currentMinute {
            appendCapture(ledger.fold(minute: minute, historyRoots: configFile.config.executableHistoryRoots)
                .capturePayload(), to: workloadCapture)
        }
        ledgerLock.unlock()
        locations.saveState()
        let failure = captureError
        dbQueue.sync {
            indexCaptured(includeWorkloads: true, captureFailure: failure)
            database.close()
            // Close the lease's descriptor now, so its flock is gone when stop returns; releasing
            // the handle left that to deallocation, and a successor started at once could find the
            // lock still held (EAGAIN).
            if writerFD >= 0 {
                flock(writerFD, LOCK_UN)
                Darwin.close(writerFD)
                writerFD = -1
            }
        }
    }

    public func snapshot() -> DaemonSnapshot {
        stateLock.lock()
        var snap = published
        stateLock.unlock()
        let counts = detector.hintCounts
        snap.hintsSent = counts.sent
        snap.hintsDropped = counts.dropped
        snap.hintsSuppressed = counts.suppressed
        return snap
    }

    /// Records whether the health projection is publishing. A failure stays on `/v1/health`.
    public func noteHealthPipe(_ state: String) {
        stateLock.lock()
        published.healthPipe = state
        stateLock.unlock()
    }

    /// The popover is open: keep the per-process network stream running.
    public func requestDetail() {
        stateLock.lock()
        detailRequestedAt = Date().timeIntervalSince1970
        stateLock.unlock()
    }

    public func ring(_ id: ProcID) -> [RingPoint] {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.ring(id)
    }

    // MARK: Workloads

    public func workloadTotals(since: Double, until: Double = .infinity) -> [WorkloadTotals] {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.workloadTotals(since: since, until: until)
    }

    public func processTotals(workload: String?, since: Double, until: Double = .infinity) -> [ProcessTotals] {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.processTotals(workload: workload, since: since, until: until)
    }

    public func workloadView(_ key: String) -> WorkloadView? {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.workloadView(key)
    }

    public func workloadRing(_ key: String) -> [WorkloadPoint] {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.workloadRing(key)
    }

    public typealias StoredTotals = [(key: String, kind: String, rule: Int, title: String, cpuMs: Int64, peak: Int64, memMB: Int64,
                                      readKB: Int64, writtenKB: Int64, gpuMs: Int64, netKB: Int64, procs: Int64)]
    private let storedLock = NSLock()
    private var storedCache: (from: Int64, to: Int64, rows: StoredTotals)?

    /// Workload totals from rows stored before this daemon started (🎯T7.1). Those rows do not
    /// change, so one query serves every request until the window's start moves to the next fold.
    public func storedWorkloadTotals(from: Double, to: Double) -> StoredTotals {
        let fold = Double(foldSeconds)
        let key = (from: Int64((from / fold).rounded(.down) * fold), to: Int64(to))
        storedLock.lock()
        if let hit = storedCache, hit.from == key.from, hit.to == key.to {
            storedLock.unlock()
            return hit.rows
        }
        storedLock.unlock()
        let rows = database.workloadTotals(from: key.from, to: key.to)
        storedLock.lock()
        storedCache = (key.from, key.to, rows)
        storedLock.unlock()
        return rows
    }

    public struct PathUser: Sendable {
        public var pid: Int32
        public var name: String
        public var workload: String
        public var cwd: String?
        public var exe: String
        public var cwdMatch: Bool
        public var exeMatch: Bool
    }

    /// The live processes whose working directory or executable lies under `path` (🎯T7.7). The
    /// cwd is read from the kernel now, not from the ledger's last read; `unreadable` counts
    /// processes whose cwd the kernel would not give (another user's, or gone).
    public func pathUsers(_ path: String) -> (users: [PathUser], checked: Int, unreadable: Int) {
        ledgerLock.lock()
        let live = ledger.liveProcesses()
        ledgerLock.unlock()
        let root = path.hasSuffix("/") && path.count > 1 ? String(path.dropLast()) : path
        func under(_ candidate: String) -> Bool { !candidate.isEmpty && CandidateRoot.covers(root, candidate) }
        var users: [PathUser] = []
        var unreadable = 0
        for process in live {
            let cwd = probe.cwd(process.pid)
            if cwd == nil { unreadable += 1 }
            let cwdMatch = cwd.map(under) ?? false
            let exeMatch = under(process.exe)
            guard cwdMatch || exeMatch else { continue }
            users.append(PathUser(pid: process.pid, name: process.name, workload: process.workload, cwd: cwd, exe: process.exe,
                                  cwdMatch: cwdMatch, exeMatch: exeMatch))
        }
        return (users.sorted { $0.pid < $1.pid }, live.count, unreadable)
    }

    /// The workload of `pid`. A pid the ledger has not seen yet is read from the kernel before
    /// the ledger lock is taken (🎯T31), and not at all while the process list is blocked. It
    /// reads through the plain kernel probe: the root probe's caches belong to the sampler.
    public func resolve(pid: Int32) -> String? {
        ledgerLock.lock()
        let known = ledger.workloadKey(pid: pid)
        ledgerLock.unlock()
        if let known { return known }
        // Only the process and its ancestors are needed, read one pid at a time: the whole list
        // (kern.proc.all) is what blocks on a loaded host, so a new process still resolves then.
        var chain: [KernelProc] = []
        var facts: [Int32: ProcFacts] = [:]
        var next = pid
        while chain.count < LedgerLimits.maxChain, facts[next] == nil, let proc = KernelProbe.kinfo(next) {
            chain.append(proc)
            facts[proc.pid] = kernelProbe.facts(proc)
            guard proc.ppid > 0, proc.ppid != proc.pid else { break }
            next = proc.ppid
        }
        guard !chain.isEmpty else { return nil }
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.resolve(pid: pid, source: GatheredSource(procs: chain, facts: facts))
    }

    /// The workload and last-read working directory of every live process (🎯T46): what a
    /// directory is matched against to find the workload that works in it.
    func liveProcessDirectories() -> [(workload: String, cwd: String)] {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.liveProcesses().compactMap { $0.cwd.isEmpty ? nil : ($0.workload, $0.cwd) }
    }

    /// The pid, workload and last-read working directory of every live process: what a growing
    /// directory is linked to (section 16.5).
    func liveProcessCwds() -> [(pid: Int32, workload: String, cwd: String)] {
        ledgerLock.lock()
        defer { ledgerLock.unlock() }
        return ledger.liveProcesses().map { ($0.pid, $0.workload, $0.cwd) }
    }

    /// The processes connected to any of the Unix sockets `paths` right now, each with its workload (🎯T46).
    /// Read from the kernel, not the ledger: a `docker` command can be gone before the next tick.
    /// Only docker CLI processes are looked at (`DockerSocketClients.launchers`), which also keeps the
    /// scan to a handful of processes. Nothing is read while the process list is blocked (🎯T31),
    /// so a launch then is attributed to no one.
    func socketClients(of paths: Set<String>) -> [(pid: Int32, workload: String?)] {
        stateLock.lock()
        let blocked = published.processList.blockedSince != nil
        stateLock.unlock()
        guard !blocked, let listed = kernelProbe.list() else { return [] }
        let candidates = DockerSocketClients.launchers(in: listed, ownPid: getpid())
        return DockerSocketClients.connected(to: paths, among: candidates).map { ($0, resolve(pid: $0)) }
    }

    /// The history sample nearest `at`, when that sample is inside the last `within` seconds and
    /// within one tick of `at`. Workload rings keep the same hour, so a culprits scrub can follow it.
    func graphSample(nearest at: Double, now: Double, within: Double) -> GraphInstant? {
        stateLock.lock()
        defer { stateLock.unlock() }
        let earliest = now - within
        guard at >= earliest - tickSeconds, at <= now + tickSeconds, !history.isEmpty else { return nil }
        var low = 0
        var high = history.count
        while low < high {
            let mid = (low + high) / 2
            if history[mid].ts < at { low = mid + 1 } else { high = mid }
        }
        var best = low < history.count ? history[low] : history[history.count - 1]
        if low > 0 {
            let previous = history[low - 1]
            if abs(previous.ts - at) < abs(best.ts - at) { best = previous }
        }
        guard best.ts >= earliest, best.ts <= now + tickSeconds, abs(best.ts - at) <= tickSeconds,
              best.values.count >= 5 else { return nil }
        let elapsed = best.elapsed ?? tickSeconds
        guard elapsed > 0 else { return nil }
        return GraphInstant(ts: best.ts, elapsed: elapsed, cpuPercent: best.values[0],
                            diskBusyPercent: best.values[3],
                            externalDiskBusyPercent: best.values.count > 6 && !best.values[6].isNaN ? best.values[6] : nil,
                            memPercent: best.values[4])
    }

    /// System CPU (core-seconds) and memory (byte-seconds) over the in-memory history since `since`.
    public func systemTotals(since: Double) -> (coreSeconds: Double, memByteSeconds: Double, seconds: Double) {
        stateLock.lock()
        defer { stateLock.unlock() }
        let ncpu = Double(system.ncpu)
        let ram = Double(ProcessInfo.processInfo.physicalMemory)
        var cores = 0.0
        var mem = 0.0
        var seconds = 0.0
        var previous: Double?
        for point in history where point.ts > since {
            let step = point.elapsed.map { min($0, point.ts - since) }
                ?? previous.map { min(point.ts - $0, 3 * tickSeconds) } ?? tickSeconds
            previous = point.ts
            cores += point.values[0] / 100 * ncpu * step
            mem += point.values[4] / 100 * ram * step
            seconds += step
        }
        return (cores, mem, seconds)
    }

    public var ncpu: Int { system.ncpu }

    public func selfUsage() -> ProcUsage? {
        kernelProbe.usage(getpid())
    }

    public func selfLogicalWrites() -> UInt64? {
        kernelProbe.logicalWrites(getpid())
    }

    /// System series on the log time axis, oldest column first. Nil where there is no data.
    public func graph(columns: Int) -> [String: [Double?]] {
        stateLock.lock()
        defer { stateLock.unlock() }
        let at = published.tickAt ?? 0
        if let cache = graphCache, cache.at == at, cache.columns == columns { return cache.series }
        let now = at > 0 ? at : Date().timeIntervalSince1970
        let binned = Daemon.bin(history, now: now, columns: columns, series: GraphSeriesName.system.count)
        var out: [String: [Double?]] = [:]
        for (index, name) in GraphSeriesName.system.enumerated() {
            out[name] = binned.map { bin in
                guard let value = bin?[index], value.isFinite else { return nil }
                return value
            }
        }
        graphCache = (at, columns, out)
        return out
    }

    /// One process on the log time axis: stored minute rows, then its ring for the last hour.
    /// `hourOnly` skips the database, for sparklines. Series: cpu (percent of all cores),
    /// gpu, net (not recorded per process yet, so empty), disk_io (empty), mem (percent of RAM).
    public func processGraph(_ id: ProcID, columns: Int, hourOnly: Bool) -> [String: [Double?]] {
        let snap = snapshot()
        let now = snap.tickAt ?? Date().timeIntervalSince1970
        let ncpu = Double(snap.ncpu)
        let ram = Double(ProcessInfo.processInfo.physicalMemory)
        ledgerLock.lock()
        let ring = ledger.ring(id)
        let live = ledger.isLive(id)
        let dbID = ledger.dbID(id)
        ledgerLock.unlock()

        var points: [GraphPoint] = []
        let ringStart = ring.first?.ts ?? now
        if !hourOnly, let stored = dbID ?? database.storedProc(id)?.dbID {
            let from = Int64(now - Defaults.graphSeconds)
            let rows = database.procSeries(dbID: stored, from: from, to: Int64(ringStart) - foldSeconds,
                                           hourly: false, limit: 20_000)
            let minute = Double(foldSeconds)
            for row in rows {
                let cpu = clamp(100 * Double(row.cpuMs + row.reapedMs) / 1000 / minute / ncpu)
                let gpu = clamp(100 * Double(row.gpuMs) / 1000 / minute)
                let mem = ram > 0 ? clamp(100 * Double(row.memMB << 20) / ram) : 0
                points.append(GraphPoint(ts: Double(row.ts) + minute, values: [cpu, gpu, 0, 0, mem, 0], elapsed: minute))
            }
        }
        // The ring is sparse: a tick with nothing moving is absent. Fill those ticks with zero
        // CPU and the last known memory, so a quiet stretch reads as quiet, not as missing.
        let step = tickSeconds
        var lastMem = 0.0
        var cursor: Double?
        func fill(until ts: Double) {
            guard var at = cursor else { return }
            while at + step < ts - step / 2 {
                at += step
                points.append(GraphPoint(ts: at, values: [0, 0, 0, 0, lastMem, 0], elapsed: step))
            }
        }
        for point in ring {
            fill(until: point.ts - point.elapsed + step)
            let usage = point.usage
            let tickNs = point.elapsed * 1e9
            let cpu = clamp(100 * Double(usage.cpuNs &+ usage.reapedNs) / tickNs / ncpu)
            let gpu = clamp(100 * Double(usage.gpuNs) / tickNs)
            lastMem = ram > 0 ? clamp(100 * Double(usage.memBytes) / ram) : 0
            points.append(GraphPoint(ts: point.ts, values: [cpu, gpu, 0, 0, lastMem, 0], elapsed: point.elapsed))
            cursor = point.ts
        }
        if live { fill(until: now + step) }

        let binned = Daemon.bin(points, now: now, columns: columns, series: GraphSeriesName.legacy.count)
        var out: [String: [Double?]] = [:]
        for (index, name) in GraphSeriesName.legacy.enumerated() where name != "disk_used" {
            out[name] = binned.map { $0?[index] }
        }
        return out
    }

    // MARK: Loop

    private func isStopping() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return stopping
    }

    private func loop() {
        let period = UInt64(tickSeconds * 1_000_000_000)
        let slice: UInt64 = 1_000_000_000
        var gauges: [Double] = []
        while !isStopping() {
            let started = clock_gettime_nsec_np(CLOCK_MONOTONIC)
            autoreleasepool {
                let reading = system.readSystem()
                tick(reading: reading, now: Date().timeIntervalSince1970, gauges: gauges, source: probe)
            }
            gauges = []
            var elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC) &- started
            while !isStopping(), elapsed + slice < period {
                usleep(useconds_t(slice / 1000))
                gauges.append(system.deviceUtilization())
                elapsed = clock_gettime_nsec_np(CLOCK_MONOTONIC) &- started
            }
            if !isStopping(), elapsed < period {
                usleep(useconds_t((period - elapsed) / 1000))
            }
        }
    }

    func tick(reading: SystemReading, now: Double, gauges: [Double] = [], source: ProcessSource,
              readVolume: (String) -> VolumeSpace? = HostProbe.volume) {
        guard let prior = previous else {
            let listing = listProcesses(now: now, source: source)
            stateLock.lock()
            published.processList = processWatch.health
            stateLock.unlock()
            guard case .listed(let gathered) = listing else { return }
            ledgerLock.lock()
            let baseline = ledger.tick(now: now, elapsed: tickSeconds, source: gathered, gpu: reading.gpuTimeByPid, net: nil)
            ledgerLock.unlock()
            if baseline != nil {
                origin = reading.continuous.map { ($0, now) }
                previous = reading
                ledgerMono = reading.mono
                if reading.cpuMeasured {
                    previousCPU = (reading.cpuBusy, reading.cpuTotal)
                    ledgerCPU = previousCPU
                }
            }
            return
        }
        // Continuous time includes sleep, uptime excludes it. Neither follows calendar
        // adjustments. Older replay fixtures supply a continuous date directly.
        let boundary: Double
        if let raw = reading.continuous, let origin {
            boundary = origin.date + Double(raw - origin.raw) / 1e9
        } else {
            boundary = now
        }
        let awakeNs = reading.mono > prior.mono ? reading.mono &- prior.mono : 0
        guard awakeNs >= 200_000_000 else { return }
        let seconds = Double(awakeNs) / 1e9
        // A tick this late while awake is a starved sampler, not a sleep (the monotonic clock does
        // not run asleep): leave a row, so a hole in `sys_5s` says why (item 2.3).
        if seconds > 3 * tickSeconds {
            let database = self.database
            let at = Int64(now)
            dbQueue.async { try? database.recordSampleGap(ts: at, seconds: seconds) }
        }
        // The process reads run on their own thread, outside the ledger lock, and a tick waits
        // for them only so long (🎯T31). While they are blocked the system is still sampled.
        let listing = listProcesses(now: now, source: source)
        if case .failed = listing { return }
        let ledgerStart = ledgerMono ?? prior.mono
        let ledgerSeconds = Double(reading.mono > ledgerStart ? reading.mono &- ledgerStart : awakeNs) / 1e9

        var cpu = 0.0
        var cpuMeasured = false
        if reading.cpuMeasured, let previousCPU {
            let busy = reading.cpuBusy &- previousCPU.busy
            let total = reading.cpuTotal &- previousCPU.total
            if total != 0 {
                cpu = clamp(100 * Double(busy) / Double(total))
                cpuMeasured = true
            }
        }
        let allGauges = [reading.gpuDevice] + gauges
        let gpu = clamp(allGauges.reduce(0, +) / Double(allGauges.count))
        var netBytes = 0.0
        if !reading.netIface.isEmpty, reading.netIface == prior.netIface {
            let rx = Double(Ledger.rise(reading.netRx, from: prior.netRx))
            let tx = Double(Ledger.rise(reading.netTx, from: prior.netTx))
            netBytes = reading.wifi ? rx + tx : max(rx, tx)
        }
        let capacity = reading.linkMbps * 1_000_000 / 8
        let netPercent = capacity > 1 ? clamp(100 * (netBytes / seconds) / capacity) : 0
        var diskIO = 0.0
        var diskBytes: UInt64 = 0
        if reading.diskDevice == prior.diskDevice, !reading.diskDevice.isEmpty,
           reading.diskReadTime >= prior.diskReadTime, reading.diskWriteTime >= prior.diskWriteTime {
            let service = (reading.diskReadTime - prior.diskReadTime) + (reading.diskWriteTime - prior.diskWriteTime)
            diskIO = clamp(100 * Double(service) / Double(awakeNs))
            diskBytes = Ledger.rise(reading.diskReadBytes, from: prior.diskReadBytes)
                &+ Ledger.rise(reading.diskWriteBytes, from: prior.diskWriteBytes)
        }
        let memory = HostProbe.memory()
        let volume = readVolume(options.home)
        if let volume {
            volumeTotal = volume.totalBytes
            detector.setDiskCapacity(volume.totalBytes)
            reserve.maintain(free: volume.freeBytes)
        }
        let carried = lastVolumeReading
        if let volume { lastVolumeReading = volume }

        let detail = updateDetail(now: now, netPercent: netPercent)
        var netByPid: [Int32: UInt64]?
        if detail {
            let snap = net.snapshot()
            if snap.at > 0 { netByPid = snap.rows.mapValues { $0.rx &+ $0.tx } }
        }

        let startVolume = ledgerVolume
        let startCPU = ledgerCPU
        var result: LedgerTick?
        if case .listed(let gathered) = listing {
            ledgerLock.lock()
            guard let ticked = ledger.tick(now: now, elapsed: ledgerSeconds, source: gathered, gpu: reading.gpuTimeByPid,
                                           net: netByPid, minuteAt: boundary) else {
                ledgerLock.unlock()
                return
            }
            result = ticked
            let ram = Double(ProcessInfo.processInfo.physicalMemory)
            ledger.recordSystem(cpuNs: UInt64(cpu / 100 * Double(system.ncpu) * seconds * 1e9),
                                memBytes: UInt64(memory.usedPercent / 100 * ram), elapsed: seconds, minuteAt: boundary)
            ledgerLock.unlock()
            ledgerMono = reading.mono
            ledgerVolume = volume?.freeBytes
            ledgerCPU = reading.cpuMeasured ? (reading.cpuBusy, reading.cpuTotal) : nil
            if gathered.misses > 0 {
                fputs("loadmon: \(gathered.misses) process facts were read under the ledger lock\n", stderr)
            }
        }
        if currentMinute == nil { currentMinute = Int64(boundary - seconds) / foldSeconds * foldSeconds }
        previous = reading
        if reading.cpuMeasured { previousCPU = (reading.cpuBusy, reading.cpuTotal) }

        stateLock.lock()
        let occupancy = driveOccupancy
        stateLock.unlock()
        let sample = SysSample(
            ts: Int64(now),
            cpu: cpu,
            gpu: gpu,
            net: netPercent,
            diskIO: diskIO,
            mem: memory.usedPercent,
            memPressure: memory.pressure,
            swapBytes: memory.swapUsed,
            swapAllocatedBytes: memory.swapAllocated,
            diskFreeBytes: volume?.freeBytes ?? carried?.freeBytes ?? 0,
            diskUsed: volume?.usedPercent ?? carried?.usedPercent ?? 0,
            netBytes: UInt64(netBytes),
            diskBytes: diskBytes,
            externalDiskIO: Self.externalDiskIO(current: reading.externalDiskServiceTime,
                                                previous: prior.externalDiskServiceTime, wall: awakeNs),
            internalDiskUsed: occupancy.internalPercent,
            externalDiskUsed: occupancy.externalPercent,
            diskMeasured: volume != nil
        )
        let systemTick = SystemTick(
            sample: sample,
            netBytesPerSec: netBytes / seconds,
            diskBytesPerSec: Double(diskBytes) / seconds,
            linkMbps: reading.linkMbps,
            interface: reading.netIface,
            diskDevice: reading.diskDevice,
            wifi: reading.wifi,
            volumeMeasured: volume != nil,
            cpuMeasured: cpuMeasured,
            memoryMeasured: memory.measured,
            volumeBytes: volumeTotal,
            externalVolume: occupancy.externalVolume
        )

        var processes: (byID: [ProcID: LiveProcess], loads: [ProcessDemand], ranked: [ProcessDemand], tree: [ProcessNode])?
        if let result {
            let loads = processLoads(result, seconds: ledgerSeconds, capacity: capacity, gpuDevice: gpu)
            tree.update(loads)
            let ranked = ProcessRanker.rows(loads.filter { $0.score > 0 || $0.cpu > 0 })
            var byID: [ProcID: LiveProcess] = [:]
            for process in result.processes { byID[process.id] = process }
            processes = (byID, loads, ranked, tree.snapshot())
        }

        let rules = configFile.config.rules
        let shortest = min(rules.diskWriterSeconds, rules.cpuBusySeconds, rules.runawaySeconds, rules.orphanIdleSeconds)
        // Incident evidence includes every delayed tick. Keep the health summary
        // for substantial delays so ordinary scheduling jitter cannot replace it.
        let reportDelay = ledgerSeconds > min(Double(foldSeconds), shortest)
        let late = ledgerSeconds > tickSeconds || reportDelay ? result.map(LateSample.init) : nil
        stateLock.lock()
        if reportDelay, var summary = late {
            summary.loads = [:]
            published.lastLateSample = summary
        }
        published.tick = systemTick
        published.tickAt = now
        // While the process list is blocked, the process figures are the last ones read.
        if let processes {
            published.elapsed = ledgerSeconds
            published.processes = processes.byID
            published.loads = processes.loads
            published.ranked = processes.ranked
            published.tree = processes.tree
            published.rootProbe = (source as? ProbedProcessSource)?.isConnected ?? false
        }
        published.processList = processWatch.health
        published.detail = detail
        history.append(GraphPoint(ts: now, values: Daemon.graphValues(sample, total: volumeTotal), elapsed: seconds))
        let horizon = now - Defaults.graphSeconds
        if let first = history.first, first.ts < horizon {
            history.removeFirst(history.prefix { $0.ts < horizon }.count)
        }
        stateLock.unlock()

        // A sample whose probe failed is stored too, marked, with the last reading carried
        // forward: the row keeps its CPU and memory, and the graphs their line (🎯T76).
        appendCapture(sample.capturePayload(), to: systemCapture)
        detector.record(sample, at: Double(Int64(boundary)), awake: seconds)
        // Before the fold: a runaway opens on this sample, not at the next minute. While the
        // process list is blocked there is no process to name, so the rule waits for the next list.
        if let result {
            let snapshots = result.processes.filter { $0.measured && !result.unread.contains($0.workload) }.map { process in
                MemoryProcess(workload: process.workload, pid: process.id.pid, name: process.name,
                              memBytes: process.usage.memBytes, cwd: process.cwd, id: process.id.key.text)
            }
            // Compare readings from this run, never a persisted calendar date from
            // before a restart. The raw clocks are read separately, so tolerate skew.
            let slept = reading.continuous.flatMap { end in
                prior.continuous.map { start in end - start > awakeNs + 1_000_000_000 }
            }
            detector.observeMemory(snapshots, unread: result.unread, awake: seconds, slept: slept)
        }
        // Judge a measured interval once. Its interpolated minutes still belong in the
        // ledger, but must not announce or clear the same incident before the reading.
        var findings: [Finding] = []
        if let late, ledgerSeconds > tickSeconds {
            let drop = volume.flatMap { end in startVolume.map { Ledger.rise($0, from: end.freeBytes) } }
            var percent: Double?
            if let startCPU, let ledgerCPU, ledgerCPU.total != startCPU.total {
                percent = clamp(100 * Double(ledgerCPU.busy &- startCPU.busy) / Double(ledgerCPU.total &- startCPU.total))
            }
            findings = detector.counterFindings(late, cpu: percent, freeDrop: drop, processes: result?.processes ?? [])
        }
        foldIfDue(now: boundary, labelOffset: (now - boundary).rounded(), pending: Set(findings.map(\.pair)))
        if !findings.isEmpty, let result {
            detector.reportCounters(findings, tick: result)
            let count = detector.openCount
            stateLock.lock()
            published.incidentsOpen = count
            stateLock.unlock()
        }
    }

    /// This tick's process reads, gathered outside the ledger lock and waited for a bounded time.
    private func listProcesses(now: Double, source: ProcessSource) -> ProcessListWatch.Outcome {
        processWatch.take(now: now) { [ledger, ledgerLock] in
            GatheredSource.gather(source) { procs in
                ledgerLock.lock()
                defer { ledgerLock.unlock() }
                return ledger.plannedReads(procs, now: now)
            }
        }
    }

    private func processLoads(_ result: LedgerTick, seconds: Double, capacity: Double, gpuDevice: Double) -> [ProcessDemand] {
        let wallNs = seconds * 1e9
        let ncpu = Double(system.ncpu)
        var loads: [ProcessDemand] = []
        loads.reserveCapacity(result.processes.count)
        for process in result.processes {
            let usage = process.usage
            let cpu = clamp(100 * Double(usage.cpuNs &+ usage.reapedNs) / wallNs / ncpu)
            let gpu = clamp(100 * Double(usage.gpuNs) / wallNs)
            let net = capacity > 1 ? clamp(100 * (Double(usage.netBytes) / seconds) / capacity) : 0
            loads.append(ProcessDemand(
                pid: process.id.pid,
                name: process.name,
                cpu: cpu,
                gpu: gpu,
                net: net,
                score: DemandScore.process(cpu: cpu, gpu: gpu, net: net),
                id: process.id.key.bytes,
                ppid: process.parentPid,
                independentRoot: process.jobRoot
            ))
        }
        // The process sum cannot claim more GPU than the device reports.
        let gpuSum = loads.reduce(0) { $0 + $1.gpu }
        if gpuSum > gpuDevice + 5, gpuSum > 0 {
            let scale = gpuDevice / gpuSum
            for index in loads.indices where loads[index].gpu > 0 {
                loads[index].gpu *= scale
                loads[index].score = DemandScore.process(cpu: loads[index].cpu, gpu: loads[index].gpu, net: loads[index].net)
            }
        }
        return loads
    }

    private func foldIfDue(now: Double, labelOffset: Double, pending: Set<PairKey>) {
        let minute = Int64(now) / foldSeconds * foldSeconds
        guard let first = currentMinute else {
            currentMinute = minute
            return
        }
        guard minute != first else { return }
        // A late tick can close several minutes. Drain its interval one boundary
        // at a time instead of assigning it all to the minute that happened to be open.
        var current = first
        repeat {
            let end = current + foldSeconds
            syncHistoryRoots()
            ledgerLock.lock()
            var batch = ledger.fold(minute: current + Int64(labelOffset), until: Double(end),
                                    historyRoots: configFile.config.executableHistoryRoots)
            ledgerLock.unlock()
            appendCapture(batch.capturePayload(), to: workloadCapture)
            batch.pendingCounters = pending
            runDetector(now: Double(end) + labelOffset, boundary: Double(end), seconds: Double(foldSeconds), batch: batch)
            foldCount += 1
            current = end
        } while current < minute
        currentMinute = minute
        let hour = Int64(now) / Defaults.hourSeconds
        let runHourly = currentHour.map { $0 != hour } ?? false
        currentHour = hour
        let includeWorkloads = foldCount >= Defaults.foldsPerWrite || runHourly
        if includeWorkloads { foldCount = 0 }
        let failure = captureError
        dbQueue.async { [weak self] in
            self?.indexCaptured(includeWorkloads: includeWorkloads, captureFailure: failure,
                                hourlyAt: runHourly ? Int64(now) : nil)
        }
    }

    private func appendCapture(_ payload: Data, to capture: CaptureLog) {
        do {
            _ = try capture.append(payload)
        } catch {
            // Out of space: give back the reserve and write again, so the samples of the hour the
            // disk is full are not the ones missing.
            if DiskReserve.isFull(error), reserve.release() {
                fputs("loadmon: disk full; released the reserve and retrying the capture\n", stderr)
                do {
                    _ = try capture.append(payload)
                    return
                } catch {
                    captureError = "capture append: \(error)"
                    fputs("loadmon: \(captureError ?? "")\n", stderr)
                    return
                }
            }
            captureError = "capture append: \(error)"
            fputs("loadmon: \(captureError ?? "")\n", stderr)
        }
    }

    /// Each projection has its own transaction, replay cursor, and error handling.
    private func indexCaptured(includeWorkloads: Bool, captureFailure: String?, hourlyAt: Int64? = nil) {
        if let hourlyAt { pendingHourlyAt = hourlyAt }
        var rows = 0
        var procs = 0
        var wrote = false
        var failures = captureFailure.map { [$0] } ?? []
        let before = kernelProbe.logicalWrites(getpid()) ?? 0
        let system = systemCapture.records()
        if let last = system.last {
            do {
                rows += try database.indexSystemCapture(system)
                systemCapture.didIndex(through: last.sequence)
                wrote = true
                try reclaimCapture(systemCapture, through: last.sequence)
            } catch {
                failures.append("system history: \(error)")
            }
        }
        let records = includeWorkloads ? workloadCapture.records() : []
        if let last = records.last {
            do {
                let result = try database.indexWorkloadCapture(records)
                rows += result.rows
                procs += result.procs
                workloadCapture.didIndex(through: last.sequence)
                wrote = true
                try reclaimCapture(workloadCapture, through: last.sequence)
                workloadIndexError = nil
            } catch {
                workloadIndexError = "workload history: \(error)"
            }
        }
        if let workloadIndexError { failures.append(workloadIndexError) }
        if wrote {
            let bytes = (kernelProbe.logicalWrites(getpid()) ?? 0) &- before
            fputs("loadmon: indexed capture, \(rows) rows: \(bytes >> 10) KiB\n", stderr)
        }
        // Hourly maintenance advances a shared cursor and may prune process IDs
        // still referenced by pending captures. Wait for both streams to catch up.
        if failures.isEmpty, let at = pendingHourlyAt {
            do {
                try database.hourly(now: at)
                pendingHourlyAt = nil
                refreshRunawayBaselines(now: Double(at))
            } catch {
                failures.append("hourly history: \(error)")
            }
        }
        for failure in failures { fputs("loadmon: \(failure)\n", stderr) }
        stateLock.lock()
        if wrote {
            published.lastFoldAt = Date().timeIntervalSince1970
            published.lastFoldRows = rows
            published.processesRecorded += procs
        }
        published.foldError = failures.isEmpty ? nil : failures.joined(separator: "; ")
        stateLock.unlock()
    }

    private func reclaimCapture(_ capture: CaptureLog, through sequence: UInt64) throws {
        if capture.canReclaim(through: sequence), try database.checkpointCapture() {
            try capture.reclaim(through: sequence)
        }
    }

    /// Seed runs from the stored minutes before `until` (section 24.6).
    static func seedRuns(_ database: Database, resolver: ProjectResolver, until: Int64, config: DaemonConfig) -> [ProjectRun] {
        let projectOf = database.workloadCwds().compactMapValues { resolver.project(of: $0) }
            .filter { config.scope.includes(ProjectKey.key($0.value)) }
        return ProfileSeed.runs(database.seedMinutes(until: until), projectOf: projectOf, until: Double(until),
                                config: config.profiles, writeWindow: config.rules.diskWriterSeconds)
    }

    /// Seeding again from the same stored rows, and whether it gives the runs stored at seeding.
    public func reseedCheck() -> (until: Int64?, runs: [ProjectRun], stored: [ProjectRun]) {
        guard let until = database.meta(Daemon.seededKey).flatMap({ Int64($0) }) else { return (nil, [], []) }
        let runs = Daemon.seedRuns(database, resolver: resolver, until: until, config: configFile.config)
        return (until, runs, database.loadRuns(perProject: Int.max, source: .seed))
    }

    private func runDetector(now: Double, boundary: Double, seconds: Double, batch: FoldBatch) {
        detector.fold(
            now: boundary, seconds: seconds, batch: batch, label: now,
            processes: { [weak self] key, dimension, window in
                self?.heaviest(workload: key, by: dimension, window: window, now: now) ?? []
            }
        )
        let context = detector.locationContext(now: now, batch: batch)
        let hasSimulators = !DeviceWorkload.kinds.isDisjoint(with: batch.liveKinds.values)
        locationQueue.async { [locations] in locations.fold(now: now, context: context, hasSimulators: hasSimulators) }
        let config = configFile.config
        ledgerLock.lock()
        if ledger.config != config.attribution { ledger.config = config.attribution }
        ledgerLock.unlock()
        stateLock.lock()
        published.level = detector.pressure(at: now).level
        published.incidentsOpen = detector.openCount
        published.configError = configFile.error
        let hints = detector.hintCounts
        published.hintsSent = hints.sent
        published.hintsDropped = hints.dropped
        published.hintsSuppressed = hints.suppressed
        stateLock.unlock()
    }

    /// A workload's heaviest processes over a window, by one dimension.
    func heaviest(workload: String, by dimension: Dimension, window: Double, now: Double) -> [EvidenceProcess] {
        let since = now - window
        let rows = processTotals(workload: workload, since: since, until: now)
        let seconds = max(tickSeconds, window)
        func measure(_ row: ProcessTotals) -> Double {
            switch dimension {
            case .cpu: return Double(row.cpuNs &+ row.reapedNs)
            case .mem: return Double(row.memMax)
            case .written: return Double(row.writtenBytes)
            }
        }
        return rows.sorted { measure($0) == measure($1) ? $0.id < $1.id : measure($0) > measure($1) }
            .prefix(Detector.evidenceProcesses)
            .map { row in
                EvidenceProcess(id: row.id.key.text, pid: row.id.pid, name: TextSafety.clean(row.name),
                                cpuCores: Double(row.cpuNs &+ row.reapedNs) / 1e9 / seconds, memBytes: row.memMax,
                                writtenBytes: row.writtenBytes, cwd: TextSafety.clean(row.cwd))
            }
    }

    private func updateDetail(now: Double, netPercent: Double) -> Bool {
        stateLock.lock()
        let requested = now - detailRequestedAt < Defaults.detailRequestSeconds
        stateLock.unlock()
        let wanted = requested || netPercent > Defaults.detailNetPercent
        guard wanted else { return false }
        stateLock.lock()
        let start = !netPolling
        netPolling = true
        stateLock.unlock()
        if start {
            netQueue.async { [weak self, net] in
                if let lines = NettopCounters.snapshotLines() { net.ingest(snapshot: lines) }
                guard let self else { return }
                self.stateLock.lock()
                self.netPolling = false
                self.stateLock.unlock()
            }
        }
        return true
    }

    // MARK: Helpers

    /// Nil when no external drive is measured: an empty set is not a drive that was idle, and
    /// publishing 0 for it would draw an idle external disk where none exists. A drive that
    /// is present but new this interval reads 0, because it is there and nothing has moved.
    static func externalDiskIO(current: [UInt64: UInt64]?, previous: [UInt64: UInt64]?, wall: UInt64) -> Double? {
        guard let current, !current.isEmpty, let previous, wall > 0 else { return nil }
        // Skip a new driver's lifetime counter. Unplugging another drive does not
        // affect deltas from drives that were present across the whole interval.
        let service = current.reduce(0.0) { sum, device in
            guard let before = previous[device.key] else { return sum }
            return sum + Double(Ledger.rise(device.value, from: before))
        }
        return clamp(100 * service / Double(wall))
    }

    static func graphValues(_ sample: SysSample, total: UInt64) -> [Double] {
        let used: Double
        if sample.diskUsed > 0 {
            used = sample.diskUsed
        } else if total > 0, sample.diskFreeBytes > 0, sample.diskFreeBytes <= total {
            used = 100 * Double(total - sample.diskFreeBytes) / Double(total)
        } else {
            used = 0
        }
        return [sample.cpu, sample.gpu, sample.net, sample.diskIO, sample.mem, used, sample.externalDiskIO ?? .nan,
                sample.internalDiskUsed ?? .nan, sample.externalDiskUsed ?? .nan]
    }

    /// A sample describes the interval ending at its timestamp. Average by the
    /// measured seconds that overlap each column, preserving gaps in coverage.
    static func bin(_ points: [GraphPoint], now: Double, columns: Int, series: Int) -> [[Double]?] {
        guard columns > 0 else { return [] }
        let edges = (0...columns).map { now - TimeScale.age(fraction: Double($0) / Double(columns)) }
        var out = [[Double]?](repeating: nil, count: columns)
        var cursor = 0
        for column in 0..<columns {
            let start = edges[column]
            let end = edges[column + 1]
            while cursor < points.count, points[cursor].ts <= start { cursor += 1 }
            var areas = [Double](repeating: 0, count: series)
            var covered = [Double](repeating: 0, count: series)
            var index = cursor
            while index < points.count {
                let point = points[index]
                // A delayed or rounded timestamp can put two measurements over
                // the same instant. Count that instant only in the earlier one.
                let previousEnd = index > 0 ? points[index - 1].ts : -.infinity
                let sampleStart = max(previousEnd, point.ts - (point.elapsed ?? TimeScale.interval))
                guard sampleStart < end else { break }
                let overlap = min(end, point.ts) - max(start, sampleStart)
                if overlap > 0 {
                    for s in 0..<series where point.values[s].isFinite {
                        areas[s] += point.values[s] * overlap
                        covered[s] += overlap
                    }
                }
                index += 1
            }
            if covered.contains(where: { $0 > 0 }) {
                out[column] = zip(areas, covered).map { $1 > 0 ? $0 / $1 : .nan }
            }
        }
        return out
    }

    private static func installTime() -> Date? {
        guard let path = KernelProbe().executablePath(getpid()),
              let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        else { return nil }
        return attrs[.modificationDate] as? Date
    }
}

func clamp(_ value: Double) -> Double {
    guard value.isFinite else { return 0 }
    return min(100, max(0, value))
}


/// Incident steps the store has not committed yet, oldest first, for `persistTimed`. Used only on
/// the database queue.
final class UnsavedIncidents: @unchecked Sendable {
    typealias Step = (rows: [Incident], events: [IncidentEvent], timing: Detector.Timing?, fold: FoldPoint?)
    private var steps: [Step] = []
    /// Past this many steps the oldest are dropped: the store has been failing for hours.
    static let limit = 256

    func add(_ rows: [Incident], _ events: [IncidentEvent], _ timing: Detector.Timing?, _ fold: FoldPoint?) {
        steps.append((rows, events, timing, fold))
        if steps.count > Self.limit { steps.removeFirst(steps.count - Self.limit) }
    }

    /// Commits steps in order with `save`, stopping at the first that fails.
    func flush(_ save: (_ rows: [Incident], _ events: [IncidentEvent], _ timing: Detector.Timing?, _ fold: FoldPoint?) -> Bool) {
        while let first = steps.first {
            guard save(first.rows, first.events, first.timing, first.fold) else { return }
            steps.removeFirst()
        }
    }
}
