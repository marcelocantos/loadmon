// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation

/// Locations whose first open makes macOS ask the user for a privacy grant that loadmon does
/// not need (🎯T27, 🎯T28): the Photos and Media libraries, other apps' containers, and the
/// folders behind Mail, Messages, Safari and the rest. The census and the project lookup skip
/// them. Taking a prompt for each one, on every rebuild, was the cost of walking them.
///
/// The list follows Apple's list of privacy-protected locations (the TCC services
/// kTCCServicePhotos, kTCCServiceMediaLibrary, kTCCServiceSystemPolicyAppData and the
/// Full Disk Access folders). Matching is case-insensitive, as APFS is by default, and sees a
/// path in its firmlinked form (`/System/Volumes/Data/Users/me`) as the plain one.
public struct PrivacyPaths: Sendable {
    /// Directory names that mark a whole library: Photos libraries anywhere on disk.
    public static let librarySuffixes = [".photoslibrary", ".migratedphotolibrary", ".aplibrary", ".musiclibrary"]

    /// Under a home folder. A path equal to one of these, or below one, is protected.
    public static let homeRelative = [
        "Music",
        "Movies/TV",
        "Library/Containers",
        "Library/Group Containers",
        "Library/Daemon Containers",
        "Library/CloudStorage",
        "Library/Photos",
        "Library/Mail",
        "Library/Messages",
        "Library/Safari",
        "Library/Cookies",
        "Library/Calendars",
        "Library/Reminders",
        "Library/Suggestions",
        "Library/HomeKit",
        "Library/IdentityServices",
        "Library/Sharing",
        "Library/Assistant",
        "Library/Biome",
        "Library/DuetExpertCenter",
        "Library/PersonalizationPortrait",
        "Library/StickiesDatabase",
        "Library/Trial",
        "Library/Application Support/AddressBook",
        "Library/Application Support/CallHistoryDB",
        "Library/Application Support/CallHistoryTransactions",
        "Library/Application Support/FaceTime",
        "Library/Application Support/Knowledge",
        "Library/Application Support/com.apple.TCC",
    ]

    /// Outside any home folder.
    public static let absolute = [
        "/Library/Application Support/com.apple.TCC",
    ]

    /// Home folders other than `/Users/<name>`.
    public let homes: [String]

    /// True when a home's Unicode casefold is not ASCII casefold, so the byte compare would
    /// miss it. Those homes use `reference`, which folds with `String.lowercased`.
    private let unicodeHomes: Bool

    public init(homes: [String] = []) {
        self.homes = homes.map { PrivacyPaths.fold($0) }
        homeBytes = self.homes.map { Array(($0 + "/").utf8) }
        unicodeHomes = homes.contains { PrivacyPaths.asciiFold($0) != PrivacyPaths.fold($0) }
    }

    /// True for a protected path, and for anything below one.
    ///
    /// The census asks this of every directory entry (🎯T76: string splitting and substring
    /// searches here were a fifth of the walker's time), so it reads the path's UTF-8 bytes in
    /// place, folding ASCII case as it compares, and allocates nothing. Rules are ASCII;
    /// `reference(_:)` below is the readable form this must agree with, and the tests hold the two together.
    public func isProtected(_ path: String) -> Bool {
        if unicodeHomes { return Self.reference(path, homes: homes) }
        var text = path
        return text.withUTF8 { bytes in
            guard let range = PathBytes.folded(bytes) else { return false }
            let view = PathBytes(bytes: bytes, start: range.lowerBound, end: range.upperBound)
            // The last component names a library bundle.
            let lastSlash = view.lastSlash
            let nameStart = lastSlash.map { $0 + 1 } ?? view.start
            for suffix in Self.suffixBytes where view.hasSuffix(suffix, from: nameStart) { return true }
            // A library bundle higher up protects what is inside it.
            var slash = view.firstSlash
            while let at = slash {
                for suffix in Self.suffixBytes where at - view.start >= suffix.count && view.matches(suffix, at: at - suffix.count) {
                    return true
                }
                slash = view.nextSlash(after: at)
            }
            for rule in Self.absoluteBytes where view.covers(rule, from: view.start) { return true }
            guard let relative = relativeStart(view) else { return false }
            return Self.homeRelativeBytes.contains { view.covers($0, from: relative) }
        }
    }

    /// Where the path below its home folder begins, or nil outside a home folder.
    private func relativeStart(_ view: PathBytes) -> Int? {
        for home in homeBytes where view.hasPrefix(home) && view.end > view.start + home.count {
            return view.start + home.count
        }
        let users = Self.usersBytes
        guard view.hasPrefix(users), let slash = view.indexOfSlash(from: view.start + users.count) else { return nil }
        return slash + 1
    }

