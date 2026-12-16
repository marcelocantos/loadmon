// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

/// Section 22 of docs/design.md: projects, runs, envelopes, quieting and retained space.

private let gib: UInt64 = 1 << 30
private let mib: UInt64 = 1 << 20
private let now = 1_800_000_000.0
private let step = 60.0
private let repo = "/Users/me/work/github.com/acme/racing"
private let thread = "t3:9c2b9c8d-3023-49a9-8e95-b1752404e9b4"
private let sibling = "t3:00000000-0000-4000-8000-0000000000aa"

// MARK: Projects

private struct FakeFS: ProjectFS {
    var entries: [String: GitEntry]
    var linked: [String: [String]] = [:]
    func gitEntry(_ directory: String) -> GitEntry? { entries[directory] }
    func worktrees(_ project: String) -> [String] { linked[project] ?? [] }
}

/// A volume that answers `stat` but never `open`: every lookup under `/Volumes/Storage` waits
/// until the test lets it go.
private final class HungFS: ProjectFS, @unchecked Sendable {
    let release = DispatchSemaphore(value: 0)
    func gitEntry(_ directory: String) -> GitEntry? {
        if directory.hasPrefix("/Volumes/Storage") {
            release.wait()
            return directory == "/Volumes/Storage/worktrees/racing" ? .file("gitdir: \(repo)/.git/worktrees/racing") : nil
        }
        return directory == repo ? .directory : nil
    }
    func worktrees(_ project: String) -> [String] { [] }
}

@Test func aHungVolumeDoesNotHoldUpAFold() {
    let fs = HungFS()
    let resolver = ProjectResolver(fs: fs, home: "/Users/me", volumes: .granted)
    let hung = "/Volumes/Storage/worktrees/racing"
    var started = Date()
    #expect(resolver.project(hung, within: 0.2) == nil)
    #expect(Date().timeIntervalSince(started) < 1)
    // While the worker is stuck, other uncached directories get no project, at once.
    usleep(300_000)
    started = Date()
    #expect(resolver.project("\(repo)/src", within: 0.2) == nil)
    #expect(resolver.project(of: [hung: 3, "\(repo)/src": 1], within: 0.2) == nil)
    #expect(Date().timeIntervalSince(started) < 0.1)
    // When the volume answers, the lookup finishes in the background and is cached.
    fs.release.signal()
    let deadline = Date().addingTimeInterval(5)
    while resolver.project(hung, within: 0.2) == nil, Date() < deadline { usleep(20_000) }
    #expect(resolver.project(hung, within: 0.2) == repo)
    #expect(resolver.project("\(repo)/src", within: 0.2) == repo)
}

@Test func aWorkingDirectoryMapsToTheMainWorkingTreeOfItsRepository() {
    let fs = FakeFS(entries: [
        repo: .directory,
        "/Users/me/.t3/worktrees/racing/autodrive": .file("gitdir: \(repo)/.git/worktrees/autodrive\n"),
        "/Volumes/Storage/worktrees/racing-3.28": .file("gitdir: \(repo)/.git/worktrees/racing-3.28"),
        "\(repo)/vendor/lib": .file("gitdir: ../../.git/modules/lib"),
        "/Users/me": .directory,
    ], linked: [repo: ["/Users/me/.t3/worktrees/racing/autodrive", "\(repo)/nested", "/Volumes/Storage/worktrees/racing-3.28"]])
    let resolver = ProjectResolver(fs: fs, home: "/Users/me", volumes: .granted)
    #expect(resolver.project(repo) == repo)
    #expect(resolver.project("\(repo)/Library/Bee/Android/Prj/IL2CPP/Gradle/launcher") == repo)
    // A linked worktree, on any volume, belongs to the repository it was made from.
    #expect(resolver.project("/Users/me/.t3/worktrees/racing/autodrive/Assets") == repo)
    #expect(resolver.project("/Volumes/Storage/worktrees/racing-3.28") == repo)
    // A submodule (relative gitdir) belongs to its superproject.
    #expect(resolver.project("\(repo)/vendor/lib/src") == repo)
    // The search stops at home: a dotfiles repository there is not a project.
    #expect(resolver.project("/Users/me/Documents") == nil)
    #expect(resolver.project("/Applications/Xcode.app/Contents/SharedFrameworks") == nil)
    #expect(resolver.project("/") == nil)
    // Roots for the size: the tree itself and the worktrees outside it.
    #expect(resolver.roots(repo) == [repo, "/Users/me/.t3/worktrees/racing/autodrive", "/Volumes/Storage/worktrees/racing-3.28"])
}

@Test func aWorkloadsProjectIsWhereMostOfItsProcessesWork() {
    let fs = FakeFS(entries: [repo: .directory, "/w/other": .directory])
    let resolver = ProjectResolver(fs: fs, home: "/Users/me")
    let cwds = [repo: 2, "\(repo)/Library": 1, "/w/other": 2,
                "/Applications/Xcode.app/Contents/SharedFrameworks/SwiftBuild.framework": 5]
    #expect(resolver.project(of: cwds) == repo)
    // A tie goes to the lower path, so the answer does not depend on dictionary order.
    #expect(resolver.project(of: [repo: 1, "/w/other": 1]) == repo)
    #expect(resolver.project(of: ["/Applications/Safari.app": 3]) == nil)
}

// MARK: Runs

