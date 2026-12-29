package surf.comma.android.tasks

/**
 * Where a task stands: the section the client core folds the server's free-form status into, the same on every client.
 * The order of the constants carries no meaning; the core orders the list ([TaskSection]).
 */
enum class TaskStatusBucket(val wireName: String) {
    IN_PROGRESS("in_progress"),
    NEEDS_REVIEW("needs_review"),
    DONE("done"),
    CANCELLED("cancelled"),
    LOOPS("loops"),
    ARCHIVED("archived"),
    ;

    companion object {
        /** The bucket the core names; in progress for one it does not, since every new task starts there. */
        fun of(wireName: String?): TaskStatusBucket = entries.firstOrNull { it.wireName == wireName } ?: IN_PROGRESS

        /** The bucket a raw server task status folds into (matches `@comma/i18n` `taskStatusBucket`). */
        fun fromTaskStatus(status: String): TaskStatusBucket = when (status.trim().lowercase()) {
            "archived" -> ARCHIVED
            "cancelled", "canceled", "failed", "error" -> CANCELLED
            "closed", "completed", "done", "success", "succeeded", "terminal" -> DONE
            "escalated", "needs_review", "ready_for_review", "review", "waiting_for_review" -> NEEDS_REVIEW
            else -> IN_PROGRESS
        }
    }
}

/** A label from the group's task-label catalog. [color] is a preset name or `#rrggbb`. */
data class TaskLabel(
    val id: String,
    val name: String,
    val color: String,
)

/**
 * Where a Task a station hosts runs, as the client core lists it: its station's chat ([station], [thread]) in
 * [workspace], and what this device knows of the machine.
 */
data class TaskHost(
    val workspace: String,
    val station: String,
    val thread: Long,
    /** The machine's name; null where this device knows none. */
    val machine: String? = null,
    /** Whether the machine is online; null where this device knows none. */
    val online: Boolean? = null,
)

/** Compact model identity for a Task row: platform built-in, catalog model, or station runtime. */
data class TaskModelSummary(
    val kind: String,
    val name: String? = null,
    val provider: String? = null,
    val vendor: String? = null,
) {
    /** Vendor key understood by [surf.comma.android.shell.ModelLogos]. */
    val resolvedVendor: String?
        get() {
            if (kind == "platform") return "comma"
            vendor?.trim()?.lowercase()?.takeIf(String::isNotEmpty)?.let { return it }
            when (provider?.trim()?.lowercase()) {
                "claude" -> return "anthropic"
                "codex" -> return "openai"
                "gemini" -> return "google"
            }
            val raw = name?.trim()?.lowercase() ?: return null
            val bare = raw.substringAfterLast('/')
            return when {
                bare.startsWith("claude") -> "anthropic"
                bare.startsWith("gpt") || bare.startsWith("o1") || bare.startsWith("o3") ||
                    bare.startsWith("o4") || bare.startsWith("codex") -> "openai"
                bare.startsWith("gemini") -> "google"
                bare.startsWith("deepseek") -> "deepseek"
                bare.startsWith("grok") -> "xai"
                bare.startsWith("qwen") -> "qwen"
                bare.startsWith("kimi") -> "kimi"
                bare.startsWith("glm") -> "glm"
                bare.startsWith("minimax") -> "minimax"
                bare.startsWith("mistral") -> "mistral"
                bare.startsWith("llama") || bare.startsWith("meta") -> "meta"
                else -> null
            }
        }

    /** Short model name for display beside the vendor logo. */
    fun displayName(builtinLabel: String): String? = when (kind) {
        "platform" -> builtinLabel
        "catalog" -> name?.takeIf(String::isNotBlank)
        "runtime" -> name?.takeIf(String::isNotBlank) ?: when (provider?.trim()?.lowercase()) {
            "claude" -> "Claude"
            "codex" -> "Codex"
            "gemini" -> "Gemini"
            else -> provider?.takeIf(String::isNotBlank)
        }
        else -> null
    }
}

