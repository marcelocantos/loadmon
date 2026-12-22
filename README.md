# Loadmon

Menu-bar monitor for CPU, GPU, network, disk I/O, memory and disk space. The status item is six meters: CPU, GPU, memory in use, network, disk I/O, and storage. Disk I/O and storage are wider and split the same way: the internal drive on the left and, on the right, the external one (faded when none is mounted). For disk I/O the right half is the busy share of all physical external drives together (`external_disk_io`, null when no external drive is measured, which fades the half); for storage it is the fullest external volume other than a Time Machine one. The popover's live **External Storage** is that same volume, named as the tooltip names it. The history graph cannot store that volume figure, so its external line is the whole drive, labelled **External drive (all volumes)**. Clicking the status item opens a popover, not a window.

Two programs make it up. `loadmon-api` is the daemon: it runs under launchd as the user (LaunchAgent `com.marcelocantos.loadmon`), samples the machine and every process every five seconds, keeps the history in `~/Library/Application Support/Loadmon/loadmon.sqlite`, and serves a loopback API on `127.0.0.1:18746`. `Loadmon` is the menu-bar app; every figure it shows comes from that API. If the daemon is not answering, the meters show a slash. The design and the plan for the rest of it are in [docs/design.md](docs/design.md).

The graph's vertical axis is 0–100%. The horizontal axis is logarithmic in age: the right edge is 5 seconds ago and the left edge is 7 days ago, a little over five orders of magnitude. CPU, network, and disk I/O are counter deltas over the five-second step. GPU device utilization is a gauge, so it is read once a second and the five readings are averaged. Memory is the share of RAM in use (anonymous, wired and compressed pages). Disk used is the share of the home volume's space that is taken. Click a legend entry to hide or show that series. Moving the pointer over a graph draws a vertical line with how long ago that point is and the time it was (the weekday too, once it is another day).

## What 100% means

- **CPU** — fraction of host CPU time that is not idle, across every core.
- **GPU** — Apple GPU `Device Utilization %`.
- **Network** — bytes on the default-route interface against its current link rate. Wi-Fi is treated as half duplex (`in + out`). The legend shows the rate in MB/s, because a quiet link is a small percent of a multi-gigabit PHY.
- **Disk** — the menu-bar meter shows internal drive activity. The popover's shared graph has an orange line for the internal drive and a brown line for all external physical drives combined. Both show command service time capped at 100%. The popover also shows the internal transfer rate in MB/s.
- **Mem** — RAM in use, against all of RAM. The daemon also records the kernel's memory-pressure level and swap in use.
- **Storage Int** — used capacity on mounted internal physical storage. Each APFS container's shared free space is counted once. Space still writable within a volume's reservation counts as free. Older readings based on allocated capacity are blank.
- **External Storage** — live fullness of the fullest mounted external volume other than a Time Machine one, the same figure as the menu bar. **External drive (all volumes)** is the history blend of every mounted external volume, backup included, so it can read well short of full while one volume is out of space.

## Process score

To identify jobs started by a queue or supervisor, set `attribution.orchestrators`
in the daemon's `config.json`. For Pueue, use `{"pueued": "pueue"}` for that
mapping. The process tree shows each job as a separate `[pueue]` branch. A
recognised `T3CODE_THREAD_ID`, `CLAUDE_CODE_SESSION_ID`, or `LOADMON_OWNER`
stamp in the job root's readable environment charges that initiator's workload.
Jobs without a readable stamp get their own workload for the lifetime of the
job's root process, stored as `job:<tag>:<pid>-<start>` (rule 9).

CoreSimulator workloads appear in Culprits by device, with a stable `sim:<udid>`
key. Loadmon assigns the simulator bootstrap and its descendants to that device.
When Spyder integration is enabled, a current Spyder lease adds the owner to the
Culprits row and the workload API. The lease is context for the device's load.

Each running Android emulator is its own `emu:<avd>` workload (kind `emulator`),
found from `-avd <name>` in the qemu process's arguments, instead of part of the
service that spawned it. When Spyder's lease for a device names a requester, the
Culprits row of the workload that asked (its T3 thread, else the workload of the
requesting process) counts the device's CPU and memory and lists the device; with
no lease, no requester or an older Spyder, the device stays its own row.

Processes are sorted by

```
sqrt(cpu² + gpu² + net²) / sqrt(3)
```

with each term already a percent of machine capacity. A process saturated on all three scores 100. A process saturated on one scores about 57.7, which still ranks above a process at 40 on all three. In the process tree, that score is cumulative: the process plus every process it started.

The daemon measures CPU, memory, disk I/O and GPU for every process the user owns. Other users' and root processes are listed too, and are measured when you opt into **System-Wide Monitoring** from the badge next to **Loadmon** in the popover header (or the menu-bar right-click menu). That registers the bundled, read-only `loadmond` helper (`com.marcelocantos.loadmon.probe`) persistently through macOS Login Items & Extensions; disabling it stops and unregisters the helper. A process's CPU includes the CPU of children too short-lived to sample, credited when the process reaps them. Per-process network uses `nettop`, which runs only while the popover is open.

