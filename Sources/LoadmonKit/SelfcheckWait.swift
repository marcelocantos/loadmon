// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// How selfcheck waits out a disk walk, and the exit it uses when the walk does not finish.
public enum SelfcheckWait {
    /// The two moments selfcheck refuses to measure through. Both are a failed check.
    public enum Moment: CaseIterable {
        case walkBeforeMeasuring
        case censusDuringWindow
    }

    /// Exit 1. A usage exit (64) would look like a bad command rather than a walk that never settled.
    public static let unsettledExit: Int32 = 1

    public static func exitCode(when moment: Moment) -> Int32 {
        switch moment {
        case .walkBeforeMeasuring, .censusDuringWindow:
            return unsettledExit
        }
    }

    /// True when the walk has finished. A deadline that has already passed returns at once,
    /// so a test can show the refusal without waiting out the production half hour.
    public static func finished(
        walking: () -> Bool,
        refresh: () -> Void,
        now: () -> Date,
        sleep: (TimeInterval) -> Void,
        deadline: Date,
        poll: TimeInterval = 5
    ) -> Bool {
        guard walking() else { return true }
        while walking(), now() < deadline {
            let remain = deadline.timeIntervalSince(now())
            sleep(min(poll, max(0, remain)))
            refresh()
        }
        return !walking()
    }
}
