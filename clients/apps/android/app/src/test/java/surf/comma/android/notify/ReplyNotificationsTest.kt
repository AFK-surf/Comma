package surf.comma.android.notify

import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableSharedFlow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.toList
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.advanceTimeBy
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Test
import surf.comma.android.auth.ConversationScope
import surf.comma.android.conversation.ConversationState
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue

@OptIn(ExperimentalCoroutinesApi::class)
class ReplyNotificationsTest {
    private val chatState = MutableStateFlow(ConversationState())
    private val notices = MutableSharedFlow<AppendedNotice>(extraBufferCapacity = 16)
    private val holds = mutableListOf<Boolean>()
    private val scopes = MutableStateFlow<ConversationScope?>(null)
    private val signedOut = MutableStateFlow(false)
    private val appVisible = MutableStateFlow(true)
    private val poster = FakePoster()
    private val prefs = FakePrefs()
    private var serviceStarts = 0
    private val chat = object : ReplyNotifications.ChatStream {
        override val state get() = chatState
        override fun setBackgroundHold(hold: Boolean) { holds += hold }
    }

    /** Whether a reply is on its way into a thread page on screen. */
    private var threadComing = false
    /** The Router Chat's threads are on (their Debug flag). */
    private var routerThreads = true

    private fun TestScope.controller() = ReplyNotifications(chat, notices, scopes, signedOut, appVisible, poster, prefs,
        startService = { serviceStarts++ }, scope = backgroundScope, clock = { testScheduler.currentTime },
        threadComing = { threadComing }, routerThreads = { routerThreads })

    /** The chat is open on [held] with the user's message sent and the reply on its way. */
    private fun TestScope.waiting(held: ConversationScope = scope()): ReplyNotifications {
        scopes.value = held
        chatState.value = state(agentEntry(2), userEntry(3), awaiting = true, scope = held)
        return controller().also { it.chatShown() }
    }

    /** The user leaves the app: the chat stops, then the process is no longer visible. */
    private fun ReplyNotifications.leaveApp() {
        chatHidden()
        appVisible.value = false
    }

    @Test fun `leaving with a reply pending keeps receiving in a service until the reply lands`() = runTest(UnconfinedTestDispatcher()) {
        val held = scope()
        val replies = waiting(held)
        replies.leaveApp()
        assertEquals(listOf(true), holds)
        assertTrue(replies.serviceWanted.value)
        assertEquals(1, serviceStarts)

        // The Router's message lands: the core words its notice, posted as it comes.
        chatState.value = state(agentEntry(2), userEntry(3), agentEntry(4, "Here it is"), participant = "active",
            scope = held)
        notices.tryEmit(noticeOf(4, "Here it is"))
        assertEquals(listOf(ReplyNotice(ACCOUNT_A, CHAT, "Comma", "Here it is", "m:msg_test_4")), poster.posted)
        assertTrue(replies.serviceWanted.value)
        // The reply finishes with a step the core gives no notice: the notification already posted stands.
        chatState.value = state(agentEntry(2), userEntry(3), agentEntry(4, "Here it is"), agentEntry(5, "step"),
            scope = held)
        assertEquals(listOf(true, false), holds)
        assertFalse(replies.serviceWanted.value)
        assertEquals(1, poster.posted.size)
    }

    @Test fun `a reply's message that lands after the reply reported done is still received and posted`() = runTest(UnconfinedTestDispatcher()) {
        val held = scope()
        val replies = waiting(held)
        replies.leaveApp()
        chatState.value = state(agentEntry(2), userEntry(3), draftEntry(ended = true), participant = "stopped", scope = held)
        assertTrue(replies.serviceWanted.value)
        chatState.value = state(agentEntry(2), userEntry(3), agentEntry(4, "Done."), participant = "stopped", scope = held)
        notices.tryEmit(noticeOf(4, "Done."))
        assertEquals(listOf(true, false), holds)
        assertEquals(listOf("Done."), poster.posted.map { it.body })
    }

    @Test fun `another conversation's notice posts nothing`() = runTest(UnconfinedTestDispatcher()) {
        waiting().leaveApp()
        notices.tryEmit(noticeOf(4, chat = "cnv_test_other"))
        assertTrue(poster.posted.isEmpty())
    }

