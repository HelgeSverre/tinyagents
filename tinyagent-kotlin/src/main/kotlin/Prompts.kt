import java.time.LocalDate

// SPEC §Prompt templates. The templates are `const val`s generated from
// prompts/*.md at build time (see `generatePrompts` in build.gradle.kts).

fun promptTemplate(agent: AgentKind): String = when (agent) {
    AgentKind.EXPLORER -> EmbeddedPrompts.EXPLORER
    AgentKind.PLANNER -> EmbeddedPrompts.PLANNER
    AgentKind.CODER -> EmbeddedPrompts.CODER
}

/** `{{tools}}`: one markdown bullet per tool in the agent's toolset. */
fun toolsMarkdown(tools: List<Tool>): String =
    tools.joinToString("\n") { "- `${it.toolName}` — ${it.description}" }

/** Render the agent's system prompt. `task` is the active task list as markdown, or "none". */
fun renderSystemPrompt(config: AgentConfig, cwd: String, task: String = "none"): String {
    val vars = mapOf(
        "pwd" to cwd,
        "git_branch" to (currentGitBranch(cwd) ?: "no git branch"),
        "date" to LocalDate.now().toString(),
        "model" to config.model,
        "tools" to toolsMarkdown(Tool.forAgent(config.agent)),
        "task" to task,
        "observations" to "",
    )
    return vars.entries.fold(promptTemplate(config.agent)) { acc, (k, v) -> acc.replace("{{$k}}", v) }
}
