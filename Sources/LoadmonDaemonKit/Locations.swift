// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Space a project keeps outside its own tree. Section 25 of docs/design.md. Everything here is
/// pure: the clock, the walks and spyder's inventory are parameters; `LocationMonitor` does the IO.

public struct SpyderConfig: Equatable, Sendable {
    public var enabled = true
    public var url = "http://127.0.0.1:3030/api/v1/sim_inventory"
    public var pollSeconds = 3600.0
    /// A shut-down device nothing owns counts once it has been idle this long.
    public var idleDays = 7.0
    /// Unowned idle devices, or unused runtimes, holding at least this much are flagged.
    public var minGiB = 5.0

    public init() {}
}

public struct LocationConfig: Equatable, Sendable {
    public var enabled = true
    /// The spec the curator keeps (section 25.2).
    public var specPath = "~/.config/loadmon/locations.json"
    /// Include the built-in tool locations (Go, Xcode, Gradle, …).
    public var builtin = true
    /// Collect candidates from FSEvents and open files (section 25.5).
    public var watch = true
    /// Shared locations are walked this often.
    public var measureSeconds = 21600.0
    /// A shared location that grows this much past its low point is flagged, unless its entry sets `limit_gib`.
    public var growthGiB = 10.0
    /// A candidate is listed once a project's runs touched it this many times.
    public var candidateMinRuns = 2
    /// Listed candidates are walked this often, at most `candidateMeasureLimit` per pass.
    public var candidateMeasureSeconds = 21600.0
    public var candidateMeasureLimit = 20
    /// At most this many processes have their open files read in one fold.
    public var sampleProcesses = 400
    public var spyder = SpyderConfig()

    public init() {}
}

// MARK: The spec (section 25.2)

public struct LocationEntry: Equatable, Sendable {
    public enum Scope: String, Sendable {
        /// Used by many projects (GOCACHE): its growth is blamed on the projects that ran.
        case shared
        /// Belongs to one project (its DerivedData folder): counted in that project's size.
        case project
    }

    public var name: String
    public var tool: String
    /// A path, with `~` and `*` allowed. Exactly one of `path` and `command`.
    public var path: String?
    /// An argv whose first line of output is the path (`["go", "env", "GOCACHE"]`).
    public var command: [String]?
    public var scope: Scope
    /// The project a `project` entry belongs to.
    public var project: String?
    /// How to free the space, quoted in messages.
    public var clean: String?
    /// The tool rebuilds whatever cleaning removes.
    public var cleanSafe: Bool
    public var limitGiB: Double?
    public var note: String?
    public var builtin: Bool

    public init(name: String, tool: String, path: String? = nil, command: [String]? = nil, scope: Scope = .shared,
                project: String? = nil, clean: String? = nil, cleanSafe: Bool = false, limitGiB: Double? = nil,
                note: String? = nil, builtin: Bool = false) {
        self.name = name
        self.tool = tool
        self.path = path
        self.command = command
        self.scope = scope
        self.project = project
        self.clean = clean
        self.cleanSafe = cleanSafe
        self.limitGiB = limitGiB
        self.note = note
        self.builtin = builtin
    }

    public var key: String { LocationKey.key(name) }
}

public struct IgnoreEntry: Equatable, Sendable {
    public var path: String
    public var reason: String
}

public enum LocationKey {
    public static let prefix = "location:"
    public static func key(_ name: String) -> String { prefix + name }
    public static let spyderDevices = "spyder-devices"
    public static let spyderRuntimes = "spyder-runtimes"
}

public struct LocationSpec: Equatable, Sendable {
    public var entries: [LocationEntry] = []
    public var ignores: [IgnoreEntry] = []

    public init(entries: [LocationEntry] = [], ignores: [IgnoreEntry] = []) {
        self.entries = entries
        self.ignores = ignores
    }

    public enum SpecError: Error, CustomStringConvertible {
        case bad(String)
        public var description: String {
            switch self {
            case let .bad(what): return "locations.json: \(what)"
            }
        }
    }

