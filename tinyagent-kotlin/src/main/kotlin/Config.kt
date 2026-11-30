// SPEC §Providers → Resolution.
//
// Every agent resolves its own (provider, model) pair from the environment:
//   provider: TINYAGENT_<AGENT>_PROVIDER → TINYAGENT_PROVIDER → openai
//   model:    TINYAGENT_<AGENT>_MODEL    → TINYAGENT_MODEL    → provider default
//
// Two enums + one data class. The defaults table is an exhaustive `when`
// over both enums, so adding a provider or agent fails to compile until the
// table is filled in. `env` is injected so resolution is a pure function.

enum class AgentKind {
    EXPLORER, PLANNER, CODER;

    val id: String get() = name.lowercase()

    companion object {
        fun parse(s: String): AgentKind? = entries.firstOrNull { it.id == s.lowercase() }
    }
}

enum class ProviderKind(
    val id: String,
    val keyVar: String,
    val baseUrlVar: String,
    val defaultBaseUrl: String,
) {
    OPENAI("openai", "OPENAI_API_KEY", "OPENAI_BASE_URL", "https://api.openai.com/v1"),
    ANTHROPIC("anthropic", "ANTHROPIC_API_KEY", "ANTHROPIC_BASE_URL", "https://api.anthropic.com");

    fun defaultModel(agent: AgentKind): String = when (this) {
        OPENAI -> "gpt-6-luna"
        ANTHROPIC -> when (agent) {
            AgentKind.EXPLORER -> "claude-haiku-5-5"
            AgentKind.PLANNER, AgentKind.CODER -> "claude-opus-5-5"
        }
    }

    companion object {
        fun parse(s: String): ProviderKind? = entries.firstOrNull { it.id == s.lowercase() }
    }
}

/** Unknown `TINYAGENT_*_PROVIDER` value — a startup error. */
class UnknownProviderError(val variable: String, val value: String) :
    RuntimeException("unknown provider '$value' in $variable (expected openai | anthropic)")

/** API key for a resolved provider is unset — raised at the first request. */
class MissingKeyError(val variable: String) : RuntimeException("$variable not set")

data class AgentConfig(val agent: AgentKind, val provider: ProviderKind, val model: String) {
    companion object {
        fun resolve(agent: AgentKind, env: (String) -> String? = System::getenv): AgentConfig {
            fun lookup(vararg names: String): Pair<String, String>? =
                names.firstNotNullOfOrNull { n -> env(n)?.takeIf { it.isNotBlank() }?.let { n to it } }

            val upper = agent.name
            val provider = lookup("TINYAGENT_${upper}_PROVIDER", "TINYAGENT_PROVIDER")
                ?.let { (name, value) -> ProviderKind.parse(value) ?: throw UnknownProviderError(name, value) }
                ?: ProviderKind.OPENAI
            val model = lookup("TINYAGENT_${upper}_MODEL", "TINYAGENT_MODEL")?.second
                ?: provider.defaultModel(agent)
            return AgentConfig(agent, provider, model)
        }

        /** Resolve all three agents up front so a bad provider value fails at startup. */
        fun resolveAll(env: (String) -> String? = System::getenv): Map<AgentKind, AgentConfig> =
            AgentKind.entries.associateWith { resolve(it, env) }
    }
}
