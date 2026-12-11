// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

// Which workload started a container (🎯T46, section 13.11 of docs/design.md).
//
// A container is not a process of the machine: its CPU is measured by Docker's Engine and its
// launcher (a `docker` client, a Compose plugin, an IDE) usually exits within a second. So the
// owner is established once, from what Docker already knows or from who was talking to the Engine
// when the container was created, and then stored by container id.

/// How a container's owner was found. The API reports it as `owner_source`.
enum ContainerOwnerSource: String, Codable, Sendable {
    /// A Compose or dev-container label named a directory that belongs to a workload.
    case label
    /// A bind mount's source lies inside a checkout that belongs to a workload.
    case mount
    /// The one workload whose process was connected to the Engine's socket at the launch.
    case launch
}

struct ContainerOwner: Equatable, Sendable {
    var workload: String
    var source: ContainerOwnerSource
}

// MARK: The Engine's own metadata

/// The directories a container's metadata names: all that this feature copies out of
/// `/containers/{id}/json`. Its environment is never read into a Swift value.
struct InspectedContainer: Equatable, Sendable {
    var labelDirectories: [String]
    var mountDirectories: [String]
}

enum DockerInspect {
    static let composeLabel = "com.docker.compose.project.working_dir"
    static let devcontainerLabel = "devcontainer.local_folder"
    static let bindMount = "bind"
    static let pathLimit = 1024

    /// Nil when the body is not a container description.
    static func parse(_ data: Data) -> InspectedContainer? {
        guard let body = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return nil }
        let labels = (body["Config"] as? [String: Any])?["Labels"] as? [String: Any] ?? [:]
        var fromLabels: [String] = []
        for key in [composeLabel, devcontainerLabel] {
            if let text = labels[key] as? String, let directory = cleanDirectory(text), !fromLabels.contains(directory) {
                fromLabels.append(directory)
            }
        }
        var fromMounts: [String] = []
        for mount in body["Mounts"] as? [[String: Any]] ?? [] {
            guard mount["Type"] as? String == bindMount, let text = mount["Source"] as? String,
                  let directory = cleanDirectory(text), !fromMounts.contains(directory) else { continue }
            fromMounts.append(directory)
        }
        return InspectedContainer(labelDirectories: fromLabels, mountDirectories: fromMounts)
    }

    /// An absolute path with no NUL, `.` or `..` components, at most `pathLimit` bytes.
    static func cleanDirectory(_ text: String) -> String? {
        guard text.hasPrefix("/"), text.utf8.count <= pathLimit, !text.utf8.contains(0) else { return nil }
        let normal = URL(fileURLWithPath: text).standardized.path
        return normal == "/" ? nil : normal
    }
}

// MARK: Launch events

struct DockerEvent: Equatable, Sendable {
    enum Action: String, Sendable { case create, start }
    var id: String
    var action: Action

    /// The Engine's `/events` filter: container creation and start, nothing else.
    static let filter = "{\"type\":[\"container\"],\"event\":[\"create\",\"start\"]}"

    /// One line of the event stream. Nil for anything that is not a container create or start.
    static func parse(_ line: String) -> DockerEvent? {
        guard let body = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any],
              body["Type"] as? String == "container",
              let name = body["Action"] as? String ?? body["status"] as? String,
              let action = Action(rawValue: name) else { return nil }
        let id = body["id"] as? String ?? (body["Actor"] as? [String: Any])?["ID"] as? String
        guard let id, DockerContainers.validID(id) else { return nil }
        return DockerEvent(id: id, action: action)
    }
}

// MARK: Directory to workload

enum DirectoryOwner: Equatable {
    case workload(String)
    /// More than one workload has a claim. Attribute nothing.
    case ambiguous
    case unknown
}

protocol DirectoryLocator {
    /// The workload that works in `directory`. `requireCheckout`: the directory must lie inside
    /// a git checkout (a bind mount counts only inside a project). `excluding`: a workload that
    /// is never an owner (the container runtime itself).
    func owner(ofDirectory directory: String, requireCheckout: Bool, excluding: String?) -> DirectoryOwner
}

