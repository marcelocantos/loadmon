// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The JSON shapes of section 13.6, used by the store and the API alike.
public enum IncidentJSON {
    public static func text(_ object: Any) -> String {
        guard JSONSerialization.isValidJSONObject(object),
              let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }

    public static func evidence(_ incident: Incident) -> [String: Any] {
        [
            "window": incident.evidence.window,
            "finding": incident.evidence.finding,
            "numbers": incident.evidence.numbers,
            "processes": incident.processes.map { p -> [String: Any] in
                [
                    "id": p.id,
                    "pid": Int(p.pid),
                    "name": p.name,
                    "cpu_cores": p.cpuCores,
                    "mem_bytes": NSNumber(value: p.memBytes),
                    "written_bytes": NSNumber(value: p.writtenBytes),
                    "cwd": p.cwd,
                ]
            },
        ]
    }

    static func parseEvidence(_ text: String) -> (evidence: Evidence, processes: [EvidenceProcess]) {
        let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        var numbers: [String: Double] = [:]
        for (key, value) in object["numbers"] as? [String: Any] ?? [:] {
            if let number = value as? NSNumber { numbers[key] = number.doubleValue }
        }
        let evidence = Evidence(window: (object["window"] as? NSNumber)?.doubleValue ?? 0,
                                finding: object["finding"] as? String ?? "", numbers: numbers)
        let processes = (object["processes"] as? [[String: Any]] ?? []).map { p in
            EvidenceProcess(
                id: p["id"] as? String ?? "",
                pid: Int32(truncatingIfNeeded: (p["pid"] as? NSNumber)?.intValue ?? 0),
                name: p["name"] as? String ?? "",
                cpuCores: (p["cpu_cores"] as? NSNumber)?.doubleValue ?? 0,
                memBytes: (p["mem_bytes"] as? NSNumber)?.uint64Value ?? 0,
                writtenBytes: (p["written_bytes"] as? NSNumber)?.uint64Value ?? 0,
                cwd: p["cwd"] as? String ?? ""
            )
        }
        return (evidence, processes)
    }

    static func detail(_ text: String) -> [String: DetailValue] {
        let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] ?? [:]
        var out: [String: DetailValue] = [:]
        for (key, value) in object {
            if let number = value as? NSNumber {
                out[key] = CFGetTypeID(number) == CFBooleanGetTypeID() ? .bool(number.boolValue) : .number(number.doubleValue)
            } else if let string = value as? String {
                out[key] = .string(string)
            }
        }
        return out
    }

    /// `delivered`: when an owner message for it first went through (a real send that exited 0).
    public static func incident(_ i: Incident, events: [IncidentEvent]?, delivered: Double? = nil) -> [String: Any] {
        func time(_ value: Double?) -> Any { value.map { $0 as Any } ?? NSNull() }
        var body: [String: Any] = [
            "id": NSNumber(value: i.id),
            "workload": i.workload.map { $0 as Any } ?? NSNull(),
            "rule": i.rule.rawValue,
            "severity": i.severity.rawValue,
            "state": i.state.rawValue,
            "driver": i.driver.rawValue,
            "opened": i.opened,
            "notified_at": i.notifiedAt,
            "reminded_at": time(i.remindedAt),
            "escalated_at": time(i.escalatedAt),
            "resolved": time(i.resolved),
            "acked_until": time(i.ackedUntil),
            "ack_count": i.ackCount,
            "owner_told": i.ownerTold,
            // owner_told means loadmon decided to tell the owner; in observe mode nothing is sent.
            "owner_delivered": delivered != nil,
            "owner_delivered_at": time(delivered),
            "suspend_used": i.suspendUsed,
            "evidence": evidence(i),
            "actions": [] as [Any],
        ]
        if let events {
            body["events"] = events.map { event -> [String: Any] in
                ["ts": event.ts, "kind": event.kind.rawValue, "detail": event.detail.mapValues(\.json)]
            }
        }
        return body
    }
}
