# Sampling corrections from the 2026-11-22 hunt

Base: local master `ff4bb71`. Source report: branch
`filler/analysis-2026-11-22`, commit `5085f58`,
`docs/analysis/sampling-correctness-2026-11-22.md` (read only).

Scope: D2 (medium-high) and its interval-accounting relatives D3 and D4.
D1 is conditional, not yet confirmed. Other medium findings D5 and D6
concern storage/ring source selection rather than interval accounting and
are left for a separate slice. Lower-severity findings remain outside this
slice, including the restart-minute loss (D7), unwritten coverage (D8),
missing stored durations (D9/D13), clock steps (D10/D11), failed probes
(D12), long retention (D14), baseline memory (D15), and sparse idle process
detail (D16).

## D1: unconfirmed, unchanged

The report's sleep witness supplies synthetic host counters that stop in
sleep. It does not measure Darwin's behavior. A decisive measurement needs
`host_statistics(HOST_CPU_LOAD_INFO)` before and after a real sleep/wake
cycle, with both continuous and awake clock deltas. This task forbids live
system interaction beyond tests; putting this shared host to sleep would
also interrupt other work. No sleep was induced and no premise-dependent
fix was made. The fake witness cannot confirm this finding.

## D2: clip measured intervals

Reproduced in the repository suite before changing product code:
`swift test --jobs 2 --no-parallel --filter
"workloadAndProcessWindowsClipAnOverrun|workloadSeriesConservesUsageAtBothWindowEdges"`
(Pueue 1481): `Test run with 2 tests in 0 suites failed ... with 16 issues`.
The 60-second window included 75 seconds of CPU and writes; series rates
multiplied by the advertised step lost 55 seconds of a 60-second window.

Workload and process totals now scale cumulative counters by interval
overlap, preserving gauge maxima and measured peaks. Their consumers
include workload lists/details, the overview and incident evidence.
The workload series resamples intervals to its existing fixed step and
five columns, so integrations conserve CPU and writes at both query edges.
Partial buckets use CPU divided by the advertised step. No wire format or
schema change is needed.

Pueue 1484 passed all four initial D2 checks. The additional incident
upper-bound reproduction, `incidentEvidenceClipsAtTheFoldBeingEvaluated`,
failed twice in Pueue 1494: CPU and writes included the part after the
minute being evaluated. `heaviest` now passes that minute's end into the
same overlap calculation. Pueue 1498 reports that test passed.

## D3: partition minute accumulators

`swift test --jobs 2 --no-parallel --filter
"minuteFoldsSplitTicksAcrossEveryBoundary|systemAndWorkloadsUseTheSameWindowSeconds"`
(Pueue 1490) failed with eight issues: four for D3 and four for D4.
D3 stored `[195000]` CPU milliseconds where the interval requires
`[60000, 60000, 60000, 15000]`. Earlier attempts 1486 and 1489 failed to
compile the new tests, so they are not reproduction evidence.

Minute accumulators now retain tick intervals until folded, drain only
the part before each boundary, and carry exact integer counter remainders.
The daemon closes every elapsed minute, including when the first measured
tick is late. Processes, workloads and coverage rules share this path.
Exited processes remain available until their final slice is folded.
Peaks retain their original measured rate, and memory remains a gauge.
System storage keeps its existing end-timestamp convention; this does not
fix duration-weighted system rows (F1/F4, D9/D13).

`minuteFoldsSplitTicksAcrossEveryBoundary` passed both first-tick cases in
Pueue 1498. `minuteSlicesConserveAllCountersAndKeepGauges` and
`exitedProcessesAndCoverageRetainEveryMinuteSlice` also passed there,
covering own/reaped CPU, read/write bytes, GPU, network, memory-seconds,
coverage, peaks, exit markers and shutdown remainders.

## D4: use one wall span for window rates

Pueue 1490 reproduced false unobserved CPU in both workload-list and
overview replies when the request trails the last tick by twenty seconds.
Both now divide CPU by the requested wall span, with unsampled time counted
consistently as zero usage. The short-window denominator is independent of
startup time and stored-row presence. Process detail and incident evidence
use the same wall-window convention. System `mem_bytes` is a level, so it
stays the average over the samples' own time (`max(observed seconds, tick)`)
and is not diluted by that unsampled tail. Restored-duration and restart-minute
numerator errors (D7/D13) remain outside this fix.

