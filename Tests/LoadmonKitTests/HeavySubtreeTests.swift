// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

private func proc(_ id: String, own: UInt64, parent: String? = nil, name: String? = nil, pid: Int = 0) -> SubtreeInput {
    SubtreeInput(id: id, pid: pid, name: name ?? id, parent: parent, workload: "svc:test", own: own)
}

private func summed(_ report: SubtreeReport) -> UInt64 {
    report.rows.reduce(0) { $0 &+ $1.value }
}

private func folded(_ report: SubtreeReport) -> Int {
    report.rows.reduce(0) { $0 + $1.folded }
}

/// Every own total lands in exactly one row, and no process is dropped.
private func expectConserved(_ report: SubtreeReport, processes: Int, sourceLocation: SourceLocation = #_sourceLocation) {
    #expect(summed(report) == report.total, sourceLocation: sourceLocation)
    #expect(folded(report) == processes, sourceLocation: sourceLocation)
}

@Test func aSwarmOfLightSiblingsIsOneRow() {
    // Forty children at 0.3% of the total, under a parent whose own total is zero.
    let total: UInt64 = 1_000
    var input = (0..<40).map { proc("c\($0)", own: 3, parent: "parent", pid: $0) }
    input.append(proc("parent", own: 0, name: "make", pid: 100))
    input.append(proc("rest", own: total - 120, pid: 101))
    let report = HeavySubtrees.report(input)
    expectConserved(report, processes: 42)

    let swarm = report.rows.first { $0.id == "parent" }
    #expect(swarm?.value == 120)
    #expect(swarm?.folded == 41)
    #expect(swarm?.subtree == 120)
    #expect(swarm?.path == ["make"])
    #expect(report.rows.contains { $0.id?.hasPrefix("c") == true } == false)
    #expect((swarm?.value ?? 0) * 100 == report.total * 12)
}

@Test func aHeavyLeafUnderALightChainKeepsTheChainInItsPath() {
    let input = [
        proc("root", own: 1, name: "launchd"),
        proc("mid", own: 1, parent: "root", name: "zsh"),
        proc("leaf", own: 500, parent: "mid", name: "clang"),
        proc("rest", own: 498),
    ]
    let report = HeavySubtrees.report(input)
    expectConserved(report, processes: 4)
    let leaf = report.rows.first { $0.id == "leaf" }
    #expect(leaf?.path == ["launchd", "zsh", "clang"])
    #expect(leaf?.value == 500)
    #expect(leaf?.folded == 1)
    #expect(report.rows.contains { $0.id == "root" || $0.id == "mid" } == false)
}

@Test func aHeavyParentAndHeavyChildAreTwoRows() {
    let input = [
        proc("parent", own: 300, name: "make"),
        proc("child", own: 300, parent: "parent", name: "clang"),
        proc("rest", own: 400),
    ]
    let report = HeavySubtrees.report(input)
    expectConserved(report, processes: 3)
    let parent = report.rows.first { $0.id == "parent" }
    let child = report.rows.first { $0.id == "child" }
    #expect(parent?.value == 300)
    #expect(parent?.subtree == 600)
    #expect(parent?.folded == 1)
    #expect(child?.value == 300)
    #expect(child?.subtree == 300)
    #expect(report.rows.filter { $0.id != nil }.count == 3)
}

@Test func aParentCycleTerminatesAndLosesNothing() {
    let light = [
        proc("a", own: 5, parent: "b"),
        proc("b", own: 5, parent: "c"),
        proc("c", own: 5, parent: "a"),
        proc("rest", own: 985),
    ]
    let foldedIn = HeavySubtrees.report(light)
    expectConserved(foldedIn, processes: 4)
    #expect(foldedIn.rows.contains { $0.id == "a" || $0.id == "b" || $0.id == "c" } == false)
    #expect(foldedIn.rows.first { $0.id == nil }?.value == 15)

    let heavy = [
        proc("a", own: 400, parent: "b", name: "a"),
        proc("b", own: 600, parent: "a", name: "b"),
    ]
    let both = HeavySubtrees.report(heavy)
    expectConserved(both, processes: 2)
    #expect(Set(both.rows.compactMap(\.id)) == ["a", "b"])
    #expect(both.rows.allSatisfy { $0.path.count <= HeavySubtrees.maxDepth + 1 })
}

@Test func aMissingParentTerminatesAndLosesNothing() {
    let input = [
        proc("orphan", own: 500, parent: "gone", name: "clang"),
        proc("light", own: 1, parent: "also-gone"),
        proc("rest", own: 499),
    ]
    let report = HeavySubtrees.report(input)
    expectConserved(report, processes: 3)
    let orphan = report.rows.first { $0.id == "orphan" }
    #expect(orphan?.path == ["clang"])
    #expect(orphan?.value == 500)
    #expect(report.rows.first { $0.id == nil }?.folded == 1)
}

@Test func aChainPastTheDepthLimitIsCutAndLosesNothing() {
    let length = HeavySubtrees.maxDepth + 6
    var input: [SubtreeInput] = []
    for index in 0..<length {
        let id = String(format: "p%02d", index)
        let parent = index + 1 < length ? String(format: "p%02d", index + 1) : nil
        let own: UInt64 = index == 0 ? 1_000 : 1
        input.append(proc(id, own: own, parent: parent, name: id))
    }
    let report = HeavySubtrees.report(input)
    expectConserved(report, processes: length)
    let leaf = report.rows.first { $0.id == "p00" }
    // The node one past the depth limit (p04 on this chain) is a new root.
    #expect(leaf?.path == ["p04", "p03", "p02", "p01", "p00"])
    #expect(leaf?.value == 1_000)
    #expect(report.rows.allSatisfy { $0.path.count <= HeavySubtrees.maxDepth + 1 })
    #expect(leaf?.path.contains("p\(String(format: "%02d", length - 1))") == false)
}

@Test func rowOrderFollowsRankAndBreaksTiesByProcessId() {
    let tied = [
        proc("m", own: 30),
        proc("b", own: 20),
        proc("a", own: 20),
    ]
    func names(_ input: [SubtreeInput]) -> [String] {
        HeavySubtrees.report(input).rows.map { $0.id ?? HeavySubtrees.otherName }
    }
    let forward = names(tied)
    #expect(forward == ["m", "a", "b"])
    #expect(names(tied.reversed()) == forward)

    // A larger lead does not move anyone. The window totals keep the same rank.
    #expect(names([proc("m", own: 50), proc("b", own: 20), proc("a", own: 20)]) == forward)
    // A tied row moves only once its total outranks the row it was tied with.
    #expect(names([proc("m", own: 30), proc("b", own: 25), proc("a", own: 20)]) == ["m", "b", "a"])
    #expect(names([proc("m", own: 10), proc("b", own: 20), proc("a", own: 20)]) == ["a", "b", "m"])
}

@Test func theRowLimitFoldsTheTailIntoOther() {
    let input = (0..<10).map { proc(String(format: "p%02d", $0), own: 100) }
    let report = HeavySubtrees.report(input, limit: 3)
    expectConserved(report, processes: 10)
    #expect(report.truncated)
    let named = report.rows.compactMap(\.id)
    #expect(named == ["p00", "p01", "p02"])
    let other = report.rows.first { $0.id == nil }
    #expect(other?.value == 700)
    #expect(report.rows.first?.id == nil)
}
