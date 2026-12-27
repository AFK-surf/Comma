package surf.comma.android.inbox

import android.view.View
import androidx.activity.ComponentActivity
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import surf.comma.android.conversation.ThreadSummary
import surf.comma.android.conversation.readThreadSummary
import surf.comma.android.tasks.CollabLatestMessage
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.data.taskSummaryOf
import surf.comma.android.tasks.list.TaskRowView
import surf.comma.android.ui.kit.dp

/**
 * An Inbox row says where it comes from: who said what in a Collaborative Task, or which Router Chat thread a Task or
 * a thread's Task came from. Without either, a row is as it was. All names and ids are invented.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class InboxContextTest {
    private val activity get() = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()

    private fun task(collab: CollabLatestMessage? = null, origin: String? = null, title: String = "Compare Q3 vendor quotes") =
        TaskSummary("cnv_test_t1", title, TaskStatusBucket.NEEDS_REVIEW, originThreadPreview = origin, latestCollabMessage = collab)

    @Test fun `a Task reads its thread and its newest member message, in either spelling`() {
        val snake = taskSummaryOf(JSONObject().put("kind", "agent_task").put("id", "cnv_test_t1").put("title", "Quotes")
            .put("status_bucket", "needs_review").put("origin_thread_preview", "  Compare the vendor quotes  ")
            .put("origin_thread_root_message_id", "msg_test_1")
            .put("latest_collab_message", JSONObject().put("user_id", "usr_test_b").put("user_name", "Sam Example").put("text", " Added two. ")))!!
        assertEquals("Compare the vendor quotes", snake.originThreadPreview)
        assertEquals("msg_test_1", snake.originThreadRootMessageId)
        assertEquals(CollabLatestMessage("usr_test_b", "Sam Example", "Added two."), snake.latestCollabMessage)

        val camel = taskSummaryOf(JSONObject().put("kind", "agent_task").put("id", "cnv_test_t1").put("title", "Quotes")
            .put("originThreadPreview", "Compare the vendor quotes")
            .put("latestCollabMessage", JSONObject().put("userId", "usr_test_b").put("text", "Added two.")))!!
        assertEquals("Compare the vendor quotes", camel.originThreadPreview)
        assertEquals(CollabLatestMessage("usr_test_b", null, "Added two."), camel.latestCollabMessage)

        // Blank words are no message and no thread.
        val blank = taskSummaryOf(JSONObject().put("kind", "agent_task").put("id", "cnv_test_t1").put("title", "Quotes")
            .put("originThreadPreview", "   ").put("latestCollabMessage", JSONObject().put("userId", "usr_test_b").put("text", "  ")))!!
        assertNull(blank.originThreadPreview)
        assertNull(blank.latestCollabMessage)

        // What the Task's Worker said last, in either spelling; blank is nothing.
        fun said(key: String, text: String) = taskSummaryOf(JSONObject().put("kind", "agent_task").put("id", "cnv_test_t1")
            .put("title", "Quotes").put(key, text))!!.latestAgentText
        assertEquals("Sent two reminders.", said("latestAgentText", " Sent two reminders. "))
        assertEquals("Sent two reminders.", said("latest_agent_text", "Sent two reminders."))
        assertNull(said("latestAgentText", "  "))
    }

    @Test fun `a thread reads the Task it started, in either spelling`() {
        fun summary(vararg pairs: Pair<String, String>) = readThreadSummary(JSONObject().put("rootMessageId", "msg_test_1")
            .put("lastReplyMessageId", "msg_test_9").apply { pairs.forEach { (key, value) -> put(key, value) } })!!
        assertEquals("Support ticket digest", summary("taskTitle" to " Support ticket digest ").taskTitle)
        assertEquals("cnv_test_t3", summary("taskConversationId" to "cnv_test_t3").taskConversationId)
        assertEquals("Support ticket digest", summary("task_title" to "Support ticket digest").taskTitle)
        assertEquals("cnv_test_t3", summary("task_conversation_id" to "cnv_test_t3").taskConversationId)
        assertNull(summary().taskTitle)
    }

    private val self = InboxContext.Self("usr_test_a", "Ana Example")

    private fun item(task: TaskSummary, unread: Boolean = false, pinned: Boolean = false,
                     faces: Map<String, surf.comma.android.chat.live.WriterFace> = emptyMap()) =
        InboxContext.task(activity, task, unread, pinned, "2h", self) { faces[it] }

    @Test fun `a member's message, their face and a people badge, who over what they said, in which Task`() {
        val faces = mapOf("usr_test_c" to surf.comma.android.chat.live.WriterFace("Lin Example", """{"source":"avatar","id":"f1"}"""))
        val lin = item(task(CollabLatestMessage("usr_test_c", null, "Can we move the launch?"), origin = "Find quotes"), faces = faces)
        assertEquals(InboxAvatar.Person("Lin Example", """{"source":"avatar","id":"f1"}"""), lin.avatar)
        assertEquals(InboxBadge(surf.comma.android.R.drawable.ic_tab_people_group_fill, InboxBadgeTone.PURPLE), lin.badge)
        assertEquals("Lin Example", lin.eyebrow)
        assertEquals("Can we move the launch?", lin.title)
        assertEquals("in Compare Q3 vendor quotes", lin.footer!!.text)
        assertEquals(surf.comma.android.R.drawable.ic_tab_people_group, lin.footer!!.icon)
        assertNull(lin.subtitle)
        // The member's own words: "You" says who, their own name gives the face.
        val own = item(task(CollabLatestMessage("usr_test_a", "Ana", "Added two.")))
        assertEquals("You", own.eyebrow)
        assertEquals(InboxAvatar.Person("Ana Example", null), own.avatar)
        // Nobody known: someone, with initials of the word.
        assertEquals("Someone", item(task(CollabLatestMessage("usr_test_z", null, "Hi")), faces = faces).eyebrow)
    }

    @Test fun `a Task from a thread reads as any other, its title over its latest line, naming no thread`() {
        val latest = item(task(origin = "Can the three build machines share one identity?").copy(latestAgentText = "Rotated keys\non build-01."))
        assertEquals(InboxAvatar.Origin(null), latest.avatar)
        assertEquals(InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_exclamation_circle, InboxBadgeTone.WARNING, InboxBadgeShape.ROUND), latest.badge)
        assertNull(latest.eyebrow)
        assertNull(latest.footer)
        assertEquals("Compare Q3 vendor quotes", latest.title)
        assertEquals("Rotated keys on build-01.", latest.subtitle)
        val quiet = item(task(origin = "Find quotes"))
        assertNull(quiet.footer)
        assertEquals("Needs review", quiet.subtitle)
    }

    @Test fun `a plain Task, its app's mark or who asked, its status as a badge, its title over its latest line`() {
        val plain = item(task().copy(bucket = TaskStatusBucket.IN_PROGRESS, origin = "slack", latestAgentText = "Sent two reminders."))
        assertEquals(InboxAvatar.Origin("slack"), plain.avatar)
        assertEquals(InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_loader, InboxBadgeTone.GRAY, InboxBadgeShape.BARE, spins = true), plain.badge)
        assertEquals("Compare Q3 vendor quotes", plain.title)
        assertEquals("Sent two reminders.", plain.subtitle)
        assertNull(plain.eyebrow)
        assertNull(plain.footer)
        // Before its Worker says anything, where it stands.
        assertEquals("Done", item(task().copy(bucket = TaskStatusBucket.DONE)).subtitle)
        val asked = item(task().copy(origin = "task_request", requestedByName = "Sam Example", requestedByAvatar = """{"id":"a"}"""))
        assertEquals(InboxAvatar.Person("Sam Example", """{"id":"a"}"""), asked.avatar)
        for ((bucket, badge) in listOf(
            TaskStatusBucket.DONE to InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_circle_check, InboxBadgeTone.SUCCESS, InboxBadgeShape.ROUND),
            TaskStatusBucket.CANCELLED to InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_circle_x, InboxBadgeTone.ERROR, InboxBadgeShape.ROUND),
            TaskStatusBucket.LOOPS to InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_infinity, InboxBadgeTone.BRAND),
        )) assertEquals(bucket.name, badge, item(task().copy(bucket = bucket)).badge)
        assertEquals(InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_archive, InboxBadgeTone.GRAY),
            item(task().copy(bucket = TaskStatusBucket.DONE, archivedAt = 5)).badge)
    }

    @Test fun `a thread's row, its app's mark and no badge, its newest reply over which thread, no reply count`() {
        val base = ThreadSummary("msg_test_1", 1, 3, 9, "msg_test_9", 0, unread = true, rootPreview = "Turn Friday's meeting notes",
            lastReplyPreview = "Drafted the weekly report.", rootPlatformSource = "slack")
        val slack = InboxContext.thread(activity, base.copy(taskTitle = "Weekly report"), 0)
        assertEquals(InboxAvatar.Origin("slack"), slack.avatar)
        assertNull(slack.badge)
        // Two lines: the reply over the thread, with no reply count, though it started a Task.
        assertNull(slack.eyebrow)
        assertNull(slack.subtitle)
        assertFalse(slack.layered)
        assertFalse(slack.description, slack.description.contains("repl"))
        assertEquals("Drafted the weekly report.", slack.title)
        assertEquals("Thread in Turn Friday's meeting notes", slack.footer!!.text)
        assertTrue(slack.unread)
        val counted = InboxContext.thread(activity, base.copy(rootPlatformSource = null), 0)
        assertEquals(InboxAvatar.Origin("comma"), counted.avatar)
        assertNull(counted.eyebrow)
        val waiting = InboxContext.thread(activity, base.copy(hasPendingCard = true), 0)
        assertEquals("Waiting for you", waiting.title)
        assertTrue(waiting.pending)
        val muted = InboxContext.thread(activity, base.copy(muted = true), 0)
        assertFalse("a muted thread is not unread", muted.unread)
        assertTrue(muted.muted)
    }

    /** One of each kind of row, as the Inbox shows them. */
    private fun kinds(): List<Pair<String, InboxItem>> {
        val thread = ThreadSummary("msg_test_1", 1, 3, 9, "msg_test_9", 0, unread = true, rootPreview = "Root words",
            lastReplyPreview = "Reply words", taskTitle = "Support ticket digest")
        return listOf(
            "plain unread" to item(task().copy(latestAgentText = "Sent two reminders."), unread = true),
            "plain read" to item(task(), pinned = true),
            "collab" to item(task(CollabLatestMessage("usr_test_b", "Sam Example", "Added two more quotes."))),
            "from a thread" to item(task(origin = "Find quotes").copy(latestAgentText = "Found three."), unread = true),
            "thread" to InboxContext.thread(activity, thread, 0),
            "muted thread" to InboxContext.thread(activity, thread.copy(muted = true), 0).copy(time = "3h"),
            "person" to InboxItem(InboxAvatar.Person("Lin Example"), InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_note, InboxBadgeTone.ORANGE),
                "Review the launch plan", subtitle = "From Lin Example", time = "5m", unread = true, description = "request"),
            "joined" to InboxItem(InboxAvatar.Person("Sam Example"), InboxBadge(surf.comma.android.R.drawable.ic_inbox_badge_people_circle, InboxBadgeTone.PINK),
                "Sam Example joined your People", time = "1d", description = "joined"),
        )
    }

    private fun row(item: InboxItem, rtl: Boolean = false) = InboxItemView(activity).apply {
        if (rtl) layoutDirection = View.LAYOUT_DIRECTION_RTL
        bind(item)
        layOut(this)
    }

    @Test fun `every row keeps the 32dp avatar at 16dp and every line at 60dp to 16dp short of the edge, an unread dot leading the title`() {
        val context = activity
        for ((name, item) in kinds()) for (rtl in listOf(false, true)) {
            val row = row(item, rtl)
            val avatar = avatarOf(row)
            val label = "$name${if (rtl) ", right to left" else ""}"
            // From the page's edge: rows sit 4dp in.
            fun start(view: View) = 4.dp(context) + if (rtl) row.width - x(view, row) - view.width else x(view, row)
            fun end(view: View) = 4.dp(context) + if (rtl) x(view, row) else row.width - x(view, row) - view.width
            assertEquals(label, context.dp(16), start(avatar))
            assertEquals(label, context.dp(32), avatar.width)
            assertEquals(label, context.dp(32), avatar.height)
            val words = wordsOf(row)
            assertEquals(label, context.dp(60), start(words))
            assertEquals(label, context.dp(16), end(words))
            val (dot, title) = titleRowOf(row).let { it.getChildAt(0) to it.getChildAt(1) }
            assertEquals(label, item.unread, row.unreadShown)
            if (item.unread) {
                // The 8dp dot leads the title, 6dp before it, level with it.
                assertEquals(label, View.VISIBLE, dot.visibility)
                assertEquals(label, context.dp(8), dot.width)
                assertEquals(label, context.dp(60), start(dot))
                assertEquals(label, context.dp(60 + 8 + 6), start(title))
                assertTrue(label, Math.abs(centre(dot, row) - centre(title, row)) <= 1)
            } else {
                // Read, it takes no room: the title starts with the other lines.
                assertEquals(label, View.GONE, dot.visibility)
                assertEquals(label, context.dp(60), start(title))
            }
            for (line in row.lineStarts(rtl).filter { it !== title }) assertEquals("$label: $line", context.dp(60), start(line))
        }
    }

    @Test fun `lines over or under the title hang from the top with the avatar 2dp down, two lines sit centred`() {
        val context = activity
        for ((name, item) in kinds()) {
            val row = row(item)
            val avatar = avatarOf(row)
            val words = wordsOf(row)
            if (item.layered) {
                assertEquals(name, y(words, row) + context.dp(2), y(avatar, row))
                assertEquals(name, context.dp(10), y(words, row))
                assertEquals(name, context.dp(10), row.height - y(words, row) - words.height)
            } else {
                assertTrue(name, Math.abs(centre(avatar, row) - centre(words, row)) <= 1)
                val tallest = if (avatar.height >= words.height) avatar else words
                assertEquals(name, context.dp(10), y(tallest, row))
                assertEquals(name, context.dp(10), row.height - y(tallest, row) - tallest.height)
            }
            assertTrue(name, row.height >= context.dp(48))
        }
    }

    @Test fun `lines step out from the title, the time ends the first line with room, and all are one line`() {
        val context = activity
        fun sp(value: Float) = android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP, value, context.resources.displayMetrics).let { Math.round(it) }
        fun View.bottomIn(root: View) = y(this, root) + height
        val long = "Compare Q3 vendor quotes from the Berlin, Lisbon and Warsaw offices before Friday's review, then send them"
        val kinds = kinds().toMap()
        val collab = row(kinds.getValue("collab").copy(title = long))
        val eyebrow = collab.textViews().single { it.text.toString() == "Sam Example" }
        val title = collab.textViews().single { it.text.toString() == long }
        val footer = collab.descendants().filterIsInstance<RowSource>().single()
        assertEquals(1, title.lineCount)
        assertEquals(sp(20f), title.lineHeight)
        assertEquals(sp(16f), eyebrow.lineHeight)
        assertEquals(context.dp(3), y(title, collab) - eyebrow.bottomIn(collab))
        assertEquals(context.dp(4), y(footer, collab) - title.bottomIn(collab))
        assertEquals(0, collab.timeLine)
        val plain = row(kinds.getValue("plain unread"))
        val plainTitle = plain.textViews().single { it.text.toString() == "Compare Q3 vendor quotes" }
        val subtitle = plain.textViews().single { it.text.toString() == "Sent two reminders." }
        assertEquals(context.dp(2), y(subtitle, plain) - plainTitle.bottomIn(plain))
        assertEquals(2, plain.timeLine)
        assertEquals(context.getColor(surf.comma.android.R.color.token_text_primary), plainTitle.currentTextColor)
        // Read, a plain title goes quiet; under an eyebrow it is the message, full ink.
        val read = row(kinds.getValue("plain read"))
        assertEquals(context.getColor(surf.comma.android.R.color.token_text_secondary),
            read.textViews().single { it.text.toString() == "Compare Q3 vendor quotes" }.currentTextColor)
        assertEquals(context.getColor(surf.comma.android.R.color.token_text_primary), title.currentTextColor)
        val joined = row(kinds.getValue("joined"))
        assertEquals(1, joined.timeLine)
        // A thread's two lines: its reply, then where, 4dp under it, the bell and time at that line's end, level with a
        // Task's under its subtitle.
        val thread = row(kinds.getValue("muted thread"))
        val reply = thread.textViews().single { it.text.toString() == "Reply words" }
        val where = thread.descendants().filterIsInstance<RowSource>().single()
        val threadTime = thread.textViews().single { it.text.toString() == "3h" && it.shownIn(thread) }
        assertEquals(3, thread.timeLine)
        assertTrue(thread.mutedShown)
        assertEquals(context.dp(4), y(where, thread) - reply.bottomIn(thread))
        assertTrue(Math.abs(centre(threadTime, thread) - centre(where, thread)) <= 1)
        val plainTime = plain.textViews().single { it.text.toString() == "2h" && it.shownIn(plain) }
        assertEquals(x(plainTime, plain) + plainTime.width, x(threadTime, thread) + threadTime.width)
        val bell = thread.descendants().filterIsInstance<android.widget.ImageView>().single { it.shownIn(thread) && it.parent === threadTime.parent }
        assertTrue(x(bell, thread) + bell.width <= x(threadTime, thread))
        // Read and muted, the reply reads quiet; not a warning, not full ink.
        assertEquals(context.getColor(surf.comma.android.R.color.token_text_secondary), reply.currentTextColor)
        // Every time is set as small as the top line's, wherever it ends.
        val small = eyebrow.textSize
        for (shown in listOf(collab to "2h", plain to "2h", joined to "1d", thread to "3h"))
            assertEquals(shown.second, small, shown.first.textViews().single { it.text.toString() == shown.second && it.shownIn(shown.first) }.textSize)
        // A footer is one quiet tone: the place it names is not set apart.
        val words = footer.textViews().single()
        assertEquals(context.getColor(surf.comma.android.R.color.token_text_tertiary), words.currentTextColor)
        val text = footer.text
        assertTrue(text !is android.text.Spanned || text.getSpans(0, text.length, android.text.style.ForegroundColorSpan::class.java).isEmpty())
    }

    @Config(sdk = [35], qualifiers = "en-rUS-xxhdpi")
    @Test fun `the badge hangs 5dp past the avatar's far bottom corner in a hole that shows what is behind`() {
        val context = activity
        val item = kinds().toMap().getValue("plain unread")
        for (rtl in listOf(false, true)) {
            val row = row(item, rtl)
            val avatar = avatarOf(row) as InboxAvatarView
            val (cx, cy) = avatar.badgeCentre()
            assertEquals(avatar.height - context.dp(3).toFloat(), cy)
            assertEquals(if (rtl) context.dp(3).toFloat() else avatar.width - context.dp(3).toFloat(), cx)
            // Nothing between it and the row cuts the badge.
            var at: View = avatar
            while (at !== row) { at = at.parent as View; assertFalse(at.toString(), (at as android.view.ViewGroup).clipChildren) }
            assertFalse((row.findContent()).clipToPadding)
            // Drawn alone on nothing: the ring around the badge is empty, the badge and the face whole.
            val pad = context.dp(8)
            val bitmap = android.graphics.Bitmap.createBitmap(avatar.width + 2 * pad, avatar.height + 2 * pad, android.graphics.Bitmap.Config.ARGB_8888)
            val canvas = android.graphics.Canvas(bitmap)
            canvas.translate(pad.toFloat(), pad.toFloat())
            avatar.draw(canvas)
            fun alpha(dx: Float, dy: Float) = android.graphics.Color.alpha(bitmap.getPixel((pad + cx + dx).toInt(), (pad + cy + dy).toInt()))
            val ring = context.dp(9).toFloat()
            val inward = if (rtl) 1f else -1f
            assertEquals("ring, toward the face", 0, alpha(inward * ring, 0f))
            assertEquals("ring, above", 0, alpha(0f, -ring))
            assertEquals("the badge", 255, alpha(0f, 0f))
            assertEquals("the badge's edge, outside the face", 255, alpha(context.dp(4).toFloat() * -inward, context.dp(4).toFloat()))
            assertEquals("the face beyond the hole", 255, alpha(inward * context.dp(12).toFloat(), 0f))
            // The badge keeps clear of the lines.
            val words = wordsOf(row)
            val badgeFar = if (rtl) x(avatar, row) + cx - context.dp(8) else x(avatar, row) + cx + context.dp(8)
            assertTrue(if (rtl) badgeFar >= x(words, row) + words.width + context.dp(6) else badgeFar + context.dp(6) <= x(words, row))
        }
    }

    @Config(sdk = [35], qualifiers = "en-rUS-xxhdpi")
    @Test fun `a badge is one solid shape of its tone, its sign the page's colour, a loader with no ground`() = badgesAreSolid()

    @Config(sdk = [35], qualifiers = "en-rUS-night-xxhdpi")
    @Test fun `a badge is one solid shape of its tone by night`() = badgesAreSolid()

    private fun badgesAreSolid() {
        val context = activity
        val size = context.dp(32)
        val pad = context.dp(8)
        for (bucket in TaskStatusBucket.entries) {
            val badge = InboxContext.statusBadge(bucket)
            val avatar = InboxAvatarView(context).apply { show(InboxAvatar.Origin(null), badge, null) }
            avatar.measure(View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY))
            avatar.layout(0, 0, size, size)
            val bitmap = android.graphics.Bitmap.createBitmap(size + pad, size + pad, android.graphics.Bitmap.Config.ARGB_8888)
            avatar.draw(android.graphics.Canvas(bitmap))
            val (cx, cy) = avatar.badgeCentre()
            val middle = bitmap.getPixel(cx.toInt(), cy.toInt())
            if (bucket == TaskStatusBucket.IN_PROGRESS) {
                assertEquals("$bucket has no ground", 0, android.graphics.Color.alpha(middle))
                continue
            }
            assertEquals("$bucket at its edge", context.getColor(badge.tone.color), bitmap.getPixel(cx.toInt(), cy.toInt() + context.dp(7)))
            val page = context.getColor(surf.comma.android.R.color.token_bg_primary)
            val reach = context.dp(4)
            var signPixels = 0
            for (x in (cx.toInt() - reach)..(cx.toInt() + reach)) {
                for (y in (cy.toInt() - reach)..(cy.toInt() + reach)) {
                    if (bitmap.getPixel(x, y) == page) signPixels++
                }
            }
            assertTrue("$bucket has its sign in the page's colour", signPixels > 0)
        }
    }

    @Test fun `an app's mark is a clean white silhouette on its brand colour, and Comma's on its disc`() {
        val context = activity
        for ((origin, brand) in listOf("slack" to 0xFF4A154B.toInt(), "signal" to 0xFF3B45FD.toInt(), "feishu" to 0xFF3370FF.toInt(),
            "telegram" to 0xFF26A5E4.toInt())) {
            val disc = OriginDisc(context).apply { show(origin) }
            val size = context.dp(32)
            disc.measure(View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY))
            disc.layout(0, 0, size, size)
            val bitmap = android.graphics.Bitmap.createBitmap(size, size, android.graphics.Bitmap.Config.ARGB_8888)
            disc.draw(android.graphics.Canvas(bitmap))
            var white = 0
            val mark = context.dp(9)
            for (x in size / 2 - mark until size / 2 + mark) for (y in size / 2 - mark until size / 2 + mark) {
                val pixel = bitmap.getPixel(x, y)
                // Every pixel of the mark's box is the brand, white, or a blend of the two: no block of another colour.
                val t = blend(brand, pixel)
                assertTrue("$origin at $x,$y: ${Integer.toHexString(pixel)}", t >= 0f)
                if (t > 0.9f) white++
            }
            assertTrue("$origin shows its mark", white > mark * mark / 4)
            // Outside the mark the disc is the brand's own colour.
            val ground = bitmap.getPixel(size / 2, context.dp(3))
            for (channel in listOf(android.graphics.Color::red, android.graphics.Color::green, android.graphics.Color::blue))
                assertTrue("$origin ground ${Integer.toHexString(ground)}", Math.abs(channel(ground) - channel(brand)) <= 2)
            // The corners of the mark's box are the disc, not a white square.
            assertTrue(origin, blend(brand, bitmap.getPixel(size / 2 - mark, size / 2 - mark)) < 0.5f)
        }
    }

    @Test fun `iMessage origin renders the full-bleed Messages logo clipped to a circle`() {
        val context = activity
        val disc = OriginDisc(context).apply { show("imessage") }
        assertEquals("imessage", disc.key)
        val size = context.dp(32)
        disc.measure(View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY))
        disc.layout(0, 0, size, size)
        val bitmap = android.graphics.Bitmap.createBitmap(size, size, android.graphics.Bitmap.Config.ARGB_8888)
        disc.draw(android.graphics.Canvas(bitmap))
        // Corner outside the circle stays transparent.
        assertEquals(0, android.graphics.Color.alpha(bitmap.getPixel(0, 0)))
        // Full-bleed provider_imessage grades from light green at the top to deeper green at the bottom.
        val topG = android.graphics.Color.green(bitmap.getPixel(size / 2, context.dp(2)))
        val botG = android.graphics.Color.green(bitmap.getPixel(size / 2, size - context.dp(3)))
        assertTrue("expected gradient green (topG=$topG, botG=$botG)", topG > botG + 20)
    }

    @Test fun `Comma's mark is the page's colour on a disc of its ink, by day`() = commaMarkInverts()

    @Config(sdk = [35], qualifiers = "+night")
    @Test fun `Comma's mark is the page's colour on a disc of its ink, by night`() = commaMarkInverts()

    /** Comma's disc is the foreground ink and its mark the page's ground: dark on light by day, light on dark by night. */
    private fun commaMarkInverts() {
        val context = activity
        val ink = context.getColor(surf.comma.android.R.color.token_fg_primary)
        val page = context.getColor(surf.comma.android.R.color.token_bg_primary)
        val night = (context.resources.configuration.uiMode and android.content.res.Configuration.UI_MODE_NIGHT_MASK) == android.content.res.Configuration.UI_MODE_NIGHT_YES
        // By night a white disc, a dark mark.
        assertEquals(night, android.graphics.Color.red(ink) > 200)
        assertEquals(night, android.graphics.Color.red(page) < 40)
        val disc = OriginDisc(context).apply { show("comma") }
        val size = context.dp(32)
        disc.measure(View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(size, View.MeasureSpec.EXACTLY))
        disc.layout(0, 0, size, size)
        val bitmap = android.graphics.Bitmap.createBitmap(size, size, android.graphics.Bitmap.Config.ARGB_8888)
        disc.draw(android.graphics.Canvas(bitmap))
        assertEquals("the disc", ink, bitmap.getPixel(size / 2, context.dp(3)))
        // The mark's round body, left of its hollow.
        assertEquals("the mark", page, bitmap.getPixel(size / 2 - context.dp(5), size / 2))
    }

    /** How far [pixel] is from [brand] toward white, 0 to 1; -1 when it lies off that line. */
    private fun blend(brand: Int, pixel: Int): Float {
        val channels = listOf(android.graphics.Color::red, android.graphics.Color::green, android.graphics.Color::blue)
        // A channel already near white says little about the blend.
        val ts = channels.mapNotNull { c ->
            val from = c(brand); val to = c(pixel)
            if (255 - from < 48) null else (to - from).toFloat() / (255 - from)
        }
        val t = ts.average().toFloat()
        return if (ts.all { Math.abs(it - t) < 0.12f } && t > -0.05f) t.coerceIn(0f, 1f) else -1f
    }

    @Test fun `a reused row lays out as a new one, whatever it showed before`() {
        val reused = InboxItemView(activity)
        val sequence = kinds() + kinds().reversed() + listOf("plain read" to kinds().first().second.copy(unread = false))
        for ((name, item) in sequence) {
            reused.bind(item)
            layOut(reused)
            assertEquals(name, geometry(row(item)), geometry(reused))
        }
    }

    @Test fun `an unread row sits on its own rounded ground under its press, a read one on the page's, nothing faded`() {
        val read = kinds().toMap().getValue("plain read")
        val unreadGround = activity.getColor(surf.comma.android.R.color.token_inbox_unread_bg)
        val row = row(read.copy(unread = true))
        val ground = row.findContent().background as android.graphics.drawable.GradientDrawable
        assertEquals(unreadGround, ground.color!!.defaultColor)
        assertEquals(activity.dp(InboxItemView.RADIUS_DP).toFloat(), ground.cornerRadius)
        // The press is drawn over the ground, with the same corners.
        val press = row.findContent().foreground as android.graphics.drawable.GradientDrawable
        assertEquals(ground.cornerRadius, press.cornerRadius)
        // The row stays opaque over its swipe actions, and nothing in it fades.
        assertEquals(activity.getColor(surf.comma.android.R.color.token_bg_primary), (row.background as android.graphics.drawable.ColorDrawable).color)
        assertTrue(row.everyView().all { it.alpha == 1f })
        row.bind(read)
        assertNull(row.findContent().background)
        assertNull(row.groundColor)
        assertTrue(row.everyView().all { it.alpha == 1f })
    }

    @Test fun `Home, Search and the Archive keep their own Task row`() {
        val context = activity
        val home = TaskRowView(context).apply { bind(task(), pinned = false) }
        layOut(home)
        val (homeSlot, homeGlyph) = columns(home)
        assertEquals(View.GONE, homeSlot.visibility)
        assertEquals(context.dp(10), x(homeGlyph, home))
        assertEquals(context.dp(18), homeGlyph.width)
        val title = home.textViews().first { it.text.toString() == "Compare Q3 vendor quotes" }
        assertEquals(context.dp(38), x(title, home))
        fun sp(value: Float) = android.util.TypedValue.applyDimension(android.util.TypedValue.COMPLEX_UNIT_SP, value, context.resources.displayMetrics).let { Math.round(it) }
        assertEquals(sp(24f), title.lineHeight)
        assertEquals(1f, home.alpha)
    }

    /** The views that start a row's lines: its labels nearer the start, and each footer as a whole (its glyph leads it). */
    private fun View.lineStarts(rtl: Boolean = false): List<View> {
        val out = ArrayList<View>()
        fun walk(view: View) {
            if (view.visibility != View.VISIBLE) return
            val nearStart = if (rtl) x(view, this) + view.width > width / 2 else x(view, this) < width / 2
            when (view) {
                is InboxAvatarView -> return
                is RowSource -> out += view
                is android.widget.TextView -> if (view.text.isNotEmpty() && nearStart) out += view
                is android.view.ViewGroup -> for (i in 0 until view.childCount) walk(view.getChildAt(i))
            }
        }
        walk(this)
        return out
    }

    /** Where a row's parts sit, what they say and how they are drawn, to compare two rows. */
    private fun geometry(row: InboxItemView): List<Any?> {
        val content = row.findContent()
        val avatar = avatarOf(row)
        val dot = titleRowOf(row).getChildAt(0)
        val badge = (avatar as InboxAvatarView).badge
        return listOf(row.width, row.height, content.paddingStart, content.paddingTop, content.paddingEnd, content.paddingBottom,
            dot.visibility, (if (dot.visibility == View.VISIBLE) listOf(x(dot, row), y(dot, row)) else null),
            x(avatar, row), y(avatar, row), avatar.alpha, avatar.shown, badge, row.groundColor, row.alpha, row.timeLine, row.contentDescription) +
            row.textViews().filter { it.shownIn(row) }.map {
                listOf(it.text.toString(), x(it, row), y(it, row), it.width, it.height, it.lineHeight, it.currentTextColor, it.typeface)
            }
    }

    /** Whether this view and every parent up to [root] are visible. */
    private fun View.shownIn(root: View): Boolean {
        var at: View = this
        while (true) {
            if (at.visibility != View.VISIBLE) return false
            if (at === root) return true
            at = at.parent as View
        }
    }

    private fun View.descendants(): List<View> =
        if (this is android.view.ViewGroup) (0 until childCount).flatMap { listOf(getChildAt(it)) + getChildAt(it).descendants() } else emptyList()

    private fun View.everyView(): List<View> =
        listOf(this) + ((this as? android.view.ViewGroup)?.let { g -> (0 until g.childCount).flatMap { g.getChildAt(it).everyView() } } ?: emptyList())

    private fun View.findContent(): android.view.ViewGroup = (this as android.view.ViewGroup).getChildAt(0) as android.view.ViewGroup

    /** A Task row's dot room and glyph: the first two parts of its content. */
    private fun columns(row: View): Pair<View, View> = row.findContent().let { it.getChildAt(0) to it.getChildAt(1) }

    /** An Inbox row's avatar, its lines, and the line its title is on (its dot first). */
    private fun avatarOf(row: View): View = row.findContent().getChildAt(0)
    private fun wordsOf(row: View): android.view.ViewGroup = row.findContent().getChildAt(1) as android.view.ViewGroup
    private fun titleRowOf(row: View): android.view.ViewGroup = wordsOf(row).getChildAt(1) as android.view.ViewGroup

    private fun layOut(view: View) {
        val width = view.resources.displayMetrics.widthPixels - 2 * view.context.dp(4)
        view.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
        view.layout(0, 0, view.measuredWidth, view.measuredHeight)
    }

    private fun x(view: View, root: View): Int = offset(view, root) { it.left }
    private fun y(view: View, root: View): Int = offset(view, root) { it.top }
    private fun centre(view: View, root: View): Int = y(view, root) + view.height / 2

    private fun offset(view: View, root: View, of: (View) -> Int): Int {
        var sum = 0
        var at = view
        while (at !== root) {
            sum += of(at)
            at = at.parent as View
        }
        return sum
    }

    private fun android.content.Context.dp(value: Int) = (value * resources.displayMetrics.density).toInt()
    private fun Int.dp(context: android.content.Context) = context.dp(this)

    private fun View.textViews(): List<android.widget.TextView> {
        val out = ArrayList<android.widget.TextView>()
        fun walk(view: View) {
            if (view is android.widget.TextView) out += view
            if (view is android.view.ViewGroup) for (i in 0 until view.childCount) walk(view.getChildAt(i))
        }
        walk(this)
        return out
    }

    private fun View.texts(): List<String> = (this as android.view.ViewGroup).let { group ->
        (0 until group.childCount).flatMap { index ->
            when (val child = group.getChildAt(index)) {
                is android.widget.TextView -> if (child.visibility == View.VISIBLE) listOf(child.text.toString()) else emptyList()
                is android.view.ViewGroup -> if (child.visibility == View.VISIBLE) child.texts() else emptyList()
                else -> emptyList()
            }
        }
    }
}
