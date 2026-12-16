// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let gib = 1024.0 * 1024.0 * 1024.0
private let t0 = 1_800_000_000.0
private let key = "t3:00000000-0000-4000-8000-000000000043"

private func object(_ json: String) throws -> [String: Any] {
    try #require(JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
}

private func number(_ object: [String: Any], _ key: String) -> Double? {
    (object[key] as? NSNumber)?.doubleValue
}

private func flag(_ object: [String: Any], _ key: String) -> Bool? {
    guard let value = object[key] as? NSNumber, CFGetTypeID(value) == CFBooleanGetTypeID() else { return nil }
    return value.boolValue
}

@Test func detailStaysOffUntilAConsumerOptsIn() throws {
    let plain = try DaemonConfig.parse(Data("{}".utf8), development: false, home: "/Users/x")
    #expect(plain.hintDetail == .off)
    let stdin = try DaemonConfig.parse(Data(#"{"hints": {"detail": "stdin"}}"#.utf8), development: false, home: "/Users/x")
    #expect(stdin.hintDetail == .stdin)
    #expect(throws: DaemonConfig.ConfigError.self) {
        try DaemonConfig.parse(Data(#"{"hints": {"detail": "banner"}}"#.utf8), development: false, home: "/Users/x")
    }
}

@Test func anIncidentHintCarriesTheFactsAndTheArgvStaysPut() throws {
    var incident = Incident(id: 43, workload: key, rule: .diskWriter, severity: .warn, opened: t0,
                            evidence: Evidence(window: 3600, finding: "wrote", numbers: ["written_bytes": 67 * gib]))!
    incident.lastHinted = LastHinted(severity: .warn, numbers: ["written_bytes": 25 * gib], ts: t0)
    let event = IncidentEvent(incidentID: 43, ts: t0 + 3600, kind: .reopened)
    let off = HintGate.decide(events: [event], incidents: [43: incident], distinctReopen: true)
    #expect(off.hints == [SentinelHint(kind: .incidentReopened, id: "43")])
    #expect(off.hints.first?.detailJSON == nil)

    let on = HintGate.decide(events: [event], incidents: [43: incident], distinctReopen: true,
                             detail: .stdin, titles: [key: "scanner"])
    let json = try object(try #require(on.hints.first?.detailJSON))
    #expect(json["rule"] as? String == "disk_writer")
    #expect(json["severity"] as? String == "warn")
    #expect(json["previous_severity"] as? String == "warn")
    #expect(flag(json, "reopened") == true)
    #expect(number(json, "magnitude") == 67 * gib)
    #expect(number(json, "previous_magnitude") == 25 * gib)
    #expect(json["workload_title"] as? String == "scanner")
    #expect(on.hints.first?.detailDelivery == .stdin)
}

@Test func aDiskHintCarriesTheLevelAndItsBasis() throws {
    var state = SystemState()
    state.disk = .critical
    state.diskBasis = .timeToFull
    state.freeBytes = UInt64(70 * gib)
    state.projection = .burst
    state.burstFillBytesPerHour = 39 * gib
    state.burstHoursToFull = 1.9
    let json = try object(HintPayload.disk(state, previous: .ok))
    #expect(json["level"] as? String == "critical")
    #expect(json["previous_level"] as? String == "ok")
    #expect(json["basis"] as? String == "time_to_full")
    #expect(number(json, "free_bytes") == 70 * gib)
    #expect(number(json, "fill_bytes_per_hour") == 39 * gib)
    #expect(number(json, "hours_to_full") == 1.9)
    #expect(json["projection"] as? String == "burst")
}

@Test func optedInDetailDoesNotChangeTheArgvUnlessTheFlagIsChosen() throws {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-detail-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let args = dir.appendingPathComponent("args").path
    let stdin = dir.appendingPathComponent("stdin").path
    let sen = dir.appendingPathComponent("sen").path
    try "#!/bin/sh\ncat > '\(stdin)'\nprintf '%s\\n' \"$@\" > '\(args)'\n".write(toFile: sen, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: sen)

    let incident = Incident(id: 12, workload: key, rule: .cpuRunaway, severity: .warn, opened: t0,
                            evidence: Evidence(window: 60, finding: "cores", numbers: ["cpu_cores": 4]))!
    let event = IncidentEvent(incidentID: 12, ts: t0, kind: .opened)
    let plain = HintGate.decide(events: [event], incidents: [12: incident], distinctReopen: false).hints
    let sender = SentinelEvents(home: dir.path)
    sender.send(plain, senPath: sen)
    let deadline = Date().addingTimeInterval(10)
    while sender.counts.sent < 1, Date() < deadline { usleep(20_000) }
    #expect(try String(contentsOfFile: args, encoding: .utf8) == "event\n--source\nloadmon\n--kind\nincident.opened\n--id\n12\n")
    #expect(try String(contentsOfFile: stdin, encoding: .utf8).isEmpty)

    let detailed = HintGate.decide(events: [event], incidents: [12: incident], distinctReopen: false, detail: .flag).hints
    sender.send(detailed, senPath: sen)
    while sender.counts.sent < 2, Date() < deadline { usleep(20_000) }
    let lines = try String(contentsOfFile: args, encoding: .utf8).split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
    #expect(lines.prefix(6) == ["event", "--source", "loadmon", "--kind", "incident.opened", "--id"])
    #expect(lines[6] == "12")
    #expect(lines[7] == "--detail")
    let body = try object(lines[8])
    #expect(body["rule"] as? String == "cpu_runaway")
    #expect(flag(body, "reopened") == false)
    #expect(number(body, "magnitude") == 4)
}
