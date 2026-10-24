// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "loadmon",
    platforms: [.macOS(.v14)],
    products: [
        .executable(name: "Loadmon", targets: ["Loadmon"]),
        .executable(name: "loadmond", targets: ["loadmond"]),
        .executable(name: "loadmon-api", targets: ["loadmon-api"]),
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
            dependencies: ["LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "LoadmonKitTests",
            dependencies: ["LoadmonKit"],
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
    ]
)
