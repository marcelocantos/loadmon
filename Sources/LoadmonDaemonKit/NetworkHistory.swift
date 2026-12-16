// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// The last 64 distinct attachment sets fit in one word. Keep evidence of a
/// concurrent same-name pair after it leaves the window so it cannot auto-join.
struct NetworkHistory: Codable {
    static let day: Double = 86400
    static let retention = 30 * day
    static let capacity = 2048
    static let visitLimit = 4

    struct Record: Codable {
        var address: NetworkAddress
        var presence: UInt64 = 0
        var simultaneous = false
        var namedAt: Double?
        var model = ""
        var kind = ""
        var conflicting = false
    }

    var records = [String: Record]()
    var sampled: Double?
    var baseline: Double?
    var mesh: MeshDirectory?
    private var latest: [Attachment]?
    private var expiry = Double.infinity
    private enum CodingKeys: CodingKey { case records, sampled, baseline, mesh }

    func applying(_ devices: [Attachment], at now: Double, choices: NetworkChoices,
                  directory: MeshDirectory? = nil, persist: (Data) throws -> Void) throws -> Self {
        var next = self
        if var directory {
            // Keep labels for a recently visited node even if it is now off.
            let recent = records.values.flatMap {
                [$0.address.latest.unit] + $0.address.visits.map(\.attachment.unit)
            }
            for id in Set(recent).sorted() where directory.names[id] == nil &&
                directory.names.count < MeshDirectory.capacity {
                directory.names[id] = mesh?.names[id]
            }
            if directory.base == nil { directory.base = mesh?.base }
            next.mesh = directory
        }
        if next.observe(devices, at: now, choices: choices) || next.mesh != mesh {
            guard next.records.count <= Self.capacity else { throw RouterProblem.storage }
            try persist(JSONEncoder().encode(next))
        }
        return next
    }

    /// Advance the in-memory observation time on every reading. Only attachment
    /// changes, absences and expiry change the durable inventory. A fresh process
    /// has no latest batch, so its first sample always reconciles the disk image.
    @discardableResult
    mutating func observe(_ devices: [Attachment], at now: Double, choices: NetworkChoices = NetworkChoices()) -> Bool {
        let previous = sampled
        let continuous = previous.map { now >= $0 && now - $0 <= 2 * HomeNetwork.interval } ?? false
        sampled = now
        if continuous, now < expiry, let previousBatch = latest, devices.count == previousBatch.count {
            if devices == previousBatch { return false }
            // Reordering and radio fluctuations don't justify rewriting the inventory.
            if devices.allSatisfy({ row in
                guard var old = records[row.mac]?.address, old.since != nil else { return false }
                old.latest.signal = row.signal
                old.latest.rate = row.rate
                return old.latest == row
            }) {
                latest = devices
                for row in devices { records[row.mac]?.address.latest = row }
                return false
            }
        }
        latest = devices
        if baseline == nil { baseline = now }
        let online = Set(devices.map(\.mac))
        let names = Dictionary(grouping: devices) { $0.name.lowercased() }
        var forgettable = [(String, Double)]()
        expiry = .infinity
        for mac in Array(records.keys) {
            guard var record = records[mac] else { continue }
            record.presence <<= 1
            if !online.contains(mac) {
                if record.address.since != nil { record.address.last = previous ?? record.address.last }
                record.address.since = nil
                record.address.observedArrival = nil
                if choices.labels[mac] == nil && choices.groups[mac] == nil && choices.metadata?[mac] == nil {
                    let until = record.address.last + Self.retention
                    if now >= until { records.removeValue(forKey: mac); continue }
                    expiry = min(expiry, until)
                    forgettable.append((mac, record.address.last))
                }
            }
            records[mac] = record
        }
        for device in devices {
            var record = records[device.mac] ?? Record(address: NetworkAddress(
                latest: device, first: now, last: now, since: nil))
            let last = record.address.latest
            // The disk timestamp can be hours behind the most recent poll. Only
            // an observed absence ends a visit, even across process restarts.
            let arriving = record.address.since.map { $0 > now } ?? true
            if arriving {
                record.address.since = now
                record.address.observedArrival = continuous
            }
            if arriving || last.unit != device.unit || last.connection != device.connection ||
                last.name != device.name || last.ip != device.ip || last.ssid != device.ssid {
                record.address.visits.append(.init(at: now, attachment: device))
                record.address.visits = Array(record.address.visits.suffix(Self.visitLimit))
            }
            record.address.latest = device
            record.address.last = now
            record.presence |= 1
            if last.name.lowercased() != device.name.lowercased() {
                record.simultaneous = false
                record.namedAt = now
            }
            if names[device.name.lowercased(), default: []].count > 1 { record.simultaneous = true }
            if !device.model.isEmpty {
                let model = device.model.lowercased()
                if !record.model.isEmpty && record.model != model { record.conflicting = true }
                record.model = model
            }
            if !device.kind.isEmpty && device.kind != "0" {
                if !record.kind.isEmpty && record.kind != device.kind { record.conflicting = true }
                record.kind = device.kind
            }
            records[device.mac] = record
        }
        let excess = records.count - Self.capacity
        if excess > 0 {
            for (mac, _) in forgettable.sorted(by: { $0.1 < $1.1 }).prefix(excess) {
                records.removeValue(forKey: mac)
            }
        }
        return true
    }

