// swift-tools-version:6.2
import PackageDescription

// Generated/ comes from Scripts/build-core.sh, which must run first.
let package = Package(
    name: "Fairlead",
    platforms: [.macOS(.v26)],
    dependencies: [
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", exact: "1.99.6"),
    ],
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
        // Needs Generated/rdp from Scripts/build-rdp.sh.
        .target(
            name: "FairleadRDP",
            cSettings: [.unsafeFlags(["include", "include/freerdp3", "include/winpr3"].flatMap { ["-isystem", "\(Context.packageDirectory)/Generated/rdp/\($0)"] })],
            linkerSettings: [
                .unsafeFlags(["-L\(Context.packageDirectory)/Generated/rdp/lib"]),
                .linkedLibrary("freerdp-client3"), .linkedLibrary("freerdp3"), .linkedLibrary("winpr3"),
                .linkedLibrary("ssl"), .linkedLibrary("crypto"), .linkedLibrary("cups"),
            ] + ["CoreServices", "IOKit", "CoreAudio", "AudioToolbox", "AVFoundation", "VideoToolbox", "CoreMedia", "CoreVideo"].map { .linkedFramework($0) }
        ),
        .target(name: "FairleadKit", dependencies: ["FairleadCore", "FairleadRDP"]),
        .executableTarget(name: "fairlead-askpass", path: "Sources/FairleadAskpass"),
        .executableTarget(name: "Fairlead", dependencies: ["FairleadKit", "SwiftTerm", "fairlead-askpass"]),
        .testTarget(name: "FairleadKitTests", dependencies: ["FairleadKit", "fairlead-askpass"]),
    ]
)
