# Loadmon design: load accounting for agent workloads

Status: approved direction, not yet built. Written 2026-11-14 for an agent to
execute phase by phase. Targets: 🎯T2 and its children 🎯T2.1 to 🎯T2.9.
Revised the same day after an independent executor review (section 21).

## 1. Purpose and non-goals

Loadmon today is a monitor the owner looks at. It becomes a load accountant
that agents answer to.

- Every unit of load on the host has an owner, called a **workload**: a T3
  Code thread, a Jevons agent, a standalone agent session, an app, a service.
- Loadmon measures load across CPU, GPU, memory, disk I/O, disk occupancy and
  network, per process and per workload, and keeps a history.
- When a workload's load is excessive, Loadmon opens an **incident** with
  evidence, publishes it through the API, and hints Sentinel that something
  changed (section 11).
- Loadmon tells no one else and acts on nothing. Sentinel is the first-line
  responder: it decides who is told, including a workload's driving thread,
  and what is done. The owner is the second line. (Decided 2026-11-15; until
  then Loadmon had its own notifier and planned throttling, removed in
  schema 6.)
- The menu bar and graph remain as a curiosity. Nothing new is built on them;
  the API serves Sentinel.

Non-goals:

- No language model inside Loadmon. Detection is rules. Sentinel does the
  investigating, by querying the API.
- Loadmon never terminates a process and never deletes or modifies a file
  outside its own data directory.
- No remote access. The API stays on loopback.
- No per-thread (kernel thread) accounting, no per-file history.
- Energy is not tracked (fact F9).

## 2. How to execute this document

You are the executing agent. Read this section before anything else.

1. Read `AGENTS.md` in this repo and follow its Delivery section after every
   phase that changes the running program: `make supervise`, `make run` when
   the app changed, confirm the LaunchAgent is running and `/health`, report the pid.
2. Phases are sections 20.1 to 20.9. Do them in order. One phase is one
   bullseye target. Work on `master`, commit freely, never push, never open a
   pull request, never cut a release.
3. Never run `sudo`. Never replace or unload the installed LaunchDaemon
   `loadmond`. Section 22 lists the steps that belong to the owner; stop at
   each and ask.
4. Before writing SQL read `~/.claude/sql.md`. Before creating a binary or a
   committed shell script read `~/.claude/conventions.md` and
   `~/.claude/bash.md`. Before code that reads external input, walks graphs
   or signals processes read `~/.claude/defensive-coding.md`. Before adding
   or citing an end-to-end test read `~/.claude/journeys.md`.
5. Iterate on a build that runs beside the installed one:
   `swift build && .build/debug/loadmon-api --addr 127.0.0.1:18747 --data-dir "$(scratch-root)/loadmon-dev" --no-disk-walk`.
   Never point a development build at the live data directory. A daemon
   started with `--data-dir` is a **development run**; section 9.4 limits
   what it may do. Remove the scratch directory when the phase ends.
6. Section 3 lists facts measured on this host. Treat the ones marked
   "measured" as true. Section 23 lists what was not verified; verify each
   item when its phase starts and record the result in section 21.
7. Thresholds and budgets in this document are defaults. They live in one
   `Defaults` enum and in the config file (section 18). Do not scatter
   literals.
8. A phase is done when every acceptance line of its target holds and you
   can cite the test or measurement that shows it. Achieve the target with
   that evidence as the attestation. Do not certify from reading the code.
9. If this document is wrong or a step is impossible, fix the document in
   the same commit and add a line to section 21. The document and the code
   must agree at every commit.
10. Sentinel reads `/health`, `/v1/directories/problems` and
    `/v1/directories/growth`. Their output shape is frozen. The consumer is
    `~/work/github.com/marcelocantos/sentinel/loadmon.go`; read it before
    touching those routes. Other existing routes and their tests may change
    where this document says so.

## 3. Facts about this host

MacBook Pro M4 Max, 16 cores (12 performance, 4 efficiency), 128 GiB, macOS
26, on 2026-11-14, as the console user, not root. About 1,800 processes.

Measured by the author:

| # | Fact | Evidence |
|---|---|---|
| F1 | `proc_pid_rusage(pid, RUSAGE_INFO_V4)` succeeds for the user's own processes (1,452 of 1,766) and fails for other users'. All agent processes are the user's. | Sweep took 2.9 ms. |
| F2 | `ri_user_time` and `ri_system_time` are in Mach time units, not nanoseconds. Multiply by `mach_timebase_info` (125/3 here). | A one-second busy loop read 0.024 s as nanoseconds and 0.998 s after conversion. |
| F3 | `ri_phys_footprint` tracks memory exactly. | Touching 256 MiB raised it by 256.2 MiB. |
| F4 | `ri_diskio_byteswritten` tracks writes exactly. | Writing 64 MiB with `fsync` raised it by 64.0 MiB. |
| F5 | `ri_child_user_time + ri_child_system_time` on a parent includes the CPU of children it has reaped, and the credit chains to the grandparent. | A shell that ran ten short children showed 0.007 s own and 4.198 s reaped. |
| F6 | `sysctl(KERN_PROCARGS2)` returns the argument and environment block for the user's own processes, and fails for others. | 1,451 processes in 14.9 ms; 4.1 MB of environment in total. |
| F7 | T3 Code sets `T3CODE_THREAD_ID` in the environment of everything it starts, and children inherit it. | 44 live processes carried it, across 4 threads. |
| F8 | `proc_pidinfo(PROC_PIDVNODEPATHINFO)` gives the working directory of the user's own processes. `responsibility_get_pid_responsible_for_pid` (private, found with `dlsym`) returned the T3 Code app's pid for a process deep under it. | 2.4 ms for the sweep. |
| F9 | `ri_billed_energy` did not move during a one-second busy loop. | Delta 0. Energy is out of scope. |
| F10 | `t3 thread send [--json] <thread> <message\|->` exists. Its help says a busy thread gets the message as its next turn and nothing is interrupted. `t3 thread show --json <thread> --messages 0` returns `{"thread": {...}}` with `status`, `activeRunId`, `archived`, `settled`, `worktreePath`, `title`, `link`, `parentThreadId`, `updatedAt`. The CLI works from an empty environment with only `HOME` set. Path: `~/.t3/bin/t3`. | Ran `show` under `env -i`. `send` was not exercised (gate G3). |
| F11 | `blurter send --app NAME --severity problem\|ok\|info --subject TEXT --body - --key TEXT --link URL` spools an owner notification and never blocks. | Its `--help`. This is the channel Sentinel uses. |
| F12 | `sysctl(KERN_PROC, KERN_PROC_ALL)` returns every process, including other users', with pid, parent pid, uid, start time, name, process group, controlling terminal and zombie state, in one call. Its start times equal `proc_bsdinfo`'s. `proc_pidpath` works for other users' processes too. | 1,816 entries in 0.8 ms; 0 mismatches over 1,479 comparable; path for 335 of 336 other-user processes. |
| F13 | The host was using 33.1 GiB of 34.8 GiB swap while the kernel pressure level read 1 (normal). | `sysctl vm.swapusage`, `kern.memorystatus_vm_pressure_level`. Swap is recorded beside the pressure level. |
| F14 | Environment variable names seen on live processes that could identify a driver: `T3CODE_THREAD_ID` (36), `CLAUDE_CODE_SESSION_ID` (33), `JEVONS_GATE_HEAVY_LEASE` (21). Nothing identifies Codex or Grok processes. | `ps eww`, names only. |
| F15 | The kernel name of a Claude Code process is its version (`2.1.322`); the path it was invoked by is `~/.local/bin/claude`. supervisord's kernel name is `Python`, and its executable sits inside `Python.framework/…/Python.app/`. | `ps -o ucomm,comm`. |
| F16 | The legacy `sample.ts` column is in milliseconds. | Latest row 1794620355877. |
| F17 | launchd stops this program with a 10-second wait before killing it. | `launchd/com.marcelocantos.loadmon.plist`, `ExitTimeOut` 10 (`stopwaitsecs=10` under supervisord until 2026-11-16). |

Observed by the design review and not re-measured by the author; re-check
in the phase that depends on each:

| # | Fact |
|---|---|
| R1 | Under supervisord (until 2026-11-16) the kernel named supervisord as the responsible process of `loadmon-api`. Under launchd a LaunchAgent is its own responsible process and its parent is pid 1. |
| R2 | The `claude` process itself does not carry `CLAUDE_CODE_SESSION_ID`; its children do. |
| R3 | An exited child that has not been reaped stays in the pid list, and `proc_pid_rusage` still returns its final CPU. |
| R4 | FSEvents on `/System/Volumes/Data` reports paths as `/Users/…` and `/private/…`, not `/System/Volumes/Data/…`. |
| R5 | `taskpolicy -b -p` and `-B -p` are accepted for an existing process. |

## 4. Current state and what is replaced

Three executables over `LoadmonKit` (`Package.swift`):

- `loadmond`: root LaunchDaemon. The installed binary dates from 24 October
  and predates per-process history and the stored disk census. It is the
  current writer of `metrics.sqlite`, at one sample per second.
- `loadmon-api`: a user LaunchAgent, `127.0.0.1:18746`. It stands down
  as a writer while the root helper lives, but still runs its own sampler for
  an in-memory process tree and its own disk walk.
- `Loadmon`: menu-bar app. It opens the database directly and reads the whole
  seven-day sample table every five seconds.

Measured standing cost: app 3.0% of a core, `loadmond` 2.0%, `loadmon-api`
1.0%.

Problems this design removes:

| Problem | Where | Fix |
|---|---|---|
| A stale root binary silently owns writing; version strings are hard-coded and identical. | `Sources/loadmond/main.swift`, `Sources/loadmon-api/main.swift` | The user-level daemon owns everything and uses a new database file. `/health` reports when the running binary was installed. |
| Two samplers; the tree sampler cannot see root processes. | `Sampler.swift`, `loadmon-api/main.swift` | One sampler. Unreadable processes are a reported remainder until phase 9. |
| The app re-reads seven days of rows every five seconds. | `App.swift` `refreshHistory` | The app is an API client; the daemon serves pre-binned graph columns from memory. |
| No memory, no disk occupancy, no per-process disk I/O. | `Probe.swift` | `proc_pid_rusage`, `host_statistics64`, `statfs` (section 6). |
| Short-lived children are invisible to five-second polling. | `Probe.swift` | Reaped-children accounting (section 6.4). |
| Per-process history rewrites a whole hour blob per dirty tick and keeps every hour in memory. | `ProcessSeries.swift` `ProcessArchive` | Replaced by append-only minute rows (section 8). |
| Retention deletes run every tick. | `Store.swift` `record` | Hourly. |
| The process list hides rows above a heavier row and cuts at 60%; rows churn. | `Policy.swift` `ProcessRanker` | Heavy subtrees over a time window (section 15). |
| Disk tree is rebuilt by a daily full walk and lost on restart; growth needs `fs_usage` and an open popover. | `VolumeWalk.swift`, `Streams.swift` | Persisted tree kept current from FSEvents (section 16). |
| Chain collapse needs exact byte equality. | `Policy.swift` `DirectoryRanker.collapseChain` | 95% share. |
| Network counters are 32-bit and wrap at 4 GiB. | `Probe.swift` | 64-bit interface counters (`NET_RT_IFLIST2`, `if_data64`). |

Deleted by the end of phase 2: `Store`, `WriterLock`, `RootHelper`,
`ProcessArchive`, `ProcessSeries` (except `ProcessKey`), `Collector`,
`Sampler`, the `detail` flag file, and the app's helper-install code path.
The legacy `metrics.sqlite` is not imported and never written; the graph
starts fresh, and the file is left for the owner to delete.

## 5. Architecture

### 5.1 Decision: the daemon is user-level

Facts F1, F6 and F12 show that a user-level process can identify every
process and can measure and attribute every process the user owns, which
includes every agent workload. Root adds only (a) measuring about 330 system
processes and (b) `fs_usage`. So:

- The user-level `loadmon-api` is **the daemon**. It samples, stores,
  attributes, detects, notifies, acts and serves the API.
- Root is an optional, narrow probe added last (phase 9).

Reasons: every deploy is `make supervise` with no sudo, so an agent can
iterate alone; a root process that reads environments, runs other programs
and serves HTTP is a needless attack surface; throttling is naturally limited
to the user's own processes.

This reverses the earlier recommendation of a single root collector. The
measurements above are why.

### 5.2 Processes

| Binary | Runs as | Role |
|---|---|---|
| `loadmon-api` | user, LaunchAgent `com.marcelocantos.loadmon` | The daemon. Name kept so `make supervise` and Sentinel's port record keep working. |
| `Loadmon` | user, menu bar | API client only. |
| `loadmonctl` | whoever runs it | Thin API client for agents and the owner (section 14). The name avoids a clash between `Loadmon` and `loadmon` on a case-insensitive volume. |
| `loadmon-burn` | tests only | Synthetic load: `--cpu N --mem MiB --write MiB --seconds S --children N --child-seconds S --setsid`
  (`--setsid` puts it in its own session, away from any terminal's foreground group). Not installed. A dependency of the test target so tests can find it in the build products. |
| `loadmond` | root, optional | Privileged probe (section 5.4, phase 9). |

The stale installed `loadmond` keeps running until the owner removes it
(gate G5). It writes only the legacy `metrics.sqlite`, which nothing reads
after phase 2.

### 5.3 Modules

Two library targets, so that the app cannot touch the database by
construction:

- `LoadmonKit`: shared. Models, `TimeScale`, `ProcessKey`, API JSON types,
  an HTTP client, formatting, and the action-journal replay (section 12.4).
  Links nothing but Foundation. The app
  and `loadmonctl` depend only on this.
- `LoadmonDaemonKit`: everything below. Links sqlite3 and IOKit. Only
  `loadmon-api`, `loadmond`, `loadmon-burn` and the tests depend on it.

Phase 1 creates `LoadmonDaemonKit` for the new code and leaves the legacy
code in `LoadmonKit`; phase 2 deletes the legacy code and moves the linker
settings.

Parts of `LoadmonDaemonKit`, one file each. Pure parts take values and
return values, with no clock, file or process access.

| Part | Pure | Responsibility |
|---|---|---|
| `Probe` | no | Kernel calls (section 6). |
| `Ledger` | yes, given probe output | Process table, deltas, reaped-children credit, rings, minute folding. |
| `Attribution` | yes | Workload assignment (section 7). |
| `Schema`, `Database` | no | SQLite file, migrations, batched writes, retention. |
| `Rules` | yes | System state and findings (section 9). |
| `Incidents` | yes, fake clock | Lifecycle state machine (section 10). |
| `SentinelEvents` | no | Hints to Sentinel through `sen event` (section 11). |
| `Subtrees` | yes | Heavy-subtree list (section 15). |
| `DiskTree` | mostly | Incremental occupancy tree (section 16). |
| `API` | handlers pure given a snapshot | Routes (section 13). |

Threads: one sampling queue (the tick, at user-initiated QoS), one database
queue, one disk queue at utility QoS with `IOPOL_THROTTLE`, the existing
accept loop. The LaunchAgent sets `ProcessType` to `Interactive`: without it
launchd clamps every thread to utility priority, and on 2026-12-14, at a load
average of 500, samples went stale for minutes and a `/v1/overview` costing
15 ms of CPU took over 3 s, so Sentinel paged that loadmon was not answering. Readers get
an immutable snapshot swapped under a lock each tick; a request never waits
for the sampler or the database writer.

Data directory: `~/Library/Application Support/Loadmon/`, overridable with
`--data-dir`. Files: `loadmon.sqlite` (+ WAL) and `config.json`. A
`notify.log` left by an earlier build is no longer written.

### 5.4 Root probe (phase 9 only)

`loadmond` rebuilt as a probe. It keeps the existing label
`com.marcelocantos.loadmond` and path. It holds no database, no rules and no
network listener.

- Listens on the Unix socket `/var/run/loadmond.sock`, mode 0600, owned by
  the console user. On accept it checks `LOCAL_PEERCRED` and drops any peer
  whose uid is not the console user.
- Protocol: one request line, one length-prefixed JSON reply, connection
  stays open.
  - `sweep`: for every process the caller's uid cannot measure, the metric
    fields of section 6.3, plus the allow-listed stamps and `cwd`.
  - `fsusage start` / `fsusage stop` / `fsusage drain`: runs
    `fs_usage -w -f diskio` and returns `(pid, path, bytes)` aggregates
    since the last drain.
  - `version`: install time.
- The daemon treats the probe as optional. With it, other users' processes
  gain metrics and disk writes gain `direct` confidence (section 16.5).
- `kernel_task` (pid 0) is listed only in a tick whose sweep measured it.
  Only root can read it, and on a busy build host it is 2 to 5 percent of all
  CPU (memory compressor, I/O, interrupt threads). The sweep request is the
  same `sweep` with pid 0 among the pids, so the installed probe needs no
  change. It never becomes anyone's recorded parent (launchd's `ppid` is 0).

## 6. Process ledger

### 6.1 Identity

A process is identified by `(pid, start_us)`, where `start_us` is the kernel
start time in microseconds. In the API it is the existing `ProcessKey` text
form, built from the same two values; that form does not change.

