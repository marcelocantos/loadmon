# Test honesty, 28 November 2026

By reading. Nothing was built, run, or deployed. The question is whether a wrong product can still leave `make test` green, with the sampling reference and `/health` checked first.

`make test` is `swift test` ([Makefile](Makefile:6)). There is no `.github` workflow. `make journey` is a second target and nothing in the tree invokes it. `loadmonctl selfcheck` is not a Make target.

What the suite does lock, so the findings below are the holes rather than the whole suite: the ledger tests assert absolute nanosecond totals (for example the 55/60/60/15 s split in [LedgerTests.swift](Tests/LoadmonDaemonKitTests/LedgerTests.swift:118)); the rule tests assert fire and clear at named boundaries; the calibration tests below compare the process probe with a second source. Those tests can fail.

## `/health` prints the CPU, GPU, network and disk percentages of the tick that produced them

Severity: high. Sentinel keeps 512 bytes of this line ([loadmon-api/main.swift](Sources/loadmon-api/main.swift:34)), and the menu bar reads the same sample through `/v1/ui/status` ([App.swift](Sources/Loadmon/App.swift:220)). A wrong percentage is the product being wrong.

The only unit test of the line builds the sample itself and reads it back:

```128:142:Tests/LoadmonDaemonKitTests/DatabaseTests.swift
@Test func healthKeepsItsFirstSevenFields() {
    let tick = SystemTick(sample: sample(1000), netBytesPerSec: 0, diskBytesPerSec: 0, linkMbps: 1000,
                          interface: "en0", diskDevice: "disk0", wifi: false)
    var snap = DaemonSnapshot(..., lastFoldRows: 42, ...)
    let line = DaemonAPI.healthLine(snap, schema: 1, now: 1002)
    let fields = line.split(separator: " ").map(String.init)
    #expect(fields.prefix(7) == ["ok", "cpu=10.0", "gpu=1.0", "net=2.0", "disk=3.0", "age=2s", "writer=user"])
```

`sample(1000)` is `SysSample(..., cpu: 10, gpu: 1, net: 2, diskIO: 3, mem: 40, ...)` ([DatabaseTests.swift](Tests/LoadmonDaemonKitTests/DatabaseTests.swift:15)). The assertion fails only if `healthLine` stops echoing those fields. It does not fail if `Daemon.tick` stores a wrong percentage, and no test calls `DaemonAPI.reply` for `GET /health` ([DaemonAPI.swift](Sources/LoadmonDaemonKit/DaemonAPI.swift:36)). The loopback test in [APITests.swift](Tests/LoadmonKitTests/APITests.swift:31) installs a handler that returns the string `"ok cpu=7.0\n"` and expects that string.

`aFailedCPUProbePreservesTheCounterBaseline` does check the arithmetic, on the snapshot only: busy delta 10 over total delta 200 must be `sample.cpu == 5` ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:731)). That assertion never reads the health line. `status["cpu"] as? Double == tick.sample.cpu` ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:461)) compares the route with the snapshot it just copied.

Smallest change. Keep the seven-field test. Add a route test whose expected percentages are fixed by the counters, not copied out of the snapshot. `Daemon.tick` already takes a `SystemReading`. Both readings share `diskDevice` and `netIface`, which the percent path requires ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:552)):

```swift
@Test func healthPercentsAreTheTickTheCountersDescribe() throws {
    let fixture = try SamplerFixture()
    defer { fixture.close() }
    var reading = SystemReading(
        mono: 0, cpuBusy: 0, cpuTotal: 1_000, gpuDevice: 0, gpuTimeByPid: [:],
        diskReadTime: 0, diskWriteTime: 0, diskReadBytes: 0, diskWriteBytes: 0,
        diskDevice: "disk0", netRx: 0, netTx: 0, netIface: "en0", linkMbps: 1_000, wifi: false)
    func tick(_ seconds: UInt64) {
        reading.mono = seconds * 1_000_000_000
        fixture.daemon.tick(reading: reading, now: fixture.start + Double(seconds), source: fixture.kernel)
    }
    tick(0)
    reading.cpuBusy = 250
    reading.cpuTotal = 1_500          // 250 / 500 = 50%
    reading.gpuDevice = 40            // the only gauge, so the average is 40
    reading.diskReadTime = 1_000_000_000 // 1 s of service / 5 s of wall = 20%
    reading.netRx = 625_000_000       // 125 MB/s against a 1000 Mbit/s link = 100%
    tick(5)
    let reply = DaemonAPI(daemon: fixture.daemon, disk: { nil })
        .reply(method: "GET", target: "/health", now: fixture.start + 5)
    let line = String(decoding: reply.body, as: UTF8.self)
    #expect(line.hasPrefix("ok cpu=50.0 gpu=40.0 net=100.0 disk=20.0 age=0s "))
}
```

