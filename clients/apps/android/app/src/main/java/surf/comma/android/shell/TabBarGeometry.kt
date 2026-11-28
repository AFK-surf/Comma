package surf.comma.android.shell

import android.graphics.RectF
import kotlin.math.abs
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * The tab bar's measures, in dp, as the iOS app's bar: the bar, its slots, the lens a press lifts and the menu its
 * last slot grows into. One set for a bar along the bottom of a phone held upright or a wider window, and one for a
 * window with little height, a phone held sideways.
 */
internal object TabBarMetrics {
    const val HEIGHT = 62f
    const val MARGIN = 21f
    const val INSET = 4f
    const val ITEM_WIDTH = 76f
    const val ACCESSORY_GAP = 8f
    const val GLYPH = 24f
    /** The lens at rest and lifted, in the bar's own measure; on screen it lifts larger by what the pressed bar grows. */
    const val REST_LENS_HEIGHT = 54f
    const val LIFT_WIDTH = 20f
    const val LIFT_HEIGHT = 20f
    /** How much larger the whole bar goes under a press. */
    const val PRESS_GROWTH = 0.0486f
    /** Glyphs under the lifted lens, on top of the bar's own growth. */
    const val LENS_ZOOM = 1.15f
    /** Half a glyph's width: the zoom comes in smoothly over this either side of the lens's edge. */
    const val GLYPH_HALF = 14f
    /** The bar at its largest: every slot at its widest and spacing. */
    const val MAX_ITEM_WIDTH = 94f
    const val MAX_STRIDE = 76f
    /** Slots widen from their least to their most over this much of the bar's last growth. */
    const val WIDENING = 40f

    const val COMPACT_HEIGHT = 44f
    const val COMPACT_ITEM = 66f
    const val COMPACT_STRIDE = 70f
    const val COMPACT_SIDE = 38f
    const val COMPACT_LIFTED_WIDTH = 82f
    const val COMPACT_LIFTED_HEIGHT = 52f
    /** Sideways the glyph sits this far after its slot's middle. */
    const val COMPACT_NUDGE = 3f
    /** A window shorter than this is a phone held sideways. */
    const val COMPACT_BELOW_HEIGHT = 480f

    const val MENU_ROW = 48f
    const val MENU_PADDING = 8f
    const val ROW_ICON_X = 14f
    const val ROW_LABEL_X = 50f
    /** How far the outgoing and incoming contents blur while the bar turns into the menu and back. */
    const val MORPH_BLUR = 12f
    /** How far a finger that opened the menu moves up off the bar before it picks rows. */
    const val MENU_REACH = 20f
    /** How long a dragging finger rests on the last slot before the menu opens, and how far it may stir meanwhile. */
    const val MENU_DWELL_MS = 300L
    const val DWELL_SLOP = 8f
    /** How far above the bar a finger still counts as on its last slot. */
    const val MENU_SLOT_REACH = 20f
    /** How far to either side of the menu a finger still picks its rows. */
    const val ROW_SLACK = 24f
    /** The chevron beside the last slot's glyph, and the gap between them. */
    const val CHEVRON_WIDTH = 10f
    const val CHEVRON_GAP = 3f
    /** A dot's place from its glyph's middle: its top trailing corner. */
    const val DOT_REACH = 13f
    /** A press that moved further than this is a drag. */
    const val DRAG_SLOP = 6f
    /** A tap on the selected tab shorter than this only pulses the selection; a longer hold lifts the lens. */
    const val RESELECT_TAP_MS = 180L
}

/**
 * Where everything of the bar is, in px, for a host [width] by [height] whose bottom edge is the bar's: the bar and
 * the circle beside it stand together in the middle of the room, 8 apart, and the slots overlap as the system bar's do
 * (76 wide and 68.67 apart in a 290 bar). The bar, its inset and the selection lie on whole pixels, so the selection
 * and the glass it lifts into are the same shape to the pixel.
 */
