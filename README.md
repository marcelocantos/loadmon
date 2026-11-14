# Loadmon

Menu-bar monitor for CPU, GPU, network, disk I/O, memory and disk space. The status item is four meters (CPU, GPU, network, disk I/O). Clicking it opens a popover, not a window.

Two programs make it up. `loadmon-api` is the daemon: it runs under supervisor as the user, samples the machine and every process every five seconds, keeps the history in `~/Library/Application Support/Loadmon/loadmon.sqlite`, and serves a loopback API on `127.0.0.1:18746`. `Loadmon` is the menu-bar app; every figure it shows comes from that API. If the daemon is not answering, the meters show a slash. The design and the plan for the rest of it are in [docs/design.md](docs/design.md).

The graph's vertical axis is 0–100%. The horizontal axis is logarithmic in age: the right edge is 5 seconds ago and the left edge is 7 days ago, a little over five orders of magnitude. CPU, network, and disk I/O are counter deltas over the five-second step. GPU device utilization is a gauge, so it is read once a second and the five readings are averaged. Memory is the share of RAM in use (anonymous, wired and compressed pages). Disk used is the share of the home volume's space that is taken. Click a legend entry to hide or show that series.

## What 100% means

- **CPU** — fraction of host CPU time that is not idle, across every core.
- **GPU** — Apple GPU `Device Utilization %`.
- **Network** — bytes on the default-route interface against its current link rate. Wi-Fi is treated as half duplex (`in + out`). The legend shows the rate in MB/s, because a quiet link is a small percent of a multi-gigabit PHY.
- **Disk** — command service time of the APFS physical store behind `/`, capped at 100%. Parallel commands on an SSD make this hit 100% before the drive's throughput limit, so the popover also shows MB/s. Other disks are ignored.
- **Mem** — RAM in use, against all of RAM. The daemon also records the kernel's memory-pressure level and swap in use.
- **Used** — space taken on the home volume.

## Process score

Processes are sorted by

```
sqrt(cpu² + gpu² + net²) / sqrt(3)
```

with each term already a percent of machine capacity. A process saturated on all three scores 100. A process saturated on one scores about 57.7, which still ranks above a process at 40 on all three. In the process tree, that score is cumulative: the process plus every process it started.

The daemon measures CPU, memory, disk I/O and GPU for every process the user owns. Other users' processes are listed but not measured; that needs a root probe, which a later phase adds. A process's CPU includes the CPU of children too short-lived to sample, credited when the process reaps them. Per-process network uses `nettop`, which runs only while the popover is open.

## Workloads

Every process belongs to one workload: whatever drives it. The daemon reads three environment variables, and nothing else, from each process at first sight. In order:

1. `LOADMON_OWNER=<kind>:<id>` names an owner any tool can set (`owner:<kind>:<id>`).
2. `T3CODE_THREAD_ID`, which T3 Code puts on everything a thread starts (`t3:<thread>`).
3. `CLAUDE_CODE_SESSION_ID` for a Claude Code session outside T3 (`claude:<session>`).
4. A `claude`, `codex` or `grok` process started some other way is its own workload (`agent:<name>:<pid>-<start>`).
5. Otherwise a process belongs to its parent's workload, recorded when it was first seen, so a dev server keeps its owner after its shell exits. Supervisor is not a parent for this purpose: each supervised program is its own workload.
6. Failing that, to the process macOS holds responsible for it, then to the app bundle it runs from (`app:<name>`), then to its program name (`svc:<name>`).

`/v1/coverage` says how much of the machine's CPU, memory and writes those rules account for.

## Incidents

Each minute the daemon checks every workload against six rules: an orphan (its agent is idle or gone but its processes still use CPU or memory), CPU contention, a CPU runaway, memory pressure, memory growth, and a disk writer while the disk is low. A seventh, `unattributed`, fires when the machine stays busy and no workload explains it. A rule that fires opens an incident. The incident is noticed, then reminded once, then escalated to the owner, and it resolves once its rule has been clear for five minutes or the workload ends. A driver can ack it (the load is needed) or escalate it (the only fix would destroy work).