/** One task as the list surfaces show it, as the client core says it. */
data class TaskSummary(
    val id: String,
    val title: String,
    /** The section its status folds into. */
    val bucket: TaskStatusBucket,
    /** Latest progress line while the task runs; null when there is nothing to report. */
    val progress: String? = null,
    val labelIds: List<String> = emptyList(),
    /** Milliseconds since the epoch; 0 when unknown. */
    val updatedAt: Long = 0L,
    val createdAt: Long = 0L,
    /** The server's `archive_availability.allowed`; null when the source did not say. */
    val archiveAllowed: Boolean? = null,
    /** It stopped because it failed: in the cancelled section, but said so. */
    val failed: Boolean = false,
    /** The server's free-form status, e.g. `active`, `ready_for_review`; empty when the source did not say. */
    val status: String = "",
    /** The review the member accepts with Mark as done; 0 when there is none. */
    val reviewVersion: Long = 0L,
    /** Where the Task was asked for: `slack`, `telegram`, `comma`…; null when unknown. */
    val origin: String? = null,
    /** The device a Task asked for in Comma came from: `ios`, `android`, `macos`…; null when unknown. */
    val clientPlatform: String? = null,
    /** The Task runs on a schedule; scheduled Tasks cannot be accepted or ended by hand. */
    val scheduled: Boolean = false,
    /** Milliseconds since the epoch while archived; 0 otherwise. */
    val archivedAt: Long = 0L,
    /** The section the Task was archived from. */
    val archivedFrom: TaskStatusBucket? = null,
    /** When the Task last changed, in milliseconds since the epoch; 0 when unknown. */
    val changedAt: Long = 0L,
    /** Where a Task a station hosts runs. Null for any other. */
    val host: TaskHost? = null,
    /** What the core says this Task cannot take (`archive`, `pin`, `share`): not offered. */
    val unsupported: Set<String> = emptySet(),
    /** A Collaborative Task the member hosts: the User ids of the people it was started with; empty for any other. */
    val together: List<String> = emptyList(),
    /** How many people that Task has now, its host included; [together] names only the first 8. 0 when not said. */
    val togetherCount: Int = 0,
    /** The Group this Task lives in (may differ from the workspace home Group for an isolated Collaborative Task). */
    val groupId: String? = null,
    /** The model running this Task, when known. */
    val model: TaskModelSummary? = null,
    /** Display name of the sender who submitted this `task_request` Task, when known. */
    val requestedByName: String? = null,
    /** Where that sender's avatar is read (a `files.read` source, as JSON), when known. */
    val requestedByAvatar: String? = null,
    /** The words of the Router Chat thread the Task was started from, when it was started from one. */
    val originThreadPreview: String? = null,
    /** That thread's root message, when known. */
    val originThreadRootMessageId: String? = null,
    /** In a Collaborative Task, the newest message a member wrote, when known. */
    val latestCollabMessage: CollabLatestMessage? = null,
    /** What the Task's Worker said last, when known. */
    val latestAgentText: String? = null,
    /** The Comma App linked to this build Task, when active and visible to the member. */
    val miniApp: TaskMiniApp? = null,
    /** True when this Task's primary deliverable is generating or editing an image. */
    val imageGeneration: Boolean = false,
) {
    val isArchived: Boolean get() = bucket == TaskStatusBucket.ARCHIVED || archivedAt > 0

    /** The section a list shows: an archived Task keeps the one it was archived from, else In progress. */
    val listBucket: TaskStatusBucket
        get() = if (isArchived) archivedFrom ?: TaskStatusBucket.IN_PROGRESS else bucket

    /** The desktop's Done: accepting the result of a Task in review. */
    val canAcceptReview: Boolean get() = bucket == TaskStatusBucket.NEEDS_REVIEW && reviewVersion > 0 && !scheduled

    /** A member can end the Task by hand. The server also refuses Workflow and Triage Tasks. */
    val canSetStatus: Boolean
        get() = !isArchived && (bucket == TaskStatusBucket.IN_PROGRESS || bucket == TaskStatusBucket.NEEDS_REVIEW) &&
            updatedAt > 0 && !scheduled

}

/** A member's newest message in a Collaborative Task: who wrote it, when known, and its words. */
data class CollabLatestMessage(val userId: String? = null, val userName: String? = null, val text: String)

/** The Comma App a build Task creates or updates, projected onto its summary. */
data class TaskMiniApp(val appId: String, val name: String, val latestVersion: Int)

/** Everything the full task list needs from one read. */
data class TaskSnapshot(
    val tasks: List<TaskSummary>,
    /** The group's label catalog, in catalog order. */
    val labels: List<TaskLabel>,
) {
    companion object {
        val EMPTY = TaskSnapshot(emptyList(), emptyList())
    }
}
