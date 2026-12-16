// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// One record per observed address. Sample numbers, rather than wall time,
/// decide co-presence even when the clock changes or a refresh fails.
struct NetworkHistory: Codable {
    struct Record: Codable {
        var address: NetworkAddress
        var presence: [ClosedRange<Int>] = []
        var models = Set<String>()
        var kinds = Set<String>()
        var names = Set<String>()
    }

    var records = [String: Record]()
    var sample = 0
    var sampled: Double?
    var baseline: Double?

    mutating func observe(_ devices: [Attachment], at now: Double) {
        sample += 1
        if baseline == nil { baseline = now }
        for device in devices {
            var record = records[device.mac] ?? Record(address: NetworkAddress(
                latest: device, first: now, last: now, since: now))
            let previous = record.presence.last
            if let previous, previous.upperBound == sample - 1 {
                record.presence[record.presence.count - 1] = previous.lowerBound...sample
            } else {
                record.presence.append(sample...sample)
                record.address.since = now
            }
            if now - record.address.last > 2 * HomeNetwork.interval || now < record.address.last {
                record.address.since = now
            }
            let last = record.address.latest
            if record.address.since == now || last.unit != device.unit || last.connection != device.connection ||
                last.name != device.name || last.ip != device.ip || last.ssid != device.ssid {
                record.address.visits.append(.init(at: now, attachment: device))
            }
            record.address.latest = device
            record.address.last = now
            if !device.name.isEmpty { record.names.insert(device.name.lowercased()) }
            if !device.model.isEmpty { record.models.insert(device.model.lowercased()) }
            if !device.kind.isEmpty && device.kind != "0" { record.kinds.insert(device.kind) }
            records[device.mac] = record
        }
        for key in records.keys where records[key]?.presence.last?.upperBound != sample {
            records[key]?.address.since = nil
        }
        sampled = now
    }

    /// Generic model names, anonymous labels and address-like names aren't personal identifiers.
    private func distinctive(_ name: String, models: Set<String>) -> Bool {
        let compact = name.filter(\.isLetter)
        let generic = ["android", "phone", "iphone", "ipad", "galaxy", "samsung", "pixel", "macbook",
                       "tablet", "laptop", "desktop", "watch", "unknown", "device", "default", "localhost"]
        guard !compact.isEmpty, !generic.contains(where: { compact.hasPrefix($0) }),
              RouterResponse.address(name) == nil else { return false }
        return !models.contains { $0.filter(\.isLetter) == compact }
    }

    private func canJoin(_ rows: [Record], name: String) -> Bool {
        let models = Set(rows.flatMap(\.models))
        guard models.count <= 1, Set(rows.flatMap(\.kinds)).count <= 1,
              distinctive(name, models: models),
              rows.allSatisfy({ $0.address.latest.isPrivate && $0.names.count == 1 }) else { return false }
        let intervals = rows.flatMap(\.presence).sorted { $0.lowerBound < $1.lowerBound }
        return !zip(intervals, intervals.dropFirst()).contains { $0.overlaps($1) }
    }

    func view(choices: NetworkChoices, now: Double, problem: String? = nil) -> HomeNetwork {
        let day: Double = 24 * 60 * 60
        let byName = Dictionary(grouping: records.values) { $0.address.latest.name.lowercased() }
        var groups = [[Record]]()
        let explicit = records.values.filter { choices.groups[$0.address.id] != nil }
        var manualGroups = Dictionary(grouping: explicit) { choices.groups[$0.address.id] }
        for (name, candidates) in byName {
            let free = candidates.filter { choices.groups[$0.address.id] == nil }
            guard !free.isEmpty else { continue }
            let fixed = Set(candidates.compactMap { choices.groups[$0.address.id] })
            let labels = Set(candidates.compactMap { choices.labels[$0.address.id] })
            if candidates.count > 1 && labels.count <= 1 && fixed.count <= 1 && canJoin(candidates, name: name) {
                if let id = fixed.first, manualGroups[id]?.count == candidates.count - free.count {
                    manualGroups[id]?.append(contentsOf: free)
                } else if fixed.isEmpty {
                    groups.append(free)
                } else {
                    groups.append(contentsOf: free.map { [$0] })
                }
            } else {
                groups.append(contentsOf: free.map { [$0] })
            }
        }
        groups.append(contentsOf: manualGroups.values)

        var devices = [HomeDevice]()
        for group in groups {
            let addresses = group.map(\.address).sorted {
                if ($0.since == nil) != ($1.since == nil) { return $0.since != nil }
                if $0.last != $1.last { return $0.last > $1.last }
                return $0.id < $1.id
            }
            guard let current = addresses.first, let first = addresses.map(\.first).min() else { continue }
            let label = addresses.compactMap { choices.labels[$0.id] }.first
            let latest = current.latest
            let name = label ?? (latest.name.isEmpty ? "Unnamed device" : latest.name)
            let manual = addresses.contains { choices.groups[$0.id] != nil }
            let evidence = manual ? "Grouped by you" : addresses.count == 1 ? "Same address" :
                "Matching name, compatible details and no simultaneous sightings"
            let members = Set(addresses.map(\.id))
            let possible = byName[latest.name.lowercased(), default: []].compactMap { candidate -> String? in
                let other = candidate.address
                guard !latest.name.isEmpty, !members.contains(other.id),
                      !(manual && choices.groups[other.id] != nil),
                      latest.isPrivate || other.latest.isPrivate else { return nil }
                // Shared defaults are weak evidence. Contradictory evidence is stronger.
                for member in group {
                    if member.models.union(candidate.models).count > 1 ||
                        member.kinds.union(candidate.kinds).count > 1 { return nil }
                    if member.presence.contains(where: { interval in
                        candidate.presence.contains { $0.overlaps(interval) }
                    }) { return nil }
                }
                return other.id
            }.sorted()
            devices.append(HomeDevice(name: name, addresses: addresses, evidence: evidence, possible: possible,
                                      isNew: first != baseline && now - first < day))
        }
        devices.sort {
            if $0.online != $1.online { return $0.online }
            if !$0.online && $0.addresses[0].last != $1.addresses[0].last {
                return $0.addresses[0].last > $1.addresses[0].last
            }
            if $0.name != $1.name { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return $0.id < $1.id
        }
        let stale = sampled.map { now - $0 > 2 * HomeNetwork.interval || now < $0 } ?? false
        var result = HomeNetwork(sampled: sampled, problem: problem ?? (stale ? "Router data is stale" : nil), devices: devices)
        result.units = choices.units
        let units = Set(records.values.map { $0.address.latest.unit })
        for device in devices {
            for address in device.addresses where units.contains(address.id) && result.units[address.id] == nil && device.name != "Unnamed device" {
                result.units[address.id] = device.name
            }
        }
        return result
    }
}
