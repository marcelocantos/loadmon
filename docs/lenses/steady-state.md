# Steady-state lens

Date: 2026-12-09. Lens: `steady-state`, version 1. Mode: record, then intake (no product change). Intake corrected the re-walk attribution and the census recurrence below, and filed the targets named under Filed targets.
Product kind: a sampling daemon (`loadmon-api`, LaunchAgent `com.marcelocantos.loadmon`) and a menu-bar app (`Loadmon.app`). The lens applies. The privileged helper `loadmond` was left alone and was not sampled.

## Provenance

The daemon process was pid 8100, `/Users/marcelo/.local/bin/loadmon-api --addr 127.0.0.1:18746`, which is what [launchd/run-loadmon-api.sh](launchd/run-loadmon-api.sh) execs. `loadmon-api --version` printed `0.11.0`. The file was 5,267,248 bytes, sha256 `be1f1d648d7d88c8f5cb24703e3059d6f16b1759de96864c5a8c6349d23313b3`, mtime 2026-12-08 18:42:48 +11. `master` at the time of this pass was `bda835a`, committed 2026-12-08 18:44:20 +11, about two minutes after that mtime. The last commit already on `master` at the mtime was `594093d` (2026-12-08 15:37:46 +11). The binary has no embedded revision string (a search of its strings for the repo path and for `bda835a` found neither), so this pass cannot tell a build of `594093d` from a build of a dirty tree that was committed as `bda835a` two minutes later. It is not the `bda835a` tree as committed.

The menu-bar app was pid 21650, `/Users/marcelo/work/github.com/marcelocantos/loadmon/.build/Loadmon.app/Contents/MacOS/Loadmon`, mtime 2026-12-09 12:45:04 +11, `--version` `0.11.0`. That checkout was on `brightness-toggle` at `31ac6af` (2026-12-09 12:45:14 +11), the owner's branch, not this worktree. It was sampled as it was running.

Host: 16 CPUs (`sysctl hw.ncpu`), 128 GiB (`sysctl hw.memsize` = 137438953472). During the half hour the one-minute load average (`sysctl vm.loadavg`, once a sample) ranged from 36 to 152.

## Method

cv job 742, pool `default`, label `loadmon steady-state sample`, exit 0. The script `.lens/sample.py` (not committed) took 31 samples. The first stamp is 2026-12-09 18:12:10 +11 and the last is 18:42:11 +11, 1801 seconds of start-to-start time. Each sample's start is the `ps` / `footprint` / libproc / window reading. `top -l 2 -s 30` then runs and is the idle-wakeup and short-window CPU reading for the following half minute. No loadmon HTTP request was made. Nothing was signalled.

| Number | Command | Unit |
|---|---|---|
| CPU time | `ps -o time=` | seconds, `[dd-]hh:mm:ss` |
| RSS | `ps -o rss=` | KiB |
| Dirty footprint | `footprint -p`, the `phys_footprint` line | the tool's own `MB` |
| Lifetime peak footprint | `footprint -p`, `phys_footprint_peak` | the tool's own `MB` |
| Per-thread CPU | `proc_pidinfo` `PROC_PIDLISTTHREADS` and `PROC_PIDTHREADINFO` | `pth_user_time + pth_system_time` as nanoseconds |
| Idle wakeups and a 30-second CPU | `top -l 2 -s 30 -pid <daemon> -pid <app> -stats pid,cpu,idlew,threads`, second sample | as `top` printed them |
| Open files | `lsof -n -P -p`, first and last sample, header excluded | count |
| Children | `ps -ax -o pid,ppid,time,command` at each sample | processes whose ppid is the daemon or the app at that instant |
| Popover | `CGWindowListCopyWindowInfo` for the app pid, on-screen flag and bounds | windows |

