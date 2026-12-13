# State machines lens

Date: 2026-12-06. Lens: `state-machines`, version 1. Mode: analysis (no `--apply`).
Product kind: a sampling daemon (`loadmon-api`), a menu-bar client, and a
privileged read-only helper (`loadmond`). The lens applies.

This pass did not build, test, start a server, or call the running daemon.
The targets below were filed through bullseye; the ids are under Filed.
Every count is **by reading**.

## Baseline

The lens's numbers are structural. The gate they would lock is `make test`,
which runs unit tests and then the daemon journeys ([Makefile](Makefile)
lines 8–17). Nothing in the unit suite enumerates `(state, event)` pairs.
Journeys that drive a live daemon were not run in this pass.

| Lifecycle | Where state lives | State-bearing fields | Decision / mutation sites | Representable vs legal | History (git) | Transitions covered by tests, by reading |
|---|---|---|---|---|---|---|
| Incident | `Incident` + `IncidentBook` | 4 phase fields | 1 function, plus load/save | 8 phase combos, 3 legal | schema 6 collapsed the notifier states | 6 of the designed transitions; no full table |
| Driver | `T3Thread` + two maps on `Detector` | 6 stored, 1 enum derived | 3 | enum has 4 values; raw thread has unread flags | design asked for one table; notifier removal left the split | rule *given* a state; derivation untested |
| Project run | `ProfileBook` maps | 5 stores per project | 2 functions | product 48 (queue length unbounded); design names 4 phases | back-to-back runs fixed once | happy paths; failed walk untested |
| Workload membership | `WorkloadState` inside `Ledger` | 3 (`live`, `anchorGoneAt`, `endedAt`) | 3 (`join`, `leave`, end of `tick`) | counter × two timestamps | reap / restart / double-count fixes, now tested | many tick tests; not a phase table |
| Census walk | `OccupancyWalker` + `OccupancyTree` + `CensusStore` | 4 flags plus checkpoint files | the `loop` / `walk` script | `scanning` independent of `stopped` | resume, blocking, hard links | checkpoint resume; walker phase untested |
| Location jobs | `LocationMonitor` | `resolving` + `inFlight` set | set at schedule, cleared at the bottom of each job | one flag per job, no phase | none naming these flags | no test reads `inFlight` or `resolving` |
| Root probe | server, client, `ProbedProcessSource` | `stopping`, two `connectedState`s, fd | start/stop/connect | two connection booleans | opt-in helper added 2026-12-02 | socket tests; not a phase table |
| System-probe UI | `SystemProbeState` | 1 enum | 1 pure function | 4 values; 8 inputs | none | 6 of 8 inputs |
| Sampler stop / capture | `Daemon.stopping` + capture sequence | 1 boolean + log cursor | `start`/`stop`/`loop` | two-state | failed listing, rolled-back fold, replay | sampler tests exist |

## Lifecycles

### Incident — explicit machine

`IncidentState` is `open` or `resolved` ([Incidents.swift](Sources/LoadmonDaemonKit/Incidents.swift) lines 9–11).
One pair is open at a time. `IncidentBook.step` (lines 124–190) is the only
in-memory transition. It implements the table in [docs/design.md](docs/design.md)
section 10.2: open, severity change, clear after a continuous `clearAfterSeconds`
(default 300, [Config.swift](Sources/LoadmonDaemonKit/Config.swift) line 8),
resolve because the workload ended, reopen inside `cooldownSeconds` (default
3600, line 9).

Phase fields on one incident, by reading lines 49–54: `state` (2), `resolved`
present or not (2), `clearSince` present or not (2), `severity` (3, orthogonal).
Phase product is **8**. Legal from `step` and section 10.2:

- `open`, `resolved == nil`, `clearSince == nil`
- `open`, `resolved == nil`, `clearSince` set (clearing)
- `resolved`, `resolved` set, `clearSince == nil`

**3 legal, 5 representable and unused.** `Incident.init` (lines 59–70) accepts
all 8. Schema 6 checks only `state IN ('open', 'resolved')`
([Schema.swift](Sources/LoadmonDaemonKit/Schema.swift) lines 303–306) and leaves
both timestamps nullable. `Database.incident` (lines 818–828) loads any of the 8.
`saveIncidents` (lines 722–741) writes them back. `setProcesses` (lines 193–196)
does not touch phase.

