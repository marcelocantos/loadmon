// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
@testable import LoadmonDaemonKit
import LoadmonKit
import Testing

private func scratch() throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("loadmon-test-alert-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

private func writeExecutable(_ dir: URL, _ body: String) throws -> String {
    let path = dir.appendingPathComponent("sen").path
    try body.write(toFile: path, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
    return path
}

private func jsonObject(_ reply: APIReply) throws -> [String: Any] {
    try #require(try JSONSerialization.jsonObject(with: reply.body) as? [String: Any])
}

private func text(_ value: Any?) -> String? { value as? String }

private func pagingNull(_ object: [String: Any]) -> Bool { object["paging"] is NSNull }

/// A receiver that records its argv and, only when `--ack` is present, prints a receipt.
private func acknowledgingSen(log: String, paging: String) -> String {
    """
    #!/bin/sh
    printf '%s\\n' "$*" >> '\(log)'
    id=
    prev=
    ack=0
    for a in "$@"; do
      if [ "$prev" = "--id" ]; then id=$a; fi
      if [ "$a" = "--ack" ]; then ack=1; fi
      prev=$a
    done
    if [ "$ack" != 1 ]; then
      printf '%s\\n' WOULD_PAGE >> '\(log)'
      exit 1
    fi
    printf '%s\\n' '{"receipt":"acknowledged","kind":"test.alert","id":"'"$id"'","paging":\(paging)}'
    """
}

@Test func aQuietReceiverIsAcknowledgedWithoutTheLiveHintShape() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("log").path
    let sen = try writeExecutable(dir, acknowledgingSen(log: log, paging: "false"))
    let reply = TestAlert.reply(body: Data("{}".utf8), senPath: sen, home: dir.path, id: "test-quiet")
    let object = try jsonObject(reply)
    #expect(reply.status == 200)
    #expect((object["ok"] as? Bool) == true)
    #expect(text(object["outcome"]) == "handed_off")
    #expect(text(object["handoff"]) == "accepted")
    #expect(text(object["receipt"]) == "acknowledged")
    #expect((object["paging"] as? Bool) == false)
    #expect((object["incident_opened"] as? Bool) == false)
    #expect(text(object["kind"]) == "test.alert")
    #expect(object["failure"] is NSNull)
    #expect(text(object["note"])?.contains("Blurter") == true)
    #expect(text(object["note"])?.contains("unknown") == true)
    let line = try String(contentsOfFile: log, encoding: .utf8).trimmingCharacters(in: .newlines)
    #expect(line == "event --source loadmon --kind test.alert --id test-quiet --ack")
    #expect(!line.contains("WOULD_PAGE"))
    #expect(!line.contains("incident.opened"))
}

@Test func exitZeroWithoutAReceiptIsUnknownNotDelivery() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("log").path
    let sen = try writeExecutable(dir, """
    #!/bin/sh
    printf '%s\\n' "$*" >> '\(log)'
    exit 0
    """)
    let reply = TestAlert.reply(body: Data("{}".utf8), senPath: sen, home: dir.path, id: "test-unknown")
    let object = try jsonObject(reply)
    #expect((object["ok"] as? Bool) == false)
    #expect(text(object["outcome"]) == "unknown")
    #expect(text(object["handoff"]) == "accepted")
    #expect(text(object["receipt"]) == "unknown")
    #expect(pagingNull(object))
    #expect(text(object["failure"])?.contains("not a receipt") == true || text(object["failure"])?.contains("without a receipt") == true)
    #expect(text(object["failure"])?.contains("Blurter") == true || text(object["failure"])?.contains("blurter") == true)
    let junk = try writeExecutable(dir, """
    #!/bin/sh
    printf '%s\\n' '{"receipt":"acknowledged","kind":"test.alert","id":"test-unknown","paging":false} trailing'
    exit 0
    """)
    let junked = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: junk, home: dir.path, id: "test-unknown"))
    #expect(text(junked["outcome"]) == "unknown")
    let numbered = try writeExecutable(dir, """
    #!/bin/sh
    printf '%s\\n' '{"receipt":"acknowledged","kind":"test.alert","id":"test-unknown","paging":0}'
    exit 0
    """)
    let notABool = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: numbered, home: dir.path, id: "test-unknown"))
    #expect(text(notABool["receipt"]) == "unknown")
    #expect(pagingNull(notABool))
    #expect((notABool["ok"] as? Bool) == false)

    let mismatches = [
        #"{"receipt":"acknowledged","kind":"test.alert","id":"other","paging":false}"#,
        #"{"receipt":"acknowledged","kind":"incident.opened","id":"test-unknown","paging":false}"#,
        #"{"receipt":"seen","kind":"test.alert","id":"test-unknown","paging":false}"#,
        #"{"receipt":"acknowledged","kind":"test.alert","id":"test-unknown","paging":"false"}"#,
    ]
    for line in mismatches {
        let sen = try writeExecutable(dir, """
        #!/bin/sh
        printf '%s\\n' '\(line)'
        exit 0
        """)
        let object = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: sen, home: dir.path, id: "test-unknown"))
        #expect(text(object["outcome"]) == "unknown")
        #expect(text(object["receipt"]) == "unknown")
        #expect(pagingNull(object))
    }
}

