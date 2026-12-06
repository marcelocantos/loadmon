// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

/// 🎯T56. Records what the incident, driver, profile, census and location
/// lifecycles do today. Literals are the result of the current code, not the
/// result it should have. A later edit that changes a result fails a named row.
///
/// Left out, because the product does not expose a way to drive them:
/// - A non-`t3` kind has no poll-missing, poll-failed, running or not-running
///   row. `pollCandidates` only selects keys prefixed `t3:` (`Detector.swift`),
///   and `fold` ignores `T3Thread` for `claude` / `owner` / `agent`. `agentLive`
///   is the event that arm reads.
/// - `fold`'s `DriverState` is a local dictionary. The rows record `driver()`
///   and the orphan incident that state produces. There is no accessor to
///   assert the enum value itself.
/// - `requestGap` is applied only inside `OccupancyWalker.takeRequest`, which
///   is private and runs from `loop` on a real volume walk. The census cells
///   🎯T56 names are `restore` and the checkpoint cursor. The hard-link half of
///   the cursor round-trip stays in `aCheckpointResumesAtTheNextDirectoryAndRemembersHardLinks`.

private let origin = 1_000_000.0
private let repo = "/Users/me/work/github.com/acme/racing"
private let threadKey = "t3:00000000-0000-4000-8000-0000000000c1"
private let claudeKey = "claude:main"
private let gib: UInt64 = 1 << 30

// MARK: - Incidents

private struct IncidentTick {
    var at: Double
    var severity: Severity?
    var clear = false
    var live = true
    var workload: String? = threadKey
    var rule: RuleName = .cpuRunaway
}

private func incidentBook(_ ticks: [IncidentTick]) -> (book: IncidentBook, last: IncidentStep) {
    var book = IncidentBook()
    let rules = RuleConfig()
    var last = IncidentStep()
    for tick in ticks {
        let pair = PairKey(workload: tick.workload, rule: tick.rule)
        var evaluation = Evaluation(system: SystemState(), findings: [], clears: [], loaded: [])
        if let severity = tick.severity {
            evaluation.findings = [Finding(workload: tick.workload, rule: tick.rule, severity: severity,
                                           evidence: Evidence(window: 600, finding: "load", numbers: [:]))]
        }
        if tick.clear { evaluation.clears = [pair] }
        let live: Set<String> = tick.live ? [threadKey] : []
        last = book.step(now: origin + tick.at, evaluation: evaluation, live: live, rules: rules)
    }
    return (book, last)
}

private func incident(_ book: IncidentBook, _ workload: String? = threadKey, _ rule: RuleName = .cpuRunaway) -> Incident? {
    let pair = PairKey(workload: workload, rule: rule)
    return book.open[pair] ?? book.lastResolved[pair]
}

