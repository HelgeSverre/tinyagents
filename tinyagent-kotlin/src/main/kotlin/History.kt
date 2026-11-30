import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.buildJsonObject
import kotlinx.serialization.json.contentOrNull
import kotlinx.serialization.json.intOrNull
import kotlinx.serialization.json.jsonPrimitive
import kotlinx.serialization.json.put

// SPEC §Rebuilding a request from the log + §Safe buffer + read_history.
//
// The request for an agent is a pure function of the log: take that agent's
// entries, keep the newest ones that fit the token budget (the safe buffer),
// repair, and tell the model where the rest is (the history manifest).
// Nothing is ever summarized; older entries stay reachable via `read_history`.

const val SAFE_BUFFER_RATIO = 0.30
private const val INTERRUPTED = "[tool call interrupted: no result recorded]"

/** Provider-neutral messages plus the manifest line that goes after the system prompt. */
data class Request(val messages: List<JsonObject>, val manifest: String)

fun safeBufferBudget(contextWindow: Int): Int = (contextWindow * SAFE_BUFFER_RATIO).toInt()

fun buildRequest(log: List<IndexedEntry>, agent: String, budget: Int): Request {
    val own = ownEntries(log, agent)

    // Safe buffer: newest first while the running total fits; stop at the first entry that doesn't.
    var used = 0
    var start = own.size
    while (start > 0 && (start == own.size || used + own[start - 1].tokens <= budget)) {
        used += own[start - 1].tokens
        start--
    }
    // Rule 0: the request opens on a user turn.
    fun isUser(ie: IndexedEntry) = (ie.entry as? Entry.Message)?.role == "user"
    while (start < own.size && !isUser(own[start])) start++
    // One turn bigger than the whole budget: still send it from its user message.
    if (start == own.size) start = own.indexOfLast(::isUser).coerceAtLeast(0)
    val kept = own.subList(start, own.size)

    val total = log.size
    val manifest = if (start == 0) {
        "# History\nThe session log has entries 0..${total - 1}; all of your own entries are already in this conversation."
    } else {
        val first = kept.firstOrNull()?.index ?: total
        "# History\nThe session log has entries 0..${total - 1}; entries 0..${first - 1} are not in this conversation " +
            "(they fell out of the safe buffer). Call read_history to fetch them."
    }
    return Request(repair(kept.mapNotNull { it.entry }), manifest)
}

/**
 * The entries a request for `agent` is built from. Rule 1: inside a
 * `delegate_start`…`delegate_end` span only the delegate's own entries
 * count, so a caller never sees its sub-agent's turns (even untagged ones).
 */
private fun ownEntries(log: List<IndexedEntry>, agent: String): List<IndexedEntry> {
    val spans = ArrayDeque<String>()
    return log.filter { ie ->
        when (val e = ie.entry) {
            is Entry.DelegateStart -> false.also { spans.addLast(e.to) }
            is Entry.DelegateEnd -> false.also { spans.removeLastOrNull() }
            is Entry.Message -> (spans.lastOrNull() ?: agent) == agent && e.agent == agent
            is Entry.ToolUse -> (spans.lastOrNull() ?: agent) == agent && e.agent == agent
            is Entry.ToolResult -> (spans.lastOrNull() ?: agent) == agent && (e.agent == agent || e.agent.isEmpty())
            is Entry.SessionStart, null -> false
        }
    }
}

/**
 * Rules 2–4 over the kept entries, producing Anthropic-shaped
 * `{role, content}` messages. Rule 5 (merge same-role messages) is
 * Anthropic-only and lives in its `toWire`. Standalone `tool_use` entries
 * are skipped: calls come from the assistant message's content.
 */
private fun repair(entries: List<Entry>): List<JsonObject> {
    val out = mutableListOf<JsonObject>()
    val seenCalls = HashSet<String>()
    val pending = LinkedHashMap<String, JsonObject?>()   // call_id → its result, in call order

    fun flushResults() {
        if (pending.isEmpty()) return
        out += message("user", pending.map { (callId, r) -> r ?: toolResultBlock(callId, INTERRUPTED, true) })
        pending.clear()
    }

    for (e in entries) when (e) {
        is Entry.Message -> {
            flushResults()
            val content = e.content.filter { b ->
                val o = b as? JsonObject ?: return@filter false
                if (o.str("type") != "tool_use") return@filter true
                val callId = o.str("id") ?: return@filter false
                seenCalls.add(callId).also { fresh -> if (fresh && e.role == "assistant") pending[callId] = null }
            }
            if (content.isNotEmpty()) out += message(e.role, content)
        }
        is Entry.ToolResult -> if (e.callId in pending && pending[e.callId] == null) {
            pending[e.callId] = toolResultBlock(e.callId, e.content, e.isError)
        }
        else -> Unit
    }
    flushResults()
    return out
}

