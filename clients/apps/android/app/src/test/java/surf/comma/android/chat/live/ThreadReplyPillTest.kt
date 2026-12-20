package surf.comma.android.chat.live

import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import androidx.core.view.isVisible
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.ui.kit.dp

// Invented test data only.
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS-w320dp-h640dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ThreadReplyPillTest {
    private val deviceClock = surf.comma.android.ui.WallClock.now

    @After fun restore() {
        surf.comma.android.ui.WallClock.now = deviceClock
    }

    /** The bar as its row lays it out on the narrowest phone: as wide as the row lets it be, as tall as the row. */
    private fun laidOut(activity: android.content.Context, payload: ThreadBarPayload, mostDp: Int = 320 - 2 * 16 - 40,
                        rtl: Boolean = false): ThreadReplyPill {
        surf.comma.android.ui.WallClock.now = { 1_776_492_000_000L }
        val pill = ThreadReplyPill(activity).apply {
            bind(payload)
            if (rtl) line.layoutDirection = View.LAYOUT_DIRECTION_RTL
        }
        val height = ThreadRepliesLayout(activity).bodyHeightPx(
            ChatMessage(1, "c", "t", ChatRole.USER, "", 0, cardKind = LiveRowKinds.THREAD_REPLIES), 0, 0)!!
        // By default a 320dp row less its side margins and the room a bubble keeps on the far side.
        val most = activity.dp(mostDp)
        pill.measure(View.MeasureSpec.makeMeasureSpec(most, View.MeasureSpec.AT_MOST),
            View.MeasureSpec.makeMeasureSpec(height, View.MeasureSpec.EXACTLY))
        pill.layout(0, 0, pill.measuredWidth, pill.measuredHeight)
        return pill
    }

    private fun View.within(parent: ViewGroup) = left >= 0 && top >= 0 && right <= parent.width && bottom <= parent.height

    /** A bar that shows its faces, as a chat with more people in it does, unless [showFaces] is false. */
    private fun payload(count: Int, unread: Boolean = true, pendingCard: Boolean = false, faces: Int = 2, showFaces: Boolean = true) =
        ThreadBarPayload("msg_test_1", count, lastReplyAt = 1_776_492_000_000L - 5 * 60_000L, unread = unread, muted = false,
            pendingCard = pendingCard, streaming = false, faces = listOf(ThreadBarPayload.Face(true, "Comma"),
                ThreadBarPayload.Face(false, "Lin Example"), ThreadBarPayload.Face(false, "Sam Example")).take(faces),
            showFaces = showFaces)

    /** The system's largest text. */
    private fun largest(device: android.content.Context) = device.createConfigurationContext(
        android.content.res.Configuration(device.resources.configuration).apply { fontScale = 2f })

    private fun assertWhole(pill: ThreadReplyPill) {
        val line = pill.line
        // The line fits the bar, and every part of it fits the line: nothing is cut at a top, bottom or side.
        assertTrue("line ${line.bottom} in bar ${pill.height}", line.bottom <= pill.height && line.right <= pill.width)
        for (part in listOf(pill.faces, pill.count, pill.age, pill.unread).filter { it.visibility == View.VISIBLE })
            assertTrue("$part at ${part.left},${part.top}-${part.right},${part.bottom} in ${line.width}x${line.height}", part.within(line))
        assertTrue(pill.count.measuredHeight <= line.height)
    }

    @Test fun `at the standard size the bar is one 20dp line over its empty target`() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val pill = laidOut(activity, payload(3))
        assertEquals(activity.dp(ThreadRepliesRenderer.BAR_HEIGHT_DP.toInt()), pill.height)
        assertEquals(activity.dp(ThreadRepliesRenderer.LINE_HEIGHT_DP.toInt()), pill.line.height)
        assertWhole(pill)
    }

    @Test fun `with the largest text on a narrow phone the line grows, keeps its count and Unread, and ends the rest`() {
        val device = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        // The system's largest text.
        val activity = device.createConfigurationContext(android.content.res.Configuration(device.resources.configuration)
            .apply { fontScale = 2f })
        // A Router Chat's bar, which shows no faces.
        val pill = laidOut(activity, payload(128, pendingCard = true, showFaces = false))
        assertTrue(pill.line.height > activity.dp(ThreadRepliesRenderer.LINE_HEIGHT_DP.toInt()))
        assertWhole(pill)
        // The count reads in full; what the thread waits on gives way, ending in an ellipsis.
        assertEquals(0, pill.count.layout.getEllipsisCount(0))
        assertTrue(pill.age.measuredWidth > 0)
        assertTrue(pill.age.layout.getEllipsisCount(0) > 0)
        assertTrue(pill.unread.visibility == View.VISIBLE)
        assertEquals(0, pill.unread.layout.getEllipsisCount(0))
        // Its empty target under the line stays as it is at the standard size.
        assertEquals(activity.dp((ThreadRepliesRenderer.BAR_HEIGHT_DP - ThreadRepliesRenderer.LINE_HEIGHT_DP).toInt()),
            pill.height - pill.line.height)
    }

    @Test fun `when the count takes all the room what the thread waits on gives way whole and Unread keeps its place`() {
        val activity = largest(Robolectric.buildActivity(ComponentActivity::class.java).setup().get())
        val pill = laidOut(activity, payload(128, pendingCard = true, faces = 1), mostDp = 180)
        assertEquals(0, pill.age.measuredWidth)
        assertTrue(pill.unread.visibility == View.VISIBLE)
        assertEquals(0, pill.unread.layout.getEllipsisCount(0))
        assertWhole(pill)
    }

    @Test fun `an unread bar says Unread in orange in place of the age, and a read one shows its age`() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val unread = laidOut(activity, payload(3, showFaces = false))
        assertTrue(unread.unreadShown)
        assertEquals("Unread", unread.unread.text.toString())
        assertEquals(activity.getColor(surf.comma.android.R.color.token_fg_orange), unread.unread.currentTextColor)
        assertFalse(unread.age.isVisible)
        assertEquals("3 replies, Unread", unread.contentDescription)
        // Waiting on the member: what it waits on, then Unread.
        val waiting = laidOut(activity, payload(3, pendingCard = true, showFaces = false))
        assertEquals("Waiting for you", waiting.ageText.toString())
        assertTrue(waiting.age.right < waiting.unread.left)
        assertEquals("3 replies, Waiting for you, Unread", waiting.contentDescription)
        // Read: the quiet count and age, no mark.
        val read = laidOut(activity, payload(3, unread = false, showFaces = false))
        assertFalse(read.unreadShown)
        assertEquals("5m", read.ageText.toString())
        assertEquals("3 replies, 5m", read.contentDescription)
        assertWhole(read)
    }

    @Test fun `measured with no width limit, a read bar with no faces keeps its count and age`() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val pill = ThreadReplyPill(activity).apply { bind(payload(3, unread = false, showFaces = false)) }
        val unspecified = View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED)
        pill.measure(unspecified, unspecified)
        assertTrue(pill.count.measuredWidth > 0)
        assertTrue(pill.age.measuredWidth > 0)
        assertEquals(pill.count.measuredWidth + activity.dp(ThreadReplyPill.GAP_DP) + pill.age.measuredWidth, pill.line.measuredWidth)
    }

    @Test fun `a Router Chat's bar shows no faces, and its count leads the line`() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val pill = laidOut(activity, payload(3, showFaces = false))
        assertFalse(pill.faces.isVisible)
        assertEquals(0, pill.count.left)
        assertEquals(pill.count.right + activity.dp(ThreadReplyPill.GAP_DP), pill.unread.left)
        assertTrue(pill.unread.isVisible)
        assertEquals(pill.unread.right, pill.line.width)
        assertWhole(pill)
        // Right to left, the count leads from the right edge.
        val rtl = laidOut(activity, payload(3, showFaces = false), rtl = true)
        assertEquals(rtl.line.width, rtl.count.right)
        assertEquals(0, rtl.unread.left)
        assertWhole(rtl)
    }

    @Test fun `right to left, the line reads from the right and keeps its Unread`() {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val pill = laidOut(activity, payload(3), rtl = true)
        assertTrue(pill.faces.left > pill.count.left)
        assertTrue(pill.count.left > pill.unread.left)
        assertWhole(pill)
    }

    /** A thread page's divider row as the page lays it out. */
    private fun divider(activity: android.content.Context, rtl: Boolean): ThreadDividerRow {
        val message = ChatMessage(2, "c", "t", ChatRole.SYSTEM, "", 0, cardKind = LiveRowKinds.THREAD_DIVIDER, cardPayload = "3")
        val top = activity.dp(8)
        val side = activity.dp(16)
        val body = ThreadRepliesLayout(activity).bodyHeightPx(message, activity.dp(320), side)!!
        val item = surf.comma.android.chat.render.PreparedChatMessage(message = message, cacheKey = "divider", contents = emptyList(),
            blocks = emptyList(), bubbleWidthPx = 0, bubbleHeightPx = 0, bubbleTopPx = top, cellHeightPx = top + body,
            horizontalPaddingPx = 0, verticalPaddingPx = 0, sideMarginPx = side, topMarginPx = top, cornerRadiusPx = 0f,
            drawBubble = false, imageCornerRadiusPx = 0f, imageSources = emptyList())
        val row = ThreadDividerRow(activity).apply {
            if (rtl) layoutDirection = View.LAYOUT_DIRECTION_RTL
            bind(item)
        }
        row.measure(View.MeasureSpec.makeMeasureSpec(activity.dp(320), View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
        row.layout(0, 0, row.measuredWidth, row.measuredHeight)
        return row
    }

    @Test fun `a thread page's divider is 28dp at the standard size and grows with the text, mirrored right to left`() {
        val device = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val standard = divider(device, rtl = false)
        assertEquals(device.dp(8 + 28), standard.height)
        assertEquals(device.dp(16), standard.label.left)
        val large = divider(largest(device), rtl = true)
        assertTrue(large.label.top >= device.dp(8) && large.label.bottom <= large.height)
        assertEquals(large.width - device.dp(16), large.label.right)
    }
}