/// Section 10.2, plus a clear that has started, a fire during that clear, and
/// the two sides of `clearAfterSeconds` (300) and `cooldownSeconds` (3600).
@Test func characterisationIncidentTransitions() {
    // opened: nothing prior, the rule fires.
    do {
        let (book, step) = incidentBook([IncidentTick(at: 0, severity: .warn)])
        let row = incident(book)
        #expect(step.events.map(\.kind) == [.opened], "incident-opened")
        #expect(row?.id == 1, "incident-opened")
        #expect(row?.state == .open, "incident-opened")
        #expect(row?.severity == .warn, "incident-opened")
        #expect(row?.clearSince == nil, "incident-opened")
        #expect(row?.resolved == nil, "incident-opened")
        #expect(step.events.first?.detail["severity"] == .string("warn"), "incident-opened")
    }
    // open, fires at the same severity: evidence refreshes, no event.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 60, severity: .warn),
        ])
        #expect(step.events.isEmpty, "incident-fires-same-severity")
        #expect(incident(book)?.state == .open, "incident-fires-same-severity")
        #expect(incident(book)?.id == 1, "incident-fires-same-severity")
        #expect(incident(book)?.clearSince == nil, "incident-fires-same-severity")
    }
    // open, fires at another severity.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 60, severity: .critical),
        ])
        #expect(step.events.map(\.kind) == [.severity], "incident-severity")
        #expect(step.events.first?.detail["from"] == .string("warn"), "incident-severity")
        #expect(step.events.first?.detail["to"] == .string("critical"), "incident-severity")
        #expect(incident(book)?.state == .open, "incident-severity")
        #expect(incident(book)?.severity == .critical, "incident-severity")
        #expect(incident(book)?.id == 1, "incident-severity")
    }
    // Clear has started. One second short of 300 the incident stays open and
    // the timer does not move. `clearAfterSeconds` is 300.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, clear: true),
            IncidentTick(at: 309, clear: true),
        ])
        #expect(step.events.isEmpty, "incident-clear-at-299")
        #expect(incident(book)?.state == .open, "incident-clear-at-299")
        #expect(incident(book)?.clearSince == origin + 10, "incident-clear-at-299")
        #expect(incident(book)?.resolved == nil, "incident-clear-at-299")
    }
    // The same clear, held for exactly 300 seconds, resolves it.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, clear: true),
            IncidentTick(at: 310, clear: true),
        ])
        #expect(step.events.map(\.kind) == [.resolve], "incident-clear-at-300")
        #expect(step.events.first?.detail["why"] == .string("cleared"), "incident-clear-at-300")
        #expect(incident(book)?.state == .resolved, "incident-clear-at-300")
        #expect(incident(book)?.clearSince == nil, "incident-clear-at-300")
        #expect(incident(book)?.resolved == origin + 310, "incident-clear-at-300")
        #expect(incident(book)?.id == 1, "incident-clear-at-300")
    }
    // Neither fires nor clears while a clear is in progress: the timer restarts.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, clear: true),
            IncidentTick(at: 40),
        ])
        #expect(step.events.isEmpty, "incident-neither-restarts-clear")
        #expect(incident(book)?.state == .open, "incident-neither-restarts-clear")
        #expect(incident(book)?.clearSince == nil, "incident-neither-restarts-clear")
        #expect(incident(book)?.id == 1, "incident-neither-restarts-clear")
    }
    // A further clear tick before the window elapses keeps the original timer.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, clear: true),
            IncidentTick(at: 40, clear: true),
        ])
        #expect(step.events.isEmpty, "incident-clear-in-progress")
        #expect(step.changed.isEmpty, "incident-clear-in-progress")
        #expect(incident(book)?.state == .open, "incident-clear-in-progress")
        #expect(incident(book)?.clearSince == origin + 10, "incident-clear-in-progress")
    }
    // Fire during a clear drops the timer and leaves the incident open.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, clear: true),
            IncidentTick(at: 40, severity: .warn),
        ])
        #expect(step.events.isEmpty, "incident-fire-during-clear")
        #expect(incident(book)?.state == .open, "incident-fire-during-clear")
        #expect(incident(book)?.clearSince == nil, "incident-fire-during-clear")
        #expect(incident(book)?.id == 1, "incident-fire-during-clear")
    }
    // The workload ended.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, live: false),
        ])
        #expect(step.events.map(\.kind) == [.resolve], "incident-workload-ended")
        #expect(step.events.first?.detail["why"] == .string("workload ended"), "incident-workload-ended")
        #expect(incident(book)?.state == .resolved, "incident-workload-ended")
        #expect(incident(book)?.resolved == origin + 10, "incident-workload-ended")
        #expect(incident(book)?.clearSince == nil, "incident-workload-ended")
    }
    // Reopen on the cooldown boundary. `cooldownSeconds` is 3600 and the
    // comparison is `<=`, so 3600 keeps the id and 3601 opens a new one.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, clear: true),
            IncidentTick(at: 310, clear: true),
            IncidentTick(at: 310 + 3600, severity: .warn),
        ])
        #expect(step.events.map(\.kind) == [.reopened], "incident-reopen-at-3600")
        #expect(incident(book)?.id == 1, "incident-reopen-at-3600")
        #expect(incident(book)?.state == .open, "incident-reopen-at-3600")
        #expect(incident(book)?.resolved == nil, "incident-reopen-at-3600")
    }
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .warn),
            IncidentTick(at: 10, clear: true),
            IncidentTick(at: 310, clear: true),
            IncidentTick(at: 310 + 3601, severity: .warn),
        ])
        #expect(step.events.map(\.kind) == [.opened], "incident-open-at-3601")
        #expect(incident(book)?.id == 2, "incident-open-at-3601")
        #expect(incident(book)?.state == .open, "incident-open-at-3601")
    }
    // A machine-wide incident has no workload, so it never "ends". It resolves
    // only by staying clear for 300 seconds.
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .info, workload: nil, rule: .unattributed),
            IncidentTick(at: 10, live: false, workload: nil, rule: .unattributed),
        ])
        #expect(step.events.isEmpty, "incident-nil-workload-does-not-end")
        #expect(incident(book, nil, .unattributed)?.state == .open, "incident-nil-workload-does-not-end")
        #expect(incident(book, nil, .unattributed)?.workload == nil, "incident-nil-workload-does-not-end")
    }
    do {
        let (book, step) = incidentBook([
            IncidentTick(at: 0, severity: .info, workload: nil, rule: .unattributed),
            IncidentTick(at: 10, clear: true, workload: nil, rule: .unattributed),
            IncidentTick(at: 310, clear: true, workload: nil, rule: .unattributed),
        ])
        #expect(step.events.map(\.kind) == [.resolve], "incident-nil-workload-clears")
        #expect(step.events.first?.detail["why"] == .string("cleared"), "incident-nil-workload-clears")
        #expect(incident(book, nil, .unattributed)?.state == .resolved, "incident-nil-workload-clears")
    }
}

// MARK: - Driver

private final class DriverSink: @unchecked Sendable {
    let lock = NSLock()
    var events: [IncidentEvent] = []
    var incidents: [Incident] = []
    func add(_ changed: [Incident], _ events: [IncidentEvent]) {
        lock.lock()
        incidents.append(contentsOf: changed)
        self.events.append(contentsOf: events)
        lock.unlock()
    }
    func reset() {
        lock.lock()
        events = []
        incidents = []
        lock.unlock()
    }
}

private func driverLabel(_ detector: Detector, _ key: String) -> String? {
    detector.driver(key)?.state
}

private func waitLabel(_ detector: Detector, _ key: String, _ want: String?, seconds: Double = 8) -> String? {
    let deadline = Date().addingTimeInterval(seconds)
    var label = driverLabel(detector, key)
    while label != want, Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
        label = driverLabel(detector, key)
    }
    return label
}

private func waitFile(_ path: String, seconds: Double = 8) -> Bool {
    let deadline = Date().addingTimeInterval(seconds)
    while !FileManager.default.fileExists(atPath: path), Date() < deadline {
        Thread.sleep(forTimeInterval: 0.01)
    }
    return FileManager.default.fileExists(atPath: path)
}

