// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "GWMKit",
    platforms: [
        .iOS("26.0"),
        .macOS("14.0"),
    ],
    products: [
        .library(name: "GWMModels", targets: ["GWMModels"]),
        .library(name: "GWMStorage", targets: ["GWMStorage"]),
    ],
    targets: [
        .target(name: "GWMModels"),
        .target(name: "GWMStorage", dependencies: ["GWMModels"]),
        .testTarget(name: "GWMModelsTests", dependencies: ["GWMModels"]),
        .testTarget(name: "GWMStorageTests", dependencies: ["GWMStorage", "GWMModels"]),
    ]
)
