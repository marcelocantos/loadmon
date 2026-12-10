// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// What sits at `<dir>/.git`.
public enum GitEntry: Equatable, Sendable {
    case directory
    /// A worktree or submodule: the file's text (`gitdir: <path>`).
    case file(String)
}

public protocol ProjectFS: Sendable {
    func gitEntry(_ directory: String) -> GitEntry?
    /// The working directories of a repository's linked worktrees.
    func worktrees(_ project: String) -> [String]
}

/// Maps a process's working directory to its project: the main working tree of the git
/// repository it is in. Linked worktrees map to the repository they belong to, so every
/// thread and worktree of one repository shares one project (section 24.1).
public final class ProjectResolver: @unchecked Sendable {
    public static let cacheLimit = 4096
    /// Working directories under these are never in a project, and are not looked at.
    static let systemPrefixes = ["/System/", "/Applications/", "/Library/", "/usr/", "/bin/", "/sbin/", "/opt/", "/dev/", "/cores/"]

    let fs: ProjectFS
    let home: String
    /// Paths a lookup may touch. A working directory under a volume that is not permitted, or
    /// under a privacy-protected folder, has no project and is not looked at (🎯T27, 🎯T28).
    let access: PathAccess
    private let lock = NSLock()
    private var cache: [String: String?] = [:]
    /// Bounded lookups resolve here, one at a time, so a volume that has stopped answering
    /// (19 Nov: `/Volumes/Storage` answered `stat` but not `open`) stalls this queue, never
    /// the sampler. Paths queued and not yet resolved.
    private let worker = DispatchQueue(label: "com.marcelocantos.loadmon.projects", qos: .utility)
    private var pending = Set<String>()
    /// When the job the worker is running started, and its directory.
    private var busy: (since: Date, cwd: String)?
    private var reportedStall: String?

    public init(fs: ProjectFS = OSProjectFS(), home: String, volumes: VolumeAccess = .system) {
        self.fs = fs
        self.home = home
        self.access = PathAccess(home: home, volumes: volumes)
    }

    public func project(_ cwd: String) -> String? {
        lock.lock()
        if let hit = cache[cwd] {
            lock.unlock()
            return hit
        }
        lock.unlock()
        let found = ProjectResolver.resolve(cwd, home: home, fs: fs, access: access)
        lock.lock()
        if cache.count >= ProjectResolver.cacheLimit { cache.removeAll() }
        cache[cwd] = .some(found)
        lock.unlock()
        return found
    }

    /// `project(_:)` that waits at most `seconds`. A directory not resolved by then has no
    /// project this time; it resolves in the background and is cached for the next call. While
    /// the worker is stuck past `seconds`, uncached directories return nil at once.
    public func project(_ cwd: String, within seconds: Double) -> String? {
        lock.lock()
        if let hit = cache[cwd] {
            lock.unlock()
            return hit
        }
        if let busy, Date().timeIntervalSince(busy.since) > seconds {
            let stuck = busy.cwd
            let first = reportedStall != stuck
            reportedStall = stuck
            lock.unlock()
            if first { fputs("loadmon: project lookup stalled on \(stuck); folds go on without it\n", stderr) }
            return nil
        }
        let queued = pending.contains(cwd)
        pending.insert(cwd)
        lock.unlock()
        if queued { return nil }
        let done = DispatchSemaphore(value: 0)
        worker.async { [self] in
            lock.lock()
            busy = (Date(), cwd)
            lock.unlock()
            let found = ProjectResolver.resolve(cwd, home: home, fs: fs, access: access)
            lock.lock()
            busy = nil
            pending.remove(cwd)
            if cache.count >= ProjectResolver.cacheLimit { cache.removeAll() }
            cache[cwd] = .some(found)
            lock.unlock()
            done.signal()
        }
        guard done.wait(timeout: .now() + seconds) == .success else { return nil }
        lock.lock()
        defer { lock.unlock() }
        return cache[cwd] ?? nil
    }

    /// The project with the most of a workload's processes. Ties go to the lower path.
    /// `within`: the bounded lookup, for callers that must not block on the disk.
    public func project(of cwds: [String: Int], within seconds: Double? = nil) -> String? {
        var counts: [String: Int] = [:]
        for (cwd, n) in cwds {
            let found = seconds.map { project(cwd, within: $0) } ?? project(cwd)
            if let project = found { counts[project, default: 0] += n }
        }
        return counts.max { $0.value == $1.value ? $0.key > $1.key : $0.value < $1.value }?.key
    }

    /// The directories whose bytes make up the project's size: its own tree and its linked
    /// worktrees outside it.
    public func roots(_ project: String) -> [String] {
        guard access.permits(project) else { return [project] }
        return [project] + fs.worktrees(project)
            .filter { $0 != project && !$0.hasPrefix(project + "/") && access.permits($0) }.sorted()
    }

    static func resolve(_ cwd: String, home: String, fs: ProjectFS, access: PathAccess) -> String? {
        guard cwd.hasPrefix("/"), cwd != "/" else { return nil }
        if systemPrefixes.contains(where: { cwd.hasPrefix($0) || cwd + "/" == $0 }) { return nil }
        var dir = cwd
        while dir.count > 1, dir.hasSuffix("/") { dir.removeLast() }
        // Nothing under a volume that may raise a prompt, nor a protected folder, is looked at.
        guard access.permits(dir) else { return nil }
        while dir != "/", !dir.isEmpty, dir != home {
            guard access.permits(dir) else { return nil }
            switch fs.gitEntry(dir) {
            case .directory:
                return dir
            case let .file(text):
                return linkedRepository(text, from: dir) ?? dir
            case nil:
                dir = (dir as NSString).deletingLastPathComponent
            }
        }
        return nil
    }

