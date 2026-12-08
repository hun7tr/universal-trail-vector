// swift-tools-version: 5.9
import PackageDescription

// Editing model for the Trail Editor app: editable network, edit operations,
// display levels of detail. Reading and writing .tvr and GPX goes through the
// UniversalTrailVector package at the repository root, behind the
// `TrailCodec` protocol. Foundation only, so it builds and tests on Linux too.
let package = Package(
    name: "EditorCore",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "EditorCore", targets: ["EditorCore"]),
    ],
    dependencies: [
        // The reference implementation at the repository root. The name lets
        // targets refer to it regardless of what the checkout folder is called.
        .package(name: "UniversalTrailVector", path: "../../.."),
    ],
    targets: [
        .target(name: "EditorCore", dependencies: [
            .product(name: "UniversalTrailVector", package: "UniversalTrailVector"),
        ]),
        .testTarget(name: "EditorCoreTests", dependencies: ["EditorCore"]),
    ]
)
