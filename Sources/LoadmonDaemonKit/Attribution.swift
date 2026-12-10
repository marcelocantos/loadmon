// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Foundation
import LoadmonKit

/// A workload as a process sees it: its key and the rule that created it.
public struct WorkloadRef: Hashable, Sendable {
    public var key: String
    public var kind: String
    public var rule: Int

    public init(key: String, kind: String, rule: Int) {
        self.key = key
        self.kind = kind
        self.rule = rule
    }

    public static let agentKinds: Set<String> = ["t3", "claude", "owner", "agent"]

    public var isAgent: Bool { WorkloadRef.agentKinds.contains(kind) }
}

/// What attribution reads about one process. Section 7.3 of docs/design.md.
public struct AttributionInput: Sendable {
    public struct Relative: Sendable {
        public var pid: Int32
        public var names: [String]
        public var workload: WorkloadRef
        public var jobTag: String?

        public init(pid: Int32, names: [String], workload: WorkloadRef, jobTag: String? = nil) {
            self.pid = pid
            self.names = names
            self.workload = workload
            self.jobTag = jobTag
        }
    }

    public var pid: Int32
    public var startUs: UInt64
    /// Kernel name, executable basename, invoked name and script name, without empties.
    public var names: [String]
    public var displayName: String
    public var exe: String
    public var stamps: [String: String]
    public var parent: Relative?
    public var responsible: Relative?
    /// The `-avd` name in an Android emulator's argument vector, empty for any other process (🎯T64).
    public var avd: String

    public init(pid: Int32, startUs: UInt64, names: [String], displayName: String, exe: String,
                stamps: [String: String], parent: Relative?, responsible: Relative?, avd: String = "") {
        self.pid = pid
        self.startUs = startUs
        self.names = names
        self.displayName = displayName
        self.exe = exe
        self.stamps = stamps
        self.parent = parent
        self.responsible = responsible
        self.avd = avd
    }
}

/// The workloads that stand for one simulator or emulator device (🎯T64).
public enum DeviceWorkload {
    public static let simulatorKind = "simulator"
    public static let emulatorKind = "emulator"
    public static let simulatorPrefix = "sim:"
    public static let emulatorPrefix = "emu:"
    public static let kinds: Set<String> = [simulatorKind, emulatorKind]

    public static func isDevice(_ key: String) -> Bool {
        key.hasPrefix(simulatorPrefix) || key.hasPrefix(emulatorPrefix)
    }

    /// The workload key of the Android emulator running AVD `name`.
    public static func emulatorKey(avd name: String) -> String {
        emulatorPrefix + WorkloadKey.sanitize(TextSafety.clean(name))
    }
}

public struct AttributionConfig: Equatable, Sendable {
    public var agentExecutables: [String]
    public var transparentParents: [String]
    public var orchestrators: [String: String]

    public init(agentExecutables: [String] = ["claude", "codex", "grok"],
                transparentParents: [String] = ["supervisord"], orchestrators: [String: String] = [:]) {
        self.agentExecutables = agentExecutables
        self.transparentParents = transparentParents
        self.orchestrators = orchestrators
    }

    func orchestratorTag(in names: [String]) -> String? {
        guard !orchestrators.isEmpty else { return nil }
        return names.lazy.compactMap { orchestrators[$0] }.first
    }
}

public struct Attribution: Equatable, Sendable {
    public var workload: WorkloadRef
    /// True when this process's own facts made the workload (rules 1-4, 7, 8): it is the anchor
    /// if the workload is new.
    public var creates: Bool
    public var title: String
    public var jobTag: String? = nil
    public var jobRoot = false
}

