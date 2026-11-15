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
- When a workload's load is excessive, Loadmon tells the workload's
  **driver** (for a T3 thread, the thread itself) once, with evidence and a
  way to query more.
- If nothing changes, Loadmon may throttle the workload reversibly. It tells
  the owner when the remedy would be destructive, when the driver did not
  respond, or when there is no driver to tell.
- The menu bar and graph remain, as the place the owner audits what happened.

Non-goals:

- No language model inside Loadmon. Detection is rules; messages are
  templates. The driver agent does the investigating, by querying the API.
- Loadmon never terminates a process and never deletes or modifies a file
  outside its own data directory.
- No remote access. The API stays on loopback.
- No per-thread (kernel thread) accounting, no per-file history.
- Energy is not tracked (fact F9).

## 2. How to execute this document

You are the executing agent. Read this section before anything else.

1. Read `AGENTS.md` in this repo and follow its Delivery section after every
   phase that changes the running program: `make supervise`, `make run` when
   the app changed, confirm supervisor RUNNING and `/health`, report the pid.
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
| F17 | Supervisor stops this program with a 10-second wait before killing it. | `supervisor/loadmon.ini`, `stopwaitsecs=10`. |

Observed by the design review and not re-measured by the author; re-check
in the phase that depends on each:

| # | Fact |
|---|---|
| R1 | The kernel names supervisord as the responsible process of `loadmon-api`. |
| R2 | The `claude` process itself does not carry `CLAUDE_CODE_SESSION_ID`; its children do. |
| R3 | An exited child that has not been reaped stays in the pid list, and `proc_pid_rusage` still returns its final CPU. |
| R4 | FSEvents on `/System/Volumes/Data` reports paths as `/Users/…` and `/private/…`, not `/System/Volumes/Data/…`. |
| R5 | `taskpolicy -b -p` and `-B -p` are accepted for an existing process. |

## 4. Current state and what is replaced

Three executables over `LoadmonKit` (`Package.swift`):

- `loadmond`: root LaunchDaemon. The installed binary dates from 24 October
  and predates per-process history and the stored disk census. It is the
  current writer of `metrics.sqlite`, at one sample per second.
- `loadmon-api`: supervised, user-level, `127.0.0.1:18746`. It stands down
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

- The supervised user-level process is **the daemon**. It samples, stores,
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
| `loadmon-api` | user, under supervisor program `loadmon` | The daemon. Name kept so `make supervise` and Sentinel's port record keep working. |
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
| `Notify` | no | Adapters that run `t3`, `blurter`, or a configured command (section 11). |
| `Actions` | no | Background, suspend, resume, with the journal (section 12). |
| `Subtrees` | yes | Heavy-subtree list (section 15). |
| `DiskTree` | mostly | Incremental occupancy tree (section 16). |
| `API` | handlers pure given a snapshot | Routes (section 13). |

Threads: one sampling queue (the tick), one database queue, one disk queue
at utility QoS with `IOPOL_THROTTLE`, the existing accept loop. Readers get
an immutable snapshot swapped under a lock each tick; a request never waits
for the sampler or the database writer.

Data directory: `~/Library/Application Support/Loadmon/`, overridable with
`--data-dir`. Files: `loadmon.sqlite` (+ WAL), `config.json`, `notify.log`
(JSON lines, rotated at 10 MiB, one previous file kept), `actions.journal`
(section 12).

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

## 6. Process ledger

### 6.1 Identity

A process is identified by `(pid, start_us)`, where `start_us` is the kernel
start time in microseconds. In the API it is the existing `ProcessKey` text
form, built from the same two values; that form does not change.

Each tick starts with one `sysctl(KERN_PROC, KERN_PROC_ALL)` (fact F12). It
gives, for **every** process: pid, kernel parent pid, uid, start time,
kernel name, process group, controlling terminal, foreground process group
of that terminal, and whether it is a zombie. A process **vanishes** when it
is absent from this list, not before. A zombie stays in the table and keeps
being measured.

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
trailing extension (`supervisord`). No other argument is read.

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
1. List processes (KERN_PROC_ALL).

2. Measure every listed process, in ascending start_us. For each one measured:
       cpu_ns       = own_total_now - own_total      (first-sample rule of 6.3 applies)
       reaped_delta = child_total_now - child_total  (zero on a first sample of a process seen mid-life)
       own_total, child_total = the new cumulative values

3. V = the processes that vanished this tick: those absent from the list,
   plus those listed but whose measurement failed and that are not zombies
   (they were reaped between step 1 and step 2).

4. For each C in V, deepest first (descending start_us):
       carry(C) = C.last_total
                + the sum of C's unmatched pending amounts
                + the sum of carry(D) for D in V whose kparent was C
   For each C in V whose kparent is a live measured process P (not in V):
       append (carry(C), now) to P.pending
   A vanished process whose kparent is unmeasured or unknown contributes
   nothing. Pid 1 is no exception: when launchd is measured (phase 9) it is
   credited like any other reaper, and when it is not, the guard above
   drops the carry.

5. For each live measured process P:
       known       = min(reaped_delta, sum of P.pending amounts)
       remove `known` from P.pending, oldest entries first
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

Known bounded error: when a group kill makes a parent die before its
child, launchd reaps the child, but the child's last known `kparent` was
the dead parent, so its carry reaches a grandparent whose counter never
receives it. That stale credit can cancel up to its own amount of genuine
reaped CPU within 60 seconds: an undercount, never an overcount.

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

A **workload** is the unit that is blamed, notified and throttled. Every
process in the table belongs to exactly one. A workload has:

- `key`: `<kind>:<id>`, unique and stable (grammar in 7.2).
- `kind`: `t3`, `claude`, `owner`, `agent`, `app`, `svc`. The first four are
  **agent kinds**.
