// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// `/v1/profiles` and `/v1/profiles/seed`. Section 24.7 of docs/design.md.
extension DaemonAPI {
    func profileRoute(path: String, query: [String: String]) -> APIReply? {
        switch path {
        case "/v1/profiles":
            let snap = daemon.detector.profilesSnapshot()
            var projects = snap.projects
            if let wanted = query["project"] {
                projects = projects.filter { $0.project == wanted }
                guard !projects.isEmpty else { return LoadmonAPI.notFound() }
            }
            let c = snap.config
            return LoadmonAPI.jsonOK([
                "enabled": c.enabled,
                "write_window_seconds": daemon.configFile.config.rules.diskWriterSeconds,
                "config": [
                    "margin": c.margin, "min_runs": c.minRuns, "history_runs": c.historyRuns,
                    "run_min_cores": c.runMinCores, "run_min_written_mib": c.runMinWrittenMiBPerMinute,
                    "run_quiet_seconds": c.runQuietSeconds, "retained_min_gib": c.retainedMinGiB,
                    "creep_runs": c.creepRuns, "creep_min_gib": c.creepMinGiB, "floor_gib": c.floorGiB,
                ],
                "projects": projects.map { DaemonAPI.projectJSON($0, config: c) },
                "quiet": snap.quiet.map { DaemonAPI.quietJSON($0.quiet, since: $0.since) },
                "quiet_log": snap.quietLog.map { DaemonAPI.quietJSON($0.quiet, since: $0.since) },
            ])
        case "/v1/profiles/seed":
            let check = daemon.reseedCheck()
            guard let until = check.until else { return LoadmonAPI.jsonOK(["seeded": false]) }
            return LoadmonAPI.jsonOK([
                "seeded": true,
                "until": until,
                "runs": check.runs.map(DaemonAPI.runJSON),
                "stored_runs": check.stored.count,
                "matches_stored": DaemonAPI.sameRuns(check.runs, check.stored),
            ])
        default:
            return nil
        }
    }

    /// Stored runs keep whole seconds and KiB, so compare at that resolution.
    static func sameRuns(_ a: [ProjectRun], _ b: [ProjectRun]) -> Bool {
        func key(_ run: ProjectRun) -> String {
            "\(run.project)|\(Int64(run.started))|\(Int64(run.ended))|\(run.writtenBytes >> 10)|\(run.peakWrittenHourBytes >> 10)|\(run.peakMemBytes >> 20)|\(String(format: "%.3f", run.peakCores))"
        }
        return a.map(key).sorted() == b.map(key).sorted()
    }

    static func projectJSON(_ p: Detector.ProjectSnapshot, config: ProfileConfig) -> [String: Any] {
        var out: [String: Any] = [
            "project": p.project,
            "key": ProjectKey.key(p.project),
            "name": ProjectKey.name(p.project),
            "workloads": p.workloads,
            "trained": (p.envelope?.runs ?? 0) >= config.minRuns,
            "written_window_bytes": NSNumber(value: p.writtenHourBytes),
            "runs": p.runs.suffix(10).map(runJSON),
            // Idleness (🎯T7.8): when its last run ended, or null while one is going or none has.
            "last_run_ended": (p.active == nil ? p.runs.map(\.ended).max() : nil).map { $0 as Any } ?? NSNull(),
        ]
        if let e = p.envelope {
            out["envelope"] = [
                "runs": e.runs,
                "peak_written_window_bytes": NSNumber(value: e.peakWrittenHourBytes),
                "peak_cores": e.peakCores,
                "peak_mem_bytes": NSNumber(value: e.peakMemBytes),
                "longest_seconds": e.longestSeconds,
                "measured_runs": e.measuredRuns,
                "peak_retained_bytes": NSNumber(value: e.peakRetainedBytes),
                "limits": [
                    "written_window_bytes": Double(e.peakWrittenHourBytes) * config.margin,
                    "cores": e.peakCores * config.margin,
                    "mem_bytes": Double(e.peakMemBytes) * config.margin,
                    "run_seconds": e.longestSeconds * config.margin,
                ],
            ] as [String: Any]
        } else {
            out["envelope"] = NSNull()
        }
        if let run = p.active {
            out["running"] = [
                "started": run.started, "last_active": run.lastActive,
                "written_bytes": NSNumber(value: run.writtenBytes),
                "peak_written_window_bytes": NSNumber(value: run.peakWrittenHourBytes),
                "peak_cores": run.peakCores, "peak_mem_bytes": NSNumber(value: run.peakMemBytes),
                "size_before_bytes": run.sizeBefore.map { NSNumber(value: $0) as Any } ?? NSNull(),
            ] as [String: Any]
        } else {
            out["running"] = NSNull()
        }
        out["settling"] = p.settling.map(runJSON) ?? NSNull()
        if let size = p.size {
            out["size"] = ["bytes": NSNumber(value: size.bytes), "measured_at": size.at]
        } else {
            out["size"] = NSNull()
        }
        if let a = p.alert {
            out["alert"] = [
                "kind": a.kind.rawValue, "since": a.since, "baseline_bytes": NSNumber(value: a.baselineBytes),
                "size_bytes": NSNumber(value: a.sizeBytes), "retained_bytes": NSNumber(value: a.retainedBytes),
                "limit_bytes": NSNumber(value: a.limitBytes), "runs": a.runs, "finding": a.finding,
            ] as [String: Any]
        } else {
            out["alert"] = NSNull()
        }
        return out
    }

    static func runJSON(_ run: ProjectRun) -> [String: Any] {
        [
            "project": run.project,
            "source": run.source.rawValue,
            "started": run.started,
            "ended": run.ended,
            "seconds": run.seconds,
            "written_bytes": NSNumber(value: run.writtenBytes),
            "peak_written_window_bytes": NSNumber(value: run.peakWrittenHourBytes),
            "peak_cores": run.peakCores,
            "peak_mem_bytes": NSNumber(value: run.peakMemBytes),
            "size_before_bytes": run.sizeBefore.map { NSNumber(value: $0) as Any } ?? NSNull(),
            "size_after_bytes": run.sizeAfter.map { NSNumber(value: $0) as Any } ?? NSNull(),
            "retained_bytes": run.retained.map { NSNumber(value: $0) as Any } ?? NSNull(),
        ]
    }

    static func quietJSON(_ q: Quiet, since: Double) -> [String: Any] {
        ["workload": q.workload, "rule": q.rule.rawValue, "project": q.project, "measure": q.measure,
         "value": q.value, "limit": q.limit, "runs": q.runs, "since": since]
    }
}
