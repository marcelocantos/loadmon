// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// How a consumer opts into the hint's facts (🎯T93). Absent, or `off`, the argv is unchanged.
public enum HintDetailMode: String, Equatable, Sendable {
    case off, stdin, flag
}

/// The optional JSON a hint carries. The argv stays `sen event --source loadmon --kind K --id I`
/// unless the consumer asked for `--detail`.
enum HintPayload {
    static func incident(_ incident: Incident, event: IncidentEvent?, titles: [String: String],
                         rules: RuleConfig, policy: NotifyPolicy?) -> String {
        let notify = policy?.rules[incident.rule]
        let previousSeverity: Any
        if let event, event.kind == .severity, case let .string(from)? = event.detail["from"] {
            previousSeverity = from
        } else if let hinted = incident.lastHinted, event?.kind == .reopened || event == nil {
            previousSeverity = hinted.severity.rawValue
        } else {
            previousSeverity = NSNull()
        }
        let magnitude = Magnitude.of(incident.rule, numbers: incident.evidence.numbers, notify: notify, rules: rules)
        let previous = incident.lastHinted.flatMap {
            Magnitude.of(incident.rule, numbers: $0.numbers, notify: notify, rules: rules)
        }
        let title = incident.workload.flatMap { titles[$0] }
        return text([
            "rule": incident.rule.rawValue,
            "severity": incident.severity.rawValue,
            "previous_severity": previousSeverity,
            "reopened": event?.kind == .reopened,
            "magnitude": magnitude.map { $0 as Any } ?? NSNull(),
            "previous_magnitude": previous.map { $0 as Any } ?? NSNull(),
            "workload_title": title.map { $0 as Any } ?? NSNull(),
        ])
    }

    static func disk(_ state: SystemState, previous: SystemState.Disk) -> String {
        let rate = state.projection == .burst ? state.burstFillBytesPerHour : state.fillBytesPerHour
        return text([
            "level": state.disk.rawValue,
            "previous_level": previous.rawValue,
            "basis": state.diskBasis?.rawValue ?? NSNull(),
            "free_bytes": NSNumber(value: state.freeBytes),
            "fill_bytes_per_hour": rate.map { $0 as Any } ?? NSNull(),
            "hours_to_full": state.levelHoursToFull.map { $0 as Any } ?? NSNull(),
            "projection": state.projection.rawValue,
        ])
    }

    static func text(_ object: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: object, options: [.sortedKeys]) else { return "{}" }
        return String(decoding: data, as: UTF8.self)
    }
}
