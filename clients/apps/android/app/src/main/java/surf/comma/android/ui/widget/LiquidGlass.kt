package surf.comma.android.ui.widget

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.ColorMatrix
import android.graphics.ColorMatrixColorFilter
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
 * What a glass node shows its shader: the page under the glass, and in rows under that picture blurred copies of
 * it, kept small. Each copy is a node of its own with its blur, so only that small picture is blurred. The page is
 * drawn once, at half its size, and both the picture and the copies are made from that: the system's glass shows
 * the page at half its size too, so a hairline under it is as soft as under the system's.
 */
internal class GlassLayers(private val density: Float) {
    /** The page at half its size, drawn once into a layer. */
    private val half = RenderNode("glass-half").apply { setUseCompositingLayer(true, null) }
    private val fill = RenderNode("glass-fill")
    private val low = RenderNode("glass-low")
    private val high = RenderNode("glass-high")
    private val glow = RenderNode("glass-glow")
    private val edge = RenderNode("glass-edge")
    /** Where each copy lies in the node, in px: left, top, width, height. A width of 0 is no copy. */
    val fillCell = FloatArray(4)
    val lowCell = FloatArray(4)
    val highCell = FloatArray(4)
    val glowCell = FloatArray(4)
    val edgeCell = FloatArray(4)
    /** The widths of the two kept blurs in dp, 0 while there are none. */
    var lowSigma = 0f
        private set
    var highSigma = 0f
        private set

    /**
     * Lays the copies out under a picture [width] by [height] px, for a glass [panel] far a panel whose smaller side
     * is [sideDp]. Returns how high the node is with them.
     */
    fun layout(width: Int, height: Int, panel: Float, sideDp: Float): Int {
        // Align the half-size source to the coarsest blur cell (8 px) so every reduced copy is covered to its last
        // pixel and never blurs a transparent edge back into the bottom or right of a morphing panel.
        val alignedWidth = ((width + GlassOptics.GLOW_CELL - 1) / GlassOptics.GLOW_CELL) * GlassOptics.GLOW_CELL
        val alignedHeight = ((height + GlassOptics.GLOW_CELL - 1) / GlassOptics.GLOW_CELL) * GlassOptics.GLOW_CELL
        val cellWidth = alignedWidth / GlassOptics.CELL
        val cellHeight = alignedHeight / GlassOptics.CELL
        val top = height + GAP
        half.setPosition(0, 0, alignedWidth / 2, alignedHeight / 2)
        place(fill, fillCell, 0, top, cellWidth, cellHeight, GlassOptics.FILL_SIGMA_DP, GlassOptics.CELL)
        val blurs = GlassOptics.blurs(panel, density)
        lowSigma = blurs?.first ?: 0f
        highSigma = blurs?.second ?: 0f
        if (blurs == null) lowCell.fill(0f) else place(low, lowCell, cellWidth + GAP, top, cellWidth, cellHeight, blurs.first, GlassOptics.CELL)
        if (highSigma <= 0f) highCell.fill(0f) else place(high, highCell, (cellWidth + GAP) * 2, top, cellWidth, cellHeight, highSigma, GlassOptics.CELL)
        if (panel < GlassOptics.GLOW_FROM) {
            glowCell.fill(0f)
        } else {
            // Smaller still: it holds no detail, and the row stays within the picture's width.
            place(glow, glowCell, (cellWidth + GAP) * 3, top, alignedWidth / GlassOptics.GLOW_CELL,
                alignedHeight / GlassOptics.GLOW_CELL, GlassOptics.GLOW_SIDE_SHARE * sideDp, GlassOptics.GLOW_CELL)
        }
        // In a row of its own: the first is as wide as the picture.
        val second = top + cellHeight + GAP
        place(edge, edgeCell, 0, second, cellWidth, cellHeight, GlassOptics.EDGE_SIGMA_DP, GlassOptics.CELL)
        return second + cellHeight + GAP
    }

    private fun place(node: RenderNode, cell: FloatArray, left: Int, top: Int, width: Int, height: Int, sigmaDp: Float, scale: Int) {
        node.setPosition(left, top, left + width, top + height)
        cell[0] = left.toFloat()
        cell[1] = top.toFloat()
        cell[2] = width.toFloat()
        cell[3] = height.toFloat()
        val radius = GlassOptics.blurRadius(GlassOptics.cellSigma(sigmaDp * density, scale))
        // Clamp, not decal: the copy's edge must not blur into transparency.
        node.setRenderEffect(if (radius > 0.05f) RenderEffect.createBlurEffect(radius, radius, Shader.TileMode.CLAMP) else null)
    }

    /**
     * Records the picture, [width] by [height] px, and its copies into [recording], the node's own. [draw] draws
     * the page from the node's origin. Each copy halves the half-size page again: a px of a copy is then the mean
     * of the px it stands for, where one reading at a quarter of the size would skip three in four of them.
     */
    fun record(recording: Canvas, width: Int, height: Int, draw: (Canvas) -> Unit) {
        val canvas = half.beginRecording()
        try {
            canvas.scale(0.5f, 0.5f)
            draw(canvas)
        } finally { half.endRecording() }
        recording.save()
        recording.clipRect(0, 0, width, height)
        recording.scale(2f, 2f)
        recording.drawRenderNode(half)
        recording.restore()
        copy(fill, fillCell, GlassOptics.CELL, recording)
        copy(low, lowCell, GlassOptics.CELL, recording)
        copy(high, highCell, GlassOptics.CELL, recording)
        copy(glow, glowCell, GlassOptics.GLOW_CELL, recording)
        copy(edge, edgeCell, GlassOptics.CELL, recording)
    }

