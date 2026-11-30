package surf.comma.android.shell

import android.content.Context
import android.graphics.Canvas
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.RenderNode
import android.view.View
import androidx.core.graphics.withTranslation
import androidx.dynamicanimation.animation.FloatPropertyCompat
import surf.comma.android.R
import surf.comma.android.ui.theme.DesignMotion
import surf.comma.android.ui.theme.DesignSpring
import surf.comma.android.ui.widget.GlassLens
import surf.comma.android.ui.widget.GlassShape
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.roundToInt

/** The lens grows from the [rest] size to the [lifted] size as [lift] goes from 0 to 1, and lands where it starts. */
internal fun lensSize(rest: Float, lifted: Float, lift: Float): Float = rest + (lifted - rest) * lift

/**
 * Where a finger that has stopped at [x] lets the lens rest: on the slot it is close to, otherwise right where it
 * is. [centers] are the slots' middles, [stride] apart.
 */
internal fun lensRest(x: Float, centers: List<Float>, stride: Float): Float {
    val nearest = centers.minByOrNull { abs(it - x) } ?: return x
    return if (abs(nearest - x) < stride * TabBarLens.SNAP_REACH) nearest else x
}

/** How long after a release on its own tab the lens starts to land: at once, unless a tap has barely shown it lifted. */
internal fun lensLandDelay(upMs: Long): Long = (TabBarLens.MIN_UP_MS - upMs).coerceAtLeast(0L)

/** The lens's width as a share of its own for a [stretch] along the drag. */
internal fun lensWidthShare(stretch: Float): Float = 1f + stretch

/** Height gives way more than width gains, and a lens that has rebounded narrow only swells a little. */
internal fun lensHeightShare(stretch: Float): Float = if (stretch > 0f) 1f - 1.4f * stretch else 1f - 0.5f * stretch

/**
 * How much of a bar's end the lens's outer rim still overlaps, 1 while overhanging the bar and easing to 0 once the
 * lens edge is [clearPx] past the bar edge: keeps the bar's rounded end from warping as the lens leaves it.
 */
internal fun lensEndShare(pastBarEdgePx: Float, clearPx: Float): Float =
    if (clearPx <= 0f) 0f else ((clearPx - pastBarEdgePx) / clearPx).coerceIn(0f, 1f)

/**
 * The clear glass the tab bar's selection lifts into under a finger, with its motion measured frame by frame from the
 * iOS tab bar. It lifts out of the selection in about 100 ms, follows the finger with no snapping, stretches along its
 * way while it moves and rebounds narrow and tall as it arrives, and rests on a tab only once the finger stops. A finger
 * that lets go does not land it: it flies on to its tab still lifted, overshooting a little, and lands there, shrinking
 * into the selection as the selection fades in. It magnifies nothing itself: the bar zooms each glyph in place as the
 * lens comes over it, and the lens bends what lies under its rim. [record] draws what lies under it, in this view's
 * coordinates.
 *
 * The lens and the selection are one thing, as the system bar's are. From the moment it lifts the lens covers the
 * selection whole, drawing the selection's own material inside itself ([record] draws it), and what makes it glass,
 * its bending, its edge and its shadow, comes in with its lift ([GlassLens.setStrength]): flat, it is the selection
 * to the pixel. Landed, it stays as flat as that until its owner takes it away ([dismiss]), once the selection under
 * it shows whole again.
 */