/// `t3` polls, and one `claude` key driven by `agentLive`. Orphan text is how
/// `fold`'s idle and gone values show up: the enum itself is not returned.
@Test func characterisationDriverTransitions() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t56-driver-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let stub = root.appendingPathComponent("t3").path
    let mode = root.appendingPathComponent("mode").path
    let started = root.appendingPathComponent("started").path
    // `hang` is re-read, so the test can release the poll by writing a new mode
    // before pollTimeout (20s). The answer is whatever mode is current then.
    let script = """
    #!/bin/sh
    dir=$(dirname "$0")
    touch "$dir/started"
    mode=hang
    while [ "$mode" = hang ]; do
      mode=$(cat "$dir/mode" 2>/dev/null || echo hang)
      [ "$mode" = hang ] && sleep 0.02
    done
    case "$mode" in
      fail)
        echo failed >&2
        exit 7
        ;;
      running)
        printf '%s\\n' '{"thread":{"status":"running","title":"Build","link":"https://example.test/t"}}'
        ;;
      idle)
        printf '%s\\n' '{"thread":{"status":"idle","title":"Build","link":"https://example.test/t"}}'
        ;;
      runid)
        printf '%s\\n' '{"thread":{"status":"idle","activeRunId":"run-1","title":"","link":""}}'
        ;;
    esac
    """
    try script.write(toFile: stub, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: stub)
    func setMode(_ value: String) throws {
        try? FileManager.default.removeItem(atPath: started)
        try value.write(toFile: mode, atomically: true, encoding: .utf8)
    }
    let configPath = root.appendingPathComponent("config.json").path
    let configJSON = """
    {"t3_path":"\(stub)","sen_path":"","profiles":{"enabled":false},"locations":{"enabled":false},"scope":{"only":["t3:*","claude:*"]}}
    """
    try configJSON.write(toFile: configPath, atomically: true, encoding: .utf8)
    let config = ConfigFile(path: configPath, development: true, home: root.path)
    let sink = DriverSink()
    let detector = Detector(configFile: config, development: true, home: root.path, ncpu: 8, ramBytes: 16 * gib,
                            tickSeconds: 5, stored: ([], [], 1), persist: { sink.add($0, $1) })
    func batch(_ key: String, _ kind: String, minute: Double, cpu: Bool, agent: Bool) -> FoldBatch {
        var input = FoldBatch(minute: Int64(minute))
        input.liveKinds = [key: kind]
        if cpu {
            input.detection = [key: WorkloadFold(cpuNs: 180_000_000_000, memBytes: 0, writtenBytes: 0, procs: 1)]
        }
        if agent { input.agentLive = [key] }
        return input
    }
    func fold(_ key: String, _ kind: String, at: Double, cpu: Bool = true, agent: Bool = false) {
        detector.fold(now: at, seconds: 60, batch: batch(key, kind, minute: at, cpu: cpu, agent: agent),
                      processes: { _, _, _ in [] })
    }
    func openedFinding(_ key: String) -> String? {
        sink.lock.lock()
        defer { sink.lock.unlock() }
        return sink.incidents.last { $0.workload == key && $0.rule == .orphan }?.evidence.finding
    }

    // Poll has not answered. fold would build `.unknown`; driver() has no row yet.
    try setMode("hang")
    fold(threadKey, "t3", at: origin)
    #expect(waitFile(started), "driver-t3-poll-missing")
    #expect(driverLabel(detector, threadKey) == nil, "driver-t3-poll-missing")
    #expect(sink.events.isEmpty, "driver-t3-poll-missing")
    // Release the hung poll before pollTimeout. It re-reads the mode file.
    try setMode("running")
    #expect(waitLabel(detector, threadKey, "active") == "active", "driver-t3-running")
    let running = detector.driver(threadKey)
    #expect(running?.state == "active", "driver-t3-running")
    #expect(running?.link == "https://example.test/t", "driver-t3-running")
    #expect(running?.title == "Build", "driver-t3-running")
    let polled = Date().timeIntervalSince1970

    // agentLive does not change a t3 driver's label. Both sides are the same,
    // and both folds are inside pollSeconds (60) so they do not poll again.
    sink.reset()
    fold(threadKey, "t3", at: polled + 10, agent: true)
    #expect(driverLabel(detector, threadKey) == "active", "driver-t3-agent-live")
    #expect(sink.events.isEmpty, "driver-t3-agent-live")
    fold(threadKey, "t3", at: polled + 20, agent: false)
    #expect(driverLabel(detector, threadKey) == "active", "driver-t3-agent-not-live")
    #expect(sink.events.isEmpty, "driver-t3-agent-not-live")

    // One second short of pollSeconds the failed answer is ignored. At 60 it
    // lands: driver() is unknown, and there is still no `since`, so a later
    // fold does not open an orphan.
    try setMode("fail")
    fold(threadKey, "t3", at: polled + 59)
    Thread.sleep(forTimeInterval: 0.3)
    #expect(driverLabel(detector, threadKey) == "active", "driver-t3-poll-suppressed-at-59")
    #expect(!FileManager.default.fileExists(atPath: started), "driver-t3-poll-suppressed-at-59")
    fold(threadKey, "t3", at: polled + 60)
    #expect(waitLabel(detector, threadKey, "unknown") == "unknown", "driver-t3-poll-failed")
    sink.reset()
    let failedAt = Date().timeIntervalSince1970
    fold(threadKey, "t3", at: failedAt + 5_000)
    #expect(driverLabel(detector, threadKey) == "unknown", "driver-t3-poll-failed")
    #expect(sink.events.isEmpty, "driver-t3-poll-failed")

    // Not running: status idle, no active run.
    try setMode("idle")
    let afterFail = Date().timeIntervalSince1970
    fold(threadKey, "t3", at: afterFail + 60)
    #expect(waitLabel(detector, threadKey, "idle") == "idle", "driver-t3-not-running")
    #expect(detector.driver(threadKey)?.title == "Build", "driver-t3-not-running")
    let idled = Date().timeIntervalSince1970

    // status idle with an active run id still counts as running.
    try setMode("runid")
    fold(threadKey, "t3", at: idled + 60)
    #expect(waitLabel(detector, threadKey, "active") == "active", "driver-t3-running-via-active-run")
    #expect(detector.driver(threadKey)?.link == "", "driver-t3-running-via-active-run")
    #expect(detector.driver(threadKey)?.title == nil, "driver-t3-running-via-active-run")

    // Back to idle, then one cell each side of orphanIdleSeconds (600).
    // idleSince is the wall clock at the poll, so the fold clock is that clock
    // plus the offset. `polledIdle` is slightly after idleSince.
    try setMode("idle")
    let afterRun = Date().timeIntervalSince1970
    fold(threadKey, "t3", at: afterRun + 60)
    #expect(waitLabel(detector, threadKey, "idle") == "idle", "driver-t3-idle-before-600")
    let polledIdle = Date().timeIntervalSince1970
    sink.reset()
    fold(threadKey, "t3", at: polledIdle + 599)
    #expect(driverLabel(detector, threadKey) == "idle", "driver-t3-idle-before-600")
    #expect(sink.events.isEmpty, "driver-t3-idle-before-600")
    fold(threadKey, "t3", at: polledIdle + 600.5)
    let idleEvents = sink.events.map(\.kind)
    #expect(idleEvents == [.opened], "driver-t3-idle-after-600")
    #expect(openedFinding(threadKey)?.hasPrefix("The thread has been idle for ") == true, "driver-t3-idle-after-600")
    #expect(driverLabel(detector, threadKey) == "idle", "driver-t3-idle-after-600")

    // claude: agentLive, not a poll. goneSince uses the fold clock, so 599 and
    // 600 are exact. The first folds carry no CPU; the last one does, so the
    // orphan window is 0.3 cores.
    let claude = Detector(configFile: config, development: true, home: root.path, ncpu: 8, ramBytes: 16 * gib,
                          tickSeconds: 5, stored: ([], [], 1), persist: { sink.add($0, $1) })
    sink.reset()
    claude.fold(now: origin, seconds: 60, batch: batch(claudeKey, "claude", minute: origin, cpu: false, agent: true),
                processes: { _, _, _ in [] })
    #expect(driverLabel(claude, claudeKey) == nil, "driver-claude-agent-live")
    #expect(sink.events.isEmpty, "driver-claude-agent-live")
    claude.fold(now: origin + 1, seconds: 60, batch: batch(claudeKey, "claude", minute: origin, cpu: false, agent: false),
                processes: { _, _, _ in [] })
    #expect(driverLabel(claude, claudeKey) == "gone", "driver-claude-agent-not-live")
    #expect(sink.events.isEmpty, "driver-claude-gone-before-600")
    claude.fold(now: origin + 1 + 599, seconds: 60,
                batch: batch(claudeKey, "claude", minute: origin, cpu: false, agent: false),
                processes: { _, _, _ in [] })
    #expect(driverLabel(claude, claudeKey) == "gone", "driver-claude-gone-before-600")
    #expect(sink.events.isEmpty, "driver-claude-gone-before-600")
    claude.fold(now: origin + 1 + 600, seconds: 60,
                batch: batch(claudeKey, "claude", minute: origin, cpu: true, agent: false),
                processes: { _, _, _ in [] })
    #expect(driverLabel(claude, claudeKey) == "gone", "driver-claude-gone-at-600")
    #expect(sink.events.map(\.kind) == [.opened], "driver-claude-gone-at-600")
    #expect(openedFinding(claudeKey) == "The agent that started this workload has exited but its processes still use 0.3 cores and 0 KiB.",
            "driver-claude-gone-at-600")
}

