package surf.comma.android.conversation

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.mapNotNull
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.auth.ConversationScope
import surf.comma.android.core.CoreApi
import surf.comma.android.core.CoreError
import surf.comma.android.core.TopicValue
import java.util.IdentityHashMap
import java.util.UUID

/** Reads the core's `ChatThreadSummary`; null for anything that is not one. */
internal fun readThreadSummary(json: JSONObject?): ThreadSummary? {
    json ?: return null
    val root = json.string("rootMessageId") ?: return null
    val last = json.string("lastReplyMessageId") ?: return null
    val participants = json.optJSONArray("participants")
    return ThreadSummary(
        rootMessageId = root,
        rootSeq = json.optLongOrNull("rootSeq") ?: 0,
        replyCount = (json.optLongOrNull("replyCount") ?: 0).toInt(),
        lastReplySeq = json.optLongOrNull("lastReplySeq") ?: 0,
        lastReplyMessageId = last,
        lastReplyAt = json.optLongOrNull("lastReplyAt") ?: 0,
        participants = if (participants == null) emptyList() else (0 until participants.length()).mapNotNull { index ->
            val item = participants.optJSONObject(index) ?: return@mapNotNull null
            ThreadParticipant(item.string("actorType") ?: return@mapNotNull null, item.string("userId"), item.string("agentId"),
                item.string("authorName"), item.string("platformSource"))
        },
        hasPendingCard = json.optBoolean("hasPendingCard"),
        unread = json.optBoolean("unread"),
        muted = json.optBoolean("muted"),
        readSeq = json.optLongOrNull("readSeq") ?: 0,
        lastReplyPreview = json.string("lastReplyPreview"),
        lastReplyActorType = json.string("lastReplyActorType"),
        lastReplyPlatformSource = json.string("lastReplyPlatformSource"),
        rootPreview = json.string("rootPreview"),
        rootActorType = json.string("rootActorType"),
        rootPlatformSource = json.string("rootPlatformSource"),
        rootCreatedAt = json.optLongOrNull("rootCreatedAt"),
        taskTitle = surf.comma.android.tasks.data.wireText(json, "taskTitle", "task_title"),
        taskConversationId = surf.comma.android.tasks.data.wireText(json, "taskConversationId", "task_conversation_id"),
    )
}

/** Whether [a] and [b] are the same account's Router Chat in the same Workspace: a thread opened in one stays in it. */
fun sameRouterChat(a: ConversationScope?, b: ConversationScope?): Boolean = a != null && b != null &&
    a.accountId == b.accountId && a.workspaceId == b.workspaceId && a.groupId == b.groupId && a.conversationId == b.conversationId

enum class ThreadsStatus { LOADING, READY, ERROR, NOT_FOUND }

/** The Router Chat's active threads, newest reply first, as the core's `routerThreads` topic says. */
data class RouterThreadList(
    val status: ThreadsStatus = ThreadsStatus.LOADING,
    val items: List<ThreadSummary> = emptyList(),
    val hasMore: Boolean = false,
    val loadingMore: Boolean = false,
    val unreadThreadCount: Int = 0,
    val error: String? = null,
)

