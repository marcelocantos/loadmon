// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import Testing

private let privacy = PrivacyPaths(homes: ["/Users/me"])

@Test func photosAndMediaLibrariesAreSkipped() {
    #expect(privacy.isProtected("/Users/me/Pictures/Photos Library.photoslibrary"))
    #expect(privacy.isProtected("/Users/me/Pictures/Photos Library.photoslibrary/originals/0/ABC.heic"))
    // Another Photos library, anywhere on disk and under any home.
    #expect(privacy.isProtected("/Users/me/Archive/2019.photoslibrary"))
    #expect(privacy.isProtected("/Users/other/Pictures/Trip.photoslibrary/database"))
    #expect(privacy.isProtected("/Users/me/Music"))
    #expect(privacy.isProtected("/Users/me/Music/Music/Media.localized/song.m4a"))
    #expect(privacy.isProtected("/Users/me/Movies/TV/Media.localized"))
}

@Test func otherAppsContainersAndSystemDataFoldersAreSkipped() {
    #expect(privacy.isProtected("/Users/me/Library/Containers"))
    #expect(privacy.isProtected("/Users/me/Library/Containers/com.example.app/Data"))
    #expect(privacy.isProtected("/Users/me/Library/Group Containers/group.com.example"))
    #expect(privacy.isProtected("/Users/me/Library/Mail/V10"))
    #expect(privacy.isProtected("/Users/me/Library/Messages/chat.db"))
    #expect(privacy.isProtected("/Users/me/Library/Safari"))
    #expect(privacy.isProtected("/Users/me/Library/Application Support/AddressBook"))
    #expect(privacy.isProtected("/Library/Application Support/com.apple.TCC"))
}

@Test func theSkipListMatchesAsApfsDoesAndSeesThroughTheDataVolumeFirmlink() {
    #expect(privacy.isProtected("/users/ME/pictures/photos library.PHOTOSLIBRARY"))
    #expect(privacy.isProtected("/System/Volumes/Data/Users/me/Pictures/Photos Library.photoslibrary"))
    #expect(privacy.isProtected("/System/Volumes/Data/Users/me/Library/Containers/x"))
    #expect(privacy.isProtected("/Users/me/Music/"))
    // A home folder outside /Users is a home all the same.
    let odd = PrivacyPaths(homes: ["/home/me"])
    #expect(odd.isProtected("/home/me/Library/Mail"))
}

@Test func ordinaryFoldersAreNotSkipped() {
    for path in [
        "/Users/me", "/Users/me/Desktop", "/Users/me/Documents/Music", "/Users/me/Pictures",
        "/Users/me/Pictures/holiday", "/Users/me/Library", "/Users/me/Library/Caches",
        "/Users/me/Library/Application Support/Code", "/Users/me/Library/Mobile Documents",
        "/Users/me/MusicBackup", "/Users/me/Library/Mailbox", "/Users/me/work/Music",
        "/Users/me/photoslibrary", "/System/Volumes/Data", "/System/Volumes/Data/Users/me/work",
        "/Library/Caches", "/opt/homebrew", "/", "/Volumes",
    ] {
        #expect(!privacy.isProtected(path), "\(path)")
    }
}

@Test func theSkipListIsDerivedFromTheDocumentedRules() {
    // Every rule skips itself and what is under it, and nothing beside it.
    for rule in PrivacyPaths.homeRelative {
        #expect(privacy.isProtected("/Users/me/" + rule))
        #expect(privacy.isProtected("/Users/me/" + rule + "/x/y"))
        #expect(!privacy.isProtected("/Users/me/" + rule + "x"))
    }
    for rule in PrivacyPaths.absolute {
        #expect(privacy.isProtected(rule))
        #expect(privacy.isProtected(rule + "/TCC.db"))
    }
}

