# Are the numbers loadmon's API reports right? (2026-11-22)

Read-only analysis of local `master` at `ff4bb71`. No product code or test
was changed. Supporting files are under
`docs/analysis/sampling-correctness-2026-11-22/`; they are copied into a
throwaway package to run, so `swift build` and `swift test` in the repository
never see them.

**Answer.** The per-tick numbers are right. The CPU of `/v1/latest` and
`/v1/processes/{id}` matched an independent reference in all 145,920
comparisons, and its traffic and disk rates in all 72,960, through gaps,
late ticks, failed listings and probes, sleeps, restarts and clock steps. Stored minute totals add up, and hours equal
their minutes, except after a backward clock step. What is wrong is how
usage is cut into time. A window counts whole ticks (D2). A minute takes
the whole tick that closes it (D3). A sleep is billed as awake system CPU
(D1). System and workload rates in one reply divide by different seconds
(D4). Windows over an hour, coverage and the routes read after a restart
miss data that exists (D5 to D8, D13). Sixteen defects in all: one high,
one medium-high, four medium, the rest medium-low or low. `/health`'s
`rows` is the size of the last five-fold write batch, kept only in memory,
so a restart resets it to 0 for about five minutes (section 6).

## 1. What the system is

From the code, not the documents.

- **One process does everything that counts.** `loadmon-api`
  (`Sources/loadmon-api/main.swift`) builds a `Daemon`, an HTTP server on
  loopback and, unless `--no-disk-walk`, a volume census. `Daemon.start()`
  runs one hourly fold on the database queue and starts one sampling thread.
  The menu-bar app, `loadmonctl` and Sentinel only read the HTTP API.
- **The sampling thread** (`Daemon.loop`, `Daemon.swift:505`) calls
  `Daemon.tick` every five seconds (`Defaults.tickSeconds`). A tick reads the
  host counters (`SystemProbe.readSystem`, with `CLOCK_MONOTONIC`, which keeps
  counting while the machine sleeps), the process table and per-process
  counters (`Ledger.tick` through `KernelProbe`), memory and free space. The
  interval a tick measures is the monotonic time since the previous
  *processed* tick; its timestamp is the wall clock (`Date()`) at the tick.
  The first successful tick of a life is a baseline; a tick whose listing
  fails, or that comes under 0.2 s after the last one, is dropped and the next
  one covers its time (`Daemon.swift:530-541`, `:581-586`).
- **In memory**: the ledger keeps per-process and per-workload rings for an
  hour (`Ledger.swift:599-658`, sparse: a tick is kept only when something
  moved), per-entity minute accumulators, and per-rule minute totals
  (`ruleMinute`, rule 0 being the whole machine from `recordSystem`). The
  daemon keeps an eight-day `history` of system points for graphs and system
  window totals, seeded from `sys_5s` at start (`Daemon.swift:230-234`).
- **Minute folds.** `Daemon.foldIfDue` (`Daemon.swift:682`) closes the
  minute that was open when a tick lands in a later minute. Everything the
  ledger accumulated since the previous fold, the landing tick included, goes
  into the closed minute's rows; system samples go by their own timestamp.
  Folds queue in memory and are written five at a time
  (`Defaults.foldsPerWrite`), or at once when the hour changed, by
  `Database.writeMinutes` in one transaction on the serial database queue
  (`Daemon.swift:711-746`). Conflicting minute rows are summed (`ON CONFLICT
  DO UPDATE`), so a restart inside a minute merges both lives.
  `sys_1m` is recomputed from the minute's `sys_5s` rows on every write.
- **Hour folds and retention** (`Database.hourly`, `Database.swift:307`):
  after the minute write that follows an hour change, every hour from
  `meta.hour_folded_until` (or the earliest minute) up to the current hour is
  rolled from minute rows into `sys_1h`, `proc_1h`, `wl_1h` with `ON CONFLICT
  DO NOTHING`, the watermark is set to the current hour, and then each table's
  retention is applied in its own transaction (8 days for 5-second and
  process-minute rows, 60 days for system and workload minutes, 90 days for
  process hours, system and workload hours forever).
- **The API** (`DaemonAPI.swift`, `WorkloadAPI.swift`, `OverviewAPI.swift`)
  answers from three sources: the latest tick's snapshot (`/health`,
  `/v1/latest`, `/v1/processes`), the in-memory rings and history (windows of
  an hour or less, series and process samples in the last hour, system
  totals), and the database (longer windows, the part of a short window
  before this life started, coverage, `/v1/samples`, older series).

The question "are the numbers right" therefore has three layers: does each
tick measure the right interval; does each window, minute and hour hold the
usage of exactly the time it names; and does each route read the layer that
holds the answer. Sections 2 and 3 answer it layer by layer.

## 2. Invariants

Each is a sentence the harness or a witness checks. "Holds in the harness"
means no difference in any seeded timeline of the families that exercise it
(section 7 gives the counts); "violated" cites the reproduction.