public enum Attributor {
    static let uuid = try! NSRegularExpression(pattern: "^[0-9a-fA-F]{8}(-[0-9a-fA-F]{4}){3}-[0-9a-fA-F]{12}$")
    /// T3 thread ids that are not bare UUIDs: imported and agent-launched threads are
    /// `import:claudeAgent:<uuid>` and `mcp:launch:<hex>`.
    /// A delegated task's id URL-encodes its own colons (`thread:delegated-task:command%3Amcp%3A…`), so `%`
    /// is allowed and one segment can carry two UUIDs.
    static let t3Prefixed = try! NSRegularExpression(pattern: "^[A-Za-z][A-Za-z0-9._-]{0,31}(:[A-Za-z0-9._%-]{1,120}){1,3}$")
    static let owner = try! NSRegularExpression(pattern: "^[a-z][a-z0-9_]{0,15}:[A-Za-z0-9._@][A-Za-z0-9._@-]{0,119}$")
    static let key = try! NSRegularExpression(pattern: "^(t3|claude|owner|agent|app|svc|job|sim|emu):[A-Za-z0-9._@:%-]{1,160}$")

    static func matches(_ regex: NSRegularExpression, _ text: String) -> Bool {
        regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil
    }

    public static func isValidKey(_ text: String) -> Bool { matches(key, text) }

    public static func validStamp(_ name: String, _ value: String?) -> String? {
        guard let value else { return nil }
        switch name {
        case StampKeys.owner: return matches(owner, value) ? value : nil
        case StampKeys.t3Thread:
            if matches(uuid, value) { return value.lowercased() }
            // Case is kept: T3 looks the thread up by this exact id.
            return value.count <= 150 && matches(t3Prefixed, value) ? value : nil
        case StampKeys.claudeSession: return matches(uuid, value) ? value.lowercased() : nil
        default: return nil
        }
    }

    private static func stamped(_ input: AttributionInput, parentRule: Int?) -> Attribution? {
        if let value = validStamp(StampKeys.owner, input.stamps[StampKeys.owner]) {
            return Attribution(workload: WorkloadRef(key: "owner:" + value, kind: "owner", rule: 1), creates: true, title: value)
        }
        if let value = validStamp(StampKeys.t3Thread, input.stamps[StampKeys.t3Thread]) {
            return Attribution(workload: WorkloadRef(key: "t3:" + value, kind: "t3", rule: 2), creates: true, title: "T3 thread " + ((value.removingPercentEncoding ?? value).split(separator: ":").last ?? "").prefix(8))
        }
        if let value = validStamp(StampKeys.claudeSession, input.stamps[StampKeys.claudeSession]),
           !(parentRule.map { [1, 2, 4].contains($0) } ?? false) {
            return Attribution(workload: WorkloadRef(key: "claude:" + value, kind: "claude", rule: 3), creates: true, title: "Claude session " + value.prefix(8))
        }
        return nil
    }

    /// A supervisor starts a visible job boundary. Submission stamps determine
    /// its accounting owner when present; all of the job's descendants inherit it.
    public static func attribute(_ input: AttributionInput, config: AttributionConfig) -> Attribution {
        if let simulator = simulator(input) { return simulator }
        if let emulator = emulator(input) { return emulator }
        if let parent = input.parent {
            if let tag = config.orchestratorTag(in: parent.names) {
                let key = JobWorkload.key(tag: tag, pid: input.pid, startUs: input.startUs)
                var job = stamped(input, parentRule: nil) ?? Attribution(
                    workload: WorkloadRef(key: key, kind: JobWorkload.kind, rule: 9),
                    creates: true, title: "\(input.displayName) · pid \(input.pid)"
                )
                job.jobTag = tag
                job.jobRoot = true
                return job
            }
            if let tag = parent.jobTag {
                return Attribution(workload: parent.workload, creates: false, title: "", jobTag: tag)
            }
        }
        if let result = stamped(input, parentRule: input.parent?.workload.rule) { return result }
        if let agent = config.agentExecutables.first(where: { input.names.contains($0) }) {
            let key = "agent:\(WorkloadKey.sanitize(agent)):\(input.pid)-\(input.startUs)"
            return Attribution(workload: WorkloadRef(key: key, kind: "agent", rule: 4), creates: true, title: "\(agent) pid \(input.pid)")
        }
        let transparent = Set(config.transparentParents)
        if let parent = input.parent, parent.pid != 1, transparent.isDisjoint(with: parent.names) {
            return Attribution(workload: parent.workload, creates: false, title: "")
        }
        if let responsible = input.responsible, responsible.pid != 1, responsible.pid != input.pid,
           responsible.workload.kind != "simulator", responsible.jobTag == nil,
           config.orchestratorTag(in: responsible.names) == nil,
           transparent.isDisjoint(with: responsible.names) {
            return Attribution(workload: responsible.workload, creates: false, title: "")
        }
        if let app = appName(input.exe) {
            return Attribution(workload: WorkloadRef(key: "app:" + WorkloadKey.sanitize(app), kind: "app", rule: 7), creates: true, title: app)
        }
        return Attribution(
            workload: WorkloadRef(key: "svc:" + WorkloadKey.sanitize(input.displayName), kind: "svc", rule: 8),
            creates: true,
            title: input.displayName
        )
    }

