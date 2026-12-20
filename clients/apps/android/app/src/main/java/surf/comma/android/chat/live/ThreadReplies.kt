package surf.comma.android.chat.live

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Rect
import android.graphics.RectF
import android.text.TextPaint
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.content.ContextCompat
import androidx.core.view.isVisible
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.render.ChatCardRenderer
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.conversation.ChatMessage as LiveMessage
import surf.comma.android.conversation.ThreadParticipant
import surf.comma.android.people.PersonAvatarView
import surf.comma.android.tasks.list.TaskRowView
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography.Level
import surf.comma.android.ui.theme.UiSansSemiBold
import surf.comma.android.ui.theme.uiSansAt

/**
 * How the Router Chat shows its threads. Only the Router Chat passes one to [mapConversation]: a Task's conversation,
 * a Task together's included, never folds and never shows a thread bar.
 */
class ThreadPresentation(
    /** The account's own name, for its avatar on a thread's bar. */
    val selfName: String = "",
) {
    companion object {
        const val SCOPE_MAIN = "main"
    }
}

/** What a folded thread's bar shows, kept as its row's payload so the row lays out again only when it changes. */
data class ThreadBarPayload(
    val rootMessageId: String,
    val replyCount: Int,
    val lastReplyAt: Long,
    val unread: Boolean,
    val muted: Boolean,
    val pendingCard: Boolean,
    val streaming: Boolean,
    /** Most recent first, at most [MAX_FACES]. */
    val faces: List<Face>,
    /**
     * Whether the bar shows [faces]. A Router Chat has only the Router and the member, so its bars show none; a chat
     * with more people in it shows who replied.
     */
    val showFaces: Boolean = false,
) {
    /** One avatar on the bar: the Router's mark for an Agent, else a person's initials on their tint. */
    data class Face(val agent: Boolean, val name: String)

    fun encode(): String = JSONObject()
        .put("root", rootMessageId).put("count", replyCount).put("at", lastReplyAt)
        .put("unread", unread).put("muted", muted).put("card", pendingCard).put("streaming", streaming)
        .put("faces", JSONArray(faces.map { JSONObject().put("agent", it.agent).put("name", it.name) }))
        .put("showFaces", showFaces)
        .toString()

    companion object {
        const val MAX_FACES = 3

        fun decode(payload: String?): ThreadBarPayload? {
            val json = payload?.let { runCatching { JSONObject(it) }.getOrNull() } ?: return null
            val faces = json.optJSONArray("faces") ?: JSONArray()
            return ThreadBarPayload(json.optString("root"), json.optInt("count"), json.optLong("at"),
                json.optBoolean("unread"), json.optBoolean("muted"), json.optBoolean("card"), json.optBoolean("streaming"),
                (0 until faces.length()).mapNotNull { index ->
                    faces.optJSONObject(index)?.let { Face(it.optBoolean("agent"), it.optString("name")) }
                }, json.optBoolean("showFaces"))
        }

        /**
         * The bar under [message], or null when it is no root with replies and nothing streams into it. [showFaces] is
         * false for a Router Chat, which has only the Router and the member.
         */
        fun of(message: LiveMessage, streaming: Boolean, threads: ThreadPresentation, showFaces: Boolean = false): ThreadBarPayload? {
            val summary = message.threadSummary?.takeIf { it.rootMessageId == message.messageId }
            val count = summary?.replyCount ?: 0
            if (count <= 0 && !streaming) return null
            val faces = (summary?.participants.orEmpty().ifEmpty {
                // A first reply still streaming in: the Router answers.
                listOf(ThreadParticipant("agent"))
            }).distinctBy { it.agentId ?: it.userId ?: it.name ?: it.actorType }.take(MAX_FACES).map { face(it, threads) }
            return ThreadBarPayload(message.messageId, count, summary?.lastReplyAt ?: 0L,
                unread = summary?.unread == true && summary.muted.not(), muted = summary?.muted == true,
                pendingCard = summary?.hasPendingCard == true, streaming = streaming, faces = faces, showFaces = showFaces)
        }

        private fun face(participant: ThreadParticipant, threads: ThreadPresentation) = Face(
            agent = participant.actorType != "user",
            name = participant.name?.takeIf(String::isNotBlank) ?: threads.selfName,
        )
    }
}

/**
 * A folded thread's line under its root: who replied, how many replies, and when the last came, or that a reply is
 * streaming in or a card waits on the member, with an orange "Unread" while unread. Tapping it opens the thread. Its
 * height is fixed for a text size, so nothing in the list moves when its words change.
 */
