package surf.comma.android.inbox

import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.list.TaskListFilter
import surf.comma.android.workspace.wireMillis

/**
 * The Inbox's read, unread and cleared state. The server keeps no per-member notification state, so these
 * are facts about this device: the client core's marks (`taskReviewSeen`, `inboxUnread`, `inboxDeleted`), kept
 * with the account. Each mark records the item's revision (Unix milliseconds) when it was made, as the desktop's
 * revision marks do:
 * - `seen`: the member viewed the Task. A Needs review Task that updates afterwards reads as unread again.
 * - `unread`: the member marked the row unread. It stays until the row is read.
 * - `cleared`: the row is hidden until the Task or People item updates past the mark, so new activity brings it back.
 */
data class InboxMarks(
    val seen: Map<String, Long> = emptyMap(),
    val unread: Map<String, Long> = emptyMap(),
    val cleared: Map<String, Long> = emptyMap(),
) {
    /** Hidden until the Task updates past the revision it was cleared at. */
    fun isCleared(task: TaskSummary): Boolean = isCleared(task.id, task.updatedAt)

    /** Hidden until an Inbox entry (`task-request-sent:<id>`, `people-joined:<grantId>`) updates past its mark. */
    fun isCleared(id: String, revision: Long): Boolean = cleared[id]?.let { revision <= it } ?: false

    /** Marked unread by the member, or a Needs review Task not viewed since it last updated. */
    fun isUnread(task: TaskSummary): Boolean {
        if (unread.containsKey(task.id)) return true
        if (task.bucket != TaskStatusBucket.NEEDS_REVIEW) return false
        return seen[task.id]?.let { task.updatedAt > it } ?: true
    }

    fun markSeen(task: TaskSummary) = copy(seen = mark(seen, listOf(task)))

    /** Clears the dot without opening the rows: drops their unread marks and records them as seen. */
    fun markRead(tasks: List<TaskSummary>) = copy(unread = unread - tasks.map { it.id }.toSet(), seen = mark(seen, tasks))

    fun markUnread(tasks: List<TaskSummary>) = copy(unread = mark(unread, tasks))

    /** Hides these rows until their Tasks update again. Nothing on the server changes. */
    fun clear(tasks: List<TaskSummary>) = copy(cleared = mark(cleared, tasks))

    fun undoClear(tasks: List<TaskSummary>) = copy(cleared = cleared - tasks.map { it.id }.toSet())

    /** Hides non-task entries (`task-request-sent:<id>`, `people-joined:<grantId>`) until their revision advances. */
    fun clearEntries(entries: List<Pair<String, Long>>): InboxMarks {
        if (entries.isEmpty()) return this
        val next = cleared.toMutableMap()
        for ((id, revision) in entries) if ((next[id] ?: Long.MIN_VALUE) < revision) next[id] = revision
        return copy(cleared = next)
    }

    /** Restores non-task entries hidden by [clearEntries], for Undo. */
    fun undoClearIds(ids: Collection<String>): InboxMarks = if (ids.isEmpty()) this else copy(cleared = cleared - ids.toSet())

    companion object {
        /** Records each Task's revision; a mark never moves backwards. */
        private fun mark(marks: Map<String, Long>, tasks: List<TaskSummary>): Map<String, Long> {
            val next = marks.toMutableMap()
            for (task in tasks) if ((next[task.id] ?: Long.MIN_VALUE) < task.updatedAt) next[task.id] = task.updatedAt
            return next
        }
    }
}

/** Incoming Task Request waiting in the Inbox (`taskRequests.incoming`). */
data class InboxIncomingRequest(
    val id: String,
    val title: String,
    val senderId: String?,
    val senderName: String,
    /** Unix milliseconds. */
    val createdAtMillis: Long,
) {
    val entryId: String get() = "task-request:$id"
}

/** Pending Collaborative Task invitation waiting in the Inbox (`collaborations`). */
data class InboxCollaborationInvite(
    val id: String,
    val title: String,
    val hostId: String?,
    val hostName: String,
    /** Unix milliseconds. */
    val invitedAtMillis: Long,
) {
    val entryId: String get() = "collaboration:$id"
}