/** One thread's page, as the core's `routerThreadMessages` topic says. */
data class RouterThreadDetail(
    val status: ThreadsStatus = ThreadsStatus.LOADING,
    val root: ChatMessage? = null,
    val summary: ThreadSummary? = null,
    /** The replies, oldest first; the root is apart in [root]. */
    val messages: List<ChatMessage> = emptyList(),
    val pending: List<PendingMessage> = emptyList(),
    /** The Agent's reply streaming into this thread. */
    val reply: ReplyDraft? = null,
    val hasOlder: Boolean = false,
    val loadingOlder: Boolean = false,
    /** The thread composer's words as the core keeps them. */
    val draft: String = "",
) {
    /**
     * The page as a conversation the chat's own rows read: the root, then the replies, then the sends still on their
     * way and the reply streaming in. Timeline keys match the main chat's, so a send keeps its row once it lands.
     */
    fun asConversation(scope: ConversationScope?): ConversationState {
        val timeline = ArrayList<TimelineEntry>(messages.size + pending.size + 2)
        val keys = HashSet<String>()
        fun add(message: ChatMessage) {
            val preferred = message.clientRequestId?.let(::requestKey)
            val key = if (preferred != null && keys.add(preferred)) preferred else "m:${message.messageId}".also { keys += it }
            timeline += TimelineEntry.Message(key, message)
        }
        root?.let(::add)
        messages.forEach { if (it.messageId != root?.messageId) add(it) }
        pending.forEach { send -> requestKey(send.clientRequestId).takeIf { it !in keys }?.let { timeline += TimelineEntry.Pending(it, send) } }
        reply?.let { timeline += TimelineEntry.Draft(it.key, it) }
        val streaming = reply != null && !reply.ended
        val waiting = pending.any { it.status == PendingStatus.SENDING }
        return ConversationState(
            groupId = scope?.groupId,
            conversationId = scope?.conversationId,
            timeline = timeline,
            cacheLoaded = status != ThreadsStatus.LOADING || root != null,
            hasOlder = hasOlder,
            loadingOlder = loadingOlder,
            reply = ReplyState(coming = streaming || waiting, thinking = waiting && !streaming, streaming = streaming),
            draft = draft,
            scope = scope,
        )
    }
}

/**
 * The Router Chat's threads through the client core: the `routerThreads` list, each thread's `routerThreadMessages`,
 * and the `routerThreads.*` calls. Only the Router Chat (`user_chat`) has threads; a Task's conversation never comes
 * here. Every call names the Workspace, Group and Router conversation of [ConversationScope], so a value or a call can
 * never cross Workspaces.
 */
class RouterThreads(private val core: CoreApi?, private val newRequestId: () -> String = { UUID.randomUUID().toString() }) {
    private fun target(scope: ConversationScope): JSONObject = JSONObject().put("workspace", scope.workspaceId)
        .put("group", scope.groupId).put("conversation", scope.conversationId)

    /** The active threads of [scope]'s Router Chat; [unreadOnly] keeps those with unread replies. */
    fun list(scope: ConversationScope, unreadOnly: Boolean = false): Flow<RouterThreadList> {
        val running = core ?: return emptyFlow()
        val topic = target(scope).put("topic", "routerThreads").apply { if (unreadOnly) put("unreadOnly", "true") }
        return running.subscribe(topic, ::readList).mapNotNull { (it as? TopicValue.Value)?.value }
    }

    /** One thread's page: its root, replies, sends on their way, the reply streaming in and the composer's words. */
    fun thread(scope: ConversationScope, rootMessageId: String): Flow<RouterThreadDetail> {
        val running = core ?: return emptyFlow()
        val topic = target(scope).put("topic", "routerThreadMessages").put("rootMessageId", rootMessageId)
        val reader = ThreadReader(scope)
        return running.subscribe(topic, reader::read).mapNotNull { (it as? TopicValue.Value)?.value }
    }

    suspend fun refresh(scope: ConversationScope, unreadOnly: Boolean = false) =
        call("routerThreads.refresh", target(scope).apply { if (unreadOnly) put("unreadOnly", true) }) != null

    suspend fun loadMore(scope: ConversationScope, unreadOnly: Boolean = false) =
        call("routerThreads.loadMore", target(scope).apply { if (unreadOnly) put("unreadOnly", true) }) != null

    suspend fun loadOlder(scope: ConversationScope, rootMessageId: String) =
        call("routerThreads.loadOlder", target(scope).put("rootMessageId", rootMessageId)) != null

    /** Keeps the thread composer's words in the core (on this device, per thread). */
    suspend fun setDraft(scope: ConversationScope, rootMessageId: String, draft: String) =
        call("routerThreads.setDraft", target(scope).put("rootMessageId", rootMessageId).put("draft", draft)) != null

    /**
     * Sends [text] into the thread. The core shows it at once as being sent and keeps it there until the server's
     * echo replaces it; the client request id is returned, or null when the core refused.
     */
    suspend fun send(scope: ConversationScope, rootMessageId: String, text: String, clientRequestId: String = newRequestId()): String? =
        call("routerThreads.send", target(scope).put("rootMessageId", rootMessageId).put("text", text)
            .put("clientRequestId", clientRequestId))?.let { clientRequestId }

