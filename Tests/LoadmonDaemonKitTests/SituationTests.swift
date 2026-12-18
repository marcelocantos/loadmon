// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// The work-laptop feedback of 18 Dec 2026, items 3 to 6. One class of fault: a situation's identity
/// and history lived in the incident id and the wall clock, so flicker and gaps manufactured new
/// situations. The book now keeps one record per (rule, workload), judged in sampled seconds.

private let gib = 1024.0 * 1024.0 * 1024.0
private let t0 = 1_800_000_000.0
private let vm = "svc:docker-vm"
private let ownersNotify = """
{"notify": {"on_resolve": ["critical"], "reopen_same_situation_seconds": 86400, "materiality": 1.5,
 "ignore_lost_baseline": true}}
"""

private func ownersPolicy(_ json: String = ownersNotify) throws -> NotifyPolicy {
    try #require(DaemonConfig.parse(Data(json.utf8), development: false, home: "/Users/x").notify)
}

/// What the daemon does per fold, without the kernel: step the book, then ask it for the hints.
private struct Flow {
    var book = IncidentBook()
    var rules = RuleConfig()
    var policy: NotifyPolicy?
    var wall = t0
    var hints: [SentinelHint] = []
    var suppressed = 0
    var ids = Set<Int64>()
    var events: [IncidentEvent] = []

    init(policy: NotifyPolicy?, rules: RuleConfig = RuleConfig()) {
        self.policy = policy
        self.rules = rules
        self.rules.clearAfterSeconds = 120
        self.rules.cooldownSeconds = 60
    }

    /// One sampled minute (or `sampled` seconds) of a mem_pressure condition on the VM.
    mutating func fold(_ pressure: Bool, footprint: Double = 24.6 * gib, severity: Severity = .warn,
                       sampled: Double = 60, wall jump: Double? = nil, rule: RuleName = .memPressure) {
        wall += jump ?? sampled
        let pair = PairKey(workload: vm, rule: rule)
        let finding = Finding(workload: vm, rule: rule, severity: severity,
                              evidence: Evidence(window: 120, finding: "pressure", numbers: ["mem_bytes": footprint]))
        let evaluation = Evaluation(system: SystemState(), findings: pressure ? [finding] : [],
                                    clears: pressure ? [] : [pair], loaded: [])
        var step = book.step(now: wall, evaluation: evaluation, live: [vm], rules: rules, sampled: sampled)
        record(&step)
    }

    /// A dark wake: the wall clock jumps, two seconds are sampled, and no clear is accepted.
    mutating func darkWake(wall jump: Double, covered: Double = 2) {
        wall += jump
        var step = book.step(now: wall, evaluation: Evaluation(system: SystemState(), findings: [], clears: [], loaded: []),
                             live: [vm], rules: rules, sampled: 0, acceptClears: false, covered: covered)
        record(&step)
    }

    private mutating func record(_ step: inout IncidentStep) {
        let decision = book.decideHints(&step, distinctReopen: false, policy: policy, now: wall, rules: rules)
        hints += decision.hints
        suppressed += decision.suppressed
        events += step.events
        for event in step.events { ids.insert(event.incidentID) }
    }
}

/// #53, #56, #66 and #68: 24.6 GiB flat for four days while system pressure moved between
/// normal and warn. Each return after the cooldown opened a new id and, with no memory of the
/// situation, a new hint.
@Test func aFlatFootprintUnderFlickeringPressureIsOneSituationAndOneHint() throws {
    var flow = Flow(policy: try ownersPolicy())
    for cycle in 0..<6 {
        for _ in 0..<3 { flow.fold(true, footprint: (24.6 + 0.1 * Double(cycle % 3)) * gib) }
        for _ in 0..<6 { flow.fold(false) }
    }
    #expect(flow.ids.count >= 4, "the rig must manufacture new ids, or it proves nothing")
    #expect(flow.hints == [SentinelHint(kind: .incidentOpened, id: "1")])
    #expect(flow.suppressed >= 3)
}

@Test func theSituationRemembersAcrossASleepAndExpiresInSampledTime() throws {
    var flow = Flow(policy: try ownersPolicy())
    for _ in 0..<3 { flow.fold(true) }
    for _ in 0..<6 { flow.fold(false) }
    #expect(flow.hints.count == 1)
    // Three days of wall clock with twenty sampled seconds is not a day of memory.
    flow.darkWake(wall: 3 * 86400, covered: 20)
    for _ in 0..<3 { flow.fold(true) }
    #expect(flow.hints.count == 1, "a sleep manufactured a new situation")
    for _ in 0..<6 { flow.fold(false) }
    // Twenty-six sampled hours later the old hint has aged out: the same footprint is news again.
    for _ in 0..<26 { flow.fold(false, sampled: 3600) }
    for _ in 0..<3 { flow.fold(true) }
    #expect(flow.hints.count == 2)
}