## Workloads

Every process belongs to one workload: whatever drives it. The daemon reads three environment variables, and nothing else, from each process at first sight. In order:

1. `LOADMON_OWNER=<kind>:<id>` names an owner any tool can set (`owner:<kind>:<id>`).
2. `T3CODE_THREAD_ID`, which T3 Code puts on everything a thread starts (`t3:<thread>`).
3. `CLAUDE_CODE_SESSION_ID` for a Claude Code session outside T3 (`claude:<session>`).
4. A `claude`, `codex` or `grok` process started some other way is its own workload (`agent:<name>:<pid>-<start>`).
5. Otherwise a process belongs to its parent's workload, recorded when it was first seen, so a dev server keeps its owner after its shell exits. A process started by supervisord is its own workload, not its parent's. A launchd job has pid 1 as its parent and is its own responsible process, so it is its own workload too.
6. Failing that, to the process macOS holds responsible for it, then to the app bundle it runs from (`app:<name>`), then to its program name (`svc:<name>`).
7. A job started by a configured orchestrator with no readable stamp is `job:<tag>:<pid>-<start>` (rule 9). Its descendants inherit that workload.

`/v1/coverage` says how much of the machine's CPU, memory and writes those rules account for.

## Incidents

Sleep pauses incident timers. An unreadable workload keeps its last incident state until there is another observation. When a reading arrives late, Loadmon checks the entire measured write or CPU total as well as the usual rolling window. If the total triggers a finding, the incident gives the awake interval and explains that the exact timing is unknown.

