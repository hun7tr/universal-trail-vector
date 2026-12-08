// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "UniversalTrailVector",
    platforms: [.macOS(.v13), .iOS(.v16)],
    products: [
        .library(name: "UniversalTrailVector", targets: ["UniversalTrailVector"]),
        .executable(name: "tvr", targets: ["tvr"]),
    ],
    targets: [
        .target(name: "UniversalTrailVector"),
        // The commands of the `tvr` tool, in a library so that tests can run them.
        .target(name: "TVRTool", dependencies: ["UniversalTrailVector"]),
        .executableTarget(name: "tvr", dependencies: ["TVRTool"]),
        .testTarget(name: "UniversalTrailVectorTests", dependencies: ["UniversalTrailVector"]),
        .testTarget(name: "TVRToolTests", dependencies: ["TVRTool", "UniversalTrailVector"]),
    ]
)
