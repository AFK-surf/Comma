package surf.comma.android.settings.desktop

import android.graphics.Bitmap
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import android.view.View
import android.view.ViewGroup
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.core.view.isVisible
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowDialog
import org.robolectric.shadows.ShadowLooper
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.AuthState
import surf.comma.android.auth.MemorySessions
import surf.comma.android.auth.TestAuthRepository
import surf.comma.android.auth.TestSessionCore
import surf.comma.android.auth.awaitState
import surf.comma.android.chat.live.LiveChatScreen
import surf.comma.android.conversation.AuthConversationSessions
import surf.comma.android.conversation.ChatView
import surf.comma.android.home.MeetingBotBar
import surf.comma.android.settings.SettingsContext
import surf.comma.android.settings.SettingsPage
import surf.comma.android.settings.SettingsPageLayout
import surf.comma.android.settings.SettingsRow
import surf.comma.android.settings.dp
import surf.comma.android.shell.AppShell
import surf.comma.android.tasks.data.ServerTaskRepository
import surf.comma.android.workspace.CommaApi
import surf.comma.android.workspace.WorkspaceStore
import java.io.File
import java.util.concurrent.TimeUnit

/**
 * Settings › Meetings, the invite sheet and Home's meeting bar on a real activity, drawn with the hardware pipeline:
 * what they send, and that nothing on them is cut off or covered at a phone's width. Set `COMMA_SHOT_DIR` to keep
 * each drawing as a PNG.
 */