- `rule`: the row of 7.3 that created it.
- `anchor`: the process whose own facts created the workload. Fixed at
  creation and never replaced. It may exit while the workload lives on.
- `title`: for display. For `t3` the thread title, fetched lazily (7.5);
  otherwise derived from the names.
- `driver`: what can be told about it (section 11). A `t3` workload's driver
  is the thread; an `owner:<sub>:…` workload's driver is the command
  configured for `<sub>`, if any. Every other workload has the owner as its
  driver.

Load the daemon cannot measure is the **unobserved** remainder: system
total minus the sum over measured processes, per metric.

### 7.2 Stamps, keys and their grammar

Environments contain secrets (for example `CLAUDE_CODE_MESSAGING_TOKEN`).
The probe parses the `KERN_PROCARGS2` block in place and copies out only:
the exec path, the one argument that may become `script` (section 6.2), and
the values of exactly these environment keys:

`LOADMON_OWNER`, `T3CODE_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`

No other byte of the block is copied into any Swift value, stored, logged
or returned. A unit test feeds a block containing canary values in another
variable and in a later argument, and asserts the canaries appear nowhere
in the record, the database, the API output or the log.

Validation, before use; an invalid value is ignored:

- `T3CODE_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`: a full UUID,
  `^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$`.
- `LOADMON_OWNER`: `^[a-z][a-z0-9_]{0,15}:[A-Za-z0-9._@][A-Za-z0-9._@-]{0,119}$`.
  The part before the colon is the **sub-kind**.

Workload key grammar: `^(t3|claude|owner|agent|app|svc):[A-Za-z0-9._@:-]{1,160}$`.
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

- Rules 1 and 2 beat inheritance, so a T3 thread started from another thread
  is its own workload. A stamp is inherited through the environment, so a
  child normally matches the same rule and lands in the same workload.
- Rule 3's condition keeps one Claude Code session in one workload: the
  `claude` process has no session stamp (fact R2) and is caught by rule 4;
  its stamped children then fall through to rule 5 and inherit it.
- Rule 4 makes a bare agent in a terminal its own workload instead of
  dissolving into the terminal app.
- The `transparent_parents` exclusions make each supervised program its own
  `svc:` workload (facts F15, R1). Rule 7's framework exclusion keeps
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

- `t3`: decided only by T3. Run `t3 thread show --json <id> --messages 0`.
  `status == "running"` or a non-null `activeRunId` is `active`; anything
  else is `idle` from the first poll that saw it. Record the raw `status`,
  `archived`, `settled`, `title` and `link`. Poll a workload only while it
  meets a rule's load condition or has an unresolved incident, at most once
  a minute, with a 20-second timeout. A failed poll is `unknown`, and
  `unknown` never satisfies a rule.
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
  swap_bytes      INTEGER NOT NULL,
  disk_free_bytes INTEGER NOT NULL,
  net_bytes       INTEGER NOT NULL,
  disk_bytes      INTEGER NOT NULL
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
  rule       INTEGER NOT NULL CHECK (rule IN (1, 2, 3, 4, 7, 8)),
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

CREATE TABLE incident (
  id              INTEGER PRIMARY KEY,
  workload        TEXT,                -- the workload key; NULL for the unattributed rule
  rule            TEXT    NOT NULL,
  severity        TEXT    NOT NULL CHECK (severity IN ('info', 'warn', 'critical')),
  state           TEXT    NOT NULL CHECK (state IN ('notified', 'reminded', 'escalated', 'resolved')),
  prior_state     TEXT    CHECK (prior_state IN ('notified', 'reminded', 'escalated')),  -- set while resolved
  driver          TEXT    NOT NULL CHECK (driver IN ('agent', 'owner')),
  opened          INTEGER NOT NULL,
  notified_at     INTEGER NOT NULL,
  reminded_at     INTEGER,
  escalated_at    INTEGER,
  resolved        INTEGER,
  acked_until     INTEGER,
  ack_count       INTEGER NOT NULL DEFAULT 0,
  owner_told      INTEGER NOT NULL DEFAULT 0 CHECK (owner_told IN (0, 1)),
  owner_problem   INTEGER NOT NULL DEFAULT 0 CHECK (owner_problem IN (0, 1)),
  agent_escalated INTEGER NOT NULL DEFAULT 0 CHECK (agent_escalated IN (0, 1)),
  suspend_used    INTEGER NOT NULL DEFAULT 0 CHECK (suspend_used IN (0, 1)),
  clear_since     INTEGER,
  evidence        TEXT    NOT NULL    -- JSON, section 13.6
);