Thread times are nanoseconds. The threads alive at both ends, summed from `pth_user_time + pth_system_time`, account for 534.5 of the daemon's 606.0 CPU seconds (cv job 750, recomputed from the same `samples.jsonl`). Threads seen for only part of the window hold 0.2 s at the sample instants, so the other 71.5 s is the gap between `ps` and the counters of threads the samples actually saw. It is not a measured sum of dead threads. A core fraction is that thread's CPU seconds divided by wall seconds, which is the fraction of one core, not of the machine.

`top`'s thread column is sometimes `10/2`. Those rows are included below; the CPU and IDLEW fields were read from the saved `top` text for all 31 samples.

## Baseline

### Daemon, whole half hour

606.0 CPU seconds in 1801 seconds: **1211 CPU-seconds per hour, 33.6% of one core.**

At 18:12:10 the process had already been up 12:14:22 and had used 83:46.07 of CPU time: **411 CPU-seconds per hour, 11.4% of one core**, over its life before this window.

Where the half hour went, by thread CPU time:

| Thread | CPU seconds | Share of one core | Share of the 606 s |
|---|---:|---:|---:|
| `loadmon-volume` | 247.7 | 13.8% | 40.9% |
| `loadmon-disktree-walk` | 221.3 | 12.3% | 36.5% |
| `loadmon-disktree` | 48.1 | 2.7% | 7.9% |
| `loadmon-sample` | 17.3 | 1.0% | 2.9% |
| gap, `ps` minus threads seen at both ends | 71.6 | | 11.8% |

`top`'s second sample (30-second window) for the daemon ranged from 2.3% to 77.6% CPU, median 38.7%. IDLEW was 0 on all 31 samples. The same column was 0 while `top` itself showed the daemon at 50% CPU and the host with about half its CPUs idle, so this pass does not have a wakeup rate. The column did not move.

RSS (`ps`) started at 789,664 KiB (771 MiB), reached 1,212,368 KiB (1184 MiB) at 18:23:11, and ended at 585,584 KiB (572 MiB). Dirty footprint started at 194 MB, fell to 171 MB, reached 545 MB at 18:23:11, was back to 182 MB at 18:32:11, and ended at 190 MB. `phys_footprint_peak` stayed 743 MB on every sample, so this window did not raise the process's lifetime peak. A least-squares line through the half hour slopes downward (the end is below the start) and does not describe the series. The series is a hump during the census and the re-walks, then a release.

Open files: 36 at the first sample and 36 at the last. libproc thread count: 11 to 15. One child was alive at every sample: pid 13690, a long-lived `curl` of the OrbStack Docker events socket. Its CPU time moved from 0:01.18 to 0:01.22, four hundredths of a second. No other child was alive at a sample instant.

### The same daemon in two stretches

From 18:14:11 to 18:24:11 (600 s), `loadmon-disktree-walk` used 211.0 CPU seconds, **35.2% of one core**. That counter is one pthread, tid 6139769056, present at every sample; it is not `loadmon-volume` (tid 6140342496) and not `loadmon-disktree` (tid 6139195616). In that same ten minutes the process used 342 CPU seconds (57% of one core) and `loadmon-volume` used 82 CPU seconds (14% of one core). The volume thread was at 0.00 CPU seconds in every minute through 18:19:11, while the walk thread was already near 40% of a core. Full minutes inside the walk ran from 30% to 43% of one core (the minute the walk finished, ending 18:24:11, was 8%). From 18:24:11 the walk counter stayed at 221.34 CPU seconds through 18:42:11.

From 18:35:11 to 18:42:11 (420 s), after `loadmon-volume` and `loadmon-disktree-walk` had both gone quiet, the process used 21.65 CPU seconds: **186 CPU-seconds per hour, 5.2% of one core.** The eight minute-to-minute rates were 2.7%, 3.2%, 3.1%, 4.8%, 5.0%, 9.3%, 5.7% and 5.5% of one core (median 4.9%). In that stretch `loadmon-disktree` was 2.2% of one core, `loadmon-sample` was 1.0%, and the other two named threads were at zero. Dirty footprint sat between 189 MB and 221 MB.

