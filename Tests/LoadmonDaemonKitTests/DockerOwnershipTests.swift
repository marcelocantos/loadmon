// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit
import SQLite3
import Testing
@testable import LoadmonDaemonKit

private let containerA = String(repeating: "a", count: 64)
private let containerB = String(repeating: "b", count: 64)
private let threadKey = "t3:7b38366a-2202-4e96-acb7-59cce6dae6ad"
private let otherThreadKey = "t3:0f1e2d3c-1111-4222-8333-444455556666"
private let worktree = "/Users/test/.t3/worktrees/esfera2/filler-t9"

/// The checkouts that exist: a directory with a `.git` entry.
private struct FakeFS: ProjectFS {
    var checkouts: Set<String>
    func gitEntry(_ directory: String) -> GitEntry? { checkouts.contains(directory) ? .file("gitdir: elsewhere") : nil }
    func worktrees(_ project: String) -> [String] { [] }
}

private func locator(live: [(String, String)], threads: [String: [String]] = [:],
                     checkouts: Set<String> = [worktree]) -> DirectoryWorkloadLocator {
    DirectoryWorkloadLocator(fs: FakeFS(checkouts: checkouts), home: "/Users/test",
                             live: { live.map { (workload: $0.0, cwd: $0.1) } },
                             worktreeThreads: { threads[$0] ?? [] })
}

/// Answers every directory the same way, and records the questions.
private final class FixedLocator: DirectoryLocator {
    var answers: [String: DirectoryOwner]
    var asked: [(String, Bool)] = []
    init(_ answers: [String: DirectoryOwner]) { self.answers = answers }
    func owner(ofDirectory directory: String, requireCheckout: Bool, excluding: String?) -> DirectoryOwner {
        asked.append((directory, requireCheckout))
        return answers[directory] ?? .unknown
    }
}

private func ownership(_ locator: DirectoryLocator, clients: [LaunchClient] = [],
                       store: DockerOwnerStore = DockerOwnerStore(path: nil)) -> DockerOwnership {
    DockerOwnership(store: store, locator: locator, clients: { _ in clients })
}

/// What the daemon does at a launch event: read the clients, then decide.
private func launch(_ owner: DockerOwnership, _ id: String, inspected: InspectedContainer?) -> ContainerOwner? {
    owner.establish(id, inspected: inspected, launchClients: owner.connectedClients(socketPaths: ["/s"]), now: 1)
}

private func temporaryFile(_ name: String = "docker-owners.json") -> String {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-owners-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    return directory.appendingPathComponent(name).path
}

// MARK: Metadata

@Test func inspectReadsComposeAndDevcontainerLabelsAndOnlyBindMounts() throws {
    let data = Data("""
    {"Config":{"Env":["SECRET_CANARY=hunter2"],"Labels":{
        "com.docker.compose.project.working_dir":"\(worktree)/server",
        "devcontainer.local_folder":"/Users/test/work/app/../app2",
        "com.docker.compose.service":"db"}},
     "Mounts":[
        {"Type":"bind","Source":"\(worktree)/server/init-db","Destination":"/docker-entrypoint-initdb.d"},
        {"Type":"volume","Name":"server_pgdata","Source":"/var/lib/docker/volumes/server_pgdata/_data"},
        {"Type":"bind","Source":"relative/path"},
        {"Type":"bind","Source":"\(worktree)/server/init-db"}]}
    """.utf8)
    let parsed = try #require(DockerInspect.parse(data))
    #expect(parsed.labelDirectories == ["\(worktree)/server", "/Users/test/work/app2"])
    #expect(parsed.mountDirectories == ["\(worktree)/server/init-db"])
    #expect(!"\(parsed)".contains("hunter2"))
    #expect(DockerInspect.parse(Data("[]".utf8)) == nil)
    #expect(DockerInspect.parse(Data("{}".utf8)) == InspectedContainer(labelDirectories: [], mountDirectories: []))
}