/** Sent Task Request tracked in the Inbox (`taskRequests.sent`, excluding `withdrawn`). */
data class InboxSentRequest(
    val id: String,
    val title: String,
    val recipientName: String,
    val status: String,
    val taskStatus: String?,
    /** Unix milliseconds (revision for `inboxDeleted`). */
    val updatedAtMillis: Long,
) {
    val entryId: String get() = "task-request-sent:$id"
    val isPending: Boolean get() = status == "pending"
}

/** Person-joined notification (`taskRequests.grants` with `status == "active"` and `from_invite == true`). */
data class InboxPeopleJoined(
    val id: String,
    val granteeId: String,
    val granteeName: String,
    /** Unix milliseconds (revision for `inboxDeleted`). */
    val acceptedAtMillis: Long,
) {
    val entryId: String get() = "people-joined:$id"
}

/** Snapshot of People/Request items projected into the Inbox alongside Tasks. */
data class InboxPeopleData(
    val incoming: List<InboxIncomingRequest> = emptyList(),
    val invitations: List<InboxCollaborationInvite> = emptyList(),
    val sent: List<InboxSentRequest> = emptyList(),
    val joined: List<InboxPeopleJoined> = emptyList(),
) {
    val hasWaiting: Boolean get() = incoming.isNotEmpty() || invitations.isNotEmpty()

    companion object {
        val EMPTY = InboxPeopleData()
    }
}

/** A single row in the merged chronological Inbox feed. */
sealed interface InboxEntry {
    val entryId: String
    val timestampMillis: Long

    val clearableEntry: Pair<String, Long>?
        get() = when (this) {
            is SentRequest -> if (!request.isPending) request.entryId to request.updatedAtMillis else null
            is PeopleJoined -> joined.entryId to joined.acceptedAtMillis
            else -> null
        }

    data class Task(val task: TaskSummary) : InboxEntry {
        override val entryId: String get() = "task:${task.id}"
        override val timestampMillis: Long get() = wireMillis(task.changedAt)
    }

    data class IncomingRequest(val request: InboxIncomingRequest) : InboxEntry {
        override val entryId: String get() = request.entryId
        override val timestampMillis: Long get() = request.createdAtMillis
    }

    data class CollaborationInvite(val invite: InboxCollaborationInvite) : InboxEntry {
        override val entryId: String get() = invite.entryId
        override val timestampMillis: Long get() = invite.invitedAtMillis
    }

    data class SentRequest(val request: InboxSentRequest) : InboxEntry {
        override val entryId: String get() = request.entryId
        override val timestampMillis: Long get() = request.updatedAtMillis
    }

    data class PeopleJoined(val joined: InboxPeopleJoined) : InboxEntry {
        override val entryId: String get() = joined.entryId
        override val timestampMillis: Long get() = joined.acceptedAtMillis
    }
}

/** Why the Inbox shows no rows. */
sealed interface InboxEmptyState {
    /** Nothing has finished or needed review yet. */
    data object NothingYet : InboxEmptyState
    /** Every notification was cleared, or read while showing unread only. */
    data object CaughtUp : InboxEmptyState
    /** The filter hides this many rows that the default Inbox shows. */
    data class Filtered(val hidden: Int) : InboxEmptyState
}

/**
 * The Inbox as a projection of the loaded Task list and People/Request topics, matching the desktop's Inbox rail:
 * Tasks that finished or wait on the member plus incoming requests, collaboration invitations, sent requests and
 * people-joined notices, newest first, never archived Tasks or rows the member cleared.
 */
object InboxProjection {
    /** Needs review, Done, and Cancelled (which includes Failed). In progress and Backlog stay one filter away. */
    val DEFAULT_FILTER = TaskListFilter(statuses = setOf(TaskStatusBucket.NEEDS_REVIEW, TaskStatusBucket.DONE, TaskStatusBucket.CANCELLED))