    private fun copy(node: RenderNode, cell: FloatArray, scale: Int, recording: Canvas) {
        if (cell[2] <= 0f) return
        val canvas = node.beginRecording()
        try {
            canvas.scale(2f / scale, 2f / scale)
            canvas.drawRenderNode(half)
        } finally { node.endRecording() }
        recording.drawRenderNode(node)
    }

    private companion object {
        /** Between the copies, so one is not read into its neighbour. */
        const val GAP = 4
    }
}

/**
 * The outline of a glass shape for a shader: a rounded rectangle's distance, and what the system's corners add to
 * it. Theirs leave the straight side 0.43 of a radius before a circle would and join the circle 0.63 of a radius in,
 * at most 0.017 of a radius inside it: measured on the system's shapes of five radii. A circle and the ends of a
 * capsule, which have no straight side to leave, stay round.
 */
private const val GLASS_SHAPES = """
    float rounded(float2 p, float4 box, float radius) {
        float2 center = (box.xy + box.zw) * 0.5;
        float2 half_size = (box.zw - box.xy) * 0.5;
        float2 q = abs(p - center) - half_size + radius;
        return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
    }

    // How far inside its circle the system's corner runs, as a share of the radius, `along` radii from where
    // the circle would leave the straight side: it leaves the side early and joins the circle late.
    float ease(float along) {
        float turn = cos(clamp((along - 0.1) / 1.06, -0.5, 0.5) * 3.14159265);
        return 0.017 * turn * turn;
    }

    // What the system's corners add to a circular corner's distance: nothing on a circle or a capsule's ends,
    // where a side has no straight run to leave.
    float eased(float2 p, float4 box, float radius) {
        float2 center = (box.xy + box.zw) * 0.5;
        float2 half_size = (box.zw - box.xy) * 0.5;
        float r = max(radius, 0.001);
        float2 q = abs(p - center) - half_size + radius;
        float2 room = clamp((half_size - radius) / (0.45 * r), float2(0.0), float2(1.0));
        float alongX = q.y > 0.0 ? (q.x > 0.0 ? atan(q.x / q.y) : q.x / r) : 1.6;
        float alongY = q.x > 0.0 ? (q.y > 0.0 ? atan(q.y / q.x) : q.y / r) : 1.6;
        return r * (room.x * ease(alongX) + room.y * ease(alongY));
    }
"""

/**
 * The system's regular glass for one node, as a shader with its look. Every change to it takes a new [effect]: a
 * [RenderEffect] keeps the uniforms it was made with. Shapes are given in the node's own coordinates.
 *
 * The node holds what lies under the glass, sharp, and under that [GlassLayers]' blurred copies. With no copies the
 * glass lies on a plain surface and tones that.
 */
internal class GlassSheet(context: Context, shadow: Boolean = true) {
    private val shader = RuntimeShader(SHADER)
    private val density = context.resources.displayMetrics.density

    init {
        shader.setFloatUniform("density", density)
        shader.setFloatUniform("night", if (context.resources.configuration.isNightModeActive) 1f else 0f)
        shader.setFloatUniform("shadow", if (shadow) 1f else 0f)
        shader.setFloatUniform("lineWidth", LINE_WIDTH_DP * density)
        shader.setFloatUniform("glow", GLOW_RADIUS_DP * density)
        shader.setFloatUniform("glowAmount", GLOW_AMOUNT)
        shader.setFloatUniform("pressDim", 0f)
        shader.setFloatUniform("arcAmount", 0f)
        setTint(Color.TRANSPARENT)
        setPressVeil(0f)
        setPress(0f, 0f, 0f)
        setLayers(0, 0, null)
    }

    /**
     * Makes a press a light that follows the finger. The surface whitens, as on iOS. Page white is as bright as the glass
     * can go, so the light shows along the outline, against a rim that sinks a little away from the finger. With [whole]
     * false only the glass near the finger answers, for a group where the finger is on one member.
     */
    fun followFinger(context: Context, whole: Boolean = true) {
        val night = context.resources.configuration.isNightModeActive
        shader.setFloatUniform("glow", FINGER_GLOW_DP * density)
        shader.setFloatUniform("glowAmount", if (night) FINGER_LIGHT_NIGHT else 1f)
        shader.setFloatUniform("pressDim", if (night || !whole) 0f else FINGER_DIM)
        if (!night && whole) setPressVeil(FINGER_VEIL)
        shader.setFloatUniform("arcAmount", if (night) FINGER_ARC_NIGHT else 1f)
    }

    /** Colours the glass: a solid colour for a tinted control, clear for plain glass. */
    fun setTint(@ColorInt color: Int) = shader.setColorUniform("tint", color)

    /** How much whiter the whole glass goes under a press, as the iOS tab bar does while its indicator is lifted. */
    fun setPressVeil(amount: Float) = shader.setFloatUniform("pressVeil", amount)

    /** At most two shapes: a pair the shader melts together across [blendPx]. Each is toned by its own size. */
    fun setShapes(first: GlassShape, second: GlassShape?, originX: Int, originY: Int, blendPx: Float) {
        fun box(shape: GlassShape) = shape.bounds.run {
            floatArrayOf((left - originX).toFloat(), (top - originY).toFloat(), (right - originX).toFloat(), (bottom - originY).toFloat())
        }
        fun side(shape: GlassShape) = min(shape.bounds.width(), shape.bounds.height()) / density
        shader.setFloatUniform("shapeA", box(first))
        shader.setFloatUniform("radiusA", first.radius)
        shader.setFloatUniform("shapeB", box(second ?: first))
        shader.setFloatUniform("radiusB", (second ?: first).radius)
        shader.setFloatUniform("hasB", if (second == null) 0f else 1f)
        shader.setFloatUniform("blend", if (second == null) 0f else blendPx)
        shader.setFloatUniform("side", side(first), side(second ?: first))
    }