@Test func eventLinesParseOnlyContainerCreateAndStart() {
    let line = { (action: String, type: String) in
        "{\"status\":\"\(action)\",\"id\":\"\(containerA)\",\"from\":\"alpine\",\"Type\":\"\(type)\",\"Action\":\"\(action)\","
            + "\"Actor\":{\"ID\":\"\(containerA)\",\"Attributes\":{}},\"scope\":\"local\",\"time\":1,\"timeNano\":1}"
    }
    #expect(DockerEvent.parse(line("create", "container")) == DockerEvent(id: containerA, action: .create))
    #expect(DockerEvent.parse(line("start", "container")) == DockerEvent(id: containerA, action: .start))
    #expect(DockerEvent.parse(line("die", "container")) == nil)
    #expect(DockerEvent.parse(line("create", "network")) == nil)
    #expect(DockerEvent.parse("{\"Type\":\"container\",\"Action\":\"start\",\"Actor\":{\"ID\":\"\(containerB)\"}}")
        == DockerEvent(id: containerB, action: .start))
    #expect(DockerEvent.parse("{\"Type\":\"container\",\"Action\":\"start\",\"id\":\"../../etc\"}") == nil)
    #expect(DockerEvent.parse("not json") == nil)
}

// MARK: Directory to workload

@Test func aDirectoryBelongsToTheAgentWorkloadWorkingInItsCheckout() {
    let found = locator(live: [(threadKey, worktree + "/server"), ("app:Terminal", "/Users/test/other")])
    #expect(found.owner(ofDirectory: worktree + "/server", requireCheckout: true, excluding: nil) == .workload(threadKey))
    // The thread's shell works one directory below the compose directory; the checkout root covers both.
    #expect(found.owner(ofDirectory: worktree + "/server/sub", requireCheckout: true, excluding: nil) == .workload(threadKey))
    #expect(found.owner(ofDirectory: "/Users/test/other", requireCheckout: true, excluding: nil) == .unknown)
}

@Test func aTerminalOnlyOwnsWhereNoAgentWorks() {
    let both = locator(live: [("app:Terminal", worktree), (threadKey, worktree)])
    #expect(both.owner(ofDirectory: worktree, requireCheckout: true, excluding: nil) == .workload(threadKey))
    let terminal = locator(live: [("app:Terminal", worktree)])
    #expect(terminal.owner(ofDirectory: worktree, requireCheckout: true, excluding: nil) == .workload("app:Terminal"))
}

@Test func twoAgentsInOneCheckoutAreAmbiguousAndTheRuntimeNeverOwns() {
    let two = locator(live: [(threadKey, worktree), (otherThreadKey, worktree + "/x")])
    #expect(two.owner(ofDirectory: worktree, requireCheckout: true, excluding: nil) == .ambiguous)
    let runtime = locator(live: [("app:OrbStack", worktree)])
    #expect(runtime.owner(ofDirectory: worktree, requireCheckout: true, excluding: "app:OrbStack") == .unknown)
}

@Test func aT3WorktreeWithNoLiveProcessBelongsToItsThread() {
    let id = "7b38366a-2202-4e96-acb7-59cce6dae6ad"
    let idle = locator(live: [], threads: [worktree: [id]])
    #expect(idle.owner(ofDirectory: worktree + "/server", requireCheckout: true, excluding: nil) == .workload("t3:" + id))
    let shared = locator(live: [], threads: [worktree: [id, "0f1e2d3c-1111-4222-8333-444455556666"]])
    #expect(shared.owner(ofDirectory: worktree, requireCheckout: true, excluding: nil) == .ambiguous)
}

