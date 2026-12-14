// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import LoadmonKit

/// A setup probe of the configured Sentinel binary (🎯T78).
///
/// Live hints stay in `SentinelEvents`: fire-and-forget, kind and id only, no
/// acknowledgement. This probe is a different argv on purpose. It adds `--ack`
/// and kind `test.alert`, waits for that one process, and treats a receipt as
/// real only when sen prints one for this id with `paging` false. The sen
/// installed today exits 2 on a trailing `--ack` before it opens the event
/// socket, so the probe does not wake a check. Exit 0 without that receipt is
/// unknown, never delivery. Blurter is never claimed from this reply.
public enum TestAlert {
    public static let kind = "test.alert"
    public static let timeoutSeconds = 2.0
    /// Present on every report. HTTP 200 means the report exists; `ok` is the result.
    public static let note = "Handoff is this sen process's exit status. Receipt is acknowledged only when sen prints one JSON object for this id with receipt acknowledged, kind test.alert and paging false. Exit 0 without that object is unknown, not a receipt. Blurter, owner notifications and Sentinel actions are not checked. This call does not open an incident or change a threshold. sen is run as configured and must not drop --ack. HTTP 200 means this report was produced."

    public static func makeID() -> String {
        "test-" + UUID().uuidString.lowercased()
    }

    /// `body` must be an empty JSON object. Anything else is refused before sen runs.
    public static func reply(body: Data, senPath: String, home: String, id: String = makeID(),
                              timeout: Double = timeoutSeconds, uid: uid_t = getuid()) -> APIReply {
        if let refusal = refusedBody(body) {
            return LoadmonAPI.badRequest(refusal)
        }
        return LoadmonAPI.jsonOK(run(senPath: senPath, home: home, id: id, timeout: timeout, uid: uid))
    }

    static func refusedBody(_ body: Data) -> String? {
        guard !body.isEmpty, let value = try? JSONSerialization.jsonObject(with: body) else {
            return "body must be an empty JSON object"
        }
        guard let fields = value as? [String: Any], fields.isEmpty else {
            return "body must be an empty JSON object; a test alert has no severity, rule or incident"
        }
        return nil
    }

    private static func run(senPath: String, home: String, id: String, timeout: Double, uid: uid_t) -> [String: Any] {
        var handoff = "not_sent"
        var receipt = "not_applicable"
        var paging = false
        var outcome = "failed"
        var failure: String? = nil
        var stdout = ""
        var stderr = ""
        var argv: [String] = []

        let blocked = !validID(id) ? "the test id \(id) is not safe to pass to sen" : nil
        if let blocked {
            failure = blocked
        } else if senPath.isEmpty {
            failure = "sen_path is empty, so nothing was sent. Set sen_path in the data directory's config.json to the sen binary, then run loadmonctl test-alert again."
        } else if uid == 0 {
            failure = "refusing to run sen as root. Start the daemon as the user who owns sen."
        } else if !FileManager.default.isExecutableFile(atPath: senPath) {
            failure = "sen_path \(senPath) is missing or not executable. Point config.json sen_path at sen and run loadmonctl test-alert again."
        } else {
            argv = [senPath, "event", "--source", "loadmon", "--kind", kind, "--id", id, "--ack"]
            let result = CommandRunner.run(argv, stdin: nil, timeout: timeout, home: home)
            stdout = clip(result.stdout)
            stderr = clip(result.stderr)
            if result.timedOut {
                handoff = "timed_out"
                failure = "sen did not finish within \(timeout) seconds and was stopped. There is no receipt. Blurter was not checked."
            } else if result.status == 0 {
                handoff = "accepted"
                switch classify(result.stdout, id: id) {
                case let .acknowledged(didPage):
                    paging = didPage
                    receipt = "acknowledged"
                    if didPage {
                        failure = "sen's receipt says paging is true. This was not a quiet test. Do not treat it as a setup success. Blurter was not checked."
                    } else {
                        outcome = "handed_off"
                    }
                case let .unknown(why):
                    receipt = "unknown"
                    outcome = "unknown"
                    failure = why
                }
            } else {
                handoff = "rejected"
                if result.status == 2 {
                    failure = "sen exited 2, so the hint was not accepted. The sen installed today prints its usage and exits 2 when it sees --ack, and it does that before opening Sentinel's socket, so nothing was sent and no check was woken. stderr: \(stderr)"
                } else {
                    failure = "sen exited \(result.status). stderr: \(stderr.isEmpty ? "(empty)" : stderr)"
                }
            }
        }

        return [
            "test": true,
            "ok": outcome == "handed_off",
            "kind": kind,
            "id": id,
            "sen_path": senPath,
            "argv": argv,
            "handoff": handoff,
            "receipt": receipt,
            "paging": paging,
            "incident_opened": false,
            "outcome": outcome,
            "failure": failure.map { $0 as Any } ?? NSNull(),
            "stdout": stdout,
            "stderr": stderr,
            "note": note,
        ]
    }

    private enum Receipt {
        case acknowledged(Bool)
        case unknown(String)
    }

    /// The whole stdout, aside from surrounding whitespace, must be the one object.
    private static func classify(_ stdout: String, id: String) -> Receipt {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return .unknown("sen exited 0 without a receipt for this test alert. That is handoff only. Downstream delivery, including blurter, is not verified.")
        }
        guard let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let paging = jsonBool(object["paging"]),
              object["receipt"] as? String == "acknowledged",
              object["kind"] as? String == kind,
              object["id"] as? String == id
        else {
            return .unknown("sen exited 0 but its stdout is not a receipt for this test alert. A receipt is one JSON object with receipt acknowledged, kind test.alert, this id, and paging true or false. Downstream delivery is not verified.")
        }
        return .acknowledged(paging)
    }

    /// JSON `true` and `false` only. A number must not count, or `0` would look quiet.
    private static func jsonBool(_ value: Any?) -> Bool? {
        guard let number = value as? NSNumber else { return nil }
        guard CFGetTypeID(number) == CFBooleanGetTypeID() else { return nil }
        return number.boolValue
    }

    private static func validID(_ id: String) -> Bool {
        guard (2...64).contains(id.count), let first = id.unicodeScalars.first, CharacterSet.alphanumerics.contains(first) else {
            return false
        }
        let allowed = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._:-")
        return id.unicodeScalars.allSatisfy { allowed.contains($0) }
    }

    private static func clip(_ text: String) -> String {
        let kept = text.unicodeScalars.filter { scalar in
            scalar == "\n" || scalar == "\t" || !CharacterSet.controlCharacters.contains(scalar)
        }
        var out = String(String.UnicodeScalarView(kept))
        if out.count > 500 { out = String(out.prefix(500)) }
        return out
    }
}

extension DaemonAPI {
    func testAlert(body: Data) -> APIReply {
        TestAlert.reply(body: body, senPath: daemon.configFile.config.senPath, home: daemon.options.home)
    }
}
