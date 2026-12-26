// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Pinpoint",
    platforms: [.macOS(.v14)],
    targets: [
        .target(name: "PinpointKit", path: "Sources/PinpointKit"),
        .executableTarget(name: "Pinpoint", dependencies: ["PinpointKit"], path: "Sources/Pinpoint"),
        .testTarget(name: "PinpointTests", dependencies: ["PinpointKit"], path: "Tests/PinpointTests"),
    ]
)