private fun JsonObject.str(k: String) = this[k]?.jsonPrimitive?.contentOrNull

private fun message(role: String, content: List<JsonElement>) = buildJsonObject {
    put("role", role)
    put("content", JsonArray(content))
}

private fun toolResultBlock(callId: String, content: String, isError: Boolean) = buildJsonObject {
    put("type", "tool_result")
    put("tool_use_id", callId)
    put("content", content)
    if (isError) put("is_error", true)
}

// ---------- read_history ----------

private const val PREVIEW_CHARS = 200

/** SPEC §read_history: rendered ~200-char summaries from entry `offset`, or one full entry. */
fun readHistory(log: List<IndexedEntry>, args: JsonObject): ToolResult {
    val total = log.size
    args["expand_index"]?.jsonPrimitive?.intOrNull?.let { i ->
        val ie = log.getOrNull(i) ?: return ToolResult.error("expand_index $i out of range (entries 0..${total - 1})")
        return ToolResult(ie.raw, summary = "1 entries")
    }
    val offset = (args["offset"]?.jsonPrimitive?.intOrNull ?: 0).coerceIn(0, total)
    val limit = (args["limit"]?.jsonPrimitive?.intOrNull ?: 20).coerceIn(1, 200)
    val types = (args["types"] as? JsonArray)?.mapNotNull { it.jsonPrimitive.contentOrNull }?.toSet().orEmpty()
    val role = args["role"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotEmpty() }
    val query = args["query"]?.jsonPrimitive?.contentOrNull?.takeIf { it.isNotEmpty() }

    val hits = log.asSequence().drop(offset).filter { ie ->
        val e = ie.entry ?: return@filter false
        (types.isEmpty() || e.type in types) &&
            (role == null || (e is Entry.Message && e.role == role)) &&
            (query == null || ie.raw.contains(query, ignoreCase = true))
    }.take(limit).toList()

    val body = buildString {
        append("session log: entries 0..${total - 1} ($total total); ${hits.size} shown from index $offset")
        for (ie in hits) append("\n[").append(ie.index).append("] ").append(preview(ie.entry!!))
    }
    return ToolResult(body, summary = "${hits.size} entries")
}

val Entry.type: String
    get() = when (this) {
        is Entry.SessionStart -> "session_start"
        is Entry.Message -> "message"
        is Entry.ToolUse -> "tool_use"
        is Entry.ToolResult -> "tool_result"
        is Entry.DelegateStart -> "delegate_start"
        is Entry.DelegateEnd -> "delegate_end"
    }

/** One line: time, type, metadata, then up to 200 chars of content. */
private fun preview(e: Entry): String {
    val (meta, text) = when (e) {
        is Entry.SessionStart -> "agent=${e.agent} model=${e.model}" to "cwd=${e.cwd} git_branch=${e.gitBranch ?: "null"}"
        is Entry.Message -> {
            val calls = e.content.filterIsInstance<JsonObject>().filter { it.str("type") == "tool_use" }
                .joinToString(" ") { "[tool_use ${it.str("name")} ${it["input"]}]" }
            "${e.role} agent=${e.agent}" + (e.stopReason?.let { " stop=$it" } ?: "") to
                listOf(extractText(e.content), calls).filter { it.isNotEmpty() }.joinToString(" ")
        }
        is Entry.ToolUse -> "agent=${e.agent} ${e.name}" to e.input.toString()
        is Entry.ToolResult -> "agent=${e.agent}" + (if (e.isError) " error" else "") to e.content
        is Entry.DelegateStart -> "${e.from}→${e.to}" to e.brief
        is Entry.DelegateEnd -> "${e.from}→${e.to}" to e.summary
    }
    val flat = text.replace(Regex("\\s+"), " ").trim()
    val clipped = if (flat.length > PREVIEW_CHARS) flat.take(PREVIEW_CHARS) + "…" else flat
    return "${e.ts} ${e.type} $meta: $clipped"
}
