// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing
@testable import LoadmonDaemonKit

@Test func dockerStatsKeepsCountersAndNormalizesCPUAndMemory() throws {
    let data = Data("""
    {
      "cpu_stats":{"cpu_usage":{"total_usage":900},"system_cpu_usage":1800,"online_cpus":4},
      "precpu_stats":{"cpu_usage":{"total_usage":500},"system_cpu_usage":1000},
      "memory_stats":{"usage":800,"limit":1000,"stats":{"inactive_file":100}},
      "networks":{"eth0":{"rx_bytes":18,"tx_bytes":24},"eth1":{"rx_bytes":61,"tx_bytes":29}},
      "blkio_stats":{"io_service_bytes_recursive":[{"op":"Read","value":10},{"op":"write","value":12},{"op":"read","value":14}]},
      "pids_stats":{"current":3}
    }
    """.utf8)
    let stats = try #require(DockerContainers.stats(data))
    #expect(stats["cpu_cores"] as? Double == 2)
    #expect(stats["cpu_total_ns"] as? UInt64 == 900)
    #expect(stats["memory_bytes"] as? UInt64 == 700)
    #expect(stats["memory_limit_bytes"] as? UInt64 == 1000)
    #expect(stats["network_rx_bytes"] as? UInt64 == 79)
    #expect(stats["network_tx_bytes"] as? UInt64 == 53)
    #expect(stats["block_read_bytes"] as? UInt64 == 24)
    #expect(stats["block_write_bytes"] as? UInt64 == 12)
    #expect(stats["pids"] as? UInt64 == 3)
}

@Test func dockerCPUTransfersOnlyOverlappingMeasuredRuntimeCPU() throws {
    var history = DockerCPUHistory()
    let runtime = "app:OrbStack"
    history.record([.init(id: "a", name: "build", time: 10, ns: 0)], listed: ["a"], runtime: runtime, now: 10)
    history.record([], listed: ["a"], runtime: runtime, now: 15)
    history.record([.init(id: "a", name: "build", time: 20, ns: 5_000_000_000)], listed: ["a"], runtime: runtime, now: 20)
    history.record([.init(id: "a", name: "build", time: 30, ns: 0)], listed: ["a"], runtime: runtime, now: 30)
    let host = WorkloadLoad(key: runtime, kind: "app", title: "OrbStack", cores: 1, memBytes: 100)
    let split = history.attribute([host], since: 15, until: 35)
    #expect(split.first?.cores == 0.875)
    #expect(split.first?.memBytes == 100)
    #expect(split.last?.key == "container:a")
    #expect(split.last?.cores == 0.125)

    var smallerHost = host
    smallerHost.cores = 0.25
    let capped = history.attribute([smallerHost], since: 10, until: 20)
    #expect(capped.first?.cores == 0)
    #expect(capped.last?.cores == 0.25)
    #expect(history.attribute([], since: 10, until: 20).isEmpty)
}

@Test func dockerStatsKeepsUnavailableMetricsDistinctFromMeasuredZero() throws {
    let data = Data("""
    {"cpu_stats":{"cpu_usage":{"total_usage":10},"system_cpu_usage":200,"online_cpus":4},
     "precpu_stats":{"cpu_usage":{"total_usage":20},"system_cpu_usage":100},
     "pids_stats":{"current":0}}
    """.utf8)
    let stats = try #require(DockerContainers.stats(data))
    for key in ["cpu_cores", "memory_bytes", "memory_limit_bytes", "network_rx_bytes",
                "network_tx_bytes", "block_read_bytes", "block_write_bytes"] {
        #expect(stats[key] is NSNull)
    }
    #expect(stats["pids"] as? UInt64 == 0)
}

@Test func dockerSnapshotReportsUnavailableWithoutAnEngine() {
    let snapshot = DockerContainers(home: NSHomeDirectory(), sockets: []).snapshot()
    #expect(snapshot["available"] as? Bool == false)
    #expect((snapshot["containers"] as? [[String: Any]])?.isEmpty == true)
}