The re-list thread's half-hour average was 2.7% of one core. Three one-minute buckets were 5.3%, 5.9% and 6.4%.

### Menu-bar app, popover closed

No Loadmon window was on screen at any of the 31 samples. One window was 634 by 686 points, off screen, every sample. The popover content size is 608 by 660 ([App.swift](Sources/Loadmon/App.swift) `Panel.width` and `Panel.base`). A second window was 140 by 21, alpha 0.1, also off screen, every sample. The popover-open state did not occur, and it was not opened.

With the popover closed the app used 3.89 CPU seconds in 1801 seconds: **7.8 CPU-seconds per hour, 0.22% of one core.** Minute rates stayed between 0.18% and 0.26% of one core. Dirty footprint was 43 MB on every sample. RSS moved from 100,848 KiB to 100,720 KiB. `phys_footprint_peak` stayed 316 MB, a peak from before this window. Open files: 49 and 49. No children. `top` IDLEW was 0 on all 31 samples. libproc showed the thread `com.apple.NSEventThread` plus unnamed threads; their combined CPU is the 3.89 seconds.

## Findings

Ranked by measured CPU in this window.

### 1. The re-walk thread ran at 35% of a core while it had work

Mechanical. The README says each of the two FSEvents worker threads keeps under 5% of a core. That sentence is the contract: the code changes, and the README stays. The code names the share `workerCoreShare = 0.05` and, after a pass that used `c` seconds of CPU, sleeps so the pass and the sleep together take `c / 0.05` seconds ([DiskTreeKeeper.swift](Sources/LoadmonDaemonKit/DiskTreeKeeper.swift) `work(walks:)`). `passCPUSeconds` (0.25) stops a re-list pass so that sleep is seconds, not minutes. That check is only in `drainLists`. `drainWalk` calls `VolumeWalk.list`, which runs until the subtree finishes, and the sleep runs only after `drainWalk` returns. The two threads are `loadmon-disktree` (re-lists) and `loadmon-disktree-walk` (whole-subtree re-walks).

`loadmon-disktree` held the budget on the half-hour average (2.7% of one core, 48 CPU seconds). `loadmon-disktree-walk` did not, for the minutes the subtree walk was inside one pass. The 211 CPU seconds are tid 6139769056, the same pthread at every sample. The log line for that pass is `disk tree re-walked /System/Volumes/Data/Users/marcelo in 573.4 s` (wall). Full minutes inside it were 30% to 43% of one core. The counter reached 221.34 CPU seconds at 18:24:11 and did not move through 18:42:11. That flat stretch is the start of the sleep after the pass. For about 200 CPU seconds over 573 seconds of wall, `cpu / 0.05 - wall` is on the order of an hour, and the sample ends 18 minutes into it. A sleep that runs only after the whole subtree cannot show 5% during those busy minutes. The earlier reading, that a cap which slept after each pass would have shown 5% while the walk was busy, does not match this `drainWalk`: the pass is the subtree.

The sampler thread `loadmon-sample` stayed at 1.0% of one core for the whole half hour, including through the burst. The 5-second sample loop ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift) `loop`, `tickSeconds = 5`) is a small part of the cost.

Trade-off: yielding the re-walk at `passCPUSeconds`, then sleeping, makes a large subtree finish later, so those directory sizes lag by about `cpu / 0.05` seconds of wall time instead of the uncapped pass. The re-list thread is already separate so that a long re-walk does not block ordinary directory updates. The subtree is still published once, when the walk finishes.

### 2. The half hour's largest cost was a disk-level census, and it released its memory