Confirming command, not run: `swift test --filter healthPercentsAreTheTickTheCountersDescribe`.

## `writer=` names the uid of the process that wrote the line

Severity: high. [AGENTS.md](AGENTS.md:34) tells the operator that `writer=root` means the root helper is still the writer. The format string cannot say that:

```94:96:Sources/LoadmonDaemonKit/DaemonAPI.swift
        var line = String(
            format: "%@ cpu=%.1f gpu=%.1f net=%.1f disk=%.1f age=%ds writer=user mem=%.1f schema=%d installed=%@ rows=%d level=%@ incidents=%d",
            fresh ? "ok" : "stale",
```

`loadmond` is a stub that exits without sampling ([loadmond/main.swift](Sources/loadmond/main.swift:15)). A root `loadmon-api` would still print `writer=user`. The test expects the literal, so it passes for a root writer.

Smallest change:

```swift
let writer = uid == 0 ? "root" : "user"
// healthLine(..., uid: uid_t = getuid())
// format uses \(writer) in place of the literal writer=user
#expect(DaemonAPI.healthLine(snap, schema: 1, now: 1002, uid: 0).contains("writer=root"))
#expect(DaemonAPI.healthLine(snap, schema: 1, now: 1002, uid: 501).contains("writer=user"))
```

## Host memory on `/health` is checked against itself

Severity: high. `mem=` is `HostProbe.memory().usedPercent` ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:568), [KernelProbe.swift](Sources/LoadmonDaemonKit/KernelProbe.swift:320)). The formula (anonymous minus purgeable, plus wired, plus compressor, over `physicalMemory`) has no fixture. `tick` injects `readVolume` and not memory.

`memoryAndRateUnitsAgreeAcrossAPIConsumers` rebuilds the expected byte level from the sample it is checking:

```431:439:Tests/LoadmonDaemonKitTests/SamplerTests.swift
    let levelBytes = tick.sample.mem / 100 * Double(ProcessInfo.processInfo.physicalMemory)
    let expectedSystemMemory = levelBytes * min(1, elapsed / fixture.daemon.tickSeconds)
    ...
        #expect(abs(memory - expectedSystemMemory) < 1)
```

A probe that returns 0, or 100, or a percentage of the wrong page set, still satisfies this. `systemMemoryStaysTheMeasuredLevelWhenTheWindowTrailsTheSample` only requires `covered > 0` and `trailing == covered` ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:365)). Both sides are the stored sample.

The calibration memory test is a different counter. It checks `ri_phys_footprint` of one burn against another, not `mem=` ([CalibrationTests.swift](Tests/LoadmonDaemonKitTests/CalibrationTests.swift:125)). A constant added to every footprint cancels in that delta. The reference is the 256 MiB the burn mallocs, which is independent of the probe, and the 250–270 MiB band can fail. It does not speak for the host percentage.

Smallest change: give `tick` the same seam volume already has, and assert the line against the fixture rather than against `sample.mem`.

```swift
func tick(..., readMemory: () -> HostMemory = HostProbe.memory)
// inside tick: let memory = readMemory()
readMemory: { HostMemory(usedPercent: 42, pressure: 1, swapUsed: 0, swapAllocated: 0) }
#expect(line.contains("mem=42.0"))
```

Confirming command, not run: `swift test --filter healthPercentsAreTheTickTheCountersDescribe`.

## GPU device percent and disk service-time percent are computed from counters the tests leave at zero

Severity: high. Both are fields of the same health line.

`sample.gpu` is the mean of `gpuDevice` and the one-second gauges ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:549)). Every `SystemReading` in the suite sets `gpuDevice: 0`. `processGraphUsesMeasuredGpuDuration` checks per-process `accumulatedGPUTime` (40 s of GPU time over 80 s of wall is 50, [SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:708)). That is not the device gauge `SystemProbe.deviceUtilization` reads from IORegistry ([SystemProbe.swift](Sources/LoadmonDaemonKit/SystemProbe.swift:88)). No test feeds a non-zero gauge.