Each tick starts with the process list: `proc_listallpids`, then one
`proc_pidinfo(PROC_PIDTBSDINFO)` per pid, or `sysctl(KERN_PROC, KERN_PROC_PID)`
for a process the first refuses (another user's, or a zombie). It gives,
for **every** process: pid, kernel parent pid, uid, start time, kernel
name, process group, controlling terminal, foreground process group of
that terminal, and whether it is a zombie; the rows equal
`KERN_PROC_ALL`'s (fact F12). It is not `KERN_PROC_ALL` itself: that call
waits on any process in the middle of an exec, and one stalled exec
stopped every caller for five minutes on 2026-12-02 (🎯T31, section 21).
The list and every per-process read of the tick (usage, facts, working
directory) run on a thread of their own before the ledger lock is taken,
and the tick waits at most `ProcessListWatch.defaultWaitSeconds` (2 s) for
them. A read that outlasts the wait is a **block**: the tick records the
system sample without process data, no second read starts while the first
is outstanding, the next tick that finds it answered applies it over the
whole interval since the last ledger tick, and the block is logged and
reported as `process_list` on `/v1/health` and `/v1/pressure` (section 13).
The ledger lock covers memory only, so no API reader waits behind a kernel
call. A process **vanishes** when it is absent from this list, not before.
A zombie stays in the table and keeps being measured.

Two parents are tracked, for different purposes:

- `parent` (recorded once, at first sight): the parent's identity. Look the
  kernel parent pid up in the table and accept it only if that process's
  `start_us` is not later than the child's. This is the tree used for
  display, attribution and actions. A process later re-parented to launchd
  keeps it.
- `kparent` (refreshed every tick): the kernel's current parent pid. This is
  who will reap the process, used only by section 6.4.

All state is keyed by identity, never by bare pid. Before any signal or
policy change (section 12) the daemon re-reads the pid's start time and
aborts on mismatch.

### 6.2 Per-process record

New processes are handled in ascending `start_us`, so a parent is always
recorded before its child.

At first sight:

| Field | Source | Available for |
|---|---|---|
| `pid`, `start_us`, `uid`, `kname`, `parent`, `kparent`, terminal fields | the tick's `KERN_PROC_ALL` | all |
| `exe` | `proc_pidpath` | all |
| `invoked`, `script`, `stamps` | one `KERN_PROCARGS2` read (section 7.2) | own user |
| `cwd` | `proc_pidinfo(PROC_PIDVNODEPATHINFO)` | own user |
| `responsible` | `responsibility_get_pid_responsible_for_pid` when `dlsym` finds it | all, else none |
| `workload` | section 7 | all |

`invoked` is the basename of the exec path at the head of the procargs
block (`claude` for fact F15). `script` is set only when `invoked` or
`kname` is a known interpreter (`python*`, `Python`, `node`, `bun`, `deno`,
`ruby`, `perl`, `sh`, `bash`, `zsh`) and the first argument after the
program does not start with `-`: it is that argument's basename without one
trailing extension (`supervisord`). No other argument is read for attribution.
The `memory` rule (section 9.2) is the exception: it reads the argument vector
of the one pid it names and stores that, bounded, on the incident. It is not
written to `proc`.

`names` = the distinct values of `kname`, basename of `exe`, `invoked`,
`script`. `display_name` = `script`, else `invoked`, else basename of `exe`,
else `kname`.

Exec detection: on each of a process's first three ticks, and whenever
`kname` changes, re-read `exe`, `invoked`, `script`, `stamps` and `cwd`; if
any changed, re-run attribution once (section 7.4). `cwd` is otherwise
refreshed once a minute.

### 6.3 Metrics

Processes are measured in ascending `start_us`. Per process, per tick, as deltas of cumulative
counters from `proc_pid_rusage(RUSAGE_INFO_V4)`:

| Metric | Unit | Source |
|---|---|---|
| `cpu_ns` | nanoseconds of CPU | `(ri_user_time + ri_system_time)` × timebase (fact F2) |
| `reaped_ns` | nanoseconds of CPU of exited children | section 6.4 |
| `mem_bytes` | bytes, a level not a delta | `ri_phys_footprint` |
| `read_bytes`, `written_bytes` | bytes | `ri_diskio_bytesread`, `ri_diskio_byteswritten` |
| `gpu_ns` | nanoseconds of GPU | existing IORegistry `accumulatedGPUTime` per client |
| `net_bytes` | bytes | `nettop` stream, only while detail is on (section 6.6) |

A process the daemon cannot measure (another user's, until phase 9) has an
identity and a workload but no metrics.

First sample of a process: if it started after the previous tick, its
deltas are its cumulative values; otherwise (the daemon started mid-life)
its deltas are zero. Either way its cumulative counters are remembered
(section 6.4 needs them).

System, per tick:

| Metric | Source |
|---|---|
| CPU % of all cores | existing `host_statistics(HOST_CPU_LOAD_INFO)` |
| GPU % | existing IORegistry gauge |
| Network % of link rate, bytes | existing logic, counters switched to 64-bit |
| Disk I/O % service time, bytes | existing `IOBlockStorageDriver` statistics |
| Memory used % | `host_statistics64(HOST_VM_INFO64)`: `(internal − purgeable + wired + compressor) × page size ÷ hw.memsize` |
| Memory pressure level | `sysctl kern.memorystatus_vm_pressure_level` (1, 2, 4) |
| Swap used bytes | `sysctl vm.swapusage` |
| Disk free bytes, disk used % | `statfs` on the volume holding the home directory |

### 6.4 Reaped-children accounting

Polling every five seconds never sees a process that lives for one second,
and a build is thousands of those. Fact F5 gives the fix: the kernel credits
a parent with the CPU of each child it reaps.

Definitions, per measured process:

- `own_total`: cumulative `ri_user_time + ri_system_time`, in ns, at its
  last successful measurement.
- `child_total`: cumulative `ri_child_user_time + ri_child_system_time`, in
  ns, at its last successful measurement.
- `last_total = own_total + child_total`. This is exactly the amount of
  this process's CPU that the ledger already knows about; when it is reaped
  its reaper's `child_total` rises by at least this much.
- `pending`: a list of `(amount_ns, tick_time)` credits waiting to be
  matched against this process's future `child_total` rise.

Each tick, in this order:

```
1. List processes (proc_listallpids and per-pid BSD info; section 6.1).

2. Measure every listed process, in ascending start_us. For each one measured:
       cpu_ns       = own_total_now - own_total      (first-sample rule of 6.3 applies)
       reaped_delta = child_total_now - child_total  (zero on a first sample of a process seen mid-life)
       own_total, child_total = the new cumulative values

3. V = the processes that vanished this tick: those absent from the list,
   plus those listed but whose measurement failed and that are not zombies
   (they were reaped between step 1 and step 2).

4. For each C in V, deepest first (descending start_us):
       credits(C) = a new credit of C.last_total (if C was measured)
                  + C's unmatched pending credits
                  + credits(D) for every D in V whose kparent was C
   If C's kparent is a live measured process P (not in V):
       append credits(C) to P.pending
   If C's kparent is itself in V, also append each of credits(C) to
   launchd's pending, once: C was reaped either by its dying parent (and
   reaches that parent's reaper) or, if it outlived the parent, by launchd.
   A credit is one shared amount, so whichever counter consumes it first
   takes it from both lists.
   A vanished process whose kparent is unmeasured or unknown contributes
   nothing. Pid 1 is no exception: when launchd is measured (phase 9) it is
   credited like any other reaper, and when it is not, the guard above
   drops the carry.

5. For each live measured process P, launchd last:
       known       = min(reaped_delta, sum of P.pending amounts), taken first
                     from credits only P can match, oldest first, then from
                     credits shared with launchd
       P.reaped_ns = reaped_delta - known

6. Drop pending entries older than 60 seconds.
```

Why each part is there:

- `last_total` at first sight is the cumulative value, even when the deltas
  are zero. Otherwise every daemon restart would dump each child's whole
  prior life onto its parent as one tick of `reaped_ns`.
- `carry` handles a parent and child that exit in the same tick (the normal
  shape of a build: make, sh, cc). The child's known CPU travels with its
  parent to the nearest surviving reaper. A vanished process's own
  unmatched pending travels too, because its reaper's counter includes it.
- `kparent`, not `parent`, decides who gets the credit, because an orphan
  is reaped by launchd and its original parent's counters never rise.
- Matching happens after everything is measured and V is known, so a child
  reaped in the middle of a tick meets its parent's counter rise in the
  same tick whichever was read first. A credit whose counter rise has not
  happened yet waits in `pending` for the next tick.

A group kill can make a parent die before its child. launchd then reaps the
child, but the child's last known `kparent` was the dead parent, so its credit
travels towards a grandparent whose counter never receives it. Until
2026-12-10 that double-counted: launchd's rise was unmatched, so the child's
known CPU was counted again on launchd, and the stale credit later cancelled
genuine reaped CPU of the grandparent (one tick on this host charged launchd
112 s it had already counted). The shared credit of step 4 removes the double
count. What remains is misattribution, never a gain or loss in the total: when
the grandparent has genuine unmatched reaped CPU in the same window it can
consume the orphan's credit before launchd does, so that much of its CPU is
charged to launchd's workload instead.

`reaped_ns` belongs to P's workload and is shown on P's row as "exited
children". Disk I/O of unobserved children cannot be recovered this way;
that is residue (section 23).

### 6.5 Rings and folding

- In memory: a ring covering the last hour (720 ticks) per process, per
  workload and for the system. Windows of an hour or less are answered from
  the rings.
- A process's ring is sparse: a tick is stored only when a counter delta
  (CPU, reaped, disk, network, GPU) is non-zero or the footprint moved by at
  least 1 MiB since its last stored entry. A ring outlives its process until
  its newest entry is an hour old.
- At each fold boundary (every minute): fold the ticks into minute rows
  (section 8) and hand them to the database queue as one transaction. On
  the hour: fold minute rows into hour rows and run retention.
- Memory budget for the rings: at most 60 MiB.

### 6.6 Detail streams

`nettop` runs only while detail is on. Detail is on when an API client
asked for it in the last 10 seconds (`GET /v1/ui/status?detail=1`) or
system network load is above 50%. Until phase 2 removes it, a fresh legacy
`detail` flag file also counts. `fs_usage` needs root and exists only with
the phase 9 probe.

### 6.7 Cost budget

One tick on this host: about 8 ms of kernel calls (facts F1, F8, F12) plus
folding. Budget: the daemon averages at most 1.0% of one core with no API
clients, and at most 150 MiB resident before the disk tree (section 16) and
300 MiB with it. Measured in section 19.4.

## 7. Workloads and attribution

### 7.1 Model

A **workload** is the unit that load is attributed to. Every
process in the table belongs to exactly one. A workload has:

- `key`: `<kind>:<id>`, unique and stable (grammar in 7.2).
- `kind`: `t3`, `claude`, `owner`, `agent`, `app`, `svc`. The first four are
  **agent kinds**.
- `rule`: the row of 7.3 that created it.
- `anchor`: the process whose own facts created the workload. Fixed at
  creation and never replaced. It may exit while the workload lives on.
- `title`: for display. For `t3` the thread title, fetched lazily (7.5);
  otherwise derived from the names.
- `driver`: who drives it. A `t3` workload's driver is the thread, whose
  state (7.5) the `orphan` rule reads. Loadmon does not message drivers;
  Sentinel does.

Load the daemon cannot measure is the **unobserved** remainder: system
total minus the sum over measured processes, per metric.

### 7.2 Stamps, keys and their grammar

Environments contain secrets (for example `CLAUDE_CODE_MESSAGING_TOKEN`).
The probe parses the `KERN_PROCARGS2` block in place and copies out only:
the exec path, the one argument that may become `script` (section 6.2), and
the values of exactly these environment keys:

`LOADMON_OWNER`, `T3CODE_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`, `SIMULATOR_UDID`,
`SIMULATOR_DEVICE_NAME`

and, for a process whose program name starts with `qemu-system`, the one
argument that follows `-avd` (the Android emulator's AVD name, at most 160
bytes; 🎯T64).

No other byte of the block is copied into any Swift value, stored, logged
or returned by this read, which runs for every process. A unit test feeds a
block containing canary values in another variable and in a later argument,
and asserts the canaries appear nowhere in the record, the database, the API
output or the log. The `memory` rule reads `KERN_PROCARGS2` again for its one
offender and copies that process's arguments, not its environment, onto the
incident (section 9.2). Those arguments are bounded and are not written to `proc`.

Validation, before use; an invalid value is ignored:

- `T3CODE_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`: a full UUID,
  `^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$`.
- `LOADMON_OWNER`: `^[a-z][a-z0-9_]{0,15}:[A-Za-z0-9._@][A-Za-z0-9._@-]{0,119}$`.
  The part before the colon is the **sub-kind**.

Workload key grammar: `^(t3|claude|owner|agent|app|svc|job|sim|emu):[A-Za-z0-9._@:-]{1,160}$`.
A key never contains `/` or a space. When an id is built from a name (rules
4, 7, 8), every character outside `[A-Za-z0-9._@-]` becomes `_`, and the
real name goes in `title`.

`LOADMON_OWNER=<sub-kind>:<id>` is the convention any tool can adopt to
claim its processes. Jevons and Grokbot adopting it is work in their repos
(gate G6).

### 7.3 Precedence

Evaluated at first sight, first match wins. "Matches a list" means any of
the process's `names` (section 6.2) equals an entry.

| # | Condition | Workload key | Creates |
|---|---|---|---|
| 1 | `LOADMON_OWNER` valid | `owner:<value>` | if new |
| 2 | `T3CODE_THREAD_ID` valid | `t3:<id>` | if new |
| 3 | `CLAUDE_CODE_SESSION_ID` valid, and the recorded parent's workload was not created by rule 1, 2 or 4 | `claude:<id>` | if new |
| 4 | matches `config.attribution.agent_executables` (default `claude`, `codex`, `grok`) | `agent:<name>:<pid>-<start_us>` | always |
| 5 | recorded parent exists, is not pid 1, and does not match `config.attribution.transparent_parents` (default `supervisord`) | the parent's workload | never |
| 6 | `responsible` is a live process other than itself, is not pid 1, and does not match `transparent_parents` | that process's workload | never |
| 7 | `exe` has a path component ending `.app`, with no earlier component ending `.framework` | `app:<that component without the suffix>` | if new |
| 8 | otherwise | `svc:<display_name>` | if new |

The process that makes a rule create a workload is that workload's anchor.

Notes:

- A direct child of a configured `attribution.orchestrators` executable
  starts a separate branch in the process tree. Its submission stamp, when
  present, determines its accounting workload using rules 1–3. A job with
  no recognised stamp gets rule 9, with key `job:<tag>:<pid>-<start-us>`.
  Descendants inherit that workload and execution tag. Unmatched reaped CPU
  at the orchestrator remains in the system's unobserved share.
- Rules 1 and 2 beat inheritance, so a T3 thread started from another thread
  is its own workload. A stamp is inherited through the environment, so a
  child normally matches the same rule and lands in the same workload.
- Rule 3's condition keeps one Claude Code session in one workload: the
  `claude` process has no session stamp (fact R2) and is caught by rule 4;
  its stamped children then fall through to rule 5 and inherit it.
- Rule 4 makes a bare agent in a terminal its own workload instead of
  dissolving into the terminal app.
- The `transparent_parents` exclusions make each supervised program its own
  `svc:` workload (facts F15, R1). A launchd job needs no entry: its parent
  is pid 1 and it is its own responsible process, so rules 5 and 6 skip it. Rule 7's framework exclusion keeps
  Homebrew Python programs out of `app:Python`.
- A process of another user has no stamps, so it resolves by rules 5 to 8.
  That keeps chains such as Terminal, `login` (root), `zsh` intact.

### 7.4 Stickiness

A process's workload changes at most once: when exec detection (section
6.2) re-runs attribution and the result now comes from rule 1 to 4 while
the earlier assignment came from rule 5 to 8. Nothing else moves a process
between workloads. A workload ends when its last process vanishes; its
history stays.

### 7.5 Driver state

`active`, `idle(since)`, `gone(since)` or `unknown`.

- `t3`: decided only by T3, read from T3's own state database
  (`statev2.sqlite` in `t3_state`, read-only, 50 ms busy timeout; 🎯T31).
  A thread with a run in `preparing`, `starting`, `running` or `waiting`
  (`orchestration_v2_projection_runs`) is `active`: that run is the one
  `t3 thread show` reports as `activeRunId`. Anything else, `queued` runs
  included, is `idle` from the first poll that saw it. Record that run's
  status (or `idle`), `archived`, `title` and `link`. Poll a workload only
  while it meets a rule's load condition or has an unresolved incident, at
  most once a minute. A thread, table or column the store does not have is
  `unknown`, and `unknown` never satisfies a rule. The daemon does not run
  `t3`: that command starts T3's server bundle and ran to its 20-second
  timeout, about a core each time, on a saturated machine.
- Every other kind: `active` while the anchor lives or any process in the
  workload matches `agent_executables`; otherwise `gone`, from the moment
  that stopped being true while other processes of the workload remain.
  (A launcher that starts an agent and exits does not make the workload
  `gone`; the agent exiting and leaving a dev server behind does.)

### 7.6 Coverage

`GET /v1/coverage?window=` reports, for CPU-seconds, written bytes and
footprint byte-seconds over the window:

- `by_rule`: the share of the **system total** that belongs to workloads
  created by each rule (the `workload.rule` column), and `unobserved`, the
  share the daemon could not measure. These sum to 1.
- `agent_share_of_measured`: the CPU, bytes or byte-seconds of workloads
  created by rules 1 to 4, divided by everything measured (the system total
  minus unobserved). This is the number gate G1 uses, so that system
  processes the daemon cannot read before phase 9 do not count against it.

## 8. Storage

SQLite, one file, written only by the daemon. Dialect: SQLite.

```sql
PRAGMA journal_mode = WAL;
PRAGMA synchronous = NORMAL;
PRAGMA foreign_keys = ON;
```

WAL is safe now because writer and readers are the same user. Run
`PRAGMA optimize=0x10002` after opening and `PRAGMA optimize` hourly and on
shutdown.

All timestamps are integer Unix seconds, UTC. Time-series tables are
`WITHOUT ROWID` with the timestamp **first** in the primary key and no
secondary index. That keeps every insert at the tail of one B-tree, so a
minute's write touches a handful of pages. A query for one entity scans the
time range and filters; at the retention sizes below that is at most a few
hundred milliseconds and is rare. Do not add an index by entity without
measuring the write volume it adds.

```sql
CREATE TABLE meta (
  key   TEXT PRIMARY KEY,
  value TEXT NOT NULL
) WITHOUT ROWID;

-- System series. Percentages are 0-100.
CREATE TABLE sys_5s (
  ts              INTEGER PRIMARY KEY,
  cpu             REAL    NOT NULL,
  gpu             REAL    NOT NULL,
  net             REAL    NOT NULL,
  disk_io         REAL    NOT NULL,
  mem             REAL    NOT NULL,
  mem_pressure    INTEGER NOT NULL CHECK (mem_pressure IN (1, 2, 4)),
  swap_bytes      INTEGER NOT NULL,  -- swap in use (memory paged out), vm.swapusage used
  disk_free_bytes INTEGER NOT NULL,
  net_bytes       INTEGER NOT NULL,
  disk_bytes      INTEGER NOT NULL,
  swap_allocated_bytes INTEGER,      -- schema 7: the swap files' size, vm.swapusage total; NULL before
  external_disk_io REAL,             -- schema 10: external drive service time; NULL before
  internal_disk_used REAL,            -- schema 11: allocated share of mounted internal storage
  external_disk_used REAL,            -- schema 11: allocated share of mounted external storage
  storage_writable_space INTEGER NOT NULL DEFAULT 0 -- the row's format: 0 storage figures from before schema 12; otherwise 1 plus flags: 1 the volume probe failed (disk_free_bytes is the last reading carried forward), 2 a disk_free_bytes of zero was read
) WITHOUT ROWID;

-- sys_1h has the same shape as sys_1m. ts is the start of the minute or hour.
CREATE TABLE sys_1m (
  ts                  INTEGER PRIMARY KEY,
  cpu_avg             REAL    NOT NULL,
  cpu_max             REAL    NOT NULL,
  gpu_avg             REAL    NOT NULL,
  gpu_max             REAL    NOT NULL,
  net_avg             REAL    NOT NULL,
  net_max             REAL    NOT NULL,
  disk_io_avg         REAL    NOT NULL,
  disk_io_max         REAL    NOT NULL,
  mem_avg             REAL    NOT NULL,
  mem_max             REAL    NOT NULL,
  mem_pressure_max    INTEGER NOT NULL,
  swap_bytes_max      INTEGER NOT NULL,
  disk_free_bytes_min INTEGER NOT NULL,
  net_bytes           INTEGER NOT NULL,
  disk_bytes          INTEGER NOT NULL
) WITHOUT ROWID;

CREATE TABLE workload (
  id         INTEGER PRIMARY KEY,
  key        TEXT    NOT NULL UNIQUE,
  kind       TEXT    NOT NULL,
  rule       INTEGER NOT NULL CHECK (rule IN (1, 2, 3, 4, 7, 8, 9)),
  title      TEXT    NOT NULL DEFAULT '',
  first_seen INTEGER NOT NULL,
  last_seen  INTEGER NOT NULL,
  ended      INTEGER
);

-- Only notable processes get a row (see below).
CREATE TABLE proc (
  id          INTEGER PRIMARY KEY,
  pid         INTEGER NOT NULL,
  start_us    INTEGER NOT NULL,
  parent_id   INTEGER REFERENCES proc(id) ON DELETE SET NULL,
  workload_id INTEGER NOT NULL REFERENCES workload(id),
  uid         INTEGER NOT NULL,
  name        TEXT    NOT NULL,   -- display_name
  exe         TEXT    NOT NULL DEFAULT '',
  cwd         TEXT    NOT NULL DEFAULT '',
  first_seen  INTEGER NOT NULL,
  ended       INTEGER,
  UNIQUE (pid, start_us)
);
-- Schema 8 and 9 indexed parent_id, name_id, exe_id and cwd_id for the hourly
-- prune. Schema 17 drops the parent, name and cwd indexes (section 21, 🎯T5):
-- only proc_by_exe (executable evidence) and proc_by_gen remain, and the prune
-- runs with foreign keys off in set-based passes.

-- One row per notable process per minute. proc_1h has the same shape.
CREATE TABLE proc_1m (
  ts         INTEGER NOT NULL,
  proc_id    INTEGER NOT NULL,
  cpu_ms     INTEGER NOT NULL,   -- own CPU in the minute
  reaped_ms  INTEGER NOT NULL,   -- exited children's CPU
  cpu_peak   INTEGER NOT NULL,   -- highest single-tick own+reaped CPU, in thousandths of a core
  mem_mb     INTEGER NOT NULL,   -- highest footprint in the minute
  read_kb    INTEGER NOT NULL,
  written_kb INTEGER NOT NULL,
  gpu_ms     INTEGER NOT NULL,
  net_kb     INTEGER NOT NULL,
  PRIMARY KEY (ts, proc_id)
) WITHOUT ROWID;
CREATE INDEX proc_1m_by_proc ON proc_1m (proc_id);  -- and proc_1h_by_proc on proc_1h

-- One row per active workload per minute. wl_1h has the same shape.
CREATE TABLE wl_1m (
  ts          INTEGER NOT NULL,
  workload_id INTEGER NOT NULL,
  cpu_ms      INTEGER NOT NULL,  -- own + reaped, all processes, notable or not
  cpu_peak    INTEGER NOT NULL,
  mem_mb      INTEGER NOT NULL,  -- highest sum of footprints in the minute
  read_kb     INTEGER NOT NULL,
  written_kb  INTEGER NOT NULL,
  gpu_ms      INTEGER NOT NULL,
  net_kb      INTEGER NOT NULL,
  procs       INTEGER NOT NULL,  -- highest live process count
  PRIMARY KEY (ts, workload_id)
) WITHOUT ROWID;

CREATE TABLE incident (          -- schema 6
  id          INTEGER PRIMARY KEY,
  workload    TEXT,                -- the workload key; NULL for the unattributed rule
  rule        TEXT    NOT NULL,
  severity    TEXT    NOT NULL CHECK (severity IN ('info', 'warn', 'critical')),
  state       TEXT    NOT NULL CHECK (state IN ('open', 'resolved')),
  opened      INTEGER NOT NULL,
  resolved    INTEGER,
  clear_since INTEGER,
  evidence    TEXT    NOT NULL     -- JSON, section 13.6
);

CREATE TABLE incident_event (
  id          INTEGER PRIMARY KEY,
  incident_id INTEGER NOT NULL REFERENCES incident(id),
  ts          INTEGER NOT NULL,
  kind        TEXT    NOT NULL CHECK (kind IN ('opened', 'reopened', 'severity', 'resolve')),
  detail      TEXT    NOT NULL    -- JSON
);
```

Rule 9 is an unstamped orchestrator job (section 7.3). Shipped schema steps 1 and 2 do not allow it: step 1's `workload.rule` check and step 2's `rule_1m.rule` check stop at 8. Schema step 13 rebuilds `workload` and `rule_1m` so both checks allow 9.

Disk tables are in section 16.

**Notable processes.** A process gets a `proc` row, and a `proc_1m` row for a
minute, when in that minute any of: own plus reaped CPU is at least 100 ms;
read plus written is at least 1 MiB; network is at least 1 MiB; footprint is
at least 64 MiB and moved at least 10% since its last stored row. When a
process becomes notable its recorded ancestors are stored too, so the tree
can be rebuilt. Workload rows always include every measured process,
notable or not.

**Retention**, run hourly, one transaction per table:

| Table | Kept |
|---|---|
| `sys_5s` | 8 days |
| `sys_1m` | 60 days |
| `sys_1h` | forever |
| `proc_1m` | 8 days |
| `proc_1h` | 90 days |
| `wl_1m` | 60 days |
| `wl_1h` | forever |
| `proc` | until ended and no series row refers to it |
| `workload` | forever |
| `incident`, `incident_event` | forever |

**Size budget** (estimates to be confirmed by measurement in phase 1):
about 200 notable process-minutes per minute and 30 active workloads give
roughly 50 MiB for `proc_1m`, 100 MiB for `wl_1m`, 30 MiB for the rest at
steady state, then under 25 MiB per year. Hard limits for the gate: the file
grows by at most 15 MiB per day in the first week, and the daemon's own
`ri_diskio_byteswritten` rises by at most 5 MiB per hour (the daily disk
tree save of section 16.3 is budgeted separately).

**Migrations.** `meta.schema_version` starts at 1. Changes are forward-only
numbered steps in `Schema.swift`, each in a transaction. Never edit a step
that has shipped.

## 9. Detection

### 9.1 System state

Computed at each fold from `sys_1m` and the rings.

| Dimension | State | Condition |
|---|---|---|
| CPU | `busy` | CPU averaged at least 85% over the last 5 minutes |
| Memory | `warn` | pressure level 2 or higher in each of the last 2 minutes |
| Memory | `critical` | pressure level 4 in the last minute |
| Disk | `low` | free below 60 GiB, or the projection says full within 24 hours |
| Disk | `critical` | free below 25 GiB, or the projection says full within 3 hours |

The disk thresholds are Sentinel's, on purpose. The projection is a
least-squares line through `disk_free_bytes_min` for the last 60 minutes; a
non-negative slope projects nothing. A second line runs through the last 5
minutes (the burst projection, 🎯T11). The level uses it instead when free
space has already fallen at least 30 GiB within those 5 minutes and it
projects a sooner full disk: the hour's line lags a burst (19 Nov, 189 GiB in
8 minutes, about 1,400 GiB an hour, read as 88 GiB an hour), and a single
step of a few GiB projects a fast line the next minutes do not follow. Both
are configurable (`rules.disk_burst`: `seconds`, `min_gib`, and, when a short
burst should not be read as a full disk, `sustain_seconds` and
`projected_min_gib`). `rules.disk.low_hours_to_full` and
`critical_hours_to_full` are the 24 h and 3 h lines (defaults unchanged).
`rules.disk.downgrade_after_seconds` is the folds' hold. A level says why, as
`basis` `time_to_full` or `free_floor`, on `/v1/pressure` and on the disk hint.