`IncidentBook` also keeps `open`, `lastResolved`, and `nextID` (lines 104–106).
A new open does not remove `lastResolved` (lines 141–156); the next resolve
overwrites it (line 185).

Tests, by reading [IncidentsTests.swift](Tests/LoadmonDaemonKitTests/IncidentsTests.swift):
open-while-firing (line 38), severity (48), clear with a break (57), workload
ended (70), reopen inside cooldown and a new id after it (79), nil-workload
open (99), rebuild from stored open rows (105). Not covered: fire during a
clear (the reset at line 155), clear that has started but not elapsed, a
machine-wide incident resolving only by clear (`workload == nil` never
"ends", line 161), or a stored row in one of the 5 illegal combos.
No test walks every `(state, event)` pair.

History: `5f6d26e` (2026-11-15) deleted `notified` / `reminded` / `escalated`
and the notifier. The comment above schema step 3 (lines 211–212) still says
`owner_problem` and `agent_escalated` keep the machine whole across a restart.
Those columns are not in the schema 6 table. Stale comment only.

### Driver — three derivations, no table

`DriverState` is a proper enum: `active`, `idle(since)`, `gone(since)`,
`unknown` ([Rules.swift](Sources/LoadmonDaemonKit/Rules.swift) lines 48–69).
Nothing in the daemon stores that enum. It is rebuilt:

1. `Detector.fold` lines 135–159, from kind, `threads`, `goneSince`, and
   `batch.agentLive`.
2. `Detector.poll` lines 375–380, which writes `idleSince` from the previous
   poll (`running` now means `since = now`, otherwise keep the old `since`).
3. `Detector.driver` lines 418–426, which returns the strings `"unknown"`,
   `"active"`, `"idle"`, or `"gone"` and drops `since`.

`running` itself is one expression: `status == "running" || activeRunID != nil`
([Command.swift](Sources/LoadmonDaemonKit/Command.swift) line 85). `status` is
an open string (line 78, parsed at 92). `archived` and `settled` are stored
(lines 80–81, 97–98). `tellable` (line 87) is the only reader of those two
booleans, and nothing in the repo calls `tellable` (search of `*.swift`).
**4 combinations of `archived` × `settled` are representable and unread.**
Design 7.5 says to record them. It does not say they change the driver state.
Using them would be a new transition.

`goneSince` is written only for `claude` / `owner` / `agent` (lines 146–154)
and filtered to live keys (line 159). A `t3` key uses `threads` instead.
The two arms are the split that [docs/design.md](docs/design.md) line 1707
asked to be one table, before the notifier was removed.

By reading, `fold` and `driver()` agree on the label whenever both see the
same `running` bit. They can still drift: `driver()` omits `since`, and a
`goneSince` hit is only reached when `threads` has no entry (lines 421–425).
No test constructs a `Detector` poll. [RulesTests.swift](Tests/LoadmonDaemonKitTests/RulesTests.swift)
line 45 feeds a finished `DriverState` into `orphan`. The derivation is untested.

### Project run — maps, not a phase

Per project, [Profiles.swift](Sources/LoadmonDaemonKit/Profiles.swift) lines 193–201:

- `active`: absent, or a `RunState` with `sizeBefore` nil or set (3)
- `settlingRuns`: empty or not (2 here; the array is unbounded)
- `measuring`: in the set or not (2)
- `alerts`: absent or set (2)
- `sizes`: absent or set (2)

Product of those, by reading: **48**, and more once the settling queue has
more than one run. Section 24.2 names four phases: idle, in a run, settling
after `runQuietSeconds`, alert standing. `observe` (lines 235–294) and
`measured` (lines 297–332) are the two mutators. A project may be in `active`
and `settlingRuns` together (back-to-back). `request` (lines 334–336) will
not ask again while `measuring` contains the project, so a walk that never
calls `measured` leaves the project unmeasured until restart. `measured`
clears that flag even when `bytes` is nil (line 299) and can complete the
settling run with `sizeAfter == nil` (lines 302–309), which `judge` then
ignores (line 349).

Tests, by reading [ProfilesTests.swift](Tests/LoadmonDaemonKitTests/ProfilesTests.swift):
a run's start and quiet end (line 109), alert until the space is gone (305),
back-to-back runs (482). No test passes `bytes: nil`.

History: `ff4bb71` (2026-11-21) records finding 16, back-to-back runs keeping
each other's measurements, with `backToBackRunsKeepTheirOwnMeasurements`.

