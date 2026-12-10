// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
#if canImport(Security)
import Security
#endif

/// Identity of one version of a file on disk. A binary replaced in place changes at least one field:
/// a package manager that renames a new file over the old one changes the inode, an in-place rewrite
/// changes the size or modification time, and a rebuilt Mach-O changes its code directory hash.
public struct FileGeneration: Equatable, Sendable {
    public var dev: Int64
    public var ino: Int64
    public var size: Int64
    public var mtimeNs: Int64
    /// Hex code directory hash. Nil for an unsigned file, a script, or when not computed yet.
    public var cdhash: String?

    public init(dev: Int64, ino: Int64, size: Int64, mtimeNs: Int64, cdhash: String? = nil) {
        self.dev = dev
        self.ino = ino
        self.size = size
        self.mtimeNs = mtimeNs
        self.cdhash = cdhash
    }

    /// The file `path` names now (symlinks followed), or nil when it cannot be inspected.
    public static func current(path: String) -> FileGeneration? {
        var info = stat()
        guard stat(path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { return nil }
        let mtime = Int64(info.st_mtimespec.tv_sec) * 1_000_000_000 + Int64(info.st_mtimespec.tv_nsec)
        return FileGeneration(dev: Int64(info.st_dev), ino: Int64(bitPattern: UInt64(info.st_ino)),
                              size: Int64(info.st_size), mtimeNs: mtime)
    }

    public var json: [String: Any] {
        ["device": dev, "inode": ino, "size_bytes": size, "mtime": Double(mtimeNs) / 1e9,
         "cdhash": cdhash.map { $0 as Any } ?? NSNull()]
    }

    /// Names every field that differs, for a change between two observations of one path.
    public func differences(from other: FileGeneration) -> [String] {
        var names: [String] = []
        if dev != other.dev || ino != other.ino { names.append("inode") }
        if size != other.size { names.append("size") }
        if mtimeNs != other.mtimeNs { names.append("mtime") }
        if let a = cdhash, let b = other.cdhash, a != b { names.append("cdhash") }
        return names
    }
}

/// Reads file generations, computing each code directory hash at most once per distinct file version
/// and at most `budget` times between resets. A hash left uncomputed stays null and is filled in by a
/// later observation of the same file version (the database keeps the first non-null hash).
public final class GenerationReader: @unchecked Sendable {
    private struct Key: Hashable { var dev: Int64, ino: Int64, size: Int64, mtimeNs: Int64 }
    private static let maxCached = 1024
    private let lock = NSLock()
    private var cache: [Key: String?] = [:]
    private var remaining: Int
    private let perReset: Int

    public init(hashesPerReset: Int = 8) {
        perReset = hashesPerReset
        remaining = hashesPerReset
    }

    public func resetBudget() {
        lock.lock()
        remaining = perReset
        lock.unlock()
    }

    public func read(path: String, withHash: Bool = true) -> FileGeneration? {
        guard var generation = FileGeneration.current(path: path) else { return nil }
        guard withHash else { return generation }
        let key = Key(dev: generation.dev, ino: generation.ino, size: generation.size, mtimeNs: generation.mtimeNs)
        lock.lock()
        if let known = cache[key] {
            lock.unlock()
            generation.cdhash = known
            return generation
        }
        guard remaining > 0 else { lock.unlock(); return generation }
        remaining -= 1
        lock.unlock()
        let hash = Self.codeDirectoryHash(path: path)
        lock.lock()
        if cache.count >= Self.maxCached { cache.removeAll() }
        cache[key] = .some(hash)
        lock.unlock()
        generation.cdhash = hash
        return generation
    }

    static func codeDirectoryHash(path: String) -> String? {
        #if canImport(Security)
        var code: SecStaticCode?
        guard SecStaticCodeCreateWithPath(URL(fileURLWithPath: path) as CFURL, [], &code) == errSecSuccess,
              let code else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let dictionary = info as? [String: Any],
              let unique = dictionary[kSecCodeInfoUnique as String] as? Data else { return nil }
        return unique.map { String(format: "%02x", $0) }.joined()
        #else
        return nil
        #endif
    }
}

/// A Homebrew keg: `<prefix>/Cellar/<formula>/<version>/…`. Pure path arithmetic, no disk access.
public struct HomebrewKeg: Equatable, Sendable {
    public static let knownPrefixes = ["/opt/homebrew", "/usr/local", "/home/linuxbrew/.linuxbrew"]
    public static let maxVersions = 16

    public var prefix: String
    public var formula: String
    public var version: String

    public var kegRoot: String { "\(prefix)/Cellar/\(formula)/\(version)" }
    public var formulaRoot: String { "\(prefix)/Cellar/\(formula)" }
    /// The stable symlink Homebrew keeps pointing at the active version.
    public var optPath: String { "\(prefix)/opt/\(formula)" }

    public static func parse(_ path: String) -> HomebrewKeg? {
        let parts = path.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
        guard path.hasPrefix("/"), let index = parts.firstIndex(of: "Cellar"),
              index >= 1, parts.count >= index + 3, validName(parts[index + 1]), validName(parts[index + 2])
        else { return nil }
        return HomebrewKeg(prefix: "/" + parts[..<index].joined(separator: "/"),
                           formula: parts[index + 1], version: parts[index + 2])
    }

    /// Formula names are `[A-Za-z0-9@._+-]` (`python@3.13`, `gcc`, `libx11`).
    public static func validName(_ name: String) -> Bool {
        !name.isEmpty && name.count <= 128 && name != "." && name != ".."
            && name.unicodeScalars.allSatisfy { CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789@._+-").contains($0) }
    }

    /// Existing `<prefix>/Cellar/<formula>` directories for every known prefix.
    public static func formulaRoots(_ formula: String, prefixes: [String] = knownPrefixes) -> [String] {
        guard validName(formula) else { return [] }
        return prefixes.map { "\($0)/Cellar/\(formula)" }.filter { path in
            var isDirectory: ObjCBool = false
            return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory) && isDirectory.boolValue
        }
    }

    /// Facts read from disk: installed versions of this formula and the version `opt/<formula>` selects.
    public func installation() -> [String: Any] {
        let all = (try? FileManager.default.contentsOfDirectory(atPath: formulaRoot)) ?? []
        let versions = all.filter { !$0.hasPrefix(".") }.sorted()
        var active: Any = NSNull()
        if let resolved = realpath(optPath, nil) {
            if let keg = HomebrewKeg.parse(String(cString: resolved)), keg.formula == formula { active = keg.version }
            free(resolved)
        }
        return [
            "installed_versions": Array(versions.prefix(Self.maxVersions)),
            "installed_versions_truncated": versions.count > Self.maxVersions,
            "active_version": active,
            "is_active_version": active as? String == version,
        ]
    }

    public var json: [String: Any] {
        ["kind": "homebrew_cellar", "prefix": prefix, "prefix_known": Self.knownPrefixes.contains(prefix),
         "formula": formula, "version": version, "keg_root": kegRoot, "opt_path": optPath]
    }
}
