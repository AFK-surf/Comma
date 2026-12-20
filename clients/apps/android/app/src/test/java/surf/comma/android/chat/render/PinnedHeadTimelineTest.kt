package surf.comma.android.chat.render

import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import surf.comma.android.R
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import java.util.concurrent.TimeUnit

/**
 * A list whose first rows stay first (a thread's root and the line under it): older rows read in after them keep the
 * row the reader looks at where it is, as older messages read at the top of a chat do.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class PinnedHeadTimelineTest {
    private fun row(id: Long) = PreparedChatMessage(
        message = ChatMessage(id = id, conversationId = "cnv_test", turnId = "turn-$id", role = ChatRole.AGENT, text = "",
            createdAt = 0),
        cacheKey = "$id", contents = emptyList(), blocks = emptyList(), bubbleWidthPx = 0, bubbleHeightPx = 0,
        bubbleTopPx = 0, cellHeightPx = ROW_PX, horizontalPaddingPx = 0, verticalPaddingPx = 0, sideMarginPx = 0,
        topMarginPx = 0, cornerRadiusPx = 0f, drawBubble = false, imageCornerRadiusPx = 0f, imageSources = emptyList(),
    )

    private fun settle() = repeat(10) { ShadowLooper.idleMainLooper(16, TimeUnit.MILLISECONDS) }

    @Test
    fun olderRowsReadAfterThePinnedHeadKeepTheReadersPlace() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get().apply { setTheme(R.style.Theme_Chat) }
        val timeline = ChatTimelineView(activity).apply { stacksFromEnd = false; pinnedHead = 2 }
        activity.setContentView(FrameLayout(activity).apply { addView(timeline, FrameLayout.LayoutParams(-1, 1200)) },
            ViewGroup.LayoutParams(-1, -1))
        settle()
        val head = listOf(row(1), row(2))
        val replies = (20L..29L).map(::row)
        timeline.submitPrepared(head + replies)
        settle()
        // The reader looks at reply 24, 100 px below the list's top.
        timeline.scrollToRow(24, 100)
        settle()
        val before = timeline.topOf(24)
        assertNotNull(before)

        timeline.submitPrepared(head + (10L..19L).map(::row) + replies)
        settle()
        assertEquals(before, timeline.topOf(24))
    }

    private fun ChatTimelineView.scrollToRow(id: Long, offset: Int) {
        val position = positionOf(id)
        (layoutManager as surf.comma.android.scroll.widget.LinearLayoutManager).scrollToPositionWithOffset(position, offset)
    }

    private fun ChatTimelineView.topOf(id: Long): Int? = viewForRow(id)?.top

    private companion object {
        const val ROW_PX = 300
    }
}
