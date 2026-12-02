// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import AppKit
import LoadmonKit
import ServiceManagement
import SwiftUI

/// Combined state of the optional `SMAppService` root probe and whether `loadmon-api` is connected to it.
enum SystemProbeState: Equatable {
    case disabled
    case requiresApproval
    case starting
    case active

    static func resolve(serviceStatus: SMAppService.Status, daemonConnected: Bool) -> SystemProbeState {
        if daemonConnected { return .active }
        switch serviceStatus {
        case .enabled: return .starting
        case .requiresApproval: return .requiresApproval
        case .notRegistered, .notFound: return .disabled
        @unknown default: return .disabled
        }
    }

    var badgeTitle: String {
        switch self {
        case .disabled: return "User only"
        case .requiresApproval: return "Approve"
        case .starting: return "Starting…"
        case .active: return "System"
        }
    }

    var symbolName: String {
        switch self {
        case .disabled: return "shield"
        case .requiresApproval: return "exclamationmark.shield"
        case .starting: return "shield.lefthalf.filled"
        case .active: return "checkmark.shield.fill"
        }
    }

    var tint: Color {
        switch self {
        case .disabled: return .secondary
        case .requiresApproval: return .orange
        case .starting: return .secondary
        case .active: return .green
        }
    }

    var tooltip: String {
        switch self {
        case .disabled:
            return "Only your processes are measured. Click to enable system-wide monitoring."
        case .requiresApproval:
            return "System-wide monitoring is waiting for approval in System Settings → Login Items & Extensions."
        case .starting:
            return "System-wide monitoring helper is enabled and connecting to the daemon."
        case .active:
            return "Measuring processes across the whole system. Click to manage or disable."
        }
    }

    var isEnabled: Bool {
        self == .active || self == .starting
    }
}

/// Manages persistent registration of the bundled `com.marcelocantos.loadmon.probe` LaunchDaemon
/// through `SMAppService` and presents native macOS enable/disable dialogs.
final class SystemProbeController {
    private let service = SMAppService.daemon(plistName: RootProbe.plistName)

    func state(daemonConnected: Bool) -> SystemProbeState {
        SystemProbeState.resolve(serviceStatus: service.status, daemonConnected: daemonConnected)
    }

    @MainActor
    func presentDialog(daemonConnected: Bool, popover: NSPopover?, onChanged: @escaping () -> Void) {
        let previousBehavior = popover?.behavior
        popover?.behavior = .applicationDefined
        defer {
            if let previousBehavior { popover?.behavior = previousBehavior }
        }

        let current = state(daemonConnected: daemonConnected)
        NSApp.activate(ignoringOtherApps: true)

        switch current {
        case .disabled:
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Enable System-Wide Monitoring?"
            alert.informativeText = """
            Loadmon can install a small, read-only helper (loadmond) to measure CPU, memory, and disk I/O for system and other-user processes such as WindowServer, Spotlight, and Time Machine.

            This stays enabled across restarts until you disable it from this button or the menu-bar icon. macOS may ask you to approve it in Login Items & Extensions.
            """
            alert.addButton(withTitle: "Enable")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return }
            do {
                try service.register()
            } catch {
                onChanged()
                // SMAppService.daemon.register() throws EPERM ("Operation not permitted")
                // on first registration while moving the daemon to .requiresApproval.
                if service.status == .requiresApproval {
                    presentApprovalPrompt()
                } else {
                    showError("Could not enable system-wide monitoring", error: error)
                }
                return
            }
            onChanged()
            if service.status == .requiresApproval {
                presentApprovalPrompt()
            }

        case .requiresApproval:
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "Approval Needed in System Settings"
            alert.informativeText = """
            In System Settings → General → Login Items & Extensions, turn on Loadmon under “App Background Activity”.
            """
            alert.addButton(withTitle: "Open System Settings")
            alert.addButton(withTitle: "Disable")
            alert.addButton(withTitle: "Cancel")
            switch alert.runModal() {
            case .alertFirstButtonReturn:
                SMAppService.openSystemSettingsLoginItems()
            case .alertSecondButtonReturn:
                unregister(onChanged: onChanged)
            default:
                break
            }

        case .starting, .active:
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "System-Wide Monitoring Is Enabled"
            alert.informativeText = """
            Loadmon is measuring processes across the whole system using its read-only helper. This preference persists across restarts.

            Disabling it stops and removes the helper and returns Loadmon to measuring only your processes.
            """
            alert.addButton(withTitle: "Keep Enabled")
            alert.addButton(withTitle: "Disable")
            guard alert.runModal() == .alertSecondButtonReturn else { return }
            unregister(onChanged: onChanged)
        }
    }

    @MainActor
    private func unregister(onChanged: @escaping () -> Void) {
        do {
            try service.unregister()
        } catch {
            showError("Could not disable system-wide monitoring", error: error)
        }
        onChanged()
    }

    @MainActor
    private func presentApprovalPrompt() {
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "Approve Loadmon in Login Items"
        alert.informativeText = """
        macOS requires a one-time approval in System Settings → General → Login Items & Extensions. Turn on Loadmon under “App Background Activity”. Once approved, it stays enabled across restarts.
        """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Later")
        if alert.runModal() == .alertFirstButtonReturn {
            SMAppService.openSystemSettingsLoginItems()
        }
    }

    @MainActor
    private func showError(_ title: String, error: Error) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = title
        alert.informativeText = error.localizedDescription
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
