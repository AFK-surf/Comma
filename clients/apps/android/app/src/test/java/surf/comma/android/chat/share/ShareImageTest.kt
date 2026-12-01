package surf.comma.android.chat.share

import android.content.Intent
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import android.graphics.Canvas
import android.graphics.Color
import android.net.Uri
import android.provider.MediaStore
import android.view.View
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import kotlinx.coroutines.runBlocking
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
import org.robolectric.shadows.ShadowToast
import surf.comma.android.R
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.render.ChatMessageCell
import surf.comma.android.chat.render.MessageLayoutPrecomputer
import surf.comma.android.chat.render.MessageSelectionGeometry
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.media.GallerySaverTest
import java.io.File
import java.util.Calendar

/** A selection in a message as a picture: the card as drawn, and the sheet's save and share. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ShareImageTest {
    private val message = "提到，他的一些博士生很焦虑，担心 OpenAI 或 Anthropic 可能已经在内部做出了他们手里的题，却没有公开。" +
        "可成果一公布，又往往会因为质量受到学界质疑。实验室和数学界应该怎么合作？\n\n" +
        "陶哲轩：理想情况下，科技公司应该在让机器自动生成证明之前，就和数学界合作。一旦机器把那些证明吐出来，基本就没有什么好选项了。\n\n" +
        "但现在的问题是，科技公司和数学界的根本激励完全不同。公司是在解数学题，可它们主要想做的是训练自己的模型。"

    /** A person's message: plain text, which needs no Markdown tree. */
    private fun prepare(text: String): PreparedChatMessage = runBlocking {
        MessageLayoutPrecomputer().prepareChanged(emptyList(), listOf(ChatMessage(
            id = 1, conversationId = "share-test", turnId = "reply", role = ChatRole.USER, text = text, createdAt = 0, markdown = null)),
            viewportWidthPx = 1233, density = 3f, fontScale = 1f, darkTheme = false).single()
    }

    private fun shoot(bitmap: Bitmap, name: String) {
        val dir = System.getenv("COMMA_SHOTS") ?: return
        File(dir).mkdirs()
        File(dir, "$name.png").outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }

    private fun shoot(view: View, name: String) {
        val bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        view.draw(Canvas(bitmap))
        shoot(bitmap, name)
    }

    private fun luma(color: Int) = (Color.red(color) * 299 + Color.green(color) * 587 + Color.blue(color) * 114) / 1000

    /**
     * The picture is 1,320 pixels wide. Its lines keep to the measure and none starts with a closing mark; the
     * selection is in ink, and the context's first line has all but faded into the paper.
     */
    @Test fun theCardSetsTheSelectionInInkAndFadesTheContext() = Robolectric.buildActivity(ComponentActivity::class.java).use { built ->
        val activity = built.setup().get()
        val from = message.indexOf("ropic")
        val to = message.indexOf("就和数学界合作。") + "就和数学界合作。".length
        val slice = ShareCardText.plan(ShareCardText.selection(message, from, to)!!)
        assertTrue(slice.beforeContext.endsWith("OpenAI 或 Anth"))
        assertEquals(ShareJoin.INLINE, slice.beforeJoin)

        val date = Calendar.getInstance().apply { set(2026, Calendar.NOVEMBER, 27) }
        val card = ShareCardRenderer.render(activity, slice, "整理陶哲轩访谈：AI 证明与数学界合作要点", date)
        shoot(card.bitmap, "share-card")
        assertEquals(1320, card.bitmap.width)
        assertEquals((card.height * 3).toInt(), card.bitmap.height)
        assertEquals("2026.11.27", ShareCardRenderer.dateLabel(date))

        val lines = ShareCardRenderer.lines(slice, 360f) { it.codePointCount(0, it.length) * 17.5f }
        assertTrue(lines.size > 6)
        assertTrue(lines.none { it.text.first() in "，。！？；：、" })
        assertTrue("the selection keeps its paragraph break", lines.any { it.paragraphEnd })
        assertTrue("the context and the selection share the line they meet on", lines.any { it.segments.size == 2 && it.hasSelected })

        // The darkest pixel of each row of the body, between the margins and above the footer.
        val rows = (180 until card.bitmap.height - 420).map { y -> (120 until 1200 step 2).minOf { x -> luma(card.bitmap.getPixel(x, y)) } }
        assertTrue("the selection is in ink", rows.min() < 80)
        val firstText = rows.indexOfFirst { it < 240 }
        assertTrue("the context fades in from the paper", rows.subList(firstText, firstText + 12).min() > 205)
        // Each store code has its three finder squares' dark centres, and a mark in its cleared middle.
        for (code in listOf(card.iosCode, card.androidCode)) {
            val unit = code.width() / ShareCardCodes.SIZE
            fun dark(row: Float, col: Float) = luma(card.bitmap.getPixel(((code.left + col * unit) * 3).toInt(), ((code.top + row * unit) * 3).toInt())) < 80
            assertTrue(dark(3.5f, 3.5f) && dark(3.5f, 41.5f) && dark(41.5f, 3.5f))
            assertFalse("the quiet ring inside a finder", dark(1.5f, 3.5f))
        }
    }

    /**
     * Share as image on a selection opens the card's sheet. Save adds the PNG to the gallery through MediaStore, and
     * Share hands the same picture to the share sheet with a read grant; neither asks for a permission.
     */
    @Test fun aSelectionSavesToTheGalleryAndGoesToTheShareSheet() {
        val store = Robolectric.setupContentProvider(GallerySaverTest.FakeMediaStore::class.java, MediaStore.AUTHORITY)
        val item = prepare(message)
        Robolectric.buildActivity(ComponentActivity::class.java).use { built ->
            val activity = built.get().apply { setTheme(R.style.Theme_Chat) }
            built.setup()
            val cell = ChatMessageCell(activity).apply { bind(item) }
            activity.setContentView(FrameLayout(activity).apply { addView(cell) })
            ShadowLooper.idleMainLooper()
            cell.selectText()
            val selection = requireNotNull(cell.textSelection)
            val geometry = MessageSelectionGeometry(item)
            assertTrue(selection.selectRange(geometry.text.indexOf("ropic"), geometry.text.indexOf("就和数学界合作。") + 8))
            selection.shareImage()
            ShadowLooper.idleMainLooper()
            assertNull("the selection ends as its card opens", cell.textSelection)

            val preview = requireNotNull(activity.findViewById<View>(R.id.share_image_preview))
            ShadowLooper.idleMainLooper()
            shoot(activity.window.decorView, "share-sheet")
            assertTrue(preview.isShown)

            activity.findViewById<View>(R.id.share_image_save).performClick()
            ShadowLooper.idleMainLooper()
            val row = store.rows.values.single()
            assertEquals("image/png", row.getAsString(MediaStore.MediaColumns.MIME_TYPE))
            assertTrue(row.getAsString(MediaStore.MediaColumns.DISPLAY_NAME).matches(Regex("comma-share-\\d{8}\\.png")))
            assertEquals(0, row.getAsInteger(MediaStore.MediaColumns.IS_PENDING))
            val saved = BitmapFactory.decodeFile(store.files.values.single().path)
            assertEquals(1320, saved.width)
            assertEquals(activity.getString(R.string.media_viewer_saved), ShadowToast.getTextOfLatestToast())
            assertNull("no permission is asked for", shadowOf(activity).lastRequestedPermission)

            activity.findViewById<View>(R.id.share_image_share).performClick()
            ShadowLooper.idleMainLooper()
            val chooser = shadowOf(activity).nextStartedActivity
            assertEquals(Intent.ACTION_CHOOSER, chooser.action)
            val send = chooser.getParcelableExtra(Intent.EXTRA_INTENT, Intent::class.java)!!
            assertEquals("image/png", send.type)
            assertEquals(Intent.FLAG_GRANT_READ_URI_PERMISSION, send.flags and Intent.FLAG_GRANT_READ_URI_PERMISSION)
            val uri = send.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)!!
            assertEquals(uri, send.clipData!!.getItemAt(0).uri)
            assertEquals("image/png", activity.contentResolver.getType(uri))
            assertNotNull(activity.contentResolver.openInputStream(uri)!!.use(BitmapFactory::decodeStream))
        }
    }

    /** A selection too long for one card is refused with a notice and stays selected. */
    @Test fun aSelectionTooLongForOneCardStaysSelected() {
        val item = prepare("字".repeat(ShareCardText.MAX_CHARS + 1))
        Robolectric.buildActivity(ComponentActivity::class.java).use { built ->
            val activity = built.get().apply { setTheme(R.style.Theme_Chat) }
            built.setup()
            val cell = ChatMessageCell(activity).apply { bind(item) }
            activity.setContentView(FrameLayout(activity).apply { addView(cell) })
            ShadowLooper.idleMainLooper()
            cell.selectText()
            requireNotNull(cell.textSelection).shareImage()
            ShadowLooper.idleMainLooper()
            assertNotNull(cell.textSelection)
            assertNull(activity.findViewById<View>(R.id.share_image_preview))
            assertEquals(activity.getString(R.string.share_image_too_long, ShareCardText.MAX_CHARS), ShadowToast.getTextOfLatestToast())
        }
    }
}