`systemAndWorkloadsUseTheSameWindowSeconds` passed in Pueue 1498 for 60-
and 300-second windows on both routes: attributed and system CPU agree,
and unobserved CPU is zero for the fully attributed input.

## Separate rule-window finding

Recorded as identified target 🎯T25, not fixed here. `Rules.swift` selects
only folds whose *start* is within a rule window, then requires their
total duration to cover that entire window. An 80-second rule cannot
establish coverage from normal 60-second folds. The previously misplaced
80-second sampler fold happened to satisfy that test. Pueue 1493 exposed
this limitation after D3's correction. The sampler's existing duration
regression now uses an aligned 120-second rule, verifies it does not fire
after only 60 seconds have closed, then fires at 120 seconds; it passed
in Pueue 1498. Fixing non-aligned rule windows remains reviewer-visible
residue rather than silently changing rule semantics in this slice.

## Health `rows`: correct the documentation

Chose AGENTS.md correction rather than changing the field's semantics.
`DaemonSnapshot.lastFoldRows` starts at zero; `writeFolds` replaces it only
after `Database.writeMinutes` commits. The returned count sums a batch's
row operations, including attempted no-op inserts. A long tick's catch-up
or failed-write retries can produce more than the normal five folds.
Persisting the count or replacing it with a database row total would
change this diagnostic's meaning without repairing any lost samples.
AGENTS.md now explicitly documents the batch, attempted inserts, in-memory
lifetime and restart reset. The API behavior and schema stay unchanged.

Verification is source tracing at `Daemon.swift`'s snapshot initializer and
`writeFolds`, and `Database.swift`'s `writeMinutes`/`writeMinuteRows`, matching
section 6 of the hunt report. No live health request was made. Target
🎯T26 remains identified for review.

## Verification scope

All sampling fixtures use private test directories and fake process/host
counter readings. A journey exception applies to exact interval arithmetic:
deterministic inputs and API route replies decide it; scheduling a real
host cannot reliably produce the required 75-second overrun or exact CPU
usage. Live daemon, installed services, live data, provider commands and
deployment are expressly excluded from this task. All 167 daemon-package
tests passed in Pueue 1496. The subsequent final edge checks passed in
Pueue 1498: `Test run with 7 tests in 0 suites passed` (including the two
first-tick cases). Targets 🎯T22–🎯T24 remain identified for independent
review. The full suite runs once at the end through Pueue with at most two
build workers.

Final gate: Pueue **1500**, label `loadmon fix-analysis gate`:

```sh
pueue add --group default --label 'loadmon fix-analysis gate' -- 'swift test --jobs 2 --no-parallel'
pueue wait 1500
```

Exit **0**. The shared target reports `Test run with 34 tests in 0 suites
passed`; the daemon target reports `Test run with 169 tests in 0 suites
passed`. All eight opt-in journey tests were skipped by the repository's
default command (`LOADMON_JOURNEY` was not enabled). D2's window/series/evidence tests, D3's minute-split cases and
exit/coverage test, and D4's matching-denominator and startup tests all
report `passed`. The full command ran once; no deployment or installed
service action was performed. Local code commit: `87a7645` (D2–D4).

## Independent repair review (2026-11-25)

Verdict: **🎯T24 confirmed**, including Grok's new repair in `1ed5913`.
The worktree was clean at entry. Commits since local master `ff4bb71` were
`87a7645`, `38c2450` and `1ed5913`. The first two, and the already-confirmed
🎯T22, 🎯T23 and 🎯T26, were outside this repair review. No additional product
defect was found. Product sources match `1ed5913` exactly after the experiments;
this review adds regression coverage and evidence only. No existing assertion
was weakened, no test was disabled, and no wire format or threshold changed.

### Negative controls

Pueue **1529** reversed only the production diff of `1ed5913`, retaining its
tests, then ran:

```sh
swift test --jobs 2 --no-parallel --filter systemMemoryStaysTheMeasuredLevelWhenTheWindowTrailsTheSample
```

Exit **1**, with two `Expectation failed: trailing == covered` issues, one
per route. Each returned `trailing → 47620554752` versus
`covered → 71430832128`: the trailing window diluted memory by exactly 40/60.
The repair was restored with its forward patch, and `git diff --exit-code`
confirmed exact restoration before the next experiment.

Pueue **1530** restored the pre-fix startup denominators in workload process
detail and `Daemon.heaviest`, retaining the requested wall denominator in
the workload list, then ran:

