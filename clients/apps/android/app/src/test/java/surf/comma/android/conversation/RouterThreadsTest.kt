package surf.comma.android.conversation

import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import surf.comma.android.auth.ConversationScope
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue
import java.util.concurrent.CopyOnWriteArrayList

// All identifiers and text below are invented test data.
private const val WORKSPACE = "wsp_test_1"
private const val ROOT = "msg_test_1"

private fun routerScope(workspace: String = WORKSPACE, generation: Long = 1) =
    ConversationScope(generation, "usr_test_a", GROUP, CHAT, workspace)

/** A `ChatThreadSummary` as the core sends it. */
internal fun summaryJson(
    root: String = ROOT,
    count: Int = 3,
    unread: Boolean = true,
    muted: Boolean = false,
    pendingCard: Boolean = false,
    preview: String = "Moved the review to Friday.",
) = JSONObject().put("rootMessageId", root).put("rootSeq", 1).put("replyCount", count).put("lastReplySeq", 9)
    .put("lastReplyMessageId", "msg_test_9").put("lastReplyAt", 1_700_000_100_000L).put("hasPendingCard", pendingCard)
    .put("unread", unread).put("muted", muted).put("readSeq", 4).put("lastReplyPreview", preview)
    .put("lastReplyActorType", "agent").put("rootPreview", "Can you move the review?").put("rootCreatedAt", 1_700_000_000_001L)
    .put("participants", JSONArray()
        .put(JSONObject().put("actorType", "agent").put("agentId", "agt_test_1").put("authorName", "Comma"))
        .put(JSONObject().put("actorType", "user").put("userId", "usr_test_a").put("authorName", "Lin Example")))

class RouterThreadsTest {
    @Test fun `a root's thread summary, a thread reply's root and the window's scope are read from the topic`() {
        val root = message(1, "user", "Can you move the review?")
        val reply = message(2, "agent", "Done.") { put("thread_root_message_id", ROOT) }
        val state = viewState(listOf(root, reply)).put("unreadThreadCount", 2).put("threadsIndexed", true).put("appliedScope", "main")
        state.getJSONArray("serverMessages").getJSONObject(0).put("threadSummary", summaryJson())
        state.put("assistantDraft", JSONObject().put("responseKey", "rk").put("sourceMessageIds", JSONArray().put(ROOT))
            .put("draftId", "d1").put("text", "Typing").put("status", "streaming").put("threadRootMessageId", ROOT))

        val read = ChatViewReader(scope(1), CHAT).read(viewValue(state))

        assertEquals(2, read.unreadThreadCount)
        assertEquals(true, read.threadsIndexed)
        assertEquals("main", read.appliedScope)
        val messages = read.timeline.filterIsInstance<TimelineEntry.Message>().map { it.message }
        val summary = messages.first().threadSummary!!
        assertEquals(ROOT, summary.rootMessageId)
        assertEquals(3, summary.replyCount)
        assertEquals("Moved the review to Friday.", summary.lastReplyPreview)
        assertEquals(1_700_000_100_000L, summary.lastReplyAt)
        assertTrue(summary.unread)
        assertFalse(summary.muted)
        assertEquals(4L, summary.readSeq)
        assertEquals(listOf("agent" to "Comma", "user" to "Lin Example"), summary.participants.map { it.actorType to it.name })
        assertNull(messages[1].threadSummary)
        assertEquals(ROOT, messages[1].threadRootMessageId)
        assertEquals(ROOT, read.timeline.filterIsInstance<TimelineEntry.Draft>().single().draft.threadRootMessageId)
    }

    @Test fun `the Router Chat's window asks for main or all as the setting says, once, and a Task's never asks a scope`() = runBlocking {
        val sessions = FakeSessions()
        val core = FakeChatViewCore()
        val inMain = MutableStateFlow(false)
        val router = ChatView(sessions, core, threadReplies = ThreadRepliesSetting({ inMain.value }, inMain))
        val task = ChatView(sessions, core, main = false)
        try {
            core.show(messages(1L..2L))
            sessions.scopes.value = scope(1)
            router.start()
            router.setForeground(true)
            router.state.first { it.cacheLoaded }
            assertEquals(listOf("main"), core.subscribed.filter { it.getString("topic") == "chatView" }.map { it.optString("scope") })
            assertTrue(router.foldsThreadReplies)

            // The window for `all` takes the conversation over before the one for `main` lets it go: the core keeps it.
            val readers = java.util.concurrent.CopyOnWriteArrayList<Int>()
            val watching = kotlinx.coroutines.CoroutineScope(kotlinx.coroutines.Dispatchers.Unconfined).launch { core.reading.collect { readers += it } }
            inMain.value = true
            core.reading.first { it == 1 && core.subscribed.count { s -> s.optString("topic") == "chatView" } == 2 }
            watching.cancel()
            assertTrue("the conversation was let go while the scope changed: $readers", readers.none { it == 0 })
            assertTrue("both windows read at once while one takes over: $readers", readers.any { it == 2 })
            assertEquals(listOf("main", "all"), core.subscribed.filter { it.getString("topic") == "chatView" }.map { it.optString("scope") })
            assertFalse(router.foldsThreadReplies)

            task.start()
            task.open("cnv_test_task")
            task.setForeground(true)
            task.state.first { it.conversationId == "cnv_test_task" && it.cacheLoaded }
            val taskTopic = core.subscribed.last { it.getString("topic") == "chatView" && it.getString("conversation") == "cnv_test_task" }
            assertFalse(taskTopic.has("scope"))
            assertFalse(task.foldsThreadReplies)
        } finally {
            router.close()
            task.close()
        }
    }