@Test func aVolumeIsOffLimitsUntilFullDiskAccessIsGranted() {
    #expect(VolumeAccess.isRemovable("/Volumes/Storage"))
    #expect(VolumeAccess.isRemovable("/Volumes/Storage/worktrees/x"))
    #expect(VolumeAccess.isRemovable("/System/Volumes/Data/Volumes/Storage/x"))
    #expect(!VolumeAccess.isRemovable("/Volumes"))
    #expect(!VolumeAccess.isRemovable("/System/Volumes/Data/Users/me"))
    #expect(!VolumeAccess.isRemovable("/Users/me/Volumes/x"))
    #expect(!VolumeAccess.denied.permits("/Volumes/Storage/worktrees"))
    #expect(VolumeAccess.denied.permits("/Users/me/work"))
    #expect(VolumeAccess.granted.permits("/Volumes/Storage/worktrees"))
}

private final class Touched: ProjectFS, @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [String] = []
    var touched: [String] { lock.lock(); defer { lock.unlock() }; return paths }
    func gitEntry(_ directory: String) -> GitEntry? {
        lock.lock(); paths.append(directory); lock.unlock()
        return directory == "/Volumes/Storage/worktrees/racing" ? .directory : nil
    }
    func worktrees(_ project: String) -> [String] {
        lock.lock(); paths.append(project); lock.unlock()
        return ["/Volumes/Storage/worktrees/racing", "/Users/me/other"]
    }
}

@Test func theResolverNeverOpensAVolumeThatIsNotGranted() {
    let fs = Touched()
    let resolver = ProjectResolver(fs: fs, home: "/Users/me", volumes: .denied)
    #expect(resolver.project("/Volumes/Storage/worktrees/racing/src") == nil)
    #expect(resolver.project("/Volumes/Storage/worktrees/racing", within: 0.5) == nil)
    #expect(resolver.project("/System/Volumes/Data/Volumes/Storage/x") == nil)
    // A project's worktree on the volume stays out of its size, and is not listed.
    #expect(resolver.roots("/Users/me/repo") == ["/Users/me/repo", "/Users/me/other"])
    #expect(resolver.roots("/Volumes/Storage/worktrees/racing") == ["/Volumes/Storage/worktrees/racing"])
    #expect(!fs.touched.contains { $0.hasPrefix("/Volumes/") || $0.hasPrefix("/System/Volumes/Data/Volumes/") })
    // The same lookups reach the volume once access is granted.
    let granted = Touched()
    let open = ProjectResolver(fs: granted, home: "/Users/me", volumes: .granted)
    #expect(open.project("/Volumes/Storage/worktrees/racing/src") == "/Volumes/Storage/worktrees/racing")
}

@Test func theResolverSkipsProtectedFolders() {
    let fs = Touched()
    let resolver = ProjectResolver(fs: fs, home: "/Users/me", volumes: .granted)
    #expect(resolver.project("/Users/me/Music/Music") == nil)
    #expect(resolver.project("/Users/me/Library/Containers/com.x/Data") == nil)
    #expect(resolver.project("/Users/me/Pictures/Photos Library.photoslibrary/resources") == nil)
    #expect(fs.touched.isEmpty)
}

@Test func theRealProjectFileSystemTouchesNothingItMayNotOpen() {
    let access = PathAccess(home: "/Users/me", volumes: .denied)
    let fs = OSProjectFS(access: access)
    // The path does not exist, and the answer must not depend on a stat finding that out.
    #expect(fs.gitEntry("/Volumes/loadmon-test-absent/x") == nil)
    #expect(fs.worktrees("/Volumes/loadmon-test-absent/x").isEmpty)
    #expect(fs.gitEntry("/Users/me/Library/Containers/x") == nil)
}

/// A scratch tree stands in for a mounted volume: `mnt` under it is declared removable. The
/// directory is readable, so a `nil` from the census's file system can only come from the guard.
private func scratchHome() throws -> (home: String, volumes: VolumeAccess, cleanup: () -> Void) {
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("loadmon-privacy-\(UUID())")
    for dir in ["home/Pictures/Photos Library.photoslibrary/originals", "home/Pictures/holiday", "home/Music/Music",
                "home/Library/Containers/com.x", "home/Library/Caches", "home/work", "home/mnt/Storage/worktrees"] {
        try fm.createDirectory(at: root.appendingPathComponent(dir), withIntermediateDirectories: true)
    }
    try Data(count: 10).write(to: root.appendingPathComponent("home/notes.txt"))
    try Data(count: 10).write(to: root.appendingPathComponent("home/mnt/Storage/inside.txt"))
    let home = root.resolvingSymlinksInPath().path + "/home"
    return (home, VolumeAccess(removablePrefixes: [home + "/mnt"], fullDiskAccess: { false }), { try? fm.removeItem(at: root) })
}

