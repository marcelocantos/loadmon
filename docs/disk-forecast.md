# The disk forecast

Design note for the disk part of section 9.1 of [design.md](design.md) (🎯T76). It
states what the forecast must guarantee, and the model that makes each guarantee
true by construction. `Tests/LoadmonDaemonKitTests/DiskForecastTests.swift`
checks every property below against generated histories and against every
example from the four reviews that held the 0.14 fast-follow.

## Why a model

The forecast pages the owner through Sentinel. A false `critical` wakes them
for nothing; a missed fill lets the disk fill. Four attempts fitted lines
through windows of samples and added a condition per reviewed failure. Each fix
passed its examples and the next review found new ones, because the failures
shared causes the conditions did not remove:

- **Time was edited.** A sleep was "closed up to one tick", so the change in
  free space across it became a cliff of a few seconds.
- **Absence had one meaning.** "No reading" meant asleep whether the Mac slept,
  the daemon was down, or the probe was failing while the sampler ran. Failed
  probes were not stored, so a restart turned an outage into a sleep.
- **Partial windows counted.** A line fitted through half a window was accepted
  as evidence for the whole of it.
- **Evidence was all or nothing.** One gap of 125 s withheld the forecast for
  fifteen minutes.
- **Two estimators, one number.** The routine rate and the critical rule were
  computed separately, so the published rate could say what the rule did not.
- **Hysteresis ran on the wall clock**, so time asleep expired a hold.

## What must hold

