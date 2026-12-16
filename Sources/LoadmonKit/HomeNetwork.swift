// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// Create the temporary inode owner-only before writing any user data.
public enum NetworkFile {
    public static func write(_ data: Data, to destination: URL) throws {
        let temp = destination.deletingLastPathComponent().appendingPathComponent(UUID().uuidString)
        let fd = open(temp.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { _ = unlink(temp.path) }
        try handle.write(contentsOf: data)
        try handle.close()
        guard rename(temp.path, destination.path) == 0 else { throw CocoaError(.fileWriteUnknown) }
    }
}

public struct Attachment: Codable, Equatable, Sendable {
    public let mac: String
    public let isPrivate: Bool
    public var name: String
    public var ip: String
    public var connection: String
    public var unit: String
    public var signal: Int?
    public var rate: String
    public var access: String
    public var model: String
    public var kind: String
    public var ssid: String

    public init(mac: String, name: String, ip: String = "", connection: String = "", unit: String = "",
                signal: Int? = nil, rate: String = "", access: String = "", model: String = "",
                kind: String = "", ssid: String = "") {
        self.mac = mac
        // A local unicast address is consistent with randomisation, not proof of it.
        isPrivate = UInt8(mac.prefix(2), radix: 16).map { $0 & 3 == 2 } ?? false
        self.name = name
        self.ip = ip
        self.connection = connection
        self.unit = unit
        self.signal = signal
        self.rate = rate
        self.access = access
        self.model = model
        self.kind = kind
        self.ssid = ssid
    }
}

public struct NetworkAddress: Codable, Identifiable, Sendable {
    public var id: String { latest.mac }
    public var latest: Attachment
    public var first: Double
    public var last: Double
    public var since: Double?
    /// True only for a transition from absent to present between timely polls.
    /// Earlier history files have no such evidence.
    public var observedArrival: Bool?
    /// Start of each distinct attachment. Radio rate changes alone don't cause a move.
    public var visits: [Visit] = []

    public struct Visit: Codable, Sendable {
        public let at: Double
        public let attachment: Attachment

        public init(at: Double, attachment: Attachment) {
            self.at = at
            self.attachment = attachment
        }
    }

    public init(latest: Attachment, first: Double, last: Double, since: Double?) {
        self.latest = latest
        self.first = first
        self.last = last
        self.since = since
    }
}

public struct HomeDevice: Codable, Identifiable, Sendable {
    public let id: String
    public let addressCount: Int
    public var firstSeen: Double?
    public var profile: DeviceProfile?
    public var newAddress = false
    /// Populated only for editing, when a row is expanded.
    public var members: [String]?
    public var name: String
    /// Most recently seen first, one entry per address.
    public var addresses: [NetworkAddress]
    public var evidence: String
    public var possible: [String]
    public var isNew: Bool
    public var online: Bool { addresses.first?.since != nil }

    public init(name: String, addresses: [NetworkAddress], evidence: String = "",
                possible: [String] = [], isNew: Bool = false) {
        id = addresses.min { ($0.first, $0.id) < ($1.first, $1.id) }?.id ?? ""
        addressCount = addresses.count
        firstSeen = addresses.map(\.first).min()
        self.name = name
        self.addresses = addresses
        self.evidence = evidence
        self.possible = possible
        self.isNew = isNew
    }
}

public struct HomeNetwork: Codable, Sendable {
    public static let interval: Double = 60
    public var sampled: Double?
    public var problem: String?
    public var devices: [HomeDevice]
    public var base: String?
    public var meshProblem: String?
    public var units: [String: String] = [:]
    public init(sampled: Double? = nil, problem: String? = nil, devices: [HomeDevice] = []) {
        self.sampled = sampled
        self.problem = problem
        self.devices = devices
    }
    public static let connecting = HomeNetwork(problem: "Connecting to the router…")
    public static let signedOut = HomeNetwork(problem: "Not signed in to the router")
}

/// The app owns this file. The daemon reads it alongside its own observation history.
/// No write endpoint, even on loopback. Each explicit group overrides inference.
public struct NetworkChoices: Codable {
    public var groups: [String: String] = [:]
    public var separated: [String: Set<String>] = [:]
    public var labels: [String: String] = [:]
    public private(set) var metadata: [String: DeviceEdits]?

    public mutating func apply(_ changes: DeviceEdits, to addresses: [String]) {
        var value = changes
        value.tidy()
        if metadata == nil { metadata = [:] }
        for id in addresses { metadata?[id] = value == DeviceEdits() ? nil : value }
    }
    public var units: [String: String] = [:]

    public init() {}

    public mutating func join(_ addresses: [String]) {
        let id = UUID().uuidString
        for mac in addresses {
            groups[mac] = id
            separated[mac]?.subtract(addresses)
            if separated[mac]?.isEmpty == true { separated.removeValue(forKey: mac) }
        }
        if let label = addresses.compactMap({ labels[$0] }).first { rename(addresses, to: label) }
    }

    public mutating func keepApart(_ first: [String], _ second: [String]) {
        for mac in first { separated[mac, default: []].formUnion(second) }
    }

    public mutating func separate(_ mac: String, from addresses: [String]) {
        if let previous = groups.removeValue(forKey: mac) {
            let remaining = groups.filter { $0.value == previous }
            if remaining.count == 1, let last = remaining.first { groups.removeValue(forKey: last.key) }
        }
        keepApart([mac], addresses.filter { $0 != mac })
        labels.removeValue(forKey: mac)
    }

    public mutating func rename(_ addresses: [String], to label: String) {
        let value = String(label.trimmingCharacters(in: .whitespacesAndNewlines).prefix(128))
        for mac in addresses { labels[mac] = value.isEmpty ? nil : value }
    }

    public static func read(in directory: URL) throws -> NetworkChoices {
        do {
            let data = try Data(contentsOf: directory.appendingPathComponent("network-choices.json"))
            return try JSONDecoder().decode(Self.self, from: data)
        } catch CocoaError.fileReadNoSuchFile { return Self() }
    }

    public func save(in directory: URL) throws {
        try NetworkFile.write(JSONEncoder().encode(self), to: directory.appendingPathComponent("network-choices.json"))
    }
}
