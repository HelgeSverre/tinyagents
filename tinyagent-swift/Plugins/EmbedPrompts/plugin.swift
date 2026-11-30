import Foundation
import PackagePlugin

/// Runs `embed-prompts` before compiling the main target, turning
/// `prompts/{coder,explorer,planner}.md` into `EmbeddedPrompts.swift`.
@main
struct EmbedPrompts: BuildToolPlugin {
    func createBuildCommands(context: PluginContext, target: Target) throws -> [Command] {
        let prompts = context.package.directoryURL.appending(path: "prompts")
        let inputs = ["coder", "explorer", "planner"].map { prompts.appending(path: "\($0).md") }
        let output = context.pluginWorkDirectoryURL.appending(path: "EmbeddedPrompts.swift")
        return [
            .buildCommand(
                displayName: "Embedding prompts/*.md",
                executable: try context.tool(named: "embed-prompts").url,
                arguments: [output.path] + inputs.map(\.path),
                inputFiles: inputs,
                outputFiles: [output]
            )
        ]
    }
}
