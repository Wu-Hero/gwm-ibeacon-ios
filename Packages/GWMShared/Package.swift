// swift-tools-version: 6.0
import PackageDescription

/// Shared domain rules, service implementations and presentation-only components.
let package = Package(
    name: "GWMShared",
    platforms: [
        .iOS("26.0"),
        .macOS("14.0"),
    ],
    products: [
        .library(name: "GWMCore", targets: ["GWMCore"]),
        .library(name: "GWMKit", targets: ["GWMKit"]),
        .library(name: "GWMDesign", targets: ["GWMDesign"]),
    ],
    targets: [
        .target(name: "GWMCore"),
        .target(name: "GWMKit", dependencies: ["GWMCore"]),
        .target(name: "GWMDesign", dependencies: ["GWMCore"]),
        .testTarget(name: "GWMCoreTests", dependencies: ["GWMCore"]),
        .testTarget(name: "GWMKitTests", dependencies: ["GWMKit", "GWMCore"]),
    ]
)
