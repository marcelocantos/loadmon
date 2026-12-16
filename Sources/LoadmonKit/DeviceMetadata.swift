// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

public enum DeviceFlavour: String, Codable, CaseIterable, Sendable {
    case desktop = "Desktop", laptop = "Laptop", phone = "Phone", tablet = "Tablet", wearable = "Wearable"
    case media = "TV and media", audio = "Speaker and audio", console = "Games console"
    case camera = "Camera", printer = "Printer", network = "Network equipment"
    case server = "Server and storage", iot = "IoT", car = "Car", other = "Other"
}

/// Owner choices are a separate layer. An explicit Other also overrides inference.
public struct DeviceEdits: Codable, Hashable, Sendable {
    public var flavour: DeviceFlavour?
    /// Local image reference only. Image data and file paths stay out of the API.
    public var icon: UUID?
    public var manufacturer = ""
    public var model = ""
    public var notes = ""

    public init() {}

    mutating func tidy() {
        manufacturer = String(manufacturer.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        model = String(model.trimmingCharacters(in: .whitespacesAndNewlines).prefix(64))
        notes = String(notes.trimmingCharacters(in: .whitespacesAndNewlines).prefix(512))
    }
}

public struct DeviceProfile: Codable, Sendable {
    public let flavour: DeviceFlavour
    public let manufacturer: String?
    public let owner: DeviceEdits?

    public init(_ row: Attachment, owner: DeviceEdits? = nil, meshNode: Bool = false) {
        self.owner = owner
        let prefix = row.mac.prefix(8).filter { $0 != ":" }.uppercased()
        let vendor = row.isPrivate ? nil : NetworkVendors.lookup[prefix]
        let override = owner?.model ?? ""
        let model = override.isEmpty ? row.model : override
        let supplied = owner?.manufacturer ?? ""
        let product = Self.words(model + " " + row.name)
        // Brother's factory hostnames encode the interface and its 12 hex digits.
        let name = row.name.uppercased()
        let brotherPrinter = (name.hasPrefix("BRW") || name.hasPrefix("BRN")) &&
            name.count == 15 && name.dropFirst(3).allSatisfy { $0.isASCII && $0.isHexDigit }
        let maker = brotherPrinter ? "Brother" : Self.brands.first { !$0.0.isDisjoint(with: product) }?.1
        manufacturer = supplied.isEmpty ? (maker ?? vendor) : supplied
        if let chosen = owner?.flavour { flavour = chosen; return }
        if meshNode { flavour = .network; return }

        // More specific product evidence beats a device name or an interface
        // vendor. Numeric icon IDs are firmware-specific, including generic 24.
        for value in [model, row.kind, row.name] where !value.isEmpty {
            let words = Self.words(value)
            if let rule = Self.rules.first(where: { !$0.0.isDisjoint(with: words) }) {
                flavour = rule.1
                return
            }
        }
        if brotherPrinter { flavour = .printer; return }
        switch manufacturer?.lowercased() {
        case "synology", "qnap": flavour = .server
        case "roku": flavour = .media
        case "sonos": flavour = .audio
        case "nintendo": flavour = .console
        case "netgear", "eero", "ubiquiti", "cisco": flavour = .network
        case "espressif", "tuya", "versuni", "high-flying", "solaredge", "enphase", "sungrow",
             "goodwe", "sma solar": flavour = .iot
        default: flavour = .other
        }
    }

    private static func words(_ text: String) -> Set<String> {
        let parts = text.split { !$0.isLetter && !$0.isNumber }
        // Keep intact product names (iPhone, PS5) alongside their component
        // words. A capital before a lowercase letter can end an acronym (USBPrinter).
        var result = Set<String>()
        var previousPart = ""
        var previousWord = ""
        func add(_ word: Substring) {
            let lower = word.lowercased()
            result.insert(lower)
            result.insert(previousWord + lower)
            previousWord = lower
        }
        for part in parts {
            let whole = part.lowercased()
            result.insert(whole)
            result.insert(previousPart + whole)
            previousPart = whole
            var start = part.startIndex
            for i in part.indices.dropFirst() {
                let before = part[part.index(before: i)], current = part[i]
                let next = part.index(after: i)
                if before.isNumber != current.isNumber ||
                    (current.isUppercase && (before.isLowercase || (next < part.endIndex && part[next].isLowercase))) {
                    add(part[start..<i])
                    start = i
                }
            }
            add(part[start...])
        }
        return result
    }