private func busyFold(cores: Double = 4, writtenMiB: UInt64 = 300, memGiB: UInt64 = 12) -> WorkloadFold {
    WorkloadFold(cpuNs: UInt64(cores * step * 1e9), memBytes: memGiB * gib, writtenBytes: writtenMiB * mib, procs: 6)
}

private func config(_ edit: (inout ProfileConfig) -> Void = { _ in }) -> ProfileConfig {
    var c = ProfileConfig()
    edit(&c)
    return c
}

@Test func aRunLastsFromTheFirstBusyFoldToTheLastBeforeAQuietSpell() throws {
    var book = ProfileBook()
    let c = config()
    var t = now
    // An idle editor (0.3 cores, a little writing) does not start a run.
    _ = book.observe(now: t, seconds: step, activity: [repo: WorkloadFold(cpuNs: UInt64(0.3 * step * 1e9), writtenBytes: 4 * mib)], config: c)
    #expect(book.active[repo] == nil)
    t += step
    let first = book.observe(now: t, seconds: step, activity: [repo: busyFold()], config: c)
    #expect(book.active[repo]?.started == t - step)
    #expect(first.measure == [repo], "no recent size, so the size before is measured")
    for i in 1...29 {
        _ = book.observe(now: t + Double(i) * step, seconds: step, activity: [repo: busyFold(cores: i == 10 ? 9 : 4)], config: c)
    }
    let last = t + 29 * step
    _ = book.measured(repo, bytes: 70 * gib, startedAt: t + 1, config: c)
    #expect(book.active[repo]?.sizeBefore == 70 * gib)
    // Nine quiet minutes keep it going; the tenth ends it, at the last busy fold.
    for i in 1...9 { _ = book.observe(now: last + Double(i) * step, seconds: step, activity: [:], config: c) }
    #expect(book.active[repo] != nil)
    let end = book.observe(now: last + 10 * step, seconds: step, activity: [:], config: c)
    #expect(book.active[repo] == nil)
    #expect(end.measure == [repo], "the size after is measured once the run is quiet")
    #expect(book.settling[repo]?.ended == last)
    // A walk that began during the run is not the size after.
    let done = book.measured(repo, bytes: 71 * gib, startedAt: last + 10 * step + 1, config: c)
    let run = try #require(done.completed.first)
    #expect(run.started == t - step)
    #expect(run.ended == last)
    #expect(run.peakCores == 9)
    #expect(run.writtenBytes == 30 * 300 * mib)
    #expect(run.peakWrittenHourBytes == 30 * 300 * mib, "writes before the run do not count toward its peak hour")
    #expect(run.peakMemBytes == 12 * gib)
    #expect(run.retained == Int64(gib))
    #expect(book.runs[repo]?.count == 1)
    #expect(book.alerts.isEmpty, "1 GiB kept is under the 5 GiB minimum")

    // The next run within 15 minutes reuses that size as its size before: no walk.
    let next = book.observe(now: last + 12 * step, seconds: step, activity: [repo: busyFold()], config: c)
    #expect(next.measure.isEmpty)
    #expect(book.active[repo]?.sizeBefore == 71 * gib)
}

@Test func theEnvelopeIsThePeaksOfTheLatestRuns() throws {
    let runs = (0..<25).map { (i: Int) -> ProjectRun in
        let start = Double(i) * 10_000
        let length = Double(600 + i * 60)
        let peak: UInt64 = UInt64(i + 1) * gib
        let after: UInt64 = 50 * gib + UInt64(i) * mib
        return ProjectRun(project: repo, source: .live, started: start, ended: start + length, writtenBytes: 0,
                          peakWrittenHourBytes: peak, peakCores: Double(i), peakMemBytes: 8 * gib,
                          sizeBefore: 50 * gib, sizeAfter: after)
    }
    let book = ProfileBook(runs: runs)
    let envelope = try #require(book.envelope(repo, config: config()))
    #expect(envelope.runs == 20)
    #expect(envelope.peakWrittenHourBytes == 25 * gib)
    #expect(envelope.peakCores == 24)
    #expect(envelope.longestSeconds == Double(600 + 24 * 60))
    #expect(envelope.measuredRuns == 20)
    #expect(envelope.peakRetainedBytes == Int64(24 * mib))
    // The newest measured size stands as the project's size.
    #expect(book.sizes[repo]?.bytes == 50 * gib + 24 * mib)
}

// MARK: Quieting (rules)

/// Folds ending at `now`, all with the same load for `key`.
private func hour(_ load: [String: WorkloadFold], count: Int = 60) -> [FoldPoint] {
    (0..<count).map { index in
        FoldPoint(ts: now - Double(count - 1 - index) * step, seconds: step, systemCPUNs: UInt64(4 * step * 1e9), workloads: load)
    }
}

/// `fallingGiBPerHour`: free space ends at `free`, having fallen this fast over the hour.
private func samples(free: UInt64, fallingGiBPerHour: Double = 0) -> [SysPoint] {
    stride(from: now - 3600, through: now, by: 5).map { ts in
        let extra = UInt64(fallingGiBPerHour * Double(gib) * (now - ts) / 3600)
        return SysPoint(ts: ts, cpu: 30, mem: 50, memPressure: 1, swapBytes: 0, diskFreeBytes: free + extra)
    }
}

