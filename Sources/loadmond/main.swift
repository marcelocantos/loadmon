// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

// Placeholder until phase 9 of docs/design.md rebuilds the root helper as a narrow probe.
// The daemon is loadmon-api; it no longer needs root.

import Foundation

let version = "0.1.0"

if CommandLine.arguments.contains("--version") {
    print(version)
    exit(0)
}
print(
    """
    loadmond \(version)
    Not used. The Loadmon daemon is loadmon-api, which runs as the user under
    supervisor. A root probe returns in a later release (docs/design.md, phase 9).
    """
)
exit(CommandLine.arguments.contains("--help") || CommandLine.arguments.contains("--help-agent") ? 0 : 1)