    /// Tool locations every machine has. Simulators are spyder's (section 25.4), so its folder is ignored here.
    public static let builtins: [LocationEntry] = [
        LocationEntry(name: "go-build-cache", tool: "go", command: ["go", "env", "GOCACHE"], clean: "go clean -cache",
                      cleanSafe: true, builtin: true),
        LocationEntry(name: "go-module-cache", tool: "go", command: ["go", "env", "GOMODCACHE"], clean: "go clean -modcache",
                      cleanSafe: true, builtin: true),
        LocationEntry(name: "xcode-derived-data", tool: "xcode", path: "~/Library/Developer/Xcode/DerivedData",
                      clean: "delete folders under ~/Library/Developer/Xcode/DerivedData", cleanSafe: true, builtin: true),
        LocationEntry(name: "xcode-device-support", tool: "xcode", path: "~/Library/Developer/Xcode/iOS DeviceSupport",
                      clean: "delete versions you no longer debug under ~/Library/Developer/Xcode/iOS DeviceSupport",
                      cleanSafe: true, builtin: true),
        LocationEntry(name: "gradle-caches", tool: "gradle", path: "~/.gradle/caches",
                      clean: "delete ~/.gradle/caches with no Gradle daemon running", cleanSafe: true, builtin: true),
        LocationEntry(name: "unity-cache", tool: "unity", path: "~/Library/Unity/cache",
                      clean: "delete ~/Library/Unity/cache with Unity closed", cleanSafe: true, builtin: true),
        LocationEntry(name: "npm-cache", tool: "npm", path: "~/.npm/_cacache", clean: "npm cache clean --force",
                      cleanSafe: true, builtin: true),
        LocationEntry(name: "cargo-registry", tool: "cargo", path: "~/.cargo/registry",
                      clean: "cargo cache --autoclean (cargo-cache), or delete ~/.cargo/registry/cache", cleanSafe: true,
                      builtin: true),
        LocationEntry(name: "homebrew-cache", tool: "brew", path: "~/Library/Caches/Homebrew", clean: "brew cleanup --prune=all",
                      cleanSafe: true, builtin: true),
        LocationEntry(name: "cocoapods-cache", tool: "cocoapods", path: "~/Library/Caches/CocoaPods", clean: "pod cache clean --all",
                      cleanSafe: true, builtin: true),
        LocationEntry(name: "docker-vm", tool: "docker", path: "~/Library/Containers/com.docker.docker/Data/vms",
                      clean: "docker system prune", cleanSafe: false, builtin: true),
    ]

    public static let builtinIgnores: [IgnoreEntry] = [
        IgnoreEntry(path: "~/Library/Developer/CoreSimulator", reason: "Simulators are spyder's; loadmon reads its inventory."),
        IgnoreEntry(path: "~/.android/avd", reason: "Emulators are spyder's; loadmon reads its inventory."),
    ]

    static let entryKeys: Set<String> = ["name", "tool", "path", "command", "scope", "project", "clean", "clean_safe",
                                          "limit_gib", "note", "disabled"]