    private static func simulator(_ input: AttributionInput) -> Attribution? {
        let isBootstrap = input.names.contains("launchd_sim")
        let isDeviceExecutable = input.exe.contains("/CoreSimulator/Devices/") || input.exe.contains("/XCTestDevices/")
        // Only the simulator bootstrap or a process executing from a device directory
        // can anchor a device. A host tool's cwd or an arbitrary environment stamp cannot.
        var deviceID: String?
        if isBootstrap || isDeviceExecutable {
            let components = input.exe.split(separator: "/")
            let deviceRoot = components.indices.first {
                components[$0] == "XCTestDevices" ||
                    (components[$0] == "Devices" && $0 > 0 && components[$0 - 1] == "CoreSimulator")
            }
            if let deviceRoot, deviceRoot + 2 < components.count, components[deviceRoot + 2] == "data" {
                let value = String(components[deviceRoot + 1])
                if matches(uuid, value) { deviceID = value }
            }
            if deviceID == nil, isBootstrap, let value = input.stamps[StampKeys.simulatorID], matches(uuid, value) {
                deviceID = value
            }
        }
        let parent = input.parent?.workload
        if let deviceID {
            let key = "sim:" + deviceID.lowercased()
            if parent?.key == key, let parent {
                return Attribution(workload: parent, creates: false, title: "")
            }
            let name = TextSafety.clean(input.stamps[StampKeys.simulatorName] ?? "")
            return Attribution(workload: WorkloadRef(key: key, kind: "simulator", rule: 8), creates: true,
                               title: name.isEmpty ? "iOS Simulator " + deviceID.prefix(8) : name)
        }
        if let parent, parent.kind == "simulator" {
            return Attribution(workload: parent, creates: false, title: "")
        }
        return nil
    }

    /// An Android emulator is its own workload, `emu:<avd>`, and so are the processes under it. Only
    /// the qemu process carries the AVD name, in `-avd <name>` (🎯T64).
    private static func emulator(_ input: AttributionInput) -> Attribution? {
        let name = TextSafety.clean(input.avd)
        let parent = input.parent?.workload
        if !name.isEmpty {
            let key = DeviceWorkload.emulatorKey(avd: name)
            if parent?.key == key, let parent { return Attribution(workload: parent, creates: false, title: "") }
            return Attribution(workload: WorkloadRef(key: key, kind: DeviceWorkload.emulatorKind, rule: 8), creates: true, title: name)
        }
        if let parent, parent.kind == DeviceWorkload.emulatorKind {
            return Attribution(workload: parent, creates: false, title: "")
        }
        return nil
    }

    /// The outermost `.app` bundle in a path, unless a `.framework` comes before it
    /// (Homebrew's Python lives inside `Python.framework/…/Python.app`).
    static func appName(_ exe: String) -> String? {
        for component in exe.split(separator: "/") {
            if component.hasSuffix(".framework") { return nil }
            if component.hasSuffix(".app"), component.count > 4 { return String(component.dropLast(4)) }
        }
        return nil
    }
}