private func envelope(runs: Int, peakHourGiB: Double, peakCores: Double = 12, longest: Double = 3 * 3600) -> Envelope {
    Envelope((0..<runs).map { i in
        ProjectRun(project: repo, source: .seed, started: Double(i) * 100_000, ended: Double(i) * 100_000 + longest,
                   writtenBytes: 0, peakWrittenHourBytes: UInt64(peakHourGiB * Double(gib)), peakCores: peakCores,
                   peakMemBytes: 20 * gib)
    })
}

/// Incident 8 of 2026-11-14: `disk_writer` on the Stock Car Racing thread, 12.2 GiB written in an
/// hour, with 278 GiB free and a disk the 24-hour projection called low.
private func incidentEight(free: UInt64 = 278 * gib, fallingGiBPerHour: Double = 0, envelope: Envelope?, forceDisk: String? = "low",
                           profileConfig: ProfileConfig = ProfileConfig()) -> Evaluation {
    let perFold = UInt64(12.2 * Double(gib)) / 60
    var dev = DevConfig()
    dev.forceDiskState = forceDisk
    let views = envelope.map { [thread: ProfileView(project: repo, members: [thread], envelope: $0, runSeconds: 3000)] } ?? [:]
    return Rules.evaluate(RuleInput(
        now: now, samples: samples(free: free, fallingGiBPerHour: fallingGiBPerHour), folds: hour([thread: WorkloadFold(cpuNs: UInt64(2 * step * 1e9), writtenBytes: perFold)]),
        kinds: [thread: "t3"], drivers: [:], ncpu: 16, ramBytes: 128 * gib, tickSeconds: 5, rules: RuleConfig(),
        dev: dev, profiles: views, profileConfig: profileConfig
    ))
}

@Test func aReplayOfIncidentEightIsQuietUnderAProfileThatCoversIt() throws {
    // Without a profile, today's rule fires: that was incident 8.
    let bare = incidentEight(envelope: nil)
    #expect(bare.findings.map(\.rule) == [.diskWriter])

    // The project's runs have peaked at 18.6 GiB an hour; 12.2 is inside that.
    let quiet = incidentEight(envelope: envelope(runs: 3, peakHourGiB: 18.6))
    #expect(quiet.findings.isEmpty)
    let record = try #require(quiet.quiet.first)
    #expect(record.rule == .diskWriter)
    #expect(record.workload == thread)
    #expect(record.project == repo)
    #expect(record.measure == "written_bytes")
    #expect(abs(record.value - 12.2 * Double(gib)) < Double(mib))
    #expect(abs(record.limit - 18.6 * 1.25 * Double(gib)) < Double(mib))
    #expect(record.runs == 3)
    // Quiet clears an incident already open for the pair.
    #expect(quiet.clears.contains(PairKey(workload: thread, rule: .diskWriter)))

    // A profile still learning (two runs) quiets nothing.
    let learning = incidentEight(envelope: envelope(runs: 2, peakHourGiB: 18.6))
    #expect(learning.findings.map(\.rule) == [.diskWriter])
    #expect(learning.quiet.isEmpty)

    // Profiles off: the rule as before.
    var off = ProfileConfig()
    off.enabled = false
    #expect(incidentEight(envelope: envelope(runs: 3, peakHourGiB: 18.6), profileConfig: off).findings.map(\.rule) == [.diskWriter])
}

@Test func aBurstAboveTheProjectsHistoricalPeakStillFires() throws {
    let over = incidentEight(envelope: envelope(runs: 5, peakHourGiB: 8))
    let finding = try #require(over.findings.first)
    #expect(finding.rule == .diskWriter)
    #expect(finding.evidence.finding.contains("above project racing's usual"))
    #expect(finding.evidence.finding.contains("12.2 GiB in 60 min against at most 10.0 GiB in 60 min over its last 5 runs"))
    #expect(finding.evidence.numbers["profile_written_bytes_limit"] == 8 * 1.25 * Double(gib))
    #expect(over.quiet.isEmpty)
}

@Test func theFreeSpaceFloorBypassesEveryProfile() throws {
    // Inside the envelope, but under 60 GiB free: it fires, and says why the profile did not apply.
    let near = incidentEight(free: 50 * gib, envelope: envelope(runs: 10, peakHourGiB: 40))
    let finding = try #require(near.findings.first)
    #expect(finding.rule == .diskWriter)
    #expect(finding.evidence.finding.contains("but the disk has less than 60.0 GiB free, so its profile does not apply"))
    #expect(near.quiet.isEmpty)
    // Plenty free, but projected to fill within 3 hours: it says that, not the floor (🎯T4, incident 14).
    let projected = incidentEight(free: 186 * gib, fallingGiBPerHour: 100, envelope: envelope(runs: 10, peakHourGiB: 40), forceDisk: nil)
    let projectedText = try #require(projected.findings.first { $0.rule == .diskWriter }).evidence.finding
    #expect(projectedText.contains("but the disk is projected to fill within 111 min"))
    #expect(!projectedText.contains("less than 60.0 GiB free"))
    #expect(projected.quiet.isEmpty)
    // A critical disk is under the floor whatever the free space says.
    let critical = incidentEight(free: 200 * gib, envelope: envelope(runs: 10, peakHourGiB: 40), forceDisk: "critical")
    #expect(critical.findings.first?.severity == .critical)
    #expect(critical.quiet.isEmpty)
}