@Test func theCensusListingOmitsProtectedDirectoriesAndLeavesTheRestAlone() throws {
    let (home, volumes, cleanup) = try scratchHome()
    defer { cleanup() }
    let volume = OSVolumeFS(access: PathAccess(home: home, volumes: volumes))
    func names(_ path: String) -> [String] { (volume.readDir(path) ?? []).map(\.name).sorted() }
    #expect(names(home) == ["Library", "Pictures", "mnt", "notes.txt", "work"])
    #expect(names(home + "/Pictures") == ["holiday"])
    #expect(names(home + "/Library") == ["Caches"])
    // A listing of a skipped directory is refused outright, and it is not reported missing.
    #expect(volume.readDir(home + "/Music") == nil)
    #expect(volume.exists(home + "/Music"))
    // Walking the home folder never reaches a skipped directory, and none is reported blocked.
    let census = VolumeWalk.list(root: home, volumeID: VolumeID(a: 1, b: 1), fs: SameVolume(volume))
    #expect(census.blockedCount == 0)
    #expect(census.files == 1)
    #expect(census.directories == 7)
}

@Test func theCensusNeverOpensAVolumeThatIsNotGranted() throws {
    let (home, volumes, cleanup) = try scratchHome()
    defer { cleanup() }
    let denied = OSVolumeFS(access: PathAccess(home: home, volumes: volumes))
    // The volume is mounted, readable and not granted: it is not listed, and a walk that
    // starts on it lists nothing and counts nothing.
    #expect(denied.readDir(home + "/mnt/Storage") == nil)
    #expect(denied.readDir(home + "/mnt/Storage/worktrees") == nil)
    #expect(denied.exists(home + "/mnt/Storage/worktrees"))
    let census = VolumeWalk.list(root: home + "/mnt/Storage", volumeID: VolumeID(a: 1, b: 1), fs: SameVolume(denied))
    #expect(census.directories == 0)
    #expect(census.files == 0)
    // With Full Disk Access it is read like any other directory.
    let granted = OSVolumeFS(access: PathAccess(home: home, volumes: VolumeAccess(removablePrefixes: [home + "/mnt"], fullDiskAccess: { true })))
    #expect(granted.readDir(home + "/mnt/Storage")?.map(\.name).sorted() == ["inside.txt", "worktrees"])
}

/// `statfs` of a scratch tree names one volume; the walk is told every path is on it.
private struct SameVolume: VolumeFS {
    let inner: OSVolumeFS
    init(_ inner: OSVolumeFS) { self.inner = inner }
    func volumeID(_ path: String) -> VolumeID? { VolumeID(a: 1, b: 1) }
    func readDir(_ path: String) -> [VolumeEntry]? { inner.readDir(path) }
}

// 🎯T76: the census asks `isProtected` of every entry, so it reads bytes in place. It must still
// give the answer the plain string form gives, for every shape of path the walker can produce.
@Test func theByteReaderAgreesWithThePlainForm() {
    let data = "/System/Volumes/Data"
    let parts = [
        "", data, "/Users/me", "/users/ME", "/Users/other", "/home/me", "/Library", "/Volumes/Storage",
        "/Library/Application Support/com.apple.TCC", "/Library/Application Support/com.apple.tcc/TCC.db",
    ]
    let tails = [
        "", "/Music", "/music/Music", "/MusicBackup", "/Movies/TV", "/Movies/TV/x", "/Movies/TVx", "/Movies",
        "/Library", "/Library/Containers", "/library/containers/com.x/Data", "/Library/Containers2",
        "/Library/Application Support/AddressBook/db", "/Library/Application Support/Code",
        "/Pictures/Photos Library.photoslibrary", "/Pictures/Photos Library.PHOTOSLIBRARY/resources/x",
        "/Archive/2019.aplibrary/x", "/a.musiclibrary", "/a.musiclibrary/", "/photoslibrary", "/x.photoslibraryy",
        "/work/Music", "/Desktop", "/Documents/x/y", "/Library/Mail/V10", "/Library/Mailbox", "/é/ü/Music",
        "/Library/CloudStorage/Dropbox", "/Library/Safari", "/Library/Safari/",
    ]
    var checked = 0
    for first in parts {
        for tail in tails {
            for path in [first + tail, (first + tail) + "/"] {
                for homes in [["/Users/me"], ["/home/me"], []] {
                    let fast = PrivacyPaths(homes: homes).isProtected(path)
                    #expect(fast == PrivacyPaths.reference(path, homes: homes), "\(path) with \(homes)")
                    checked += 1
                }
            }
        }
    }
    #expect(checked > 1500)
    for path in ["", "/", "//", data, data + "/", "/system/volumes/data/users/me/music", "relative/Music"] {
        #expect(PrivacyPaths(homes: ["/Users/me"]).isProtected(path) == PrivacyPaths.reference(path, homes: ["/Users/me"]), "\(path)")
    }
}

