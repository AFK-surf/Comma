package surf.comma.android.ui.widget

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.RenderEffect
import android.graphics.RenderNode
import android.graphics.RuntimeShader
import android.graphics.Shader
import android.graphics.drawable.Drawable
import androidx.annotation.ColorInt
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.window.OnBackInvokedCallback
import android.window.OnBackInvokedDispatcher
import androidx.annotation.ColorRes
import androidx.core.graphics.withTranslation
import androidx.dynamicanimation.animation.FloatPropertyCompat
import surf.comma.android.R
import surf.comma.android.ui.theme.DesignMotion
import surf.comma.android.ui.theme.DesignSpring
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.exp
import kotlin.math.floor
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sign
import kotlin.math.sqrt

/**
 * The experimental glass material: what the iOS system glass does, drawn by our own shader. [BackdropBlurLayout]
 * records what lies under a piece of chrome, as it does to frost it; here that recording and blurred copies of it
 * go through [GlassSheet], which lays them over each other, tones them, bends them along the rim and lights the
 * edge as the system's regular glass does. [GlassLens] is the clear glass a selection lifts into.
 *
 * Its reach ends at the window and at what is drawn through a render node: a Dialog does not see the page under it
 * and nothing sees a SurfaceView's video. Those surfaces stay as they are. See docs/DESIGN.md §9.
 */
object LiquidGlass {
    /** The member's choice, loaded before the first screen binds; a change recreates the screens. */
    @Volatile var enabled = false

    /** How far two shapes of a group reach for each other: no further than the gap they keep at rest. */
    const val BLEND_DP = 8f
}

/**
 * The veil [share] of the way from [from] to [to]: over any page it gives the colour that far between what the two
 * give, where a plain blend of two veils of different strength passes through a colour neither would.
 */
@ColorInt internal fun mixVeil(@ColorInt from: Int, @ColorInt to: Int, share: Float): Int {
    val t = share.coerceIn(0f, 1f)
    val fromAlpha = Color.alpha(from) / 255f
    val toAlpha = Color.alpha(to) / 255f
    val alpha = fromAlpha + (toAlpha - fromAlpha) * t
    if (alpha <= 0f) return Color.TRANSPARENT
    fun channel(a: Int, b: Int) = ((a * fromAlpha + (b * toAlpha - a * fromAlpha) * t) / alpha).roundToInt().coerceIn(0, 255)
    return Color.argb((alpha * 255f).roundToInt(), channel(Color.red(from), Color.red(to)),
        channel(Color.green(from), Color.green(to)), channel(Color.blue(from), Color.blue(to)))
}

/** One glass shape in a [BackdropBlurLayout]'s coordinates. */
data class GlassShape(val bounds: Rect, val radius: Float)

/** The rectangle a glass node records: all of [shapes], and [padPx] round them. */
internal fun glassSource(shapes: List<GlassShape>, padPx: Int): Rect {
    val source = Rect(shapes.first().bounds)
    shapes.forEach { source.union(it.bounds) }
    source.inset(-padPx, -padPx)
    return source
}

/**
 * A selection lying in a glass, drawn out of the glass itself ([GlassSelection]): the system's is the glass under
 * it, blurred a little, through a colour matrix that darkens it in the light and sinks it nearly to black in the
 * dark, where a tint laid over the glass is neither. [bounds] are in the coordinates of the glass's shapes.
 */
data class GlassMark(val bounds: RectF, val radius: Float, val alpha: Float)

/**
 * What the system's regular glass does with a shape, by the shape's smaller side in dp. Every number is read off
 * the system's own layers or fitted on its pictures over known pages; [GlassSheet]'s shader holds the rest of them.
 */
internal object GlassOptics {
    /** The blurred copies are kept at one part in this many of the size, as the system keeps its own small. */
    const val CELL = 4
    /** The wide blur laid into every regular glass: what passes under it leaves its colour and loses its detail. */
    const val FILL_SIGMA_DP = 16f
    /** The blur at the middle of a glass that is all panel, and the share of it a panel has by its edge. */
    const val PANEL_SIGMA_DP = 6.8f
    const val PANEL_EDGE_SHARE = 0.706f
    /**
     * A panel takes in a little of the glow of its surroundings: a blur as wide as this share of its smaller side,
     * kept at one part in [GLOW_CELL] of the size.
     */
    const val GLOW_SIDE_SHARE = 0.35f
    const val GLOW_CELL = 8
    /** The least a panel a glass is before it keeps that glow: under it the glow is a level in a thousand. */
    const val GLOW_FROM = 0.1f
    /** What shows through a selection lying in a glass is blurred by this much, as the system's is. */
    const val MARK_SIGMA_DP = 2f
    /**
     * The outermost dp of a glass looks outward, where the rest of its rim looks inward: it shows the page from
     * outside the glass, blurred by this much and by nothing else.
     */
    const val EDGE_SIGMA_DP = 5f
    /** What reducing a picture to one part in [scale] and reading it back blurs it by, as a variance in px. */
    private fun spent(scale: Int): Float = (scale * scale - 1) / 12f + scale * scale / 6f

    /**
     * How far a glass has grown from a control into a panel, from 0 at 64 dp across to 1 at 160: the system blurs
     * what lies under a panel, tones it differently and casts a wider shadow from it.
     */
    fun panel(sideDp: Float): Float = ((sideDp - 64f) / 96f).coerceIn(0f, 1f)

    /**
     * How far past a shape whose smaller side is [sideDp] its glass holds the page, in dp, as the system's does:
     * what lies further does not reach its blurs, which repeat the edge of what they hold. Its shadow fits in it.
     */
    fun pad(sideDp: Float): Float = max(16f, 0.35f * sideDp)

    /**
     * The widths in dp of the two blurs kept for a glass that far a panel, the narrower first; null for a control,
     * which shows the page sharp under its wide blur. A panel's blur widens from its edge to its middle, and each
     * point mixes the two kept ones. The wider is 0 where the narrower is all the glass needs.
     */
    fun blurs(panel: Float, density: Float): Pair<Float, Float>? {
        if (panel <= 0f) return null
        val narrow = max(PANEL_SIGMA_DP * PANEL_EDGE_SHARE * panel, sqrt(spent(CELL)) / density)
        val wide = PANEL_SIGMA_DP * panel
        return narrow to (if (wide > narrow + 0.05f) wide else 0f)
    }

    /** The blur to give a copy kept at one part in [scale], in its own px, so that read back it is [sigmaPx] wide. */
    fun cellSigma(sigmaPx: Float, scale: Int = CELL): Float = sqrt(max(sigmaPx * sigmaPx - spent(scale), 0f)) / scale

    /** The radius a platform blur takes for a Gaussian [sigmaPx] wide. */
    fun blurRadius(sigmaPx: Float): Float = ((sigmaPx - 0.5f) / 0.57735f).coerceAtLeast(0f)
}

/**
 * What a glass node shows its shader: the page at half its size, and beside/under it blurred copies of it, kept
 * small so every cell packs inside the source rectangle itself with no extra height or 2× upscale blit. Each copy
 * is a node of its own with its blur, so only that small picture is blurred.
 */
internal class GlassLayers(private val density: Float) {
    /** The page at half its size, drawn once into a layer. */
    private val half = RenderNode("glass-half").apply { setUseCompositingLayer(true, null) }
    private val fill = RenderNode("glass-fill")
    private val low = RenderNode("glass-low")
    private val high = RenderNode("glass-high")
    private val glow = RenderNode("glass-glow")
    private val edge = RenderNode("glass-edge")
    /** Last blur radius applied to each copy node, so morph frames skip recreating unchanged RenderEffects. */
    private val blurRadii = FloatArray(5) { Float.NaN }
    /** Last recorded dimensions of each copy node, so unchanged copies skip beginRecording/endRecording. */
    private val copyRecordedW = IntArray(5)
    private val copyRecordedH = IntArray(5)
    /** Where each copy lies in the node, in px: left, top, width, height. A width of 0 is no copy. */
    val halfCell = FloatArray(4)
    val fillCell = FloatArray(4)
    val lowCell = FloatArray(4)
    val highCell = FloatArray(4)
    val glowCell = FloatArray(4)
    val edgeCell = FloatArray(4)
    /** Required node bounds to contain both the output picture and every active copy cell. */
    var nodeWidth = 0
        private set
    var nodeHeight = 0
        private set
    /** Unused bottom-right pixel coordinate for the 1×1 HWUI damage-propagation anchor. */
    private var anchorX = 0
    private var anchorY = 0
    /** The widths of the two kept blurs in dp, 0 while there are none. */
    var lowSigma = 0f
        private set
    var highSigma = 0f
        private set

    /**
     * Packs the half-size source and its blurred copies inside [width] by [height] px (falling back to a slightly
     * larger node only for tiny synthetic shapes), for a glass [panel] far a panel whose smaller side is [sideDp].
     * Returns [nodeHeight].
     */
    fun layout(width: Int, height: Int, panel: Float, sideDp: Float): Int {
        // Align the half-size source to the coarsest blur cell (8 px) so every reduced copy is covered to its last
        // pixel and never blurs a transparent edge back into the bottom or right of a morphing panel.
        val alignedWidth = ((width + GlassOptics.GLOW_CELL - 1) / GlassOptics.GLOW_CELL) * GlassOptics.GLOW_CELL
        val alignedHeight = ((height + GlassOptics.GLOW_CELL - 1) / GlassOptics.GLOW_CELL) * GlassOptics.GLOW_CELL
        val halfWidth = alignedWidth / 2
        val halfHeight = alignedHeight / 2
        val cellWidth = alignedWidth / GlassOptics.CELL
        val cellHeight = alignedHeight / GlassOptics.CELL
        half.setPosition(0, 0, halfWidth, halfHeight)
        halfCell[0] = 0f
        halfCell[1] = 0f
        halfCell[2] = halfWidth.toFloat()
        halfCell[3] = halfHeight.toFloat()

        // Pack fill and edge beside half (top-right quadrant), and panel-only blurs (low, high, glow) below.
        // Because half is W/2 x H/2 and each blur cell is W/4 x H/4 (glow W/8 x H/8), all 6 fit within W x H.
        val rightCol = halfWidth + GAP
        place(fill, 0, fillCell, rightCol, 0, cellWidth, cellHeight, GlassOptics.FILL_SIGMA_DP, GlassOptics.CELL)
        val edgeTop = cellHeight + GAP
        place(edge, 4, edgeCell, rightCol, edgeTop, cellWidth, cellHeight, GlassOptics.EDGE_SIGMA_DP, GlassOptics.CELL)

        var cellsMaxRight = rightCol + cellWidth
        var cellsMaxBottom = max(halfHeight, edgeTop + cellHeight)

        val blurs = GlassOptics.blurs(panel, density)
        lowSigma = blurs?.first ?: 0f
        highSigma = blurs?.second ?: 0f
        val row1Top = max(halfHeight, edgeTop + cellHeight) + GAP
        if (blurs == null) {
            lowCell.fill(0f)
        } else {
            place(low, 1, lowCell, 0, row1Top, cellWidth, cellHeight, blurs.first, GlassOptics.CELL)
            cellsMaxRight = max(cellsMaxRight, cellWidth)
            cellsMaxBottom = max(cellsMaxBottom, row1Top + cellHeight)
        }
        if (highSigma <= 0f) {
            highCell.fill(0f)
        } else {
            val highLeft = cellWidth + GAP
            place(high, 2, highCell, highLeft, row1Top, cellWidth, cellHeight, highSigma, GlassOptics.CELL)
            cellsMaxRight = max(cellsMaxRight, highLeft + cellWidth)
            cellsMaxBottom = max(cellsMaxBottom, row1Top + cellHeight)
        }
        if (panel < GlassOptics.GLOW_FROM) {
            glowCell.fill(0f)
        } else {
            val glowLeft = (cellWidth + GAP) * 2
            val glowWidth = alignedWidth / GlassOptics.GLOW_CELL
            val glowHeight = alignedHeight / GlassOptics.GLOW_CELL
            place(glow, 3, glowCell, glowLeft, row1Top, glowWidth, glowHeight, GlassOptics.GLOW_SIDE_SHARE * sideDp, GlassOptics.GLOW_CELL)
            cellsMaxRight = max(cellsMaxRight, glowLeft + glowWidth)
            cellsMaxBottom = max(cellsMaxBottom, row1Top + glowHeight)
        }
        // Keep the 1×1 damage-propagation anchor at (width - 1, height - 1) strictly clear of every sampled cell.
        anchorX = max(width - 1, cellsMaxRight + 1)
        anchorY = max(height - 1, cellsMaxBottom + 1)
        nodeWidth = max(max(width, cellsMaxRight), anchorX + 1)
        nodeHeight = max(max(height, cellsMaxBottom), anchorY + 1)
        return nodeHeight
    }

    private fun place(node: RenderNode, slot: Int, cell: FloatArray, left: Int, top: Int, width: Int, height: Int, sigmaDp: Float, scale: Int) {
        node.setPosition(left, top, left + width, top + height)
        cell[0] = left.toFloat()
        cell[1] = top.toFloat()
        cell[2] = width.toFloat()
        cell[3] = height.toFloat()
        val radius = GlassOptics.blurRadius(GlassOptics.cellSigma(sigmaDp * density, scale))
        val effective = if (radius > 0.05f) radius else 0f
        if (blurRadii[slot] != effective) {
            blurRadii[slot] = effective
            // Clamp, not decal: the copy's edge must not blur into transparency.
            node.setRenderEffect(if (effective > 0f) RenderEffect.createBlurEffect(effective, effective, Shader.TileMode.CLAMP) else null)
        }
    }

    /**
     * Records the half-size page and its blurred copies into [recording], the node's own. [draw] draws the page
     * from the node's origin. When [reRecordHalf] is false and [half] already has a display list, reuses [half]
     * directly (e.g. while a morph only updates panel blur sigmas over an unchanged source rectangle).
     */
    fun record(recording: Canvas, width: Int, height: Int, reRecordHalf: Boolean = true, draw: (Canvas) -> Unit) {
        val halfUpdated = reRecordHalf || !half.hasDisplayList()
        if (halfUpdated) {
            val canvas = half.beginRecording()
            try {
                canvas.scale(0.5f, 0.5f)
                draw(canvas)
            } finally { half.endRecording() }
        }
        val halfW = halfCell[2]
        val halfH = halfCell[3]
        if (halfW > 0f && halfH > 0f) {
            // Android HWUI promotes every RenderNode with a RenderEffect (such as GlassSelection) to a persistent
            // RenderLayer and updates it only inside the damage rect propagated from child RenderNodes, without
            // expanding for RuntimeShader sampling. Scaling half into 1×1 at (0, 0) (overwritten immediately by
            // half) and at the unused corner (anchorX, anchorY) ensures any change anywhere in half propagates
            // full [0..width, 0..height] damage to parent RenderLayers and partial-update window passes.
            recording.save()
            recording.scale(1f / halfW, 1f / halfH)
            recording.drawRenderNode(half)
            recording.restore()
        }
        recording.drawRenderNode(half)
        copy(fill, 0, fillCell, GlassOptics.CELL, halfUpdated, recording)
        copy(low, 1, lowCell, GlassOptics.CELL, halfUpdated, recording)
        copy(high, 2, highCell, GlassOptics.CELL, halfUpdated, recording)
        copy(glow, 3, glowCell, GlassOptics.GLOW_CELL, halfUpdated, recording)
        copy(edge, 4, edgeCell, GlassOptics.CELL, halfUpdated, recording)
        if (halfW > 0f && halfH > 0f) {
            recording.save()
            recording.translate(anchorX.toFloat(), anchorY.toFloat())
            recording.scale(1f / halfW, 1f / halfH)
            recording.drawRenderNode(half)
            recording.restore()
        }
    }