`sample.diskIO` is `100 * (read service time + write service time) / wall` ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:561)). Every reading sets `diskReadTime` and `diskWriteTime` to 0, and `SamplerFixture.tick` also clears `diskDevice` ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:43)), so the percent path does not run. The calibration disk test checks `ri_diskio_byteswritten` against a 64 MiB `write`+`fsync` ([CalibrationTests.swift](Tests/LoadmonDaemonKitTests/CalibrationTests.swift:139)). That is process bytes, not the service-time percent.

`aNetworkInterfaceSwitchStartsANewTrafficBaseline` does lock wired byte deltas: after a switch, 100 bytes received and 50 sent become `netBytes == 100`, which is `max(rx, tx)` ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:779)). It never reads `sample.net`. Wifi, which adds rx and tx ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:555)), is untested. A link-capacity mistake that still yields about 0% for a 100-byte delta would pass.

The paste in the first finding is the change: non-zero GPU, disk service time, and a full link, asserted on the health line. Add `wifi: true` with rx and tx both non-zero and expect the sum, in a second call.

## `rows=` is the operation count of the commit, including an insert that changed nothing

Severity: medium. The field is how an operator sees that a minute write landed ([AGENTS.md](AGENTS.md:35)). The health test sets `lastFoldRows: 42` and expects the substring `rows=42`. `hourlyFailureKeepsTheMinuteCommitAndRetriesOnlyTheHour` only checks `lastFoldRows > 0` ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:683)). Any positive constant passes.

`writeMinuteRows` counts most statements with `rows += 1` even on `ON CONFLICT DO NOTHING` ([Database.swift](Sources/LoadmonDaemonKit/Database.swift:166), [Database.swift](Sources/LoadmonDaemonKit/Database.swift:202)). The `sys_1m` upsert is the exception: `rows += writer.changes` ([Database.swift](Sources/LoadmonDaemonKit/Database.swift:190)). Nothing asserts either number.

Smallest change, one sample and an empty batch. One `sys_5s` insert plus one `sys_1m` insert:

```swift
let minute: Int64 = 1_700_000_040
let rows = try db.writeMinutes([(samples: [sample(minute + 5)], batch: FoldBatch(minute: minute))])
#expect(rows == 2)
```

A second call with the same workload row must still add 1 for the `DO NOTHING` insert. Wire `rows=` to that integer through the snapshot the daemon publishes in `writeFolds` ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:745)), not to a literal.

## `stale`, `empty`, and `config=bad` follow the thresholds the line claims

Severity: medium. A writer that stops, or a broken `config.json`, is invisible if the word stays `ok`.

`staleReason` is sample age over `3 * tickSeconds` (15 s at the default 5 s tick) or a write gap over `staleFolds * foldSeconds * foldsPerWrite + tickSeconds` ([DaemonAPI.swift](Sources/LoadmonDaemonKit/DaemonAPI.swift:77)). With the defaults that is `2 * 60 * 5 + 5 = 605` s, not a tested constant. The health test moves `lastFoldAt` to `1000 - 700` and expects the prefix `stale` at `now = 1002`, a gap of 702 s ([DatabaseTests.swift](Tests/LoadmonDaemonKitTests/DatabaseTests.swift:141)). Any limit from 1 s through 701 s still produces `stale`. The 15 s sample-age branch is not called. `foldError` is tested ([DatabaseTests.swift](Tests/LoadmonDaemonKitTests/DatabaseTests.swift:275)).

No sample produces `empty loadmon no samples\n` ([DaemonAPI.swift](Sources/LoadmonDaemonKit/DaemonAPI.swift:89)). `config=bad` is appended when `configError != nil` ([DaemonAPI.swift](Sources/LoadmonDaemonKit/DaemonAPI.swift:101)) and no test looks for it. Journeys only require the prefix `ok ` ([JourneyTests.swift](Tests/LoadmonJourneyTests/JourneyTests.swift:116)).

Smallest change, on a snapshot whose `tickSeconds` is 5 and `foldSeconds` is 60:

```swift
#expect(DaemonAPI.staleReason(snap, now: snap.tickAt! + 15) == nil)
#expect(DaemonAPI.staleReason(snap, now: snap.tickAt! + 15.01)?.hasPrefix("the last sample") == true)
let limit = 605.0
#expect(DaemonAPI.staleReason(snap, now: snap.lastFoldAt! + limit) == nil)
#expect(DaemonAPI.staleReason(snap, now: snap.lastFoldAt! + limit + 0.01)?.contains("nothing was written") == true)

var bare = snap
bare.tick = nil
bare.tickAt = nil
#expect(DaemonAPI.healthLine(bare, schema: 8, now: 1) == "empty loadmon no samples\n")
snap.configError = "timing"
#expect(DaemonAPI.healthLine(snap, schema: 8, now: snap.tickAt!).contains(" config=bad"))
```

