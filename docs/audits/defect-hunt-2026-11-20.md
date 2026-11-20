# Defect hunt, 2026-11-20

Read-only hunt of loadmon at `6efa78d`. No product code was changed. Proofs ran in temporary directories against fakes, or as a separate process for the crash. The suite was `swift test --jobs 2 --filter DefectHuntProve` (Pueue task 287, this worktree). Eighteen tests, twenty-five failed expectations. The two tests that passed are listed under unconfirmed, not as evidence the code is safe. The integer-conversion crash was a separate executable so it would not abort the suite: `swiftc -O /tmp/loadmon-int64-trap.swift -o /tmp/loadmon-int64-trap` exited 133 (SIGTRAP).

`sys_1h`, `wl_1h`, `workload`, and incidents are kept forever by `docs/design.md`. That is not reported as unbounded growth. `loadmond` is a stub and does not write. A directory change crediting every active project is the comment in `CandidateBook`, not a defect.

## Confirmed defects

### 1. A query timestamp outside Int64 does not crash the process

Severity: high. Any local client can kill the sampler with one GET. The monitor stops measuring until something starts it again.

`DaemonAPI.window` accepts a finite `Double` and then traps in `Int64.init`. The same conversion is in `WorkloadAPI.totals` and `workloadSeries`. `Double("1e20")` is finite and does not fit in `Int64`. Swift's converting initializer preconditions, including in `-O`, which is how the release binary is built.

`Sources/LoadmonDaemonKit/DaemonAPI.swift:472` and `:477`. `Sources/LoadmonDaemonKit/WorkloadAPI.swift:88` and `:315`.

```swift
let value = Double("1e20")!
precondition(value.isFinite)
_ = Int64(value) // exits 133
```

The same value in `?to=1e20` or a workload series `from=1e20` reaches those lines. Reject a `Double` that is outside `Int64` (or that is not equal to `Double(Int64(value))` after a checked conversion) and return 400.

### 2. A sample that overruns the interval is still recorded over the interval it measured

Severity: high. This is the saturated machine. The overrun itself is dropped, and the next short tick is charged with the whole gap, so CPU is reported at the clamp (100% of the machine) and a rule that needs sustained samples never sees the overrun.

`Daemon.tick` stores the new reading in `previous`, then returns when the monotonic gap is above 60s, before `ledger.tick`. The next call therefore subtracts process counters across the dropped gap and divides by the new, short `elapsed`. The ledger proof measured 15.0 cores on a 5-second tick after 70 seconds at one core (`80e9 − 5e9` nanoseconds over 5 seconds). The source check in the same test passed: the wall guard is textually before `ledger.tick`.

`Sources/LoadmonDaemonKit/Daemon.swift:516` assigns `previous`. `:518` is the guard. `:551` is the tick that does not run.

```swift
let kernel = ProveKernel()
kernel.processes = [proveProc()]
kernel.readings[42] = proveUsage()
let ledger = Ledger()
_ = ledger.tick(now: 0, elapsed: 5, source: kernel)
kernel.readings[42] = proveUsage(own: 5_000_000_000)
_ = ledger.tick(now: 5, elapsed: 5, source: kernel)
kernel.readings[42] = proveUsage(own: 80_000_000_000)
let dumped = ledger.tick(now: 80, elapsed: 5, source: kernel)
// measuredCPUNs / 1e9 / 5 == 15.0. The dropped tick should have been 70s at 1 core.
```

On a gap above 60s, call `ledger.tick` with the real elapsed (or baseline the counters and publish the system sample with `seconds = wall / 1e9`). Do not both drop the tick and keep the old baselines.

### 3. A failed process listing never ends processes that are still running

Severity: high. History says the machine stopped, and open incidents for those workloads resolve as "workload ended". A fork storm, which is when `sysctl` returns `ENOMEM` past the four retries, is exactly when the list fails.