// MARK: - Profiles

private func busyProject(seconds: Double = 60) -> WorkloadFold {
    WorkloadFold(cpuNs: UInt64(4 * seconds * 1e9), memBytes: 12 * gib, writtenBytes: 300 * (1 << 20), procs: 6)
}

/// The observe / measured pairs at ProfilesTests.swift (a run's quiet end, an
/// alert until the space is gone, back-to-back runs), `measured` with
/// `bytes == nil`, and one cell each side of `runQuietSeconds` (600),
/// `measureReuseSeconds` (900), `retainedMinGiB` (5) and `remeasureSeconds` (3600).
@Test func characterisationProfileTransitions() throws {
    let c = ProfileConfig()
    let busy = busyProject()
    let quiet = WorkloadFold(cpuNs: UInt64(0.3 * 60 * 1e9), writtenBytes: 4 * (1 << 20))

    // Below both run thresholds: no run.
    do {
        var book = ProfileBook()
        let step = book.observe(now: 1_000, seconds: 60, activity: [repo: quiet], config: c)
        #expect(book.active[repo] == nil, "profile-below-threshold")
        #expect(step.measure.isEmpty, "profile-below-threshold")
    }
    // A busy fold starts a run and asks for the size before it.
    var book = ProfileBook()
    let started = book.observe(now: 1_060, seconds: 60, activity: [repo: busy], config: c)
    #expect(book.active[repo]?.started == 1_000, "profile-run-starts")
    #expect(started.measure == [repo], "profile-run-starts")
    _ = book.measured(repo, bytes: 70 * gib, startedAt: 1_061, config: c)
    #expect(book.active[repo]?.sizeBefore == 70 * gib, "profile-size-before")

    // 599 seconds after the last busy fold the run is still active.
    // `runQuietSeconds` is 600.
    let stay = book.observe(now: 1_060 + 599, seconds: 60, activity: [:], config: c)
    #expect(book.active[repo] != nil, "profile-quiet-at-599")
    #expect(stay.measure.isEmpty, "profile-quiet-at-599")
    let ended = book.observe(now: 1_060 + 600, seconds: 60, activity: [:], config: c)
    #expect(book.active[repo] == nil, "profile-quiet-at-600")
    #expect(book.settling[repo]?.ended == 1_060, "profile-quiet-at-600")
    #expect(ended.measure == [repo], "profile-quiet-at-600")
    let done = book.measured(repo, bytes: 71 * gib, startedAt: 1_060 + 600 + 1, config: c)
    let run = try #require(done.completed.first)
    #expect(run.started == 1_000, "profile-quiet-end")
    #expect(run.ended == 1_060, "profile-quiet-end")
    #expect(run.sizeBefore == 70 * gib, "profile-quiet-end")
    #expect(run.sizeAfter == 71 * gib, "profile-quiet-end")
    #expect(run.retained == Int64(gib), "profile-quiet-end")
    #expect(book.alerts[repo] == nil, "profile-quiet-end")
    #expect(done.measure.isEmpty, "profile-quiet-end")

    // A size measured 900 seconds ago is reused. 901 asks for a new walk.
    // `measureReuseSeconds` is 900.
    let sizeAt = 1_060.0 + 600 + 1
    let reused = book.observe(now: sizeAt + 900, seconds: 60, activity: [repo: busy], config: c)
    #expect(reused.measure.isEmpty, "profile-reuse-at-900")
    #expect(book.active[repo]?.sizeBefore == 71 * gib, "profile-reuse-at-900")

    var fresh = ProfileBook()
    _ = fresh.observe(now: 1_060, seconds: 60, activity: [repo: busy], config: c)
    _ = fresh.measured(repo, bytes: 70 * gib, startedAt: 1_061, config: c)
    _ = fresh.observe(now: 1_060 + 600, seconds: 60, activity: [:], config: c)
    _ = fresh.measured(repo, bytes: 71 * gib, startedAt: sizeAt, config: c)
    let again = fresh.observe(now: sizeAt + 901, seconds: 60, activity: [repo: busy], config: c)
    #expect(again.measure == [repo], "profile-reuse-at-901")
    #expect(fresh.active[repo]?.sizeBefore == nil, "profile-reuse-at-901")

    // measured with bytes == nil completes the run and files no alert.
    var failed = ProfileBook()
    _ = failed.observe(now: 1_060, seconds: 60, activity: [repo: busy], config: c)
    _ = failed.observe(now: 1_060 + 600, seconds: 60, activity: [:], config: c)
    let nilWalk = failed.measured(repo, bytes: nil, startedAt: 1_060 + 601, config: c)
    #expect(nilWalk.completed.count == 1, "profile-measured-nil")
    #expect(nilWalk.completed.first?.sizeBefore == nil, "profile-measured-nil")
    #expect(nilWalk.completed.first?.sizeAfter == nil, "profile-measured-nil")
    #expect(nilWalk.completed.first?.retained == nil, "profile-measured-nil")
    #expect(nilWalk.completed.first?.ended == 1_060, "profile-measured-nil")
    #expect(nilWalk.measure.isEmpty, "profile-measured-nil")
    #expect(failed.alerts.isEmpty, "profile-measured-nil")
    #expect(failed.settling[repo] == nil, "profile-measured-nil")
    #expect(failed.sizes[repo] == nil, "profile-measured-nil")

    // 5 GiB kept is the floor (`retainedMinGiB`). One byte under it is not an alert.
    let floor = UInt64(c.retainedMinGiB * ProfileConfig.gib)
    func kept(_ extra: UInt64) -> RetainedAlert? {
        var book = ProfileBook()
        _ = book.observe(now: 2_000, seconds: 60, activity: [repo: busy], config: c)
        _ = book.measured(repo, bytes: 70 * gib, startedAt: 2_000, config: c)
        _ = book.observe(now: 2_000 + 600, seconds: 60, activity: [:], config: c)
        _ = book.measured(repo, bytes: 70 * gib + extra, startedAt: 2_000 + 601, config: c)
        return book.alerts[repo]
    }
    #expect(kept(floor - 1) == nil, "profile-retained-under-5gib")
    let flagged = try #require(kept(floor))
    #expect(flagged.retainedBytes == Int64(floor), "profile-retained-at-5gib")
    #expect(flagged.limitBytes == floor, "profile-retained-at-5gib")
    #expect(flagged.kind == .run, "profile-retained-at-5gib")
    #expect(flagged.baselineBytes == 70 * gib, "profile-retained-at-5gib")
    #expect(flagged.sizeBytes == 70 * gib + floor, "profile-retained-at-5gib")

    // The alert stands, the project is measured again at `remeasureSeconds`
    // (3600), and it clears at or under the baseline plus half the limit.
    var standing = ProfileBook()
    _ = standing.observe(now: 3_000, seconds: 60, activity: [repo: busy], config: c)
    _ = standing.measured(repo, bytes: 70 * gib, startedAt: 3_000, config: c)
    _ = standing.observe(now: 3_000 + 600, seconds: 60, activity: [:], config: c)
    let afterAt = 3_000 + 601.0
    _ = standing.measured(repo, bytes: 77 * gib, startedAt: afterAt, config: c)
    #expect(standing.alerts[repo]?.retainedBytes == Int64(7 * gib), "profile-alert-stands")
    #expect(standing.alerts[repo]?.limitBytes == floor, "profile-alert-stands")
    let early = standing.observe(now: afterAt + 3599, seconds: 60, activity: [:], config: c)
    #expect(early.measure.isEmpty, "profile-remeasure-at-3599")
    let due = standing.observe(now: afterAt + 3600, seconds: 60, activity: [:], config: c)
    #expect(due.measure == [repo], "profile-remeasure-at-3600")
    let half = floor / 2
    _ = standing.measured(repo, bytes: 70 * gib + half + 1, startedAt: afterAt + 3600, config: c)
    #expect(standing.alerts[repo]?.sizeBytes == 70 * gib + half + 1, "profile-alert-above-half")
    #expect(standing.observe(now: afterAt + 3600 + 3600, seconds: 60, activity: [:], config: c).measure == [repo],
            "profile-alert-above-half")
    _ = standing.measured(repo, bytes: 70 * gib + half, startedAt: afterAt + 7200, config: c)
    #expect(standing.alerts[repo] == nil, "profile-alert-at-half")

    // Back-to-back runs keep their own sizes. The second walk is requested
    // because the first measurement also fills the second run's size before.
    var back = ProfileBook()
    _ = back.observe(now: 4_000, seconds: 60, activity: [repo: busy], config: c)
    _ = back.observe(now: 4_600, seconds: 60, activity: [:], config: c)
    _ = back.observe(now: 4_660, seconds: 60, activity: [repo: busy], config: c)
    _ = back.observe(now: 5_260, seconds: 60, activity: [:], config: c)
    let first = back.measured(repo, bytes: 1 * gib, startedAt: 4_001, config: c)
    let second = back.measured(repo, bytes: 7 * gib, startedAt: 5_261, config: c)
    #expect(first.completed.map(\.ended) == [4_000], "profile-back-to-back")
    #expect(first.completed.first?.sizeAfter == 1 * gib, "profile-back-to-back")
    #expect(first.measure == [repo], "profile-back-to-back")
    #expect(second.completed.map(\.ended) == [4_660], "profile-back-to-back")
    #expect(second.completed.first?.sizeBefore == 1 * gib, "profile-back-to-back")
    #expect(second.completed.first?.sizeAfter == 7 * gib, "profile-back-to-back")
    #expect(back.runs[repo]?.map(\.ended) == [4_000, 4_660], "profile-back-to-back")
    #expect(back.alerts[repo]?.retainedBytes == Int64(6 * gib), "profile-back-to-back")
}

