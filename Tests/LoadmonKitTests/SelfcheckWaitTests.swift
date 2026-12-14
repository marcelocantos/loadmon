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

    @Test func anExhaustedCensusFailsBeforeScoringAndACompleteWindowScores() {
        let limit = 3
        // A window the census did not touch is scored, even when earlier windows were restarted.
        #expect(SelfcheckWait.afterWindow(interrupted: false, restarts: 0, restartLimit: limit) == .score)
        #expect(SelfcheckWait.afterWindow(interrupted: false, restarts: limit, restartLimit: limit) == .score)
        for done in 0..<limit {
            #expect(SelfcheckWait.afterWindow(interrupted: true, restarts: done, restartLimit: limit) == .restart)
        }
        // The window past the limit is the fourth census. It fails before any score.
        #expect(SelfcheckWait.afterWindow(interrupted: true, restarts: limit, restartLimit: limit)
            == .fail(.censusDuringWindow))

        let start = Date(timeIntervalSince1970: 1_000)
        let unfinished = SelfcheckWait.finished(
            walking: { true }, refresh: {}, now: { start }, sleep: { _ in }, deadline: start)
        #expect(!unfinished)
        let settled = SelfcheckWait.finished(
            walking: { false }, refresh: {}, now: { start }, sleep: { _ in },
            deadline: start.addingTimeInterval(1800))
        #expect(settled)
        for moment in SelfcheckWait.Moment.allCases {
            #expect(SelfcheckWait.exitCode(when: moment) == SelfcheckWait.unsettledExit)
        }
        #expect(SelfcheckWait.afterWindow(interrupted: false, restarts: 0, restartLimit: limit) == .score)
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