internal class TabBarLens(context: Context, private val record: (Canvas) -> Unit) : View(context) {
    private val density = resources.displayMetrics.density
    private val pad = (PAD_DP * density).roundToInt()
    private val page = context.getColor(R.color.token_bg_primary)
    private val node = RenderNode("tab-bar-lens")
    private val lens = GlassLens(context, R.color.token_glass_tint_lens, shadow = SHADOW, dispersion = DISPERSION,
        highlightDp = HIGHLIGHT_DP, clearEdge = true,
        lineShare = if (resources.configuration.isNightModeActive) LINE_SHARE_DARK else LINE_SHARE_LIGHT,
        rimShare = if (resources.configuration.isNightModeActive) RIM_SHARE_DARK else RIM_SHARE_LIGHT,
        depthShare = RIM_REACH, sideShare = SIDE_REACH, ringShare = RING, bandShare = 1.2f, flare = FLARE, paleFringe = 0.55f, iridescence = 0.018f, innerShadow = INNER_SHADOW, inset = 0f,
        shadowReachDp = 20f, shadowDropDp = 7f)
    /** The lens's middle along the bar, as the bar lies at rest. */
    var center = 0f
        private set
    /** How far up it is, 0 landed and 1 lifted; a little past either while its spring settles. */
    var lift = 0f
        private set
    private var liftTarget = 0f
    private var stretch = 0f
    private var lastMoveNanos = 0L
    private var peakStretch = 0f
    /** It has braked and is piling up: nothing moves it until that has run. */
    private var rebounding = false
    private val rebound = Runnable {
        rebounding = false
        jelly.animateTo(0f)
    }
    private var restWidth = 0f
    private var restHeight = 0f
    private var liftedWidth = 0f
    private var liftedHeight = 0f
    private val move = DesignSpring(this, CENTER, FOLLOW)
    private val rise = DesignSpring(this, LIFT, RISE, 0.002f)
    private val jelly = DesignSpring(this, STRETCH, JELLY, 0.001f)

    private var liftNanos = 0L
    /** It has landed and lies flat on the selection, until its owner takes it away. */
    private var resting = false
    /** Where it is flying to after a release, if it has not got there yet. */
    private var flyingTo = Float.NaN
    private val land = Runnable {
        flyingTo = Float.NaN
        liftTarget = 0f
        rise.animateTo(0f)
        onLanding?.invoke()
    }
    /** Where and how clear it is drawn while something else carries it, as the menu's indicator does on its way out of it. */
    private val carried = RectF()
    private var carriedAlpha = -1f
    private var carriedStrength = 1f

    /** Runs whenever the lens moves, lifts, lands or stretches, so what rides in it can follow. */
    var onChanged: (() -> Unit)? = null
    /** Runs as the lens starts to come down, and once it has landed. */
    var onLanding: (() -> Unit)? = null
    var onLanded: (() -> Unit)? = null

    /** The bar under the lens, at rest, in this view's coordinates. */
    val bar = RectF()
    /** How much larger the bar goes as the lens lifts: the lens lies in the bar and grows with it. */
    var growth = 0f

    val isUp: Boolean get() = visibility == VISIBLE
    /** Whether it is on its way down, or flying on to where it will come down. */
    val isLanding: Boolean get() = isUp && (liftTarget == 0f || !flyingTo.isNaN())
    /** Whether it is coming down, or has. */
    val isDescending: Boolean get() = isUp && liftTarget == 0f
    /** Whether it has landed: as flat as the selection, though it may still be gliding the last of the way to it. */
    val isLanded: Boolean get() = isUp && resting
    /** Whether it has landed and come to rest: on the selection to the pixel, where its owner can take it away unseen. */
    val isSettled: Boolean get() = isLanded && !move.isRunning

    init {
        visibility = GONE
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        isClickable = false
    }

    fun setSizes(restWidthPx: Float, restHeightPx: Float, liftedWidthPx: Float, liftedHeightPx: Float) {
        restWidth = restWidthPx
        restHeight = restHeightPx
        liftedWidth = liftedWidthPx
        liftedHeight = liftedHeightPx
    }

    /** Lifts at [from], where the selection rests. */
    fun lift(from: Float) {
        removeCallbacks(land)
        flyingTo = Float.NaN
        carriedAlpha = -1f
        resting = false
        // A press while it is still coming down picks it up where it is.
        if (visibility != VISIBLE) {
            move.cancel()
            center = from
        }
        lastMoveNanos = 0L
        liftNanos = System.nanoTime()
        visibility = VISIBLE
        liftTarget = 1f
        rise.animateTo(1f)
        onChanged?.invoke()
    }