    /// Parses the curator's file. Strict: an unknown key, a duplicate name or a bad value is an
    /// error, so a typo cannot silently drop a location. `builtins` come first; an entry with the
    /// same name replaces one, and `"disabled": true` removes it.
    public static func parse(_ data: Data, builtins: [LocationEntry] = LocationSpec.builtins,
                             builtinIgnores: [IgnoreEntry] = LocationSpec.builtinIgnores) throws -> LocationSpec {
        guard let root = try? JSONSerialization.jsonObject(with: data), let object = root as? [String: Any] else {
            throw SpecError.bad("not a JSON object")
        }
        for key in object.keys where !["locations", "ignore", "version"].contains(key) {
            throw SpecError.bad("unknown key \(key)")
        }
        var entries = builtins
        var seen = Set<String>()
        for (index, raw) in ((object["locations"] as? [Any]) ?? []).enumerated() {
            let at = "locations[\(index)]"
            guard let item = raw as? [String: Any] else { throw SpecError.bad("\(at) is not an object") }
            for key in item.keys where !entryKeys.contains(key) { throw SpecError.bad("\(at): unknown key \(key)") }
            guard let name = item["name"] as? String, LocationSpec.validName(name) else { throw SpecError.bad("\(at).name") }
            guard seen.insert(name).inserted else { throw SpecError.bad("\(at): duplicate name \(name)") }
            entries.removeAll { $0.name == name }
            if let disabled = item["disabled"] {
                guard let flag = disabled as? Bool else { throw SpecError.bad("\(at).disabled") }
                if flag { continue }
            }
            guard let tool = item["tool"] as? String, !tool.isEmpty else { throw SpecError.bad("\(at).tool") }
            let path = item["path"] as? String
            if item["path"] != nil, path?.isEmpty ?? true { throw SpecError.bad("\(at).path") }
            var command: [String]?
            if let rawCommand = item["command"] {
                guard let list = rawCommand as? [String], !list.isEmpty else { throw SpecError.bad("\(at).command") }
                command = list
            }
            guard (path == nil) != (command == nil) else { throw SpecError.bad("\(at): give exactly one of path and command") }
            var scope = LocationEntry.Scope.shared
            if let rawScope = item["scope"] {
                guard let text = rawScope as? String, let parsed = LocationEntry.Scope(rawValue: text) else {
                    throw SpecError.bad("\(at).scope")
                }
                scope = parsed
            }
            let project = item["project"] as? String
            if item["project"] != nil, !(project?.hasPrefix("/") ?? false) { throw SpecError.bad("\(at).project") }
            switch scope {
            case .project: guard project != nil else { throw SpecError.bad("\(at): a project location needs project") }
            case .shared: guard project == nil else { throw SpecError.bad("\(at): a shared location has no project") }
            }
            let clean = item["clean"] as? String
            if item["clean"] != nil, clean == nil { throw SpecError.bad("\(at).clean") }
            var cleanSafe = false
            if let rawSafe = item["clean_safe"] {
                guard let flag = rawSafe as? Bool else { throw SpecError.bad("\(at).clean_safe") }
                cleanSafe = flag
            }
            var limit: Double?
            if let rawLimit = item["limit_gib"] {
                guard let number = rawLimit as? NSNumber, !(rawLimit is Bool), number.doubleValue > 0 else {
                    throw SpecError.bad("\(at).limit_gib")
                }
                limit = number.doubleValue
            }
            let note = item["note"] as? String
            if item["note"] != nil, note == nil { throw SpecError.bad("\(at).note") }
            entries.append(LocationEntry(name: name, tool: tool, path: path, command: command, scope: scope, project: project,
                                         clean: clean, cleanSafe: cleanSafe, limitGiB: limit, note: note))
        }
        var ignores = builtinIgnores
        for (index, raw) in ((object["ignore"] as? [Any]) ?? []).enumerated() {
            let at = "ignore[\(index)]"
            guard let item = raw as? [String: Any] else { throw SpecError.bad("\(at) is not an object") }
            for key in item.keys where !["path", "reason"].contains(key) { throw SpecError.bad("\(at): unknown key \(key)") }
            guard let path = item["path"] as? String, !path.isEmpty else { throw SpecError.bad("\(at).path") }
            guard let reason = item["reason"] as? String, !reason.isEmpty else { throw SpecError.bad("\(at): give a reason") }
            ignores.append(IgnoreEntry(path: path, reason: reason))
        }
        if object["locations"] != nil, !(object["locations"] is [Any]) { throw SpecError.bad("locations is not a list") }
        if object["ignore"] != nil, !(object["ignore"] is [Any]) { throw SpecError.bad("ignore is not a list") }
        return LocationSpec(entries: entries, ignores: ignores)
    }

    static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 64 && name.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || "-_.".contains($0)) }
    }
}

// MARK: Candidate roots (section 25.5)

/// Turns a written path into the directory a curator would name: the tool's folder, not the
/// file. `~/Library/Caches/go-build/ab/cd-d` is `~/Library/Caches/go-build`.
public enum CandidateRoot {
    public static func root(_ path: String, home: String) -> String? {
        var path = path
        if path.hasPrefix("/var/folders/") { path = "/private" + path }
        if path.hasPrefix(home + "/") {
            let parts = path.dropFirst(home.count + 1).split(separator: "/").map(String.init)
            guard let first = parts.first else { return nil }
            let depth: Int
            if first == "Library" {
                depth = parts.count > 1 && parts[1] == "Developer" ? 4 : 3
            } else if first == ".local" {
                depth = 3
            } else {
                depth = 2
            }
            // A change to a shallower directory (an entry added to ~/Library itself) names no tool's
            // folder; as a candidate it would be ~/Library, 200 GiB to walk (🎯T5).
            guard parts.count >= depth else { return nil }
            return home + "/" + parts.prefix(depth).joined(separator: "/")
        }
        // The per-user temporary and cache folders: /private/var/folders/<a>/<b>/{T,C}/<name>.
        let folders = "/private/var/folders/"
        if path.hasPrefix(folders) {
            let parts = path.dropFirst(folders.count).split(separator: "/").map(String.init)
            guard parts.count >= 4 else { return nil }
            return folders + parts.prefix(4).joined(separator: "/")
        }
        return nil
    }

