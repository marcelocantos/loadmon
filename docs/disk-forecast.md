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
2. **A fast fall is never silent.** A steady critical-pace fall that has been
   watched for 22 minutes is `critical`, whatever sleeps, restarts, sampler
   stalls or probe outages of up to five minutes interrupt the watching,
   however many and wherever they fall. One that arrives in lumps is called at
   the grain of its lumps. With less evidence than that, the free-space floors
   (60 and 25 GiB) act on the last reading, at once, including while the probe
   is stale.
3. **Asleep, failing and unknown are different things**, stored differently, and
   a restart does not turn one into another.
4. **No rate across a sleep.** The change in free space across time the Mac
   slept is never divided by anything, however short the sleep.
5. **Only fresh, clear watching runs down a hold.** A held `low` is released by
   30 minutes in which readings arrived and the forecast was clear. Sleep, a
   stale probe and a restart add nothing to that and take nothing from it.
6. **One rate.** The level's forecast part is the published rate set against
   the 3- and 24-hour lines, and nothing else. The rate is the slowest stretch
   of its evidence, so it is never faster than the disk fell.
7. **A restart changes nothing.** The forecast, the level and the hold are a
   function of what is stored. A daemon restarted on its database says what one
   that never stopped would say.

## The model

### Samples, readings and what lies between

A **sample** is one sampler tick. A **reading** is a sample whose volume probe
answered. The time between a sample and the one before it is one of three
things, recorded with the sample:

- **awake**: the Mac was proved awake for all of it, by two witnesses: the awake
  clock (`CLOCK_UPTIME_RAW`) kept up with the continuous one
  (`CLOCK_MONOTONIC_RAW`), and the kernel's record of the last wake and boot
  (`kern.waketime`, `kern.boottime`) is older than the sample before. A late
  tick is this (the live daemon skipped up to 209 s under load 500), and so is
  a restart with the Mac awake: the clocks belong to the machine, and the last
  ones a daemon read are kept in `meta` for the next.
- **slept**: either witness says the Mac slept or was off, for any part of it,
  however short.
- **plain**: nothing is recorded, as in rows from before this build. At most 2
  minutes long it is watched (an ordinary tick); longer, it is taken for a
  sleep. Unknown errs toward claiming less.

A sample whose probe failed is always stored, with the last reading carried
forward for the graphs, and marked. So are a long interval proved awake, an
interval that held a sleep, and a zero that was read (a zero in an older row
may be a failed probe). These are flags in an existing column
(`sys_5s.storage_writable_space`), not a schema step, and ordinary rows are
unchanged, so a 0.14 build still opens the database if this one has to be
rolled back.

### The watched curve

Each reading is placed at two coordinates:

- **watched**: the seconds awake up to it.
- **fell**: how far free space has fallen while awake.

Awake time without a reading (the probe failing, the sampler starved, the
daemon restarting) keeps its real width, and the readings either side of it
give its true fall. A sleep has no width and the change across it no height,
so property 4 is not a rule the code obeys but a thing it cannot express: a
steady fill keeps its slope across a sleep, and a drop across one is not on
the curve at all. The floors still read the true free space.

Awake time without a reading on one side of a sleep has no reading to close
it. Up to five minutes of that is passed over; with more, what the disk did is
unknown and the curve starts again.

### Stretches and grains

A **stretch** at grain *g* ends at a reading and starts at the latest reading
at least *g* of watching before it. Its **pace** is the fall between the two
over the watching between them, exact whatever happened in between. It counts
if it is at most five minutes longer than its grain (the **bridge**): so time
awake without a reading, up to five minutes at once, never leaves a grain
without a stretch, however often it happens. A longer one leaves the finer
grains unable to speak for a while, and a coarser grain, whose stretches take
it in whole, speaks instead.

The grains are 2, 4, 8, 16 and 32 minutes and the hour. At each, the
**evidence** is the stretches ending from the latest reading back, with no
hole, until one ends at least *X* before it: *X* is 15 minutes, or two grains
if that is longer (62 minutes at the hour). That last stretch lies wholly
before any fall younger than *X*, so evidence that is positive throughout
proves the fall is at least 15 minutes old, exactly, with no partial window to
accept. The stretches ending more than a grain ago are how the fall **has
been**; the newer ones are how it **is**.

### The rate

A fall holds a pace (the critical one, which fills the disk within 3 hours, or
the low one, within 24) when:

- at some grain, it has been at that pace throughout; and
- at the **finest** such grain, it still is; and
- no finer grain at which it was unbroken shows it stopped.