@Test func aReceiverThatReportsPagingIsAFailure() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("log").path
    let sen = try writeExecutable(dir, acknowledgingSen(log: log, paging: "true"))
    let object = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: sen, home: dir.path, id: "test-page"))
    #expect((object["ok"] as? Bool) == false)
    #expect(text(object["outcome"]) == "failed")
    #expect(text(object["handoff"]) == "accepted")
    #expect(text(object["receipt"]) == "acknowledged")
    #expect((object["paging"] as? Bool) == true)
    #expect(text(object["failure"])?.contains("paging is true") == true)
}

@Test func aUsageRefusalSendsNothingAMissingSenIsNamedAndRootDoesNotRun() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("log").path
    let sen = try writeExecutable(dir, """
    #!/bin/sh
    printf '%s\\n' "$*" >> '\(log)'
    case "$*" in
      *" --ack")
        echo 'usage: sen event --source SOURCE --kind KIND [--id ID]' >&2
        exit 2
        ;;
    esac
    printf '%s\\n' WOULD_PAGE >> '\(log)'
    exit 0
    """)
    let refused = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: sen, home: dir.path, id: "test-refuse"))
    #expect((refused["ok"] as? Bool) == false)
    #expect(text(refused["outcome"]) == "failed")
    #expect(text(refused["handoff"]) == "rejected")
    #expect(text(refused["receipt"]) == "not_applicable")
    #expect(pagingNull(refused))
    #expect(text(refused["failure"])?.contains("exited 2") == true)
    #expect(text(refused["failure"])?.contains("nothing was sent") == true)
    let recorded = try String(contentsOfFile: log, encoding: .utf8)
    #expect(recorded.contains("--ack"))
    #expect(!recorded.contains("WOULD_PAGE"))

    let missing = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: dir.appendingPathComponent("absent").path, home: dir.path))
    #expect(text(missing["handoff"]) == "not_sent")
    #expect(text(missing["outcome"]) == "failed")
    #expect(text(missing["failure"])?.contains("not executable") == true)
    #expect((missing["argv"] as? [String])?.isEmpty == true)

    let empty = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: "", home: dir.path))
    #expect(text(empty["failure"])?.contains("sen_path is empty") == true)
    #expect(text(empty["handoff"]) == "not_sent")

    let rooted = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: sen, home: dir.path, uid: 0))
    #expect(text(rooted["handoff"]) == "not_sent")
    #expect(text(rooted["failure"])?.contains("root") == true)
    let afterRoot = try String(contentsOfFile: log, encoding: .utf8)
    #expect(afterRoot == recorded)

    let directory = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: dir.path, home: dir.path))
    #expect(text(directory["handoff"]) == "not_sent")
    #expect(text(directory["failure"])?.contains("directory") == true)
    #expect((directory["argv"] as? [String])?.isEmpty == true)

    let broken = dir.appendingPathComponent("not-a-program")
    try Data("not a binary\n".utf8).write(to: broken)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: broken.path)
    let launch = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: broken.path, home: dir.path))
    #expect(text(launch["handoff"]) == "not_sent")
    #expect(text(launch["failure"])?.contains("could not be started") == true)
    #expect(text(launch["failure"])?.contains("exited -1") != true)
    #expect(pagingNull(launch))
}