internal class TabBarGeometry(
    val width: Float,
    val height: Float,
    val slotCount: Int,
    val menuRows: Int,
    val compact: Boolean,
    val density: Float,
) {
    private fun dp(value: Float) = value * density
    private fun whole(px: Float) = px.roundToInt().toFloat()

    val thickness: Float = whole(dp(if (compact) TabBarMetrics.COMPACT_HEIGHT else TabBarMetrics.HEIGHT))
    private val inset = whole(dp(TabBarMetrics.INSET))

    /** The bottom bar at its largest. */
    private val maxBarLength = inset * 2 + dp(TabBarMetrics.MAX_STRIDE) * max(slotCount - 1, 0) + dp(TabBarMetrics.MAX_ITEM_WIDTH)

    val bar: RectF
    val accessory: RectF

    init {
        if (compact) {
            val length = whole(inset * 2 + dp(TabBarMetrics.COMPACT_STRIDE) * max(slotCount - 1, 0) + dp(TabBarMetrics.COMPACT_ITEM))
            val side = whole(dp(TabBarMetrics.COMPACT_SIDE))
            bar = RectF(side, height - thickness, side + length, height)
            accessory = RectF(width - side - thickness, height - thickness, width - side, height)
        } else {
            val margin = dp(TabBarMetrics.MARGIN)
            val gap = whole(dp(TabBarMetrics.ACCESSORY_GAP))
            val room = width - margin * 2 - (thickness + gap)
            val length = whole(max(0f, min(room, maxBarLength)))
            val x = whole(margin + (room - length) / 2f)
            bar = RectF(x, height - thickness, x + length, height)
            accessory = RectF(bar.right + gap, bar.top, bar.right + gap + thickness, bar.bottom)
        }
    }

    private val innerLeft = inset
    private val innerWidth = max(0f, bar.width() - inset * 2)

    /** A slot's length along the bar: 76 on a phone, up to 94 where the bar has its full room. */
    val itemLength: Float = whole(when {
        compact -> dp(TabBarMetrics.COMPACT_ITEM)
        else -> {
            val t = ((bar.width() - (maxBarLength - dp(TabBarMetrics.WIDENING))) / dp(TabBarMetrics.WIDENING)).coerceIn(0f, 1f)
            dp(TabBarMetrics.ITEM_WIDTH) + (dp(TabBarMetrics.MAX_ITEM_WIDTH) - dp(TabBarMetrics.ITEM_WIDTH)) * t
        }
    })

    /** The spacing of slot centres. */
    val stride: Float = if (slotCount > 1) (innerWidth - min(itemLength, innerWidth)) / (slotCount - 1) else 0f

    /** The selection at rest, and the lens it lifts into, in the bar's own measure. */
    val restLensWidth: Float = min(itemLength, innerWidth)
    val restLensHeight: Float = thickness - inset * 2
    val liftedLensWidth: Float = if (compact) dp(TabBarMetrics.COMPACT_LIFTED_WIDTH) else restLensWidth + dp(TabBarMetrics.LIFT_WIDTH)
    val liftedLensHeight: Float = if (compact) dp(TabBarMetrics.COMPACT_LIFTED_HEIGHT) else restLensHeight + dp(TabBarMetrics.LIFT_HEIGHT)

    /** Slot [index] in the bar's own coordinates. */
    fun slot(index: Int, out: RectF = RectF()): RectF {
        val left = innerLeft + stride * index
        out.set(left, inset, left + restLensWidth, thickness - inset)
        return out
    }

    fun slotCenter(index: Int): Float = innerLeft + stride * index + restLensWidth / 2f

    /** Where the selection rests on slot [index], from the bar's leading end: on a whole pixel. */
    fun restLeft(index: Int): Float = whole(slotCenter(index) - restLensWidth / 2f)

    /** The middle of the selection at rest on slot [index]: where the glass it lifts into starts and lands. */
    fun restCenter(index: Int): Float = restLeft(index) + restLensWidth / 2f

    /** The slot nearest [barX], a place along the bar from its leading end. */
    fun slotAt(barX: Float): Int {
        var best = 0
        for (index in 1 until slotCount) if (abs(slotCenter(index) - barX) < abs(slotCenter(best) - barX)) best = index
        return best
    }

    /** Whether a finger at [barX] is on the last slot or past it, beyond the bar's end. */
    fun onLastSlot(barX: Float): Boolean = slotCount > 0 && barX >= slotCenter(slotCount - 1) - stride / 2f

    /** How high the bar grows as the menu: a row for each of its pages. */
    val menuHeight: Float = max(thickness, menuRows * dp(TabBarMetrics.MENU_ROW) + dp(TabBarMetrics.MENU_PADDING) * 2)

    /** The bar grown into the menu, in the host's coordinates: as long as the bar, on its bottom edge. */
    val menu: RectF = RectF(bar.left, bar.bottom - menuHeight, bar.right, bar.bottom)

    /** Row [index] in the menu's coordinates, from its top. */
    fun row(index: Int, out: RectF = RectF()): RectF {
        val pad = dp(TabBarMetrics.MENU_PADDING)
        val row = dp(TabBarMetrics.MENU_ROW)
        out.set(pad, pad + index * row, menu.width() - pad, pad + (index + 1) * row)
        return out
    }

    /** The row under ([x], [y]) in the host's coordinates, or -1 off the menu: a finger a little to either side still picks. */
    fun rowAt(x: Float, y: Float): Int {
        if (menuRows <= 0) return -1
        val slack = dp(TabBarMetrics.ROW_SLACK)
        if (x < menu.left - slack || x > menu.right + slack || y < menu.top || y > menu.bottom) return -1
        val along = y - menu.top - dp(TabBarMetrics.MENU_PADDING)
        return floor(along / dp(TabBarMetrics.MENU_ROW)).toInt().coerceIn(0, menuRows - 1)
    }
}

internal fun smoothstep(from: Float, to: Float, x: Float): Float {
    val t = ((x - from) / (to - from)).coerceIn(0f, 1f)
    return t * t * (3f - 2f * t)
}

/**
 * How the lens zooms a glyph centred [reach] from the lens's middle: in place, from none to [TabBarMetrics.LENS_ZOOM]
 * as the lens comes over it, over half a glyph either side of the lens's edge, so a glyph the edge crosses is never
 * split in two sizes.
 */
internal fun lensGlyphZoom(reach: Float, lensWidth: Float, lift: Float, glyphHalf: Float): Float {
    val half = lensWidth / 2f
    val under = 1f - smoothstep(half - glyphHalf, half + glyphHalf, abs(reach))
    return 1f + (TabBarMetrics.LENS_ZOOM - 1f) * lift * under
}
