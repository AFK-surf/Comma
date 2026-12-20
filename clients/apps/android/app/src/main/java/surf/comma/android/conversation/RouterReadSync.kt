package surf.comma.android.conversation

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import org.json.JSONObject
import surf.comma.android.auth.ConversationScope
import surf.comma.android.core.CoreApi

/**
 * Moves the server's Router Chat read position (`notifications.readRouter`) to the newest Router reply the member saw
 * in the main chat, as iOS and the desktop do, so the unread count and the badges on the member's other devices come
 * down. Only while the main chat itself is on screen: a thread page over it reads that thread instead
 * (`routerThreads.markRead`).
 *
 * Each reply is confirmed once per read scope: `main` while thread replies stay folded, `all` once the member shows them
 * inline, when the same newest reply is confirmed again so the thread replies before it are read too. A failed call
 * confirms nothing and is tried again on the next change; another account, Workspace or chat starts over.
 */
internal class RouterReadSync(
    private val scope: CoroutineScope,
    /** Sends the read position; true once the server took it. */
    private val read: suspend (group: String, messageId: String, readScope: String) -> Boolean,
) {
    /** One confirmation: the chat it is for, the reply, and the read scope. */
    internal data class Key(
        val accountId: String,
        val workspaceId: String,
        val groupId: String,
        val conversationId: String,
        val messageId: String,
        val readScope: String,
    )

    private var chat: ConversationScope? = null
    private var confirmed: Key? = null
    private var sending: Key? = null
    private var job: Job? = null

    /** The reply the server last took, for tests. */
    internal val lastConfirmed: Key? get() = confirmed

    /**
     * The main chat's [state], whether it is [visible] (open, in front, no thread page over it), and whether thread
     * replies show inline ([showsAll]). Call on every change of any of them.
     */
    fun update(state: ConversationState, visible: Boolean, showsAll: Boolean) {
        val next = state.scope
        if (next == null || !sameChat(next, chat)) {
            chat = next
            confirmed = null
            sending = null
            job?.cancel()
            job = null
        }
        if (next == null || !visible) return
        // The scope of the window the member sees: until it follows a changed setting, the replies it shows.
        val readScope = state.appliedScope?.takeIf { it == SCOPE_MAIN || it == SCOPE_ALL }
            ?: if (showsAll) SCOPE_ALL else SCOPE_MAIN
        val reply = newestReply(state) ?: return
        val key = Key(next.accountId, next.workspaceId, next.groupId, next.conversationId, reply.messageId, readScope)
        if (key == confirmed || key == sending) return
        job?.cancel()
        sending = key
        job = scope.launch {
            val ok = try {
                read(key.groupId, key.messageId, key.readScope)
            } catch (cancelled: CancellationException) {
                throw cancelled
            } catch (_: Exception) {
                false
            }
            if (sending != key) return@launch
            sending = null
            if (ok) confirmed = key
        }
    }

    private fun sameChat(a: ConversationScope, b: ConversationScope?) = b != null && a.accountId == b.accountId &&
        a.workspaceId == b.workspaceId && a.groupId == b.groupId && a.conversationId == b.conversationId

    companion object {
        const val SCOPE_MAIN = "main"
        const val SCOPE_ALL = "all"

        /** The newest reply the server has: Comma's or a platform's, never the member's, with its place in the chat. */
        internal fun newestReply(state: ConversationState): ChatMessage? = state.timeline.asSequence()
            .mapNotNull { (it as? TimelineEntry.Message)?.message }
            .filter { it.role == ChatRole.ASSISTANT && it.seq > 0 && it.messageId.isNotBlank() }
            .maxByOrNull { it.seq }

        /** Through the client core. */
        fun core(core: CoreApi): suspend (String, String, String) -> Boolean = { group, messageId, readScope ->
            core.call("notifications.readRouter", JSONObject().put("group", group).put("messageId", messageId)
                .put("scope", readScope))
            true
        }
    }
}
