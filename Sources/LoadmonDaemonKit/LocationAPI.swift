// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// `/v1/locations` and `/v1/locations/candidates`. Section 25.7 of docs/design.md.
extension DaemonAPI {
    func locationRoute(path: String, query: [String: String]) -> APIReply? {
        switch path {
        case "/v1/locations":
            let snap = daemon.locations.snapshot()
            let c = snap.config
            return LoadmonAPI.jsonOK([
                "enabled": c.enabled,
                "spec": ["path": snap.specPath, "present": snap.specPresent,
                         "error": snap.specError.map { $0 as Any } ?? NSNull()] as [String: Any],
                "config": [
                    "builtin": c.builtin, "watch": c.watch, "measure_seconds": c.measureSeconds, "growth_gib": c.growthGiB,
                    "candidate_min_runs": c.candidateMinRuns, "candidate_measure_seconds": c.candidateMeasureSeconds,
                    "sample_processes": c.sampleProcesses,
                    "spyder": ["enabled": c.spyder.enabled, "url": c.spyder.url, "poll_seconds": c.spyder.pollSeconds,
                               "idle_days": c.spyder.idleDays, "min_gib": c.spyder.minGiB] as [String: Any],
                ] as [String: Any],
                "locations": snap.entries.map { item -> [String: Any] in
                    var out: [String: Any] = [
                        "id": item.entry.name, "name": item.entry.name, "key": item.entry.key, "tool": item.entry.tool,
                        "last_changed_at": snap.lastChanged[item.entry.name].map { $0 as Any } ?? NSNull(),
                        "scope": item.entry.scope.rawValue, "builtin": item.entry.builtin,
                        "project": item.entry.project.map { $0 as Any } ?? NSNull(),
                        "path": item.entry.path.map { $0 as Any } ?? NSNull(),
                        "command": item.entry.command.map { $0 as Any } ?? NSNull(),
                        "clean": item.entry.clean.map { $0 as Any } ?? NSNull(), "clean_safe": item.entry.cleanSafe,
                        "limit_gib": item.entry.limitGiB.map { $0 as Any } ?? NSNull(),
                        "note": item.entry.note.map { $0 as Any } ?? NSNull(),
                        "paths": item.resolved?.paths ?? [],
                        "error": item.resolved?.error.map { $0 as Any } ?? NSNull(),
                    ]
                    if let state = item.state {
                        out["size"] = ["bytes": NSNumber(value: state.bytes), "measured_at": state.at,
                                       "baseline_bytes": NSNumber(value: state.baseline), "baseline_at": state.baselineAt]
                    } else {
                        out["size"] = NSNull()
                    }
                    out["alert"] = item.alert.map { DaemonAPI.alertJSON($0) as Any } ?? NSNull()
                    return out
                },
                "ignore": snap.ignores.map { ["path": $0.path, "reason": $0.reason] },
                "spyder": DaemonAPI.spyderJSON(snap.spyder, alerts: snap.spyderAlerts, config: c.spyder),
                "dropped_events": snap.droppedEvents,
                "fold_cpu_ms_total": Double(snap.foldCPUNs) / 1e6,
                "folds": snap.foldCount,
                "stage_cpu_ms_total": ["match": Double(snap.stageNs[0]) / 1e6, "open_files": Double(snap.stageNs[1]) / 1e6,
                                       "roots": Double(snap.stageNs[2]) / 1e6] as [String: Any],
                "directories_seen": snap.stageDirs,
                "callback_cpu_ms_total": Double(snap.callbackNs) / 1e6,
            ])
        case "/v1/locations/candidates":
            var views = daemon.locations.candidateViews(all: query["all"] == "1")
            if let project = query["project"] { views = views.filter { $0.candidate.projects[project] != nil } }
            return LoadmonAPI.jsonOK([
                "candidates": views.map { view -> [String: Any] in
                    let c = view.candidate
                    return [
                        "root": c.root, "listed": view.listed,
                        "covered": view.covered.map { $0 as Any } ?? NSNull(),
                        "first_seen": c.firstSeen, "last_seen": c.lastSeen,
                        "busy_folds": c.busyFolds, "idle_folds": c.idleFolds, "changed_folds": c.changedFolds,
                        "first_bytes": c.firstBytes.map { NSNumber(value: $0) as Any } ?? NSNull(),
                        "first_bytes_at": c.firstBytesAt.map { $0 as Any } ?? NSNull(),
                        "last_bytes": c.lastBytes.map { NSNumber(value: $0) as Any } ?? NSNull(),
                        "last_bytes_at": c.lastBytesAt.map { $0 as Any } ?? NSNull(),
                        "gained_bytes": c.gained.map { NSNumber(value: $0) as Any } ?? NSNull(),
                        "projects": c.projects.sorted { $0.key < $1.key }.map { name, p -> [String: Any] in
                            ["project": name, "runs": p.runs.count, "last_seen": p.lastSeen, "active_folds": p.activeFolds,
                             "listed": CandidateBook.qualifies(c, project: name, config: daemon.configFile.config.locations),
                             "writers": p.writers.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
                                .map { ["executable": $0.key, "samples": $0.value] }]
                        },
                    ]
                },
            ])
        default:
            return nil
        }
    }

    static func alertJSON(_ a: RetainedAlert) -> [String: Any] {
        ["key": a.key, "kind": a.kind.rawValue, "since": a.since, "baseline_bytes": NSNumber(value: a.baselineBytes),
         "size_bytes": NSNumber(value: a.sizeBytes), "retained_bytes": NSNumber(value: a.retainedBytes),
         "limit_bytes": NSNumber(value: a.limitBytes), "count": a.runs, "finding": a.finding]
    }

    static func spyderJSON(_ status: LocationMonitor.SpyderStatus, alerts: [RetainedAlert], config: SpyderConfig) -> [String: Any] {
        var out: [String: Any] = [
            "fetched_at": status.fetchedAt.map { $0 as Any } ?? NSNull(),
            "error": status.error.map { $0 as Any } ?? NSNull(),
            "reachable": status.inventory != nil && status.error == nil,
            "alerts": alerts.map(alertJSON),
        ]
        guard let inventory = status.inventory else {
            out["inventory"] = NSNull()
            return out
        }
        let now = Date().timeIntervalSince1970
        let idle = inventory.idleUnowned(now: now, config: config)
        let unused = inventory.unusedRuntimes
        out["inventory"] = [
            "generated_at": inventory.generatedAt.map { $0 as Any } ?? NSNull(),
            "devices": inventory.devices.count,
            "device_bytes": NSNumber(value: inventory.devices.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }),
            "runtimes": inventory.runtimes.count,
            "runtime_bytes": NSNumber(value: inventory.runtimes.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }),
            "idle_unowned": ["count": idle.count, "bytes": NSNumber(value: idle.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }),
                             "ids": idle.map(\.id)] as [String: Any],
            "unused_runtimes": ["count": unused.count, "bytes": NSNumber(value: unused.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }),
                                "ids": unused.map(\.id)] as [String: Any],
        ] as [String: Any]
        return out
    }
}
