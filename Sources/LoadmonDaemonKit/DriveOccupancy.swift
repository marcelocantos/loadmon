// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import IOKit

struct DriveOccupancy: Sendable {
    var internalPercent: Double?
    var externalPercent: Double?
    /// The fullest external volume someone can fill up. `externalPercent` blends every volume on
    /// the drive, Time Machine included, so it can read well short of full while one is out of space.
    var externalVolume: Volume?

    struct Volume: Equatable, Sendable {
        var name: String
        var percent: Double
    }

    /// APFS volumes share their container's capacity. Read it once per container.
    struct APFS: Decodable {
        struct Device: Decodable {
            let DeviceIdentifier: String
            let CapacityReserve: UInt64?
            var Roles: [String]? = nil
        }

        struct Container: Decodable {
            let CapacityCeiling: UInt64
            let CapacityFree: UInt64
            let PhysicalStores: [Device]
            let Volumes: [Device]
        }

        let Containers: [Container]
    }

    struct Mount {
        let device: String
        let isAPFS: Bool
        let totalBytes: UInt64
        let freeBytes: UInt64
        let availableBytes: UInt64
        var path = ""
        /// Writable and shown in Finder. Installer images and system volumes are neither.
        var userVisible = true
    }

    static func measure(home: String) -> DriveOccupancy {
        let result = CommandRunner.run(["/usr/sbin/diskutil", "apfs", "list", "-plist"], stdin: nil,
                                       timeout: 5, home: home, stdoutLimit: 4 * 1024 * 1024)
        guard result.status == 0, !result.timedOut,
              let apfs = try? PropertyListDecoder().decode(APFS.self, from: Data(result.stdout.utf8))
        else { return DriveOccupancy() }

        var table: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&table, MNT_NOWAIT)
        guard let table, count > 0 else { return DriveOccupancy() }
        defer { free(table) }
        let mounts = UnsafeBufferPointer(start: table, count: Int(count)).compactMap { mount -> Mount? in
            guard mount.f_flags & UInt32(MNT_LOCAL) != 0 else { return nil }
            let source = withUnsafeBytes(of: mount.f_mntfromname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            guard source.hasPrefix("/dev/disk") else { return nil }
            let fileSystem = withUnsafeBytes(of: mount.f_fstypename) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let path = withUnsafeBytes(of: mount.f_mntonname) {
                String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self)
            }
            let block = UInt64(mount.f_bsize)
            return Mount(device: String(source.dropFirst("/dev/".count)), isAPFS: fileSystem == "apfs",
                         totalBytes: mount.f_blocks * block, freeBytes: mount.f_bfree * block,
                         availableBytes: mount.f_bavail * block, path: path,
                         userVisible: mount.f_flags & UInt32(MNT_RDONLY | MNT_DONTBROWSE) == 0)
        }
        return summarize(apfs: apfs, mounts: mounts) { device in
            guard let match = IOBSDNameMatching(kIOMainPortDefault, 0, device) else { return nil }
            let media = IOServiceGetMatchingService(kIOMainPortDefault, match)
            guard media != 0 else { return nil }
            defer { IOObjectRelease(media) }
            return SystemProbe.storageLocation(media)
        }
    }

    static func summarize(apfs: APFS, mounts: [Mount], location: (String) -> String?) -> DriveOccupancy {
        var totals: [String: (used: Double, capacity: Double)] = [:]
        func add(_ kind: String?, total: UInt64, free: UInt64) {
            guard let kind, total > 0, free <= total else { return }
            let previous = totals[kind] ?? (0, 0)
            totals[kind] = (previous.used + Double(total - free), previous.capacity + Double(total))
        }

        let mounted = Dictionary(mounts.map { ($0.device, $0) }, uniquingKeysWith: { first, _ in first })
        for container in apfs.Containers where container.Volumes.contains(where: { mounted[$0.DeviceIdentifier] != nil }) {
            let locations = container.PhysicalStores.map { location($0.DeviceIdentifier) }
            // Mixed-location or unknown stores share one capacity figure that cannot be split.
            guard let first = locations.first, let kind = first, locations.allSatisfy({ $0 == kind }) else { continue }
            let shared = container.CapacityFree
            guard shared <= container.CapacityCeiling else { continue }
            var free = shared
            for volume in container.Volumes {
                guard let reserved = volume.CapacityReserve, reserved > 0,
                      let mount = mounted[volume.DeviceIdentifier], mount.availableBytes > shared else { continue }
                // Avail includes the common pool. Only the additional headroom,
                // bounded by this volume's reservation, belongs to this volume.
                free += min(reserved, mount.availableBytes - shared, container.CapacityCeiling - free)
            }
            add(kind, total: container.CapacityCeiling, free: free)
        }
        for mount in mounted.values where !mount.isAPFS {
            add(location(mount.device), total: mount.totalBytes, free: mount.freeBytes)
        }
        // A Time Machine volume fills itself and prunes, so its fullness warns of nothing.
        let backups = Set(apfs.Containers.flatMap(\.Volumes).filter { $0.Roles?.contains("Backup") == true }
            .map(\.DeviceIdentifier))
        var external = Set<String>()
        for container in apfs.Containers
        where container.PhysicalStores.allSatisfy({ location($0.DeviceIdentifier) == "External" }) {
            external.formUnion(container.Volumes.map(\.DeviceIdentifier))
        }
        let fullest = mounted.values
            .filter { $0.userVisible && $0.totalBytes > 0 && $0.availableBytes <= $0.totalBytes
                && !backups.contains($0.device)
                && ($0.isAPFS ? external.contains($0.device) : location($0.device) == "External") }
            .map { Volume(name: URL(fileURLWithPath: $0.path).lastPathComponent,
                          percent: 100 * Double($0.totalBytes - $0.availableBytes) / Double($0.totalBytes)) }
            .max { ($0.percent, $1.name) < ($1.percent, $0.name) }
        return DriveOccupancy(internalPercent: totals["Internal"].map { 100 * $0.used / $0.capacity },
                              externalPercent: totals["External"].map { 100 * $0.used / $0.capacity },
                              externalVolume: fullest)
    }
}