The hour's line is also held to sustained evidence (🎯T76): a release build
writes for an hour, projects "full in 22 hours" for that hour, and has never
filled a disk. The rate the level uses, and the rate `/v1/pressure` publishes as
`fill_bytes_per_hour` (which Sentinel reads), is the slowest of the hour's
line refitted at every 5 minutes back across the last 60 minutes and of a line
through the last 15 minutes. It is high only when the disk has been filling at
that pace throughout, so a burst of an hour or less leaves it near zero, and a
real fill is published about an hour and a half after it starts. A fill fast
enough to reach the `critical` horizon needs only 15 minutes of that evidence.
The raw fit is `raw_fill_bytes_per_hour`.

That forecast is loadmon 0.14.0's and is frozen (`ReleasedForecast`): the level
it sets and the rate it publishes are a contract with whoever reads them, and
no change may be later than 0.14.0 to a level on a real fill, or raise one
0.14.0 would not. [disk-forecast.md](disk-forecast.md) says why that leaves no
room to change the forecast itself, lists what is built around it, and
describes the test that holds the build to a frozen copy of 0.14.0. Around
the forecast:

- **What is published is 0.14.0's.** `/v1/pressure` and `/v1/overview` are
  judged at the last sample, whenever the request comes, on the samples
  0.14.0 kept (two hours and two minutes behind the newest, by the clock) and,
  after a restart, the rows it seeded (the last two hours' rows that have a
  disk reading). The level is not held. One difference is kept: a reading of
  zero bytes free is still a reading after a restart.
- **A stale probe is reported beside the forecast.** Freshness is real time:
  with no reading within 2 minutes of the request (the probe failing, or the
  sampler stopped) `probe` is `stale` and `reading_age_seconds` gives the age.
  The level and the rate are still the forecast's from the readings there
  are, as in 0.14.0, so a failed probe does not withdraw a level, and when
  the last reading leaves the history the level goes with it, as in 0.14.0; a
  disk that reads `ok` on old readings or none is reported `stale` (section
  13.4). A failed probe is always stored, marked (`storage_writable_space`,
  section 8).
- **The folds keep a hold, for hints and incidents only.** A fold's level
  that clears holds as `low` until the forecast has been clear for 30
  minutes of sampling: time asleep does not count. It is worked out again
  from the seeded rows at start. It decides when a `disk.level` hint is sent,
  when a census is asked for and how long a disk-writer incident stands; it is
  never a published level.
- **A fold nobody watched changes nothing.** A fold closed for a moment in the
  middle of a sleep, when the sampler next ticks, changes no fold level and
  sends no hint.

(`RuleConfig.diskSustainSeconds`, `diskFastSustainSeconds`,
`diskSustainStepSeconds`, `diskGapSeconds` and `diskClearSeconds`; not yet in
`config.json`.)

When the level rises from `ok` to `low`, or to `critical`, the daemon asks for
a fresh volume census (section 16). A request the forecast makes starts one only
if the last census started more than 6 hours ago; the daily walk and the disk
tree's own requests are unaffected. Overall level: `critical` if any
dimension is critical; else `busy` if CPU is busy, memory is warn or disk is
low; else `ok`.

### 9.2 Rules

Capacity: `cores` = `hw.ncpu`; `ram` = `hw.memsize`. "Cores over a window" is
`cpu_ms` (own plus reaped) summed over the window, divided by the window
length. Every window is expressed in seconds in the config, so a
development run can shorten it (section 18).

A fold counts when any of it lies inside the window, including one that
starts before the window and crosses its left edge. CPU and bytes written
from that fold count in proportion to the fraction of the fold inside the
window, so work from before the window does not enter a rate or a total. A
fold that lies wholly inside counts in full. Coverage is the sum of those
inside portions and has to reach the window's start: a gap, or a history
shorter than the window, still does not count (🎯T25).

| Rule | Fires for a workload when | Clears when | Severity |
|---|---|---|---|
| `orphan` | driver state has been `idle` or `gone` for 10 minutes, and the workload averaged at least 0.25 cores over those 10 minutes or holds at least 2 GiB. Below that line and at or above `floor_cores` or `floor_gib`, only after `persist_seconds` | the load is under the floor | warn |
| `cpu_contention` | CPU state is `busy`, and the workload used at least 50% of all CPU consumed on the host over the same 5 minutes | condition false | warn |
| `cpu_runaway` | the workload averaged at least 2 cores in every one of the last 120 minutes | condition false | warn |
| `mem_pressure` | memory state is `warn` or `critical`, and the workload has the largest footprint and holds at least 10% of `ram` | condition false | warn, or critical when memory is critical |
| `mem_growth` | footprint rose at least 8 GiB across the last 30 minute rows, no row fell more than 10% below the one before, and it now holds at least 16 GiB | footprint below 16 GiB or fell 10% | warn |
| `memory` | on one sample, a process's footprint is at least half of `ram`, or one workload's processes together are, or memory pressure is at least 2, or swap has grown by at least 4 GiB since the previous sample. Names the heaviest process that itself crossed, otherwise the heaviest process in the heaviest such workload, otherwise the heaviest process. Runs on every sample, not at the fold | none of those hold | warn, or critical when pressure is at least 4 or the named footprint is at least `ram` |
| `mem_runaway` | on every sample, skipping `vm_names`: a process holds at least 32 GiB for 10 minutes, or at least 48 GiB on this sample; or a process alive for an hour whose 15-minute floor has left its name's baseline, and a significant Theil–Sen rise on a 5 min / 15 min / 1 h / 4 h / 16 h / 64 h window projects the 32 GiB line inside `k` times that window. Hourly windows drop the process's first hour. A window counts only when the recent half also rises by 256 MiB. Warn uses `k=4`, critical `k=1`. Once open, the incident stays while a window is still a significant rise, or an absolute line holds. Runs on every sample, not at the fold. The text names the process, footprint, growth rate, projected time until the hold line and until memory is full, and what to do | the rise is no longer significant, and the process is not on an absolute line | warn when hours-to-hold < 4·W; critical when hours-to-hold < 1·W, or on either absolute line |
| `disk_writer` | disk state is `low` or `critical`, and the workload wrote at least 50% of all attributed bytes and at least 1 GiB in the last 60 minutes, with 60 minutes of history; or it wrote at least 20 GiB in 60 minutes while free space fell at least 10 GiB | condition false | warn, or critical when disk is critical |

Section 24 adds `disk_retained`, whose workload is a project, and lets a
project's profile keep `disk_writer`, `cpu_contention`, `cpu_runaway` and
`mem_growth` quiet for a burst that is normal for that project. `memory` and
`mem_runaway` are never quieted. Its evidence carries the named process's argument vector,
read with `KERN_PROCARGS2` for that pid only (at most 64 arguments, 1024
bytes each, 8192 bytes in all).

One rule has no workload:

| Rule | Fires when | Severity |
|---|---|---|
| `unattributed` | overall level has been `busy` or worse for 15 minutes and no workload rule is firing | info |

### 9.3 Evaluator

```
evaluate(now, system: SystemWindow, workloads: [WorkloadWindow], drivers: [key: DriverState], config) -> [Finding]
```

Pure. A `Finding` is `(workload key or nil, rule, severity, evidence)`.
`evidence` carries the numbers that satisfied the condition, the window, and
the workload's five heaviest processes by the rule's dimension. The
evaluator runs at each fold. The `memory` and `mem_runaway` rules also run on each sample, so
a runaway opens an incident within one sample of crossing; the fold refreshes
the same incident and keeps the arguments captured while the process was alive.

### 9.4 Scope

- `config.scope.exempt`: key globs. Matching workloads are never evaluated.
- `config.scope.only`: key globs. When non-empty, only matching workloads
  are evaluated, and `unattributed` is off.
- A development run (section 2, item 5) hints Sentinel only when its config
  names `sen_path`, so a test daemon with shortened thresholds never reaches
  the real Sentinel. Journeys point `sen_path` at a stub and set `scope.only`
  to their own test workloads.

## 10. Incidents

### 10.1 Identity

At most one unresolved incident per `(workload, rule)`. A finding for a pair
that has one refreshes its evidence; a change of severity is an event.
`unattributed` and the system rules have no workload.

### 10.2 Transitions

`clear_after` = 5 minutes, `cooldown` = 60 minutes.

| From | When | To | Event |
|---|---|---|---|
| none | fires, and the pair's last incident resolved more than `cooldown` ago or never existed | `open` | `opened` |
| none | fires, and the pair's last incident resolved within `cooldown` | that incident, `open` again | `reopened` (the id is kept, so a flapping rule is one incident) |
| `open` | fires with another severity | `open` | `severity` |
| `open` | the rule's clear condition has held for `clear_after` without a break | `resolved` | `resolve` (`why: cleared`) |
| `open` | the workload ended | `resolved` | `resolve` (`why: workload ended`) |

A rule can be doing neither (an `orphan` whose driver is active again but
whose load remains); the incident then stays open and its clear timer
restarts.

Schema 6 (2026-11-15) replaced the earlier `notified`, `reminded` and
`escalated` states with `open`. Those states existed only to drive the
notifier, which is gone; so are acks, escalation, message caps and modes.

## 11. Events to Sentinel

Loadmon tells Sentinel that something changed and nothing more. It runs

```
sen event --source loadmon --kind <kind> --id <id>
```

| Kind | Id | When |
|---|---|---|
| `incident.opened` | the incident id | an incident opens, or reopens when `hints.distinct_reopen` is not set |
| `incident.reopened` | the incident id | a reopen within `cooldown_seconds`, only when `hints.distinct_reopen` is true. A consumer that does not handle the kind maps it to `incident.opened` |
| `incident.changed` | the incident id | its severity changes |
| `incident.closed` | the incident id | it resolves |
| `disk.level` | `ok`, `low` or `critical` | the folds' disk level changes (section 9.1: the level with its 30-minute hold); the level at start is not a change |

- A hint, not a message. It carries no incident content; Sentinel reads
  `/v1/overview` or `/v1/incidents/{id}` for the facts. A refresh of evidence
  alone is not a hint: it happens every fold.
- `hints.distinct_reopen` (default false) is the only switch for
  `incident.reopened`. With it unset, a reopen is still `incident.opened`
  and the argv is unchanged. The incident stores the severity and evidence
  numbers of the last hint that was sent, and `/v1/incidents/{id}` exposes
  them as `last_hinted`: `{severity, numbers, ts}`. Null until the first hint.
- `notify`, when present, runs before a hint is sent. `on_resolve` names the
  severities whose close is announced. `reopen_same_situation_seconds` keeps a
  reopened id quiet unless the severity has risen or the magnitude has grown by
  `materiality` since `last_hinted`. A rise in severity always hints. Each rule
  is judged on one magnitude: `disk_writer` written bytes, `disk_retained`
  retained bytes, the memory rules `mem_bytes`, `mem_growth` the growth,
  `orphan` the larger of cores/`min_cores` and GiB/`min_gib`, and the cpu rules
  cores. `rules.cpu_contention` and `rules.cpu_runaway` may set `min_severity`.
  `rules.orphan` may set `min_cores`, `min_gib` and `or_open_seconds`.
  `ignore_lost_baseline` drops a `mem_growth` whose start is 0. A hint the
  policy withholds is counted, and `/v1/health` reports it as
  `sentinel_hints.suppressed`. With no `notify` key, none of this runs.
- A situation is one record per (rule, workload), not per incident id. The
  book keeps what was last hinted about the pair, and a new id for the same
  pair (a reopen after the cooldown, a return after a flicker) inherits it, so
  `/v1/incidents/{id}` shows `last_hinted` on the new id too. Its age is
  sampled seconds: a sleep, a dark wake or a restart does not age it, and it
  expires after `reopen_same_situation_seconds` of sampled time. A reopen or a
  new id is a hint only when the situation is new or expired, the severity has
  risen, or the magnitude has grown by `materiality`. The memory rules
  (`mem_pressure`, `memory`) are judged on the workload's footprint, and a
  footprint within 5% of the last hint is the same situation however small
  `materiality` is; system pressure is only the trigger. So for `mem_pressure`
  a change of the pressure level (warn to critical) is not an escalation: it
  hints only when the footprint has grown by `materiality`, and its close is
  announced at the severity last hinted, not the level at the close. Every rule
  whose severity comes from its own magnitude still hints on any rise.
  `rules.mem_pressure.clear_after_seconds` (default: `clear_after_seconds`)
  makes the clear sustained, in sampled seconds.
- `hints.detail` (default `off`) is how a consumer opts into the facts on the
  hint, so it does not have to read them back. `stdin` writes one JSON object
  on standard input and leaves the argv unchanged. `flag` appends
  `--detail <json>`. An incident object has `rule`, `severity`,
  `previous_severity`, `reopened`, `magnitude`, `previous_magnitude` and
  `workload_title`. A disk object has `level`, `previous_level`, `basis`,
  `free_bytes`, `fill_bytes_per_hour`, `hours_to_full` and `projection`.
- `disk.level` uses the levels of `/v1/pressure` (`ok`, `low`, `critical`),
  so the hint and the facts Sentinel then reads use the same words.
- Fire and forget. A 2-second timeout, no retry, and no queue beyond 16
  hints waiting behind a slow `sen`. A missing `sen`, a Sentinel that is not
  running, a non-zero exit or a timeout drops the hint. Sentinel catches up
  from the overview at its start and on its own polling tick.
- An argv array, never a shell string; environment reduced to `HOME`,
  `PATH` and `USER`. Root never runs it.
- `sen_path` (default `~/.local/bin/sen`; empty disables) names the binary.
  A development run sends nothing unless its config names one.
  `hints.distinct_reopen` (default false) names a reopen `incident.reopened`
  instead of `incident.opened`.
- `/v1/health` counts hints `sent` and `dropped` under `sentinel_hints`, and
  `suppressed` for hints `notify` withheld.

## 12. Actions

None. Loadmon never kills, suspends or deprioritises a process. Throttling
was planned here (phase 6) and is now Sentinel's, within the authority the
owner gives it.

## 13. API

Loopback only, as today. New routes return JSON with snake_case keys.
Unknown query values are a 400 with `{"error": "..."}`.

### 13.1 Request safety

- Reject any request whose `Host` header is not `127.0.0.1:<port>` or
  `localhost:<port>`.
- The request-target filter (`allowedTarget` in `API.swift`) gains `:` and
  `@`, so a workload key is a legal path segment as it stands. Split the
  path on `/` first; a key is exactly one segment and is validated against
  the key grammar of section 7.2. Query values (including `path=`) keep
  today's handling and are not subject to the key grammar.
- `POST` requires `Content-Type: application/json` and the header
  `X-Loadmon: 1`, has a body limit of 4 KiB (send `{}` when there are no
  fields), and is rejected when an `Origin` header is present. The server
  sends no CORS headers.

### 13.2 Kept routes

These keep their paths: `/health`, `/v1`, `/v1/latest`, `/v1/samples`,
`/v1/processes`, `/v1/processes/tree`, `/v1/processes/{id}`,
`/v1/processes/{id}/samples`, `/v1/lives`, `/v1/directories`,
`/v1/directories/growth`, `/v1/directories/problems`.

- From phase 1 the process routes are served from the ledger. Process ids
  stay in the `ProcessKey` text form. `/v1/processes/tree` keeps its
  `cutoff`, `depth` and `limit` behaviour until phase 7.
- `/v1/samples` returns the stored 5-second system rows. `disk_measured` is
  false where the volume probe failed: `disk_free_bytes` is then the last
  reading, carried forward.
  `/v1/processes/{id}/samples` returns `{"step": 5|60|3600, "samples": [...]}`
  at the finest resolution that covers the requested range.
- `/v1/directories/problems` keeps its in-memory census. From phase 2 until
  phase 8, `/v1/directories/growth` answers with `window_seconds: 0` and the
  same empty shape it gives today when nothing is recorded, `/v1/directories`
  is an empty list, and `/v1/latest` has an empty `directories`. (Today the
  growth route is empty whenever the popover is closed, so Sentinel already
  handles this.) Phase 8 restores them. From 🎯T2.12 `/v1/directories` is
  `{"window_seconds": s, "directories": [...]}` and `/v1/latest`'s
  `directories` is the same list: the directories that grew over the growth
  window (section 16.4), largest first, at most 20, each
  `{"path", "bytes", "bytes_per_sec", "share", "scattered": false,
  "hottest_file": null}`. Without a disk tree both stay empty.

`/health` stays one plain-text line under 512 bytes. The seven existing
fields keep their order and meaning (`writer` is always `user`); new fields
are appended as their phase lands:

```
ok cpu=51.3 gpu=0.0 net=0.0 disk=3.9 age=0s writer=user mem=64.2 schema=6 installed=2026-11-14T03:12:55Z rows=231 level=ok incidents=0
```

`mem`, `schema`, `installed`, `rows` arrive in phase 1; `level`,
`incidents` in phase 4 (`mode` went with the notifier in schema 6). `installed` is the modification time of the
running executable, read once at startup. `rows` is the row-operation count from the
most recent capture indexing pass that committed, including attempted inserts
that made no change, and it is 0 until that pass commits in this process.
System samples are indexed every fold, and workload folds are normally indexed
every five. `stale` means the latest sample is over fifteen
seconds old, the last capture index failed, or nothing has committed for two
write batches plus one tick (605 seconds at the defaults). `config=bad` is appended while true.

### 13.3 Graph and status (for the app)

`GET /v1/graph?columns=320[&workload=<key>|&process=<id>]`
Columns on the existing log time axis (`TimeScale`), newest last.

```json
{"columns": 320, "newest_age": 5, "oldest_age": 604800,
 "series": {"cpu": [], "gpu": [], "net": [], "disk_io": [], "external_disk_io": [], "mem": [], "disk_used": [],
            "internal_disk_used": [], "external_disk_used": []}}
```

A column with no data is `null`. `disk_io` reports the internal drive and
`external_disk_io` combines the service time of all measured physical external
drives, capped at 100 percent of the sample interval. With no external drive
measured it is `null`, not 0: an idle drive and no drive are different facts,
and the menu bar fades the external half of the I/O bar on `null`. Storage occupancy is
capacity-weighted within each drive group. For APFS, free space includes each
container's unallocated capacity and the additional space that macOS reports as
writable within each mounted volume's reservation. Other physical file systems
use their used block counts. The daemon refreshes these readings once a minute
outside the sampler. Rows measured before that definition leave the storage
series empty. `disk_used` retains the home-volume occupancy. With `workload` or `process` the series
are `cpu` (percent of all cores), `mem` (percent of RAM), `written` (MiB per
second) and `gpu`. The daemon keeps the system columns in memory and
updates them each tick.

`GET /v1/ui/status[?detail=1]`

