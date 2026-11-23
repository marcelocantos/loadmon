# Are the numbers loadmon's API reports right? (2026-11-22)

Read-only analysis of local `master` at `ff4bb71`. No product code or test
was changed. Supporting files are under
`docs/analysis/sampling-correctness-2026-11-22/`; they are copied into a
throwaway package to run, so `swift build` and `swift test` in the repository
never see them.

Status: in progress. Sections marked _pending_ are not written yet.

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
| I1 | Between a life's baseline and its last tick, every second of monotonic time lies in exactly one processed interval. | `Daemon.tick` moves `previous` only on a processed tick (`Daemon.swift:530-541`, `:581-586`); `Ledger.tick` returns nil on a failed listing and changes nothing. | Not by any path read. | **Holds**: by argument, and in the harness `latest.*` and `process.cpu` match the reference in every family (gaps, late ticks, sub-0.2 s ticks, failed listings, failed CPU probes). |
| I2 | On the wall clock, each interval is (tick time − measured duration, tick time], and intervals do not overlap. | Ticks take `now` from `Date()` and the duration from `CLOCK_MONOTONIC`. | A wall step: backward steps make intervals overlap, forward steps leave holes. Sleep is fine for placement, but see I6. | **Violated by design under clock steps** (no product code places intervals; the wall clock is trusted). Consequences are D10 and D11. |
| I3 | A minute row holds the usage of the part of each interval that lies in that minute. | `Ledger.fold(minute:)` called from `Daemon.foldIfDue` (`Daemon.swift:682-708`). | The fold closes "the minute that was open" and takes everything accumulated since the last fold, the tick that landed in the next minute included. A long tick goes whole to the open minute; every boundary tick goes to the earlier minute. | **Violated**: D3. Known as residue of 🎯T14. |
| I4 | Workload and system minute rows divide time the same way. | — | Workload rows use the open-minute rule (I3); system rows go by the tick's own timestamp (`buffered.filter`, `Daemon.swift:696`). The tick that opens a minute is in the earlier workload minute and the later system minute. | **Violated**, small (one tick per minute boundary); design finding F4. |
| I5 | Σ `wl_1m` over a workload = Σ of its interval CPU, to 1 ms per row. | Ledger accumulators are per tick and reset at each fold. | Quantization only (floor to ms and KiB per row), and minutes not written because the workload was not "notable" (F2). | **Holds** in the harness for CPU (busy workloads); quiet workloads lose their minutes (D5). |
| I6 | Rule-0 coverage CPU = the host's busy core-seconds. | `Ledger.recordSystem(cpuNs:)` with `cpu% × ncpu × seconds` (`Daemon.swift:588`). | `seconds` is monotonic time, which includes sleep; a failed CPU probe records 0 and the next tick's percent covers two intervals but is multiplied by one. | **Violated**: D1 (sleep), D12 (failed probe). |
| I7 | An hour row equals the sum of its minute rows. | `Database.hourly` (`Database.swift:307-380`), run after the minute write that follows an hour change. | `ON CONFLICT DO NOTHING` keeps the first hour row, and the watermark is set to the current hour even when that moves it back, so minutes written after their hour was folded never reach it. | **Violated** after a backward wall step across an hour: D11. Holds otherwise (harness). |
| I8 | Σ `sys_5s.net_bytes` = Σ interval traffic; `sys_1m` = Σ its `sys_5s`; `sys_1h` = Σ its `sys_1m`. | `writeMinuteRows` sums traffic on a timestamp conflict and recomputes `sys_1m` from `sys_5s`. | A sample written twice (backward step across a minute: D10); a tick whose volume probe failed stores no row, so its traffic is gone (documented by 🎯T17); I7's hour failure. | **Violated**: D10, D11; the volume case is documented. |
| I9 | Retention never deletes a minute an hour row still needs. | `hourly` folds before it deletes, and starts from the watermark. | The catch-up starts no earlier than 90 days back, while system and workload hours are kept forever; minutes of an already-folded hour (I7) are deleted unfolded. | **Violated** only after more than 90 days stopped (Codex witness, kept) or after a backward step (D11). Low. |
| I10 | A window (from, to] counts each interval's usage in proportion to its overlap, and its stored part counts the stored minutes inside it. | `Ledger.workloadTotals(since:)`, `processTotals`, `DaemonAPI.totals` (`WorkloadAPI.swift:77-159`). | Ring points are counted whole if they end inside the window; the stored part's start is rounded down to the minute (`Daemon.storedWorkloadTotals`, `Daemon.swift:337`); the restored span ends at the start of the restart's minute, which drops the previous life's part of that minute. | **Violated**: D2, D7. System totals clip correctly (`Daemon.systemTotals`), so the two disagree. |
| I11 | In one response, system and workload rates divide by the same seconds. | — | Workloads divide by wall time since the window start (downtime and sleep count as zero use); system totals divide by the observed seconds. `unobserved` subtracts one from the other. | **Violated**: D1, D4. |
| I12 | A route that answers from memory for the last hour also answers after a restart. | `/v1/workloads` restores from stored minutes (🎯T7.1). | `/v1/workloads/{key}/series` and `/v1/processes/{id}/samples` take the ring path for any range starting in the last hour, and the ring is empty after a restart. | **Violated**: D6. |
| I13 | Two samples in one second give one row whose traffic is the sum and whose other values describe both. | `sys_5s` upsert (`Database.swift:151-165`). | Traffic is summed (🎯T20's fix); CPU, GPU, memory and disk I/O are the later sample's, which may cover 0.3 s. | Traffic **holds**; the rest is design finding F5. |
| I14 | `/health rows` is the row count of the last committed write. | `Daemon.writeFolds` (`Daemon.swift:739-741`). | It counts a batch of up to five folds and counts no-op inserts; it is in-memory and reads 0 after a restart. | Holds as written in `design.md` 13.2; `AGENTS.md`'s description is wrong (section 6). |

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

- **Severity: high.** The laptop sleeps daily. After a one-hour sleep the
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
- **Smallest fix.** Record the host's busy time, not percent × wall:
  `recordSystem(cpuNs: busyTicksDelta × 1e9 / CLK_TCK)` (the counters already
  are core-time), or read `CLOCK_UPTIME_RAW` beside `CLOCK_MONOTONIC` and use
  the awake seconds for `recordSystem` and for the history point's `elapsed`.

_The remaining defects are written up below once the harness run confirms
their numbers; their mechanisms are listed in section 2 (D2 to D12)._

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
describe 0.3 s (I13). Without a duration column (F1) the merge cannot weight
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
scratch database (section 7 has the output).

## 7. The differential harness

_pending_

## 8. What was kept from the 2026-11-21 Codex partials

_pending_

## 9. Coverage

_pending_