### Workload membership — already one reconciliation a tick

`Ledger.tick` re-lists the kernel and reconciles `entries` ([Ledger.swift](Sources/LoadmonDaemonKit/Ledger.swift) from line 470). That is the shape this lens asks for. `WorkloadState` (lines 235–244) still carries `live` (a counter), `anchorGoneAt`, and `endedAt`. `join` (line 989) increments `live` and clears `endedAt`. `leave` (line 995) decrements with a floor of 0. The end of `tick` (lines 635–640) sets `endedAt` when `live == 0` and sets `anchorGoneAt` once, never clearing it.

After a tick the intended pairs are `(live > 0, endedAt == nil)` and `(live == 0, endedAt` set`)`. `live > 0` with `endedAt` set is representable if `leave` floors away a double decrement and a later `join` does not clear a stale `endedAt` on a different path; `join` does clear it (line 990). `anchorGoneAt` set while the anchor is still in `entries` is not written (line 637). The counter can still disagree with the number of `Entry` values in that workload, because `leave` floors.

Not a candidate. [LedgerTests.swift](Tests/LoadmonDaemonKitTests/LedgerTests.swift) has 27 tests by reading `@Test func`, including same-tick reap, zombie, restart, and pid reuse. History of this lifecycle, not of a flag pile: `55c9fe1` (failed listing must not look like every process exited; rolled-back minute retried), `ff4bb71` (zombie reaped after the listing counted twice; one sampler per data directory via `flock`).

### Census walk — a script around a checkpoint

`OccupancyWalker` ( [VolumeWalk.swift](Sources/LoadmonDaemonKit/VolumeWalk.swift) lines 382–565) is a sequence: restore snapshot, maybe resume a `CensusStore.Walk`, sleep until the daily deadline or a request, walk, publish, save, repeat. Flags, by reading:

- `stopped` (line 393), set in `stop` (418–421), read as `isStopping` (430–434)
- `published.scanning` (set true at line 509, false at 535 or inside `replace` at 309, forced false on `restore` at 278)
- `requested` (line 396; set at 440; cleared at 447 and again at 523)
- `lastStarted` against `requestGap` (lines 386, 449–451)

`scanning == true` and `stopped == true` is representable for the whole walk after `stop`. `waitForStop` gives up after 2 seconds (lines 424–427) so a stuck volume read does not block launchd. Checkpoint resume is real: `CensusStore.loadWalk` ([CensusStore.swift](Sources/LoadmonDaemonKit/CensusStore.swift) lines 53–72) and `aCheckpointResumesAtTheNextDirectoryAndRemembersHardLinks` ([VolumeWalkTests.swift](Tests/LoadmonDaemonKitTests/VolumeWalkTests.swift) line 135). No test drives `stopped` × `scanning` × `requested`.

A request during a walk is kept, then `takeRequest` drops it when `lastStarted` is inside `requestGap` (default 30 minutes, lines 386 and 449–451). That suppression is the comment at lines 436–437, and the mutation audit names `journeyAWorseDiskLevelStartsACensus` as the test that a request is not discarded outright. The journey was not run here.

History: `1f1bbf2` (2026-12-04) persist and resume across restarts; `19276ba` (2026-10-26) the walk must not block the process list; `ff4bb71` hard-linked blocks counted once.

### Location jobs — flags cleared only on the success path's last lines

`LocationMonitor` schedules work under the lock and runs it on one queue ([LocationMonitor.swift](Sources/LoadmonDaemonKit/LocationMonitor.swift) lines 244–288).

- `resolving` set true at line 246, set false at the end of `resolve` (line 377). No `defer`.
- `inFlight` inserted at lines 256, 263, 269, 277. Removed at the end of `measureLocation` (413), `measureCandidate` (422), `pollSpyder` (432), `pollSimulatorLeases` (455). No `defer`.

An early return added later leaves the flag set, and the guard `inFlight.insert(...).inserted` (and `if !resolving`) never schedules that job again until restart. By reading, today's bodies have no early return before the clear. `savedAt` / `candidatesSavedAt` move forward before `saveState` (lines 282–289), so a failed save waits an hour (`saveSeconds`, line 28) or six (`candidateSaveSeconds`, line 29).

Search of `Tests/**/*.swift` finds no `inFlight`. `LocationBook.measured` ([Locations.swift](Sources/LoadmonDaemonKit/Locations.swift) lines 323–360) is a single function for growth and alert clear. That book is in good shape; the job flags are not.

