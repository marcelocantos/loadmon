# Loadmon feedback from the work laptop, 18 Dec 2026 (owner)

Since 14 Dec 2026, loadmon on the work laptop (0.14.0, then 0.15.0 from 17 Dec) has been feeding a small bridge. The bridge takes loadmon's sen_path hints and posts them to a chat thread, under a "notify once of a new situation, or if it gets materially worse" policy. It keeps its own state per incident to do that. The items below would let loadmon do it itself, and some are plain bugs. Priority order, most important first. All times AEDT. The machine is often asleep on battery overnight, with dark wakes every 15 to 20 minutes.

## 1. Disk level: critical when nothing is filling, and flaps that clear within a minute (0.15.0)

Observed on 18 Dec:
1. 15:31: critical with 24.99 GiB free and nothing filling. Hourly projection −0.06 GB/h (hours_to_full: null); 5-minute burst 2.45 GB/h, 10.9 h to full.
2. 11:45: critical with 24–25 GiB free and about 147 h to full over the hour (0.2 GiB/h).
3. 17 Dec 21:53–21:54: critical with 24.2 GiB free, back to low a minute later at 25.0 GiB, 18.6 h to full over the hour.

Neither projection was under the 3 h critical threshold at 15:31; the free-space floor set the level. Every critical since the upgrade has followed free space across 25 GiB, at any fill rate:

| When | Free | Level | Hourly / burst time to full |
|---|---|---|---|
| 17 Dec 21:53 | 24.2 GiB | critical | 18.6 h / about 0.5 h |
| 17 Dec 21:54 | 25.0 GiB | low | 20.2 h |
| 18 Dec 11:45 | 24–25 GiB | critical | 147 h / 2.3 h |
| 18 Dec 15:31 | 24.99 GiB | critical | not filling / 10.9 h |