@Test func aRunLongerThanTheProjectsLongestIsNotQuietForRunaway() {
    func runaway(runSeconds: Double) -> Evaluation {
        let views = [thread: ProfileView(project: repo, members: [thread], envelope: envelope(runs: 4, peakHourGiB: 1, peakCores: 6, longest: 3 * 3600),
                                         runSeconds: runSeconds)]
        return Rules.evaluate(RuleInput(
            now: now, samples: samples(free: 400 * gib), folds: hour([thread: WorkloadFold(cpuNs: UInt64(3 * step * 1e9))], count: 121),
            kinds: [thread: "t3"], drivers: [:], ncpu: 16, ramBytes: 128 * gib, tickSeconds: 5, rules: RuleConfig(), profiles: views
        ))
    }
    #expect(runaway(runSeconds: 2.5 * 3600).quiet.map(\.rule) == [.cpuRunaway])
    let long = runaway(runSeconds: 5 * 3600)
    #expect(long.findings.map(\.rule) == [.cpuRunaway])
    #expect(long.findings.first?.evidence.finding.contains("a run of 5 h") == true)
}

@Test func profilesNeverQuietOrphansOrMemoryPressure() {
    #expect(!Rules.profiled.contains(.orphan))
    #expect(!Rules.profiled.contains(.memPressure))
    #expect(!Rules.profiled.contains(.diskRetained))
    #expect(!Rules.profiled.contains(.unattributed))
}

// MARK: Retained space

/// Completes one measured run that goes from `before` to `after`.
private func run(_ book: inout ProfileBook, at t: Double, before: UInt64, after: UInt64, c: ProfileConfig) -> ProfileBook.Step {
    _ = book.observe(now: t, seconds: step, activity: [repo: busyFold()], config: c)
    _ = book.measured(repo, bytes: before, startedAt: t, config: c)
    _ = book.observe(now: t + c.runQuietSeconds, seconds: c.runQuietSeconds, activity: [:], config: c)
    return book.measured(repo, bytes: after, startedAt: t + c.runQuietSeconds + 1, config: c)
}

@Test func spaceKeptAfterARunIsFlaggedUntilItIsGone() throws {
    var book = ProfileBook()
    let c = config()
    let step1 = run(&book, at: now, before: 70 * gib, after: 77 * gib, c: c)
    #expect(step1.completed.first?.retained == Int64(7 * gib))
    let alert = try #require(book.alerts[repo])
    #expect(alert.kind == .run)
    #expect(alert.limitBytes == 5 * gib)
    #expect(alert.finding.contains("Project racing kept 7.0 GiB more on disk after its run ended"))

    // It becomes one disk_retained finding on the project's key, within scope.
    let evaluation = Rules.evaluate(RuleInput(now: now, samples: samples(free: 300 * gib), folds: [], kinds: [:], drivers: [:],
                                              ncpu: 16, ramBytes: 128 * gib, tickSeconds: 5, rules: RuleConfig(),
                                              alerts: Array(book.alerts.values)))
    #expect(evaluation.findings.map(\.rule) == [.diskRetained])
    #expect(evaluation.findings.first?.workload == "project:\(repo)")
    var scope = ScopeConfig()
    scope.exempt = ["project:*"]
    let exempt = Rules.evaluate(RuleInput(now: now, samples: samples(free: 300 * gib), folds: [], kinds: [:], drivers: [:],
                                          ncpu: 16, ramBytes: 128 * gib, tickSeconds: 5, rules: RuleConfig(), scope: scope,
                                          alerts: Array(book.alerts.values)))
    #expect(exempt.findings.isEmpty)

    // While it stands, the project is measured again hourly; a size still high keeps it.
    let later = now + 2 * 3600
    #expect(book.observe(now: later, seconds: step, activity: [:], config: c).measure == [repo])
    _ = book.measured(repo, bytes: 76 * gib, startedAt: later, config: c)
    #expect(book.alerts[repo]?.sizeBytes == 76 * gib)
    // Cleaned up (under the baseline plus half the limit): the alert goes.
    #expect(book.observe(now: later + 3600, seconds: step, activity: [:], config: c).measure == [repo])
    _ = book.measured(repo, bytes: 72 * gib, startedAt: later + 3600, config: c)
    #expect(book.alerts[repo] == nil)
}

@Test func aProjectThatUsuallyKeepsMoreIsJudgedAgainstItsOwnPeak() throws {
    // Three measured runs that each kept 6 GiB (for example a build output that is replaced).
    let history = (0..<3).map { i in
        ProjectRun(project: repo, source: .live, started: Double(i) * 10_000, ended: Double(i) * 10_000 + 1800, writtenBytes: 0,
                   peakWrittenHourBytes: gib, peakCores: 4, peakMemBytes: gib, sizeBefore: 70 * gib, sizeAfter: 76 * gib)
    }
    var book = ProfileBook(runs: history)
    let c = config()
    _ = run(&book, at: now, before: 70 * gib, after: 77 * gib, c: c)
    #expect(book.alerts[repo] == nil, "7 GiB is within 1.25 times its usual 6 GiB")
    _ = run(&book, at: now + 10_000, before: 70 * gib, after: 79 * gib, c: c)
    let alert = try #require(book.alerts[repo])
    #expect(alert.limitBytes == UInt64(1.25 * Double(7 * gib)), "the 7 GiB run is now part of the history")
    #expect(alert.finding.contains("Its runs usually keep at most 7.0 GiB."))
}

