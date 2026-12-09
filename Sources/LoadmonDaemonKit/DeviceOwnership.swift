// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// How a leased device's owner was found (🎯T64).
enum DeviceOwnerSource: String, Sendable {
    /// The lease's requester named a T3 thread.
    case thread = "lease_thread"
    /// The lease's requester named a live process, and the ledger placed it in a workload.
    case pid = "lease_pid"
}

struct DeviceOwner: Equatable, Sendable {
    var workload: String
    var source: DeviceOwnerSource
}

/// Credits a simulator or emulator to the workload that asked spyder for it, as `DockerCPUHistory`
/// does for containers (🎯T46, 🎯T64). Only `/v1/culprits` reads the result.
enum DeviceOwnership {
    /// The owner of each device workload in `devices` that has one. A lease names a device by its
    /// workload key, or by the pid of its emulator, which `resolve` places in a workload. With no
    /// lease, no requester, or a requester that cannot be placed, the device has no owner: nothing is guessed.
    static func owners(devices: [String], leases: [String: LocationMonitor.SimulatorLease],
                       resolve: (Int32) -> String?) -> [String: DeviceOwner] {
        guard !devices.isEmpty, !leases.isEmpty else { return [:] }
        var byPid: [Int32: String?] = [:]
        func placed(_ pid: Int32) -> String? {
            if let known = byPid[pid] { return known }
            let key = resolve(pid)
            byPid[pid] = key
            return key
        }
        var out: [String: DeviceOwner] = [:]
        for device in devices where DeviceWorkload.isDevice(device) {
            let lease = leases[device] ?? leases.values.first { lease in
                lease.pid.flatMap { placed($0) } == device
            }
            guard let requester = lease?.requester else { continue }
            if let thread = Attributor.validStamp(StampKeys.t3Thread, requester.threadID) {
                out[device] = DeviceOwner(workload: "t3:" + thread, source: .thread)
            } else if let pid = requester.pid, let key = placed(pid), key != device,
                      !DeviceWorkload.isDevice(key), Attributor.isValidKey(key) {
                out[device] = DeviceOwner(workload: key, source: .pid)
            }
        }
        return out
    }

    /// Moves each owned device's load from its own row to its owner's row, which lists the device in
    /// `devices`. The row gives up everything it holds, so it is dropped; a device that held nothing
    /// in the window stays as it was. An owner with no row yet gets one.
    static func apply(_ loads: [WorkloadLoad], owners: [String: DeviceOwner]) -> [WorkloadLoad] {
        guard !owners.isEmpty else { return loads }
        var result = loads
        var folded = Set<String>()
        var shares: [String: [DeviceShare]] = [:]
        for load in loads.sorted(by: { $0.key < $1.key }) {
            guard let owner = owners[load.key], owner.workload != load.key, !DeviceWorkload.isDevice(owner.workload),
                  load.cores > 0 || load.memBytes > 0 else { continue }
            folded.insert(load.key)
            shares[owner.workload, default: []].append(DeviceShare(
                key: load.key, name: load.name, cores: load.cores, memBytes: load.memBytes, source: owner.source.rawValue))
        }
        for (key, list) in shares.sorted(by: { $0.key < $1.key }) {
            let at = result.firstIndex { $0.key == key } ?? {
                let kind = key.split(separator: ":", maxSplits: 1).first.map(String.init) ?? ""
                result.append(WorkloadLoad(key: key, kind: kind, title: String(key.dropFirst(kind.count + 1))))
                return result.count - 1
            }()
            for share in list {
                guard let device = loads.first(where: { $0.key == share.key }) else { continue }
                result[at].cores += device.cores
                result[at].memBytes += device.memBytes
                result[at].writtenBytes += device.writtenBytes
                result[at].readBytes += device.readBytes
            }
            result[at].devices = ((result[at].devices ?? []) + list).sorted { ($0.cores, $1.key) > ($1.cores, $0.key) }
        }
        return result.filter { !folded.contains($0.key) }
    }
}
