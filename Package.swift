// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Pinpoint",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Local Whisper on the Neural Engine. 0.x minors change API, so take patches only.
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", .upToNextMinor(from: "0.18.0")),
    ],
    targets: [
        .target(
            name: "PinpointKit",
            dependencies: [.product(name: "WhisperKit", package: "WhisperKit")],
            path: "Sources/PinpointKit"
        ),
        .executableTarget(name: "Pinpoint", dependencies: ["PinpointKit"], path: "Sources/Pinpoint"),
        .testTarget(name: "PinpointTests", dependencies: ["PinpointKit"], path: "Tests/PinpointTests"),
    ]
)