@Test func retainedSpaceCreepingUpAcrossRunsIsFlagged() throws {
    var book = ProfileBook()
    let c = config()
    var size = 70 * gib
    for i in 0..<3 {
        _ = run(&book, at: now + Double(i) * 10_000, before: size, after: size + 2 * gib, c: c)
        size += 2 * gib
        if i < 2 { #expect(book.alerts[repo] == nil) }
    }
    let alert = try #require(book.alerts[repo])
    #expect(alert.kind == .creep)
    #expect(alert.retainedBytes == Int64(6 * gib))
    #expect(alert.baselineBytes == 70 * gib)
    #expect(alert.finding.contains("grew after each of its last 3 runs, by 6.0 GiB in all"))

    // A size that falls after a run breaks the streak.
    var other = ProfileBook()
    _ = run(&other, at: now, before: 70 * gib, after: 72 * gib, c: c)
    _ = run(&other, at: now + 10_000, before: 72 * gib, after: 71 * gib, c: c)
    _ = run(&other, at: now + 20_000, before: 71 * gib, after: 74 * gib, c: c)
    #expect(other.alerts.isEmpty)
}

// MARK: Seeding

@Test func seedingFromStoredMinutesIsReproducible() {
    let start = 1_794_645_600.0
    var minutes: [ProfileSeed.Minute] = []
    // Two bursts of the Stock Car Racing thread and a sibling thread in the same repository,
    // 40 minutes apart; idle minutes are not stored.
    for i in 0..<20 {
        minutes.append(.init(ts: start + Double(i) * 60, workload: thread, fold: busyFold(writtenMiB: 200)))
    }
    for i in 0..<15 {
        minutes.append(.init(ts: start + 3600 + Double(i) * 60, workload: thread, fold: busyFold(writtenMiB: 400)))
        minutes.append(.init(ts: start + 3600 + Double(i) * 60, workload: sibling, fold: busyFold(cores: 2, writtenMiB: 100)))
    }
    minutes.append(.init(ts: start, workload: "app:Firefox", fold: busyFold()))
    let projectOf = [thread: repo, sibling: repo]
    let runs = ProfileSeed.runs(minutes, projectOf: projectOf, until: start + 3 * 3600, config: config())
    #expect(runs.count == 2)
    #expect(runs.allSatisfy { $0.project == repo && $0.source == .seed && $0.sizeBefore == nil })
    #expect(runs[0].started == start && runs[0].ended == start + 20 * 60)
    #expect(runs[1].peakWrittenHourBytes == 15 * 500 * mib)
    #expect(runs[1].peakCores == 6, "both threads' load counts for the one project")
    // The same rows give the same runs, in any order.
    #expect(ProfileSeed.runs(minutes.reversed(), projectOf: projectOf, until: start + 3 * 3600, config: config()) == runs)
    // A run still going at `until` is left out.
    #expect(ProfileSeed.runs(minutes, projectOf: projectOf, until: start + 3600 + 10 * 60, config: config()).count == 1)
}

@Test func runsRoundTripThroughTheDatabaseAndSeedOnlyOnce() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-profiles-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = try Database(path: root.appendingPathComponent("loadmon.sqlite").path)
    defer { db.close() }
    #expect(db.schemaVersion == Schema.version)
    let runs = (0..<4).map { (i: Int) -> ProjectRun in
        let start = now + Double(i) * 1000
        let project = i == 3 ? "/w/other" : repo
        let before: UInt64? = i == 0 ? nil : 70 * gib
        let after: UInt64? = i == 0 ? nil : 71 * gib
        return ProjectRun(project: project, source: i == 0 ? .seed : .live, started: start, ended: start + 600,
                          writtenBytes: 3 * gib, peakWrittenHourBytes: 2 * gib, peakCores: 4.5, peakMemBytes: 6 * gib,
                          sizeBefore: before, sizeAfter: after)
    }
    try db.insertRuns(runs)
    #expect(db.loadRuns(perProject: 20) == runs)
    #expect(db.loadRuns(perProject: 2).filter { $0.project == repo } == Array(runs[1...2]))
    #expect(db.loadRuns(perProject: 20, source: .seed) == [runs[0]])
    #expect(db.meta("profiles_seeded_until") == nil)
    try db.setMeta("profiles_seeded_until", "123")
    #expect(db.meta("profiles_seeded_until") == "123")
}