    /** The node's picture is [width] by [height] px, with [layers]' copies under it, or none on a plain surface. */
    fun setLayers(width: Int, height: Int, layers: GlassLayers?) {
        shader.setFloatUniform("source", width.toFloat(), height.toFloat())
        shader.setFloatUniform("fillCell", layers?.fillCell ?: NONE)
        shader.setFloatUniform("lowCell", layers?.lowCell ?: NONE)
        shader.setFloatUniform("highCell", layers?.highCell ?: NONE)
        shader.setFloatUniform("glowCell", layers?.glowCell ?: NONE)
        shader.setFloatUniform("edgeCell", layers?.edgeCell ?: NONE)
        shader.setFloatUniform("sigmas", layers?.lowSigma ?: 0f, layers?.highSigma ?: 0f)
    }

    /** [amount] from 0 to 1 of a press at ([x], [y]). */
    fun setPress(amount: Float, x: Float, y: Float) {
        shader.setFloatUniform("press", amount)
        shader.setFloatUniform("touch", x, y)
    }

    fun effect(): RenderEffect = RenderEffect.createRuntimeShaderEffect(shader, "content")

    private companion object {
        val NONE = FloatArray(4)
        const val LINE_WIDTH_DP = 0.7f
        const val GLOW_RADIUS_DP = 56f
        const val GLOW_AMOUNT = 0.22f
        const val FINGER_GLOW_DP = 30f
        const val FINGER_DIM = 0.08f
        const val FINGER_VEIL = 0.75f
        const val FINGER_LIGHT_NIGHT = 0.16f
        const val FINGER_ARC_NIGHT = 0.6f

        /**
         * The system's regular glass, measured against it shape by shape over uniform colours and patterns, light and
         * dark. What shows through a point is what lies under it: sharp for a control, blurred by more towards the
         * middle for a panel; laid half over a wide blur of itself and then lightened by that blur (darkened, at
         * night), so fine detail fades and colour stays; then toned by the glass's own curve, which lifts black and
         * holds white (at night it lifts black a little and sinks white). In a band along the outline each point
         * shows what lies further in along the normal, by a quarter circle's bevel, and the outermost dp of it
         * shows instead what lies outside the glass. The edge is lit from above and below through the system's own
         * colour matrix, a shadow of the outline lies inside along the top, a dark line runs round the sides just
         * outside, and a soft shadow falls below. The corners are the system's, which leave their straight sides
         * before a circle would.
         */
        val SHADER = """
            uniform shader content;
            uniform float4 shapeA;
            uniform float4 shapeB;
            uniform float radiusA;
            uniform float radiusB;
            uniform float hasB;
            uniform float blend;
            uniform float2 side;
            uniform float density;
            uniform float night;
            uniform float2 source;
            uniform float4 fillCell;
            uniform float4 lowCell;
            uniform float4 highCell;
            uniform float4 glowCell;
            uniform float4 edgeCell;
            uniform float2 sigmas;
            uniform float shadow;
            layout(color) uniform half4 tint;
            uniform float pressVeil;
            uniform float press;
            uniform float2 touch;
            uniform float glow;
            uniform float glowAmount;
            uniform float pressDim;
            uniform float arcAmount;
            uniform float lineWidth;

            const float3 LUMA = float3(0.2126, 0.7152, 0.0722);
            const float CELL = 4.0;
            const float GLOW_CELL = 8.0;
            const float ARC_REACH = 1.9;
            const float RIM_SHADE = 10.0;
            const float EDGE_SHARE = 0.6;
            const float EDGE_DEPTH = 1.0;
            const float EDGE_REACH = 0.875;

            $GLASS_SHAPES
            // The shapes with circular corners: for the slope, which the corners' easing barely turns, and the shadows.
            float field(float2 p) {
                float a = rounded(p, shapeA, radiusA);
                if (hasB < 0.5) return a;
                float b = rounded(p, shapeB, radiusB);
                if (blend <= 0.0) return min(a, b);
                float h = max(blend - abs(a - b), 0.0) / blend;
                return min(a, b) - h * h * blend * 0.25;
            }

            // The normal distribution's share below x.
            float below(float x) {
                float z = abs(x) * 0.70710678;
                float k = 1.0 / (1.0 + 0.47047 * z);
                float tail = k * (0.3480242 + k * (-0.0958798 + k * 0.7478556)) * exp(-z * z);
                return x < 0.0 ? 0.5 * tail : 1.0 - 0.5 * tail;
            }

            // How much of a light reaches an edge that faces it by the cosine `facing`, for a light `width` degrees wide.
            float lit(float facing, float width) {
                float off = acos(clamp(facing, 0.0, 1.0)) * 57.29578;
                return pow(clamp(1.0 - off / width, 0.0, 1.0), 1.3333);
            }

            float3 sharp(float2 q) {
                return content.eval(clamp(q, float2(0.5), source - 0.5)).rgb;
            }

            // A blurred copy, kept at one part in `scale`, at the place q of the picture: read between its four
            // nearest points, whatever the sampling the platform gives.
            float3 reduced(float2 q, float4 box, float scale) {
                float2 at = clamp(q / scale - 0.5, float2(0.0), box.zw - 1.001);
                float2 base = floor(at);
                float2 f = at - base;
                float2 o = box.xy + base + 0.5;
                float3 upper = mix(content.eval(o).rgb, content.eval(o + float2(1.0, 0.0)).rgb, f.x);
                float3 lower = mix(content.eval(o + float2(0.0, 1.0)).rgb, content.eval(o + float2(1.0, 1.0)).rgb, f.x);
                return mix(upper, lower, f.y);
            }

            float3 cell(float2 q, float4 box) {
                return reduced(q, box, CELL);
            }

            // The glass's own tone, fitted on 140 colours a shape: t and t2 are how far the shape is a panel.
            float3 face(float3 c, float t, float t2) {
                float luma = dot(c, LUMA);
                float3 chroma = c - luma;
                if (night > 0.5) {
                    float ease = 0.4 + 0.25 * t2;
                    float sink = clamp(1.0 - luma / 0.69, 0.0, 1.0);
                    float grey = 0.1247 + luma * (1.0 - ease * luma - 0.16 * t * sink * sink);
                    float gain = (1.2942 - 0.086 * t) * (1.0 + luma * (-0.279 - 0.2 * t2 + 0.22 * t - (0.047 + 0.06 * t2 + 0.18 * t) * luma));
                    return clamp(grey + chroma * gain, 0.0, 1.0);
                }
                float grey = 0.5205 + 0.0134 * t + luma * (0.5014 + 0.0352 * t + luma * (-0.0278 + 0.0555 * t - (0.0014 + 0.0994 * t) * luma));
                float gain = 0.9595 + 0.0148 * t + luma * (-0.0448 + 0.0059 * t + (0.0030 + 0.1151 * t) * luma);
                return clamp(grey + chroma * gain, 0.0, 1.0);
            }

            // The colour the lit edge turns the glass towards.
            float3 vibrant(float3 c) {
                return float3(dot(c, float3(1.1202, -0.1894, -0.0190)), dot(c, float3(-0.0563, 0.9871, -0.0191)),
                    dot(c, float3(-0.0563, -0.1893, 1.1574))) + 0.1471;
            }

            half4 main(float2 p) {
                // Under the picture lie only the copies.
                if (p.y >= source.y) return half4(0.0);
                float a = rounded(p, shapeA, radiusA) + eased(p, shapeA, radiusA);
                float d = a;
                float mine = 1.0;
                if (hasB > 0.5) {
                    float b = rounded(p, shapeB, radiusB) + eased(p, shapeB, radiusB);
                    if (blend > 0.0) {
                        float h = max(blend - abs(a - b), 0.0) / blend;
                        d = min(a, b) - h * h * blend * 0.25;
                        mine = clamp(0.5 + 0.5 * (b - a) / blend, 0.0, 1.0);
                    } else {
                        d = min(a, b);
                        mine = a <= b ? 1.0 : 0.0;
                    }
                }
                float m = mix(side.y, side.x, mine);
                float t = clamp((m - 64.0) / 96.0, 0.0, 1.0);
                float t2 = clamp((m - 64.0) / 40.0, 0.0, 1.0);
                float2 slope = float2(field(p + float2(1.0, 0.0)) - field(p - float2(1.0, 0.0)),
                                      field(p + float2(0.0, 1.0)) - field(p - float2(0.0, 1.0)));
                float steep = length(slope);
                float2 n = steep > 0.0001 ? slope / steep : float2(0.0, -1.0);
                float deep = -d / density;
                // An edge along the pixels is crisp; one across them is as wide as a pixel is across it.
                float cover = clamp(0.5 - d / (abs(n.x) + abs(n.y)), 0.0, 1.0);
                // The outline moved 8 down: the shadow it casts on the page, and inside on the glass.
                float dropped = field(p - float2(0.0, 8.0 * density)) / density;

                half4 around = half4(0.0);
                if (cover < 1.0) {
                    // Each shape casts its own soft shadow by its own size so a panel's wide shadow flows naturally
                    // round a smaller neighbour instead of cutting off along their midline.
                    float tA = clamp((side.x - 64.0) / 96.0, 0.0, 1.0);
                    float dropA = rounded(p - float2(0.0, 8.0 * density), shapeA, radiusA) / density;
                    float shade = shadow * 0.3 * (0.04 + (night > 0.5 ? 0.56 : 0.36) * tA) * (1.0 - below(dropA / (4.0 + 20.0 * tA)));
                    if (hasB > 0.5) {
                        float tB = clamp((side.y - 64.0) / 96.0, 0.0, 1.0);
                        float dropB = rounded(p - float2(0.0, 8.0 * density), shapeB, radiusB) / density;
                        float shadeB = shadow * 0.3 * (0.04 + (night > 0.5 ? 0.56 : 0.36) * tB) * (1.0 - below(dropB / (4.0 + 20.0 * tB)));
                        shade = 1.0 - (1.0 - shade) * (1.0 - shadeB);
                    }
                    float3 keep = float3(1.0 - shade);
                    float3 page = float3(0.0);
                    if (deep > -0.85) {
                        page = sharp(p);
                        float3 wide = fillCell.z > 0.0 ? cell(p, fillCell) : page;
                        float turn = asin(clamp(abs(n.y), 0.0, 1.0)) * 57.29578;
                        float least = night > 0.5 ? 0.0 : 0.35;
                        float line = (least + (1.0 - least) * clamp((75.0 - turn) / 55.0, 0.0, 1.0)) * clamp(1.12 + 1.344 * min(deep, 0.0), 0.0, 1.0);
                        // The line is the page times its own blur: next to nothing on a dark page, a grey thread on a light one.
                        float3 ring = 0.65 * wide;
                        if (night > 0.5) ring *= clamp(1.0 - 1.15 * (dot(wide, LUMA) - 0.55), 0.0, 1.0);
                        keep *= 1.0 - line * (1.0 - ring);
                    }
                    float alpha = 1.0 - min(keep.r, min(keep.g, keep.b));
                    around = half4(half3(page * (keep - 1.0 + alpha)), half(alpha));
                }
                if (cover <= 0.0) return around;

                // In the rim, look inward along the normal by a quarter circle's bevel.
                float amount = min(m * 0.5, 60.0) * density;
                float height = min(m * 0.25, 20.0) * density;
                float u = 1.0 - clamp(-d / height, 0.0, 1.0);
                float2 q = p - n * (amount * (1.0 - sqrt(max(1.0 - u * u, 0.0))));
                float3 c = sharp(q);
                if (lowCell.z > 0.0) {
                    // A panel's blur: widest at the middle and less by the edge.
                    float o0 = 0.68 * t;
                    float o1 = 0.48 * t;
                    float mid = m * 0.5;
                    float opacity = o0 + (o1 - o0) * clamp((mid - deep) / max(mid - 1.0, 0.001), 0.0, 1.0);
                    float v = 100.0 * opacity * opacity;
                    float v1 = sigmas.x * sigmas.x;
                    c = mix(c, cell(q, lowCell), clamp(v / max(v1, 0.0001), 0.0, 1.0));
                    if (highCell.z > 0.0) c = mix(c, cell(q, highCell), clamp((v - v1) / max(sigmas.y * sigmas.y - v1, 0.0001), 0.0, 1.0));
                }
                // The wide blur lies flat under what the rim bends: it is read where the point is, not where it looks.
                float3 wide = fillCell.z > 0.0 ? cell(p, fillCell) : c;
                c = mix(c, wide, 0.5);
                c = mix(c, night > 0.5 ? min(c, wide) : max(c, wide), 0.9);
                // The outermost dp looks outward, by the system's own amount for the shape's size: it shows the page
                // from outside the glass, a little blurred, at the share the system gives its refraction.
                float line = EDGE_SHARE * clamp(1.0 - deep / EDGE_DEPTH, 0.0, 1.0);
                if (edgeCell.z > 0.0 && line > 0.0) c = mix(c, cell(p + n * (max(16.0, 0.25 * m) * EDGE_REACH * density), edgeCell), line);
                float3 color = face(c, t, t2);
                // A panel takes in a little of the glow of its surroundings: the glass over a very wide blur of them.
                if (glowCell.z > 0.0) color = mix(color, face(reduced(p, glowCell, GLOW_CELL), t, t2), 0.1 * t * t);
                color = mix(color, float3(tint.rgb), float(tint.a));
                // A press lifts the glass towards the light.
                color = mix(color, float3(1.0), pressVeil * press);
                // The outline's shadow on the glass: its stroke 4 wide, blurred by 5.
                color *= 1.0 - 0.06 * (below((dropped + 2.0) / 5.0) - below((dropped - 2.0) / 5.0));
                // The lit edge: a thin core and a wider glow, from a light above and one below.
                float facing = abs(n.y);
                float far = clamp(1.0 - deep / 8.7, 0.0, 1.0);
                float edge = 1.45 * lit(facing, 80.0) * clamp(1.0 - deep / 1.24, 0.0, 1.0) + 0.374 * lit(facing, 58.0) * far * far;
                color = clamp(color + edge * (vibrant(color) - color), 0.0, 1.0);

                if (press > 0.0) {
                    float inside = -d;
                    float away = length(p - touch) / glow;
                    float light = exp(-away * away);
                    // The surface only ever brightens. The far rim sinks a little instead, so the near rim reads as lit.
                    color *= 1.0 - pressDim * press * (1.0 - light) * (1.0 - smoothstep(0.0, lineWidth * RIM_SHADE, inside));
                    color = mix(color, float3(1.0), glowAmount * press * light);
                    // A fingertip hides the light under it, so the outline carries it out past the finger.
                    float arc = away / ARC_REACH;
                    color = mix(color, float3(1.0), arcAmount * press * exp(-arc * arc)
                        * (1.0 - smoothstep(lineWidth * 1.5, lineWidth * 5.0, inside)));
                }
                return around * half(1.0 - cover) + half4(half3(color * cover), half(cover));
            }
        """.trimIndent()
    }
}

