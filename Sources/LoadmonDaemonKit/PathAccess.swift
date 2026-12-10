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

    public init(homes: [String] = []) {
        self.homes = homes.map { PrivacyPaths.fold($0) }
    }

    /// True for a protected path, and for anything below one.
    public func isProtected(_ path: String) -> Bool {
        let p = PrivacyPaths.fold(path)
        if let name = p.split(separator: "/", omittingEmptySubsequences: true).last,
           PrivacyPaths.librarySuffixes.contains(where: { name.hasSuffix($0) }) {
            return true
        }
        // A library bundle higher up protects what is inside it.
        if PrivacyPaths.librarySuffixes.contains(where: { p.contains($0 + "/") }) { return true }
        for rule in PrivacyPaths.foldedAbsolute where PrivacyPaths.covers(rule, p) { return true }
        guard let relative = relativeToHome(p) else { return false }
        guard let first = relative.split(separator: "/", maxSplits: 1).first,
              PrivacyPaths.interestingFirst.contains(String(first)) else { return false }
        return PrivacyPaths.foldedHomeRelative.contains { PrivacyPaths.covers($0, relative) }
    }

    private func relativeToHome(_ p: String) -> String? {
        for home in homes where p.hasPrefix(home + "/") {
            return String(p.dropFirst(home.count + 1))
        }
        guard p.hasPrefix("/users/") else { return nil }
        let rest = p.dropFirst("/users/".count)
        guard let slash = rest.firstIndex(of: "/") else { return nil }
        return String(rest[rest.index(after: slash)...])
    }

    private static func covers(_ rule: String, _ path: String) -> Bool {
        path == rule || path.hasPrefix(rule + "/")
    }

    private static let foldedAbsolute = absolute.map { $0.lowercased() }
    private static let foldedHomeRelative = homeRelative.map { $0.lowercased() }
    private static let interestingFirst = Set(foldedHomeRelative.compactMap { $0.split(separator: "/").first.map(String.init) })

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

/// Whether loadmon may touch a path on a removable or network volume. A first open of such a
/// path makes macOS ask for a grant, and while the question waits every other process that
/// reads the volume stalls behind it (🎯T27: `ls /Volumes/Storage` hung). Loadmon asks nothing:
/// a path under `/Volumes/` is left alone unless Full Disk Access is already granted, which
/// opens it without a question. Not even a `stat` goes to a volume that is not permitted.
public struct VolumeAccess: Sendable {
    private let fullDiskAccess: @Sendable () -> Bool
    /// Folded path prefixes that name a mounted volume's contents. Only a test sets others.
    private let prefixes: [String]

    public init(removablePrefixes: [String] = VolumeAccess.volumePrefixes,
                fullDiskAccess: @escaping @Sendable () -> Bool) {
        self.prefixes = removablePrefixes.map { PrivacyPaths.fold($0) + "/" }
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
        let p = PrivacyPaths.fold(path) + "/"
        return prefixes.contains { p.hasPrefix($0) && p.count > $0.count }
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
