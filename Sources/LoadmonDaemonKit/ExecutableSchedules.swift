// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation

/// On-demand observations. A nominal calendar match is never proof a job will run.
struct ExecutableSchedules {
    static let maxMinutes = 24 * 60
    private static let maxPlists = 256
    private static let maxCronLines = 256
    private static let maxSourceBytes = 64 * 1024
    private static let maxMatches = 32

    struct Entry {
        var executable: String
        var canonical: String?
        var source: String
        var id: String
        var trigger: String
        var loaded: Bool?
        var calendars: [Pattern]
    }

    struct Pattern {
        var fields: [Set<Int>]
        var eitherDay: Bool = false

        func matches(_ parts: [Int]) -> Bool {
            for field in [0, 1, 3] where !fields[field].contains(parts[field]) { return false }
            let monthDay = fields[2].contains(parts[2])
            let weekDay = fields[4].contains(parts[4])
            return eitherDay ? monthDay || weekDay : monthDay && weekDay
        }
    }

    static let calendarBounds = [0...59, 0...23, 1...31, 1...12, 0...6]
    private var entries: [Entry] = []
    private var launchdState = "available"
    private var cronState = "unavailable"
    private var unreadablePlists = 0
    private var ambiguousMappings = 0
    private var minutes: [(time: Double, parts: [Int])] = []
    private let zone: TimeZone
    private let clockTransition: Bool
    private let windowEnd: Double

    init(home: String, loadedLabels: Set<String>?, now: Double, horizon: Int) {
        var calendar = Calendar(identifier: .gregorian)
        zone = .current
        calendar.timeZone = zone
        let end = now + Double(horizon * 60)
        windowEnd = end
        clockTransition = zone.nextDaylightSavingTimeTransition(after: Date(timeIntervalSince1970: now))
            .map { $0.timeIntervalSince1970 <= end } ?? false
        let first = (floor(now / 60) + 1) * 60
        for offset in 0..<horizon {
            let time = first + Double(offset * 60)
            let components = calendar.dateComponents([.minute, .hour, .day, .month, .weekday],
                                                      from: Date(timeIntervalSince1970: time))
            if let minute = components.minute, let hour = components.hour, let day = components.day,
               let month = components.month, let weekday = components.weekday {
                minutes.append((time, [minute, hour, day, month, weekday - 1]))
            }
        }
        scanAgents(home: home, loadedLabels: loadedLabels)
        scanCron(home: home)
    }

    var coverage: [String: Any] {
        ["timezone": zone.identifier, "window_end": windowEnd, "dst_transition_in_horizon": clockTransition,
         "launchd": launchdState, "cron": cronState, "unreadable_plists": unreadablePlists,
         "ambiguous_mappings": ambiguousMappings, "complete": false]
    }

    var dstTransitionInHorizon: Bool { clockTransition }

    private func matching(paths: [String], root: Bool) -> [Entry] {
        entries.filter { entry in
            let candidate = entry.canonical ?? entry.executable
            return paths.contains { root ? CandidateRoot.covers($0, candidate) : $0 == candidate }
        }
    }

    /// Every nominal calendar minute in the horizon for matching entries, and how many matching entries
    /// have no calendar to project (intervals, on-demand jobs, unsupported syntax). A daylight-saving
    /// transition in the horizon suppresses the times, as it does `next_nominal_at`.
    func nominalTimes(paths: [String], root: Bool) -> (times: [Double], unknownTiming: Int) {
        let matched = matching(paths: paths, root: root)
        let unknown = matched.filter { $0.calendars.isEmpty }.count
        guard !clockTransition else { return ([], unknown) }
        let times = minutes.filter { minute in
            matched.contains { $0.loaded != false && $0.calendars.contains { $0.matches(minute.parts) } }
        }.map(\.time)
        return (times, unknown)
    }

    func observations(path: String, root: Bool) -> [String: Any] {
        observations(paths: [path], root: root)
    }

