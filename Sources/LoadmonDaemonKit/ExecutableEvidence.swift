// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

extension DaemonAPI {
    func executableEvidence(query: [String: String], snap: DaemonSnapshot, now: Double) -> APIReply {
        let maxScopes = 8
        let maxMatches = 100
        let maxGenerationItems = 200
        let maxIntervals = 5000
        let options = Set(["history_seconds", "services", "schedule_minutes", "forecast_minutes", "forecast_slot_minutes"])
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
        var forecastMinutes: Int?
        if let raw = query["forecast_minutes"] {
            guard let minutes = Int(raw), (1...ExecutableSchedules.maxMinutes).contains(minutes) else {
                return LoadmonAPI.badRequest("forecast_minutes must be between 1 and 1440")
            }
            forecastMinutes = minutes
        }
        var slotMinutes = 15
        if let raw = query["forecast_slot_minutes"] {
            guard forecastMinutes != nil, let minutes = Int(raw),
                  (ExecutableForecast.minSlotMinutes...ExecutableForecast.maxSlotMinutes).contains(minutes) else {
                return LoadmonAPI.badRequest("forecast_slot_minutes must be between 5 and 120 and needs forecast_minutes")
            }
            slotMinutes = minutes
        }
        if let horizon = forecastMinutes, horizon / slotMinutes > ExecutableForecast.maxSlots || horizon < slotMinutes {
            return LoadmonAPI.badRequest("forecast_minutes must cover between 1 and \(ExecutableForecast.maxSlots) slots")
        }
        var historySeconds: Int64?
        if let raw = query["history_seconds"] {
            guard let seconds = Int64(raw), (1...Retention.executableHistory).contains(seconds) else {
                return LoadmonAPI.badRequest("history_seconds must be between 1 and 604800")
            }
            historySeconds = seconds
        }
        let access = PathAccess(home: daemon.options.home)
        struct Scope {
            var index: Int
            var kind: String
            var path: String
            var canonical: String?
            /// What the scope matches: exact executables, or roots (a keg scope may have several).
            var targets: [String]
            var root: Bool
            var formula: String?
        }
        var scopes: [Scope] = []
        for (key, encoded) in query where !options.contains(key) {
            let parts = key.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, ["exe", "root", "keg"].contains(parts[0]),
                  let index = Int(parts[1]), (0..<maxScopes).contains(index), String(index) == parts[1],
                  let path = encoded.removingPercentEncoding,
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !scopes.contains(where: { $0.index == index }) else {
                return LoadmonAPI.badRequest("expected exe.N, root.N or keg.N")
            }
            if parts[0] == "keg" {
                guard HomebrewKeg.validName(path) else { return LoadmonAPI.badRequest("keg.N needs a formula name") }
                scopes.append(Scope(index: index, kind: "keg", path: path, canonical: nil,
                                    targets: HomebrewKeg.formulaRoots(path), root: true, formula: path))
                continue
            }
            guard path.hasPrefix("/"), path != "/" else {
                return LoadmonAPI.badRequest("expected exe.N or root.N with an absolute path")
            }
            var canonical: String?
            if access.permits(path), let resolved = realpath(path, nil) {
                canonical = String(cString: resolved)
                free(resolved)
            }
            guard canonical != "/" else { return LoadmonAPI.badRequest("root resolves to /") }
            scopes.append(Scope(index: index, kind: String(parts[0]) == "root" ? "root" : "executable", path: path,
                                canonical: canonical, targets: [canonical ?? path],
                                root: parts[0] == "root", formula: nil))
        }
        scopes.sort { $0.index < $1.index }
        let stale = Self.staleReason(snap, now: now)
        let wantsServices = query["services"] == "1"
        let needsSchedules = scheduleMinutes != nil || forecastMinutes != nil
        let launchd = (wantsServices && stale == nil) || needsSchedules ? launchdJobs() : nil
        let schedules = scheduleMinutes.map {
            ExecutableSchedules(home: daemon.options.home, loadedLabels: launchd?.labels, now: now, horizon: $0)
        }
        let forecastSchedules = forecastMinutes.map { minutes in
            minutes == scheduleMinutes ? schedules! :
                ExecutableSchedules(home: daemon.options.home, loadedLabels: launchd?.labels, now: now, horizon: minutes)
        }
        let historyRoots = daemon.configFile.config.executableHistoryRoots
        let rootStarts = daemon.database.historyRootStarts()
        let generationReader = GenerationReader(hashesPerReset: 8)
        var fileCache: [String: FileGeneration?] = [:]
        var matches: [Int: [[String: Any]]] = [:]
        var counts: [Int: Int] = [:]
        var running: [Int: Int] = [:]
        var withoutPath = 0
        var otherUsers = 0
        let me = getuid()
        for process in snap.processes.values.sorted(by: { $0.id < $1.id }) {
            guard process.exe.hasPrefix("/") else {
                withoutPath += 1
                if process.uid != me { otherUsers += 1 }
                continue
            }
            for scope in scopes {
                let matched = scope.targets.contains { scope.root ? CandidateRoot.covers($0, process.exe) : $0 == process.exe }
                guard matched else { continue }
                counts[scope.index, default: 0] += 1
                running[scope.index, default: 0] += 1
                guard matches[scope.index, default: []].count < maxMatches else { continue }
                let since = Double(process.id.startUs) / 1e6
                let candidateLabels = wantsServices && stale == nil ? launchd?.pids[process.id.pid] ?? [] : []
                let labels = !candidateLabels.isEmpty && sameLiveProcess(process.id) ? candidateLabels : []
                if fileCache[process.exe] == nil { fileCache[process.exe] = .some(FileGeneration.current(path: process.exe)) }
                var file: Any = NSNull()
                if let onDisk = fileCache[process.exe] ?? nil {
                    var json = onDisk.json
                    json["modified_after_start"] = Double(onDisk.mtimeNs) / 1e9 > since
                    file = json
                }
                matches[scope.index, default: []].append([
                    "id": process.id.key.text, "pid": process.id.pid, "parent_pid": process.parentPid,
                    "parent_id": process.parent.map { $0.key.text as Any } ?? NSNull(),
                    "executable": process.exe, "workload": process.workload,
                    "keg": HomebrewKeg.parse(process.exe)?.json ?? NSNull(),
                    "file_now": file,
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
        let sampleAge = snap.tickAt.map { max(0, now - $0) }
        return LoadmonAPI.jsonOK([
            "version": 2, "sampled_at": snap.tickAt.map { $0 as Any } ?? NSNull(),
            "collector_started_at": snap.started, "sample_interval_seconds": snap.tickSeconds,
            "fresh": stale == nil, "stale_reason": stale.map { $0 as Any } ?? NSNull(),
            "launchd_state": launchd != nil ? "caller_bootstrap_domain" : (query["services"] == nil ? "not_requested" : "unavailable"),
            "schedule_coverage": schedules.map { $0.coverage as Any } ?? NSNull(),
            "machine_pressure": pressureJSON(now: now),
            "checked_processes": snap.processes.count, "unresolved_executable_paths": withoutPath,
            "coverage": [
                "checked_processes": snap.processes.count,
                "unresolved_executable_paths": withoutPath,
                "unresolved_other_user_processes": otherUsers,
                "sample_age_seconds": sampleAge.map { $0 as Any } ?? NSNull(),
                "history_roots": historyRoots,
                "history_root_collection_started": rootStarts.mapValues { $0 as Any },
                "unknown": ["processes_between_samples", "unresolved_executable_paths", "interpreter_scripts",
                            "open_files", "mapped_libraries", "future_invocations"],
            ] as [String: Any],
            "capabilities": ["file_generation": true, "invocation_history": false, "sampled_path_history": true,
                             "schedule_discovery": true, "forecast": true, "forecast_replay": true,
                             "keg_roots": true, "open_files": false,
                             "mapped_libraries": false, "service_manager_metadata": false,
                             "launchd_pid_labels": true],
            "scopes": scopes.map { scope -> [String: Any] in
                let count = counts[scope.index, default: 0]
                let canonical = scope.canonical ?? scope.path
                let collection = historyCollection(targets: scope.targets, root: scope.root, starts: rootStarts)
                var history: Any = NSNull()
                if let seconds = historySeconds {
                    let since = Int64(now) - seconds
                    let collected = !scope.targets.isEmpty
                        && scope.targets.allSatisfy { path in historyRoots.contains { CandidateRoot.covers($0, path) } }
                    let page = daemon.database.executableLives(paths: scope.targets, root: scope.root,
                                                               since: since, until: Int64(now), limit: maxMatches)
                    let generations = daemon.database.executableGenerations(
                        paths: scope.targets, root: scope.root, since: since, until: Int64(now), limit: maxGenerationItems)
                    history = [
                        "state": page == nil ? "unavailable" : "partial",
                        "method": "persisted_sampled_processes_by_path",
                        "window_start": since, "window_end": Int64(now),
                        "matches_collection_root_now": collected,
                        "collection": collection.state,
                        "coverage_start": collection.start.map { $0 as Any } ?? NSNull(),
                        "exact_invocation_count": NSNull(),
                        "observed_count_lower_bound": page.map { $0.rows.count + ($0.truncated ? 1 : 0) as Any } ?? NSNull(),
                        "truncated": page.map { $0.truncated as Any } ?? NSNull(),
                        "observations": page?.rows ?? [],
                        "generations": generations.map { generationJSON($0) as Any } ?? NSNull(),
                    ] as [String: Any]
                }
                var out: [String: Any] = [
                    "index": scope.index, "kind": scope.kind, "path": scope.path,
                    "canonical_path": scope.canonical.map { $0 as Any } ?? NSNull(),
                    "match_count": count, "truncated": count > maxMatches,
                    "instances": matches[scope.index, default: []],
                    "history": history,
                    "schedules": schedules.map { $0.observations(paths: scope.targets, root: scope.root) as Any } ?? NSNull(),
                    "keg": kegJSON(scope.kind, formula: scope.formula, canonical: canonical, targets: scope.targets),
                    "file": scope.root ? NSNull() : fileJSON(path: canonical, reader: generationReader, now: now),
                    "forecast": NSNull(),
                ]
                if let formula = scope.formula {
                    out["formula"] = formula
                    out["keg_roots"] = scope.targets
                    out["state"] = scope.targets.isEmpty ? "formula_not_installed" : "installed"
                }
                if let horizon = forecastMinutes {
                    out["forecast"] = forecastJSON(
                        targets: scope.targets, root: scope.root, collection: collection, horizon: horizon,
                        slotMinutes: slotMinutes, snap: snap, now: now, schedules: forecastSchedules,
                        running: running[scope.index, default: 0], limit: maxIntervals)
                }
                return out
            },
        ])
    }

    /// Whether the configured history roots have collected the targets, and since when. `full` needs
    /// every target inside a root; a root scope above a collected root is `partial`.
    private func historyCollection(targets: [String], root: Bool, starts: [String: Int64])
        -> (state: String, start: Int64?) {
        var full: [Int64] = []
        var partial = false
        for target in targets {
            let covering = starts.filter { CandidateRoot.covers($0.key, target) }.map(\.value)
            if let first = covering.min() { full.append(first) }
            else if root, starts.keys.contains(where: { CandidateRoot.covers(target, $0) }) { partial = true }
        }
        if !targets.isEmpty, full.count == targets.count { return ("full", full.max()) }
        return (!full.isEmpty || partial ? "partial" : "none", nil)
    }

    private func generationJSON(_ summary: Database.GenerationSummary) -> [String: Any] {
        var byPath: [String: [(id: Int64?, generation: FileGeneration?, count: Int, first: Int64, last: Int64)]] = [:]
        var order: [String] = []
        for item in summary.items {
            if byPath[item.path] == nil { order.append(item.path) }
            byPath[item.path, default: []].append((item.id, item.generation, item.count, item.firstObserved, item.lastObserved))
        }
        let paths = order.map { path -> [String: Any] in
            let rows = byPath[path] ?? []
            let known = rows.filter { $0.generation != nil }
            var changes: [[String: Any]] = []
            for pair in zip(known, known.dropFirst()) {
                guard let before = pair.0.generation, let after = pair.1.generation else { continue }
                var kinds = after.differences(from: before)
                if kinds.isEmpty { kinds = ["unknown"] }
                changes.append([
                    "from_generation_id": pair.0.id.map { $0 as Any } ?? NSNull(),
                    "to_generation_id": pair.1.id.map { $0 as Any } ?? NSNull(),
                    "differs": kinds,
                    "kind": kinds.contains("inode") ? "replaced_by_new_file" : "rewritten_in_place",
                    "last_observed_before": pair.0.last, "first_observed_after": pair.1.first,
                ])
            }
            return [
                "executable": path,
                "generation_count": known.count,
                "changed": known.count > 1,
                "observations_without_generation": rows.filter { $0.generation == nil }.reduce(0) { $0 + $1.count },
                "generations": known.map { row -> [String: Any] in
                    var json = row.generation?.json ?? [:]
                    json["id"] = row.id.map { $0 as Any } ?? NSNull()
                    json["observations"] = row.count
                    json["first_observed_at"] = row.first
                    json["last_observed_at"] = row.last
                    return json
                },
                "changes": changes,
            ]
        }
        return [
            "method": "file identity (device, inode, size, mtime, cdhash) of the executable when first observed",
            "caveat": "the file at first observation can be newer than the running image when the process started earlier",
            "observations": summary.observations,
            "observations_with_generation": summary.withGeneration,
            "observations_without_generation": summary.observations - summary.withGeneration,
            "distinct_generations": summary.distinctGenerations,
            "distinct_paths": summary.distinctPaths,
            "truncated": summary.truncated,
            "paths": paths,
        ]
    }

    /// Keg facts for a path scope or formula scope. Null when the scope is not under a Homebrew Cellar.
    private func kegJSON(_ kind: String, formula: String?, canonical: String, targets: [String]) -> Any {
        if kind == "keg", let formula {
            let installs = targets.compactMap { target -> [String: Any]? in
                let prefix = String(target.dropLast("/Cellar/\(formula)".count))
                let versions = ((try? FileManager.default.contentsOfDirectory(atPath: target)) ?? [])
                    .filter { !$0.hasPrefix(".") }.sorted()
                var active: Any = NSNull()
                if let resolved = realpath("\(prefix)/opt/\(formula)", nil) {
                    if let keg = HomebrewKeg.parse(String(cString: resolved)), keg.formula == formula { active = keg.version }
                    free(resolved)
                }
                return ["prefix": prefix, "formula_root": target,
                        "installed_versions": Array(versions.prefix(HomebrewKeg.maxVersions)),
                        "installed_versions_truncated": versions.count > HomebrewKeg.maxVersions,
                        "active_version": active]
            }
            return ["formula": formula, "installations": installs]
        }
        guard let keg = HomebrewKeg.parse(canonical) else { return NSNull() }
        var json = keg.json
        json.merge(keg.installation()) { $1 }
        return json
    }

    /// The file an executable scope names now, against the generation last observed running.
    private func fileJSON(path: String, reader: GenerationReader, now: Double) -> [String: Any] {
        let current = reader.read(path: path)
        var last: FileGeneration?
        if let summary = daemon.database.executableGenerations(
            paths: [path], root: false, since: Int64(now) - Retention.executableHistory, until: Int64(now), limit: 50) {
            last = summary.items.compactMap { $0.generation == nil ? nil : $0 }
                .max { $0.lastObserved < $1.lastObserved }?.generation
        }
        var differs: Any = NSNull()
        var differences: [String] = []
        if let current, let last {
            differences = current.differences(from: last)
            differs = !differences.isEmpty
        }
        return [
            "current": current?.json ?? NSNull(),
            "last_observed_running": last?.json ?? NSNull(),
            "differs_from_last_observed": differs,
            "differences": differences,
        ]
    }

    private func forecastJSON(targets: [String], root: Bool, collection: (state: String, start: Int64?), horizon: Int,
                              slotMinutes: Int, snap: DaemonSnapshot, now: Double, schedules: ExecutableSchedules?,
                              running: Int, limit: Int) -> [String: Any] {
        func unavailable(_ code: String, _ detail: String) -> [String: Any] {
            ["state": "unavailable", "method": ExecutableForecast.method, "reason": code, "detail": detail]
        }
        guard collection.state == "full", let start = collection.start else {
            return unavailable("history_not_collected", collection.state == "partial"
                ? "only part of the scope lies inside an executable_history_roots entry"
                : "the scope lies outside every executable_history_roots entry, so idle processes were not recorded")
        }
        let since = Int64(now) - Retention.executableHistory
        guard let page = daemon.database.executableIntervals(paths: targets, root: root, since: since,
                                                             until: Int64(now), limit: limit) else {
            return unavailable("database_unavailable", "stored process history could not be read")
        }
        let sampleSeconds = snap.tickSeconds
        var unknownEnds = 0
        let intervals = page.rows.map { row -> ObservedInterval in
            if let ended = row.ended { return ObservedInterval(start: Double(row.first), end: Double(ended), endKnown: true) }
            if snap.processes[row.id] != nil { return ObservedInterval(start: Double(row.first), end: now, endKnown: true) }
            unknownEnds += 1
            return ObservedInterval(start: Double(row.first), end: Double(row.first) + sampleSeconds, endKnown: false)
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .current
        let slotSeconds = Double(slotMinutes * 60)
        let horizonSeconds = Double(horizon * 60)
        let grid = ExecutableForecast.grid(origin: now, horizon: horizonSeconds, slotSeconds: slotSeconds, calendar: calendar)
        let nominal = schedules?.nominalTimes(paths: targets, root: root) ?? (times: [], unknownTiming: 0)
        let slots = ExecutableForecast.classify(slots: grid, visible: intervals, origin: now,
                                                coverageStart: Double(start), aliveAtOrigin: running > 0,
                                                nominal: nominal.times, calendar: calendar)
        let counts = ExecutableForecast.replay(full: intervals, now: now, horizon: horizonSeconds,
                                               slotSeconds: slotSeconds, coverageStart: Double(start), calendar: calendar)
        var uncertainty: [[String: Any]] = [
            ["code": "short_lived_processes_may_be_missed",
             "detail": "a process that starts and ends between two samples (\(Int(sampleSeconds)) s) leaves no record"],
            ["code": "schedule_coverage_partial",
             "detail": "only user LaunchAgents and the user crontab are read; no system jobs, shell wrappers or on-demand starts"],
        ]
        let coveredDays = Double(Int64(now) - start) / 86_400
        if coveredDays < Double(ExecutableForecast.historyDays) {
            uncertainty.append(["code": "short_history",
                                "detail": String(format: "collection began %.1f days ago; %d are needed for a full week", coveredDays, ExecutableForecast.historyDays)])
        }
        if unknownEnds > 0 {
            uncertainty.append(["code": "end_times_unknown",
                                "detail": "\(unknownEnds) observed processes have no recorded end; each counts only as a point observation"])
        }
        if page.truncated {
            uncertainty.append(["code": "history_truncated",
                                "detail": "more than \(limit) lifetimes overlap the week; the oldest were dropped"])
        }
        if schedules?.dstTransitionInHorizon == true {
            uncertainty.append(["code": "dst_transition_in_horizon",
                                "detail": "a clock change falls in the horizon; nominal schedule times are suppressed"])
        }
        if nominal.unknownTiming > 0 {
            uncertainty.append(["code": "scheduled_entries_with_unknown_timing",
                                "detail": "\(nominal.unknownTiming) schedule entries run this scope at times that cannot be projected"])
        }
        let replay = ExecutableForecast.replayJSON(counts)
        if replay["assessment"] as? String == "insufficient_evidence" {
            uncertainty.append(["code": "replay_insufficient",
                                "detail": "fewer than \(ExecutableForecast.minReplayQuietSlots) quiet predictions could be checked against later observations"])
        }
        return [
            "state": "available", "method": ExecutableForecast.method,
            "timezone": calendar.timeZone.identifier, "origin": now, "horizon_end": now + horizonSeconds,
            "slot_minutes": slotMinutes, "history_days": ExecutableForecast.historyDays,
            "min_covered_days": ExecutableForecast.minCoveredDays, "coverage_start": start,
            "running_now": running, "inputs": ["lifetimes": intervals.count, "end_unknown": unknownEnds],
            "slots": slots.map { slot -> [String: Any] in
                ["start": slot.start, "end": slot.end, "class": slot.cls.rawValue, "covered_days": slot.covered,
                 "busy_days": slot.busy, "running_at_origin": slot.running, "nominal_schedule": slot.scheduled,
                 "quiet_estimate": slot.quietEstimate]
            },
            "candidate_windows": ExecutableForecast.windows(slots),
            "replay": replay,
            "uncertainty": uncertainty,
        ]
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
