// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Weightroom",
    platforms: [
        .macOS(.v15)
    ],
    dependencies: [
        .package(url: "https://github.com/sparkle-project/Sparkle", from: "2.10.1")
    ],
    targets: [
        .target(
            name: "WeightroomCore"
        ),
        .executableTarget(
            name: "WeightroomApp",
            dependencies: ["WeightroomCore", "Sparkle"],
            linkerSettings: [
                // Pure-SPM bundling: dyld must find the embedded
                // Sparkle.framework in Contents/Frameworks at runtime.
                .unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])
            ]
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