@Test func profileConfigParsesAndRefusesNonsense() throws {
    let parsed = try DaemonConfig.parse(Data(#"{"profiles": {"enabled": false, "margin": 1.5, "min_runs": 2, "floor_gib": 40, "run_quiet_seconds": 30}}"#.utf8),
                                        development: false, home: "/Users/me")
    #expect(parsed.profiles.enabled == false)
    #expect(parsed.profiles.margin == 1.5)
    #expect(parsed.profiles.minRuns == 2)
    #expect(parsed.profiles.floorGiB == 40)
    #expect(parsed.profiles.runQuietSeconds == 30)
    for bad in [#"{"profiles": {"margin": 0.5}}"#, #"{"profiles": {"enabled": 1}}"#, #"{"profiles": {"creep_runs": 1}}"#,
                #"{"profiles": {"min_runs": 30}}"#] {
        #expect(throws: (any Error).self) { try DaemonConfig.parse(Data(bad.utf8), development: false, home: "/Users/me") }
    }
}

@Test func aDetectorFoldDoesNotWaitForTheProjectVolume() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-detector-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let config = ConfigFile(path: root.appendingPathComponent("config.json").path, development: true, home: root.path)
    let fs = HungFS()
    defer { fs.release.signal() }
    let detector = Detector(configFile: config, development: true, home: root.path, ncpu: 8, ramBytes: 16 * gib,
                            tickSeconds: 5, stored: ([], [], 1),
                            resolver: ProjectResolver(fs: fs, home: "/Users/me", volumes: .granted), persist: { _, _ in })
    var input = FoldBatch(minute: Int64(now))
    input.cwds = ["svc:worker": ["/Volumes/Storage/worktrees/racing": 1]]
    let batch = input
    let finished = DispatchSemaphore(value: 0)
    DispatchQueue.global().async {
        detector.fold(now: now, seconds: step, batch: batch) { _, _, _ in [] }
        finished.signal()
    }
    // The volume never answers, so a fold that waited for it would never finish. Two minutes
    // is enough for a fold that does not touch the volume even while the parallel forecast
    // cases occupy the process; a fold that waited would still be waiting (🎯T2.11).
    #expect(finished.wait(timeout: .now() + 120) == .success)
}

@Test(.enabled(if: geteuid() != 0))
func aProjectWithAnUnreadableSubdirectoryHasUnknownSize() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-unreadable-\(UUID())")
    let child = root.appendingPathComponent("child")
    try FileManager.default.createDirectory(at: child, withIntermediateDirectories: true)
    defer {
        _ = chmod(child.path, 0o700)
        try? FileManager.default.removeItem(at: root)
    }
    try Data(repeating: 0x5a, count: 64 * 1024).write(to: child.appendingPathComponent("file"))
    #expect((ProjectSize.directory(root.path) ?? 0) > 0)

    try #require(chmod(child.path, 0) == 0)
    #expect(ProjectSize.directory(root.path) == nil)
}

@Test func backToBackRunsKeepTheirOwnMeasurements() throws {
    var settings = config()
    settings.runQuietSeconds = 60
    var book = ProfileBook()
    let busy = [repo: busyFold()]
    _ = book.observe(now: now + 60, seconds: 60, activity: busy, config: settings)
    _ = book.observe(now: now + 120, seconds: 60, activity: [:], config: settings)
    _ = book.observe(now: now + 180, seconds: 60, activity: busy, config: settings)
    _ = book.observe(now: now + 240, seconds: 60, activity: [:], config: settings)

    let first = book.measured(repo, bytes: 1 * gib, startedAt: now + 61, config: settings)
    let second = book.measured(repo, bytes: 7 * gib, startedAt: now + 250, config: settings)
    #expect(first.completed.map(\.ended) == [now + 60])
    #expect(first.completed.first?.sizeAfter == 1 * gib)
    #expect(first.measure == [repo])
    #expect(second.completed.map(\.ended) == [now + 180])
    #expect(second.completed.first?.sizeBefore == 1 * gib)
    #expect(second.completed.first?.sizeAfter == 7 * gib)
    #expect(book.runs[repo]?.map(\.ended) == [now + 60, now + 180])
}

// MARK: Run phase (🎯T61)

/// Every value of `ProjectPhase` is a legal phase, and a fold or a walk moves a project
/// through each of them: idle, running, settling, settling with the next run going.
@Test func aProjectMovesThroughEveryPhaseAndNoOther() throws {
    var c = config()
    c.runQuietSeconds = 60
    var book = ProfileBook()
    #expect(book.phase(repo) == .idle)
    _ = book.observe(now: now + 60, seconds: 60, activity: [repo: busyFold()], config: c)
    guard case .running(let first) = book.phase(repo) else { Issue.record("not running"); return }
    #expect(first.before == .owed)
    _ = book.observe(now: now + 120, seconds: 60, activity: [:], config: c)
    guard case .settling(let oldest, let later, nil) = book.phase(repo) else { Issue.record("not settling"); return }
    #expect(oldest.ended == now + 60)
    #expect(later.isEmpty)
    _ = book.observe(now: now + 180, seconds: 60, activity: [repo: busyFold()], config: c)
    guard case .settling(_, _, let next?) = book.phase(repo) else { Issue.record("not settling with a run"); return }
    #expect(next.started == now + 120)
    #expect(next.before == .owed, "a run that starts while another settles does not reuse an old size")
    _ = book.measured(repo, bytes: 3 * gib, startedAt: now + 181, config: c)
    guard case .running(let second) = book.phase(repo) else { Issue.record("not running again"); return }
    #expect(second.before == .measured(3 * gib))
    _ = book.observe(now: now + 240, seconds: 60, activity: [:], config: c)
    _ = book.measured(repo, bytes: 4 * gib, startedAt: now + 241, config: c)
    #expect(book.phase(repo) == .idle)
    #expect(book.phases.isEmpty, "an idle project is not stored")
    // The walk began after the second run started, so it is the second run's size before, not the first's after.
    #expect(book.runs[repo]?.map(\.sizeAfter) == [nil, 4 * gib])
    #expect(book.runs[repo]?.map(\.sizeBefore) == [nil, 3 * gib])

    // The phase is built only from ended runs and the run in progress: 2 × 2 shapes, each a variant.
    let run = RunState(started: 1, lastActive: 2)
    let ended = ProjectRun(project: repo, source: .live, started: 0, ended: 1, writtenBytes: 0,
                           peakWrittenHourBytes: 0, peakCores: 0, peakMemBytes: 0)
    #expect(ProjectPhase(ended: [], run: nil) == .idle)
    #expect(ProjectPhase(ended: [], run: run) == .running(run))
    #expect(ProjectPhase(ended: [ended], run: nil) == .settling(oldest: ended, later: [], next: nil))
    #expect(ProjectPhase(ended: [ended, ended], run: run) == .settling(oldest: ended, later: [ended], next: run))
}

