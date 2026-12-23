// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "Fairlead",
    platforms: [.macOS(.v26)],
    targets: [
        .target(name: "FairleadModel"),
        .executableTarget(name: "Fairlead", dependencies: ["FairleadModel"]),
        .testTarget(name: "FairleadModelTests", dependencies: ["FairleadModel"]),
    ]
)
