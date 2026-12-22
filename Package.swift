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
            name: "CLibArchive",
            path: "Sources/CLibArchive",
            publicHeadersPath: "include",
            linkerSettings: [
                .linkedLibrary("archive.2")
            ]
        ),
        .target(
            name: "FastReadCore",
            dependencies: ["CLibArchive"],
            path: "Sources/FastReadCore"
        ),
        .executableTarget(
            name: "FastRead",
            dependencies: ["FastReadCore"],
            path: "Sources/FastRead"
        ),
        .testTarget(
            name: "FastReadCoreTests",
            dependencies: ["FastReadCore", "CLibArchive"],
            path: "Tests/FastReadCoreTests"
        ),
        .testTarget(
            name: "FastReadUITests",
            dependencies: ["FastRead", "FastReadCore"],
            path: "Tests/FastReadUITests"
        )
    ]
)