### Sampler stop and capture — two-state, recovery already exists

`Daemon.stopping` ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift) line 142, set at 328) is one boolean. The lens does not treat that as a finding. Startup replays the capture log and reserves ids the database has not indexed (lines 168–201). `55c9fe1` retries a rolled-back minute fold. `46671d5` keeps hourly history behind that replay. Health `empty` / `ok` / `stale` is derived in `DaemonAPI.staleReason` and `healthJSON` ([DaemonAPI.swift](Sources/LoadmonDaemonKit/DaemonAPI.swift) lines 83–90 and 142–144), not stored.

### Menu bar

SwiftUI `@State` and AppKit popover visibility are the framework's lifecycle. Not a finding.

## Security-sensitive, reported only

No target below proposes a change to these.

**Root probe.** `RootProbeServer` holds `stopping` and `listenFD` ([RootProbe.swift](Sources/LoadmonDaemonKit/RootProbe.swift) lines 168–169, 213, 222–227). When `geteuid() == 0` the socket is `chmod` `0o666` (line 202); `LOCAL_PEERCRED` and `permits` (lines 241–248) decide the peer. `RootProbeClient.connectedState` (line 336, written at 368, 386, 391, 407) and `ProbedProcessSource.connectedState` (line 441, written at 479, 503, 516) are two booleans for one socket. [RootProbeTests.swift](Tests/LoadmonDaemonKitTests/RootProbeTests.swift) covers allow and refuse. Not proposed.

**System-probe registration.** `SystemProbeState` is already an enum with one pure `resolve` ([SystemProbeControl.swift](Sources/Loadmon/SystemProbeControl.swift) lines 10–24). `daemonConnected` forces `.active` for every `SMAppService.Status`. Inputs are 4 statuses × 2 connection bits = **8**. [CulpritsViewTests.swift](Tests/LoadmonTests/CulpritsViewTests.swift) lines 136–143 cover 6. Missing, by reading: `.notFound` and `.requiresApproval` with `daemonConnected == true`. `presentDialog` registers and unregisters the privileged helper (lines 91–153). Not proposed.

**Signing.** [scripts/sign.sh](scripts/sign.sh) is the Developer ID path named in [AGENTS.md](AGENTS.md). It is a script, not a lifecycle. Not proposed.

**Sentinel hints.** Drop-on-failure is specified ([docs/design.md](docs/design.md) section 11; [SentinelEvents.swift](Sources/LoadmonDaemonKit/SentinelEvents.swift) lines 47–96). Not a finding. `pending` is not decremented if `self` is nil (lines 88–91); that is deallocation, not a live stall.

## Rank

Share is structural, not a profile: how many extra states the fields admit, how many places write them, and whether a lifecycle fix has already landed as another flag.

1. Driver derivation. 3 sites, 4 unread flag combinations, zero tests of the derivation. Highest drift risk.
2. Project run. 48 combinations against 4 named phases, failed walk untested, one prior measurement bug (`ff4bb71`).
3. Census scheduler. Checkpoint resume exists; the loop around it is still flags and a script, with three historical fixes.
4. Location job flags. Small, mechanical, untested.
5. Incident illegal rows. The machine is the one that already matches the lens; the gap is the 5 unloaded combinations and the missing table.

## Targets to file

Ratchet first. Each later target depends on it. Do not implement the design ones in an unattended pass.

### Ratchet — characterisation of today's transitions

**Mechanical gate.** A test in `make test` drives the transitions below and records the resulting state and effects. A later edit that changes a result fails the test. Tolerance is exact equality with the recorded result, not a numeric band. Before numbers are the table in Baseline.

Cover, from the code as it is today:

- Incident: the six transitions section 10.2 names, plus "neither" while a clear is in progress, plus fire during a clear.
- Driver: for each of `t3` and one non-`t3` agent kind, poll missing, poll failed, running, not running, `agentLive` true and false. Assert the `DriverState` `fold` would build and the string `driver()` returns.
- Profile: the `observe` / `measured` pairs the three tests already hit, plus `measured` with `bytes == nil`.
- Census: `restore` forces `scanning == false`; a checkpoint round-trips the cursor (already in `aCheckpointResumesAtTheNextDirectoryAndRemembersHardLinks`).
- Location: after each job function returns, `resolving` is false or the key is absent from `inFlight`.

Wire it by adding the test to the `swift test` target. No new gate.

