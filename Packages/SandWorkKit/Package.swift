// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "SandWorkKit",
    platforms: [
        .macOS(.v26)
    ],
    products: [
        .library(name: "SandWorkKit", targets: ["SandWorkKit"]),
        .executable(name: "SandWorkBench", targets: ["SandWorkBench"])
    ],
    targets: [
        .target(
            name: "SandWorkKit",
            path: "Sources/SandWorkKit",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .executableTarget(
            name: "SandWorkBench",
            dependencies: ["SandWorkKit"],
            path: "Sources/SandWorkBench",
            swiftSettings: [.swiftLanguageMode(.v5)]
        ),
        .testTarget(
            name: "SandWorkKitTests",
            dependencies: ["SandWorkKit"],
            path: "Tests/SandWorkKitTests",
            swiftSettings: [.swiftLanguageMode(.v5)]
        )
    ]
)