// All identifiers, names and links below are invented test data.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-w390dp-h844dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class PersonalMeetingsPagesTest {
    private val h = DesktopHarness()
    private val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get().apply { setTheme(R.style.Theme_Chat) }
    private val frame = FrameLayout(activity).also(activity::setContentView)
    private val opened = mutableListOf<String>()
    private val toasts = mutableListOf<Pair<String, Boolean>>()

    private val ctx = object : SettingsContext {
        override val activity: ComponentActivity get() = this@PersonalMeetingsPagesTest.activity
        override val account get() = error("unused")
        override val local get() = error("unused")
        override val auth: AuthState get() = error("unused")
        override val replyNotifications get() = error("unused")
        override val devices get() = error("unused")
        override val workspaces get() = emptyList<surf.comma.android.auth.Workspace>()
        override fun open(page: SettingsPage) = Unit
        override fun requestBluetoothPermission() = Unit
        override fun requestBluetoothOn() = Unit
        override fun back() = Unit
        override fun pickAvatar() = Unit
        override fun signOut() = Unit
        override fun onRender(page: SettingsPage, render: () -> Unit) = render()
        override fun toast(text: String, failure: Boolean) { toasts += text to failure }
        override fun workspaceScope() = h.scope
        override fun openTask(id: String) { opened += id }
    }

    @After fun tearDown() = h.owner.cancel()

    private fun meeting(id: String, status: String, title: String?, started: String = "2026-12-01T09:30:00Z") = json(
        "meetingId" to id, "groupId" to "grp_test_1", "provider" to "google_meet", "status" to status,
        "meetUrl" to "https://meet.google.com/abc-defg-hij", "meetCode" to "abc-defg-hij", "title" to title, "botName" to null,
        "conversationId" to "cnv_$id", "startedAt" to started, "endedAt" to null, "errorReason" to null)

    private fun value(supported: Boolean = true, meetings: List<JSONObject> = emptyList(), workspace: String = "wsp_test") = json(
        "workspace" to workspace, "groupId" to "grp_test_1", "supported" to supported,
        "settings" to if (!supported) null else json("botName" to null, "effectiveBotName" to "Ada's Notetaker",
            "captionLanguage" to "cmn-Hans-CN", "calendarAutojoinMode" to "external_only", "preferLocalWhenDesktopActive" to true,
            "retainAudio" to true, "maxDurationSeconds" to 10_800, "maxActiveMeetings" to 1, "revision" to 3),
        "meetings" to JSONArray(meetings), "settingsError" to false, "meetingsError" to false)

    private val live = listOf(
        meeting("mtg_live", "in_meeting", "Quarterly roadmap review with the design team"),
        meeting("mtg_1", "ended", "Weekly sync", "2026-11-30T15:00:00Z"),
        meeting("mtg_2", "failed", null, "2026-11-28T08:00:00Z"),
    )

    private fun settle() = ShadowLooper.idleMainLooper(2, TimeUnit.SECONDS)

    private fun show(page: SettingsPage): View {
        frame.removeAllViews()
        frame.addView(page.view, FrameLayout.LayoutParams(-1, -1))
        settle()
        return page.view
    }

    private fun <T : View> find(root: View, id: Int): T =
        requireNotNull((root as? SettingsPageLayout)?.sections?.firstNotNullOfOrNull { it.findViewById<T>(id) } ?: root.findViewById(id)) { "no view $id" }

    /** [view] lies whole inside [within], and its text is not cut short. */
    private fun assertWhole(view: View, within: View) {
        val a = IntArray(2).also(view::getLocationInWindow)
        val b = IntArray(2).also(within::getLocationInWindow)
        assertTrue("$view starts inside", a[0] >= b[0] && a[1] >= b[1])
        assertTrue("$view ends inside", a[0] + view.width <= b[0] + within.width && a[1] + view.height <= b[1] + within.height)
        (view as? TextView)?.layout?.let { layout ->
            assertEquals("\"${view.text}\" is cut short", 0, (0 until layout.lineCount).sumOf(layout::getEllipsisCount))
        }
    }

    private fun View.centerY() = IntArray(2).also(::getLocationInWindow)[1] + height / 2f

    private fun shot(name: String) = shotOf(activity, name)

    @Test fun settingsShowTheBotsMeetingAndItsSettings() = settingsPage()

    @Config(qualifiers = "en-w390dp-h844dp-night-xxhdpi")
    @Test fun settingsInTheDark() = settingsPage()

    @Config(qualifiers = "zh-rCN-w320dp-h700dp-xxhdpi")
    @Test fun settingsOnANarrowPhoneInChinese() = settingsPage()

    private fun settingsPage() {
        h.core.publish("personalMeetings", value(meetings = live))
        h.core.on("personalMeetings.updateSettings") { it }
        h.core.on("personalMeetings.leave") { json("meetingId" to "mtg_live", "status" to "leaving") }
        val page = show(MeetingsSettingsPage(ctx))
        val card = find<MeetingBotCard>(page, R.id.meetings_card)
        assertTrue(card.isVisible)
        listOf(R.id.meetings_view_task, R.id.meetings_leave).forEach { assertWhole(find(page, it), card) }
        assertFalse("the bot is in a meeting: no second invitation", find<View>(page, R.id.meetings_invite).isVisible)
        // Each setting is one line: its title and value whole, the value and chevron level with the title.
        listOf(R.id.meetings_bot_name, R.id.meetings_language, R.id.meetings_autojoin).forEach { id ->
            val row = find<SettingsRow>(page, id)
            assertFalse("${row.title.text} has no description of its own", row.detail.isVisible)
            assertWhole(row.title, row)
            assertWhole(row.value, row)
            assertEquals("${row.title.text}: one line of title", 1, row.title.lineCount)
            val middle = row.title.centerY()
            assertEquals("${row.value.text} is level with its title", middle, row.value.centerY(), activity.dp(1).toFloat())
            assertEquals("${row.title.text}: the chevron is level with its title", middle, row.chevron.centerY(), activity.dp(1).toFloat())
        }
        // A meeting the bot could not join says so beside its time.
        page as SettingsPageLayout
        val failed = page.sections.flatMap { (it as ViewGroup).allViews() }.filterIsInstance<SettingsRow>()
            .single { it.title.text == "abc-defg-hij" }
        assertTrue(failed.detail.text.toString(), failed.detail.text.endsWith(activity.getString(R.string.ds_meetings_status_failed)))
        assertFalse("the status is no separate value", failed.value.isVisible)
        shot("settings-meetings")
        page.list.scrollToPosition(page.sections.lastIndex)
        settle()
        shot("settings-meetings-recent")
        page.list.scrollToPosition(0)
        settle()

        find<View>(page, R.id.meetings_view_task).performClick()
        assertEquals(listOf("cnv_mtg_live"), opened)

        find<View>(page, R.id.meetings_retain_audio).performClick()
        val sent = h.core.called("personalMeetings.updateSettings").single()
        assertEquals(false, sent.getBoolean("retainAudio"))
        assertEquals(3L, sent.getLong("revision"))

        find<View>(page, R.id.meetings_leave).performClick()
        settle()
        val dialog = requireNotNull(ShadowDialog.getLatestDialog())
        val confirm = (dialog.window!!.decorView as ViewGroup).allViews()
            .filterIsInstance<TextView>().last { it.text == activity.getString(R.string.ds_meetings_leave_confirm) }
        confirm.performClick()
        settle()
        assertEquals("mtg_live", h.core.called("personalMeetings.leave").single().getString("meetingId"))
    }

    @Test fun aFreeBotOffersTheInviteAndTheSheetChecksTheLink() = inviteSheet()

    @Config(qualifiers = "en-w390dp-h844dp-night-xxhdpi")
    @Test fun theInviteSheetInTheDark() = inviteSheet()

    @Config(qualifiers = "zh-rCN-w320dp-h700dp-xxhdpi")
    @Test fun theInviteSheetOnANarrowPhoneInChinese() = inviteSheet()

    private fun inviteSheet() {
        h.core.publish("personalMeetings", value(meetings = live.drop(1)))
        h.core.on("personalMeetings.join") { meeting("mtg_new", "joining", it.optString("title")) }
        val page = show(MeetingsSettingsPage(ctx))
        val invite = find<View>(page, R.id.meetings_invite)
        assertTrue(invite.isVisible && invite.isEnabled)
        assertWhole(invite, find(page, R.id.meetings_card))
        shot("settings-meetings-idle")

        invite.performClick()
        settle()
        val link = activity.findViewById<EditText>(R.id.meetings_join_link)
        val join = activity.findViewById<TextView>(R.id.meetings_join)
        assertNotNull(link)
        link.setText("https://zoom.us/j/1234")
        settle()
        assertFalse("another platform's link is refused", join.isEnabled)
        link.setText("meet.google.com/abc-defg-hij")
        activity.findViewById<EditText>(R.id.meetings_join_title).setText("Design review")
        settle()
        assertTrue(join.isEnabled)
        assertWhole(join, activity.window.decorView)
        shot("invite-sheet")

        join.performClick()
        settle()
        val sent = h.core.called("personalMeetings.join").single()
        assertEquals("https://meet.google.com/abc-defg-hij", sent.getString("meetUrl"))
        assertEquals("Design review", sent.getString("title"))
        assertEquals(listOf(activity.getString(R.string.ds_meetings_joined, "Ada's Notetaker") to false), toasts)
    }

    @Test fun teamWorkspacesAreToldTheBotIsPersonal() {
        h.core.publish("personalMeetings", value(supported = false))
        val page = show(MeetingsSettingsPage(ctx))
        assertFalse(find<View>(page, R.id.meetings_card).isVisible)
        val texts = (page as ViewGroup).allViews().filterIsInstance<TextView>().filter { it.isShown }.map { it.text.toString() }
        assertTrue(texts.toString(), activity.getString(R.string.ds_meetings_unsupported) in texts)
        assertFalse(activity.getString(R.string.ds_meetings_retain_audio) in texts)
    }

    @Test fun homeShowsTheMeetingBarUnderTheGreeting() = home()

    @Config(qualifiers = "en-w390dp-h844dp-night-xxhdpi")
    @Test fun homeInTheDark() = home()

    @Config(qualifiers = "zh-rCN-w320dp-h700dp-xxhdpi")
    @Test fun homeOnANarrowPhoneInChinese() = home()

    @Test fun homeHidesBarWhenDebugFlagIsOff() {
        h.owner.cancel()
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val shellActivity = controller.get()
            shellActivity.setTheme(R.style.Theme_Chat)
            controller.create()
            surf.comma.android.settings.SettingsGraph.local(shellActivity).setPersonalMeetingBot(false)
            val sessions = MemorySessions()
            val core = TestSessionCore(sessions)
            var subscribedPersonalMeetings = false
            core.topics = { topic ->
                if (topic.getString("topic") == "personalMeetings") {
                    subscribedPersonalMeetings = true
                    value(meetings = live, workspace = topic.getString("prefer"))
                } else null
            }
            AuthGraph.install(TestAuthRepository(sessions, core = core), CoroutineScope(SupervisorJob() + Dispatchers.Unconfined), core)
            val auth = AuthGraph.get(shellActivity)
            runBlocking {
                auth.start()
                auth.awaitState<AuthState.Login>()
                auth.sendCode("alice@example.test")
                auth.awaitState<AuthState.Login> { it.challengeId != null }
                auth.verify("123456")
                auth.awaitState<AuthState.Connected>()
            }
            val chat = ChatView(AuthConversationSessions(auth), null, io = Dispatchers.Unconfined)
            val screen = LiveChatScreen(shellActivity, chat, auth.state, retrySession = {}, onOpenAccount = {}, router = true)
            val tasks = ServerTaskRepository(AuthConversationSessions(auth), null, io = Dispatchers.Unconfined)
            val store = WorkspaceStore(shellActivity, auth, tasks, CommaApi(null))
            val shell = AppShell(shellActivity, screen, chat, store)
            shell.restoreState(Bundle().apply { putString("shell.tab", "HOME"); putBoolean("shell.routerOpen", false) })
            shellActivity.setContentView(shell)
            controller.start().resume().visible()
            try {
                ShadowLooper.idleMainLooper(2, TimeUnit.SECONDS)
                assertEquals(null, shellActivity.findViewById<MeetingBotBar>(R.id.home_meeting_bar))
                assertFalse("personalMeetings is not followed while Debug flag is off", subscribedPersonalMeetings)
            } finally {
                surf.comma.android.settings.SettingsGraph.local(shellActivity).setPersonalMeetingBot(false)
                screen.release()
                chat.close()
                tasks.close()
            }
        }
    }

    /** The whole signed-in app, as `AppShellTest` builds it, with Home showing and the bot in a meeting. */
    private fun home() {
        h.owner.cancel()
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val shellActivity = controller.get()
            shellActivity.setTheme(R.style.Theme_Chat)
            controller.create()
            surf.comma.android.settings.SettingsGraph.local(shellActivity).setPersonalMeetingBot(true)
            val sessions = MemorySessions()
            val core = TestSessionCore(sessions)
            core.topics = { topic ->
                if (topic.getString("topic") == "personalMeetings") value(meetings = live, workspace = topic.getString("prefer")) else null
            }
            AuthGraph.install(TestAuthRepository(sessions, core = core), CoroutineScope(SupervisorJob() + Dispatchers.Unconfined), core)
            val auth = AuthGraph.get(shellActivity)
            runBlocking {
                auth.start()
                auth.awaitState<AuthState.Login>()
                auth.sendCode("alice@example.test")
                auth.awaitState<AuthState.Login> { it.challengeId != null }
                auth.verify("123456")
                auth.awaitState<AuthState.Connected>()
            }
            val chat = ChatView(AuthConversationSessions(auth), null, io = Dispatchers.Unconfined)
            val screen = LiveChatScreen(shellActivity, chat, auth.state, retrySession = {}, onOpenAccount = {}, router = true)
            val tasks = ServerTaskRepository(AuthConversationSessions(auth), null, io = Dispatchers.Unconfined)
            val store = WorkspaceStore(shellActivity, auth, tasks, CommaApi(null))
            val shell = AppShell(shellActivity, screen, chat, store)
            // Home, not the router chat a fresh sign-in opens.
            shell.restoreState(Bundle().apply { putString("shell.tab", "HOME"); putBoolean("shell.routerOpen", false) })
            shellActivity.setContentView(shell)
            controller.start().resume().visible()
            try {
                ShadowLooper.idleMainLooper(2, TimeUnit.SECONDS)
                val bar = shellActivity.findViewById<MeetingBotBar>(R.id.home_meeting_bar)
                assertNotNull("the bar shows while the bot is in a meeting", bar)
                assertWhole(bar.findViewById(R.id.home_meeting_leave), bar)
                val tabs = shellActivity.findViewById<View>(R.id.tab_home)
                val barBottom = IntArray(2).also(bar::getLocationInWindow)[1] + bar.height
                assertTrue("the bar stays clear of the tab bar", barBottom < IntArray(2).also(tabs::getLocationInWindow)[1])
                shotOf(shellActivity, "home-meeting-bar")
            } finally {
                surf.comma.android.settings.SettingsGraph.local(shellActivity).setPersonalMeetingBot(false)
                screen.release()
                chat.close()
                tasks.close()
            }
        }
    }

    private fun shotOf(target: ComponentActivity, name: String) {
        val dir = System.getenv("COMMA_SHOT_DIR") ?: return
        val decor = target.window.decorView
        val bitmap = Bitmap.createBitmap(decor.width, decor.height, Bitmap.Config.ARGB_8888)
        var result = -1
        PixelCopy.request(target.window, bitmap, { result = it }, Handler(Looper.getMainLooper()))
        ShadowLooper.idleMainLooper()
        assertEquals(PixelCopy.SUCCESS, result)
        val night = target.resources.configuration.isNightModeActive
        File(dir).mkdirs()
        File(dir, "$name-${target.resources.configuration.screenWidthDp}dp-${if (night) "dark" else "light"}.png").outputStream().use {
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, it)
        }
    }

    private fun ViewGroup.allViews(): List<View> = (0 until childCount).flatMap { index ->
        val child = getChildAt(index)
        listOf(child) + ((child as? ViewGroup)?.allViews() ?: emptyList())
    }
}