/// A home already stored in lowercase (`josé`) still has a non-ASCII byte. Mixed and
/// uppercase queries have to take the Unicode path; the ASCII fold never sees `É`.
@Test func aLowercaseNonAsciiHomeMatchesMixedAndUppercaseForms() {
    let jose = "/users/josé"
    let mail = "/Library/Mail"
    for path in [jose + mail, "/users/José" + mail, "/users/JOSÉ" + mail, "/Users/José" + mail] {
        let fast = PrivacyPaths(homes: [jose])
        #expect(fast.isProtected(path), "\(path)")
        #expect(fast.isProtected(path) == PrivacyPaths.reference(path, homes: [jose]), "\(path)")
    }
    let work = jose + "/work/code"
    #expect(!PrivacyPaths(homes: [jose]).isProtected(work))
    #expect(PrivacyPaths(homes: [jose]).isProtected(work) == PrivacyPaths.reference(work, homes: [jose]))

    let izmir = "/home/" + "İzmir".lowercased()
    for query in ["İzmir", "İzmir".uppercased(), "İzmir".lowercased()] {
        let path = "/home/" + query + mail
        let fast = PrivacyPaths(homes: [izmir])
        #expect(fast.isProtected(path) == PrivacyPaths.reference(path, homes: [izmir]), "\(path)")
        #expect(fast.isProtected(path), "\(path)")
    }

    let ascii = "/Users/me"
    for path in ["/Users/me/Library/Mail", "/users/ME/Library/Mail", "/users/me/work"] {
        #expect(PrivacyPaths(homes: [ascii]).isProtected(path)
            == PrivacyPaths.reference(path, homes: [ascii]), "\(path)")
    }
}

@Test func aNonAsciiCustomHomeMatchesThePlainForm() {
    let homes = ["/Users/Éric", "/Users/José", "/home/İzmir", "/Volumes/Home/Σοφία"]
    let tails = ["/Library/Mail", "/Library/Mail/V10", "/Desktop", "/Music", "/work/Music", ""]
    for home in homes {
        for tail in tails {
            for path in [home + tail, home.lowercased() + tail, PrivacyPaths.fold(home) + tail] {
                let fast = PrivacyPaths(homes: [home]).isProtected(path)
                #expect(fast == PrivacyPaths.reference(path, homes: [home]), "\(path) with \(home)")
            }
        }
        #expect(PrivacyPaths(homes: [home]).isProtected(home + "/Library/Mail"))
    }
}

@Test func theByteReaderAgreesOnWhatIsAVolume() {
    for path in ["/Volumes", "/Volumes/", "/Volumes/x", "/VOLUMES/Storage/a", "/System/Volumes/Data/Volumes/S/x",
                 "/System/Volumes/Data/Volumes", "/System/Volumes/Data", "/Users/me/Volumes/x", "/Volumesx/y", ""] {
        let p = PrivacyPaths.fold(path) + "/"
        let plain = ["/volumes/"].contains { p.hasPrefix($0) && p.count > $0.count }
        #expect(VolumeAccess.isRemovable(path) == plain, "\(path)")
    }
}
