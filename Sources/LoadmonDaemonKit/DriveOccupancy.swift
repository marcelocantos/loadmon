// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import IOKit

struct DriveOccupancy: Sendable {
    var internalPercent: Double?
    var externalPercent: Double?

    /// APFS volumes share their container's capacity. Read it once per container,
    /// including allocations reserved for volumes, regardless of per-volume quotas.
    struct APFS: Decodable {
        struct Device: Decodable {
            let DeviceIdentifier: String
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
            let block = UInt64(mount.f_bsize)
            return Mount(device: String(source.dropFirst("/dev/".count)), isAPFS: fileSystem == "apfs",
                         totalBytes: mount.f_blocks * block, freeBytes: mount.f_bfree * block)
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

        let mounted = Set(mounts.map(\.device))
        for container in apfs.Containers where container.Volumes.contains(where: { mounted.contains($0.DeviceIdentifier) }) {
            let locations = container.PhysicalStores.map { location($0.DeviceIdentifier) }
            // Mixed-location or unknown stores share one capacity figure that cannot be split.
            guard let first = locations.first, let kind = first, locations.allSatisfy({ $0 == kind }) else { continue }
            add(kind, total: container.CapacityCeiling, free: container.CapacityFree)
        }
        var seen: Set<String> = []
        for mount in mounts where !mount.isAPFS && seen.insert(mount.device).inserted {
            add(location(mount.device), total: mount.totalBytes, free: mount.freeBytes)
        }
        return DriveOccupancy(internalPercent: totals["Internal"].map { 100 * $0.used / $0.capacity },
                              externalPercent: totals["External"].map { 100 * $0.used / $0.capacity })
    }
}
