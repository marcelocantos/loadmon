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

@Test func processHistoryKeepsTheIdleGapAndSplitsAReusedPid() {
    var archive = ProcessArchive()
    let key = ProcessKey.make(pid: 42, startSeconds: 100, startMicroseconds: 0)
    let start = 1_000_000.0
    let hot = ProcessObservation(key: key.bytes, pid: 42, started: 100, name: "vim", cpu: 100, gpu: 0, net: 0)
    let first = archive.ingest([hot], at: start, load: { _, _ in nil })
    #expect(first.count == 1)
    #expect(first[0].chunks.count == 1)
    #expect(first[0].ended == nil)

    let quiet = ProcessObservation(key: key.bytes, pid: 42, started: 100, name: "vim", cpu: 0, gpu: 0, net: 0)
    let second = archive.ingest([quiet], at: start + 15, load: { id, bucket in
        first[0].chunks.first { $0.bucket == bucket && first[0].key == id }?.payload
    })
    let payload = second.first { $0.key == key.bytes }?.chunks.first?.payload
    let samples = ProcessSeries.samples(in: payload ?? Data(), bucket: second[0].chunks[0].bucket)
    #expect(samples.contains { $0.cpu == 100 })
    #expect(samples.contains { $0.cpu == 0 })
    #expect(!samples.contains { $0.cpu == 50 })

    var restarted = ProcessArchive()
    let resumed = restarted.ingest([quiet], at: start + 25, load: { _, _ in payload })
    let resumedSamples = ProcessSeries.samples(
        in: resumed.first?.chunks.first?.payload ?? Data(),
        bucket: ProcessSeries.bucket(of: start + 25)
    )
    #expect(resumedSamples.contains { $0.cpu == 100 })
    #expect(resumedSamples.contains { $0.cpu == 0 })

    let reusedKey = ProcessKey.make(pid: 42, startSeconds: 900, startMicroseconds: 0)
    let reused = ProcessObservation(key: reusedKey.bytes, pid: 42, started: 900, name: "other", cpu: 40, gpu: 0, net: 0)
    let third = archive.ingest([reused], at: start + 20, load: { _, _ in nil })
    #expect(third.contains { $0.key == key.bytes && $0.ended != nil })
    #expect(third.contains { $0.key == reusedKey.bytes && $0.ended == nil && !$0.chunks.isEmpty })
    let reusedSamples = ProcessSeries.samples(in: third.first { $0.key == reusedKey.bytes }?.chunks.first?.payload ?? Data(), bucket: ProcessSeries.bucket(of: start + 20))
    #expect(reusedSamples.allSatisfy { $0.cpu == 40 || $0.cpu == 0 })
    #expect(!reusedSamples.contains { $0.cpu == 100 })
}

@Test func aProcessThatStaysIdleStoresNoSamples() {
    var archive = ProcessArchive()
    let key = ProcessKey.make(pid: 7, startSeconds: 50, startMicroseconds: 1)
    let row = ProcessObservation(key: key.bytes, pid: 7, started: 50, name: "idle", cpu: 0, gpu: 0, net: 0)
    let flushed = archive.ingest([row], at: 2_000_000, load: { _, _ in nil })
    #expect(flushed.count == 1)
    #expect(flushed[0].chunks.isEmpty)
    let again = archive.ingest([row], at: 2_000_005, load: { _, _ in nil })
    #expect(again.isEmpty)
}

@Test func storedProcessChunksRoundTripIntoTheGraph() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("loadmon-series-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = try Store(path: root.appendingPathComponent("metrics.sqlite").path)
    var archive = ProcessArchive()
    let key = ProcessKey.make(pid: 9, startSeconds: 10, startMicroseconds: 0)
    let now = Date().timeIntervalSince1970
    let sampleTime = now - 30
    let row = ProcessObservation(key: key.bytes, pid: 9, started: 10, name: "worker", cpu: 80, gpu: 10, net: 0)
    let flushed = archive.ingest([row], at: sampleTime, load: { _, _ in nil })
    try store.record(seriesSample(ts: now), series: flushed, retaining: Store.retention)
    let bins = store.seriesBins(id: key.bytes, now: now, columns: 100)
    #expect(bins.contains { abs($0.cpu - 80) < 0.02 && abs($0.gpu - 10) < 0.02 })
    let latest = store.latest()
    #expect(latest?.tick.processes.first?.id == key.bytes)
}

private func seriesSample(ts: Double) -> Tick {
    let key = ProcessKey.make(pid: 9, startSeconds: 10, startMicroseconds: 0)
    return Tick(
        ts: ts,
        cpu: 1,
        gpu: 2,
        net: 3,
        disk: 4,
        netBytesPerSec: 0,
        diskBytesPerSec: 0,
        linkMbps: 1,
        interfaceName: "en0",
        diskDevice: "disk0s2",
        root: false,
        processes: [ProcessDemand(pid: 9, name: "worker", cpu: 80, gpu: 10, net: 0, score: 50, id: key.bytes)],
        directories: []
    )
}
