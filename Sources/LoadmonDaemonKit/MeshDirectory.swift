// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// Only network labels and validated attachment addresses survive the SOAP replies.
struct MeshDirectory: Codable, Equatable {
    static let refreshInterval: Double = 5 * HomeNetwork.interval
    static let capacity = 64
    var names = [String: String]()
    var base: String?
    var incomplete = false
    private var baseName: String?
    private var parents = Set<String>()
    private var satellites = Set<String>()

    mutating func read(_ response: RouterResponse, call: RouterCall) throws {
        let payload = try response.payload(call)
        guard let info = payload.child(call.method + "Response") else { throw RouterProblem.invalid }
        switch call {
        case .satellites:
            guard let list = info.child("CurrentSatellites") else { throw RouterProblem.invalid }
            for node in list.children ?? [] where node.kind == .element {
                guard satellites.count < Self.capacity else { throw RouterProblem.invalid }
                guard let mac = node.mac(["mac", "macaddress", "satellitemac", "satellitemacaddress",
                                          "devicemac", "devicemacaddress", "apmac", "lanmac", "ethernetmac",
                                          "satmac", "macaddr", "satellitemacaddr", "newmacaddress"]) else {
                    incomplete = true
                    continue
                }
                satellites.insert(mac)
                if let name = node.label(["devicename", "satellitename", "name", "location", "hostname",
                                          "friendlyname", "satname", "displayname", "newdevicename", "alias"]) {
                    names[mac] = name
                }
                if let parent = node.mac(["parentmac", "parentmacaddress"]) { parents.insert(parent) }
            }
        case .base:
            baseName = info.label(["devicename", "newdevicename", "routername", "name", "modelname", "newmodelname"])
            base = info.mac(["lanmacaddress", "newlanmacaddress", "macaddress", "devicemac", "mac"]) ?? base
        case .lan:
            base = info.mac(["newlanmacaddress", "lanmacaddress", "lanmac"]) ?? base
        default:
            throw RouterProblem.invalid
        }
    }

    mutating func resolveBase() {
        // A satellite can itself be a parent on a daisy-chained mesh.
        let roots = parents.subtracting(satellites)
        if base == nil && roots.count == 1 { base = roots.first }
        if let base { names[base] = baseName ?? "Base" }
        if base == nil || !satellites.isSubset(of: names.keys) { incomplete = true }
    }
}

private extension XMLNode {
    func label(_ fields: [String]) -> String? {
        let keys = (children ?? []).filter { $0.kind == .element }.compactMap(\.localName)
        for field in fields {
            if let key = keys.first(where: { $0.lowercased() == field }) {
                let text = value(key)
                if !text.isEmpty { return text }
            }
        }
        return nil
    }

    func mac(_ fields: [String]) -> String? {
        for field in fields {
            if let value = label([field]), let address = RouterResponse.address(value) { return address }
        }
        return nil
    }
}