/**
 * Draws a [GlassMark] as the system draws a selection: the finished glass under it, blurred within the selection's
 * own bounds, then through the system's colour matrix, in the selection's shape. Blurring what the glass shows before
 * the glass tones it gives another level over fine detail, where the glass lifts dark lines out of a light page.
 */
internal class GlassSelection(context: Context) {
    private val density = context.resources.displayMetrics.density
    private val node = RenderNode("glass-selection")
    private val mask = RuntimeShader(MASK)
    private val toned: RenderEffect
    private var placed: GlassMark? = null
    private var placedLeft = 0
    private var placedTop = 0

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
        if (mark != placed || left != placedLeft || top != placedTop || !node.hasDisplayList()) {
            node.setPosition(0, 0, ceil(mark.bounds.right).toInt() - x, ceil(mark.bounds.bottom).toInt() - y)
            node.alpha = mark.alpha.coerceIn(0f, 1f)
            mask.setFloatUniform("box", mark.bounds.left - x, mark.bounds.top - y, mark.bounds.right - x, mark.bounds.bottom - y)
            mask.setFloatUniform("radius", mark.radius)
            node.setRenderEffect(RenderEffect.createChainEffect(RenderEffect.createRuntimeShaderEffect(mask, "content"), toned))
            val recording = node.beginRecording()
            try {
                recording.translate((left - x).toFloat(), (top - y).toFloat())
                recording.drawRenderNode(glass)
            } finally { node.endRecording() }
            placed = mark
            placedLeft = left
            placedTop = top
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

        /** Keeps what lies inside the selection's shape. */
        val MASK = """
            uniform shader content;
            uniform float4 box;
            uniform float radius;
            $GLASS_SHAPES
            half4 main(float2 p) {
                return content.eval(p) * half(clamp(0.5 - rounded(p, box, radius) - eased(p, box, radius), 0.0, 1.0));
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
    dispersion: Float = DISPERSION,
    private val highlightDp: Float = HIGHLIGHT_DP,
    /** A band with a solid part, for a large clear shape: a soft tail would haze what it magnifies. */
    clearEdge: Boolean = false,
    private val depthShare: Float = 1f,
    private val sideShare: Float = 0f,
    private val ringShare: Float = 0f,
    private val bandShare: Float = 1f,
    flare: Float = 0f,
    private val paleFringe: Float = 0f,
    lineShare: Float = 1f,
    rimShare: Float = 1f,
    private val iridescence: Float = 0f,
    private val innerShadow: Float = 0f,
    private val inset: Float = INSET,
    shadowReachDp: Float = SHADOW_REACH_DP,
    shadowDropDp: Float = SHADOW_DROP_DP,
) {
    private val shader = RuntimeShader(SHADER)
    private val density = context.resources.displayMetrics.density
    @ColorInt private val tint = context.getColor(tint)
    private val rim = channels(context.getColor(R.color.token_glass_rim)).also { it[3] *= rimShare }
    private val line = channels(context.getColor(R.color.token_glass_line)).also { it[3] *= lineShare }
    /** How much of a glass it is; see [setStrength]. */
    private var strength = 1f
    private var depth = 0f

    init {
        shader.setFloatUniform("lineWidth", LINE_WIDTH_DP * density)
        shader.setFloatUniform("clearEdge", if (clearEdge) 1f else 0f)
        shader.setFloatUniform("dispersion", dispersion)
        shader.setFloatUniform("flare", flare)
        shader.setFloatUniform("shadowReach", shadowReachDp * density)
        shader.setFloatUniform("shadowDrop", shadowDropDp * density)
        setStrength(1f)
        setZoom(1f, 0f, 0f)
        setEnds(0f, 0f)
    }

    /** How far, from 0 to 1, the lens's left and right ends hang past the ends of what it lies on. */
    fun setEnds(left: Float, right: Float) {
        shader.setFloatUniform("endLeft", left)
        shader.setFloatUniform("endRight", right)
    }

    /** Shows what lies under the glass [zoom] times larger, about ([x], [y]). */
    fun setZoom(zoom: Float, x: Float, y: Float) {
        shader.setFloatUniform("zoom", zoom)
        shader.setFloatUniform("zoomCenter", x, y)
    }

    /**
     * How much of a glass this is, from 0, where it shows what lies under it untouched, to 1: for glass that forms out
     * of something flat and goes back into it, as a selection lifting into a lens. Its bending, its edge, its tint and
     * its shadow come and go together.
     */
    fun setStrength(share: Float) {
        strength = share.coerceIn(0f, 1f)
        shader.setColorUniform("tint", faded(tint))
        shader.setFloatUniform("rim", rim[0], rim[1], rim[2], rim[3] * strength)
        shader.setFloatUniform("line", line[0], line[1], line[2], line[3] * strength)
        shader.setFloatUniform("shadow", shadow * strength)
        shader.setFloatUniform("innerShadow", innerShadow * strength)
        shader.setFloatUniform("inset", inset * strength)
        shader.setFloatUniform("iridescence", iridescence * strength)
        shader.setFloatUniform("paleFringe", paleFringe * strength)
        shader.setFloatUniform("cyan", CLEAR_CYAN * strength)
        bend()
    }

    private fun faded(@ColorInt color: Int): Int =
        if (strength >= 1f) color else (color and 0x00FFFFFF) or ((Color.alpha(color) * strength).roundToInt() shl 24)

    private fun bend() {
        shader.setFloatUniform("depth", depth * depthShare * strength)
        shader.setFloatUniform("sideDepth", depth * sideShare * strength)
        shader.setFloatUniform("ring", depth * ringShare * strength)
    }

    /** At most two shapes: a pair the shader melts together across [blendPx]. */
    fun setShapes(first: GlassShape, second: GlassShape?, originX: Int, originY: Int, blendPx: Float) {
        fun box(shape: GlassShape) = shape.bounds.run {
            floatArrayOf((left - originX).toFloat(), (top - originY).toFloat(), (right - originX).toFloat(), (bottom - originY).toFloat())
        }
        shader.setFloatUniform("shapeA", box(first))
        shader.setFloatUniform("radiusA", first.radius)
        shader.setFloatUniform("shapeB", box(second ?: first))
        shader.setFloatUniform("radiusB", (second ?: first).radius)
        shader.setFloatUniform("blend", if (second == null) 0f else blendPx)
        val thickness = min(first.bounds.height(), second?.bounds?.height() ?: first.bounds.height()).toFloat()
        shader.setFloatUniform("highlight", min(thickness * HIGHLIGHT_SHARE, highlightDp * density))
        val insetReach = min(thickness * INSET_SHARE, INSET_REACH_DP * density)
        shader.setFloatUniform("insetReach", insetReach)
        shader.setFloatUniform("insetDrop", insetReach * INSET_DROP)
        shader.setFloatUniform("band", glassBand(thickness, MAX_BAND_DP * density) * bandShare)
        depth = glassDepth(thickness, MAX_DEPTH_DP * density)
        bend()
    }

    fun effect(): RenderEffect = RenderEffect.createRuntimeShaderEffect(shader, "content")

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

        /**
         * Measured against the iOS system glass on the same content. In a band along the outline each point shows
         * what lies further in along the outline's normal, reaching furthest at the outline, so what lies under the
         * rim stretches and folds; past the band the glass is flat. Red reaches a little further than green and blue
         * a little less. The veil is a plain mix that leaves greys grey and turns blue a little towards cyan, as the
         * system's does. The outline is lit along its top and bottom and shaded along its sides. Outside the shapes
         * only the shadow is drawn.
         */
        val SHADER = """
            uniform shader content;
            uniform float4 shapeA;
            uniform float4 shapeB;
            uniform float radiusA;
            uniform float radiusB;
            uniform float blend;
            uniform float band;
            uniform float depth;
            uniform float sideDepth;
            uniform float ring;
            uniform float endLeft;
            uniform float endRight;
            uniform float dispersion;
            uniform float iridescence;
            uniform float paleFringe;
            const float FLARE_SPLIT = 0.1;
            uniform float flare;
            uniform float innerShadow;
            uniform float inset;
            uniform float insetReach;
            uniform float insetDrop;
            uniform float zoom;
            uniform float2 zoomCenter;
            uniform float cyan;
            layout(color) uniform half4 tint;
            uniform float4 rim;
            uniform float4 line;
            uniform float lineWidth;
            uniform float clearEdge;
            const float HIGHLIGHT_TAIL = 0.8;
            uniform float highlight;
            uniform float shadow;
            uniform float shadowReach;
            uniform float shadowDrop;

            float rounded(float2 p, float4 box, float radius) {
                float2 center = (box.xy + box.zw) * 0.5;
                float2 half_size = (box.zw - box.xy) * 0.5;
                float2 q = abs(p - center) - half_size + radius;
                return length(max(q, float2(0.0))) + min(max(q.x, q.y), 0.0) - radius;
            }

            float field(float2 p) {
                float a = rounded(p, shapeA, radiusA);
                if (blend <= 0.0) return a;
                float b = rounded(p, shapeB, radiusB);
                float h = max(blend - abs(a - b), 0.0) / blend;
                return min(a, b) - h * h * blend * 0.25;
            }

            half4 main(float2 p) {
                float d = field(p);
                float cover = clamp(0.5 - d, 0.0, 1.0);
                if (cover <= 0.0) {
                    float fall = 1.0 - smoothstep(0.0, shadowReach, field(p - float2(0.0, shadowDrop)));
                    return half4(0.0, 0.0, 0.0, half(shadow * fall * fall));
                }

                float reach = depth;
                float t = clamp(1.0 + d / band, 0.0, 1.0);
                float2 zoomed = zoomCenter + (p - zoomCenter) / zoom;
                float3 color;
                float2 outward = float2(0.0, -1.0);
                float over = 0.0;
                if (t <= 0.0) {
                    color = content.eval(zoomed).rgb;
                } else {
                    float2 gradient = float2(field(p + float2(1.0, 0.0)) - field(p - float2(1.0, 0.0)),
                                             field(p + float2(0.0, 1.0)) - field(p - float2(0.0, 1.0)));
                    float size = length(gradient);
                    if (size > 0.0001) outward = gradient / size;
                    // A rim that looks outward does so along the top and bottom only, over the shape's straight run. Its
                    // round ends look inward, so what passes under them stretches and splits as it reaches the outline.
                    float top = smoothstep(0.5, 0.99, outward.y * outward.y);
                    float shift = (reach < 0.0 ? mix(sideDepth, reach, top) : reach) * t * t;
                    // One lens, read off the iOS bar. Its middle magnifies. Where its outline lies over the bar's edge, or runs along
                    // it, it looks outward, so the bar's own outline comes in as one unbroken ring with the page and the bar's
                    // shadow outside it. Elsewhere its round ends look further in along the normal, so what passes under them
                    // is stretched and fans out along the outline. Nothing in it ever shrinks.
                    float2 q = ring > 0.0 ? zoomed : mix(zoomed, p, t);
                    if (ring > 0.0) {
                        over = max(top, outward.x < 0.0 ? endLeft : endRight);
                        shift = mix(sideDepth * t * t * (2.0 - t), -ring * t * t, over);
                        q = mix(q, p, over * smoothstep(0.0, 0.5, t));
                    }
                    // Lines running into a round end flare apart towards the outline, each colour by its own measure.
                    float squeeze = flare * t * t * (1.0 - top);
                    float2 middle = float2(0.0, zoomCenter.y);
                    float2 way = outward * shift;
                    color = float3(
                        content.eval(q - (q - middle) * float2(0.0, squeeze * (1.0 + FLARE_SPLIT)) - way * (1.0 + dispersion)).r,
                        content.eval(q - (q - middle) * float2(0.0, squeeze) - way).g,
                        content.eval(q - (q - middle) * float2(0.0, squeeze * (1.0 - FLARE_SPLIT)) - way * (1.0 - dispersion)).b);
                    color = mix(color, float3((color.r + color.g + color.b) / 3.0), paleFringe * t);
                }

                color = mix(color, float3(tint.rgb), float(tint.a));
                // Clear glass only: on a solid tint this would shift the colour it was asked for.
                if (tint.a < 1.0) color.g = clamp(color.g + cyan * max(color.b - color.r, 0.0), 0.0, 1.0);

                if (iridescence > 0.0 && t > 0.0) {
                    // Thin lines of colour that run along the ring, the way a soap film bands. They add to the colour under
                    // them rather than replace it, and stay off the straight top and bottom runs.
                    float bands = t * 22.0 + atan(outward.y, outward.x) * 1.5;
                    float3 film = cos(bands + float3(0.0, 2.1, 4.2));
                    float ringZone = over * smoothstep(0.35, 0.55, t) * smoothstep(0.15, 0.5, abs(outward.x));
                    color = clamp(color + film * iridescence * max(ringZone, smoothstep(0.82, 0.95, t) * abs(outward.x)), 0.0, 1.0);
                }

                color *= 1.0 - innerShadow * t * t;
                if (inset > 0.0) {
                    // The glass's body: a shadow cast in from above, which runs down the sides and is gone by the bottom edge.
                    // It is what the lit edge stands against, so the edge reads brighter than the glass and the glass reads thick.
                    float below = -field(p - float2(0.0, insetDrop));
                    float high = (p.y - min(shapeA.y, shapeB.y)) / (max(shapeA.w, shapeB.w) - min(shapeA.y, shapeB.y));
                    color *= 1.0 - inset * (1.0 - smoothstep(0.0, insetReach, below)) * (1.0 - smoothstep(0.55, 1.0, high));
                }
                
                float inner = -d;
                // Measured normal by normal against the iOS 27 glass. A thin crescent of light hugs the dark line, widest on the
                // edges that face up or down and running out before the edge turns sideways; a soft glow falls away
                // under it on the straight runs, shorter along the bottom. The line stays light until past the diagonal and
                // then darkens quickly.
                float side = abs(outward.x);
                float up = abs(outward.y);
                if (clearEdge > 0.0) {
                    // Measured on the iOS 27 tab bar's lifted lens: a crisp ~0.65 dp dark contour hugs the outer edge,
                    // with a razor-thin (~0.8 dp FWHM) specular peak right inside it along top/bottom that decays
                    // exponentially without a flat shelf and fades cleanly to zero along the vertical sides.
                    float edgeIn = lineWidth * 0.9;
                    float past = inner - edgeIn;
                    float ridge = 0.25 * lineWidth;
                    float decay = max(highlight * (outward.y > 0.0 ? 0.26 : 0.32), 0.35 * lineWidth);
                    float angular = smoothstep(0.25, 0.92, up);
                    float peak = smoothstep(-ridge, ridge, past) * exp(-max(past - ridge, 0.0) / decay);
                    float glow = 0.14 * exp(-max(past, 0.0) / max(highlight * 0.85, 1.0)) * smoothstep(0.65, 0.96, up);
                    float lit = max(peak, glow) * angular;
                    color = mix(color, rim.rgb, clamp(rim.a * lit, 0.0, 1.0));
                    color = mix(color, line.rgb, line.a * (0.55 + 0.45 * smoothstep(0.35, 0.9, side))
                        * (1.0 - smoothstep(lineWidth * 0.45, lineWidth * 0.95, inner)));
                } else {
                    float lineEnd = lineWidth * 1.4;
                    float crescent = lineWidth * (0.4 + 0.5 * up * up);
                    // The light falls off as a curve with no knee: a thin peak, then a faint tail that runs on into the glass. A band
                    // with a solid part and an end reads as a hard edge however narrow it is.
                    float past = max(inner - lineEnd, 0.0);
                    float thin = (1.0 - smoothstep(0.0, crescent, past)) * smoothstep(0.05, 0.4, up);
                    float tail = HIGHLIGHT_TAIL * exp(-past / (outward.y > 0.0 ? highlight * 0.75 : highlight)) * smoothstep(0.45, 0.95, up);
                    float lit = max(thin, tail);
                    color = mix(color, rim.rgb, rim.a * lit);
                    color = mix(color, line.rgb, line.a * (0.33 + 0.67 * smoothstep(0.5, 0.95, side))
                        * (1.0 - smoothstep(lineWidth * 0.7, lineEnd, inner)));
                }
                return half4(half3(color * cover), half(cover));
            }
        """.trimIndent()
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
    private val layers = GlassLayers(density)
    /** What the node holds, in [root]'s coordinates: the card and a margin round it, no further than the window. */
    private val source = Rect()
    private var recorded = false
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
        val before = Triple(layers.lowSigma, layers.highSigma, layers.glowCell[2])
        node.setPosition(0, 0, source.width(), layers.layout(source.width(), source.height(), GlassOptics.panel(side), side))
        if (moved || before != Triple(layers.lowSigma, layers.highSigma, layers.glowCell[2])) recorded = false
        sheet.setShapes(GlassShape(placed, radius), also, 0, 0, blendPx)
        sheet.setLayers(source.width(), source.height(), layers)
        node.setRenderEffect(sheet.effect())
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
        }
        if (!recorded) {
            val recording = node.beginRecording()
            try { layers.record(recording, source.width(), source.height(), ::under) } finally { node.endRecording() }
            recorded = true
        }
        canvas.withTranslation(source.left - bounds.left, source.top - bounds.top) { drawRenderNode(node) }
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

    /** A glass card of [radius] at [bounds] in the window, with the glass's own shadow or without. */
    fun backdrop(bounds: RectF, radius: Float, shadow: Boolean = false) = GlassBackdrop(context, root, this, bounds, radius, shadow)

    companion object {
        /** The layer for a menu at [bounds] in [anchor]'s window; null while the glass is off or the window is too small for it. */
        fun over(anchor: View, bounds: RectF): GlassMenuLayer? {
            val root = anchor.rootView as? ViewGroup ?: return null
            if (!LiquidGlass.enabled || !anchor.isHardwareAccelerated || !RectF(0f, 0f, root.width.toFloat(), root.height.toFloat()).contains(bounds)) return null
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
    private val node = RenderNode("glass-surface")
    private var pad = 0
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
        node.setRenderEffect(sheet.effect())
        invalidateSelf()
    }

    fun setPress(amount: Float, x: Float, y: Float) {
        // A finger that has left the glass leaves its light at the nearest edge.
        sheet.setPress(amount, x.coerceIn(0f, bounds.width().toFloat()) + pad, y.coerceIn(0f, bounds.height().toFloat()) + pad)
        node.setRenderEffect(sheet.effect())
        invalidateSelf()
    }

    override fun onBoundsChange(bounds: Rect) {
        if (bounds.isEmpty) return
        val width = bounds.width()
        val height = bounds.height()
        pad = (GlassOptics.pad(min(width, height) / density) * density).toInt()
        node.setPosition(0, 0, width + pad * 2, height + pad * 2)
        val recording = node.beginRecording()
        try { recording.drawColor(color) } finally { node.endRecording() }
        sheet.setShapes(GlassShape(Rect(pad, pad, pad + width, pad + height), if (radius < 0f) min(width, height) / 2f else radius), null, 0, 0, 0f)
        sheet.setLayers(width + pad * 2, height + pad * 2, null)
        node.setRenderEffect(sheet.effect())
    }

    override fun draw(canvas: Canvas) {
        if (!canvas.isHardwareAccelerated || bounds.isEmpty) return
        canvas.withTranslation(bounds.left - pad.toFloat(), bounds.top - pad.toFloat()) { drawRenderNode(node) }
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