    fun moveTo(x: Float) = move.animateTo(x)

    /** Lands at [x], where the selection will rest, once it has got there. */
    fun drop(x: Float) {
        if (visibility != VISIBLE) return
        move.animateTo(x)
        removeCallbacks(land)
        val distance = abs(x - center) / density
        if (distance > ARRIVED_DP) {
            flyingTo = x
            // It lands on arrival; this only covers a flight that never reports getting there.
            postDelayed(land, MAX_FLIGHT_MS)
        } else {
            flyingTo = Float.NaN
            postDelayed(land, lensLandDelay((System.nanoTime() - liftNanos) / 1_000_000))
        }
    }

    /** Lands where it is, at once: after a tap that only touched the selection it lifted from. */
    fun landNow() {
        if (visibility != VISIBLE || resting) return
        removeCallbacks(land)
        land.run()
    }

    /** Takes it away at once, wherever it is. */
    fun dismiss() {
        removeCallbacks(land)
        removeCallbacks(rebound)
        move.cancel()
        rise.cancel()
        jelly.cancel()
        flyingTo = Float.NaN
        liftTarget = 0f
        lift = 0f
        stretch = 0f
        peakStretch = 0f
        rebounding = false
        resting = false
        carriedAlpha = -1f
        if (visibility == VISIBLE) {
            visibility = GONE
            onChanged?.invoke()
        }
    }

    /**
     * Lets go of its own motion and draws it at [shape], [alpha] clear: the menu's indicator starts as the lens and
     * carries it along while it turns grey. An [alpha] of 0 takes it away.
     */
    fun carry(shape: RectF, alpha: Float) {
        if (visibility != VISIBLE) return
        if (carriedAlpha < 0f) {
            removeCallbacks(land)
            removeCallbacks(rebound)
            move.cancel()
            rise.cancel()
            jelly.cancel()
            flyingTo = Float.NaN
            carriedStrength = formed(lift)
        }
        if (alpha <= 0.01f) {
            dismiss()
            return
        }
        carried.set(shape)
        carriedAlpha = alpha.coerceAtMost(1f)
        invalidate()
    }

    /** The lens as it lies in the bar at rest, before the bar's own growth: what rides in it is laid out there. */
    fun frame(out: RectF) {
        val up = lift.coerceIn(0f, 1f)
        val width = lensSize(restWidth, liftedWidth, lift) * (1f + (lensWidthShare(stretch) - 1f) * up)
        val height = lensSize(restHeight, liftedHeight, lift) * (1f + (lensHeightShare(stretch) - 1f) * up)
        val middle = bar.centerY()
        out.set(center - width / 2f, middle - height / 2f, center + width / 2f, middle + height / 2f)
    }

    /** The lens on screen: [frame] grown about the bar's middle with the bar. */
    fun shape(out: RectF) {
        if (carriedAlpha >= 0f) {
            out.set(carried)
            return
        }
        frame(out)
        val grown = 1f + growth * lift.coerceIn(0f, 1f)
        val x = bar.centerX()
        val y = bar.centerY()
        out.set(x + (out.left - x) * grown, y + (out.top - y) * grown, x + (out.right - x) * grown, y + (out.bottom - y) * grown)
    }

