// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Forward-only migrations. Each step runs once, in its own transaction.
/// Never edit a step that has shipped; add the next one.
enum Schema {
    static let steps: [String] = [stepOne, stepTwo, stepThree, stepFour, stepFive, stepSix, stepSeven, stepEight, stepNine,
                                  "ALTER TABLE sys_5s ADD COLUMN external_disk_io REAL;", stepEleven, stepTwelve, stepThirteen,
                                  stepFourteen, stepFifteen, stepSixteen, stepSeventeen, stepEighteen, stepNineteen]

    /// proc_1m's (proc_id, ts) index took half of the WAL's frames on the live database: every
    /// notable process's minute row lands on its own index page (🎯T5). A process's minute series is
    /// read from the (ts, proc_id) key over the process's own lifetime instead (`procSeries`), and
    /// the prune's check is one list subquery.
    private static let stepEighteen = "DROP INDEX IF EXISTS proc_1m_by_proc;"

    /// Severity and evidence numbers as they stood the last time a hint was sent for the incident
    /// (🎯T90). Null until the first hint. The API exposes the same JSON as `last_hinted`.
    private static let stepNineteen = "ALTER TABLE incident ADD COLUMN last_hinted TEXT;"

    /// Each new process row updated six indexes, three of them (name, cwd, parent) keyed so that
    /// every insert dirtied pages across a million-row table: 28.7 MiB/h of WAL for 65 inserts a
    /// minute on a copy of the live database, 9.6 without them (🎯T5). Only the hourly prune read
    /// them, and it now works in set-based passes with foreign keys off (Database.hourly).
    private static let stepSeventeen = """
        DROP INDEX IF EXISTS proc_by_name;
        DROP INDEX IF EXISTS proc_by_cwd;
        DROP INDEX IF EXISTS proc_by_parent;
        """

    /// The first build with history-root start records (schema 15, never released) recorded a root
    /// already being collected as starting at the upgrade. Dropping the records lets the next sync
    /// seed each from the earliest process stored only for its root (🎯T50).
    private static let stepSixteen = "DELETE FROM meta WHERE key LIKE 'exe_history_root:%';"

    /// File generations of sampled executables (🎯T50): which version of a file a process was first
    /// observed running from. A generation is a file identity (device, inode, size, mtime), not a
    /// path; the path comes from the process row, so one binary replaced in place shows as two
    /// generations under one `exe_id`. `cdhash` is filled in once and never overwritten.
    private static let stepFifteen = """
        CREATE TABLE exe_gen (
          id         INTEGER PRIMARY KEY,
          dev        INTEGER NOT NULL,
          ino        INTEGER NOT NULL,
          size       INTEGER NOT NULL,
          mtime_ns   INTEGER NOT NULL,
          cdhash     TEXT,
          first_seen INTEGER NOT NULL,
          last_seen  INTEGER NOT NULL,
          UNIQUE (dev, ino, size, mtime_ns)
        );
        ALTER TABLE proc ADD COLUMN gen_id INTEGER REFERENCES exe_gen (id);
        CREATE INDEX proc_by_gen ON proc (gen_id);
        """

    /// The disk tree's daily trend (section 16.4). A path is stored as its parent's id and its
    /// name, so a day of new paths costs a name each, not a whole path twice (path and index).
    /// `parent` 0 is the top level.
    private static let stepFourteen = """
        CREATE TABLE dir_path (
          id INTEGER PRIMARY KEY,
          parent INTEGER NOT NULL CHECK (parent >= 0),
          name TEXT NOT NULL,
          UNIQUE (parent, name)
        );
        CREATE TABLE dir_day (
          day INTEGER NOT NULL,
          path_id INTEGER NOT NULL REFERENCES dir_path(id),
          bytes INTEGER NOT NULL,
          PRIMARY KEY (path_id, day)
        ) WITHOUT ROWID;
        """

    private static let stepEleven = """
        ALTER TABLE sys_5s ADD COLUMN internal_disk_used REAL;
        ALTER TABLE sys_5s ADD COLUMN external_disk_used REAL;
        """

    /// Earlier storage samples treated unused APFS reservations as occupied.
    private static let stepTwelve = """
        ALTER TABLE sys_5s ADD COLUMN storage_writable_space INTEGER NOT NULL DEFAULT 0;
        """