CREATE TABLE incident_event (
  id          INTEGER PRIMARY KEY,
  incident_id INTEGER NOT NULL REFERENCES incident(id),
  ts          INTEGER NOT NULL,
  kind        TEXT    NOT NULL CHECK (kind IN (
                'opened', 'reopened', 'severity', 'notify', 'remind', 'owner',
                'ack', 'escalate', 'action', 'undo', 'resume', 'resolve',
                'capped', 'send_failed')),
  detail      TEXT    NOT NULL    -- JSON
);
```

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
| Disk | `low` | free below 60 GiB, or the last 60 minutes project a full disk within 24 hours |
| Disk | `critical` | free below 25 GiB, or projected full within 3 hours |

The disk thresholds are Sentinel's, on purpose. The projection is a
least-squares line through `disk_free_bytes_min` for the last 60 minutes; a
non-negative slope projects nothing. Overall level: `critical` if any
dimension is critical; else `busy` if CPU is busy, memory is warn or disk is
low; else `ok`.

### 9.2 Rules

Capacity: `cores` = `hw.ncpu`; `ram` = `hw.memsize`. "Cores over a window" is
`cpu_ms` (own plus reaped) summed over the window, divided by the window
length. Every window is expressed in seconds in the config, so a
development run can shorten it (section 18).

| Rule | Fires for a workload when | Clears when | Severity |
|---|---|---|---|
| `orphan` | driver state has been `idle` or `gone` for 10 minutes, and the workload averaged at least 0.25 cores over those 10 minutes or holds at least 2 GiB | the load half of the condition is false (driver activity alone does not clear it) | warn |
| `cpu_contention` | CPU state is `busy`, and the workload used at least 50% of all CPU consumed on the host over the same 5 minutes | condition false | warn |
| `cpu_runaway` | the workload averaged at least 2 cores in every one of the last 120 minutes | condition false | warn |
| `mem_pressure` | memory state is `warn` or `critical`, and the workload has the largest footprint and holds at least 10% of `ram` | condition false | warn, or critical when memory is critical |
| `mem_growth` | footprint rose at least 8 GiB across the last 30 minute rows, no row fell more than 10% below the one before, and it now holds at least 16 GiB | footprint below 16 GiB or fell 10% | warn |
| `disk_writer` | disk state is `low` or `critical`, and the workload wrote at least 50% of all attributed bytes and at least 1 GiB in the last 60 minutes, with 60 minutes of history; or it wrote at least 20 GiB in 60 minutes while free space fell at least 10 GiB | condition false | warn, or critical when disk is critical |

Section 24 adds `disk_retained`, whose workload is a project, and lets a
project's profile keep `disk_writer`, `cpu_contention`, `cpu_runaway` and
`mem_growth` quiet for a burst that is normal for that project.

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
evaluator runs at each fold.

### 9.4 Scope

- `config.scope.exempt`: key globs. Matching workloads are never evaluated.
- `config.scope.only`: key globs. When non-empty, only matching workloads
  are evaluated, and `unattributed` is off.
- A development run (section 2, item 5) is forced to `observe` mode unless
  `scope.only` is non-empty. This is what stops a test daemon with
  shortened thresholds from messaging or suspending real work. Journeys set
  `scope.only` to `["owner:test:*", "t3:00000000-*"]`.

## 10. Incidents

### 10.1 Identity and driver

At most one unresolved incident per `(workload, rule)`. A finding for a pair
that has one updates its evidence and severity (a change of severity is an
event).

`driver` is fixed when the incident opens: `agent` when the workload has an
agent driver that can be told (a `t3` thread that is neither `archived` nor
`settled`, or a configured command); otherwise `owner`. If the T3 poll is
`unknown` at that moment, treat the thread as tellable; a failed send then
falls back to the owner (section 11.1).

### 10.2 Transitions

`grace` = 10 minutes, `clear_after` = 5 minutes, `cooldown` = 60 minutes.

- "Fires" means the rule's fire condition (section 9.2) holds at this
  evaluation.
- "Cleared" means the rule's clear condition has held for `clear_after`.
- A rule can be doing neither (an `orphan` whose driver is active again but
  whose load remains). Timers do not pause then; a step whose time has
  passed happens at the first evaluation where the rule fires.

| From | When | To | Effect |
|---|---|---|---|
| none | fires, and the pair's last incident resolved more than `cooldown` ago or never existed | `notified` | send the notice |
| none | fires, and the pair's last incident resolved within `cooldown` | that incident, in its `prior_state` | reopen: send nothing already sent; timers keep their original timestamps; in `act` mode re-apply `background` if the state is `escalated` |
| `notified` | fires, not acked, `grace` since `notified_at` | `reminded` | send the reminder |
| `reminded` | fires, not acked, `grace` since `reminded_at` | `escalated` | tell the owner (`info`); in `act` mode apply `background` |
| `notified` or `reminded` | severity is `critical` | `escalated` | tell the owner (`problem`); in `act` mode apply section 12.1 |
| `escalated` | severity becomes `critical`, and no owner `problem` has been sent for this incident | `escalated` | tell the owner (`problem`); in `act` mode apply section 12.1 |
| any unresolved, no suspend outstanding | cleared | `resolved` | undo `background`; if `owner_told`, send the owner an `ok` |
| any unresolved | workload ended | `resolved` | same |

Owner-driver incidents (apps, services, agent sessions with no channel, and
`unattributed`) use the same table with these differences:

- The notice goes to the owner: `problem` when critical, else `info`.
- No reminder is sent; the state still advances, silently.
- On reaching `escalated` the owner is told again only if the severity is
  `critical` and the first message was `info`.

Actions depend on the workload's kind, not on who the driver is (section
12): an agent-kind workload with the owner as driver is still throttled; an
app or service never is.

While a suspend is outstanding an incident cannot resolve: stopping the work
removes the finding, so its absence proves nothing. After the suspend is
undone (section 12), clearing works normally.

### 10.3 Ack and escalate

- `ack(for_seconds, reason)`: sets `acked_until = now + min(for_seconds, max_ack)`,
  where `max_ack` is 8 hours for `orphan` and 1 hour for the others. While
  acked, the incident does not advance. A `critical` severity overrides an
  ack. The third ack of one incident also tells the owner (`info`).
- `escalate(reason)`: moves to `escalated` and tells the owner (`problem`)
  with the reason. The call itself applies **no action**, in any mode. It is
  idempotent: a second call records an event and sends nothing. This is the
  agent's path when the only fix is destructive. If the incident later
  becomes `critical`, section 12.1 applies as for any other incident; the
  owner already has a `problem`, so none is sent again.

### 10.4 Caps

Driver messages:

- Per incident: the notice, the reminder, and at most one actions message
  per action type (section 11.3). Nothing else.
- Per workload: at most 6 notices and reminders per 24 hours.
- Overall: at most 20 notices and reminders per hour. On the twenty-first,
  the notifier stops sending them for an hour and tells the owner once.
- Actions messages are exempt from the per-workload and overall caps: a
  driver must always be told when its processes were throttled.

Owner messages: `problem` is never capped (blurter de-duplicates by key).
`info` and `ok` together are capped at 10 per hour.

A message that would exceed a cap is recorded as a `capped` event and not
sent.

### 10.5 Modes

`config.mode`:

- `observe` (default): the state machine runs as above, but every send is
  replaced by a line in `notify.log` with `"dry_run": true` and the exact
  message, and no action is taken or journalled. Nothing leaves the daemon
  and no process is touched.
- `notify`: messages are sent. No actions.
- `act`: messages and actions.

## 11. Notification

### 11.1 Adapters

```
protocol Notifier {
    func send(_ message: Message, to target: Target) -> SendResult
}
```

| Adapter | Used for | Command |
|---|---|---|
| T3 | `t3:` workloads whose thread is neither `archived` nor `settled` | `<t3_path> thread send --json <thread id> -`, message on stdin |
| Command | `owner:<sub>:<id>` workloads with an entry `config.notify.commands[<sub>]` | the configured argv, with the single element `{id}` replaced by `<id>`, message on stdin |
| Owner | owner-driver incidents and every escalation | `<blurter_path> send --app loadmon --severity <problem\|info\|ok> --subject <one line> --body - --key "<owner key>" --link "http://127.0.0.1:18746/v1/incidents/<id>"` |

Owner keys. blurter de-duplicates on `--key`, so distinct things get
distinct keys: the incident's own condition uses
`<workload key>/<rule>/<incident id>` for its `info`, `problem` and closing
`ok`; an agent's escalation appends `/agent`; an automatic resume appends
`/resume`; "the load is in protected processes" appends `/protected`.

Rules for running a command:

- An argv array, never a shell string. `~` in a configured path is expanded
  once at config load.
- An id passed as an argument is already validated (section 7.2) and so
  cannot begin with `-`.
- A 30-second timeout; stdin closed after the message; stdout and stderr
  captured to the event, truncated to 2 KiB; environment reduced to `HOME`,
  `PATH`, `USER`.
- Driver adapters: on failure retry once after 60 seconds, then send the
  same content through the owner adapter and record `send_failed`.
- Owner adapter: on failure record `send_failed`, retry at each of the next
  three evaluations, and show `owner_send=failing` on `/health` until one
  succeeds.

### 11.2 Text safety

A message is a fixed template with fields. Field values that come from
processes or callers (names, paths, an agent's `reason`) have control
characters and newlines removed and are cut to 120 characters (500 for
`reason`). Numbers are formatted by Loadmon.

### 11.3 The driver messages

Notice:

```
[loadmon] This workload's processes are creating excess load on this machine.

