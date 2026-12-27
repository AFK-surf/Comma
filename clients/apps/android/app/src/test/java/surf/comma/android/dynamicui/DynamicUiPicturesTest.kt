package surf.comma.android.dynamicui

import android.graphics.Bitmap
import android.view.View
import android.widget.ImageView
import androidx.activity.ComponentActivity
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.runBlocking
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNotSame
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import surf.comma.android.chat.live.LiveRowKinds
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.render.MessageLayoutPrecomputer
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue

/** Generated UI in the transcript: which cards are drawn, in what order, and what a row shows of them. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DynamicUiPicturesTest {
    private val page = Robolectric.buildActivity(ComponentActivity::class.java).setup()
    private val activity = page.get()
    private val screenWidth = activity.resources.displayMetrics.widthPixels
    private val density = activity.resources.displayMetrics.density
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val drawn = mutableListOf<String>()
    private var gate: CompletableDeferred<Unit>? = null
    private var cardHeight = 900
    private var failing = false
    private var reading: CompletableDeferred<Unit>? = null
    private var payload = JSONObject().put("version", 4).put("view", JSONObject().put("type", "text").put("text", "Hi"))

    private val core = object : CoreApi {
        override suspend fun call(name: String, params: JSONObject): Any? = null

        override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> = flow {
            reading?.await()
            emit(TopicValue.Value(read(
                if (topic.getString("topic") == "dynamicUi") JSONObject().put("status", "ready").put("ui", payload)
                else JSONObject().put("state", JSONObject.NULL).put("cards", JSONObject.NULL))))
        }
    }
    private val painter = object : DynamicUiPainter {
        override suspend fun draw(activity: ComponentActivity, model: DynamicUiModel, key: DynamicUiPictureKey): DynamicUiPicture? {
            drawn += model.target.id
            gate?.await()
            if (failing) return null
            return DynamicUiPicture(Bitmap.createBitmap(key.widthPx, cardHeight, Bitmap.Config.ARGB_8888))
        }
    }
    private var account: DynamicUiAccount? = DynamicUiAccount(core, "group", "account", "workspace")
    private lateinit var pictures: DynamicUiPictures
    private val precomputer = MessageLayoutPrecomputer(cardHeights = DynamicUiCardLayout(activity), bubbles = true)

    @Before
    fun install() = use(DynamicUiPictures({ account }, painter, scope))

    @After
    fun remove() {
        DynamicUiPictures.install(null)
        scope.cancel()
    }

    private fun use(made: DynamicUiPictures) {
        pictures = made
        DynamicUiPictures.install(made)
    }

    private fun target(id: String) = DynamicUiTarget(id, "c", "m-$id", 0, "Summary of $id")

    private fun message(id: String, row: Long = 1) = ChatMessage(id = row, conversationId = "c", role = ChatRole.AGENT, text = "Summary of $id",
        createdAt = 0, cardKind = LiveRowKinds.INTERACTIVE_SUMMARY, cardPayload = target(id).json().toString())

    private fun layout(vararg messages: ChatMessage, previous: List<PreparedChatMessage> = emptyList()) =
        runBlocking { precomputer.prepareChanged(previous, messages.toList(), screenWidth, density, 1f, false) }

    private fun settle() = shadowOf(android.os.Looper.getMainLooper()).idle()

    private fun row(item: PreparedChatMessage, view: DynamicUiChatRow = DynamicUiChatRow(activity)) = view.apply {
        bind(item)
        measure(View.MeasureSpec.makeMeasureSpec(screenWidth, View.MeasureSpec.EXACTLY), View.MeasureSpec.UNSPECIFIED)
        layout(0, 0, measuredWidth, measuredHeight)
    }

    private val DynamicUiChatRow.summaryShown get() = getChildAt(0).visibility == View.VISIBLE
    private val DynamicUiChatRow.picture get() = (getChildAt(1) as ImageView).takeIf { it.visibility == View.VISIBLE }

    @Test fun `a row shows its summary until the card is drawn, then the card at its own height`() {
        val before = layout(message("a"))
        assertEquals(true, row(before.single()).summaryShown)
        settle()
        val after = layout(message("a"), previous = before)
        assertEquals(cardHeight, after.single().cellHeightPx - after.single().topMarginPx)
        val shown = row(after.single())
        assertEquals(false, shown.summaryShown)
        assertEquals("Summary of a", shown.picture!!.contentDescription)
        assertEquals(cardHeight, shown.picture!!.height)
        // Nothing changed since: the row keeps its layout and the card is not drawn again.
        assertSame(after.single(), layout(message("a"), previous = after).single())
        settle()
        assertEquals(listOf("a"), drawn)
    }

    @Test fun `cards are drawn one at a time, the newest first`() {
        gate = CompletableDeferred()
        layout(message("a", 1), message("b", 2), message("c", 3))
        settle()
        assertEquals(1, drawn.size)
        gate!!.complete(Unit)
        settle()
        assertEquals(listOf("c", "b", "a"), drawn)
    }

    @Test fun `a widget with a script of its own keeps its summary and is not asked for again`() {
        payload = JSONObject().put("version", 1).put("html", "<p>").put("script", "run()")
        val before = layout(message("a"))
        settle()
        val after = layout(message("a"), previous = before)
        settle()
        assertEquals(true, row(after.single()).summaryShown)
        assertEquals(emptyList<String>(), drawn)
    }

    @Test fun `a save draws the card again and the old picture stays until then`() {
        layout(message("a"))
        settle()
        val before = layout(message("a"))
        val key = pictures.key(activity, target("a"), row(before.single()).picture!!.width, false)!!
        val old = pictures.kept(key)
        cardHeight = 1200
        pictures.changed(key.state)
        val meanwhile = layout(message("a"), previous = before)
        assertSame(old!!.bitmap, (row(meanwhile.single()).picture!!.drawable as android.graphics.drawable.BitmapDrawable).bitmap)
        settle()
        val after = layout(message("a"), previous = meanwhile)
        assertEquals(1200, after.single().cellHeightPx - after.single().topMarginPx)
        assertNotSame(old, pictures.kept(key))
        assertEquals(listOf("a", "a"), drawn)
    }

    @Test fun `a picture dropped from memory leaves the row its height and comes back`() {
        // Room for one card of this size only.
        use(DynamicUiPictures({ account }, painter, scope, maxBytes = screenWidth * cardHeight * 4))
        val messages = arrayOf(message("a", 1), message("b", 2))
        layout(*messages)
        settle()
        val rows = layout(*messages)
        settle()
        assertEquals(setOf(cardHeight), rows.map { it.cellHeightPx - it.topMarginPx }.toSet())
        rows.forEach { item ->
            row(item)
            settle()
            val shown = row(item)
            assertEquals(false, shown.summaryShown)
            assertEquals(cardHeight, (shown.picture!!.drawable as android.graphics.drawable.BitmapDrawable).bitmap.height)
        }
    }

    @Test fun `another account never sees the card drawn for this one`() {
        layout(message("b"))
        settle()
        val drawnWidth = row(layout(message("b")).single()).picture!!.width
        val earlier = pictures.key(activity, target("b"), drawnWidth, false)!!
        assertNotNull(pictures.kept(earlier))
        gate = CompletableDeferred()
        layout(message("a"))
        settle()
        val key = pictures.key(activity, target("a"), drawnWidth, false)!!
        account = DynamicUiAccount(core, "group", "other", "workspace")
        gate!!.complete(Unit)
        settle()
        assertNull(pictures.heightPx(key))
        assertEquals(true, row(layout(message("a")).single()).summaryShown)
        assertNull("The pictures of the account before are let go", pictures.kept(earlier))
    }

    @Test fun `more cards than memory holds are each drawn once for their height`() {
        use(DynamicUiPictures({ account }, painter, scope, maxBytes = screenWidth * cardHeight * 4))
        val messages = Array(5) { message("m$it", it.toLong() + 1) }
        repeat(6) {
            layout(*messages)
            settle()
        }
        assertEquals(5, drawn.size)
        assertEquals(setOf(cardHeight), layout(*messages).map { it.cellHeightPx - it.topMarginPx }.toSet())
    }

    @Test fun `a card that cannot be drawn again shows its summary, and is tried once its page is back`() {
        use(DynamicUiPictures({ account }, painter, scope, maxBytes = screenWidth * cardHeight * 4))
        val messages = arrayOf(message("a", 1), message("b", 2))
        layout(*messages)
        settle()
        failing = true
        // Drawn newest first: the older one's picture is the one still kept.
        row(layout(*messages).last())
        settle()
        assertEquals(true, row(layout(*messages).last()).summaryShown)
        settle()
        val tries = drawn.size
        layout(*messages)
        settle()
        assertEquals(tries, drawn.size)
        failing = false
        page.pause().stop()
        page.start().resume()
        layout(*messages)
        settle()
        assertEquals(false, row(layout(*messages).last()).summaryShown)
    }

    @Test fun `a card asked for while its page is behind is drawn when it is back`() {
        page.pause().stop()
        layout(message("a"))
        settle()
        assertEquals(emptyList<String>(), drawn)
        page.start().resume()
        layout(message("a"))
        settle()
        assertEquals(listOf("a"), drawn)
    }

    @Test fun `a page that is gone by the time its card is read draws nothing`() {
        reading = CompletableDeferred()
        layout(message("a"))
        settle()
        page.pause().stop().destroy()
        reading!!.complete(Unit)
        settle()
        assertEquals(emptyList<String>(), drawn)
    }

    @Test fun `a widget whose view has no type is not drawn`() {
        payload = JSONObject().put("version", 4).put("view", JSONObject()).put("html", "<p>").put("script", "run()")
        layout(message("a"))
        settle()
        assertEquals(emptyList<String>(), drawn)
    }

    @Test fun `a page that opens no widget has no press on the card`() {
        layout(message("a"))
        settle()
        val item = layout(message("a")).single()
        assertEquals(false, row(item).picture!!.isClickable)
        assertEquals(true, row(item, DynamicUiChatRow(activity).apply { hostOf = { {} } }).picture!!.isClickable)
    }
}
