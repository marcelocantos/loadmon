// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

@Test func processKeyFollowsTheKernelStartAndChangesWhenThePidIsReused() {
    let first = ProcessKey.make(pid: 42, startSeconds: 1_700_000_000, startMicroseconds: 25)
    let again = ProcessKey.make(pid: 42, startSeconds: 1_700_000_000, startMicroseconds: 25)
    let reused = ProcessKey.make(pid: 42, startSeconds: 1_700_000_100, startMicroseconds: 25)
    #expect(first == again)
    #expect(first != reused)
    #expect(first.bytes.count == 16)
    #expect(first.text.count == 36)
    #expect(first.text.contains("-"))
}