    private fun copy(node: RenderNode, slot: Int, cell: FloatArray, scale: Int, force: Boolean, recording: Canvas) {
        val w = cell[2].toInt()
        val h = cell[3].toInt()
        if (w <= 0 || h <= 0) return
        if (force || !node.hasDisplayList() || copyRecordedW[slot] != w || copyRecordedH[slot] != h) {
            val canvas = node.beginRecording()
            try {
                canvas.scale(2f / scale, 2f / scale)
                canvas.drawRenderNode(half)
            } finally { node.endRecording() }
            copyRecordedW[slot] = w
            copyRecordedH[slot] = h
        }
        recording.drawRenderNode(node)
    }

    private companion object {
        /** Between the copies, so one is not read into its neighbour. */
        const val GAP = 4
    }
}

/**
 * Partition plan for rendering a large blurred panel: the smooth outer shadow and blurred panel interior run at
 * 0.5x resolution (1/4 shader pixels), while the narrow crisp rim strips and any secondary shape run at 1:1.
 */
internal class GlassPanelSplit {
    var active = false
    val fullClip = Rect()
    val halfClip = Rect()
    val strips = Array(5) { Rect() }
    var stripCount = 0
}

/**
 * The system's regular glass for one node, as a shader with its look. Every change to it takes a new [effect]: a
 * [RenderEffect] keeps the uniforms it was made with. Shapes are given in the node's own coordinates.
 *
 * The node holds what lies under the glass, sharp, and under that [GlassLayers]' blurred copies. With no copies the
 * glass lies on a plain surface and tones that.
 */
internal class GlassSheet(context: Context, private val shadow: Boolean = true) {
    private val density = context.resources.displayMetrics.density
    private val night = context.resources.configuration.isNightModeActive
    /** Specialized RuntimeShader cache keyed by (dualMode[0..2] * 8 + panel*4 + hasLayers*2 + pressed). */
    private val shaders = arrayOfNulls<RuntimeShader>(24)
    /** Solid-backdrop direct shaders (pressed=false, pressed=true) for GlassSurface: zero texture fetches. */
    private val solidShaders = arrayOfNulls<RuntimeShader>(2)
    private val faceScratch = FloatArray(3)

    // Current shape & material state, pushed cleanly whenever the active specialized shader runs.
    private var hasB = false
    private var blendPx = 0f
    private var aL = 0f; private var aT = 0f; private var aR = 0f; private var aB = 0f; private var aRad = 0f; private var aSide = 0f
    private var bL = 0f; private var bT = 0f; private var bR = 0f; private var bB = 0f; private var bRad = 0f; private var bSide = 0f
    private var srcW = 0; private var srcH = 0
    private var hasLayers = false
    private var hasPanel = false
    private var hasHigh = false
    private var hasGlow = false
    private var hasEdge = false
    private val halfCell = FloatArray(4)
    private val fillCell = FloatArray(4)
    private val lowCell = FloatArray(4)
    private val highCell = FloatArray(4)
    private val glowCell = FloatArray(4)
    private val edgeCell = FloatArray(4)
    private var lowSigma = 0f
    private var highSigma = 0f
    @ColorInt private var tintColor = Color.TRANSPARENT
    private var pressVeil = 0f
    private var pressAmount = 0f
    private var touchX = 0f
    private var touchY = 0f
    private var glowRadius = GLOW_RADIUS_DP * density
    private var glowAmount = GLOW_AMOUNT
    private var pressDim = 0f
    private var arcAmount = 0f
    private val lineWidth = LINE_WIDTH_DP * density

    /**
     * Makes a press a light that follows the finger. The surface whitens, as on iOS. Page white is as bright as the glass
     * can go, so the light shows along the outline, against a rim that sinks a little away from the finger. With [whole]
     * false only the glass near the finger answers, for a group where the finger is on one member.
     */
    fun followFinger(context: Context, whole: Boolean = true) {
        val isNight = context.resources.configuration.isNightModeActive
        glowRadius = FINGER_GLOW_DP * density
        glowAmount = if (isNight) FINGER_LIGHT_NIGHT else 1f
        pressDim = if (isNight || !whole) 0f else FINGER_DIM
        if (!isNight && whole) pressVeil = FINGER_VEIL
        arcAmount = if (isNight) FINGER_ARC_NIGHT else 1f
    }

    /** Colours the glass: a solid colour for a tinted control, clear for plain glass. */
    fun setTint(@ColorInt color: Int) {
        tintColor = color
    }

    /** How much whiter the whole glass goes under a press, as the iOS tab bar does while its indicator is lifted. */
    fun setPressVeil(amount: Float) {
        pressVeil = amount
    }

    /** At most two shapes: a pair the shader melts together across [blendPx]. Each is toned by its own size. */
    fun setShapes(first: GlassShape, second: GlassShape?, originX: Int, originY: Int, blendPx: Float) {
        aL = (first.bounds.left - originX).toFloat()
        aT = (first.bounds.top - originY).toFloat()
        aR = (first.bounds.right - originX).toFloat()
        aB = (first.bounds.bottom - originY).toFloat()
        aRad = first.radius
        aSide = min(first.bounds.width(), first.bounds.height()) / density
        hasB = second != null
        this.blendPx = if (second == null) 0f else blendPx
        val b = second ?: first
        bL = (b.bounds.left - originX).toFloat()
        bT = (b.bounds.top - originY).toFloat()
        bR = (b.bounds.right - originX).toFloat()
        bB = (b.bounds.bottom - originY).toFloat()
        bRad = b.radius
        bSide = min(b.bounds.width(), b.bounds.height()) / density
    }

    /** The node's picture is [width] by [height] px, with [layers]' packed half-size and blur copies, or none on a plain surface. */
    fun setLayers(width: Int, height: Int, layers: GlassLayers?) {
        srcW = width
        srcH = height
        hasLayers = layers != null
        if (layers != null) {
            layers.halfCell.copyInto(halfCell)
            layers.fillCell.copyInto(fillCell)
            layers.lowCell.copyInto(lowCell)
            layers.highCell.copyInto(highCell)
            layers.glowCell.copyInto(glowCell)
            layers.edgeCell.copyInto(edgeCell)
            lowSigma = layers.lowSigma
            highSigma = layers.highSigma
            hasPanel = lowCell[2] > 0f || glowCell[2] > 0f
            hasHigh = highCell[2] > 0f
            hasGlow = glowCell[2] > 0f
            hasEdge = edgeCell[2] > 0f
        } else {
            halfCell.fill(0f)
            fillCell.fill(0f)
            lowCell.fill(0f)
            highCell.fill(0f)
            glowCell.fill(0f)
            edgeCell.fill(0f)
            lowSigma = 0f
            highSigma = 0f
            hasPanel = false
            hasHigh = false
            hasGlow = false
            hasEdge = false
        }
    }

    /** [amount] from 0 to 1 of a press at ([x], [y]). */
    fun setPress(amount: Float, x: Float, y: Float) {
        pressAmount = amount
        touchX = x
        touchY = y
    }

    /** Shadow cutoff distance in dp beyond which shadow alpha is strictly < 0.12/255 levels. */
    private fun shadowReachDp(panelT: Float): Float {
        if (!shadow) return 0f
        val sig = 4f + 20f * panelT
        return (1.9f + 0.9f * panelT) * sig
    }

    /**
     * Tight output clip inside [0..srcW, 0..srcH] containing every visible glass, rim-line and shadow pixel
     * (beyond this rect the shader output is strictly < 0.12/255 alpha). Clipping the canvas to this rect lets
     * Skia skip shading empty padding while preserving the full RenderNode input for blurs and refraction.
     */
    fun outputClip(out: Rect) {
        fun addShape(l: Float, t: Float, r: Float, b: Float, sideDp: Float, first: Boolean) {
            val panelT = ((sideDp - 64f) / 96f).coerceIn(0f, 1f)
            val reach = shadowReachDp(panelT)
            val leftPad = max(2f, reach) * density
            val rightPad = max(2f, reach) * density
            val topPad = max(2f, reach - 8f) * density
            val bottomPad = max(2f, reach + 8f) * density
            val rl = floor(l - leftPad).toInt()
            val rt = floor(t - topPad).toInt()
            val rr = ceil(r + rightPad).toInt()
            val rb = ceil(b + bottomPad).toInt()
            if (first) out.set(rl, rt, rr, rb) else out.union(rl, rt, rr, rb)
        }
        addShape(aL, aT, aR, aB, aSide, first = true)
        if (hasB) addShape(bL, bT, bR, bB, bSide, first = false)
        if (srcW > 0 && srcH > 0) {
            if (!out.intersect(0, 0, srcW, srcH)) out.set(0, 0, srcW, srcH)
        }
    }

    /**
     * Computes a 0.5x-interior/shadow + 1:1-rim partition for large unpressed panels where the entire interior
     * uses 1/4-res blurred cells (zero sharp() contribution) and the exterior is a smooth Gaussian shadow.
     */
    fun computePanelSplit(out: GlassPanelSplit) {
        out.active = false
        out.stripCount = 0
        if (!hasLayers || pressAmount > 0f || blendPx > 0f || aSide < 120f || srcW <= 0 || srcH <= 0) return
        val outerRim = evenCeil(3f * density)
        val innerRim = evenCeil(0.30f * aRad + 10f * density)
        val inL = evenCeil(aL + innerRim)
        val inT = evenCeil(aT + innerRim)
        val inR = evenFloor(aR - innerRim)
        val inB = evenFloor(aB - innerRim)
        if (inR - inL < 96 || inB - inT < 96) return

        val aoL = evenFloor(aL - outerRim).coerceIn(0, srcW)
        val aoT = evenFloor(aT - outerRim).coerceIn(0, srcH)
        val aoR = evenCeil(aR + outerRim).coerceIn(0, srcW)
        val aoB = evenCeil(aB + outerRim).coerceIn(0, srcH)

        var boL = 0; var boT = 0; var boR = 0; var boB = 0
        if (hasB) {
            boL = evenFloor(bL - outerRim).coerceIn(0, srcW)
            boT = evenFloor(bT - outerRim).coerceIn(0, srcH)
            boR = evenCeil(bR + outerRim).coerceIn(0, srcW)
            boB = evenCeil(bB + outerRim).coerceIn(0, srcH)
            if (boL < inR && boR > inL && boT < inB && boB > inT) return
        }

        outputClip(out.fullClip)
        val fullArea = out.fullClip.width().toLong() * out.fullClip.height().toLong()
        if (fullArea <= 0L) return

        val halfW = (srcW + 1) / 2
        val halfH = (srcH + 1) / 2
        // Expand halfClip by 1 half-res texel so bilinear upscaling at fullClip boundaries never reads transparent edge.
        out.halfClip.set(
            (out.fullClip.left / 2 - 1).coerceAtLeast(0),
            (out.fullClip.top / 2 - 1).coerceAtLeast(0),
            ((out.fullClip.right + 1) / 2 + 1).coerceAtMost(halfW),
            ((out.fullClip.bottom + 1) / 2 + 1).coerceAtMost(halfH),
        )

        var n = 0
        fun addStrip(l: Int, t: Int, r: Int, b: Int) {
            if (r > l && b > t) {
                val rect = out.strips[n++]
                rect.set(l, t, r, b)
                if (!rect.intersect(out.fullClip)) n--
            }
        }
        addStrip(aoL, aoT, aoR, inT)
        addStrip(aoL, inB, aoR, aoB)
        addStrip(aoL, inT, inL, inB)
        addStrip(inR, inT, aoR, inB)
        if (hasB) addStrip(boL, boT, boR, boB)

        var stripArea = 0L
        for (i in 0 until n) {
            val s = out.strips[i]
            stripArea += s.width().toLong() * s.height().toLong()
        }
        val halfArea = out.halfClip.width().toLong() * out.halfClip.height().toLong()
        if (halfArea + stripArea >= fullArea * 3 / 4) return

        out.stripCount = n
        out.active = true
    }

    private fun evenCeil(v: Float): Int = ((ceil(v).toInt() + 1) and -2)
    private fun evenFloor(v: Float): Int = (floor(v).toInt() and -2)

    fun effect(): RenderEffect = buildEffect(coordScale = 1f)

    /** Half-resolution pass for [GlassPanelSplit]: evaluates fragCoord * 2.0 against the full 1:1 atlas. */
    fun halfEffect(): RenderEffect = buildEffect(coordScale = 2f)

    private fun buildEffect(coordScale: Float): RenderEffect {
        val pressed = pressAmount > 0f
        val panelVariant = hasPanel || aSide > 64f || (hasB && bSide > 64f)
        val dualMode = if (!hasB) 0 else if (blendPx > 0f) 2 else 1
        val key = dualMode * 8 + (if (panelVariant) 4 else 0) + (if (hasLayers) 2 else 0) + (if (pressed) 1 else 0)
        val shader = shaders[key] ?: RuntimeShader(shaderSource(night, dualMode, panelVariant, hasLayers, pressed)).also {
            shaders[key] = it
        }
        pushUniforms(shader, dualMode, panelVariant, hasLayers, pressed, coordScale)
        return RenderEffect.createRuntimeShaderEffect(shader, "content")
    }

