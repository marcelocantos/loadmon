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
