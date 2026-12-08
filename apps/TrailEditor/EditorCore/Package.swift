// swift-tools-version: 5.9
import PackageDescription

// Editing model and file access for the Trail Editor app. Pure Foundation, so
// it builds and tests on Linux too. The .tvr reading/writing lives behind the
// `TrailCodec` protocol; today it is a port of the Python prototype, later it
// will delegate to the UniversalTrailVector Swift package.
let package = Package(
    name: "EditorCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EditorCore", targets: ["EditorCore"]),
    ],
    targets: [
        .target(name: "EditorCore"),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
    ]
)