    private static let generic: Set<String> = [
        "my", "the", "new", "old", "home", "guest", "family", "smart", "pro", "max", "ultra", "plus", "mini",
        "apple", "android", "phone", "iphone", "ipad", "galaxy", "samsung", "pixel", "google", "macbook",
        "mac", "tv", "tablet", "laptop", "desktop", "computer", "watch", "unknown", "device", "default",
        "localhost", "speaker", "wifi", "wireless", "camera", "printer", "fold", "air", "windows", "amazon",
        "chromecast", "nest", "hub", "kindle", "echo", "dot", "fire", "stick", "roku", "homepod", "airpods",
        "nintendo", "switch", "playstation", "xbox", "surface", "macbookpro", "macbookair", "imac", "chromebook",
        "tab", "oneplus", "sonos", "appletv", "applewatch", "androidtv", "playstation5", "ps5", "firetv",
        "fitbit", "garmin", "huawei", "xiaomi", "redmi", "oppo", "motorola", "lenovo", "dell", "asus", "hp"
    ]

    private func canJoin(_ rows: [Record], name: String) -> Bool {
        let models = Set(rows.map(\.model).filter { !$0.isEmpty })
        let kinds = Set(rows.map(\.kind).filter { !$0.isEmpty })
        let words = name.split { !$0.isLetter && !$0.isNumber }
        guard models.count <= 1, kinds.count <= 1, RouterResponse.address(name) == nil,
              words.contains(where: { word in
                  word.filter(\.isLetter).count >= 2 && !Self.generic.contains(String(word)) &&
                  !models.contains(where: { $0.contains(word) })
              }) else { return false }
        var seen: UInt64 = 0
        for row in rows {
            guard row.address.latest.isPrivate, !row.conflicting, !row.simultaneous,
                  seen & row.presence == 0 else { return false }
            seen |= row.presence
        }
        return true
    }