So the default rules.disk_critical_gib looks like 25 GiB (config doesn't set it; inferred). Nothing in /v1/pressure says which basis applied, so each was first misread as a time-to-full bug.

1. Report the basis with the level, "basis": "time_to_full" | "free_floor", in /v1/pressure and in the hint (item 9). Cheapest fix.
2. Hysteresis on the floor: clear the floor's level only once free space has stayed above floor + margin (e.g. 2 GiB) for a few minutes.
3. A floor that suits the disk: on a 460 GiB disk where 25–45 GiB free is normal, a 25 GiB critical floor keeps the level critical for hours. Scale the default to capacity (e.g. 3%), or document it in --help-agent.
4. A burst can raise critical only after it holds for N consecutive samples (e.g. 12 × 5 s) and free space has actually fallen by a minimum (e.g. 10 GiB, or 25% of free). Otherwise cap a burst at low.
5. Minor: burst rate didn't match its own numbers once. At 11:45, fell_bytes 98,164,736 over 300 s = 1.18 GB/h, but fill_bytes_per_hour was 12.05 GB/h. At 15:31 they agreed (198 MB / 300 s, 2.45 GB/h). Document the estimator or report the window used.
6. Expose time-to-full thresholds as rules.disk.low_hours_to_full and rules.disk.critical_hours_to_full (compiled in today as 24 h and 3 h).

Earlier, 0.14.0 (15 Dec). An OS update download wrote about 10 GiB in about 25 minutes: 15:48 70 GiB critical (5-minute burst 39 GiB/h, 1.9 h to full); 15:51 94 GiB low; 16:21 79 GiB ok. A finite download shouldn't be extrapolated to a full disk (point 4), and a level should drop only after it has held lower for a while, e.g. rules.disk.downgrade_after_seconds (point 2).

## 2. Gap: the disk ran out with no hint and no incident (17 Dec)

Level went critical at 08:48 with 27 GiB free while a backup made a 17 GiB scratch copy. From about 09:50, agent jobs wrote about 39 GiB of scratch to /private/tmp over 100 minutes, up to three at once. Free: 08:48 27 GiB (critical hint sent); 10:06 4.1; 11:00 2.1; 11:15:39 0.11; 11:27 4.0; 11:42 14.6. Applications quit; a database service force-exited. loadmon sent nothing after 08:48. Four causes:

1. No hint at the same level: disk.level hints only on a level change; 27 → 0.11 GiB without leaving critical.
2. No disk_writer incident: jobs ran as several short-lived workloads. The largest wrote 24 GiB in the hour to 11:30, nearly twice what opened #52 that morning (13.2 GiB), but its share of all writes was only 0.17–0.38 (kernel 21 GiB, coresymbolicationd 10 GiB, siblings). #52 opened at share 0.51. Probably a share threshold or the per-workload split kept it from firing (unchecked against code).
3. Sampling stopped: sys_5s has nothing 10:19–10:35 and 10:42–10:49 at about 4–7 GiB free. Log shows disk-tree relists of /private/tmp/... taking 109–216 s, queue overflows, and "fseventsd dropped events for the whole volume (137418 times so far)".
4. Incident store couldn't commit: "incidents: sqlite: database or disk is full in COMMIT".

Proposed:
1. A free-space floor that hints whatever the level: rules.disk.alarm_free_gib (e.g. 10), plus one more hint each time free space halves below it. Keep a small reserve (preallocated, or check free space before a write) so that hint can still be recorded and sent when the disk is full.
2. disk_writer on an absolute rate when free space is low: fire when a workload's hourly writes exceed a fraction of free space (e.g. 50%), whatever its share. Group delegated or child workloads under their parent session or project.
3. Keep the 5 s sampler apart from the disk-tree walker; record a gap row when a sample is late; back off the walker when fseventsd drops events.
4. Test: free space falling 27 → 0.1 GiB at constant critical; expect a floor hint at 10 GiB and one each time it halves.

## 3. The same steady condition comes back under a new id (18 Dec, 0.15.0)

A Docker VM held a flat 24.6–24.8 GiB (51–52% of RAM) for four days, idle inside (~0.7 GiB used). mem_pressure looped: #53 opened 17 Dec 08:51, resolved 11:33, reopened 12:15, resolved 12:44; #56 17 Dec 15:10 / 17:02 / 17:24 / 21:38; #66 18 Dec 08:37 / 09:05; #68 18 Dec 10:40 open. System pressure moves normal↔warn while footprint is flat; after the 1-hour cooldown each gets a new id.

Proposed:
1. Key the situation by (rule, workload), not incident id; one record per pair remembers the last hinted magnitude for 24 h, deciding new vs repeat (fits item 5's last_hinted).
2. For mem_pressure the cause is the workload footprint; system pressure is only the trigger. Footprint within ±5% of last hint → same situation, no hint.
3. Resolve only after pressure has been normal for a sustained period (e.g. 30 minutes awake).

## 4. Bug: sleep gaps resolve incidents and erase the mem_growth baseline (0.14.0)

0.15.0 notes say sleep and missing samples no longer resolve/reopen. If so, keep this as a regression test.

Docker VM flat 24.6 GiB throughout. #40 mem_pressure opened 14 Dec 12:20, resolved 16 Dec 02:43, reopened 02:55, resolved 06:57, reopened 07:03. #36 mem_growth opened 14 Dec 10:03, resolved 16 Dec 02:43, reopened 03:07, resolved 06:57, reopened 07:21. Each #36 reopen said "Memory in this workload grew from 0 KiB to 24.6 GiB in 30 min" with mem_start_bytes: 0. pmset shows 2-second dark wakes at 02:36:24, 02:54:23, 06:35:06, 06:50:17. Hints delivered in pairs at wakes 04:18:16 and 07:39:09 (closed and opened same minute, same id). loadmon-api didn't restart.

Hypothesis:
1. A missing sample becomes zero. Rules.swift (mem_growth, ~line 568 at v0.14.0): `let series = growthFolds.map { fold in fold.workloads[key]?.memBytes ?? 0 }`. A dark-wake fold can lack the VM process. While newest, fell is true and the pair clears (resolves clear_after_seconds later). ~24–30 min later it is the oldest in the 30-min window: first == 0, steady check passes, last − first is the whole footprint, reopen "from 0 KiB". Resolve-to-reopen spacing 24 min both times. mem_pressure likely fails the same way (missing workload → mem 0 → key == largest or RAM-share test fails → clears).
2. Sleep counts as time clear: Incidents.swift (~line 192) checks now − since >= clearAfterSeconds on the wall clock.

Proposed:
1. A workload missing from a fold is missing, not zero. mem_growth needs real samples in first and last folds with first > 0; fell skips missing folds; mem_start_bytes 0 never produces a finding.
2. Clear time measured in sampled (covered) seconds.
3. Rule state freezes across a sleep or sample gap (IOKit/NSWorkspace notification, or gap > k × interval): no resolves, no baselines; after waking, clears evaluated only after N fresh samples (or 60 s).
4. Test: fold series with one missing-workload fold, and a 20-minute sleep gap with one 2-second sample in it. Expect no clear, resolve or reopen.

## 5. A distinct reopen hint, with previous severity and evidence

A reopen within cooldown_seconds keeps its id but reaches the consumer as incident.opened (SentinelEvents.swift: `case .opened, .reopened: kind = .incidentOpened`). #43 disk_writer reopened 14 Dec 21:17 at ~67 GiB/h vs 25 GiB/h first (real escalation); #42 same workload reopened at 454 MiB/h (not).

Proposed:
1. New hint kind incident.reopened (a consumer that doesn't handle it can map it to opened).
2. Store severity and evidence at last hint; expose in /v1/incidents/{id} as last_hinted: {severity, numbers, ts}.

## 6. A notification policy in config, so hints mean "tell a human"

```json
"notify": {
  "on_resolve": ["critical"],
  "reopen_same_situation_seconds": 86400,
  "materiality": 1.5,
  "ignore_lost_baseline": true,
  "rules": {
    "cpu_contention": { "min_severity": "critical" },
    "cpu_runaway":    { "min_severity": "critical" },
    "orphan":         { "min_cores": 2, "min_gib": 2, "or_open_seconds": 3600 }
  }
}
```
Suppressed hints counted in /v1/health as sentinel_hints.suppressed.
1. on_resolve: severities whose close is announced.
2. materiality: how much a same-severity change or reopen must grow before a hint. Each rule's magnitude: disk_writer write rate; disk_retained retained bytes; memory rules mem_bytes; mem_growth growth; orphan max(cores ÷ min_cores, GiB ÷ min_gib); cpu_* cores.
3. reopen_same_situation_seconds: how long a reopened id stays the same situation and is silent, unless severity rises or materiality passes.
4. Escalations always hint.

## 7. Orphans: a duration trigger alongside the size trigger

Orphan warnings #44–#47 (15–16 Dec) were idle agent sessions with 0.3–0.9 cores and under 400 MiB, all cleared within 6–50 minutes. rules.orphan.min_cores (0.25) and min_gib (2) are OR'd. Raising min_cores to 2 would hide a small orphan that never exits.
Proposed: rules.orphan.persist_seconds (e.g. 3600) and lower floor_cores / floor_gib. Fire at once at or above min_cores or min_gib; below that but above the floor, fire only once open for persist_seconds.

## 8. Two small accounting bugs

1. Directory attribution by a home-directory cwd: disk_writer on the desktop app (17 Dec 01:15, 18 Dec 00:43) linked ~/.local/state/<plugin> and two plugin-cache .in_use folders "with confidence cwd"; the writer's cwd was the home directory. The real writer was the app's own SQLite database elsewhere. Proposal: don't link by cwd when cwd is / or home; link only when cwd is the growing directory or a close ancestor (at most 2 levels), else "no linked directory".
2. A written-bytes counter wrapped: proc_1m holds a Google Chrome Helper with ~2^64 bytes written (17,179,869,184 GiB), 18:00–21:00 on 17 Dec. Looks like a negative delta stored as unsigned (counter reset on pid reuse or exec). Treat a decrease in a cumulative counter as a reset (delta = new value, or 0), never a wrap.

## 9. A richer hint payload

Hint contract is `sen event --source loadmon --kind K --id I`; consumer must call back to /v1/incidents/{id} or /v1/pressure, which can race. For disk.level the id is the level name, with no free space or rate.
Proposed, backward compatible (keep argv; optional JSON on stdin or --detail <json>, opted into by config key):
1. Incidents: rule, severity, previous_severity, reopened, magnitude, previous_magnitude, workload_title.
2. Disk: level, previous_level, basis, free_bytes, fill_bytes_per_hour, hours_to_full, projection.

## Priority
1. Item 1: false critical disk pages, several a day, while nothing is filling.
2. Item 2: the one time the disk actually ran out, loadmon said nothing.
3. Item 3: same steady memory condition, new incident three times a day.
4. Item 4: check that 0.15.0's sleep fix holds.
5. Items 5 and 6: let any consumer be stateless.
6. Items 7 and 8.
7. Item 9.

Until these land, the bridge's own state covers most noise, and lowering the disk floors can mute item 1.
