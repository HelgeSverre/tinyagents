// SPEC §Configuration + §Providers → Resolution.
//
// Every agent resolves its own (provider, model) pair from the environment:
//   provider: TINYAGENT_<AGENT>_PROVIDER → TINYAGENT_PROVIDER → openai
//   model:    TINYAGENT_<AGENT>_MODEL    → TINYAGENT_MODEL    → provider default
//
// Two enums + one data class. The defaults table is an exhaustive `when`
// over both enums, so adding a provider or agent fails to compile until the
// table is filled in. `env` is injected so resolution is a pure function.

typealias Env = (String) -> String?

/** Process environment where an empty value counts as unset (SPEC §Configuration). */
val processEnv: Env = { name -> System.getenv(name)?.takeIf { it.isNotEmpty() } }

/** Usage or configuration error — every entrypoint maps it to exit 2. */
class ConfigError(message: String) : RuntimeException(message)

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

data class AgentConfig(val agent: AgentKind, val provider: ProviderKind, val model: String) {
    companion object {
        fun resolve(agent: AgentKind, env: Env = processEnv): AgentConfig {
            fun lookup(vararg names: String): Pair<String, String>? =
                names.firstNotNullOfOrNull { n -> env(n)?.let { n to it } }

            val upper = agent.name
            val provider = lookup("TINYAGENT_${upper}_PROVIDER", "TINYAGENT_PROVIDER")
                ?.let { (name, value) ->
                    ProviderKind.parse(value)
                        ?: throw ConfigError("unknown provider '$value' in $name (expected openai | anthropic)")
                }
                ?: ProviderKind.OPENAI
            val model = lookup("TINYAGENT_${upper}_MODEL", "TINYAGENT_MODEL")?.second
                ?: provider.defaultModel(agent)
            return AgentConfig(agent, provider, model)
        }
    }
}

/** Everything read from the environment at startup. Keys are not part of it. */
data class Settings(
    val agents: Map<AgentKind, AgentConfig>,
    val contextWindow: Int,
) {
    operator fun get(agent: AgentKind): AgentConfig = agents.getValue(agent)

    /**
     * SPEC §Providers: before the first request and before anything is
     * written, check the key of every provider any agent resolves to.
     */
    fun requireKeys(env: Env = processEnv) {
        val missing = agents.values.map { it.provider }.distinct().firstOrNull { env(it.keyVar) == null }
        if (missing != null) {
            val who = agents.values.filter { it.provider == missing }.joinToString(", ") { it.agent.id }
            throw ConfigError("${missing.keyVar} not set ($who resolves to provider '${missing.id}')")
        }
    }

    companion object {
        fun load(env: Env = processEnv): Settings {
            val window = env("TINYAGENT_CONTEXT_WINDOW")?.let {
                it.toIntOrNull()?.takeIf { n -> n > 0 }
                    ?: throw ConfigError("TINYAGENT_CONTEXT_WINDOW must be a positive integer, got '$it'")
            } ?: 1_000_000
            return Settings(AgentKind.entries.associateWith { AgentConfig.resolve(it, env) }, window)
        }
    }
}