Each minute the daemon checks every workload against six rules: an orphan (its agent is idle or gone but its processes still use CPU or memory), CPU contention, a CPU runaway, memory pressure, memory growth, and a disk writer while the disk is low. `memory` is checked on every sample, not at the minute: one process (or one workload's processes together) past half of physical memory, memory pressure of level 2, or swap growing by 4 GiB opens an incident naming the heaviest process and storing that process's arguments. `mem_runaway` is also checked on every sample: a process that holds 32 GiB for 10 minutes, or 48 GiB at once, is critical, except names on `vm_names`. A process whose floor has left its name's baseline, and whose rolling-minimum trend on a 5 min to 64 h window projects the 32 GiB line inside four times that window, is a warning, and critical inside one window. Hourly windows ignore the process's first hour, and a window counts only when its recent half is still rising. Once open, that incident stays while the rise is still significant. The incident names the process, its footprint, its growth rate, the projected time until memory is full, and whether to restart, update or stop it. `unattributed` fires when the machine stays busy and no workload explains it. A rule that fires opens an incident, which resolves once its rule has been clear for five minutes or the workload ends. A disk-writer finding also names up to three directories that grew in the last hour and are linked to the workload, each with its confidence: `direct` when one of its processes holds a file open for writing there, `cwd` when a process's working directory (or the repository holding it) contains the directory and no other such workload wrote more.

Loadmon only publishes incidents. It messages no one, and never kills a process or deletes a file. Sentinel is the first-line responder: it decides who is told and what is done. When an incident opens, changes severity or closes, or the disk level changes, Loadmon runs `sen event --source loadmon --kind <kind> --id <id>` as a hint, with a 2-second timeout and no retry; Sentinel then reads the facts from `/v1/overview`. A reopen is `incident.opened` unless `hints.distinct_reopen` is set, in which case the kind is `incident.reopened`. `sen_path` in `config.json` in the data directory names the binary (default `~/.local/bin/sen`); the file also holds the thresholds (docs/design.md section 18 lists them). `/v1/incidents/{id}` includes `last_hinted` (`severity`, `numbers`, `ts`) from the last hint sent for that id.

Projects that routinely run heavy (several editors, build services and Gradle at once) get a profile. A workload's project is the git repository its processes work in; every thread and worktree of one repository shares it. Loadmon learns each project's runs: peak writes, cores and memory, run length, and the size its tree keeps afterwards. Once a project has three runs, a burst within 1.25 times its usual peak opens no incident. A run that leaves more on disk than the project usually keeps, or a project that grows after run after run, opens a `disk_retained` incident for the owner. Below 60 GiB free, profiles quiet nothing. The first profiles are rebuilt from stored history; `loadmonctl profiles` shows them.

Space a project keeps outside its tree counts too. A spec at `~/.config/loadmon/locations.json` names tool locations (Go's caches, DerivedData, Gradle, Unity and more are built in) and each project's own folders outside its repository. A project's own locations are counted in its size. A shared location that grows 10 GiB past its low point opens a `disk_retained` incident naming the projects that ran meanwhile and how to clean it. Simulators, emulators and runtimes come from spyder's inventory. Loadmon also records where runs write outside their trees (from FSEvents and processes' open files) so a curator can extend the spec; `docs/curator.md` is the brief, and `loadmonctl locations --candidates` shows the evidence.

`loadmonctl` is the command-line client, installed to `~/.local/bin` by `make supervise`: `status`, `pressure` (exit 0 ok, 1 busy, 2 critical), `me`, `workloads`, `workload <key>`, `culprits`, `incidents`, `incident <id>`, `profiles [--project PATH]`, `locations [--candidates]`, `peers` and `selfcheck`. `--host PEER` asks another Mac's daemon instead (see below). `loadmonctl --help-agent` explains incidents to an agent.

## Local machine-health replica

The Loadmon LaunchAgent publishes a bounded sqlpipe projection alongside the
HTTP API. The Unix socket is `health-pipe/state.sock` under the Loadmon data
directory. That directory also holds a separate `state.sqlite` owned by
Loadmon. Subscribers get an opaque host identifier, CPU, memory and volume
capacity, the latest observation, the most recent 120 observations and up
to 64 open plus 64 recently resolved incidents. Incident rows contain only
IDs, rule, severity, state and dates.

Use `sample.observed_at` (Unix seconds) and `capacity.tick_seconds` to judge
freshness. An observation older than three ticks is stale. Missing CPU,
memory or volume measurements are NULL and make that observation incomplete.
A subscriber may keep reading the last observation through a disconnect.
Development daemons publish only when started with `--health-pipe`.

## Another Mac's load

The popover can show another Mac's own load: its graph, history and Culprits, against its own cores and memory. Nothing is pooled with this Mac or copied into this Mac's store. Add the other Mac, which runs its own loadmon, to `peers` in `config.json`:

```json
"peers": [{"name": "Monkey Man", "ssh": "monkey-man.local"}]
```

The daemon keeps an `ssh -N -L` forward to that Mac's loopback API (batch mode, so the SSH key must already work), restarting it after 5 s and backing off to 5 minutes. A picker in the popover header then switches between "This Mac" and each peer; the menu-bar meters stay this Mac's. `GET /v1/peers` lists each peer's state and forwarded port, and `loadmonctl --host <peer> <command>` asks that Mac (`selfcheck` and `me` refuse it).

## Network

The Network tab groups sightings by device as addresses change. Loadmon’s hardened daemon holds the router sign-in. See [setup and recovery](docs/network.md) for supported equipment and privacy details.

## Process history

Every process gets an identity from its pid and its kernel start time, shown as a UUID. A reused pid starts a new history. Selecting a row adds that process's graph (CPU, GPU and memory) under the system graph. Select the same row again to remove it. The small graph on the row is the last hour.

The daemon keeps the last hour of every active process in memory, at five seconds. Each minute it writes one row for every process that was notable in that minute: 100 ms of CPU, 1 MiB of disk or network, or at least 64 MiB of memory that moved 10%. Minute rows are kept eight days and hourly rows ninety. The system series are five-second rows for eight days, minute rows for sixty days and hourly rows for good.

## Popover lists

Under the graph, the first tab is **Culprits**: what is straining the machine, and which workloads do it. Beside the window selector (1, 5, 10 or 60 minutes), each strained resource appears as a compact alert chip (CPU when most cores are busy or runnable threads queue two deep per core; memory under pressure; the disk when it is busy most of the time). Below, every workload is ranked, heaviest first, with resource badges for the strained resources it drives and its cores, memory and bytes written over the chosen window. A workload's rank is its largest share of a resource, weighted by how strained that resource is, so under memory pressure a large idle app ranks above a small busy one. A T3 thread is listed under its own title, with a button that opens the thread in T3 Code; the title comes from T3's own files. Click a row for its heaviest processes and where they run.

**Processes** and **Disk use** are the older trees, on their own tabs. Neither is fetched until its tab is opened.

Processes is the parent-child tree. The number on a row is that process plus the processes it started, and the heaviest row is first among its siblings. The list opens on the top level only. Opening a row loads the next level, and a row that would sit above a heavier score later in the tree is one `other…` row. Clicking that loads those processes. Selecting a row adds its graph under the system graph, and selecting it again removes that graph. The small graph on the row is that process's own history.

Disk use is stored space on the home volume. A folder's number includes everything inside it, and the largest folder is first among its siblings. A level stops once the listed folders cover 60% of that folder, and a folder whose largest child holds at least 95% of its bytes is shown as that child. The daemon walks the live home volume about once a day and again when the disk level gets worse. It saves the completed tree and checkpoints an active walk about every 30 seconds. After a restart it serves the cached tree and resumes any checkpointed walk from its saved position. Until the first walk finishes, the tab says the census is still running.

Between walks the daemon keeps the tree current itself, without root and whether or not the popover is open. An FSEvents stream on the volume names each directory that changed; the daemon re-lists that directory (at most 200 a second, each at most once a minute, and a costly one less often) and carries the change up the tree. Each of its two worker threads keeps under 5% of a core. Subtrees under 16 MiB and 2,000 entries are kept as one entry and re-walked whole when touched. Every change is also kept per directory for an hour, which is what `/v1/directories/growth` reports. The tree is saved on shutdown and once a day with the last FSEvents event applied, so a restart replays what changed while it was down instead of walking the volume again. Once a day the sizes of the largest and most changed directories are stored for `/v1/directories/trend`.

At startup, the daemon requests access to protected folders and mounted volumes concurrently. macOS controls when the permission dialogs appear.

## Local API

`loadmon-api` is the daemon. launchd keeps it up, and it serves `127.0.0.1:18746`. It samples the machine and every process the user can read every five seconds, and it is the only writer of `~/Library/Application Support/Loadmon/loadmon.sqlite`. Each process has CPU (its own, and the CPU of children too short-lived to sample, credited when it reaps them), memory footprint, disk bytes read and written, GPU time, and network bytes while the popover is open. The machine adds memory used, memory pressure, swap and free disk space. Five-second system rows are kept eight days; minute rows sixty days for the system and eight days per process; hourly rows longer. System ticks and completed workload folds are appended to checksummed capture files and indexed independently in SQLite. After a daemon restart, Loadmon replays complete captures. The open workload minute is accumulated in memory. Processes are listed through libproc, not `sysctl kern.proc.all`, which waits on any process stuck mid-exec; a tick waits at most two seconds for its process reads, keeps sampling the machine if they hang, and reports the block as `process_list` on `/v1/health` and `/v1/pressure`. Whether a T3 thread is running is read from T3 Code's own state database (`t3_state` in `config.json`, default `~/.t3/userdata`); the daemon never runs `t3`. The design is [docs/design.md](docs/design.md).

The older root helper `loadmond` and its `metrics.sqlite` are no longer read. If the helper is still installed, it can be removed (see "Removing the old root helper" below).

Run a development build beside the installed one with `--data-dir` and another port, for example `.build/release/loadmon-api --addr 127.0.0.1:18747 --data-dir /tmp/loadmon-dev --no-disk-walk`. Never point a second daemon at the live data directory.

Every request must carry `Host: 127.0.0.1:<port>` or `localhost:<port>`. A POST must also send `Content-Type: application/json` and `X-Loadmon: 1`, no `Origin`, and at most 4 KiB of body. The server sends no CORS headers.

| Method | Path | Body |
| --- | --- | --- |
| GET | `/health` | One plain-text line: `ok`, `stale` or `empty`, then the latest CPU, GPU, network and disk percentages, the age of the sample, `writer=user`, memory used, the schema version, when the running binary was installed, the rows written by the last write, the pressure level and the number of open incidents. `config=bad` is appended while `config.json` is invalid. `stale` means a capture or indexing failure, no sample for fifteen seconds, or no database write for ten minutes. |
| GET | `/v1` | The route list. |
| GET | `/v1/latest` | Latest system sample, process ranking, and directory ranking. |
| GET | `/v1/samples?from=&to=&limit=` | System samples with `from < ts <= to`, in Unix seconds. The default window is the last hour. `limit` defaults to 720 and stops at 4096. Rows are oldest first. `next_from` is set when more rows remain; pass it back as `from`. |
| GET | `/v1/containers` | Local Docker inventory and recent resource stats, with full container IDs and a snapshot timestamp when available. Each container has `owner` (the workload key that started it, or `null`) and `owner_source` (how that was found: `label`, `mount` or `launch`, or `null`). The owner is stored by container id in `docker-owners.json` in the data directory and survives a restart. |
| GET | `/v1/processes` | Current process tree, flattened. `cpu`, `gpu`, `net`, and `score` include descendants. `own_cpu`, `own_gpu`, and `own_net` are that process alone. Children are indented by `depth` and kept, largest first, until they cover 60% of the level. |
| GET | `/v1/processes/tree?cutoff=&depth=&limit=&pid=&hidden=` | The same tree, nested. `cutoff` defaults to `0.6`. `depth=1` returns that level only: each node has an empty `children` and `omitted` equal to how many children it has. `pid` asks for that process's children. A child that would sit above a heavier row later in the tree is left out of the default reply and counted in the top-level `omitted`; `hidden=1` returns those instead. Absent `depth` and `pid` return the full cutoff tree. `measure` is `process_subtree`. |
| GET | `/v1/processes/{id}` | That process's life, and its own current demand if it is stored. This is the process alone, not its children. |
| GET | `/v1/processes/{id}/samples` | That process alone. `step` is 5 for the last hour, 60 for minute rows (eight days) and 3600 beyond. Each sample has `cpu` (percent of all cores, including reaped children), `gpu`, `mem_bytes` and `written_bytes`. A process is stored only for minutes in which it was notable: 100 ms of CPU, 1 MiB of disk or network, or at least 64 MiB of memory that moved 10%. |
| GET | `/v1/graph?columns=&process=&history=` | Series on the log time axis, oldest column first. Disk I/O uses `disk_io` and `external_disk_io`. Storage uses `internal_disk_used` and `external_disk_used`. The legacy `disk_used` series reports occupancy on the home volume. A column with no measurement is `null`. With `process=<id>`, the series describe that process alone. Use `history=hour` to limit the process graph to its in-memory last hour. |
| GET | `/v1/ui/status?detail=` | The meters for the menu bar, whether `root_probe` is connected, and the daemon's own CPU, writes, memory and database size. `detail=1` keeps per-process network sampling running for ten seconds. |
| GET | `/v1/lives?limit=` | Stored process lives, newest start first. `limit` defaults to 100 and stops at 1000. |
| GET | `/v1/culprits?window=&limit=&at=` | What is straining the machine over the window (seconds, default 900, at most 3600) and which workloads do it: `machine` (cores in use, load average, memory, swap, disk busy for the internal drive as `disk_busy_percent` and for all external drives combined as `external_disk_busy_percent`), `findings` (one per strained resource, with the workloads behind it; disk has one per strained drive group, marked by `disk_group`) and `workloads` ranked heaviest first, each with its shares, the findings that name it, its T3 thread title and link, and its five heaviest processes. A workload that started Docker containers also carries them in `containers` (id, name, cores, `mem_bytes`, `source`), and their CPU and memory are counted in its own figures instead of the container runtime's; a container with no known owner stays its own `container:<id>` row. A workload that leased simulators or emulators through Spyder likewise carries them in `devices` (`key`, `name`, cores, `mem_bytes`, `source` of `lease_thread` or `lease_pid`), their load is moved off their own `sim:<udid>` or `emu:<avd>` rows (read from current leases, so not for `at`), and a device with no requester stays its own row. `at` is a unix time and the window is ignored. Within the last hour the reply is the one five-second sample nearest it (`"resolution": "5s"`). Older, up to 7 days back, it is the stored minute that contains it, from the minute rows (`"resolution": "minute"`; processes are not `live`, and containers and devices are not folded). A moment with no stored rows, or older than 7 days, is a 404 `no stored rows`. Load average is omitted for a sample, and swap too within the hour. |
| GET | `/v1/subtrees?window=&metric=&workload=&threshold=&limit=` | Heavy process subtrees over the window (seconds, default 900, at most 3600). `metric` is `cpu` (own plus reaped CPU-seconds, the default), `mem` (highest footprint; `total_is` is `upper_bound`) or `written` (bytes). A process is reported when its own total plus the children that were not reported reaches `threshold` (default 0.02) of the window total. What reaches the top unreported is one `other` row. Rows are heaviest first, and equal totals stay in process-id order. `workload` limits the input to one workload. `limit` (default 50, at most 200) folds further named rows into `other`. |
| GET | `/v1/workloads?window=&sort=&limit=` | Workloads with their totals over the window (seconds, default 900): `cpu_cores`, `cpu_peak_cores`, `mem_bytes` (highest), `read_bytes`, `written_bytes`, `net_bytes`, `gpu_cores`, `procs`. `sort` is `cpu`, `mem`, `written`, `net` or `gpu`. Up to an hour comes from memory; longer windows read minute rows. `system` and `unobserved` give the machine's CPU and the part no measured process accounts for. |
| GET | `/v1/workloads/{key}?window=` | One workload, with its heaviest processes over the window (up to an hour): pid, name, working directory, CPU including reaped children, memory and writes. |
| GET | `/v1/workloads/{key}/series?from=&to=` | One workload over time: `[ts, cpu_cores, mem_bytes, written_bytes, procs]` rows, five-second for the last hour, minute rows to sixty days, hourly beyond. |
| GET | `/v1/resolve?pid=` or `?thread=` | The workload a process (or a T3 thread id) belongs to. A pid the daemon has not sampled yet is attributed on the spot. |
| GET | `/v1/coverage?window=` | For CPU, memory and writes, the share of the machine that belongs to workloads of each attribution rule, the unobserved share, and `agent_share_of_measured`. |
| GET | `/v1/pressure` | The machine's CPU, memory and disk state (with free space, its fill rate in bytes per hour and hours to full), the overall `level` (`ok`, `busy`, `critical`), one line of advice, and `process_list` as on `/v1/health`. Agents may check it before heavy work. |
| GET | `/v1/peers` | The other Macs in `peers`: each one's `id`, `name`, `ssh` host, `remote_port`, `local_port` and `state` (`up`, `connecting` or `down`, with ssh's last `error` and `retry_at` when down). Send `Host: 127.0.0.1:<remote_port>` to the local port to reach that Mac's own API. |
| GET | `/v1/overview?window=` | One bounded reply (under 64 KiB) for a host watcher: health, pressure, top workloads with free-space accounting (the fall, what workloads wrote, the measured change in swap allocation, and what is left unexplained), open incidents, locations, spyder, project alerts, a census excerpt by size, and coverage. Each section carries its own `unavailable` reason. |
| GET | `/v1/paths/in-use?path=DIR` | Live processes whose working directory (read now) or executable lies under DIR, to check before deleting a tree. Not open files or mapped libraries. |
| GET | `/v1/health` | The `/health` line as JSON: state and stale reason, `root_probe` connection state, config status, hints sent to and dropped for Sentinel, schema, install time, the census state, and `process_list`: whether the kernel's process list is blocked now, since when, and the blocks that ended. `last_late_sample` retains the latest process sweep spanning more awake time than a fold or a counter rule’s window. It reports the observation date, awake seconds, measured CPU seconds and writes, and the leading workloads for CPU, writes and observed memory. It is null until the first such sweep since launch. When a counter total exceeds its rule’s window threshold and meets the other conditions, `/v1/incidents` names the workload, the measured amount and the full awake interval. The observation date marks when Loadmon learned the total. The exact timing within that interval is unknown. |
| GET | `/v1/incidents?state=open\|all&workload=&limit=` | Incidents, newest first: rule, severity, state (`open` or `resolved`), timestamps and evidence. |
| GET | `/v1/incidents/{id}` | One incident with its evidence (the finding, its numbers and the five heaviest processes) and its events. A `memory` incident also includes the offending process's arguments (`argv`). |
| GET | `/v1/profiles?project=` | Each project's envelope and limits, latest runs, run in progress, last measured size and any retained-space alert, plus the findings a profile keeps quiet now and the latest to go quiet. |
| GET | `/v1/profiles/seed` | Recomputes the seed runs from the stored rows and says whether they match the stored ones. |
| GET | `/v1/locations` | The location spec and its error, each location's resolved paths, size, low point and alert, the ignores, and spyder's inventory summary and alerts. |
| GET | `/v1/locations/candidates?project=&all=1` | Directories outside any project that runs write to, with their evidence and the entry that covers each. |
| GET | `/v1/directories` | Reserved; an empty list. Use `/v1/directories/growth`. |
| GET | `/v1/directories/problems?cutoff=&depth=&path=&hidden=` | Trees that hold the bytes on disk. At each directory, children are ordered by stored subtree bytes and kept until they cover `cutoff` of that level. `cutoff` defaults to `0.6`. `depth=1` is that directory alone, with `child_count` and no children. `depth=2` adds its children and not theirs. `path` selects the directory; without `depth` that is the directory plus one level of children. `hidden=1` returns the children that sit above a heavier directory. `measure` is `directory_bytes` (allocated file bytes). `bytes_per_sec` on a node is recent I/O under that tree. `measured` is false until the server has finished a census. `scanning` is true while a walk is in progress. `partial` means some directories could not be read. Absent `depth` and `path` returns the whole cutoff tree. Below the root, a row whose largest child holds at least 95% of its bytes is replaced by that child (repeatedly), with the child's real path and bytes; a `path` query is never collapsed and answers for any directory the disk tree holds, even one the cut left out. `child_count` is the directory's real number of child directories, before the cut. `measured_at` is when the last walk finished; `updated_at` is when the tree, kept current from FSEvents, was last published (about once a minute). |
| GET | `/v1/directories/growth?cutoff=` | Net growth by directory over the last hour (`window_seconds` is the span covered, up to 3600, starting when the daemon's tree started). Each directory's own net change over the window is counted, and a node's `bytes` is the sum over the directories under it that grew; a directory that shrank or did not change counts nothing, so a tree deleted beside a growing one does not hide it, and one written and deleted within the hour nets to nothing. The same cumulative cut and 95% collapse as the problems tree. It does not depend on the popover or the root helper. `measure` stays `directory_io_bytes` for existing readers. |
| GET | `/v1/directories/trend?path=&days=` | `{"path", "days": [[day, bytes], ...]}`: the daily sizes of the nearest stored ancestor-or-self of `path`, `day` counted in days since 1970 UTC. `days` defaults to 90. Stored each day: every directory of at least 1 GiB, the 500 largest, and the 100 that changed most, at most 1,500. 404 when nothing above the path is stored. |
| GET | `/v1/directories/tree` | The disk tree itself: node count, bytes, whether it was restored at start, when it was built and saved, the FSEvents id it has applied, and what keeping it current has cost (`events`, `relists`, `walks`, `overflows`, `callback_cpu_ms`, `worker_cpu_ms`). |

```
make supervise
```

builds the release binary, installs it to `~/.local/bin`, renders the LaunchAgent `com.marcelocantos.loadmon` into `~/Library/LaunchAgents`, and (re)loads it. `launchctl kickstart -k gui/$(id -u)/com.marcelocantos.loadmon` restarts it, `launchctl print gui/$(id -u)/com.marcelocantos.loadmon` shows its state, and it logs to `~/.local/var/log/loadmon.log`. Quit the menu bar app from the popover, or control-click the meters. The API keeps running.

Sentinel probes `GET /health` for ports listed in `~/.local/share/sen/health-ports.txt`, one port per line, and keeps 512 bytes of the body. `18746` is that line.

## Install with Homebrew

On Apple silicon, install the signed app and daemons from the Homebrew tap.

```sh
brew install marcelocantos/tap/loadmon
brew services start loadmon
open "$(brew --prefix loadmon)/Loadmon.app"
```

If you already run the Loadmon LaunchAgent installed by `make supervise`,
keep using that agent or stop it before starting the Homebrew service.
Both listen on the same loopback port and use the same data directory.
The formula also installs the optional `loadmond` binary.

## Docker containers

Run `loadmonctl containers` or `loadmonctl --json containers` to inspect
running containers on the local Docker Engine, including OrbStack.
The daemon reads the first reachable Unix socket from the system Docker
socket, OrbStack's per-user socket, and Docker Desktop's per-user socket.
The daemon detects a running engine automatically and refreshes its snapshot
every ten seconds, even with the app closed. The API serves the latest snapshot.

CPU is measured in cores. Memory is working set and limit, and network and
block I/O are cumulative byte counters. Unavailable metrics are shown as
dashes (JSON null). Container usage is separate from the host's disk I/O
and filesystem occupancy. The endpoint returns up to 24 running containers
and includes the total running count. Docker is optional.

Culprits lists container CPU separately when Loadmon can match the local
socket to OrbStack or Docker Desktop and measure that runtime's host CPU.
Loadmon transfers the container's share out of the runtime's workload total
for the selected window, up to the CPU measured on the host. Process details
show raw macOS measurements. The transfer uses recent samples collected
since the daemon started and builds up as the daemon samples the engine.

To run the OrbStack journey, have the local `ubuntu:24.04` image available
and run `LOADMON_DOCKER_JOURNEY=1 swift test --filter journeyLoadmonReportsRealOrbStackContainerCounters`.
It starts and removes one resource-capped test container.

## Windows guest collector

The headless collector emits one JSON object per line on stdout. Build it
with `dotnet publish Sources/LoadmonWindows -c Release -r win-arm64 --self-contained false`.
Run the resulting `LoadmonWindows.exe <guest UUID>` with the .NET 10
runtime installed. It samples every five seconds. Optional second and
third arguments set the interval in seconds and the number of samples.

Each frame carries the configured guest UUID, a run UUID, a UTC Unix
millisecond timestamp, and the guest's logical processor count. Process
identity is the PID and start time together. Start time is in .NET UTC
ticks and cumulative CPU is in 100 ns ticks. Working set is resident bytes
as seen by Windows and can include shared pages. Processes that exit
during sampling or whose counters are inaccessible may be absent.

On the Mac, loadmon reads one frame from
`<data directory>/guests/<guest UUID>.json` for each `guests` entry in
`config.json`. The file name is the UUID in lower case. The id inside the
frame must be that guest.

```json
"guests": [
  {
    "id": "<guest UUID>",
    "runtime": "<host workload key>",
    "name": "Windows 11",
    "bundle": "~/path/Windows 11.app"
  }
]
```

`runtime` is the workload key of that VM's own process. Only those
mappings move the guest's CPU and memory out of the host charge, and never
more than that charge. A federated peer is not a guest and debits nothing.
The VM row keeps the residual. A heavy guest process is its own row,
prefixed with the icon named by the stub app's `CFBundleIconFile`. Remote
display of another machine is 🎯T49.

The C++ collector emits the same versioned frames and takes the same
arguments, using the canonical hyphenated guest UUID. Cross-build the
Windows ARM64 executable with
`zig c++ -target aarch64-windows-gnu -std=c++20 -O2 Sources/LoadmonWindowsNative/main.cpp -lole32 -ladvapi32 -o LoadmonWindowsNative.exe`.

For automatic startup, place the native executable in an
administrator-controlled directory and run in elevated PowerShell:

```powershell
$exe = 'C:\Program Files\Loadmon\LoadmonWindowsNative.exe'
$guest = '<guest UUID>'
New-Service -Name LoadmonWindowsNative -StartupType Automatic `
  -BinaryPathName ('"{0}" --service {1}' -f $exe, $guest)
Start-Service LoadmonWindowsNative
& $exe --latest $guest
```

The service samples every five seconds and keeps the latest frame in
shared memory. The reader returns exit 3 while a complete frame is
unavailable. Check the frame timestamp for freshness and the run UUID
before calculating deltas across samples. The shared objects are local
to Windows and accessible to SYSTEM and elevated administrators.

Run `Tests/LoadmonWindowsNative/ServiceSmoke.ps1 -Executable PATH` in
elevated PowerShell to exercise collection, shutdown, and restart with a
disposable service.

## Build

```
make test
make run
```

`make run` builds a release `.app` at `.build/Loadmon.app` and opens it. Quit from the popover, or control-click the meters.

`Loadmon --help-agent`, `loadmon-api --help-agent` and `loadmonctl --help-agent` print the usage text and the agent guide.

`make journey` runs the whole-daemon journeys: a development daemon on a free port with a temporary data directory, a stamped synthetic load, and stubbed outbound commands.

## Removing the old root helper

Earlier versions installed a root LaunchDaemon, `loadmond`. Nothing reads what it writes any more. To remove it:

```
sudo launchctl bootout system/com.marcelocantos.loadmond
sudo rm /Library/LaunchDaemons/com.marcelocantos.loadmond.plist "/Library/Application Support/Loadmon/loadmond"
```

`~/Library/Application Support/Loadmon/metrics.sqlite` can then be deleted.

## Licence

Apache 2.0. See [LICENSE](LICENSE) and [third-party notices](NOTICE).

### Executable evidence for maintenance tools

`loadmonctl executable-evidence exe:/opt/homebrew/bin/uv root:/opt/homebrew/Cellar/ruff/0.17.6`
returns sampled live use. The equivalent GET endpoint is
`/v1/executables/evidence?exe.0=/opt/homebrew/bin/uv&root.1=/opt/homebrew/Cellar/ruff/0.17.6`.
Indices identify up to eight scopes within the API's 512-character request
target limit. Use a version directory for version-specific results. A symlink
scope resolves to its current target. An unresolved scope compares the literal
path and reports a null canonical path.

The response includes process identity (PID and start time), workload,
parent, recent counters, sample freshness, and coverage limits. The workload
key is Loadmon attribution. Service-manager status is unknown. A missing match provides no
guarantee about captured processes, replaced executables, interpreter scripts,
open files or mapped libraries. Consumers must recheck actual use immediately
before a change. Capability flags identify unsupported evidence.

Set `executable_history_roots` in the daemon's JSON configuration to up to
eight canonical directory roots. Loadmon then persists observed process
identity at its normal workload fold cadence even for idle processes
within those roots. Ended process metadata without resource rows is
eligible for pruning after seven days. A query can include
`--history-seconds 86400` or `history_seconds=86400` for up to 100 recent
first observations per scope. The count is a lower bound. A process
entirely between samples can be missed, and older records are subject
to the previous notable-only policy. The recorded missing time may
be a restart boundary. File replacements at the same path remain ambiguous.

Use `--services` or `services=1` for a single on-demand launchd job listing.
A PID match is rechecked against the sampled kernel start time. This finds
job labels visible to Loadmon's bootstrap domain. A job label alone gives
no assurance of KeepAlive, restart safety, or future demand.

Scopes are `exe:PATH`, `root:DIR` and `keg:FORMULA` (every installed version of a
Homebrew formula). Each live process carries `keg` (`formula`, `version`, `keg_root`)
when it runs from a Cellar, and `file_now.modified_after_start` is true when its file
was replaced after it started. `coverage` lists what the answer cannot see, and
`history.collection` and `history.coverage_start` say whether and since when idle
processes under the scope were recorded.

History rows record the executable's file identity (device, inode, size, mtime and the
code directory hash when signed) when a process is first observed. With
`--history-seconds`, `history.generations` lists each path's generations and its
`changes`: `replaced_by_new_file` (new inode, as a package manager's rename does) or
`rewritten_in_place`. A process that started before a replacement may still run the
older image.

Use `--forecast-minutes N` (1–1440, optionally `--forecast-slot-minutes M`) to
forecast quiet windows from the previous seven days of sampled use of each scope. Slots
are `quiet`, `mixed`, `busy` or `unknown`, merged into `candidate_windows`, and
`replay` runs the same rule at earlier origins and scores it against what was observed
afterwards (`predicted_quiet.hit_rate_lower_95`, `assessment`). Use a window only when
the assessment is `supported`, and recheck `instances` immediately before the change.
The forecast is unavailable for a scope outside `executable_history_roots`.
`docs/design.md` §13.13 defines every field.

Use `--schedule-minutes N` or `schedule_minutes=N` (1–1440) to look for
direct executable matches in user LaunchAgents and the current user's crontab.
Each match includes its source, launchd label or crontab line number, and
trigger. Calendar matches can report `next_nominal_at` within the horizon.
Interval phase, shell or interpreter targets, unreadable sources, and
unsupported cron syntax or timezone overrides can leave timing or ownership
unknown. No command arguments or environment values are returned. Launchd
loaded status is based on label visibility in the caller's bootstrap domain.
Schedule coverage is partial, and daylight-saving transitions suppress
nominal times in the requested horizon. `machine_pressure` is the current
Loadmon pressure observation. Schedule fields are evidence; the forecast above
combines them with sampled history.