```json
{"ts": 1794626000, "cpu": 51.3, "gpu": 0.0, "net": 0.0, "disk_io": 3.9, "mem": 64.2, "disk_used": 71.0,
 "level": "ok", "incidents_open": 0, "api": 2,
 "self": {"cpu_ns": 0, "written_bytes": 0, "resident_bytes": 0, "started": 1794620000},
 "disk": {"scanning": false, "walks": 1, "nodes": 0}}
```

`self` is the daemon's own cumulative usage; `loadmonctl selfcheck` uses it.
`external_volume_used` and `external_volume_name` (both `null` when there is
none) are the fullest mounted external volume other than a Time Machine one.
The menu bar's storage bar and the popover's live External Storage use them,
because `external_disk_used` averages the whole drive, backup volume included.
History stores only that blend, labelled External drive (all volumes).

### 13.4 Pressure

`GET /v1/pressure`

```json
{"level": "busy", "cpu": {"state": "busy", "percent": 91.0},
 "memory": {"state": "ok", "percent": 64.2, "pressure": 1, "swap_bytes": 35548000000},
 "disk": {"state": "ok", "basis": null, "probe": "fresh", "reading_age_seconds": 4.0,
          "floors": {"low_bytes": 60000000000, "critical_bytes": 25000000000},
          "free_bytes": 312000000000, "hours_to_full": null,
          "fill_bytes_per_hour": -2100000000, "projection_seconds": 3600,
          "burst": {"fill_bytes_per_hour": 0, "hours_to_full": null, "fell_bytes": 0,
                    "window_seconds": 0, "fall_bytes_per_hour": null, "confirmed": true,
                    "projection_seconds": 300},
          "projection": "hour"},
 "advice": "Defer heavy work if you can: CPU has been above 85% for 5 minutes."}
```

Agents may call this before starting heavy work. `fill_bytes_per_hour` is the
sustained fill rate of section 9.1: positive only on the evidence that section
names, zero or negative when free space is known not to be falling, and null
while there is too little evidence to say or no fresh reading.
`raw_fill_bytes_per_hour` is the least-squares line through the last hour of
watching, held to no evidence. `hours_to_full` is null whenever the sustained
rate is not positive. Both come from the samples loaded from `sys_5s` at start,
so a restart does not blank them. `burst` is the same
over the burst window, with `fell_bytes`, how far free space fell in it;
`projection` names the line the level used (`hour` or `burst`, section 9.1).
`basis` is `time_to_full` or `free_floor` when the level is `low` or `critical`,
and null when it is `ok`, so a reader can tell filling fast from nearly full.
A caller projecting for itself should take the sooner of the two.

`basis` says which signal set a level that is not `ok`: `time_to_full` (the
forecast; it wins a tie) or `free_floor` (only a floor did). `floors` are the
bytes in force, scaled to the volume unless the owner set them. `burst.window_seconds`
is the span `fell_bytes` was taken over, `fall_bytes_per_hour` the rate that implies
(the fitted `fill_bytes_per_hour` differs when readings are noisy), and `confirmed`
whether the burst has held for `rules.disk_burst.min_samples` samples, which it must
before it can set `critical`. See [disk-forecast.md](disk-forecast.md) for the level's
hysteresis, the alarm and the reserve.

`probe` says whether the volume probe is answering: `fresh`, `stale` once it
has not answered for 2 minutes of real time (`reading_age_seconds` says
how long), or `none` before the first reading. While it is stale the fill
rate and the level are still published, from the readings there are, as
0.14.0 published them (section 9.1): a failed probe does not withdraw a
level, and the level is never held past what the forecast says. After two
hours and two minutes without a reading there is none left to judge, and
`free_bytes` is 0. A disk `state` that would read `ok` reads `stale` instead,
so "ok on old readings" is not mistaken for "not filling"; the advice says so
too.
`stale` does not raise the overall `level`, sends no `disk.level` hint and
clears with the next reading. `GET /v1/overview` carries the same `state`,
`probe` and `reading_age_seconds` in its `disk` section.

Both `/v1/pressure` and `/v1/health` carry `process_list` (🎯T31):
`{"blocked": false, "blocked_since": null, "blocked_seconds": null,
"last_block_at": null, "last_block_seconds": null,
"longest_block_seconds": 0, "blocks": 0}`. While `blocked` is true the
system figures are current and the per-process figures are the last ones
read; `blocked_since` is when the outstanding read began. `blocks` counts
blocks that ended since the daemon started; `last_block_at` and
`last_block_seconds` give the latest of them.

`GET /v1/health` gives the `/health` line's facts as JSON: `state` (`ok`,
`stale`, `empty`), `stale_reason`, `sample_age_seconds`, `last_write_at`,
`writer`, `pid`, `started`, `installed`, `schema`, `level`,
`incidents_open`, `config_ok`, `config_error`, `sentinel_hints` (`sent`,
`dropped`, `suppressed`), `census` (`scanning`, `measured_at`), and `process_list`.
`/health` stays as it is.

### 13.5 Workloads

`GET /v1/workloads?window=900&sort=cpu|mem|written|net|gpu&limit=50`

```json
{"window": 900, "system": {"cpu_cores": 9.8, "mem_bytes": 88000000000, "written_bytes": 5200000000},
 "unobserved": {"cpu_cores": 0.9},
 "workloads": [
  {"key": "t3:7506a10e-3d28-4a8b-9d57-e6599b2561d7", "kind": "t3", "title": "Loadmon Status Report",
   "driver": {"state": "active", "link": "https://app.t3.codes/threads/..."},
   "cpu_cores": 4.1, "cpu_peak_cores": 9.0, "mem_bytes": 6200000000,
   "read_bytes": 120000000, "written_bytes": 900000000, "net_bytes": 0, "gpu_cores": 0.0,
   "procs": 31, "incidents_open": 0}
 ]}
```

`GET /v1/workloads/{key}?window=900` returns the same object for one
workload plus `"processes"`: its heaviest processes for the window (from
phase 7, its heavy subtrees, section 15), and from phase 8 `"dirs"`:
directories linked to it (section 16.5): each growing directory whose
best candidate is this workload, as `{"path", "bytes", "bytes_per_sec",
"confidence"}`. Every live workload is a candidate; open files are read
for this workload's processes only.

`GET /v1/workloads/{key}/series?from=<ts>&to=<ts>` returns
`{"step": 5|60|3600, "rows": [[ts, cpu_cores, mem_bytes, written_bytes, procs], ...]}`
at the finest stored resolution that covers the range.

`GET /v1/resolve?pid=<pid>` or `?thread=<t3 thread id>` returns
`{"workload": "<key>"}` or 404. For a pid the ledger has not seen yet, the
daemon reads that pid and its parent chain one pid at a time and attributes
them (the same code path as a tick), so a just-started caller resolves, also
while the full process list is blocked (🎯T2.11).

`GET /v1/coverage?window=86400` (section 7.6):

```json
{"window": 86400,
 "cpu": {"total_core_seconds": 412000, "by_rule": {"1": 0.0, "2": 0.58, "3": 0.0, "4": 0.07, "7": 0.14, "8": 0.09}, "unobserved": 0.12,
         "agent_share_of_measured": 0.74},
 "written": {"total_bytes": 0, "by_rule": {}, "unobserved": 0.0},
 "memory": {"by_rule": {}, "unobserved": 0.0}}
```

Windows of an hour or less come from the in-memory rings. The part of the
window before this daemon started is filled from stored `wl_1m` rows, up
to the fold it started in, so a restart does not empty the hour (🎯T7.1).
`seconds` is what the rates divide by, and `stored_seconds` is how much of
it came from stored rows. `disk` accounts for free space over the window
(🎯T7.2, 🎯T10): `free_fell_bytes` (negative when free space rose) from the
first stored sample of the window to now, `written_bytes` summed over every
workload, `swap_allocated_delta_bytes`, and `unexplained_bytes`, the fall
minus the writes minus the swap change. Writes are logical bytes and are not
space, so the remainder is labelled rather than assigned, and it is negative
when writes and swap together exceed the fall.

Swap counts by its **allocation**: the swap files in `/System/Volumes/VM`,
whose size `vm.swapusage` reports as `total`. That volume shares the APFS
container's free space with the Data volume, so a grown swap file is space
taken. The delta is between the window's first stored sample and now, and
signed: freed swap files explain a rise. It is null, with
`swap_unavailable` saying why, when the first sample has no allocation
(rows from before schema 7); it is never assumed zero, and swap then stays
among the possible causes in `text`. **Swap in use** (`vm.swapusage` used,
`swap_bytes`) is memory, not space: `swap_used_bytes` and
`swap_used_delta_bytes` are reported for context and explain nothing. A
large amount of swap in use now says nothing about an earlier fall.

No double counting: swap I/O is the kernel's (pid 0), and Loadmon never
counts pid 0 as a process or a workload, so `written_bytes` holds no pageout.
Residue: that pageouts are not charged to the faulting process's own disk
writes is the kernel's accounting, observed but not proved here.

### 13.6 Incidents

`GET /v1/incidents?state=open|all&workload=<key>&limit=100`
`GET /v1/incidents/{id}`

```json
{"id": 42, "workload": "t3:7506a10e-3d28-4a8b-9d57-e6599b2561d7", "rule": "orphan",
 "severity": "warn", "state": "open",
 "opened": 1794626000, "resolved": null,
 "last_hinted": {"severity": "warn", "numbers": {"cpu_cores": 1.4, "mem_bytes": 6657199308}, "ts": 1794626000},
 "evidence": {"window": 600, "finding": "The thread has been idle for 25 min ...",
              "numbers": {"cpu_cores": 1.4, "mem_bytes": 6657199308, "driver_idle_seconds": 1500},
              "processes": [{"id": "<ProcessKey>", "pid": 5123, "name": "node", "cpu_cores": 1.1,
                             "mem_bytes": 2100000000, "written_bytes": 0, "cwd": "/Users/x/work/app"}]},
 "events": [{"ts": 1794626000, "kind": "opened", "detail": {"severity": "warn"}}]}
```

`last_hinted` is the severity and evidence numbers at the last hint that was
sent for this id, and `ts` when that hint was sent. It is null until then.
A `memory` incident's named process also has `argv` (its argument vector,
each string bounded) and `argv_truncated`. Other rules' processes carry an
empty `argv`. `state` is `open` or `resolved`. Event kinds: `opened`, `reopened`,
`severity`, `resolve`. There are no POST routes: Loadmon takes no
instructions about incidents.

### 13.7 Subtrees and disk

`GET /v1/subtrees?window=900&metric=cpu|mem|written&workload=<key>&threshold=0.02&limit=50`
(section 15). The window is at most 3600 s, because process totals live in
the rings. `metric` defaults to `cpu`. `threshold` defaults to 0.02 and is
greater than 0 and at most 1. `limit` defaults to 50 and stops at 200; named
rows past it fold into `other`, and `truncated` says so. The same window
totals come back in the same order.

```json
{"window": 900, "metric": "cpu", "unit": "cpu_seconds", "threshold": 0.02,
 "total": 120.0, "total_is": "exact", "limit": 50, "truncated": false, "workload": null,
 "rows": [
  {"id": "<ProcessKey>", "pid": 100, "name": "make", "value": 14.4, "own": 0.2,
   "subtree": 14.4, "folded": 41, "workload": "t3:…", "path": ["zsh", "make"]}
 ]}
```

`value` is the residual above, `subtree` is the process plus every
descendant, and `folded` counts the processes inside `value`. For `mem`,
`unit` is `bytes` and `total_is` is `upper_bound`. `written` is `bytes` and
exact. The `other` row has a null id and pid.

`GET /v1/directories/trend?path=<abs path>&days=90` (section 16.4, phase 8).
`GET /v1/directories/tree` reports the disk tree's size and upkeep cost,
and its drop repair: `root_drops`, `kernel_drops`, `replays`, `repairs`,
`repair_seconds` (the last finished replay, from the first drop it covered
to the end of its history) and `unrepaired_since` (null when every drop is
covered).

### 13.9 Overview (🎯T7.4)

`GET /v1/overview?window=3600&census_base=volume|home` (60 to 3600 s) answers what a host watcher asks
each tick, in one reply bounded well under 64 KiB: fixed top-N lists and
strings cut at 400 characters (titles at 80). Sections:

- `health`: as `GET /v1/health`.
- `pressure`: as `GET /v1/pressure`.
- `workloads`: `seconds`, `stored_seconds`, `count`, the top 5 `by_cpu`,
  `by_mem` and `by_written` over the window (restart-proof, section 13.5),
  `system` and `unobserved` totals, and the free-space accounting `disk`.
- `incidents`: every open incident (at most 40, with `truncated`): id, rule,
  severity, state, workload, opened and the finding.
- `disk`: state, free bytes, fill rate, hours to full, projection window,
  `burst` and `projection` as in `/v1/pressure`,
  the accounting and its sentence as `text`; `locations` (largest 16, each
  with its stable `id`, paths, size, low point, `last_changed_at`, clean hint
  and alert); `spyder` (reachable, idle unowned devices, unused runtimes,
  alerts); `projects` with a standing retained-space alert; and `census`
  (scanning, measured_at, partial, blocked_count, `base`, and the `largest`
  20 directories within 6 levels below `base` by size alone (so
  `~/work/github.com/<org>/<repo>` is in reach from the volume root), ancestors
  included, none hidden). `base` is the Data volume's root
  (`/System/Volumes/Data`), because what fills is the volume: on 26 Oct it
  was 530 GiB of `/private/tmp/savecompat-*` copies, outside the home
  folder. `census_base=home` starts at the owner's home folder instead.
  The rows come from the whole census, ranked once per walk: the census
  tree the popover uses keeps only the children covering 60% of each
  level, which would drop `/private` beside `/Users`.
  When the tree has neither, the base is where the spine from the volume
  root ends: the walk descends while one child holds 90% of its parent.
- `coverage`: the headline shares of section 13.5's coverage.

A section with nothing to say carries `unavailable` and a reason; the others
still answer.

Location ids are the spec's names. Sentinel's cleanup actions map as:
homebrew → `homebrew-cache`, npm → `npm-cache`, xcode-derived-data →
`xcode-derived-data`, ios-device-support → `xcode-device-support`,
unavailable-simulators → `spyder-devices` (spyder's shut-down, unowned,
idle devices; simctl's "unavailable" state is not reported separately).
`last_changed_at` is when FSEvents last reported a directory under the
location; `/v1/profiles` gives each project's `last_run_ended`.

### 13.10 Paths in use (🎯T7.7)

`GET /v1/paths/in-use?path=DIR` lists the live processes whose working
directory or executable lies under DIR, before a cleanup deletes it. The
path is resolved with `realpath` (the kernel reports `/private/var`), each
live process's cwd is read from the kernel at the request, and its
executable comes from the ledger. The reply gives `in_use`, the processes
(pid, name, workload, cwd, exe, `matched`: `cwd` and/or `exe`),
`checked_processes` and `unreadable_processes` (cwds the kernel would not
give: another user's, or gone). It does not cover open files or mapped
libraries; `lsof` stays the authority for those.

### 13.11 Container owners (🎯T46)

A container is not a process of the ledger: Docker's Engine measures it (the
10-second snapshot of `Docker.swift`), the runtime's VM is the only process the
host sees, and the `docker` command that started it exits within a second. So
the workload that started a container is found once, from evidence that is
there at that moment, and **stored by container id** in `docker-owners.json`
in the data directory (`{"version":1,"owners":{id:{workload,source,established,seen}}}`,
written atomically). It survives a daemon restart and the launcher's exit. An
entry is dropped when its container has not been listed for a week; a file
that does not parse is ignored and logged. The first owner found stands.

**Evidence, in this order.** The owner is "none" when no step decides, and a
step that finds conflicting workloads decides nothing and does not fall
through to a weaker one. Nothing is guessed.

1. `label`: the directories in `com.docker.compose.project.working_dir`, then
   `devcontainer.local_folder` (`/containers/{id}/json`, `Config.Labels`).
2. `mount`: the `Source` of each `bind` mount, which must lie inside a git
   checkout ("inside a known project"). Volumes and relative sources are
   ignored.
3. `launch`: at each container `create` and `start` event (`GET /events` with
   `filters={"type":["container"],"event":["create","start"]}`, one `curl`
   restarted ten seconds after it ends), the daemon reads which `docker`,
   `docker-compose` or `com.docker.cli` processes have a socket connected to the
   Engine's socket (`proc_pidfdinfo` with `PROC_PIDFDSOCKETINFO`; a connected
   client's `unsi_caddr` is the path it connected to; probe on 2026-12-08:
   the client's `caddr` is `~/.orbstack/run/docker.sock`, the server's
   accepted sockets have none). The clients are read before the Engine is
   asked anything, because a `docker run -d` exits milliseconds after the
   start. Each client is placed in a workload with the ledger's attribution
   (`Daemon.resolve(pid:)`, which follows its parents). Exactly one distinct
   workload owns the container. Two or more workloads, a client that could not
   be placed, or no client at all, mean no owner from this event; the `start`
   event gets a second look. This daemon and its children are never clients,
   and neither is the container runtime's own workload. The scan is bounded
   (1 second, 4096 processes, 1024 descriptors per process), runs on the event
   thread, never on the sampler, and reads nothing while the process list is
   blocked (🎯T31). Only the docker CLI family is looked at: a `curl` that polls
   the Engine, an IDE plugin or another monitor says nothing about who created
   a container, and a lone one of them would be mistaken for the launcher that
   was missed. A program that uses the Engine API directly is covered only by
   steps 1 and 2.

The deviation from "exactly one client process": two processes of one workload
(`docker` and its `docker-compose` plugin) count as one candidate, since
crediting that workload is not a choice between owners.