internal class ThreadRepliesRenderer(override val viewType: Int) : ChatCardRenderer {
    override val kind = LiveRowKinds.THREAD_REPLIES

    override fun bodyHeightDp(message: ChatMessage, cardWidthDp: Float) = BAR_HEIGHT_DP

    override fun bottomSlackDp() = BAR_HEIGHT_DP - LINE_HEIGHT_DP

    override fun create(context: Context): View = ThreadReplyRow(context)

    override fun bind(view: View, item: PreparedChatMessage) = (view as ThreadReplyRow).bind(item)

    companion object {
        /** The visible line, right under its root's bubble, at the standard text size. */
        const val LINE_HEIGHT_DP = 20f

        /**
         * The line and the empty space under it, which is still part of the touch target. With the same-speaker gap
         * above, the row is 48dp tall. The space under the line counts toward the next row's gap.
         */
        const val BAR_HEIGHT_DP = 42f

        /** The line's height: [LINE_HEIGHT_DP], or its words' line height when larger text needs more. */
        fun lineHeightPx(context: Context): Int = maxOf(context.dp(LINE_HEIGHT_DP.toInt()),
            spPx(context, surf.comma.android.ui.theme.DesignTypography.small.lineHeightSp))
    }
}

/**
 * A thread bar's height for the text size in use: its line, which larger text makes taller, and the fixed empty
 * target under it. At the standard size it is [ThreadRepliesRenderer.BAR_HEIGHT_DP].
 */
internal class ThreadRepliesLayout(private val context: Context) : surf.comma.android.chat.render.ChatCardHeights {
    override fun bodyHeightPx(message: ChatMessage, rowWidthPx: Int, sideMarginPx: Int): Int? = when (message.cardKind) {
        LiveRowKinds.THREAD_REPLIES -> ThreadRepliesRenderer.lineHeightPx(context) +
            context.dp((ThreadRepliesRenderer.BAR_HEIGHT_DP - ThreadRepliesRenderer.LINE_HEIGHT_DP).toInt())
        // A thread page's divider: its words' line and the room around it, 28dp at the standard size.
        LiveRowKinds.THREAD_DIVIDER -> maxOf(context.dp(ThreadDividerRenderer.DIVIDER_HEIGHT_DP.toInt()),
            spPx(context, surf.comma.android.ui.theme.DesignTypography.mini.lineHeightSp) + context.dp(DIVIDER_PADDING_DP))
        else -> null
    }

    private companion object {
        /** The divider's room above and below its words, together. */
        const val DIVIDER_PADDING_DP = 10
    }
}

/** [sp] in pixels for [context]'s text size, rounded as a text view rounds its line height. */
private fun spPx(context: Context, sp: Float): Int = kotlin.math.round(android.util.TypedValue.applyDimension(
    android.util.TypedValue.COMPLEX_UNIT_SP, sp, context.resources.displayMetrics)).toInt()

/**
 * The row around a [ThreadReplyPill]. The pill takes the row's full height as its touch target and sits on its root's
 * side, as wide as its words, at most the card's width. Its words line up with the bubble's edge.
 */
internal class ThreadReplyRow(context: Context) : FrameLayout(context) {
    val pill = ThreadReplyPill(context)
    private var item: PreparedChatMessage? = null
    /** What opening a thread does on this page; the timeline's adapter sets it. */
    var hostOf: () -> ((String) -> Unit)? = { null }

    init {
        addView(pill)
        pill.setOnClickListener { view ->
            val root = ThreadBarPayload.decode(item?.message?.cardPayload)?.rootMessageId ?: return@setOnClickListener
            hostOf()?.invoke(root)
        }
    }

    fun bind(item: PreparedChatMessage) {
        this.item = item
        ThreadBarPayload.decode(item.message.cardPayload)?.let(pill::bind)
        pill.setPadding(dp(HIT_SLOP_DP), item.topMarginPx, dp(HIT_SLOP_DP), 0)
        requestLayout()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val current = item
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val height = current?.cellHeightPx ?: 0
        setMeasuredDimension(width, height)
        val side = current?.sideMarginPx ?: 0
        val most = (width - side * 2 - dp(OPPOSITE_DP) + dp(HIT_SLOP_DP) * 2).coerceAtLeast(0)
        pill.measure(MeasureSpec.makeMeasureSpec(most, MeasureSpec.AT_MOST), MeasureSpec.makeMeasureSpec(height, MeasureSpec.EXACTLY))
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val current = item ?: return
        val slop = dp(HIT_SLOP_DP)
        val left = if (current.message.role == ChatRole.USER) width - current.sideMarginPx - pill.measuredWidth + slop
            else current.sideMarginPx - slop
        pill.layout(left, 0, left + pill.measuredWidth, pill.measuredHeight)
        // A press scales the line itself, not the empty target under it.
        pill.pivotX = pill.measuredWidth / 2f
        pill.pivotY = current.topMarginPx + pill.line.measuredHeight / 2f
    }