Incident {id} · rule {rule} · open since {HH:MM} ({duration})
{finding}
Machine now: CPU {cpu}% · memory {mem}%, pressure {normal|warn|critical}, swap {swap} · disk free {free}

Heaviest processes in this workload over the last {window}:
  pid {pid}  {name}  {cores} cores  {mem}  {written} written  {cwd}
  (up to five rows)

See more:
  loadmonctl workload {key}
  loadmonctl incident {id}

What to do:
1. If this load is not needed, stop it. Typical causes are a dev server,
   watcher, simulator or test run left behind.
2. If it is needed, say so and for how long:
   loadmonctl ack {id} --for 30m --reason "<why>"
3. If the only fix would delete data or uncommitted work, do not do it. Run:
   loadmonctl escalate {id} --reason "<what would be lost>"

This is sent once, with one reminder if nothing changes. Loadmon never
kills processes or deletes files.
```

`{finding}` per rule, for example:

- `orphan`: `The thread has been idle for 25 min but its processes still use 1.4 cores and 6.2 GiB.`
- `cpu_contention`: `The machine has been at 93% CPU for 5 min and this workload is using 71% of it (11.4 cores).`
- `mem_growth`: `Memory in this workload grew from 9.1 GiB to 21.4 GiB in 30 min.`
- `disk_writer`: `This workload wrote 41 GiB in the last hour; the disk has 48 GiB free and is filling at 38 GiB per hour.`

Reminder: first line `[loadmon] Reminder: incident {id} is unchanged.`,
then the current finding and the same three options.

Actions message, sent once per action type when it is applied: first line
`[loadmon] Incident {id}: Loadmon has {lowered the priority of|suspended}
these processes.`, then the pid and name of each, then
`Undo with: loadmonctl resume {id}`, then what the owner has been told.

The owner message carries the finding, the workload key and title, the T3
thread link when there is one, what Loadmon has already done, and what it
is not allowed to do.

## 12. Actions

Only in `act` mode, only for incidents on workloads of an **agent kind**
(`t3`, `claude`, `owner`, `agent`). Apps and services are never acted on.

Two actions exist, both reversible:

| Action | Do | Undo |
|---|---|---|
| `background` | `/usr/sbin/taskpolicy -b -p <pid>` | `/usr/sbin/taskpolicy -B -p <pid>` |
| `suspend` | `kill(pid, SIGSTOP)` | `kill(pid, SIGCONT)` |

### 12.1 When

Actions depend on the workload's kind and the incident's state, not on
whether the driver is an agent or the owner.

- An incident `escalated` with a non-critical severity: `background`.
  `background` is part of being `escalated` in `act` mode: it is re-applied
  after startup recovery and when a resolved incident reopens as
  `escalated`.
- An incident `escalated` with `critical` severity: `background` at once;
  if it is still critical 2 minutes after that and `suspend_used` is 0:
  `suspend`.
- An agent's `escalate` call by itself: nothing.

### 12.2 Which processes

Candidates: the workload's live processes owned by the daemon's uid.

**Protected**, never acted on:

- the workload's anchor, while it lives;
- every process in the workload that matches
  `config.attribution.agent_executables` (so a restarted provider process
  is protected too);
- every recorded ancestor of those;
- the daemon, and any process matching `config.actions.never_touch`
  (default: `loginwindow`, `Dock`, `Finder`, `WindowServer`,
  `SystemUIServer`, `ControlCenter`, `Terminal`, `iTerm2`, `Ghostty`,
  `tmux`, `sshd`, `launchd`, `supervisord`);
- for `suspend` only: any process whose process group is the foreground
  group of its controlling terminal. A shell treats a stopped foreground
  job as suspended, and continuing it later does not hand the terminal
  back.

`background` applies to every unprotected candidate, and is re-applied at
each tick to processes that joined the workload since, until it is undone.

`suspend` works on **unprotected subtrees**: an unprotected candidate whose
recorded parent is protected, absent, or outside the workload is a subtree
root; the subtree is it and all its unprotected descendants in the
workload. Rank subtrees by their total in the incident's dimension over the
last 5 minutes (CPU: own plus reaped; memory: footprint; disk: written
bytes). Suspend whole subtrees, heaviest first, parent before children,
until at least 80% of the unprotected total is covered. If there is no
unprotected candidate, do nothing and tell the owner (`problem`) that the
load is in protected processes.

### 12.3 Lifetime

- `background` is undone when the incident resolves, on resume, and on
  daemon shutdown.
- `suspend` is undone on `POST /v1/incidents/{id}/resume`, when the
  workload's driver or the owner asks; automatically after 60 minutes, with
  an owner `problem` ("resumed after 60 minutes; a decision is needed"); and
  on daemon shutdown. The suspend actions message tells the driver about
  the 60-minute limit.
- Any undo of a suspend sets `suspend_used`, including an undo done by
  startup recovery or by `loadmonctl recover`. An incident suspends at most
  once. If it is critical again afterwards it stays `escalated` with the
  owner already told.

### 12.4 Journal

`actions.journal` in the data directory is the source of truth for what
Loadmon has changed. It is a plain append-only file of JSON lines
`{"ts", "incident", "pid", "start_us", "action", "op": "do"|"undo"}`. The
daemon holds an exclusive `flock` on it for as long as it runs.

The replay code (read the journal, undo what is outstanding) lives in
`LoadmonKit`, because both the daemon and `loadmonctl recover` use it. It
needs only `kill`, `/usr/sbin/taskpolicy` and the start-time check.

Invariants, each with a test:

1. The action type is a two-case enum. The action and replay code contain
   no call that sends a signal other than `SIGSTOP` and `SIGCONT`, and no
   call that removes, truncates or writes a file other than the journal.
2. Before each do or undo: re-read the pid's start time and skip on
   mismatch.
3. Append the `do` line and `fsync` before acting. Append `undo` after
   undoing.
4. **Startup recovery runs first**, before the config or the database is
   opened: take the lock, replay the journal, remember which incidents had
   a suspend undone, truncate the journal. A daemon that fails later in
   startup has therefore already released everything. Once the database is
   open, set `suspend_used` on the remembered incidents and record an
   `undo` event on each; then re-apply `background` where section 12.1
   says it belongs.
5. On `SIGTERM` and `SIGINT` the first thing the daemon does is undo every
   outstanding suspend, then every background, then the rest of shutdown.
   It must finish within the supervisor's 10-second stop wait (fact F17).
6. `loadmonctl recover` performs the same replay without the daemon, for
   the case where the daemon cannot start. It refuses to run when it cannot
   take the lock (a daemon is alive). It leaves a marker line in the
   journal naming the incidents it resumed, which the daemon's next startup
   recovery reads for step 4.
7. `observe` and `notify` modes never write the journal.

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
- `/v1/samples` returns the stored 5-second system rows.
  `/v1/processes/{id}/samples` returns `{"step": 5|60|3600, "samples": [...]}`
  at the finest resolution that covers the requested range.
- `/v1/directories/problems` keeps its in-memory census. From phase 2 until
  phase 8, `/v1/directories/growth` answers with `window_seconds: 0` and the
  same empty shape it gives today when nothing is recorded, `/v1/directories`
  is an empty list, and `/v1/latest` has an empty `directories`. (Today the
  growth route is empty whenever the popover is closed, so Sentinel already
  handles this.) Phase 8 restores them.

`/health` stays one plain-text line under 512 bytes. The seven existing
fields keep their order and meaning (`writer` is always `user`); new fields
are appended as their phase lands:

```
ok cpu=51.3 gpu=0.0 net=0.0 disk=3.9 age=0s writer=user mem=64.2 schema=1 installed=2026-11-14T03:12:55Z rows=231 level=ok incidents=0 mode=observe
```

`mem`, `schema`, `installed`, `rows` arrive in phase 1; `level`,
`incidents`, `mode` in phase 4. `installed` is the modification time of the
running executable, read once at startup. `rows` is the number of rows in
the last fold's transaction; when no fold has committed for two fold
periods the first word is `stale`. `config=bad` or `owner_send=failing` is
appended while true.

### 13.3 Graph and status (for the app)

`GET /v1/graph?columns=320[&workload=<key>|&process=<id>]`
Columns on the existing log time axis (`TimeScale`), newest last.

```json
{"columns": 320, "newest_age": 5, "oldest_age": 604800,
 "series": {"cpu": [], "gpu": [], "net": [], "disk_io": [], "mem": [], "disk_used": []}}
