// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "claudeline",
    platforms: [.macOS(.v13)],
    targets: [
        .executableTarget(name: "claudeline", path: "Sources/claudeline"),
        .testTarget(name: "claudelineTests", dependencies: ["claudeline"], path: "Tests/claudelineTests"),
    ]
)