// MARK: - Census

private struct MemVolume: VolumeFS {
    var id: [String: VolumeID]
    var entries: [String: [VolumeEntry]]
    var blocked: Set<String> = []

    func volumeID(_ path: String) -> VolumeID? {
        if blocked.contains(path) { return nil }
        return id[path]
    }

    func readDir(_ path: String) -> [VolumeEntry]? {
        if blocked.contains(path) { return nil }
        return entries[path]
    }
}

@Test func characterisationCensusTransitions() throws {
    let tree = OccupancyTree()
    tree.setScanning(true)
    #expect(tree.view().scanning == true, "census-scanning-before-restore")
    let remembered = OccupancyView(scanning: true, measuredAt: 12, partial: true, blockedCount: 1,
                                   blocked: ["/vol/secret"], windowSeconds: 9, tree: nil)
    tree.restore(remembered)
    #expect(tree.view().scanning == false, "census-restore-clears-scanning")
    #expect(tree.view().windowSeconds == 0, "census-restore-clears-scanning")
    #expect(tree.view().measuredAt == 12, "census-restore-clears-scanning")
    #expect(tree.view().partial == true, "census-restore-clears-scanning")
    #expect(tree.view().blocked == ["/vol/secret"], "census-restore-clears-scanning")

    let cache = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t56-census-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: cache) }
    let volume = VolumeID(a: 1, b: 1)
    let fs = MemVolume(
        id: ["/vol": volume, "/vol/a": volume],
        entries: ["/vol": [VolumeEntry(name: "a", bytes: 0, isDirectory: true),
                           VolumeEntry(name: "note", bytes: 8, isDirectory: false)],
                  "/vol/a": [VolumeEntry(name: "f", bytes: 4, isDirectory: false)]]
    )
    let store = CensusStore(directory: cache, identity: .init(root: "/vol", volume: volume))
    var walk = CensusStore.Walk(startedAt: Date(timeIntervalSince1970: 50), progress: VolumeWalk.Progress(root: "/vol"))
    let advanced = walk.progress.advance(volumeID: volume, fs: fs)
    #expect(advanced, "census-checkpoint-cursor")
    try store.checkpoint(&walk)
    let loadedOpt = try store.loadWalk(completed: nil)
    let loaded = try #require(loadedOpt)
    #expect(loaded.progress.cursor.stack.last?.path == "/vol/a", "census-checkpoint-cursor")
    #expect(loaded.id == walk.id, "census-checkpoint-cursor")
    #expect(loaded.progress.cursor.directories == 1, "census-checkpoint-cursor")
}