    /**
     * Direct Paint shader for a single shape over a solid [backdropColor] ([GlassSurface]): precomputes the toned
     * face + tint + press veil on CPU and draws straight to the Canvas with zero texture fetches or RenderEffect.
     */
    fun solidShader(@ColorInt backdropColor: Int): RuntimeShader {
        val pressed = pressAmount > 0f
        val key = if (pressed) 1 else 0
        val shader = solidShaders[key] ?: RuntimeShader(solidShaderSource(night, pressed)).also {
            solidShaders[key] = it
        }
        val invD = 1f / density
        shader.setFloatUniform("invDensity", invD)
        shader.setFloatUniform("outsideLimit", max(1f, 0.85f * density))
        shader.setFloatUniform("dropShift", 8f * density)
        shader.setFloatUniform("source", srcW.toFloat(), srcH.toFloat())

        val aCx = (aL + aR) * 0.5f
        val aCy = (aT + aB) * 0.5f
        val aHx = (aR - aL) * 0.5f
        val aHy = (aB - aT) * 0.5f
        val aRClamped = max(aRad, 0.001f)
        shader.setFloatUniform("centerA", aCx, aCy)
        shader.setFloatUniform("innerA", aHx - aRad, aHy - aRad)
        shader.setFloatUniform("radA", aRad, 1f / aRClamped, -0.43f * aRClamped)
        shader.setFloatUniform("roomA", ((aHx - aRad) / (0.45f * aRClamped)).coerceIn(0f, 1f),
            ((aHy - aRad) / (0.45f * aRClamped)).coerceIn(0f, 1f))
        val tA = ((aSide - 64f) / 96f).coerceIn(0f, 1f)
        val t2A = ((aSide - 64f) / 40f).coerceIn(0f, 1f)
        val sigA = 4f + 20f * tA
        val shScaleA = if (shadow) 0.3f * (0.04f + (if (night) 0.56f else 0.36f) * tA) else 0f
        shader.setFloatUniform("shadowA", shScaleA, 1f / sigA, shadowReachDp(tA))

        val pr = Color.red(backdropColor) / 255f
        val pg = Color.green(backdropColor) / 255f
        val pb = Color.blue(backdropColor) / 255f
        computeFace(pr, pg, pb, tA, t2A, faceScratch)
        val tintA = Color.alpha(tintColor) / 255f
        if (tintA > 0f) {
            val tr = Color.red(tintColor) / 255f
            val tg = Color.green(tintColor) / 255f
            val tb = Color.blue(tintColor) / 255f
            faceScratch[0] += (tr - faceScratch[0]) * tintA
            faceScratch[1] += (tg - faceScratch[1]) * tintA
            faceScratch[2] += (tb - faceScratch[2]) * tintA
        }
        if (pressed && pressVeil > 0f) {
            val pv = pressVeil * pressAmount
            faceScratch[0] += (1f - faceScratch[0]) * pv
            faceScratch[1] += (1f - faceScratch[1]) * pv
            faceScratch[2] += (1f - faceScratch[2]) * pv
        }
        shader.setFloatUniform("solidBase", faceScratch[0], faceScratch[1], faceScratch[2])
        shader.setFloatUniform("solidPage", pr, pg, pb)
        val pageLuma = pr * 0.2126f + pg * 0.7152f + pb * 0.0722f
        val ringScale = if (night) 0.65f * (1f - 1.15f * (pageLuma - 0.55f)).coerceIn(0f, 1f) else 0.65f
        shader.setFloatUniform("solidRing", pr * ringScale, pg * ringScale, pb * ringScale)

        if (pressed) {
            shader.setFloatUniform("press", pressAmount)
            shader.setFloatUniform("touch", touchX, touchY)
            shader.setFloatUniform("invGlow", 1f / max(glowRadius, 0.001f))
            shader.setFloatUniform("glowAmount", glowAmount)
            shader.setFloatUniform("pressDim", pressDim)
            shader.setFloatUniform("arcAmount", arcAmount)
            shader.setFloatUniform("lineWidth", lineWidth)
        }
        return shader
    }

    private fun computeFace(r: Float, g: Float, b: Float, t: Float, t2: Float, out: FloatArray) {
        val luma = r * 0.2126f + g * 0.7152f + b * 0.0722f
        val cr = r - luma
        val cg = g - luma
        val cb = b - luma
        val grey: Float
        val gain: Float
        if (!night) {
            grey = 0.5205f + 0.0134f * t + luma * (0.5014f + 0.0352f * t + luma * (-0.0278f + 0.0555f * t - (0.0014f + 0.0994f * t) * luma))
            gain = 0.9595f + 0.0148f * t + luma * (-0.0448f + 0.0059f * t + (0.0030f + 0.1151f * t) * luma)
        } else {
            val ease = 0.4f + 0.25f * t2
            val sink = (1f - luma * 1.4492754f).coerceIn(0f, 1f)
            grey = 0.1247f + luma * (1f - ease * luma - 0.16f * t * sink * sink)
            gain = (1.2942f - 0.086f * t) * (1f + luma * (-0.279f - 0.2f * t2 + 0.22f * t - (0.047f + 0.06f * t2 + 0.18f * t) * luma))
        }
        out[0] = (grey + cr * gain).coerceIn(0f, 1f)
        out[1] = (grey + cg * gain).coerceIn(0f, 1f)
        out[2] = (grey + cb * gain).coerceIn(0f, 1f)
    }

    private fun pushUniforms(shader: RuntimeShader, dualMode: Int, panel: Boolean, layered: Boolean, pressed: Boolean, coordScale: Float) {
        val invD = 1f / density
        val maxSrcX = max(0.5f, srcW - 0.5f)
        val maxSrcY = max(0.5f, srcH - 0.5f)
        shader.setFloatUniform("coordScale", coordScale)
        shader.setFloatUniform("density", density)
        shader.setFloatUniform("invDensity", invD)
        shader.setFloatUniform("outsideLimit", max(1f, 0.85f * density))
        shader.setFloatUniform("dropShift", 8f * density)
        shader.setFloatUniform("sourceLimit", srcW.toFloat() + coordScale - 1f, srcH.toFloat() + coordScale - 1f)
        shader.setFloatUniform("maxSource", maxSrcX, maxSrcY)
        shader.setColorUniform("tint", tintColor)

        // Precomputed shape A geometry & shadow constants
        val aCx = (aL + aR) * 0.5f
        val aCy = (aT + aB) * 0.5f
        val aHx = (aR - aL) * 0.5f
        val aHy = (aB - aT) * 0.5f
        val aRClamped = max(aRad, 0.001f)
        shader.setFloatUniform("centerA", aCx, aCy)
        shader.setFloatUniform("innerA", aHx - aRad, aHy - aRad)
        shader.setFloatUniform("radA", aRad, 1f / aRClamped, -0.43f * aRClamped)
        shader.setFloatUniform("roomA", ((aHx - aRad) / (0.45f * aRClamped)).coerceIn(0f, 1f),
            ((aHy - aRad) / (0.45f * aRClamped)).coerceIn(0f, 1f))
        shader.setFloatUniform("sideA", aSide)
        val tA = ((aSide - 64f) / 96f).coerceIn(0f, 1f)
        val sigA = 4f + 20f * tA
        val shScaleA = if (shadow) 0.3f * (0.04f + (if (night) 0.56f else 0.36f) * tA) else 0f
        shader.setFloatUniform("shadowA", shScaleA, 1f / sigA, shadowReachDp(tA))

        if (dualMode > 0) {
            val bCx = (bL + bR) * 0.5f
            val bCy = (bT + bB) * 0.5f
            val bHx = (bR - bL) * 0.5f
            val bHy = (bB - bT) * 0.5f
            val bRClamped = max(bRad, 0.001f)
            shader.setFloatUniform("centerB", bCx, bCy)
            shader.setFloatUniform("innerB", bHx - bRad, bHy - bRad)
            shader.setFloatUniform("radB", bRad, 1f / bRClamped, -0.43f * bRClamped)
            shader.setFloatUniform("roomB", ((bHx - bRad) / (0.45f * bRClamped)).coerceIn(0f, 1f),
                ((bHy - bRad) / (0.45f * bRClamped)).coerceIn(0f, 1f))
            shader.setFloatUniform("sideB", bSide)
            if (dualMode == 2) {
                shader.setFloatUniform("blend", blendPx)
                shader.setFloatUniform("invBlend", 1f / blendPx)
            }
            val tB = ((bSide - 64f) / 96f).coerceIn(0f, 1f)
            val sigB = 4f + 20f * tB
            val shScaleB = if (shadow) 0.3f * (0.04f + (if (night) 0.56f else 0.36f) * tB) else 0f
            shader.setFloatUniform("shadowB", shScaleB, 1f / sigB, shadowReachDp(tB))
        }

        if (layered) {
            val halfMaxX = max(0.5f, halfCell[2] - 0.5f)
            val halfMaxY = max(0.5f, halfCell[3] - 0.5f)
            shader.setFloatUniform("halfClamp", min(maxSrcX * 0.5f, halfMaxX), min(maxSrcY * 0.5f, halfMaxY))
            shader.setFloatUniform("fillOrigin", fillCell[0], fillCell[1])
            shader.setFloatUniform("fillMax", max(0.5f, fillCell[2] - 0.5f), max(0.5f, fillCell[3] - 0.5f))
            shader.setFloatUniform("hasEdge", if (hasEdge) 1f else 0f)
            shader.setFloatUniform("edgeOrigin", edgeCell[0], edgeCell[1])
            shader.setFloatUniform("edgeMax", max(0.5f, edgeCell[2] - 0.5f), max(0.5f, edgeCell[3] - 0.5f))
            if (panel) {
                shader.setFloatUniform("hasLow", if (lowCell[2] > 0f) 1f else 0f)
                shader.setFloatUniform("lowOrigin", lowCell[0], lowCell[1])
                shader.setFloatUniform("lowMax", max(0.5f, lowCell[2] - 0.5f), max(0.5f, lowCell[3] - 0.5f))
                shader.setFloatUniform("hasHigh", if (hasHigh) 1f else 0f)
                shader.setFloatUniform("highOrigin", highCell[0], highCell[1])
                shader.setFloatUniform("highMax", max(0.5f, highCell[2] - 0.5f), max(0.5f, highCell[3] - 0.5f))
                shader.setFloatUniform("hasGlow", if (hasGlow) 1f else 0f)
                shader.setFloatUniform("glowOrigin", glowCell[0], glowCell[1])
                shader.setFloatUniform("glowMax", max(0.5f, glowCell[2] - 0.5f), max(0.5f, glowCell[3] - 0.5f))
                val v1 = lowSigma * lowSigma
                val v2 = highSigma * highSigma
                shader.setFloatUniform("panelV", v1, 1f / max(v1, 0.0001f), 1f / max(v2 - v1, 0.0001f))
            }
        }

        if (pressed) {
            shader.setFloatUniform("press", pressAmount)
            shader.setFloatUniform("pressVeil", pressVeil)
            shader.setFloatUniform("touch", touchX, touchY)
            shader.setFloatUniform("invGlow", 1f / max(glowRadius, 0.001f))
            shader.setFloatUniform("glowAmount", glowAmount)
            shader.setFloatUniform("pressDim", pressDim)
            shader.setFloatUniform("arcAmount", arcAmount)
            shader.setFloatUniform("lineWidth", lineWidth)
        }
    }