The volume thread (`loadmon-volume`) used 248 CPU seconds, 14% of one core across the half hour and about 40% of one core in its busy minutes, and it is the reason the half hour (1211 CPU-seconds per hour) is three times the process's 12-hour average (411). Dirty footprint rose from 171 MB to 545 MB and was back to 182 MB by 18:32:11. RSS followed it up to 1184 MiB and later fell to 572 MiB, six minutes after the dirty footprint had already dropped: the resident set was holding reclaimable malloc, then returned part of it. This matches the walk freeing its observations when it returns. It is not a steady-state leak over this window.

It is not the 24-hour daily walk, and it is not a one-off after a 07:00 restart. This pid did not restart at 07:00. At 18:12:10 its etime was 12:14:22, and the log line after the last `listening` records a process-list block `since 2026-12-08T18:57:59Z` (05:57:59 +11). The tree was not resumed (`the volume's event store changed`), so that boot started `volume census started (no disk tree)` and finished it in 627.3 s, around 06:08. The census in this sample is a later `volume census started (disk level low)`, duration 688.0 s, settled 17.0 s after publish. The volume thread's CPU is 0 through the minute ending 18:19:11 and runs through the minute ending 18:32:11, which is a start near 18:20. `onDiskWorse` ([Detector.swift](Sources/LoadmonDaemonKit/Detector.swift)) fires when the level becomes `critical`, or `low` from `ok`. It does not fire on `VolumeWalk.interval` (24 hours) and it does not fire again while the level stays put. `requestGap` is 30 minutes. This same boot also logged `disk level critical` censuses (durations 501.2 s, 473.0 s and 439.4 s) before the low one. The log's two `daily` starts are from earlier process lives, not this boot. Re-walks recur on the same boot: a pending overflow queues ancestors (`disk tree queue overflowed; re-walking N directories`). This boot logged that three times, then re-walked `/Users/marcelo` in 321.1 s, 713.7 s and 573.4 s. The 573.4 s walk is the pass above. No target is filed for the census. It is the walk the daemon exists to do.

## Proposed targets

Intake files these through bullseye. The ids are under Filed targets.

### Ratchet — mechanical

Desired state: `swift test` locks the two constants that do not move with host load. A pass that used `c` seconds of CPU sleeps so the pass and the sleep take `c / workerCoreShare` seconds (`workerCoreShare` is 0.05), and a re-list pass stops at `passCPUSeconds` (0.25). The test is exact against those constants. It does not start a 10-minute `loadmon-api`.

The quiet window is not a process-wide ceiling. From 18:35:11 to 18:42:11 the daemon used 21.65 CPU seconds in 420 seconds (186 CPU-seconds per hour, 5.2% of one core) and dirty footprint stayed between 189 MB and 221 MB. That is one window on a host at load 36–152. Minute rates inside it spread from 2.7% to 9.3% of one core. Ten runs, some under load, were not taken, so this pass does not lock 186 CPU-seconds per hour or 221 MB. `make test` runs unit tests and journeys. The repo has no `make gate`. The four-hour footprint slope stays unmeasured and is not a target.

### Re-walk thread — mechanical

Desired state: the code changes, and the README does not. While a subtree re-walk is in progress, `loadmon-disktree-walk` uses at most 5% of one core in each minute, because `drainWalk` yields at `passCPUSeconds` the way `drainLists` already does, and the existing sleep in `work(walks:)` then holds `workerCoreShare`. README.md keeps the sentence that each of the two worker threads keeps under 5% of a core. The subtree is still published once, when the walk finishes.

Evidence: 211 CPU seconds in 600 seconds, 35.2% of one core, from 18:14:11 to 18:24:11, full minutes at 30% to 43%, on tid 6139769056, during the 573.4 s wall re-walk of `/Users/marcelo`. The re-list thread's half-hour average, 2.7%, is the comparison that says the sliced pass can hold. 🎯T1.4.2 already records a short live window at that bound. 🎯T2.8 is the tree. This target is the long re-walk those did not hold to 5% during the pass.

## What the code is doing on a timer

Read, not timed separately. The half-hour's thread split is the measurement of which ones cost CPU.

