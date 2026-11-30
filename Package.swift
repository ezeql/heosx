// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Heosx",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Heosx"),
        .testTarget(name: "HeosxTests", dependencies: ["Heosx"]),
        // Black box: launches the built app against a speaker of its own.
        .testTarget(name: "E2ETests"),
    ]
)