@Test func aBindMountCountsOnlyInsideACheckoutAndHomeAndSystemPathsNeverMatch() {
    let found = locator(live: [("app:Terminal", "/Users/test/scratch"), (threadKey, worktree)])
    // No .git above it: a mount is not "inside a known project", a label's directory still is its own root.
    #expect(found.owner(ofDirectory: "/Users/test/scratch", requireCheckout: true, excluding: nil) == .unknown)
    #expect(found.owner(ofDirectory: "/Users/test/scratch", requireCheckout: false, excluding: nil) == .workload("app:Terminal"))
    #expect(found.owner(ofDirectory: "/Users/test", requireCheckout: false, excluding: nil) == .unknown)
    #expect(found.owner(ofDirectory: "/var/run/docker.sock", requireCheckout: true, excluding: nil) == .unknown)
    #expect(found.owner(ofDirectory: "/usr/local/share", requireCheckout: false, excluding: nil) == .unknown)
}

// MARK: Deciding

@Test func aComposeLabelIsFoundBeforeAMountAndRecordsHow() {
    let fixed = FixedLocator([worktree + "/server": .workload(threadKey), worktree + "/data": .workload(otherThreadKey)])
    let owner = ownership(fixed)
    let found = owner.establish(containerA, inspected: InspectedContainer(
        labelDirectories: [worktree + "/server"], mountDirectories: [worktree + "/data"]),
        now: 1)
    #expect(found == ContainerOwner(workload: threadKey, source: .label))
    #expect(owner.store.owner(containerA)?.source == .label)
    // Labels are not requireCheckout, mounts are.
    #expect(fixed.asked.map(\.1) == [false])
}

@Test func aMountDecidesWhenThereIsNoLabelAndDisagreeingDirectoriesDecideNothing() {
    let fixed = FixedLocator([worktree + "/src": .workload(threadKey), "/p/other": .workload(otherThreadKey)])
    let mount = ownership(fixed).establish(containerA, inspected: InspectedContainer(
        labelDirectories: [], mountDirectories: [worktree + "/src"]), now: 1)
    #expect(mount == ContainerOwner(workload: threadKey, source: .mount))
    #expect(fixed.asked.map(\.1) == [true])

    let split = ownership(fixed).establish(containerB, inspected: InspectedContainer(
        labelDirectories: [], mountDirectories: [worktree + "/src", "/p/other"]), now: 1)
    #expect(split == nil)
    // An ambiguous label does not fall through to a mount that would guess.
    fixed.answers[worktree + "/server"] = .ambiguous
    let blocked = ownership(fixed).establish(containerB, inspected: InspectedContainer(
        labelDirectories: [worktree + "/server"], mountDirectories: [worktree + "/src"]), now: 1)
    #expect(blocked == nil)
}

@Test func theOneWorkloadOnTheSocketAtLaunchOwnsAContainerWithNoMetadata() {
    let bare = InspectedContainer(labelDirectories: [], mountDirectories: [])
    let one = ownership(FixedLocator([:]), clients: [LaunchClient(pid: 10, workload: threadKey)])
    #expect(launch(one, containerA, inspected: bare)
        == ContainerOwner(workload: threadKey, source: .launch))

    // The same workload through two processes (a CLI and its plugin) is still one candidate.
    let twice = ownership(FixedLocator([:]), clients: [LaunchClient(pid: 10, workload: threadKey),
                                                      LaunchClient(pid: 11, workload: threadKey)])
    #expect(launch(twice, containerA, inspected: bare)?.workload == threadKey)

    // Not at a launch event (the periodic pass), the sockets say nothing about this container.
    let later = ownership(FixedLocator([:]), clients: [LaunchClient(pid: 10, workload: threadKey)])
    #expect(later.establish(containerA, inspected: bare, now: 1) == nil)
}