    /// `path` is `root` or inside it.
    public static func covers(_ root: String, _ path: String) -> Bool {
        path == root || path.hasPrefix(root.hasSuffix("/") ? root : root + "/")
    }
}

// MARK: Shared locations (section 25.3)

/// One run, for blaming a shared location's growth.
public struct RunSpan: Equatable, Sendable {
    public var project: String
    public var started: Double
    public var ended: Double

    public init(project: String, started: Double, ended: Double) {
        self.project = project
        self.started = started
        self.ended = ended
    }
}

public struct LocationState: Equatable, Sendable, Codable {
    public var bytes: UInt64
    public var at: Double
    /// The lowest size since the last alert cleared: growth is measured from here.
    public var baseline: UInt64
    public var baselineAt: Double
}

public struct LocationBook: Sendable {
    public private(set) var states: [String: LocationState] = [:]
    public private(set) var alerts: [String: RetainedAlert] = [:]

    public init(states: [String: LocationState] = [:]) {
        self.states = states
    }

    public func due(_ name: String, now: Double, config: LocationConfig, remeasureSeconds: Double) -> Bool {
        guard let state = states[name] else { return true }
        let every = alerts[name] != nil ? min(config.measureSeconds, remeasureSeconds) : config.measureSeconds
        return now - state.at >= every
    }

    public static func limit(_ entry: LocationEntry, config: LocationConfig) -> UInt64 {
        UInt64((entry.limitGiB ?? config.growthGiB) * ProfileConfig.gib)
    }

    /// A walk of a shared location finished. `runs` are the runs that might have grown it.
    public mutating func measured(_ entry: LocationEntry, paths: [String], bytes: UInt64, at: Double, runs: [RunSpan],
                                  config: LocationConfig, home: String) {
        let limit = LocationBook.limit(entry, config: config)
        guard var state = states[entry.name] else {
            states[entry.name] = LocationState(bytes: bytes, at: at, baseline: bytes, baselineAt: at)
            return
        }
        state.bytes = bytes
        state.at = at
        if let alert = alerts[entry.name] {
            if bytes <= state.baseline &+ limit / 2 {
                // Freed: start again from here.
                alerts.removeValue(forKey: entry.name)
                state.baseline = bytes
                state.baselineAt = at
            } else {
                var updated = alert
                updated.sizeBytes = bytes
                updated.retainedBytes = Int64(clamping: bytes) - Int64(clamping: state.baseline)
                updated.finding = LocationBook.text(entry, paths: paths, state: state, runs: runs, home: home)
                alerts[entry.name] = updated
            }
            states[entry.name] = state
            return
        }
        if bytes < state.baseline {
            state.baseline = bytes
            state.baselineAt = at
        }
        states[entry.name] = state
        let growth = bytes - state.baseline
        guard growth >= limit, limit > 0 else { return }
        alerts[entry.name] = RetainedAlert(project: "", kind: .location, since: at, baselineBytes: state.baseline,
                                           sizeBytes: bytes, retainedBytes: Int64(clamping: growth), limitBytes: limit,
                                           runs: Set(LocationBook.blame(runs, from: state.baselineAt, to: at).map(\.project)).count,
                                           finding: LocationBook.text(entry, paths: paths, state: state, runs: runs, home: home),
                                           key: entry.key)
    }

    mutating func setAlert(_ name: String, _ alert: RetainedAlert) { alerts[name] = alert }

    /// Drops the state of locations no longer in the spec.
    public mutating func keep(_ names: Set<String>) {
        states = states.filter { names.contains($0.key) }
        alerts = alerts.filter { names.contains($0.key) }
    }

    /// Runs that overlap the span, most time first.
    static func blame(_ runs: [RunSpan], from: Double, to: Double) -> [(project: String, runs: Int, seconds: Double)] {
        var by: [String: (runs: Int, seconds: Double)] = [:]
        for run in runs where run.ended >= from && run.started <= to {
            let overlap = min(run.ended, to) - max(run.started, from)
            var have = by[run.project] ?? (0, 0)
            have.runs += 1
            have.seconds += max(0, overlap)
            by[run.project] = have
        }
        return by.map { ($0.key, $0.value.runs, $0.value.seconds) }
            .sorted { $0.seconds == $1.seconds ? $0.project < $1.project : $0.seconds > $1.seconds }
    }