## The default gate runs the journeys, and a journey assertion fails when the outcome is wrong

Severity: high. The journeys are the only tests of the real `loadmon-api` binary, the real kernel, and a live `/health`. They are compiled into the package and then switched off:

```11:11:Tests/LoadmonJourneyTests/JourneyTests.swift
private let enabled = ProcessInfo.processInfo.environment["LOADMON_JOURNEY"] == "1"
```

Every journey is `@Test(.enabled(if: enabled), ...)`. `make test` does not set the variable ([Makefile](Makefile:6)). `Package.swift` records the same split ([Package.swift](Package.swift:75)). There is no CI workflow to set it either. A prior run recorded Swift Testing's journey target as "eight tests passed" while the eight were skipped ([docs/analysis/sampling-fixes-2026-11-22.md](docs/analysis/sampling-fixes-2026-11-22.md:244)). That summary was not re-checked here. By reading, a disabled test does not fail the target.

Two assertions could not fail even if the journeys ran.

`incidents=1` is a substring ([JourneyTests.swift](Tests/LoadmonJourneyTests/JourneyTests.swift:278)). The field is last, or followed by ` config=bad` ([DaemonAPI.swift](Sources/LoadmonDaemonKit/DaemonAPI.swift:95)). `incidents=10` and `incidents=12` contain `incidents=1`.

`loadmonctl pressure` exits 0, 1, or 2 for every level, and exits 1 when the GET fails ([loadmonctl/main.swift](Sources/loadmonctl/main.swift:317), [loadmonctl/main.swift](Sources/loadmonctl/main.swift:195)). The journey accepts all three:

```298:299:Tests/LoadmonJourneyTests/JourneyTests.swift
    let pressure = try journey.ctl(["pressure"])
    #expect([0, 1, 2].contains(pressure.status))
```

Smallest change:

```makefile
test:
	swift test
	LOADMON_JOURNEY=1 swift test --filter LoadmonJourneyTests
```

```swift
let fields = journey.get("/health")?.split(separator: " ").map(String.init) ?? []
#expect(fields.contains("incidents=1"))

let level = journey.object("/v1/pressure")?["level"] as? String
let expected: Int32 = level == "ok" ? 0 : (level == "busy" ? 1 : 2)
#expect(pressure.status == expected)
```

`make journey` already builds first ([Makefile](Makefile:9)). `make test` does not, so the journey filter needs the binaries `Journey.binary` looks up beside the test bundle ([JourneyTests.swift](Tests/LoadmonJourneyTests/JourneyTests.swift:16)). The confirming command, not run: `LOADMON_JOURNEY=1 swift test --filter LoadmonJourneyTests`.

## A database that grows past its limit fails `selfcheck` once a week of samples exists

Severity: medium. Section 19.4 names "at most 15 MiB per day over the first week" as a gate ([docs/design.md](docs/design.md:1524)). The command measures growth and then does not put it in the pass list:

```594:617:Sources/loadmonctl/main.swift
    let gates: [(String, Double, Double, String)] = [
        ("daemon_cpu_percent", cpu, Gate.daemonCPUPercent, "% of one core"),
        ...
        ("graph_cpu_p95_ms", graphMs, Gate.graphP95Ms, "ms of the daemon's CPU"),
    ]
    let passed = gates.allSatisfy { $0.1 <= $0.2 }
    ...
        print(String(format: "info database growth %.1f MiB/day over %.0f s (the gate is over a week)", growth, seconds))
```

The thresholds that do sit in `gates` are source constants ([loadmonctl/main.swift](Sources/loadmonctl/main.swift:22)), not numbers the run rewrites. They can fail when someone runs `selfcheck`. Nothing in `make test` runs it. The growth line cannot fail at any duration, including after a week, because it is not a gate.

Smallest change: add `Gate.databaseMiBPerDay = 15` and append `("database_growth_mib_per_day", growth, Gate.databaseMiBPerDay, "MiB/day")` only when `seconds >= 7 * 86_400`. Below that, keep the info line and leave it out of `passed`.

## A deploy that could not sign the binary fails