    func observations(paths: [String], root: Bool) -> [String: Any] {
        let found = matching(paths: paths, root: root)
        return [
            "truncated": found.count > Self.maxMatches,
            "entries": found.prefix(Self.maxMatches).map { entry -> [String: Any] in
                let next = !clockTransition && entry.loaded != false ? minutes.first { minute in
                    entry.calendars.contains { $0.matches(minute.parts) }
                }?.time : nil
                return [
                    "source": entry.source, "id": entry.id, "executable": entry.executable,
                    "canonical_path": entry.canonical.map { $0 as Any } ?? NSNull(),
                    "trigger": entry.trigger, "loaded": entry.loaded.map { $0 as Any } ?? NSNull(),
                    "loaded_method": entry.source == "user_launch_agent" ? "label in caller bootstrap domain" : "not inspected",
                    "next_nominal_at": next.map { $0 as Any } ?? NSNull(),
                ]
            },
        ]
    }

    private mutating func append(executable: String, source: String, id: String, trigger: String,
                                 loaded: Bool?, calendars: [Pattern]) {
        guard executable.hasPrefix("/"), !executable.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains)
        else { ambiguousMappings += 1; return }
        let canonical = realpath(executable, nil).map { resolved in
            defer { free(resolved) }
            return String(cString: resolved)
        }
        entries.append(.init(executable: executable, canonical: canonical, source: source,
                             id: id, trigger: trigger, loaded: loaded, calendars: calendars))
    }

    private mutating func scanAgents(home: String, loadedLabels: Set<String>?) {
        let url = URL(fileURLWithPath: home).appendingPathComponent("Library/LaunchAgents", isDirectory: true)
        let flags: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey]
        guard let files = FileManager.default.enumerator(at: url, includingPropertiesForKeys: Array(flags),
                    options: [.skipsSubdirectoryDescendants, .skipsHiddenFiles]) else {
            launchdState = "unavailable"
            return
        }
        for (index, caseURL) in files.enumerated() {
            if index >= Self.maxPlists { launchdState = "truncated"; break }
            guard let file = caseURL as? URL, file.pathExtension == "plist" else { continue }
            guard let keys = try? file.resourceValues(forKeys: flags),
                  keys.isRegularFile == true, keys.isSymbolicLink == false else { unreadablePlists += 1; continue }
            let fd = open(file.path, O_RDONLY | O_NONBLOCK | O_NOFOLLOW)
            guard fd >= 0 else { unreadablePlists += 1; continue }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close() }
            var info = stat()
            guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
                  let bytes = try? handle.read(upToCount: Self.maxSourceBytes + 1),
                  bytes.count <= Self.maxSourceBytes,
                  let job = (try? PropertyListSerialization.propertyList(from: bytes, options: [], format: nil))
                    as? [String: Any], let label = job["Label"] as? String else { unreadablePlists += 1; continue }
            guard let executable = job["Program"] as? String ?? (job["ProgramArguments"] as? [String])?.first else {
                ambiguousMappings += 1
                continue
            }
            let loaded = loadedLabels.map { $0.contains(label) }
            let id = TextSafety.clean(label)
            if let raw = job["StartCalendarInterval"] {
                let rows = (raw as? [[String: Any]]) ?? (raw as? [String: Any]).map { [$0] } ?? []
                let calendars = rows.prefix(Self.maxMatches).compactMap(Self.launchdCalendar)
                let known = calendars.count == rows.count && !calendars.isEmpty
                append(executable: executable, source: "user_launch_agent", id: id, trigger: known ? "calendar" : "calendar_unknown",
                       loaded: loaded, calendars: known ? calendars : [])
            }
            if job["StartInterval"] != nil {
                append(executable: executable, source: "user_launch_agent", id: id, trigger: "interval_phase_unknown",
                       loaded: loaded, calendars: [])
            }
            if let keepAlive = job["KeepAlive"], (keepAlive as? Bool) != false {
                append(executable: executable, source: "user_launch_agent", id: id, trigger: "keep_alive",
                       loaded: loaded, calendars: [])
            } else if job["StartCalendarInterval"] == nil, job["StartInterval"] == nil {
                append(executable: executable, source: "user_launch_agent", id: id, trigger: "on_demand",
                       loaded: loaded, calendars: [])
            }
        }
    }

    static func launchdCalendar(_ row: [String: Any]) -> Pattern? {
        let keys = ["Minute", "Hour", "Day", "Month", "Weekday"]
        guard row.keys.allSatisfy(keys.contains) else { return nil }
        var fields = calendarBounds.map(Set.init)
        for (index, key) in keys.enumerated() {
            guard let raw = row[key] else { continue }
            guard let number = raw as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  var value = Int(exactly: number.doubleValue) else { return nil }
            if index == 4, value == 7 { value = 0 }
            guard calendarBounds[index].contains(value) else { return nil }
            fields[index] = [value]
        }
        return Pattern(fields: fields)
    }

    private mutating func scanCron(home: String) {
        let result = CommandRunner.run(["/usr/bin/crontab", "-l"], stdin: nil, timeout: 1,
                                       home: home, stdoutLimit: Self.maxSourceBytes)
        guard !result.timedOut else { return }
        guard result.status == 0 else {
            if result.stderr.hasPrefix("crontab: no crontab for ") { cronState = "empty" }
            return
        }
        guard result.stdout.utf8.count < Self.maxSourceBytes else { cronState = "truncated"; return }
        cronState = "available"
        let lines = result.stdout.components(separatedBy: .newlines)
        if lines.count > Self.maxCronLines { cronState = "truncated" }
        let zoneOverride = lines.contains {
            let assignment = $0.split(separator: "=", maxSplits: 1).first?.trimmingCharacters(in: .whitespaces)
            return assignment == "CRON_TZ" || assignment == "TZ"
        }
        let directPath = CharacterSet(charactersIn: "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789-._/")
        for (index, raw) in lines.prefix(Self.maxCronLines).enumerated() {
            let line = raw.trimmingCharacters(in: .whitespaces)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if let eq = line.firstIndex(of: "="), !line[..<eq].trimmingCharacters(in: .whitespaces).contains(" "),
               line[..<eq].trimmingCharacters(in: .whitespaces).first?.isLetter == true { continue }
            let columns = line.split(maxSplits: 5, whereSeparator: \.isWhitespace)
            guard columns.count == 6, let command = columns.last?.split(whereSeparator: \.isWhitespace).first,
                  command.hasPrefix("/"), command.unicodeScalars.allSatisfy(directPath.contains) else {
                ambiguousMappings += 1
                continue
            }
            let pattern = zoneOverride ? nil : Self.cronCalendar(Array(columns.prefix(5)))
            append(executable: String(command), source: "user_crontab", id: "line \(index + 1)",
                   trigger: pattern == nil ? "calendar_unknown" : "calendar", loaded: nil,
                   calendars: pattern.map { [$0] } ?? [])
        }
    }

    static func cronCalendar(_ columns: [Substring]) -> Pattern? {
        guard columns.count == calendarBounds.count else { return nil }
        var fields: [Set<Int>] = []
        for (index, column) in columns.enumerated() {
            let bounds = index == 4 ? 0...7 : calendarBounds[index]
            var values: Set<Int> = []
            for term in column.split(separator: ",", omittingEmptySubsequences: false) {
                let pieces = term.split(separator: "/", omittingEmptySubsequences: false)
                guard (1...2).contains(pieces.count) else { return nil }
                let step = pieces.count == 2 ? Int(pieces[1]) ?? 0 : 1
                guard step > 0, step <= bounds.count else { return nil }
                let range: ClosedRange<Int>
                if pieces[0] == "*" { range = bounds }
                else {
                    let endpoints = pieces[0].split(separator: "-", omittingEmptySubsequences: false)
                    guard (1...2).contains(endpoints.count), let first = Int(endpoints[0]),
                          let last = Int(endpoints[endpoints.count - 1]), first <= last,
                          bounds.contains(first), bounds.contains(last) else { return nil }
                    range = first...last
                }
                for value in stride(from: range.lowerBound, through: range.upperBound, by: step) {
                    values.insert(index == 4 && value == 7 ? 0 : value)
                }
            }
            guard !values.isEmpty else { return nil }
            fields.append(values)
        }
        return Pattern(fields: fields, eitherDay: !columns[2].hasPrefix("*") && !columns[4].hasPrefix("*"))
    }
}
