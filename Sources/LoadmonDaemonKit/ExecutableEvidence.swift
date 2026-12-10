// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

extension DaemonAPI {
    func executableEvidence(query: [String: String], snap: DaemonSnapshot, now: Double) -> APIReply {
        let maxScopes = 8
        let maxMatches = 100
        let options = Set(["history_seconds", "services", "schedule_minutes"])
        let scopeCount = query.keys.filter { !options.contains($0) }.count
        guard (1...maxScopes).contains(scopeCount) else { return LoadmonAPI.badRequest("expected 1 to 8 scopes") }
        if let services = query["services"], services != "1" {
            return LoadmonAPI.badRequest("services must be 1")
        }
        var scheduleMinutes: Int?
        if let raw = query["schedule_minutes"] {
            guard let minutes = Int(raw), (1...ExecutableSchedules.maxMinutes).contains(minutes) else {
                return LoadmonAPI.badRequest("schedule_minutes must be between 1 and 1440")
            }
            scheduleMinutes = minutes
        }
        var historySeconds: Int64?
        if let raw = query["history_seconds"] {
            guard let seconds = Int64(raw), (1...Retention.executableHistory).contains(seconds) else {
                return LoadmonAPI.badRequest("history_seconds must be between 1 and 604800")
            }
            historySeconds = seconds
        }
        let access = PathAccess(home: daemon.options.home)
        var scopes: [(index: Int, root: Bool, path: String, canonical: String?)] = []
        for (key, encoded) in query where !options.contains(key) {
            let parts = key.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "exe" || parts[0] == "root",
                  let index = Int(parts[1]), (0..<maxScopes).contains(index), String(index) == parts[1],
                  let path = encoded.removingPercentEncoding, path.hasPrefix("/"), path != "/",
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !scopes.contains(where: { $0.index == index }) else {
                return LoadmonAPI.badRequest("expected exe.N or root.N with an absolute path")
            }
            var canonical: String?
            if access.permits(path), let resolved = realpath(path, nil) {
                canonical = String(cString: resolved)
                free(resolved)
            }
            guard canonical != "/" else { return LoadmonAPI.badRequest("root resolves to /") }
            scopes.append((index, parts[0] == "root", path, canonical))
        }
        let stale = Self.staleReason(snap, now: now)
        let wantsServices = query["services"] == "1"
        let launchd = (wantsServices && stale == nil) || scheduleMinutes != nil ? launchdJobs() : nil
        let schedules = scheduleMinutes.map {
            ExecutableSchedules(home: daemon.options.home, loadedLabels: launchd?.labels, now: now, horizon: $0)
        }
        let historyRoots = daemon.configFile.config.executableHistoryRoots
        var matches: [Int: [[String: Any]]] = [:]
        var counts: [Int: Int] = [:]
        var withoutPath = 0
        for process in snap.processes.values.sorted(by: { $0.id < $1.id }) {
            guard process.exe.hasPrefix("/") else { withoutPath += 1; continue }
            for scope in scopes {
                let normalized = scope.canonical ?? scope.path
                let matched = scope.root ? CandidateRoot.covers(normalized, process.exe) : normalized == process.exe
                guard matched else { continue }
                counts[scope.index, default: 0] += 1
                guard matches[scope.index, default: []].count < maxMatches else { continue }
                let since = Double(process.id.startUs) / 1e6
                let candidateLabels = wantsServices && stale == nil ? launchd?.pids[process.id.pid] ?? [] : []
                let labels = !candidateLabels.isEmpty && sameLiveProcess(process.id) ? candidateLabels : []
                matches[scope.index, default: []].append([
                    "id": process.id.key.text, "pid": process.id.pid, "parent_pid": process.parentPid,
                    "parent_id": process.parent.map { $0.key.text as Any } ?? NSNull(),
                    "executable": process.exe, "workload": process.workload,
                    "started_at": since, "first_observed_at": process.firstSeen,
                    "role": labels.count == 1 && !labels[0].hasPrefix("application.") ? "managed_job_candidate" : "unknown",
                    "role_method": labels.isEmpty ? "no service-manager evidence" : "launchctl list PID match",
                    "launchd_labels": labels,
                    "cpu_ns": process.measured ? process.usage.cpuNs as Any : NSNull(),
                    "read_bytes": process.measured ? process.usage.readBytes as Any : NSNull(),
                    "written_bytes": process.measured ? process.usage.writtenBytes as Any : NSNull(),
                    "network_bytes": NSNull(),
                ])
            }
        }
        return LoadmonAPI.jsonOK([
            "version": 1, "sampled_at": snap.tickAt.map { $0 as Any } ?? NSNull(),
            "collector_started_at": snap.started, "sample_interval_seconds": snap.tickSeconds,
            "fresh": stale == nil, "stale_reason": stale.map { $0 as Any } ?? NSNull(),
            "launchd_state": launchd != nil ? "caller_bootstrap_domain" : (query["services"] == nil ? "not_requested" : "unavailable"),
            "schedule_coverage": schedules.map { $0.coverage as Any } ?? NSNull(),
            "machine_pressure": pressureJSON(),
            "checked_processes": snap.processes.count, "unresolved_executable_paths": withoutPath,
            "capabilities": ["file_generation": false, "invocation_history": false, "sampled_path_history": true,
                             "schedule_discovery": true, "forecast": false, "open_files": false,
                             "mapped_libraries": false, "service_manager_metadata": false,
                             "launchd_pid_labels": true],
            "scopes": scopes.sorted(by: { $0.index < $1.index }).map { scope -> [String: Any] in
                let count = counts[scope.index, default: 0]
                let path = scope.canonical ?? scope.path
                var history: Any = NSNull()
                if let seconds = historySeconds {
                    let since = Int64(now) - seconds
                    let collected = historyRoots.contains { CandidateRoot.covers($0, path) }
                    let page = daemon.database.executableLives(path: path, root: scope.root,
                                                               since: since, until: Int64(now), limit: maxMatches)
                    history = [
                        "state": page == nil ? "unavailable" : "partial",
                        "method": "persisted_sampled_processes_by_path",
                        "window_start": since, "window_end": Int64(now),
                        "matches_collection_root_now": collected,
                        "coverage_start": NSNull(), "exact_invocation_count": NSNull(),
                        "observed_count_lower_bound": page.map { $0.rows.count + ($0.truncated ? 1 : 0) as Any } ?? NSNull(),
                        "truncated": page.map { $0.truncated as Any } ?? NSNull(),
                        "observations": page?.rows ?? [],
                    ] as [String: Any]
                }
                return [
                    "index": scope.index, "kind": scope.root ? "root" : "executable", "path": scope.path,
                    "canonical_path": scope.canonical.map { $0 as Any } ?? NSNull(),
                    "match_count": count, "truncated": count > maxMatches,
                    "instances": matches[scope.index, default: []],
                    "history": history,
                    "schedules": schedules.map { $0.observations(path: path, root: scope.root) as Any } ?? NSNull(),
                ]
            },
        ])
    }

