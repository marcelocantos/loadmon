# The disk forecast

Design note for the disk part of section 9.1 of [design.md](design.md) (🎯T76).
It states the bar the forecast is held to, why that bar leaves no room to change
the forecast itself, what is built around it, and what is knowingly left wrong.

## The bar

The forecast pages the owner through Sentinel, which reads
`fill_bytes_per_hour` from `/v1/pressure`. Loadmon 0.14.0 is installed and its
forecast is what the owner lives with. A change ships only if it is **no worse
than 0.14.0 in any history that can be constructed**:

- on a real fill, never later than 0.14.0 to `low` or to `critical`;
- on anything else, never a level 0.14.0 would not have given.

Six attempts at a better forecast were held by review against that bar. Each
removed false alarms 0.14.0 raises, and each was later than 0.14.0 on some
real fill.

## Why the forecast cannot change

A forecast is a verdict on the future from a history that has not finished.
Take any history up to now, and suppose a new forecast says something
different from 0.14.0 at this moment.

- If it says **less** (0.14.0 says `critical`, it says `ok`): continue the
  history as a fill that goes on to the floor. That is a real fill, and the
  new forecast is later than 0.14.0 on it.
- If it says **more**: continue the history flat. That is not a fill, and the
  new forecast raised a level 0.14.0 did not.

Both continuations can be constructed from any history, so the two forecasts
must agree at every moment. 0.14.0's false alarms and its early true alarms
are the same alarms: at the moment they are raised, nothing in the history
tells them apart. A veto "where it is provably a false alarm" has nothing to
act on, because whether it was false is decided afterwards. A flatness veto
shows it concretely: to never interrupt a fill that arrives in lumps up to an
hour apart it must wait for an hour of flat readings, and by then 0.14.0's own
lines are flat.

So the forecast is 0.14.0's, unchanged, as a frozen function
(`ReleasedForecast` in the daemon): the slowest of the hour's line, the line
through the last 15 minutes, and the hour's line refitted every 5 minutes back
across an hour (15 minutes for a fill at a critical pace), with the burst rule
(🎯T11) beside it. Section 9.1 of design.md describes it.

Removing 0.14.0's false alarms means accepting a named, bounded delay on some
real fills. That is a decision about the bar, not something a design can get
round, and it is the owner's.

## What is published is the release's, exactly

The same argument covers everything a reader is told, not only the forecast.
The seventh review found three places where the forecast was 0.14.0's and
what the daemon published was not: a level held for 30 minutes after 0.14.0
cleared it, a dead probe's last reading kept as a floor for ever, and one hot
sample after a long sleep counted as five minutes of busy CPU. All three were
levels 0.14.0 would not have raised. So:

- **The level published is not held.** `/v1/pressure`, `/v1/overview` and the
  `level` they carry are judged at the daemon's last sample, whenever the
  request comes, with no hold, as 0.14.0's were.
- **The history is 0.14.0's.** A sample leaves when it is more than two hours
  and two minutes older than the newest, by the clock, the last disk reading
  included. A dead probe's last reading therefore stops counting when
  0.14.0's did, and a CPU or memory window is covered when 0.14.0's was.
- **A restart seeds what 0.14.0 seeded.** The stored rows of the last two
  hours that have a disk reading. 0.14.0 stored no row for a failed probe, so
  after a restart an outage is a hole in its history, and it is one here.

One difference is kept on purpose: a reading of zero bytes free is stored
with a mark and is still a reading after a restart. 0.14.0 stored zero for it
and read it back as no reading, so a full disk read `ok` after a restart.

## What is built around it

None of these is a level. Each is something the daemon says beside the
level, or something it keeps for itself.

1. **A stale probe is reported, beside the forecast.** With no disk reading
   within 2 minutes of the request, in real time, `probe` is `stale` and
   `reading_age_seconds` says how old the last reading is, even after that
   reading has left the history. A sampler that has stopped goes stale too.
   The forecast is unchanged by it: through a probe outage, and with the
   sampler stopped, the level and the rate are what 0.14.0 published from the
   readings it had, so a reader that drops its incident when the rate goes
   (Sentinel does) does not lose it because the probe failed. Like 0.14.0's,
   that forecast runs out by itself: about half an hour into an outage the
   hour's line has too few readings and no rate is published, and two hours
   and two minutes in, the last reading is gone and the floors (60 and 25 GiB)
   with it. A level of `ok` that rests on old readings, or on none, is
   reported as `stale`.

2. **The folds keep a hold, for hints and incidents only.** A fold's level
   that clears holds as `low` for 30 minutes, so a level that flaps sends one
   `disk.level` hint and asks for one census, and a disk-writer incident does
   not open and close with it. The 30 minutes are seconds in which samples
   were arriving, a probe outage included; time asleep does not count (0.14.0
   read the wall clock, so waking expired a hold and repeated its hints). At
   start the hold is worked out again from the seeded rows (0.14.0 forgot
   it). The hold is never a published level.

3. **A failed probe is stored**, with the last reading carried forward and a
   mark, so the graphs keep their line; a reading of zero bytes free is
   stored with a mark too (a zero in an older row may be a failed probe). Both
   are flags in an existing column (`sys_5s.storage_writable_space`), not a
   schema step. The marked rows are not seeded.

