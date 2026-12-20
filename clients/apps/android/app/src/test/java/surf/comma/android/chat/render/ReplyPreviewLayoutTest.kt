package surf.comma.android.chat.render

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.MotionEvent
import android.view.View
import androidx.activity.ComponentActivity
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi")
class ReplyPreviewLayoutTest {
    private val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
    private val density = activity.resources.displayMetrics.density

    @Test
    fun `reply preview pill lays out above assistant bubble, invalidates cache, and handles taps`() {
        val precomputer = MessageLayoutPrecomputer(bubbles = true)
        val widthPx = (411 * density).toInt()
        val base = ChatMessage(
            id = 10L,
            conversationId = "cnv_home",
            turnId = "t1",
            role = ChatRole.AGENT,
            text = "Screenshots are ready.",
            createdAt = 1_000L,
        )
        val withPreview = base.copy(
            replyPreviewText = "Generate two light-mode screenshots",
            replyPreviewTargetKey = "r:req-1",
            replyPreviewTargetMessageId = "msg_1",
        )

        val plainPrepared = runBlocking {
            precomputer.prepareChanged(emptyList(), listOf(base), widthPx, density, 1f, darkTheme = false)
        }.single()
        val previewPrepared = runBlocking {
            precomputer.prepareChanged(emptyList(), listOf(withPreview), widthPx, density, 1f, darkTheme = false)
        }.single()

        val preview = previewPrepared.replyPreview
        assertNotNull("reply preview should be laid out above the bubble", preview)
        assertTrue("bubble must sit below the reply preview pill",
            previewPrepared.bubbleTopPx > preview!!.topPx + preview.heightPx)
        assertTrue("cell height must grow to include the reply preview",
            previewPrepared.cellHeightPx > plainPrepared.cellHeightPx)
        assertNotEquals("cache key must change when reply preview changes",
            plainPrepared.cacheKey, previewPrepared.cacheKey)

        val cell = ChatMessageCell(activity)
        val taps = ArrayList<Pair<String?, String>>()
        cell.onReplyPreviewClick = { key, msgId -> taps += key to msgId }
        cell.bind(previewPrepared)
        cell.measure(
            View.MeasureSpec.makeMeasureSpec(widthPx, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(previewPrepared.cellHeightPx, View.MeasureSpec.EXACTLY),
        )
        cell.layout(0, 0, widthPx, previewPrepared.cellHeightPx)

        // Draw onto an offscreen canvas to confirm zero runtime drawing errors.
        val bitmap = Bitmap.createBitmap(widthPx, previewPrepared.cellHeightPx.coerceAtLeast(1), Bitmap.Config.ARGB_8888)
        cell.draw(Canvas(bitmap))

        // Tap inside the reply preview pill -> fires onReplyPreviewClick.
        val pillX = cell.columnLeft() + preview.widthPx / 2f
        val pillY = preview.topPx + preview.heightPx / 2f
        val down = MotionEvent.obtain(0L, 0L, MotionEvent.ACTION_DOWN, pillX, pillY, 0)
        val up = MotionEvent.obtain(0L, 20L, MotionEvent.ACTION_UP, pillX, pillY, 0)
        assertTrue(cell.onTouchEvent(down))
        assertTrue(cell.onTouchEvent(up))
        down.recycle()
        up.recycle()
        assertEquals(listOf("r:req-1" to "msg_1"), taps)

        // Tap inside the bubble body below -> does not trigger reply preview click.
        val bodyY = previewPrepared.bubbleTopPx + previewPrepared.bubbleHeightPx / 2f
        val bodyDown = MotionEvent.obtain(30L, 30L, MotionEvent.ACTION_DOWN, pillX, bodyY, 0)
        val bodyUp = MotionEvent.obtain(30L, 50L, MotionEvent.ACTION_UP, pillX, bodyY, 0)
        cell.onTouchEvent(bodyDown)
        cell.onTouchEvent(bodyUp)
        bodyDown.recycle()
        bodyUp.recycle()
        assertEquals(listOf("r:req-1" to "msg_1"), taps)

        // A reply preview starts a new visual thread, so a preceding assistant bubble ends its run with a tail.
        val pair = runBlocking {
            precomputer.prepare(
                listOf(base.copy(id = 9L, text = "Previous answer."), withPreview),
                widthPx, density, 1f, darkTheme = false,
            )
        }
        assertTrue("preceding assistant bubble before a reply preview must get its tail", pair[0].tailPx > 0)
    }

    @Test
    @org.robolectric.annotation.GraphicsMode(org.robolectric.annotation.GraphicsMode.Mode.NATIVE)
    fun `over a person's short reply the quote ends at the bubble's right edge and stays on screen`() {
        val precomputer = MessageLayoutPrecomputer(bubbles = true)
        val widthPx = (411 * density).toInt()
        val reply = ChatMessage(
            id = 11L, conversationId = "cnv_home", turnId = "t2", role = ChatRole.USER, text = "Yes",
            createdAt = 2_000L, replyPreviewText = "Can you move Thursday's design review to Friday afternoon?",
            replyPreviewTargetMessageId = "msg_1",
        )
        val prepared = runBlocking { precomputer.prepareChanged(emptyList(), listOf(reply), widthPx, density, 1f, darkTheme = false) }.single()
        val preview = prepared.replyPreview!!
        val cell = ChatMessageCell(activity)
        val taps = ArrayList<String>()
        cell.onReplyPreviewClick = { _, id -> taps += id }
        cell.bind(prepared)
        cell.measure(View.MeasureSpec.makeMeasureSpec(widthPx, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(prepared.cellHeightPx, View.MeasureSpec.EXACTLY))
        cell.layout(0, 0, widthPx, prepared.cellHeightPx)
        // The quote is wider than the bubble: anchored at the bubble's right edge, it ends inside the cell.
        val right = widthPx - prepared.sideMarginPx
        assertTrue("the quote (${preview.widthPx}) is wider than its bubble (${prepared.bubbleWidthPx}) here", preview.widthPx > prepared.bubbleWidthPx)
        // Near its left edge, left of the bubble: where the quote is drawn, so where it takes the tap.
        val x = right - preview.widthPx + 6 * density
        val y = preview.topPx + preview.heightPx / 2f
        val down = MotionEvent.obtain(0L, 0L, MotionEvent.ACTION_DOWN, x, y, 0)
        val up = MotionEvent.obtain(0L, 20L, MotionEvent.ACTION_UP, x, y, 0)
        cell.onTouchEvent(down)
        cell.onTouchEvent(up)
        down.recycle()
        up.recycle()
        assertEquals(listOf("msg_1"), taps)
    }
}