```

A column with no data is `null`. With `workload` or `process` the series
are `cpu` (percent of all cores), `mem` (percent of RAM), `written` (MiB per
second) and `gpu`. The daemon keeps the system columns in memory and
updates them each tick.

`GET /v1/ui/status[?detail=1]`

```json
{"ts": 1794626000, "cpu": 51.3, "gpu": 0.0, "net": 0.0, "disk_io": 3.9, "mem": 64.2, "disk_used": 71.0,
 "level": "ok", "incidents_open": 0, "mode": "observe", "api": 2,
 "self": {"cpu_ns": 0, "written_bytes": 0, "resident_bytes": 0, "started": 1794620000},
 "disk": {"scanning": false, "walks": 1, "nodes": 0}}
```

`self` is the daemon's own cumulative usage; `loadmonctl selfcheck` uses it.

### 13.4 Pressure

`GET /v1/pressure`

```json
{"level": "busy", "cpu": {"state": "busy", "percent": 91.0},
 "memory": {"state": "ok", "percent": 64.2, "pressure": 1, "swap_bytes": 35548000000},
 "disk": {"state": "ok", "free_bytes": 312000000000, "hours_to_full": null,
          "fill_bytes_per_hour": -2100000000, "projection_seconds": 3600},
 "advice": "Defer heavy work if you can: CPU has been above 85% for 5 minutes."}
