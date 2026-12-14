// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit
import Testing

private struct ToolResult {
    var status: Int32
    var stdout: String
    var stderr: String
}

private func tool(_ name: String) throws -> String {
    for bundle in Bundle.allBundles where bundle.bundlePath.hasSuffix(".xctest") {
        let candidate = bundle.bundleURL.deletingLastPathComponent().appendingPathComponent(name).path
        if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
    }
    let repo = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    for relative in [".build/debug/\(name)", ".build/out/Products/Debug/\(name)"] {
        let path = repo.appendingPathComponent(relative).path
        if FileManager.default.isExecutableFile(atPath: path) { return path }
    }
    Issue.record("\(name) was not built next to the tests")
    return ""
}

private func runTool(_ path: String, _ args: [String]) throws -> ToolResult {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: path)
    process.arguments = args
    let out = Pipe()
    let err = Pipe()
    process.standardOutput = out
    process.standardError = err
    try process.run()
    process.waitUntilExit()
    return ToolResult(status: process.terminationStatus,
                       stdout: String(decoding: out.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self),
                       stderr: String(decoding: err.fileHandleForReading.readDataToEndOfFile(), as: UTF8.self))
}

private func report(status: Int = 200, _ fields: [String: Any]) -> APIReply {
    let data = (try? JSONSerialization.data(withJSONObject: fields, options: [.sortedKeys])) ?? Data()
    return APIReply(status: status, contentType: "application/json; charset=utf-8", body: data + Data([0x0A]))
}

private func withServer(_ reply: APIReply, _ body: (UInt16) throws -> Void) throws {
    let server = LoadmonServer(request: { _ in reply })
    let port = try server.start(host: "127.0.0.1", port: 0)
    defer { server.stop() }
    try body(port)
}

@Test func loadmonctlTestAlertCoversExitsHelpAndHost() throws {
    let ctl = try tool("loadmonctl")
    try #require(!ctl.isEmpty)

    let help = try runTool(ctl, ["--help"])
    #expect(help.status == 0)
    #expect(help.stdout.contains("Blurter is not verified"))
    #expect(help.stdout.contains("how to read a test alert"))
    let commandHelp = try runTool(ctl, ["test-alert", "--help"])
    #expect(commandHelp.status == 0)
    #expect(commandHelp.stdout.contains("Blurter is not verified"))
    let agent = try runTool(ctl, ["--help-agent"])
    #expect(agent.status == 0)
    #expect(agent.stdout.contains("Blurter"))
    #expect(agent.stdout.contains("paging is unknown"))

    let host = try runTool(ctl, ["--host", "nope", "test-alert"])
    #expect(host.status == 64)
    #expect(host.stderr.contains("does not take --host"))
    let extra = try runTool(ctl, ["test-alert", "now"])
    #expect(extra.status == 64)

    let quiet: [String: Any] = [
        "ok": true, "outcome": "handed_off", "handoff": "accepted", "receipt": "acknowledged",
        "paging": false, "incident_opened": false, "failure": NSNull(), "id": "test-cli",
        "note": "Blurter is not checked.",
    ]
    try withServer(report(quiet)) { port in
        let plain = try runTool(ctl, ["--addr", "127.0.0.1:\(port)", "test-alert"])
        #expect(plain.status == 0)
        #expect(plain.stdout.contains("outcome: handed_off"))
        #expect(plain.stdout.contains("paging: false"))
        let json = try runTool(ctl, ["--addr", "127.0.0.1:\(port)", "--json", "test-alert"])
        #expect(json.status == 0)
        #expect(json.stdout.hasSuffix("\n"))
        #expect(!json.stdout.hasSuffix("\n\n"))
        let object = try #require(try JSONSerialization.jsonObject(with: Data(json.stdout.utf8)) as? [String: Any])
        #expect((object["ok"] as? Bool) == true)
    }

    let unknown: [String: Any] = [
        "ok": false, "outcome": "unknown", "handoff": "accepted", "receipt": "unknown",
        "paging": NSNull(), "incident_opened": false, "failure": "no receipt", "id": "test-cli",
        "note": "Blurter is not checked.",
    ]
    try withServer(report(unknown)) { port in
        let result = try runTool(ctl, ["--addr", "127.0.0.1:\(port)", "test-alert"])
        #expect(result.status == 3)
        #expect(result.stdout.contains("outcome: unknown"))
        #expect(result.stdout.contains("paging: unknown"))
    }

    let paged: [String: Any] = [
        "ok": false, "outcome": "failed", "handoff": "accepted", "receipt": "acknowledged",
        "paging": true, "incident_opened": false, "failure": "paging is true", "id": "test-cli",
        "note": "Blurter is not checked.",
    ]
    try withServer(report(paged)) { port in
        let result = try runTool(ctl, ["--addr", "127.0.0.1:\(port)", "test-alert"])
        #expect(result.status == 1)
        #expect(result.stdout.contains("outcome: failed"))
        #expect(result.stdout.contains("receipt: acknowledged"))
        #expect(result.stdout.contains("paging: true"))
    }

    let failed: [String: Any] = [
        "ok": false, "outcome": "failed", "handoff": "rejected", "receipt": "not_applicable",
        "paging": NSNull(), "incident_opened": false, "failure": "sen exited 2", "id": "test-cli",
        "note": "Blurter is not checked.",
    ]
    try withServer(report(failed)) { port in
        let result = try runTool(ctl, ["--addr", "127.0.0.1:\(port)", "test-alert"])
        #expect(result.status == 1)
        #expect(result.stdout.contains("paging: unknown"))
        #expect(result.stdout.contains("sen exited 2"))
    }

    try withServer(report(status: 500, ["error": "broken"])) { port in
        let result = try runTool(ctl, ["--addr", "127.0.0.1:\(port)", "test-alert"])
        #expect(result.status == 1)
        #expect(result.stderr.contains("500"))
    }

    let unreachable = try runTool(ctl, ["--addr", "127.0.0.1:1", "test-alert"])
    #expect(unreachable.status == 4)
}