### Driver state is one function

**Mechanical.** Move the mapping in `Detector.fold` (lines 135–159), the `idleSince` update in `poll` (lines 375–380), and `driver()` (lines 418–426) behind one pure function. `running` stays the expression at [Command.swift](Sources/LoadmonDaemonKit/Command.swift) line 85. `archived` and `settled` stay stored and still do not affect the result.

Acceptance: the characterisation test above passes with unchanged outputs. The three call sites do not each contain a `switch` on kind. `DriverState` still has 4 cases.

Out of scope, owner decision if anyone wants it: treating `archived` or `settled` as `gone`. That is a new transition.

### Reject illegal incident rows

**Mechanical.** `Incident.init` and `Database.incident` accept only the 3 legal phase combos. Legal rows round-trip with the same id, state, timestamps, and events. A stored row outside those 3 is not loaded as an open or reopenable incident.

Acceptance: representable phase combos that load drop from 8 to 3. The characterisation transitions are unchanged. Add the missing pairs (fire during clear, clear in progress, nil-workload clear) to that test.

### Location job flags clear on every exit

**Mechanical.** `resolve` and the four `inFlight` jobs clear their flag in `defer`, so a future early return cannot stick the job. Successful measurements, alerts, and save timing stay as they are. Do not change the hour / six-hour save clocks in this target (moving `savedAt` to after a successful save changes durability; that is design).

Acceptance: characterisation asserts the flag is clear when each function returns, including when the walk or fetch fails. `inFlight` and `resolving` are still the only job-phase fields (2), not a new enum.

### Project run phase

**Design. Owner decision required.** Replace `active` × `settlingRuns` × `measuring` with one sum type per project (idle, running, settling) and treat "a size is needed" as desired state that a single walker converges on, including `bytes == nil`. Evidence: the 48-combination product, the untested nil walk, and `ff4bb71` finding 16.

Acceptance, if the owner wants it: representable phase combinations equal the variants of that type. A test kills the walker mid-measure and asserts the next `observe` converges to the same completed run or the same still-running run. Persisted `ProjectRun` rows stay readable. Do not change quieting or alert thresholds in the same change.

### Census scheduler

**Design. Owner decision required.** Keep `CensusStore` checkpoints. Replace `stopped` × `scanning` × `requested` × deadline with one phase (idle, walking, stopping) and a desired freshness. Evidence: `1f1bbf2`, `19276ba`, `ff4bb71`, and the absence of a walker-phase test. `requestGap` stays the suppression it is (lines 436–451); changing it is a behaviour change and stays out unless the owner asks.

Acceptance, if the owner wants it: a test stops during a walk, a test fails a checkpoint write, and a test requests during a walk; each rerun ends at idle with `scanning == false` and either the previous snapshot or a newer one from the same volume. Publish rules stay those of `replace` (a cancelled walk does not publish, line 290).

## Filed

- 🎯T56, ratchet, mechanical. Characterisation of today's transitions. Each candidate depends on it.
- 🎯T58, driver state, mechanical. Depends on 🎯T56. 🎯T31 already covers the T3 poll's cost, so this target only collapses the derivation.
- 🎯T59, illegal incident rows, mechanical. Depends on 🎯T56 and on 🎯T2.4, which already holds the incident machine.
- 🎯T60, location job flags, mechanical. Depends on 🎯T56.
- 🎯T61, project run phase, design. Depends on 🎯T56. 🎯T2.10 already holds envelope and quieting behaviour.
- 🎯T57, census scheduler, design. Depends on 🎯T56 and on 🎯T2.8.1, which already holds checkpoint resume.

Nothing filed for the security-sensitive section.

## Seen, not examined

- Write amplification, capture bytes, and sampler CPU. That is the `write-path` and `steady-state` lenses.
- `Entry.measured`, rings, and minute rollups inside `Ledger.tick`. The tick is already a reconciliation; the tests listed above pin the counters.
- Duplicate retry logic: Sentinel drops, the probe client retries once ( [RootProbe.swift](Sources/LoadmonDaemonKit/RootProbe.swift) lines 398–413), capture index retries a rolled-back fold. Not compared.

## Skipped

- Runtime baseline, `swift test`, `make supervise`, and `GET /health`. The host was treated as too loaded to build or to touch the live daemon. Transition coverage is from reading the tests, not from a run.
- Bullseye, during the analysis. The ids are under Filed.
