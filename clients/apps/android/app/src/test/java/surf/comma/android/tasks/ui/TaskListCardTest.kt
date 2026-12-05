package surf.comma.android.tasks.ui

import android.view.View
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper
import surf.comma.android.R
import surf.comma.android.chat.live.LiveRowKinds
import surf.comma.android.chat.live.TaskListRow
import surf.comma.android.chat.live.WriterFace
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.render.ChatCardRendererRegistry
import surf.comma.android.chat.render.MessageLayoutPrecomputer
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.settings.AvatarSource
import surf.comma.android.tasks.TaskModelSummary
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.data.TaskDataState
import surf.comma.android.ui.theme.UiSansTypeface

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w360dp-h740dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class TaskListCardTest {
    private val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
    private val theme = TaskTheme(activity)
    private val width = activity.resources.displayMetrics.widthPixels
    private val cardLayout = TaskRefCardLayout(theme, activity.getString(R.string.chat_task_ref), UiSansTypeface)
    private val precomputer = MessageLayoutPrecomputer(cardHeights = cardLayout)
    private val updatedAt = 1_790_000_000_000L

    private fun listMessage(items: List<LiveRowKinds.TaskRef>) = ChatMessage(
        id = 11, conversationId = "chat", role = ChatRole.AGENT, text = "", createdAt = 1,
        cardKind = LiveRowKinds.TASK_LIST,
        cardPayload = LiveRowKinds.encodeTaskList(items),
    )

    private fun prepare(message: ChatMessage): PreparedChatMessage = runBlocking {
        precomputer.prepare(
            listOf(message),
            viewportWidthPx = width,
            density = activity.resources.displayMetrics.density,
            fontScale = 1f,
            darkTheme = false,
        ).single()
    }

    @Test fun `renders a compact bordered list card with live summaries and opens tapped tasks`() {
        val refs = listOf(
            LiveRowKinds.TaskRef("t1", "Alpha", "active", unavailable = false),
            LiveRowKinds.TaskRef("t2", "Beta", "completed", unavailable = false),
            LiveRowKinds.TaskRef("t3", "Gamma", "ready_for_review", unavailable = false),
        )
        val summaries = listOf(
            TaskSummary(
                "t1",
                "Fix captcha cursor",
                TaskStatusBucket.IN_PROGRESS,
                updatedAt = updatedAt,
                model = TaskModelSummary(kind = "catalog", name = "Claude Opus 4.6", vendor = "anthropic"),
            ),
            TaskSummary(
                "t2",
                "Support WebP images",
                TaskStatusBucket.DONE,
                updatedAt = updatedAt,
                model = TaskModelSummary(kind = "platform"),
            ),
            TaskSummary(
                "t3",
                "Tune list card layout",
                TaskStatusBucket.NEEDS_REVIEW,
                updatedAt = updatedAt,
                model = TaskModelSummary(kind = "catalog", name = "GPT-5.4", vendor = "openai"),
            ),
        )
        val opened = ArrayList<String>()
        val states = MutableStateFlow(TaskDataState(groupId = "g", summaries = summaries.associateBy { it.id }))
        val directory = TaskRefDirectory(MutableStateFlow(Any()), states) { true }.apply {
            onOpenTask = { opened += it }
            userAvatar = TaskListUserAvatar(AvatarSource.None, "Lin Chen", generation = 1L)
        }
        val host = FrameLayout(activity)
        directory.install(host)

        val prepared = prepare(listMessage(refs))
        val expectedHeight = TaskListCardMetrics(theme).heightPx(3)
        assertTrue(prepared.cellHeightPx >= expectedHeight)

        val renderer = ChatCardRendererRegistry.forKind(LiveRowKinds.TASK_LIST)!!
        val row = renderer.create(activity) as TaskListRow
        renderer.bind(row, prepared)
        host.addView(row)
        activity.setContentView(host)
        val job = activity.lifecycleScope.launch { directory.run() }
        ShadowLooper.idleMainLooper()
        host.measure(
            View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
        )
        host.layout(0, 0, host.measuredWidth, host.measuredHeight)

        assertEquals(3, row.card.rowCount)
        assertEquals("Fix captcha cursor", row.card.rowAt(0).titleText.toString())
        assertEquals(TaskStatusBucket.IN_PROGRESS, row.card.rowAt(0).glyphBucket)
        assertTrue(row.card.rowAt(0).hasModelIcon)
        assertTrue(row.card.rowAt(0).hasUserAvatar)
        assertTrue(row.card.rowAt(0).contentDescription.toString().contains("Claude Opus 4.6"))
        assertEquals("Support WebP images", row.card.rowAt(1).titleText.toString())
        assertEquals(TaskStatusBucket.DONE, row.card.rowAt(1).glyphBucket)
        assertTrue(row.card.rowAt(1).hasModelIcon)
        assertEquals(TaskStatusBucket.NEEDS_REVIEW, row.card.rowAt(2).glyphBucket)
        assertTrue(row.card.rowAt(2).hasModelIcon)

        row.card.rowAt(1).performClick()
        assertEquals(listOf("t2"), opened)
        job.cancel()
    }

    @Test fun `distinguishes collaborator stack, task requester avatar, and personal user avatar`() {
        val refs = listOf(
            LiveRowKinds.TaskRef("t_collab", "Collab", "active", unavailable = false),
            LiveRowKinds.TaskRef("t_req", "Request", "active", unavailable = false),
            LiveRowKinds.TaskRef("t_own", "Personal", "done", unavailable = false),
        )
        val summaries = listOf(
            TaskSummary(
                "t_collab",
                "Joint launch plan",
                TaskStatusBucket.IN_PROGRESS,
                updatedAt = updatedAt,
                together = listOf("u_self", "u_peer"),
                togetherCount = 2,
                model = TaskModelSummary(kind = "catalog", name = "Claude Opus 4.6", vendor = "anthropic"),
            ),
            TaskSummary(
                "t_req",
                "External partner audit",
                TaskStatusBucket.IN_PROGRESS,
                updatedAt = updatedAt,
                origin = "task_request",
                requestedByName = "Alex Kim",
                model = TaskModelSummary(kind = "platform"),
            ),
            TaskSummary(
                "t_own",
                "Weekly digest",
                TaskStatusBucket.DONE,
                updatedAt = updatedAt,
                model = TaskModelSummary(kind = "catalog", name = "GPT-5.4", vendor = "openai"),
            ),
        )
        val states = MutableStateFlow(TaskDataState(groupId = "g", summaries = summaries.associateBy { it.id }))
        val directory = TaskRefDirectory(MutableStateFlow(Any()), states) { true }.apply {
            userAvatar = TaskListUserAvatar(AvatarSource.None, "Lin Chen", generation = 1L)
            selfUserId = "u_self"
            peopleFaces = mapOf("u_peer" to WriterFace("Sam Rivera", null))
        }
        val host = FrameLayout(activity)
        directory.install(host)

        val prepared = prepare(listMessage(refs))
        val renderer = ChatCardRendererRegistry.forKind(LiveRowKinds.TASK_LIST)!!
        val row = renderer.create(activity) as TaskListRow
        renderer.bind(row, prepared)
        host.addView(row)
        activity.setContentView(host)
        val job = activity.lifecycleScope.launch { directory.run() }
        ShadowLooper.idleMainLooper()
        host.measure(
            View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
        )
        host.layout(0, 0, host.measuredWidth, host.measuredHeight)

        assertEquals("collaborators", row.card.rowAt(0).avatarKind)
        assertEquals("Lin Chen, Sam Rivera", row.card.rowAt(0).avatarLabel)
        assertEquals("requester", row.card.rowAt(1).avatarKind)
        assertEquals("Alex Kim", row.card.rowAt(1).avatarLabel)
        assertEquals("user", row.card.rowAt(2).avatarKind)
        assertEquals("Lin Chen", row.card.rowAt(2).avatarLabel)
        assertTrue(row.card.rowAt(0).hasAvatar)
        assertTrue(row.card.rowAt(1).hasAvatar)
        assertTrue(row.card.rowAt(2).hasUserAvatar)
        job.cancel()
    }
}