The mode is set by `"mode"` in `config.json` in the data directory, which also holds the thresholds (docs/design.md section 18 lists them). The default, `observe`, sends nothing and touches no process. In `notify` mode the notice and reminder go to the driver (`t3 thread send` for a T3 thread, or a configured command), and owner messages and escalations go to `blurter send`. `act` is not in this build. Every message, sent or not, is a line in `notify.log` in the data directory. Caps hold each workload to six driver messages a day, all workloads to twenty an hour, and the owner's `info` and `ok` messages to ten an hour; a capped message is recorded and not sent. A driver message that fails is retried once a minute later and then goes to the owner.

Projects that routinely run heavy (several editors, build services and Gradle at once) get a profile. A workload's project is the git repository its processes work in; every thread and worktree of one repository shares it. Loadmon learns each project's runs: peak writes, cores and memory, run length, and the size its tree keeps afterwards. Once a project has three runs, a burst within 1.25 times its usual peak opens no incident. A run that leaves more on disk than the project usually keeps, or a project that grows after run after run, opens a `disk_retained` incident for the owner. Below 60 GiB free, profiles quiet nothing. The first profiles are rebuilt from stored history; `loadmonctl profiles` shows them.

Space a project keeps outside its tree counts too. A spec at `~/.config/loadmon/locations.json` names tool locations (Go's caches, DerivedData, Gradle, Unity and more are built in) and each project's own folders outside its repository. A project's own locations are counted in its size. A shared location that grows 10 GiB past its low point opens a `disk_retained` incident naming the projects that ran meanwhile and how to clean it. Simulators, emulators and runtimes come from spyder's inventory. Loadmon also records where runs write outside their trees (from FSEvents and processes' open files) so a curator can extend the spec; `docs/curator.md` is the brief, and `loadmonctl locations --candidates` shows the evidence.

`loadmonctl` is the command-line client, installed to `~/.local/bin` by `make supervise`: `status`, `pressure` (exit 0 ok, 1 busy, 2 critical), `me`, `workloads`, `workload <key>`, `incidents`, `incident <id>`, `ack <id> --for 30m --reason TEXT`, `escalate <id> --reason TEXT`, `profiles [--project PATH]`, `locations [--candidates]` and `selfcheck`. `loadmonctl --help-agent` explains incidents to an agent.

## Process history

Every process gets an identity from its pid and its kernel start time, shown as a UUID. A reused pid starts a new history. Selecting a row adds that process's graph (CPU, GPU and memory) under the system graph. Select the same row again to remove it. The small graph on the row is the last hour.

The daemon keeps the last hour of every active process in memory, at five seconds. Each minute it writes one row for every process that was notable in that minute: 100 ms of CPU, 1 MiB of disk or network, or at least 64 MiB of memory that moved 10%. Minute rows are kept eight days and hourly rows ninety. The system series are five-second rows for eight days, minute rows for sixty days and hourly rows for good.

## Popover lists

Under the graph, **Processes** and **Disk use** are separate trees.

Processes is the parent-child tree. The number on a row is that process plus the processes it started, and the heaviest row is first among its siblings. The list opens on the top level only. Opening a row loads the next level, and a row that would sit above a heavier score later in the tree is one `other…` row. Clicking that loads those processes. Selecting a row adds its graph under the system graph, and selecting it again removes that graph. The small graph on the row is that process's own history.

Disk use is stored space on the home volume. A folder's number includes everything inside it, and the largest folder is first among its siblings. A level stops once the listed folders cover 60% of that folder. The daemon walks the home volume about once a day and keeps the tree in memory. The menu bar only reads that tree. Until the first walk finishes, the tab says the census is still running.

The Disk meter and the graph series stay disk I/O, the service time described above. Recent directory I/O is still collected for the API. `GET /v1/directories` is that I/O list: generic roots stay open, and any other directory opens while its hottest child holds at least 25% of its bytes.

## Local API

`loadmon-api` is the daemon. Supervisor keeps it up, and it serves `127.0.0.1:18746`. It samples the machine and every process the user can read every five seconds, and it is the only writer of `~/Library/Application Support/Loadmon/loadmon.sqlite`. Each process has CPU (its own, and the CPU of children too short-lived to sample, credited when it reaps them), memory footprint, disk bytes read and written, GPU time, and network bytes while the popover is open. The machine adds memory used, memory pressure, swap and free disk space. Five-second system rows are kept eight days; minute rows sixty days for the system and eight days per process; hourly rows longer. The design is [docs/design.md](docs/design.md).

The older root helper `loadmond` and its `metrics.sqlite` are no longer read. If the helper is still installed, it can be removed (see "Removing the old root helper" below).

Run a development build beside the installed one with `--data-dir` and another port, for example `.build/release/loadmon-api --addr 127.0.0.1:18747 --data-dir /tmp/loadmon-dev --no-disk-walk`. Never point a second daemon at the live data directory.

Every request must carry `Host: 127.0.0.1:<port>` or `localhost:<port>`. A POST must also send `Content-Type: application/json` and `X-Loadmon: 1`, no `Origin`, and at most 4 KiB of body. The server sends no CORS headers.

| Method | Path | Body |
| --- | --- | --- |
| GET | `/health` | One plain-text line: `ok`, `stale` or `empty`, then the latest CPU, GPU, network and disk percentages, the age of the sample, `writer=user`, memory used, the schema version, when the running binary was installed, the rows written by the last write, the pressure level, open incidents and the mode. `config=bad` is appended while `config.json` is invalid, and `owner_send=failing` while an owner message has failed and not yet gone through. `stale` means no sample for fifteen seconds or no database write for ten minutes. |
| GET | `/v1` | The route list. |
| GET | `/v1/latest` | Latest system sample, process ranking, and directory ranking. |
| GET | `/v1/samples?from=&to=&limit=` | System samples with `from < ts <= to`, in Unix seconds. The default window is the last hour. `limit` defaults to 720 and stops at 4096. Rows are oldest first. `next_from` is set when more rows remain; pass it back as `from`. |
| GET | `/v1/processes` | Current process tree, flattened. `cpu`, `gpu`, `net`, and `score` include descendants. `own_cpu`, `own_gpu`, and `own_net` are that process alone. Children are indented by `depth` and kept, largest first, until they cover 60% of the level. |
| GET | `/v1/processes/tree?cutoff=&depth=&limit=&pid=&hidden=` | The same tree, nested. `cutoff` defaults to `0.6`. `depth=1` returns that level only: each node has an empty `children` and `omitted` equal to how many children it has. `pid` asks for that process's children. A child that would sit above a heavier row later in the tree is left out of the default reply and counted in the top-level `omitted`; `hidden=1` returns those instead. Absent `depth` and `pid` return the full cutoff tree. `measure` is `process_subtree`. |
| GET | `/v1/processes/{id}` | That process's life, and its own current demand if it is stored. This is the process alone, not its children. |
| GET | `/v1/processes/{id}/samples` | That process alone. `step` is 5 for the last hour, 60 for minute rows (eight days) and 3600 beyond. Each sample has `cpu` (percent of all cores, including reaped children), `gpu`, `mem_bytes` and `written_bytes`. A process is stored only for minutes in which it was notable: 100 ms of CPU, 1 MiB of disk or network, or at least 64 MiB of memory that moved 10%. |
| GET | `/v1/graph?columns=&process=&history=` | Series on the log time axis, oldest column first: `cpu`, `gpu`, `net`, `disk_io`, `mem`, `disk_used`. A column with no data is `null`. With `process=<id>`, that process alone (`cpu`, `gpu`, `mem`); `history=hour` limits it to the in-memory last hour. |
| GET | `/v1/ui/status?detail=` | The meters for the menu bar, the daemon's own CPU, writes, memory and database size. `detail=1` keeps per-process network sampling running for ten seconds. |
| GET | `/v1/lives?limit=` | Stored process lives, newest start first. `limit` defaults to 100 and stops at 1000. |
| GET | `/v1/workloads?window=&sort=&limit=` | Workloads with their totals over the window (seconds, default 900): `cpu_cores`, `cpu_peak_cores`, `mem_bytes` (highest), `read_bytes`, `written_bytes`, `net_bytes`, `gpu_cores`, `procs`. `sort` is `cpu`, `mem`, `written`, `net` or `gpu`. Up to an hour comes from memory; longer windows read minute rows. `system` and `unobserved` give the machine's CPU and the part no measured process accounts for. |
| GET | `/v1/workloads/{key}?window=` | One workload, with its heaviest processes over the window (up to an hour): pid, name, working directory, CPU including reaped children, memory and writes. |
| GET | `/v1/workloads/{key}/series?from=&to=` | One workload over time: `[ts, cpu_cores, mem_bytes, written_bytes, procs]` rows, five-second for the last hour, minute rows to sixty days, hourly beyond. |
| GET | `/v1/resolve?pid=` or `?thread=` | The workload a process (or a T3 thread id) belongs to. A pid the daemon has not sampled yet is attributed on the spot. |
| GET | `/v1/coverage?window=` | For CPU, memory and writes, the share of the machine that belongs to workloads of each attribution rule, the unobserved share, and `agent_share_of_measured`. |
| GET | `/v1/pressure` | The machine's CPU, memory and disk state (with free space, its fill rate in bytes per hour and hours to full), the overall `level` (`ok`, `busy`, `critical`) and one line of advice. Agents may check it before heavy work. |
| GET | `/v1/overview?window=` | One bounded reply (under 64 KiB) for a host watcher: health, pressure, top workloads with free-space accounting, open incidents, locations, spyder, project alerts, a census excerpt by size, and coverage. Each section carries its own `unavailable` reason. |
| GET | `/v1/paths/in-use?path=DIR` | Live processes whose working directory (read now) or executable lies under DIR, to check before deleting a tree. Not open files or mapped libraries. |
| GET | `/v1/health` | The `/health` line as JSON: state and stale reason, config and owner-send status, mode, schema, install time and the census state. |
| GET | `/v1/incidents?state=open\|all&workload=&limit=` | Incidents, newest first: rule, severity, state, driver, timestamps and evidence. |
| GET | `/v1/incidents/{id}` | One incident with its evidence (the finding, its numbers and the five heaviest processes) and its events. |
| POST | `/v1/incidents/{id}/ack` | Body `{"for_seconds": 1800, "reason": "..."}`. The load is needed: the incident does not advance until then (at most 8 hours for `orphan`, 1 hour otherwise). Returns the incident. |
| POST | `/v1/incidents/{id}/escalate` | Body `{"reason": "..."}`. Tells the owner; applies nothing. A second call sends nothing. Returns the incident. |
| GET | `/v1/profiles?project=` | Each project's envelope and limits, latest runs, run in progress, last measured size and any retained-space alert, plus the findings a profile keeps quiet now and the latest to go quiet. |
| GET | `/v1/profiles/seed` | Recomputes the seed runs from the stored rows and says whether they match the stored ones. |
| GET | `/v1/locations` | The location spec and its error, each location's resolved paths, size, low point and alert, the ignores, and spyder's inventory summary and alerts. |
| GET | `/v1/locations/candidates?project=&all=1` | Directories outside any project that runs write to, with their evidence and the entry that covers each. |
| GET | `/v1/directories` | Recent directory I/O. Empty until the incremental disk tree lands. |
| GET | `/v1/directories/problems?cutoff=&depth=&path=&hidden=` | Trees that hold the bytes on disk. At each directory, children are ordered by stored subtree bytes and kept until they cover `cutoff` of that level. `cutoff` defaults to `0.6`. `depth=1` is that directory alone, with `child_count` and no children. `depth=2` adds its children and not theirs. `path` selects the directory; without `depth` that is the directory plus one level of children. `hidden=1` returns the children that sit above a heavier directory. `measure` is `directory_bytes` (allocated file bytes). `bytes_per_sec` on a node is recent I/O under that tree. `measured` is false until the server has finished a census. `scanning` is true while a walk is in progress. `partial` means some directories could not be read. Absent `depth` and `path` returns the whole cutoff tree. |
| GET | `/v1/directories/growth?cutoff=` | The same cut applied to recent file I/O, for a tree that is growing quickly even when it is not yet large. Until the incremental disk tree lands this is an empty window (`window_seconds` 0). |

```
make supervise
```

builds the release binary, writes the program into Homebrew's `supervisor.d`, and starts it. Quit the menu bar app from the popover, or control-click the meters. The API keeps running.

Sentinel probes `GET /health` for ports listed in `~/.local/share/sen/health-ports.txt`, one port per line, and keeps 512 bytes of the body. `18746` is that line.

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

Apache 2.0. See [LICENSE](LICENSE).