    @Test fun `a notice while the chat is on screen posts nothing`() = runTest(UnconfinedTestDispatcher()) {
        waiting()
        notices.tryEmit(noticeOf(4, "Here it is"))
        chatState.value = state(agentEntry(2), userEntry(3), agentEntry(4, "Here it is"), scope = scopes.value)
        assertTrue(poster.posted.isEmpty())
    }

    @Test fun `the core's notices are taken from chatAppended once each, from when they are followed`() = runTest {
        fun entry(seq: Long, vararg messages: String) = JSONObject().put("seq", seq)
            .put("target", JSONObject().put("workspaceId", "wsp_test").put("groupId", "grp_test_1").put("conversationId", CHAT))
            .put("notices", JSONArray(messages.map { id ->
                JSONObject().put("messageId", id).put("title", "Comma").put("body", "said $id").put("replyPlaceholder", "Reply")
            }))
        fun value(vararg entries: JSONObject) = JSONObject().put("appended", JSONArray(entries.toList()))
        val values = listOf(
            // Kept before this followed: old news.
            value(entry(1, "m1")),
            value(entry(1, "m1"), entry(2, "m2", "m3")),
            // The core started again and counts from 0.
            value(entry(1, "m9")),
            value(entry(1, "m9"), entry(2, "m10")),
        )
        val core = object : CoreApi {
            override suspend fun call(name: String, params: JSONObject): Any? = null
            override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> {
                assertEquals("chatAppended", topic.getString("topic"))
                return kotlinx.coroutines.flow.flowOf(*values.toTypedArray()).map { TopicValue.Value(read(it)) }
            }
        }
        assertEquals(listOf("m2", "m3", "m10"), appendedNotices(core).toList().map { it.messageId })
        assertEquals(AppendedNotice("grp_test_1", CHAT, "m10", "Comma", "said m10"), appendedNotices(core).toList().last())
    }

    @Test fun `the core's thread root on a notice leads the tap to its thread, though the chat does not show the reply`() = runTest(UnconfinedTestDispatcher()) {
        waiting().leaveApp()
        notices.tryEmit(noticeOf(4, "In the thread").copy(threadRootMessageId = "msg_test_1"))
        assertEquals("msg_test_1", poster.posted.single().threadRootMessageId)
    }

    @Test fun `the core's notices carry a thread's root, none for the main chat or a root's own message`() = runTest {
        fun notice(id: String, root: String?) = JSONObject().put("messageId", id).put("title", "Comma").put("body", "said $id")
            .apply { root?.let { put("threadRootMessageId", it) } }
        fun value(seq: Long, vararg notices: JSONObject) = JSONObject().put("appended", JSONArray().put(JSONObject().put("seq", seq)
            .put("target", JSONObject().put("groupId", "grp_test_1").put("conversationId", CHAT))
            .put("notices", JSONArray(notices.toList()))))
        val values = listOf(value(1), value(2, notice("m2", "m1"), notice("m3", null), notice("m4", ""), notice("m5", "m5")))
        val core = object : CoreApi {
            override suspend fun call(name: String, params: JSONObject): Any? = null
            override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> =
                kotlinx.coroutines.flow.flowOf(*values.toTypedArray()).map { TopicValue.Value(read(it)) }
        }
        assertEquals(listOf("m1", null, null, null), appendedNotices(core).toList().map { it.threadRootMessageId })
    }

    @Test fun `leaving the app from a thread page whose reply is on its way keeps receiving until the reply lands`() = runTest(UnconfinedTestDispatcher()) {
        val held = scope()
        scopes.value = held
        // The main chat shows nothing on its way: the send went into a thread opened from the Inbox.
        chatState.value = state(userEntry(1), agentEntry(2), scope = held)
        val replies = controller().also { it.chatShown() }
        threadComing = true
        // While the app is shown, the thread's replies post nothing.
        notices.tryEmit(noticeOf(3, "In the thread").copy(threadRootMessageId = "msg_test_1"))
        assertTrue(poster.posted.isEmpty())
        replies.leaveApp()
        assertEquals(listOf(true), holds)
        assertTrue(replies.serviceWanted.value)
        // The chat's next state, before the reply shows in it, keeps the hold.
        chatState.value = state(userEntry(1), agentEntry(2), scope = held)
        assertTrue(replies.serviceWanted.value)
        // The reply streams, then lands: posted, and the hold ends.
        chatState.value = state(userEntry(1), agentEntry(2), draftEntry(), scope = held)
        notices.tryEmit(noticeOf(4, "In the thread").copy(threadRootMessageId = "msg_test_1"))
        chatState.value = state(userEntry(1), agentEntry(2), agentEntry(4, "In the thread"), scope = held)
        assertEquals(listOf("In the thread"), poster.posted.map { it.body })
        assertEquals(listOf(true, false), holds)
        // A page with nothing on its way holds nothing.
        replies.chatShown()
        threadComing = false
        replies.leaveApp()
        assertEquals(listOf(true, false), holds)
    }