    private companion object {
        const val LINE_WIDTH_DP = 0.7f
        const val GLOW_RADIUS_DP = 56f
        const val GLOW_AMOUNT = 0.22f
        const val FINGER_GLOW_DP = 30f
        const val FINGER_DIM = 0.08f
        const val FINGER_VEIL = 0.75f
        const val FINGER_LIGHT_NIGHT = 0.16f
        const val FINGER_ARC_NIGHT = 0.6f

        private val cachedSources = java.util.concurrent.ConcurrentHashMap<Int, String>()
        private val cachedSolidSources = java.util.concurrent.ConcurrentHashMap<Int, String>()

        private fun shaderSource(night: Boolean, dualMode: Int, panel: Boolean, layered: Boolean, pressed: Boolean): String {
            val key = dualMode * 16 + (if (night) 8 else 0) + (if (panel) 4 else 0) + (if (layered) 2 else 0) + (if (pressed) 1 else 0)
            return cachedSources.computeIfAbsent(key) { buildShader(night, dualMode, panel, layered, pressed) }
        }

        private fun solidShaderSource(night: Boolean, pressed: Boolean): String {
            val key = (if (night) 2 else 0) + (if (pressed) 1 else 0)
            return cachedSolidSources.computeIfAbsent(key) { buildSolidShader(night, pressed) }
        }

        private const val SHARED_MATH = """
            float roundedFast(float2 p, float2 center, float2 inner, float radius) {
                float2 q = abs(p - center) - inner;
                return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
            }

            float2 roundedGradQ(float2 rel, float2 q) {
                float2 s = float2(rel.x < 0.0 ? -1.0 : 1.0, rel.y < 0.0 ? -1.0 : 1.0);
                if (q.x > 0.0 && q.y > 0.0) {
                    float len = length(q);
                    return len > 0.0001 ? s * (q / len) : float2(0.0, -1.0);
                }
                float diff = q.x - q.y;
                if (abs(diff) < 1.0) {
                    float w = clamp(0.5 + 0.5 * diff, 0.0, 1.0);
                    float2 g = float2(s.x * w, s.y * (1.0 - w));
                    float gl = length(g);
                    return gl > 0.0001 ? g / gl : float2(0.0, -1.0);
                }
                return diff > 0.0 ? float2(s.x, 0.0) : float2(0.0, s.y);
            }

            float ease(float along) {
                float turn = cos(clamp((along - 0.1) * 0.94339623, -0.5, 0.5) * 3.14159265);
                return 0.017 * turn * turn;
            }

            float easedQ(float2 q, float3 rad, float2 room) {
                if (room.x <= 0.0 && room.y <= 0.0) return 0.0;
                if (q.x <= rad.z && q.y <= rad.z) return 0.0;
                float ex = 0.0;
                if (room.x > 0.0 && q.y > 0.0 && q.x > rad.z) {
                    float alongX = q.x > 0.0 ? atan(q.x, q.y) : q.x * rad.y;
                    if (alongX < 0.63) ex = room.x * ease(alongX);
                }
                float ey = 0.0;
                if (room.y > 0.0 && q.x > 0.0 && q.y > rad.z) {
                    float alongY = q.y > 0.0 ? atan(q.y, q.x) : q.y * rad.y;
                    if (alongY < 0.63) ey = room.y * ease(alongY);
                }
                return rad.x * (ex + ey);
            }

            // A&S 7.1.27 erfc approximation for 1 - Phi(x): max error 2.3e-4 (< 0.01/255 levels), zero exp().
            float tailPos(float z) {
                float az = z * 0.70710678;
                float d = 1.0 + az * (0.278393 + az * (0.230389 + az * (0.000972 + az * 0.078108)));
                float d2 = d * d;
                return 0.5 / (d2 * d2);
            }

            float oneMinusBelow(float x) {
                return x >= 0.0 ? tailPos(x) : 1.0 - tailPos(-x);
            }

            // Minimax rational fit of 0.06 * (Phi((x+2)/5) - Phi((x-2)/5)): max error 0.04/255 levels, zero exp().
            float innerShadowAmt(float x) {
                float u = x * x * 0.01;
                return 0.01865 / (1.0 + u * (1.787441 + u * (2.266635 + u * (1.059242 + u * 0.660798))));
            }

            // Fast u^1.3333 for u in [0, 1]: max weighted error 0.10/255 levels, zero pow().
            float pow43(float u) {
                float s = sqrt(u);
                return u * (0.122202 + s * (1.220128 + s * (-0.478813 + s * 0.136637)));
            }

            float3 vibrant(float3 c) {
                return float3(dot(c, float3(1.1202, -0.1894, -0.0190)), dot(c, float3(-0.0563, 0.9871, -0.0191)),
                    dot(c, float3(-0.0563, -0.1893, 1.1574))) + 0.1471;
            }
        """

        private fun buildSolidShader(night: Boolean, pressed: Boolean): String {
            val pressUniforms = if (pressed) """
                uniform float press;
                uniform float2 touch;
                uniform float invGlow;
                uniform float glowAmount;
                uniform float pressDim;
                uniform float arcAmount;
                uniform float lineWidth;
            """ else ""
            val aroundLine = if (night) {
                "float line = clamp((75.0 - turn) * 0.01818182, 0.0, 1.0) * clamp(1.12 + 1.344 * min(deep, 0.0), 0.0, 1.0);"
            } else {
                "float line = (0.35 + 0.65 * clamp((75.0 - turn) * 0.01818182, 0.0, 1.0)) * clamp(1.12 + 1.344 * min(deep, 0.0), 0.0, 1.0);"
            }
            val pressBlock = if (pressed) """
                float inside = -d;
                float away = length(p - touch) * invGlow;
                float light = exp(-away * away);
                color *= 1.0 - pressDim * press * (1.0 - light) * (1.0 - smoothstep(0.0, lineWidth * 10.0, inside));
                color = mix(color, float3(1.0), glowAmount * press * light);
                float arc = away * 0.52631579;
                color = mix(color, float3(1.0), arcAmount * press * exp(-arc * arc)
                    * (1.0 - smoothstep(lineWidth * 1.5, lineWidth * 5.0, inside)));
            """ else ""
            return """
                uniform float2 centerA;
                uniform float2 innerA;
                uniform float3 radA;
                uniform float2 roomA;
                uniform float3 shadowA;
                uniform float invDensity;
                uniform float outsideLimit;
                uniform float dropShift;
                uniform float2 source;
                uniform float3 solidBase;
                uniform float3 solidPage;
                uniform float3 solidRing;
                $pressUniforms

                $SHARED_MATH

                float outerShadow(float2 p) {
                    if (shadowA.x <= 0.0) return 0.0;
                    float dropA = roundedFast(p - float2(0.0, dropShift), centerA, innerA, radA.x) * invDensity;
                    return dropA < shadowA.z ? shadowA.x * oneMinusBelow(dropA * shadowA.y) : 0.0;
                }

                half4 main(float2 p) {
                    if (p.x >= source.x || p.y >= source.y) return half4(0.0);
                    float2 relA = p - centerA;
                    float2 qA = abs(relA) - innerA;
                    float dRaw = length(max(qA, float2(0.0))) + min(max(qA.x, qA.y), 0.0) - radA.x;
                    if (dRaw > outsideLimit) {
                        return half4(0.0, 0.0, 0.0, half(outerShadow(p)));
                    }

                    float d = dRaw + easedQ(qA, radA, roomA);
                    float deep = -d * invDensity;
                    float2 n = float2(0.0, -1.0);
                    float cover = 1.0;
                    if (deep < 8.7 || d > -1.5) {
                        n = roundedGradQ(relA, qA);
                        if (d > -1.5) cover = clamp(0.5 - d / (abs(n.x) + abs(n.y)), 0.0, 1.0);
                    }

                    half4 around = half4(0.0);
                    if (cover < 1.0) {
                        float shade = outerShadow(p);
                        float3 keep = float3(1.0 - shade);
                        if (deep > -0.85) {
                            float ny = abs(n.y);
                            float turn = 90.0 - sqrt(max(1.0 - ny, 0.0)) * (89.99613 + ny * (-12.15326 + ny * (4.25484 - ny * 1.07311)));
                            $aroundLine
                            keep *= 1.0 - line * (1.0 - solidRing);
                        }
                        float alpha = 1.0 - min(keep.r, min(keep.g, keep.b));
                        around = half4(half3(solidPage * (keep - 1.0 + alpha)), half(alpha));
                    }
                    if (cover <= 0.0) return around;

                    float3 color = solidBase;
                    if (deep < 21.0) {
                        float dropped = roundedFast(p - float2(0.0, dropShift), centerA, innerA, radA.x) * invDensity;
                        if (abs(dropped) < 13.0) color *= 1.0 - innerShadowAmt(dropped);
                    }
                    if (deep < 8.7) {
                        float facing = abs(n.y);
                        if (facing > 0.1736) {
                            float off = sqrt(max(1.0 - facing, 0.0)) * (89.99613 + facing * (-12.15326 + facing * (4.25484 - facing * 1.07311)));
                            float edge = 0.0;
                            if (off < 58.0) {
                                float far = 1.0 - deep * 0.11494253;
                                edge = 0.374 * pow43(1.0 - off * 0.01724138) * far * far;
                            }
                            if (deep < 1.24 && off < 80.0) {
                                edge += 1.45 * pow43(1.0 - off * 0.0125) * clamp(1.0 - deep * 0.8064516, 0.0, 1.0);
                            }
                            if (edge > 0.0) color = clamp(color + edge * (vibrant(color) - color), 0.0, 1.0);
                        }
                    }
                    $pressBlock
                    return around * half(1.0 - cover) + half4(half3(color * cover), half(cover));
                }
            """.trimIndent()
        }

        /**
         * Builds a specialized AGSL shader with compile-time constants for [night], [dualMode] (0=single,
         * 1=dual unblended, 2=dual blended), [panel], [layered] and [pressed], eliminating dead branches,
         * reusing SDF intermediates, and replacing expensive transcendentals with approximations <= 0.1/255 levels.
         */
        private fun buildShader(night: Boolean, dualMode: Int, panel: Boolean, layered: Boolean, pressed: Boolean): String {
            val dual = dualMode > 0
            val blended = dualMode == 2
            val dualUniforms = if (dual) """
                uniform float2 centerB;
                uniform float2 innerB;
                uniform float3 radB;
                uniform float2 roomB;
                uniform float sideB;
                ${if (blended) "uniform float blend;\nuniform float invBlend;" else ""}
                uniform float3 shadowB;
            """ else ""
            val layerUniforms = if (layered) """
                uniform float2 halfClamp;
                uniform float2 fillOrigin;
                uniform float2 fillMax;
                uniform float hasEdge;
                uniform float2 edgeOrigin;
                uniform float2 edgeMax;
            """ else ""
            val panelUniforms = if (layered && panel) """
                uniform float hasLow;
                uniform float2 lowOrigin;
                uniform float2 lowMax;
                uniform float hasHigh;
                uniform float2 highOrigin;
                uniform float2 highMax;
                uniform float hasGlow;
                uniform float2 glowOrigin;
                uniform float2 glowMax;
                uniform float3 panelV;
            """ else ""
            val pressUniforms = if (pressed) """
                uniform float press;
                uniform float pressVeil;
                uniform float2 touch;
                uniform float invGlow;
                uniform float glowAmount;
                uniform float pressDim;
                uniform float arcAmount;
                uniform float lineWidth;
            """ else ""

            val sharpFn = if (layered) """
                float3 sharp(float2 q) {
                    return content.eval(clamp(q * 0.5, float2(0.5), halfClamp)).rgb;
                }
                float3 sampleCell(float2 q, float2 origin, float2 cellMax, float invScale) {
                    return content.eval(origin + clamp(q * invScale, float2(0.5), cellMax)).rgb;
                }
            """ else """
                float3 sharp(float2 q) {
                    return content.eval(clamp(q, float2(0.5), maxSource)).rgb;
                }
            """

            val faceFn = when {
                !panel && !night -> """
                    float3 face(float3 c) {
                        float luma = dot(c, LUMA);
                        float3 chroma = c - luma;
                        float grey = 0.5205 + luma * (0.5014 + luma * (-0.0278 - 0.0014 * luma));
                        float gain = 0.9595 + luma * (-0.0448 + 0.0030 * luma);
                        return clamp(grey + chroma * gain, 0.0, 1.0);
                    }
                """
                !panel && night -> """
                    float3 face(float3 c) {
                        float luma = dot(c, LUMA);
                        float3 chroma = c - luma;
                        float grey = 0.1247 + luma * (1.0 - 0.4 * luma);
                        float gain = 1.2942 * (1.0 + luma * (-0.279 - 0.047 * luma));
                        return clamp(grey + chroma * gain, 0.0, 1.0);
                    }
                """
                panel && !night -> """
                    float3 face(float3 c, float t, float t2) {
                        float luma = dot(c, LUMA);
                        float3 chroma = c - luma;
                        float grey = 0.5205 + 0.0134 * t + luma * (0.5014 + 0.0352 * t + luma * (-0.0278 + 0.0555 * t - (0.0014 + 0.0994 * t) * luma));
                        float gain = 0.9595 + 0.0148 * t + luma * (-0.0448 + 0.0059 * t + (0.0030 + 0.1151 * t) * luma);
                        return clamp(grey + chroma * gain, 0.0, 1.0);
                    }
                """
                else -> """
                    float3 face(float3 c, float t, float t2) {
                        float luma = dot(c, LUMA);
                        float3 chroma = c - luma;
                        float ease = 0.4 + 0.25 * t2;
                        float sink = clamp(1.0 - luma * 1.4492754, 0.0, 1.0);
                        float grey = 0.1247 + luma * (1.0 - ease * luma - 0.16 * t * sink * sink);
                        float gain = (1.2942 - 0.086 * t) * (1.0 + luma * (-0.279 - 0.2 * t2 + 0.22 * t - (0.047 + 0.06 * t2 + 0.18 * t) * luma));
                        return clamp(grey + chroma * gain, 0.0, 1.0);
                    }
                """
            }

            val outerShadowBody = if (dual) """
                float shade = 0.0;
                if (shadowA.x > 0.0) {
                    float dropA = roundedFast(p - float2(0.0, dropShift), centerA, innerA, radA.x) * invDensity;
                    if (dropA < shadowA.z) shade = shadowA.x * oneMinusBelow(dropA * shadowA.y);
                }
                if (shadowB.x > 0.0) {
                    float dropB = roundedFast(p - float2(0.0, dropShift), centerB, innerB, radB.x) * invDensity;
                    if (dropB < shadowB.z) {
                        float shadeB = shadowB.x * oneMinusBelow(dropB * shadowB.y);
                        shade = 1.0 - (1.0 - shade) * (1.0 - shadeB);
                    }
                }
                return shade;
            """ else """
                if (shadowA.x <= 0.0) return 0.0;
                float dropA = roundedFast(p - float2(0.0, dropShift), centerA, innerA, radA.x) * invDensity;
                return dropA < shadowA.z ? shadowA.x * oneMinusBelow(dropA * shadowA.y) : 0.0;
            """

            val rawSdfBlock = when (dualMode) {
                0 -> """
                    float2 relA = p - centerA;
                    float2 qA = abs(relA) - innerA;
                    float aRaw = length(max(qA, float2(0.0))) + min(max(qA.x, qA.y), 0.0) - radA.x;
                    float dRaw = aRaw;
                """
                1 -> """
                    float2 relA = p - centerA;
                    float2 qA = abs(relA) - innerA;
                    float aRaw = length(max(qA, float2(0.0))) + min(max(qA.x, qA.y), 0.0) - radA.x;
                    float2 relB = p - centerB;
                    float2 qB = abs(relB) - innerB;
                    float bRaw = length(max(qB, float2(0.0))) + min(max(qB.x, qB.y), 0.0) - radB.x;
                    float dRaw = min(aRaw, bRaw);
                """
                else -> """
                    float2 relA = p - centerA;
                    float2 qA = abs(relA) - innerA;
                    float aRaw = length(max(qA, float2(0.0))) + min(max(qA.x, qA.y), 0.0) - radA.x;
                    float2 relB = p - centerB;
                    float2 qB = abs(relB) - innerB;
                    float bRaw = length(max(qB, float2(0.0))) + min(max(qB.x, qB.y), 0.0) - radB.x;
                    float hRaw = max(blend - abs(aRaw - bRaw), 0.0) * invBlend;
                    float dRaw = min(aRaw, bRaw) - hRaw * hRaw * blend * 0.25;
                """
            }

            val exactSdfBlock = when (dualMode) {
                0 -> """
                    float d = aRaw + easedQ(qA, radA, roomA);
                    float m = sideA;
                """
                1 -> """
                    float d;
                    float m;
                    if (aRaw + 0.02 * radA.x < bRaw) {
                        d = aRaw + easedQ(qA, radA, roomA);
                        m = sideA;
                    } else if (bRaw + 0.02 * radB.x < aRaw) {
                        d = bRaw + easedQ(qB, radB, roomB);
                        m = sideB;
                    } else {
                        float a = aRaw + easedQ(qA, radA, roomA);
                        float b = bRaw + easedQ(qB, radB, roomB);
                        d = min(a, b);
                        m = a <= b ? sideA : sideB;
                    }
                """
                else -> """
                    float a = aRaw + easedQ(qA, radA, roomA);
                    float b = bRaw + easedQ(qB, radB, roomB);
                    float h = max(blend - abs(a - b), 0.0) * invBlend;
                    float d = min(a, b) - h * h * blend * 0.25;
                    float mine = clamp(0.5 + 0.5 * (b - a) * invBlend, 0.0, 1.0);
                    float m = mix(sideB, sideA, mine);
                """
            }

            val normalCall = when (dualMode) {
                0 -> "n = roundedGradQ(relA, qA);"
                1 -> "n = aRaw <= bRaw ? roundedGradQ(relA, qA) : roundedGradQ(relB, qB);"
                else -> """
                    float diff = aRaw - bRaw;
                    if (abs(diff) >= blend) {
                        n = aRaw <= bRaw ? roundedGradQ(relA, qA) : roundedGradQ(relB, qB);
                    } else {
                        float w = 0.5 + 0.5 * diff * invBlend;
                        float2 g = mix(roundedGradQ(relA, qA), roundedGradQ(relB, qB), w);
                        float gl = length(g);
                        n = gl > 0.0001 ? g / gl : float2(0.0, -1.0);
                    }
                """
            }

            val droppedExpr = when (dualMode) {
                0 -> "float dropped = roundedFast(p - float2(0.0, dropShift), centerA, innerA, radA.x) * invDensity;"
                1 -> """
                    float2 pd = p - float2(0.0, dropShift);
                    float droppedPx;
                    if (aRaw + 2.0 * dropShift < bRaw) {
                        droppedPx = roundedFast(pd, centerA, innerA, radA.x);
                    } else if (bRaw + 2.0 * dropShift < aRaw) {
                        droppedPx = roundedFast(pd, centerB, innerB, radB.x);
                    } else {
                        droppedPx = min(roundedFast(pd, centerA, innerA, radA.x), roundedFast(pd, centerB, innerB, radB.x));
                    }
                    float dropped = droppedPx * invDensity;
                """
                else -> """
                    float2 pd = p - float2(0.0, dropShift);
                    float droppedPx;
                    if (aRaw + 2.0 * dropShift + blend < bRaw) {
                        droppedPx = roundedFast(pd, centerA, innerA, radA.x);
                    } else if (bRaw + 2.0 * dropShift + blend < aRaw) {
                        droppedPx = roundedFast(pd, centerB, innerB, radB.x);
                    } else {
                        float da = roundedFast(pd, centerA, innerA, radA.x);
                        float db = roundedFast(pd, centerB, innerB, radB.x);
                        float hd = max(blend - abs(da - db), 0.0) * invBlend;
                        droppedPx = min(da, db) - hd * hd * blend * 0.25;
                    }
                    float dropped = droppedPx * invDensity;
                """
            }

            val aroundWideExpr = if (layered) "sampleCell(p, fillOrigin, fillMax, 0.25)" else "page"
            val aroundNightLine = if (night) """
                float line = clamp((75.0 - turn) * 0.01818182, 0.0, 1.0) * clamp(1.12 + 1.344 * min(deep, 0.0), 0.0, 1.0);
                float3 ring = 0.65 * wide * clamp(1.0 - 1.15 * (dot(wide, LUMA) - 0.55), 0.0, 1.0);
            """ else """
                float line = (0.35 + 0.65 * clamp((75.0 - turn) * 0.01818182, 0.0, 1.0)) * clamp(1.12 + 1.344 * min(deep, 0.0), 0.0, 1.0);
                float3 ring = 0.65 * wide;
            """

            val sampleBaseBlock = if (layered && panel) """
                float t = clamp((m - 64.0) * 0.01041667, 0.0, 1.0);
                float t2 = clamp((m - 64.0) * 0.025, 0.0, 1.0);
                float3 c;
                if (hasLow > 0.5 && t > 0.0) {
                    float o0 = 0.68 * t;
                    float o1 = 0.48 * t;
                    float mid = m * 0.5;
                    float opacity = o0 + (o1 - o0) * clamp((mid - deep) / max(mid - 1.0, 0.001), 0.0, 1.0);
                    float v = 100.0 * opacity * opacity;
                    float wLow = clamp(v * panelV.y, 0.0, 1.0);
                    float wHigh = hasHigh > 0.5 ? clamp((v - panelV.x) * panelV.z, 0.0, 1.0) : 0.0;
                    if (wHigh >= 1.0) {
                        c = sampleCell(q, highOrigin, highMax, 0.25);
                    } else {
                        if (wLow >= 1.0) {
                            c = sampleCell(q, lowOrigin, lowMax, 0.25);
                        } else if (wLow <= 0.0) {
                            c = sharp(q);
                        } else {
                            c = mix(sharp(q), sampleCell(q, lowOrigin, lowMax, 0.25), wLow);
                        }
                        if (wHigh > 0.0) c = mix(c, sampleCell(q, highOrigin, highMax, 0.25), wHigh);
                    }
                } else {
                    c = sharp(q);
                }
                float3 wide = sampleCell(p, fillOrigin, fillMax, 0.25);
                c = mix(c, wide, 0.5);
                c = mix(c, ${if (night) "min(c, wide)" else "max(c, wide)"}, 0.9);
                if (hasEdge > 0.5 && deep < EDGE_DEPTH) {
                    float line = EDGE_SHARE * clamp(1.0 - deep, 0.0, 1.0);
                    if (line > 0.0) c = mix(c, sampleCell(p + n * (max(16.0, 0.25 * m) * EDGE_REACH * density), edgeOrigin, edgeMax, 0.25), line);
                }
                float3 color = face(c, t, t2);
                if (hasGlow > 0.5 && t > 0.0) {
                    color = mix(color, face(sampleCell(p, glowOrigin, glowMax, 0.125), t, t2), 0.1 * t * t);
                }
            """ else if (layered) """
                float3 c = sharp(q);
                float3 wide = sampleCell(p, fillOrigin, fillMax, 0.25);
                c = mix(c, wide, 0.5);
                c = mix(c, ${if (night) "min(c, wide)" else "max(c, wide)"}, 0.9);
                if (hasEdge > 0.5 && deep < EDGE_DEPTH) {
                    float line = EDGE_SHARE * clamp(1.0 - deep, 0.0, 1.0);
                    if (line > 0.0) c = mix(c, sampleCell(p + n * (max(16.0, 0.25 * m) * EDGE_REACH * density), edgeOrigin, edgeMax, 0.25), line);
                }
                float3 color = face(c);
            """ else """
                float3 c = sharp(q);
                float3 color = ${if (panel) "face(c, clamp((m - 64.0) * 0.01041667, 0.0, 1.0), clamp((m - 64.0) * 0.025, 0.0, 1.0))" else "face(c)"};
            """

            val pressVeilLine = if (pressed) "color = mix(color, float3(1.0), pressVeil * press);" else ""
            val pressBlock = if (pressed) """
                float inside = -d;
                float away = length(p - touch) * invGlow;
                float light = exp(-away * away);
                color *= 1.0 - pressDim * press * (1.0 - light) * (1.0 - smoothstep(0.0, lineWidth * RIM_SHADE, inside));
                color = mix(color, float3(1.0), glowAmount * press * light);
                float arc = away * 0.52631579;
                color = mix(color, float3(1.0), arcAmount * press * exp(-arc * arc)
                    * (1.0 - smoothstep(lineWidth * 1.5, lineWidth * 5.0, inside)));
            """ else ""

            return """
                uniform shader content;
                uniform float coordScale;
                uniform float2 centerA;
                uniform float2 innerA;
                uniform float3 radA;
                uniform float2 roomA;
                uniform float sideA;
                uniform float3 shadowA;
                uniform float density;
                uniform float invDensity;
                uniform float outsideLimit;
                uniform float dropShift;
                uniform float2 sourceLimit;
                uniform float2 maxSource;
                layout(color) uniform half4 tint;
                $dualUniforms
                $layerUniforms
                $panelUniforms
                $pressUniforms

                const float3 LUMA = float3(0.2126, 0.7152, 0.0722);
                const float RIM_SHADE = 10.0;
                const float EDGE_SHARE = 0.6;
                const float EDGE_DEPTH = 1.0;
                const float EDGE_REACH = 0.875;

                $SHARED_MATH

                float outerShadow(float2 p) {
                    $outerShadowBody
                }

                $sharpFn
                $faceFn

                half4 main(float2 fragCoord) {
                    float2 p = fragCoord * coordScale;
                    if (p.x >= sourceLimit.x || p.y >= sourceLimit.y) return half4(0.0);
                    p = min(p, maxSource);
                    $rawSdfBlock
                    if (dRaw > outsideLimit) {
                        return half4(0.0, 0.0, 0.0, half(outerShadow(p)));
                    }

                    $exactSdfBlock
                    float deep = -d * invDensity;
                    float height = min(m * 0.25, 20.0) * density;
                    float2 n = float2(0.0, -1.0);
                    float cover = 1.0;
                    if (-d < height || deep < 8.7 || d > -1.5) {
                        $normalCall
                        if (d > -1.5) {
                            cover = clamp(0.5 - d / (abs(n.x) + abs(n.y)), 0.0, 1.0);
                        }
                    }

                    half4 around = half4(0.0);
                    if (cover < 1.0) {
                        float shade = outerShadow(p);
                        float3 keep = float3(1.0 - shade);
                        float3 page = float3(0.0);
                        if (deep > -0.85) {
                            page = sharp(p);
                            float3 wide = $aroundWideExpr;
                            float ny = abs(n.y);
                            float turn = 90.0 - sqrt(max(1.0 - ny, 0.0)) * (89.99613 + ny * (-12.15326 + ny * (4.25484 - ny * 1.07311)));
                            $aroundNightLine
                            keep *= 1.0 - line * (1.0 - ring);
                        }
                        float alpha = 1.0 - min(keep.r, min(keep.g, keep.b));
                        around = half4(half3(page * (keep - 1.0 + alpha)), half(alpha));
                    }
                    if (cover <= 0.0) return around;

                    float2 q = p;
                    if (-d < height) {
                        float amount = min(m * 0.5, 60.0) * density;
                        float u = 1.0 - clamp(-d / height, 0.0, 1.0);
                        q = p - n * (amount * (1.0 - sqrt(max(1.0 - u * u, 0.0))));
                    }

                    $sampleBaseBlock
                    color = mix(color, float3(tint.rgb), float(tint.a));
                    $pressVeilLine
                    if (deep < 21.0) {
                        $droppedExpr
                        if (abs(dropped) < 13.0) {
                            color *= 1.0 - innerShadowAmt(dropped);
                        }
                    }
                    if (deep < 8.7) {
                        float facing = abs(n.y);
                        if (facing > 0.1736) {
                            float off = sqrt(max(1.0 - facing, 0.0)) * (89.99613 + facing * (-12.15326 + facing * (4.25484 - facing * 1.07311)));
                            float edge = 0.0;
                            if (off < 58.0) {
                                float far = 1.0 - deep * 0.11494253;
                                edge = 0.374 * pow43(1.0 - off * 0.01724138) * far * far;
                            }
                            if (deep < 1.24 && off < 80.0) {
                                edge += 1.45 * pow43(1.0 - off * 0.0125) * clamp(1.0 - deep * 0.8064516, 0.0, 1.0);
                            }
                            if (edge > 0.0) color = clamp(color + edge * (vibrant(color) - color), 0.0, 1.0);
                        }
                    }
                    $pressBlock
                    return around * half(1.0 - cover) + half4(half3(color * cover), half(cover));
                }
            """.trimIndent()
        }
    }
}