    static func text(_ entry: LocationEntry, paths: [String], state: LocationState, runs: [RunSpan], home: String) -> String {
        let shown = paths.map { LocationBook.tilde($0, home: home) }.joined(separator: ", ")
        let growth = state.bytes > state.baseline ? state.bytes - state.baseline : 0
        let date = Date(timeIntervalSince1970: state.baselineAt)
        let when = LocationBook.dateFormatter.string(from: date)
        var text = "The shared location \(entry.name) (\(shown)) has grown \(Format.bytes(growth)) since \(when) "
            + "(\(Format.bytes(state.baseline)) to \(Format.bytes(state.bytes)))."
        let blamed = LocationBook.blame(runs, from: state.baselineAt, to: state.at)
        if blamed.isEmpty {
            text += " No project ran heavily meanwhile."
        } else {
            let names = blamed.prefix(5).map { "\(ProjectKey.name($0.project)) (\($0.runs) run\($0.runs == 1 ? "" : "s"))" }
            text += " It is shared, so its growth is put down to the projects that ran meanwhile: \(names.joined(separator: ", "))."
        }
        if let clean = entry.clean {
            text += " To free it: \(clean)." + (entry.cleanSafe ? " The tool rebuilds what it needs." : "")
        }
        return text
    }

    static let dateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.locale = Locale(identifier: "en_US_POSIX")
        f.dateFormat = "yyyy-MM-dd HH:mm"
        return f
    }()

    static func tilde(_ path: String, home: String) -> String {
        path.hasPrefix(home + "/") ? "~" + path.dropFirst(home.count) : path
    }
}

// MARK: Candidates (section 25.5)

public struct CandidateProject: Equatable, Sendable, Codable {
    /// Start times of the runs that touched the root, newest last.
    public var runs: [Double] = []
    /// Executables seen with a file under the root open for writing, and how many times.
    public var writers: [String: Int] = [:]
    public var lastSeen: Double = 0
    /// Folds in which FSEvents reported the root while this project was in a run.
    public var activeFolds = 0

    public init() {}

    enum CodingKeys: String, CodingKey { case runs, writers, lastSeen, activeFolds }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        runs = try c.decodeIfPresent([Double].self, forKey: .runs) ?? []
        writers = try c.decodeIfPresent([String: Int].self, forKey: .writers) ?? [:]
        lastSeen = try c.decodeIfPresent(Double.self, forKey: .lastSeen) ?? 0
        activeFolds = try c.decodeIfPresent(Int.self, forKey: .activeFolds) ?? 0
    }
}

public struct Candidate: Equatable, Sendable, Codable {
    public var root: String
    public var firstSeen: Double
    public var lastSeen: Double
    /// Folds in which the root changed while some project was running, and while none was.
    public var busyFolds = 0
    public var idleFolds = 0
    /// Folds in which FSEvents reported the root at all.
    public var changedFolds = 0
    public var projects: [String: CandidateProject] = [:]
    public var firstBytes: UInt64?
    public var firstBytesAt: Double?
    public var lastBytes: UInt64?
    public var lastBytesAt: Double?

    public var gained: Int64? {
        guard let first = firstBytes, let last = lastBytes else { return nil }
        return Int64(clamping: last) - Int64(clamping: first)
    }
}

/// Where projects' runs write outside their trees. FSEvents says what changed but not who
/// changed it, so a change while projects run counts for each of them; a write seen through a
/// process's open files counts for its project alone and names the writer.
public struct CandidateBook: Sendable, Codable {
    public static let rootLimit = 1000
    public static let runLimit = 50
    /// A root nothing has touched for this long is dropped.
    public static let staleSeconds = 7 * 86400.0

    public private(set) var roots: [String: Candidate] = [:]

    public init() {}

    /// Drops roots the current collapse rule would not produce (a saved book from an earlier rule).
    public mutating func keepRoots(home: String) {
        roots = roots.filter { CandidateRoot.root($0.key, home: home) == $0.key }
    }

    public struct Write: Equatable, Sendable {
        public var project: String
        public var root: String
        public var writer: String

        public init(project: String, root: String, writer: String) {
            self.project = project
            self.root = root
            self.writer = writer
        }
    }

