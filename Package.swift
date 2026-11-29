// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Heox",
    platforms: [.macOS(.v15)],
    targets: [
        .executableTarget(name: "Heox"),
        .testTarget(name: "HeoxTests", dependencies: ["Heox"]),
        // Black box: launches the built app against a speaker of its own.
        .testTarget(name: "E2ETests"),
    ]
)