4. **A fold nobody watched changes nothing.** After a sleep the sampler's
   first tick closes a fold for each minute slept. A fold more than 2 minutes
   from any sample on both sides changes no fold level, no hold and sends no
   hint.

## The oracle

`Tests/LoadmonDaemonKitTests/Reference014.swift` is 0.14.0 copied out of the
release (`f166931`) with its constants: its forecast, the samples its detector
kept (`record`), the rows it seeded at start (`seed`) and its CPU and memory
windows (`system`). It is never edited to make a test pass.

- **Generated, the forecast** (`theForecastIsNeverWorseThanTheRelease`): fills
  in lumps from one minute to an hour apart, steady fills slow and fast,
  writing that stops, temporary writes given back, a fill that pauses and
  resumes, a fill then a sleep then a failed probe on waking, and fills
  through probe outages, sleeps and a starved sampler; from a cold start or
  after hours of quiet; from 62 to 900 GiB free and on down through both
  floors. The generator knows which are real fills. The test fails if the
  build is later than 0.14.0 to a level on a real fill, if it gives a level
  0.14.0 never gave on one that is not, and if at any minute the level or the
  published rate differs. That includes every minute of a probe outage and
  requests made while no samples arrive: there is no exception for a stale
  probe. Both sides see the history 0.14.0 kept.
- **Generated, what the daemon publishes**
  (`whatTheDaemonPublishesIsWhatTheReleaseWould`): 24 histories through the
  daemon's own sampler, database and API, with fills, cliffs, space given
  back, a probe dead for minutes or hours, sleeps of seconds to hours,
  restarts after seconds to hours, a hot CPU and requests long after the last
  sample. After every tick the level, rate and free space of the disk and
  the states of CPU and memory in `/v1/pressure` are 0.14.0's. Nothing is
  allowed for a hold, a stale probe or a restart. Free space stays above zero,
  for the one difference kept.
- **Named**: the cases of the seventh review (`DiskPublishedTests`), the eight
  of the sixth and every case of the five before it (`DiskReviewTests`), as
  histories and through the daemon.
- **Stored rows** (`DiskReplayTests`, run by hand on an export of `sys_5s`):
  the forecast's comparison at every minute of real history.

On the forecast this replaced (`ab3b58f`), the generated forecast test and
the named cases fail. On the first cut of this design (`597d3e3`), which
published no rate with a stale probe, it fails too. On the second (`f59835b`),
which published the hold and trimmed history by watched time, the daemon
tests fail (66 issues at `5a4946a`). The oracle is the standing check for any
future change: a change that is meant to differ from 0.14.0 has to say where,
and change the oracle's rule to allow exactly that.

## What stays wrong, because 0.14.0 gets it wrong

Each of these is a false alarm, or an alarm that lingers, that an earlier
attempt removed and that is back, because removing it delays some real fill.
Each is a candidate for a deliberate change to the bar.

- **A cold start.** In the first hour of history the refits that reach back
  past its start are skipped, so thirty minutes of writing is enough: an
  hour's build at 25 GiB an hour from a cold start raises `low` at 30 minutes.
  After a quiet hour the same build raises nothing.
- **A rate that comes back after a gap.** After more than about 8 minutes
  without readings (a sleep or a probe outage) the 15-minute line has too few
  readings and is skipped, and the hour's line through the readings before the
  gap speaks alone. A fill at 200 GiB an hour that stopped ten minutes before
  a half-hour sleep is `critical` again on waking, at 139 GiB an hour, and
  takes 8 minutes of flat readings to clear.
- **A drop across a short sleep is a burst.** 35 GiB gone across 85 seconds
  asleep is "30 GiB in five minutes" on waking, and `critical` for three and a
  half minutes.
- **A fill that has stopped** stays `critical` for about 9 minutes, until the
  15-minute line flattens.
- **Hours to full are hours to zero**, not to the floor.

Outside the forecast, kept for the same reason:

- **A dead probe's floor runs out.** At 20 GiB free with the probe dead, the
  disk is `critical` for two hours and two minutes and then has no level
  (`stale`), because the reading has left the history.
- **One hot sample after a short sleep is a busy CPU.** A window counts as
  covered when the oldest sample kept is older than its start, so after a
  sleep or a restart of under two hours the first sample stands for the whole
  five minutes (one minute for `critical` memory). Requiring unbroken samples
  would fix that and would also delay `critical` memory on a Mac thrashing so
  hard its sampler misses minutes, which the samples cannot tell from a
  sleep; the monotonic clock can.

## Measured on stored rows

`DiskReplayTests` on this Mac's rows for 6 to 14 December 2026 (133,547 rows,
11,465 minutes judged, a verdict a minute with no hold): 38 minutes `critical`
and 412 `low` by the forecast, about 4,400 minutes below a floor, and no
minute at which the build differs from 0.14.0. Each verdict is on the history
0.14.0 kept.

## Rolling back

Rows this build writes are readable by 0.14.0. It reads a stored failed probe
as a reading of the value carried forward (flat for the length of the outage),
and a stored zero as no reading, as it always has.

## Sentinel

Sentinel classifies `fill_bytes_per_hour` itself, with the same horizons and
its own `statfs`, and ignores Loadmon's level and burst rule. It would be
better if it:

1. took `disk.state` as the verdict and kept only its own floors, so that the
   burst rule reaches the owner;
2. said so when `disk.probe` is not `fresh`: the verdict then rests on readings
   `reading_age_seconds` old.