**Directory to workload** (`DirectoryWorkloadLocator`). The checkout root of
the directory is the nearest ancestor with a `.git` entry (a linked worktree's
own root). The workloads with a live process whose cwd, as the ledger last
read it, is at or below that root are the candidates; the cwd is the fact the
ledger already keeps for every process and that `ProjectResolver` maps to a
project. Candidates of an agent kind (`t3`, `claude`, `owner`, `agent`, `job`)
win; one is the owner, several are ambiguous. With none, a T3 thread whose
worktree (`payload_json.worktreePath` in T3's state, `T3Store.threads(forWorktree:)`)
is or contains the root and is not archived or deleted is the owner, which
lets an idle thread keep its worktree's containers. With none of those, a lone
other workload (a terminal) is the owner. A label's directory without a
checkout is its own root; the home directory, `/` and the system prefixes
never match.

**Rolling up.** `GET /v1/culprits` is the only view that splits the
runtime's CPU (`DockerCPUHistory.attribute`). An owned container is no longer a
`container:<id>` row. Its CPU for the window, and the most memory it held in the
window (Engine stats, `memory_bytes`), up to what the runtime row holds, are
moved from the runtime's row (`app:OrbStack` or `app:Docker`) to the owner's row.
An owner with no measured process in the window gets a row of its own, named
from the ledger or T3 (`WorkloadAPI.containerOwnerRow`). The owner's row lists
the containers in `containers` (`id`, `name`, `cores`, `mem_bytes`, `source`),
which the popover shows when the row is expanded and the clipboard report
includes. A container with no owner keeps its `container:<id>` row and moves
only CPU, as before. `/v1/workloads` measures host processes and is unchanged.
Owners are looked up at the request, so an owner found late credits the
window's earlier CPU too.

`GET /v1/containers` adds `owner` and `owner_source` (`label`, `mount`,
`launch`; both `null` when unowned). A launch that finds no owner logs one
line: `docker create <id>: no owner (clients: …)`.

### 13.12 Device owners (🎯T64)

A simulator is `sim:<udid>` (kind `simulator`, rule 8, from its `launchd_sim`
bootstrap). An Android emulator is `emu:<avd>` (kind `emulator`, rule 8, title
the AVD name): the `qemu-system-*` process whose argument vector has `-avd
<name>` is its anchor, the key id is the name made key-safe (section 7.2), and
the processes under it (`netsimd`, `crashpad_handler`) inherit. It is not part
of `svc:spyder` or whatever spawned it. The emulator wrapper that only execs
qemu carries no `-avd` and stays where it was.

The device is credited to the workload that asked spyder for it. Loadmon polls
spyder's `sim_leases` tool each 60 seconds while a `simulator` or `emulator`
workload is live. A row may carry `requester` (`pid`, `t3_thread_id`, `name`,
each optional), and an Android row `avd` and `pid` (the emulator's qemu pid),
each optional. A lease is matched to a device by `udid` (iOS), by `avd`, or by
the emulator `pid` placed in a workload with `Daemon.resolve(pid:)` (Android).
The owner, in order:

1. `lease_thread`: `requester.t3_thread_id`, if T3 would recognise it
   (`Attributor.validStamp`), is workload `t3:<id>`.
2. `lease_pid`: `requester.pid`, placed in a workload with `Daemon.resolve(pid:)`
   (the ledger's own attribution, following parents). A pid nobody can place, or
   one placed in a device workload, decides nothing.
3. None. Nothing is guessed: a lease with only `owner` (what an older spyder
   sends), a lease with only a requester `name`, no lease, or an expired or
   unfetched one leaves the device as its own row, with the free-form `owner`
   still shown as "leased to …".

`GET /v1/culprits` is the only view that rolls up (`DeviceOwnership.apply`),
after the container roll-up (section 13.11) and the same way. The owner's row
lists the device in `devices` (`key`, `name`, `cores`, `mem_bytes`, `source`),
and the device's cores and memory (and its disk read and written bytes, which
containers have no figure for, so nothing leaves the report) are added to the
owner's figures. The device's own row gives up exactly what it held and is
dropped; a device that held nothing in the window is left alone, and a
device not measured in the window is not invented. An owner with no measured
process in the window gets a row named by the ledger or T3
(`WorkloadAPI.containerOwnerRow`). The popover shows each device under the
owner's expanded row and the clipboard report lists it. `/v1/workloads` is
unchanged. Leases are read at the request, so a request with `at` (a past
sample) does not roll up: today's lease says nothing about who held the device
then.

### 13.13 Peers (🎯T49)

The app can show another Mac's own load. Each entry of `peers` in
`config.json` (section 18) is a Mac running its own loadmon. The daemon keeps
one `ssh -N -L 127.0.0.1:<local>:127.0.0.1:<port> -- <ssh>` child per peer
(`PeerTunnels`), with `BatchMode=yes`, `ExitOnForwardFailure=yes` and
keepalives, so a missing key or unknown host key ends ssh instead of
prompting. The local port is chosen by the kernel. A child that ends is
started again after 5 s, doubling to 5 minutes, and back to 5 s once a
forward has lasted a minute. The peer list is reread every 5 s, so adding or
removing a peer needs no restart. The peer's API stays on its own loopback;
nothing is opened to the network.

`GET /v1/peers` lists `id` (the name lower-cased, runs of anything else as
`-`), `name`, `ssh`, `remote_port`, `local_port`, `state` (`up`: the forward
accepts connections; `connecting`; `down`) and, when down, `error` (ssh's
last stderr line) and `retry_at`.

The local port is the peer's whole API. A client sends
`Host: 127.0.0.1:<remote_port>`, because the peer refuses any other Host
(section 13.1). Nothing the peer reports enters this daemon: no samples, no
history, no workloads, no capacity. The app's host picker switches every
popover fetch (status, graph, culprits, processes, disk, incidents) to the
peer's forward and clears what it showed before; the menu-bar meters stay
this Mac's. `loadmonctl --host <peer>` does the same for the CLI. A guest
whose load should debit a host workload is a different thing: section 7 and
🎯T48.

### 13.14 Executable evidence (🎯T50)

`GET /v1/executables/evidence` answers one question for a tool that plans quiet
upgrades (Den): is this executable in use, was it replaced, and when is it quiet. The
caller sends up to eight scopes in one request (the 512-character target limit
applies): `exe.N=PATH` (an exact executable; a symlink resolves to its target),
`root.N=DIR` (every executable under DIR, for example a keg root
`/opt/homebrew/Cellar/ruff/0.17.6`) and `keg.N=FORMULA` (every installed version
of a Homebrew formula: `<prefix>/Cellar/FORMULA` for `/opt/homebrew`, `/usr/local` and
`/home/linuxbrew/.linuxbrew`, whichever exist; none gives `state:
formula_not_installed`). Options: `history_seconds` (1–604800), `schedule_minutes`
(1–1440), `forecast_minutes` (1–1440) with `forecast_slot_minutes` (5–120, default 15,
at most 288 slots), `services=1`. Version 2 of the reply adds everything below to
version 1; no earlier field changed.

**Live evidence.** `fresh`/`stale_reason` say whether the sample is current; a stale
reply says nothing about now. Each scope has `instances`, up to 100 live processes
(`id`, `pid`, `workload`, `cpu_ns`…), `match_count`, and per instance:

- `keg`: `{kind: homebrew_cellar, prefix, prefix_known, formula, version, keg_root,
  opt_path}` when the executable lies under `<prefix>/Cellar/<formula>/<version>`,
  else null. For an exe or root scope the scope's own `keg` also carries
  `installed_versions`, `active_version` (where `<prefix>/opt/<formula>` points) and
  `is_active_version`. A keg scope's `keg.installations` lists each prefix's versions.
- `file_now`: the executable's file now (`device`, `inode`, `size_bytes`, `mtime`,
  `cdhash` null here) and `modified_after_start`: true when the file changed after the
  process started, so the running image is not the file on disk. Null when the path
  cannot be read.

An exe scope also has `file`: `current` (with `cdhash`), `last_observed_running` (the
latest sampled generation within seven days), `differs_from_last_observed` and
`differences` (`inode`, `size`, `mtime`, `cdhash`).

`coverage` states what the answer cannot see: `checked_processes`,
`unresolved_executable_paths` (processes whose path the kernel did not give, of which
`unresolved_other_user_processes` belong to other users), `sample_age_seconds`, the
configured `history_roots` with when collection of each began, and `unknown`: processes
between samples, interpreter scripts, open files, mapped libraries, future starts.
A scope with no instances is not proof of no use.

**Durable history and file generations.** With `executable_history_roots` set, a
process under a root is recorded on first observation even when idle, with the
executable's file identity at that moment (`exe_gen`: device, inode, size, mtime in
nanoseconds, and the code directory hash when the file is signed and the per-fold
budget of eight hashes allowed it; a hash left out is filled by a later observation of
the same file version). A generation is a file identity, not a path. A binary
replaced in place is two generations under one path. Rows are kept seven days and
a generation goes when no process row refers to it. `history_seconds=N` returns:

- `observations` (newest 100 first observations, each with `generation_id`),
  `observed_count_lower_bound`, `exact_invocation_count` null (invocations are not
  counted);
- `collection` (`full` when the scope lies inside a configured root, `partial` when
  only part does, `none`) and `coverage_start`, the Unix time collection of the
  covering root began (a root removed from the configuration forgets it);
  history is meaningful only when `collection` is `full`, and only from `coverage_start`;
