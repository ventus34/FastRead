// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "FastRead",
    platforms: [
        .macOS(.v14)
    ],
    products: [
        .library(
            name: "FastReadCore",
            targets: ["FastReadCore"]
        ),
        .executable(
            name: "FastRead",
            targets: ["FastRead"]
        )
    ],
    targets: [
        .target(
            name: "FastReadCore",
            path: "Sources/FastReadCore"
        ),
        .executableTarget(
            name: "FastRead",
            dependencies: ["FastReadCore"],
            path: "Sources/FastRead"
        ),
        .testTarget(
            name: "FastReadCoreTests",
            dependencies: ["FastReadCore"],
            path: "Tests/FastReadCoreTests"
        )
    ]
)