`KernelProbe.list` returns `[]` on any `sysctl` error (`:117`, `:127`, `:156`). `Ledger.tick` treats absence as exit (`:529`–`:575`) and the fold writes `ended`. The proof's empty list moved pid 42 from `entries` to `exited` and the fold's `ended` was `[(id: 1, at: 10)]`. The stored row's `ended` was 10. `Incidents.step` resolves an open incident whose workload is not in `live` with `why: "workload ended"` (`Sources/LoadmonDaemonKit/Incidents.swift:161`).

```swift
kernel.processes = [proveProc()]
kernel.readings[42] = proveUsage(own: 2_000_000_000)
_ = ledger.tick(now: 5, elapsed: 5, source: kernel)
kernel.processes = [] // what list() returns when sysctl fails
_ = ledger.tick(now: 10, elapsed: 5, source: kernel)
let batch = ledger.fold(minute: 0)
// ledger.isLive(id) was false. batch.ended was [(id: 1, at: 10)].
```

Return a failure from `list()` instead of `[]`, and leave the previous snapshot in place. A successful listing is never empty on macOS (pid 1 is there); an empty success can still mean "everyone exited" if you ever want that, but a failed `sysctl` must not.

### 4. A fold that fails to commit is written again, with the process it already named

Severity: high. The minute is discarded. Later minutes insert `proc_1m` rows whose `proc_id` was never committed, and `proc_1m` has no foreign key to `proc`, so the rows stay. Reads that join `proc` show no such process.

`Ledger.store` assigns `entry.dbID` before the write (`Ledger.swift:829`–`:831`). `Daemon.foldIfDue` takes `unwritten`, clears it, and on failure only sets `published.foldError` (`Daemon.swift:662`–`:693`). The proof aborted the minute with a trigger, dropped the trigger, and wrote only the next minute, which is what the daemon does. `storedProc` was nil, one `proc_1m` row had no `proc`, and the row count was not 2.

```swift
try sql.exec("""
    CREATE TRIGGER reject_once BEFORE INSERT ON sys_5s WHEN NEW.ts = 55
    BEGIN SELECT RAISE(ABORT, 'injected'); END;
    """)
_ = ledger.tick(now: 55, elapsed: 5, source: kernel) // ownNs 1e9 after a baseline
let lost = ledger.fold(minute: 0)
// writeMinute throws. Then:
try sql.exec("DROP TRIGGER reject_once")
_ = ledger.tick(now: 115, elapsed: 5, source: kernel)
try db.writeMinute(samples: [proveSample(115)], batch: ledger.fold(minute: 60))
// storedProc(id) == nil. One proc_1m row has no proc.
```

Put the batch back on `unwritten` when `writeMinutes` throws, and assign `dbID` only after that write commits (or clear it in the same `catch`).

### 5. A rolled-back fold does not keep text ids that were never committed

Severity: high. The next insert uses those ids. If the id is gone, the process insert fails its foreign key and the minute is lost again. If SQLite reuses the id for a different string, the process is stored under the wrong name. `text_value.id` is `INTEGER PRIMARY KEY` without `AUTOINCREMENT`, so a rolled-back id can be reused.

`textID` writes the cache inside the transaction (`Database.swift:248`–`:255`). `SQLiteDB.transaction` rolls the rows back and leaves the dictionary (`SQLite.swift:56`–`:65`). `hourly` clears the cache (`Database.swift:342`); a failed minute write does not. The proof aborted a two-minute transaction after the first minute had cached ids, inserted `'unrelated-name'` at id 1, and wrote the same batch again. The retry threw `FOREIGN KEY constraint failed` on `INSERT INTO proc`: the cached exe/cwd id no longer existed. The `#expect(throws:)` around the first write matched `SQLiteError`; the retry was the uncaught error.

```swift
try sql.exec("""
    CREATE TRIGGER reject_one_fold BEFORE INSERT ON sys_5s WHEN NEW.ts = 65
    BEGIN SELECT RAISE(ABORT, 'one injected write failure'); END;
    """)
let pending = [(samples: [proveSample(55)], batch: first),
               (samples: [proveSample(65)], batch: FoldBatch(minute: 60))]
// writeMinutes throws and rolls back. text_value is empty. The cache is not.
try sql.exec("INSERT INTO text_value(id, value) VALUES (1, 'unrelated-name')")
try sql.exec("DROP TRIGGER reject_one_fold")
try db.writeMinutes(pending) // FOREIGN KEY constraint failed on INSERT INTO proc
```

