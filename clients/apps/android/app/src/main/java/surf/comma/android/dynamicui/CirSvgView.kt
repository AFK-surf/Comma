package surf.comma.android.dynamicui

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.DashPathEffect
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.view.View
import androidx.core.graphics.PathParser
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.ui.theme.DesignFonts
import kotlin.math.min

/**
 * Native Canvas renderer for safe CIR v1 `<Svg>` shapes (`G`, `Path`, `Circle`, `Rect`,
 * `Line`, `Polyline`, `Polygon`, `Text`).
 *
 * All paths, transforms, dash effects, and resolved colors are pre-compiled once in `init`
 * into immutable [CompiledOp] records so [onDraw] executes with zero allocations.
 */
internal class CirSvgView(
    context: Context,
    private val theme: CirTheme,
    private val viewBox: FloatArray,
    shapes: JSONArray,
    private val maxHeightDp: Float = 220f,
) : View(context) {
    private sealed interface CompiledOp {
        data class PushMatrix(val matrix: Matrix) : CompiledOp
        data object PopMatrix : CompiledOp
        data class DrawPath(val path: Path, val style: CompiledStyle) : CompiledOp
        data class DrawCircle(val cx: Float, val cy: Float, val r: Float, val style: CompiledStyle) : CompiledOp
        data class DrawRect(val rect: RectF, val rx: Float, val ry: Float, val style: CompiledStyle) : CompiledOp
        data class DrawLine(val x1: Float, val y1: Float, val x2: Float, val y2: Float, val style: CompiledStyle) : CompiledOp
        data class DrawText(val text: String, val x: Float, val y: Float, val size: Float, val align: Paint.Align, val color: Int) : CompiledOp
    }

    private data class CompiledStyle(
        val fillColor: Int,
        val strokeColor: Int,
        val strokeWidth: Float,
        val cap: Paint.Cap,
        val join: Paint.Join,
        val dashEffect: DashPathEffect?,
    )

    private val ops: List<CompiledOp>
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.STROKE }
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        typeface = DesignFonts.inter(context, DesignFonts.regular)
        fontFeatureSettings = "tnum"
    }

    init {
        val out = ArrayList<CompiledOp>()
        val budget = intArrayOf(0)
        for (i in 0 until shapes.length()) {
            shapes.optJSONObject(i)?.let { compileShape(it, 1f, budget, 0, out) }
        }
        ops = out
    }

    private fun compileShape(
        s: JSONObject,
        parentOpacity: Float,
        budget: IntArray,
        depth: Int,
        out: MutableList<CompiledOp>,
    ) {
        if (depth > 6 || ++budget[0] > CirContract.MAX_SVG_SHAPES) return
        val type = s.optString("type")
        val opacity = (s.optDouble("opacity", 1.0).takeIf { it.isFinite() }?.toFloat()?.coerceIn(0f, 1f) ?: 1f) * parentOpacity
        if (type == "G") {
            val matrix = parseTransform(s.optString("transform"))
            out.add(CompiledOp.PushMatrix(matrix))
            val children = s.optJSONArray("children")
            if (children != null) {
                for (i in 0 until children.length()) {
                    children.optJSONObject(i)?.let { compileShape(it, opacity, budget, depth + 1, out) }
                }
            }
            out.add(CompiledOp.PopMatrix)
            return
        }

        val rawFill = theme.resolvePaint(s.opt("fill") as? String, s.opt("darkFill") as? String, Color.TRANSPARENT)
        val rawStroke = theme.resolvePaint(s.opt("stroke") as? String, s.opt("darkStroke") as? String, Color.TRANSPARENT)
        val fillColor = if (rawFill != Color.TRANSPARENT) CirTheme.withAlpha(rawFill, (Color.alpha(rawFill) / 255f) * opacity) else Color.TRANSPARENT
        val strokeColor = if (rawStroke != Color.TRANSPARENT) CirTheme.withAlpha(rawStroke, (Color.alpha(rawStroke) / 255f) * opacity) else Color.TRANSPARENT

        if (type == "Text") {
            val baseCol = if (rawFill != Color.TRANSPARENT) rawFill else theme.textPrimary
            val col = CirTheme.withAlpha(baseCol, (Color.alpha(baseCol) / 255f) * opacity)
            val align = when (s.optString("anchor")) {
                "middle" -> Paint.Align.CENTER
                "end" -> Paint.Align.RIGHT
                else -> Paint.Align.LEFT
            }
            out.add(
                CompiledOp.DrawText(
                    text = s.optString("text"),
                    x = s.optDouble("x").toFloat(),
                    y = s.optDouble("y").toFloat(),
                    size = s.optDouble("size", 10.0).toFloat().coerceIn(4f, 64f),
                    align = align,
                    color = col,
                )
            )
            return
        }

        val dash = s.optString("strokeDasharray")
        val dashEffect = if (dash.isNotEmpty()) {
            val pts = dash.trim().split(SPLIT_RE).mapNotNull { it.toFloatOrNull()?.takeIf { f -> f > 0f } }
            if (pts.size >= 2) DashPathEffect(pts.toFloatArray(), 0f) else null
        } else null
        val style = CompiledStyle(
            fillColor = fillColor,
            strokeColor = strokeColor,
            strokeWidth = s.optDouble("strokeWidth", 1.5).toFloat().coerceIn(0f, 64f),
            cap = when (s.optString("strokeLinecap")) {
                "butt" -> Paint.Cap.BUTT
                "square" -> Paint.Cap.SQUARE
                else -> Paint.Cap.ROUND
            },
            join = when (s.optString("strokeLinejoin")) {
                "miter" -> Paint.Join.MITER
                "bevel" -> Paint.Join.BEVEL
                else -> Paint.Join.ROUND
            },
            dashEffect = dashEffect,
        )

        when (type) {
            "Path" -> {
                val path = runCatching { PathParser.createPathFromPathData(s.optString("d")) }.getOrNull() ?: return
                path.fillType = if (s.optString("fillRule") == "evenodd") Path.FillType.EVEN_ODD else Path.FillType.WINDING
                out.add(CompiledOp.DrawPath(path, style))
            }
            "Circle" -> out.add(
                CompiledOp.DrawCircle(
                    s.optDouble("cx").toFloat(),
                    s.optDouble("cy").toFloat(),
                    s.optDouble("r").toFloat(),
                    style,
                )
            )
            "Rect" -> {
                val x = s.optDouble("x").toFloat()
                val y = s.optDouble("y").toFloat()
                val w = s.optDouble("width").toFloat()
                val h = s.optDouble("height").toFloat()
                val rx = s.optDouble("rx", 0.0).toFloat()
                val ry = s.optDouble("ry", rx.toDouble()).toFloat()
                out.add(CompiledOp.DrawRect(RectF(x, y, x + w, y + h), rx, ry, style))
            }
            "Line" -> out.add(
                CompiledOp.DrawLine(
                    s.optDouble("x1").toFloat(),
                    s.optDouble("y1").toFloat(),
                    s.optDouble("x2").toFloat(),
                    s.optDouble("y2").toFloat(),
                    style,
                )
            )
            "Polyline", "Polygon" -> {
                val nums = s.optString("points").trim().split(SPLIT_RE).mapNotNull { it.toFloatOrNull() }
                if (nums.size < 4) return
                val p = Path()
                p.moveTo(nums[0], nums[1])
                var idx = 2
                while (idx + 1 < nums.size) {
                    p.lineTo(nums[idx], nums[idx + 1])
                    idx += 2
                }
                if (type == "Polygon") p.close()
                val effective = if (type == "Polyline") style.copy(fillColor = Color.TRANSPARENT) else style
                out.add(CompiledOp.DrawPath(p, effective))
            }
        }
    }

    private fun parseTransform(transform: String): Matrix {
        val m = Matrix()
        if (transform.isEmpty()) return m
        for (match in TRANSFORM_RE.findAll(transform)) {
            val args = match.groupValues[2].trim().split(SPLIT_RE).mapNotNull { it.toFloatOrNull() }
            when (match.groupValues[1]) {
                "translate" -> m.preTranslate(args.getOrElse(0) { 0f }, args.getOrElse(1) { 0f })
                "scale" -> {
                    val sx = args.getOrElse(0) { 1f }
                    m.preScale(sx, args.getOrElse(1) { sx })
                }
                "rotate" -> {
                    val deg = args.getOrElse(0) { 0f }
                    if (args.size >= 3) m.preRotate(deg, args[1], args[2]) else m.preRotate(deg)
                }
            }
        }
        return m
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val availW = MeasureSpec.getSize(widthMeasureSpec).coerceAtLeast(theme.dp(48f))
        val aspect = (viewBox[2] / viewBox[3]).coerceIn(0.25f, 8f)
        val desiredH = (availW / aspect).toInt().coerceIn(theme.dp(32f), theme.dp(maxHeightDp))
        setMeasuredDimension(availW, resolveSize(desiredH, heightMeasureSpec))
    }

    private fun configureStroke(style: CompiledStyle, scale: Float) {
        strokePaint.color = style.strokeColor
        strokePaint.strokeWidth = if (scale > 0f) style.strokeWidth / scale * theme.density else style.strokeWidth
        strokePaint.strokeCap = style.cap
        strokePaint.strokeJoin = style.join
        strokePaint.pathEffect = style.dashEffect
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val vbW = viewBox[2]
        val vbH = viewBox[3]
        if (vbW <= 0f || vbH <= 0f) return
        val scale = min(width / vbW, height / vbH)
        val dx = (width - vbW * scale) / 2f - viewBox[0] * scale
        val dy = (height - vbH * scale) / 2f - viewBox[1] * scale
        canvas.save()
        canvas.translate(dx, dy)
        canvas.scale(scale, scale)
        for (i in ops.indices) {
            when (val op = ops[i]) {
                is CompiledOp.PushMatrix -> {
                    canvas.save()
                    canvas.concat(op.matrix)
                }
                CompiledOp.PopMatrix -> canvas.restore()
                is CompiledOp.DrawPath -> {
                    if (op.style.fillColor != Color.TRANSPARENT) {
                        fillPaint.color = op.style.fillColor
                        canvas.drawPath(op.path, fillPaint)
                    }
                    if (op.style.strokeColor != Color.TRANSPARENT) {
                        configureStroke(op.style, scale)
                        canvas.drawPath(op.path, strokePaint)
                    }
                }
                is CompiledOp.DrawCircle -> {
                    if (op.style.fillColor != Color.TRANSPARENT) {
                        fillPaint.color = op.style.fillColor
                        canvas.drawCircle(op.cx, op.cy, op.r, fillPaint)
                    }
                    if (op.style.strokeColor != Color.TRANSPARENT) {
                        configureStroke(op.style, scale)
                        canvas.drawCircle(op.cx, op.cy, op.r, strokePaint)
                    }
                }
                is CompiledOp.DrawRect -> {
                    if (op.style.fillColor != Color.TRANSPARENT) {
                        fillPaint.color = op.style.fillColor
                        canvas.drawRoundRect(op.rect, op.rx, op.ry, fillPaint)
                    }
                    if (op.style.strokeColor != Color.TRANSPARENT) {
                        configureStroke(op.style, scale)
                        canvas.drawRoundRect(op.rect, op.rx, op.ry, strokePaint)
                    }
                }
                is CompiledOp.DrawLine -> {
                    if (op.style.strokeColor != Color.TRANSPARENT) {
                        configureStroke(op.style, scale)
                        canvas.drawLine(op.x1, op.y1, op.x2, op.y2, strokePaint)
                    }
                }
                is CompiledOp.DrawText -> {
                    textPaint.color = op.color
                    textPaint.textSize = op.size
                    textPaint.textAlign = op.align
                    canvas.drawText(op.text, op.x, op.y, textPaint)
                }
            }
        }
        canvas.restore()
    }

    private companion object {
        val SPLIT_RE = Regex("[\\s,]+")
        val TRANSFORM_RE = Regex("(translate|scale|rotate)\\(([^)]+)\\)")
    }
}
