// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Message text. Sections 11.2 and 11.3 of docs/design.md. Fixed templates; values from
/// processes or callers are cleaned and cut before they go in.
public enum MessageText {
    public static let fieldLimit = 120
    public static let reasonLimit = 500

    /// Control characters and newlines removed, cut to `limit` characters.
    public static func clean(_ text: String, limit: Int = fieldLimit) -> String {
        let kept = text.unicodeScalars.filter { !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0) }
        var out = String(String.UnicodeScalarView(kept)).trimmingCharacters(in: .whitespaces)
        if out.count > limit { out = String(out.prefix(limit)) }
        return out
    }

    /// A caller's reason: 1 to 500 characters after cleaning, else nil.
    public static func reason(_ text: String) -> String? {
        let cleaned = clean(text, limit: reasonLimit + 1)
        guard !cleaned.isEmpty, cleaned.count <= reasonLimit else { return nil }
        return cleaned
    }

    public struct Context: Sendable {
        public var incident: Incident
        public var system: SystemState
        public var workloadTitle: String
        public var threadLink: String?
        public var now: Double

        public init(incident: Incident, system: SystemState, workloadTitle: String, threadLink: String?, now: Double) {
            self.incident = incident
            self.system = system
            self.workloadTitle = workloadTitle
            self.threadLink = threadLink
            self.now = now
        }
    }

    static func clock(_ ts: Double) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: ts))
    }

    static func machine(_ system: SystemState) -> String {
        let pressure = system.memPressure >= 4 ? "critical" : system.memPressure >= 2 ? "warn" : "normal"
        return String(format: "Machine now: CPU %.0f%% · memory %.0f%%, pressure %@, swap %@ · disk free %@",
                      system.cpuPercent, system.memPercent, pressure, Format.bytes(system.swapBytes), Format.bytes(system.freeBytes))
    }

    static func processLines(_ processes: [EvidenceProcess]) -> [String] {
        processes.prefix(5).map { p in
            "  pid \(p.pid)  \(clean(p.name))  \(Format.cores(p.cpuCores)) cores  \(Format.bytes(p.memBytes))  \(Format.bytes(p.writtenBytes)) written  \(clean(p.cwd))"
        }
    }

    static func options(_ incident: Incident) -> [String] {
        [
            "What to do:",
            "1. If this load is not needed, stop it. Typical causes are a dev server,",
            "   watcher, simulator or test run left behind.",
            "2. If it is needed, say so and for how long:",
            "   loadmonctl ack \(incident.id) --for 30m --reason \"<why>\"",
            "3. If the only fix would delete data or uncommitted work, do not do it. Run:",
            "   loadmonctl escalate \(incident.id) --reason \"<what would be lost>\"",
        ]
    }

    public static func notice(_ c: Context) -> String {
        let i = c.incident
        var lines = [
            "[loadmon] This workload's processes are creating excess load on this machine.",
            "",
            "Incident \(i.id) · rule \(i.rule.rawValue) · open since \(clock(i.opened)) (\(Format.duration(c.now - i.opened)))",
            i.evidence.finding,
            machine(c.system),
        ]
        if !i.processes.isEmpty {
            lines += ["", "Heaviest processes in this workload over the last \(Format.duration(i.evidence.window)):"]
            lines += processLines(i.processes)
        }
        lines += ["", "See more:"]
        if let key = i.workload { lines.append("  loadmonctl workload \(key)") }
        lines.append("  loadmonctl incident \(i.id)")
        lines += [""] + options(i)
        lines += ["", "This is sent once, with one reminder if nothing changes. Loadmon never",
                  "kills processes or deletes files."]
        return lines.joined(separator: "\n") + "\n"
    }

    public static func reminder(_ c: Context) -> String {
        let i = c.incident
        var lines = ["[loadmon] Reminder: incident \(i.id) is unchanged.", "", i.evidence.finding, machine(c.system), ""]
        lines += options(i)
        return lines.joined(separator: "\n") + "\n"
    }

    /// The owner's one-line subject and body. `kind` is the blurter severity.
    public static func owner(_ c: Context, kind: MessageKind, reason: String?) -> (subject: String, body: String) {
        let i = c.incident
        let who = i.workload.map { "\(clean(c.workloadTitle.isEmpty ? $0 : c.workloadTitle))" } ?? "the machine"
        let subject: String
        switch kind {
        case .ok:
            subject = "Resolved: \(i.rule.rawValue) on \(who)"
        case .problem where reason != nil:
            subject = "An agent needs a decision: \(i.rule.rawValue) on \(who)"
        default:
            subject = "\(i.rule.rawValue) on \(who)"
        }
        var lines = [i.evidence.finding]
        if let key = i.workload { lines.append("Workload: \(key)\(c.workloadTitle.isEmpty ? "" : " (\(clean(c.workloadTitle)))")") }
        if let link = c.threadLink, !link.isEmpty { lines.append("Thread: \(clean(link, limit: 300))") }
        if let reason { lines.append("The agent says: \(reason)") }
        lines.append(machine(c.system))
        lines.append("Incident \(i.id), state \(i.state.rawValue), driver \(i.driver.rawValue).")
        lines.append("Loadmon has taken no action. It never kills processes or deletes files.")
        return (clean(subject, limit: 200), lines.joined(separator: "\n") + "\n")
    }

    /// The blurter de-duplication key (section 11.1).
    public static func ownerKey(_ incident: Incident, suffix: String) -> String {
        "\(incident.workload ?? "machine")/\(incident.rule.rawValue)/\(incident.id)\(suffix)"
    }
}
