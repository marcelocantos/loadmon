// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

/// A single writer owns this store through the daemon's data-directory lease.
/// Each checkpoint is atomic and contains only new observations and hard links,
/// plus the small cursor needed to resume the depth-first walk.
struct CensusStore {
    struct Identity: Codable, Equatable {
        let root: String
        let volume: VolumeID
    }

    struct Snapshot: Codable {
        let identity: Identity
        let walkID: UUID
        let startedAt: Date
        let view: OccupancyView
    }

    private struct Checkpoint: Codable {
        let identity: Identity
        let walkID: UUID
        let startedAt: Date
        let cursor: VolumeWalk.Cursor
        let observations: [DirectoryObservation]
        let links: [ino_t]
    }

    struct Walk {
        var id = UUID()
        let startedAt: Date
        var progress: VolumeWalk.Progress
        var nextChunk = 0
        var savedObservations = 0
    }

    let directory: URL
    let identity: Identity

    private var snapshotURL: URL { directory.appendingPathComponent("snapshot.plist") }
    private var progressDirectory: URL { directory.appendingPathComponent("progress", isDirectory: true) }

    func loadSnapshot() throws -> Snapshot? {
        guard FileManager.default.fileExists(atPath: snapshotURL.path) else { return nil }
        let snapshot = try read(Snapshot.self, from: snapshotURL)
        return snapshot.identity == identity && snapshot.view.measuredAt != nil && snapshot.view.tree != nil ? snapshot : nil
    }

    func loadWalk(completed: UUID?) throws -> Walk? {
        guard FileManager.default.fileExists(atPath: progressDirectory.path) else { return nil }
        let numbers = try FileManager.default.contentsOfDirectory(atPath: progressDirectory.path)
            .compactMap { name in name.hasSuffix(".plist") ? Int(name.dropLast(".plist".count)) : nil }
            .sorted()
        guard let last = numbers.last else { return nil }
        let latest = try read(Checkpoint.self, from: chunkURL(last))
        guard latest.identity == identity, latest.walkID != completed else { return nil }
        var walk = Walk(id: latest.walkID, startedAt: latest.startedAt, progress: VolumeWalk.Progress(root: identity.root))
        for (index, number) in numbers.enumerated() {
            guard index == number else { return nil }
            let chunk = number == last ? latest : try read(Checkpoint.self, from: chunkURL(number))
            guard chunk.identity == identity, chunk.walkID == walk.id else { return nil }
            walk.progress.observations.append(contentsOf: chunk.observations)
            walk.progress.countedLinks.formUnion(chunk.links)
        }
        walk.progress.cursor = latest.cursor
        walk.nextChunk = numbers.count
        walk.savedObservations = walk.progress.observations.count
        walk.progress.sealed = walk.savedObservations
        return walk
    }

    func checkpoint(_ walk: inout Walk) throws {
        var cursor = walk.progress.cursor
        for index in cursor.stack.indices {
            if let entries = cursor.stack[index].entries {
                cursor.stack[index].entries = Array(entries.dropFirst(cursor.stack[index].next))
                cursor.stack[index].next = 0
            }
        }
        let chunk = Checkpoint(identity: identity, walkID: walk.id, startedAt: walk.startedAt, cursor: cursor,
                               observations: Array(walk.progress.observations.dropFirst(walk.savedObservations)),
                               links: walk.progress.newLinks)
        try write(chunk, to: chunkURL(walk.nextChunk))
        walk.nextChunk += 1
        walk.savedObservations = walk.progress.observations.count
        walk.progress.sealed = walk.savedObservations
        walk.progress.newLinks.removeAll(keepingCapacity: true)
    }

    func saveSnapshot(_ view: OccupancyView, walkID: UUID, startedAt: Date) throws {
        try write(Snapshot(identity: identity, walkID: walkID, startedAt: startedAt, view: view), to: snapshotURL)
        try clearProgress()
    }

    func clearProgress() throws {
        if FileManager.default.fileExists(atPath: progressDirectory.path) {
            try FileManager.default.removeItem(at: progressDirectory)
        }
    }

    private func chunkURL(_ index: Int) -> URL {
        progressDirectory.appendingPathComponent("\(index).plist")
    }

    private func read<T: Decodable>(_ type: T.Type, from url: URL) throws -> T {
        try PropertyListDecoder().decode(type, from: Data(contentsOf: url))
    }

    private func write<T: Encodable>(_ value: T, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try encoder.encode(value).write(to: url, options: .atomic)
    }
}
