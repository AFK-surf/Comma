package surf.comma.android.chat.live

import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import surf.comma.android.chat.model.TimelineBlockKinds
import surf.comma.android.conversation.ConversationState
import surf.comma.android.conversation.ReplyDraft
import surf.comma.android.conversation.TimelineEntry
import surf.comma.android.conversation.display
import surf.comma.android.conversation.readThreadSummary
import surf.comma.android.conversation.replyOf
import surf.comma.android.conversation.summaryJson

// Invented test data only.
class ThreadTimelineTest {
    private val router = ThreadPresentation(selfName = "You")

    private fun canonical(seq: Long, actor: String, text: String, requestId: String? = null, summary: JSONObject? = null,
                          configure: JSONObject.() -> Unit = {}): TimelineEntry {
        val json = JSONObject().put("message_id", "msg_test_$seq").put("seq", seq).put("actor_type", actor)
            .put("content", JSONArray().put(JSONObject().put("type", "text").put("text", text)))
            .put("created_at", 1_700_000_000_000L + seq)
            .apply { requestId?.let { put("client_request_id", it) }; if (actor == "agent") put("agent_id", "agt_test_1") }
            .apply(configure)
        val message = display(json)!!.copy(threadSummary = readThreadSummary(summary))
        return TimelineEntry.Message(message.clientRequestId?.let { "r:$it" } ?: "m:${message.messageId}", message)
    }

    private fun state(vararg entries: TimelineEntry, scope: String?, awaiting: Boolean = false) =
        ConversationState(conversationId = "cnv_test_main", timeline = entries.toList(), appliedScope = scope,
            reply = replyOf(null, awaiting, entries.toList()))

    private fun bars(timeline: LiveTimeline) = timeline.rows.filter { it.cardKind == LiveRowKinds.THREAD_REPLIES }
        .map { ThreadBarPayload.decode(it.cardPayload)!! }

    @Test fun `a folded Router Chat shows a root's thread bar right under it, on its side`() {
        val timeline = mapConversation(state(
            canonical(1, "user", "Can you move the review?", requestId = "req-1",
                summary = summaryJson(root = "msg_test_1", count = 3, preview = "Moved it to Friday.")),
            canonical(10, "agent", "Anything else?"),
            scope = "main",
        ), threads = router)

        val bar = bars(timeline).single()
        assertEquals("msg_test_1", bar.rootMessageId)
        assertEquals(3, bar.replyCount)
        assertTrue(bar.unread)
        assertEquals(listOf(true to "Comma", false to "Lin Example"), bar.faces.map { it.agent to it.name })
        // A Router Chat has only the Router and the member: its bar shows no faces.
        assertFalse(bar.showFaces)
        val rows = timeline.rows
        val barIndex = rows.indexOfFirst { it.cardKind == LiveRowKinds.THREAD_REPLIES }
        assertEquals("Can you move the review?", rows[barIndex - 1].text)
        assertEquals(surf.comma.android.chat.model.ChatRole.USER, rows[barIndex].role)
        assertEquals("r:req-1", timeline.rowEntries[rows[barIndex].id])
    }

    @Test fun `a muted thread's bar shows no unread dot, and a card waiting on the member says so`() {
        val timeline = mapConversation(state(
            canonical(1, "user", "Plan the trip", requestId = "req-1",
                summary = summaryJson(root = "msg_test_1", muted = true, pendingCard = true)),
            scope = "main",
        ), threads = router)
        val bar = bars(timeline).single()
        assertEquals(false, bar.unread)
        assertTrue(bar.muted)
        assertTrue(bar.pendingCard)
    }

