// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The message caps of section 10.4 of docs/design.md. Pure: the clock is a parameter.
/// Applied in every mode, so the observe log shows what notify mode would really send.
/// Counts live in memory; a restart starts them again (logged in section 21).
public struct MessageCaps: Sendable {
    public static let daySeconds = 86_400.0
    public static let hourSeconds = 3_600.0

    public enum Decision: Equatable, Sendable {
        case send
        /// Not sent; the name of the cap that stopped it.
        case capped(String)
    }

    public var perWorkloadPerDay: Int
    public var perHour: Int
    public var ownerInfoPerHour: Int

    /// Notices and reminders sent: when, and to which workload.
    private var driverSent: [(ts: Double, workload: String)] = []
    /// Owner `info` and `ok` messages sent.
    private var ownerSent: [Double] = []
    /// After the overall cap trips, notices and reminders stop until then.
    public private(set) var pausedUntil: Double?

    public init(_ config: NotifyConfig) {
        perWorkloadPerDay = config.perWorkloadPerDay
        perHour = config.perHour
        ownerInfoPerHour = config.ownerInfoPerHour
    }

    public mutating func update(_ config: NotifyConfig) {
        perWorkloadPerDay = config.perWorkloadPerDay
        perHour = config.perHour
        ownerInfoPerHour = config.ownerInfoPerHour
    }

    /// Whether a message may go. `tripped` is true exactly once per pause: the caller then
    /// tells the owner that driver messages have stopped for an hour.
    public mutating func admit(_ kind: MessageKind, workload: String?, now: Double) -> (decision: Decision, tripped: Bool) {
        switch kind {
        case .problem:
            // Never capped; blurter de-duplicates by key.
            return (.send, false)
        case .info, .ok:
            ownerSent.removeAll { now - $0 >= MessageCaps.hourSeconds }
            guard ownerSent.count < ownerInfoPerHour else { return (.capped("owner_info_per_hour"), false) }
            ownerSent.append(now)
            return (.send, false)
        case .notice, .reminder:
            if let until = pausedUntil {
                if now < until { return (.capped("per_hour"), false) }
                pausedUntil = nil
            }
            driverSent.removeAll { now - $0.ts >= MessageCaps.daySeconds }
            let key = workload ?? ""
            if driverSent.filter({ $0.workload == key }).count >= perWorkloadPerDay {
                return (.capped("per_workload_per_day"), false)
            }
            if driverSent.filter({ now - $0.ts < MessageCaps.hourSeconds }).count >= perHour {
                pausedUntil = now + MessageCaps.hourSeconds
                return (.capped("per_hour"), true)
            }
            driverSent.append((now, key))
            return (.send, false)
        }
    }
}