    /// One fold. `changed`: roots FSEvents reported. `active`: projects in a run, with when it started.
    public mutating func fold(now: Double, changed: Set<String>, writes: [Write], active: [String: Double]) {
        let touched = changed.union(writes.map(\.root))
        for root in touched.sorted() {
            var candidate = roots[root] ?? Candidate(root: root, firstSeen: now, lastSeen: now)
            candidate.lastSeen = now
            if active.isEmpty { candidate.idleFolds += 1 } else { candidate.busyFolds += 1 }
            if changed.contains(root) {
                candidate.changedFolds += 1
                for (project, started) in active {
                    CandidateBook.credit(&candidate, project, run: started, now: now)
                    candidate.projects[project]?.activeFolds += 1
                }
            }
            roots[root] = candidate
        }
        for write in writes {
            guard var candidate = roots[write.root] else { continue }
            if let started = active[write.project] { CandidateBook.credit(&candidate, write.project, run: started, now: now) }
            candidate.projects[write.project, default: CandidateProject()].writers[write.writer, default: 0] += 1
            candidate.projects[write.project]?.lastSeen = now
            roots[write.root] = candidate
        }
        roots = roots.filter { now - $0.value.lastSeen < CandidateBook.staleSeconds }
        if roots.count > CandidateBook.rootLimit {
            let drop = roots.values.sorted { $0.lastSeen < $1.lastSeen }.prefix(roots.count - CandidateBook.rootLimit)
            for candidate in drop { roots.removeValue(forKey: candidate.root) }
        }
    }

    private static func credit(_ candidate: inout Candidate, _ project: String, run: Double, now: Double) {
        var entry = candidate.projects[project] ?? CandidateProject()
        if !entry.runs.contains(run) { entry.runs.append(run) }
        if entry.runs.count > runLimit { entry.runs.removeFirst(entry.runs.count - runLimit) }
        entry.lastSeen = now
        candidate.projects[project] = entry
    }

    /// Worth a curator's look for `project`: its runs touched the root `candidateMinRuns` times,
    /// and either one of its processes was caught writing there, or at least half the times the
    /// root changed were during its runs. Something runs nearly all the time on a busy machine,
    /// so "changed while something ran" says little; "changed while this project ran" does.
    public static func qualifies(_ candidate: Candidate, project: String, config: LocationConfig) -> Bool {
        guard let entry = candidate.projects[project], entry.runs.count >= config.candidateMinRuns else { return false }
        if !entry.writers.isEmpty { return true }
        return 2 * entry.activeFolds >= candidate.changedFolds
    }

    public static func qualifies(_ candidate: Candidate, config: LocationConfig) -> Bool {
        candidate.projects.keys.contains { qualifies(candidate, project: $0, config: config) }
    }

    public func listed(config: LocationConfig) -> [Candidate] {
        roots.values.filter { CandidateBook.qualifies($0, config: config) }.sorted { $0.root < $1.root }
    }

    /// Listed roots whose size is due, the most-run first.
    public func toMeasure(now: Double, config: LocationConfig, excluding: (String) -> Bool) -> [String] {
        // The cheap test first: matching a root against every location and ignore is the costly part.
        listed(config: config)
            .filter { now - ($0.lastBytesAt ?? -Double.infinity) >= config.candidateMeasureSeconds && !excluding($0.root) }
            .sorted { ($0.projects.values.map(\.runs.count).max() ?? 0) > ($1.projects.values.map(\.runs.count).max() ?? 0) }
            .prefix(config.candidateMeasureLimit)
            .map(\.root)
    }

    public mutating func measured(_ root: String, bytes: UInt64, at: Double) {
        guard var candidate = roots[root] else { return }
        if candidate.firstBytes == nil {
            candidate.firstBytes = bytes
            candidate.firstBytesAt = at
        }
        candidate.lastBytes = bytes
        candidate.lastBytesAt = at
        roots[root] = candidate
    }
}

// MARK: Spyder (section 25.4)

/// Spyder's `sim_inventory`, schema 1.
public struct SpyderInventory: Equatable, Sendable {
    public struct Device: Equatable, Sendable {
        public var kind: String
        public var id: String
        public var name: String
        public var state: String
        public var bytes: UInt64?
        public var ownerKind: String
        public var owner: String?
        public var project: String?
        public var createdBySpyder: Bool
        public var createdForProject: String?
        public var lastLeasedByProject: String?
        public var lastUsedAt: Double?

        /// The project to name for it: the one it was made for, else the last to lease it.
        public var blamedProject: String? { createdForProject ?? lastLeasedByProject }
    }

    public struct Runtime: Equatable, Sendable {
        public var kind: String
        public var id: String
        public var version: String
        public var bytes: UInt64?
        public var deletable: Bool
        public var usedBy: Int
        /// Why spyder will not prune it (`newest`: the newest image of its platform), or nil.
        public var keep: String?
    }

