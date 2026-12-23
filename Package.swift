// swift-tools-version:6.2
import PackageDescription

// Generated/ comes from Scripts/build-core.sh, which must run first.
let package = Package(
    name: "Fairlead",
    platforms: [.macOS(.v26)],
    targets: [
        .target(
            name: "FairleadCoreFFI",
            path: "Generated/FairleadCoreFFI",
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/Generated/lib"]),
                .linkedLibrary("fairlead_core"),
            ]
        ),
        .target(
            name: "FairleadCore",
            dependencies: ["FairleadCoreFFI"],
            path: "Generated/FairleadCore",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .target(name: "FairleadKit", dependencies: ["FairleadCore"]),
        .executableTarget(name: "Fairlead", dependencies: ["FairleadKit"]),
        .testTarget(name: "FairleadKitTests", dependencies: ["FairleadKit"]),
    ]
)