/**
 * Draws a [GlassMark] as the system draws a selection: the finished glass under it, blurred within the selection's
 * own bounds, then through the system's colour matrix, in the selection's shape. Blurring what the glass shows before
 * the glass tones it gives another level over fine detail, where the glass lifts dark lines out of a light page.
 */
internal class GlassSelection(context: Context) {
    private val density = context.resources.displayMetrics.density
    private var node = RenderNode("glass-selection")
    private val mask = RuntimeShader(MASK)
    private val toned: RenderEffect
    private var placedBounds = RectF()
    private var placedRadius = Float.NaN
    private var placedLeft = 0
    private var placedTop = 0
    private var placedGlass: RenderNode? = null

    init {
        val night = context.resources.configuration.isNightModeActive
        val radius = GlassOptics.blurRadius(GlassOptics.MARK_SIGMA_DP * density)
        // Clamp: the system's blur reads nothing past the selection's own bounds.
        toned = RenderEffect.createColorFilterEffect(ColorMatrixColorFilter(if (night) NIGHT else DAY),
            RenderEffect.createBlurEffect(radius, radius, Shader.TileMode.CLAMP))
    }

    /** Draws [mark] over [glass], a node drawn at ([left], [top]) of the same [canvas]. */
    fun draw(canvas: Canvas, mark: GlassMark, glass: RenderNode, left: Int, top: Int) {
        if (mark.alpha <= 0f || mark.bounds.isEmpty) return
        val x = floor(mark.bounds.left).toInt()
        val y = floor(mark.bounds.top).toInt()
        val glassSwapped = placedGlass != null && glass !== placedGlass
        if (glassSwapped) node = RenderNode("glass-selection")
        node.alpha = mark.alpha.coerceIn(0f, 1f)
        val geometryChanged = glassSwapped || mark.bounds != placedBounds || mark.radius != placedRadius ||
            left != placedLeft || top != placedTop || glass !== placedGlass || !node.hasDisplayList()
        if (geometryChanged) {
            val l = mark.bounds.left - x
            val t = mark.bounds.top - y
            val r = mark.bounds.right - x
            val b = mark.bounds.bottom - y
            val hx = (r - l) * 0.5f
            val hy = (b - t) * 0.5f
            val rad = mark.radius
            val rClamped = max(rad, 0.001f)
            node.setPosition(0, 0, ceil(mark.bounds.right).toInt() - x, ceil(mark.bounds.bottom).toInt() - y)
            mask.setFloatUniform("center", (l + r) * 0.5f, (t + b) * 0.5f)
            mask.setFloatUniform("inner", hx - rad, hy - rad)
            mask.setFloatUniform("rad", rad, 1f / rClamped, -0.43f * rClamped)
            mask.setFloatUniform("room", ((hx - rad) / (0.45f * rClamped)).coerceIn(0f, 1f),
                ((hy - rad) / (0.45f * rClamped)).coerceIn(0f, 1f))
            node.setRenderEffect(RenderEffect.createChainEffect(RenderEffect.createRuntimeShaderEffect(mask, "content"), toned))
            val recording = node.beginRecording()
            try {
                recording.translate((left - x).toFloat(), (top - y).toFloat())
                recording.drawRenderNode(glass)
            } finally { node.endRecording() }
            placedBounds.set(mark.bounds)
            placedRadius = mark.radius
            placedLeft = left
            placedTop = top
            placedGlass = glass
        }
        canvas.withTranslation(x.toFloat(), y.toFloat()) { drawRenderNode(node) }
    }

