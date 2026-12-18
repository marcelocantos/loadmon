// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// `/v1/pressure` and the incident routes. Sections 13.4 and 13.6 of docs/design.md.
extension DaemonAPI {
    static let defaultIncidentLimit = 100
    static let maxIncidentLimit = 1000

    func pressure(now: Double) -> APIReply { LoadmonAPI.jsonOK(pressureJSON(now: now)) }

    func pressureJSON(now: Double) -> [String: Any] {
        let state = daemon.detector.pressure(at: now)
        return [
            "level": state.level.rawValue,
            "cpu": ["state": state.cpu.rawValue, "percent": state.cpuPercent] as [String: Any],
            "memory": ["state": state.memory.rawValue, "percent": state.memPercent, "pressure": state.memPressure,
                       "swap_bytes": NSNumber(value: state.swapBytes),
                       "swap_allocated_bytes": daemon.snapshot().tick?.sample.swapAllocatedBytes
                           .map { NSNumber(value: $0) as Any } ?? NSNull()] as [String: Any],
            "disk": ["state": state.diskReport, "free_bytes": NSNumber(value: state.freeBytes),
                     "floors": ["low_bytes": state.lowFloorBytes, "critical_bytes": state.criticalFloorBytes],
                     "probe": state.diskProbe.rawValue,
                     "reading_age_seconds": state.diskReadingAgeSeconds.map { $0 as Any } ?? NSNull(),
                     "basis": state.diskBasis?.rawValue ?? NSNull(),
                     "hours_to_full": state.hoursToFull.map { $0 as Any } ?? NSNull(),
                     "fill_bytes_per_hour": state.fillBytesPerHour.map { $0 as Any } ?? NSNull(),
                     "raw_fill_bytes_per_hour": state.rawFillBytesPerHour.map { $0 as Any } ?? NSNull(),
                     "burst": ["fill_bytes_per_hour": state.burstFillBytesPerHour.map { $0 as Any } ?? NSNull(),
                               "hours_to_full": state.burstHoursToFull.map { $0 as Any } ?? NSNull(),
                               "fell_bytes": state.burstFellBytes,
                               "window_seconds": state.burstSpanSeconds,
                               "fall_bytes_per_hour": state.burstFallBytesPerHour.map { $0 as Any } ?? NSNull(),
                               "confirmed": state.burstConfirmed,
                               "projection_seconds": state.burstSeconds] as [String: Any],
                     "projection": state.projection.rawValue,
                     "projection_seconds": state.projectionSeconds] as [String: Any],
            "advice": state.advice,
            // 🎯T31: a blocked process list leaves the system figures current and the process
            // figures as last read.
            "process_list": daemon.snapshot().processList.json(now: Date().timeIntervalSince1970),
        ]
    }

    func incidentRoute(path: String, query: [String: String], now: Double) -> APIReply? {
        if path == "/v1/incidents" { return incidents(query: query) }
        let prefix = "/v1/incidents/"
        guard path.hasPrefix(prefix) else { return nil }
        let rest = String(path.dropFirst(prefix.count))
        guard let id = Int64(rest), id > 0, String(id) == rest else { return LoadmonAPI.badRequest("bad incident id") }
        let live = daemon.detector.live(id)
        guard let incident = live ?? daemon.database.storedIncident(id) else { return LoadmonAPI.notFound() }
        return LoadmonAPI.jsonOK(IncidentJSON.incident(incident, events: daemon.database.incidentEvents(id)))
    }

    private func incidents(query: [String: String]) -> APIReply {
        let state = query["state"] ?? "open"
        guard state == "open" || state == "all" else { return LoadmonAPI.badRequest("bad state") }
        var workload: String?
        if let raw = query["workload"] {
            guard let key = raw.removingPercentEncoding, Attributor.isValidKey(key) else {
                return LoadmonAPI.badRequest("bad workload key")
            }
            workload = key
        }
        var limit = DaemonAPI.defaultIncidentLimit
        if let raw = query["limit"] {
            guard let value = Int(raw), value >= 1 else { return LoadmonAPI.badRequest("bad limit") }
            limit = min(value, DaemonAPI.maxIncidentLimit)
        }
        // The in-memory book is the truth for open incidents; the store may be a write behind.
        var byID: [Int64: Incident] = [:]
        if state == "all" {
            for incident in daemon.database.incidents(openOnly: false, workload: workload, limit: limit) {
                byID[incident.id] = incident
            }
        }
        for incident in daemon.detector.openIncidents() where workload == nil || incident.workload == workload {
            byID[incident.id] = incident
        }
        if state == "all" {
            for id in Array(byID.keys) {
                if let live = daemon.detector.live(id) { byID[id] = live }
            }
        }
        let rows = byID.values.sorted { $0.id > $1.id }
        return LoadmonAPI.jsonOK([
            "state": state,
            "truncated": rows.count > limit,
            "incidents": rows.prefix(limit).map { IncidentJSON.incident($0, events: nil) },
        ])
    }
}
