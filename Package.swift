// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "BetterVitals",
    platforms: [.macOS(.v15)],
    targets: [
        .target(name: "VitalsCore", linkerSettings: [
            .linkedLibrary("sqlite3"), .linkedFramework("CoreWLAN"), .linkedFramework("SystemConfiguration"),
            .linkedFramework("IOKit"),
        ]),
        .executableTarget(name: "BetterVitals", dependencies: ["VitalsCore"],
                          swiftSettings: [.defaultIsolation(MainActor.self)]),
        .testTarget(name: "VitalsCoreTests", dependencies: ["VitalsCore"]),
        .testTarget(name: "BetterVitalsTests", dependencies: ["BetterVitals", "VitalsCore"],
                    swiftSettings: [.defaultIsolation(MainActor.self)]),
    ]
)
