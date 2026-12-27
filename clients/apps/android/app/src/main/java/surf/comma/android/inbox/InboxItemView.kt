package surf.comma.android.inbox

import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.drawable.Drawable
import android.graphics.drawable.GradientDrawable
import android.os.SystemClock
import android.provider.Settings
import android.text.TextUtils
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.TextView
import androidx.annotation.ColorRes
import androidx.annotation.DrawableRes
import androidx.core.view.isVisible
import kotlin.math.roundToInt
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.core.CoreApi
import surf.comma.android.people.PersonAvatarView
import surf.comma.android.ui.kit.AttentionDot
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.glyph
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.pressedFill
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.DesignTypography.Level

/** A badge's one solid colour, the desktop's. */
enum class InboxBadgeTone(@ColorRes val color: Int) {
    GRAY(R.color.token_inbox_badge_gray),
    BRAND(R.color.token_inbox_badge_brand),
    SUCCESS(R.color.token_inbox_badge_success),
    WARNING(R.color.token_inbox_badge_warning),
    ERROR(R.color.token_inbox_badge_error),
    ORANGE(R.color.token_inbox_badge_orange),
    PURPLE(R.color.token_inbox_badge_purple),
    PINK(R.color.token_inbox_badge_pink),
}

/** How a badge's glyph makes the badge: always one solid shape, never a round glyph in a second disc. */
enum class InboxBadgeShape(val glyphDp: Float) {
    /** A glyph of any shape, small on a disc of the tone. */
    DISC(10f),
    /** A round filled glyph, the badge whole, its sign cut out of it: its round fills 20 of its 24 box. */
    ROUND(InboxAvatarView.BADGE_DP * 24f / 20f),
    /** A glyph with no ground at all: a loader's spokes. */
    BARE(14f),
}

/** What happened, as a filled glyph on the avatar's corner. [spins] turns it while motion is on: work under way. */
data class InboxBadge(
    val icon: Int,
    val tone: InboxBadgeTone,
    val shape: InboxBadgeShape = InboxBadgeShape.DISC,
    val spins: Boolean = false,
)

/** Who a notification is from: a person's face, or the mark of the app or Agent that did it. */
sealed interface InboxAvatar {
    /** A person: their photo read from [source] (a `files.read` source, as JSON text), else their initials. */
    data class Person(val name: String, val source: String? = null) : InboxAvatar

    /** The chat app or tool a Task or thread came from ([origin], as a Task's `origin` names it); else Comma. */
    data class Origin(val origin: String?) : InboxAvatar
}

/** A row's small line saying where it is: a 12dp glyph, then words. */
data class InboxFooter(val icon: Int, val text: String)

/**
 * One Inbox notification, laid out the same for every kind, as the desktop's `InboxItem`: who it is from, what
 * happened as a badge on that, and its lines. A small [eyebrow] over the [title] (whose or what it is, with the time
 * at its end) makes the title the message itself; a [subtitle] under a plain title says what came of it, with the
 * time at its end; a [footer] says where it is.
 */
data class InboxItem(
    val avatar: InboxAvatar,
    val badge: InboxBadge?,
    val title: String,
    /** Not yet seen: the dot before the title, a medium title and the row on a soft ground of its own. */
    val unread: Boolean = false,
    /** Who spoke, over what they said: a member's message in a Task. */
    val eyebrow: String? = null,
    val subtitle: String? = null,
    val time: String? = null,
    val muted: Boolean = false,
    val pinned: Boolean = false,
    /** What waits for the member stands in for the message, in the warning colour. */
    val pending: Boolean = false,
    val footer: InboxFooter? = null,
    val description: String,
) {
    /** Three lines hang from the top, the avatar level with the first; two sit centred. */
    val layered: Boolean get() = eyebrow != null
}

/**
 * The Inbox's row. Columns from the page's edge, read or unread: the 32dp avatar at 16dp, under the days, and every
 * line at 60dp, ending 16dp short of the far edge. An unread row's dot leads its title, the message itself. The row is opaque, so slid aside it covers its swipe actions.
 * An unread row sits on a soft rounded ground under its press; a read one on the page's.
 */