    // Supervised jobs have their own attribution rule.
    private static let stepThirteen = """
        CREATE TABLE workload_rebuilt (
          id INTEGER PRIMARY KEY,
          key TEXT NOT NULL UNIQUE,
          kind TEXT NOT NULL,
          rule INTEGER NOT NULL CHECK (rule IN (1, 2, 3, 4, 7, 8, 9)),
          title TEXT NOT NULL DEFAULT '',
          first_seen INTEGER NOT NULL,
          last_seen INTEGER NOT NULL,
          ended INTEGER
        );
        INSERT INTO workload_rebuilt (id, key, kind, rule, title, first_seen, last_seen, ended)
        SELECT id, key, kind, rule, title, first_seen, last_seen, ended FROM workload;
        DROP TABLE workload;
        ALTER TABLE workload_rebuilt RENAME TO workload;

        CREATE TABLE rule_1m_rebuilt (
          ts INTEGER NOT NULL,
          rule INTEGER NOT NULL CHECK (rule IN (0, 1, 2, 3, 4, 7, 8, 9)),
          cpu_ms INTEGER NOT NULL,
          written_kb INTEGER NOT NULL,
          mem_mb_seconds INTEGER NOT NULL,
          PRIMARY KEY (ts, rule)
        ) WITHOUT ROWID;
        INSERT INTO rule_1m_rebuilt (ts, rule, cpu_ms, written_kb, mem_mb_seconds)
        SELECT ts, rule, cpu_ms, written_kb, mem_mb_seconds FROM rule_1m;
        DROP TABLE rule_1m;
        ALTER TABLE rule_1m_rebuilt RENAME TO rule_1m;
        """

    static var version: Int { steps.count }

    /// Runs with foreign keys off (a table rebuild needs it; the pragma is a no-op inside a
    /// transaction), then checks them and turns them back on.
    static func migrate(_ db: SQLiteDB) throws {
        try db.exec("PRAGMA foreign_keys = OFF")
        defer { try? db.exec("PRAGMA foreign_keys = ON") }
        try db.exec("CREATE TABLE IF NOT EXISTS meta (key TEXT PRIMARY KEY, value TEXT NOT NULL) WITHOUT ROWID")
        var current = 0
        try db.run("SELECT value FROM meta WHERE key = 'schema_version'") { row in
            current = Int(row.text(0)) ?? 0
        }
        guard current <= steps.count else {
            throw SQLiteError.statement("database schema \(current) is newer than this build (\(steps.count))", sql: "")
        }
        for index in current..<steps.count {
            try db.transaction {
                try db.exec(steps[index])
                var broken = 0
                try db.run("PRAGMA foreign_key_check") { _ in broken += 1 }
                guard broken == 0 else {
                    throw SQLiteError.statement("schema step \(index + 1) left \(broken) foreign-key violations", sql: "")
                }
                try db.run(
                    "INSERT INTO meta (key, value) VALUES ('schema_version', ?) ON CONFLICT (key) DO UPDATE SET value = excluded.value",
                    [.text(String(index + 1))]
                )
            }
        }
    }

    private static let sysMinuteColumns = """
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
        """

    private static let procSeriesColumns = """
          ts         INTEGER NOT NULL,
          proc_id    INTEGER NOT NULL,
          cpu_ms     INTEGER NOT NULL,
          reaped_ms  INTEGER NOT NULL,
          cpu_peak   INTEGER NOT NULL,
          mem_mb     INTEGER NOT NULL,
          read_kb    INTEGER NOT NULL,
          written_kb INTEGER NOT NULL,
          gpu_ms     INTEGER NOT NULL,
          net_kb     INTEGER NOT NULL,
          PRIMARY KEY (ts, proc_id)
        """

    private static let workloadSeriesColumns = """
          ts          INTEGER NOT NULL,
          workload_id INTEGER NOT NULL,
          cpu_ms      INTEGER NOT NULL,
          cpu_peak    INTEGER NOT NULL,
          mem_mb      INTEGER NOT NULL,
          read_kb     INTEGER NOT NULL,
          written_kb  INTEGER NOT NULL,
          gpu_ms      INTEGER NOT NULL,
          net_kb      INTEGER NOT NULL,
          procs       INTEGER NOT NULL,
          PRIMARY KEY (ts, workload_id)
        """

