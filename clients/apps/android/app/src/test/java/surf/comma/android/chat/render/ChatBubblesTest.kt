package surf.comma.android.chat.render

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Region
import android.view.View
import androidx.activity.ComponentActivity
import androidx.core.content.ContextCompat
import kotlinx.coroutines.runBlocking
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import surf.comma.android.R
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.model.MessageStatus
import surf.comma.android.chat.model.TimelineBlockKinds
import surf.comma.android.chat.live.LiveRowKinds
import kotlin.math.abs

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class ChatBubblesTest {
    private val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
    private val density = activity.resources.displayMetrics.density
    private val width = (411 * density).toInt()
    private fun dp(value: Float) = (value * density).toInt()

    private fun message(id: Long, role: ChatRole, text: String = "Hi", cardKind: String? = null,
                        status: MessageStatus = MessageStatus.COMPLETED, platform: String? = null) =
        ChatMessage(id, "c", "t", role, text, 0, status = status, cardKind = cardKind, platformSource = platform,
            // An agent's text as the core parsed it.
            markdown = if (role == ChatRole.AGENT && cardKind == null && text.isNotEmpty()) Md.of(text) else null)

    private fun prepare(vararg rows: ChatMessage, viewport: Int = width, fontScale: Float = 1f,
                        precomputer: MessageLayoutPrecomputer = MessageLayoutPrecomputer(bubbles = true)) =
        runBlocking { precomputer.prepare(rows.toList(), viewport, density, fontScale, false) }

    /** The widest a bubble may be: the row less both margins and 42 dp short of the far one. */
    private fun maxBubble(item: PreparedChatMessage, viewport: Int = width) =
        viewport - item.sideMarginPx * 2 - dp(42f)

    private fun bound(item: PreparedChatMessage, viewport: Int = width) = ChatMessageCell(activity).apply {
        bind(item)
        measure(View.MeasureSpec.makeMeasureSpec(viewport, View.MeasureSpec.EXACTLY), View.MeasureSpec.UNSPECIFIED)
        layout(0, 0, measuredWidth, measuredHeight)
    }

    private fun drawn(item: PreparedChatMessage, viewport: Int = width): Bitmap {
        val cell = bound(item, viewport)
        return Bitmap.createBitmap(cell.width, cell.height, Bitmap.Config.ARGB_8888).also { cell.draw(Canvas(it)) }
    }

    private fun color(id: Int) = ContextCompat.getColor(activity, id)

    /** Left edge of the bubble in the row. */
    private fun bubbleLeft(item: PreparedChatMessage, viewport: Int = width) =
        if (item.message.role == ChatRole.USER) viewport - item.sideMarginPx - item.bubbleWidthPx else item.sideMarginPx

    @Test fun `bubble body gaps match iOS in both directions and within a speaker`() {
        val rows = prepare(message(1, ChatRole.USER), message(2, ChatRole.AGENT),
            message(3, ChatRole.AGENT), message(4, ChatRole.USER), message(5, ChatRole.USER))
        val gaps = rows.zipWithNext { previous, next ->
            previous.cellHeightPx - previous.bubbleTopPx - previous.bubbleHeightPx + next.bubbleTopPx
        }
        assertEquals(listOf(12f, 6f, 20f, 6f).map(::dp), gaps)
    }

    @Test fun `cards and bubbles use the same speaker gaps`() {
        for (kind in listOf(LiveRowKinds.TASK_REF, LiveRowKinds.AGENT_REQUEST, LiveRowKinds.QUESTION,
            LiveRowKinds.CALL_LOG, LiveRowKinds.ATTACHMENT)) {
            val role = if (kind == LiveRowKinds.CALL_LOG) ChatRole.USER else ChatRole.AGENT
            val rows = prepare(message(1, ChatRole.USER), message(2, role, "", kind),
                message(3, role), message(4, role, "", kind), message(5, ChatRole.USER))
            fun bodyEnd(row: PreparedChatMessage) = if (row.bubbleHeightPx > 0)
                row.bubbleTopPx + row.bubbleHeightPx else row.cellHeightPx - row.tailPx
            val expected = if (role == ChatRole.USER) listOf(6f, 6f, 6f, 6f) else listOf(12f, 6f, 6f, 20f)
            assertEquals(kind, expected.map(::dp), rows.zipWithNext { a, b ->
                a.cellHeightPx - bodyEnd(a) + b.bubbleTopPx
            })
        }
    }

    @Test fun `a same turn card follows the visible bubble by six dp without a tail`() {
        val rows = prepare(message(1, ChatRole.AGENT, "五。"),
            message(2, ChatRole.AGENT, "", LiveRowKinds.TASK_REF))
        val bitmap = drawn(rows[0])
        val visibleBottom = (bitmap.height - 1 downTo 0).first { y ->
            (0 until bitmap.width).any { x -> android.graphics.Color.alpha(bitmap.getPixel(x, y)) > 0 }
        } + 1
        val cardTop = rows[0].cellHeightPx + rows[1].topMarginPx
        assertEquals("visible bubble to same-turn card", dp(6f), cardTop - visibleBottom)
        assertEquals("the card continues the speaker's run", 0, rows[0].tailPx)
    }

    @Test fun `inline code ending in punctuation stays inside its bubble at 200 percent text size`() {
        val row = prepare(message(1, ChatRole.AGENT, "`五。`"), fontScale = 2f).single()
        val bitmap = drawn(row)
        val right = bubbleLeft(row) + row.bubbleWidthPx
        val overflow = (row.bubbleTopPx until row.bubbleTopPx + row.bubbleHeightPx).sumOf { y ->
            (right until bitmap.width).count { x -> android.graphics.Color.alpha(bitmap.getPixel(x, y)) > 0 }
        }
        assertEquals("inline code background pixels outside the bubble", 0, overflow)
    }

    @Test fun `reply error and skeleton preserve the assistant tail without overlapping it`() {
        for (following in listOf(
            message(2, ChatRole.AGENT, "Failed", TimelineBlockKinds.REPLY_ERROR),
            message(2, ChatRole.AGENT, "", TimelineBlockKinds.LIVE_STATUS)
                .copy(cardPayload = TimelineBlockKinds.LIVE_STATUS_SKELETON),
        )) {
            val rows = prepare(message(1, ChatRole.AGENT), following)
            assertTrue(rows[0].tailPx > 0)
            assertTrue("next row must start after the reserved tail", rows[1].topMarginPx >= 0)
            val image = drawn(rows[0])
            val visibleBottom = (image.height - 1 downTo 0).first { y ->
                (0 until image.width).any { x -> android.graphics.Color.alpha(image.getPixel(x, y)) > 0 }
            } + 1
            assertTrue(rows[0].cellHeightPx + rows[1].topMarginPx - visibleBottom >= 0)
        }
    }

    @Test fun `trailing CJK punctuation keeps short replies visually centred`() {
        for (text in listOf("五", "五。", "五，", "五、", "五；", "五：", "五！", "五？", "五）", "五」", "五』", "五》", "五】", "五”", "五’")) {
            val row = prepare(message(1, ChatRole.AGENT, text)).single()
            val block = row.blocks.single() as PreparedContentBlock.Text
            val layout = block.layout
            val bounds = android.graphics.Rect()
            layout.paint.getTextBounds(text, 0, text.length, bounds)
            val left = row.horizontalPaddingPx + block.leftInsetPx + bounds.left
            val right = row.bubbleWidthPx - row.horizontalPaddingPx - block.leftInsetPx - bounds.right
            assertTrue("$text left $left right $right", abs(left - right) <= 2)
            assertTrue("$text must remain inside the bubble", right >= 0)
        }
        val wrapped = prepare(message(1, ChatRole.USER, "五。".repeat(60))).single()
        val block = wrapped.blocks.single() as PreparedContentBlock.Text
        val layout = block.layout
        val untrimmed = android.text.StaticLayout.Builder.obtain(layout.text, 0, layout.text.length,
            layout.paint, layout.width)
            .setBreakStrategy(android.graphics.text.LineBreaker.BREAK_STRATEGY_SIMPLE)
            .setHyphenationFrequency(android.text.Layout.HYPHENATION_FREQUENCY_NONE)
            .setIncludePad(false).build()
        assertTrue(layout.lineCount > 1)
        assertEquals((0 until untrimmed.lineCount).map(untrimmed::getLineEnd),
            (0 until layout.lineCount).map(layout::getLineEnd))
        for (line in 0 until layout.lineCount) {
            val bounds = android.graphics.Rect()
            layout.paint.getTextBounds(layout.text.toString(), layout.getLineStart(line), layout.getLineEnd(line), bounds)
            assertTrue("line $line glyphs must fit", wrapped.horizontalPaddingPx + block.leftInsetPx + bounds.right <= wrapped.bubbleWidthPx)
        }
    }

    @Test fun `both speakers get bubbles, and only the last of a run gets a tail`() {
        val rows = prepare(message(1, ChatRole.USER), message(2, ChatRole.USER),
            message(3, ChatRole.AGENT), message(4, ChatRole.AGENT))
        assertTrue(rows.all { it.drawBubble && it.tailable })
        assertEquals(listOf(false, true, false, true), rows.map { it.tailPx > 0 })
        assertTrue(rows.all { it.cornerRadiusPx == BubbleTail.RADIUS_DP * density })
        // The tail's room is below the bubble, inside the row.
        rows.filter { it.tailPx > 0 }.forEach {
            assertEquals(it.bubbleTopPx + it.bubbleHeightPx + it.tailPx, it.cellHeightPx)
            assertTrue(it.tailPx >= (BubbleTail.lowestDp * density).toInt())
        }
    }

    @Test fun `the typing bubble continues the agent's run, and its message takes the tail when it goes`() {
        val typing = message(3, ChatRole.AGENT, "", TimelineBlockKinds.LIVE_STATUS)
        val waiting = prepare(message(1, ChatRole.USER), message(2, ChatRole.AGENT), typing)
        assertEquals(0, waiting[1].tailPx)
        val precomputer = MessageLayoutPrecomputer(bubbles = true)
        val before = runBlocking { precomputer.prepare(listOf(message(1, ChatRole.USER), message(2, ChatRole.AGENT), typing),
            width, density, 1f, false) }
        val after = runBlocking { precomputer.prepareChanged(before, listOf(message(1, ChatRole.USER), message(2, ChatRole.AGENT)),
            width, density, 1f, false) }
        assertTrue(after[1].tailPx > 0)
        // Only the row's height below the bubble changed; the text was not laid out again.
        assertSame(before[1].blocks.first(), after[1].blocks.first())
        assertEquals(before[1].bubbleHeightPx, after[1].bubbleHeightPx)
        assertFalse(before[1].cacheKey == after[1].cacheKey)
        // Taking the tail away again gives back the same row.
        val again = runBlocking { precomputer.prepareChanged(after, listOf(message(1, ChatRole.USER), message(2, ChatRole.AGENT), typing),
            width, density, 1f, false) }
        assertEquals(before[1].cacheKey, again[1].cacheKey)
        assertEquals(before[1].cellHeightPx, again[1].cellHeightPx)
    }

    @Test fun `cards continue their speaker run while cards and gaps get no tail`() {
        val rows = prepare(message(1, ChatRole.AGENT), message(2, ChatRole.AGENT, "", LiveRowKinds.TASK_REF),
            message(3, ChatRole.AGENT), message(4, ChatRole.SYSTEM, "Loading missed messages…"),
            message(5, ChatRole.AGENT, "Something went wrong", TimelineBlockKinds.REPLY_ERROR, MessageStatus.FAILED))
        assertEquals(0, rows[0].tailPx)
        assertTrue(rows[2].tailPx > 0)
        listOf(1, 3, 4).forEach { assertEquals(0, rows[it].tailPx) }
        assertFalse("a gap is not an agent bubble", rows[3].tailable)
        assertFalse(rows[4].tailable)
    }

    @Test fun `short messages hug their text, long ones stop at the available width`() {
        for (role in listOf(ChatRole.USER, ChatRole.AGENT)) {
            val short = prepare(message(1, role, "Ok")).single()
            assertTrue("$role short ${short.bubbleWidthPx}", short.bubbleWidthPx < dp(80f))
            assertTrue(short.bubbleWidthPx >= dp(50f))
            val long = prepare(message(2, role, "word ".repeat(120))).single()
            assertTrue("$role long ${long.bubbleWidthPx}", long.bubbleWidthPx in maxBubble(long) - dp(48f)..maxBubble(long))
            val link = prepare(message(3, role, "https://example.org/" + "a".repeat(300))).single()
            assertTrue(link.bubbleWidthPx <= maxBubble(link))
            assertTrue(link.blocks.all { it !is PreparedContentBlock.Text || it.layout.width <= maxBubble(link) - link.horizontalPaddingPx * 2 })
        }
    }

    @Test fun `one agent message is one bubble, however many paragraphs and blocks it has`() {
        val text = "First paragraph.\n\n## A heading\n\n- one\n- two\n\n> quoted\n\n```kt\nval x = 1\n```\n\n" +
            "| A | B |\n|---|---|\n| 1 | 2 |\n\nLast paragraph."
        val rows = prepare(message(1, ChatRole.USER, "q"), message(2, ChatRole.AGENT, text))
        val reply = rows.last()
        assertTrue(reply.drawBubble)
        assertTrue(reply.blocks.size > 5)
        assertEquals(maxBubble(reply), reply.bubbleWidthPx)
        // Every block sits inside the bubble's padding.
        val top = reply.bubbleTopPx + reply.verticalPaddingPx
        val bottom = reply.bubbleTopPx + reply.bubbleHeightPx - reply.verticalPaddingPx
        reply.blocks.forEach { block ->
            assertTrue(block.yOffsetPx >= top)
            assertTrue(block.yOffsetPx + block.heightPx <= bottom)
        }
    }

    @Test fun `code and images stay inside an agent bubble, and wide code scrolls inside it`() {
        val samples = listOf(
            "```kt\nval text = \"${"long ".repeat(40)}\"\n```",
            "See this:\n\n![sample](https://example.org/sample.png)",
        )
        samples.forEachIndexed { index, text ->
            val row = prepare(message(index.toLong(), ChatRole.AGENT, text)).single()
            assertTrue(text, row.drawBubble)
            val inner = row.bubbleWidthPx - row.horizontalPaddingPx * 2
            row.blocks.forEach { block ->
                when (block) {
                    is PreparedContentBlock.Code -> assertTrue(block.viewportWidthPx <= inner)
                    is PreparedContentBlock.Image -> {
                        assertEquals(row.horizontalPaddingPx, block.leftInsetPx)
                        assertTrue(block.leftInsetPx + block.widthPx <= row.bubbleWidthPx - row.horizontalPaddingPx)
                    }
                    else -> Unit
                }
            }
        }
        // A wide code block keeps its own horizontal scroll inside the bubble.
        val code = prepare(message(9, ChatRole.AGENT, samples[0])).single().blocks.filterIsInstance<PreparedContentBlock.Code>().single()
        assertTrue(code.contentWidthPx > code.viewportWidthPx)
    }

    @Test fun `a standalone table sizes naturally for compact content and expands full width when wide`() {
        val narrowTree = """[["table",[["tr",[["td",["A"],{"header":true,"align":"left"}],["td",["B"],{"header":true,"align":"left"}]]],["tr",[["td",["1"],{"align":"left"}],["td",["2"],{"align":"left"}]]]]]]"""
        val narrow = prepare(
            ChatMessage(1, "c", "t", ChatRole.AGENT, "A\tB\n1\t2", 0, markdown = narrowTree),
        ).single()
        assertFalse(narrow.drawBubble)
        assertEquals(0, narrow.tailPx)
        val narrowTable = narrow.blocks.filterIsInstance<PreparedContentBlock.Table>().single()
        val fullWidth = width - narrow.sideMarginPx * 2
        assertEquals(fullWidth, narrowTable.viewportWidthPx)
        assertTrue(narrowTable.contentWidthPx < fullWidth)
        assertTrue(narrowTable.viewportWidthPx > maxBubble(narrow))

        val wide = prepare(message(2, ChatRole.AGENT,
            "| A | B | C |\n|---|---|---|\n| ${"long ".repeat(20)} | value | more |")).single()
        assertFalse(wide.drawBubble)
        assertEquals(0, wide.tailPx)
        val wideTable = wide.blocks.filterIsInstance<PreparedContentBlock.Table>().single()
        assertEquals(fullWidth, wideTable.viewportWidthPx)
        assertTrue(wideTable.contentWidthPx > wideTable.viewportWidthPx)
        // A horizontally scrolling wide table still closes its 12dp rounded border on the visible right edge.
        val wideBitmap = drawn(wide)
        val tableRight = wide.sideMarginPx + wideTable.leftInsetPx + wideTable.viewportWidthPx
        val midY = wideTable.yOffsetPx + wideTable.heightPx / 2
        assertEquals(color(R.color.token_markdown_border_table), wideBitmap.getPixel(tableRight - dp(0.5f).coerceAtLeast(1), midY))
        assertEquals(0, Color.alpha(wideBitmap.getPixel(tableRight - 1, wideTable.yOffsetPx)))

        // Top-level tables split out of prose into their own piece so mixed replies keep prose bubbled and tables full-width.
        val mixedTree = """[["p",["Before."]],["table",[["tr",[["td",["A"],{"header":true,"align":"left"}],["td",["B"],{"header":true,"align":"left"}]]],["tr",[["td",["1"],{"align":"left"}],["td",["2"],{"align":"left"}]]]]],["p",["After."]]]"""
        val pieces = MarkdownTree.pieces(org.json.JSONArray(mixedTree))
        assertEquals(3, pieces.size)
        assertEquals(1, MarkdownTree.blocks((pieces[1] as MarkdownTree.Piece.Tree).nodes).size)
        assertTrue(MarkdownTree.blocks((pieces[1] as MarkdownTree.Piece.Tree).nodes).single() is MessageContent.Table)
    }

    @Test fun `an image alone is a picture, not a bubble`() {
        val row = prepare(message(1, ChatRole.AGENT, "![sample](https://example.org/sample.png)")).single()
        assertFalse(row.drawBubble)
        assertEquals(0, row.tailPx)
    }

    @Test fun `large text and a narrow screen keep bubbles and tails inside the row`() {
        val narrow = dp(320f)
        for ((viewport, scale) in listOf(narrow to 1f, width to 2f, narrow to 2f)) {
            for (role in listOf(ChatRole.USER, ChatRole.AGENT)) {
                val row = prepare(message(1, role, "A longer sentence that wraps over a few lines. ".repeat(4)),
                    viewport = viewport, fontScale = scale).single()
                assertTrue(row.tailPx > 0)
                assertTrue(row.bubbleWidthPx <= maxBubble(row, viewport))
                val left = bubbleLeft(row, viewport)
                assertTrue(left >= row.sideMarginPx && left + row.bubbleWidthPx <= viewport - row.sideMarginPx)
                val bitmap = drawn(row, viewport)
                assertEquals(row.cellHeightPx, bitmap.height)
                // Under the tail's lowest point, the row is empty: the tail is whole, not cut off.
                for (x in 0 until bitmap.width) assertEquals(0, Color.alpha(bitmap.getPixel(x, bitmap.height - 1)))
            }
        }
    }

    @Test fun `the tail hangs under a fully rounded corner, mirrored for the agent, and never past the sides`() {
        val body = RectF(100f, 50f, 400f, 150f)
        for (right in listOf(true, false)) {
            val path = Path()
            BubbleTail.outline(path, Path(), body, 20 * density, right, density)
            val bounds = RectF().also { path.computeBounds(it, true) }
            assertEquals(body.left, bounds.left, 0.5f)
            assertEquals(body.right, bounds.right, 0.5f)
            assertEquals(body.top, bounds.top, 0.5f)
            assertTrue(bounds.bottom > body.bottom + 5 * density)
            assertTrue(bounds.bottom <= body.bottom + BubbleTail.DEPTH_DP * density)
            val region = Region().apply { setPath(path, Region(0, 0, 600, 300)) }
            /** Whether the shape covers the point [inward] dp in from the tail's side and [down] dp below the bubble. */
            fun filled(inward: Float, down: Float): Boolean {
                val x = if (right) body.right - inward * density else body.left + inward * density
                return region.contains(x.toInt(), (body.bottom + down * density).toInt())
            }
            // The corner keeps its full curve: the side does not run straight down into the tail.
            assertFalse("corner cut off (right=$right)", filled(4f, -3f))
            assertTrue(filled(6.5f, -6f))
            // Where the tail leaves the corner's curve it turns inward: a notch, not a fill.
            assertFalse("notch filled (right=$right)", filled(10f, -1f))
            assertFalse(filled(9.5f, 1f))
            // One shape: a column through the tail is filled from inside the bubble down into it.
            var down = -6f
            while (down < 4f) {
                assertTrue("gap at $down (right=$right)", filled(12f, down))
                down += 0.25f
            }
            // It narrows to a fine point, and nothing hangs under it.
            assertTrue(filled(10f, 5.5f))
            assertFalse(filled(14f, 6f))
            assertFalse(filled(9.5f, 6.9f))
            // The far bottom corner is untouched.
            assertFalse(filled(body.width() / density - 4f, 2f))
        }
    }

    @Test fun `drawn bubbles use the speaker's colour, with the tail on the speaker's side`() {
        val user = prepare(message(1, ChatRole.USER, "Hello there")).single()
        val agent = prepare(message(2, ChatRole.AGENT, "Hello back")).single()
        for ((row, colour, right) in listOf(Triple(user, color(R.color.token_bg_brand_solid), true),
            Triple(agent, color(R.color.token_markdown_bg_message), false))) {
            val bitmap = drawn(row)
            val left = bubbleLeft(row)
            val bottom = row.bubbleTopPx + row.bubbleHeightPx
            // Inside the bubble, clear of the text.
            assertEquals(colour, bitmap.getPixel(left + dp(4f), row.bubbleTopPx + row.bubbleHeightPx / 2))
            // In the tail, below the bubble near its outer corner.
            val tailX = if (right) left + row.bubbleWidthPx - dp(12f) else left + dp(12f)
            assertEquals(colour, bitmap.getPixel(tailX, bottom + dp(4f)))
            // Below the other corner nothing is drawn.
            val farX = if (right) left + dp(4f) else left + row.bubbleWidthPx - dp(4f)
            assertEquals(0, Color.alpha(bitmap.getPixel(farX, bottom + dp(3f))))
            // From inside the bubble down into the tail, every pixel is the bubble's: no seam.
            for (y in bottom - dp(8f) until bottom + dp(3f)) assertEquals("y=$y", colour, bitmap.getPixel(tailX, y))
        }
    }

    @Test fun `a message from a chat platform takes that platform's bubble and text colour`() {
        val wechat = prepare(message(1, ChatRole.USER, "Hello there", platform = "wechat")).single()
        val bitmap = drawn(wechat)
        assertEquals(0xFF9DF29F.toInt(), bitmap.getPixel(bubbleLeft(wechat) + dp(4f), wechat.bubbleTopPx + wechat.bubbleHeightPx / 2))
        // The light green keeps the platform's dark text.
        val text = wechat.blocks.filterIsInstance<PreparedContentBlock.Text>().first()
        assertEquals(0xFF082D07.toInt(), text.layout.paint.color)
        val signal = prepare(message(2, ChatRole.USER, "Hello there", platform = "signal")).single()
        assertEquals(0xFF3B6DE3.toInt(), drawn(signal).getPixel(bubbleLeft(signal) + dp(4f), signal.bubbleTopPx + signal.bubbleHeightPx / 2))
    }

    @Test @Config(qualifiers = "w411dp-h891dp-night-xxhdpi")
    fun `in the dark theme the agent bubble takes the dark message colour`() {
        val agent = prepare(message(2, ChatRole.AGENT, "Hello back")).single()
        val bitmap = drawn(agent)
        assertEquals(0xFF343538.toInt(), bitmap.getPixel(bubbleLeft(agent) + dp(4f), agent.bubbleTopPx + agent.bubbleHeightPx / 2))
        val user = prepare(message(1, ChatRole.USER, "Hello there")).single()
        val userBitmap = drawn(user)
        assertEquals(0xFF3B7CFF.toInt(), userBitmap.getPixel(bubbleLeft(user) + dp(4f), user.bubbleTopPx + user.bubbleHeightPx / 2))
    }

    private fun texts(row: PreparedChatMessage) = row.blocks.filterIsInstance<PreparedContentBlock.Text>()

    @Test fun `no heading is smaller than the text it opens, and only the large ones differ in size`() {
        val row = prepare(message(1, ChatRole.AGENT,
            "# One\n\n## Two\n\n### Three\n\n#### Four\n\n##### Five\n\n###### Six\n\nBody")).single()
        val sizes = texts(row).map { it.layout.paint.textSize }
        val headings = sizes.dropLast(1)
        assertEquals("six headings", 6, headings.size)
        assertEquals("never larger than the level above", headings.sortedDescending(), headings)
        assertEquals("the smallest is the body size", sizes.last(), headings.min(), 0f)
        assertEquals("three sizes over the body", 3, headings.filter { it > sizes.last() }.distinct().size)
    }

    @Test fun `a heading keeps closer to what it opens than to what it follows`() {
        val blocks = texts(prepare(message(1, ChatRole.AGENT, "Words\n\n# Title\n\n## Part\n\nMore words")).single())
        val gaps = blocks.zipWithNext { a, b -> b.yOffsetPx - a.yOffsetPx - a.heightPx }
        assertTrue("$gaps", gaps[1] < gaps[0] / 2 && gaps[2] < gaps[0] / 2)
    }

    @Test fun `on a wide screen a bubble of text stops at a readable width`() {
        val viewport = dp(1024f)
        val text = List(4) {
            "Search now returns results while you type, and the list keeps its place when new messages arrive."
        }.joinToString(" ")
        for (role in listOf(ChatRole.AGENT, ChatRole.USER)) {
            val row = prepare(message(1, role, text), viewport = viewport).single()
            assertTrue("$role ${row.bubbleWidthPx}", row.bubbleWidthPx in dp(500f)..dp(600f))
        }
    }

    @Test fun `a list item stands further from the next item than its own lines do`() {
        val row = prepare(message(1, ChatRole.AGENT, "- one\n- two\n\nWords that wrap onto a second line of the bubble")).single()
        val (one, two, words) = texts(row)
        val pitch = words.layout.getLineBaseline(1) - words.layout.getLineBaseline(0)
        val between = two.yOffsetPx + two.layout.getLineBaseline(0) - one.yOffsetPx - one.layout.getLineBaseline(0)
        assertTrue("$between between items, $pitch between lines", between >= pitch + dp(4f))
    }

    @Test fun `Chinese set against a Latin word or a number gets a small space, and the text stays as written`() {
        val paint = texts(prepare(message(1, ChatRole.AGENT, "Hi")).single()).single().layout.paint
        fun width(text: CharSequence) = android.text.Layout.getDesiredWidth(text, paint)
        fun gaps(text: String): Float {
            val shown = MarkdownSpans.spannable(Md.plain(text))
            assertEquals(text, shown.toString())
            return (width(shown) - width(text)) / (paint.textSize * HanLatinGap.EM)
        }
        assertEquals("both sides of a word", 2f, gaps("旧版API的"), 0.3f)
        assertEquals("numbers", 3f, gaps("1月12日"), 0.3f)
        assertEquals("one already spaced", 0f, gaps("旧版 API 的"), 0f)
        assertEquals("punctuation", 0f, gaps("好，API。"), 0f)
        // A link keeps its colour and underline on every character.
        val link = MarkdownSpans.spannable(MarkdownText("看API文档", listOf(
            MarkdownSpan(0, 6, MarkdownStyle.LINK, href = "https://example.org"))))
        assertEquals(width("看API文档"), width(link), 0.01f)
    }

    @Test fun `a line with a spaced character is as tall as one without`() {
        val paint = texts(prepare(message(1, ChatRole.AGENT, "Hi")).single()).single().layout.paint
        fun pitch(text: String): Int {
            val shown = MarkdownSpans.spannable(Md.plain(text))
            val layout = android.text.StaticLayout.Builder.obtain(shown, 0, shown.length, paint, dp(200f)).build()
            assertTrue(layout.lineCount > 2)
            return layout.getLineBaseline(1) - layout.getLineBaseline(0)
        }
        assertEquals(pitch("旧版 API 的下线时间 ".repeat(8)), pitch("旧版API的下线时间".repeat(8)))
    }

    @Test fun `a line break takes the place of the small space, on both sides of it`() {
        // Every width breaks the text somewhere else; "12日API" has a space on each side of its character.
        val text = "旧版API的12日API文档".repeat(3)
        var broken = 0
        for (viewport in 240..300) {
            val layout = texts(prepare(message(1, ChatRole.USER, text), viewport = dp(viewport.toFloat())).single()).single().layout
            for (line in 0 until layout.lineCount) {
                val shown = layout.text.subSequence(layout.getLineStart(line), layout.getLineEnd(line)).toString()
                val inside = shown.zipWithNext().count { (a, b) -> (a.code < 0x80) != (b.code < 0x80) }
                val gaps = (layout.getLineWidth(line) - layout.paint.measureText(shown)) / (layout.paint.textSize * HanLatinGap.EM)
                // A line that only has room for its last word without the space goes without it.
                assertTrue("$shown at $viewport: $gaps spaces for $inside", gaps < inside + 0.6f && gaps > inside - 1.6f)
                if (line > 0 && (shown[0].code < 0x80) != (layout.text[layout.getLineStart(line) - 1].code < 0x80)) broken++
            }
        }
        assertTrue("some line breaks where a space would be", broken > 0)
    }

    @Test fun `code in a person's message keeps its characters together`() {
        val code = MarkdownText("旧版API", listOf(MarkdownSpan(0, 5, MarkdownStyle.CODE)))
        val shown = MarkdownSpans.spannable(code)
        assertEquals(0, shown.getSpans(0, shown.length, android.text.style.ReplacementSpan::class.java).size)
    }

    @Test fun `a divider keeps a wide bubble as narrow as its text`() {
        val row = prepare(message(1, ChatRole.AGENT, "Above\n\n---\n\nBelow"), viewport = dp(1024f)).single()
        assertTrue("${row.bubbleWidthPx}", row.bubbleWidthPx <= dp(600f))
    }

    @Test fun `the task page keeps agent text on the page`() {
        val row = prepare(message(1, ChatRole.AGENT, "Plain"), precomputer = MessageLayoutPrecomputer()).single()
        assertFalse(row.drawBubble)
        assertEquals(0, row.tailPx)
    }

    @Test fun `a sent message flies into the bubble and its tail fades in with the row`() {
        val row = prepare(message(1, ChatRole.USER, "Hello there")).single()
        val cell = bound(row)
        val bounds = RectF()
        assertTrue(cell.flightBounds(bounds))
        assertEquals(row.bubbleHeightPx.toFloat(), bounds.height(), 0f)
        assertEquals(row.tailPx.toFloat(), cell.flightTailPx, 0f)
        assertTrue(abs(bounds.bottom + cell.flightTailPx - cell.height) < 1f)
    }

    private object Color {
        fun alpha(color: Int) = color ushr 24
    }
}