    private companion object {
        /** The system's matrix for a selection, by day and by night: rows of red, green, blue, with what it adds in levels of 255. */
        val DAY = ColorMatrix(floatArrayOf(
            1.1851f, -0.0502f, -0.0050f, 0f, -0.2f * 255f,
            -0.0149f, 1.1499f, -0.0051f, 0f, -0.2f * 255f,
            -0.0149f, -0.0500f, 1.1949f, 0f, -0.2f * 255f,
            0f, 0f, 0f, 1f, 0f))
        val NIGHT = ColorMatrix(floatArrayOf(
            1.1298f, -0.2361f, -0.0237f, 0f, -0.07f * 255f,
            -0.0701f, 0.9640f, -0.0238f, 0f, -0.07f * 255f,
            -0.0702f, -0.2360f, 1.1762f, 0f, -0.07f * 255f,
            0f, 0f, 0f, 1f, 0f))

        /** Keeps what lies inside the selection's shape; skips corner easing for >98% of interior/exterior pixels. */
        val MASK = """
            uniform shader content;
            uniform float2 center;
            uniform float2 inner;
            uniform float3 rad;
            uniform float2 room;

            float ease(float along) {
                float turn = cos(clamp((along - 0.1) * 0.94339623, -0.5, 0.5) * 3.14159265);
                return 0.017 * turn * turn;
            }

            half4 main(float2 p) {
                float2 q = abs(p - center) - inner;
                float d = length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - rad.x;
                if (d >= 0.5) return half4(0.0);
                if (d <= -0.5 - 0.02 * rad.x) return content.eval(p);
                float e = 0.0;
                if ((room.x > 0.0 || room.y > 0.0) && (q.x > rad.z || q.y > rad.z)) {
                    float ex = 0.0;
                    if (room.x > 0.0 && q.y > 0.0 && q.x > rad.z) {
                        float alongX = q.x > 0.0 ? atan(q.x, q.y) : q.x * rad.y;
                        if (alongX < 0.63) ex = room.x * ease(alongX);
                    }
                    float ey = 0.0;
                    if (room.y > 0.0 && q.x > 0.0 && q.y > rad.z) {
                        float alongY = q.y > 0.0 ? atan(q.y, q.x) : q.y * rad.y;
                        if (alongY < 0.63) ey = room.y * ease(alongY);
                    }
                    e = rad.x * (ex + ey);
                }
                return content.eval(p) * half(clamp(0.5 - d - e, 0.0, 1.0));
            }
        """.trimIndent()
    }
}

/** How far in from the outline the glass bends what it shows, for a shape [thickness] across: as the iOS rim does. */
internal fun glassBand(thickness: Float, maxPx: Float): Float = min(thickness * 0.3f, maxPx)

/** How far inward the outline itself shows, the most the band reaches. */
internal fun glassDepth(thickness: Float, maxPx: Float): Float = min(thickness * 0.375f, maxPx)

/**
 * The clear glass a selection lifts into under a finger, as a shader with its look, for one node: it bends what
 * lies under its rim and blurs nothing. Every change to it takes a new [effect]: a [RenderEffect] keeps the uniforms
 * it was made with. Shapes are given in the node's own coordinates.
 */
internal class GlassLens(
    context: Context,
    @ColorRes tint: Int,
    private val shadow: Float = SHADOW_ALPHA,
    private val dispersion: Float = DISPERSION,
    private val highlightDp: Float = HIGHLIGHT_DP,
    /** A band with a solid part, for a large clear shape: a soft tail would haze what it magnifies. */
    private val clearEdge: Boolean = false,
    private val depthShare: Float = 1f,
    private val sideShare: Float = 0f,
    private val ringShare: Float = 0f,
    private val bandShare: Float = 1f,
    private val flare: Float = 0f,
    private val paleFringe: Float = 0f,
    lineShare: Float = 1f,
    rimShare: Float = 1f,
    private val iridescence: Float = 0f,
    private val innerShadow: Float = 0f,
    private val inset: Float = INSET,
    shadowReachDp: Float = SHADOW_REACH_DP,
    shadowDropDp: Float = SHADOW_DROP_DP,
) {
    private val density = context.resources.displayMetrics.density
    private val lineWidth = LINE_WIDTH_DP * density
    private val shadowReach = shadowReachDp * density
    private val shadowDrop = shadowDropDp * density
    private val hasInset = inset > 0f
    private val hasFlare = flare != 0f
    private val hasRing = ringShare != 0f
    private val hasDispersion = dispersion != 0f
    private val hasIridescence = iridescence > 0f
    private val hasPaleFringe = paleFringe != 0f
    private val hasInnerShadow = innerShadow != 0f
    private val shaders = arrayOfNulls<RuntimeShader>(2)

    @ColorInt private val tint = context.getColor(tint)
    private val rim = channels(context.getColor(R.color.token_glass_rim)).also { it[3] *= rimShare }
    private val line = channels(context.getColor(R.color.token_glass_line)).also { it[3] *= lineShare }
    /** How much of a glass it is; see [setStrength]. */
    private var strength = 1f
    private var depth = 0f
    private var endLeft = 0f
    private var endRight = 0f
    private var zoom = 1f
    private var zoomX = 0f
    private var zoomY = 0f
    private var dual = false
    private var aL = 0f; private var aT = 0f; private var aR = 0f; private var aB = 0f; private var aRad = 0f
    private var bL = 0f; private var bT = 0f; private var bR = 0f; private var bB = 0f; private var bRad = 0f
    private var blendPx = 0f
    private var highlight = 0f
    private var insetReach = 0f
    private var insetDrop = 0f
    private var band = 1f

    /** How far, from 0 to 1, the lens's left and right ends hang past the ends of what it lies on. */
    fun setEnds(left: Float, right: Float) {
        endLeft = left
        endRight = right
    }

    /** Shows what lies under the glass [zoom] times larger, about ([x], [y]). */
    fun setZoom(zoom: Float, x: Float, y: Float) {
        this.zoom = zoom
        zoomX = x
        zoomY = y
    }

    /**
     * How much of a glass this is, from 0, where it shows what lies under it untouched, to 1: for glass that forms out
     * of something flat and goes back into it, as a selection lifting into a lens. Its bending, its edge, its tint and
     * its shadow come and go together.
     */
    fun setStrength(share: Float) {
        strength = share.coerceIn(0f, 1f)
    }

    private fun faded(@ColorInt color: Int): Int =
        if (strength >= 1f) color else (color and 0x00FFFFFF) or ((Color.alpha(color) * strength).roundToInt() shl 24)

    /** At most two shapes: a pair the shader melts together across [blendPx]. */
    fun setShapes(first: GlassShape, second: GlassShape?, originX: Int, originY: Int, blendPx: Float) {
        aL = (first.bounds.left - originX).toFloat()
        aT = (first.bounds.top - originY).toFloat()
        aR = (first.bounds.right - originX).toFloat()
        aB = (first.bounds.bottom - originY).toFloat()
        aRad = first.radius
        val b = second ?: first
        bL = (b.bounds.left - originX).toFloat()
        bT = (b.bounds.top - originY).toFloat()
        bR = (b.bounds.right - originX).toFloat()
        bB = (b.bounds.bottom - originY).toFloat()
        bRad = b.radius
        dual = second != null && blendPx > 0f
        this.blendPx = if (dual) blendPx else 0f
        val thickness = min(first.bounds.height(), b.bounds.height()).toFloat()
        highlight = min(thickness * HIGHLIGHT_SHARE, highlightDp * density)
        insetReach = min(thickness * INSET_SHARE, INSET_REACH_DP * density)
        insetDrop = insetReach * INSET_DROP
        band = max(glassBand(thickness, MAX_BAND_DP * density) * bandShare, 0.0001f)
        depth = glassDepth(thickness, MAX_DEPTH_DP * density)
    }

    fun effect(): RenderEffect {
        val slot = if (dual) 1 else 0
        val shader = shaders[slot] ?: RuntimeShader(
            lensShaderSource(dual, clearEdge, hasInset, hasFlare, hasRing, hasDispersion, hasIridescence, hasPaleFringe, hasInnerShadow)
        ).also { shaders[slot] = it }
        pushUniforms(shader)
        return RenderEffect.createRuntimeShaderEffect(shader, "content")
    }

    private fun pushUniforms(shader: RuntimeShader) {
        val aHx = (aR - aL) * 0.5f
        val aHy = (aB - aT) * 0.5f
        shader.setFloatUniform("centerA", (aL + aR) * 0.5f, (aT + aB) * 0.5f)
        shader.setFloatUniform("innerA", aHx - aRad, aHy - aRad)
        shader.setFloatUniform("radiusA", aRad)
        if (dual) {
            val bHx = (bR - bL) * 0.5f
            val bHy = (bB - bT) * 0.5f
            shader.setFloatUniform("centerB", (bL + bR) * 0.5f, (bT + bB) * 0.5f)
            shader.setFloatUniform("innerB", bHx - bRad, bHy - bRad)
            shader.setFloatUniform("radiusB", bRad)
            shader.setFloatUniform("blend", blendPx)
            shader.setFloatUniform("invBlend", 1f / blendPx)
        }
        shader.setFloatUniform("invBand", 1f / band)
        shader.setFloatUniform("depth", depth * depthShare * strength)
        shader.setFloatUniform("sideDepth", depth * sideShare * strength)
        if (hasRing) {
            shader.setFloatUniform("ring", depth * ringShare * strength)
            shader.setFloatUniform("endLeft", endLeft)
            shader.setFloatUniform("endRight", endRight)
        }
        if (hasDispersion) shader.setFloatUniform("dispersion", dispersion)
        if (hasFlare) shader.setFloatUniform("flare", flare)
        if (hasPaleFringe) shader.setFloatUniform("paleFringe", paleFringe * strength)
        if (hasIridescence) shader.setFloatUniform("iridescence", iridescence * strength)
        if (hasInnerShadow) shader.setFloatUniform("innerShadow", innerShadow * strength)
        if (hasInset) {
            shader.setFloatUniform("inset", inset * strength)
            shader.setFloatUniform("insetReach", insetReach)
            shader.setFloatUniform("insetDrop", insetDrop)
            val minY = if (dual) min(aT, bT) else aT
            val maxY = if (dual) max(aB, bB) else aB
            shader.setFloatUniform("insetY", minY, 1f / max(maxY - minY, 0.0001f))
        }
        shader.setFloatUniform("invZoom", 1f / max(zoom, 0.0001f))
        shader.setFloatUniform("zoomCenter", zoomX, zoomY)
        shader.setFloatUniform("cyan", CLEAR_CYAN * strength)
        shader.setColorUniform("tint", faded(tint))
        shader.setFloatUniform("rim", rim[0], rim[1], rim[2], rim[3] * strength)
        shader.setFloatUniform("line", line[0], line[1], line[2], line[3] * strength)
        shader.setFloatUniform("lineWidth", lineWidth)
        shader.setFloatUniform("highlightLimit", lineWidth * 2f + highlight * 7.5f)
        if (clearEdge) {
            shader.setFloatUniform("invDecayPos", 1f / max(highlight * 0.26f, 0.35f * lineWidth))
            shader.setFloatUniform("invDecayNeg", 1f / max(highlight * 0.32f, 0.35f * lineWidth))
            shader.setFloatUniform("invGlowDecay", 1f / max(highlight * 0.85f, 1f))
        } else {
            shader.setFloatUniform("invHighlightPos", 1f / max(highlight * 0.75f, 0.0001f))
            shader.setFloatUniform("invHighlightNeg", 1f / max(highlight, 0.0001f))
        }
        shader.setFloatUniform("shadow", shadow * strength)
        shader.setFloatUniform("shadowReach", shadowReach)
        shader.setFloatUniform("shadowDrop", shadowDrop)
    }

    private fun channels(color: Int) = floatArrayOf(Color.red(color) / 255f, Color.green(color) / 255f, Color.blue(color) / 255f, Color.alpha(color) / 255f)

    private companion object {
        const val MAX_BAND_DP = 18f
        const val MAX_DEPTH_DP = 22f
        /**
         * The dark line round the shape, and how fast the light inside it falls away. Read off the HDR recording: a screenshot
         * clips the peak to white and makes it look about six pixels wide, where it peaks in one and its tail runs on 20.
         */
        const val HIGHLIGHT_DP = 3.6f
        /** Measured from the iOS 27 tab bar: 2.4 % darker at most, 17 dp deep, cast from 7.5 dp above. */
        const val INSET = 0.024f
        const val INSET_SHARE = 0.27f
        const val INSET_REACH_DP = 17f
        const val INSET_DROP = 0.45f
        /** A small control's band stays in proportion, or it covers what the control shows. */
        const val HIGHLIGHT_SHARE = 0.22f
        const val LINE_WIDTH_DP = 0.7f
        /**
         * The chrome's shadow, drawn here because an elevation shadow would fall on the clear chrome itself. It is wide and
         * soft: darkening the page round the glass is what makes the glass read brighter than the page and stand out.
         */
        private const val SHADOW_ALPHA = 0.022f
        private const val SHADOW_REACH_DP = 32f
        private const val SHADOW_DROP_DP = 10f
        /** How much further red reaches than green, and blue less, as a share of the reach. */
        private const val DISPERSION = 0.04f
        /** How far clear glass turns blue towards cyan, as the system's does. */
        const val CLEAR_CYAN = 0.12f

        private val cachedLensSources = java.util.concurrent.ConcurrentHashMap<Int, String>()

        private fun lensShaderSource(
            dual: Boolean,
            clearEdge: Boolean,
            hasInset: Boolean,
            hasFlare: Boolean,
            hasRing: Boolean,
            hasDispersion: Boolean,
            hasIridescence: Boolean,
            hasPaleFringe: Boolean,
            hasInnerShadow: Boolean,
        ): String {
            val key = (if (dual) 1 else 0) or (if (clearEdge) 2 else 0) or (if (hasInset) 4 else 0) or
                (if (hasFlare) 8 else 0) or (if (hasRing) 16 else 0) or (if (hasDispersion) 32 else 0) or
                (if (hasIridescence) 64 else 0) or (if (hasPaleFringe) 128 else 0) or (if (hasInnerShadow) 256 else 0)
            return cachedLensSources.computeIfAbsent(key) {
                buildLensShader(dual, clearEdge, hasInset, hasFlare, hasRing, hasDispersion, hasIridescence, hasPaleFringe, hasInnerShadow)
            }
        }

        /**
         * Specialized clear-lens AGSL shader: precomputes shape centers/inner half-sizes and reciprocals on CPU,
         * reuses SDF intermediates for analytical normals, and omits unused feature branches (dual, inset, flare).
         */
        private fun buildLensShader(
            dual: Boolean,
            clearEdge: Boolean,
            hasInset: Boolean,
            hasFlare: Boolean,
            hasRing: Boolean,
            hasDispersion: Boolean,
            hasIridescence: Boolean,
            hasPaleFringe: Boolean,
            hasInnerShadow: Boolean,
        ): String {
            val dualUniforms = if (dual) """
                uniform float2 centerB;
                uniform float2 innerB;
                uniform float radiusB;
                uniform float blend;
                uniform float invBlend;
            """ else ""
            val ringUniforms = if (hasRing) """
                uniform float ring;
                uniform float endLeft;
                uniform float endRight;
            """ else ""
            val insetUniforms = if (hasInset) """
                uniform float inset;
                uniform float insetReach;
                uniform float insetDrop;
                uniform float2 insetY;
            """ else ""
            val edgeUniforms = if (clearEdge) """
                uniform float invDecayPos;
                uniform float invDecayNeg;
                uniform float invGlowDecay;
            """ else """
                uniform float invHighlightPos;
                uniform float invHighlightNeg;
            """

            val fieldBody = if (dual) """
                float a = roundedFast(p, centerA, innerA, radiusA);
                float b = roundedFast(p, centerB, innerB, radiusB);
                float h = max(blend - abs(a - b), 0.0) * invBlend;
                return min(a, b) - h * h * blend * 0.25;
            """ else """
                return roundedFast(p, centerA, innerA, radiusA);
            """

            val mainSdf = if (dual) """
                float2 relA = p - centerA;
                float2 qA = abs(relA) - innerA;
                float aRaw = length(max(qA, float2(0.0))) + min(max(qA.x, qA.y), 0.0) - radiusA;
                float2 relB = p - centerB;
                float2 qB = abs(relB) - innerB;
                float bRaw = length(max(qB, float2(0.0))) + min(max(qB.x, qB.y), 0.0) - radiusB;
                float hRaw = max(blend - abs(aRaw - bRaw), 0.0) * invBlend;
                float d = min(aRaw, bRaw) - hRaw * hRaw * blend * 0.25;
            """ else """
                float2 relA = p - centerA;
                float2 qA = abs(relA) - innerA;
                float d = length(max(qA, float2(0.0))) + min(max(qA.x, qA.y), 0.0) - radiusA;
            """

            val normalCall = if (dual) """
                float diff = aRaw - bRaw;
                if (abs(diff) >= blend) {
                    outward = aRaw <= bRaw ? roundedGradQ(relA, qA) : roundedGradQ(relB, qB);
                } else {
                    float w = 0.5 + 0.5 * diff * invBlend;
                    float2 g = mix(roundedGradQ(relA, qA), roundedGradQ(relB, qB), w);
                    float gl = length(g);
                    outward = gl > 0.0001 ? g / gl : float2(0.0, -1.0);
                }
            """ else """
                outward = roundedGradQ(relA, qA);
            """

            val ringBlock = if (hasRing) """
                float2 q = ring > 0.0 ? zoomed : mix(zoomed, p, t);
                if (ring > 0.0) {
                    over = max(top, outward.x < 0.0 ? endLeft : endRight);
                    shift = mix(sideDepth * t2 * (2.0 - t), -ring * t2, over);
                    q = mix(q, p, over * smoothstep(0.0, 0.5, t));
                }
            """ else """
                float2 q = mix(zoomed, p, t);
            """

            val sampleBlock = when {
                !hasDispersion && !hasFlare -> """
                    color = content.eval(q - outward * shift).rgb;
                """
                hasDispersion && !hasFlare -> """
                    float2 way = outward * shift;
                    color = float3(
                        content.eval(q - way * (1.0 + dispersion)).r,
                        content.eval(q - way).g,
                        content.eval(q - way * (1.0 - dispersion)).b);
                """
                else -> """
                    float squeeze = ${if (hasFlare) "flare * t2 * (1.0 - top)" else "0.0"};
                    float2 middle = float2(0.0, zoomCenter.y);
                    float2 way = outward * shift;
                    if (${if (hasDispersion) "false" else "squeeze == 0.0"}) {
                        color = content.eval(q - way).rgb;
                    } else {
                        float disp = ${if (hasDispersion) "dispersion" else "0.0"};
                        color = float3(
                            content.eval(q - (q - middle) * float2(0.0, squeeze * 1.1) - way * (1.0 + disp)).r,
                            content.eval(q - (q - middle) * float2(0.0, squeeze) - way).g,
                            content.eval(q - (q - middle) * float2(0.0, squeeze * 0.9) - way * (1.0 - disp)).b);
                    }
                """
            }

            val paleLine = if (hasPaleFringe) "color = mix(color, float3((color.r + color.g + color.b) * 0.33333334), paleFringe * t);" else ""
            val iridescenceBlock = if (hasIridescence) """
                if (iridescence > 0.0 && t > 0.35) {
                    float ax = abs(outward.x);
                    float ringZone = over * smoothstep(0.35, 0.55, t) * smoothstep(0.15, 0.5, ax);
                    float edgeZone = smoothstep(0.82, 0.95, t) * ax;
                    float weight = max(ringZone, edgeZone);
                    if (weight > 0.0) {
                        float bands = t * 22.0 + atan(outward.y, outward.x) * 1.5;
                        float3 film = cos(bands + float3(0.0, 2.1, 4.2));
                        color = clamp(color + film * iridescence * weight, 0.0, 1.0);
                    }
                }
            """ else ""
            val innerShadowLine = if (hasInnerShadow) "color *= 1.0 - innerShadow * t * t;" else ""
            val insetBlock = if (hasInset) """
                if (inset > 0.0) {
                    float below = -field(p - float2(0.0, insetDrop));
                    float high = (p.y - insetY.x) * insetY.y;
                    color *= 1.0 - inset * (1.0 - smoothstep(0.0, insetReach, below)) * (1.0 - smoothstep(0.55, 1.0, high));
                }
            """ else ""

            val edgeBlock = if (clearEdge) """
                float edgeIn = lineWidth * 0.9;
                float past = inner - edgeIn;
                float ridge = 0.25 * lineWidth;
                float invDecay = outward.y > 0.0 ? invDecayPos : invDecayNeg;
                float angular = smoothstep(0.25, 0.92, up);
                float peak = smoothstep(-ridge, ridge, past) * exp(-max(past - ridge, 0.0) * invDecay);
                float glow = 0.14 * exp(-max(past, 0.0) * invGlowDecay) * smoothstep(0.65, 0.96, up);
                float lit = max(peak, glow) * angular;
                color = mix(color, rim.rgb, clamp(rim.a * lit, 0.0, 1.0));
                color = mix(color, line.rgb, line.a * (0.55 + 0.45 * smoothstep(0.35, 0.9, side))
                    * (1.0 - smoothstep(lineWidth * 0.45, lineWidth * 0.95, inner)));
            """ else """
                float lineEnd = lineWidth * 1.4;
                float crescent = lineWidth * (0.4 + 0.5 * up * up);
                float past = max(inner - lineEnd, 0.0);
                float thin = (1.0 - smoothstep(0.0, crescent, past)) * smoothstep(0.05, 0.4, up);
                float tail = 0.8 * exp(-past * (outward.y > 0.0 ? invHighlightPos : invHighlightNeg)) * smoothstep(0.45, 0.95, up);
                float lit = max(thin, tail);
                color = mix(color, rim.rgb, rim.a * lit);
                color = mix(color, line.rgb, line.a * (0.33 + 0.67 * smoothstep(0.5, 0.95, side))
                    * (1.0 - smoothstep(lineWidth * 0.7, lineEnd, inner)));
            """

            return """
                uniform shader content;
                uniform float2 centerA;
                uniform float2 innerA;
                uniform float radiusA;
                $dualUniforms
                uniform float invBand;
                uniform float depth;
                uniform float sideDepth;
                $ringUniforms
                ${if (hasDispersion) "uniform float dispersion;" else ""}
                ${if (hasFlare) "uniform float flare;" else ""}
                ${if (hasPaleFringe) "uniform float paleFringe;" else ""}
                ${if (hasIridescence) "uniform float iridescence;" else ""}
                ${if (hasInnerShadow) "uniform float innerShadow;" else ""}
                $insetUniforms
                uniform float invZoom;
                uniform float2 zoomCenter;
                uniform float cyan;
                layout(color) uniform half4 tint;
                uniform float4 rim;
                uniform float4 line;
                uniform float lineWidth;
                uniform float highlightLimit;
                $edgeUniforms
                uniform float shadow;
                uniform float shadowReach;
                uniform float shadowDrop;

                float roundedFast(float2 p, float2 center, float2 inner, float radius) {
                    float2 q = abs(p - center) - inner;
                    return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
                }

                float2 roundedGradQ(float2 rel, float2 q) {
                    float2 s = float2(rel.x < 0.0 ? -1.0 : 1.0, rel.y < 0.0 ? -1.0 : 1.0);
                    if (q.x > 0.0 && q.y > 0.0) {
                        float len = length(q);
                        return len > 0.0001 ? s * (q / len) : float2(0.0, -1.0);
                    }
                    float diff = q.x - q.y;
                    if (abs(diff) < 1.0) {
                        float w = clamp(0.5 + 0.5 * diff, 0.0, 1.0);
                        float2 g = float2(s.x * w, s.y * (1.0 - w));
                        float gl = length(g);
                        return gl > 0.0001 ? g / gl : float2(0.0, -1.0);
                    }
                    return diff > 0.0 ? float2(s.x, 0.0) : float2(0.0, s.y);
                }

                float field(float2 p) {
                    $fieldBody
                }

                half4 main(float2 p) {
                    $mainSdf
                    float cover = clamp(0.5 - d, 0.0, 1.0);
                    if (cover <= 0.0) {
                        if (shadow <= 0.0) return half4(0.0);
                        float sd = field(p - float2(0.0, shadowDrop));
                        if (sd >= shadowReach) return half4(0.0);
                        float fall = 1.0 - smoothstep(0.0, shadowReach, sd);
                        return half4(0.0, 0.0, 0.0, half(shadow * fall * fall));
                    }

                    float t = clamp(1.0 + d * invBand, 0.0, 1.0);
                    float2 zoomed = zoomCenter + (p - zoomCenter) * invZoom;
                    float3 color;
                    float2 outward = float2(0.0, -1.0);
                    float over = 0.0;
                    if (t <= 0.0) {
                        color = content.eval(zoomed).rgb;
                    } else {
                        $normalCall
                        float t2 = t * t;
                        float top = smoothstep(0.5, 0.99, outward.y * outward.y);
                        float shift = (depth < 0.0 ? mix(sideDepth, depth, top) : depth) * t2;
                        $ringBlock
                        $sampleBlock
                        $paleLine
                    }

                    color = mix(color, float3(tint.rgb), float(tint.a));
                    if (tint.a < 1.0) color.g = clamp(color.g + cyan * max(color.b - color.r, 0.0), 0.0, 1.0);
                    $iridescenceBlock
                    $innerShadowLine
                    $insetBlock

                    float inner = -d;
                    if (inner < highlightLimit) {
                        float side = abs(outward.x);
                        float up = abs(outward.y);
                        $edgeBlock
                    }
                    return half4(half3(color * cover), half(cover));
                }
            """.trimIndent()
        }
    }
}

