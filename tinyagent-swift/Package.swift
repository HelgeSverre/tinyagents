// swift-tools-version:6.2
import PackageDescription

let package = Package(
    name: "tinyagent-swift",
    platforms: [
        .macOS(.v13)
    ],
    targets: [
        .executableTarget(
            name: "tinyagent-swift",
            path: "Sources/tinyagent-swift"
        )
    ]
)
