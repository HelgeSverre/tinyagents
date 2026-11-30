import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonObjectBuilder
import kotlinx.serialization.json.add
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.put
import kotlinx.serialization.json.putJsonArray
import kotlinx.serialization.json.putJsonObject

// SPEC §Tool catalog. Sealed-class ADT + `when`: this file holds names,
// schemas and the result shape; `ToolRunner.kt` holds the side-effecting
// bodies. `task_*` is four tools on the wire, so the catalog has ten objects.

/** Builds the `properties` object of an input schema. */
class Props(private val b: JsonObjectBuilder) {
    private fun prop(name: String, type: String, doc: String, extra: JsonObjectBuilder.() -> Unit = {}) =
        b.putJsonObject(name) { put("type", type); put("description", doc); extra() }

    fun string(name: String, doc: String) = prop(name, "string", doc)
    fun int(name: String, doc: String) = prop(name, "integer", doc)
    fun bool(name: String, doc: String) = prop(name, "boolean", doc)
    fun enum(name: String, doc: String, values: List<String>) =
        prop(name, "string", doc) { putJsonArray("enum") { values.forEach { add(it) } } }
    fun strings(name: String, doc: String) =
        prop(name, "array", doc) { putJsonObject("items") { put("type", "string") } }
}

sealed class Tool(
    val toolName: String,
    val description: String,
    private val required: List<String> = emptyList(),
    private val properties: Props.() -> Unit = {},
) {
    /** Anthropic-shaped schema: `{name, description, input_schema}`. */
    fun schema(): JsonObject = buildJsonObject {
        put("name", toolName)
        put("description", description)
        putJsonObject("input_schema") {
            put("type", "object")
            putJsonObject("properties") { Props(this).properties() }
            putJsonArray("required") { required.forEach { add(it) } }
        }
    }

    data object Read : Tool(
        "read",
        "Read a UTF-8 text file. Returns up to `limit` lines starting at line `offset`. Binary files are rejected.",
        listOf("path"),
        {
            string("path", "Absolute or relative path to the file.")
            int("offset", "Zero-based line offset to start from. Defaults to 0.")
            int("limit", "Maximum number of lines to return. Defaults to 2000.")
        },
    )

    data object Write : Tool(
        "write",
        "Write a UTF-8 text file, creating parent directories. Overwrites any existing file. Returns `{bytes_written}`.",
        listOf("path", "content"),
        {
            string("path", "Destination path. Parents are created if missing.")
            string("content", "File contents (UTF-8).")
        },
    )

    data object Bash : Tool(
        "bash",
        "Run a command under `bash -c`, stdout+stderr merged. Output is truncated at 100 KB / 2000 lines; " +
            "the process tree is killed on timeout. The output ends with `exit=<n>`; a non-zero exit is not a tool error.",
        listOf("command"),
        {
            string("command", "Command line passed to `bash -c`.")
            int("timeout_s", "Timeout in seconds. Defaults to 120.")
        },
    )

    data object Grep : Tool(
        "grep",
        "Search files for a regex with ripgrep (respects .gitignore); falls back to `grep -R`.",
        listOf("pattern"),
        {
            string("pattern", "Regular expression to search for.")
            string("path", "Root path to search. Defaults to the working directory.")
            string("glob", "Optional glob to filter file names.")
            bool("case_insensitive", "Case-insensitive match.")
        },
    )

    data object ReadHistory : Tool(
        "read_history",
        "Read this session's log, which may be older than your context. Returns one ~200-char summary per " +
            "entry, prefixed with its index, starting at entry index `offset`; or one full entry with `expand_index`.",
        properties = {
            int("offset", "First entry index to consider. Defaults to 0.")
            int("limit", "Maximum number of entries to return. Defaults to 20.")
            strings("types", "Only these entry types (session_start, message, tool_use, tool_result, delegate_start, delegate_end).")
            string("role", "Only messages with this role (user or assistant).")
            string("query", "Only entries whose rendered summary line contains this text (case-insensitive).")
            int("expand_index", "Return this single entry in full instead of summaries.")
        },
    )

    data object TaskCreate : Tool(
        "task_create",
        "Create the session's task list (archives any previous one). Items start as `pending`, with ids t1, t2, ….",
        listOf("title", "items"),
        {
            string("title", "Title of the task list.")
            strings("items", "Task texts, one concrete verifiable outcome each.")
        },
    )

    data object TaskUpdate : Tool(
        "task_update",
        "Update one task in the active list: its status and/or its text.",
        listOf("id"),
        {
            string("id", "Task id, e.g. t2.")
            enum("status", "New status.", TaskStatus.entries.map { it.id })
            string("text", "New task text.")
        },
    )

    data object TaskList : Tool("task_list", "Return the active task list as markdown.")

    data object TaskGetActive : Tool("task_get_active", "Return the active task file as raw JSON, or `null` when there is none.")

    data object Delegate : Tool(
        "delegate",
        "Run another agent on a brief and return its final answer. explorer: fast read-only reconnaissance. " +
            "planner: designs a plan as tasks. You cannot delegate to yourself.",
        listOf("agent", "brief"),
        {
            enum("agent", "The agent to run.", DELEGATE_TARGETS.map { it.id })
            string("brief", "What the agent should do and return, self-contained.")
        },
    )

    companion object {
        val all: List<Tool> by lazy {
            listOf(Bash, Grep, Read, Write, ReadHistory, TaskCreate, TaskUpdate, TaskList, TaskGetActive, Delegate)
        }

        fun byName(name: String): Tool? = all.firstOrNull { it.toolName == name }

        /** SPEC §Agents toolsets. */
        fun forAgent(agent: AgentKind): List<Tool> {
            val tasks = listOf(TaskCreate, TaskUpdate, TaskList, TaskGetActive)
            return when (agent) {
                AgentKind.EXPLORER -> listOf(Bash, Grep, Read, ReadHistory)
                AgentKind.PLANNER -> listOf(Grep, Read, ReadHistory) + tasks + Delegate
                AgentKind.CODER -> listOf(Bash, Grep, Read, Write, ReadHistory) + tasks + Delegate
            }
        }
    }
}

/** `delegate`'s `agent` values (SPEC §Tool catalog): coder is never a sub-agent. */
val DELEGATE_TARGETS = listOf(AgentKind.EXPLORER, AgentKind.PLANNER)

/**
 * Result returned by every tool. `content` goes into the `tool_result`
 * entry; `summary` is the transcript's `→ <result summary>` when the tool
 * has one (SPEC §Transcript format), else the renderer derives it.
 */
data class ToolResult(
    val content: String,
    val isError: Boolean = false,
    val truncated: Boolean = false,
    val originalBytes: Long = 0L,
    val summary: String? = null,
) {
    fun toJson(): JsonObject = buildJsonObject {
        put("content", content)
        put("is_error", isError)
        put("truncated", truncated)
        put("original_bytes", originalBytes)
    }

    companion object {
        val CANCELLED = ToolResult("[cancelled by user]", isError = true, summary = "cancelled")
        fun error(message: String) = ToolResult(message, isError = true)
    }
}