/**
 * The glass of a menu that floats over its window, in the card's own bounds so it scales and fades with the card.
 * [bounds] is the card in [root]'s coordinates. Everything in [root] but [above] is recorded once; the recording
 * refers to their render nodes, so what plays under the menu keeps playing. With [shadow] it casts the glass's own
 * shadow; without, the card casts one by its elevation.
 */
internal class GlassBackdrop(
    context: Context,
    private val root: ViewGroup,
    private val above: View,
    private val bounds: RectF,
    private val radius: Float,
    shadow: Boolean = false,
) : Drawable() {
    private val density = context.resources.displayMetrics.density
    private val width = bounds.width().toInt()
    private val height = bounds.height().toInt()
    private val page = context.getColor(R.color.token_bg_primary)
    private val content = RenderNode("glass-menu-content")
    private val node = RenderNode("glass-menu")
    private var layersNode: RenderNode? = null
    private var splitNode: RenderNode? = null
    private var halfNode: RenderNode? = null
    private var halfOut: RenderNode? = null
    private val layers = GlassLayers(density)
    /** What the node holds, in [root]'s coordinates: the card and a margin round it, no further than the window. */
    private val source = Rect()
    private val outputClip = Rect()
    private val panelSplit = GlassPanelSplit()
    private var recorded = false
    private var halfRecorded = false
    private var splitDirty = true
    private val sheet = GlassSheet(context, shadow)

    init {
        setShape(RectF(0f, 0f, width.toFloat(), height.toFloat()), radius)
    }

    /** Moves the glass to [shape], in the card's coordinates, melted into [other] across [blendPx] when there is one. */
    fun setShape(shape: RectF, radius: Float, other: GlassShape? = null, blendPx: Float = 0f) {
        // The card whole is held whatever the shape on its way there, with the margin of the larger of the two.
        val side = min(shape.width(), shape.height()) / density
        val pad = (GlassOptics.pad(max(side, min(width, height) / density)) * density).toInt()
        val held = Rect(bounds.left.toInt() - pad, bounds.top.toInt() - pad, bounds.left.toInt() + width + pad, bounds.top.toInt() + height + pad)
        if (root.width > 0 && root.height > 0) held.intersect(0, 0, root.width, root.height)
        val moved = held != source
        source.set(held)
        // The card's corner in the node.
        val dx = bounds.left.toInt() - source.left
        val dy = bounds.top.toInt() - source.top
        val placed = Rect(shape.left.roundToInt() + dx, shape.top.roundToInt() + dy, shape.right.roundToInt() + dx, shape.bottom.roundToInt() + dy)
        val also = other?.let { GlassShape(Rect(it.bounds).apply { offset(dx, dy) }, it.radius) }
        // The copies follow the shape as it grows from a control into the card: a control needs none.
        val beforeLow = layers.lowSigma
        val beforeHigh = layers.highSigma
        val beforeGlow = layers.glowCell[2]
        val wasSplit = panelSplit.active
        layers.layout(source.width(), source.height(), GlassOptics.panel(side), side)
        sheet.setShapes(GlassShape(placed, radius), also, 0, 0, blendPx)
        sheet.setLayers(source.width(), source.height(), layers)
        sheet.outputClip(outputClip)
        sheet.computePanelSplit(panelSplit)
        if (panelSplit.active) {
            val sn = splitNode ?: RenderNode("glass-menu-split").also { splitNode = it }
            sn.setPosition(0, 0, layers.nodeWidth, layers.nodeHeight)
            sn.setRenderEffect(sheet.effect())
            val hn = halfNode ?: RenderNode("glass-menu-half").also { halfNode = it }
            hn.setPosition(0, 0, layers.nodeWidth, layers.nodeHeight)
            hn.setRenderEffect(sheet.halfEffect())
        } else {
            node.setPosition(0, 0, layers.nodeWidth, layers.nodeHeight)
            node.setRenderEffect(sheet.effect())
        }
        if (moved) {
            halfRecorded = false
            recorded = false
        } else if (wasSplit != panelSplit.active || beforeLow != layers.lowSigma || beforeHigh != layers.highSigma || beforeGlow != layers.glowCell[2]) {
            recorded = false
        }
        splitDirty = true
        invalidateSelf()
    }

    override fun draw(canvas: Canvas) {
        if (!canvas.isHardwareAccelerated) return
        if (!content.hasDisplayList()) {
            content.setPosition(0, 0, root.width, root.height)
            val recording = content.beginRecording()
            try {
                for (index in 0 until root.childCount) {
                    val child = root.getChildAt(index)
                    if (child === above || child.visibility != View.VISIBLE) continue
                    recording.withTranslation(child.x, child.y) { child.draw(this) }
                }
            } finally { content.endRecording() }
            halfRecorded = false
            recorded = false
            splitDirty = true
        }
        if (panelSplit.active) {
            // Plain RenderNode (no nested compositing layer around GlassLayers.half, which would add 1-frame lag).
            val atlas = layersNode ?: RenderNode("glass-menu-layers").also { layersNode = it }
            val sn = splitNode ?: RenderNode("glass-menu-split").also { splitNode = it }
            val hn = halfNode ?: RenderNode("glass-menu-half").also { halfNode = it }
            if (!recorded || !atlas.hasDisplayList() || !sn.hasDisplayList() || !hn.hasDisplayList()) {
                atlas.setPosition(0, 0, layers.nodeWidth, layers.nodeHeight)
                val atlasRec = atlas.beginRecording()
                try {
                    layers.record(atlasRec, source.width(), source.height(), reRecordHalf = !halfRecorded, draw = ::under)
                } finally { atlas.endRecording() }
                sn.setPosition(0, 0, layers.nodeWidth, layers.nodeHeight)
                val sRec = sn.beginRecording()
                try { sRec.drawRenderNode(atlas) } finally { sn.endRecording() }
                hn.setPosition(0, 0, layers.nodeWidth, layers.nodeHeight)
                val hRec = hn.beginRecording()
                try { hRec.drawRenderNode(atlas) } finally { hn.endRecording() }
                halfRecorded = true
                recorded = true
                splitDirty = true
            }
            val ho = halfOut ?: RenderNode("glass-menu-half-out").apply {
                setUseCompositingLayer(true, null)
            }.also { halfOut = it }
            if (splitDirty || !ho.hasDisplayList()) {
                val halfW = (source.width() + 1) / 2
                val halfH = (source.height() + 1) / 2
                ho.setPosition(0, 0, halfW, halfH)
                val hoRec = ho.beginRecording()
                try {
                    hoRec.clipRect(panelSplit.halfClip)
                    hoRec.drawRenderNode(hn)
                } finally { ho.endRecording() }
                splitDirty = false
            }
            canvas.withTranslation(source.left - bounds.left, source.top - bounds.top) {
                save()
                clipRect(panelSplit.fullClip)
                for (i in 0 until panelSplit.stripCount) clipOutRect(panelSplit.strips[i])
                scale(2f, 2f)
                drawRenderNode(ho)
                restore()
                for (i in 0 until panelSplit.stripCount) {
                    val strip = panelSplit.strips[i]
                    save()
                    clipRect(strip)
                    drawRenderNode(sn)
                    restore()
                }
            }
            return
        }
        if (!recorded || !node.hasDisplayList()) {
            val recording = node.beginRecording()
            try {
                layers.record(recording, source.width(), source.height(), reRecordHalf = !halfRecorded, draw = ::under)
            } finally { node.endRecording() }
            halfRecorded = true
            recorded = true
        }
        canvas.withTranslation(source.left - bounds.left, source.top - bounds.top) {
            if (!outputClip.isEmpty) clipRect(outputClip)
            drawRenderNode(node)
        }
    }

    /** What lies under the card and round it, from the node's origin. */
    private fun under(canvas: Canvas) {
        canvas.drawColor(page)
        canvas.translate(-source.left.toFloat(), -source.top.toFloat())
        canvas.drawRenderNode(content)
    }

    override fun setAlpha(alpha: Int) = Unit
    override fun setColorFilter(colorFilter: ColorFilter?) = Unit
    @Deprecated("Deprecated in Java")
    override fun getOpacity() = PixelFormat.TRANSLUCENT
}

