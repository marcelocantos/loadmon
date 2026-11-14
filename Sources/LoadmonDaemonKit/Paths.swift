// Copyright 2026 Marcelo Cantos
// SPDX-License-Identifier: Apache-2.0

import Darwin
import Foundation
import SystemConfiguration

public enum LoadmonPaths {
    /// `~/Library/Application Support/Loadmon` of the user the daemon serves.
    public static func dataDirectory(home: String) -> String {
        (home as NSString).appendingPathComponent("Library/Application Support/Loadmon")
    }

    /// The user whose processes are measured. Root, in the phase 9 probe, uses the console user.
    public static func homeDirectory() -> String? {
        if geteuid() == 0 {
            var uid: uid_t = 0
            var gid: gid_t = 0
            guard let cfName = SCDynamicStoreCopyConsoleUser(nil, &uid, &gid) else { return nil }
            let name = cfName as String
            if name.isEmpty || name == "loginwindow" { return nil }
            guard let pwd = getpwnam(name) else { return nil }
            let dir = String(cString: pwd.pointee.pw_dir)
            return dir.isEmpty ? nil : dir
        }
        let home = NSHomeDirectory()
        return home.isEmpty ? nil : home
    }
}