| # | Invariant | Where it is maintained | How it breaks | Status |
|---|---|---|---|---|
| I1 | Between a life's baseline and its last tick, every second of monotonic time lies in exactly one processed interval. | `Daemon.tick` moves `previous` only on a processed tick (`Daemon.swift:530-541`, `:581-586`); `Ledger.tick` returns nil on a failed listing and changes nothing. | Not by any path read. | **Holds**: by argument, and in the harness `latest.*` and `process.cpu` match the reference in all 145,920 comparisons, in every family (gaps, late ticks, sub-0.2 s ticks, failed listings, failed probes, sleeps, restarts, steps). |
| I2 | On the wall clock, each interval is (tick time − measured duration, tick time], and intervals do not overlap. | Ticks take `now` from `Date()` and the duration from `CLOCK_MONOTONIC`. | A wall step: backward steps make intervals overlap, forward steps leave holes. Sleep is fine for placement, but see I6. | **Violated by design under clock steps** (no product code places intervals; the wall clock is trusted). Consequences are D10 and D11. |
| I3 | A minute row holds the usage of the part of each interval that lies in that minute. | `Ledger.fold(minute:)` called from `Daemon.foldIfDue` (`Daemon.swift:682-708`). | The fold closes "the minute that was open" and takes everything accumulated since the last fold, the tick that landed in the next minute included. A long tick goes whole to the open minute; every boundary tick goes to the earlier minute. | **Violated**: D3. Known as residue of 🎯T14. |
| I4 | Workload and system minute rows divide time the same way. | — | Workload rows use the open-minute rule (I3); system rows go by the tick's own timestamp (`buffered.filter`, `Daemon.swift:696`). The tick that opens a minute is in the earlier workload minute and the later system minute. | **Violated**, small (one tick per minute boundary); design finding F4. |
| I5 | Σ `wl_1m` over a workload = Σ of its interval CPU, to 1 ms per row. | Ledger accumulators are per tick and reset at each fold. | Quantization only (floor to ms and KiB per row), and minutes not written because the workload was not "notable" (F2). | **Holds** in the harness for CPU (0 differences in 192 workload totals); quiet workloads lose their minutes (D5). |
| I6 | Rule-0 coverage CPU = the host's busy core-seconds. | `Ledger.recordSystem(cpuNs:)` with `cpu% × ncpu × seconds` (`Daemon.swift:588`). | `seconds` is monotonic time, which includes sleep; a failed CPU probe records 0 and the next tick's percent covers two intervals but is multiplied by one. | **Violated**: D1 (sleep), D12 (failed probe). |
| I7 | An hour row equals the sum of its minute rows. | `Database.hourly` (`Database.swift:307-380`), run after the minute write that follows an hour change. | `ON CONFLICT DO NOTHING` keeps the first hour row, and the watermark is set to the current hour even when that moves it back, so minutes written after their hour was folded never reach it. | **Violated** after a backward wall step across an hour: D11. Holds otherwise (harness). |
| I8 | Σ `sys_5s.net_bytes` = Σ interval traffic; `sys_1m` = Σ its `sys_5s`; `sys_1h` = Σ its `sys_1m`. | `writeMinuteRows` sums traffic on a timestamp conflict and recomputes `sys_1m` from `sys_5s`. | A sample written twice (backward step across a minute: D10); a tick whose volume probe failed stores no row, so its traffic is gone (documented by 🎯T17); I7's hour failure. | **Violated**: D10, D11; the volume case is documented. |
| I9 | Retention never deletes a minute an hour row still needs. | `hourly` folds before it deletes, and starts from the watermark. | The catch-up starts no earlier than 90 days back, while system and workload hours are kept forever; minutes of an already-folded hour (I7) are deleted unfolded. | **Violated** only after more than 90 days stopped (D14) or after a backward step (D11). Low. |
| I10 | A window (from, to] counts each interval's usage in proportion to its overlap, and its stored part counts the stored minutes inside it. | `Ledger.workloadTotals(since:)`, `processTotals`, `DaemonAPI.totals` (`WorkloadAPI.swift:77-159`). | Ring points are counted whole if they end inside the window; the stored part's start is rounded down to the minute (`Daemon.storedWorkloadTotals`, `Daemon.swift:337`); the restored span ends at the start of the restart's minute, which drops the previous life's part of that minute. | **Violated**: D2, D7. System totals clip correctly (`Daemon.systemTotals`), so the two disagree. |
| I11 | In one response, system and workload rates divide by the same seconds. | — | Workloads divide by wall time since the window start (downtime and sleep count as zero use); system totals divide by the observed seconds. `unobserved` subtracts one from the other. | **Violated**: D1, D4. |
| I12 | A route that answers from memory for the last hour also answers after a restart. | `/v1/workloads` restores from stored minutes (🎯T7.1). | `/v1/workloads/{key}/series` and `/v1/processes/{id}/samples` take the ring path for any range starting in the last hour, and the ring is empty after a restart. | **Violated**: D6. |
| I13 | System totals over a window that reaches before a restart weight each sample by the time it measured. | `Daemon.systemTotals` over `history`, reloaded from `sys_5s` at start (`Daemon.swift:230-234`). | Reloaded rows carry no duration; each counts the gap to the previous row, capped at 15 s. | **Violated**: D13. |
| I14 | Two samples in one second give one row whose traffic is the sum and whose other values describe both. | `sys_5s` upsert (`Database.swift:151-165`). | Traffic is summed (🎯T20's fix); CPU, GPU, memory and disk I/O are the later sample's, which may cover 0.3 s. | Traffic **holds**; the rest is design finding F5. |
| I15 | `/health rows` is the row count of the last committed write. | `Daemon.writeFolds` (`Daemon.swift:739-741`). | It counts a batch of up to five folds and counts no-op inserts; it is in-memory and reads 0 after a restart. | Holds as written in `design.md` 13.2; `AGENTS.md`'s description is wrong (section 6). |

### Documented results of the six scenarios

| Scenario | Documented result (where) | What the code does |
|---|---|---|
| Gap: a failed listing, a tick under 0.2 s, a stalled sampler | "The next successful sample covers the whole gap" (🎯T15, `55c9fe1`). | As documented for the live values and rings. |
| Late sample | "Recorded over the time it measured" (🎯T14). Residue: "a late tick's CPU is filed in the minute that was open". | As documented for `latest`, process rates and ring rates; not for windows (D2) or minutes (D3). |
| Sleep and wake | Not documented. | One tick spans the sleep (`CLOCK_MONOTONIC` counts sleep). Rates are right; system CPU in coverage and windows is inflated by sleep time over awake time (D1). |
| Clock change | Not documented. | Intervals are placed by the wall clock; a backward step double-counts stored traffic (D10) and loses minutes from hour rows (D11). |
| Restart | Workload windows "survive a restart" (🎯T7.1); a restart inside a minute "merges both lives' minute rows" (🎯T20). | Minute rows merge as documented. Windows lose the previous life's part of the restart's minute (D7); series and process samples go blank (D6); `rows` reads 0 (section 6). |
| Two samples in one second | "A single row that sums both traffic deltas" (spare-capacity Ready row; 🎯T20). | As documented for traffic; the other columns are the later sample's (F5). |

## 3. Confirmed defects

Most severe first. Severity is about what a reader of the API is told: high
when a headline number is wrong by a large factor in a situation that recurs
on this host; medium when a number is wrong by a bounded but material amount
or a route answers nothing where it should answer; low when the error is
small or needs a rare event. Each has a witness in
`docs/analysis/sampling-correctness-2026-11-22/Witnesses.swift` (W-names) or
in the kept Codex partials (C-names), and the harness field that shows it
(section 7).

### D1. A sleep adds no system CPU

- **Severity: high, given the premise below.** The laptop sleeps daily. After a one-hour sleep the
  machine's CPU over that hour reads as if it had been awake at its pre-sleep
  load, in coverage (`/v1/coverage`, the overview's `coverage`) for every
  window that contains the wake, and in `/v1/workloads` and `/v1/overview`
  `system` and `unobserved` for an hour after it.
- **Mechanism.** `CLOCK_MONOTONIC` keeps counting during sleep
  (`man clock_gettime`), so the first tick after wake has `seconds` equal to
  the sleep plus five seconds (`Daemon.swift:540-542`). The host CPU counters
  do not advance while asleep, so the tick's percent is the awake load. Then
  `Ledger.recordSystem(cpuNs: cpu / 100 × ncpu × seconds × 1e9)`
  (`Daemon.swift:588`) multiplies the awake percent by the whole interval,
  and the history point that `Daemon.systemTotals` integrates carries
  `elapsed: seconds` (`Daemon.swift:634`, `:401`). Process CPU is the
  kernel's own count and is right, so coverage's `unobserved` and the
  windows' `unobserved` jump towards 1.
- **Reproduction.** W `witnessSleepChargesPhantomSystemCPU`: one busy core,
  a one-hour sleep with five seconds awake. Rule-0 coverage CPU is about
  3,725 core-seconds where 130 were used; `/v1/workloads?window=3600` reports
  about one system core and 0.98 cores unobserved while the measured
  workloads used 0.02. Harness: `sleep.coverage.total_core_seconds`,
  `sleep.window.system_cpu_cores`, `sleep.window.unobserved_cores`.
- **Premise, not measured here.** The witness's host counters stop while
  asleep. `host_statistics(HOST_CPU_LOAD_INFO)` ticks are kept on the
  kernel's absolute time base, which `man clock_gettime` describes as not
  incrementing during sleep (`CLOCK_UPTIME_RAW` "is identical to
  `mach_absolute_time()`"). I did not sleep this host to check. If idle ticks
  did advance during sleep, `recordSystem` would be right, this defect would
  not exist, and the post-wake sample would read the hour's mostly idle
  average instead. Checking takes one sleep with `host_statistics` read on
  both sides.
- **Smallest fix.** Record the host's busy time, not percent × wall:
  `recordSystem(cpuNs: busyTicksDelta × 1e9 / CLK_TCK)` (the counters already
  are core-time), or read `CLOCK_UPTIME_RAW` beside `CLOCK_MONOTONIC` and use
  the awake seconds for `recordSystem` and for the history point's `elapsed`.

### D2. A window counts only the part of a tick that lies inside it

- **Severity: medium-high.** Under load, which is when loadmon is consulted,
  ticks run long (🎯T14 made a 75 s tick a normal record). A 130 s tick that
  ends inside a 60 s window puts all 130 s of its CPU and writes into that
  window. In the `steady` family (6% late ticks), 18% of window CPU figures
  and 16% of window write figures were more than 10% wrong, the worst about
  390 times too large. Every ring-based figure is affected:
  `/v1/workloads` and `/v1/overview` rows, `/v1/workloads/{key}` and its
  `processes`, incident evidence (`Daemon.heaviest`), and the workload series.
  With ordinary five-second ticks the bias is half a tick per window edge,
  about 4% of a 60 s window.
- **Mechanism.** `Ledger.workloadTotals(since:)` and `processTotals` add every
  ring point with `ts > since` whole (`Ledger.swift:968`, `:999`), though a
  point covers `(ts − elapsed, ts]`. `Daemon.systemTotals` clips the same way
  it should (`min(elapsed, ts − since)`, `Daemon.swift:401`), so `unobserved`
  (system minus workloads) is biased low and is often clamped to 0. The
  workload series returns per-tick rates with `step: 5`
  (`WorkloadAPI.swift:312-317`); a client that integrates rows × step
  undercounts a late tick (Codex: 10 core-seconds reported for 80 measured).
- **Reproduction.** C `apiLongTickIncludesCPUOutsideRequestedWindow`: after a
  75 s tick at one core, `window=60` reports 1.25 cores and 75 MiB written
  (truth 1 core, 60 MiB), while `system` reports 1 core. Harness fields
  `*.window.cpu_core_seconds`, `*.window.written_bytes`,
  `*.series.cpu_core_seconds` in every family except `aligned` (where every
  window edge falls on a tick boundary and all three match exactly).
- **Smallest fix.** In both loops, add `point × overlap / elapsed` where
  `overlap = min(point.ts, until) − max(point.ts − point.elapsed, since)`;
  give the series rows their `elapsed` (a sixth column) or resample them to
  the advertised step.

### D3. A minute row holds the time it names

- **Severity: medium.** Stored minutes feed every window longer than an
  hour, the restored part of short windows, workload series older than an
  hour, process samples older than an hour, profiles seeding and coverage.
  The open-minute rule puts a late tick's whole interval into the minute that
  was open: the 🎯T14 residue says so. It also moves every boundary tick: with
  ticks at phase *p* seconds past the minute, minute *M* holds
  (*M + p*, *M + 60 + p*]. In the `steady` family 98% of workload minutes
  were more than 1 ms from an overlap split and 62% more than 10% (the rates
  change from tick to tick, so the misplaced boundary tick often carries more
  than a twelfth of the minute); the worst minute held 23 times its share.
- **Mechanism.** `Daemon.tick` adds the tick to the ledger's accumulators
  first (`Daemon.swift:581`), then `foldIfDue` folds everything accumulated
  into `currentMinute`, the minute that was open (`Daemon.swift:688-691`).
- **Reproduction.** C `boundaryAndGapReproductions`: a 75 s tick from
  0:05 to 1:20 at one core is stored as 80,000 ms in minute 0 and nothing in
  minute 1 (by overlap: 60,000 and 20,000). Harness:
  `*.fold.wl_1m_minute_ms`; `*.fold.wl_1m_total_ms` matches in every family,
  so nothing is lost, only misplaced.
- **Smallest fix.** When a tick's interval `(now − seconds, now]` crosses the
  open minute's end, fold the ledger's accumulators scaled by the part before
  the boundary into the open minute and carry the rest. The ledger keeps
  per-tick usage, so the split is a multiplication per accumulator.

### D4. In one response, system and workload rates divide by the same seconds

- **Severity: medium.** `unobserved` is the headline of coverage-by-window
  ("how much of the machine's CPU belongs to nobody"). It is wrong whenever
  the window holds time the daemon did not sample: after a restart for the
  length of the window, after a sleep (D1) and, by a little, always.
- **Mechanism.** Workload rates divide by wall time from the window's start,
  so unsampled time counts as zero use (`WorkloadAPI.swift:118-123`). System
  rates divide by the seconds of the history points in the window
  (`Daemon.systemTotals`), so unsampled time is left out. The route subtracts
  one from the other (`WorkloadAPI.swift:223-229`; `OverviewAPI.swift:75-89`).
  The same mismatch, smaller, comes from the time between the last tick and
  the request, which workloads count and the system does not. A window that
  includes downtime but no earlier stored minute divides by the time since
  the restart instead (`ringFrom = max(now − window, started)`), so even the
  workload denominator depends on whether a stored minute happens to fall
  inside the window.
- **Reproduction.** W `witnessDowntimeInflatesUnobserved`: five minutes at
  one core, 400 s down, five minutes at one core, every core-second
  attributed. `window=900` reports system 1.0 cores, workloads 0.6, unobserved
  0.4 (truth: 0). Harness: `*.window.unobserved_cores`,
  `restart.window.seconds`.
- **Smallest fix.** Divide both by the same seconds: either both by the
  observed seconds (and report `observed_seconds`), or both by the wall span;
  compute `unobserved` from core-seconds before dividing.

### D5. A window over an hour lists every workload that held memory or used CPU in it

- **Severity: medium.** `/v1/workloads?window=N` for N > 3600 answers from
  `wl_1m` alone. A workload with no "notable" minute in the window (under
  100 ms of CPU and 1 MiB of I/O a minute, memory unchanged by 10%) is not
  listed at all, so `sort=mem` over two hours omits an idle editor holding
  gigabytes. And the newest folds are not stored yet, so every rate is diluted.
- **Mechanism.** `DaemonAPI.totals`' `else` branch (`WorkloadAPI.swift:124-128`)
  reads only `Database.workloadTotals`; `Ledger.fold` writes a workload minute
  only when `notable` (`Ledger.swift:710`, `:892-902`); folds are written five
  at a time (`Daemon.swift:702`) while `seconds` runs to `now`.
- **Reproduction.** W `witnessLongWindowsMissRecentAndQuietWorkloads`: a busy
  workload reads 1.00 cores at `window=3600` and 0.95 at `window=3601`; a
  quiet workload holding 128 MiB is listed at 3600 and absent at 3601.
- **Smallest fix.** F2: take the last hour from the rings for every window
  and storage only before it; store a quiet workload's minute when it holds
  memory.

### D6. Series and process samples answer after a restart

- **Severity: medium.** After every restart (each deploy, each launchd
  respawn) the workload graph and the process sample route are blank, or show
  only the new life, for an hour, though the previous life's minutes are
  stored. `/v1/workloads` itself was fixed for this (🎯T7.1).
- **Mechanism.** `/v1/workloads/{key}/series` takes the ring path for any
  `from` within the last hour (`WorkloadAPI.swift:312`), and
  `/v1/processes/{id}/samples` does so whenever the process is live
  (`DaemonAPI.swift:400`). The new life's ring starts empty.
- **Reproduction.** W `witnessRestartBlanksSeriesAndProcessSamples`: after
  five minutes at one core and a 30 s restart, a 900 s series has 7 rows and
  30 core-seconds, the process samples have 7 five-second rows, and
  `/v1/workloads?window=900` reports 330 core-seconds. C
  `apiRestartSeriesDropsCommittedRecentHistory` shows the same with a stored
  minute and an empty ring. Harness: `restart.restored.series.cpu_core_seconds`.
- **Smallest fix.** Answer the part of the range before the ring's first
  point (or before `started`) from stored rows at `step: 60`, as `totals`
  does, and the rest from the ring.

### D7. A short window after a restart counts the stored minutes inside it

- **Severity: medium-low.** A restart usually completes inside the minute
  it began, so after every deploy the previous life's last partial minute
  (up to 60 s) is missing from every window of an hour or less for the next
  hour; and the stored part's start is rounded down to the minute, so up to
  a minute before the window is added.
- **Mechanism.** `storedSpan` ends at the start of the minute the daemon
  started in (`WorkloadAPI.swift:52`), and the previous life's final fold is
  stored at that very minute (`Daemon.stop`, `Daemon.swift:268-270`), so it is
  in neither the stored part nor the ring. `Daemon.storedWorkloadTotals`
  queries from `from` rounded down to the fold (`Daemon.swift:337`) but
  `seconds` is computed from the unrounded `from`.
- **Reproduction.** W `witnessSameMinuteRestartDropsPartialMinuteFromWindows`:
  90 s at one core, a 2 s restart inside the second minute, 15 s more:
  `window=300` reports 75 core-seconds (truth 105). Harness:
  `restart.restored.window.cpu_core_seconds` and `.written_bytes`.
- **Smallest fix.** Let the ring start at `started` and the stored part run
  to `started`, reading the restart's minute row scaled by the fraction of it
  before `started` (or, simpler, keep the restart's minute in the stored part
  and start the ring at the next fold); round `from` consistently in the
  query and in `seconds`.

### D8. Coverage includes the minutes not yet written

- **Severity: medium-low.** `/v1/coverage?window=60`, and the overview's
  coverage at its minimum window, are empty except at the instant a minute
  starts; `window=300` sees between none and four of its minutes, depending on
  where the five-fold batch stands (one in the witness). At its minimum
  window the overview says "no stored minutes in the window yet" for as long
  as it runs.
- **Mechanism.** `coverageJSON` reads `rule_1m` rows with `ts` in
  `[now − window, now)` (`Database.coverage`, `Database.swift:579-597`). The
  open minute is never stored, and folds are written five at a time.
- **Reproduction.** W `witnessCoverageMissesUnwrittenMinutes`: after 13.5
  minutes at one core, `window=60` has 0 minutes, `window=300` has 1 minute
  (60 core-seconds; truth 300), `window=900` has 10.
- **Smallest fix.** Add the rule accumulators of the unwritten folds and of
  the open minute (both in memory) to the stored rows, or report the covered
  span with the shares.

### D9. Minute and hour averages weight samples by the time they measured

- **Severity: low-medium.** `cpu_avg`, `gpu_avg`, `net_avg`, `disk_io_avg`
  and `mem_avg` in `sys_1m` and `sys_1h` are plain means of rows. A late tick
  under load is one row like a five-second one, so a busy minute reads idle:
  the witness's minute read 1.04% where the time-weighted figure is 3.41%.
  Hours average minutes, so a minute with one sample counts as much as a
  full one (C `storageUnequalMinuteWeightsChangeHourMean`: 50% where the
  sample mean is 7.7%).
- **Mechanism.** `avg(cpu)` over `sys_5s` (`Database.swift:173`) and
  `avg(cpu_avg)` over `sys_1m` (`:329`); the rows carry no duration (F1).
- **Reproduction.** W `witnessMinuteAverageIgnoresTickDuration`. Harness:
  `*.fold.sys_1m_cpu_avg` (none in `aligned`, where every tick is 5 s).
- **Smallest fix.** F1.

### D10. A backward clock step does not write a sample twice

- **Severity: low.** Needs a wall-clock step backwards across a minute
  boundary (a manual change, or a time sync that steps rather than slews).
  The open minute's samples are stored again, and `sys_5s` sums traffic on
  conflict, so their network and disk bytes double in `sys_5s`, `sys_1m` and
  the hour.
- **Mechanism.** `foldIfDue` keeps buffered samples newer than the new
  (earlier) minute (`buffered.removeAll { $0.ts < minute }`,
  `Daemon.swift:697`); when the clock passes the folded minute again they are
  selected a second time (`:696`) and upserted with
  `net_bytes = sys_5s.net_bytes + excluded.net_bytes` (`Database.swift:160`).
- **Reproduction.** W `witnessBackwardStepDoublesStoredTraffic`: an 8 s step
  back across a minute boundary; the row at the minute's first second holds
  10,000 bytes for a 5,000-byte interval, and `sys_5s` totals 140,000 for
  135,000 sent. Harness: `clock.fold.sys_5s_row_net`,
  `clock.fold.sys_5s_net_total`.
- **Smallest fix.** Remove the samples handed to a fold from `buffered` when
  they are selected (`buffered.removeAll { $0.ts >= current && $0.ts <
  current + foldSeconds }`), as well as those older than the new minute.
  Removing everything before `current + foldSeconds` would drop the
  not-yet-folded samples a backward step leaves in earlier minutes.

### D11. An hour row includes minutes written after its hour was first folded

- **Severity: low.** Needs a backward step across an hour boundary. The
  watermark `hour_folded_until` moves back, the hour is "folded" again, and
  `ON CONFLICT DO NOTHING` keeps the first row, so the minutes added in
  between never reach `wl_1h`, `proc_1h` or `sys_1h`; after 60 days (8 for
  processes) only the hour row remains and the loss is permanent.
- **Mechanism.** `hourly` writes `meta.hour_folded_until = currentHour`
  unconditionally (`Database.swift:365-368`) and inserts hour rows with
  `ON CONFLICT DO NOTHING` (`:335`, `:347`, `:359`).
- **Reproduction.** W `witnessBackwardStepAcrossHourLosesMinutesFromHours`:
  the watermark goes from 1900000800 to 1899997200; the hour's minutes hold
  605,000 ms and its `wl_1h` row 600,000; `sys_1m` 600,000 bytes and `sys_1h`
  595,000. C `storageLateMinuteCannotRepairCommittedHour` shows the storage
  half on its own. Harness: `clock.fold.wl_1h_equals_minutes`,
  `clock.fold.sys_1h_net_equals_minutes` (where a seed stepped back across
  an hour).
- **Smallest fix.** `max(folded, currentHour)` for the watermark, and
  `ON CONFLICT DO UPDATE SET` the recomputed values (as `sys_1m` already does),
  so that refolding an hour repairs it.

### D12. A failed CPU probe loses no system CPU

- **Severity: low.** `host_statistics` rarely fails. When it does, coverage's
  rule-0 CPU loses one interval: the failed tick records 0 and the next good
  tick's percent, measured over both intervals, is multiplied by one
  interval's seconds.
- **Mechanism.** `Daemon.swift:544-549` and `:588`.
- **Reproduction.** W `witnessFailedCPUProbeLosesSystemCPU`: 65 s at one
  core with one failed probe stores 60 core-seconds. Harness:
  `probes.coverage.total_core_seconds`, `probes.window.system_core_seconds`.
- **Smallest fix.** Same as D1: record busy ticks since the last good reading,
  not percent × this interval.

### D13. System totals after a restart weight each restored sample by what it measured

- **Severity: medium-low.** For an hour after every restart, `system` and
  `unobserved` in `/v1/workloads` and `/v1/overview` come partly from
  `sys_5s` rows reloaded into `history`. In the `restart` family, 73% of
  restored windows had their system core-seconds more than 10% wrong.
- **Mechanism.** Reloaded points have no `elapsed` (`Daemon.swift:232-234`),
  so `systemTotals` gives each the time since the previous point, capped at
  three ticks (`Daemon.swift:401-402`): a 130 s tick counts 15 s, a gap of
  downtime counts 15 s as observed, and the first point in a window is not
  clipped to the window's start. Rows a failed volume probe kept out of
  `sys_5s` are missing altogether.
- **Reproduction.** Harness: `restart.restored.window.system_core_seconds`
  (8,549 of 11,691 over 10%) and `.system_observed_seconds`; with no restore
  in the window the same comparisons match (`restart.window.system_core_seconds`:
  8 differences in 13,085, all from the threshold artefact noted in section 7).
- **Smallest fix.** F1: store each row's measured seconds and reload it.

### D14. Hours that are kept forever survive a long stop

- **Severity: low.** After more than 90 days stopped, the restart's hourly
  run starts its catch-up 90 days back (`Database.swift:321`), skips the last
  stored minutes, and then deletes them by retention, so system and workload
  hours that are kept forever are lost. C
  `storageCatchupMustPreserveForeverHours`: at 70 days both hours are kept, at
  91 neither. Fix: start at `min(folded, earliest)` for the tables kept
  forever, and apply the 90-day bound only to `proc_1h`.

### D15. The baseline tick charges memory to the machine as it does to the rules

- **Severity: low.** The first tick of each life calls `Ledger.tick`, which
  adds every process's memory × 5 s to `ruleMinute`, but not
  `recordSystem` (`Daemon.swift:530-538`), so the first minute after each
  restart has more process memory-seconds than machine memory-seconds. C
  `apiCoverageChargesBaselineMemoryWithoutSystemTime` shows a share of 2.0
  where 1.0 is the most possible, on a ledger fed as the daemon feeds it. Fix:
  call `recordSystem(cpuNs: 0, memBytes:, elapsed: tickSeconds)` on the
  baseline tick too (an `elapsed` of 0 would make the ring's rates divide by
  zero).

### D16. A live workload's idle process stays in its detail

- **Severity: low.** `/v1/workloads/{key}` lists processes from their rings;
  a process whose memory has not moved by 1 MiB and that used no CPU for an
  hour loses its ring (`Ledger.trimRings`, `Ledger.swift:799-810`) and drops
  out of `processes` while the workload still counts it in
  `live_processes` and its memory. C
  `apiIdleProcessLosesMemoryWhenItsSparseRingExpires`: `live_processes` 1,
  `processes_total` 0. Fix: keep the newest point of a live process's ring,
  as the workload ring already does (`Ledger.swift:813-815`).

## 4. Design findings that are not defects

### F1. No stored row records how long it measured

`sys_5s` has no duration column, and neither do the minute rows' inputs once
written. Every consumer that needs time weights invents them: `sys_1m` and
`sys_1h` average rows unweighted (D9), the history restored at startup
assumes at most 15 s per row (`Daemon.systemTotals`, `Daemon.swift:401-402`,
so a 75 s tick from before a restart counts as 15 s after it), and two rows in
one second cannot be merged by weight (F5). A late tick, which 🎯T14 made the
normal record on a saturated host, is exactly the row these shortcuts get
wrong.

Change: add `seconds REAL` to `sys_5s` (schema step 10, nullable for old
rows), weight `sys_1m`'s averages by it (`sum(cpu * seconds) / sum(seconds)`)
and `sys_1h`'s by a `seconds` column summed into `sys_1m`, and seed `history`
with it. Cost: one schema step, three SQL statements, the restore loop; about
8 bytes a row (0.1 MB a day).

### F2. Two answers to one question, chosen by window length

A window of an hour or less is answered from the rings, which hold every
measured tick of every workload. A longer window is answered from `wl_1m`,
which holds only "notable" workload minutes (`Ledger.notable(_:WorkloadState,…)`,
`Ledger.swift:892-902`: 100 ms of CPU, 1 MiB of I/O or network, or memory
that moved 10% since the last stored row), lags by up to five unwritten folds
and the open minute, and is quantized to ms and KiB. So `window=3600` and
`window=3601` differ in which workloads exist, how much memory they hold and
how much CPU they used (D5). Design section 8 says `wl_1m` has "one row per
active workload per minute"; the code applies the process-row rule to
workload rows as well.

Change: treat the stored path as the history before the ring, not as a
replacement for it: for any window, take the last hour from the rings and only
the part before the ring's start from storage (the 🎯T7.1 code already does
this split for the restart case). Separately, write a workload's minute row
whenever its accumulator is non-zero or it holds memory, without the 10%
condition, which the size budget in section 8 (30 workloads a minute) already
assumes. Cost: `DaemonAPI.totals` loses its `else` branch; `wl_1m` grows by
the quiet workloads, bounded by the live workload count.

### F3. Two clocks, no reconciliation

Durations come from `CLOCK_MONOTONIC` and placement from `Date()`, and
nothing compares them. A wall step is silently written into every table keyed
by time (D10, D11); the minute watermark (`currentMinute`) and the hour
watermark (`hour_folded_until`) both follow the wall clock backwards. Sleep
is the mirror case: the monotonic clock includes it, the CPU counters do not
(D1).

Change: in `Daemon.tick`, compare the wall delta with the monotonic delta.
When they differ by more than a second, close the open minute, drop the
buffered samples that were already folded, start a new baseline, and log the
step. Never let `hourly` move `hour_folded_until` backwards
(`max(folded, currentHour)`), and make the hour roll-up recompute
(`ON CONFLICT DO UPDATE SET col = excluded.col`, as `sys_1m` already does) so
a late minute repairs its hour instead of being ignored. Keep
`CLOCK_UPTIME_RAW` beside `CLOCK_MONOTONIC` so awake time is known. Cost: a
few lines in `tick` and `hourly`; one more clock read a tick.

### F4. Workload and system minutes use different boundaries

The ledger folds "what accumulated since the last fold" into the open minute
(I3), while system samples are filed by their own timestamp (I4). Coverage
compares rule-0 (from the ledger) with rules 1–8 (from the ledger) and is
consistent; but anything that sets `sys_1m` beside `wl_1m` for the same
minute is one tick off, and a late tick moves usage across minutes in one
table and not in the other.

Change: split a tick's usage across the minutes its interval spans, in
proportion to overlap, in both the ledger fold and the system rows; or, at
least, file both by the same rule. Cost: the ledger keeps two minute
accumulators while a tick straddles a boundary.

### F5. A same-second merge keeps the later sample's percentages

🎯T20 made the `sys_5s` upsert sum traffic, which is right, but CPU, GPU,
memory, disk I/O and swap are replaced by the later sample's, which may
describe 0.3 s (I14). Without a duration column (F1) the merge cannot weight
them. Change: with F1, `cpu = (cpu × seconds + excluded.cpu × excluded.seconds)
/ (seconds + excluded.seconds)`; peaks keep the maximum. Cost: the upsert's
`SET` list.

### F6. Readers of stored rows cannot tell how stale they are

Coverage (D8), windows over an hour (D5) and `/health rows` (section 6) all
read the result of batched writes, and none of them says that up to five
minutes are missing. Change: have these routes add the unwritten folds the
daemon holds in memory (`Daemon.unwritten`, already folded and ordered), or
report `stored_until`. Cost: a locked copy of `unwritten`; it holds at most
five folds.

### F7. Tests that pin the behaviour this report calls wrong

- `workloadSeriesUsesActualDurationAndOpenStart` (`SamplerTests.swift:242`)
  asserts that a series from `start + 5.25` returns the whole 75 s tick ending
  at `start + 80`: the unclipped window (D2) is the expected value.
- `workloadPeakKeepsAnEarlierFasterTick` and
  `samplerRecordsAnOverrunAtItsActualRate` check rates and peaks of a late
  tick, which are right, but nothing checks a window total across a late
  tick; `systemTotalsClipALongTickToTheRequestedWindow` checks the system's
  clipping and has no workload counterpart, which is how the two came to
  disagree (I10).
- No test drives a wall-clock step or a sleep through `Daemon.tick`, and no
  test reads a route after a restart except `/v1/workloads`.

Change: port the harness's reference (section 7) into `LoadmonDaemonKitTests`
as a property test on a few fixed seeds; it is about 150 lines without the
storage checks. Cost: a second of test time.

### F8. `AGENTS.md` describes `rows` wrongly

`AGENTS.md` says `rows` "is what the last minute fold wrote"; it is the last
batch of up to five folds (section 6). Change the sentence. No program reads
the field: Sentinel reads the overview's `health` section
(`sentinel/loadmon.go:451`), which has no `rows`.

## 5. Unconfirmed suspicions

1. **`Daemon.stop()` can race a tick that is still running.** `stop()` waits
   at most three seconds for the sampling thread (`Daemon.swift:263-266`),
   then reads and empties `buffered`, `unwritten` and `currentMinute`, which
   the sampling thread mutates without a lock (`Daemon.swift:643-706`), and
   closes the database. A tick that takes longer than three seconds (seen on
   this host under load 188, defect hunt of 2026-11-20) can append to arrays
   being copied on another thread, or queue a write after `database.close()`.
   Not reproduced: `loop()` uses the real `KernelProbe`, so a test cannot
   make a tick slow without changing product code. What would confirm it: a
   build with a delay injected into `Ledger.tick` and Thread Sanitizer.
2. **A backward wall step makes new processes look old.** `Entry.fresh`
   compares a new process's kernel start time with the wall time of the
   previous tick (`Ledger.swift:467`). After a backward step, a process that
   started after the previous tick can have a start time before it, so its
   first sample's CPU is dropped as if the daemon had started mid-life. Read
   only; the harness's processes never start mid-run.
3. **The 60-day window reads hour rows and misses the hour in progress.**
   `Database.workloadTotals` chooses `wl_1h` when `from` is older than 60 days
   (`Database.swift:491`), and `from` is exactly 60 days back whenever the
   caller asks for the maximum window and the store is older than that; hour
   rows exist only for folded hours. At most an hour in 60 days (0.07%). Read
   only; no witness was built because the harness would need 60 days of
   stored minutes.
4. **The reaped-children carry under a clock step or a sleep.** Pending
   credits expire after 60 s of wall time (`Ledger.swift:573`). A sleep or a
   forward step longer than that between a child's exit and its reaper's
   counter rise would drop a credit and count the child's CPU twice. Probably
   rare: matching runs before expiry within a tick (`Ledger.swift:563-573`),
   so only a rise that lands on a later tick than the post-sleep one is
   affected. Not exercised: the fake kernel has no children.
5. **Detector rates after a restart.** The first fold of a life passes
   `seconds = max(60, foldElapsed)` (`Daemon.swift:693`) though it may cover
   less than a minute, so rules see a lower rate for that fold. Incident
   evidence is an API value, but the rules were out of scope here.

## 6. What `/health`'s `rows` counts

`rows` is `DaemonSnapshot.lastFoldRows` (`DaemonAPI.swift:98`). It is set in
one place, `Daemon.writeFolds` (`Daemon.swift:739-741`), and only when a
batch of minute folds commits. The value is what `Database.writeMinutes`
returns (`Database.swift:130-146`): the sum, over every fold in the batch, of

- one per `sys_5s` upsert (one per system sample in the minute),
- `sqlite3_changes` after the `sys_1m` upsert (1, or 0 if the minute had no sample),
- one per `workload` insert and one per `proc` insert attempted, **even when
  `ON CONFLICT DO NOTHING` inserted nothing**,
- one per `proc_1m`, `wl_1m` and `rule_1m` row,
- the rows each `UPDATE proc SET ended` changed.

The `workload` `last_seen` and `ended` updates are not counted.

A batch is up to five folds (`Defaults.foldsPerWrite`), plus any earlier folds
whose write failed and are being retried (`pendingFolds`), written when five
have accumulated or when the hour changed (`Daemon.swift:702`), and at
shutdown. So `rows` is the size of the last committed batch, normally about
five minutes of rows. It is not "what the last minute fold wrote" (as
`AGENTS.md` says) and not a count of stored rows.

`lastFoldRows` starts at 0 in `Daemon.init` (`Daemon.swift:221`) and lives
only in memory. After a restart it reads 0 until the new life's first batch
commits: at the fifth minute boundary after the first processed tick, or at
the first hour change, whichever comes first, so for four to five minutes.
A write that fails, and an hourly-only write, leave it at its previous value
(a failure sets `foldError`, which `/health` reports as `stale`).

The observation in the brief (1,497 before a restart, 0 just after) is that
reset, not lost data: 1,497 is one five-minute batch at this host's usual
rate of about 300 rows a minute. The witness `witnessHealthRows` in
`Witnesses.swift` and the Codex witness
`apiHealthRowsRestartsAtZeroWithoutLosingStoredRows` both show it on a
scratch database. With three processes ticking every five seconds, the
witness read `rows` once a minute: `0, 0, 0, 0, 110, 110` in the first life
and `0, 0, 0, 0, 95, 95` after a three-second restart, while every row of the
first life stayed in the tables.

## 7. The differential harness

Files, all under `docs/analysis/sampling-correctness-2026-11-22/`:

- `run.py` copies `Sources/LoadmonKit` and `Sources/LoadmonDaemonKit` into a
  temporary package under `scratch-root`, adds the analysis tests, and runs
  `swift test --jobs 2 --no-parallel`. The copy differs from the repository in
  one way: in `LoadmonDaemonKit`, each `Date().timeIntervalSince1970` (23
  occurrences in 8 files; the counts are printed at the top of each run)
  reads `AnalysisClock.wall()`, which returns the real time unless a test sets
  it. The script checks that reversing the substitution gives back the
  repository's bytes, and prints the SHA-256 of every source file and the
  commit. Without this the daemon's `started`, `lastFoldAt` and the 60-day
  table choice read the real clock, and no timeline could restart.
- `Reference.swift` is the slow reference. It imports only Foundation and
  holds a flat tape of intervals built from the generator's ground truth.
  Every query scans the whole tape. Its contract is stated at the top of the
  file and in section 2: intervals are placed end-anchored on the wall clock,
  usage is spread evenly over an interval, a window or a minute takes each
  interval in proportion to overlap, system CPU is busy ticks / 100, and a
  system row is keyed by the second its tick ended in.
- `Differential.swift` drives the real `Daemon` (through `Daemon.tick`, the
  function the sampling thread calls, with a fake process source and fake
  host counters) and the reference side by side, then reads the API through
  `DaemonAPI.reply`, the function the HTTP server calls. Six families of
  seeded timelines (SplitMix64; seeds 1 to 16; 1,200 steps each):
  - `aligned`: five-second ticks starting on a minute, queried on a tick. The
    control: every comparison must match.
  - `steady`: ticks of 5.00 to 5.25 s at a random phase, with late ticks (12,
    30, 75, 130 s; 6%), ticks under 0.2 s (3%), two ticks in one second (4%)
    and failed listings (4%), queried at a random time between ticks.
  - `sleep`: steady plus sleeps of 600, 1,800 or 3,700 s with 5 s awake (1%).
  - `restart`: steady plus a stop and a new daemon on the same directory
    after 2, 30 or 400 s (1.2%).
  - `clock`: steady plus wall steps of +40, +4,000, −3, −40 or −130 s (1.5%).
  - `probes`: steady plus failed CPU probes (4%) and failed volume probes (4%).

  At every fifth step and every unusual one it compares `/v1/latest`,
  `/v1/processes/{id}`, `/v1/workloads?window=` 60, 300, 900 and 3600 (each
  workload's core-seconds and written bytes, `seconds`, `system`,
  `unobserved`, and `Daemon.systemTotals` directly), and
  `/v1/workloads/{key}/series` over 900 s. After the last step it stops the
  daemon and compares the stored tables (`wl_1m` per minute and in total,
  `wl_1h` against its minutes, `sys_5s` rows and traffic, `sys_1m` averages
  and traffic, `sys_1h` against its minutes), then starts a new daemon on the
  directory and compares `/v1/coverage` and `/v1/samples`.
- `Witnesses.swift` holds one deterministic reproduction per defect.
- `codex-2026-11-21/` holds the kept Codex files (section 8).

A field's name is `family[.restored].route.quantity`; `restored` marks
windows that reach back into an earlier life of the daemon. Every difference
beyond quantization is counted; `over1pct` and `over10pct` count those whose
error is more than 1% and 10% of the expected value.

### Results

Pueue 1674 (`results/pueue-1674-rerun.log`): 16 seeds × 1,200 steps per
family, 1,541 s. Each cell is differences / comparisons, with the number over
10% in brackets; `restart+r` is the restart family's windows that reach back
into an earlier life. Pueue 1656 (`results/pueue-1656-full.log`) ran the same
timelines with all witnesses and the Codex files. It counted 39 to 231 more
differences per family than 1674, in `latest`, `process`, the system totals
and the windows and stored rows around them; the first example of each
followed two 0.1 s ticks in a row. That was the harness's fault: it compared
the 0.2 s threshold in floating point where the product compares whole
nanoseconds. 1674 compares nanoseconds.

| Field | aligned | steady | sleep | restart | restart+r | clock | probes |
|---|---|---|---|---|---|---|---|
| `latest.cpu` | 0/3856 | 0/6295 | 0/6425 | 0/6176 | – | 0/6403 | 0/7325 |
| `latest.net_bytes_per_sec` | 0/3856 | 0/6295 | 0/6425 | 0/6176 | – | 0/6403 | 0/7325 |
| `process.cpu` | 0/11568 | 0/18885 | 0/19275 | 0/18528 | – | 0/19209 | 0/21975 |
| `window.cpu_core_seconds` | 0/30848 | 38976/50376 (8967) | 41969/51408 (10629) | 18643/26170 (6931) | 19772/23382 (3058) | 31439/51232 (10360) | 44809/58616 (9962) |
| `window.written_bytes` | 0/30848 | 37141/50376 (8202) | 40752/51408 (9831) | 17374/26170 (6180) | 18691/23382 (3135) | 30096/51232 (9208) | 43014/58616 (8961) |
| `series.cpu_core_seconds` | 0/7712 | 12587/12594 (12295) | 12772/12852 (11524) | 4078/4088 (3872) | 8293/8300 (8276) | 12613/12808 (11797) | 14644/14654 (14105) |
| `window.seconds` | 0/15424 | 0/25188 | 0/25704 | 465/13085 (169) | 1760/11691 (226) | 279/25616 (201) | 4/29308 (4) |
| `window.system_core_seconds` | 0/15424 | 0/25188 | 12306/25704 (11708) | 0/13085 | 11689/11691 (8549) | 2012/25616 (1106) | 22502/29308 (1179) |
| `window.system_observed_seconds` | 0/15424 | 0/25188 | 0/25704 | 0/13085 | 11688/11691 (8683) | 2012/25616 (1141) | 0/29308 |
| `window.system_cpu_cores` | 0/15424 | 25161/25188 (856) | 25689/25704 (12519) | 13060/13085 (2094) | 11691/11691 (7361) | 25607/25616 (10822) | 29292/29308 (1405) |
| `window.unobserved_cores` | 0/15424 | 24179/25188 (11708) | 24669/25704 (20194) | 12139/13085 (8581) | 11669/11691 (11210) | 24664/25616 (21131) | 28132/29308 (25325) |
| `fold.wl_1m_total_ms` | 0/32 | 0/32 | 0/32 | 0/32 | – | 0/32 | 0/32 |
| `fold.wl_1m_minute_ms` | 0/3187 | 5018/5129 (3184) | 15330/15478 (13473) | 5244/5417 (3395) | – | 4786/4914 (3113) | 4912/5037 (3073) |
| `fold.wl_1h_equals_minutes` | 0/64 | 0/96 | 0/289 | 0/108 | – | 7/191 (1) | 0/96 |
| `fold.sys_5s_net_total` | 0/16 | 0/16 | 0/16 | 0/16 | – | 16/16 | 16/16 |
| `fold.sys_5s_row_present` | 0/19200 | 0/17370 | 0/17427 | 0/17175 | – | 0/17336 | 719/17483 (719) |
| `fold.sys_5s_row_net` | 0/19200 | 0/17370 | 0/17427 | 0/17175 | – | 231/17336 (215) | 11/16764 (11) |
| `fold.sys_5s_row_cpu` | 0/19200 | 286/17370 (66) | 274/17427 (74) | 277/17175 (81) | – | 410/17336 (193) | 273/16764 (89) |
| `fold.sys_1m_net_equals_rows` | 0/1616 | 0/2260 | 0/2448 | 0/2360 | – | 1/2192 (1) | 0/2199 |
| `fold.sys_1m_cpu_avg` | 0/1616 | 1910/2260 (339) | 2003/2448 (399) | 1966/2360 (343) | – | 1868/2192 (307) | 1926/2204 (380) |
| `fold.sys_1h_net_equals_minutes` | 0/32 | 0/48 | 0/145 | 0/54 | – | 2/96 | 0/48 |
| `coverage.total_core_seconds` | 0/16 | 0/16 | 16/16 (16) | 0/16 | – | 1/16 | 16/16 |
| `samples.count` | 0/16 | 0/16 | 0/16 | 0/16 | – | 6/16 | 16/16 |

How each column reads:

- **`aligned`** (ticks exactly five seconds apart from a minute boundary,
  queried on a tick) matches the reference in every one of its 233,859
  comparisons. That is the harness's check on itself: with no late tick, no
  partial tick at a window edge and no boundary tick split across minutes, the
  reference and the product agree to the nanosecond and the byte.
- **The live values hold everywhere.** `latest.*` and `process.cpu`: 0
  differences in 36,480 and 109,440 comparisons across all six families,
  including late ticks, gaps, sleeps, restarts, steps and failed probes (I1).
  The system's window totals clip correctly: `window.system_core_seconds`
  and `.system_observed_seconds` match in `steady` and `restart`.
- **Stored totals hold except where a defect says otherwise.**
  `fold.wl_1m_total_ms` matches in every family (I5); `wl_1h` equals its
  minutes except in `clock` (D11); `sys_5s` traffic is exact except in `clock`
  (D10) and `probes` (a failed volume probe stores no row: documented);
  coverage's machine CPU is exact except in `sleep` (D1) and `probes` (D12).
- **Window CPU, writes and series** differ in every non-aligned family: D2
  (whole ticks at the window edge; series rows × 5 s), with D7 in `restart+r`
  and D6 in `restart+r`'s series (8,276 of 8,300 over 10%).
- **System rates and `unobserved`** differ in every non-aligned family. In
  `steady` most differences are under 10% (856 of 25,161): the window's
  workload rates count the seconds since the last tick, the system's do not
  (D4). In `sleep` they are D1 (12,519 over 10%); in `restart+r`, D13; in
  `probes`, D12. `unobserved` also inherits D2's overcount, which clamps it to
  0 (11,708 over 10% in `steady`).
- **`window.seconds`** differs in `restart` and `restart+r` (D4's
  "since the restart or since the window's start", D7's rounded start).
- **Minute rows** (`fold.wl_1m_minute_ms`) differ in every non-aligned
  family: D3. `fold.sys_1m_cpu_avg`: D9. `fold.sys_5s_row_cpu`: the same-second
  merge keeps the later CPU (F5), and in `clock`, a backward step that ends a
  tick in a second an earlier tick already used.
- **`clock`** is placed by the end-anchored contract, which the product does
  not claim to follow; its window and system figures are reported but are not
  findings by themselves. The storage-level differences are: D10
  (`sys_5s_row_net`, `sys_5s_net_total`), D11 (`wl_1h`, `sys_1h`), and one
  `sys_1m` minute whose traffic differs from its rows, because `Daemon.stop`
  writes every buffered sample under the current minute's batch
  (`Daemon.swift:268-270`) and so does not recompute the minute of a sample a
  backward step left behind (part of D10). `samples.count` and coverage in
  `clock` differ because after a net backward step some stored rows are dated
  after the final `now` and fall outside the query.

## 8. What was kept from the 2026-11-21 Codex partials

The four files in
`/Users/marcelo/master/analysis-partials-2026-11-21/loadmon-filler_analysis-2026-11-21/docs/analysis/`
were read in full and run unchanged (copied verbatim into
`sampling-correctness-2026-11-22/codex-2026-11-21/`; Pueue 1645).

| File | Verdict | Use here |
|---|---|---|
| `run_sampling_analysis.py` | Sound: copying the product sources into a throwaway package keeps analysis tests out of the repository's build. It could not simulate a restart, because `Daemon` reads the real clock for `started`. | Adapted into `run.py`, which adds the injectable wall clock (section 7) and proves the substitution is the only change. The original is not kept. |
| `APIAnalysis.swift` | Sound. All six tests pass and print what they claim. | Kept verbatim. Witnesses for D2 (`apiLongTickIncludesCPUOutsideRequestedWindow`, both the window and the series step), D6 (`apiRestartSeriesDropsCommittedRecentHistory`), D16, D15, and section 6 (`apiHealthRowsRestartsAtZeroWithoutLosingStoredRows`). |
| `StorageAnalysis.swift` | Sound. All five pass. | Kept verbatim. Witnesses for D11's storage half (`storageLateMinuteCannotRepairCommittedHour`), D14, D9's hour half, F5 (`storageDuplicateSecondLosesItsEarlierPeak`), and a control that holds (`storageRestartAndRepeatedHourlyConserveQuantizedTotals`). |
| `SamplingAnalysis.swift` | Partly sound. `boundaryAndGapReproductions` (D3) and `failedListingGapPreservesCounterTotal` (I1 holds) are right. `seededSamplingDifferential` fails its own `latest.cpu` expectation, and that failure is the harness's: its fake counters round each step separately (`busy += round(d × cores × 100)`), so the counter ratio is not `cores / ncpu` (9.5% read against 9.375% expected). Its window and minute mismatches are D2 and D3; its clock-jump expectations rest on a contract it never stated; it runs simulated time ahead of the real clock, so it cannot check a window across a restart. | Kept verbatim for the record. Its differential is replaced by `Differential.swift` and `Reference.swift`. |

## 9. Coverage

**Read in full:** `AGENTS.md`; `docs/design.md` sections 2, 6, 8 and 13;
the loadmon sections of `defect-hunts-2026-11-20.md` and the loadmon rows of
`spare-capacity.md`; the commit messages of `55c9fe1` and `ff4bb71`;
`Daemon.swift`, `Ledger.swift`, `Database.swift`, `DaemonAPI.swift`,
`WorkloadAPI.swift`, `SQLite.swift`, `loadmon-api/main.swift`; the four
Codex partials. There is no `~/.claude` rule file for Swift; `python.md`
was read for the runner.

**Skimmed:** `SystemProbe.swift` (the readings and the CPU probe),
`KernelProbe.swift` (the source protocol, its types, `HostProbe`),
`OverviewAPI.swift` (the workload, health and coverage sections),
`Config.swift` (parsing, development defaults), `Detector.fold` (its use of
fold seconds and rule-0 CPU), `Attribution.swift` (owner stamps),
`Policy.swift` (`RunningTree`), the tests named in F7, and Sentinel's
`loadmon.go` (what it reads from health).

**Not reached:** `Schema.swift` and the migrations; the rules, incidents
and their evidence (`Rules.swift`, `Incidents.swift`, `IncidentAPI.swift`);
profiles, locations and the disk census (`Profiles.swift`, `Locations.swift`,
`LocationMonitor.swift`, `VolumeWalk.swift`, `Projects.swift`); per-process
network (`Streams.swift`, `nettop`); GPU accounting; reaped-children
accounting beyond suspicion 4; the menu-bar app and `loadmonctl`; the HTTP
server in `LoadmonKit/API.swift`.

**Not exercised by the harness:** failed database writes and their retry
(the mutation audit covered `pendingFolds`); processes that start, exit or
reap children mid-run; per-process network and GPU; interface and disk
device changes (fixed and tested by 🎯T20); memory figures, because
`HostProbe.memory()` reads the real host and cannot be faked without changing
product code; the sampling thread itself (`Daemon.loop`), which only the
journeys run. No TLA+ model was written: the write pipeline is one serial
queue with one producer, and the parts with interleavings that matter here
(restarts, clock steps, late ticks) are covered by the seeded timelines; the
`stop()` race (suspicion 1) is the one concurrency question left, and it
needs a build with an injected delay, not a model.

**Untouched:** the installed LaunchAgent and LaunchDaemon, the running
app, the live API on port 18746 and the live data directory. Every daemon in
this analysis ran inside a test process on a scratch directory and served no
port. Builds and tests ran as Pueue tasks 1607 (failed to compile: a name
clash with the Codex files), 1645 (smoke) and 1656 (full), each with
`--jobs 2`.
