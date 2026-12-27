package surf.comma.android.chat.live

import android.graphics.Bitmap
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.HapticFeedbackConstants
import android.view.PixelCopy
import android.view.View
import androidx.activity.ComponentActivity
import androidx.core.view.descendants
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.flow.onCompletion
import kotlinx.coroutines.flow.distinctUntilChanged
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.AuthState
import surf.comma.android.auth.MemorySessions
import surf.comma.android.auth.TestAuthRepository
import surf.comma.android.auth.TestSessionCore
import surf.comma.android.auth.awaitState
import surf.comma.android.conversation.AuthConversationSessions
import surf.comma.android.conversation.ChatView
import surf.comma.android.conversation.message
import surf.comma.android.conversation.viewMessage
import surf.comma.android.conversation.viewState
import surf.comma.android.conversation.viewValue
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue
import surf.comma.android.inbox.InboxCategory
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.inbox.InboxProjection
import surf.comma.android.inbox.InboxCategorySwitch
import surf.comma.android.inbox.InboxPage
import surf.comma.android.inbox.InboxAvatar
import surf.comma.android.inbox.InboxBadgeTone
import surf.comma.android.inbox.InboxItemView
import surf.comma.android.settings.SettingsHost
import surf.comma.android.settings.SettingsSwitch
import surf.comma.android.shell.AppShell
import surf.comma.android.tasks.data.ServerTaskRepository
import surf.comma.android.workspace.CommaApi
import surf.comma.android.workspace.WorkspaceStore
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit

/**
 * The Router Chat's threads in the whole app: a folded root's bar opens the thread's own page over the chat, the page
 * sends into the thread and reads it, the Inbox lists the threads apart from Tasks & Requests, and the setting shows
 * the replies inline. `COMMA_THREAD_SHOTS` names a directory for the screens and the frames of the motion.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS-w402dp-h874dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class RouterThreadsScreenTest {
    private val shots = System.getenv("COMMA_THREAD_SHOTS")?.let { File(it).apply { mkdirs() } }

    @Test fun lightMode() = walkThrough("light")

    /** The Router Chat's threads are a Debug flag, off by default: each test turns it as it needs, and back off. */
    @org.junit.After fun threadsOff() = local().setRouterThreads(false)

    private fun local() = surf.comma.android.settings.SettingsGraph.local(org.robolectric.RuntimeEnvironment.getApplication())

    @Test
    @Config(sdk = [35], qualifiers = "en-rUS-w402dp-h874dp-night-xxhdpi")
    fun darkMode() = walkThrough("dark")

    /**
     * The Router Chat's threads are a Debug flag, off by default. Off, the chat shows every reply in place and reads no
     * thread list; no thread bar, quote or page shows anywhere; the Inbox has no Threads; a thread reply's notification
     * opens the chat. Turned off while a thread is open, its page closes and the chat shows every reply again.
     */
    @Test fun `the Router Chat's threads are off by default and leave nothing of them`() =
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val deviceClock = surf.comma.android.ui.WallClock.now
            surf.comma.android.ui.WallClock.now = { NOW }
            assertFalse(surf.comma.android.settings.LocalSettingsState(surf.comma.android.ui.Appearance.SYSTEM,
                surf.comma.android.settings.TextSize.DEFAULT, surf.comma.android.settings.Language.SYSTEM).routerThreads)
            assertFalse(surf.comma.android.settings.RouterThreadsStore.get(org.robolectric.RuntimeEnvironment.getApplication()))
            val rig = rig(controller, threads = false)
            val core = rig.core
            val shell = rig.shell
            val screen = rig.screen
            fun chatScope() = core.subscribed.last { it.optString("topic") == "chatView" }.optString("scope")
            fun readRouter() = core.calls.filter { it.first == "notifications.readRouter" }.map { it.second }
            rig.chat.start()
            screen.bind()
            try {
                settle(40)
                // Every reply in place: the chat reads `all`, no thread list, no bar, and its read position is `all`.
                assertEquals("all", chatScope())
                assertTrue(core.subscribed.none { it.optString("topic") == "routerThreads" })
                assertEquals(0, core.threadsFollowed.get())
                assertTrue(screen.root.descendants.none { it is ThreadReplyPill })
                assertEquals("all", readRouter().last().getString("scope"))
                // Replies show as in any chat: the member's reply to an earlier message names no thread to resume.
                val resumed = screen.shownRows.single { it.text == "Also book the large room." }
                assertNull(resumed.replyPreviewText)
                // No thread opens, from the chat or a notification; the notification brings the chat forward.
                screen.openThread(ROOT, animate = false)
                settle(5)
                assertNull(screen.shownThread)
                shell.restoreState(Bundle().apply { putString("shell.tab", "INBOX"); putBoolean("shell.routerOpen", false) })
                settle(20)
                shell.revealRouterThread(rig.auth.conversationScope.value!!, ROOT)
                settle(20)
                assertNull(screen.shownThread)
                assertTrue(Bundle().also(shell::saveState).getBoolean("shell.routerOpen"))

                // The Inbox: no Threads to choose, no thread rows, no thread list read.
                shell.restoreState(Bundle().apply { putString("shell.tab", "INBOX"); putBoolean("shell.routerOpen", false) })
                settle(40)
                val inbox = shell.descendants.filterIsInstance<InboxPage>().single()
                assertFalse(inbox.findViewById<View>(R.id.inbox_tab_threads).isShown)
                assertEquals(InboxCategory.ALL, inbox.category)
                assertTrue(inbox.descendants.filterIsInstance<InboxItemView>().none { it.tag?.toString()?.startsWith("thread:") == true })
                assertEquals(0, core.threadsFollowed.get())

                // Settings › Router has no thread replies setting; Settings › Advanced › Debug turns the threads on.
                shell.restoreState(Bundle().apply { putString("shell.tab", "SETTINGS"); putBoolean("shell.routerOpen", false) })
                val settings = AppShell::class.java.getDeclaredField("settings").apply { isAccessible = true }.get(shell) as SettingsHost
                settings.open(surf.comma.android.settings.desktop.RouterSettingsPage(settings))
                settle(40)
                assertFalse(shell.descendants.single { it.id == R.id.settings_router_thread_replies }.isShown)
                settings.open(surf.comma.android.settings.DebugPage(settings))
                settle(40)
                val flag = shell.descendants.single { it.id == R.id.settings_debug_router_threads && it.isShown }
                assertFalse((flag as android.view.ViewGroup).descendants.filterIsInstance<SettingsSwitch>().single().checked)
                flag.performClick()
                settle(40)
                assertTrue(local().state.value.routerThreads)

                // On: the chat folds, the list is read, a thread opens over the chat and over the Inbox.
                assertEquals("main", chatScope())
                assertTrue(core.threadsFollowed.get() > 0)
                shell.restoreState(Bundle().apply { putString("shell.tab", "INBOX"); putBoolean("shell.routerOpen", false) })
                settle(40)
                assertTrue(inbox.findViewById<View>(R.id.inbox_tab_threads).isShown)
                inbox.findViewById<View>(R.id.inbox_tab_threads).performClick()
                settle(20)
                assertEquals(InboxCategory.THREADS, inbox.category)
                inbox.descendants.filterIsInstance<InboxItemView>().first { it.isShown }.performClick()
                settle(40)
                assertTrue(shell.descendants.any { it.id == R.id.thread_timeline && it.isShown })
                screen.openThread(ROOT, animate = false)
                settle(10)
                assertEquals(ROOT, screen.shownThread?.rootMessageId)

                // Off again while they are open: both pages close, the list is no longer read, the chat reads `all`.
                local().setRouterThreads(false)
                settle(40)
                assertNull(screen.shownThread)
                assertTrue(shell.descendants.none { it.id == R.id.thread_timeline && it.isShown })
                assertEquals(0, core.threadsFollowed.get())
                assertEquals("all", chatScope())
                assertEquals(InboxCategory.ALL, inbox.category)
                assertFalse(inbox.findViewById<View>(R.id.inbox_tab_threads).isShown)
            } finally {
                surf.comma.android.ui.WallClock.now = deviceClock
                rig.shell.release()
                rig.screen.release()
                rig.chat.close()
                rig.tasks.close()
            }
        }

    /** The signed-in app on the Router Chat: its chat, Task list, Workspace and shell, over [core]. */
    private class Rig(
        val activity: ComponentActivity,
        val core: ThreadsCore,
        val auth: surf.comma.android.auth.AuthRepository,
        val chat: ChatView,
        val tasks: ServerTaskRepository,
        val screen: LiveChatScreen,
        val shell: AppShell,
        /** The setting that shows thread replies in the Router Chat. */
        val inMain: MutableStateFlow<Boolean>,
    )

    private fun rig(controller: org.robolectric.android.controller.ActivityController<ComponentActivity>, threads: Boolean = true): Rig {
        local().setRouterThreads(threads)
        val activity = controller.get().apply { setTheme(R.style.Theme_Chat) }
        controller.create()
        val sessions = MemorySessions()
        val sessionCore = TestSessionCore(sessions)
        val core = ThreadsCore(sessionCore)
        AuthGraph.install(TestAuthRepository(sessions, core = sessionCore), CoroutineScope(SupervisorJob() + Dispatchers.Unconfined), core)
        val auth = AuthGraph.get(activity)
        runBlocking {
            auth.start()
            auth.awaitState<AuthState.Login>()
            auth.sendCode("lin@example.com")
            auth.awaitState<AuthState.Login> { it.challengeId != null }
            auth.verify("123456")
            auth.awaitState<AuthState.Connected>()
        }
        core.group = auth.conversationScope.value!!.groupId
        val inMain = MutableStateFlow(false)
        val convSessions = AuthConversationSessions(auth)
        // As the app reads it: the member's choice, and every reply in place while the threads are off.
        val settings = local().state
        fun showsAll(shown: Boolean) = surf.comma.android.conversation.ConversationGraph.showsAllReplies(
            settings.value.copy(showThreadRepliesInMain = shown))
        val chat = ChatView(convSessions, core, io = Dispatchers.Unconfined,
            threadReplies = surf.comma.android.conversation.ThreadRepliesSetting({ showsAll(inMain.value) },
                kotlinx.coroutines.flow.combine(settings, inMain) { _, shown -> showsAll(shown) }
                    .distinctUntilChanged()))
        val tasks = ServerTaskRepository(convSessions, core, io = Dispatchers.Unconfined)
        // The Inbox's Tasks come from the Task list, read while the app is on screen.
        tasks.start()
        tasks.setForeground(true)
        val store = WorkspaceStore(activity, auth, tasks, CommaApi(core))
        store.start()
        val screen = LiveChatScreen(activity, chat, auth.state, retrySession = {}, onOpenAccount = {}, router = true, taskData = tasks)
        val shell = AppShell(activity, screen, chat, store)
        activity.setContentView(shell)
        controller.start().resume().visible()
        shell.setForeground(true)
        return Rig(activity, core, auth, chat, tasks, screen, shell, inMain)
    }

    /**
     * A card the Agent sent into a thread works on the thread's page as it does in the chat: its question is answered
     * there and its request declined there. The page's media viewer callbacks go with the page.
     */
    @Test fun `a thread's question and request cards answer from its page`() =
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val deviceClock = surf.comma.android.ui.WallClock.now
            surf.comma.android.ui.WallClock.now = { NOW }
            val rig = rig(controller)
            rig.chat.start()
            rig.screen.bind()
            try {
                settle(40)
                rig.core.requestsShown.value = true
                settle(10)
                rig.screen.openThread(CARD_ROOT, animate = false)
                settle(40)
                val page = rig.screen.shownThread!!
                assertEquals(CARD_ROOT, page.rootMessageId)
                shot(rig.activity, "thread-cards")
                // The question asked in the thread takes its answer here.
                val question = page.timeline.descendants.filterIsInstance<QuestionCardView>().single()
                question.choiceRow("c2")!!.performClick()
                question.send.performClick()
                settle(10)
                val answered = rig.core.calls.single { it.first == "chatView.answerQuestion" }.second
                assertEquals(CARD_QUESTION, answered.getString("questionMessageId"))
                assertEquals("[\"c2\"]", answered.getJSONArray("choiceIds").toString())
                // The request its replies made shows under the Agent's reply, and declines here; another thread's does not.
                val request = page.timeline.descendants.filterIsInstance<AgentRequestCardView>().single()
                assertTrue(request.decline.isShown)
                request.decline.performClick()
                settle(10)
                assertEquals(listOf("cap-thread"), rig.core.calls.filter { it.first == "agentRequests.decline" }
                    .map { it.second.getString("request") })

                // The viewer was opened from the page: closing the page lets go of its callbacks, and only of them.
                val (reveal, align) = page.mediaCallbacks
                surf.comma.android.media.viewer.ChatMediaLink.reveal = reveal
                surf.comma.android.media.viewer.ChatMediaLink.onAlignGroup = align
                rig.screen.closeThreads()
                settle(20)
                assertNull(surf.comma.android.media.viewer.ChatMediaLink.reveal)
                assertNull(surf.comma.android.media.viewer.ChatMediaLink.onAlignGroup)
                val others: (Long) -> Unit = {}
                surf.comma.android.media.viewer.ChatMediaLink.reveal = others
                rig.screen.openThread(CARD_ROOT, animate = false)
                settle(20)
                rig.screen.closeThreads()
                settle(20)
                assertTrue(surf.comma.android.media.viewer.ChatMediaLink.reveal === others)
                surf.comma.android.media.viewer.ChatMediaLink.reveal = null

                // The folded Router Chat shows only its own request: neither the one a thread reply asked for (not on
                // the newest turn) nor the one asked for a thread's root (not under the next main reply).
                val mainCards = rig.screen.root.descendants.filterIsInstance<AgentRequestCardView>().toList()
                assertEquals(1, mainCards.size)
                assertTrue(mainCards.single().decline.isShown)
                mainCards.single().decline.performClick()
                settle(10)
                assertEquals(listOf("cap-thread", "cap-elsewhere"), rig.core.calls.filter { it.first == "agentRequests.decline" }
                    .map { it.second.getString("request") })
            } finally {
                surf.comma.android.ui.WallClock.now = deviceClock
                rig.shell.release()
                rig.screen.release()
                rig.chat.close()
                rig.tasks.close()
            }
        }

    /**
     * All waits for the Router Chat's threads before it says the Inbox is empty, reads no thread pages it would not
     * show, and when filters or Unread only hide the threads, says so with a way to clear them.
     */
    @Test fun `All waits on its threads and offers a way out of what hides them`() =
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val deviceClock = surf.comma.android.ui.WallClock.now
            surf.comma.android.ui.WallClock.now = { NOW }
            val rig = rig(controller)
            val core = rig.core
            val shell = rig.shell
            try {
                // No Tasks: the Inbox holds only the Router Chat's threads, whose first page is still on its way.
                core.tasksShown.value = false
                core.threadsPage.value = JSONObject().put("status", "loading").put("hasMore", false).put("loadingMore", false)
                    .put("unreadThreadCount", 0).put("items", JSONArray())
                shell.restoreState(Bundle().apply { putString("shell.tab", "INBOX"); putBoolean("shell.routerOpen", false) })
                settle(40)
                val inbox = shell.descendants.filterIsInstance<InboxPage>().single()
                assertEquals(InboxCategory.ALL, inbox.category)
                assertNull("nothing is empty while the threads load", emptyTitle(inbox))

                // A narrowed status leaves the threads out of All, so reaching its end reads no more of them.
                inbox.applyFilter(InboxProjection.DEFAULT_FILTER.copy(statuses = setOf(TaskStatusBucket.DONE)))
                settle(10)
                val readsBefore = core.calls.count { it.first == "routerThreads.loadMore" }
                core.threadsPage.value = core.threads().put("hasMore", true)
                settle(20)
                assertEquals(readsBefore, core.calls.count { it.first == "routerThreads.loadMore" })

                // Only threads, all hidden by that status: the filters say how many they hide and offer to clear them.
                core.threadsPage.value = null
                settle(20)
                assertEquals("4 notifications hidden by filters", emptyTitle(inbox))
                emptyAction(inbox, "Clear Filters").performClick()
                settle(20)
                assertNull(emptyTitle(inbox))

                // Unread only with every thread read: caught up, not "No notifications", with a way back.
                core.threadsUnread.value = false
                settle(10)
                fun threadsTopic() = core.subscribed.last { it.optString("topic") == "routerThreads" }
                assertFalse(threadsTopic().has("unreadOnly"))
                inbox.findViewById<View>(R.id.inbox_unread_only).performClick()
                settle(20)
                // The server keeps only the unread threads: no page of read ones to read through.
                assertEquals("true", threadsTopic().optString("unreadOnly"))
                assertEquals("You’re all caught up", emptyTitle(inbox))

                // Reading more threads failed with more to come: the list's end asks nothing by itself, however often
                // the failure comes again; the member's Try Again asks once, for the unread threads.
                fun loadMores() = core.calls.filter { it.first == "routerThreads.loadMore" }
                inbox.showCategory(InboxCategory.THREADS)
                settle(5)
                // Showing Threads refreshes the list read now: the unread threads.
                assertTrue(core.calls.last { it.first == "routerThreads.refresh" }.second.optBoolean("unreadOnly"))
                val failedBefore = loadMores().size
                core.threadsPage.value = core.threads(unread = false).put("hasMore", true).put("error", "offline")
                settle(20)
                core.threadsPage.value = core.threads(unread = false).put("hasMore", true).put("error", "offline again")
                settle(20)
                assertEquals(failedBefore, loadMores().size)
                assertEquals("Couldn't load threads", emptyTitle(inbox))
                emptyAction(inbox, "Try Again").performClick()
                settle(10)
                assertEquals(failedBefore + 1, loadMores().size)
                assertTrue(loadMores().last().second.optBoolean("unreadOnly"))
                // With threads shown, Try Again ends the list.
                inbox.findViewById<View>(R.id.inbox_unread_only).performClick()
                settle(20)
                assertFalse(threadsTopic().has("unreadOnly"))
                inbox.findViewById<View>(R.id.inbox_threads_retry).performClick()
                settle(10)
                assertEquals(failedBefore + 2, loadMores().size)
                assertFalse(loadMores().last().second.has("unreadOnly"))
                assertEquals(failedBefore + 2, loadMores().size)
                core.threadsPage.value = null
                inbox.showCategory(InboxCategory.ALL)
                settle(10)
                inbox.findViewById<View>(R.id.inbox_unread_only).performClick()
                settle(20)
                emptyAction(inbox, "Clear Filters").performClick()
                settle(20)
                assertNull(emptyTitle(inbox))
                assertFalse(inbox.unreadOnlyShown)

                // Older Tasks past the pages All reads by itself, and the threads' next page failed: each keeps its own
                // button at the list's end.
                InboxPage::class.java.getDeclaredField("fillPages").apply { isAccessible = true }.setInt(inbox, 5)
                core.tasksMore.value = true
                core.threadsPage.value = core.threads().put("hasMore", true).put("error", "offline")
                settle(20)
                val ends = inbox.findViewById<android.view.ViewGroup>(R.id.inbox_list).descendants.toList()
                assertTrue(ends.any { it.id == R.id.inbox_threads_retry && it.isShown })
                assertTrue(ends.any { it is surf.comma.android.ui.kit.CapsuleButton && it.isShown && it.text.toString() == "Load more" })
                core.tasksMore.value = false
                core.threadsPage.value = null
                settle(10)
            } finally {
                surf.comma.android.ui.WallClock.now = deviceClock
                rig.shell.release()
                rig.screen.release()
                rig.chat.close()
                rig.tasks.close()
            }
        }

    /** The title of the Inbox's main empty state while it shows, else null. */
    private fun emptyTitle(inbox: InboxPage): String? = inbox.descendants.filterIsInstance<surf.comma.android.ui.kit.EmptyStateView>()
        .filter { it.isShown }.firstOrNull()?.let { empty ->
            empty.descendants.filterIsInstance<android.widget.TextView>().first { it.isShown && it !is android.widget.Button &&
                it !is surf.comma.android.ui.kit.CapsuleButton }.text.toString()
        }

    private fun emptyAction(inbox: InboxPage, label: String): View = inbox.descendants
        .filterIsInstance<surf.comma.android.ui.kit.EmptyStateView>().single { it.isShown }
        .descendants.filterIsInstance<surf.comma.android.ui.kit.CapsuleButton>().single { it.text.toString() == label }

    private fun walkThrough(theme: String): Unit = Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
        val deviceClock = surf.comma.android.ui.WallClock.now
        surf.comma.android.ui.WallClock.now = { NOW }
        val rig = rig(controller)
        val activity = rig.activity
        val core = rig.core
        val auth = rig.auth
        val chat = rig.chat
        val tasks = rig.tasks
        val screen = rig.screen
        val shell = rig.shell
        val inMain = rig.inMain
        // A notification's thread opens even before the chat took up the session's scope (a cold start).
        val coldScope = auth.conversationScope.value!!
        screen.openThread(ROOT, animate = false, scope = coldScope)
        assertEquals(ROOT, screen.shownThread?.rootMessageId)
        screen.closeThreads()
        chat.start()
        screen.bind()
        try {
            settle(40)
            // No thread open: back is the Router Chat's own.
            assertFalse(screen.threadBackEnabled)
            // Folded: the root shows its thread's bar; the replies are not in the main chat.
            val chatTopic = core.subscribed.last { it.optString("topic") == "chatView" }
            assertEquals("main", chatTopic.optString("scope"))
            // The main chat on screen moves the server's read position to its newest Router reply, once.
            fun readRouter() = core.calls.filter { it.first == "notifications.readRouter" }.map { it.second }
            assertEquals(listOf("msg_test_6" to "main"), readRouter().map { it.getString("messageId") to it.getString("scope") })
            assertEquals(core.group, readRouter().single().getString("group"))
            val pill = screen.root.descendants.filterIsInstance<ThreadReplyPill>().single()
            assertEquals("3 replies", pill.countText.toString())
            assertTrue(pill.unreadShown)
            // One quiet line: no surface, no reply words, no faces, and still a 48dp touch target.
            assertTrue(pill.height >= activity.dp(48))
            assertNull(pill.background)
            // Unread says so in orange in place of the age.
            assertEquals("3 replies, Unread", pill.contentDescription)
            assertFalse(pill.age.visibility == View.VISIBLE)
            assertFalse(pill.faces.visibility == View.VISIBLE)
            assertTrue(pill.descendants.filterIsInstance<android.widget.TextView>().none { it.text.toString() == REPLY_4 })
            assertTrue(pill.descendants.filterIsInstance<android.widget.TextView>().filter { it.isShown }.all { it.parent === pill.line })
            assertTrue(screen.root.descendants.filterIsInstance<android.widget.TextView>().none { it.text.toString() == REPLY_2 })
            shot(activity, "$theme-1-router-folded")

            // Tapping the bar pushes the thread's page, recorded frame by frame at 16 ms.
            frameByFrame(true)
            pill.performClick()
            record(activity, "$theme-push", frames = 36)
            frameByFrame(false)
            assertNotNull(screen.shownThread)
            val page = screen.shownThread!!
            assertEquals(ROOT, page.rootMessageId)
            assertTrue(screen.threadBackEnabled)
            settle(20)
            // The thread reads from its root down, right under the bar.
            val rootRow = page.timeline.getChildAt(0)
            assertTrue("root at ${rootRow.top}", rootRow.top < activity.dp(40))
            assertEquals(listOf(REPLY_2, REPLY_3, REPLY_4), page.detail.messages.map { it.text() })
            assertTrue(page.timeline.descendants.filterIsInstance<android.widget.TextView>().any { it.text.toString() == "3 replies" })
            // On top, the thread is read up to its newest reply. The core refused the first read: it is sent again.
            assertEquals(listOf(9L), core.calls.filter { it.first == "routerThreads.markRead" && !it.second.has("unread") }
                .map { it.second.getLong("readSeq") })
            core.draft(ROOT, "Also")
            settle(10)
            assertEquals(listOf(9L, 9L), core.calls.filter { it.first == "routerThreads.markRead" && !it.second.has("unread") }
                .map { it.second.getLong("readSeq") })
            // Only the composer's words changed: the rows were not laid out again.
            val layouts = page.layouts
            core.draft(ROOT, "Also add")
            settle(10)
            assertEquals(layouts, page.layouts)
            assertEquals(2, core.calls.count { it.first == "routerThreads.markRead" && !it.second.has("unread") })
            assertTrue(page.muteButton.width >= activity.dp(48) && page.sendButton.width >= activity.dp(36))
            shot(activity, "$theme-2-thread")

            // A reply sent from the page goes into the thread, with the Workspace's Router Chat named.
            page.field.setText("Also add Lin to the invite")
            page.sendButton.performClick()
            settle(10)
            assertEquals(HapticFeedbackConstants.CLOCK_TICK, shadowOf(page.sendButton).lastHapticFeedbackPerformed())
            val send = core.calls.last { it.first == "routerThreads.send" }.second
            assertEquals(listOf(ROOT, "Also add Lin to the invite"), listOf("rootMessageId", "text").map(send::getString))
            assertEquals((auth.state.value as AuthState.Connected).selection.workspace.id, send.getString("workspace"))
            assertEquals("", page.field.text.toString())
            // Its send on its way keeps the chat receiving if the member leaves the app now.
            assertTrue(surf.comma.android.notify.OpenThreadPages.replyComing())

            // Back takes the page off; the main chat is under it as it was.
            frameByFrame(true)
            activity.onBackPressedDispatcher.onBackPressed()
            record(activity, "$theme-pop", frames = 36)
            frameByFrame(false)
            settle(10)
            assertNull(screen.shownThread)
            assertFalse("back is the Router Chat's again", screen.threadBackEnabled)
            assertFalse("the closed page follows nothing", page.tasksBound)
            assertFalse(surf.comma.android.notify.OpenThreadPages.replyComing())

            // A second thread opens after the first closed.
            screen.root.descendants.filterIsInstance<ThreadReplyPill>().single().performClick()
            settle(40)
            assertEquals(ROOT, screen.shownThread?.rootMessageId)
            // A main-chat reply's notification closes the thread over the chat.
            shell.closeRouterThreads()
            settle(5)
            assertNull(screen.shownThread)
            // A thread reply's notification opens its thread over the chat.
            shell.revealRouterThread(coldScope, OTHER_ROOT)
            settle(20)
            assertEquals(OTHER_ROOT, screen.shownThread?.rootMessageId)
            screen.closeThreads()
            settle(5)

            // The setting shows the replies inline: the window reads `all`, the bar goes, and a resumed reply quotes its root.
            // Under a thread page the main chat reads nothing; the page reads its own thread.
            screen.openThread(ROOT, animate = false)
            settle(5)
            inMain.value = true
            settle(40)
            assertEquals("all", core.subscribed.last { it.optString("topic") == "chatView" }.optString("scope"))
            assertTrue(readRouter().none { it.getString("scope") == "all" })
            // Back on the main chat, inline, the thread replies are read too.
            screen.closeThreads()
            settle(10)
            assertEquals("all", readRouter().last().getString("scope"))
            assertTrue(screen.root.descendants.filterIsInstance<ThreadReplyPill>().none { it.isShown })
            assertEquals(ROOT_TEXT, screen.shownRows.single { it.text == "Also book the large room." }.replyPreviewText)
            shot(activity, "$theme-3-router-inline")
            inMain.value = false
            settle(20)

            // A thread with an unread reply lights the Inbox tab's dot, though nothing else in the Inbox is unread;
            // with every thread read the dot goes.
            val tabBar = shell.descendants.filterIsInstance<surf.comma.android.shell.ShellTabBar>().single()
            core.tasksShown.value = false
            settle(10)
            assertTrue(tabBar.inboxUnreadShown)
            core.threadsUnread.value = false
            settle(10)
            assertFalse(tabBar.inboxUnreadShown)
            core.threadsUnread.value = true
            core.tasksShown.value = true
            settle(20)

            // The Inbox opens on All: Tasks and the Router Chat's threads together, newest first under each day.
            shell.restoreState(Bundle().apply { putString("shell.tab", "INBOX"); putBoolean("shell.routerOpen", false) })
            settle(40)
            val inbox = shell.descendants.filterIsInstance<InboxPage>().single()
            val switch = shell.descendants.filterIsInstance<InboxCategorySwitch>().single()
            assertEquals(InboxCategory.ALL, inbox.category)
            // Today holds read and unread rows: the muted thread is read.
            assertEquals(listOf("Today", "thread:$ROOT", "task:cnv_test_t1", "thread:$WAIT_ROOT", "thread:$OTHER_ROOT",
                "task:cnv_test_t2", "thread:$MUTED_ROOT", "task:cnv_test_t5", "Yesterday", "task:cnv_test_t3"), inboxOrder(inbox))
            // Each row reads as the desktop's: who or what it is from, what happened as a badge on that, and its lines.
            fun item(key: String) = inbox.descendants.filterIsInstance<InboxItemView>().single { it.isShown && it.tag == key }
            fun taskRow(id: String) = item("task:$id")
            fun threadRow(root: String) = item("thread:$root")
            assertTrue(taskRow("cnv_test_t2").contentDescription.contains(
                "Sam Example, I added two more quotes from the Berlin vendors., in Compare Q3 vendor quotes"))
            // Before the collaborations are read, the writer is someone; once they arrive, the row names them.
            core.collaborationsShown.value = false
            settle(20)
            assertTrue(taskRow("cnv_test_t2").contentDescription.contains("Someone, I added two more quotes"))
            core.collaborationsShown.value = true
            settle(20)
            assertTrue(taskRow("cnv_test_t2").contentDescription.contains("Sam Example, I added two more quotes"))
            assertEquals(InboxAvatar.Person("Sam Example"), taskRow("cnv_test_t2").item!!.avatar)
            assertEquals(InboxBadgeTone.PURPLE, taskRow("cnv_test_t2").item!!.badge!!.tone)
            // A Task from a thread reads as any other: its title over its Worker's latest line or where it stands, naming
            // no thread, so nothing on the row says its title twice.
            assertTrue(taskRow("cnv_test_t3").contentDescription.contains("Book the team offsite venue, Done"))
            assertNull(taskRow("cnv_test_t3").footerText)
            val fromThread = taskRow("cnv_test_t1")
            assertTrue(fromThread.contentDescription.startsWith("Unread, Review Lin's pricing page copy, Left two notes on the pricing table."))
            assertNull(fromThread.eyebrowText)
            assertNull(fromThread.footerText)
            assertEquals("Review Lin's pricing page copy", fromThread.titleText.toString())
            assertEquals("Left two notes on the pricing table.", fromThread.subtitleText.toString())
            assertEquals(InboxBadgeTone.WARNING, fromThread.item!!.badge!!.tone)
            // A plain Task: its title over what its Worker said last, the time at that line's end.
            val plain = taskRow("cnv_test_t5")
            assertEquals("Sent two reminders.", plain.subtitleText.toString())
            assertEquals(2, plain.timeLine)
            assertEquals(InboxBadgeTone.SUCCESS, plain.item!!.badge!!.tone)
            assertEquals(InboxAvatar.Origin(null), plain.item!!.avatar)
            // Threads: the app they came from, no badge; two lines, the reply over where, with no reply count, though one
            // started a Task; the time ends the second line.
            assertNull(threadRow(OTHER_ROOT).eyebrowText)
            assertEquals(3, threadRow(OTHER_ROOT).timeLine)
            assertTrue(threadRow(OTHER_ROOT).descendants.filterIsInstance<android.widget.TextView>().none { it.isShown && it.text.contains("repl") })
            assertEquals("Thread in Summarize yesterday's support tickets", threadRow(OTHER_ROOT).footerText.toString())
            assertEquals(InboxAvatar.Origin("slack"), threadRow(OTHER_ROOT).item!!.avatar)
            assertNull(threadRow(OTHER_ROOT).item!!.badge)
            assertNull(threadRow(ROOT).eyebrowText)
            assertEquals(REPLY_4, threadRow(ROOT).titleText.toString())
            assertEquals("Thread in $ROOT_TEXT", threadRow(ROOT).footerText.toString())
            assertEquals(InboxAvatar.Origin("comma"), threadRow(ROOT).item!!.avatar)
            assertEquals("Waiting for you", threadRow(WAIT_ROOT).titleText.toString())
            assertTrue(threadRow(MUTED_ROOT).mutedShown)
            assertFalse(threadRow(MUTED_ROOT).unreadShown)
            // From the capsules down, read and unread rows of every kind keep two columns: the first capsule's edge, the
            // days and every avatar, 16dp in; and every row's lines (an unread dot leading the title), 60dp in.
            val list = inbox.findViewById<android.view.ViewGroup>(R.id.inbox_list)
            val shownRows = (0 until list.childCount).map(list::getChildAt).filter { it.isShown }
            val avatarColumn = windowX((switch.segment(InboxCategory.ALL) as android.view.ViewGroup).getChildAt(0))
            assertEquals(activity.dp(16), avatarColumn)
            val days = shownRows.filterIsInstance<android.widget.TextView>()
            assertEquals(listOf("Today", "Yesterday"), days.map { it.text.toString() })
            for (day in days) assertEquals(day.text.toString(), avatarColumn, windowX(day) + day.paddingLeft)
            // Right to left, a day starts on the avatars' column from the other side.
            for (day in days) {
                day.layoutDirection = View.LAYOUT_DIRECTION_RTL
                assertEquals(day.text.toString(), avatarColumn, day.paddingStart)
                day.layoutDirection = View.LAYOUT_DIRECTION_INHERIT
            }
            val inboxList = list as surf.comma.android.scroll.widget.RecyclerView
            val swiped = shownRows.mapNotNull { (it as? surf.comma.android.tasks.list.SwipeRow)?.row as? InboxItemView }
            assertEquals(8, swiped.size)
            for (row in swiped) {
                val content = row.getChildAt(0) as android.view.ViewGroup
                val name = row.tag.toString()
                val (avatar, words) = content.getChildAt(0) to content.getChildAt(1) as android.view.ViewGroup
                val titleRow = words.getChildAt(1) as android.view.ViewGroup
                val (dot, title) = titleRow.getChildAt(0) to titleRow.getChildAt(1)
                assertEquals(name, avatarColumn, windowX(avatar))
                assertEquals(name, activity.dp(32), avatar.width)
                assertEquals(name, activity.dp(60), windowX(words))
                assertEquals(name, activity.dp(16), inboxList.width - windowX(words) - words.width)
                // Unread, the dot leads the title on the lines' column, level with it; read, it takes no room.
                if (row.unreadShown) {
                    assertEquals(name, activity.dp(60), windowX(dot))
                    assertEquals(name, activity.dp(60 + 8 + 6), windowX(title))
                    assertTrue(name, Math.abs(windowCentreY(dot) - windowCentreY(title)) <= 1)
                } else {
                    assertEquals(name, View.GONE, dot.visibility)
                    assertEquals(name, activity.dp(60), windowX(title))
                }
                // With lines over or under the title, the avatar hangs 2dp below their top.
                if (row.item!!.layered) assertEquals(name, windowY(words) + activity.dp(2), windowY(avatar))
                else assertTrue(name, Math.abs(windowCentreY(words) - windowCentreY(avatar)) <= 1)
            }
            // A hairline parts two read rows of one day, from the lines' column to 16dp short of the far edge; none before
            // a day's first row, before a day or after the last row, so none doubles or hangs loose, and none touching an
            // unread row, whose own ground sets it apart.
            val dividers = inboxList.getItemDecorationAt(0) as surf.comma.android.inbox.InboxDividers
            fun linesBelow() = dividers.lines(inboxList).map { line ->
                val above = (0 until inboxList.childCount).map(inboxList::getChildAt).single { child ->
                    val gap = (child.layoutParams as android.view.ViewGroup.MarginLayoutParams).bottomMargin
                    Math.abs(child.bottom + gap - line.centerY()) < 1f
                }
                ((above as? surf.comma.android.tasks.list.SwipeRow)?.row?.tag ?: above).toString()
            }
            assertEquals(listOf("thread:$OTHER_ROOT", "task:cnv_test_t2", "thread:$MUTED_ROOT"), linesBelow())
            for (line in dividers.lines(inboxList)) {
                assertEquals(activity.dp(60).toFloat(), line.left)
                assertEquals((inboxList.width - activity.dp(16)).toFloat(), line.right)
                assertTrue(line.height() >= 1f)
            }
            // Right to left, the lines mirror.
            inboxList.layoutDirection = View.LAYOUT_DIRECTION_RTL
            for (line in dividers.lines(inboxList)) {
                assertEquals(activity.dp(16).toFloat(), line.left)
                assertEquals((inboxList.width - activity.dp(60)).toFloat(), line.right)
            }
            inboxList.layoutDirection = View.LAYOUT_DIRECTION_INHERIT
            // A member's message leads with who wrote it, the time at that line's end.
            val collab = taskRow("cnv_test_t2")
            val speaker = collab.descendants.filterIsInstance<android.widget.TextView>().single { it.text.toString() == "Sam Example" }
            val collabAge = collab.descendants.filterIsInstance<android.widget.TextView>().single { it.isShown && it.text.toString() == "2h" }
            assertTrue(Math.abs(windowCentreY(speaker) - windowCentreY(collabAge)) <= 1)
            // All shows everything, so no capsule carries a dot.
            assertTrue(InboxCategory.entries.none(switch::dotShown))
            for (category in InboxCategory.entries) assertTrue(switch.segment(category).height >= activity.dp(48))
            // The capsules, Unread only and the filters share one line at 360dp, each whole and inside it.
            val categoryBar = inbox.findViewById<android.view.ViewGroup>(R.id.inbox_category_bar)
            fitsOneLine(categoryBar, activity.dp(360 - 10 - 6))
            shot(activity, "$theme-4-inbox-all")

            // Nothing fades: an unread row sits on its own soft ground, a read one on the page's, every part whole.
            val unreadKeys = listOf("thread:$ROOT", "task:cnv_test_t1", "thread:$WAIT_ROOT")
            val readKeys = listOf("thread:$OTHER_ROOT", "task:cnv_test_t2", "thread:$MUTED_ROOT", "task:cnv_test_t5", "task:cnv_test_t3")
            val pageGround = activity.getColor(R.color.token_bg_primary)
            val unreadGround = activity.getColor(R.color.token_inbox_unread_bg)
            assertTrue(pageGround != unreadGround)
            for (key in unreadKeys + readKeys) {
                assertEquals(key, if (key in unreadKeys) unreadGround else null, item(key).groundColor)
                var at: View = item(key).avatar
                while (at !== inbox) { assertEquals(key, 1f, at.alpha); at = at.parent as View }
            }
            // As the device draws them: the ground inside each row's inset, the hole round its badge showing that same
            // ground, and the badge whole where it hangs past the avatar's far bottom corner.
            val frame = screenshot(activity)
            for (key in listOf("task:cnv_test_t1", "task:cnv_test_t2", "task:cnv_test_t5")) {
                val row = item(key)
                val ground = if (key in unreadKeys) unreadGround else pageGround
                val rowAt = IntArray(2).also(row::getLocationInWindow)
                assertEquals(key, ground, frame.getPixel(rowAt[0] + activity.dp(3), rowAt[1] + row.height / 2))
                val avatar = row.avatar
                val at = IntArray(2).also(avatar::getLocationInWindow)
                val (cx, cy) = avatar.badgeCentre()
                // 9dp from the badge's centre, toward the face: inside the 2dp hole between the badge and the face.
                val ring = activity.dp(9) / Math.sqrt(2.0)
                val hole = frame.getPixel((at[0] + cx - ring).toInt(), (at[1] + cy - ring).toInt())
                assertEquals("$key hole: ${Integer.toHexString(hole)}", ground, hole)
                for ((dx, dy) in listOf(3 to 0, 0 to 3, 2 to 2)) {
                    val pixel = frame.getPixel(at[0] + avatar.width + activity.dp(dx), at[1] + avatar.height + activity.dp(dy))
                    assertTrue("$key badge at +$dx,+$dy: ${Integer.toHexString(pixel)}", pixel != ground && pixel != pageGround)
                }
            }
            // Unread again, a row takes its ground and the lines beside it go; read, both come back.
            val wasRead = shell.store.tasks.state.value.snapshot.tasks.filter { it.id == "cnv_test_t2" }
            shell.store.changeMarks { it.markUnread(wasRead) }
            settle(20)
            assertEquals(unreadGround, taskRow("cnv_test_t2").groundColor)
            assertEquals(listOf("thread:$MUTED_ROOT"), linesBelow())
            shell.store.changeMarks { it.markRead(wasRead) }
            settle(20)
            assertNull(taskRow("cnv_test_t2").groundColor)
            assertEquals(listOf("thread:$OTHER_ROOT", "task:cnv_test_t2", "thread:$MUTED_ROOT"), linesBelow())

            // Unread only, beside the capsules, keeps what is unread in Tasks and threads alike; the tab's dot stays.
            val unreadOnly = inbox.findViewById<View>(R.id.inbox_unread_only)
            assertTrue(unreadOnly.isShown)
            unreadOnly.performClick()
            settle(10)
            assertTrue(inbox.unreadOnlyShown)
            assertEquals("On", unreadOnly.stateDescription)
            val unreadOrder = inboxOrder(inbox)
            assertTrue("thread:$ROOT" in unreadOrder)
            assertTrue("thread:$WAIT_ROOT" in unreadOrder)
            assertFalse("a muted thread is not unread", "thread:$MUTED_ROOT" in unreadOrder)
            assertFalse("a read thread is not unread", "thread:$OTHER_ROOT" in unreadOrder)
            assertFalse("a done Task read before is not unread", "task:cnv_test_t3" in unreadOrder)
            assertTrue(tabBar.inboxUnreadShown)
            shot(activity, "$theme-4-inbox-all-unread")
            unreadOnly.performClick()
            settle(10)
            assertFalse(inbox.unreadOnlyShown)

            // Tasks lists Tasks & Requests only; Threads, not shown, carries its dot.
            switch.segment(InboxCategory.TASKS).performClick()
            settle(10)
            assertEquals(InboxCategory.TASKS, inbox.category)
            val unreadOnlyAt = unreadOnly.left
            assertTrue(inboxOrder(inbox).none { it.startsWith("thread:") })
            assertTrue(switch.dotShown(InboxCategory.THREADS))
            assertTrue(switch.segment(InboxCategory.THREADS).contentDescription.contains("Unread"))
            shot(activity, "$theme-4-inbox-tasks")
            frameByFrame(true)
            switch.segment(InboxCategory.THREADS).performClick()
            assertEquals(HapticFeedbackConstants.CLOCK_TICK, shadowOf(switch.segment(InboxCategory.THREADS)).lastHapticFeedbackPerformed())
            record(activity, "$theme-switch", frames = 30)
            frameByFrame(false)
            assertEquals(InboxCategory.THREADS, inbox.category)
            assertTrue(switch.dotShown(InboxCategory.TASKS))
            assertFalse(switch.dotShown(InboxCategory.ALL))
            // The filters keep their place on Threads, so Unread only does not move.
            assertEquals(unreadOnlyAt, unreadOnly.left)
            val rows = shell.descendants.filterIsInstance<InboxItemView>().filter { it.isShown }.toList()
            assertEquals(listOf(ROOT, WAIT_ROOT, OTHER_ROOT, MUTED_ROOT).map { "thread:$it" }, rows.map { it.tag })
            assertTrue(rows[0].unreadShown)
            assertTrue(rows[3].mutedShown)
            assertFalse(rows[3].unreadShown)
            // A Router Chat has only the Router and the member: its threads show no faces.
            assertTrue(rows.all { row -> row.descendants.none { it is ThreadReplyPill.FaceStack } })
            shot(activity, "$theme-5-inbox-threads")

            // A thread in the list opens its page over the Inbox.
            frameByFrame(true)
            rows[2].performClick()
            record(activity, "$theme-inbox-push", frames = 36)
            frameByFrame(false)
            settle(10)
            assertTrue(shell.descendants.filterIsInstance<View>().any { it.id == R.id.thread_timeline && it.isShown })
            // "View in chat" puts the Inbox back on its list and brings the Router Chat forward at the thread's root,
            // with no thread page over it.
            screen.openThread(ROOT, animate = false)
            settle(5)
            shell.descendants.single { it.id == R.id.thread_open_in_chat && it.isShown }.performClick()
            settle(40)
            assertNull(screen.shownThread)
            assertEquals(OTHER_ROOT, screen.revealing)
            assertTrue(Bundle().also(shell::saveState).getBoolean("shell.routerOpen"))
            assertTrue(shell.descendants.filterIsInstance<View>().none { it.id == R.id.thread_timeline && it.isShown })
            screen.closeThreads()
            shell.restoreState(Bundle().apply { putString("shell.tab", "INBOX"); putBoolean("shell.routerOpen", false) })
            settle(40)
            assertTrue(shell.descendants.filterIsInstance<View>().none { it.id == R.id.thread_open_in_chat && it.isShown })

            // Another Workspace's chat lists its own threads, on Tasks & Requests again.
            inbox.showCategory(InboxCategory.TASKS)
            settle(5)

            // Settings > Router settings: the switch for the thread replies, off by default.
            shell.restoreState(Bundle().apply { putString("shell.tab", "SETTINGS"); putBoolean("shell.routerOpen", false) })
            val settings = AppShell::class.java.getDeclaredField("settings").apply { isAccessible = true }.get(shell) as SettingsHost
            settings.open(surf.comma.android.settings.desktop.RouterSettingsPage(settings))
            settle(40)
            val row = shell.descendants.single { it.id == R.id.settings_router_thread_replies }
            assertFalse((row as android.view.ViewGroup).descendants.filterIsInstance<SettingsSwitch>().single().checked)
            shot(activity, "$theme-6-router-settings")
        } finally {
            surf.comma.android.ui.WallClock.now = deviceClock
            shell.release()
            screen.release()
            chat.close()
            tasks.close()
        }
    }

    /** Frames come one per 16 ms of the main looper, so a recording shows the motion at its own speed. */
    private fun frameByFrame(on: Boolean) {
        org.robolectric.shadows.ShadowChoreographer.setPaused(on)
        if (on) org.robolectric.shadows.ShadowChoreographer.setFrameDelay(java.time.Duration.ofMillis(16))
    }

    private fun settle(frames: Int) = repeat(frames) { ShadowLooper.idleMainLooper(16, TimeUnit.MILLISECONDS) }

    private fun record(activity: ComponentActivity, name: String, frames: Int) {
        repeat(frames) { index ->
            ShadowLooper.idleMainLooper(16, TimeUnit.MILLISECONDS)
            shots?.let { dir -> save(screenshot(activity), File(File(dir, name).apply { mkdirs() }, "%03d.png".format(index))) }
        }
    }

    /** What the Inbox's main list shows, top down: day titles, `task:<id>` and `thread:<root>`. */
    private fun inboxOrder(inbox: InboxPage): List<String> {
        val list = inbox.findViewById<android.view.ViewGroup>(R.id.inbox_list)
        return (0 until list.childCount).map(list::getChildAt).filter { it.isShown }.sortedBy { it.top }.mapNotNull { child ->
            val row = (child as? surf.comma.android.tasks.list.SwipeRow)?.row
            when {
                row is InboxItemView -> row.tag as String?
                child is android.widget.TextView -> child.text.toString()
                else -> null
            }
        }
    }

    private fun windowX(view: View) = IntArray(2).also(view::getLocationInWindow)[0]
    private fun windowY(view: View) = IntArray(2).also(view::getLocationInWindow)[1]
    private fun windowCentreY(view: View) = IntArray(2).also(view::getLocationInWindow)[1] + view.height / 2

    /** Lays [bar] out [width] wide and checks its parts sit side by side on one line, each whole and inside it. */
    private fun fitsOneLine(bar: android.view.ViewGroup, width: Int) {
        bar.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(bar.height, View.MeasureSpec.EXACTLY))
        bar.layout(bar.left, bar.top, bar.left + width, bar.top + bar.height)
        val parts = (0 until bar.childCount).map(bar::getChildAt).filter { it.visibility == View.VISIBLE }
        var end = 0
        for (part in parts) {
            assertTrue("$part from ${part.left} after $end", part.left >= end)
            assertTrue("$part to ${part.right} in $width", part.right <= width && part.top >= 0 && part.bottom <= bar.height)
            end = part.right
        }
        val capsules = bar.descendants.filterIsInstance<InboxCategorySwitch>().single()
        val last = capsules.segment(InboxCategory.THREADS)
        assertTrue("the last capsule ends at ${last.right} in ${capsules.width}", last.right <= capsules.width)
        bar.requestLayout()
    }

    private fun shot(activity: ComponentActivity, name: String) {
        shots?.let { save(screenshot(activity), File(it, "$name.png")) }
    }

    private fun screenshot(activity: ComponentActivity): Bitmap {
        val decor = activity.window.decorView
        // The offscreen renderer can drop a view's kept drawing once a sibling above it changes; every view draws again
        // for each frame, as a device's display lists keep them.
        fun redraw(view: View) {
            view.invalidate()
            (view as? android.view.ViewGroup)?.let { group -> for (i in 0 until group.childCount) redraw(group.getChildAt(i)) }
        }
        redraw(decor)
        val bitmap = Bitmap.createBitmap(decor.width, decor.height, Bitmap.Config.ARGB_8888)
        var result = -1
        PixelCopy.request(activity.window, bitmap, { result = it }, Handler(Looper.getMainLooper()))
        ShadowLooper.idleMainLooper()
        assertEquals(PixelCopy.SUCCESS, result)
        return bitmap
    }

    private fun save(bitmap: Bitmap, file: File) = file.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }

    private fun android.content.Context.dp(value: Int) = (value * resources.displayMetrics.density).toInt()

    private fun surf.comma.android.conversation.ChatMessage.text(): String =
        parts.filterIsInstance<surf.comma.android.conversation.MessagePart.Text>().joinToString("") { it.text }

    /** The session's core, with the Router Chat's window, its threads and a thread's page. */
    private class ThreadsCore(private val session: TestSessionCore) : CoreApi {
        val calls = CopyOnWriteArrayList<Pair<String, JSONObject>>()
        val subscribed = CopyOnWriteArrayList<JSONObject>()
        private val now = NOW
        @Volatile var group = ""
        /** The first read of a thread fails, as a lost connection would make it. */
        private var refusedReads = 1
        private val sent = MutableStateFlow<Map<String, List<JSONObject>>>(emptyMap())
        private val drafts = MutableStateFlow<Map<String, String>>(emptyMap())

        /** The core keeps [text] as [root]'s composer words. */
        fun draft(root: String, text: String) { drafts.value = drafts.value + (root to text) }

        private fun at(minutesAgo: Long) = now - minutesAgo * 60_000L

        private fun server(seq: Long, actor: String, text: String, minutesAgo: Long, root: String? = null) =
            message(seq, actor, text, id = "msg_test_$seq") {
                put("created_at", at(minutesAgo))
                root?.let { put("thread_root_message_id", it); put("reply_to_message_id", it) }
            }

        private val root = server(1, "user", ROOT_TEXT, 42)
        private val replies = listOf(server(2, "agent", REPLY_2, 41, ROOT), server(3, "user", REPLY_3, 30, ROOT),
            server(9, "agent", REPLY_4, 5, ROOT))
        private val main = listOf(server(5, "user", "Draft a short note to the team about the launch date.", 20),
            server(6, "agent", "Here's a draft: \"We're moving launch to Tuesday, May 12 so QA can finish the payments pass. " +
                "Thanks for the extra push this week.\"", 19),
            server(10, "user", "Summarize yesterday's support tickets.", 4))
        /** A thread where the Agent asks a question and, for the person's reply, asks for an account. */
        private val cardRoot = server(30, "user", "Connect my GitHub and book a room for the review.", 50)
        private val cardReplies = listOf(
            server(31, "agent", "Which room?", 49, CARD_ROOT).apply {
                val asked = surf.comma.android.conversation.AgentQuestion(CARD_QUESTION, "Which room?", listOf(
                    surf.comma.android.conversation.QuestionChoice("c1", "Small room"),
                    surf.comma.android.conversation.QuestionChoice("c2", "Large room")), false, allowOther = false,
                    state = surf.comma.android.conversation.QuestionState(surf.comma.android.conversation.QuestionStatus.OPEN)).json()
                getJSONArray("content").put(JSONObject().put("type", "question").put("prompt", "Which room?")
                    .put("choices", asked.getJSONArray("choices")).put("multi_select", false).put("allow_other", false)
                    .put("state", asked.getJSONObject("state")))
            },
            server(32, "user", "Use my GitHub account.", 48, CARD_ROOT),
            server(33, "agent", "I need access to GitHub first.", 47, CARD_ROOT),
        )
        /** Whether the core lists the Router conversation's requests yet. */
        val requestsShown = MutableStateFlow(false)
        /** Whether the Task list has its Tasks, and whether the threads have unread replies. */
        val tasksShown = MutableStateFlow(true)
        /** How many readers follow the Router Chat's thread list now. */
        val threadsFollowed = java.util.concurrent.atomic.AtomicInteger()
        /** Older Tasks wait on the server. */
        val tasksMore = MutableStateFlow(false)
        val threadsUnread = MutableStateFlow(true)
        /** Whether the core lists the member's Collaborative Tasks yet, which name the people in them. */
        val collaborationsShown = MutableStateFlow(true)
        /** The thread list the core reports instead of the usual one, when set. */
        val threadsPage = MutableStateFlow<JSONObject?>(null)
        private fun requests(): JSONObject {
            fun request(id: String, source: String) = surf.comma.android.conversation.AgentRequest(id,
                surf.comma.android.conversation.AgentRequestStatus.PENDING, null, now + 90 * 60_000L, createdAt = now - 60_000L,
                sourceMessageId = source, provider = "github", reason = "Book rooms from your calendar.",
                authorizationUrl = "https://github.com/login/oauth/authorize?state=s", account = null).json()
            return JSONObject().put("requests", JSONArray().put(request("cap-thread", "msg_test_32"))
                .put(request("cap-root", ROOT)).put(request("cap-elsewhere", "msg_test_5")))
        }

        /** A person's later reply into the first thread, after the chat moved on: inline, it quotes the thread's root. */
        private val resumed = server(11, "user", "Also book the large room.", 3, ROOT)

        fun summary(root: String, count: Int, unread: Boolean, muted: Boolean, preview: String, rootText: String, minutesAgo: Long) =
            JSONObject().put("rootMessageId", root).put("rootSeq", 1).put("replyCount", count).put("lastReplySeq", 9)
                .put("lastReplyMessageId", "msg_test_9").put("lastReplyAt", at(minutesAgo)).put("hasPendingCard", false)
                .put("unread", unread).put("muted", muted).put("readSeq", 1).put("lastReplyPreview", preview)
                .put("rootPreview", rootText).put("participants", JSONArray()
                    .put(JSONObject().put("actorType", "agent").put("agentId", "agt_test_1").put("authorName", "Comma"))
                    .put(JSONObject().put("actorType", "user").put("userId", "usr_test_a").put("authorName", "Lin Example")))

        private fun chatView(scope: String): JSONObject {
            val inline = scope == "all"
            val shown = if (inline) listOf(root) + replies + main + resumed else listOf(root) + main
            val state = viewState(shown).put("appliedScope", scope).put("threadsIndexed", true).put("unreadThreadCount", 1)
                .put("conversation", JSONObject().put("id", "router").put("kind", "user_chat").put("title", "Comma").put("status", "active"))
            if (!inline) state.getJSONArray("serverMessages").getJSONObject(0)
                .put("threadSummary", summary(ROOT, 3, unread = true, muted = false, preview = REPLY_4, rootText = ROOT_TEXT, minutesAgo = 5))
            return viewValue(state)
        }

        /**
         * The Router Chat's threads: one unread, one waiting for the member, one asked from Slack that started a Task
         * (the Inbox titles it by the Task), and one muted.
         */
        fun threads(unread: Boolean = true) = JSONObject().put("status", "ready").put("hasMore", false).put("loadingMore", false)
            .put("unreadThreadCount", if (unread) 2 else 0).put("items", JSONArray()
                .put(summary(ROOT, 3, unread = unread, muted = false, preview = REPLY_4, rootText = ROOT_TEXT, minutesAgo = 5))
                .put(summary(WAIT_ROOT, 2, unread = unread, muted = false, preview = "Which calendar should I use?",
                    rootText = "Morning brief: 3 meetings, 2 reminders", minutesAgo = 26).put("hasPendingCard", true))
                .put(summary(OTHER_ROOT, 2, unread = false, muted = false,
                    preview = "14 tickets, 3 about checkout timeouts. I grouped them in the doc.",
                    rootText = "Summarize yesterday's support tickets", minutesAgo = 48)
                    .put("rootPlatformSource", "slack")
                    .put("taskTitle", "Support ticket digest").put("taskConversationId", "cnv_test_t4"))
                .put(summary(MUTED_ROOT, 1, unread = true, muted = true, preview = "Reminder set for tomorrow 9:00.",
                    rootText = "Remind me to send the invoices", minutesAgo = 60 * 3)))

        private fun detail(rootId: String, pending: List<JSONObject>) = JSONObject().put("status", "ready")
            .put("root", viewMessage(when (rootId) {
                ROOT -> root
                CARD_ROOT -> cardRoot
                else -> server(20, "user", "Summarize yesterday's support tickets", 60 * 27)
            }))
            .put("summary", summary(rootId, 3, unread = false, muted = rootId == MUTED_ROOT, preview = REPLY_4, rootText = ROOT_TEXT,
                minutesAgo = 5))
            .put("messages", JSONArray(when (rootId) {
                ROOT -> replies
                CARD_ROOT -> cardReplies
                else -> emptyList()
            }.map(::viewMessage)))
            .put("pending", JSONArray(pending)).put("hasOlder", false).put("loadingOlder", false)

        /** Four Tasks the Inbox shows: one waiting on review, three done. */
        private fun tasks(shown: Boolean = true): JSONObject {
            fun task(id: String, title: String, bucket: String, minutesAgo: Long) = JSONObject().put("kind", "agent_task")
                .put("conversationId", id).put("groupId", group).put("title", title).put("statusBucket", bucket)
                .put("status", bucket).put("updatedAt", at(minutesAgo))
            val items = if (!shown) JSONArray() else JSONArray()
                // A Task started from a Router Chat thread whose Worker has spoken, a Collaborative Task a member wrote in
                // last, a plain Task, and a Task started from a thread.
                .put(task("cnv_test_t1", "Review Lin's pricing page copy", "needs_review", 12)
                    .put("originThreadPreview", "Can you check the pricing page before launch?")
                    .put("latestAgentText", "Left two notes on the pricing table."))
                .put(task("cnv_test_t2", "Compare Q3 vendor quotes", "done", 95).put("latestCollabMessage",
                    // Who wrote it is named only by the collaborations the member is in.
                    JSONObject().put("userId", "usr_test_b").put("text", "I added two more quotes\n\nfrom the   Berlin vendors.")))
                .put(task("cnv_test_t5", "Invoice reminders", "done", 60 * 4).put("latestAgentText", "Sent two reminders."))
                .put(task("cnv_test_t3", "Book the team offsite venue", "done", 60 * 26)
                    .put("originThreadPreview", "Can you find a venue for the team offsite in May?"))
            return JSONObject().put("status", "ready").put("loaded", true).put("source", "live-sync").put("hasMore", false)
                .put("items", items)
                .put("tasks", JSONArray()).put("labels", JSONArray())
        }

        override suspend fun call(name: String, params: JSONObject): Any? {
            if (!name.startsWith("routerThreads") && !name.startsWith("chatView") && !name.startsWith("notifications") &&
                !name.startsWith("agentRequests") &&
                name != "router.refresh") {
                return session.call(name, params)
            }
            if (name == "router.refresh") return JSONObject().put("name", "Comma").put("reply_style", "chat")
            calls += name to params
            if (name == "routerThreads.markRead" && !params.has("unread") && refusedReads > 0) {
                refusedReads--
                throw surf.comma.android.core.CoreError("network", "offline")
            }
            if (name == "routerThreads.send") {
                val root = params.getString("rootMessageId")
                sent.value = sent.value + (root to sent.value[root].orEmpty() + JSONObject()
                    .put("clientRequestId", params.getString("clientRequestId"))
                    .put("text", params.getString("text")).put("createdAt", now).put("status", "sending"))
            }
            return JSONObject().put("ok", true)
        }

        override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> = when (topic.optString("topic")) {
            "chatView" -> {
                subscribed += topic
                MutableStateFlow(chatView(topic.optString("scope", "all"))).map { TopicValue.Value(read(it)) }
            }
            "routerThreads" -> {
                subscribed += topic
                kotlinx.coroutines.flow.combine(threadsUnread, threadsPage) { unread, page ->
                    TopicValue.Value(read(page ?: threads(unread)))
                }.onStart { threadsFollowed.incrementAndGet() }.onCompletion { threadsFollowed.decrementAndGet() }
            }
            "routerThreadMessages" -> {
                subscribed += topic
                val rootId = topic.getString("rootMessageId")
                kotlinx.coroutines.flow.combine(sent, drafts) { pending, words ->
                    TopicValue.Value(read(detail(rootId, pending[rootId].orEmpty()).put("draft", words[rootId].orEmpty())))
                }
            }
            "agentRequests" -> requestsShown.map { shown ->
                TopicValue.Value(read(if (shown) requests() else JSONObject().put("requests", JSONArray())))
            }
            "collaborations" -> collaborationsShown.map { shown ->
                val items = JSONArray()
                if (shown) items.put(JSONObject().put("id", "col_test_1").put("status", "active").put("title", "Compare Q3 vendor quotes")
                    .put("task", JSONObject().put("id", "cnv_test_t2").put("group_id", group))
                    .put("host", JSONObject().put("id", "usr_test_b").put("name", "Sam Example")))
                TopicValue.Value(read(JSONObject().put("items", items)))
            }
            "tasks" -> kotlinx.coroutines.flow.combine(tasksShown, tasksMore) { shown, more ->
                TopicValue.Value(read(tasks(shown).put("hasMore", more)))
            }
            "router" -> MutableStateFlow(JSONObject().put("name", "Comma").put("reply_style", "chat")).map { TopicValue.Value(read(it)) }
            else -> session.subscribe(topic, read)
        }
    }

    private companion object {
        /** A fixed now: what the screens say about time never depends on when the test runs. */
        const val NOW = 1_776_492_000_000L
        const val ROOT = "msg_test_1"
        const val OTHER_ROOT = "msg_test_20"
        const val WAIT_ROOT = "msg_test_40"
        const val MUTED_ROOT = "msg_test_50"
        const val CARD_ROOT = "msg_test_30"
        const val CARD_QUESTION = "msg_test_31"
        const val ROOT_TEXT = "Can you move Thursday's design review to Friday afternoon?"
        const val REPLY_2 = "Sure. Checking everyone's calendars now."
        const val REPLY_3 = "Make it 3 PM if that works."
        const val REPLY_4 = "Done. Friday 3:00 PM works for everyone, and I sent the update."
    }
}