```

Agents may call this before starting heavy work. `fill_bytes_per_hour` is the
slope of the least-squares line through free space over the projection
window, positive when free space falls and negative when it rises; it is null
only when the samples span less than half the window. `hours_to_full` is
null whenever free space is not falling. Both come from the samples loaded
from `sys_5s` at start, so a restart does not blank them.

`GET /v1/health` gives the `/health` line's facts as JSON: `state` (`ok`,
`stale`, `empty`), `stale_reason`, `sample_age_seconds`, `last_write_at`,
`writer`, `pid`, `started`, `installed`, `schema`, `mode`, `level`,
`incidents_open`, `config_ok`, `config_error`, `owner_send_ok`, and `census`
(`scanning`, `measured_at`). `/health` stays as it is.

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
directories linked to it (section 16.5).

`GET /v1/workloads/{key}/series?from=<ts>&to=<ts>` returns
`{"step": 5|60|3600, "rows": [[ts, cpu_cores, mem_bytes, written_bytes, procs], ...]}`
at the finest stored resolution that covers the range.

`GET /v1/resolve?pid=<pid>` or `?thread=<t3 thread id>` returns
`{"workload": "<key>"}` or 404. For a pid the ledger has not seen yet, the
daemon probes that pid and its parent chain at once and attributes them
(the same code path as a tick), so a just-started caller resolves.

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
(🎯T7.2): `free_fell_bytes` (negative when free space rose) from the first
stored sample of the window to now, `written_bytes` summed over every
workload, and `unexplained_bytes`, the difference. Writes are logical
bytes and are not space, so the remainder is labelled rather than
assigned, and it is negative when writes exceed the fall.

### 13.6 Incidents

`GET /v1/incidents?state=open|all&workload=<key>&limit=100`
`GET /v1/incidents/{id}`

```json
{"id": 42, "workload": "t3:7506a10e-3d28-4a8b-9d57-e6599b2561d7", "rule": "orphan",
 "severity": "warn", "state": "notified", "driver": "agent",
 "opened": 1794626000, "resolved": null, "acked_until": null,
 "owner_told": false, "owner_delivered": false, "owner_delivered_at": null,
 "evidence": {"window": 600, "finding": "The thread has been idle for 25 min ...",
              "numbers": {"cpu_cores": 1.4, "mem_bytes": 6657199308, "driver_idle_seconds": 1500},
              "processes": [{"id": "<ProcessKey>", "pid": 5123, "name": "node", "cpu_cores": 1.1,
                             "mem_bytes": 2100000000, "written_bytes": 0, "cwd": "/Users/x/work/app"}]},
 "events": [{"ts": 1794626000, "kind": "opened", "detail": {}},
            {"ts": 1794626001, "kind": "notify", "detail": {"adapter": "t3", "dry_run": true}}],
 "actions": [{"pid": 5123, "name": "node", "action": "suspend", "outstanding": true}]}
