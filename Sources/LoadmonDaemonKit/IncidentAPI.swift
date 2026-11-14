// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// `/v1/pressure` and the incident routes. Sections 13.4 and 13.6 of docs/design.md.
extension DaemonAPI {
    static let defaultIncidentLimit = 100
    static let maxIncidentLimit = 1000

    func pressure() -> APIReply { LoadmonAPI.jsonOK(pressureJSON()) }

    func pressureJSON() -> [String: Any] {
        let state = daemon.detector.pressure
        return [
            "level": state.level.rawValue,
            "cpu": ["state": state.cpu.rawValue, "percent": state.cpuPercent] as [String: Any],
            "memory": ["state": state.memory.rawValue, "percent": state.memPercent, "pressure": state.memPressure,
                       "swap_bytes": NSNumber(value: state.swapBytes)] as [String: Any],
            "disk": ["state": state.disk.rawValue, "free_bytes": NSNumber(value: state.freeBytes),
                     "hours_to_full": state.hoursToFull.map { $0 as Any } ?? NSNull(),
                     "fill_bytes_per_hour": state.fillBytesPerHour.map { $0 as Any } ?? NSNull(),
                     "projection_seconds": state.projectionSeconds] as [String: Any],
            "advice": state.advice,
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
        return LoadmonAPI.jsonOK(IncidentJSON.incident(incident, events: daemon.database.incidentEvents(id),
                                                       delivered: daemon.database.ownerDeliveries([id])[id]))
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
        let delivered = daemon.database.ownerDeliveries(rows.prefix(limit).map(\.id))
        return LoadmonAPI.jsonOK([
            "state": state,
            "truncated": rows.count > limit,
            "incidents": rows.prefix(limit).map { IncidentJSON.incident($0, events: nil, delivered: delivered[$0.id]) },
        ])
    }

    /// `POST /v1/incidents/{id}/ack` and `…/escalate` (section 13.6). The server has already
    /// checked Host, Origin, X-Loadmon, the content type and the size.
    func incidentPost(path: String, body: Data, now: Double) -> APIReply? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 5, parts[0] == "", parts[1] == "v1", parts[2] == "incidents" else { return nil }
        let verb = parts[4]
        guard verb == "ack" || verb == "escalate" else { return nil }
        guard let id = Int64(parts[3]), id > 0, String(id) == parts[3] else { return LoadmonAPI.badRequest("bad incident id") }
        guard let object = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] else {
            return LoadmonAPI.badRequest("body must be a JSON object")
        }
        guard let reason = object["reason"] as? String else { return LoadmonAPI.badRequest("reason is required") }
        let result: Result<Incident, IncidentError>
        if verb == "ack" {
            guard let number = object["for_seconds"] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  number.doubleValue.isFinite, number.doubleValue > 0
            else { return LoadmonAPI.badRequest("for_seconds must be a positive number") }
            result = daemon.detector.ack(id: id, forSeconds: number.doubleValue, reason: reason, now: now)
        } else {
            result = daemon.detector.escalate(id: id, reason: reason, now: now)
        }
        switch result {
        case let .success(incident):
            return LoadmonAPI.jsonOK(IncidentJSON.incident(incident, events: nil))
        case .failure(.unknown):
            return LoadmonAPI.notFound()
        case let .failure(error):
            return APIReply(status: error == .resolved ? 409 : 400, contentType: "application/json; charset=utf-8",
                            body: Data((IncidentJSON.text(["error": error.description]) + "\n").utf8))
        }
    }
}