/// Maps a directory to the workload with live processes working in its checkout, the cwd the
/// ledger already keeps for every process (the same fact `ProjectResolver` reads to find a
/// process's project). Without live processes, a T3 worktree maps to the thread that owns it.
final class DirectoryWorkloadLocator: DirectoryLocator {
    /// Workloads of these kinds are somebody's work. Terminals and services come second.
    static let ownerKinds = WorkloadRef.agentKinds.union([JobWorkload.kind])

    private let fs: ProjectFS
    private let home: String
    private let live: () -> [(workload: String, cwd: String)]
    private let worktreeThreads: (String) -> [String]

    /// `live`: every live process's workload and working directory.
    /// `worktreeThreads`: the T3 thread ids whose worktree contains the path.
    init(fs: ProjectFS = OSProjectFS(), home: String, live: @escaping () -> [(workload: String, cwd: String)],
         worktreeThreads: @escaping (String) -> [String]) {
        self.fs = fs
        self.home = home
        self.live = live
        self.worktreeThreads = worktreeThreads
    }

    /// The nearest directory at or above `directory` with a `.git` entry (a linked worktree's
    /// own root, not its main repository), below the home directory.
    func checkoutRoot(_ directory: String) -> String? {
        var dir = directory
        while dir != "/", !dir.isEmpty, dir != home {
            if fs.gitEntry(dir) != nil { return dir }
            dir = (dir as NSString).deletingLastPathComponent
        }
        return nil
    }

    func owner(ofDirectory directory: String, requireCheckout: Bool, excluding: String?) -> DirectoryOwner {
        guard directory != "/", directory != home,
              !ProjectResolver.systemPrefixes.contains(where: { directory.hasPrefix($0) || directory + "/" == $0 }) else {
            return .unknown
        }
        let root: String
        if let found = checkoutRoot(directory) {
            root = found
        } else if requireCheckout {
            return .unknown
        } else {
            root = directory
        }
        var agents = Set<String>()
        var others = Set<String>()
        for process in live() where process.workload != excluding && Self.covers(root, process.cwd) {
            if Self.ownerKinds.contains(Self.kind(process.workload)) {
                agents.insert(process.workload)
            } else {
                others.insert(process.workload)
            }
        }
        if let decided = Self.decide(agents) { return decided }
        // A thread with no process running (idle between runs) still owns its worktree.
        let threads = Set(worktreeThreads(root))
        if let decided = Self.decide(Set(threads.map { "t3:" + $0 })) { return decided }
        return Self.decide(others) ?? .unknown
    }

    private static func decide(_ found: Set<String>) -> DirectoryOwner? {
        switch found.count {
        case 0: return nil
        case 1: return .workload(found.first!)
        default: return .ambiguous
        }
    }

    private static func kind(_ key: String) -> String {
        key.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
    }

    /// `cwd` is `root` or lies below it.
    static func covers(_ root: String, _ cwd: String) -> Bool {
        cwd == root || cwd.hasPrefix(root + "/")
    }
}

// MARK: Persistence

/// Owners by container id, kept in one JSON file in the daemon's data directory so they survive
/// a restart. Entries for containers that have not been listed for `retentionSeconds` are dropped.
final class DockerOwnerStore {
    static let fileVersion = 1
    static let retentionSeconds = 7.0 * 86_400
    static let maxEntries = 4096
    /// A container's last-seen time is written back at most this often.
    static let seenWriteSeconds = 3600.0
    static let keyLimit = 200

    private struct Entry: Codable, Equatable {
        var workload: String
        var source: ContainerOwnerSource
        var established: Double
        var seen: Double
    }

    private struct File: Codable {
        var version: Int
        var owners: [String: Entry]
    }

    private let path: String?
    private let log: (String) -> Void
    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private var written: [String: Double] = [:]

    /// `path`: nil keeps owners in memory only (tests).
    init(path: String?, log: @escaping (String) -> Void = { FileHandle.standardError.write(Data(("loadmon: " + $0 + "\n").utf8)) }) {
        self.path = path
        self.log = log
        load()
    }