    /// Section 8 of docs/design.md, without the incident and disk tables of later phases.
    private static let stepOne = """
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
        CREATE TABLE sys_1m (
        \(sysMinuteColumns)
        ) WITHOUT ROWID;
        CREATE TABLE sys_1h (
        \(sysMinuteColumns)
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
        CREATE TABLE text_value (
          id    INTEGER PRIMARY KEY,
          value TEXT    NOT NULL UNIQUE
        );
        CREATE TABLE proc (
          id          INTEGER PRIMARY KEY,
          pid         INTEGER NOT NULL,
          start_us    INTEGER NOT NULL,
          parent_id   INTEGER REFERENCES proc (id) ON DELETE SET NULL,
          workload_id INTEGER NOT NULL REFERENCES workload (id),
          uid         INTEGER NOT NULL,
          name_id     INTEGER NOT NULL REFERENCES text_value (id),
          exe_id      INTEGER NOT NULL REFERENCES text_value (id),
          cwd_id      INTEGER NOT NULL REFERENCES text_value (id),
          first_seen  INTEGER NOT NULL,
          ended       INTEGER,
          UNIQUE (pid, start_us)
        );
        CREATE TABLE proc_1m (
        \(procSeriesColumns)
        ) WITHOUT ROWID;
        CREATE TABLE proc_1h (
        \(procSeriesColumns)
        ) WITHOUT ROWID;
        CREATE TABLE wl_1m (
        \(workloadSeriesColumns)
        ) WITHOUT ROWID;
        CREATE TABLE wl_1h (
        \(workloadSeriesColumns)
        ) WITHOUT ROWID;
        """

    /// Phase 3: everything measured each minute, by the rule that created the workload.
    /// Coverage (section 7.6) needs exact totals; workload rows are notable-only.
    /// Rule 0 is the whole machine over the same ticks: CPU from the host counters and
    /// memory in use, so the shares have a denominator measured the same way.
    private static let stepTwo = """
        CREATE TABLE rule_1m (
          ts             INTEGER NOT NULL,
          rule           INTEGER NOT NULL CHECK (rule IN (0, 1, 2, 3, 4, 7, 8)),
          cpu_ms         INTEGER NOT NULL,
          written_kb     INTEGER NOT NULL,
          mem_mb_seconds INTEGER NOT NULL,
          PRIMARY KEY (ts, rule)
        ) WITHOUT ROWID;
        """

    /// Phase 4: incidents (section 10). The workload is its key, not a `workload` row id:
    /// workload rows reach the file up to five minutes after the fold that names them.
    /// `clear_since`, `owner_problem` and `agent_escalated` keep the state machine whole
    /// across a restart.
    private static let stepThree = """
        CREATE TABLE incident (
          id              INTEGER PRIMARY KEY,
          workload        TEXT,
          rule            TEXT    NOT NULL,
          severity        TEXT    NOT NULL CHECK (severity IN ('info', 'warn', 'critical')),
          state           TEXT    NOT NULL CHECK (state IN ('notified', 'reminded', 'escalated', 'resolved')),
          prior_state     TEXT    CHECK (prior_state IN ('notified', 'reminded', 'escalated')),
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
          evidence        TEXT    NOT NULL
        );
        CREATE INDEX incident_open ON incident (state, workload);
        CREATE TABLE incident_event (
          id          INTEGER PRIMARY KEY,
          incident_id INTEGER NOT NULL REFERENCES incident (id),
          ts          INTEGER NOT NULL,
          kind        TEXT    NOT NULL CHECK (kind IN (
                        'opened', 'reopened', 'severity', 'notify', 'remind', 'owner',
                        'ack', 'escalate', 'action', 'undo', 'resume', 'resolve',
                        'capped', 'send_failed')),
          detail      TEXT    NOT NULL
        );
        CREATE INDEX incident_event_by_incident ON incident_event (incident_id, id);
        """

    /// Profiles (section 24): one row per completed run of a project. Sizes are null for
    /// seed runs and when a walk failed.
    private static let stepFour = """
        CREATE TABLE project_run (
          id                   INTEGER PRIMARY KEY,
          project              TEXT    NOT NULL,
          source               TEXT    NOT NULL CHECK (source IN ('seed', 'live')),
          started              INTEGER NOT NULL,
          ended                INTEGER NOT NULL,
          written_kb           INTEGER NOT NULL,
          peak_written_hour_kb INTEGER NOT NULL,
          peak_cores           REAL    NOT NULL,
          peak_mem_mb          INTEGER NOT NULL,
          size_before_kb       INTEGER,
          size_after_kb        INTEGER
        );
        CREATE INDEX project_run_by_project ON project_run (project, ended);
        """