    @Test fun `a thread page's reply on its way counts while the page is shown`() {
        val page = Any()
        var coming = true
        OpenThreadPages.shown(page) { coming }
        try {
            assertTrue(OpenThreadPages.replyComing())
            coming = false
            assertFalse(OpenThreadPages.replyComing())
            coming = true
        } finally {
            OpenThreadPages.hidden(page)
        }
        assertFalse(OpenThreadPages.replyComing())
    }

    @Test fun `leaving with nothing pending does not receive in the background`() = runTest(UnconfinedTestDispatcher()) {
        scopes.value = scope()
        chatState.value = state(userEntry(1), agentEntry(2))
        val replies = controller()
        replies.chatShown()
        replies.leaveApp()
        assertTrue(holds.isEmpty())
        assertFalse(replies.serviceWanted.value)
        assertEquals(0, serviceStarts)
    }

    @Test fun `receiving stops after 20 minutes without a reply`() = runTest {
        val replies = waiting()
        replies.leaveApp()
        runCurrent()
        assertTrue(replies.serviceWanted.value)
        advanceTimeBy(ReplyWatch.WINDOW_MILLIS - 1)
        runCurrent()
        assertTrue(replies.serviceWanted.value)
        advanceTimeBy(1)
        runCurrent()
        assertEquals(listOf(true, false), holds)
        assertFalse(replies.serviceWanted.value)
        chatState.value = state(userEntry(3), agentEntry(4), scope = scopes.value)
        runCurrent()
        assertTrue(poster.posted.isEmpty())
    }

    @Test fun `hidden only behind another screen of the app holds without a service`() = runTest(UnconfinedTestDispatcher()) {
        val replies = waiting()
        replies.chatHidden()
        assertEquals(listOf(true), holds)
        assertFalse(replies.serviceWanted.value)
        appVisible.value = false
        assertTrue(replies.serviceWanted.value)
        appVisible.value = true
        assertFalse(replies.serviceWanted.value)
    }

    @Test fun `no notification when the chat is back on screen before the reply lands`() = runTest(UnconfinedTestDispatcher()) {
        val held = scope()
        val replies = waiting(held)
        replies.leaveApp()
        appVisible.value = true
        replies.chatShown()
        assertEquals(listOf(true, false), holds)
        chatState.value = state(userEntry(3), agentEntry(4), scope = held)
        notices.tryEmit(noticeOf(4))
        assertTrue(poster.posted.isEmpty())
    }

    @Test fun `opening the chat removes its notification, also when its data loads later`() = runTest(UnconfinedTestDispatcher()) {
        val replies = controller()
        replies.chatShown()
        assertTrue(poster.cancelled.isEmpty())
        chatState.value = state(userEntry(1), agentEntry(2), scope = scope())
        assertEquals(listOf(accountTag(ACCOUNT_A) to CHAT), poster.cancelled)
        chatState.value = state(userEntry(1), agentEntry(2), agentEntry(4), scope = chatState.value.scope)
        assertEquals(1, poster.cancelled.size)
    }

    @Test fun `signing out stops receiving and clears every notification`() = runTest(UnconfinedTestDispatcher()) {
        val replies = waiting()
        replies.leaveApp()
        poster.cancelledAll.clear()
        scopes.value = null
        assertEquals(listOf(true, false), holds)
        assertFalse(replies.serviceWanted.value)
        assertEquals(listOf<String?>(null), poster.cancelledAll)
        // A late notice of the old account must not notify.
        chatState.value = state(userEntry(3), agentEntry(4), scope = scope())
        notices.tryEmit(noticeOf(4))
        assertTrue(poster.posted.isEmpty())
    }