    func owner(_ id: String) -> ContainerOwner? {
        lock.lock()
        defer { lock.unlock() }
        return entries[id].map { ContainerOwner(workload: $0.workload, source: $0.source) }
    }

    func all() -> [String: ContainerOwner] {
        lock.lock()
        defer { lock.unlock() }
        return entries.mapValues { ContainerOwner(workload: $0.workload, source: $0.source) }
    }

    /// The first owner found for a container stands. Returns false when one is already stored.
    @discardableResult
    func record(_ id: String, owner: ContainerOwner, now: Double) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard entries[id] == nil, DockerContainers.validID(id), Self.validWorkload(owner.workload) else { return false }
        let entry = Entry(workload: owner.workload, source: owner.source, established: now, seen: now)
        entries[id] = entry
        if entries.count > Self.maxEntries {
            trim()
            persist()
        } else {
            journal(id, entry)
        }
        return true
    }

    /// Notes which containers are listed, and drops the ones gone for a week.
    func seen(_ listed: Set<String>, now: Double) {
        lock.lock()
        defer { lock.unlock() }
        var changed = false
        for id in listed where entries[id] != nil {
            entries[id]!.seen = now
            if now - (written[id] ?? 0) >= Self.seenWriteSeconds { changed = true }
        }
        let before = entries.count
        entries = entries.filter { id, entry in listed.contains(id) || now - entry.seen < Self.retentionSeconds }
        if entries.count != before || changed { persist() }
    }

    static func validWorkload(_ key: String) -> Bool {
        guard key.utf8.count <= keyLimit, let colon = key.firstIndex(of: ":"), colon != key.startIndex,
              key.index(after: colon) != key.endIndex else { return false }
        return key.unicodeScalars.allSatisfy { $0.value > 0x20 && $0.value < 0x7f }
    }

    private func trim() {
        guard entries.count > Self.maxEntries else { return }
        let oldest = entries.sorted { $0.value.seen < $1.value.seen }.prefix(entries.count - Self.maxEntries)
        for (id, _) in oldest { entries.removeValue(forKey: id) }
    }

    private func load() {
        guard let path else { return }
        if let data = FileManager.default.contents(atPath: path) {
            if let file = try? JSONDecoder().decode(File.self, from: data), file.version == Self.fileVersion {
                for (id, entry) in file.owners where DockerContainers.validID(id) && Self.validWorkload(entry.workload) {
                    entries[id] = entry
                    written[id] = entry.seen
                }
            } else {
                log("ignored \(path): not a version \(Self.fileVersion) container owner file")
            }
        }
        // Owners recorded since that snapshot, one JSON line each. A torn last line is skipped.
        guard let lines = FileManager.default.contents(atPath: path + Self.journalSuffix) else { return }
        for line in lines.split(separator: UInt8(ascii: "\n")) {
            guard let record = try? JSONDecoder().decode(JournalLine.self, from: Data(line)),
                  DockerContainers.validID(record.id), Self.validWorkload(record.entry.workload),
                  entries[record.id] == nil else { continue }
            entries[record.id] = record.entry
            written[record.id] = record.entry.seen
        }
    }

    /// The journal beside the snapshot: a new owner is one appended line, not a rewrite of every
    /// owner (~300 KB with a week of short-lived test containers, 🎯T5).
    static let journalSuffix = ".journal"

    private struct JournalLine: Codable {
        var id: String
        var entry: Entry
    }

    private func journal(_ id: String, _ entry: Entry) {
        guard let path else { return }
        do {
            var line = try JSONEncoder().encode(JournalLine(id: id, entry: entry))
            line.append(UInt8(ascii: "\n"))
            let url = URL(fileURLWithPath: path + Self.journalSuffix)
            if !FileManager.default.fileExists(atPath: url.path) {
                FileManager.default.createFile(atPath: url.path, contents: nil)
            }
            let handle = try FileHandle(forWritingTo: url)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: line)
            written[id] = entry.seen
        } catch {
            log("could not append to \(path + Self.journalSuffix): \(error)")
            persist()
        }
    }

    private func persist() {
        guard let path else { return }
        let file = File(version: Self.fileVersion, owners: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        do {
            try encoder.encode(file).write(to: URL(fileURLWithPath: path), options: .atomic)
            // The snapshot now holds everything the journal did.
            try? FileManager.default.removeItem(atPath: path + Self.journalSuffix)
            written = entries.mapValues(\.seen)
        } catch {
            log("could not write \(path): \(error)")
        }
    }
}