    private companion object {
        /** The room kept on the far side, as a bubble keeps it. */
        const val OPPOSITE_DP = 40
        /** Touch target past the words on either side; the words themselves stay on the bubble's edge. */
        const val HIT_SLOP_DP = 8
    }
}

/**
 * The line itself, with no surface of its own: small faces, the count in tabular figures, the age or what the thread
 * waits on, and, while unread, an orange dot and "Unread" in place of the age.
 */
class ThreadReplyPill(context: Context) : LinearLayout(context) {
    internal val faces = FaceStack(context, ringColor = context.getColor(R.color.token_bg_primary),
        sizeDp = FACE_DP, overlapDp = FACE_OVERLAP_DP)
    internal val count = context.label(Level.SMALL, R.color.token_text_secondary, DesignFonts.medium).apply {
        fontFeatureSettings = "tnum"
    }
    internal val age = context.label(Level.SMALL, R.color.token_text_tertiary).apply { fontFeatureSettings = "tnum" }
    /** While unread: a 6dp orange dot and "Unread" in orange, one mark that always shows whole. */
    internal val unread = context.label(Level.SMALL, R.color.token_fg_orange, DesignFonts.medium).apply {
        setText(R.string.thread_unread)
        compoundDrawablePadding = context.dp(4)
        val size = context.dp(6)
        setCompoundDrawablesRelativeWithIntrinsicBounds(rounded(context.getColor(R.color.token_fg_orange), size / 2f).apply { setSize(size, size) },
            null, null, null)
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }
    /** The one line: everything the bar shows. */
    val line = Line(context)

    /** What the bar says, for tests and accessibility. */
    val countText: CharSequence get() = count.text
    val ageText: CharSequence get() = age.text
    val unreadShown: Boolean get() = unread.isVisible
    val faceSizePx: Int get() = faces.measuredHeight

