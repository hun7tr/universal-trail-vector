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
        .executableTarget(name: "tvr", dependencies: ["UniversalTrailVector"]),
        .testTarget(name: "UniversalTrailVectorTests", dependencies: ["UniversalTrailVector"]),
    ]
)