    private static let rules: [(Set<String>, DeviceFlavour)] = [
        (["powerwall", "wallconnector", "solar", "solaredge", "enphase", "envoy", "inverter", "sungrow", "goodwe",
          "solarman", "solax", "fronius", "winet", "wifikit", "wifimodule", "hflpt", "esp", "espressif",
          "smartplug", "thermostat", "hue", "zigbee", "tuya", "shelly", "roborock", "roomba", "smartbulb",
          "homeassistant", "heatpump", "smartmeter", "datalogger", "evcharger", "smartlight", "readinglight",
          "lightbulb", "smartappliance", "inverterwifi", "smartenergy", "powerstation"], .iot),
        (["orbi", "netgear", "router", "satellite", "accesspoint", "unifi", "ubiquiti", "eero", "extender",
          "networkswitch", "ethernetswitch", "switchmanaged", "rbe", "rbr", "rbs", "modem"], .network),
        (["printer", "airprint", "laserjet", "officejet", "deskjet", "pixma", "ecotank", "mfc"], .printer),
        (["camera", "ipcam", "cam", "webcam", "doorbell", "reolink", "arlo", "nestcam"], .camera),
        (["nas", "synology", "qnap", "diskstation", "truenas", "server", "storage", "proxmox"], .server),
        (["xbox", "nintendoswitch", "playstation", "ps5", "ps4", "steamdeck", "console"], .console),
        (["airpods", "speaker", "sonos", "homepod", "audioreceiver", "echodot", "nestmini", "soundbar", "headphones"], .audio),
        (["appletv", "tv", "television", "roku", "chromecast", "firetv", "androidtv", "smarttv", "shieldtv", "streamer"], .media),
        (["wearable", "watch", "applewatch", "galaxywatch", "fitbit", "pixelwatch"], .wearable),
        (["ipad", "tablet", "galaxytab", "tab", "kindle", "pixeltablet", "firehd"], .tablet),
        (["laptop", "macbook", "macbookair", "macbookpro", "notebook", "thinkpad", "chromebook", "latitude", "surface", "xps"], .laptop),
        (["imac", "macmini", "macpro", "macstudio", "studiomac", "desktop", "workstation", "tower"], .desktop),
        (["iphone", "smartphone", "phone", "mobile", "pixel", "galaxy", "galaxys", "oneplus", "redmi", "androidphone"], .phone),
        (["tesla", "rivian", "car", "vehicle", "carplay", "polestar", "volvo", "bmw", "byd"], .car)
    ]

    private static let brands: [(Set<String>, String)] = [
        (["apple", "iphone", "ipad", "applewatch", "appletv", "airpods", "macbook", "macbookpro", "macbookair",
          "imac", "macmini", "macstudio", "studiomac", "macpro", "homepod"], "Apple"),
        (["samsung", "galaxy", "galaxys", "galaxytab", "galaxywatch"], "Samsung"),
        (["google", "chromecast", "pixel", "pixelwatch"], "Google"),
        (["orbi", "netgear"], "Netgear"), (["tesla", "powerwall"], "Tesla"),
        (["playstation"], "Sony"), (["nintendo"], "Nintendo"), (["xbox", "surface"], "Microsoft"),
        (["solaredge"], "SolarEdge"), (["enphase"], "Enphase"), (["sonos"], "Sonos")
    ]
}

public extension Attachment {
    var connectionLabel: String {
        switch connection.lowercased() {
        case "wired", "ethernet", "lan", "cable": return "Wired"
        default:
            return connection.replacingOccurrences(of: "GHz", with: " GHz")
                .replacingOccurrences(of: "  GHz", with: " GHz")
                .replacingOccurrences(of: "+", with: " + ")
        }
    }
}

public enum NetworkGrouping: String, CaseIterable, Sendable {
    case none = "None", node = "Mesh node", flavour = "Flavour"
}

public struct DeviceGroup: Identifiable {
    public let id: String
    public let title: String
    public let devices: [HomeDevice]
}

public extension HomeNetwork {
    func nodeName(_ unit: String) -> String {
        guard !unit.isEmpty else { return "Node unknown" }
        let name = units[unit] ?? "Node …\(unit.suffix(5))"
        if unit == base { return name == "Base" ? name : "\(name) · Base" }
        if units.values.filter({ $0 == name }).count > 1 { return "\(name) · …\(unit.suffix(5))" }
        return name
    }

    func groups(by mode: NetworkGrouping) -> [DeviceGroup] {
        guard mode != .none else { return [DeviceGroup(id: "", title: "", devices: devices)] }
        let buckets = Dictionary(grouping: devices) { device in
            mode == .flavour ? (device.profile?.flavour ?? .other).rawValue : device.addresses.first?.latest.unit ?? ""
        }
        return buckets.map { key, rows in
            DeviceGroup(id: key, title: mode == .flavour ? key : nodeName(key), devices: rows)
        }.sorted {
            if $0.id == $1.id { return false }
            let last = mode == .flavour ? DeviceFlavour.other.rawValue : ""
            if $0.id == last || $1.id == last { return $1.id == last }
            if $0.title == $1.title { return $0.id < $1.id }
            return $0.title.localizedStandardCompare($1.title) == .orderedAscending
        }
    }
}