    init {
        orientation = VERTICAL
        isClickable = true
        isFocusable = true
        tactile(0.96f)
        line.add(faces, count, age, unread)
        addView(line, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
    }

    fun bind(payload: ThreadBarPayload, now: Long = surf.comma.android.ui.WallClock.now()) {
        val showFaces = payload.showFaces && payload.faces.isNotEmpty()
        faces.isVisible = showFaces
        if (showFaces) faces.show(payload.faces)
        count.text = if (payload.replyCount > 0) resources.getQuantityString(R.plurals.thread_replies, payload.replyCount, payload.replyCount)
            else context.getString(R.string.thread_title)
        // Unread says so in place of the age; what the thread is doing or waiting on still shows.
        val marked = payload.unread && !payload.streaming
        count.setTextColor(context.getColor(if (marked) R.color.token_text_primary else R.color.token_text_secondary))
        unread.isVisible = marked
        val ageWords = when {
            payload.streaming -> context.getString(R.string.thread_replying)
            payload.pendingCard -> context.getString(R.string.thread_waiting_for_you)
            marked -> ""
            payload.lastReplyAt > 0 -> TaskRowView.age(context, payload.lastReplyAt, now)
            else -> ""
        }
        age.text = ageWords
        age.isVisible = ageWords.isNotEmpty()
        contentDescription = listOf(count.text, ageWords, if (marked) unread.text else "").filter { it.isNotEmpty() }.joinToString(", ")
    }

    /**
     * The line's own layout: faces, count, age and the unread mark in a row, centred on the line. The faces and the
     * mark always show whole; the count takes the room left first and the age what remains, each ending in an ellipsis when it
     * does not fit. It is as tall as [ThreadRepliesRenderer.lineHeightPx], the height its row is laid out for.
     */
    class Line(context: Context) : android.view.ViewGroup(context) {
        private lateinit var faces: View
        private lateinit var count: TextView
        private lateinit var age: TextView
        private lateinit var mark: View
        private val gap = context.dp(GAP_DP)

        fun add(faces: View, count: TextView, age: TextView, mark: View) {
            this.faces = faces
            this.count = count
            this.age = age
            this.mark = mark
            for (view in listOf(faces, count, age, mark)) addView(view, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
        }

        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val unspecified = MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED)
            faces.measure(unspecified, unspecified)
            val facesWidth = if (faces.visibility == GONE) 0 else faces.measuredWidth
            val bound = if (MeasureSpec.getMode(widthMeasureSpec) == MeasureSpec.UNSPECIFIED) Int.MAX_VALUE
                else MeasureSpec.getSize(widthMeasureSpec)
            mark.measure(unspecified, unspecified)
            // Only a line too narrow for the faces and the mark alone cuts the mark.
            val markRoom = (bound - facesWidth - (if (facesWidth > 0) gap else 0)).coerceAtLeast(0)
            if (mark.measuredWidth > markRoom) mark.measure(MeasureSpec.makeMeasureSpec(markRoom, MeasureSpec.EXACTLY), unspecified)
            val markWidth = if (mark.visibility == GONE) 0 else mark.measuredWidth
            // What always shows whole: the faces when shown and, while unread, the mark with its gap.
            var left = (bound - facesWidth - (if (markWidth > 0) gap + markWidth else 0)).coerceAtLeast(0)
            // Whether a part with width comes before the next, which then takes a gap.
            var spaced = facesWidth > 0
            fun fit(text: TextView) {
                val lead = if (spaced) gap else 0
                val room = (left - lead).coerceAtLeast(0)
                if (room == 0) {
                    // No room at all: it takes none, and no gap either.
                    val none = MeasureSpec.makeMeasureSpec(0, MeasureSpec.EXACTLY)
                    text.measure(none, none)
                    return
                }
                text.measure(unspecified, unspecified)
                if (text.measuredWidth > room) {
                    text.measure(MeasureSpec.makeMeasureSpec(room, MeasureSpec.EXACTLY), unspecified)
                }
                if (text.measuredWidth > 0) {
                    left = (left - lead - text.measuredWidth).coerceAtLeast(0)
                    spaced = true
                }
            }
            fit(count)
            if (age.isVisible) fit(age)
            // Only what takes room is spaced: a part with no width adds no gap.
            var width = 0
            for (part in listOf(faces, count, age, mark)) {
                if (part.visibility == GONE || part.measuredWidth == 0) continue
                width += (if (width > 0) gap else 0) + part.measuredWidth
            }
            val height = maxOf(ThreadRepliesRenderer.lineHeightPx(context), if (faces.visibility == GONE) 0 else faces.measuredHeight,
                count.measuredHeight, if (age.isVisible) age.measuredHeight else 0, if (markWidth > 0) mark.measuredHeight else 0)
            setMeasuredDimension(width.coerceAtMost(bound), height)
        }

        override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
            val rtl = layoutDirection == LAYOUT_DIRECTION_RTL
            var x = 0
            fun place(view: View, before: Int) {
                if (view.visibility == GONE) return
                if (view.measuredWidth == 0) {
                    view.layout(0, 0, 0, 0)
                    return
                }
                if (x > 0) x += before
                val left = if (rtl) width - x - view.measuredWidth else x
                val top = (height - view.measuredHeight) / 2
                view.layout(left, top, left + view.measuredWidth, top + view.measuredHeight)
                x += view.measuredWidth
            }
            place(faces, 0)
            place(count, gap)
            place(age, gap)
            place(mark, gap)
        }
    }

    /** Up to three faces, each over the next with a cut-out ring of [ringColor] (what they sit on), most recent on top. */
    class FaceStack(context: Context, ringColor: Int, sizeDp: Int = SIZE_DP, overlapDp: Int = OVERLAP_DP) : View(context) {
        private var faces: List<ThreadBarPayload.Face> = emptyList()
        private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
        private val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = ringColor }
        private val letters = TextPaint(Paint.ANTI_ALIAS_FLAG).apply {
            color = android.graphics.Color.WHITE
            typeface = uiSansAt(UiSansSemiBold)
            textAlign = Paint.Align.CENTER
        }
        private val mark = ContextCompat.getDrawable(context, R.drawable.ic_cue_mark)!!.mutate().apply {
            setTint(context.getColor(R.color.token_text_primary))
        }
        private val oval = RectF()
        private val bounds = Rect()
        private val size = context.dp(sizeDp).toFloat()
        private val step = context.dp(sizeDp - overlapDp).toFloat()
        private val ringWidth = context.resources.displayMetrics.density * 1.5f
        private val compact = sizeDp < SIZE_DP

        init {
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }

        fun show(next: List<ThreadBarPayload.Face>) {
            if (next == faces) return
            faces = next
            requestLayout()
            invalidate()
        }

        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val count = faces.size
            val width = if (count == 0) 0 else (size + step * (count - 1)).toInt()
            setMeasuredDimension(width, size.toInt())
        }

        override fun onDraw(canvas: Canvas) {
            // Oldest first, so the most recent face is drawn last, on top, at the leading edge.
            for (index in faces.indices.reversed()) {
                val face = faces[index]
                val left = step * index
                oval.set(left, 0f, left + size, size)
                if (index < faces.size - 1 || faces.size > 1) {
                    canvas.drawCircle(oval.centerX(), oval.centerY(), size / 2f + ringWidth, ring)
                }
                if (face.agent) {
                    val pad = oval.width() * 0.125f
                    bounds.set((oval.left - pad).toInt(), (oval.top - pad).toInt(), (oval.right + pad).toInt(), (oval.bottom + pad).toInt())
                    mark.bounds = bounds
                    mark.draw(canvas)
                } else {
                    fill.color = PersonAvatarView.tint(context, face.name)
                    canvas.drawOval(oval, fill)
                    letters.textSize = size * if (compact) 0.5f else 0.42f
                    val baseline = oval.centerY() - (letters.descent() + letters.ascent()) / 2f
                    // A small face holds one letter: a second would run under the face over it.
                    val initials = PersonAvatarView.initials(face.name)
                    canvas.drawText(if (compact) initials.take(1) else initials, oval.centerX(), baseline, letters)
                }
            }
        }

        companion object {
            const val SIZE_DP = 20
            const val OVERLAP_DP = 6
        }
    }

    companion object {
        /** The bar's faces: smaller than a list's, so the line stays quiet under its bubble. */
        const val FACE_DP = 16
        const val FACE_OVERLAP_DP = 4
        internal const val GAP_DP = 6
    }
}