    private fun setCenter(value: Float) {
        val now = System.nanoTime()
        val elapsed = (now - lastMoveNanos) / 1e9f
        if (lastMoveNanos != 0L && elapsed in 0.001f..0.1f) {
            val speed = abs(value - center) / elapsed
            val target = (speed / (FULL_STRETCH_SPEED_DP * density)).coerceAtMost(1f) * MAX_STRETCH
            if (target > peakStretch) peakStretch = target
            if (rebounding) {
                if (target > MIN_REBOUND) { removeCallbacks(rebound); rebound.run() }
            } else if (peakStretch > MIN_REBOUND && target < peakStretch * BRAKING) {
                // It has come in fast and is braking: it piles up narrow and tall before it settles.
                jelly.animateTo(-peakStretch * REBOUND)
                peakStretch = 0f
                rebounding = true
                removeCallbacks(rebound)
                postDelayed(rebound, REBOUND_MS)
            } else if (peakStretch > 0f) {
                jelly.animateTo(target)
            }
        }
        lastMoveNanos = now
        center = value
        onChanged?.invoke()
        if (!flyingTo.isNaN() && abs(value - flyingTo) / density <= ARRIVED_DP) {
            removeCallbacks(land)
            land.run()
        }
        invalidate()
    }

    private fun setLift(value: Float) {
        // The spring runs on a little after the lens has landed or gone: it stays as flat as the selection.
        if (visibility != VISIBLE || resting) return
        if (liftTarget == 0f && value <= LANDED) {
            lift = 0f
            stretch = 0f
            peakStretch = 0f
            rebounding = false
            removeCallbacks(rebound)
            resting = true
            invalidate()
            onChanged?.invoke()
            onLanded?.invoke()
            return
        }
        lift = value
        onChanged?.invoke()
        invalidate()
    }

    private fun setStretch(value: Float) {
        if (resting) return
        stretch = value
        onChanged?.invoke()
        invalidate()
    }

    /** How much of a glass it is at [lift]: formed by half its lift, and flat again over the same on its way down. */
    private fun formed(lift: Float): Float = (lift / FORMED_BY).coerceIn(0f, 1f)

    private val drawn = RectF()
    private val localRect = Rect()

    override fun onDraw(canvas: Canvas) {
        if (!canvas.isHardwareAccelerated || width == 0) return
        shape(drawn)
        if (drawn.isEmpty) return
        // Only what lies round the lens is recorded, with room for its shadow.
        val left = floor(drawn.left).toInt() - pad
        val top = floor(drawn.top).toInt() - pad
        val right = ceil(drawn.right).toInt() + pad
        val bottom = ceil(drawn.bottom).toInt() + pad
        node.setPosition(0, 0, right - left, bottom - top)
        // Only a lens that is carried fades, and on the node, not the view: a view fading through a layer would clip
        // the lens and its shadow to its bounds.
        node.alpha = if (carriedAlpha >= 0f) carriedAlpha else 1f
        val strength = if (carriedAlpha >= 0f) carriedStrength else formed(lift)
        lens.setStrength(strength)
        val recording = node.beginRecording()
        try {
            // The page first: the rim reaches past what is recorded otherwise, and splits transparency into colour.
            recording.drawColor(page)
            recording.translate(-left.toFloat(), -top.toFloat())
            record(recording)
        } finally { node.endRecording() }
        localRect.set((drawn.left - left).roundToInt(), (drawn.top - top).roundToInt(),
            (drawn.right - left).roundToInt(), (drawn.bottom - top).roundToInt())
        lens.setShapes(GlassShape(localRect, localRect.height() / 2f), null, 0, 0, 0f)
        val clear = END_CLEAR_DP * density
        val grown = 1f + growth * lift.coerceIn(0f, 1f)
        val barLeft = bar.centerX() - bar.width() / 2f * grown
        val barRight = bar.centerX() + bar.width() / 2f * grown
        lens.setEnds(lensEndShare(drawn.left - barLeft, clear), lensEndShare(barRight - drawn.right, clear))
        lens.setZoom(1f + (OPTICAL_ZOOM - 1f) * strength, localRect.exactCenterX(), localRect.exactCenterY())
        node.setRenderEffect(lens.effect())
        // Clip output to shadow reach (20 dp sides, 13 dp top, 27 dp bottom + 1 dp AA margin) while keeping the full
        // 32 dp pad input intact for outward rim refraction.
        val sideClip = ceil(21f * density).toInt()
        val topClip = ceil(14f * density).toInt()
        val bottomClip = ceil(28f * density).toInt()
        canvas.withTranslation(left.toFloat(), top.toFloat()) {
            clipRect(
                (localRect.left - sideClip).coerceAtLeast(0),
                (localRect.top - topClip).coerceAtLeast(0),
                (localRect.right + sideClip).coerceAtMost(right - left),
                (localRect.bottom + bottomClip).coerceAtMost(bottom - top),
            )
            drawRenderNode(node)
        }
    }