// MARK: Deciding

/// A process connected to the Engine's socket when a container was launched.
struct LaunchClient: Equatable {
    var pid: Int32
    /// Nil when the daemon could not say. An unplaced client makes the launch ambiguous.
    var workload: String?
}

final class DockerOwnership {
    let store: DockerOwnerStore
    private let locator: DirectoryLocator
    private let clients: (Set<String>) -> [LaunchClient]
    private let lock = NSLock()
    private var runtimeWorkload: String?

    /// `clients`: the processes connected to any of these socket paths now.
    init(store: DockerOwnerStore, locator: DirectoryLocator, clients: @escaping (Set<String>) -> [LaunchClient]) {
        self.store = store
        self.locator = locator
        self.clients = clients
    }

    /// The runtime's own workload never owns a container.
    func setRuntime(_ workload: String?) {
        lock.lock()
        runtimeWorkload = workload
        lock.unlock()
    }

    /// The owner from metadata (label, then mount), or nil. Two directories that name different
    /// workloads, or one that names several, decide nothing, and do not fall through to the next source.
    func metadataOwner(_ container: InspectedContainer, runtime: String?) -> (workload: String, source: ContainerOwnerSource)? {
        let groups: [(directories: [String], source: ContainerOwnerSource, requireCheckout: Bool)] = [
            (container.labelDirectories, .label, false),
            (container.mountDirectories, .mount, true),
        ]
        for group in groups {
            var found = Set<String>()
            var ambiguous = false
            for directory in group.directories {
                switch locator.owner(ofDirectory: directory, requireCheckout: group.requireCheckout, excluding: runtime) {
                case let .workload(key): found.insert(key)
                case .ambiguous: ambiguous = true
                case .unknown: break
                }
            }
            if ambiguous || found.count > 1 { return nil }
            if let workload = found.first { return (workload, group.source) }
        }
        return nil
    }

    /// The processes connected to the Engine right now, minus the runtime's own. A launcher can
    /// exit within milliseconds, so the caller reads this the instant an event arrives.
    func connectedClients(socketPaths: Set<String>) -> [LaunchClient] {
        lock.lock()
        let runtime = runtimeWorkload
        lock.unlock()
        return clients(socketPaths).filter { $0.workload == nil || $0.workload != runtime }
    }

    /// The one workload among `clients`, or nil for none, several, or any client the daemon could not place.
    static func launchOwner(_ clients: [LaunchClient]) -> String? {
        guard !clients.isEmpty, !clients.contains(where: { $0.workload == nil }) else { return nil }
        let workloads = Set(clients.compactMap(\.workload))
        return workloads.count == 1 ? workloads.first : nil
    }

    /// Finds and stores a container's owner unless it has one. `launchClients`: who was connected
    /// to the Engine when the container was created or started, for a launch event; nil otherwise.
    @discardableResult
    func establish(_ id: String, inspected: InspectedContainer?, launchClients: [LaunchClient]? = nil,
                   now: Double) -> ContainerOwner? {
        lock.lock()
        defer { lock.unlock() }
        if let known = store.owner(id) { return known }
        if let inspected, let found = metadataOwner(inspected, runtime: runtimeWorkload) {
            let owner = ContainerOwner(workload: found.workload, source: found.source)
            return store.record(id, owner: owner, now: now) ? owner : store.owner(id)
        }
        if let launchClients, let workload = Self.launchOwner(launchClients) {
            let owner = ContainerOwner(workload: workload, source: .launch)
            return store.record(id, owner: owner, now: now) ? owner : store.owner(id)
        }
        return nil
    }
}