    @Test fun `a reply streaming into a folded thread shows on its bar, not as the main chat's typing bubble`() {
        val draft = ReplyDraft("rk", listOf("msg_test_1"), "d1", 1, "Looking", ended = false, threadRootMessageId = "msg_test_1")
        val timeline = mapConversation(state(
            canonical(1, "user", "Can you move the review?", requestId = "req-1"),
            TimelineEntry.Draft(draft.key, draft),
            scope = "main", awaiting = true,
        ), threads = router)
        val bar = bars(timeline).single()
        assertTrue(bar.streaming)
        assertEquals(0, bar.replyCount)
        assertTrue(timeline.rows.none { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
    }

    @Test fun `a reply streaming into a thread whose root scrolled out of the window shows no typing bubble either`() {
        val draft = ReplyDraft("rk", listOf("msg_test_1"), "d1", 1, "Looking", ended = false, threadRootMessageId = "msg_test_1")
        // Only later messages are in the window; the root that the reply streams into is not.
        val timeline = mapConversation(state(
            canonical(10, "agent", "Anything else?"),
            canonical(11, "user", "Not now", requestId = "req-11"),
            TimelineEntry.Draft(draft.key, draft),
            scope = "main", awaiting = true,
        ), threads = router)
        assertTrue(bars(timeline).isEmpty())
        assertTrue(timeline.rows.none { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
        // A reply streaming into the main chat still shows the typing bubble.
        val main = ReplyDraft("rk", listOf("msg_test_11"), "d1", 1, "Looking", ended = false, threadRootMessageId = null)
        val mainTimeline = mapConversation(state(
            canonical(10, "agent", "Anything else?"),
            canonical(11, "user", "Not now", requestId = "req-11"),
            TimelineEntry.Draft(main.key, main),
            scope = "main", awaiting = true,
        ), threads = router)
        assertTrue(mainTimeline.rows.any { it.cardKind == TimelineBlockKinds.LIVE_STATUS })
    }

    private fun request(id: String, source: String?, createdAt: Long) = surf.comma.android.conversation.AgentRequest(id,
        surf.comma.android.conversation.AgentRequestStatus.PENDING, null, expiresAt = null, createdAt = createdAt,
        sourceMessageId = source, provider = "github", reason = "Book rooms from your calendar.",
        authorizationUrl = "https://github.com/login/oauth/authorize?state=s", account = null)

    private fun requestCards(timeline: LiveTimeline) = timeline.rows.filter { it.cardKind == LiveRowKinds.AGENT_REQUEST }
        .map { decodeAgentRequest(it.cardPayload)!!.id }.toSet()

    @Test fun `the folded Router Chat leaves a thread's requests to its page and keeps every other one`() {
        // msg_test_3's first reply is streaming into its thread: it is a thread's root before its summary counts one.
        val draft = ReplyDraft("rk", listOf("msg_test_3"), "d1", 1, "Looking", ended = false, threadRootMessageId = "msg_test_3")
        val entries = arrayOf(
            canonical(1, "user", "Move the review", requestId = "req-1", summary = summaryJson(root = "msg_test_1", count = 2)),
            canonical(2, "agent", "Which room?"),
            canonical(3, "user", "Book a room", requestId = "req-3"),
            TimelineEntry.Draft(draft.key, draft),
        )
        val requests = listOf(
            request("cap-root", "msg_test_1", 1), request("cap-reply", "msg_test_9", 2),
            request("cap-streaming", "msg_test_3", 3), request("cap-main", "msg_test_2", 4), request("cap-unsourced", null, 5),
        )
        val folded = mapConversation(state(*entries, scope = "main"), requests = requests, threads = router)
        assertEquals(setOf("cap-main", "cap-unsourced"), requestCards(folded))
        // Replies inline, or a Task's conversation: nothing is a thread's alone, every request shows.
        val all = requests.map { it.id }.toSet()
        assertEquals(all, requestCards(mapConversation(state(*entries, scope = "all"), requests = requests, threads = router)))
        assertEquals(all, requestCards(mapConversation(state(*entries, scope = "main"), requests = requests)))
    }

    @Test fun `a Task's conversation and a Router Chat showing all its replies never fold`() {
        val entries = arrayOf(
            canonical(1, "user", "Can you move the review?", requestId = "req-1", summary = summaryJson(root = "msg_test_1")),
            canonical(2, "agent", "Done.") { put("thread_root_message_id", "msg_test_1"); put("reply_to_message_id", "msg_test_1") },
        )
        // A Task (no presentation) folds nothing even if the core were to say `main`.
        assertTrue(bars(mapConversation(state(*entries, scope = "main"))).isEmpty())
        // The Router Chat with thread replies shown inline: no bar, the reply is in the main chat.
        val inline = mapConversation(state(*entries, scope = "all"), threads = router)
        assertTrue(bars(inline).isEmpty())
        assertTrue(inline.rows.any { it.text == "Done." })
    }

    @Test fun `with replies inline, a person's reply resuming an earlier thread quotes its root so the thread stays reachable`() {
        val entries = arrayOf(
            canonical(1, "user", "Can you move the review?", requestId = "req-1"),
            canonical(2, "agent", "Done.") { put("thread_root_message_id", "msg_test_1"); put("reply_to_message_id", "msg_test_1") },
            canonical(3, "user", "Book a table", requestId = "req-3"),
            canonical(4, "user", "Make it Friday", requestId = "req-4") {
                put("thread_root_message_id", "msg_test_1"); put("reply_to_message_id", "msg_test_1")
            },
        )
        val inline = mapConversation(state(*entries, scope = "all"), threads = router)
        val resumed = inline.rows.single { it.text == "Make it Friday" }
        assertEquals("msg_test_1", resumed.replyPreviewTargetMessageId)
        assertEquals("Can you move the review?", resumed.replyPreviewText)
        // A Task's conversation keeps quoting only the Agent's replies, as before.
        assertNull(mapConversation(state(*entries, scope = null)).rows.single { it.text == "Make it Friday" }.replyPreviewText)
    }

    @Test fun `in the Router Chat a quote names its thread's root even when it shows another message of the thread`() {
        // The root is not in the window read: the quote falls back to the message replied to, a reply of the thread.
        val entries = arrayOf(
            canonical(2, "agent", "Done.") { put("thread_root_message_id", "msg_test_1"); put("reply_to_message_id", "msg_test_1") },
            canonical(3, "user", "Book a table", requestId = "req-3"),
            canonical(4, "user", "Make it Friday", requestId = "req-4") {
                put("thread_root_message_id", "msg_test_1"); put("reply_to_message_id", "msg_test_2")
            },
        )
        val inline = mapConversation(state(*entries, scope = "all"), threads = router)
        val resumed = inline.rows.single { it.text == "Make it Friday" }
        assertEquals("Done.", resumed.replyPreviewText)
        assertEquals("msg_test_1", resumed.replyPreviewTargetMessageId)
    }
}
