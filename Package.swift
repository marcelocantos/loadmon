// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "loadmon",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Loadmon", targets: ["Loadmon"]),
        .executable(name: "loadmond", targets: ["loadmond"]),
        .executable(name: "loadmon-api", targets: ["loadmon-api"]),
        .executable(name: "loadmon-burn", targets: ["loadmon-burn"]),
        .executable(name: "loadmonctl", targets: ["loadmonctl"]),
    ],
    dependencies: [
        .package(url: "https://github.com/marcelocantos/sqlpipe.git", exact: "0.39.0"),
    ],
    targets: [
        // Shared by the app, loadmonctl and the daemon. Links nothing but Foundation,
        // so the app cannot open the database or sample the kernel.
        .target(
            name: "LoadmonKit",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(name: "LoadmonCRC"),
        .target(
            name: "LoadmonDaemonKit",
            dependencies: ["LoadmonKit", "LoadmonCRC", .product(name: "CSqlpipe", package: "sqlpipe")],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        .executableTarget(
            name: "Loadmon",
            dependencies: ["LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedFramework("AppKit"),
                .linkedFramework("SwiftUI"),
                .linkedFramework("ServiceManagement"),
            ]
        ),
        .executableTarget(
            name: "loadmond",
            dependencies: ["LoadmonDaemonKit", "LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "loadmon-api",
            dependencies: ["LoadmonKit", "LoadmonDaemonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "loadmonctl",
            dependencies: ["LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "loadmon-burn",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LoadmonKitTests",
            dependencies: ["LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LoadmonTests",
            dependencies: ["Loadmon"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LoadmonDaemonKitTests",
            dependencies: ["LoadmonDaemonKit", "LoadmonKit", "loadmon-burn"],
            exclude: ["Fixtures"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        // Whole-daemon journeys (docs/design.md section 19.3). Skipped unless LOADMON_JOURNEY=1;
        // `make journey` runs them.
        .testTarget(
            name: "LoadmonJourneyTests",
            dependencies: ["loadmon-api", "loadmon-burn", "loadmonctl"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