// MARK: - Location jobs

private func locationFlag<T>(_ monitor: LocationMonitor, _ name: String, as type: T.Type) -> T? {
    Mirror(reflecting: monitor).children.first { $0.label == name }?.value as? T
}

/// `resolving` and `inFlight` are private. Mirror reads them after `settle`
/// without a product change. Each job is also run on the failure path, which
/// clears the same flag.
@Test func characterisationLocationJobs() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t56-loc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.path
    let cache = root.appendingPathComponent("cache").path
    try FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
    let spec = root.appendingPathComponent("locations.json").path
    try #"{"locations":[{"name":"cache","tool":"go","command":["tool","cache"]}]}"#
        .write(toFile: spec, atomically: true, encoding: .utf8)
    let configPath = root.appendingPathComponent("config.json").path
    let spyderURL = "http://127.0.0.1:9/api/v1/sim_inventory"
    try """
    {"locations":{"enabled":true,"spec":"\(spec)","builtin":false,"watch":false,"measure_seconds":0,\
    "spyder":{"enabled":true,"poll_seconds":0,"url":"\(spyderURL)"}}}
    """.write(toFile: configPath, atomically: true, encoding: .utf8)
    let configFile = ConfigFile(path: configPath, development: false, home: home)

    final class Probe: @unchecked Sendable {
        let lock = NSLock()
        var commands: [String] = []
        var walks: [String] = []
        var fetches: [String] = []
        var commandAnswer: String?
        var walkAnswer: UInt64?
        var fetchAnswer: Result<Data, LocationMonitor.FetchFailure> = .failure(.init("down"))
        func command(_ argv: [String]) -> String? {
            lock.lock(); commands.append(argv.joined(separator: " ")); let answer = commandAnswer; lock.unlock()
            return answer
        }
        func walk(_ path: String) -> UInt64? {
            lock.lock(); walks.append(path); let answer = walkAnswer; lock.unlock()
            return answer
        }
        func fetch(_ url: String) -> Result<Data, LocationMonitor.FetchFailure> {
            lock.lock(); fetches.append(url); let answer = fetchAnswer; lock.unlock()
            return answer
        }
    }
    let probe = Probe()
    let monitor = LocationMonitor(configFile: configFile, home: home, dataDirectory: root.appendingPathComponent("data").path,
                                  resolver: ProjectResolver(home: home), watchRoot: root.path,
                                  walk: { probe.walk($0) }, runCommand: { probe.command($0) }, fetch: { probe.fetch($0) },
                                  openFiles: { _ in [] })
    func fold(at now: Double, simulators: Bool = false) {
        monitor.fold(now: now, context: LocationContext(), hasSimulators: simulators)
        monitor.settle()
    }
    func resolving() -> Bool? { locationFlag(monitor, "resolving", as: Bool.self) }
    func inFlight() -> Set<String>? { locationFlag(monitor, "inFlight", as: Set<String>.self) }

    // resolve: the command returns a path. The flag is clear, and a fold 3599
    // seconds later does not resolve again. `resolveSeconds` is 3600.
    probe.commandAnswer = cache
    let first = Date().timeIntervalSince1970
    fold(at: first)
    #expect(resolving() == false, "location-resolve")
    #expect(inFlight()?.isEmpty == true, "location-resolve")
    #expect(monitor.snapshot().entries.first?.resolved?.paths == [cache], "location-resolve")
    #expect(monitor.snapshot().entries.first?.resolved?.error == nil, "location-resolve")
    let resolvedAt = Date().timeIntervalSince1970
    fold(at: resolvedAt + 3599)
    #expect(probe.commands.count == 1, "location-resolve-at-3599")
    #expect(resolving() == false, "location-resolve-at-3599")
    fold(at: resolvedAt + 3600)
    #expect(probe.commands.count == 2, "location-resolve-at-3600")
    #expect(resolving() == false, "location-resolve-at-3600")

    // measureLocation, success then a walk that fails. measure_seconds is 0,
    // so each fold after the flag clears walks again.
    let again = Date().timeIntervalSince1970
    probe.walkAnswer = 4 * gib
    let beforeWalks = probe.walks.count
    fold(at: again + 10_001)
    #expect(probe.walks.count == beforeWalks + 1, "location-measure")
    #expect(inFlight()?.contains("location:cache") == false, "location-measure")
    #expect(monitor.snapshot().entries.first?.state?.bytes == 4 * gib, "location-measure")
    probe.walkAnswer = nil
    fold(at: again + 10_002)
    #expect(probe.walks.count == beforeWalks + 2, "location-measure-failed")
    #expect(inFlight()?.contains("location:cache") == false, "location-measure-failed")
    #expect(monitor.snapshot().entries.first?.state?.bytes == 4 * gib, "location-measure-failed")
    // 🎯T60. The failed walk returns before the result lock. The next fold
    // walks again only when that return cleared the in-flight key.
    let walksAfterFail = probe.walks.count
    fold(at: again + 10_002.5)
    #expect(probe.walks.count == walksAfterFail + 1, "location-early-return")
    #expect(inFlight()?.contains("location:cache") == false, "location-early-return")
    #expect(monitor.snapshot().entries.first?.state?.bytes == 4 * gib, "location-early-return")

    // pollSpyder, success then failure. poll_seconds is 0.
    let inventory = #"{"schema_version":1,"devices":[],"runtimes":[]}"#
    probe.fetchAnswer = .success(Data(inventory.utf8))
    fold(at: again + 10_003)
    #expect(inFlight()?.contains("spyder") == false, "location-spyder")
    #expect(monitor.snapshot().spyder.error == nil, "location-spyder")
    #expect(monitor.snapshot().spyder.inventory?.devices.isEmpty == true, "location-spyder")
    probe.fetchAnswer = .failure(.init("connection refused"))
    fold(at: again + 10_004)
    #expect(inFlight()?.contains("spyder") == false, "location-spyder-failed")
    #expect(monitor.snapshot().spyder.error == "connection refused", "location-spyder-failed")
    // 🎯T60. A failed fetch returns before the success lock. poll_seconds is 0,
    // so the next fold fetches again only when that return cleared the key.
    let spyderFetches = { probe.fetches.filter { !$0.hasSuffix("sim_leases") }.count }
    let fetchesAfterFail = spyderFetches()
    fold(at: again + 10_004.5)
    #expect(spyderFetches() == fetchesAfterFail + 1, "location-fetch-failed-reschedule")
    #expect(inFlight()?.contains("spyder") == false, "location-fetch-failed-reschedule")
    #expect(monitor.snapshot().spyder.error == "connection refused", "location-fetch-failed-reschedule")

    // pollSimulatorLeases. The lease poll interval is 60 seconds.
    let leaseJSON = #"{"content":[{"type":"text","text":"{\"leases\":[{\"udid\":\"AAAAAAAA-BBBB-CCCC-DDDD-EEEEEEEEEEEE\",\"owner\":\"me\",\"project\":\"racing\",\"expires_at\":\"2099-01-01T00:00:00Z\"}]}"}]}"#
    probe.fetchAnswer = .success(Data(leaseJSON.utf8))
    fold(at: again + 10_005, simulators: true)
    #expect(inFlight()?.contains("simulator-leases") == false, "location-simulator-leases")
    let leases = monitor.currentSimulatorLeases(now: Date().timeIntervalSince1970)
    #expect(leases["sim:aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee"]?.owner == "me", "location-simulator-leases")
    let leasedAt = Date().timeIntervalSince1970
    func leaseFetches() -> Int { probe.fetches.filter { $0.hasSuffix("sim_leases") }.count }
    let fetches = leaseFetches()
    fold(at: leasedAt + 59, simulators: true)
    #expect(leaseFetches() == fetches, "location-simulator-at-59")
    #expect(inFlight()?.contains("simulator-leases") == false, "location-simulator-at-59")
    fold(at: leasedAt + 60, simulators: true)
    #expect(leaseFetches() == fetches + 1, "location-simulator-at-60")
    #expect(inFlight()?.contains("simulator-leases") == false, "location-simulator-at-60")
    probe.fetchAnswer = .failure(.init("leases down"))
    fold(at: leasedAt + 120, simulators: true)
    #expect(inFlight()?.contains("simulator-leases") == false, "location-simulator-failed")
    #expect(monitor.currentSimulatorLeases(now: Date().timeIntervalSince1970).isEmpty, "location-simulator-failed")
    // 🎯T60. The lease fetch failed and returned. The poll interval is 60s.
    let leasesAfterFail = leaseFetches()
    fold(at: leasedAt + 180, simulators: true)
    #expect(leaseFetches() == leasesAfterFail + 1, "location-fetch-failed-leases")
    #expect(inFlight()?.contains("simulator-leases") == false, "location-fetch-failed-leases")
    #expect(monitor.currentSimulatorLeases(now: Date().timeIntervalSince1970).isEmpty, "location-fetch-failed-leases")

    // A command that names no path still clears the flag. Rewriting the spec
    // drops resolvedAt back, so the next fold resolves again.
    probe.commandAnswer = nil
    try #"{"locations":[{"name":"cache","tool":"go","command":["tool","missing"]}]}"#
        .write(toFile: spec, atomically: true, encoding: .utf8)
    fold(at: Date().timeIntervalSince1970 + 10_000)
    #expect(resolving() == false, "location-resolve-failed")
    #expect(monitor.snapshot().entries.first?.resolved?.error == "`tool missing` gave no path", "location-resolve-failed")
    // 🎯T60. The failed command returns before the success write. resolveSeconds
    // is 3600, so the next hour resolves again only when that return cleared the flag.
    let commandsAfterFail = probe.commands.count
    fold(at: Date().timeIntervalSince1970 + 3_600)
    #expect(probe.commands.count == commandsAfterFail + 1, "location-early-return-resolve")
    #expect(resolving() == false, "location-early-return-resolve")
    #expect(monitor.snapshot().entries.first?.resolved?.error == "`tool missing` gave no path", "location-early-return-resolve")

    // measureCandidate. Two distinct runs write under a tool folder; the
    // second fold walks it. A nil walk still drops the in-flight key.
    let watchedSpec = root.appendingPathComponent("watched.json").path
    try #"{"locations":[]}"#.write(toFile: watchedSpec, atomically: true, encoding: .utf8)
    let watchedConfig = root.appendingPathComponent("watched-config.json").path
    try """
    {"locations":{"enabled":true,"spec":"\(watchedSpec)","builtin":false,"watch":true,"spyder":{"enabled":false}}}
    """.write(toFile: watchedConfig, atomically: true, encoding: .utf8)
    // home is not under /var/folders. A temporary directory is rewritten to
    // /private/var/folders/<a>/<b>/T/<name>, which is the candidate root, so the
    // tool folder would never be the thing that is walked.
    let candidateHome = "/Users/me"
    let watchedFile = ConfigFile(path: watchedConfig, development: false, home: candidateHome)
    let candidate = candidateHome + "/.cache/tool"
    final class CandidateProbe: @unchecked Sendable {
        let lock = NSLock()
        var walks: [String] = []
        var answer: UInt64? = 8 * gib
        func walk(_ path: String) -> UInt64? {
            lock.lock(); walks.append(path); let answer = self.answer; lock.unlock()
            return answer
        }
    }
    let candidates = CandidateProbe()
    try FileManager.default.createDirectory(at: root.appendingPathComponent("watch"), withIntermediateDirectories: true)
    let candidateMonitor = LocationMonitor(
        configFile: watchedFile, home: candidateHome, dataDirectory: root.appendingPathComponent("data2").path,
        resolver: ProjectResolver(home: candidateHome), watchRoot: root.appendingPathComponent("watch").path,
        walk: { candidates.walk($0) }, openFiles: { _ in [candidate + "/obj/a.o"] },
        load: { _ in nil }, save: { _, _ in }
    )
    func candidateFold(_ started: Double, at: Double) {
        var context = LocationContext()
        context.active = [repo: started]
        context.projects = [repo]
        context.processes = [repo: [(pid: 1, name: "cc")]]
        candidateMonitor.fold(now: at, context: context)
        candidateMonitor.settle()
    }
    // The candidate scan itself runs at most every candidateScanSeconds (600),
    // and that clock is the fold's `now`. Two runs, one scan apart, are what
    // makes the root due. A one-second cell on each side of candidateMeasureSeconds
    // (21600) cannot be driven: the scan that observes the near side stores
    // candidateScanAt, and the next scan is suppressed for 600 seconds, which
    // is wider than the boundary.
    candidateFold(10, at: 1_000)
    #expect(candidates.walks.isEmpty, "location-candidate-not-yet")
    candidateFold(20, at: 1_600)
    #expect(candidates.walks == [candidate], "location-candidate")
    #expect(locationFlag(candidateMonitor, "inFlight", as: Set<String>.self)?.contains("candidate:" + candidate) == false,
            "location-candidate")
    let views = candidateMonitor.candidateViews(all: true)
    #expect(views.first?.candidate.lastBytes == 8 * gib, "location-candidate")
    candidates.answer = nil
    let measuredAt = Date().timeIntervalSince1970
    candidateFold(30, at: measuredAt + 22_200)
    #expect(candidates.walks == [candidate, candidate], "location-candidate-failed")
    #expect(locationFlag(candidateMonitor, "inFlight", as: Set<String>.self)?.contains("candidate:" + candidate) == false,
            "location-candidate-failed")
    #expect(candidateMonitor.candidateViews(all: true).first?.candidate.lastBytes == 8 * gib, "location-candidate-failed")
    // 🎯T60. The nil walk returns before the result lock. The next scan is 600s
    // later and the size is still due, so it walks again only when that return
    // cleared the key.
    let candidateWalks = candidates.walks.count
    candidateFold(40, at: measuredAt + 22_800)
    #expect(candidates.walks.count == candidateWalks + 1, "location-walk-failed-reschedule")
    #expect(locationFlag(candidateMonitor, "inFlight", as: Set<String>.self)?.contains("candidate:" + candidate) == false,
            "location-walk-failed-reschedule")
    #expect(candidateMonitor.candidateViews(all: true).first?.candidate.lastBytes == 8 * gib, "location-walk-failed-reschedule")
}