A smooth fall has been at its pace at every grain, so it is judged at 2
minutes: called 15 to 17 minutes after it starts, and seen to stop within 2
minutes. A fall that arrives in lumps has flat stretches at every grain finer
than its lumps, so it is judged at the grain of its lumps: a pause no longer
than the ones it has already shown does not end it, and one twice as long
does. With the grains doubling, a smooth fall that stops is never called at a
coarser grain: the grain just finer than the pause always shows it.

`low` also needs the hour's evidence, which a fall of an hour or less never
has, so an hour's build cannot raise it; a steady fill raises it 62 to 122
minutes in.

The **published rate** (`fill_bytes_per_hour`) is the slowest stretch at the
grain that held the level. With no level reached it is the slowest stretch at
any grain: zero or below as soon as one is seen, and positive only once the
hour's evidence is complete. It is nil until two minutes have been watched
since any sleep (readings from before the sleep would otherwise speak for the
present) and when the probe is stale.

The **level** is the floors, that rate against the two lines, and the burst
rule (🎯T11), which is unchanged in meaning: 30 GiB gone within five minutes,
and its line fills the disk sooner. It reads only the current awake span in
real time, so a drop across a sleep cannot be a burst.

### Freshness and the probe

Freshness is real time: a reading within two minutes of the evaluation. With
none, the probe is `stale`, no rate, raw rate or burst is published, the floors
use the last reading, and a disk that would read `ok` is reported `stale`.
`/v1/pressure` and `/v1/overview` are evaluated at the time of the request, so
a stalled sampler goes stale.

An evaluation for a moment nobody was watching (the minute folds a late tick
closes after a sleep) changes nothing: the level, the hold and Sentinel's hints
stay as they were. Only samples up to the evaluation's own time are read.

### The hold, and restarts

A `low` or `critical` that clears holds as `low` until the forecast has been
clear for 30 minutes. That time is added up, not read off a clock: the seconds
between consecutive readings at most two minutes apart, counted at each
evaluation with a fresh probe and a clear forecast. Sleep, a starved sampler
and a stale probe have no such seconds, and the first reading after an outage
adds none.

Nothing about the level is kept apart from the samples. At start the daemon
works the level and its hold out again from the stored history, a verdict at
each fold it covers, so a restart neither forgets a hold nor repeats a hint.

## What this gives up

- **Slow, uneven fills** are called later and less often than in 0.14: a level
  needs a grain at which the fall has held throughout, and `low` needs the
  hour's evidence too. The 60 GiB floor is the backstop (🎯T80).
- **A long outage.** After more than five minutes awake without a reading the
  finer grains cannot speak until they have their evidence again (17 minutes
  at the finest). A coarser grain that takes the outage in whole speaks
  meanwhile, at the true average across it; when the fall is too young for
  that grain, nothing does, and the floors and the burst rule cover the gap.
- **A pause in a lumpy fill** is not seen as a stop until it is twice the grain
  of its lumps.
- **A fill across a long sleep** is one fill on the curve, however long the
  sleep. Two minutes of watching after waking must confirm it.
- **Flicker at a line.** A fall at just the critical pace can cross the 3-hour
  line back and forth. The hold damps `low`, not `critical`.
- **A hold older than the history.** The level is worked out from about two
  hours of watched history. A hold whose cause is older than that (the probe
  stale for hours after a forecast `low`) is not rebuilt by a restart.

## Measured on stored rows

`DiskReplayTests` replays stored `sys_5s` rows through the rules, a verdict
each minute with no hold. Over this Mac's rows for 6 to 14 December 2026
(133,547 rows, 11,465 minutes judged), with the floors unchanged at about
4,400 minutes below 60 GiB:

| Minutes at a level set by the forecast | `f7137b2` | this model |
|---|---|---|
| `critical` | 34, in 27 spells | 13, in 5 spells |
| `low` | 439 | 110 |

Every `critical` spell has 64 GiB or less free and a fall of 10 to 23 GiB an
hour that had held for at least a quarter of an hour; the longest, 8 minutes
on 7 December, ended at the 60 GiB floor. On 10 December free space fell from
167 to 60 GiB over fourteen hours, unevenly: this model calls it `low` on and
off from 08:36, at 175 GiB.

## Sentinel

Sentinel classifies `fill_bytes_per_hour` itself, with the same horizons and
its own `statfs`. With property 6 that reaches Loadmon's own forecast level, so
it needs no change to stop the false criticals. It would be better if it:

1. took `disk.state` as the forecast's verdict and kept only its own floors.
   It currently ignores the burst rule, the hold (so a rate that comes and goes
   flaps its incident) and anything else Loadmon weighs;
2. treated `disk.probe != "fresh"` as "no forecast", said so, and did not call
   that healthy.
