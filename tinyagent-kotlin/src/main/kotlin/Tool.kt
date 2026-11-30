import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonArray
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject

// Step 5: Tool catalog.
//
// SPEC §Tool catalog — four tools (`read`, `write`, `bash`, `grep`) with a
// uniform `ToolResult` shape and JSON schemas ready to publish via the
// Anthropic `messages.create` `tools` field (wired at step 6).
//
// Language bet: sealed-class ADT + `when`. `Tool` enumerates the four known
// tools; `ToolRunner.run(name, args)` dispatches by name and returns a
// `ToolResult`. Keeping the ADT + dispatch split across two files (`Tool.kt`
// for types/schemas, `ToolRunner.kt` for side-effecting implementations)
// lets step 6 depend on `Tool.kt` without pulling in the subprocess +
// filesystem code paths.

// ---------- Sealed ADT ----------

/**
 * Known tools. Each object carries its own JSON schema builder so the catalog
 * list is `Tool.all.map { it.schema() }` — no registry, no reflection.
 */
sealed class Tool {
    abstract val toolName: String
    abstract val description: String
    abstract fun schema(): JsonObject

    object Read : Tool() {
        override val toolName = "read"
        override val description =
            "Read a UTF-8 text file from disk. Returns up to `limit` lines " +
                    "starting at `offset`. Binary files are rejected with a clear error."

        override fun schema(): JsonObject = buildJsonObject {
            put("name", toolName)
            put("description", description)
            putJsonObject("input_schema") {
                put("type", "object")
                putJsonObject("properties") {
                    putJsonObject("path") {
                        put("type", "string")
                        put("description", "Absolute or relative path to the file.")
                    }
                    putJsonObject("offset") {
                        put("type", "integer")
                        put("description", "Zero-based line offset to start from. Defaults to 0.")
                    }
                    putJsonObject("limit") {
                        put("type", "integer")
                        put("description", "Maximum number of lines to return. Defaults to 2000.")
                    }
                }
                putJsonArray("required") { add("path") }
            }
        }
    }

    object Write : Tool() {
        override val toolName = "write"
        override val description =
            "Write a UTF-8 text file to disk, creating parent directories as " +
                    "needed. Overwrites any existing file. Returns `{bytes_written}`."

        override fun schema(): JsonObject = buildJsonObject {
            put("name", toolName)
            put("description", description)
            putJsonObject("input_schema") {
                put("type", "object")
                putJsonObject("properties") {
                    putJsonObject("path") {
                        put("type", "string")
                        put("description", "Destination path. Parents are created if missing.")
                    }
                    putJsonObject("content") {
                        put("type", "string")
                        put("description", "File contents (UTF-8).")
                    }
                }
                putJsonArray("required") {
                    add("path")
                    add("content")
                }
            }
        }
    }

    object Bash : Tool() {
        override val toolName = "bash"
        override val description =
            "Run a command under `bash -c`. Streams stdout+stderr merged. " +
                    "Truncates output at 100 KB or 2000 lines. Kills the process tree on timeout."

        override fun schema(): JsonObject = buildJsonObject {
            put("name", toolName)
            put("description", description)
            putJsonObject("input_schema") {
                put("type", "object")
                putJsonObject("properties") {
                    putJsonObject("command") {
                        put("type", "string")
                        put("description", "Command line passed to `bash -c`.")
                    }
                    putJsonObject("timeout_s") {
                        put("type", "integer")
                        put("description", "Timeout in seconds. Defaults to 120.")
                    }
                }
                putJsonArray("required") { add("command") }
            }
        }
    }

    object Grep : Tool() {
        override val toolName = "grep"
        override val description =
            "Search files for a regex. Prefers ripgrep (`rg`) with .gitignore " +
                    "awareness; falls back to `grep -R`."

        override fun schema(): JsonObject = buildJsonObject {
            put("name", toolName)
            put("description", description)
            putJsonObject("input_schema") {
                put("type", "object")
                putJsonObject("properties") {
                    putJsonObject("pattern") {
                        put("type", "string")
                        put("description", "Regular expression to search for.")
                    }
                    putJsonObject("path") {
                        put("type", "string")
                        put("description", "Root path to search. Defaults to CWD.")
                    }
                    putJsonObject("glob") {
                        put("type", "string")
                        put("description", "Optional glob to filter file names (rg --glob).")
                    }
                    putJsonObject("case_insensitive") {
                        put("type", "boolean")
                        put("description", "Case-insensitive match.")
                    }
                }
                putJsonArray("required") { add("pattern") }
            }
        }
    }

    companion object {
        /** All tools, in catalog order. Wired into the Messages API `tools` field at step 6. */
        val all: List<Tool> = listOf(Read, Write, Bash, Grep)

        /** Lookup by name. Returns null for unknown names. */
        fun byName(name: String): Tool? = when (name) {
            Read.toolName -> Read
            Write.toolName -> Write
            Bash.toolName -> Bash
            Grep.toolName -> Grep
            else -> null
        }

        /** SPEC §Agents toolsets, restricted to the tools implemented so far. */
        fun forAgent(agent: AgentKind): List<Tool> = when (agent) {
            AgentKind.EXPLORER -> listOf(Bash, Grep, Read)
            AgentKind.PLANNER -> listOf(Grep, Read)
            AgentKind.CODER -> listOf(Bash, Grep, Read, Write)
        }

        /** Full catalog as a JSON array — ready to drop into the request body. */
        fun catalogJson(): JsonElement = buildJsonArray {
            for (t in all) add(t.schema())
        }
    }
}

// ---------- Unified result ----------

/**
 * Result returned by every tool. `content` is always a string (error payload
 * included) so callers can route it straight into a `tool_result` content
 * block. `originalBytes` tracks the pre-truncation payload size so the UI
 * can show "read 120 KB (truncated to 100 KB)".
 */
data class ToolResult(
    val content: String,
    val isError: Boolean = false,
    val truncated: Boolean = false,
    val originalBytes: Long = 0L,
) {
    fun toJson(): JsonObject = buildJsonObject {
        put("content", content)
        put("is_error", isError)
        put("truncated", truncated)
        put("original_bytes", originalBytes)
    }
}
