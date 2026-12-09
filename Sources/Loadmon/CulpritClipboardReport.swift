// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit

struct CulpritClipboardReport {
    static let markdownType = NSPasteboard.PasteboardType("net.daringfireball.markdown")

    let title: String
    let facts: [String]
    let processes: [String]

    init(title: String, facts: [String], processes: [String]) {
        self.title = Self.oneLine(title)
        self.facts = facts.map(Self.oneLine)
        self.processes = processes.map(Self.oneLine)
    }

    init(_ culprit: Culprit, machine: MachineLoad) {
        let load = culprit.load
        title = "Loadmon culprit — " + Self.oneLine(load.name)
        var facts = [
            "Workload: \(Self.oneLine(load.key)) (\(Self.oneLine(load.kindLabel)))",
            "Window: \(machine.seconds.formatted()) seconds",
            "CPU: \(CulpritFormat.cores(load.cores)) cores on average (\(machine.ncpu) available)",
            "Memory: \(CulpritFormat.bytes(load.memBytes))",
            "Disk: \(CulpritFormat.bytes(load.readBytes)) read, \(CulpritFormat.bytes(load.writtenBytes)) written",
        ]
        if load.kind != "container" { facts.append("Live processes: \(load.liveProcesses)") }
        if let state = load.driverState, state != "unknown" { facts.append("State: \(Self.oneLine(state))") }
        if let project = load.project, !project.isEmpty { facts.append("Project: \(Self.oneLine(project))") }
        if let link = load.link, !link.isEmpty { facts.append("Thread: \(Self.oneLine(link))") }
        if !culprit.flagged.isEmpty {
            facts.append("Flagged for: " + culprit.flagged.map(\.label).joined(separator: ", "))
        }
        if load.incidentsOpen > 0 { facts.append("Open incidents: \(load.incidentsOpen)") }
        for container in load.containers ?? [] {
            facts.append("Container \(Self.oneLine(container.name)) (\(Self.oneLine(container.id.prefix(12).description))), "
                + "started by this workload (\(container.source)): \(CulpritFormat.cores(container.cores)) cores, "
                + "\(CulpritFormat.bytes(container.memBytes)) memory")
        }
        for device in load.devices ?? [] {
            facts.append("\(device.key.hasPrefix("emu:") ? "Emulator" : "Simulator") \(Self.oneLine(device.name)) (\(Self.oneLine(device.key))), "
                + "leased by this workload (\(device.source)): \(CulpritFormat.cores(device.cores)) cores, "
                + "\(CulpritFormat.bytes(device.memBytes)) memory")
        }
        self.facts = facts
        processes = culprit.processes.map { process in
            let state = process.live ? "live" : "ended"
            var line = "\(Self.oneLine(process.name)) (PID \(process.pid), \(state))"
            line += " — \(CulpritFormat.cores(process.cores)) cores, \(CulpritFormat.bytes(process.memBytes)) memory"
            line += ", \(CulpritFormat.bytes(process.writtenBytes)) written"
            if !process.cwd.isEmpty { line += " — working directory: \(Self.oneLine(process.cwd))" }
            return line
        }
    }

    @MainActor
    @discardableResult
    func copy(to pasteboard: NSPasteboard = .general) -> Bool {
        let markdown = "# \(Self.escapeMarkdown(title))\n\n" + facts.map { "- " + Self.escapeMarkdown($0) }.joined(separator: "\n")
            + (processes.isEmpty ? "" : "\n\n## Top processes\n\n" + processes.map { "- " + Self.escapeMarkdown($0) }.joined(separator: "\n"))
            + "\n"
        let html = "<!doctype html><html><head><meta charset=\"utf-8\"></head><body><h1>\(Self.escapeHTML(title))</h1>"
            + Self.htmlList(facts) + (processes.isEmpty ? "" : "<h2>Top processes</h2>" + Self.htmlList(processes))
            + "</body></html>"
        let rich = NSMutableAttributedString(string: "")
        rich.append(NSAttributedString(string: title + "\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 16)]))
        for fact in facts { rich.append(NSAttributedString(string: "• " + fact + "\n", attributes: [.font: NSFont.systemFont(ofSize: 12)])) }
        if !processes.isEmpty {
            rich.append(NSAttributedString(string: "\nTop processes\n", attributes: [.font: NSFont.boldSystemFont(ofSize: 13)]))
            for process in processes { rich.append(NSAttributedString(string: "• " + process + "\n", attributes: [.font: NSFont.systemFont(ofSize: 12)])) }
        }

        guard let rtf = try? rich.data(from: NSRange(location: 0, length: rich.length),
                                       documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf]) else { return false }
        let item = NSPasteboardItem()
        guard item.setString(markdown, forType: Self.markdownType),
              item.setString(markdown, forType: .string),
              item.setData(Data(html.utf8), forType: .html),
              item.setData(rtf, forType: .rtf) else { return false }
        pasteboard.clearContents()
        return pasteboard.writeObjects([item])
    }

    private static func oneLine(_ value: String) -> String {
        value.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
    }

    private static func escapeMarkdown(_ text: String) -> String {
        text.reduce(into: "") { result, character in
            if "\\`*_{}[]<>#|~".contains(character) { result.append("\\") }
            result.append(character)
        }
    }

    private static func escapeHTML(_ text: String) -> String {
        text.replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
    }

    private static func htmlList(_ lines: [String]) -> String {
        "<ul>" + lines.map { "<li>\(escapeHTML($0))</li>" }.joined() + "</ul>"
    }
}