    func view(choices: NetworkChoices, now: Double, problem: String? = nil, detail: String? = nil) -> HomeNetwork {
        let byName = Dictionary(grouping: records.values.sorted { $0.address.id < $1.address.id }) {
            $0.address.latest.name.lowercased()
        }
        var groups = [[Record]]()
        let explicit = records.values.filter { choices.groups[$0.address.id] != nil }
        groups.append(contentsOf: Dictionary(grouping: explicit) { choices.groups[$0.address.id] }.values)
        for (name, candidates) in byName {
            var free = [Record]()
            for candidate in candidates where choices.groups[candidate.address.id] == nil {
                if choices.separated[candidate.address.id] != nil { groups.append([candidate]) }
                else { free.append(candidate) }
            }
            let labels = Set(free.compactMap { choices.labels[$0.address.id] })
            let annotations = Set(free.compactMap { choices.metadata?[$0.address.id] })
            if free.count > 1 && labels.count <= 1 && annotations.count <= 1 && canJoin(free, name: name) {
                groups.append(free)
            } else { groups.append(contentsOf: free.map { [$0] }) }
        }

        var devices = [HomeDevice]()
        for group in groups {
            let addresses = group.map { record in
                var address = record.address
                if let sampled, address.since != nil { address.last = sampled }
                address.visits = []
                return address
            }.sorted {
                if ($0.since == nil) != ($1.since == nil) { return $0.since != nil }
                if $0.last != $1.last { return $0.last > $1.last }
                return $0.id < $1.id
            }
            guard let current = addresses.first, let first = addresses.map(\.first).min() else { continue }
            let label = addresses.compactMap { choices.labels[$0.id] }.first
            let latest = current.latest
            let name = label ?? (latest.name.isEmpty ? "Unnamed device" : latest.name)
            let manual = addresses.count > 1 && choices.groups[current.id] != nil
            let inferred = addresses.count > 1 && !manual
            let fresh = inferred && group.contains { record in
                let joined = record.namedAt ?? record.address.first
                return joined != first && now - joined < Self.day
            }
            let evidence = manual ? "Grouped by you" : inferred ?
                (fresh ? "New address today · " : "") + "Matching name, compatible details and no simultaneous sightings" :
                choices.separated[current.id] == nil ? "Same address" : "Kept separate by you"
            let members = Set(addresses.map(\.id))
            let mask = group.reduce(UInt64(0)) { $0 | $1.presence }
            let models = Set(group.map(\.model).filter { !$0.isEmpty })
            let kinds = Set(group.map(\.kind).filter { !$0.isEmpty })
            let excluded = Set(members.flatMap { choices.separated[$0] ?? [] })
            var possible = [String]()
            if !latest.name.isEmpty && !group.contains(where: { $0.conflicting }) {
                for candidate in byName[latest.name.lowercased(), default: []] {
                    let other = candidate.address
                    guard !members.contains(other.id), !excluded.contains(other.id),
                          choices.separated[other.id]?.isDisjoint(with: members) != false,
                          latest.isPrivate || other.latest.isPrivate, mask & candidate.presence == 0,
                          !candidate.conflicting, models.isEmpty || candidate.model.isEmpty || models.contains(candidate.model),
                          kinds.isEmpty || candidate.kind.isEmpty || kinds.contains(candidate.kind) else { continue }
                    possible.append(other.id)
                    if detail.map(members.contains) != true { break }
                }
            }
            var device = HomeDevice(name: name, addresses: addresses, evidence: evidence, possible: possible.sorted(),
                                    isNew: first != baseline && now - first < Self.day)
            let owner = addresses.lazy.compactMap { choices.metadata?[$0.id] }.first
            device.profile = DeviceProfile(latest, owner: owner, meshNode: mesh?.names[current.id] != nil)
            device.newAddress = fresh
            if let detail {
                device.members = addresses.map(\.id)
                if detail == device.id {
                    for i in device.addresses.indices {
                        device.addresses[i].visits = records[device.addresses[i].id]?.address.visits ?? []
                    }
                }
            }
            devices.append(device)
        }
        devices.sort {
            if $0.online != $1.online { return $0.online }
            if !$0.online, let a = $0.addresses.first, let b = $1.addresses.first, a.last != b.last { return a.last > b.last }
            if $0.name != $1.name { return $0.name.localizedStandardCompare($1.name) == .orderedAscending }
            return $0.id < $1.id
        }
        let stale = sampled.map { now - $0 > 2 * HomeNetwork.interval || now < $0 } ?? false
        var result = HomeNetwork(sampled: sampled, problem: problem ?? (stale ? "Router data is stale" : nil), devices: devices)
        result.units = mesh?.names ?? [:]
        result.base = mesh?.base
        result.units.merge(choices.units) { _, owner in owner }
        let units = Set(records.values.map { $0.address.latest.unit })
        for device in devices {
            for address in device.addresses where units.contains(address.id) && result.units[address.id] == nil && device.name != "Unnamed device" {
                result.units[address.id] = device.name
            }
        }
        let missing = devices.contains { device in
            guard device.online, let address = device.addresses.first else { return false }
            return !address.latest.unit.isEmpty && result.units[address.latest.unit] == nil
        }
        if missing { result.meshProblem = "Some node names are unavailable. Showing address endings." }
        else if mesh?.incomplete == true { result.meshProblem = "Could not refresh all mesh details. Showing known names." }
        return result
    }
}
