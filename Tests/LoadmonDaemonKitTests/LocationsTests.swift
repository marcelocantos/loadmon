// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit
@testable import LoadmonDaemonKit
import Testing

/// Section 25 of docs/design.md: the spec, shared locations, candidates and spyder's inventory.

private let gib: UInt64 = 1 << 30
private let home = "/Users/me"
private let t0 = 1_800_000_000.0
private let racing = "/Users/me/work/github.com/acme/racing"
private let engine = "/Users/me/work/github.com/acme/engine"

// MARK: The spec

@Test func theSpecAddsToTheBuiltinsAndCanReplaceOrDisableThem() throws {
    let text = #"""
    {"locations": [
       {"name": "go-build-cache", "tool": "go", "path": "~/cache/go", "clean": "go clean -cache", "clean_safe": true, "limit_gib": 20},
       {"name": "npm-cache", "disabled": true},
       {"name": "racing-derived", "tool": "xcode", "path": "~/Library/Developer/Xcode/DerivedData/Racing-*",
        "scope": "project", "project": "/Users/me/work/github.com/acme/racing", "note": "Unity iOS export"}
     ],
     "ignore": [{"path": "~/Library/Caches/com.apple.Safari", "reason": "the browser's own cache"}]}
    """#
    let spec = try LocationSpec.parse(Data(text.utf8))
    let names = spec.entries.map(\.name)
    #expect(!names.contains("npm-cache"))
    #expect(names.filter { $0 == "go-build-cache" }.count == 1)
    let go = try #require(spec.entries.first { $0.name == "go-build-cache" })
    #expect(go.path == "~/cache/go" && go.command == nil && go.limitGiB == 20 && !go.builtin)
    let derived = try #require(spec.entries.first { $0.name == "racing-derived" })
    #expect(derived.scope == .project && derived.project == racing)
    #expect(spec.ignores.contains { $0.reason == "the browser's own cache" })
    #expect(spec.ignores.contains { $0.path == "~/Library/Developer/CoreSimulator" })
}

@Test func aMistakeInTheSpecIsRefusedNotSkipped() {
    let bad = [
        #"{"locations": [{"name": "x", "tool": "t", "path": "/a", "colour": "red"}]}"#,
        #"{"locations": [{"name": "x", "tool": "t", "path": "/a", "command": ["go"]}]}"#,
        #"{"locations": [{"name": "x", "tool": "t"}]}"#,
        #"{"locations": [{"name": "x", "tool": "t", "path": "/a", "scope": "project"}]}"#,
        #"{"locations": [{"name": "x", "tool": "t", "path": "/a", "project": "/p"}]}"#,
        #"{"locations": [{"name": "x", "tool": "t", "path": "/a"}, {"name": "x", "tool": "t", "path": "/b"}]}"#,
        #"{"locations": [{"name": "has space", "tool": "t", "path": "/a"}]}"#,
        #"{"locations": [{"name": "x", "tool": "t", "path": "/a", "limit_gib": 0}]}"#,
        #"{"ignore": [{"path": "/a"}]}"#,
        #"{"locatons": []}"#,
        "[1]",
    ]
    for text in bad {
        #expect(throws: LocationSpec.SpecError.self) { try LocationSpec.parse(Data(text.utf8)) }
    }
}

// MARK: Candidate roots

@Test func aWrittenPathNamesItsToolsFolder() {
    #expect(CandidateRoot.root("/Users/me/Library/Caches/go-build/ab/cd-d", home: home) == "/Users/me/Library/Caches/go-build")
    #expect(CandidateRoot.root("/Users/me/Library/Developer/Xcode/DerivedData/Racing-abc/Build", home: home)
        == "/Users/me/Library/Developer/Xcode/DerivedData")
    #expect(CandidateRoot.root("/Users/me/.gradle/caches/8.7/transforms", home: home) == "/Users/me/.gradle/caches")
    #expect(CandidateRoot.root("/Users/me/.local/share/uv/python", home: home) == "/Users/me/.local/share/uv")
    #expect(CandidateRoot.root("/var/folders/xy/abc123/T/go-build998/b001", home: home) == "/private/var/folders/xy/abc123/T/go-build998")
    #expect(CandidateRoot.root("/Volumes/Storage/x", home: home) == nil)
    // Shallower than the rule's depth names no tool's folder: ~/Library itself would be a 200 GiB walk.
    #expect(CandidateRoot.root("/Users/me/Library", home: home) == nil)
    #expect(CandidateRoot.root("/Users/me/Library/Caches", home: home) == nil)
    #expect(CandidateRoot.root("/Users/me/.cursor", home: home) == nil)
    #expect(CandidateRoot.root("/Users/me/.cursor/chats", home: home) == "/Users/me/.cursor/chats")
    var book = CandidateBook()
    book.fold(now: t0, changed: ["/Users/me/Library", "/Users/me/Library/Caches/go-build"], writes: [], active: [:])
    book.keepRoots(home: home)
    #expect(book.roots.keys.sorted() == ["/Users/me/Library/Caches/go-build"])
    #expect(CandidateRoot.covers("/a/b", "/a/b/c") && CandidateRoot.covers("/a/b", "/a/b") && !CandidateRoot.covers("/a/b", "/a/bc"))
}

// MARK: Shared locations

private let goCache = LocationEntry(name: "go-build-cache", tool: "go", path: "~/Library/Caches/go-build", clean: "go clean -cache",
                                    cleanSafe: true)

@Test func aSharedLocationThatGrowsPastItsLimitIsPutDownToTheProjectsThatRan() throws {
    var config = LocationConfig()
    config.growthGiB = 10
    var book = LocationBook()
    let paths = ["/Users/me/Library/Caches/go-build"]
    let runs = [RunSpan(project: engine, started: t0 + 100, ended: t0 + 4000),
                RunSpan(project: racing, started: t0 + 5000, ended: t0 + 5600),
                RunSpan(project: engine, started: t0 + 9000, ended: t0 + 12000),
                RunSpan(project: "/Users/me/work/old", started: t0 - 9000, ended: t0 - 8000)]
    book.measured(goCache, paths: paths, bytes: 6 * gib, at: t0, runs: runs, config: config, home: home)
    #expect(book.alerts.isEmpty)
    // It shrank: the low point moves down, so growth counts from there.
    book.measured(goCache, paths: paths, bytes: 4 * gib, at: t0 + 50, runs: runs, config: config, home: home)
    #expect(book.states["go-build-cache"]?.baseline == 4 * gib)
    book.measured(goCache, paths: paths, bytes: 13 * gib, at: t0 + 6000, runs: runs, config: config, home: home)
    #expect(book.alerts.isEmpty)
    book.measured(goCache, paths: paths, bytes: 15 * gib, at: t0 + 13000, runs: runs, config: config, home: home)
    let alert = try #require(book.alerts["go-build-cache"])
    #expect(alert.key == "location:go-build-cache" && alert.kind == .location)
    #expect(alert.retainedBytes == Int64(11 * gib) && alert.baselineBytes == 4 * gib && alert.runs == 2)
    #expect(alert.finding.contains("~/Library/Caches/go-build"))
    #expect(alert.finding.contains("engine (2 runs), racing (1 run)"))
    #expect(!alert.finding.contains("old"))
    #expect(alert.finding.contains("go clean -cache"))
    // Still above half the limit over the low point: it stands, with the new size.
    book.measured(goCache, paths: paths, bytes: 12 * gib, at: t0 + 14000, runs: runs, config: config, home: home)
    #expect(book.alerts["go-build-cache"]?.sizeBytes == 12 * gib)
    // Cleaned: it goes, and growth counts from the new size.
    book.measured(goCache, paths: paths, bytes: 5 * gib, at: t0 + 15000, runs: runs, config: config, home: home)
    #expect(book.alerts.isEmpty)
    #expect(book.states["go-build-cache"]?.baseline == 5 * gib)
}

@Test func anEntrysOwnLimitOverridesTheDefault() {
    var config = LocationConfig()
    config.growthGiB = 10
    var entry = goCache
    entry.limitGiB = 30
    var book = LocationBook()
    book.measured(entry, paths: ["/x"], bytes: 1 * gib, at: t0, runs: [], config: config, home: home)
    book.measured(entry, paths: ["/x"], bytes: 25 * gib, at: t0 + 1, runs: [], config: config, home: home)
    #expect(book.alerts.isEmpty)
    book.measured(entry, paths: ["/x"], bytes: 32 * gib, at: t0 + 2, runs: [], config: config, home: home)
    #expect(book.alerts["go-build-cache"]?.finding.contains("No project ran heavily meanwhile") == true)
}

// MARK: Candidates

@Test func aRootChangedOnlyWhileNothingRunsIsNoise() {
    var config = LocationConfig()
    config.candidateMinRuns = 2
    var book = CandidateBook()
    let cache = "/Users/me/Library/Caches/go-build"
    let spotlight = "/Users/me/Library/Metadata/CoreSpotlight"
    // Two runs of engine touch the cache; Spotlight changes in those folds too, but far more otherwise.
    book.fold(now: t0, changed: [cache, spotlight], writes: [], active: [engine: t0 - 60])
    book.fold(now: t0 + 60, changed: [cache], writes: [], active: [engine: t0 - 60])
    book.fold(now: t0 + 600, changed: [cache, spotlight], writes: [], active: [engine: t0 + 500])
    for i in 0..<3 { book.fold(now: t0 + 1000 + Double(i) * 60, changed: [spotlight], writes: [], active: [:]) }
    // Another project running does not make Spotlight's churn engine's.
    for i in 0..<2 { book.fold(now: t0 + 1200 + Double(i) * 60, changed: [spotlight], writes: [], active: [racing: t0 + 1150]) }
    #expect(book.roots[cache]?.projects[engine]?.runs.count == 2)
    #expect(book.roots[cache]?.busyFolds == 3)
    #expect(book.listed(config: config).map(\.root) == [cache])
    #expect(book.roots[spotlight]?.idleFolds == 3)
    #expect(book.roots[spotlight]?.changedFolds == 7 && book.roots[spotlight]?.projects[engine]?.activeFolds == 2)
    #expect(!CandidateBook.qualifies(book.roots[spotlight]!, project: engine, config: config))
    // A process caught writing there is strong evidence, whatever else changes it.
    book.fold(now: t0 + 2000, changed: [], writes: [CandidateBook.Write(project: racing, root: spotlight, writer: "mds")],
              active: [racing: t0 + 1900])
    book.fold(now: t0 + 3000, changed: [], writes: [CandidateBook.Write(project: racing, root: spotlight, writer: "mds")],
              active: [racing: t0 + 2900])
    #expect(book.listed(config: config).map(\.root) == [cache, spotlight])
    #expect(book.roots[spotlight]?.projects[racing]?.writers == ["mds": 2])
    #expect(book.roots[spotlight]?.projects[engine]?.writers.isEmpty == true)
    #expect(CandidateBook.qualifies(book.roots[spotlight]!, project: racing, config: config))
    #expect(!CandidateBook.qualifies(book.roots[spotlight]!, project: engine, config: config))
    book.measured(cache, bytes: 3 * gib, at: t0 + 100)
    book.measured(cache, bytes: 5 * gib, at: t0 + 200)
    #expect(book.roots[cache]?.gained == Int64(2 * gib))
    #expect(book.toMeasure(now: t0 + 300, config: config, excluding: { _ in false }) == [spotlight])
}

// MARK: Spyder

private let inventory = #"""
{"schema_version": 1, "generated_at": "2026-11-15T09:00:00Z",
 "devices": [
  {"kind": "ios_simulator", "id": "ECE9", "name": "yw2-lane18-16pm", "state": "Shutdown", "bytes": 3500000000,
   "owner": {"kind": "none"}, "created_by_spyder": false, "last_used_at": "2026-10-01T00:00:00Z", "last_used_source": "simctl"},
  {"kind": "ios_simulator", "id": "AC7C", "name": "iPad Pro 13-inch (M4)", "state": "Shutdown", "bytes": 3600000000,
   "owner": {"kind": "none"}, "created_by_spyder": true, "created_for": {"owner": "yw2", "project": "/Users/me/work/yw2"},
   "last_used_at": 1790000000},
  {"kind": "ios_simulator", "id": "CLAIM", "name": "mine", "state": "shutdown", "bytes": 9000000000,
   "owner": {"kind": "claim", "owner": "marcelo"}, "last_used_at": null},
  {"kind": "ios_simulator", "id": "BOOT", "name": "busy", "state": "booted", "bytes": 9000000000, "owner": {"kind": "none"}},
  {"kind": "ios_simulator", "id": "LEASE", "name": "leased", "state": "Shutdown", "bytes": 9000000000,
   "owner": {"kind": "lease", "owner": "racing", "lease_id": "l1"}, "last_used_at": 1700000000},
  {"kind": "ios_simulator", "id": "FRESH", "name": "fresh", "state": "Shutdown", "bytes": 9000000000,
   "owner": {"kind": "none"}, "last_used_at": "2026-11-14T00:00:00Z"},
  {"kind": "android_avd", "id": "Pixel_9", "name": "Pixel_9", "state": "stopped", "bytes": 2000000000,
   "owner": {"kind": "none"}, "last_leased_by": {"owner": "rc", "project": "/Users/me/work/racing"}, "last_used_source": "mtime"}
 ],
 "runtimes": [
  {"kind": "ios_runtime", "id": "rt-18.2", "version": "18.2", "bytes": 8000000000, "deletable": true, "used_by": {"count": 0, "ids": []}},
  {"kind": "ios_runtime", "id": "rt-18.6", "version": "18.6", "bytes": 9000000000, "deletable": true, "used_by": {"count": 3}},
  {"kind": "android_system_image", "id": "android-35", "version": "35", "bytes": 4000000000, "deletable": false,
   "used_by": {"count": 0}},
  {"kind": "android_system_image", "id": "android-37.1", "version": "37.1", "bytes": 8760000000, "deletable": true,
   "used_by": {"count": 0}, "keep": "newest"}
 ]}
"""#

@Test func spydersInventoryNamesIdleUnownedDevicesAndUnusedRuntimes() throws {
    let parsed = try SpyderInventory.parse(Data(inventory.utf8))
    #expect(parsed.devices.count == 7 && parsed.runtimes.count == 4 && parsed.errors.isEmpty)
    let now = try #require(SpyderInventory.time("2026-11-15T09:00:00Z"))
    #expect(parsed.generatedAt == now)
    var config = SpyderConfig()
    config.idleDays = 7
    config.minGiB = 5
    #expect(Set(parsed.idleUnowned(now: now, config: config).map(\.id)) == ["ECE9", "AC7C", "Pixel_9"])
    #expect(parsed.unusedRuntimes.map(\.id) == ["rt-18.2"])
    let alerts = parsed.alerts(now: now, config: config, standing: [:])
    let devices = try #require(alerts[LocationKey.spyderDevices])
    #expect(devices.key == "location:spyder-devices" && devices.runs == 3 && devices.sizeBytes == 9_100_000_000)
    #expect(devices.finding.contains("spyder sim prune --unowned --idle 7d"))
    #expect(devices.finding.contains("yw2 (3.4 GiB), racing (1.9 GiB)"))
    #expect(devices.finding.contains("spyder sim claim"))
    let runtimes = try #require(alerts[LocationKey.spyderRuntimes])
    #expect(runtimes.finding.contains("18.2") && runtimes.finding.contains("spyder sim prune-runtimes"))
    // Above half the threshold, a standing alert stays; a new one would not open.
    config.minGiB = 10
    #expect(parsed.alerts(now: now, config: config, standing: [:])[LocationKey.spyderDevices] == nil)
    #expect(parsed.alerts(now: now, config: config, standing: alerts)[LocationKey.spyderDevices] != nil)
    #expect(parsed.alerts(now: now, config: config, standing: alerts)[LocationKey.spyderDevices]?.since == now)
}

@Test func anIncompleteInventoryNeverClearsAnAlert() throws {
    let now = try #require(SpyderInventory.time("2026-11-15T09:00:00Z"))
    let full = try SpyderInventory.parse(Data(inventory.utf8))
    let standing = full.alerts(now: now, config: SpyderConfig(), standing: [:])
    let partial = try SpyderInventory.parse(Data(#"{"schema_version": 1, "devices": [], "runtimes": [], "errors": ["simctl timed out"]}"#.utf8))
    #expect(partial.errors == ["simctl timed out"])
    #expect(Set(partial.alerts(now: now, config: SpyderConfig(), standing: standing).keys) == Set(standing.keys))
    let empty = try SpyderInventory.parse(Data(#"{"schema_version": 1, "devices": [], "runtimes": []}"#.utf8))
    #expect(empty.alerts(now: now, config: SpyderConfig(), standing: standing).isEmpty)
}

@Test func spydersRestAnswerIsUnwrappedAndItsTimesParse() throws {
    let inner = #"{"schema_version": 1, "generated_at": "2026-11-15T09:22:18.760297+11:00", "devices": [], "runtimes": []}"#
    let wrapped = try JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": inner]]])
    let parsed = try SpyderInventory.parse(wrapped)
    let expected = try #require(SpyderInventory.time("2026-11-14T22:22:18Z"))
    #expect(abs((parsed.generatedAt ?? 0) - expected - 0.760297) < 0.001)
    let failed = try JSONSerialization.data(withJSONObject: ["content": [["type": "text", "text": "boom"]], "isError": true])
    #expect(throws: SpyderInventory.ParseError.self) { try SpyderInventory.parse(failed) }
}

@Test func anInventoryOfAnotherSchemaIsRefused() {
    #expect(throws: SpyderInventory.ParseError.self) { try SpyderInventory.parse(Data(#"{"schema_version": 2}"#.utf8)) }
    #expect(throws: SpyderInventory.ParseError.self) { try SpyderInventory.parse(Data(#"{"devices": []}"#.utf8)) }
}

// MARK: The monitor, with fakes

private final class Sizes: @unchecked Sendable {
    private let lock = NSLock()
    private var bytes: [String: UInt64] = [:]
    private(set) var walks: [String] = []
    subscript(path: String) -> UInt64? {
        get { lock.lock(); defer { lock.unlock() }; return bytes[path] }
        set { lock.lock(); bytes[path] = newValue; lock.unlock() }
    }
    func walk(_ path: String) -> UInt64? {
        lock.lock()
        defer { lock.unlock() }
        walks.append(path)
        return bytes[path]
    }
}

private final class Answer: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Result<Data, LocationMonitor.FetchFailure> = .failure(.init("down"))
    func set(_ next: Result<Data, LocationMonitor.FetchFailure>) { lock.lock(); value = next; lock.unlock() }
    func get() -> Result<Data, LocationMonitor.FetchFailure> { lock.lock(); defer { lock.unlock() }; return value }
}

private func scratch(_ label: String) throws -> String {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-\(label)-\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    // realpath, not resolvingSymlinksInPath: that drops /private, and the kernel reports it.
    guard let real = realpath(root.path, nil) else { return root.path }
    defer { free(real) }
    return String(cString: real)
}

private func touch(_ path: String) {
    FileManager.default.createFile(atPath: path, contents: nil)
    try? FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(Double.random(in: 1...1000))],
                                           ofItemAtPath: path)
}

@Test func theMonitorResolvesWalksAndFlagsASharedLocation() throws {
    let dir = try scratch("monitor")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let cache = dir + "/cache"
    let derived = dir + "/Derived/Racing-abc"
    try FileManager.default.createDirectory(atPath: derived, withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: cache, withIntermediateDirectories: true)
    let spec = dir + "/locations.json"
    try #"""
    {"locations": [
      {"name": "go-build-cache", "tool": "go", "command": ["go", "env", "GOCACHE"], "clean": "go clean -cache"},
      {"name": "racing-derived", "tool": "xcode", "path": "\#(dir)/Derived/Racing-*", "scope": "project", "project": "\#(racing)"}
    ]}
    """#.write(toFile: spec, atomically: true, encoding: .utf8)
    let configPath = dir + "/config.json"
    try #"{"locations": {"spec": "\#(spec)", "builtin": false, "watch": false, "measure_seconds": 0, "growth_gib": 10, "spyder": {"poll_seconds": 0}}}"#
        .write(toFile: configPath, atomically: true, encoding: .utf8)
    let configFile = ConfigFile(path: configPath, development: false, home: home)
    let sizes = Sizes()
    sizes[cache] = 2 * gib
    let answer = Answer()
    answer.set(.success(Data(inventory.utf8)))
    let monitor = LocationMonitor(configFile: configFile, home: home, dataDirectory: dir + "/data", resolver: ProjectResolver(home: home),
                                  walk: { sizes.walk($0) }, runCommand: { argv in argv == ["go", "env", "GOCACHE"] ? cache + "\n" : nil },
                                  fetch: { _ in answer.get() })
    func fold() {
        monitor.fold(now: Date().timeIntervalSince1970, context: LocationContext())
        monitor.settle()
    }
    fold() // resolves
    fold() // walks: the first size is the low point
    #expect(monitor.projectRoots(racing) == [derived])
    #expect(monitor.alerts().map(\.key) == ["location:spyder-devices", "location:spyder-runtimes"])
    sizes[cache] = 13 * gib
    fold()
    let keys = monitor.alerts().map(\.key)
    #expect(keys.contains("location:go-build-cache"))
    // spyder down: unknown is not zero, so its alerts stand.
    answer.set(.failure(.init("connection refused")))
    fold()
    #expect(monitor.alerts().map(\.key) == keys)
    #expect(monitor.snapshot().spyder.error == "connection refused")
    // A broken spec keeps the last good one in force.
    try "{ broken".write(toFile: spec, atomically: true, encoding: .utf8)
    touch(spec)
    fold()
    #expect(monitor.snapshot().specError != nil)
    #expect(monitor.projectRoots(racing) == [derived])
}

@Test func theMonitorKeepsItsBooksAcrossARestart() throws {
    let dir = try scratch("restart")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let cache = dir + "/cache"
    let spec = dir + "/locations.json"
    try #"{"locations": [{"name": "c", "tool": "t", "path": "\#(cache)"}]}"#.write(toFile: spec, atomically: true, encoding: .utf8)
    FileManager.default.createFile(atPath: cache, contents: nil)
    let configPath = dir + "/config.json"
    try #"{"locations": {"spec": "\#(spec)", "builtin": false, "watch": false, "measure_seconds": 0, "growth_gib": 1, "spyder": {"enabled": false}}}"#
        .write(toFile: configPath, atomically: true, encoding: .utf8)
    let configFile = ConfigFile(path: configPath, development: false, home: home)
    let sizes = Sizes()
    sizes[cache] = 1 * gib
    final class Store: @unchecked Sendable {
        let lock = NSLock()
        var values: [String: String] = [:]
    }
    let store = Store()
    func make() -> LocationMonitor {
        LocationMonitor(configFile: configFile, home: home, dataDirectory: dir + "/data", resolver: ProjectResolver(home: home),
                        walk: { sizes.walk($0) },
                        load: { key in store.lock.lock(); defer { store.lock.unlock() }; return store.values[key] },
                        save: { key, value in store.lock.lock(); store.values[key] = value; store.lock.unlock() })
    }
    let first = make()
    for bytes in [1 * gib, 3 * gib] {
        sizes[cache] = bytes
        first.fold(now: Date().timeIntervalSince1970, context: LocationContext())
        first.settle()
        first.fold(now: Date().timeIntervalSince1970, context: LocationContext())
        first.settle()
    }
    #expect(first.alerts().map(\.key) == ["location:c"])
    first.saveState()
    let second = make()
    #expect(second.alerts().map(\.key) == ["location:c"])
}

// MARK: Sizes and the kernel

@Test func aProjectsSizeIncludesItsOwnLocationsOutsideItsTree() throws {
    let dir = try scratch("extra")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let project = dir + "/repo"
    let outside = dir + "/derived"
    try FileManager.default.createDirectory(atPath: project + "/.git", withIntermediateDirectories: true)
    try FileManager.default.createDirectory(atPath: outside, withIntermediateDirectories: true)
    try Data(repeating: 1, count: 1 << 20).write(to: URL(fileURLWithPath: project + "/a"))
    try Data(repeating: 2, count: 4 << 20).write(to: URL(fileURLWithPath: outside + "/b"))
    let resolver = ProjectResolver(home: dir)
    let base = try #require(ProjectSize.bytes(project, resolver: resolver))
    let more = try #require(ProjectSize.bytes(project, resolver: resolver, extra: [outside, project + "/inside", outside]))
    #expect(more - base >= 4 << 20 && more - base < 5 << 20)
}

@Test func aProcessesOpenFilesForWritingAreRead() throws {
    let dir = try scratch("fds")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let writing = dir + "/writing.log"
    let reading = dir + "/reading.txt"
    FileManager.default.createFile(atPath: reading, contents: Data("x".utf8))
    let w = open(writing, O_WRONLY | O_CREAT, 0o644)
    let r = open(reading, O_RDONLY)
    defer { close(w); close(r) }
    let paths = OpenFiles.writing(getpid())
    #expect(paths.contains(writing))
    #expect(!paths.contains(reading))
}

@Test func fsEventsReportAChangedDirectory() async throws {
    let dir = try scratch("fsevents")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let watch = try #require(DirectoryWatch(root: dir))
    defer { watch.stop() }
    // Another process makes the change: the watch ignores the daemon's own writes.
    // FSEventStreamStart returns before fseventsd is delivering to the new stream, and on a
    // loaded host a change made at once can fall before that and never be reported. The
    // daemon's watch runs for good, so only changes after that point matter: keep changing
    // the directory until one is seen.
    func change() throws {
        let child = Process()
        child.executableURL = URL(fileURLWithPath: "/bin/sh")
        child.arguments = ["-c", "mkdir -p \"$1/sub\" && echo x >> \"$1/sub/file\"", "sh", dir]
        try child.run()
        child.waitUntilExit()
    }
    var seen = Set<String>()
    for attempt in 0..<60 where !seen.contains(dir + "/sub") {
        if attempt % 4 == 0 { try change() }
        try await Task.sleep(nanoseconds: 500_000_000)
        seen.formUnion(watch.drain().paths)
    }
    #expect(seen.contains(dir + "/sub"), "saw \(seen.sorted())")
}

@Test func theLocationsConfigIsParsedAndChecked() throws {
    let config = try DaemonConfig.parse(Data(#"""
    {"locations": {"spec": "~/specs/l.json", "builtin": false, "growth_gib": 4, "candidate_min_runs": 3,
                   "spyder": {"url": "http://127.0.0.1:4040/api/v1/sim_inventory", "idle_days": 3, "min_gib": 2}}}
    """#.utf8), development: false, home: home)
    #expect(config.locations.specPath == "~/specs/l.json" && !config.locations.builtin && config.locations.growthGiB == 4)
    #expect(config.locations.candidateMinRuns == 3 && config.locations.spyder.idleDays == 3)
    for bad in [#"{"locations": {"growth_gib": 0}}"#, #"{"locations": {"spyder": {"url": "file:///x"}}}"#,
                #"{"locations": {"candidate_min_runs": 0}}"#, #"{"locations": {"spec": ""}}"#] {
        #expect(throws: DaemonConfig.ConfigError.self) { try DaemonConfig.parse(Data(bad.utf8), development: false, home: home) }
    }
}

@Test func spyderSeesTheLocalCredentialOnlyOnThisMac() throws {
    let dir = NSTemporaryDirectory() + "loadmon-spyder-auth-\(UUID().uuidString)"
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let credential = String(repeating: "ab", count: 32)
    let local = URL(string: "http://127.0.0.1:3030/api/v1/sim_inventory")!
    let elsewhere = URL(string: "http://192.168.1.5:3030/api/v1/sim_inventory")!
    // No file: no header, so spyder's own refusal is what shows.
    #expect(LocationMonitor.spyderCredential(for: local, environment: ["SPYDER_DATA_DIR": dir], home: "/nonexistent") == nil)
    try (credential + "\n").write(toFile: dir + "/local-auth", atomically: true, encoding: .utf8)
    #expect(LocationMonitor.spyderCredential(for: local, environment: ["SPYDER_DATA_DIR": dir], home: "/nonexistent") == credential)
    // The home default is ~/.spyder.
    try FileManager.default.createDirectory(atPath: dir + "/.spyder", withIntermediateDirectories: true)
    try credential.write(toFile: dir + "/.spyder/local-auth", atomically: true, encoding: .utf8)
    #expect(LocationMonitor.spyderCredential(for: local, environment: [:], home: dir) == credential)
    // Never to another host, and never a malformed file.
    #expect(LocationMonitor.spyderCredential(for: elsewhere, environment: ["SPYDER_DATA_DIR": dir], home: dir) == nil)
    try "not a credential".write(toFile: dir + "/local-auth", atomically: true, encoding: .utf8)
    #expect(LocationMonitor.spyderCredential(for: local, environment: ["SPYDER_DATA_DIR": dir], home: "/nonexistent") == nil)
}

// MARK: The overview's census excerpt

@Test func theCensusExcerptRanksBySizeAloneAndHidesNothing() {
    func node(_ path: String, _ size: Double, _ children: [OccupancyNode] = []) -> OccupancyNode {
        OccupancyNode(path: path, bytes: UInt64(size * Double(gib)), share: 0, bytesPerSec: 0, children: children)
    }
    // The popover hides /a/x under /b, which is heavier; the excerpt shows both.
    let home = node("/S/Users/me", 100, [
        node("/S/Users/me/a", 40, [node("/S/Users/me/a/x", 30), node("/S/Users/me/a/y", 10)]),
        node("/S/Users/me/b", 50, [node("/S/Users/me/b/z", 5, [node("/S/Users/me/b/z/deep", 4, [node("/S/Users/me/b/z/deep/deeper", 3)])])]),
    ])
    // The spine down to the home folder holds nearly everything: ranking it would list only ancestors.
    let tree = node("/", 104, [node("/S", 102, [node("/S/Users", 101, [home]), node("/S/x", 1)]), node("/y", 2)])
    let excerpt = CensusExcerpt.largest(tree, limit: 5, maxDepth: 3)
    #expect(excerpt.base == "/S/Users/me")
    let rows: [CensusExcerpt.Row] = excerpt.rows
    let paths: [String] = rows.map { $0.path }
    let depths: [Int] = rows.map { $0.depth }
    #expect(paths == ["/S/Users/me/b", "/S/Users/me/a", "/S/Users/me/a/x", "/S/Users/me/a/y", "/S/Users/me/b/z"])
    #expect(depths == [1, 1, 2, 2, 2])
    // With the home folder named, the excerpt starts there even when it holds less than the spine's share,
    // under the Data volume's firmlink.
    let data = node("/", 200, [node("/System", 190, [node("/System/Volumes", 190, [node("/System/Volumes/Data", 190, [
        node("/System/Volumes/Data/Users", 120, [node("/System/Volumes/Data/Users/me", 120, [node("/System/Volumes/Data/Users/me/work", 80)])]),
        node("/System/Volumes/Data/Applications", 70),
    ])])])])
    let homeExcerpt = CensusExcerpt.largest(data, limit: 5, maxDepth: 2, base: "/Users/me")
    #expect(homeExcerpt.base == "/System/Volumes/Data/Users/me")
    #expect(homeExcerpt.rows.first?.path == "/System/Volumes/Data/Users/me/work")
    #expect(CensusExcerpt.largest(data, limit: 5, maxDepth: 2, base: "/Users/other").base == "/System/Volumes/Data")
    // The volume's root, the overview's default: Applications sits beside Users, outside the home folder.
    let volume = CensusExcerpt.largest(data, limit: 5, maxDepth: 3, base: CensusExcerpt.dataVolume)
    #expect(volume.base == "/System/Volumes/Data")
    #expect(volume.rows.map { $0.path }.contains("/System/Volumes/Data/Applications"))
    #expect(volume.rows.first { $0.path == "/System/Volumes/Data/Users/me/work" }?.depth == 3)
    #expect(CensusExcerpt.largest(tree, limit: 20, maxDepth: 3).rows.contains { $0.path == "/S/Users/me/b/z/deep" })
    #expect(!CensusExcerpt.largest(tree, limit: 20, maxDepth: 3).rows.contains { $0.path == "/S/Users/me/b/z/deep/deeper" })
}

@Test func aLocationInsideAWiderCandidateCoversOnlyPartOfIt() throws {
    let dir = try scratch("coverage")
    defer { try? FileManager.default.removeItem(atPath: dir) }
    let fakeHome = dir + "/home"
    let inner = fakeHome + "/Library/Caches/tool/cache"
    try FileManager.default.createDirectory(atPath: inner, withIntermediateDirectories: true)
    let spec = dir + "/locations.json"
    try #"{"locations": [{"name": "tool-cache", "tool": "t", "path": "\#(inner)"}]}"#.write(toFile: spec, atomically: true, encoding: .utf8)
    let configPath = dir + "/config.json"
    try #"{"locations": {"spec": "\#(spec)", "builtin": false, "watch": true, "candidate_min_runs": 1, "spyder": {"enabled": false}}}"#
        .write(toFile: configPath, atomically: true, encoding: .utf8)
    let configFile = ConfigFile(path: configPath, development: false, home: fakeHome)
    // One process of a running project writes under ~/Library/Caches/tool (the candidate root)
    // and under ~/Library/Caches/other.
    let monitor = LocationMonitor(configFile: configFile, home: fakeHome, dataDirectory: dir + "/data",
                                  resolver: ProjectResolver(home: fakeHome), watchRoot: dir + "/watched",
                                  walk: { _ in 1 }, openFiles: { _ in [inner + "/a.bin", fakeHome + "/Library/Caches/other/b.bin"] })
    var context = LocationContext()
    context.active = [racing: Date().timeIntervalSince1970 - 60]
    context.projects = [racing]
    context.processes = [racing: [(pid: 4242, name: "builder")]]
    monitor.fold(now: Date().timeIntervalSince1970, context: context)
    monitor.settle()
    monitor.fold(now: Date().timeIntervalSince1970, context: context)
    monitor.settle()
    let views = monitor.candidateViews(all: true)
    let tool = try #require(views.first { $0.candidate.root == fakeHome + "/Library/Caches/tool" })
    #expect(tool.covered == "partly, by location tool-cache")
    let other = try #require(views.first { $0.candidate.root == fakeHome + "/Library/Caches/other" })
    #expect(other.covered == nil)
    #expect(other.candidate.projects[racing]?.writers == ["builder": 2])
}
