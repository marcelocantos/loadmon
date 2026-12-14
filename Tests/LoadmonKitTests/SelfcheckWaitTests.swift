// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

struct SelfcheckWaitTests {
    @Test func anUnsettledSelfcheckExitsFailedForBothWaits() {
        #expect(SelfcheckWait.Moment.allCases.count == 2)
        for moment in SelfcheckWait.Moment.allCases {
            #expect(SelfcheckWait.exitCode(when: moment) == 1)
            #expect(SelfcheckWait.exitCode(when: moment) != 64)
        }
    }

    @Test func aWalkStillGoingAtTheDeadlineDoesNotSleep() {
        var slept: TimeInterval = 0
        let start = Date(timeIntervalSince1970: 1_000)
        let done = SelfcheckWait.finished(
            walking: { true },
            refresh: {},
            now: { start },
            sleep: { slept += $0 },
            deadline: start
        )
        #expect(!done)
        #expect(slept == 0)
    }

    @Test func aWalkThatFinishesOnTheNextPollIsSettled() {
        var walking = true
        var polls = 0
        let start = Date(timeIntervalSince1970: 1_000)
        var clock = start
        let done = SelfcheckWait.finished(
            walking: { walking },
            refresh: {
                polls += 1
                walking = false
            },
            now: { clock },
            sleep: { clock = clock.addingTimeInterval($0) },
            deadline: start.addingTimeInterval(1800)
        )
        #expect(done)
        #expect(polls == 1)
        #expect(clock.timeIntervalSince(start) == 5)
    }

    @Test func anIdleWalkDoesNotPoll() {
        var polls = 0
        let done = SelfcheckWait.finished(
            walking: { false },
            refresh: { polls += 1 },
            now: { Date(timeIntervalSince1970: 1_000) },
            sleep: { _ in },
            deadline: Date(timeIntervalSince1970: 2_800)
        )
        #expect(done)
        #expect(polls == 0)
    }
}