    /** Reads the thread up to [readSeq]. The core sends a watermark only once and only forward. */
    suspend fun markRead(scope: ConversationScope, rootMessageId: String, readSeq: Long) =
        call("routerThreads.markRead", target(scope).put("rootMessageId", rootMessageId).put("readSeq", readSeq)) != null

    suspend fun markUnread(scope: ConversationScope, rootMessageId: String) =
        call("routerThreads.markRead", target(scope).put("rootMessageId", rootMessageId).put("unread", true)) != null

    suspend fun setMuted(scope: ConversationScope, rootMessageId: String, muted: Boolean) =
        call("routerThreads.setMuted", target(scope).put("rootMessageId", rootMessageId).put("muted", muted)) != null

    suspend fun markAllRead(scope: ConversationScope) = call("routerThreads.markAllRead", target(scope)) != null

    private suspend fun call(name: String, params: JSONObject): Any? {
        val running = core ?: return null
        return try {
            running.call(name, params) ?: Unit
        } catch (e: CancellationException) {
            throw e
        } catch (_: CoreError) {
            null
        }
    }

    private fun readList(value: Any?): RouterThreadList {
        val json = value as? JSONObject ?: return RouterThreadList()
        val items = json.optJSONArray("items")
        return RouterThreadList(
            status = status(json.optString("status")),
            items = if (items == null) emptyList() else (0 until items.length()).mapNotNull { readThreadSummary(items.optJSONObject(it)) },
            hasMore = json.optBoolean("hasMore"),
            loadingMore = json.optBoolean("loadingMore"),
            unreadThreadCount = json.optInt("unreadThreadCount"),
            error = json.string("error"),
        )
    }

    /** Keeps what it read of each message: the core hands the same object for a message that did not change. */
    private class ThreadReader(scope: ConversationScope) {
        private val chat = ChatViewReader(scope, scope.conversationId)
        private var read = IdentityHashMap<JSONObject, ChatMessage?>()

        fun read(value: Any?): RouterThreadDetail {
            val json = value as? JSONObject ?: return RouterThreadDetail()
            val next = IdentityHashMap<JSONObject, ChatMessage?>()
            fun message(item: JSONObject): ChatMessage? =
                (if (read.containsKey(item)) read[item] else chat.readMessage(item)).also { next[item] = it }
            val root = json.optJSONObject("root")?.let(::message)
            val messages = objects(json.optJSONArray("messages")).mapNotNull(::message)
            read = next
            val draft = json.optJSONObject("assistantDraft")?.let { draft ->
                ReplyDraft(draft.optString("responseKey"), strings(draft.optJSONArray("sourceMessageIds")),
                    draft.optString("draftId"), draft.optLongOrNull("revision"), draft.optString("text"),
                    ended = draft.optString("status") == "completed", threadRootMessageId = draft.string("threadRootMessageId"))
            }
            return RouterThreadDetail(
                status = status(json.optString("status")),
                root = root,
                summary = readThreadSummary(json.optJSONObject("summary")),
                messages = messages,
                pending = objects(json.optJSONArray("pending")).mapNotNull(chat::readPending),
                reply = draft,
                hasOlder = json.optBoolean("hasOlder"),
                loadingOlder = json.optBoolean("loadingOlder"),
                draft = json.optString("draft"),
            )
        }

        private fun objects(array: JSONArray?): List<JSONObject> =
            if (array == null) emptyList() else (0 until array.length()).mapNotNull(array::optJSONObject)

        private fun strings(array: JSONArray?): List<String> =
            if (array == null) emptyList() else (0 until array.length()).mapNotNull { array.opt(it) as? String }
    }

    private companion object {
        fun status(value: String) = when (value) {
            "ready" -> ThreadsStatus.READY
            "error" -> ThreadsStatus.ERROR
            "not-found" -> ThreadsStatus.NOT_FOUND
            else -> ThreadsStatus.LOADING
        }
    }
}
