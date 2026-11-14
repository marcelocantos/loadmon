# Loadmon

Menu-bar monitor for CPU, GPU, network, and the main volume's disk. The status item is four meters. Clicking it opens a popover, not a window.

The graph's vertical axis is 0–100%. The horizontal axis is logarithmic in age: the right edge is 5 seconds ago and the left edge is 7 days ago, a little over five orders of magnitude. Samples are stored every five seconds in SQLite for eight days, under `~/Library/Application Support/Loadmon/metrics.sqlite`. The meters and the graph use that same five-second step. CPU, network, and disk are counter deltas over the step. GPU device utilization is a gauge, so it is read once a second and the five readings are averaged into the stored sample.

## What 100% means

- **CPU** — fraction of host CPU time that is not idle, across every core.
- **GPU** — Apple GPU `Device Utilization %`.
- **Network** — bytes on the default-route interface against its current link rate. Wi-Fi is treated as half duplex (`in + out`). The legend shows the rate in MB/s, because a quiet link is a small percent of a multi-gigabit PHY.
- **Disk** — command service time of the APFS physical store behind `/`, capped at 100%. Parallel commands on an SSD make this hit 100% before the drive's throughput limit, so the popover also shows MB/s. Other disks are ignored.

## Process score

Processes are sorted by

```
sqrt(cpu² + gpu² + net²) / sqrt(3)
```

with each term already a percent of machine capacity. A process saturated on all three scores 100. A process saturated on one scores about 57.7, which still ranks above a process at 40 on all three. In the process tree, that score is cumulative: the process plus every process it started.

Per-process CPU for other users requires the root helper. GPU client time is readable without it. Per-process network uses `nettop`, which is started only while the popover is open. The popover's **Enable full monitoring** button installs `loadmond` as a LaunchDaemon. The helper records the four system series continuously. It turns on directory I/O tracing only while the popover is open. The disk-use census is a separate walk inside the local server, about once a day, kept in that process's memory.

## Process history

Every process the collector can see gets an identity from its pid and its kernel start time, shown as a UUID. A reused pid starts a new series. Selecting a row adds that process's graph under the system graph. Select the same row again to remove it. The small graph on the row is the same three series.

Samples live in the same SQLite file. Each stored value is one five-second reading. Hours are only a compression container: a run of identical readings packs down, and dropping an old hour is how the eight-day retention works. A process that never leaves zero stores a lifecycle and no samples. Idle time after it has been active is kept, so those five-second slots are explicit zeros. The log graph averages whatever slots fall in a column when it draws. That average is computed when the graph is drawn. If a coarsened copy is stored later so the graph does not rescan the slots, it is a cache: the five-second samples stay the source of truth, and the cache can be thrown away and rebuilt from them. There is no separate database. The localhost API reads this same file.

## Popover lists

Under the graph, **Processes** and **Disk use** are separate trees.

Processes is the parent-child tree. The number on a row is that process plus the processes it started, and the heaviest row is first among its siblings. The list opens on the top level only. Opening a row loads the next level, and a row that would sit above a heavier score later in the tree is one `other…` row. Clicking that loads those processes. Selecting a row adds its graph under the system graph, and selecting it again removes that graph. The small graph on the row is that process's own history.

Disk use is stored space on the home volume. A folder's number includes everything inside it, and the largest folder is first among its siblings. A level stops once the listed folders cover 60% of that folder. The local server walks the home volume about once a day and keeps the tree in memory. The menu bar only reads that tree. Until the first walk finishes, the tab says the census is still running.

The Disk meter and the graph series stay disk I/O, the service time described above. Recent directory I/O is still collected for the API. `GET /v1/directories` is that I/O list: generic roots stay open, and any other directory opens while its hottest child holds at least 25% of its bytes.

## Local API

`loadmon-api` is the daemon. Supervisor keeps it up, and it serves `127.0.0.1:18746`. It samples the machine and every process the user can read every five seconds, and it is the only writer of `~/Library/Application Support/Loadmon/loadmon.sqlite`. Each process has CPU (its own, and the CPU of children too short-lived to sample, credited when it reaps them), memory footprint, disk bytes read and written, GPU time, and network bytes while the popover is open. The machine adds memory used, memory pressure, swap and free disk space. Five-second system rows are kept eight days; minute rows sixty days for the system and eight days per process; hourly rows longer. The design is [docs/design.md](docs/design.md).