Cache an id only after commit, or clear `textIDs` in the `catch` of `writeMinutes`.

### 6. A restart in the same minute keeps the samples taken after the restart

Severity: high. The 5-second rows from both lives are stored, and the minute row stays at the first life. The hourly rollup reads `sys_1m` and `proc_1m` with `ON CONFLICT DO NOTHING`, so the short minute becomes the permanent hour.

`writeMinuteRows` inserts `sys_1m`, `proc_1m`, `wl_1m`, and `rule_1m` with `ON CONFLICT DO NOTHING` (`Database.swift:168`, `:204`, `:216`, `:228`). The proof wrote 1e9 ns and 13 net bytes, closed the database, and wrote the rest of the same minute (3e9 ns, 23 more net bytes). `proc_1m.cpu_ms` stayed 1000. The sum of `sys_5s.net_bytes` was 36 (that expectation passed). `sys_1m.net_bytes` was not 36.

```swift
try first.writeMinute(samples: [proveSample(5, net: 13)], batch: before.fold(minute: 0))
first.close()
let second = try Database(path: path)
// new ledger, same ProcID, ownNs advanced to 3e9, another sample with net 23
try second.writeMinute(samples: [proveSample(15, net: 23)], batch: after.fold(minute: 0))
// proc_1m.cpu_ms was 1000, not 3000. sys_5s net bytes summed to 36.
```