    public var generatedAt: Double?
    public var devices: [Device]
    public var runtimes: [Runtime]
    /// Spyder could not read everything: the lists are a lower bound.
    public var errors: [String] = []

    public static let schemaVersion = 1

    public enum ParseError: Error, CustomStringConvertible {
        case bad(String)
        public var description: String {
            switch self {
            case let .bad(what): return "spyder inventory: \(what)"
            }
        }
    }

    public static func parse(_ data: Data) throws -> SpyderInventory {
        guard var object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { throw ParseError.bad("not a JSON object") }
        // Spyder's REST verbs answer in MCP's shape: {"content": [{"type": "text", "text": "<json>"}]}.
        if object["schema_version"] == nil, let content = object["content"] as? [[String: Any]],
           let text = content.first(where: { $0["type"] as? String == "text" })?["text"] as? String {
            if object["isError"] as? Bool == true { throw ParseError.bad("spyder reported an error: \(text.prefix(200))") }
            guard let inner = (try? JSONSerialization.jsonObject(with: Data(text.utf8))) as? [String: Any] else {
                throw ParseError.bad("content is not a JSON object")
            }
            object = inner
        }
        guard let version = object["schema_version"] as? Int else { throw ParseError.bad("no schema_version") }
        guard version == schemaVersion else { throw ParseError.bad("schema_version \(version), expected \(schemaVersion)") }
        var devices: [Device] = []
        for raw in (object["devices"] as? [[String: Any]]) ?? [] {
            guard let id = raw["id"] as? String else { continue }
            let owner = raw["owner"] as? [String: Any] ?? [:]
            let createdFor = raw["created_for"] as? [String: Any] ?? [:]
            let leased = raw["last_leased_by"] as? [String: Any] ?? [:]
            devices.append(Device(kind: raw["kind"] as? String ?? "", id: id, name: raw["name"] as? String ?? id,
                                  state: raw["state"] as? String ?? "", bytes: bytes(raw["bytes"]),
                                  ownerKind: owner["kind"] as? String ?? "none", owner: owner["owner"] as? String,
                                  project: owner["project"] as? String, createdBySpyder: raw["created_by_spyder"] as? Bool ?? false,
                                  createdForProject: createdFor["project"] as? String,
                                  lastLeasedByProject: leased["project"] as? String, lastUsedAt: time(raw["last_used_at"])))
        }
        var runtimes: [Runtime] = []
        for raw in (object["runtimes"] as? [[String: Any]]) ?? [] {
            guard let id = raw["id"] as? String else { continue }
            let used = raw["used_by"] as? [String: Any] ?? [:]
            runtimes.append(Runtime(kind: raw["kind"] as? String ?? "", id: id, version: raw["version"] as? String ?? "",
                                    bytes: bytes(raw["bytes"]), deletable: raw["deletable"] as? Bool ?? false,
                                    usedBy: used["count"] as? Int ?? (used["ids"] as? [Any])?.count ?? 0,
                                    keep: raw["keep"] as? String))
        }
        var errors: [String] = []
        for item in (object["errors"] as? [Any]) ?? [] {
            if let text = item as? String { errors.append(text) } else if let o = item as? [String: Any] {
                errors.append((o["message"] as? String) ?? (o["error"] as? String) ?? "\(o)")
            }
        }
        if let one = object["errors"] as? String { errors.append(one) }
        return SpyderInventory(generatedAt: time(object["generated_at"]), devices: devices, runtimes: runtimes, errors: errors)
    }

    static func bytes(_ value: Any?) -> UInt64? {
        guard let number = value as? NSNumber, !(value is Bool), number.doubleValue >= 0 else { return nil }
        return number.uint64Value
    }

    /// Epoch seconds, or an ISO 8601 string.
    static func time(_ value: Any?) -> Double? {
        if let number = value as? NSNumber, !(value is Bool) { return number.doubleValue }
        guard let text = value as? String else { return nil }
        let full = ISO8601DateFormatter()
        full.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = full.date(from: text) { return date.timeIntervalSince1970 }
        let plain = ISO8601DateFormatter()
        if let date = plain.date(from: text) { return date.timeIntervalSince1970 }
        // More than three fractional digits (Go's RFC 3339): drop the fraction, keep the offset.
        guard let dot = text.firstIndex(of: "."), let end = text[dot...].firstIndex(where: { !$0.isNumber && $0 != "." }) else { return nil }
        let fraction = Double("0" + text[dot..<end]) ?? 0
        return plain.date(from: String(text[..<dot]) + String(text[end...])).map { $0.timeIntervalSince1970 + fraction }
    }

