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


@Test func processKeyTextMatchesTheFormattedHexForAnyBytes() {
    // The reference is the earlier implementation: two hex digits a byte, hyphens after 4, 6, 8 and 10.
    func reference(_ bytes: Data) -> String {
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        guard hex.count == 32 else { return hex }
        var out = ""
        for (index, character) in hex.enumerated() {
            if [8, 12, 16, 20].contains(index) { out.append("-") }
            out.append(character)
        }
        return out
    }
    var generator = SystemRandomNumberGenerator()
    for length in [0, 1, 15, 16, 17] {
        for _ in 0..<200 {
            let bytes = Data((0..<length).map { _ in UInt8.random(in: 0...255, using: &generator) })
            #expect(ProcessKey(bytes: bytes).text == reference(bytes), "\(Array(bytes))")
        }
    }
    let key = ProcessKey.make(pid: 42, startSeconds: 1_800_000_000, startMicroseconds: 7)
    #expect(ProcessKey.parse(key.text) == key)
}