    fun listed(tasks: List<TaskSummary>, marks: InboxMarks): List<TaskSummary> =
        tasks.filter { !it.isArchived && !marks.isCleared(it) }

    fun rows(tasks: List<TaskSummary>, marks: InboxMarks, filter: TaskListFilter, unreadOnly: Boolean = false): List<TaskSummary> =
        listed(tasks, marks).filter { filter.matches(it) && (!unreadOnly || marks.isUnread(it)) }
            .sortedByDescending { it.changedAt }

    /**
     * Non-task entries that pass [filter], [unreadOnly], and `inboxDeleted` marks:
     * - Any non-default status/platform filter hides request/invitation/joined rows.
     * - `unreadOnly` keeps pending incoming requests and collaboration invitations, hiding sent and joined rows.
     */
    fun peopleEntries(
        people: InboxPeopleData,
        marks: InboxMarks,
        filter: TaskListFilter,
        unreadOnly: Boolean = false,
    ): List<InboxEntry> {
        if (filter != DEFAULT_FILTER) return emptyList()
        val out = mutableListOf<InboxEntry>()
        people.incoming.forEach { out += InboxEntry.IncomingRequest(it) }
        people.invitations.forEach { out += InboxEntry.CollaborationInvite(it) }
        if (!unreadOnly) {
            people.sent.filter { it.status != "withdrawn" && !marks.isCleared(it.entryId, it.updatedAtMillis) }
                .forEach { out += InboxEntry.SentRequest(it) }
            people.joined.filter { !marks.isCleared(it.entryId, it.acceptedAtMillis) }
                .forEach { out += InboxEntry.PeopleJoined(it) }
        }
        return out
    }

    /** Merged Tasks and People/Request entries, newest first. */
    fun entries(
        tasks: List<TaskSummary>,
        people: InboxPeopleData,
        marks: InboxMarks,
        filter: TaskListFilter,
        unreadOnly: Boolean = false,
    ): List<InboxEntry> {
        val taskEntries = rows(tasks, marks, filter, unreadOnly).map { InboxEntry.Task(it) }
        val extraEntries = peopleEntries(people, marks, filter, unreadOnly)
        return (taskEntries + extraEntries).sortedWith(
            compareByDescending<InboxEntry> { it.timestampMillis }.thenBy { it.entryId }
        )
    }

    fun hasUnread(tasks: List<TaskSummary>, marks: InboxMarks): Boolean = listed(tasks, marks).any(marks::isUnread)

    fun hasUnread(tasks: List<TaskSummary>, people: InboxPeopleData, marks: InboxMarks): Boolean =
        people.hasWaiting || hasUnread(tasks, marks)

    fun emptyState(tasks: List<TaskSummary>, marks: InboxMarks, filter: TaskListFilter): InboxEmptyState =
        emptyState(tasks, InboxPeopleData.EMPTY, marks, filter)

    fun emptyState(
        tasks: List<TaskSummary>,
        people: InboxPeopleData,
        marks: InboxMarks,
        filter: TaskListFilter,
    ): InboxEmptyState {
        if (filter != DEFAULT_FILTER) {
            val hidden = entries(tasks, people, marks, DEFAULT_FILTER).size
            if (hidden > 0) return InboxEmptyState.Filtered(hidden)
        }
        val arrivedTask = tasks.any { !it.isArchived && DEFAULT_FILTER.matches(it) }
        val arrivedPeople = people.incoming.isNotEmpty() || people.invitations.isNotEmpty() ||
            people.sent.any { it.status != "withdrawn" } || people.joined.isNotEmpty()
        return if (arrivedTask || arrivedPeople) InboxEmptyState.CaughtUp else InboxEmptyState.NothingYet
    }

    fun hidesRead(
        tasks: List<TaskSummary>,
        people: InboxPeopleData,
        marks: InboxMarks,
        filter: TaskListFilter,
        unreadOnly: Boolean,
    ): Boolean = unreadOnly && entries(tasks, people, marks, filter).isNotEmpty()
}