@Test func aLaunchWithSeveralWorkloadsOrAnUnplacedClientOrNoneAttributesNothing() {
    let bare = InspectedContainer(labelDirectories: [], mountDirectories: [])
    let rival = ownership(FixedLocator([:]), clients: [LaunchClient(pid: 10, workload: threadKey),
                                                      LaunchClient(pid: 11, workload: otherThreadKey)])
    #expect(launch(rival, containerA, inspected: bare) == nil)
    let unplaced = ownership(FixedLocator([:]), clients: [LaunchClient(pid: 10, workload: threadKey),
                                                         LaunchClient(pid: 11, workload: nil)])
    #expect(launch(unplaced, containerA, inspected: bare) == nil)
    let nobody = ownership(FixedLocator([:]), clients: [])
    #expect(launch(nobody, containerA, inspected: bare) == nil)
    #expect(launch(nobody, containerA, inspected: nil) == nil)
    // The runtime's own helper is not a launcher.
    let helper = ownership(FixedLocator([:]), clients: [LaunchClient(pid: 10, workload: "app:OrbStack")])
    helper.setRuntime("app:OrbStack")
    #expect(launch(helper, containerA, inspected: bare) == nil)
}

@Test func metadataBeatsTheLaunchAndTheFirstOwnerStands() {
    let fixed = FixedLocator([worktree: .workload(threadKey)])
    let owner = ownership(fixed, clients: [LaunchClient(pid: 10, workload: otherThreadKey)])
    let labelled = InspectedContainer(labelDirectories: [worktree], mountDirectories: [])
    #expect(launch(owner, containerA, inspected: labelled)?.source == .label)
    fixed.answers[worktree] = .workload(otherThreadKey)
    #expect(owner.establish(containerA, inspected: labelled, now: 2)?.workload == threadKey)
}

// MARK: Persistence

