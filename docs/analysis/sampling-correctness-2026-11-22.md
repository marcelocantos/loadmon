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

_pending_

## 3. Confirmed defects

_pending_

## 4. Design findings

_pending_

## 5. Unconfirmed suspicions

_pending_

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