- `generations`: exact `observations`, `observations_with_generation`,
  `observations_without_generation` (rows from before generations existed, or whose file
  could not be read), `distinct_generations`, `distinct_paths`, and `paths`: for each
  path its `generations` (identity fields plus `observations`, `first_observed_at`,
  `last_observed_at`), `changed`, and `changes`, whose `kind` is `replaced_by_new_file`
  (the inode changed, as a package manager's rename does) or `rewritten_in_place`.
  A generation is the file when the process was first observed. A process that
  started earlier may run an older image; `file_now.modified_after_start` checks that
  for live processes.

**Schedule evidence.** `schedule_minutes=N` lists user LaunchAgent and user crontab
entries that run the scope directly, with nominal times; see `docs/design.md` §13.2 and
the README. It is evidence, never proof a job will run.

**Forecast and replay.** `forecast_minutes=N` adds `forecast` to each scope. It is
`state: unavailable` with `reason` `history_not_collected` unless `collection` is
`full`. Otherwise (method `same_slot_prior_days_occupancy_v1`):

- `slots`: local-clock-aligned slots over the horizon. For each, the previous seven
  days' comparable slots that lie inside collected history are `covered_days`;
  `busy_days` is how many held an observed process of the scope. `class` is `unknown`
  (fewer than 3 covered days), `quiet` (no busy day), `busy` (busy on at least half) or
  `mixed`. A process running at the origin makes the first slot `busy`
  (`running_at_origin`). `nominal_schedule` marks a slot containing a projected
  LaunchAgent or crontab time; such a slot is never part of a window.
  `quiet_estimate` is (quiet days + 1) / (covered days + 2).
- `candidate_windows`: merged runs of quiet, unscheduled slots with `start`, `end`,
  `minutes`, `min_covered_days` and the weakest `quiet_estimate`.
- `replay`: the same rule run at origins one to six days back, using only lifetimes
  seen before each origin, scored on what was observed afterwards. `predicted_quiet`
  gives `slots`, `actually_quiet`, `hit_rate` and `hit_rate_lower_95` (Wilson);
  `predicted_busy` the same for busy and mixed slots; `base_rate_quiet` is the share of
  all evaluated slots that were quiet. `assessment` is `insufficient_evidence` below 10
  quiet predictions, `supported` when the lower bound is at least 0.8 and the hit rate
  beats the base rate, else `weak`. The schedule is not replayed
  (`schedule_replayed: false`) because past schedules are not stored.
- `uncertainty`: codes with detail: `short_lived_processes_may_be_missed` (always),
  `schedule_coverage_partial` (always), `short_history`, `end_times_unknown`,
  `history_truncated`, `dst_transition_in_horizon`,
  `scheduled_entries_with_unknown_timing`, `replay_insufficient`.

Reading it: a window is a candidate. Use one when `replay.assessment` is `supported`,
`uncertainty` holds nothing you cannot accept, and a fresh query immediately before
the change shows no `instances`. Loadmon reports; it does not decide or start anything.

## 14. `loadmonctl`

A thin client of the API on `127.0.0.1:18746` (`--addr` overrides).
`--host <peer>` asks a peer (section 13.13) through its forward instead;
`selfcheck` and `me` measure this Mac and refuse it.
Installed to `~/.local/bin` by `make supervise` from phase 4. Supports
`--version`, `--help`, `--help-agent`, and `--json` on every command.
Durations accept `s`, `m`, `h`.

| Command | Does | Exit status | Phase |
|---|---|---|---|
| `loadmonctl status` | health line, pressure, open incidents | 0 | 4 |
| `loadmonctl peers` | the peers the daemon forwards to, with state and local port | 0 | 🎯T49 |
| `loadmonctl culprits [--window 15m] [--limit 8]` | `GET /v1/culprits` as a table | 0 | 🎯T49 |
| `loadmonctl pressure` | `GET /v1/pressure` | 0 ok, 1 busy, 2 critical | 4 |
| `loadmonctl me` | resolves the caller's workload from its own pid, prints it | 0, or 3 when unresolved | 4 |
| `loadmonctl workloads [--window 15m] [--sort cpu]` | table of workloads | 0 | 4 |
| `loadmonctl workload <key> [--window 15m]` | one workload with its heaviest processes | 0, 3 unknown | 4 |
| `loadmonctl incidents [--all]` | table | 0 | 4 |
| `loadmonctl incident <id>` | one incident with evidence and events | 0, 3 unknown | 4 |
| `loadmonctl selfcheck [--minutes 10]` | measures the gates of section 19.4 from the API and prints pass or fail per gate | 0 pass, 1 fail | 4 (a first version in phase 1 lives in the test target) |

Exit 4 when the daemon is unreachable. `--help-agent` explains, in under 40
lines, what an incident is, that Loadmon only records it, and that it never
kills or deletes. (`ack`, `escalate`, `resume` and `recover` went with the
notifier and actions in schema 6.)

## 15. Heavy subtrees

The owner's question is "which subtree is responsible", including a swarm
where no single process is heavy. The list answers that over a **time
window**, so rows do not churn with instantaneous load.

Input: the processes that were alive in the window, each with its recorded
parent and its own total for the chosen metric over the window (`cpu`: own
plus reaped CPU-seconds; `written`: bytes; `mem`: highest footprint).
`total` is the sum over all input processes. `theta = threshold × total`
(default threshold 0.02).

```
residual(n) = own(n) + sum of residual(c) for children c that were not reported
visit nodes in post-order (children before parents):
    if residual(n) >= theta:
        report n with value residual(n); n passes 0 to its parent
    else:
        n passes residual(n) to its parent
whatever reaches the virtual root unreported is one row named "other"
```

A process whose recorded parent is absent from the input is a child of the
virtual root. Each reported row carries: process id, pid, name, `value`,
`own`, the full subtree total, the number of processes folded into it, its
workload key, and `path`: the names from the root down to it. Rows are
sorted by `value`, descending, ties by process id, so a row's place changes
only when that ranking changes. The route keeps at most `limit` named rows
and folds the rest into `other` (section 13.7); the values still sum to `total`.

Properties to test: a parent with 40 children each at 0.3% of total is
reported once at about 12%; a heavy leaf under a light chain is reported as
the leaf, with the chain in `path`; a parent that is itself heavy and has
one heavy child yields two rows; values sum to `total`; a parent cycle or a
missing parent terminates and loses nothing (depth limit 64, then treat as
a child of the virtual root).

For `mem` the same algorithm runs on highest footprints; the sum is then an
upper bound, labelled as such.

## 16. Disk

### 16.1 Occupancy as a series

`disk_free_bytes` is in `sys_5s` and rolled up; `disk_used` is a graph
series from phase 1.

### 16.2 The tree

One in-memory tree of the volume that holds the home directory, covering
what the user can read. Node paths are in the data-volume form the API
already reports (`/System/Volumes/Data/…`).

- Node: name, parent, `own_bytes` (allocated size of files directly in the
  directory), `subtree_bytes`, child list.
- **Folding.** A subtree with less than 16 MiB and at most 2,000 entries is
  stored as one opaque leaf. Anything bigger keeps its directories. A
  folded leaf is re-walked whole when touched, which the entry limit
  bounds.
- First build: the existing walk (`VolumeWalk`), switched to
  `getattrlistbulk`, at utility QoS with `IOPOL_THROTTLE`. The census walk
  folds as it goes (🎯T2.12): a finished subtree that the fold rule would
  make one leaf is collapsed into one observation of its directory, so the
  walk holds one row per tree node rather than one per directory. Rows
  already checkpointed are never rewritten, so a resumed walk reads back
  what its cursor refers to; a subtree that straddles a checkpoint is left
  for the build to fold. The tree built is the same either way.
- Budget: at most 150 MiB resident for the tree. Measure the directory
  count on the first walk and record it in section 21. If the budget is
  exceeded, raise the fold size until it fits and record the value.
- `--no-disk-walk` disables the tree; `--disk-walk-root <dir>` builds it for
  one directory instead of the volume, and `--census-request-gap <s>`
  shortens the 30 minutes (and the 6 hours for the forecast's requests,
  🎯T76) between requested walks. All three are for development runs and
  journeys. A census walk uses at most a quarter of a core (`OccupancyWalker.coreShare`):
  after each 50 ms of thread CPU it rests until that is a quarter of the wall time.
- The daemon restores the last completed census at start and resumes any
  checkpointed walk. Without either it starts a fresh walk. A completed walk
  refreshes after a day or when the disk level gets worse (section 9.1).
  Its root is the Data volume's, so `/private/tmp` and `/private/var/folders`
  are inside it.

### 16.3 Keeping it current

- An FSEvents stream on the volume root, directory-level events (not file
  events), latency 10 seconds, started from the stored event id. The
  daemon's own writes are not ignored: they change the disk too. After a
  walk the stream starts from the event id recorded when that walk started
  (kept in `census/walk-start.plist`, so a resumed walk keeps its first
  id), so changes made while it walked are replayed.
  `FSEventsGetLastEventIdForDeviceBeforeTime` would answer that from the
  start time, but it returns 0 on this host, and a stream from 0 replays
  the volume's whole history.
- Event paths arrive in the firmlinked form (`/Users/…`, fact R4). Map each
  to the tree's form before lookup: a path that does not start with the
  volume mount point gets it prefixed. Verify the mapping against a
  deliberate write before relying on it.
- Each mapped path joins a deduplicated queue. A worker re-lists that one
  directory (or re-walks its folded leaf), computes the new `own_bytes`,
  adds or removes child nodes, and propagates the delta to every ancestor.
  A child directory the tree does not hold is walked (a directory moved in
  brings no events from inside it), at most 64 per re-list; one found
  empty is remembered so the next re-list does not walk it again. A path
  below a directory the tree does not hold walks the first missing
  directory. A hard-linked file counts `1/nlink` of its bytes in a re-list,
  because a re-list cannot know which name the census charged.
- Limits: at most 200 directory re-lists per second; one directory at most
  once per 60 seconds; when more than 50,000 are pending, drop the queue
  and mark the smallest common ancestors dirty for a throttled subtree
  walk. An event flagged `MustScanSubDirs` does the same for its path.
  Added after measuring on this host (section 21, 2026-12-07): a directory
  whose re-list cost `c` seconds of CPU waits at least `100c` seconds; a
  pass stops after 0.25 s of CPU; each of the two worker threads (re-lists,
  and whole-subtree re-walks) sleeps so it stays under 5% of a core; 150
  of each pass's 200 are taken by latest event, the rest by first. The
  FSEvents callback only merges events into an inbox under its own lock,
  one entry per directory. Directories are read with `getattrlistbulk`.
- **Dropped events (🎯T2.12).** On this host fseventsd drops events for the
  whole volume repeatedly under heavy file churn (a root event flagged
  `MustScanSubDirs | UserDropped`; 199 in 45 minutes of a go build). A
  re-walk would be a census (371 s) each time. fseventsd still records the
  dropped events in its history (checked 2026-12-10), so the callback
  notes, in delivery order, the last event id delivered before the first
  drop, and the worker re-opens the stream from that id, at most once a
  minute. The replayed history queues the dropped directories like any
  other event; a later drop needs a replay of its own, from the last event
  the re-opened stream delivered before it. A drop re-delivered from
  history (an id already seen, before the history is done) is not replayed
  again. A save while a replay is owed resumes from before the drop.
  `KernelDropped` events never reached fseventsd and are not in its
  history; a replay recovers what it did record, and they are counted
  (`kernel_drops`) for the daily census to correct. A must-scan event for
  the volume root without a drop flag is counted, not re-walked.
- Persist on shutdown and once a day: the tree as one compressed blob, the
  last processed FSEvents id, and the volume's FSEvents UUID
  (`FSEventsCopyUUIDForDevice`). On start, load them and resume the stream
  from that id; no full walk. If the blob is missing or unreadable, the
  UUID changed, or the event id is no longer available, walk. Measure the
  blob size in phase 8 and record it; the budget is one save per day.
  The saved id is just before the oldest event still queued, so nothing
  queued at shutdown is lost. The blob and its metadata are two files in
  the census directory (`census/tree.bin`, zlib; `census/tree.plist`), not
  a table: a daily blob in the database would pass through the WAL.
- The census walk keeps running daily (section 16.2) and rebuilds the tree
  each time, which corrects drift; there is no separate weekly walk.

```sql
-- schema step 14
CREATE TABLE dir_path (
  id     INTEGER PRIMARY KEY,
  parent INTEGER NOT NULL CHECK (parent >= 0),   -- 0 is the top level
  name   TEXT NOT NULL,
  UNIQUE (parent, name)
);

CREATE TABLE dir_day (
  day     INTEGER NOT NULL,      -- days since the Unix epoch, UTC
  path_id INTEGER NOT NULL REFERENCES dir_path(id),
  bytes   INTEGER NOT NULL,
  PRIMARY KEY (path_id, day)
) WITHOUT ROWID;
```

A path is its parent's id and its name, so a new path costs one name, not
the whole path twice (the column and its unique index).

### 16.4 Growth and trend

- **Growth.** Each propagated delta is also added to a per-node, per-minute
  map kept for 60 minutes. `/v1/directories/growth` is answered from it in
  its existing shape: `window_seconds` is the span actually covered, up to
  3,600; a directory's own net change over the span is counted, a node's
  `bytes` is the sum over the directories under it that grew, and nodes
  with nothing that grew are omitted; `bytes_per_sec` is that divided by
  the span. (Net growth of the whole subtree, as first written, let a tree
  deleted beside a growing one hide it: a live 2 GiB write was not shown.
  Removals are charged to each directory that held the bytes, so a tree
  written and deleted within the hour still nets to nothing.) It no longer depends on
  `fs_usage` or an open popover (🎯T1.4.2). A directory walked for the
  first time charges each directory below it what it holds, and a folded
  leaf re-walked charges its old bytes to the leaf and its new bytes to
  each directory, so the row names the directory that holds the bytes.
  One minute keeps at most 4,096 directories; past that a change goes to
  the nearest ancestor the minute holds. The window starts when the tree
  is installed, so it restarts with the daemon.
- **Trend.** Once a day store `dir_day` rows for: every node of at least
  1 GiB, the 500 largest nodes, and the 100 nodes with the largest absolute
  change since the previous day. Budget: at most 100 KiB per day. The
  change is the net of the changes the tree applied that day, summed up
  the tree; a day stores at most 1,500 rows, changed nodes first.
  `GET /v1/directories/trend?path=&days=` returns
  `{"path": "<stored path>", "days": [[day, bytes], ...]}` for the nearest
  stored ancestor-or-self of the path.

### 16.5 Linking directories to workloads

For a directory D that grew in a window, the candidate workloads are those
with a live process whose `cwd` is inside D, or whose `cwd` anchor contains
D. The **cwd anchor** is the nearest ancestor of `cwd` that contains `.git`,
else `cwd` itself. Among candidates choose the one with the most
`written_bytes` in the window. Report `confidence`: `direct` when the phase
9 probe saw that workload's process write under D; `cwd` when chosen as
above; `none` when there is no candidate. Until the probe reports writes,
`direct` means one of the workload's processes holds a file open for
writing under D (`proc_pidinfo`, the user's own processes, read only for
the workloads a `disk_writer` finding names); such a workload is also a
candidate, and direct evidence wins over a working directory.

`disk_writer` findings list the top three growing directories linked to the
workload, each with its confidence.

### 16.6 Display

`/v1/directories/problems` keeps its shape. Chain collapse is done by the
server: while a node has a child holding at least 95% of its bytes, the row
shown is that child. A collapsed row carries the deepest real path and that
node's own `bytes`; nothing synthetic. A `path=` query ignores collapsing
and answers for any real directory, so Sentinel's follow-up queries keep
working. Fix `DirectoryRanker.prune`, which reports the pruned child count
instead of the real one.

## 17. Menu-bar app

Phase 2 (same features, new plumbing):

- Depend on `LoadmonKit` only. Remove every use of `Store` and of the
  sampler. The app polls `GET /v1/ui/status` every 5 seconds for the meters
  and, while the popover is open, `GET /v1/graph` every 5 seconds plus the
  list routes, with `detail=1`.
- If the daemon is unreachable or `api` differs from the app's expected
  value, the status item shows a distinct "no daemon" state and the popover
  says what to run (`make supervise`).
- The graph gains `mem` and `disk_used`, each with a legend toggle.
- Remove the helper-install path and the daemon-registration code; keep
  login-item registration of the app itself.
- State is keyed by process identity, not bare pid.

Phase 7 (new views). Set aside on 2026-11-15, except `GET /v1/subtrees`:
Sentinel reads the API, and the popover below is not built.

- Tabs: Workloads, Processes, Disk, Incidents.
- Dragging across the graph selects a time range; the lists show that
  window. With no selection the window is the last 15 minutes.
- Workloads: one row per workload with its window totals per dimension and
  a spark line; expanding shows its heavy subtrees. Clicking a row replaces
  the graph with that workload's series.
- Processes: the heavy-subtree list for the whole machine.
- Rows stay in place while the window is fixed; order changes only when
  rank changes, and never more often than every 5 seconds.
- Incidents: open incidents first, each with state, finding and the events.
  A status-item badge shows the open count.
- The Euclidean score, the 60% cutoff and the hide-above-heavier rule are
  removed. Sorting is by one chosen dimension; the default is CPU.

## 18. Configuration

`config.json` in the data directory. Missing file or key means the default.
Reloaded when its modification time changes. An invalid file keeps the last
good configuration and is reported on `/health` as `config=bad`.

```json
{
  "t3_state": "~/.t3/userdata",
  "sen_path": "~/.local/bin/sen",
  "hints": {"distinct_reopen": false, "detail": "off"},
  "notify": {
    "on_resolve": ["critical"],
    "reopen_same_situation_seconds": 86400,
    "materiality": 1.5,
    "ignore_lost_baseline": true,
    "rules": {
      "cpu_contention": {"min_severity": "critical"},
      "cpu_runaway": {"min_severity": "critical"},
      "orphan": {"min_cores": 2, "min_gib": 2, "or_open_seconds": 3600}
    }
  },
  "scope": {"only": [], "exempt": []},
  "attribution": {
    "agent_executables": ["claude", "codex", "grok"],
    "transparent_parents": ["supervisord"],
    "orchestrators": {}
  },
  "rules": {
    "clear_after_seconds": 300,
    "cooldown_seconds": 3600,
    "cpu_busy_percent": 85,
    "cpu_busy_seconds": 300,
    "disk_low_gib": 60,
    "disk_critical_gib": 25,
    "disk": {"low_hours_to_full": 24, "critical_hours_to_full": 3, "downgrade_after_seconds": 1800,
             "alarm_free_gib": 10, "floor_margin_gib": 2, "floor_clear_seconds": 300,
             "critical_downgrade_seconds": 600, "critical_fall_gib": 10, "critical_fall_share": 0.25,
             "critical_share": 0.03, "low_share": 0.10, "floor_min_gib": 10},
    "disk_burst": {"seconds": 300, "min_gib": 30, "min_samples": 12, "sustain_seconds": 0, "projected_min_gib": 0},
    "orphan": {"idle_seconds": 600, "min_cores": 0.25, "min_gib": 2, "floor_cores": 0.25, "floor_gib": 2, "persist_seconds": 0},
    "cpu_contention": {"share": 0.5},
    "cpu_runaway": {"cores": 2, "seconds": 7200},
    "mem_pressure": {"min_ram_share": 0.10, "clear_after_seconds": 1800},
    "mem_growth": {"rise_gib": 8, "seconds": 1800, "min_gib": 16},
    "memory": {"ram_share": 0.5, "swap_growth_gib": 4},
    "mem_runaway": {"hold_gib": 32, "hold_seconds": 600, "immediate_gib": 48,
                    "daemon_warn_gib": 4, "daemon_critical_gib": 8, "rise_seconds": 3600,
                    "baseline_seconds": 86400, "warn_horizon_k": 4, "critical_horizon_k": 1,
                    "vm_names": ["prl_vm_app", "qemu-system-aarch64",
                                 "qemu-system-aarch64-headless", "qemu-system-xtensa", "emulator",
                                 "OrbStack Helper", "com.apple.Virtualization.VirtualMachine"],
                    "model_names": ["ollama", "llama-server", "llama-cli", "LM Studio",
                                    "LM Studio Helper", "mlx", "mlx_lm.server", "mlx-lm"]},
    "disk_writer": {"share": 0.5, "min_gib": 1, "written_gib": 20, "free_drop_gib": 10, "free_share": 0.5, "seconds": 3600},
    "unattributed_seconds": 900
  },
  "profiles": {
    "enabled": true, "margin": 1.25, "min_runs": 3, "history_runs": 20,
    "run_min_cores": 1.0, "run_min_written_mib": 64, "run_quiet_seconds": 600,
    "retained_min_gib": 5, "creep_runs": 3, "creep_min_gib": 5, "floor_gib": 60,
    "measure_reuse_seconds": 900, "remeasure_seconds": 3600
  },
  "locations": {
    "enabled": true, "spec": "~/.config/loadmon/locations.json", "builtin": true, "watch": true,
    "measure_seconds": 21600, "growth_gib": 10, "candidate_min_runs": 2,
    "candidate_measure_seconds": 21600, "candidate_measure_limit": 20, "sample_processes": 400,
    "spyder": {"enabled": true, "url": "http://127.0.0.1:3030/api/v1/sim_inventory",
               "poll_seconds": 3600, "idle_days": 7, "min_gib": 5}
  },
  "peers": [{"name": "Monkey Man", "ssh": "monkey-man.local", "port": 18746}],
  "timing": {"tick_seconds": 5, "fold_seconds": 60},
  "dev": {"force_memory_state": null, "force_disk_state": null}
}
```

`dev` is honoured only in a development run. `force_memory_state` takes `ok`,
`warn` or `critical`; `ok` also stops the host's memory pressure and swap growth
from triggering the memory rule, so only a footprint names a process. The
journeys pin it, since the host's own pressure is not theirs to test.
`force_disk_state` takes `ok`, `low` or `critical`.

`peers` (default none, at most 8) names other Macs the app can show
(section 13.13). `ssh` is a destination as `ssh` takes it (a host, an alias
from `~/.ssh/config`, or `user@host`; letters, digits and `.-_@` only) and
`port` the peer's API port (default 18746). The key must work without a
prompt.

`rules.memory.ram_share` is the fraction of physical memory (above 0 and at
most 1; default 0.5). `swap_growth_gib` is the one-sample swap growth that
fires the rule (default 4; 0 disables that trigger). Both defaults are
`MemoryRule` constants. `timing` and `dev` are honoured only in a development run. `dev` forces a
system state (`"warn"`, `"critical"`, `"low"`) that tests cannot produce on
demand. When `scope.only` is set, a rule that compares workloads (largest
footprint, share of bytes written, share of CPU) compares only the
workloads in scope.

For `timing`: the deployed daemon always
uses 5 and 60. With `fold_seconds: 5` a "minute row" is a 5-second row and
every rule window is whatever the config says in seconds, which is how the
journeys run in under two minutes.

Every default above is a named constant in one `Defaults` enum. Tests that
need other values pass a config; they do not patch constants.

## 19. Verification

### 19.1 Unit tests (`swift test`, no host dependence)

- Attribution: one case per row of the precedence table using the names of
  facts F15, R1 and R2 as fixtures; the stickiness rule; stamp and key
  validation; the canary test of section 7.2.
- Ledger: deltas; the first-sample rule; the reaped-children algorithm on
  scripted sequences (child seen for part of its life; child never seen;
  parent and child vanish in the same tick; three-level chain vanishing
  together; orphan re-parented to pid 1; daemon start in the middle of a
  child's life; a credit that arrives one tick late); minute folding; the
  notable threshold; sparse rings.
- Rules: each rule firing and not firing at its boundary; each clear
  condition; system state boundaries; the disk projection; scope `only` and
  `exempt`.
- Incidents: every transition of section 10.2 with a fake clock; reopen
  within and after cooldown; ack; critical override; idempotent escalate;
  every cap; every mode; no resolution while suspended; suspend at most
  once.
- Actions: target selection with a protected anchor, a restarted provider,
  a terminal foreground job, and no unprotected candidate; journal replay.
- Subtrees: the properties listed in section 15.
- Messages: golden text for the notice, the reminder, the actions message
  and the owner message; cleaning of a process name with newlines and
  control bytes.
- API: every route against an in-memory snapshot; the request safety rules;
  a workload key with two colons as a path segment.
- Disk tree: delta propagation, folding, chain collapse at 94% and 95%,
  path mapping, queue overflow, positive-only growth.
- Schema: create, migrate, retention boundaries, deleting a parent `proc`
  row.

### 19.2 Calibration tests (live kernel, part of `make test`)

Each spawns `loadmon-burn` and reads it through the real `Probe` and
`Ledger`:

| Test | Passes when | Phase |
|---|---|---|
| CPU | after a 1-second single-thread burn, the probe's CPU reading is within 10% of the burn's own `getrusage` figure (a busy machine may not give the burn a whole core, so the target is not a fixed second) | 1 |
| Memory | touching 256 MiB raises footprint by 250 to 270 MiB | 1 |
| Disk | writing 64 MiB with `fsync` raises written bytes by 64 to 70 MiB | 1 |
| Reaped | a parent that runs 10 children of 0.2 s each, sampled every second, is credited within 10% of its own `getrusage` self-plus-children figure in total across own, reaped and the children's own rows, with nothing counted twice | 1 |
| Identity | start times from `KERN_PROC_ALL` equal `proc_bsdinfo`'s for the test's own children | 1 |
| Zombie | an exited, unreaped child stays in the table until reaped, and its final CPU is not lost (confirms fact R3) | 1 |
| Stamp | a child started with `LOADMON_OWNER=test:cal` is attributed to `owner:test:cal` | 3 |
| Re-parent | a grandchild whose parent exits keeps its workload and its recorded parent | 3 |

### 19.3 Journeys (whole daemon, `make journey`)

Start the built `loadmon-api` on a free port with a temporary data
directory, `--no-disk-walk` (except journey 5), `timing` of 1-second ticks
and 5-second folds, and `scope.only` as in section 9.4. `sen_path` points
at a stub that appends its argv and stdin to a file; `t3_state` points at
a fixture `statev2.sqlite` holding the journey's thread, idle (one
`completed` run), titled `journey`.
Each journey names its rule and thresholds in its config.

1. **Detect and resolve** (phase 4). `cpu_runaway` at 0.2 cores for 20
   seconds (a host at a load average of hundreds gives each burn thread a
   sliver of a core, so the burner has 32 threads). Start `loadmon-burn --cpu 32` stamped
   `T3CODE_THREAD_ID=00000000-0000-4000-8000-000000000001`. An incident for
   that workload appears on `GET /v1/incidents`. Stop the burner; the
   incident becomes `resolved`.
   Sentinel receives `incident.opened <id>` and, after the burner stops,
   `incident.closed <id>`. A POST to the incident is refused (405).
2. **Only Sentinel is told** (section 11). The stub sees nothing but
   read-only `thread show` polls and `sen event` hints.
3. **Disk level** (section 11). Two folds with `dev.force_disk_state` pinned
   at `ok` (the host's own level moves with other work's writes), then it is
   changed to `low` in the config: exactly one `disk.level` hint follows, and
   none while the level holds. `force_disk_state` takes `ok`, `low` or
   `critical`.
4. (Removed: suspend and resume went with phase 6.)
5. **Disk** (phase 8). `--disk-root` on a temporary directory. Write 2 GiB
   under it; within 2 minutes `/v1/directories/growth` includes that
   directory. Restart the daemon; `/v1/ui/status` shows `disk.walks`
   unchanged at 1 and the tree still answers.

Journeys must pass on a host at a load average of 50 or more (🎯T2.11): every
deadline is polled on observable state and stretched for load, burners have
many threads and thresholds a fraction of a core, and a journey never relies
on a fixed sleep or a short-lived process for something the daemon must see.
`make test` runs them (`LOADMON_JOURNEY=1`); a skipped journey is not a pass
(🎯T36).

Journeys use the real kernel, the real daemon binary and the real API. Only
the outbound commands are stubs. The real `sen event` is Sentinel's (🎯T17.5).

### 19.4 Performance gates

Measured on this host against the deployed daemon by `loadmonctl selfcheck`
(from `self` in `/v1/ui/status` and the ledger's row for the app). Measure
after the startup disk walk has finished (`disk.scanning` false).

| Gate | Limit |
|---|---|
| Daemon CPU, popover closed, 10 minutes | at most 1.0% of one core |
| App CPU, popover closed, 10 minutes | at most 0.3% of one core (from phase 2) |
| Daemon resident memory | at most 150 MiB before phase 8, 300 MiB after |
| Daemon bytes written | at most 5 MiB per hour plus 1.2 KiB per new process recorded, excluding the daily tree save (🎯T5) |
| Database growth | at most 15 MiB per day over the first week |
| `GET /v1/workloads?window=900` | 95th percentile of the daemon's CPU time per reply under 20 ms |
| `GET /v1/graph` | 95th percentile of the daemon's CPU time per reply under 10 ms |

Record each measured value in the target's attestation.

### 19.5 What tests cannot decide

Whether the thresholds are right for this owner, and whether Sentinel acts
sensibly on what Loadmon publishes. Both are judged from Sentinel's side.

## 20. Phases

Each phase ends with: `make test` green, the phase's journeys green,
deployed per `AGENTS.md`, performance gates re-measured, target achieved
with evidence, one or more commits on `master` including `bullseye.yaml`.
After every phase the menu-bar app must still show data and Sentinel's
three routes must still answer.

### 20.1 Phase 1: ledger and store (🎯T2.1)

1. Add the `LoadmonDaemonKit` target, `loadmon-burn`, and the flags
   `--data-dir`, `--no-disk-walk`.
2. Build `Probe` on `KERN_PROC_ALL`, rusage, the procargs allow-list read,
   cwd, system memory, swap, pressure level, `statfs`, 64-bit network
   counters.
3. Build `Ledger` (sections 6.1 to 6.5). Attribution is a stub that puts
   every process in `svc:<display_name>`.
4. Build `Schema` and `Database` (section 8) on `loadmon.sqlite`.
5. Serve the process routes, `/v1/latest`, `/v1/samples`, `/v1/graph` and
   `/v1/ui/status` from the ledger; `/health` as in section 13.2. The
   directory routes keep their current implementation in this phase.
6. Stop standing down for the root helper and stop writing `metrics.sqlite`.
   The app is unchanged in this phase: it keeps reading the legacy file
   (still written by the old root helper) and the HTTP process tree, whose
   ids keep their form. Keep honouring the `detail` flag file.
7. Run the calibration tests marked phase 1 and the performance gates.
8. Reconcile 🎯T1.2 and 🎯T1.3 with what now exists.

### 20.2 Phase 2: the app is a client (🎯T2.2)

Section 17, phase 2 list. Then delete the legacy code named at the end of
section 4, move the sqlite3 and IOKit linker settings to
`LoadmonDaemonKit`, and reduce the `loadmond` target to a stub that prints
its version (so `Package.swift`, `make app` and `scripts/release-package.sh`
keep working until phase 9). Apply the interim directory-route behaviour of
section 13.2. Update `README.md` and reconcile 🎯T1.4.

### 20.3 Phase 3: attribution (🎯T2.3)

Section 7 in full, the `workload` table, `/v1/workloads*`, `/v1/resolve`,
`/v1/coverage`, the calibration tests marked phase 3. No rules yet.
Re-check facts R1 and R2 first.

**Gate G1.** After 24 hours of deployed data, report `/v1/coverage` to the
owner. If `cpu.agent_share_of_measured` is below 0.60 on a day with agent
work, stop: the proposition needs a different
attribution source, and that is the owner's decision.

### 20.4 Phase 4: detection in observe mode (🎯T2.4)

Sections 9 and 10, the GET routes of 13.4 and 13.6, and the `loadmonctl`
commands marked phase 4. T3 driver-state polling is live (it is read-only).
Journeys 1 and 2.

### 20.5 Phase 5: hints to Sentinel (🎯T2.5)

Built first as a notifier (driver notices, a reminder, owner escalation
through blurter, caps, ack and escalate, modes) and run only in `observe`.
On 2026-11-15 the owner made Sentinel the first-line responder; the notifier
was removed (schema 6) and replaced by the hints of section 11. Journeys 1
to 3. Gates G2 and G3 (a week of observe log; one live `t3 thread send`)
lapsed with it.

### 20.6 Phase 6: actions (🎯T2.6)

Set aside on 2026-11-15: acting on processes is Sentinel's (section 12).

### 20.7 Phase 7: views (🎯T2.7)

Section 15 and `GET /v1/subtrees`. The popover half of section 17 stays set
aside (owner, 2026-11-15): Sentinel reads the API. Reconcile 🎯T1.1,
🎯T1.1.1 and 🎯T1.1.2: their tree ordering is this route, not a new popover.

### 20.8 Phase 8: disk (🎯T2.8)

Section 16. Journey 5. Achieves 🎯T1.4.2; reconcile 🎯T1.4.1. Check
Sentinel still parses the two directory routes by running its
`loadmon_test.go`.

### 20.9 Phase 9: root probe (🎯T2.9)

Section 5.4. The agent builds and tests the probe as an unprivileged
process against a temporary socket. **Gate G5:** the owner installs it.

## 21. Deviations and measurements log

Add a dated line here whenever the build departs from this document or a
"measure and record" item is measured.

- 2026-12-07, 🎯T31: the sampler no longer calls `sysctl kern.proc.all`, and
  the driver poll no longer runs `t3`.
  - Process list (section 6.1): `proc_listallpids` plus per-pid
    `PROC_PIDTBSDINFO`, falling back to `KERN_PROC_PID` for the 286 of
    1,317 processes another user owns and for zombies. Rows equal
    `KERN_PROC_PID`'s for every process compared, once `kname` is taken
    from `pbi_name` (`pbi_comm` keeps 15 bytes of the kernel's 16).
    Measured: 24 ms for 1,317 processes, both calls, at load average 230.
    The tick's reads run on their own thread with a 2-second wait; a block
    is logged (`process list blocked: no answer for 2.0 s, since <time>`,
    then `process list blocked for N s from <time>`) and reported as
    `process_list` on `/v1/health` and `/v1/pressure`. The ledger lock no
    longer spans any kernel call; `resolve` reads the kernel first.
  - Driver state (section 7.5): T3's `statev2.sqlite`. The run rule agreed
    with `t3 thread show` for 25 of 25 live threads (8 running, 17 not,
    and a thread whose runs were only `queued` is idle under both). Config
    `t3_path` is replaced by `t3_state`.
  - Cause of the 2026-12-02 block, from XNU source (xnu-12377.121.6) and
    the stored samples. Mechanism established: `KERN_PROC_ALL` is
    `sysctl_prochandle` over `proc_iterate`, which for each pid takes
    `proc_find` (it sleeps `THREAD_UNINT` while the target has
    `P_REF_WILL_EXEC`/`P_REF_IN_EXEC`) and then `proc_transwait` (it
    sleeps, uninterruptibly, while the target has `P_LINTRANSIT`, which
    `exec_activate_image` holds from `proc_transstart` through the image
    activator: permission checks, reading the header, loading the Mach-O
    and validating its code signature). One exec stalled inside that window
    therefore holds every `kern.proc.all` caller, and the sleep cannot be
    interrupted, which is why a caller could not be killed. `KERN_PROC_PID`
    filters to one pid before taking any reference, and `proc_listallpids`
    copies the pid table under the list lock without waiting on a process,
    which is why those kept working. Which process stalled is not
    established: no stackshot or spindump was taken, and none from that
    hour is in the diagnostic reports. The stored samples put the gap from
    01:07:16 to 01:12:27 local (311 s), right after a loadmon redeploy at
    about 01:06:58; only 11 processes that started during the gap were ever
    seen, against 12 to 55 a minute in the five minutes before it; the session's probe at the
    time found one stopped process (`gouml`, pid 89923) and nothing stuck
    in per-pid lookups after the block cleared. Under load 300 to 400 with
    memory at 84% and pressure level 2, a page-in or code-signature
    validation (an upcall to `amfid`) during an exec is the likely stall;
    this is an inference, not a measurement. To establish it next time,
    take `sudo spindump` or a stackshot while `process_list.blocked` is
    true and find the thread in `exec_activate_image`.
  - Residue: a per-pid lookup still waits while its own pid is mid-exec;
    the 2-second wait bounds the tick, not that thread. The coverage
    rule-0 system row skips ticks taken while the list was blocked.

- 2026-12-07, phase 8 (🎯T2.8): the disk tree of section 16, measured on a
  development daemon over the whole Data volume beside the deployed one.
  Census: 2,422,911 directories and 14.66 million files fold (16 MiB, 2,000
  entries, unchanged) to 700,674 nodes; 757,000 a day later. The tree's
  footprint is 110 MiB for 703,593 nodes, measured by loading the saved
  tree alone (138 MiB before each column was sized exactly). The blob is
  5.6 MB; encoding takes 0.7 s and loading 1.1 s in a debug build. A
  restart resumed from the saved event id without walking and replayed a
  write made while the daemon was down. Fact R4 holds: events on
  `/System/Volumes/Data` arrive as `/private/tmp/...` with a trailing
  slash. `FSEventsGetLastEventIdForDeviceBeforeTime` returned 0 for every
  time asked, on both volumes, so the walk's start id is recorded instead.
- 2026-12-07, phase 8, cost of keeping the tree current (🎯T1.4.2): this
  host produced 10,000 to 100,000 directory events a minute. The first
  version spent about 10 s of CPU a minute: a few large, always-changing
  directories (`/private/tmp`, the user temporary directory, Chrome's
  cache, `~/.claude`) cost 1 to 8 s per re-list, and the URL resource API
  with an `lstat` per file made the average re-list about 50 ms. With
  `getattrlistbulk` a re-list averages about 9 ms; with the bounds of
  section 16.3 (cost-proportional waits, 5% of a core per worker thread,
  0.25 s passes) the steady cost was 2.4 s of CPU a minute. On the final
  build (callback inbox, excerpts every ten minutes) it was 1.0 s of CPU a
  minute over ten minutes, 1.6% of one core, of which 0.15 s is
  re-ranking the published cut; the callback used 6 ms in all; the queue
  held 37 to 400 directories; FSEvents dropped events for the whole volume
  3 times in 11 minutes. The bound is 5% of a core per thread, 10% at
  most. Process footprint stayed 118 to 193 MB with the 757,000-node tree
  (the development daemon's own project and location walks included). Two faults were found and fixed on the way: the
  worker threads never drained an autorelease pool (157 to 897 MB in ten
  minutes), and a must-scan event for the volume root re-walked the whole
  volume on the worker (371 s, 175 s of CPU). Asking the walker for a
  census instead showed the drops repeating many times a minute: the
  callback waited on the tree's lock. The callback now only fills an inbox,
  and root drops are counted (`root_drops`) rather than walked.
- 2026-12-07, phase 8, growth with the popover closed: a 2 GiB write under
  the scratch volume's tree was named by `/v1/directories/growth` 1 to 11
  s after it started, beside a 2 GiB deletion. On the whole Data volume,
  five 256 MiB writes were named in 2 to 42 s with up to 7,567 directories
  queued, once passes took directories not re-listed in ten minutes first
  and most of the rest by latest event. Two display faults were found
  there: net growth of a subtree let a deleted tree beside a growing one
  hide it, and the 95% collapse dropped siblings a cutoff of 1 asked for
  (section 16.4 and 16.6 now say what is shown).
- 2026-12-07, phase 8, deviations: the blob is two files in the census
  directory, not a table; `dir_path` stores a parent id and a name, and
  `dir_day`'s key is `(path_id, day)`; the daily census walk stays and
  rebuilds the tree, so there is no weekly walk; the disk-level census
  request of 🎯T11 also stays, though the tree is current (a candidate to
  drop); `direct` link confidence comes from files held open for writing
  until the probe reports writes; journey 5 writes 256 MiB, not 2 GiB, as
  the Data volume is 94% full; `/v1/directories`, `/v1/latest`'s
  `directories` and `/v1/workloads/{key}`'s `dirs` are still empty. The
  trend stores at most 1,500 rows a day: on a synthetic tree at that cap
  the tables grew 84 KiB the first day and 28 KiB the next.

- 2026-12-04: the pre-FSEvents census caches the finished ranked tree and
  checkpoints the live traversal in atomic chunks about every 30 seconds.
  Checkpoints are scoped to the same mount and root. This preserves the daily
  refresh deadline across daemon restarts and keeps the last finished result
  visible during a refresh. It does not read an APFS snapshot.

- 2026-11-14: revised after an independent review by the executing model.
  Changed: the reaped-children algorithm (same-tick exits, mid-life first
  sight, reaper by kernel parent, read order); attribution by invoked and
  script names; the workload key grammar; the anchor is fixed; incidents
  reopen within cooldown instead of restarting; actions limited to agent
  kinds with a plain-file journal; development-run scope; process ids keep
  their form; legacy import dropped; module split; phase scope of routes
  and commands.
- 2026-11-14, phase 1: the CPU and reaped calibration tests compare the
  probe with the burn tool's own `getrusage`, because a loaded machine did
  not give the burn a whole core (it read 0.40 s for a 1-second burn).
- 2026-11-14, phase 1: workload series (`wl_1m`) are not written until
  phase 3. With the phase 1 stub every program name is its own workload,
  which would write hundreds of meaningless rows a minute. The `workload`
  table holds stub rows (`svc:<name>`, rule 8) only because `proc` rows need
  one; phase 3 replaces them.
- 2026-11-14, phase 1: the incident tables are not in schema version 1;
  phase 4 adds them as the next migration step.
- 2026-11-14, phase 1: `/v1/graph` answers for the system only; the
  `process` and `workload` parameters arrive with the app in phase 2.
- 2026-11-14, phase 2: the row sparklines read only the daemon's
  in-memory last hour (`/v1/graph?process=…&history=hour`); 24 of them a
  refresh would otherwise scan a week of minute rows each. The selected
  process's graph reads the full history.
- 2026-11-14, phase 2: `LoadmonServer` and the tree and directory renderers
  stay in `LoadmonKit`; they link nothing, so the app still cannot open the
  database. `SystemProbe`, the disk walk and the stream readers moved to
  `LoadmonDaemonKit`. `PathCanon`, `FsUsageLine` and `DirectoryRanker.rank`
  stay, unused, for the phase 9 `fs_usage` feed.
- 2026-11-14, phase 3: workload minute rows (`wl_1m`) are written only for
  minutes in which the workload was notable (the process thresholds of
  section 8, applied to the workload's sums), because about 600 workloads
  hold memory at any moment and a row for each every minute would be
  17 MB a day. Coverage needs exact totals, so schema step 2 adds
  `rule_1m (ts, rule, cpu_ms, written_kb, mem_mb_seconds)`: one row per rule
  per minute, plus rule 0, the whole machine over the same ticks (host CPU
  and memory in use). Coverage divides by rule 0 rather than by `sys_1m`,
  which over-counted partial minutes.
- 2026-11-14, phase 3: workload rates divide by the part of the window the
  daemon has been running, not by the whole window.
- 2026-11-14, phase 3: T3 and Claude session ids are lower-cased in keys.
- 2026-11-14, measured on the deployed daemon over 20 minutes after its
  disk walk: daemon 0.57% of one core, 2.44 MiB/h logical writes (the
  physical-write counter reads 0 because the kernel flushes the WAL on
  nobody's account, so the gate uses `ri_logical_writes`), 57 MiB resident
  (323 MiB just after the walk), table growth 11 MiB/day; app 0.17% of one
  core. Before the autorelease fix the walk left 11 GB resident, and before
  five-minute write batches the writes were 6.8 MiB/h.
- 2026-11-14: second review pass. Changed: matching in section 6.4 happens
  after all measurement, and a vanished process's unmatched credit travels
  with it; one transition table for both driver kinds, with actions decided
  by workload kind; a transition from `escalated` to critical; recovery
  sets `suspend_used`; distinct blurter keys; `recover` shares replay code
  and takes a lock; driver state for kinds without T3; journey 4 made
  runnable with a development-only state override.

- 2026-11-14: gate G1 waived by the owner after 131 minutes of data
  (`cpu.agent_share_of_measured` 0.40, `unobserved` 0.26); phase 4 started.
  The memory `by_rule` shares of `/v1/coverage` sum to about 1.07, because
  per-process footprints overlap (shared and compressed pages) while rule 0
  is memory in use.
- 2026-11-14, phase 4: `incident.workload` is the workload key, not a
  `workload` row id, because workload rows reach the file up to five minutes
  after the fold that names them (section 8 is updated). Three columns keep
  the state machine whole across a restart: `owner_problem` (whether a
  `problem` has been sent), `agent_escalated` (so `escalate` is idempotent
  even when the incident was already escalated by its timers) and
  `clear_since`.
- 2026-11-14, phase 4: the rules read an in-memory history: the 5-second
  samples (seeded from `sys_5s` at startup) and one summary per fold of every
  workload that used at least 10 ms of CPU, held 64 MiB or wrote anything.
  The fold summaries are not stored, so after a restart `cpu_runaway` needs
  its whole window again before it can fire.
- 2026-11-14, phase 4: a window counts only when the history reaches back to
  its start, so nothing fires from the first minutes after a start. The disk
  projection needs samples spanning at least half its 60-minute window. Memory
  states need the pressure level at or above the threshold in every sample of
  their window. The `disk_writer` volume clause (20 GiB written while free
  space fell 10 GiB) fires whatever the disk state.
- 2026-11-14, phase 4, found on the deployed daemon: `disk_writer` opened on
  `svc:mnemo` for 29 MiB, half of the few minutes of writes a restarted
  daemon had attributed, while the disk was filling at 27 GiB per hour from
  writers it cannot see. The share clause now needs a whole window of history
  and at least `min_gib` (1 GiB) written.
- 2026-11-14, phase 4: driver state exists only for agent kinds (`t3`,
  `claude`, `owner`, `agent`). Apps and services have no driver, so `orphan`
  never fires for them.
- 2026-11-14, phase 4: the evaluator returns findings with their numbers; the
  daemon adds the five heaviest processes afterwards, from the ledger.
- 2026-11-14, phase 4: a config naming `notify` or `act` is refused in this
  phase: the daemon keeps the last good configuration (or the defaults),
  runs in `observe`, and `/health` shows `config=bad`.
- 2026-11-14, phase 5: `notify` is available; `act` is still refused. The
  caps of section 10.4 are applied in every mode, so the observe log shows
  what `notify` would send; a capped message is a `notify.log` line with
  `capped` and a `capped` event. Cap counts live in memory and start again
  at a restart.
- 2026-11-14, phase 5: a real send records its event when the command
  finishes, with its status and output; a failed one records `send_failed`
  per attempt. A driver message that fails twice goes to the owner as
  `info` with the driver text as its body and the key suffix
  `/undelivered`. When the overall cap trips, the owner's one message has the
  key suffix `/capped`. Neither counts against the owner `info` cap.
- 2026-11-14, phase 5: request safety (section 13.1) is enforced in the
  listener for every route, GET included: a request without a `Host` naming
  the listener is a 403. A body over 4 KiB is a 413, a chunked body a 411,
  and a POST with the wrong content type a 415.
- 2026-11-14, phase 5: `timing.retry_seconds` (development runs only) sets
  the driver retry delay so the journeys can prove the fallback in seconds.
- 2026-11-14, phase 5: every journey has its own thread id and its own
  `scope.only`. Each test daemon sees every process on the machine, so
  journeys sharing a workload opened incidents for each other's burners.
  The journeys start daemons with up to 60 seconds to come up: a host at a
  load average of 500 (another session's Go build) took more than 20.
- 2026-11-15, 🎯T2.10: project profiles (section 24) were added after
  phase 5, at the owner's request, from incident 8 (`disk_writer` on the
  Stock Car Racing thread, 12.2 GiB in an hour, normal for that project).
  They are built in observe mode and change what the observe log records.
- 2026-11-15, 🎯T2.10: a run's write peak is over windows as long as
  `disk_writer`'s (60 minutes by default), not a fixed hour, so the rule
  compares like with like; journeys shorten both.
- 2026-11-15, 🎯T2.10: the first walk used the URL resource API and took
  19.9 s for mnemo's 849 MiB. It is `fts` with `lstat` now: 0.35 s for
  mnemo, 4.5 s wall and 2.4 s system CPU for Stock Car Racing and its
  worktree (225 GiB allocated, clones counted in full).
- 2026-11-15, 🎯T2.10: seeding the copy of the production database gave
  14 runs over 9 hours; Stock Car Racing had 5, peaking at 19.7 GiB in
  60 minutes, so incident 8 would have been quiet. Recomputing from the
  same rows matched the stored seed runs.
- 2026-11-15, 🎯T2.10: `scope` applies to project keys. A test daemon whose
  scope was its thread alone walked the owner's repositories and delayed
  its own test project's measurement behind them.
- 2026-11-15, 🎯T2.10: `loadmon-burn --delay S` waits before its load.
  A 400 MiB write that finished before the daemon's first one-second tick
  saw the process was not attributed, so a journey burst sometimes vanished.
- 2026-11-15, 🎯T2.10: a workload's project comes from every live
  workload's processes, not only those that moved in the fold (an idle
  editor still belongs to its project), and is remembered for an hour, so a
  workload that started and ended within one fold still counts toward its
  project's run. Both were found by the journeys on a host at a load
  average of 50, where ticks lag.
- 2026-11-15, 🎯T2.10, deployed: walks run at background QoS. The first
  live walk, of golang/go (4.6 GiB) at a load average of 50, took 67 s of
  wall time.
  Superseded 2026-12-11 (🎯T2.11): at a load average in the hundreds a
  background-QoS walk got no CPU for minutes, so an ended run stayed settling
  with its size owed and a location spec stayed unresolved. Project and
  location walks now run at utility QoS, as the census does, with their disk
  reads throttled (`IOPOL_THROTTLE`) and the thread's policy restored after.

- 2026-11-15, 🎯T3: the location spec is JSON, not the YAML the target
  first named, to match `config.json` and need no parser. It lives at
  `~/.config/loadmon/locations.json`, tracked by yadm, so a curator's pass
  is a yadm commit. Location and spyder alerts are saved in `meta` and
  stand again after a restart; project alerts are still not saved.

- 2026-11-15, 🎯T4: a profile set aside because the disk is projected full
  now says so; it said "less than 60 GiB free" with 186 GiB free.

- 2026-11-15, 🎯T6: the streaming `nettop -L 0 -s 1` cost about 1.46 cores
  under a load average near 30, whatever its interval; one `nettop -L 1`
  per tick costs 18 ms, so detail costs 0.36% of a core.

- 2026-11-15, 🎯T5: the gates were measured under the owner's usual load
  (load average 20 to 145, 3,000 to 9,000 new processes an hour). Causes,
  each measured: (a) `proc`'s unique index ordered by pid put every new
  row on a random page; schema 5 orders it by start time (9.69 → 0.78 MiB
  of WAL an hour of inserts, on a copy of the live database). (b) Each new
  process still costs about 0.6 KiB of WAL, written again at checkpoint,
  so the write gate allows 1.2 KiB per new process recorded on top of
  5 MiB/h. (c) `last_seen` was rewritten every minute and is now written
  hourly. (d) The latency gates timed the wall clock from the client,
  which on a saturated machine measures the wait to be scheduled; they
  now use the handling thread's CPU time (`X-Loadmon-CPU-Ms`), with wall
  time reported. (e) The app's hidden popover view was re-evaluated on
  every status update; it now exists only while the popover is open
  (0.52% → 0.18% of a core with the popover closed, at load 60 to 106).
- 2026-11-15, Sentinel is the first-line responder: the owner decided that
  Loadmon only publishes incidents and Sentinel decides who is told and
  what is done. Removed: the notifier (driver notices, reminders, owner
  escalation through blurter, caps, `notify.log`), `ack` and `escalate`
  (routes and commands), `mode`, the planned actions of phase 6, and
  `owner_told`/`owner_delivered`. Schema 6 rebuilds `incident` and
  `incident_event` without the notifier's columns and drops its events
  (every one was a dry run). Added: hints to Sentinel through
  `sen event` (section 11, Sentinel 🎯T17.5). The contract Sentinel
  proposed said `disk.level` ids were `ok|warn|critical`; Loadmon's disk
  levels are `ok|low|critical`, as `/v1/pressure` reports them, so the
  hint uses those.
- 2026-11-17, swap in the free-space accounting (🎯T10): Sentinel reported
  free space falling 34.9 GiB in an hour with 3.3 GiB written. A reading of
  31 GiB of swap in use afterwards was offered as the cause, but a
  point-in-time reading cannot prove what happened in an earlier hour.
  Schema 7 records swap allocation every sample; the accounting subtracts
  its measured change. After the fact, the swap files' birth times showed 31
  of them (1 GiB each) created between 14:53:10 and 14:53:35, while free
  space fell 33.1 GiB between 14:53:09 and 14:53:40: the cause, but proved
  from the files, not by the accounting, which had no allocation then.
- 2026-11-19, burst projection and census on a worse level (🎯T11): Stock
  Car Racing's `make test-save-compat` (pueue 58) copied Unity projects into
  `/private/tmp` across volumes, 189 GiB in about 8 minutes from 13:51. The
  hour's line said 88 GiB an hour and 2.5 hours to full; the disk would have
  filled in about 9 minutes. The census Sentinel quoted was 18 hours old.
  `/private/tmp` was already inside the census (the root is
  `/System/Volumes/Data`; on 18 Nov `/private` held 140 GB, 90 GB of it
  under `/private/var`), so only its age hid the copies.
- 2026-11-20, the hourly prune held every write (🎯T13): Sentinel reported
  nothing written for 719 s while samples stayed 5 s fresh. A stack sample
  showed the database queue inside the prune of ended processes. With about
  100,000 `proc` rows, each candidate skip-scanned `proc_1m` and `proc_1h`
  by `(ts, proc_id)`, and each deleted row's `ON DELETE SET NULL` scanned
  `proc` for children. On a copy of the database the prune took over 5
  minutes; with schema 8's three indexes it took 0.03 s, and building them
  took 0.4 s. A test checks that the prune's plan scans only `proc`, once.
- 2026-11-21, the same fault in the text-value prune (🎯T21): Sentinel
  reported nothing written for 926 s; samples were fresh and none were
  lost, so the writes were late, not missing. The fold before the 11:00
  hourly run was the last for about 15 minutes. The prune of unused
  `text_value` rows scanned `proc` three times per text value (19,600 of
  them, against 155,000 processes), with three more scans per deleted row
  for its foreign keys. On a copy it ran 185 s and deleted nothing; with
  schema 9's three indexes all the hourly maintenance took 0.15 s. The plan
  test now covers both prunes. The 20 Nov fix had indexed only the prune
  that had been caught in a stack sample.

- 2026-12-02, culprits (🎯T30): the popover's two trees did not answer
  "what is hurting the machine" on a night at load average 400. `GET
  /v1/culprits` ranks workloads by their largest share of a resource (cores of
  all cores, memory of RAM, bytes moved of all bytes moved), each share
  weighted by how strained that resource is, and names the workloads behind
  each strained resource (`Culprits` in LoadmonKit). The popover's first tab
  draws it; a T3 row opens its thread through `t3code://threads/…`.
  Departures: (1) T3 thread ids are not all UUIDs (`import:claudeAgent:<uuid>`,
  `mcp:launch:<hex>`); the heaviest workload that night was listed as "claude
  pid 66949" until rule 2 accepted them. (2) Thread titles and links come from
  T3's own files (`T3Store`), not `t3 thread show`: from this daemon that
  command ran past its 20-second timeout at this load (0.5 s from a terminal),
  so the names were missing exactly when needed. The driver-state poll of
  section 7.5 still used the command and had the same weakness; it reads
  T3's database since 2026-12-07 (🎯T31).
  Measured: one `/v1/culprits` reply cost 10–24 ms of CPU with about 1,050
  processes. Seen the same night: `sysctl kern.proc.all` blocked system-wide
  for about five minutes, and the sampler with it (314 s without a sample);
  see the 2026-12-07 entry (🎯T31).

- 2026-12-07, 🎯T25: a rule window includes a fold that overlaps its left
  edge. That fold's CPU and bytes written count in proportion to the part
  of the fold inside the window. Consecutive minute folds can cover an
  80-second rule. A gap still leaves the window uncovered. Section 9.2.

- 2026-12-07, heavy subtrees (🎯T2.7): `GET /v1/subtrees` answers section 15.
  The popover list in section 17 stays set aside (owner, 2026-11-15). Order
  is the rank of the window totals, ties by process id; the server does not
  hold a row in place for five seconds. The window stops at the ring
  (3600 s), because process totals are not stored in minute rows. A row
  limit (50, at most 200) folds the tail into `other`. For `mem` the total
  is labelled `upper_bound`. Rings keep a process only once it does
  something, so a live idle parent is included at a zero total; without
  that, a swarm of light children would be roots. A process that exited
  without ever being active is absent. Measured on a second daemon
  (`127.0.0.1:18914`, a copy of the database, a few minutes of samples,
  1476 processes): one `window=900` reply cost 59–61 ms of handler CPU
  (`X-Loadmon-CPU-Ms`) for cpu, memory and writes. `window=3600` was 59 ms
  on that short ring. `window=3601` was refused. The cpu reply had 19 rows
  and was not truncated; `launchd` held 1001 processes whose own totals
  were under the threshold.

- 2026-12-07, memory runaway (🎯T9): on 2026-11-17 macOS reported that the
  system had run out of application memory. The rows held a `git` (pid 59639,
  `git grep` in stock-car-racing) at 217765 MiB and then 553664 MiB, pressure
  from 1 to 2, swap from 188350464 bytes to 35476078592, and no incident
  opened. `mem_pressure` waits for two minutes at level 2 and `mem_growth`
  for a 30-minute rise, so neither catches a one-sample runaway. The `memory`
  rule now opens on the sample that crosses: half of physical memory (a
  process, or one workload's processes together), pressure level 2, or swap
  up 4 GiB since the previous sample. It names the heaviest process. While
  that pid is alive it reads `KERN_PROCARGS2` for that pid only and stores
  the argument vector on the incident (at most 64 arguments, 1024 bytes each,
  8192 bytes in all), not on `proc`, so the schema stays 13. A profile cannot
  quiet it. By 2026-12-07 `proc_1m` and `sys_5s` for the windows had been
  pruned; the replay fixture is the surviving `sys_1m`, `wl_1m`, `proc` and
  `proc_1h` rows. The same shape on 2026-11-15 is `spyder` pid 77940, workload
  48621 then 75314 then 81134 MiB, pressure 1, swap 405929984: the incident
  opens on the 75314 MiB sample. The historical argument vector was never stored.

- 2026-12-08, container owners (🎯T46): a container's CPU moved from the runtime
  to `container:<id>` rows (🎯T45) with nothing to say who started it. Probed on
  this host (OrbStack 29.x): the compose container `server-db-1` carries
  `com.docker.compose.project.working_dir` under a T3 worktree and a bind mount
  under it; a client of the socket has `unsi_caddr` = `~/.orbstack/run/docker.sock`
  and the listener's accepted sockets have none; `docker run -d` leaves no client
  at the `create` event, but the CLI is still connected at `start`. Built as
  section 13.11 describes. Live, with a second daemon on `--data-dir`:
  `docker run -d` and an attached `docker run` were owned by the launching
  session by `launch`, and kept the owner after the CLI exited and across a daemon
  restart; a container labelled with a directory, and one that bind-mounts a
  checkout, whose only live process was a `sleep` there, were owned by that
  process's workload by `label` and `mount`; a busy container's 0.4 cores
  moved from `app:OrbStack` to its owner's row in `/v1/culprits`;
  `server-db-1` (both its threads archived, no process in its worktree) stayed
  unowned. A first version let any socket client count as the launcher, and a
  `curl` of the installed daemon's stats poll was credited with two containers
  when the real `docker` was missed; only docker CLI processes count now. The
  daemon that polls stats and the one under test are both clients of the
  socket, so a development run next to the installed daemon reports more
  ambiguity than production will. Residue: a program that uses the Engine API
  (testcontainers, an IDE) is owned only by label or mount; a launcher alongside
  another workload's docker command in the same second makes the launch
  ambiguous; owner memory is the Engine's `usage` less inactive file, and the
  runtime's memory is capped, not reconciled.

- 2026-12-10, 🎯T32: disk I/O is split by drive group in the graph and in the
  alerts, but a workload's Written bar stays one bar.
  - System disk I/O was already split: `disk_io` is the internal APFS physical
    store and `external_disk_io` sums every physical external drive
    (`/Volumes/Storage`, Time Machine), with Int orange and Ext brown on the
    shared history chart.
  - `/v1/culprits` `machine` gains `external_disk_busy_percent` (absent from an
    older daemon, and null when not measured). `findings` carry `disk_group`
    (`internal` or `external`) when that figure is present: the disk finding
    becomes one per drive group at or above the 60 percent strain line, drawn
    as an orange `Int Disk` or brown `Ext Disk` chip. Without the figure the
    single `Disk` finding is unchanged. `diskBusyPercent` is still the
    internal drive.
  - Not split: the per-workload Written bar. `proc_pid_rusage`'s
    `ri_diskio_byteswritten` counts bytes a process caused to be written with
    no destination, and the collector has no other per-process source of the
    volume (no `fs_usage`, DTrace or Endpoint Security, and attributing by cwd
    or open paths would guess). The acceptance clause allows a split only when
    the destination drive can be measured, so each workload keeps one measured
    Written bar. Consequence: a drive group's finding names the workloads that
    moved the most bytes overall, not those that wrote to that group, and the
    tooltip's "written" amount is the same for both.

- 2026-12-09, device owners (🎯T64): the lease's free-form `owner` string said
  "leased to …" but the CPU of a leased simulator or emulator still showed under
  the device, and an emulator under `svc:spyder`, so the thread that asked for it
  looked idle. Probed on this host: the running `spyder_fold` emulator is pid
  37603, `qemu-system-aarch64-headless -avd spyder_fold -no-window -no-audio`
  (kernel name `qemu-system-aar`), a child of spyder; `netsimd` and
  `crashpad_handler` are its children. Built as section 13.12 describes, against
  fixtures of the spyder contract (`requester`, `avd`, `pid` on lease rows),
  which spyder was still building. Live, a second daemon on a scratch
  `--data-dir` showed `emu:spyder_fold` (kind `emulator`, title `spyder_fold`,
  0.95 cores, 8.7 GiB, processes `qemu-system-aarch64-headless` and `netsimd`)
  as its own row, and `svc:spyder` no longer held it. The fold itself is covered by
  route tests with injected leases; it has not run against a real lease with a
  requester. Residue: a lease is looked at once a minute and kept two minutes, so
  a device is folded from up to a minute after it is leased; a requester pid that
  has exited is not found; `requester.name` is read but not used; past samples
  (`at`) are not folded; a restart of the emulator under a new AVD name is a new
  workload.

- 2026-12-19: `mem_runaway` no longer treats two endpoint samples as "rising
  for an hour". It requires the windowed minimum footprint to rise by at least
  256 MiB, holds an open incident while the process stays above baseline plus
  the warn margin, seeds that history from stored minute rows after a restart,
  and takes each name's baseline as the median of long-lived instances'
  typical footprints, refreshed after each hourly rollup. `OrbStack Helper`
  and `com.apple.Virtualization.VirtualMachine` are VMs. Local model runners
  warn on the absolute lines. `baseline_seconds` is the lookback floor and
  the wait before a never-seen name takes a typical of its own history.

- 2026-12-19: `mem_runaway` projects hours until the 32 GiB line from a
  Theil–Sen slope of the rolling minimum, on windows of 5 min, 15 min, 1 h,
  4 h, 16 h and 64 h. A window fires only when at least 70% of pairs rise,
  and only forecasts a horizon of `k` times its length (`k=4` warn, `k=1`
  critical). The 32/48 GiB lines apply to every name, VMs included.
  Projection still skips `vm_names`. A name's baseline leaves out the
  instance being judged and any instance that already opened a
  `mem_runaway` incident, and uses the lower median. A never-seen name
  freezes the lower median of its first six hourly minima.

- 2026-12-19: hourly windows drop each process's first hour. A window
  also needs a 256 MiB rise in its recent half, so a step and a flat
  tail is not a leak. An even Theil–Sen slope count averages the two
  middle pairs. An open incident closes when the rise is no longer
  significant, unless an absolute line holds. `vm_names` skip the
  32/48 GiB lines again: VM memory is reserved by design. Model
  runners still go critical on those lines.

## 22. Owner gates

| Gate | Step | Why it is the owner's |
|---|---|---|
| G1 | Decide whether attribution coverage is good enough | It decides whether to continue |
| G2 | (Lapsed 2026-11-15 with the notifier.) | |
| G3 | (Lapsed 2026-11-15 with the notifier.) | |
| G4 | (Lapsed 2026-11-15 with actions.) | |
| G5 | Remove the stale `loadmond` and install the probe | Needs sudo |
| G6 | Adopt `LOADMON_OWNER` in Jevons and Grokbot; have Sentinel read `/v1/incidents`; tell agents about `loadmonctl pressure` in the global `AGENTS.md` | Other repos and the owner's instructions |

Removing the stale helper (G5), for the owner to run:

```sh
sudo launchctl bootout system/com.marcelocantos.loadmond
sudo rm /Library/LaunchDaemons/com.marcelocantos.loadmond.plist "/Library/Application Support/Loadmon/loadmond"
```

## 23. Residue and open questions

Not verified; verify when the phase arrives and log the result.

1. `t3 thread send` has not been run. Unknown: the `status` values other
   than `running`, and what a message does to a `settled` or `archived`
   thread. The design avoids sending to those.
2. `taskpolicy -b -p <pid>` is accepted (fact R5), but its effect on
   another same-user process is unmeasured.
3. Facts R1 to R4 come from the review and were not re-measured.
4. Directory count of the volume, and so the tree's memory and blob size.
   Measured 2026-12-07 (section 21).
5. Whether FSEvents can resume from a stored event id after a long stop on
   this volume; the fallback is a walk. A stop of minutes resumes and
   replays (2026-12-07); a stop of days is untested.
6. Cost of running `nettop` continuously: measured 2026-11-15 at about 1.46
   cores, the same at a 1, 3 or 5 s interval. Per-process network detail
   now runs one `nettop -L 1` per tick while it is wanted (18 ms of CPU
   each, 0.36% of a core), and the ledger takes the differences of its
   cumulative counters (🎯T6).
7. Disk I/O of children too short-lived to be sampled is not attributed.
   Coverage (section 7.6) reports how much that is.
8. `responsibility_get_pid_responsible_for_pid` is a private symbol. It is
   resolved with `dlsym` and rule 6 is skipped when it is absent.
9. Jevons processes carry `JEVONS_*` variables, but none was confirmed as a
   stable per-agent identifier. Until Jevons sets `LOADMON_OWNER`, its
   processes fall to rule 5 or 8.
10. Whether `codex` and `grok` processes are caught by the default
    `agent_executables` through `invoked` or `script`. Check on live
    processes in phase 3 and extend the list.
11. How blurter treats a repeated `--key` (replace, or suppress). Its help
    calls it a "dedup key override". Check in phase 5 and adjust the owner
    keys of section 11.1 if distinct severities under one key are dropped.
12. The group-kill undercount described at the end of section 6.4.
13. `sqlift` (the owner's SQLite migration tool) was not adopted, because
    it would add a C++ dependency to a Swift package. If the owner prefers
    it, section 8's migration paragraph changes and nothing else.
14. Space a project keeps outside its tree is seen only where the spec of
    section 25 names it. Candidates come from FSEvents, which has no pid,
    and from open files sampled once a fold, which miss files opened and
    closed in between. Spyder's inventory (its 🎯T189) is not built yet;
    until it is, the spyder alerts stay unknown.
17. A location on another volume than its project is left out of the
    project's size, like a worktree there.
15. Runs in progress and the quiet log live in memory: a restart drops a
    run that was going, and its next busy fold starts a new one.
16. APFS clones are counted in full by the walk, so a project's size is
    larger than its unique bytes. What is judged is the change across a
    run, which clones affect only when a run makes or removes them.

## 24. Project profiles (🎯T2.10)

Some projects routinely balloon during heavy runs (Stock Car Racing: Unity
editors, Xcode build services and Gradle at once). That is fine when the run
cleans up after itself. Profiles judge a burst against what the project
usually does, and judge what a run leaves behind instead of how fast it
writes. Configuration is the `profiles` object of section 18.

### 24.1 Projects

A project is the main working tree of a git repository. A process's cwd maps
to it by walking up to the first directory with `.git`: a directory there is
the project; a `.git` file (`gitdir: <repo>/.git/worktrees/<name>`, or
`.../modules/<name>` for a submodule) belongs to `<repo>`. The walk stops at
the home directory and skips system paths. A workload's project is the one
with the most of its live processes; ties go to the lower path. So every
thread and worktree of one repository shares one profile. Its key is
`project:<path>`, and `scope` applies to it.

### 24.2 Runs and the envelope

A fold is busy for a project when its workloads together use at least
`run_min_cores` or write at least `run_min_written_mib` a minute. A run lasts
from the first busy fold to the last one before `run_quiet_seconds` of quiet.
It records its length, bytes written, the most written in any `disk_writer`
window, peak cores, peak memory, and the project's size before it and after
its quiet spell. A size measured within `measure_reuse_seconds` stands in for
the size before.

The size is the allocated bytes of the project's tree and its linked
worktrees on the same volume, walked with `fts` on a background queue, one
walk at a time.

The envelope is the peaks over the latest `history_runs` runs. A profile is
trained once it has `min_runs` runs.

### 24.3 Quieting

For `disk_writer`, `cpu_contention`, `cpu_runaway` and `mem_growth`, when the
rule fires for a workload whose project's profile is trained, the project's
value (all its live workloads summed) is compared with `margin` times the
envelope's peak (for `cpu_runaway`, the run's length too):

- within, and the main volume has at least `floor_gib` free and is not
  `critical`: no finding. The pair counts as cleared, and the decision is a
  `quiet` entry on `/v1/profiles` and a `loadmon: quiet` line in the daemon's
  log when it begins;
- above: the finding stands, and its text says by how much;
- within, but under the floor: the finding stands, and says the profile
  does not apply.

`orphan`, `mem_pressure` and `memory` are never quieted. A quieted burst counts as
explained for `unattributed`.

### 24.4 What stays: `disk_retained`

When a measured run completes, it is flagged if it kept at least
`retained_min_gib`, and more than `margin` times the most any of its earlier
measured runs kept (once there are `min_runs` of them). It is also flagged when
the size after each of the last `creep_runs` runs was higher than after the run
before, and the project has grown `creep_min_gib` since before the first.

A flag stands as one `disk_retained` finding (severity `warn`) on
`project:<path>`. The incident's driver is the owner: freeing the space means
deleting files. While it stands the project is walked every
`remeasure_seconds`. When a walk shows the size back under the baseline plus
half the threshold, the flag goes, and the incident clears as usual.

### 24.5 The floor

`floor_gib` (60) is absolute. However normal a burst is for its project,
it is judged by the plain rules when the volume is that full.

### 24.6 Seeding

At the first start with this schema, runs are rebuilt from the stored
`wl_1m` rows and the stored processes' cwds, replaying the run logic minute by
minute. They have no sizes. The cut-off is kept in `meta`
(`profiles_seeded_until`); live runs follow it. The replay is pure, so
`/v1/profiles/seed` recomputes it from the same rows and reports whether it
matches the stored seed runs.

### 24.7 Reading it

`GET /v1/profiles[?project=<path>]`: each project's envelope, limits, latest
runs, run in progress, last size and alert, plus the pairs kept quiet now and
the latest to go quiet. `loadmonctl profiles` prints the same. Incident
evidence carries `profile_*` numbers when a profile was consulted.

## 25. Space outside project trees (🎯T3)

A project's tree is not the only place its runs leave space. Xcode keeps
DerivedData under `~/Library/Developer`, Go its build cache under
`~/Library/Caches`, Gradle and Unity their own caches, and simulators live
in CoreSimulator. macOS has no way for an unprivileged process to learn
which process wrote where (Endpoint Security needs an entitlement only Apple
grants; `fs_usage` needs root), so loadmon gathers evidence, a curator turns
it into a spec, and loadmon measures what the spec names. Configuration is
the `locations` object of section 18.

### 25.1 Parts

- **Candidates** (25.5): directories outside any project that projects'
  runs write to, with the evidence.
- **The spec** (25.2): a JSON file naming locations, kept by an
  ephemeral curator (`docs/curator.md`).
- **Shared locations** (25.3): walked every `measure_seconds`; growth past
  their low point is a `disk_retained` incident on `location:<name>`.
- **Project locations** (25.2): counted in their project's size, so section
  24.4 judges them with the tree.
- **Spyder** (25.4): simulators, emulators and runtimes come from spyder's
  inventory, not a walk.

### 25.2 The spec

`~/.config/loadmon/locations.json` (`locations.spec`):

```json
{
  "locations": [
    {"name": "go-build-cache", "tool": "go", "command": ["go", "env", "GOCACHE"],
     "clean": "go clean -cache", "clean_safe": true, "limit_gib": 20},
    {"name": "racing-derived-data", "tool": "xcode",
     "path": "~/Library/Developer/Xcode/DerivedData/Racing-*",
     "scope": "project", "project": "/Users/me/work/github.com/acme/racing",
     "note": "Unity's iOS export builds here"},
    {"name": "npm-cache", "disabled": true}
  ],
  "ignore": [{"path": "~/Library/Metadata/CoreSpotlight", "reason": "Spotlight's index, not a build"}]
}
```

An entry has exactly one of `path` (with `~` and `*`) and `command` (an
argv whose first line of output is the path; a bare name is found on
`/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin`). `scope` is `shared` (the
default) or `project`, which needs `project`. `clean` is quoted in
messages; `clean_safe` says the tool rebuilds what cleaning removes.
`limit_gib` replaces `growth_gib` for a shared entry.

With `builtin`, the spec starts from built-in entries for Go, Xcode,
Gradle, Unity, npm, Cargo, Homebrew, CocoaPods and Docker, and built-in
ignores for CoreSimulator and `~/.android/avd`, which are spyder's. An entry
of the same name replaces a built-in; `"disabled": true` removes it.

Parsing is strict: an unknown key, a duplicate name, both or neither of
`path` and `command`, or an ignore without a reason rejects the file, and
the last good spec stays in force with the error on `/v1/locations`. The
file is reread when its modification time changes. Entries are resolved at
load and hourly; scope applies to `location:<name>` and, for a project
entry, to its project's key, so a test daemon runs none of the owner's
tools.

### 25.3 Shared locations

Each shared entry in scope is walked every `measure_seconds` (more often,
every `remeasure_seconds`, while it is flagged), at background priority
and one walk at a time. Its low point is the smallest size since its last
alert cleared. When it has grown `limit_gib` (or `growth_gib`) past the low
point, it is flagged: one `disk_retained` finding (severity `warn`) on
`location:<name>`, whose driver is the owner. The message gives the path,
the growth, the projects whose runs overlapped the growth (most run time
first, with run counts), says the location is shared, and quotes `clean`.
It clears when a walk shows the size back within half the limit of the low
point, and the low point becomes that size.

### 25.4 Spyder

Spyder owns the simulator and emulator lifecycle, so loadmon reads its
inventory instead of walking CoreSimulator: `POST
<spyder.url>` with `{}` every `poll_seconds`, schema 1 (`devices` with
`owner.kind` of `lease`, `pool` or `none`, `created_for`, `last_used_at`
and `bytes`; `runtimes` with `bytes`, `deletable` and `used_by`). Two
alerts:

- `location:spyder-devices`: shut-down devices nothing owns, idle
  `idle_days`, holding at least `min_gib`. The message names the projects
  spyder made them for and the command `spyder sim prune --unowned --idle
  <n>d`, which lists them without deleting; deleting needs `--yes --as
  <owner>`.
- `location:spyder-runtimes`: deletable runtimes and system images nothing
  uses and spyder does not `keep` (it keeps the newest image of each
  platform), at least `min_gib`, with `spyder sim prune-runtimes`. Only
  what the quoted command would free is counted.

A device marked `spyder sim claim` has `owner.kind` `claim`, so it is not
unowned; the message says so. Devices are put down to the project spyder
made them for, else the last to lease them (`last_leased_by`). A standing
alert clears below half `min_gib`, but never on an inventory that reports
`errors`: an incomplete list cannot show the space is gone. When spyder does not answer,
or answers with another schema, the state is unknown, not zero: alerts
that stand keep standing. Loadmon never deletes a simulator; whether a
prune runs without asking is the owner's.

### 25.5 Candidates

With `watch`, an FSEvents stream on the home directory collects the
directories that changed (directory events, 5 s latency, the daemon's
own writes ignored, at most 50,000 distinct directories between folds).
Each fold, the open files of the processes of projects in a run (at most
`sample_processes`) are read for files open for writing. Paths inside any
project, or the data directory, are dropped. The rest are collapsed to the
tool's folder: three components under `~/Library` (four under
`~/Library/Developer`), three under `~/.local`, two elsewhere in home, and
`<a>/<b>/{T,C}/<name>` under `/private/var/folders`.

A root changed in a fold counts, for every project in a run then, toward
that run (FSEvents cannot say which). A write seen through open files
counts for its own project only and records the executable. A root is
listed for a project once that project's runs touched it
`candidate_min_runs` times and either one of its processes was caught
writing there, or at least half the folds in which the root changed fell
during its runs. Something runs nearly all the time on this machine, so
"changed while anything ran" separates nothing; agent state such as
`~/.claude` changes in every fold, which is never mostly during one
project's runs. Listed roots not
covered by the spec are walked every `candidate_measure_seconds`, at most
`candidate_measure_limit` a pass, so each shows what it gained. The book is
saved in `meta` every six hours and at stop (it can reach about 1 MB), and
keeps at most 1,000 roots, dropping any untouched for seven days.

### 25.6 The curator

`docs/curator.md` is the brief. A curator is a fresh, short-lived thread:
it reads `/v1/locations/candidates`, the project repositories (read only)
and the spec, and edits only the spec, committing each pass with yadm
with its reasons. There is no long-running curator: the spec, its ignore
entries and their history are its memory.

### 25.7 Reading it

`GET /v1/locations`: the spec's path and error, each entry with its
resolved paths, size, low point and alert, the ignores, and spyder's
status and alerts. `GET /v1/locations/candidates[?project=<path>&all=1]`:
the listed candidates (all of them with `all=1`), each with its evidence and
which entry covers it. `loadmonctl locations [--candidates [--all]
[--project PATH]]` prints the same.

### Restart-safe history capture

The sampler appends each measured system tick and each completed workload
fold to separate binary capture files. A frame has a little-endian version,
payload length and sequence number, followed by the payload and CRC32C.
System readings preserve the original floating-point bits. Replay stops at
the first incomplete or invalid frame, discards the unverified tail, and
uses a cursor committed atomically with each SQLite projection to avoid
applying measurements twice. System history is indexed every fold and
continues when the workload transaction fails. Completed workload folds
are indexed in batches as before.

Capture writes are buffered by macOS. The recovery contract covers daemon
termination after a completed append. The open workload minute is still
accumulated in memory, and neither capture file is synchronously flushed
for each tick. Capture files can be truncated once consumed and SQLite has
completed a checkpoint.