    private let homeBytes: [[UInt8]]
    private static let usersBytes = Array("/users/".utf8)
    private static let suffixBytes = librarySuffixes.map { Array($0.utf8) }
    private static let absoluteBytes = absolute.map { Array($0.lowercased().utf8) }
    private static let homeRelativeBytes = homeRelative.map { Array($0.lowercased().utf8) }

    /// The slow, plain form of `isProtected`, kept so a test can hold the fast one to it.
    static func reference(_ path: String, homes: [String]) -> Bool {
        let p = PrivacyPaths.fold(path)
        if let name = p.split(separator: "/", omittingEmptySubsequences: true).last,
           PrivacyPaths.librarySuffixes.contains(where: { name.hasSuffix($0) }) {
            return true
        }
        if PrivacyPaths.librarySuffixes.contains(where: { p.contains($0 + "/") }) { return true }
        for rule in PrivacyPaths.foldedAbsolute where PrivacyPaths.covers(rule, p) { return true }
        var relative: String?
        for home in homes.map({ PrivacyPaths.fold($0) }) where p.hasPrefix(home + "/") {
            relative = String(p.dropFirst(home.count + 1))
            break
        }
        if relative == nil, p.hasPrefix("/users/") {
            let rest = p.dropFirst("/users/".count)
            if let slash = rest.firstIndex(of: "/") { relative = String(rest[rest.index(after: slash)...]) }
        }
        guard let relative else { return false }
        return PrivacyPaths.foldedHomeRelative.contains { PrivacyPaths.covers($0, relative) }
    }

    private static func covers(_ rule: String, _ path: String) -> Bool {
        path == rule || path.hasPrefix(rule + "/")
    }

    private static let foldedAbsolute = absolute.map { $0.lowercased() }
    private static let foldedHomeRelative = homeRelative.map { $0.lowercased() }

    /// `fold`, but only ASCII letters change case. Differs from `fold` when a home contains
    /// a non-ASCII letter whose lowercase is a different byte (É, not é).
    static func asciiFold(_ path: String) -> String {
        var bytes = Array(path.utf8)
        for index in bytes.indices where bytes[index] >= 65 && bytes[index] <= 90 {
            bytes[index] &+= 32
        }
        var p = String(decoding: bytes, as: UTF8.self)
        let data = OccupancyTree.dataVolume.lowercased()
        if p == data { return "/" }
        if p.hasPrefix(data + "/") { p = String(p.dropFirst(data.count)) }
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }

    /// Lower case, with the Data volume's firmlink prefix removed and no trailing slash.
    static func fold(_ path: String) -> String {
        var p = path.lowercased()
        let data = OccupancyTree.dataVolume.lowercased()
        if p == data { return "/" }
        if p.hasPrefix(data + "/") { p = String(p.dropFirst(data.count)) }
        while p.count > 1, p.hasSuffix("/") { p.removeLast() }
        return p
    }
}

/// A path as UTF-8 bytes in place, read case-insensitively (ASCII) between `start` and `end`.
/// `start` is the leading slash after the Data volume's firmlink prefix, if there was one, and
/// `end` leaves out trailing slashes: what `PrivacyPaths.fold` returns, without building it.
struct PathBytes {
    let bytes: UnsafeBufferPointer<UInt8>
    let start: Int
    let end: Int

    private static let slash = UInt8(ascii: "/")
    private static let dataBytes = Array(OccupancyTree.dataVolume.lowercased().utf8)

    @inline(__always) private static func lower(_ c: UInt8) -> UInt8 {
        c >= UInt8(ascii: "A") && c <= UInt8(ascii: "Z") ? c + 32 : c
    }

    /// The folded range of `bytes`, or nil for the Data volume's own root, which is `/`.
    static func folded(_ bytes: UnsafeBufferPointer<UInt8>) -> Range<Int>? {
        var start = 0
        let data = dataBytes
        if bytes.count >= data.count, PathBytes(bytes: bytes, start: 0, end: bytes.count).matches(data, at: 0) {
            if bytes.count == data.count { return nil }
            if bytes[data.count] == slash { start = data.count }
        }
        var end = bytes.count
        while end - start > 1, bytes[end - 1] == slash { end -= 1 }
        return start..<end
    }

    /// `literal` (already lower case) is at `at`, and fits before `end`.
    func matches(_ literal: [UInt8], at: Int) -> Bool {
        guard at >= start, at + literal.count <= end else { return false }
        for index in literal.indices where PathBytes.lower(bytes[at + index]) != literal[index] { return false }
        return true
    }