@Test func theSituationSurvivesARestartThroughTheStoredIncidentsAndProgress() throws {
    var flow = Flow(policy: try ownersPolicy())
    for _ in 0..<3 { flow.fold(true) }
    for _ in 0..<6 { flow.fold(false) }
    let resolved = try #require(flow.book.lastResolved.values.first)
    var reborn = Flow(policy: flow.policy)
    reborn.book = IncidentBook(open: [], lastResolved: [resolved], nextID: flow.book.nextID)
    reborn.book.restore(flow.book.progress)
    reborn.wall = flow.wall
    for _ in 0..<3 { reborn.fold(true) }
    #expect(reborn.hints.isEmpty, "a restart forgot the hinted situation")
    #expect(reborn.ids.count >= 1)
}

/// Item 3.2: the cause is the workload's footprint, and system pressure is only the trigger.
@Test func aFootprintWithinFivePercentIsTheSameSituationEvenWhenMaterialityIsTiny() throws {
    let keen = try ownersPolicy(#"{"notify": {"on_resolve": ["critical"], "reopen_same_situation_seconds": 86400, "materiality": 1.01}}"#)
    var flow = Flow(policy: keen)
    for _ in 0..<3 { flow.fold(true, footprint: 24.6 * gib) }
    for _ in 0..<6 { flow.fold(false) }
    for _ in 0..<3 { flow.fold(true, footprint: 24.6 * 1.04 * gib) }
    #expect(flow.hints.count == 1)
    for _ in 0..<6 { flow.fold(false) }
    for _ in 0..<3 { flow.fold(true, footprint: 24.6 * 1.20 * gib) }
    #expect(flow.hints.count == 2, "a footprint 20% larger is a worse situation")
}

@Test func aFootprintThatShrankIsNotAHint() throws {
    var flow = Flow(policy: try ownersPolicy())
    for _ in 0..<3 { flow.fold(true, footprint: 24.6 * gib) }
    for _ in 0..<6 { flow.fold(false) }
    for _ in 0..<3 { flow.fold(true, footprint: 12 * gib) }
    #expect(flow.hints.count == 1)
}

@Test func aFootprintThatDoublesIsAHintAndSoIsAHigherSeverityOnARuleWithItsOwnMagnitude() throws {
    var flow = Flow(policy: try ownersPolicy())
    for _ in 0..<3 { flow.fold(true, footprint: 24.6 * gib) }
    for _ in 0..<6 { flow.fold(false) }
    for _ in 0..<3 { flow.fold(true, footprint: 50 * gib) }
    #expect(flow.hints.count == 2)
    for _ in 0..<6 { flow.fold(false) }
    // Pressure going critical at the footprint already hinted is the trigger moving, not news.
    for _ in 0..<3 { flow.fold(true, footprint: 50 * gib, severity: .critical) }
    #expect(flow.hints.count == 2)
}

@Test func withoutNotifyEveryOpenIsStillAHint() throws {
    var flow = Flow(policy: nil)
    for _ in 0..<3 { flow.fold(true) }
    for _ in 0..<6 { flow.fold(false) }
    for _ in 0..<3 { flow.fold(true) }
    #expect(flow.hints.filter { $0.kind == .incidentOpened }.count == 2)
    #expect(flow.suppressed == 0)
}

/// Item 3.3: resolve only after the pressure has been normal for a sustained period.
@Test func aSustainedNormalIsRequiredBeforeMemPressureResolves() throws {
    var rules = RuleConfig()
    rules.clearAfterByRule[.memPressure] = 1800
    var flow = Flow(policy: nil, rules: rules)
    flow.rules.clearAfterByRule[.memPressure] = 1800
    for _ in 0..<3 { flow.fold(true) }
    for _ in 0..<20 { flow.fold(false) }
    #expect(!flow.events.contains { $0.kind == .resolve }, "twenty normal minutes is not sustained")
    for _ in 0..<3 { flow.fold(true) }
    #expect(flow.ids.count == 1)
    for _ in 0..<32 { flow.fold(false) }
    #expect(flow.events.contains { $0.kind == .resolve })
}

@Test func theConfigKeyForASustainedClearParses() throws {
    let config = try DaemonConfig.parse(Data(#"{"rules": {"mem_pressure": {"clear_after_seconds": 1800}}}"#.utf8),
                                       development: false, home: "/Users/x")
    #expect(config.rules.clearAfter(.memPressure) == 1800)
    #expect(config.rules.clearAfter(.cpuRunaway) == config.rules.clearAfterSeconds)
}

// Item 4 at the rule: a workload missing from a fold is missing, never zero.

private func growthInput(_ readings: [Sampled<WorkloadFold>?], now: Double = t0) -> RuleInput {
    // One fold a minute for thirty minutes. nil: the workload is not in that fold at all.
    let count = readings.count
    let folds = (0..<count).map { index -> FoldPoint in
        var fold = FoldPoint(ts: now - Double(count - 1 - index) * 60, seconds: 60, systemCPUNs: 1, workloads: [:])
        if let reading = readings[index] { fold.workloads[vm] = reading }
        return fold
    }
    var rules = RuleConfig()
    rules.memGrowthSeconds = Double(count - 1) * 60
    return RuleInput(now: now, samples: [], folds: folds, kinds: [vm: "svc"], drivers: [:], ncpu: 16,
                     ramBytes: UInt64(128) << 30, tickSeconds: 5, rules: rules,
                     dev: DevConfig())
}

private func held(_ gibs: Double) -> Sampled<WorkloadFold> { .observed(WorkloadFold(memBytes: UInt64(gibs * gib))) }

@Test func aWorkloadAbsentFromTheFirstFoldIsNotAGrowthFromZero() {
    var readings: [Sampled<WorkloadFold>?] = Array(repeating: held(24.6), count: 31)
    readings[0] = nil
    readings[1] = .unobserved
    let evaluation = Rules.evaluate(growthInput(readings))
    #expect(!evaluation.findings.contains { $0.rule == .memGrowth })
}

@Test func anObservedStartOfZeroIsNeverAGrowthFinding() {
    var readings: [Sampled<WorkloadFold>?] = Array(repeating: held(24.6), count: 31)
    readings[0] = held(0)
    let evaluation = Rules.evaluate(growthInput(readings))
    #expect(!evaluation.findings.contains { $0.rule == .memGrowth })
}

@Test func aWorkloadAbsentFromTheNewestFoldNeitherFallsNorClears() {
    var readings: [Sampled<WorkloadFold>?] = (0..<31).map { held(16 + 8.6 * Double($0) / 30) }
    readings[30] = nil
    let evaluation = Rules.evaluate(growthInput(readings))
    for rule in [RuleName.memGrowth, .memPressure] {
        #expect(!evaluation.clears.contains(PairKey(workload: vm, rule: rule)), "\(rule) cleared on a missing fold")
    }
}

@Test func aMissingFoldInTheMiddleOfARealRiseStillShowsTheRealRise() throws {
    var readings: [Sampled<WorkloadFold>?] = (0..<31).map { held(16 + 8.6 * Double($0) / 30) }
    readings[12] = nil
    readings[13] = .unobserved
    let finding = try #require(Rules.evaluate(growthInput(readings)).findings.first { $0.rule == .memGrowth })
    let start = try #require(finding.evidence.numbers["mem_start_bytes"])
    #expect(start >= 16 * gib && start < 17 * gib, "the start is a real reading, not 0")
}

/// Item 9 meets Sentinel: `sen event` never reads stdin, so a detail payload on stdin goes to a child
/// that may already have exited. That is a dropped write, not a crashed daemon.
@Test func aChildThatNeverReadsItsStdinCannotCrashTheDaemon() {
    let payload = String(repeating: "x", count: 400)
    for _ in 0..<150 {
        let result = CommandRunner.run(["/usr/bin/true"], stdin: payload, timeout: 5, home: NSTemporaryDirectory())
        #expect(result.status == 0)
    }
}

/// Item 3.2, ruled by the owner: the system pressure level is only the trigger. A flat footprint under
/// warn and critical flicker is one situation, whether the flicker is inside one incident or across ids.
@Test func aFlatFootprintUnderWarnAndCriticalFlickerIsOneHint() throws {
    var flow = Flow(policy: try ownersPolicy())
    for cycle in 0..<6 {
        // Inside one incident the level flips warn, critical, warn.
        flow.fold(true, severity: .warn)
        flow.fold(true, severity: cycle % 2 == 0 ? .critical : .warn)
        flow.fold(true, severity: .warn)
        for _ in 0..<6 { flow.fold(false) }
        // And a return after the cooldown opens straight at critical.
        flow.fold(true, severity: .critical)
        flow.fold(true, severity: .critical)
        for _ in 0..<6 { flow.fold(false) }
    }
    #expect(flow.ids.count >= 4, "the rig must manufacture new ids, or it proves nothing")
    #expect(flow.hints == [SentinelHint(kind: .incidentOpened, id: "1")])
}

@Test func aBiggerFootprintAtCriticalIsStillAnEscalation() throws {
    var flow = Flow(policy: try ownersPolicy())
    for _ in 0..<3 { flow.fold(true, footprint: 24.6 * gib, severity: .warn) }
    flow.fold(true, footprint: 50 * gib, severity: .critical)
    #expect(flow.hints.map(\.kind) == [.incidentOpened, .incidentChanged])
}

@Test func aSeverityRiseOnARuleWithItsOwnMagnitudeStillHintsInsideTheBand() throws {
    var flow = Flow(policy: try ownersPolicy())
    for _ in 0..<3 { flow.fold(true, severity: .warn, rule: .diskWriter) }
    flow.fold(true, severity: .critical, rule: .diskWriter)
    #expect(flow.hints.map(\.kind) == [.incidentOpened, .incidentChanged])
}

@Test func aMemPressureCloseIsAnnouncedAtTheSeverityThePersonWasTold() throws {
    var flow = Flow(policy: try ownersPolicy())
    for _ in 0..<3 { flow.fold(true, severity: .critical) }
    for _ in 0..<6 { flow.fold(false) }
    #expect(flow.hints.map(\.kind) == [.incidentOpened, .incidentClosed])
}