@Test func aTimedOutSenIsStoppedAndABadBodyDoesNotRun() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("log").path
    let sen = try writeExecutable(dir, """
    #!/bin/sh
    printf '%s\\n' started >> '\(log)'
    sleep 30
    """)
    let slow = try jsonObject(TestAlert.reply(body: Data("{}".utf8), senPath: sen, home: dir.path, timeout: 0.4))
    #expect(text(slow["handoff"]) == "timed_out")
    #expect(text(slow["outcome"]) == "failed")
    #expect(text(slow["receipt"]) == "not_applicable")
    #expect(pagingNull(slow))
    #expect((slow["ok"] as? Bool) == false)

    let marker = dir.appendingPathComponent("ran").path
    let chatty = try writeExecutable(dir, """
    #!/bin/sh
    printf '%s\\n' ran >> '\(marker)'
    """)
    let bad = TestAlert.reply(body: Data(#"{"severity":"critical"}"#.utf8), senPath: chatty, home: dir.path)
    #expect(bad.status == 400)
    #expect(try jsonObject(bad)["error"] as? String == "body must be an empty JSON object; a test alert has no severity, rule or incident")
    #expect(!FileManager.default.fileExists(atPath: marker))
    let emptyBody = TestAlert.reply(body: Data(), senPath: chatty, home: dir.path)
    #expect(emptyBody.status == 400)
    #expect(!FileManager.default.fileExists(atPath: marker))
}

@Test func theSetupRouteHandsOffThroughTheDaemonAndLeavesIncidentsAndConfigAlone() async throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let log = dir.appendingPathComponent("log").path
    let sen = try writeExecutable(dir, acknowledgingSen(log: log, paging: "false"))
    let configURL = dir.appendingPathComponent("config.json")
    try #"{"sen_path":"\#(sen)"}"#.write(to: configURL, atomically: true, encoding: .utf8)
    let configBefore = try Data(contentsOf: configURL)
    let daemon = try Daemon(options: DaemonOptions(dataDirectory: dir.path, home: dir.path, development: true))
    defer { daemon.stop() }
    let api = DaemonAPI(daemon: daemon, disk: { nil })
    let incidentsBefore = api.reply(method: "GET", target: "/v1/incidents").body
    let healthBefore = try jsonObject(api.reply(method: "GET", target: "/v1/health"))
    let server = LoadmonServer(request: { api.reply($0) })
    let port = try server.start(host: "127.0.0.1", port: 0)
    defer { server.stop() }

    let session = URLSession(configuration: .ephemeral)
    func exchange(_ method: String, _ path: String, _ body: String?, _ headers: [String: String]) async throws -> (Int, String, String?) {
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
        request.httpMethod = method
        if let body { request.httpBody = Data(body.utf8) }
        for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
        let (data, response) = try await session.data(for: request)
        let http = try #require(response as? HTTPURLResponse)
        return (http.statusCode, String(decoding: data, as: UTF8.self), http.value(forHTTPHeaderField: "Allow"))
    }
    let headers = ["Content-Type": "application/json", "X-Loadmon": "1"]

    let blocked = try await exchange("POST", "/v1/test-alert", "{}", ["Content-Type": "application/json"])
    #expect(blocked.0 == 403)
    #expect(!FileManager.default.fileExists(atPath: log))

    let queried = try await exchange("POST", "/v1/test-alert?severity=critical", "{}", headers)
    #expect(queried.0 == 400)
    #expect(!FileManager.default.fileExists(atPath: log))

    let bareQuery = try await exchange("POST", "/v1/test-alert?", "{}", headers)
    #expect(bareQuery.0 == 400)
    #expect(!FileManager.default.fileExists(atPath: log))

    let get = try await exchange("GET", "/v1/test-alert", nil, [:])
    #expect(get.0 == 405)
    #expect(get.2 == "POST")

    let posted = try await exchange("POST", "/v1/test-alert", "{}", headers)
    #expect(posted.0 == 200)
    let object = try #require(try JSONSerialization.jsonObject(with: Data(posted.1.utf8)) as? [String: Any])
    #expect((object["ok"] as? Bool) == true)
    #expect(text(object["outcome"]) == "handed_off")
    #expect(text(object["receipt"]) == "acknowledged")
    #expect((object["incident_opened"] as? Bool) == false)
    let id = try #require(text(object["id"]))
    let line = try String(contentsOfFile: log, encoding: .utf8).trimmingCharacters(in: .newlines)
    #expect(line == "event --source loadmon --kind test.alert --id \(id) --ack")

    let shaped = try await exchange("POST", "/v1/test-alert", #"{"severity":"critical"}"#, headers)
    #expect(shaped.0 == 400)
    let calls = try String(contentsOfFile: log, encoding: .utf8).split(separator: "\n")
    #expect(calls.count == 1)

    #expect(api.reply(method: "GET", target: "/v1/incidents").body == incidentsBefore)
    #expect(try Data(contentsOf: configURL) == configBefore)
    let healthAfter = try jsonObject(api.reply(method: "GET", target: "/v1/health"))
    #expect(healthAfter["sentinel_hints"] as? NSDictionary == healthBefore["sentinel_hints"] as? NSDictionary)
    #expect(healthAfter["incidents_open"] as? NSNumber == healthBefore["incidents_open"] as? NSNumber)

    let catalog = try jsonObject(api.reply(method: "GET", target: "/v1"))
    let routes = try #require(catalog["routes"] as? [String])
    #expect(routes.contains("POST /v1/test-alert"))
}

@Test func anEditedConfigIsUsedOnTheNextTestAlertAndABadConfigDoesNotRun() throws {
    let dir = try scratch()
    defer { try? FileManager.default.removeItem(at: dir) }
    let logA = dir.appendingPathComponent("a.log").path
    let logB = dir.appendingPathComponent("b.log").path
    let senA = dir.appendingPathComponent("sen-a").path
    let senB = dir.appendingPathComponent("sen-b").path
    try acknowledgingSen(log: logA, paging: "false").write(toFile: senA, atomically: true, encoding: .utf8)
    try acknowledgingSen(log: logB, paging: "false").write(toFile: senB, atomically: true, encoding: .utf8)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: senA)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: senB)
    let configURL = dir.appendingPathComponent("config.json")
    var bump = 0.0
    func publish(_ json: String) throws {
        bump += 10
        try json.write(to: configURL, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.modificationDate: Date().addingTimeInterval(bump)], ofItemAtPath: configURL.path)
    }
    try publish(#"{"sen_path":"\#(senA)"}"#)
    let daemon = try Daemon(options: DaemonOptions(dataDirectory: dir.path, home: dir.path, development: true))
    defer { daemon.stop() }
    let api = DaemonAPI(daemon: daemon, disk: { nil })

    let first = try jsonObject(api.reply(method: "POST", target: "/v1/test-alert", body: Data("{}".utf8)))
    #expect(text(first["outcome"]) == "handed_off")
    #expect(text(first["sen_path"]) == senA)
    #expect(try String(contentsOfFile: logA, encoding: .utf8).contains("--ack"))
    #expect(!FileManager.default.fileExists(atPath: logB))

    try publish(#"{"sen_path":"\#(senB)"}"#)
    let second = try jsonObject(api.reply(method: "POST", target: "/v1/test-alert", body: Data("{}".utf8)))
    #expect(text(second["outcome"]) == "handed_off")
    #expect(text(second["sen_path"]) == senB)
    #expect(try String(contentsOfFile: logA, encoding: .utf8).split(separator: "\n").count == 1)
    #expect(try String(contentsOfFile: logB, encoding: .utf8).contains("--ack"))

    try publish(#"{"sen_path":1}"#)
    let broken = try jsonObject(api.reply(method: "POST", target: "/v1/test-alert", body: Data("{}".utf8)))
    #expect(text(broken["outcome"]) == "failed")
    #expect(text(broken["handoff"]) == "not_sent")
    #expect(text(broken["failure"])?.contains("config.json") == true)
    #expect(pagingNull(broken))
    #expect((broken["argv"] as? [String])?.isEmpty == true)
    #expect(try String(contentsOfFile: logB, encoding: .utf8).split(separator: "\n").count == 1)
}