class InboxItemView(context: Context) : FrameLayout(context) {
    private val dot = AttentionDot(context)
    internal val avatar = InboxAvatarView(context)
    private val eyebrow = small(R.color.token_text_secondary).apply { ellipsize = TextUtils.TruncateAt.END }
    private val muted = context.glyph(R.drawable.ic_settings_bell_off, R.color.token_text_quaternary)
    private val eyebrowPin = context.glyph(R.drawable.ic_action_pin_fill, R.color.token_text_placeholder)
    private val eyebrowTime = small(R.color.token_text_quaternary).apply { fontFeatureSettings = "tnum" }
    private val eyebrowRow = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }
    private val title = regular(R.color.token_text_primary).apply { ellipsize = TextUtils.TruncateAt.END }
    private val titlePin = context.glyph(R.drawable.ic_action_pin_fill, R.color.token_text_placeholder)
    private val titleTime = small(R.color.token_text_quaternary).apply { fontFeatureSettings = "tnum" }
    private val titleRow = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }
    private val subtitle = regular(R.color.token_text_tertiary).apply { ellipsize = TextUtils.TruncateAt.END }
    private val subtitleTime = small(R.color.token_text_quaternary).apply { fontFeatureSettings = "tnum" }
    private val subtitleRow = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }
    private val footer = RowSource(context)
    private val footerMuted = context.glyph(R.drawable.ic_settings_bell_off, R.color.token_text_quaternary)
    private val footerTime = small(R.color.token_text_quaternary).apply { fontFeatureSettings = "tnum" }
    private val footerRow = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
    }
    private val words = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
    private val content = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        // The badge hangs past the avatar's corner: nothing here cuts it.
        clipChildren = false
        clipToPadding = false
    }

    var item: InboxItem? = null
        private set
    private val unreadGround = GradientDrawable().apply {
        cornerRadius = context.dp(RADIUS_DP).toFloat()
        setColor(context.getColor(R.color.token_inbox_unread_bg))
    }

    /** What the row says and how, for tests. */
    val eyebrowText: CharSequence? get() = eyebrow.text.takeIf { eyebrowRow.isVisible }
    val titleText: CharSequence get() = title.text
    val subtitleText: CharSequence? get() = subtitle.text.takeIf { subtitleRow.isVisible }
    val footerText: CharSequence? get() = footer.text.takeIf { footerRow.isVisible }
    val unreadShown: Boolean get() = dot.isVisible
    val mutedShown: Boolean get() = muted.isVisible || footerMuted.isVisible
    /** The line the time ends: 0 the eyebrow, 1 the title, 2 the subtitle, 3 the footer; null without a time. */
    val timeLine: Int? get() = listOf(eyebrowTime, titleTime, subtitleTime, footerTime).indexOfFirst { it.isVisible }.takeIf { it >= 0 }
    /** The row's ground inside its inset: the unread colour, or none on a read row. */
    val groundColor: Int? get() = (content.background as? GradientDrawable)?.color?.defaultColor

    init {
        // Opaque, so a row slid aside covers its swipe actions.
        setBackgroundColor(context.getColor(R.color.token_bg_primary))
        clipChildren = false
        isClickable = true
        isFocusable = true
        // The press is the content's foreground, so it covers the unread ground and keeps its corners.
        content.pressedFill(radius = context.dp(RADIUS_DP).toFloat())
        content.setPaddingRelative(context.dp(PAD_DP), context.dp(VERTICAL_DP), context.dp(END_DP), context.dp(VERTICAL_DP))
        content.addView(avatar, LinearLayout.LayoutParams(context.dp(AVATAR_DP), context.dp(AVATAR_DP)).apply { marginEnd = context.dp(GAP_DP) })
        eyebrowRow.addView(eyebrow, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        eyebrowRow.addView(muted, LinearLayout.LayoutParams(context.dp(12), context.dp(12)).apply { marginStart = context.dp(GAP_DP) })
        eyebrowRow.addView(eyebrowPin, LinearLayout.LayoutParams(context.dp(12), context.dp(12)).apply { marginStart = context.dp(6) })
        eyebrowRow.addView(eyebrowTime, LinearLayout.LayoutParams(-2, -2).apply { marginStart = context.dp(6) })
        titleRow.addView(dot, LinearLayout.LayoutParams(-2, -2).apply { marginEnd = context.dp(6); gravity = Gravity.CENTER_VERTICAL })
        titleRow.addView(title, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        titleRow.addView(titlePin, LinearLayout.LayoutParams(context.dp(14), context.dp(14)).apply { marginStart = context.dp(6) })
        titleRow.addView(titleTime, LinearLayout.LayoutParams(-2, -2).apply { marginStart = context.dp(GAP_DP) })
        subtitleRow.addView(subtitle, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        subtitleRow.addView(subtitleTime, LinearLayout.LayoutParams(-2, -2).apply { marginStart = context.dp(GAP_DP) })
        words.addView(eyebrowRow, LinearLayout.LayoutParams(-1, -2))
        words.addView(titleRow, LinearLayout.LayoutParams(-1, -2))
        // Each step out from the title is roomier than the one in: its line 2dp under it, where it is 4dp.
        words.addView(subtitleRow, LinearLayout.LayoutParams(-1, -2).apply { topMargin = context.dp(2) })
        footerRow.addView(footer, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        footerRow.addView(footerMuted, LinearLayout.LayoutParams(context.dp(12), context.dp(12)).apply { marginStart = context.dp(GAP_DP) })
        footerRow.addView(footerTime, LinearLayout.LayoutParams(-2, -2).apply { marginStart = context.dp(6) })
        words.addView(footerRow, LinearLayout.LayoutParams(-1, -2).apply { topMargin = context.dp(4) })
        content.addView(words, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        addView(content, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
    }

    /** Shows [next]; every part is set on each bind, so a row the list reuses keeps nothing of what it showed. */
    fun bind(next: InboxItem, core: CoreApi? = null) {
        item = next
        val layered = next.layered
        content.gravity = if (layered) Gravity.TOP else Gravity.CENTER_VERTICAL
        // Hung from the top, the avatar sits 2dp down so it meets the first line's letters.
        val drop = if (layered) context.dp(2) else 0
        avatar.layoutParams = (avatar.layoutParams as LinearLayout.LayoutParams).apply { topMargin = drop }
        // Read, the dot takes no room: the title starts on the other lines' column.
        dot.isVisible = next.unread
        avatar.show(next.avatar, next.badge, core)
        content.background = if (next.unread) unreadGround else null

        val hasEyebrow = next.eyebrow != null
        eyebrowRow.isVisible = hasEyebrow
        eyebrow.text = next.eyebrow
        // The time ends the first line that has room for it: the eyebrow, else the line under the title (a subtitle or
        // the footer), else the title. A muted row's bell stands before it.
        val place = when {
            hasEyebrow -> 0
            next.subtitle != null -> 2
            next.footer != null -> 3
            else -> 1
        }
        muted.isVisible = place == 0 && next.muted
        footerMuted.isVisible = place == 3 && next.muted
        eyebrowPin.isVisible = hasEyebrow && next.pinned

        title.text = next.title
        titleRow.layoutParams = (titleRow.layoutParams as LinearLayout.LayoutParams).apply { topMargin = if (hasEyebrow) context.dp(3) else 0 }
        // Under an eyebrow the title is the message: full ink, read or not. Else it reads quiet once read.
        title.typeface = DesignFonts.inter(context, if (next.unread) DesignFonts.medium else DesignFonts.regular)
        title.setTextColor(context.getColor(when {
            next.pending -> R.color.token_text_warning_primary
            hasEyebrow -> R.color.token_text_primary
            next.unread -> R.color.token_text_primary
            else -> R.color.token_text_secondary
        }))
        titlePin.isVisible = !hasEyebrow && next.pinned

        subtitleRow.isVisible = next.subtitle != null
        subtitle.text = next.subtitle

        listOf(eyebrowTime, titleTime, subtitleTime, footerTime).forEachIndexed { index, view ->
            view.text = next.time
            view.isVisible = index == place && !next.time.isNullOrEmpty()
        }

        footerRow.isVisible = next.footer != null
        next.footer?.let { footer.show(it.icon, it.text) }
        contentDescription = next.description
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> content.isPressed = true
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> content.isPressed = false
        }
        return super.dispatchTouchEvent(event)
    }

    private fun small(@ColorRes color: Int): TextView = context.label(Level.MINI, color).apply {
        maxLines = 1
        DesignTypography.lineHeight(this, Level.MINI)
    }

    private fun regular(@ColorRes color: Int): TextView = context.label(Level.REGULAR, color).apply {
        maxLines = 1
        DesignTypography.lineHeight(this, Level.REGULAR)
    }

    companion object {
        /** The row's inset from the page's sides; its press surface's padding at either side, above and below. */
        const val INSET_DP = 4
        const val PAD_DP = 12
        const val END_DP = 12
        const val VERTICAL_DP = 10
        const val AVATAR_DP = 32
        /** From the avatar to the lines. */
        const val GAP_DP = 12
        /** Where the avatar starts, from the page's edge: under the first capsule's words and the days. */
        const val AVATAR_START_DP = INSET_DP + PAD_DP
        /** Where every line starts, from the page's edge. */
        const val TEXT_START_DP = AVATAR_START_DP + AVATAR_DP + GAP_DP
        /** The corners of the row's press and of its unread ground. */
        const val RADIUS_DP = 10
    }
}

/**
 * An Inbox row's 32dp avatar: a person's face or an app's mark on its disc. A badge sits on its far bottom corner in a
 * hole cut out of it, so whatever is behind the row (its press, its selection, a swipe) shows around the badge: no
 * painted ring to match a background.
 */
internal class InboxAvatarView(context: Context) : FrameLayout(context) {
    private val person = PersonAvatarView(context, InboxItemView.AVATAR_DP, quiet = true)
    private val origin = OriginDisc(context)
    private val cut = Paint(Paint.ANTI_ALIAS_FLAG).apply { xfermode = PorterDuffXfermode(PorterDuff.Mode.CLEAR) }
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG)
    private var glyph: Drawable? = null

    var badge: InboxBadge? = null
        private set
    var shown: InboxAvatar? = null
        private set

    init {
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        clipChildren = false
        addView(person, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        addView(origin, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
    }

    fun show(avatar: InboxAvatar, badge: InboxBadge?, core: CoreApi?) {
        shown = avatar
        when (avatar) {
            is InboxAvatar.Person -> {
                person.isVisible = true
                origin.isVisible = false
                person.show(avatar.name, avatar.source?.let { runCatching { JSONObject(it) }.getOrNull() }, core)
            }
            is InboxAvatar.Origin -> {
                person.isVisible = false
                origin.isVisible = true
                origin.show(avatar.origin)
            }
        }
        this.badge = badge
        val page = context.getColor(R.color.token_bg_primary)
        val tone = badge?.let { context.getColor(it.tone.color) } ?: 0
        val disc = badge?.shape == InboxBadgeShape.DISC
        glyph = badge?.let { context.getDrawable(it.icon)?.mutate()?.apply { setTint(if (disc) page else tone) } }
        fill.color = if (disc) tone else page
        invalidate()
    }

    /** The badge's centre: 3dp in from the avatar's far bottom corner, so it hangs 5dp past it. */
    fun badgeCentre(): Pair<Float, Float> {
        val inset = context.dp(3).toFloat()
        val x = if (layoutDirection == LAYOUT_DIRECTION_RTL) inset else width - inset
        return x to height - inset
    }

    override fun dispatchDraw(canvas: Canvas) {
        val badge = badge ?: return super.dispatchDraw(canvas)
        val glyph = glyph
        val (cx, cy) = badgeCentre()
        // The face and its hole: the hole cuts through to whatever is behind the row, its unread ground or the page.
        val layer = canvas.saveLayer(0f, 0f, width.toFloat(), height.toFloat(), null)
        super.dispatchDraw(canvas)
        canvas.drawCircle(cx, cy, context.dp(CUT_RADIUS_DP).toFloat(), cut)
        canvas.restoreToCount(layer)
        when (badge.shape) {
            InboxBadgeShape.DISC -> canvas.drawCircle(cx, cy, context.dp(BADGE_DP) / 2f, fill)
            // The page's colour, which the glyph's sign shows whatever the row's ground is.
            InboxBadgeShape.ROUND -> canvas.drawCircle(cx, cy, context.dp(BADGE_SIGN_DP) / 2f, fill)
            InboxBadgeShape.BARE -> Unit
        }
        if (glyph == null) return
        val half = (badge.shape.glyphDp * resources.displayMetrics.density / 2f).roundToInt()
        glyph.setBounds(cx.toInt() - half, cy.toInt() - half, cx.toInt() + half, cy.toInt() + half)
        val turning = badge.spins && motionOn()
        if (turning) {
            canvas.save()
            canvas.rotate((SystemClock.uptimeMillis() % TURN_MS) * 360f / TURN_MS, cx, cy)
        }
        glyph.draw(canvas)
        if (turning) {
            canvas.restore()
            postInvalidateOnAnimation()
        }
    }

    private fun motionOn(): Boolean = isAttachedToWindow &&
        Settings.Global.getFloat(context.contentResolver, Settings.Global.ANIMATOR_DURATION_SCALE, 1f) != 0f

    companion object {
        const val BADGE_DP = 16
        private const val BADGE_SIGN_DP = 12
        /** The hole around the badge: 2dp of whatever is behind the row. */
        const val CUT_RADIUS_DP = 10
        private const val TURN_MS = 1000L
    }
}

/**
 * Where a notification comes from when no person sent it: the app's white mark on its brand colour (brand assets, the
 * same in light and dark), or Comma's on a dark disc.
 */
class OriginDisc(context: Context) : View(context) {
    private val disc = Paint(Paint.ANTI_ALIAS_FLAG)
    private val clipPath = Path()
    private var mark: Drawable? = null
    private var markDp = 18
    private var fullBleed = false

    /** The origin's key as shown, for tests: null for Comma. */
    var key: String? = null
        private set

    fun show(origin: String?) {
        val brand = BRANDS[origin]
        key = if (brand != null) origin else null
        // Comma's own mark is the page's ink inverted: dark on light, light on dark.
        disc.color = brand?.color ?: context.getColor(R.color.token_fg_primary)
        markDp = brand?.sizeDp ?: 18
        fullBleed = brand?.fullBleed ?: false
        mark = context.getDrawable(brand?.mark ?: R.drawable.inbox_origin_comma)?.mutate()?.apply {
            // A logo in colour becomes a white silhouette on its brand's disc; full-colour marks keep their artwork.
            when {
                brand == null -> setTint(context.getColor(R.color.token_bg_primary))
                !brand.keepsColour -> setTint(android.graphics.Color.WHITE)
            }
        }
        invalidate()
    }

    override fun onDraw(canvas: Canvas) {
        val r = minOf(width, height) / 2f
        if (fullBleed) {
            clipPath.rewind()
            clipPath.addCircle(width / 2f, height / 2f, r, Path.Direction.CW)
            val saved = canvas.save()
            canvas.clipPath(clipPath)
            mark?.setBounds(0, 0, width, height)
            mark?.draw(canvas)
            canvas.restoreToCount(saved)
        } else {
            canvas.drawCircle(width / 2f, height / 2f, r, disc)
            val half = context.dp(markDp) / 2
            mark?.setBounds(width / 2 - half, height / 2 - half, width / 2 + half, height / 2 + half)
            mark?.draw(canvas)
        }
    }

    private class Brand(
        val color: Int,
        val mark: Int,
        val sizeDp: Int = 18,
        val keepsColour: Boolean = false,
        val fullBleed: Boolean = false,
    )

    companion object {
        /** The apps' brand colours, from their brand guidelines, as the desktop's `InboxOriginAvatar` draws them. */
        private val BRANDS = mapOf(
            "slack" to Brand(0xFF4A154B.toInt(), R.drawable.ic_inbox_origin_slack),
            "linear" to Brand(0xFF5E6AD2.toInt(), R.drawable.ic_inbox_origin_linear),
            "telegram" to Brand(0xFF26A5E4.toInt(), R.drawable.ic_inbox_origin_telegram),
            "wechat" to Brand(0xFF07C160.toInt(), R.drawable.ic_inbox_origin_wechat),
            "signal" to Brand(0xFF3B45FD.toInt(), R.drawable.provider_signal),
            "feishu" to Brand(0xFF3370FF.toInt(), R.drawable.provider_feishu),
            "lark" to Brand(0xFF3370FF.toInt(), R.drawable.provider_lark),
            "imessage" to Brand(0xFF34C759.toInt(), R.drawable.provider_imessage, keepsColour = true, fullBleed = true),
            "wecom" to Brand(0xFF0082EF.toInt(), R.drawable.provider_wecom),
            "monoid" to Brand(0xFF1C1D20.toInt(), R.drawable.provider_stillfail, sizeDp = 20, keepsColour = true),
        )
    }
}

/** A row's small footer: a 12dp glyph, then words in the quietest tone, on one line. */
class RowSource(context: Context) : LinearLayout(context) {
    private val icon = context.glyph(R.drawable.ic_chat_bubble, R.color.token_text_tertiary)
    private val words = context.label(Level.MINI, R.color.token_text_tertiary).apply {
        ellipsize = TextUtils.TruncateAt.END
        maxLines = 1
        DesignTypography.lineHeight(this, Level.MINI)
    }

    /** The words shown, for tests. */
    val text: CharSequence get() = words.text

    init {
        orientation = HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        addView(icon, LayoutParams(context.dp(12), context.dp(12)).apply { marginEnd = context.dp(4) })
        addView(words, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
    }

    fun show(glyph: Int, text: String) {
        icon.setImageResource(glyph)
        words.text = text
    }
}