    @Test fun `threads and a thread's page come from the core, and every call names the Workspace's Router Chat`() = runBlocking {
        val core = ThreadsCore()
        val threads = RouterThreads(core, newRequestId = { "req-thread-1" })
        val scope = routerScope()

        val list = threads.list(scope).first { it.status == ThreadsStatus.READY }
        assertEquals(listOf(ROOT), list.items.map { it.rootMessageId })
        assertEquals(1, list.unreadThreadCount)
        assertTrue(list.hasMore)
        val listTopic = core.subscribed.single { it.getString("topic") == "routerThreads" }
        assertEquals(listOf(WORKSPACE, GROUP, CHAT), listOf("workspace", "group", "conversation").map(listTopic::getString))

        val page = threads.thread(scope, ROOT).first { it.status == ThreadsStatus.READY }
        assertEquals(ROOT, page.root?.messageId)
        assertEquals(listOf("msg_test_2"), page.messages.map { it.messageId })
        assertEquals("Half written", page.draft)
        assertEquals(listOf("r:req-1", "m:msg_test_2"), page.asConversation(scope).timeline.map { it.key })

        assertEquals("req-thread-1", threads.send(scope, ROOT, "Thanks"))
        assertTrue(threads.markRead(scope, ROOT, 9))
        assertTrue(threads.setMuted(scope, ROOT, true))
        assertTrue(threads.markAllRead(scope))
        assertTrue(threads.loadOlder(scope, ROOT))
        assertEquals(listOf("routerThreads.send", "routerThreads.markRead", "routerThreads.setMuted", "routerThreads.markAllRead",
            "routerThreads.loadOlder"), core.calls.map { it.first })
        core.calls.forEach { (_, params) ->
            assertEquals(listOf(WORKSPACE, GROUP, CHAT), listOf("workspace", "group", "conversation").map(params::getString))
        }
        assertEquals(listOf(ROOT, "Thanks", "req-thread-1"),
            listOf("rootMessageId", "text", "clientRequestId").map(core.calls[0].second::getString))
        assertEquals(9L, core.calls[1].second.getLong("readSeq"))
        assertTrue(core.calls[2].second.getBoolean("muted"))

        core.fail = true
        assertNull(threads.send(scope, ROOT, "Again"))
    }

    @Test fun `a thread stays with the Router Chat of its account and Workspace`() {
        assertTrue(sameRouterChat(routerScope(), routerScope(generation = 2)))
        assertFalse(sameRouterChat(routerScope(), routerScope(workspace = "wsp_test_2")))
        assertFalse(sameRouterChat(routerScope(), null))
    }

    private class ThreadsCore : CoreApi {
        val calls = CopyOnWriteArrayList<Pair<String, JSONObject>>()
        val subscribed = CopyOnWriteArrayList<JSONObject>()
        @Volatile var fail = false

        override suspend fun call(name: String, params: JSONObject): Any? {
            if (fail) throw surf.comma.android.core.CoreError("internal", "refused")
            calls += name to params
            return JSONObject().put("ok", true)
        }

        override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> {
            subscribed += topic
            val value: JSONObject = when (topic.getString("topic")) {
                "routerThreads" -> JSONObject().put("status", "ready").put("items", JSONArray().put(summaryJson()))
                    .put("hasMore", true).put("loadingMore", false).put("unreadThreadCount", 1)
                "routerThreadMessages" -> JSONObject().put("status", "ready")
                    .put("root", viewMessage(message(1, "user", "Can you move the review?")))
                    .put("summary", summaryJson())
                    .put("messages", JSONArray().put(viewMessage(message(2, "agent", "Done.") { put("thread_root_message_id", ROOT) })))
                    .put("pending", JSONArray()).put("hasOlder", false).put("loadingOlder", false).put("draft", "Half written")
                else -> JSONObject()
            }
            return MutableStateFlow(value).map { TopicValue.Value(read(it)) }
        }
    }
}
