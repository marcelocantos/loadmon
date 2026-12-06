// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

extension DaemonAPI {
    func executableEvidence(query: [String: String], snap: DaemonSnapshot, now: Double) -> APIReply {
        let maxScopes = 8
        let maxMatches = 100
        guard (1...maxScopes).contains(query.count) else { return LoadmonAPI.badRequest("expected 1 to 8 scopes") }
        var scopes: [(index: Int, root: Bool, path: String, canonical: String?)] = []
        for (key, encoded) in query {
            let parts = key.split(separator: ".", omittingEmptySubsequences: false)
            guard parts.count == 2, parts[0] == "exe" || parts[0] == "root",
                  let index = Int(parts[1]), (0..<maxScopes).contains(index), String(index) == parts[1],
                  let path = encoded.removingPercentEncoding, path.hasPrefix("/"), path != "/",
                  !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
                  !scopes.contains(where: { $0.index == index }) else {
                return LoadmonAPI.badRequest("expected exe.N or root.N with an absolute path")
            }
            var canonical: String?
            if let resolved = realpath(path, nil) {
                canonical = String(cString: resolved)
                free(resolved)
            }
            guard canonical != "/" else { return LoadmonAPI.badRequest("root resolves to /") }
            scopes.append((index, parts[0] == "root", path, canonical))
        }
        let stale = Self.staleReason(snap, now: now)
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
                matches[scope.index, default: []].append([
                    "id": process.id.key.text, "pid": process.id.pid, "parent_pid": process.parentPid,
                    "parent_id": process.parent.map { $0.key.text as Any } ?? NSNull(),
                    "executable": process.exe, "workload": process.workload,
                    "started_at": since, "first_observed_at": process.firstSeen,
                    "role": process.workload.hasPrefix("svc:") ? "service_candidate" : "unknown",
                    "role_method": "workload attribution heuristic",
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
            "checked_processes": snap.processes.count, "unresolved_executable_paths": withoutPath,
            "capabilities": ["file_generation": false, "invocation_history": false,
                             "schedule_discovery": false, "forecast": false, "open_files": false,
                             "mapped_libraries": false, "service_manager_metadata": false],
            "scopes": scopes.sorted(by: { $0.index < $1.index }).map { scope -> [String: Any] in
                let count = counts[scope.index, default: 0]
                return [
                    "index": scope.index, "kind": scope.root ? "root" : "executable", "path": scope.path,
                    "canonical_path": scope.canonical.map { $0 as Any } ?? NSNull(),
                    "match_count": count, "truncated": count > maxMatches,
                    "instances": matches[scope.index, default: []],
                ]
            },
        ])
    }
}
