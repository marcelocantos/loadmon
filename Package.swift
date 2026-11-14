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
    ],
    targets: [
        .target(
            name: "LoadmonKit",
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
                .linkedFramework("IOKit"),
                .linkedFramework("CoreWLAN"),
                .linkedFramework("SystemConfiguration"),
            ]
        ),
        .target(
            name: "LoadmonDaemonKit",
            dependencies: ["LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)],
            linkerSettings: [
                .linkedLibrary("sqlite3"),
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
            dependencies: ["LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "loadmon-api",
            dependencies: ["LoadmonKit", "LoadmonDaemonKit"],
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
            name: "LoadmonDaemonKitTests",
            dependencies: ["LoadmonDaemonKit", "LoadmonKit", "loadmon-burn"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