/// A walker that dies mid-measure never reports. The size stays owed, so the next fold asks
/// for it again, and the book converges to the run it would have reached without the loss.
@Test func aWalkerKilledMidMeasureIsAskedAgainAndConverges() throws {
    let c = config()
    // Killed while measuring the size before: the run in progress is the same once the retry reports.
    var reference = ProfileBook()
    var killed = ProfileBook()
    #expect(reference.observe(now: now, seconds: step, activity: [repo: busyFold()], config: c).measure == [repo])
    #expect(killed.observe(now: now, seconds: step, activity: [repo: busyFold()], config: c).measure == [repo])
    _ = reference.measured(repo, bytes: 70 * gib, startedAt: now + 1, config: c)
    #expect(reference.observe(now: now + step, seconds: step, activity: [repo: busyFold()], config: c).measure.isEmpty)
    // No report from the killed walk: the next fold owes the size still.
    let retry = killed.observe(now: now + step, seconds: step, activity: [repo: busyFold()], config: c)
    #expect(retry.measure == [repo])
    _ = killed.measured(repo, bytes: 70 * gib, startedAt: now + step + 1, config: c)
    #expect(killed.phase(repo) == reference.phase(repo))
    #expect(killed.observe(now: now + 2 * step, seconds: step, activity: [repo: busyFold()], config: c).measure.isEmpty)

    // Killed while measuring the size after: the completed run is the same once the retry reports.
    let quiet = now + 2 * step + c.runQuietSeconds
    _ = reference.observe(now: now + 2 * step, seconds: step, activity: [repo: busyFold()], config: c)
    #expect(reference.observe(now: quiet, seconds: c.runQuietSeconds, activity: [:], config: c).measure == [repo])
    #expect(killed.observe(now: quiet, seconds: c.runQuietSeconds, activity: [:], config: c).measure == [repo])
    let done = reference.measured(repo, bytes: 72 * gib, startedAt: quiet + 1, config: c)
    #expect(killed.observe(now: quiet + step, seconds: step, activity: [:], config: c).measure == [repo])
    let late = killed.measured(repo, bytes: 72 * gib, startedAt: quiet + step + 1, config: c)
    #expect(late.completed == done.completed)
    #expect(late.completed.first?.sizeBefore == 70 * gib)
    #expect(late.completed.first?.sizeAfter == 72 * gib)
    #expect(killed.phase(repo) == .idle)
    #expect(killed.runs == reference.runs)
    #expect(killed.owed(now: quiet + 2 * step, config: c).isEmpty)
}

/// A failed walk is a report: it settles the size it was asked for, before or after, as
/// unavailable, and the walker is not asked again for it.
@Test func aFailedWalkSettlesTheSizeItWasOwed() throws {
    var c = config()
    c.runQuietSeconds = 60
    var book = ProfileBook()
    _ = book.observe(now: now, seconds: step, activity: [repo: busyFold()], config: c)
    let failedBefore = book.measured(repo, bytes: nil, startedAt: now + 1, config: c)
    #expect(failedBefore.measure.isEmpty)
    #expect(book.phase(repo).run?.before == .unavailable)
    #expect(book.observe(now: now + step, seconds: step, activity: [repo: busyFold()], config: c).measure.isEmpty)
    #expect(book.observe(now: now + 2 * step, seconds: step, activity: [:], config: c).measure == [repo])
    let failedAfter = book.measured(repo, bytes: nil, startedAt: now + 2 * step + 1, config: c)
    let run = try #require(failedAfter.completed.first)
    #expect(run.sizeBefore == nil)
    #expect(run.sizeAfter == nil)
    #expect(book.phase(repo) == .idle)
    #expect(book.owed(now: now + 3 * step, config: c).isEmpty)
    #expect(book.alerts.isEmpty)
}

/// Stored runs, as rows written before the phase existed, load into an idle book that owes nothing.
@Test func storedRunsLoadIdleAndOweNoWalk() throws {
    let stored = [
        ProjectRun(project: repo, source: .seed, started: now - 900, ended: now - 800, writtenBytes: gib,
                   peakWrittenHourBytes: gib, peakCores: 2, peakMemBytes: gib),
        ProjectRun(project: repo, source: .live, started: now - 600, ended: now - 500, writtenBytes: gib,
                   peakWrittenHourBytes: gib, peakCores: 2, peakMemBytes: gib, sizeBefore: 5 * gib, sizeAfter: 6 * gib),
    ]
    let book = ProfileBook(runs: stored)
    #expect(book.phases.isEmpty)
    #expect(book.runs[repo] == stored)
    #expect(book.sizes[repo] == ProfileBook.Measured(bytes: 6 * gib, at: now - 500))
    #expect(book.owed(now: now, config: config()).isEmpty)
}