    /// 🎯T5: `proc`'s unique index ordered by `(start_us, pid)` instead of `(pid, start_us)`.
    /// Pids recycle, so new rows landed on random pages of the old index and each five-minute
    /// batch rewrote most of it: 9.7 MiB/h of WAL at 7,200 new processes an hour, against
    /// 0.8 MiB/h when new rows append at the end. A table rebuild, run with foreign keys off.
    private static let stepFive = """
        CREATE TABLE proc_rebuilt (
          id          INTEGER PRIMARY KEY,
          pid         INTEGER NOT NULL,
          start_us    INTEGER NOT NULL,
          parent_id   INTEGER REFERENCES proc (id) ON DELETE SET NULL,
          workload_id INTEGER NOT NULL REFERENCES workload (id),
          uid         INTEGER NOT NULL,
          name_id     INTEGER NOT NULL REFERENCES text_value (id),
          exe_id      INTEGER NOT NULL REFERENCES text_value (id),
          cwd_id      INTEGER NOT NULL REFERENCES text_value (id),
          first_seen  INTEGER NOT NULL,
          ended       INTEGER,
          UNIQUE (start_us, pid)
        );
        INSERT INTO proc_rebuilt (id, pid, start_us, parent_id, workload_id, uid, name_id, exe_id, cwd_id, first_seen, ended)
          SELECT id, pid, start_us, parent_id, workload_id, uid, name_id, exe_id, cwd_id, first_seen, ended FROM proc;
        DROP TABLE proc;
        ALTER TABLE proc_rebuilt RENAME TO proc;
        """

    /// Loadmon stopped notifying anyone (section 11): it publishes incidents and Sentinel
    /// decides. The notifier's columns go, an incident is `open` or `resolved`, and the events
    /// of sends, acks, escalations and caps go with them (all were dry runs in observe mode).
    private static let stepSix = """
        CREATE TABLE incident_rebuilt (
          id          INTEGER PRIMARY KEY,
          workload    TEXT,
          rule        TEXT    NOT NULL,
          severity    TEXT    NOT NULL CHECK (severity IN ('info', 'warn', 'critical')),
          state       TEXT    NOT NULL CHECK (state IN ('open', 'resolved')),
          opened      INTEGER NOT NULL,
          resolved    INTEGER,
          clear_since INTEGER,
          evidence    TEXT    NOT NULL
        );
        INSERT INTO incident_rebuilt (id, workload, rule, severity, state, opened, resolved, clear_since, evidence)
          SELECT id, workload, rule, severity, CASE state WHEN 'resolved' THEN 'resolved' ELSE 'open' END,
                 opened, resolved, clear_since, evidence
          FROM incident;
        CREATE TABLE incident_event_rebuilt (
          id          INTEGER PRIMARY KEY,
          incident_id INTEGER NOT NULL REFERENCES incident (id),
          ts          INTEGER NOT NULL,
          kind        TEXT    NOT NULL CHECK (kind IN ('opened', 'reopened', 'severity', 'resolve')),
          detail      TEXT    NOT NULL
        );
        INSERT INTO incident_event_rebuilt (id, incident_id, ts, kind, detail)
          SELECT id, incident_id, ts, kind, detail FROM incident_event
          WHERE kind IN ('opened', 'reopened', 'severity', 'resolve');
        DROP TABLE incident_event;
        DROP TABLE incident;
        ALTER TABLE incident_rebuilt RENAME TO incident;
        ALTER TABLE incident_event_rebuilt RENAME TO incident_event;
        CREATE INDEX incident_open ON incident (state, workload);
        CREATE INDEX incident_event_by_incident ON incident_event (incident_id, id);
        """

    /// Swap allocation (the swap files' size, `vm.swapusage` total) per sample, so free-space
    /// accounting can use its change over a window. Swap in use (`swap_bytes`) is memory, not
    /// space. Older rows stay null: unknown, never zero.
    private static let stepSeven = """
        ALTER TABLE sys_5s ADD COLUMN swap_allocated_bytes INTEGER;
        """

    /// Indexes for the hourly prune of ended processes. Without them each candidate row
    /// skip-scanned proc_1m and proc_1h by (ts, proc_id), and each deleted row's
    /// `ON DELETE SET NULL` scanned all of proc for children. At 100k processes the prune
    /// held the database queue for over 10 minutes (20 Nov), so nothing was written.
    private static let stepEight = """
        CREATE INDEX proc_1m_by_proc ON proc_1m (proc_id);
        CREATE INDEX proc_1h_by_proc ON proc_1h (proc_id);
        CREATE INDEX proc_by_parent ON proc (parent_id);
        """

    /// Indexes for the hourly prune of unused text values. Without them each text_value row
    /// scanned proc three times, and each deleted row's foreign-key check three more. At
    /// 155,000 processes and 19,600 text values it held the database queue for about
    /// 15 minutes (21 Nov).
    private static let stepNine = """
        CREATE INDEX proc_by_name ON proc (name_id);
        CREATE INDEX proc_by_exe ON proc (exe_id);
        CREATE INDEX proc_by_cwd ON proc (cwd_id);
        """
}