- Sample loop, every 5 seconds, thread `loadmon-sample`: system counters and the process list via libproc. 1.0% of one core for the whole window.
- Drive occupancy, every 60 seconds with 5 seconds of leeway, its own queue.
- Docker inventory, every 10 seconds with 1 second of leeway. `DockerContainers.get` runs `/usr/bin/curl` for the container list and for up to 24 container stat calls. A separate long-lived `curl` watches the engine event stream (the one child this pass saw).
- Disk tree: an FSEvents stream with 10 seconds of latency, plus the two worker threads above. When a worker has nothing queued it sleeps 0.5 seconds.
- Directory watch: a second FSEvents stream, latency 5 seconds, drained on the fold, capped at 50,000 pending paths.
- Location fold runs with the minute fold: path resolve at most hourly, candidate scan every 600 seconds, spyder poll from config (default 3600 seconds), simulator-lease poll every 60 seconds when simulators are in scope. Each of those shells out or fetches when due.
- T3 poll, at most every 60 seconds per thread.
- `nettop` runs only while a detail request is younger than 10 seconds, or while network use is above 50% ([Daemon.swift](Sources/LoadmonDaemonKit/Daemon.swift) `updateDetail`). The menu-bar app requests detail when the popover opens.
- The app's `Timer` fires every 1 second. `refresh` asks the daemon for status every 5 seconds even when the popover is closed, and fetches the process tree, culprits, disk tree and history only while `detail` is set.

In-memory bounds that are in the code: process rings are trimmed to one hour (`LedgerLimits.ringSeconds`), the system graph kept on the daemon is trimmed to seven days (`TimeScale.distantAge`), exited processes are dropped once their minute has been folded, and the disk tree folds a subtree under 16 MiB and 2,000 entries into one leaf. `DiskTree.reserve` comments that the tree's memory budget is 150 MiB; that is why it reserves capacity, and it is not a runtime check. This pass did not separate the tree's bytes from the rest of the 190 MB dirty footprint.

## Not findings

- The 5-second sample loop, the menu-bar status poll every 5 seconds, and the census. Their costs are above. The census in this window is the disk-level walk, not a leak. The closed popover already skips the detail fetches; the app's 7.8 CPU-seconds per hour is that closed state.
- Dirty footprint rising to 545 MB and returning to 190 MB inside the same half hour. RSS ending below where it started. That is a census working set, released.
- One-minute buckets of the re-list thread at 5.3–6.4% against a half-hour average of 2.7%. A pass and its sleep can fall on either side of a minute boundary.

## Not measured

- Idle, beside the installed daemon. The repo documents `--data-dir` and another `--addr` for a second process. One was not started. A second sampler during this window would have changed the process being measured, and the thread split already separates the sample loop (1.0% of one core throughout) from the census and the re-walk.
- Three idle repeats, so there is no run-to-run spread.
- A four-hour footprint slope. The half hour shows a hump that was released, and says nothing about a slow leak under the between-census rate.
- Memory over days. Loadmon's own history API was not queried.
- The popover-open state of the menu-bar app. It was not on screen, and it was not opened.
- Idle wakeups as a rate. `top` printed 0 every time. See the baseline.
- CPU of the short-lived Docker `curl`s. Only a child alive at the sample instant was counted. The events `curl` cost 0.04 CPU seconds. The stat `curl`s the 10-second refresh starts, and then reaps, are absent from that count.
- `loadmond` (pids 559 and 634 were present at the start of the pass and were not sampled).
- Disk bytes per hour. That is the write-path lens.

## Filed targets

Filed targets: 🎯T62 (ratchet, mechanical; the sleep and the 0.25 s re-list cut, exact against the constants), 🎯T63 (re-walk, mechanical; the code yields during a subtree walk, the README's 5% sentence stays; depends on 🎯T62).

2026-12-09, via bullseye, on this branch. Nothing filed for the census. The 10-minute process soak and the four-hour footprint slope are not targets: one window does not set their tolerance.