    static func running(_ state: String) -> Bool {
        ["booted", "booting", "running", "online", "shutting down"].contains(state.lowercased())
    }

    /// Shut-down devices nothing owns that have been idle `idleDays`, and runtimes nothing uses.
    public func idleUnowned(now: Double, config: SpyderConfig) -> [Device] {
        devices.filter { device in
            device.ownerKind == "none" && !SpyderInventory.running(device.state)
                && now - (device.lastUsedAt ?? -Double.infinity) >= config.idleDays * 86400
        }
    }

    /// What `spyder sim prune-runtimes` would delete: deletable, used by nothing, not kept.
    public var unusedRuntimes: [Runtime] { runtimes.filter { $0.usedBy == 0 && $0.deletable && $0.keep == nil } }

    /// The two spyder alerts. A standing alert clears only below half its threshold, and never
    /// on an inventory with errors: an incomplete list cannot show the space is gone.
    public func alerts(now: Double, config: SpyderConfig, standing: [String: RetainedAlert]) -> [String: RetainedAlert] {
        var out: [String: RetainedAlert] = [:]
        let limit = UInt64(config.minGiB * ProfileConfig.gib)
        let days = "\(Int(config.idleDays.rounded()))d"

        let idle = idleUnowned(now: now, config: config)
        let idleBytes = idle.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }
        let devicesKey = LocationKey.spyderDevices
        if idleBytes >= limit || (standing[devicesKey] != nil && idleBytes > limit / 2) {
            var text = "\(idle.count) simulator\(idle.count == 1 ? "" : "s") or emulator\(idle.count == 1 ? "" : "s") that nothing owns "
                + "\(idle.count == 1 ? "has" : "have") been idle for more than \(Int(config.idleDays.rounded())) days and "
                + "\(idle.count == 1 ? "holds" : "hold") \(Format.bytes(idleBytes))."
            var byProject: [String: UInt64] = [:]
            for device in idle { if let project = device.blamedProject { byProject[project, default: 0] &+= device.bytes ?? 0 } }
            if !byProject.isEmpty {
                let names = byProject.sorted { $0.value > $1.value }.prefix(5).map { "\(ProjectKey.name($0.key)) (\(Format.bytes($0.value)))" }
                text += " Some were made for or last leased by: \(names.joined(separator: ", "))."
            }
            text += " To keep one, mark it with `spyder sim claim <udid> --as <owner>`."
            text += " `spyder sim prune --unowned --idle \(days)` lists them without deleting anything; "
                + "add `--yes --as <owner>` to delete them."
            out[devicesKey] = RetainedAlert(project: "", kind: .spyder, since: standing[devicesKey]?.since ?? now, baselineBytes: 0,
                                            sizeBytes: idleBytes, retainedBytes: Int64(clamping: idleBytes), limitBytes: limit,
                                            runs: idle.count, finding: text, key: LocationKey.key(devicesKey))
        }

        let unused = unusedRuntimes
        let unusedBytes = unused.reduce(UInt64(0)) { $0 &+ ($1.bytes ?? 0) }
        let runtimesKey = LocationKey.spyderRuntimes
        if unusedBytes >= limit || (standing[runtimesKey] != nil && unusedBytes > limit / 2) {
            let versions = unused.map { $0.version.isEmpty ? $0.id : $0.version }.sorted().joined(separator: ", ")
            let text = "\(unused.count) simulator runtime\(unused.count == 1 ? "" : "s") or system image\(unused.count == 1 ? "" : "s") "
                + "that no simulator or emulator uses \(unused.count == 1 ? "holds" : "hold") \(Format.bytes(unusedBytes)) (\(versions)). "
                + "`spyder sim prune-runtimes` lists them without deleting anything; add `--yes --as <owner>` to delete them."
            out[runtimesKey] = RetainedAlert(project: "", kind: .spyder, since: standing[runtimesKey]?.since ?? now, baselineBytes: 0,
                                             sizeBytes: unusedBytes, retainedBytes: Int64(clamping: unusedBytes), limitBytes: limit,
                                             runs: unused.count, finding: text, key: LocationKey.key(runtimesKey))
        }
        if !errors.isEmpty { for (key, alert) in standing where out[key] == nil { out[key] = alert } }
        return out
    }
}
