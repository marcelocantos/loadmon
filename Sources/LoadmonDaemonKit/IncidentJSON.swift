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
                    "argv": p.argv,
                    "argv_truncated": p.argvTruncated,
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
                cwd: p["cwd"] as? String ?? "",
                argv: (p["argv"] as? [Any])?.compactMap { $0 as? String } ?? [],
                argvTruncated: (p["argv_truncated"] as? NSNumber)?.boolValue ?? false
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

    static func lastHinted(from text: String) -> LastHinted? {
        guard let object = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any],
              let severity = (object["severity"] as? String).flatMap(Severity.init(rawValue:))
        else { return nil }
        var numbers: [String: Double] = [:]
        for (key, value) in object["numbers"] as? [String: Any] ?? [:] {
            if let number = value as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID() {
                numbers[key] = number.doubleValue
            }
        }
        return LastHinted(severity: severity, numbers: numbers, ts: (object["ts"] as? NSNumber)?.doubleValue ?? 0)
    }

    static func lastHintedText(_ hinted: LastHinted) -> String {
        text(["severity": hinted.severity.rawValue, "numbers": hinted.numbers, "ts": hinted.ts])
    }

    public static func incident(_ i: Incident, events: [IncidentEvent]?) -> [String: Any] {
        var body: [String: Any] = [
            "id": NSNumber(value: i.id),
            "workload": i.workload.map { $0 as Any } ?? NSNull(),
            "rule": i.rule.rawValue,
            "severity": i.severity.rawValue,
            "state": i.state.rawValue,
            "opened": i.opened,
            "resolved": i.resolved.map { $0 as Any } ?? NSNull(),
            "evidence": evidence(i),
            "last_hinted": i.lastHinted.map { hinted -> [String: Any] in
                ["severity": hinted.severity.rawValue, "numbers": hinted.numbers, "ts": hinted.ts]
            } ?? NSNull(),
        ]
        if let events {
            body["events"] = events.map { event -> [String: Any] in
                ["ts": event.ts, "kind": event.kind.rawValue, "detail": event.detail.mapValues(\.json)]
            }
        }
        return body
    }
}