    func hasPrefix(_ literal: [UInt8]) -> Bool { matches(literal, at: start) }

    func hasSuffix(_ literal: [UInt8], from lowest: Int) -> Bool {
        end - lowest >= literal.count && matches(literal, at: end - literal.count)
    }

    /// The path from `from` on is `rule` or is below it.
    func covers(_ rule: [UInt8], from: Int) -> Bool {
        guard matches(rule, at: from) else { return false }
        let after = from + rule.count
        return after == end || bytes[after] == PathBytes.slash
    }

    var firstSlash: Int? { indexOfSlash(from: start) }
    var lastSlash: Int? {
        var index = end - 1
        while index >= start {
            if bytes[index] == PathBytes.slash { return index }
            index -= 1
        }
        return nil
    }

    func nextSlash(after index: Int) -> Int? { indexOfSlash(from: index + 1) }

    func indexOfSlash(from: Int) -> Int? {
        var index = max(from, start)
        while index < end {
            if bytes[index] == PathBytes.slash { return index }
            index += 1
        }
        return nil
    }
}

/// Whether loadmon may touch a path on a removable or network volume. A first open of such a
/// path makes macOS ask for a grant, and while the question waits every other process that
/// reads the volume stalls behind it (🎯T27: `ls /Volumes/Storage` hung). Loadmon asks nothing:
/// a path under `/Volumes/` is left alone unless Full Disk Access is already granted, which
/// opens it without a question. Not even a `stat` goes to a volume that is not permitted.
public struct VolumeAccess: Sendable {
    private let fullDiskAccess: @Sendable () -> Bool
    /// Folded path prefixes that name a mounted volume's contents. Only a test sets others.
    private let prefixes: [[UInt8]]

    public init(removablePrefixes: [String] = VolumeAccess.volumePrefixes,
                fullDiskAccess: @escaping @Sendable () -> Bool) {
        self.prefixes = removablePrefixes.map { Array((PrivacyPaths.fold($0) + "/").utf8) }
        self.fullDiskAccess = fullDiskAccess
    }

    public static let volumePrefixes = ["/Volumes"]

    /// Every volume answers, as with Full Disk Access.
    public static let granted = VolumeAccess { true }
    /// No volume is touched.
    public static let denied = VolumeAccess { false }
    /// Full Disk Access, checked without a prompt and remembered for a minute.
    public static let system = VolumeAccess { FullDiskAccess.cached() }

    /// A path inside a mounted volume: `/Volumes/<name>/…`, also as the Data volume sees it.
    /// `/Volumes` itself is an ordinary directory.
    public static func isRemovable(_ path: String) -> Bool {
        VolumeAccess.denied.isRemovable(path)
    }

    public func isRemovable(_ path: String) -> Bool {
        var text = path
        return text.withUTF8 { bytes in
            guard let range = PathBytes.folded(bytes) else { return false }
            let view = PathBytes(bytes: bytes, start: range.lowerBound, end: range.upperBound)
            // The folded path plus a slash starts with the prefix and is longer than it: the
            // path is inside the volume, not the folder that holds the volumes.
            return prefixes.contains { view.end - view.start >= $0.count && view.hasPrefix($0) }
        }
    }

    public func permits(_ path: String) -> Bool {
        !isRemovable(path) || fullDiskAccess()
    }
}

/// Full Disk Access, tested by an open that fails quietly. The system privacy database is
/// readable only with the grant, and a refused open of it raises no prompt (the grant is not
/// one a program can ask for).
public enum FullDiskAccess {
    static let probePath = "/Library/Application Support/com.apple.TCC/TCC.db"
    static let ttl: TimeInterval = 60

    public static func probe() -> Bool {
        let fd = open(probePath, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return false }
        close(fd)
        return true
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var remembered: (at: TimeInterval, value: Bool)?

    public static func cached() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = ProcessInfo.processInfo.systemUptime
        if let remembered, now - remembered.at < ttl { return remembered.value }
        let value = probe()
        remembered = (now, value)
        return value
    }
}

/// The one question the census and the lookups ask before they open or stat a path they did
/// not choose: may loadmon touch it without raising a privacy prompt.
public struct PathAccess: Sendable {
    public var volumes: VolumeAccess
    public var privacy: PrivacyPaths

    public init(home: String, volumes: VolumeAccess = .system) {
        self.volumes = volumes
        self.privacy = PrivacyPaths(homes: [home])
    }

    public func permits(_ path: String) -> Bool {
        volumes.permits(path) && !privacy.isProtected(path)
    }
}
