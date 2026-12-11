// swift-tools-version: 6.0
import PackageDescription

/// One local package holding the three production targets frozen in the
/// architecture document: `GWMCore` (domain values and pure rules),
/// `GWMKit` (shared services and infrastructure) and `GWMDesign` (SwiftUI
/// tokens and glass components, added when the first screen lands).
let package = Package(
    name: "GWMShared",
    platforms: [
        .iOS("26.0"),
        .macOS("14.0"),
    ],
    products: [
        .library(name: "GWMCore", targets: ["GWMCore"]),
        .library(name: "GWMKit", targets: ["GWMKit"]),
    ],
    targets: [
        .target(name: "GWMCore"),
        .target(name: "GWMKit", dependencies: ["GWMCore"]),
        .testTarget(name: "GWMCoreTests", dependencies: ["GWMCore"]),
        .testTarget(name: "GWMKitTests", dependencies: ["GWMKit", "GWMCore"]),
    ]
)