@Test func aNewOwnerIsOneJournalLineAndTheNextFullWriteFoldsItIn() throws {
    let path = temporaryFile()
    defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
    let journal = path + DockerOwnerStore.journalSuffix
    let store = DockerOwnerStore(path: path)
    #expect(store.record(containerA, owner: ContainerOwner(workload: threadKey, source: .launch), now: 1000))
    #expect(store.record(containerB, owner: ContainerOwner(workload: otherThreadKey, source: .label), now: 1000))
    // No snapshot was rewritten for them: two appended lines.
    #expect(!FileManager.default.fileExists(atPath: path))
    let lines = (try? String(contentsOfFile: journal, encoding: .utf8))?.split(separator: "\n") ?? []
    #expect(lines.count == 2)
    // A torn last line, as after a crash mid-append, is skipped.
    let handle = try #require(FileHandle(forWritingAtPath: journal))
    try handle.seekToEnd()
    try handle.write(contentsOf: Data(#"{"id":"abc"#.utf8))
    try handle.close()
    let restarted = DockerOwnerStore(path: path)
    #expect(restarted.owner(containerA)?.workload == threadKey)
    #expect(restarted.owner(containerB)?.workload == otherThreadKey)
    // The hourly last-seen write is a full snapshot, and the journal is folded into it.
    restarted.seen([containerA, containerB], now: 1000 + DockerOwnerStore.seenWriteSeconds)
    #expect(FileManager.default.fileExists(atPath: path))
    #expect(!FileManager.default.fileExists(atPath: journal))
    #expect(DockerOwnerStore(path: path).owner(containerB)?.workload == otherThreadKey)
}

@Test func ownersSurviveARestartAndOnlyForgetContainersGoneForAWeek() throws {
    let path = temporaryFile()
    defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
    let first = DockerOwnerStore(path: path)
    #expect(first.record(containerA, owner: ContainerOwner(workload: threadKey, source: .launch), now: 1000))
    #expect(first.record(containerB, owner: ContainerOwner(workload: otherThreadKey, source: .label), now: 1000))
    #expect(!first.record(containerA, owner: ContainerOwner(workload: otherThreadKey, source: .label), now: 1001))

    let restarted = DockerOwnerStore(path: path)
    #expect(restarted.owner(containerA) == ContainerOwner(workload: threadKey, source: .launch))
    #expect(restarted.owner(containerB) == ContainerOwner(workload: otherThreadKey, source: .label))

    // B stays listed; A is gone, but not for a week yet.
    restarted.seen([containerB], now: 1000 + DockerOwnerStore.retentionSeconds - 1)
    #expect(restarted.owner(containerA) != nil)
    restarted.seen([containerB], now: 1000 + DockerOwnerStore.retentionSeconds + 1)
    #expect(restarted.owner(containerA) == nil)
    #expect(DockerOwnerStore(path: path).owner(containerA) == nil)
    #expect(DockerOwnerStore(path: path).owner(containerB)?.workload == otherThreadKey)
}

@Test func aDamagedOrForeignOwnerFileIsIgnoredAndInvalidRowsAreSkipped() throws {
    let path = temporaryFile()
    defer { try? FileManager.default.removeItem(atPath: (path as NSString).deletingLastPathComponent) }
    var messages: [String] = []
    try Data("{ not json".utf8).write(to: URL(fileURLWithPath: path))
    #expect(DockerOwnerStore(path: path, log: { messages.append($0) }).all().isEmpty)
    #expect(messages.count == 1)
    try Data("""
    {"version":1,"owners":{"\(containerA)":{"workload":"\(threadKey)","source":"mount","established":1,"seen":1},
      "../../x":{"workload":"\(threadKey)","source":"mount","established":1,"seen":1},
      "\(containerB)":{"workload":"no colon","source":"mount","established":1,"seen":1}}}
    """.utf8).write(to: URL(fileURLWithPath: path))
    let store = DockerOwnerStore(path: path)
    #expect(Set(store.all().keys) == [containerA])
    #expect(store.owner(containerA)?.source == .mount)
    #expect(!store.record(containerB, owner: ContainerOwner(workload: "bad key", source: .launch), now: 1))
}

// MARK: Rolling up

private func recordedHistory(owners: Bool) -> DockerCPUHistory {
    var history = DockerCPUHistory()
    let runtime = "app:OrbStack"
    history.record([.init(id: containerA, name: "server-db-1", time: 10, ns: 0, memory: 400),
                    .init(id: containerB, name: "stray", time: 10, ns: 0, memory: 50)], listed: [containerA, containerB],
                   runtime: runtime, now: 10)
    history.record([.init(id: containerA, name: "server-db-1", time: 20, ns: 3_000_000_000, memory: 500),
                    .init(id: containerB, name: "stray", time: 20, ns: 1_000_000_000, memory: 60)],
                   listed: [containerA, containerB], runtime: runtime, now: 20)
    return history
}

@Test func anOwnedContainersCPUAndMemoryMoveFromTheRuntimeToItsOwnersRow() throws {
    let history = recordedHistory(owners: true)
    let runtime = WorkloadLoad(key: "app:OrbStack", kind: "app", title: "OrbStack", cores: 1, memBytes: 1000)
    let thread = WorkloadLoad(key: threadKey, kind: "t3", title: "thread", threadTitle: "Fix it", cores: 0.5, memBytes: 10)
    let owners = [containerA: ContainerOwner(workload: threadKey, source: .label)]
    let split = history.attribute([runtime, thread], since: 10, until: 20, owners: owners)

    let owner = try #require(split.first { $0.key == threadKey })
    #expect(owner.threadTitle == "Fix it")
    #expect(abs(owner.cores - 0.8) < 1e-9)
    #expect(owner.memBytes == 510)
    let share = try #require(owner.containers?.first)
    #expect(share.id == containerA && share.name == "server-db-1" && share.source == "label")
    #expect(abs(share.cores - 0.3) < 1e-9 && share.memBytes == 500)
    // The runtime lost exactly what moved, and the unowned container is still its own row.
    let host = try #require(split.first { $0.key == "app:OrbStack" })
    #expect(abs(host.cores - (1 - 0.4)) < 1e-9)
    #expect(host.memBytes == 500)
    let stray = try #require(split.first { $0.key == "container:" + containerB })
    #expect(abs(stray.cores - 0.1) < 1e-9)
    #expect(stray.memBytes == 0)
    #expect(split.first { $0.key == "container:" + containerA } == nil)
}

@Test func anOwnerWithNoMeasuredProcessGetsARowAndWithoutOwnersNothingChanges() throws {
    let history = recordedHistory(owners: true)
    let runtime = WorkloadLoad(key: "app:OrbStack", kind: "app", title: "OrbStack", cores: 1, memBytes: 1000)
    let owners = [containerA: ContainerOwner(workload: threadKey, source: .launch)]
    let split = history.attribute([runtime], since: 10, until: 20, owners: owners)
    let made = try #require(split.first { $0.key == threadKey })
    #expect(made.kind == "t3")
    #expect(made.title == "7b38366a-2202-4e96-acb7-59cce6dae6ad")
    #expect(made.containers?.first?.source == "launch")

    let plain = history.attribute([runtime], since: 10, until: 20)
    #expect(plain.map(\.key).sorted() == ["app:OrbStack", "container:" + containerA, "container:" + containerB])
    #expect(plain.allSatisfy { $0.containers == nil })
}

@Test func anOwnedContainerNeverCreditsMoreThanTheRuntimeChargedOrHolds() throws {
    let history = recordedHistory(owners: true)
    let runtime = WorkloadLoad(key: "app:OrbStack", kind: "app", title: "OrbStack", cores: 0.2, memBytes: 100)
    let owners = [containerA: ContainerOwner(workload: threadKey, source: .mount),
                  containerB: ContainerOwner(workload: threadKey, source: .mount)]
    let split = history.attribute([runtime], since: 10, until: 20, owners: owners)
    let owner = try #require(split.first { $0.key == threadKey })
    #expect(abs(owner.cores - 0.2) < 1e-9)
    #expect(owner.memBytes == 100)
    #expect(owner.containers?.count == 2)
    let host = try #require(split.first { $0.key == "app:OrbStack" })
    #expect(abs(host.cores) < 1e-9 && host.memBytes == 0)
}

// MARK: The kernel's view of a socket

@Test func aProcessConnectedToASocketIsFoundByTheSocketsPeerPath() throws {
    let path = "/tmp/lm-\(UUID().uuidString.prefix(8)).sock"
    let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    var client = socket(AF_UNIX, SOCK_STREAM, 0)
    defer {
        close(client)
        close(listener)
        unlink(path)
    }
    var address = sockaddr_un()
    address.sun_family = sa_family_t(AF_UNIX)
    withUnsafeMutableBytes(of: &address.sun_path) { raw in
        _ = path.withCString { strncpy(raw.bindMemory(to: CChar.self).baseAddress!, $0, raw.count - 1) }
    }
    let length = socklen_t(MemoryLayout<sockaddr_un>.size)
    let bound = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) } }
    #expect(bound == 0 && listen(listener, 1) == 0)
    let connected = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(client, $0, length) } }
    #expect(connected == 0)

    // The whole suite shares this process, which can hold thousands of descriptors, and the search
    // reads only the first `fdLimit` of them. Crowd the table so that shows up when run alone too,
    // and ask the search to read them all: its limit is about docker CLIs, not this test host.
    var held: [Int32] = []
    defer { held.forEach { close($0) } }
    for _ in 0..<DockerSocketClients.fdLimit { held.append(dup(listener)) }
    #expect(!held.contains { $0 < 0 })
    let moved = fcntl(client, F_DUPFD, (held.max() ?? 0) + 1)
    try #require(moved >= 0)
    close(client)
    client = moved

    let me = getpid()
    #expect(DockerSocketClients.connected(to: [path], among: [me], budget: 60, descriptors: .max) == [me])
    #expect(DockerSocketClients.connected(to: ["/tmp/other.sock"], among: [me], budget: 60, descriptors: .max).isEmpty)
    #expect(DockerSocketClients.connected(to: [], among: [me]).isEmpty)
    #expect(DockerSocketClients.connected(to: [path], among: [], budget: 1).isEmpty)
}