/**
 * A menu in its anchor's own window: a PopupWindow is a window of its own and sees nothing of the page, so with the
 * experimental glass a menu goes here instead. Like the popup it covers the window, so a tap off the menu closes it,
 * and the back gesture closes it first.
 */
internal class GlassMenuLayer private constructor(private val root: ViewGroup) : FrameLayout(root.context) {
    private val back = OnBackInvokedCallback { dismiss() }
    private var dispatcher: OnBackInvokedDispatcher? = null

    init {
        setOnClickListener { dismiss() }
        isFocusable = false
        clipChildren = false
    }

    /** Takes the menu back into its control when it closes, in place of it just going. */
    var morph: GlassMenuMorph? = null

    private var closing = false

    // A closing menu's rows are on their way out, and the page under it is not back yet.
    override fun dispatchTouchEvent(event: MotionEvent) = closing || super.dispatchTouchEvent(event)

    /** Puts [frame] with its top left at ([x], [y]) in the window, over everything in it. */
    fun show(frame: View, x: Int, y: Int) {
        addView(frame, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
            leftMargin = x
            topMargin = y
        })
        root.addView(this, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
        dispatcher = findOnBackInvokedDispatcher()?.also { it.registerOnBackInvokedCallback(OnBackInvokedDispatcher.PRIORITY_OVERLAY, back) }
    }

    fun dismiss() {
        if (closing) return
        dispatcher?.unregisterOnBackInvokedCallback(back)
        dispatcher = null
        val shape = morph
        if (shape == null) {
            root.removeView(this)
        } else {
            closing = true
            shape.close { root.removeView(this) }
        }
    }

    fun dismissNow() {
        dispatcher?.unregisterOnBackInvokedCallback(back)
        dispatcher = null
        closing = true
        morph?.cancelAndRestore()
        root.removeView(this)
    }

    /** A glass card of [radius] at [bounds] in the window, with the glass's own shadow or without. */
    fun backdrop(bounds: RectF, radius: Float, shadow: Boolean = false) = GlassBackdrop(context, root, this, bounds, radius, shadow)

    companion object {
        /** The layer for a menu at [bounds] in [anchor]'s window; null while the glass is off or the window is too small for it. */
        fun over(anchor: View, bounds: RectF): GlassMenuLayer? {
            val root = anchor.rootView as? ViewGroup ?: return null
            if (!LiquidGlass.enabled || !anchor.isHardwareAccelerated || !RectF(0f, 0f, root.width.toFloat(), root.height.toFloat()).contains(bounds)) return null
            // Finish any closing submenu transition on the same anchor before the next morph reads anchor.alpha.
            for (i in root.childCount - 1 downTo 0) {
                val existing = root.getChildAt(i) as? GlassMenuLayer ?: continue
                if (existing.morph?.owns(anchor) == true) existing.dismissNow()
            }
            return GlassMenuLayer(root)
        }
    }
}

/** How much larger a pressed control goes: a circle by half as much again, as on iOS, and a long capsule far less. */
internal fun glassPressScale(width: Float, height: Float): Float {
    if (width <= 0f || height <= 0f) return 1f
    return 1f + GlassPress.GROWTH * min(1f, min(width, height) / max(width, height))
}

/** How far a pressed control follows a finger [drag] away: a little at first, and then no further than [reachPx]. */
internal fun glassDragPull(drag: Float, reachPx: Float): Float =
    sign(drag) * reachPx * (1f - exp(-abs(drag) / (reachPx * GlassPress.PULL_EASE)))

/** How far a drag of [distance] stretches a control along itself, as a share. It squeezes the same share across. */
internal fun glassDragStretch(distance: Float, reachPx: Float): Float =
    GlassPress.MAX_STRETCH * (1f - exp(-distance / (reachPx * GlassPress.STRETCH_EASE)))

/**
 * The press of interactive glass, measured frame by frame from iOS. It swells over about 150 ms; a drag barely moves it
 * and stretches it a few percent along the way; let go, it is back in about 85 ms and rebounds. [changed] runs on every
 * step with how far it is pressed and the finger's place on the screen. [content] fades while it is pressed.
 */
internal class GlassPress(
    private val view: View,
    private val content: View? = null,
    private val changed: (amount: Float, rawX: Float, rawY: Float) -> Unit,
) {
    private val density = view.resources.displayMetrics.density
    private val reach = REACH_DP * density
    private var amount = 0f
    private var rawX = 0f
    private var rawY = 0f
    private var downX = 0f
    private var downY = 0f
    private val rise = DesignSpring(this, AMOUNT, RISE, 0.002f)
    private val rebound = DesignSpring(this, AMOUNT, REBOUND, 0.002f)

    init {
        // Its shadow and its press reach past what lays it out.
        view.addOnAttachStateChangeListener(object : View.OnAttachStateChangeListener {
            override fun onViewAttachedToWindow(v: View) = unclip()
            override fun onViewDetachedFromWindow(v: View) = Unit
        })
    }

    fun track(event: MotionEvent) {
        rawX = event.rawX
        rawY = event.rawY
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downX = rawX
                downY = rawY
                rebound.cancel()
                rise.animateTo(1f)
            }
            MotionEvent.ACTION_MOVE -> apply()
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                rise.cancel()
                rebound.animateTo(0f)
            }
        }
    }

    private fun unclip() {
        var parent = view.parent as? ViewGroup
        repeat(CLIP_LEVELS) {
            parent?.clipChildren = false
            parent?.clipToPadding = false
            parent = parent?.parent as? ViewGroup
        }
    }

    private fun setAmount(value: Float) {
        amount = value
        apply()
    }

    private fun apply() {
        val dx = rawX - downX
        val dy = rawY - downY
        val distance = hypot(dx, dy)
        val stretch = if (distance > 0f) glassDragStretch(distance, reach) else 0f
        val along = if (distance > 0f) dx * dx / (distance * distance) else 0f
        val up = amount.coerceAtLeast(0f)
        val scale = 1f + (glassPressScale(view.width.toFloat(), view.height.toFloat()) - 1f) * amount
        view.scaleX = scale * (1f + stretch * (2f * along - 1f) * up)
        view.scaleY = scale * (1f - stretch * (2f * along - 1f) * up)
        view.translationX = glassDragPull(dx, reach) * up
        view.translationY = glassDragPull(dy, reach) * up
        content?.alpha = 1f - CONTENT_FADE * amount.coerceIn(0f, 1f)
        changed(amount.coerceIn(0f, 1f), rawX, rawY)
    }

    companion object {
        const val GROWTH = 0.47f
        const val REACH_DP = 2f
        const val MAX_STRETCH = 0.03f
        const val PULL_EASE = 6f
        const val STRETCH_EASE = 16f
        private const val CONTENT_FADE = 0.7f
        private const val CLIP_LEVELS = 3
        private val RISE = DesignMotion.SpringToken(500f, 0.9f)
        private val REBOUND = DesignMotion.SpringToken(900f, 0.4f)
        private val AMOUNT = object : FloatPropertyCompat<GlassPress>("glassPress") {
            override fun getValue(press: GlassPress) = press.amount
            override fun setValue(press: GlassPress, value: Float) = press.setAmount(value)
        }
    }
}

/**
 * Glass for a control that lies on a plain surface, where nothing passes under it: the same tone, edge and shadow as
 * sampled glass, over a [backdrop] colour, with no host to record the page. [radius] below 0 makes a capsule.
 */
internal class GlassSurface(
    context: Context,
    @ColorRes backdrop: Int,
    private val radius: Float = -1f,
    @ColorRes tint: Int? = null,
) : Drawable() {
    private val density = context.resources.displayMetrics.density
    private val color = context.getColor(backdrop)
    private val paint = Paint()
    private val outputClip = Rect()
    private var pad = 0
    private var lastPressAmount = 0f
    private var lastPressX = 0f
    private var lastPressY = 0f
    private val sheet = GlassSheet(context).apply {
        if (tint == null) {
            followFinger(context)
        } else {
            setTint(context.getColor(tint))
            setPressVeil(TINTED_VEIL)
        }
    }

    /** Colours this glass, as for a control that turns off and on. */
    fun setGlassTint(@ColorInt color: Int) {
        sheet.setTint(color)
        if (!bounds.isEmpty) paint.shader = sheet.solidShader(this.color)
        invalidateSelf()
    }

    fun setPress(amount: Float, x: Float, y: Float) {
        // A finger that has left the glass leaves its light at the nearest edge.
        val cx = x.coerceIn(0f, bounds.width().toFloat()) + pad
        val cy = y.coerceIn(0f, bounds.height().toFloat()) + pad
        if (amount == lastPressAmount && (amount <= 0f || (cx == lastPressX && cy == lastPressY))) return
        lastPressAmount = amount
        lastPressX = cx
        lastPressY = cy
        sheet.setPress(amount, cx, cy)
        if (!bounds.isEmpty) paint.shader = sheet.solidShader(color)
        invalidateSelf()
    }

    override fun onBoundsChange(bounds: Rect) {
        if (bounds.isEmpty) return
        val width = bounds.width()
        val height = bounds.height()
        pad = (GlassOptics.pad(min(width, height) / density) * density).toInt()
        sheet.setShapes(GlassShape(Rect(pad, pad, pad + width, pad + height), if (radius < 0f) min(width, height) / 2f else radius), null, 0, 0, 0f)
        sheet.setLayers(width + pad * 2, height + pad * 2, null)
        sheet.outputClip(outputClip)
        paint.shader = sheet.solidShader(color)
    }

    override fun draw(canvas: Canvas) {
        if (!canvas.isHardwareAccelerated || bounds.isEmpty || paint.shader == null) return
        canvas.withTranslation(bounds.left - pad.toFloat(), bounds.top - pad.toFloat()) {
            drawRect(outputClip, paint)
        }
    }

    override fun setAlpha(alpha: Int) = Unit
    override fun setColorFilter(colorFilter: ColorFilter?) = Unit
    @Deprecated("Deprecated in Java")
    override fun getOpacity() = PixelFormat.TRANSLUCENT

    private companion object {
        /** Set so a pressed button reads as an iOS prominent one on screen, about a third of the way to white. */
        const val TINTED_VEIL = 0.25f
    }
}

/** A row of glass buttons that presses as one, whichever of them the finger is on. */
class GlassCapsule(context: Context) : LinearLayout(context) {
    private var press: GlassPress? = null

    /** Makes this glass over [backdrop] while the experimental glass is on; otherwise it runs [plain]. */
    fun glassOver(@ColorRes backdrop: Int, plain: GlassCapsule.() -> Unit) {
        press = glassControl(backdrop) ?: run { plain(); null }
    }

    override fun dispatchTouchEvent(event: MotionEvent): Boolean {
        press?.track(event)
        return super.dispatchTouchEvent(event)
    }
}

/** Gives this view glass over [backdrop] and returns its press, or null while the experimental glass is off. */
internal fun View.glassControl(
    @ColorRes backdrop: Int,
    content: View? = null,
    @ColorRes tint: Int? = null,
): GlassPress? {
    if (!LiquidGlass.enabled) return null
    val surface = GlassSurface(context, backdrop, tint = tint)
    background = surface
    val origin = IntArray(2)
    return GlassPress(this, content) { amount, rawX, rawY ->
        getLocationOnScreen(origin)
        surface.setPress(amount, rawX - origin[0], rawY - origin[1])
    }
}