```

`owner_told` means loadmon decided to tell the owner; in observe mode that
is a dry run. `owner_delivered` is true, and `owner_delivered_at` set, only
once an owner message really went through: an `owner` event with `dry_run`
false (a failed send is `send_failed`).

`POST /v1/incidents/{id}/ack` body `{"for_seconds": 1800, "reason": "..."}` (phase 5)
`POST /v1/incidents/{id}/escalate` body `{"reason": "..."}` (phase 5)
`POST /v1/incidents/{id}/resume` body `{}` (phase 6)
Each returns the incident object. `reason` is required, 1 to 500 characters
after cleaning (section 11.2).

### 13.7 Subtrees and disk

`GET /v1/subtrees?window=900&metric=cpu|mem|written&workload=<key>&threshold=0.02`
(section 15, phase 7).
`GET /v1/directories/trend?path=<abs path>&days=90` (section 16.4, phase 8).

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
  severity, state, driver, workload, opened, the finding, `owner_told` and
  `owner_delivered`.
- `disk`: state, free bytes, fill rate, hours to full, projection window,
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

## 14. `loadmonctl`

A thin client of the API on `127.0.0.1:18746` (`--addr` overrides).
Installed to `~/.local/bin` by `make supervise` from phase 4. Supports
`--version`, `--help`, `--help-agent`, and `--json` on every command.
Durations accept `s`, `m`, `h`.

| Command | Does | Exit status | Phase |
|---|---|---|---|
| `loadmonctl status` | health line, pressure, open incidents | 0 | 4 |
| `loadmonctl pressure` | `GET /v1/pressure` | 0 ok, 1 busy, 2 critical | 4 |
| `loadmonctl me` | resolves the caller's workload from its own pid, prints it | 0, or 3 when unresolved | 4 |
| `loadmonctl workloads [--window 15m] [--sort cpu]` | table of workloads | 0 | 4 |
| `loadmonctl workload <key> [--window 15m]` | one workload with its heaviest processes | 0, 3 unknown | 4 |
| `loadmonctl incidents [--all]` | table | 0 | 4 |
| `loadmonctl incident <id>` | one incident with evidence and events | 0, 3 unknown | 4 |
| `loadmonctl selfcheck [--minutes 10]` | measures the gates of section 19.4 from the API and prints pass or fail per gate | 0 pass, 1 fail | 4 (a first version in phase 1 lives in the test target) |
| `loadmonctl ack <id> --for 30m --reason TEXT` | ack | 0 | 5 |
| `loadmonctl escalate <id> --reason TEXT` | escalate to the owner | 0 | 5 |
| `loadmonctl resume <id>` | undo actions | 0 | 6 |
| `loadmonctl recover` | replay `actions.journal` without the daemon (section 12.4) | 0 | 6 |

Exit 4 when the daemon is unreachable. `--help-agent` explains, in under 40
lines, what an incident is, the three responses, and that Loadmon never
kills or deletes.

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
sorted by `value`, descending, ties by process id.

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
  `getattrlistbulk`, at utility QoS with `IOPOL_THROTTLE`.
- Budget: at most 150 MiB resident for the tree. Measure the directory
  count on the first walk and record it in section 21. If the budget is
  exceeded, raise the fold size until it fits and record the value.
- `--no-disk-walk` disables the tree; `--disk-root <dir>` builds it for
  one directory instead of the volume. Both are for development runs.

### 16.3 Keeping it current

- An FSEvents stream on the volume root, directory-level events (not file
  events), latency 10 seconds, started from the stored event id.
- Event paths arrive in the firmlinked form (`/Users/…`, fact R4). Map each
  to the tree's form before lookup: a path that does not start with the
  volume mount point gets it prefixed. Verify the mapping against a
  deliberate write before relying on it.
- Each mapped path joins a deduplicated queue. A worker re-lists that one
  directory (or re-walks its folded leaf), computes the new `own_bytes`,
  adds or removes child nodes, and propagates the delta to every ancestor.
- Limits: at most 200 directory re-lists per second; one directory at most
  once per 60 seconds; when more than 50,000 are pending, drop the queue
  and mark the smallest common ancestors dirty for a throttled subtree
  walk. An event flagged `MustScanSubDirs` does the same for its path.
- Persist on shutdown and once a day: the tree as one compressed blob, the
  last processed FSEvents id, and the volume's FSEvents UUID
  (`FSEventsCopyUUIDForDevice`). On start, load them and resume the stream
  from that id; no full walk. If the blob is missing or unreadable, the
  UUID changed, or the event id is no longer available, walk. Measure the
  blob size in phase 8 and record it; the budget is one save per day.
- A full reconciliation walk runs weekly, throttled, to correct drift.

```sql
CREATE TABLE disk_tree (
  volume      TEXT PRIMARY KEY,
  saved       INTEGER NOT NULL,
  event_id    INTEGER NOT NULL,
  volume_uuid TEXT    NOT NULL,
  payload     BLOB    NOT NULL      -- zlib-compressed tree
) WITHOUT ROWID;

CREATE TABLE dir_path (
  id   INTEGER PRIMARY KEY,
  path TEXT NOT NULL UNIQUE
);

CREATE TABLE dir_day (
  day     INTEGER NOT NULL,      -- days since the Unix epoch, UTC
  path_id INTEGER NOT NULL REFERENCES dir_path(id),
  bytes   INTEGER NOT NULL,
  PRIMARY KEY (day, path_id)
) WITHOUT ROWID;
```

### 16.4 Growth and trend

- **Growth.** Each propagated delta is also added to a per-node, per-minute
  map kept for 60 minutes. `/v1/directories/growth` is answered from it in
  its existing shape: `window_seconds` is the span actually covered, up to
  3,600; a node's `bytes` is its **net growth** over that span when
  positive, and nodes that shrank or did not change are omitted;
  `bytes_per_sec` is that divided by the span. It no longer depends on
  `fs_usage` or an open popover (🎯T1.4.2).
- **Trend.** Once a day store `dir_day` rows for: every node of at least
  1 GiB, the 500 largest nodes, and the 100 nodes with the largest absolute
  change since the previous day. Budget: at most 100 KiB per day.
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
above; `none` when there is no candidate.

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

Phase 7 (new views):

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
  "mode": "observe",
  "scope": {"only": [], "exempt": []},
  "attribution": {
    "agent_executables": ["claude", "codex", "grok"],
    "transparent_parents": ["supervisord"]
  },
  "rules": {
    "grace_seconds": 600,
    "clear_after_seconds": 300,
    "cooldown_seconds": 3600,
    "cpu_busy_percent": 85,
    "cpu_busy_seconds": 300,
    "disk_low_gib": 60,
    "disk_critical_gib": 25,
    "orphan": {"idle_seconds": 600, "min_cores": 0.25, "min_gib": 2},
    "cpu_contention": {"share": 0.5},
    "cpu_runaway": {"cores": 2, "seconds": 7200},
    "mem_pressure": {"min_ram_share": 0.10},
    "mem_growth": {"rise_gib": 8, "seconds": 1800, "min_gib": 16},
    "disk_writer": {"share": 0.5, "min_gib": 1, "written_gib": 20, "free_drop_gib": 10, "seconds": 3600},
    "unattributed_seconds": 900
  },
  "notify": {
    "t3_path": "~/.t3/bin/t3",
    "blurter_path": "/opt/homebrew/bin/blurter",
    "commands": {},
    "per_workload_per_day": 6,
    "per_hour": 20,
    "owner_info_per_hour": 10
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
  "actions": {
    "never_touch": ["loginwindow", "Dock", "Finder", "WindowServer", "SystemUIServer", "ControlCenter",
                    "Terminal", "iTerm2", "Ghostty", "tmux", "sshd", "launchd", "supervisord"],
    "suspend_after_seconds": 120,
    "suspend_max_seconds": 3600
  },
  "timing": {"tick_seconds": 5, "fold_seconds": 60},
  "dev": {"force_memory_state": null, "force_disk_state": null}
}
```

