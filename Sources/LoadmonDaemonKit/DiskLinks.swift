// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// A directory that grew over the growth window, with its net growth.
public struct GrowingDirectory: Equatable, Sendable {
    public var path: String
    public var bytes: UInt64

    public init(path: String, bytes: UInt64) {
        self.path = path
        self.bytes = bytes
    }
}

/// What the disk tree says grew, and how to put a kernel path in the tree's form.
public struct GrowthSnapshot: Sendable {
    public var seconds: Double
    public var directories: [GrowingDirectory]
    public var treeForm: @Sendable (String) -> String

    public init(seconds: Double, directories: [GrowingDirectory], treeForm: @escaping @Sendable (String) -> String) {
        self.seconds = seconds
        self.directories = directories
        self.treeForm = treeForm
    }
}

/// How a growing directory was tied to a workload (section 16.5).
public enum LinkConfidence: String, Sendable {
    /// One of the workload's processes holds a file open for writing under the directory.
    case direct
    /// A process's working directory, or the repository holding it, contains the directory.
    case cwd
    case none
}

public struct DirectoryLink: Equatable, Sendable {
    public var path: String
    public var bytes: UInt64
    public var workload: String?
    public var confidence: LinkConfidence
}

/// Section 16.5: which workload is behind each growing directory.
public enum DiskLinks {
    /// A `disk_writer` finding names at most this many directories.
    public static let perFinding = 3
    /// The growing directories considered at each fold.
    public static let growingLimit = 20
    /// Ancestors checked for `.git` when finding a working directory's anchor.
    public static let anchorDepth = 32

    /// The nearest ancestor-or-self of `cwd` that holds `.git`, else `cwd` itself.
    public static func anchor(_ cwd: String, isRepository: (String) -> Bool) -> String {
        var current = cwd
        for _ in 0..<anchorDepth {
            if isRepository(current) { return current }
            let up = (current as NSString).deletingLastPathComponent
            if up == current || up.isEmpty || up == "/" { break }
            current = up
        }
        return cwd
    }

    /// Each workload's working directories and their anchors, in tree form, from the working
    /// directories its live processes were seen in.
    public static func candidates(_ seen: [String: [String]], treeForm: (String) -> String, access: PathAccess)
        -> (cwds: [String: [String]], anchors: [String: [String]]) {
        var cwds: [String: [String]] = [:]
        var anchors: [String: [String]] = [:]
        var repositories: [String: Bool] = [:]
        func isRepository(_ path: String) -> Bool {
            if let known = repositories[path] { return known }
            // A privacy-protected path or an ungranted volume is not opened (🎯T27, 🎯T28).
            let found = access.permits(path) && FileManager.default.fileExists(atPath: path + "/.git")
            repositories[path] = found
            return found
        }
        for (key, list) in seen {
            for cwd in Set(list) where !cwd.isEmpty {
                cwds[key, default: []].append(treeForm(cwd))
                anchors[key, default: []].append(treeForm(anchor(cwd, isRepository: isRepository)))
            }
        }
        return (cwds, anchors)
    }

    static func inside(_ path: String, _ directory: String) -> Bool {
        path == directory || path.hasPrefix(directory == "/" ? "/" : directory + "/")
    }

    /// Links each directory to the candidate workload that wrote most over the window. A
    /// candidate has a working directory inside the directory, a working-directory anchor
    /// that contains it, or a file open for writing under it. All paths are in tree form.
    public static func link(_ directories: [GrowingDirectory], cwds: [String: [String]], anchors: [String: [String]],
                            writing: [String: [String]], written: [String: UInt64]) -> [DirectoryLink] {
        directories.map { dir in
            var best: (key: String, written: UInt64, direct: Bool)?
            let keys = Set(cwds.keys).union(anchors.keys).union(writing.keys).sorted()
            for key in keys {
                let direct = (writing[key] ?? []).contains { inside($0, dir.path) }
                let byCwd = (cwds[key] ?? []).contains { inside($0, dir.path) }
                    || (anchors[key] ?? []).contains { inside(dir.path, $0) }
                guard direct || byCwd else { continue }
                let wrote = written[key] ?? 0
                // Direct evidence wins over a working directory; then the most written.
                if let current = best, (current.direct && !direct) || (current.direct == direct && current.written >= wrote) {
                    continue
                }
                best = (key, wrote, direct)
            }
            guard let best else { return DirectoryLink(path: dir.path, bytes: dir.bytes, workload: nil, confidence: .none) }
            return DirectoryLink(path: dir.path, bytes: dir.bytes, workload: best.key, confidence: best.direct ? .direct : .cwd)
        }
    }

    /// The sentence a `disk_writer` finding gains: the growing directories linked to it.
    public static func sentence(_ links: [DirectoryLink], seconds: Double) -> String {
        guard !links.isEmpty else { return " No directory that grew in the last \(Format.duration(seconds)) is linked to it." }
        let parts = links.map { "\($0.path) (+\(Format.bytes($0.bytes)), confidence \($0.confidence.rawValue))" }
        return " Directories that grew in the last \(Format.duration(seconds)) linked to it: " + parts.joined(separator: "; ") + "."
    }
}

extension Detector {
    /// Names the growing directories behind each `disk_writer` finding, with how each was
    /// linked (section 16.5). Called under the detector's lock, before the incident step.
    func linkDirectories(_ evaluation: inout Evaluation, batch: FoldBatch, now: Double, window: Double) {
        let indices = evaluation.findings.indices.filter {
            evaluation.findings[$0].rule == .diskWriter && evaluation.findings[$0].workload != nil
        }
        guard !indices.isEmpty, let snapshot = growthSnapshot(now) else { return }
        let (cwds, anchors) = DiskLinks.candidates(batch.cwds.mapValues { Array($0.keys) }, treeForm: snapshot.treeForm,
                                                   access: resolver.access)
        // Open files are read only for the workloads a finding names: one `proc_pidinfo` per process.
        var writing: [String: [String]] = [:]
        for index in indices {
            guard let key = evaluation.findings[index].workload else { continue }
            for process in batch.pids[key] ?? [] {
                writing[key, default: []].append(contentsOf: OpenFiles.writing(process.pid).map(snapshot.treeForm))
            }
        }
        let written = writtenOver(window, now: now)
        let links = DiskLinks.link(Array(snapshot.directories.prefix(DiskLinks.growingLimit)), cwds: cwds,
                                   anchors: anchors, writing: writing, written: written)
        for index in indices {
            let key = evaluation.findings[index].workload
            let mine = Array(links.filter { $0.workload == key }.prefix(DiskLinks.perFinding))
            evaluation.findings[index].evidence.finding += DiskLinks.sentence(mine, seconds: snapshot.seconds)
            evaluation.findings[index].evidence.numbers["linked_directories"] = Double(mine.count)
            if let top = mine.first {
                evaluation.findings[index].evidence.numbers["linked_growth_bytes"] = Double(top.bytes)
            }
        }
    }
}