/// The Detector has one walker. A fold while it is walking a project does not start a second
/// walk of it, and the size it reports reaches the run.
@Test func theDetectorWalksEachOwedProjectOnce() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-walker-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let configFile = ConfigFile(path: root.appendingPathComponent("config.json").path, development: true, home: root.path)
    final class Walks: @unchecked Sendable {
        let lock = NSLock()
        let release = DispatchSemaphore(value: 0)
        var count = 0
    }
    let walks = Walks()
    let detector = Detector(configFile: configFile, development: true, home: root.path, ncpu: 8, ramBytes: 64 * gib,
                            tickSeconds: 5, stored: ([], [], 1),
                            resolver: ProjectResolver(fs: FakeFS(entries: [repo: .directory]), home: "/Users/me"),
                            measure: { _ in
                                let first = walks.lock.withLock {
                                    walks.count += 1
                                    return walks.count == 1
                                }
                                if first { walks.release.wait() }
                                return 70 * gib
                            },
                            // The product walks at background priority, which a loaded host can starve for minutes.
                            measureQueue: DispatchQueue(label: "test.measure", qos: .userInitiated),
                            persist: { _, _ in })
    // Walks are timed by the wall clock, so the folds are too.
    let t0 = Date().timeIntervalSince1970 - 3 * step
    var batch = FoldBatch(minute: Int64(t0))
    batch.liveKinds = ["svc:worker": "svc"]
    batch.cwds = ["svc:worker": [repo: 1]]
    batch.detection = ["svc:worker": busyFold()]
    for i in 0..<3 {
        detector.fold(now: t0 + Double(i) * step, seconds: step, batch: batch) { _, _, _ in [] }
    }
    let deadline = Date().addingTimeInterval(10)
    while walks.lock.withLock({ walks.count }) == 0, Date() < deadline { usleep(10_000) }
    #expect(walks.lock.withLock { walks.count } == 1, "three folds, one walk under way")
    walks.release.signal()
    while detector.profilesSnapshot().projects.first(where: { $0.project == repo })?.active?.sizeBefore == nil,
          Date() < deadline { usleep(10_000) }
    #expect(detector.profilesSnapshot().projects.first { $0.project == repo }?.active?.sizeBefore == 70 * gib)
    detector.fold(now: t0 + 3 * step, seconds: step, batch: batch) { _, _, _ in [] }
    usleep(100_000)
    #expect(walks.lock.withLock { walks.count } == 1, "nothing owed once the size reported")
}

/// A writer can still be in the rule window after the process whose cwd
/// identified the project exits. The same profile must explain both verdicts.
@Test(arguments: ["low", "critical"])
func aWriterKeepsItsProfileWithTheMeasuredBytes(disk: String) throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-writer-\(UUID())")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let path = root.appendingPathComponent("config.json")
    try """
    {"dev":{"force_disk_state":"\(disk)","force_memory_state":"ok"},"sen_path":"",
     "rules":{"disk_writer":{"seconds":20,"min_gib":0.05,"written_gib":1000}},
     "profiles":{"min_runs":1,"margin":2,"floor_gib":0}}
    """.write(to: path, atomically: true, encoding: .utf8)
    let config = ConfigFile(path: path.path, development: true, home: root.path)
    let amount = 400 * mib
    let run = ProjectRun(project: repo, source: .seed, started: now - 500, ended: now - 400,
                         writtenBytes: amount, peakWrittenHourBytes: amount, peakCores: 1, peakMemBytes: mib)
    let detector = Detector(configFile: config, development: true, home: root.path, ncpu: 8,
                            ramBytes: 64 * gib, tickSeconds: 1, stored: ([], [], 1), runs: [run],
                            resolver: ProjectResolver(fs: FakeFS(entries: [repo: .directory]), home: "/Users/me"),
                            measure: { _ in 0 })
    func fold(_ second: Int, cwd: Bool, wrote: UInt64) {
        let end = Int64(now) + Int64(second)
        detector.record(SysSample(ts: end, cpu: 20, gpu: 0, net: 0, diskIO: 0, mem: 50, memPressure: 1,
                                  swapBytes: 0, diskFreeBytes: 300 * gib, diskUsed: 90, netBytes: 0, diskBytes: 0))
        var batch = FoldBatch(minute: end - 5)
        batch.liveKinds = [thread: "t3"]
        if cwd { batch.cwds = [thread: [repo: 1]] }
        batch.detection = [thread: WorkloadFold(writtenBytes: wrote, procs: 1)]
        detector.fold(now: Double(end), seconds: 5, batch: batch) { _, _, _ in [] }
    }
    for t in [5, 10, 15, 20] { fold(t, cwd: true, wrote: t == 20 ? amount : 0) }
    var interval = LateSample(LedgerTick(ts: now + 320, elapsed: 300, processes: [], measuredCPUNs: 0, unmeasured: 0))
    interval.loads[thread] = WorkloadFold(writtenBytes: amount, procs: 1)
    let late = detector.counterFindings(interval, cpu: 20, freeDrop: 0).first { $0.rule == .diskWriter }
    fold(25, cwd: false, wrote: 0)
    let ordinary = detector.openIncidents().first { $0.rule == .diskWriter }
    if disk == "critical" {
        #expect(late?.evidence.finding.contains("its profile does not apply") == true)
        #expect(late?.evidence.finding.contains("5 awake minutes") == true)
        #expect(ordinary?.evidence.finding.contains("its profile does not apply") == true)
    } else {
        #expect(late == nil)
        #expect(ordinary == nil)
    }
}
