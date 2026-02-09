// swift-tools-version: 6.2

import PackageDescription

let package = Package(
    name: "orchestrator",
    platforms: [.macOS(.v15)],
    products: [
        .executable(name: "orchestrator", targets: ["OrchestratorCLI"]),
        .library(name: "OrchestratorCore", targets: ["OrchestratorCore"]),
    ],
    dependencies: [
        .package(url: "https://github.com/apple/swift-argument-parser", from: "1.0.0"),
        .package(url: "https://github.com/apple/swift-log", from: "1.6.0"),
    ],
    targets: [
        .executableTarget(
            name: "OrchestratorCLI",
            dependencies: [
                "OrchestratorCore",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .target(
            name: "OrchestratorCore",
            dependencies: [
                .product(name: "Logging", package: "swift-log"),
            ]
        ),
        .testTarget(
            name: "OrchestratorCoreTests",
            dependencies: [
                "OrchestratorCore",
            ]
        ),
    ]
)
