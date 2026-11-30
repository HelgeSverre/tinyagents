import kotlinx.serialization.EncodeDefault
import kotlinx.serialization.ExperimentalSerializationApi
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.json.Json
import java.nio.file.Files
import java.nio.file.Path
import java.nio.file.StandardCopyOption
import java.util.UUID
import kotlin.io.path.isRegularFile
import kotlin.io.path.listDirectoryEntries
import kotlin.io.path.name
import kotlin.io.path.readText

// SPEC §Data model → Tasks: one active `tasks-<uuid>.json` per session under
// `sessions/<ulid>/`. Creating a new list moves the previous one into
// `sessions/<ulid>/archive/`. The task file is the only state — nothing
// points at it; "active" means "the one `tasks-*.json` in the directory".

@Serializable
enum class TaskStatus {
    @SerialName("pending") PENDING,
    @SerialName("in_progress") IN_PROGRESS,
    @SerialName("done") DONE,
    @SerialName("skipped") SKIPPED;

    val id: String get() = name.lowercase()

    companion object {
        fun parse(s: String): TaskStatus? = entries.firstOrNull { it.id == s }
    }
}

@Serializable
data class TaskItem(val id: String, val status: TaskStatus, val text: String)

@OptIn(ExperimentalSerializationApi::class)
@Serializable
data class TaskFile(
    val id: String,
    @SerialName("session_id") val sessionId: String,
    @SerialName("created_at") val createdAt: String,
    @SerialName("updated_at") val updatedAt: String,
    val title: String,
    @EncodeDefault val items: List<TaskItem> = emptyList(),
) {
    /** `{{task}}` and `task_list`: markdown checklist. */
    fun markdown(): String = buildString {
        append("## ").append(title)
        for (item in items) {
            val box = when (item.status) {
                TaskStatus.PENDING -> "[ ]"
                TaskStatus.IN_PROGRESS -> "[~]"
                TaskStatus.DONE -> "[x]"
                TaskStatus.SKIPPED -> "[-]"
            }
            append("\n- ").append(box).append(' ').append(item.id).append(' ').append(item.text)
        }
    }
}

private val taskJson = Json { prettyPrint = true; ignoreUnknownKeys = true }

class TaskStore(private val sessionId: String) {
    private val dir: Path = SessionPaths.dir.resolve(sessionId)

    private fun activeFile(): Path? =
        if (!Files.isDirectory(dir)) null
        else dir.listDirectoryEntries("tasks-*.json").filter { it.isRegularFile() }.maxByOrNull { Files.getLastModifiedTime(it) }

    fun active(): TaskFile? = activeFile()?.let { runCatching { taskJson.decodeFromString<TaskFile>(it.readText()) }.getOrNull() }

    /** `task_get_active`: the active file's JSON verbatim, or null. */
    fun activeJson(): String? = activeFile()?.let { runCatching { it.readText().trimEnd() }.getOrNull() }

    fun create(title: String, texts: List<String>): TaskFile {
        SessionPaths.ensureDir(dir)
        activeFile()?.let { prior ->
            val archive = dir.resolve("archive")
            SessionPaths.ensureDir(archive)
            Files.move(prior, archive.resolve(prior.name), StandardCopyOption.REPLACE_EXISTING)
        }
        val now = timestamp()
        val list = TaskFile(
            id = UUID.randomUUID().toString(),
            sessionId = sessionId,
            createdAt = now,
            updatedAt = now,
            title = title,
            items = texts.mapIndexed { i, t -> TaskItem("t${i + 1}", TaskStatus.PENDING, t) },
        )
        save(dir.resolve("tasks-${list.id}.json"), list)
        return list
    }

    /** Apply `change` to item `id` of the active list. Errors are messages for the model. */
    fun update(id: String, change: (TaskItem) -> TaskItem): Result<TaskFile> {
        val file = activeFile() ?: return Result.failure(IllegalStateException("no active task list; call task_create first"))
        val list = active() ?: return Result.failure(IllegalStateException("active task list is unreadable: $file"))
        if (list.items.none { it.id == id }) {
            return Result.failure(IllegalArgumentException("no task '$id' (ids: ${list.items.joinToString(", ") { it.id }})"))
        }
        val updated = list.copy(updatedAt = timestamp(), items = list.items.map { if (it.id == id) change(it) else it })
        save(file, updated)
        return Result.success(updated)
    }

    private fun save(file: Path, list: TaskFile) {
        val tmp = file.resolveSibling(".${file.name}.tmp")
        Files.writeString(tmp, taskJson.encodeToString(TaskFile.serializer(), list) + "\n")
        SessionPaths.restrict(tmp)
        Files.move(tmp, file, StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
    }
}

/** `{{task}}`: the active list as markdown, or "none". */
fun taskSnapshot(sessionId: String): String = TaskStore(sessionId).active()?.markdown() ?: "none"