    @Test fun `a signed-out session found at start clears leftover notifications`() = runTest(UnconfinedTestDispatcher()) {
        controller()
        signedOut.value = true
        assertEquals(listOf<String?>(null), poster.cancelledAll)
    }

    @Test fun `switching accounts stops receiving and keeps only the new account's notifications`() = runTest(UnconfinedTestDispatcher()) {
        val replies = waiting()
        replies.leaveApp()
        poster.cancelledAll.clear()
        scopes.value = scope(2, ACCOUNT_B)
        assertEquals(listOf(true, false), holds)
        assertEquals(listOf<String?>(accountTag(ACCOUNT_B)), poster.cancelledAll)
    }

    @Test fun `turned off in settings, nothing is held or posted`() = runTest(UnconfinedTestDispatcher()) {
        prefs.enabled = false
        val replies = waiting()
        replies.leaveApp()
        assertTrue(holds.isEmpty())
        replies.setEnabled(true)
        replies.chatShown()
        replies.leaveApp()
        assertEquals(listOf(true), holds)
        replies.setEnabled(false)
        assertEquals(listOf(true, false), holds)
        notices.tryEmit(noticeOf(4))
        assertTrue(poster.posted.isEmpty())
    }

    @Test fun `the permission is asked once, after the first time a reply was left waiting`() = runTest(UnconfinedTestDispatcher()) {
        poster.granted = false
        val replies = waiting()
        assertFalse(replies.shouldAskPermission())
        // Not asked yet: the first hold still runs.
        replies.leaveApp()
        assertEquals(listOf(true), holds)
        appVisible.value = true
        replies.chatShown()
        assertTrue(replies.shouldAskPermission())
        replies.permissionAsked()
        assertFalse(replies.shouldAskPermission())
        // Denied: no more background receiving that could not notify anyway.
        replies.leaveApp()
        assertEquals(listOf(true, false), holds)
    }

    @Test fun `a notification link opens only the signed-in account's chat`() = runTest(UnconfinedTestDispatcher()) {
        scopes.value = scope()
        val replies = controller()
        val link = ReplyLink(accountTag(ACCOUNT_A), CHAT, "m:msg_test_4")
        assertEquals("m:msg_test_4", replies.target(link))
        assertEquals(listOf(accountTag(ACCOUNT_A) to CHAT), poster.cancelled)
        assertNull(replies.target(ReplyLink(accountTag(ACCOUNT_B), CHAT, "m:msg_test_4")))
        assertNull(replies.target(ReplyLink(accountTag(ACCOUNT_A), "cnv_test_other", "m:msg_test_4")))
    }

    @Test fun `a thread reply's tap opens its thread only with the threads on, else the chat where it shows in place`() =
        runTest(UnconfinedTestDispatcher()) {
            val here = surf.comma.android.auth.ConversationScope(1, ACCOUNT_A, "grp_test_1", CHAT, "wsp_test_1")
            scopes.value = here
            val replies = controller()
            val link = ReplyLink(accountTag(ACCOUNT_A), CHAT, "m:msg_test_9", threadRootMessageId = "msg_test_1",
                workspaceId = "wsp_test_1")
            assertEquals(here to "msg_test_1", replies.threadTarget(link))
            routerThreads = false
            assertNull(replies.threadTarget(link))
            // The reply itself is still where the tap scrolls.
            assertEquals("m:msg_test_9", replies.target(link))
        }

    private class FakePoster : ReplyPoster {
        var granted = true
        val posted = mutableListOf<ReplyNotice>()
        val cancelled = mutableListOf<Pair<String, String>>()
        val cancelledAll = mutableListOf<String?>()
        override fun canPost() = granted
        override fun permissionGranted() = granted
        override fun post(notice: ReplyNotice) { posted += notice }
        override fun cancel(accountTag: String, conversationId: String) { cancelled += accountTag to conversationId }
        override fun cancelReplies(keepAccountTag: String?) { cancelledAll += keepAccountTag }
    }

    private class FakePrefs : ReplyPrefs {
        override var enabled = true
        override var asked = false
        override var leftWhileWaiting = false
    }
}
