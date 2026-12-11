// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Weightroom",
    platforms: [
        .macOS(.v15)
    ],
    targets: [
        .target(
            name: "WeightroomCore"
        ),
        .executableTarget(
            name: "WeightroomApp",
            dependencies: ["WeightroomCore"]
        ),
        .executableTarget(
            name: "wr",
            dependencies: ["WeightroomCore"]
        ),
        .testTarget(
            name: "WeightroomCoreTests",
            dependencies: ["WeightroomCore"]
        ),
    ]
)