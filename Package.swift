// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Nit",
    platforms: [.macOS(.v14)],
    dependencies: [
        // Local Whisper on the Neural Engine. 0.x minors change API, so take patches only.
        .package(url: "https://github.com/argmaxinc/WhisperKit.git", .upToNextMinor(from: "0.18.0")),
    ],
    targets: [
        .target(
            name: "NitKit",
            dependencies: [.product(name: "WhisperKit", package: "WhisperKit")],
            path: "Sources/NitKit"
        ),
        .executableTarget(name: "Nit", dependencies: ["NitKit"], path: "Sources/Nit"),
        .testTarget(name: "NitTests", dependencies: ["NitKit"], path: "Tests/NitTests"),
    ]
)