1. **Critical needs evidence.** The forecast never says `critical` unless free
   space was watched falling at a critical pace for 15 minutes and is still
   falling. A fall younger than 15 minutes, a fall that stopped, and a cliff are
   not critical by the forecast. (A cliff that has already used 30 GiB in five
   watched minutes is the burst rule's, as before.)
2. **A fast fall is never silent.** A critical-pace fall that has been watched
   for 20 minutes is `critical`, whatever sleeps, restarts, sampler stalls or
   short probe outages interrupt the watching (time awake without a reading
   can add its own length to the 20). When there is less evidence than that,
   the free-space floors (60 and 25 GiB) act on the last reading, at once,
   including while the probe is stale.
3. **Unwatched is not failing.** "Nobody was watching" (asleep, daemon down) and
   "watching, but the probe failed" are different states, stored differently,
   and a restart does not turn one into the other.
4. **No rate across unwatched time.** The change in free space across a stretch
   nobody watched is never divided by anything.
5. **Sleep does not expire a hold.** A held `low` is released by 30 minutes of
   watched, clear forecast, and by nothing else.
6. **One rate, nested.** The published rate is never faster than the slowest
   pace in any part of its evidence, so it is never faster than what the
   critical rule accepted.

## The model

### Samples, readings and watching

A **sample** is one sampler tick. A **reading** is a sample whose volume probe
answered. Consecutive samples at most `diskGapSeconds` (2 minutes) apart are
continuous **watching**. A longer interval is watched only if the sampler can
prove the Mac was awake throughout, by two witnesses: the awake clock
(`CLOCK_UPTIME_RAW`) advanced as far as the continuous one
(`CLOCK_MONOTONIC_RAW`), and the kernel's record of the last wake
(`kern.waketime`) is older than the sample before. That is a starved sampler,
not a sleep (the live daemon skipped up to 209 s under load 500). Anything else
is **unwatched**: asleep, or the daemon down. Unwatched is the default, so a
mistake errs toward claiming less.

A run of samples joined by watching is an **awake span**. Inside a span the
probe may fail for a while (**blind**): the time is real and the readings on
either side are real, so the mean pace between them is a fact.

A sample whose probe failed is stored, marked in the row's format
(`sys_5s.storage_writable_space = 2`) with the last reading carried forward
for the graphs, so after a restart a blind stretch is still samples without
readings, not a hole in the samples. It is a value in an existing column, not
a schema step, so a 0.14 build still opens the database if this one has to be
rolled back.

### The watched curve

Each reading is placed at two coordinates:

- **watched**: the seconds of watching up to it. Unwatched time adds nothing.
- **fell**: how far free space has fallen while watched, summed over
  consecutive readings of the same awake span. The change across unwatched
  time adds nothing.

Every rate is a slope on this curve. Unwatched time has no width and the change
across it no height, so property 4 is not a rule the code obeys but a thing it
cannot express. A steady fill keeps its slope across a sleep; a drop across a
sleep is not on the curve at all. The floors still read the true free space.

If the probe was blind for more than two minutes next to unwatched time (a
restart in the middle of a probe outage), the curve starts again after it:
what the disk did there is unknown and no evidence is joined across it.

### Stretches

A **stretch** at grain *L* ends at a reading and starts at the latest reading
at least *L* of watching before it. It counts only if that reading is no more
than two minutes further back. Its **pace** is the fall between its two
readings over the watching between them. Both ends are readings, so the pace
is exact whatever happened between them: a blind interval inside a stretch
costs nothing, and one too long to bridge leaves a hole.

**Sustained** evidence at grain *L* that a fall has lasted *X* is the slowest
pace over every stretch, back with no hole from where the finer scale already
reaches, until one ends at least *X* before the latest reading. If the fall began less than *X* of watching ago,
that last stretch lies wholly before it and its pace is zero. So a positive
sustained pace proves the fall is at least *X* old, exactly, with no partial
window to accept.

### Three nested scales

| Evidence | Grain | Must have lasted | Needs |
|---|---|---|---|
| present | 2 min of real time, one awake span | | 2 min of watching since any unwatched time |
| fast | 5 min | 15 min | 20 min of watching |
| long | 60 min | 62 min | 122 min of watching |

- `fast` = slowest of the fast stretches and the present.
- `long` = slowest of the hour stretches and `fast`.
- **Published rate** (`fill_bytes_per_hour`): `fast` when it would fill the
  disk within 3 hours; otherwise `long`. While the long evidence is incomplete
  nothing positive is published; a pace of zero or below already seen anywhere
  is published, because the slowest can only be slower.
- **Level**: the floors, the published rate against the 3- and 24-hour
  horizons, and the burst rule.

`long` is a minimum that includes `fast`, and `fast` one that includes the
present, so property 6 is arithmetic: the published rate cannot exceed the
slowest five-minute stretch of the last 20 minutes or the pace of the last two.

What follows from the table, each a tested bound:

- Forecast `critical` comes no sooner than 15 minutes after a fall starts and,
  for a steady fall, no later than 20. A fast fall is called close to 15: the
  oldest stretch clears the critical pace as soon as a little of it is filled.
- It clears within 2 minutes of the fall stopping.
- A fall shorter than an hour never publishes a positive routine rate, so an
  hour's build cannot raise `low`. A steady fill raises `low` 62 to 122 minutes
  after it starts.
- A sleep or a restart delays a verdict by at most the two minutes the present
  needs. Time awake without a reading (a stall, or a probe outage of up to 7
  minutes) is bridged by the stretches around it and can delay a verdict by its
  own length. A longer probe outage makes the fast evidence start again; the
  floors and the burst rule cover those 20 minutes.

The burst rule (🎯T11) is unchanged in meaning: 30 GiB gone within five
minutes, and its line fills the disk sooner. It now reads only the current
awake span in real time, so a drop across a sleep cannot be a burst.

### Freshness and the probe

Freshness is real time: a reading within two minutes of the evaluation. With
none, the probe is `stale`, no rate, raw rate or burst is published, the floors
use the last reading, and a disk that would read `ok` is reported `stale`.
`/v1/pressure` and `/v1/overview` are evaluated at the time of the request, so
a stalled sampler goes stale.

An evaluation for a moment nobody was watching (the minute folds a late tick
closes after a sleep) changes nothing: the level, the hold and Sentinel's hints
stay as they were. Only samples up to the evaluation's own time are read.

### The hold

A `low` or `critical` that clears holds as `low` until the forecast has been
clear for 30 minutes. That time is accumulated, not subtracted from a clock:
each watched evaluation with a fresh probe and a clear forecast adds the time
since the previous one, when that is at most two minutes. Sleep and a stale
probe add nothing, which is property 5.

## What this gives up

- **Slow, uneven fills.** A positive rate needs the fall to show at every
  scale, including each five-minute stretch of the last 20 minutes. A slow fill
  under several GiB of build churn rarely shows that, so it is caught by the 60
  GiB floor, not the forecast. Reviews twice required that the published rate
  not exceed the slowest recent stretch; a noise-tolerant slow forecast needs
  a different estimator and its own evidence.
- **Five minutes.** A cold start, or a fall at exactly the critical pace, is
  called at 20 minutes where 0.14 aimed for 15.
- **Carry across long sleeps.** A fill under way when the Mac slept and again
  after it wakes is one fill on the curve, however long the sleep. Two minutes
  of present watching must confirm it.
- **Daemon down while awake** is unwatched, like sleep. What the disk did then
  is not on the curve; the floors see it.

## Measured on stored rows

`DiskReplayTests` replays stored `sys_5s` rows through the rules, a verdict
each minute with no hold. Over this Mac's rows for 6 to 14 December 2026
(133,547 rows, 11,465 minutes judged), with the floors unchanged at about
4,400 minutes below 60 GiB:

| Minutes at a level set by the forecast | `f7137b2` | this model |
|---|---|---|
| `critical` | 34, in 27 spells | 3, in 3 spells |
| `low` | 439 | 24 |

The three `critical` minutes are one minute each, at the three-hour line: 62
and 61 GiB free falling 20 GiB an hour, and 27 GiB free falling 10, each after
twenty minutes of unbroken fall. The drop in `low` is the cost named above. On
10 December free space fell from 167 to 60 GiB over fourteen hours, unevenly;
`f7137b2` called it `low` on and off from the start, and this model said nothing
until the 60 GiB floor.

## Sentinel

Sentinel classifies `fill_bytes_per_hour` itself, with the same horizons and
its own `statfs`. With property 6 that reaches Loadmon's own forecast level, so
it needs no change to stop the false criticals. It would be better if it:

1. took `disk.state` as the forecast's verdict and kept only its own floors.
   It currently ignores the burst rule, the hold (so a rate that comes and goes
   flaps its incident) and anything else Loadmon weighs;
2. treated `disk.probe != "fresh"` as "no forecast", said so, and did not call
   that healthy.