    companion object {
        /** How close a stopped finger must be to a slot's middle, as a share of the slots' spacing, for the lens to rest on it. */
        const val SNAP_REACH = 0.15f
        /** How far from its tab counts as there, the longest a flight may take, and the least a tap shows it lifted. */
        const val ARRIVED_DP = 8f
        const val MAX_FLIGHT_MS = 320L
        const val MIN_UP_MS = 120L
        const val MAX_STRETCH = 0.15f
        /** How far inside the bar's end the lens edge moves before its rim switches from shrinking the edge to refracting icons. */
        const val END_CLEAR_DP = 16f
        /** The lens is all glass by this much of its lift. */
        const val FORMED_BY = 0.5f
        private const val FULL_STRETCH_SPEED_DP = 800f
        private const val MIN_REBOUND = 0.04f
        private const val BRAKING = 0.35f
        private const val REBOUND = 0.7f
        private const val REBOUND_MS = 130L
        private const val SHADOW = 0.045f
        /** Highlight decay reach in dp and light/dark rim & contour weights, matched to the iOS 27 lifted tab lens. */
        private const val HIGHLIGHT_DP = 1.7f
        private const val RIM_SHARE_LIGHT = 0.65f
        private const val RIM_SHARE_DARK = 1.25f
        private const val LINE_SHARE_LIGHT = 0.72f
        private const val LINE_SHARE_DARK = 1.0f
        /** A clear ball, not a clear disc: it darkens towards its rim. */
        private const val INNER_SHADOW = 0.05f
        /**
         * How far past the flat middle the rim looks: a gentle outward shrink along the bar's outline without denting
         * the bar container itself.
         */
        private const val RIM_REACH = -0.32f
        private const val RING = 0.20f
        /** Optical magnification inside the lifted lens, on top of the glyph's own in-place zoom. */
        private const val OPTICAL_ZOOM = 1.08f
        /** How far in the round ends look at the rim: about 20 dp. */
        private const val SIDE_REACH = 0.5f
        private const val FLARE = 0f
        private const val DISPERSION = 0.09f
        private const val LANDED = 0.002f
        private const val PAD_DP = 32f
        /** Reaches a jump in about 240 ms and only just overshoots, as the iOS lens does. */
        private val FOLLOW = DesignMotion.SpringToken(400f, 0.86f)
        /** Halfway down in about 80 ms, as the iOS lens is. */
        private val RISE = DesignMotion.SpringToken(520f, 0.9f)
        private val JELLY = DesignMotion.SpringToken(500f, 0.7f)

        private val CENTER = object : FloatPropertyCompat<TabBarLens>("lensCenter") {
            override fun getValue(lens: TabBarLens) = lens.center
            override fun setValue(lens: TabBarLens, value: Float) = lens.setCenter(value)
        }
        private val LIFT = object : FloatPropertyCompat<TabBarLens>("lensLift") {
            override fun getValue(lens: TabBarLens) = lens.lift
            override fun setValue(lens: TabBarLens, value: Float) = lens.setLift(value)
        }
        private val STRETCH = object : FloatPropertyCompat<TabBarLens>("lensStretch") {
            override fun getValue(lens: TabBarLens) = lens.stretch
            override fun setValue(lens: TabBarLens, value: Float) = lens.setStretch(value)
        }
    }
}