`timing` and `dev` are honoured only in a development run. `dev` forces a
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
and 5-second folds, and `scope.only` as in section 9.4. `t3_path` and
`blurter_path` point at a stub that appends its argv and stdin to a file;
for `thread show --json` the stub prints
`{"thread":{"status":"idle","activeRunId":null,"archived":false,"settled":false,"title":"journey","link":""}}`.
Each journey names its rule and thresholds in its config.

1. **Detect and resolve** (phase 4). `cpu_runaway` at 0.5 cores for 20
   seconds (on a host already at 100% the burner gets about one core). Start `loadmon-burn --cpu 4` stamped
   `T3CODE_THREAD_ID=00000000-0000-4000-8000-000000000001`. An incident for
   that workload appears on `GET /v1/incidents`. Stop the burner; the
   incident becomes `resolved`.
2. **Observe sends nothing** (phase 4). Same, mode `observe`. The stubs
   receive nothing and `notify.log` has the would-be notice.
3. **Notify, ack, remind** (phase 5). Mode `notify`, `grace` 15 seconds.
   The stub receives exactly one notice containing the workload key, the
   incident id and the three commands. `loadmonctl ack` stops the reminder.
   In a second run without an ack the stub receives exactly one reminder,
   then the owner stub receives one escalation. Run 60 seconds longer to
   prove no third driver message. (The per-workload and overall caps are
   proved by unit tests.)
4. **Suspend and resume** (phase 6). Mode `act`;
   `dev.force_memory_state` is `"critical"`; `mem_pressure.min_ram_share`
   is 0.001; `notify.commands.test` is the stub, so the driver is an agent.
   Start `loadmon-burn --setsid --mem 256 --children 2 --child-seconds 600`
   stamped `LOADMON_OWNER=test:j4`; the burner is the anchor. The children's
   state becomes stopped (`ps -o state` shows `T`); the anchor's does not;
   the stub receives the notice and one actions message per action type.
   `loadmonctl resume` continues the children and the incident does not
   suspend again. Then three more runs, each from a fresh start: send the
   daemon `SIGTERM` while suspended, and the children continue; `SIGKILL`
   the daemon and start it again, and the children continue and
   `suspend_used` is set; `SIGKILL` the daemon and run `loadmonctl recover`,
   and the children continue.
5. **Disk** (phase 8). `--disk-root` on a temporary directory. Write 2 GiB
   under it; within 2 minutes `/v1/directories/growth` includes that
   directory. Restart the daemon; `/v1/ui/status` shows `disk.walks`
   unchanged at 1 and the tree still answers.

Journeys use the real kernel, the real daemon binary and the real API. Only
the outbound commands are stubs; the real T3 delivery is gate G3.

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

Whether an agent acts sensibly on the message, and whether the thresholds
are right for this owner. The observe-mode week (gate G2) is the evidence
for both; review `notify.log` with the owner before `notify` mode.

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

Sections 9 and 10 (the state machine, including ack and escalate as pure
functions), the GET routes of 13.4 and 13.6, and the `loadmonctl` commands
marked phase 4. The daemon refuses any mode but `observe` in this phase.
T3 driver-state polling is live (it is read-only). Journeys 1 and 2.

### 20.5 Phase 5: notification (🎯T2.5)

Section 11, the caps, the two POST routes and `loadmonctl ack` and
`escalate`. Journey 3.

**Gate G2.** A week of `observe` log, reviewed with the owner; tune
thresholds from it.
**Gate G3.** With the owner's go-ahead, one real `t3 thread send` into a
scratch thread created for the purpose, to confirm delivery and see what
the agent does with the message. Then the owner sets `mode` to `notify`.

### 20.6 Phase 6: actions (🎯T2.6)

Section 12, `POST …/resume`, `loadmonctl resume` and `recover`. First
verify that `taskpolicy -b -p` changes another process of the same user
and that `-B -p` reverses it, and measure the effect; if it does not work,
drop `background` and record that in section 21. Journey 4.

**Gate G4.** Only the owner sets `mode` to `act`.

### 20.7 Phase 7: views (🎯T2.7)

Section 15, `/v1/subtrees`, section 17 phase 7 list. Reconcile 🎯T1.1,
🎯T1.1.1 and 🎯T1.1.2.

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

## 22. Owner gates

| Gate | Step | Why it is the owner's |
|---|---|---|
| G1 | Decide whether attribution coverage is good enough | It decides whether to continue |
| G2 | Review a week of observe-mode messages | Thresholds are a preference |
| G3 | First real message into a T3 thread; set `mode` to `notify` | It starts agent turns and spends tokens |
| G4 | Set `mode` to `act` | It lets Loadmon stop processes |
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
5. Whether FSEvents can resume from a stored event id after a long stop on
   this volume; the fallback is a walk.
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
  `quiet` entry on `/v1/profiles` and a `"quiet": true` line in `notify.log`
  when it begins;
- above: the finding stands, and its text says by how much;
- within, but under the floor: the finding stands, and says the profile
  does not apply.

`orphan` and `mem_pressure` are never quieted. A quieted burst counts as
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
