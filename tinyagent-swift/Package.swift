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
            path: "Sources/tinyagent-swift",
            plugins: [.plugin(name: "EmbedPrompts")]
        ),
        // Build-time generator: prompts/*.md → one Swift file of string
        // constants, so the shipped binary needs no resource bundle.
        .executableTarget(
            name: "embed-prompts",
            path: "Sources/embed-prompts"
        ),
        .plugin(
            name: "EmbedPrompts",
            capability: .buildTool(),
            dependencies: ["embed-prompts"]
        ),
    ]
)