    /// One job listing on demand for the whole batch. Never read job arguments or environments.
    private func launchdJobs() -> (pids: [Int32: [String]], labels: Set<String>)? {
        let limit = 256 * 1024
        let result = CommandRunner.run(["/bin/launchctl", "list"], stdin: nil, timeout: 1,
                                       home: daemon.options.home, stdoutLimit: limit)
        let lines = result.stdout.split(separator: "\n")
        guard result.status == 0, !result.timedOut, result.stdout.utf8.count < limit,
              lines.first == "PID\tStatus\tLabel" else { return nil }
        var labels: [Int32: [String]] = [:]
        var loaded: Set<String> = []
        for line in lines.dropFirst() {
            let fields = line.split(separator: "\t", maxSplits: 2)
            guard fields.count == 3 else { continue }
            let label = String(fields[2])
            loaded.insert(label)
            if let pid = Int32(fields[0]), pid > 0 { labels[pid, default: []].append(TextSafety.clean(label)) }
        }
        return (labels, loaded)
    }

    private func sameLiveProcess(_ process: ProcID) -> Bool {
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_PID, process.pid]
        var info = kinfo_proc()
        var size = MemoryLayout<kinfo_proc>.size
        guard sysctl(&mib, 4, &info, &size, nil, 0) == 0, size == MemoryLayout<kinfo_proc>.size,
              info.kp_proc.p_pid == process.pid else { return false }
        let start = info.kp_proc.p_un.__p_starttime
        return UInt64(max(0, start.tv_sec)) * 1_000_000 + UInt64(max(0, Int64(start.tv_usec))) == process.startUs
    }
}