    /// `gitdir: /repo/.git/worktrees/name` (a linked worktree) or `.../.git/modules/name`
    /// (a submodule) belongs to `/repo`.
    static func linkedRepository(_ text: String, from dir: String) -> String? {
        guard let line = text.split(whereSeparator: \.isNewline).first, line.hasPrefix("gitdir:") else { return nil }
        var path = line.dropFirst("gitdir:".count).trimmingCharacters(in: .whitespaces)
        if !path.hasPrefix("/") { path = ((dir as NSString).appendingPathComponent(path) as NSString).standardizingPath }
        for marker in ["/.git/worktrees/", "/.git/modules/"] {
            if let range = path.range(of: marker) { return String(path[..<range.lowerBound]) }
        }
        return nil
    }
}

public struct OSProjectFS: ProjectFS {
    let access: PathAccess

    public init(access: PathAccess = PathAccess(home: NSHomeDirectory())) {
        self.access = access
    }

    public func gitEntry(_ directory: String) -> GitEntry? {
        guard access.permits(directory) else { return nil }
        let path = (directory as NSString).appendingPathComponent(".git")
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) else { return nil }
        if isDirectory.boolValue { return .directory }
        // A `.git` file is one line; anything large is not one.
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: 4096)) ?? Data()
        return .file(String(decoding: data, as: UTF8.self))
    }

    /// `<project>/.git/worktrees/*/gitdir` names each linked worktree's `.git` file.
    public func worktrees(_ project: String) -> [String] {
        guard access.permits(project) else { return [] }
        let base = (project as NSString).appendingPathComponent(".git/worktrees")
        guard let names = try? FileManager.default.contentsOfDirectory(atPath: base) else { return [] }
        var out: [String] = []
        for name in names.sorted() {
            let file = ((base as NSString).appendingPathComponent(name) as NSString).appendingPathComponent("gitdir")
            guard let text = try? String(contentsOfFile: file, encoding: .utf8) else { continue }
            let gitFile = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard gitFile.hasPrefix("/") else { continue }
            let dir = (gitFile as NSString).deletingLastPathComponent
            if access.permits(dir), FileManager.default.fileExists(atPath: dir) { out.append(dir) }
        }
        return out
    }
}

/// A project's size on disk: the allocated bytes of the files under its roots that sit on the
/// project's own volume. A root on another volume (a worktree on an external drive) is left out,
/// since the free-space floor is about the volume the project is on. `fts` with `lstat`, not
/// the URL resource API: that took 20 s for 849 MiB of small files.
public enum ProjectSize {
    /// `extra`: the project's own locations outside its tree, from the spec (section 25.2).
    public static func bytes(_ project: String, resolver: ProjectResolver, extra: [String] = []) -> UInt64? {
        guard resolver.access.permits(project) else { return nil }
        var info = stat()
        guard lstat(project, &info) == 0 else { return nil }
        let device = info.st_dev
        var total: UInt64 = 0
        let roots = resolver.roots(project)
        let outside = extra.filter { path in
            resolver.access.permits(path) && !roots.contains { CandidateRoot.covers($0, path) }
        }
        for root in roots + Array(Set(outside)).sorted() {
            var rootInfo = stat()
            guard lstat(root, &rootInfo) == 0, rootInfo.st_dev == device else { continue }
            guard let bytes = walk(root, device: device) else { return nil }
            total &+= bytes
        }
        return total
    }

    /// A directory's allocated bytes on its own device; nil when it is missing or unreadable.
    public static func directory(_ path: String) -> UInt64? {
        var info = stat()
        guard lstat(path, &info) == 0 else { return nil }
        return walk(path, device: info.st_dev)
    }

    /// Allocated bytes of every file under `root`, not crossing onto another device. Its disk
    /// reads are throttled like the census's, and the thread's policy is restored afterwards,
    /// since the queues that call this run at utility QoS and their threads are reused.
    static func walk(_ root: String, device: dev_t) -> UInt64? {
        let policy = getiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD)
        _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, IOPOL_THROTTLE)
        defer { if policy >= 0 { _ = setiopolicy_np(IOPOL_TYPE_DISK, IOPOL_SCOPE_THREAD, policy) } }
        guard let path = strdup(root) else { return nil }
        defer { free(path) }
        var paths: [UnsafeMutablePointer<CChar>?] = [path, nil]
        guard let fts = fts_open(&paths, FTS_PHYSICAL | FTS_XDEV | FTS_NOCHDIR, nil) else { return nil }
        defer { fts_close(fts) }
        var total: UInt64 = 0
        while true {
            errno = 0
            guard let entry = fts_read(fts) else { return errno == 0 ? total : nil }
            switch Int32(entry.pointee.fts_info) {
            case FTS_DNR, FTS_ERR, FTS_NS:
                return nil
            case FTS_F, FTS_SL, FTS_SLNONE, FTS_DEFAULT:
                if let st = entry.pointee.fts_statp, st.pointee.st_dev == device {
                    total &+= UInt64(max(0, st.pointee.st_blocks)) * 512
                }
            default:
                break
            }
        }
    }
}