```sh
swift test --jobs 2 --no-parallel --filter startupWindowRatesUseTheRequestedWallSpan
```

Exit **1**, with `abs(detailed - expected) → 0.9666666666666667` and
`abs(evidence.cpuCores - expected) → 0.9666666666666667`. Both mutations
were then restored exactly. The memory repair itself does not change these
CPU paths; this control checks the additional test Grok supplied for them.

### Units and empty windows

All memory and rate producers and their consumers in this repository were
traced through the daemon, shared client, menu-bar app and `loadmonctl`:

| Surface | Memory unit | Rate or counter unit |
| --- | --- | --- |
| Workload list, detail, overview, series and incident evidence | Bytes: system observed-time average, workload/process peak | CPU/GPU cores; read/write/network bytes are totals, not bytes/s |
| System latest, stored samples, UI status, health and graph | Percent of physical RAM | CPU percent of all cores; GPU/network/disk load percent; explicitly named byte rates are bytes/s |
| Process detail and samples | Footprint bytes | CPU percent of all cores; GPU percent; read/write bytes are totals |
| Process graph | Percent of physical RAM | CPU percent of all cores; GPU percent |
| Coverage | Dimensionless shares of like memory-time integrals | CPU total core-seconds, write total bytes and dimensionless shares; zero-total guards |
| Profile and location APIs | Peak memory or stored space in bytes | Named CPU cores, durations in seconds and named byte totals |

`Client.swift` decodes percentages for `App.swift`, which formats them with
`RateFormat.percent`; it never treats workload `mem_bytes` as a percentage.
`DaemonClient.bins` likewise preserves the graph's percentages. The CLI's
workload and incident commands print `cpu_cores` as cores and `mem_bytes`
with its byte formatter. Incident persistence round-trips those same units.
System `memByteSeconds` is internal only and is divided before serialization.
Workload-series CPU is divided by its advertised step, while its memory
column is a gauge; no consumer applies a second time division to memory.

The new `emptySystemWindowsReturnZeroMemoryAndRates` checks no tick, a baseline
only, and a sample exactly outside the left boundary. Both routes return HTTP
200, valid JSON, 60 wall seconds, and zero system memory, CPU and unobserved
CPU. Config parsing enforces `tick_seconds >= 0.5`; both memory denominators
use at least that positive tick, and CPU uses the positive wall span.

The new `memoryAndRateUnitsAgreeAcrossAPIConsumers` checks 0.25-second and
60-second samples against workload list/detail, overview, process detail and
samples, `heaviest`, UI status, and system/process graphs decoded by the
app's shared client. The short sample cannot inflate memory; it uses one
tick's denominator. Pueue **1532** passed both tests with all five cases.
The first attempt, **1531**, exposed two fixture assumptions: the baseline
can appear in process samples, and the graph ends five seconds before the
latest tick. The fixture was corrected to inspect the measured sample and
advance a quiet tick before querying the graph; no product code changed.

### Full gate and limits

The full suite ran **once**, Pueue **1533**, with the requested command:

```sh
pueue add --group default --label 'loadmon repair review gate' -- 'swift test --jobs 2 --no-parallel'
pueue wait 1533
```

Exit **0**. Deciding output:

```text
Test run with 34 tests in 0 suites passed after 0.020 seconds.
Test systemMemoryStaysTheMeasuredLevelWhenTheWindowTrailsTheSample() passed
Test emptySystemWindowsReturnZeroMemoryAndRates(stage:) with 3 test cases passed
Test memoryAndRateUnitsAgreeAcrossAPIConsumers(elapsed:) with 2 test cases passed
Test startupWindowRatesUseTheRequestedWallSpan() passed
Test run with 173 tests in 0 suites passed after 16.427 seconds.
```

All eight opt-in journeys were **skipped** by the default command, despite
Swift Testing's journey-target summary saying eight tests passed. They are
not claimed as executed evidence. The exact-arithmetic journey exception
above applies: deterministic inputs decide the denominator and unit checks.
No installed app was opened, and no live daemon, database, `loadmond`, service
control, installation or deployment was touched. Live UI and external clients
outside this repository were not exercised. No Pueue settings changed.

🎯T25 remains **identified and unchanged**. The user scoped this run to the
reviewer's repair, so no other frontier work was taken. No push, PR, release
or local-master integration was performed.