On conflict, recompute `sys_1m` from `sys_5s` and add the new process counters (or delete that minute's rollup rows and insert them again inside the transaction).

### 7. Process hours inside the 90-day retention survive a stop longer than the minute retention

Severity: high. The loss is silent and permanent. It happens only when the daemon is down longer than 60 days and an unfolded `proc_1m` hour is still inside the 8-day minute retention when it comes back. Continuous running is fine.

`hourly` starts at `max(folded ?? earliestHour, currentHour - Retention.sys1m)` (`Database.swift:276`). `Retention.sys1m` is 60 days and `Retention.proc1h` is 90 (`:63`, `:65`). A stop past 60 days jumps the fold window over unfolded `proc_1m` rows. The same function then deletes `proc_1m` older than 8 days (`:327`) and `pruneEndedProcs` deletes the `proc` row when nothing references it (`:331`). The proof set `hour_folded_until` by calling `hourly` on an empty database at hour `1_800_000_000`, wrote a process minute at `hour + 60` with `cpu_ms` 1000, and called `hourly` 70 days later. `proc_1h` had no rows and `storedProc` was nil.

```swift
let hour: Int64 = 1_800_000_000
try before.hourly(now: hour + 1)
var batch = FoldBatch(minute: hour + 60)
batch.procs = [ProcRow(id: 1, proc: ProcID(pid: 42, startUs: 1), parentID: nil,
                       workloadID: 1, uid: 501, name: "worker", exe: "", cwd: "", firstSeen: hour)]
batch.minutes = [ProcMinuteRow(procID: 1, cpuMs: 1_000, reapedMs: 0, cpuPeak: 1, memMB: 0,
                               readKB: 0, writtenKB: 0, gpuMs: 0, netKB: 0)]
batch.ended = [(1, hour + 70)]
// also insert the workload row the proc foreign key needs
try before.writeMinute(samples: [proveSample(hour + 65)], batch: batch)
try after.hourly(now: hour + 70 * 86_400)
// procSeries(..., hourly: true) was []. storedProc was nil.
```

Roll every hour from `hour_folded_until` up to the current hour before deleting `proc_1m`, including hours older than `sys_1m` retention. Delete a minute only after that hour has been rolled up.

### 8. A volume with no bytes free is critical

Severity: high. The disk is full and `system.disk` stays `.ok`, so the level stays `.ok`. The `disk_writer` share path requires `system.disk != .ok` (`Rules.swift:503`), so that incident does not open. A volume probe that fails is also stored as 0 (`Daemon.swift:568`, `volume?.freeBytes ?? 0`), which collides with a real zero.

`systemState` only classifies disk pressure when `last.diskFreeBytes > 0` (`Rules.swift:619`). The proof passed one sample with `diskFreeBytes: 0`. `state.disk` and `state.level` were both `.ok`.

```swift
let point = SysPoint(ts: 30, cpu: 0, mem: 0, memPressure: 1, swapBytes: 0, diskFreeBytes: 0)
let state = Rules.systemState(RuleInput(
    now: 30, samples: [point], folds: [], kinds: [:], drivers: [:],
    ncpu: 8, ramBytes: 16 << 30, tickSeconds: 5, rules: RuleConfig()))
// state.disk was .ok. state.level was .ok.
```

Treat a successful probe of 0 as critical. Store a failed volume probe as a missing sample, not as 0.

### 9. A zombie's CPU is not also charged to its parent

Severity: medium. The child's CPU is already in its own minute. The parent is charged the same nanoseconds again, so the workload total is high and a rule can fire on work that was not done twice.

Pending credit is recorded only for a vanished child (`Ledger.swift:536`–`:547`). A zombie is still listed, so it is not vanished (`:504` requires `!proc.zombie` before the failed-read path). The parent's `reapedDelta` is then unmatched and becomes `reapedNs` (`:554`–`:565`). The proof counted the child at 1e9 ns, left it listed as a zombie, and gave the parent `childNs` 1e9. The parent's tick reported `measuredCPUNs` 1_000_000_000.

```swift
child.zombie = true
kernel.processes = [parent, child]
kernel.readings = [42: proveUsage(child: 1_000_000_000)] // child's usage is nil
let reaped = ledger.tick(now: 10, elapsed: 5, source: kernel)
// reaped.measuredCPUNs was 1_000_000_000
```

While the child is still listed, do not count the parent's `reapedDelta`. Park the child's already-measured CPU as pending when the parent's child counter rises, including while the child is a zombie.

### 10. A failed CPU probe is not reported as a busy machine

Severity: medium. One sample of 100% is enough to distort the graph and, if it repeats, a CPU rule. The next successful sample is a normal delta again.

`readCPU` returns `(0, 0)` when `host_statistics` fails (`SystemProbe.swift:70`). `Daemon.tick` wrapping-subtracts those from the previous `UInt32` ticks (`Daemon.swift:521`–`:523`). The proof required both source lines and computed `0 &- 100` over `0 &- 10_000`. The result was 100.0002305028739%. A real 32-bit wrap of two successful reads is fine; the failure value is the bug. `Ledger.rise` already turns a decrease into 0, so a genuine counter reset is not invented traffic.

```swift
let busy = UInt32(0) &- UInt32(100)
let total = UInt32(0) &- UInt32(10_000)
let cpu = 100 * Double(busy) / Double(total) // 100.00023
```

Return nil from a failed read and keep the previous counters for that tick.

### 11. A change of network interface does not count the new counter as one interval's traffic

Severity: medium. One tick can report up to a clamped 100% of the link, and `detailNetPercent` (50) then starts a nettop detail sample. Disk already refuses a device change (`Daemon.swift:533`). Network does not (`:526`–`:528`).

The interface counters are cumulative per interface (`NET_RT_IFLIST2`). After a change, `Ledger.rise` of the new total from the old total is almost the whole counter. The proof required the disk comparison in source, found no `netIface` comparison, and computed `Ledger.rise(8_000_000, from: 30_000)` as 7_970_000 bytes.

```swift
let daemon = try String(contentsOfFile: "Sources/LoadmonDaemonKit/Daemon.swift", encoding: .utf8)
// "reading.diskDevice == prior.diskDevice" is present.
// "netIface == prior.netIface" is not.
Ledger.rise(8_000_000, from: 30_000) // 7_970_000
```

If `netIface` changed, publish 0 bytes for that tick and keep the new counters as the baseline.

### 12. A hard-linked file occupies its blocks once in the census

Severity: medium. The directory tree overstates a directory that is mostly hard links, which is how some build and backup trees look. `OccupancyTree` publishes this census.

`OSVolumeFS.readDir` records `totalFileAllocatedSize` per directory entry (`VolumeWalk.swift:179`–`:181`). `VolumeWalk.list` sums those (`:112`). Nothing keys on device and inode. The proof wrote a 64 KiB file and linked a second name. The census went from 65536 to 131072.

```swift
try Data(repeating: 1, count: 64 * 1024).write(to: original)
let one = bytes(folder) // 65536
try FileManager.default.linkItem(at: original, to: link)
bytes(folder) // 131072
```

Count each `(st_dev, st_ino)` once, or divide by `st_nlink` when the other names are inside the walk.

### 13. An unreadable directory is never reported as an empty tree

Severity: medium. `ProjectSize.directory` is documented as nil when the tree is missing or unreadable (`Projects.swift:204`). A walk that cannot read a subdirectory returns 0. A project can be baselined as empty, and a later successful walk looks like growth.

`walk` ignores `FTS_DNR`, `FTS_ERR`, and `FTS_NS` (`:219`–`:227`) and returns the total. The proof put 64 KiB in a subdirectory, checked the parent was non-zero, `chmod 0` on the subdirectory (skipped if euid is 0; it was not), and got `0` rather than nil.

```swift
try #require((ProjectSize.directory(folder.path) ?? 0) > 0)
try #require(chmod(hidden.path, 0) == 0)
ProjectSize.directory(folder.path) // 0, not nil
```

If any `fts` entry is `FTS_DNR`, `FTS_ERR`, or `FTS_NS`, return nil.

### 14. A data directory has one running sampler

Severity: medium. Nothing in this tree starts two writers (`loadmond` exits 1 unless `--help`). A second `loadmon-api` on the same directory is accepted, and defect 6 then drops the colliding minute rows. Health hardcodes `writer=user`; it does not report which process won.

`Database.init` opens WAL with no exclusive lock (`Database.swift:80`–`:91`). `Daemon.init` does not take one either. The proof constructed two `Daemon` values on one temporary directory. The second init did not throw. Neither was started, and neither used the live store.

```swift
let options = DaemonOptions(dataDirectory: folder.path, home: folder.path, development: true)
let first = try Daemon(options: options)
let second = try Daemon(options: options) // did not throw
```

Take a non-blocking `flock` on the database (or `PRAGMA locking_mode=EXCLUSIVE` held for the process) and fail the second open.

### 15. Ended agent identities leave the id cache once their rows are durable

Severity: medium. `workloadIDs` grows by one entry per agent process for the life of the daemon. The ring and the workload map are trimmed to an hour. Forty short-lived `codex` processes, two hours apart, left `workloads` empty (that expectation passed) and `workloadIDs` at 40.

Agent keys include pid and start time (`Attribution.swift:112`–`:114`), so a restarted agent is a new key. `trimRings` removes the workload state (`Ledger.swift:802`–`:804`) and never removes `workloadIDs` (`:395`, written at `:862`).

```swift
for index in 0..<40 {
    let minute = Double(index) * 7_200
    kernel.processes = [proveProc(startUs: UInt64(minute + 1) * 1_000_000, name: "codex")]
    kernel.readings[42] = proveUsage(own: 500_000_000)
    _ = ledger.tick(now: minute + 5, elapsed: 5, source: kernel)
    kernel.processes = []
    _ = ledger.tick(now: minute + 10, elapsed: 5, source: kernel)
    _ = ledger.fold(minute: Int64(minute))
}
// Mirror of workloads: 0. Mirror of workloadIDs: 40.
```

Drop a `workloadIDs` entry when its workload state is removed and the row is already in the database.

### 16. A project run that is waiting to be measured is not replaced by the next run

Severity: medium. The earlier run never reaches history. `disk_retained` and the envelope are computed from the runs that were kept, so a project that runs back to back under-counts.

`ProfileBook` keeps one `settling` run per project (`Profiles.swift:266`). The next end overwrites it. `measured` applies a walk that started before `run.ended` as the size-before of whatever is now in that slot (`:304`–`:309`). The proof ended a run at 60, started another at 180, ended it at 180, and delivered a walk that had started at 61. The only completed `ended` was 180. The run that ended at 60 was gone.

```swift
var config = ProfileConfig()
config.runQuietSeconds = 60
var book = ProfileBook()
let busy = ["/fixture/project": WorkloadFold(cpuNs: 120_000_000_000)]
_ = book.observe(now: 60, seconds: 60, activity: busy, config: config)
_ = book.observe(now: 120, seconds: 60, activity: [:], config: config)   // ends at 60
_ = book.observe(now: 180, seconds: 60, activity: busy, config: config)
_ = book.observe(now: 240, seconds: 60, activity: [:], config: config)   // overwrites settling
let first = book.measured("/fixture/project", bytes: 1 << 30, startedAt: 61, config: config)
let second = book.measured("/fixture/project", bytes: 7 << 30, startedAt: 250, config: config)
// (first.completed + second.completed).map(\.ended) was [180], not [60, 180]
```

Keep a list of settling runs, and match a finished walk to the run that was active when the walk started.

### 17. Two samples in the same second are both stored

Severity: low. The default tick is 5 seconds, so production does not hit this. `tick_seconds` is allowed down to 0.5 (`Config.swift:234`), and `sys_5s.ts` is the integer second (`Database.swift:150`, `ON CONFLICT (ts) DO NOTHING`). The second sample of that second is dropped. Both expectations failed: the row count was not 2 and the net-byte sum was not 35.

```swift
try db.writeMinute(samples: [proveSample(1, net: 10), proveSample(1, net: 25)],
                   batch: FoldBatch(minute: 0))
// COUNT(*) of sys_5s was not 2. SUM(net_bytes) was not 35.
```

Store a sub-second timestamp, or add the counters when the second already exists.

## Shared harness

The snippets above use these fakes. `ProveKernel`, `proveUsage`, `proveProc`, and `proveSample` are the whole seam. `KernelProc`, `ProcUsage`, `Ledger`, `Database`, and `SysSample` are the product types.

```swift
private final class ProveKernel: ProcessSource {
    var processes: [KernelProc] = []
    var readings: [Int32: ProcUsage] = [:]
    func list() -> [KernelProc] { processes }
    func usage(_ pid: Int32) -> ProcUsage? { readings[pid] }
    func facts(_ proc: KernelProc) -> ProcFacts { ProcFacts() }
    func cwd(_ pid: Int32) -> String? { nil }
}

private func proveUsage(own: UInt64 = 0, child: UInt64 = 0) -> ProcUsage {
    ProcUsage(ownNs: own, childNs: child, footprint: 0, readBytes: 0, writtenBytes: 0)
}

private func proveProc(_ pid: Int32 = 42, ppid: Int32 = 1, startUs: UInt64 = 1,
                       name: String = "worker", zombie: Bool = false) -> KernelProc {
    KernelProc(pid: pid, ppid: ppid, uid: 501, startUs: startUs, kname: name, zombie: zombie)
}

private func proveSample(_ ts: Int64, net: UInt64 = 0) -> SysSample {
    SysSample(ts: ts, cpu: 10, gpu: 0, net: 0, diskIO: 0, mem: 20, memPressure: 1,
              swapBytes: 0, diskFreeBytes: 100 << 30, diskUsed: 40, netBytes: net, diskBytes: 0)
}
```

## Unconfirmed suspicions

1. Disk sampling leaks an IOKit object every tick. `readDisk` retains `media` with `IOServiceGetMatchingService` and releases it only when that object is itself the driver (`SystemProbe.swift:175`–`:191`). The parent walk releases intermediates and the `defer` releases `driver`. When the driver is an ancestor, `media` is not released. Forty `readSystem` calls, after a warmup whose `diskDevice` was non-empty, grew the task's mach port names by fewer than 10. On this host the matched service may be the driver, so the `defer` covers it. Not confirmed. `leaks` on the test process was not used; it deadlocks when stdout is a pipe to a suspended parent.

2. The accept loop spins when the process is out of descriptors. `serve` breaks only for stop, `EBADF`, and `EINVAL` (`Sources/LoadmonKit/API.swift:581`–`:584`). Any other `accept` error, including `EMFILE` and `ENFILE`, is `continue` with no sleep. A server on port 0, with `RLIMIT_NOFILE` lowered and `/dev/null` opened until `EMFILE`, used under 80 ms of process CPU in a 200 ms window. The machine was saturated, so the accept thread may not have been scheduled. The pass does not clear the spin. Not rerun.

3. `buffered` and `unwritten` are written on the sample thread and read under `ledgerLock` in `stop` (`Daemon.swift:254`–`:258` versus `:655`–`:663`). `stop` can race the sample thread. Not reproduced.

4. A workload series whose `from` is older than `Retention.wl1m` reads only `wl_1h` (`WorkloadAPI.swift:313`–`:315`). The current hour, which exists only as `wl_1m` until the hour rolls, is omitted. Not tested.

5. `Database.read` turns a SQLite error into an empty result and a line on stderr (`Database.swift:795`–`:802`). A failed read looks like a quiet history. Not tested.

6. `resolve(pid:)` returns `workloadKey(pid:)`, which is the live entry with that pid and does not compare `startUs` (`Ledger.swift:931` and `:1007`). A pid reused between ticks is attributed to the previous process until the next tick, and longer if ticks are being dropped by defect 2. Not reproduced.

7. `OpenFiles.writing` selects by pid only (`FileWatch.swift:104`–`:125`). A pid reused between the snapshot and the fd read attributes the new process's writes to the old one. Not reproduced.

8. The `sys_1m` insert window is `batch.minute + 60` (`Database.swift:170`) while `foldSeconds` is configurable. A fold that is not 60 seconds rolls the wrong span. Not tested. The default fold is 60.

9. `CommandRunner` can `SIGKILL` a pid two seconds after terminate if the termination handler does not run (`Command.swift:66`), and the timeout path reads the pipe buffers after `group.wait` returns while the reader threads may still write them (`:69`). Both need a stuck child and, for the kill, pid reuse. Not reproduced.

## Coverage

Read in full, or the whole of the path that matters: `Daemon.swift` (loop, tick, fold, stop), `Ledger.swift` (identity, tick, fold, rise, store, trim, resolve), `Database.swift` (retention, writes, hourly, text ids, read), `SQLite.swift`, `Schema.swift` (including the incident rebuild and the step-eight indexes), `SystemProbe.swift`, `KernelProbe.list` / `usage` / facts, `Rules.systemState` and the `disk_writer` share path, `Incidents.swift`, `API.swift` accept loop, `DaemonAPI.window` and the process-series resolution switch, `WorkloadAPI` totals and series, `VolumeWalk.swift`, `ProjectSize.walk`, `Profiles.observe` / `measured`, `Attribution.swift`, `ProcessKey.swift`, `Command.swift`, `loadmon-api/main.swift`, `loadmond/main.swift`, the retention table in `docs/design.md`, `AGENTS.md`, `Package.swift`, `Makefile`.

Read in part: `Detector.fold` (the project walk is bounded per call by `projectLookupSeconds`; not shown to run past it), `LocationMonitor` fold and its async meta save, `FileWatch` open-file walk, `Locations.swift` `CandidateBook` (the multi-project credit is intentional), `Config.swift` for tick, fold, and disk defaults. Not read in any depth: the menu-bar app, `loadmonctl`, `Policy.swift`, `Streams.swift`, `OverviewAPI`, `IncidentAPI`, `LocationAPI`, and most of the existing tests. Those are the surfaces a follow-up would still have to open. The sampling loop, process identity, the single writer, retention, the directory census, large API windows, and counter wrap or reset were the ones this hunt was aimed at, and they are the ones above.
