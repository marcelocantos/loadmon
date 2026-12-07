// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// The disk tree's daily trend (section 16.4): once a day, the bytes of every node of at least
/// `minBytes`, the `largest` largest nodes, and the `changed` nodes that changed most since the
/// previous day. `GET /v1/directories/trend` reads them back.
public enum DiskTrend {
    public static let minBytes: UInt64 = 1 << 30
    public static let largest = 500
    public static let changed = 100
    /// One day's rows at most, so the snapshot tables stay inside 100 KiB a day whatever the
    /// tree holds. Changed nodes are kept first, then the largest.
    public static let maxRows = 1_500
    public static let defaultDays = 90
    public static let maxDays = 3_650

    /// The day's rows. `changes` are net changes by directory since the previous snapshot.
    static func select(_ tree: DiskTree, changes: [String: Int64]) -> [(path: String, bytes: UInt64)] {
        var all: [(node: DiskTree.Node, bytes: UInt64)] = []
        tree.forEach { node, bytes in
            if bytes > 0 { all.append((node, bytes)) }
        }
        all.sort { $0.bytes == $1.bytes ? $0.node < $1.node : $0.bytes > $1.bytes }

        // A change counts at its directory and at every ancestor in the tree.
        var net: [String: Int64] = [:]
        for (path, delta) in changes {
            var current = path
            while tree.components(current) != nil {
                net[current, default: 0] += delta
                if current == tree.root { break }
                current = (current as NSString).deletingLastPathComponent
            }
        }
        let moved = net.filter { $0.value != 0 }
            .sorted { abs($0.value) == abs($1.value) ? $0.key < $1.key : abs($0.value) > abs($1.value) }
            .compactMap { tree.node(at: $0.key) }
            .prefix(changed)

        var chosen: [DiskTree.Node] = []
        var seen = Set<DiskTree.Node>()
        func take(_ node: DiskTree.Node) {
            guard chosen.count < maxRows, seen.insert(node).inserted else { return }
            chosen.append(node)
        }
        moved.forEach(take)
        for (rank, entry) in all.enumerated() {
            guard rank < largest || entry.bytes >= minBytes else { break }
            take(entry.node)
        }
        return chosen.map { (tree.path(of: $0), tree.bytes($0)) }
    }
}

extension Database {
    /// Stores one day's trend rows, replacing any already stored for that day.
    func saveTrend(day: Int64, rows: [(path: String, bytes: UInt64)]) throws {
        guard !rows.isEmpty else { return }
        writeLock.lock()
        defer { writeLock.unlock() }
        try writer.transaction {
            var ids: [String: Int64] = [:]
            for row in rows {
                var parent: Int64 = 0
                var prefix = ""
                for part in row.path.split(separator: "/") {
                    prefix += "/" + part
                    if let known = ids[prefix] {
                        parent = known
                        continue
                    }
                    var id = try writer.scalarInt("SELECT id FROM dir_path WHERE parent = ? AND name = ?",
                                                  [.integer(parent), .text(String(part))])
                    if id == nil {
                        id = try writer.scalarInt("INSERT INTO dir_path (parent, name) VALUES (?, ?) RETURNING id",
                                                  [.integer(parent), .text(String(part))])
                    }
                    guard let id else { throw SQLiteError.statement("dir_path insert returned no id", sql: "") }
                    ids[prefix] = id
                    parent = id
                }
                try writer.run(
                    """
                    INSERT INTO dir_day (day, path_id, bytes) VALUES (?, ?, ?)
                    ON CONFLICT (path_id, day) DO UPDATE SET bytes = excluded.bytes
                    """,
                    [.integer(day), .integer(parent), .int(row.bytes)]
                )
            }
        }
    }

    /// The latest day with trend rows.
    public func lastTrendDay() -> Int64? {
        var out: Int64?
        read { db in out = try db.scalarInt("SELECT max(day) FROM dir_day") }
        return out
    }

    /// The days stored for the nearest stored ancestor-or-self of `path`, from `since` on.
    func trend(path: String, since: Int64) -> (path: String, days: [(day: Int64, bytes: UInt64)])? {
        var out: (path: String, days: [(day: Int64, bytes: UInt64)])?
        read { db in
            var chain: [(path: String, id: Int64)] = []
            var parent: Int64 = 0
            var prefix = ""
            for part in path.split(separator: "/") {
                guard let id = try db.scalarInt("SELECT id FROM dir_path WHERE parent = ? AND name = ?",
                                                [.integer(parent), .text(String(part))]) else { break }
                prefix += "/" + part
                chain.append((prefix, id))
                parent = id
            }
            for link in chain.reversed() {
                guard try db.scalarInt("SELECT 1 FROM dir_day WHERE path_id = ? LIMIT 1", [.integer(link.id)]) != nil else {
                    continue
                }
                var days: [(day: Int64, bytes: UInt64)] = []
                try db.run("SELECT day, bytes FROM dir_day WHERE path_id = ? AND day >= ? ORDER BY day",
                           [.integer(link.id), .integer(since)]) { row in
                    days.append((row.int(0), UInt64(max(0, row.int(1)))))
                }
                out = (link.path, days)
                return
            }
        }
        return out
    }
}

extension Daemon {
    /// Stores a day of the disk tree's trend. Called on the tree's worker thread; the database
    /// serialises it with the fold writes.
    public func saveTrend(day: Int64, rows: [(path: String, bytes: UInt64)]) {
        do {
            try database.saveTrend(day: day, rows: rows)
            fputs("loadmon: disk trend stored for day \(day): \(rows.count) directories\n", stderr)
        } catch {
            fputs("loadmon: cannot store disk trend: \(error)\n", stderr)
        }
    }
}