During the move to that design the menu bar app still reads `metrics.sqlite`, which the older root helper `loadmond` writes, and the directory routes still come from that file and from the daemon's disk census.

Run a development build beside the installed one with `--data-dir` and another port, for example `.build/release/loadmon-api --addr 127.0.0.1:18747 --data-dir /tmp/loadmon-dev --no-disk-walk`. Never point a second daemon at the live data directory.

| Method | Path | Body |
| --- | --- | --- |
| GET | `/health` | One plain-text line: `ok`, `stale` or `empty`, then the latest CPU, GPU, network and disk percentages, the age of the sample, `writer=user`, memory used, the schema version, when the running binary was installed, and the rows written by the last minute fold. `stale` means no sample for fifteen seconds or no database write for two minutes. |
| GET | `/v1` | The route list. |
| GET | `/v1/latest` | Latest system sample, process ranking, and directory ranking. |
| GET | `/v1/samples?from=&to=&limit=` | System samples with `from < ts <= to`, in Unix seconds. The default window is the last hour. `limit` defaults to 720 and stops at 4096. Rows are oldest first. `next_from` is set when more rows remain; pass it back as `from`. |
| GET | `/v1/processes` | Current process tree, flattened. `cpu`, `gpu`, `net`, and `score` include descendants. `own_cpu`, `own_gpu`, and `own_net` are that process alone. Children are indented by `depth` and kept, largest first, until they cover 60% of the level. |
| GET | `/v1/processes/tree?cutoff=&depth=&limit=&pid=&hidden=` | The same tree, nested. `cutoff` defaults to `0.6`. `depth=1` returns that level only: each node has an empty `children` and `omitted` equal to how many children it has. `pid` asks for that process's children. A child that would sit above a heavier row later in the tree is left out of the default reply and counted in the top-level `omitted`; `hidden=1` returns those instead. Absent `depth` and `pid` return the full cutoff tree. `measure` is `process_subtree`. |
| GET | `/v1/processes/{id}` | That process's life, and its own current demand if it is stored. This is the process alone, not its children. |
| GET | `/v1/processes/{id}/samples` | That process alone. `step` is 5 for the last hour, 60 for minute rows (eight days) and 3600 beyond. Each sample has `cpu` (percent of all cores, including reaped children), `gpu`, `mem_bytes` and `written_bytes`. A process is stored only for minutes in which it was notable: 100 ms of CPU, 1 MiB of disk or network, or at least 64 MiB of memory that moved 10%. |
| GET | `/v1/graph?columns=` | System series on the log time axis, oldest column first: `cpu`, `gpu`, `net`, `disk_io`, `mem`, `disk_used`. A column with no data is `null`. |
| GET | `/v1/ui/status?detail=` | The meters for the menu bar, the daemon's own CPU, writes, memory and database size. `detail=1` keeps per-process network sampling running for ten seconds. |
| GET | `/v1/lives?limit=` | Known process lives, newest start first. `limit` defaults to 100 and stops at 1000. |
| GET | `/v1/directories` | Current directory ranking, the same dominance cut as the popover. This is recent I/O. |
| GET | `/v1/directories/problems?cutoff=&depth=&path=&hidden=` | Trees that hold the bytes on disk. At each directory, children are ordered by stored subtree bytes and kept until they cover `cutoff` of that level. `cutoff` defaults to `0.6`. `depth=1` is that directory alone, with `child_count` and no children. `depth=2` adds its children and not theirs. `path` selects the directory; without `depth` that is the directory plus one level of children. `hidden=1` returns the children that sit above a heavier directory. `measure` is `directory_bytes` (allocated file bytes). `bytes_per_sec` on a node is recent I/O under that tree. `measured` is false until the server has finished a census. `scanning` is true while a walk is in progress. `partial` means some directories could not be read. Absent `depth` and `path` returns the whole cutoff tree. |
| GET | `/v1/directories/growth?cutoff=` | The same cut applied to recent file I/O, for a tree that is growing quickly even when it is not yet large. |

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

`Loadmon --help-agent`, `loadmond --help-agent`, and `loadmon-api --help-agent` print the usage text and the agent guide.

## Licence

Apache 2.0. See [LICENSE](LICENSE).