/**
 * On a thread's page, between the root and its replies: the reply count in tabular figures, then a hairline to the
 * row's far edge. One physical pixel thick, as every 0.5dp line is drawn.
 */
internal class ThreadDividerRenderer(override val viewType: Int) : ChatCardRenderer {
    override val kind = LiveRowKinds.THREAD_DIVIDER

    override fun bodyHeightDp(message: ChatMessage, cardWidthDp: Float) = DIVIDER_HEIGHT_DP

    override fun create(context: Context): View = ThreadDividerRow(context)

    override fun bind(view: View, item: PreparedChatMessage) = (view as ThreadDividerRow).bind(item)

    companion object {
        /** Its height at the standard text size; [ThreadRepliesLayout] grows it with the text. */
        const val DIVIDER_HEIGHT_DP = 28f
    }
}

internal class ThreadDividerRow(context: Context) : FrameLayout(context) {
    internal val label: TextView = context.label(Level.MINI, R.color.token_text_tertiary, DesignFonts.medium).apply {
        fontFeatureSettings = "tnum"
    }
    private val line = Paint().apply {
        color = context.getColor(R.color.token_border_primary)
        strokeWidth = 1f
    }
    private var item: PreparedChatMessage? = null

    /** The count it shows, for tests. */
    val text: CharSequence get() = label.text

    init {
        addView(label)
        setWillNotDraw(false)
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
    }

    fun bind(item: PreparedChatMessage) {
        this.item = item
        val count = item.message.cardPayload?.toIntOrNull() ?: 0
        label.text = resources.getQuantityString(R.plurals.thread_replies, count, count)
        contentDescription = label.text
        requestLayout()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(MeasureSpec.getSize(widthMeasureSpec), item?.cellHeightPx ?: 0)
        val unbounded = MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED)
        label.measure(unbounded, unbounded)
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val current = item ?: return
        val body = height - current.topMarginPx
        val top = current.topMarginPx + (body - label.measuredHeight) / 2
        // The count on the reading side, the hairline running from it to the far edge.
        val left = if (layoutDirection == LAYOUT_DIRECTION_RTL) width - current.sideMarginPx - label.measuredWidth
            else current.sideMarginPx
        label.layout(left, top, left + label.measuredWidth, top + label.measuredHeight)
    }

    override fun onDraw(canvas: Canvas) {
        val current = item ?: return
        val y = (label.top + label.bottom) / 2f
        val (start, end) = if (layoutDirection == LAYOUT_DIRECTION_RTL)
            current.sideMarginPx.toFloat() to label.left - dp(12).toFloat()
            else label.right + dp(12).toFloat() to width - current.sideMarginPx.toFloat()
        if (end > start) canvas.drawLine(start, y, end, y, line)
    }
}