Severity: medium. `scripts/sign.sh` prints `could not sign` and then exits 0 ([scripts/sign.sh](scripts/sign.sh:31)). `make supervise` runs that script and continues ([launchd/install.sh](launchd/install.sh:37)). `scripts/release-package.sh` does fail the package when `TeamIdentifier` is not `N29CRQ669R` ([scripts/release-package.sh](scripts/release-package.sh:32)). The daily install path, which is the one that keeps the privacy grants, cannot fail closed. The script's own comment says it never fails the deploy. That is the hole: the failure mode the signature exists for is not a gate.

Smallest change, in the `else` of `sign.sh`: `exit 1` after the message. `release-package.sh` already has the check that should stay.

## A log-column average is the mean of the points in that column

Severity: low. `graphBinsAverageThePointsInEachColumn` checks the column count, that the newest column is non-nil, and that the oldest is nil ([DatabaseTests.swift](Tests/LoadmonDaemonKitTests/DatabaseTests.swift:145)). `bin` divides the sum by the count ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:870)). Returning the sum, or a constant, for a column that holds more than one point still passes this test. A later test locks one recent CPU bin to a single tick's percent ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:481)), which equals the mean when the column holds one point.

Smallest change: build three points in one column and expect their mean.

```swift
let now = 10_000.0
let points = [0.0, 10, 20].map { GraphPoint(ts: now - 10 + $0, values: [$0, 0, 0, 0, 0, 0], elapsed: 5) }
let columns = Daemon.bin(points, now: now, columns: 320, series: 6)
#expect(columns.last??.first == 10)
```

The expected `10` has to be checked against `TimeScale.age` ([Policy.swift](Sources/LoadmonKit/Policy.swift:22)): the rightmost column is the last 5 s, so the three points must be given timestamps that `bin`'s edges place in one column. If they straddle an edge, the assertion fails for a correct mean. That is the point of running it. Not run.

## Ranked untested paths

A silent failure here is worse than a silent failure in a tooltip.

1. `SystemProbe.readCPU` ([SystemProbe.swift](Sources/LoadmonDaemonKit/SystemProbe.swift:64)). `/health` `cpu=` is this delta, and the one arithmetic test starts from a `SystemReading` the test filled in. Dropping `nice`, or folding `idle` into `busy`, is invisible. The independent reference is `host_statistics` read a second time in the test, or a burn whose `getrusage` share of the machine matches the percent. The existing process calibration does not take that step.
2. `HostProbe.memory` and `HostProbe.volume` ([KernelProbe.swift](Sources/LoadmonDaemonKit/KernelProbe.swift:319)). Volume failures are tested through the `readVolume` seam. The memory formula is not. A wrong page set becomes `mem=` and the memory-pressure rules ([Rules.swift](Sources/LoadmonDaemonKit/Rules.swift:597)).
3. Device GPU utilization ([SystemProbe.swift](Sources/LoadmonDaemonKit/SystemProbe.swift:88)) and disk service time ([SystemProbe.swift](Sources/LoadmonDaemonKit/SystemProbe.swift:174)). Same health fields as finding 4. IORegistry is unread by every test.
4. Wifi byte sum ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:555)) and the link-capacity percent ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift:557)). Wired `max(rx, tx)` is tested as bytes. The percent, and wifi, are not.
5. Rule windows that overlap a fold's left edge. `folds` keeps a fold only when its start is inside the window ([Rules.swift](Sources/LoadmonDaemonKit/Rules.swift:314)). An 80 s rule cannot be covered by the 60 s folds the daemon stores. `anOverrunCountsAsTheFullDurationForCPURules` uses a 120 s rule aligned to those folds ([SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift:644)). This is the open 🎯T25 case. A silent miss means `cpu_runaway` never fires for a window that is not a multiple of the fold.
6. `loadmonctl selfcheck` comparison and the app-CPU branch when the menu bar is not running ([loadmonctl/main.swift](Sources/loadmonctl/main.swift:549)). No test invokes the binary's `selfcheck`. An inverted comparison stays green.
7. `KernelProbe.cwd` ([KernelProbe.swift](Sources/LoadmonDaemonKit/KernelProbe.swift:209)). `FakeKernel.cwd` returns nil ([LedgerTests.swift](Tests/LoadmonDaemonKitTests/LedgerTests.swift:71)). Project attribution in the profile tests uses a stand-in filesystem. A cwd that is empty for every real process leaves runs and locations unbound.
8. The menu bar ([App.swift](Sources/Loadmon/App.swift:1), 1421 lines). Tests cover the tooltip view registration ([StatusToolTipTests.swift](Tests/LoadmonTests/StatusToolTipTests.swift:9)) and the ranking math in [PolicyTests.swift](Tests/LoadmonKitTests/PolicyTests.swift:46). Nothing renders a status payload and checks the bar.
9. `loadmonctl` command results other than the journey's `me`, `incidents`, `incident`, and `workload` status codes. Help text and exit codes for `profiles` and `locations` have no test. The journeys that do call `loadmonctl` do not run under `make test`.

