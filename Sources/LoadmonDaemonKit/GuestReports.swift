// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// The latest collector frame for each mapped guest, and the one before it.
/// A bad file is a missing report. It does not fail the culprits request.
final class GuestReports {
    private let lock = NSLock()
    private var prior: [String: GuestFrame] = [:]
    private var current: [String: GuestFrame] = [:]
    /// One guest file must not stall `/v1/culprits`.
    static let maxBytes = 8 << 20

    func attribute(_ loads: [WorkloadLoad], config: DaemonConfig, dataDirectory: String, now: Double) -> [WorkloadLoad] {
        guard !config.guests.isEmpty else { return loads }
        var vms: [GuestVM] = []
        var samples: [String: GuestAttribution.Sample] = [:]
        for guest in config.guests {
            let id = GuestAttribution.canonical(guest.id)
            vms.append(GuestVM(id: id, runtimeKey: guest.runtime, name: guest.name,
                               iconFile: GuestVMIcon.file(bundle: guest.bundle)))
            guard let frame = Self.load(dataDirectory: dataDirectory, id: id) else { continue }
            lock.lock()
            let sample = remember(frame)
            lock.unlock()
            samples[id] = sample
        }
        return GuestAttribution.apply(loads: loads, guests: vms, frames: samples, now: now)
    }

    /// A newer timestamp becomes the CPU baseline. The same timestamp keeps the pair already stored.
    private func remember(_ frame: GuestFrame) -> GuestAttribution.Sample {
        let id = GuestAttribution.canonical(frame.guestId)
        if let have = current[id] {
            if frame.sampledAt > have.sampledAt {
                prior[id] = have
                current[id] = frame
            }
        } else {
            current[id] = frame
        }
        return GuestAttribution.Sample(latest: current[id] ?? frame, prior: prior[id])
    }

    /// `<data>/guests/<id>.json`. The id in the file has to match the name, ignoring case.
    private static func load(dataDirectory: String, id: String) -> GuestFrame? {
        guard !id.isEmpty, id == id.lowercased(), !id.contains("/"), !id.contains("..") else { return nil }
        let name = id + ".json"
        let url = URL(fileURLWithPath: dataDirectory, isDirectory: true)
            .appendingPathComponent("guests", isDirectory: true)
            .appendingPathComponent(name)
        guard url.lastPathComponent == name else { return nil }
        guard let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size]) as? NSNumber,
              size.intValue > 0, size.intValue <= maxBytes, let data = try? Data(contentsOf: url),
              let frame = GuestFrame.decode(data), GuestAttribution.canonical(frame.guestId) == id else { return nil }
        return frame
    }
}