@Test func onlyDockerCLIProcessesOtherThanThisDaemonAreLaunchers() {
    func proc(_ pid: Int32, _ ppid: Int32, _ name: String) -> KernelProc {
        KernelProc(pid: pid, ppid: ppid, uid: 501, startUs: 1, kname: name, pgid: pid, tdev: 0, tpgid: 0)
    }
    let listed = [proc(10, 1, "docker"), proc(11, 10, "docker-compose"), proc(12, 1, "curl"), proc(13, 99, "docker"),
                  proc(99, 1, "loadmon-api"), proc(14, 1, "node"), proc(15, 1, "com.docker.cli")]
    #expect(DockerSocketClients.launchers(in: listed, ownPid: 99) == [10, 11, 15])
}

// MARK: T3's worktrees

@Test func t3ThreadsAreFoundByWorktreeAndArchivedOnesAreNot() throws {
    let home = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-t3wt-\(UUID().uuidString)").path
    defer { try? FileManager.default.removeItem(atPath: home) }
    let directory = home + "/.t3/userdata"
    try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
    var db: OpaquePointer?
    #expect(sqlite3_open(directory + "/statev2.sqlite", &db) == SQLITE_OK)
    #expect(sqlite3_exec(db, """
        CREATE TABLE orchestration_v2_projection_threads (thread_id TEXT PRIMARY KEY, title TEXT NOT NULL,
            archived_at TEXT, deleted_at TEXT, payload_json TEXT NOT NULL);
        INSERT INTO orchestration_v2_projection_threads VALUES ('live', 't', NULL, NULL, '{"worktreePath":"\(worktree)"}');
        INSERT INTO orchestration_v2_projection_threads VALUES ('old', 't', '2026-01-01', NULL, '{"worktreePath":"\(worktree)"}');
        INSERT INTO orchestration_v2_projection_threads VALUES ('plain', 't', NULL, NULL, '{"worktreePath":null}');
        INSERT INTO orchestration_v2_projection_threads VALUES ('sibling', 't', NULL, NULL, '{"worktreePath":"\(worktree)-2"}');
        """, nil, nil, nil) == SQLITE_OK)
    sqlite3_close(db)
    let store = T3Store(home: home)
    #expect(store.threads(forWorktree: worktree) == ["live"])
    #expect(store.threads(forWorktree: worktree + "/server") == ["live"])
    #expect(store.threads(forWorktree: "/Users/test/elsewhere").isEmpty)
    #expect(T3Store(home: home + "/missing").threads(forWorktree: worktree).isEmpty)
}

// MARK: The whole path, against a fake Engine

/// A tiny Engine on a Unix socket: answers GET with a fixed body, and anything unknown with 404.
private final class FakeEngine {
    let path = "/tmp/lm-engine-\(UUID().uuidString.prefix(8)).sock"
    private let listener = socket(AF_UNIX, SOCK_STREAM, 0)
    private let routes: [(prefix: String, body: String)]

    init(routes: [(String, String)]) {
        self.routes = routes.map { (prefix: $0.0, body: $0.1) }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        withUnsafeMutableBytes(of: &address.sun_path) { raw in
            _ = path.withCString { strncpy(raw.bindMemory(to: CChar.self).baseAddress!, $0, raw.count - 1) }
        }
        let length = socklen_t(MemoryLayout<sockaddr_un>.size)
        _ = withUnsafePointer(to: &address) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) } }
        listen(listener, 16)
        let descriptor = listener
        Thread.detachNewThread { [routes = self.routes] in
            while true {
                let connection = accept(descriptor, nil, nil)
                if connection < 0 { return }
                var buffer = [UInt8](repeating: 0, count: 4096)
                let count = read(connection, &buffer, buffer.count)
                let request = String(decoding: buffer.prefix(max(0, count)), as: UTF8.self)
                let target = request.split(separator: " ").dropFirst().first.map(String.init) ?? ""
                let hit = routes.first { target.hasPrefix($0.prefix) }
                let body = hit?.body ?? ""
                let head = "HTTP/1.1 \(hit == nil ? "404 Not Found" : "200 OK")\r\nContent-Type: application/json\r\n"
                    + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n"
                _ = (head + body).withCString { write(connection, $0, strlen($0)) }
                close(connection)
            }
        }
    }

    deinit {
        close(listener)
        unlink(path)
    }
}

private func engine() -> FakeEngine {
    let inspect = """
    {"Config":{"Labels":{"com.docker.compose.project.working_dir":"\(worktree)/server"}},"Mounts":[]}
    """
    let stats = """
    {"cpu_stats":{"cpu_usage":{"total_usage":900},"system_cpu_usage":1800,"online_cpus":4},
     "precpu_stats":{"cpu_usage":{"total_usage":500},"system_cpu_usage":1000},"memory_stats":{"usage":800}}
    """
    return FakeEngine(routes: [
        ("/containers/json", "[{\"Id\":\"\(containerA)\",\"Names\":[\"/server-db-1\"],\"Image\":\"postgres:16\"}]"),
        ("/containers/\(containerA)/stats", stats),
        ("/containers/\(containerA)/json", inspect),
    ])
}

@Test func theInventoryNamesEachContainersOwnerAndHowItWasFoundAndTheOwnerOutlivesARestart() throws {
    let fake = engine()
    let file = temporaryFile()
    defer { try? FileManager.default.removeItem(atPath: (file as NSString).deletingLastPathComponent) }
    func rows(_ containers: DockerContainers) throws -> [String: Any] {
        // Ownership resolves on a background queue: up to 60 s, for a loaded host running the
        // whole suite in parallel (🎯T2.11). A null owner is not an answer yet.
        for _ in 0..<600 {
            let row = (containers.snapshot()["containers"] as? [[String: Any]])?.first
            if let row, row["owner"] is String { return row }
            Thread.sleep(forTimeInterval: 0.1)
        }
        throw NSError(domain: "timeout", code: 1)
    }
    let found = DockerOwnership(store: DockerOwnerStore(path: file),
                                locator: locator(live: [(threadKey, worktree + "/server")]), clients: { _ in [] })
    var first: DockerContainers? = DockerContainers(home: NSHomeDirectory(), sockets: [fake.path], ownership: found)
    let row = try rows(try #require(first))
    #expect(row["owner"] as? String == threadKey)
    #expect(row["owner_source"] as? String == "label")
    first = nil

    // After a restart the launcher's workload is gone, and the stored owner still names it.
    let gone = DockerOwnership(store: DockerOwnerStore(path: file), locator: locator(live: []), clients: { _ in [] })
    let second = DockerContainers(home: NSHomeDirectory(), sockets: [fake.path], ownership: gone)
    let again = try rows(second)
    #expect(again["owner"] as? String == threadKey)
    #expect(again["owner_source"] as? String == "label")
}

@Test func aContainerWithNoOwnerIsReportedWithNullOwnerFields() throws {
    let fake = engine()
    let none = DockerOwnership(store: DockerOwnerStore(path: nil), locator: locator(live: []), clients: { _ in [] })
    let containers = DockerContainers(home: NSHomeDirectory(), sockets: [fake.path], ownership: none)
    var row: [String: Any]?
    // The same 60 s as the stored-owner test above: the engine's first list arrives on a
    // background queue, and a loaded host running the suite in parallel can take that long.
    for _ in 0..<600 {
        row = (containers.snapshot()["containers"] as? [[String: Any]])?.first
        if row?["owner"] != nil { break }
        Thread.sleep(forTimeInterval: 0.1)
    }
    let seen = try #require(row)
    #expect(seen["owner"] is NSNull)
    #expect(seen["owner_source"] is NSNull)
    #expect(seen["name"] as? String == "server-db-1")
}