`aProjectWithAnUnreadableSubdirectoryHasUnknownSize` is `.enabled(if: geteuid() != 0)` ([ProfilesTests.swift](Tests/LoadmonDaemonKitTests/ProfilesTests.swift:466)). That skip is right: chmod 0 does not hide a directory from root. It runs in `make test` for a non-root user.

## Coverage

Read in full: [Makefile](Makefile), [Package.swift](Package.swift), [AGENTS.md](AGENTS.md) gates section, [scripts/sign.sh](scripts/sign.sh), [scripts/release-package.sh](scripts/release-package.sh), [launchd/install.sh](launchd/install.sh), [CalibrationTests.swift](Tests/LoadmonDaemonKitTests/CalibrationTests.swift), [JourneyTests.swift](Tests/LoadmonJourneyTests/JourneyTests.swift) through the pressure assertion and the enable flag, [DatabaseTests.swift](Tests/LoadmonDaemonKitTests/DatabaseTests.swift) health and graph-bin tests, [SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift) fixture and the system-percent tests, [loadmon-burn/main.swift](Sources/loadmon-burn/main.swift), [KernelProbe.swift](Sources/LoadmonDaemonKit/KernelProbe.swift) usage and `HostProbe`, [SystemProbe.swift](Sources/LoadmonDaemonKit/SystemProbe.swift), [Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift) `tick` through `writeFolds` and `bin`, [DaemonAPI.swift](Sources/LoadmonDaemonKit/DaemonAPI.swift) health, [Database.swift](Sources/LoadmonDaemonKit/Database.swift) `writeMinutes`, [loadmonctl/main.swift](Sources/loadmonctl/main.swift) gates and pressure, [loadmond/main.swift](Sources/loadmond/main.swift), [StatusToolTipTests.swift](Tests/LoadmonTests/StatusToolTipTests.swift), [ProcessKeyTests.swift](Tests/LoadmonKitTests/ProcessKeyTests.swift).

Skimmed, every `@Test` located, assertions read where the name or a grep for `health`, `cpuBusy`, `SystemReading`, or an equality with the test's own input said the test might not be able to fail: the rest of [SamplerTests.swift](Tests/LoadmonDaemonKitTests/SamplerTests.swift), [LedgerTests.swift](Tests/LoadmonDaemonKitTests/LedgerTests.swift), [RulesTests.swift](Tests/LoadmonDaemonKitTests/RulesTests.swift), [APITests.swift](Tests/LoadmonKitTests/APITests.swift), [JourneyTests.swift](Tests/LoadmonJourneyTests/JourneyTests.swift) after line 320, [ProfilesTests.swift](Tests/LoadmonDaemonKitTests/ProfilesTests.swift), [DatabaseTests.swift](Tests/LoadmonDaemonKitTests/DatabaseTests.swift) after the health test. The ledger conservation checks compare slices with the usage value the test passed in, and also with absolute slice sizes, so they can fail. The rule tests name a boundary and expect a finding. They are not listed above.

Not read line by line: [AttributionTests.swift](Tests/LoadmonDaemonKitTests/AttributionTests.swift), [IncidentsTests.swift](Tests/LoadmonDaemonKitTests/IncidentsTests.swift), [LocationsTests.swift](Tests/LoadmonDaemonKitTests/LocationsTests.swift), [VolumeWalkTests.swift](Tests/LoadmonDaemonKitTests/VolumeWalkTests.swift), [ConfigTests.swift](Tests/LoadmonDaemonKitTests/ConfigTests.swift), [PolicyTests.swift](Tests/LoadmonKitTests/PolicyTests.swift), and the bodies of [App.swift](Sources/Loadmon/App.swift) past the status fetch. Their test names are concrete (one attribution rule, one incident transition, one census property). A tautology in one of those bodies would not have been seen.
