package surf.comma.android.dynamicui

import android.content.Context
import android.graphics.Canvas
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Shader
import android.view.View
import surf.comma.android.ui.theme.DesignFonts
import kotlin.math.max
import kotlin.math.min

/**
 * Native Canvas Sparkline & Line Chart view.
 * Pre-computes extrema in `init` and rebuilds [Path] / [LinearGradient] only in [onSizeChanged],
 * so [onDraw] performs zero heap allocations.
 */
internal class CirSparklineView(
    context: Context,
    private val theme: CirTheme,
    internal val series: List<Series>,
    private val labels: List<String>,
    private val isSparkline: Boolean,
    private val chartHeightDp: Float,
    highlight: Set<Int> = emptySet(),
) : View(context) {
    data class Series(val name: String, val values: List<Double>, val color: Int)

    private val minV: Double
    private val span: Double
    private val hasData: Boolean
    internal val markIndex: Int = highlight.lastOrNull() ?: ((series.firstOrNull()?.values?.size ?: 0) - 1)
    private val linePaths: Array<Path> = Array(series.size) { Path() }
    private val areaPath = Path()
    private val markXs = FloatArray(series.size)
    private val markYs = FloatArray(series.size)
    private val hasMark = BooleanArray(series.size)
    private val firstLabel: String? = labels.firstOrNull()
    private val midLabel: String? = if (labels.size > 2) labels[labels.size / 2] else null
    private val lastLabel: String? = if (labels.size > 1) labels.last() else null
    private val dotRadius = theme.dpf(if (isSparkline) 2.5f else 3f)
    private val padTop = theme.dpf(6f)
    private val padBottom = theme.dpf(if (!isSparkline && labels.isNotEmpty()) 20f else 6f)
    private val padH = theme.dpf(4f)
    private val labelYOffset = theme.dpf(4f)

    private val linePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = theme.dpf(if (isSparkline) 2f else 2.2f)
        strokeCap = Paint.Cap.ROUND
        strokeJoin = Paint.Join.ROUND
    }
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val gridPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = theme.dpf(0.75f)
        color = theme.hairline
    }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = theme.textTertiary
        textSize = theme.sp(10f)
        typeface = DesignFonts.inter(context, DesignFonts.regular)
        fontFeatureSettings = "tnum"
    }

    init {
        var lo = Double.POSITIVE_INFINITY
        var hi = Double.NEGATIVE_INFINITY
        for (s in series) {
            for (v in s.values) {
                if (v.isFinite()) {
                    if (v < lo) lo = v
                    if (v > hi) hi = v
                }
            }
        }
        hasData = lo.isFinite() && hi.isFinite()
        minV = if (hasData) lo else 0.0
        span = if (hasData) (hi - lo).takeIf { it > 1e-9 } ?: 1.0 else 1.0
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec).coerceAtLeast(theme.dp(80f))
        val h = theme.dp(chartHeightDp + if (!isSparkline && labels.isNotEmpty()) 18f else 0f)
        setMeasuredDimension(w, resolveSize(h, heightMeasureSpec))
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        rebuildGeometry(w, h)
    }

    private fun rebuildGeometry(w: Int, h: Int) {
        areaPath.reset()
        fillPaint.shader = null
        if (!hasData || w <= 0 || h <= 0) return
        val plotW = (w - padH * 2f).coerceAtLeast(1f)
        val plotH = (h - padTop - padBottom).coerceAtLeast(1f)
        for (sIdx in series.indices) {
            val s = series[sIdx]
            val lp = linePaths[sIdx]
            lp.reset()
            val count = s.values.size
            if (count == 0) continue
            var lastX = padH
            var lastY = padTop + plotH
            val targetMark = if (markIndex in 0 until count) markIndex else count - 1
            hasMark[sIdx] = count > 0
            for (i in 0 until count) {
                val v = s.values[i].takeIf { it.isFinite() } ?: minV
                val x = if (count == 1) padH + plotW / 2f else padH + plotW * (i.toFloat() / (count - 1).toFloat())
                val norm = ((v - minV) / span).toFloat().coerceIn(0f, 1f)
                val y = padTop + plotH * (1f - norm)
                if (i == 0) {
                    lp.moveTo(x, y)
                    if (sIdx == 0) {
                        areaPath.moveTo(x, padTop + plotH)
                        areaPath.lineTo(x, y)
                    }
                } else {
                    lp.lineTo(x, y)
                    if (sIdx == 0) areaPath.lineTo(x, y)
                }
                if (i == targetMark) {
                    markXs[sIdx] = x
                    markYs[sIdx] = y
                }
                lastX = x
                lastY = y
            }
            if (sIdx == 0 && count > 1) {
                areaPath.lineTo(lastX, padTop + plotH)
                areaPath.close()
                fillPaint.shader = LinearGradient(
                    0f, padTop, 0f, padTop + plotH,
                    CirTheme.withAlpha(s.color, if (theme.dark) 0.28f else 0.18f),
                    CirTheme.withAlpha(s.color, 0f),
                    Shader.TileMode.CLAMP,
                )
            }
        }
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (!hasData) return
        val plotH = (height - padTop - padBottom).coerceAtLeast(1f)
        if (!isSparkline) {
            for (i in 0..2) {
                val y = padTop + plotH * (i / 2f)
                canvas.drawLine(padH, y, width - padH, y, gridPaint)
            }
        }
        if (fillPaint.shader != null) {
            canvas.drawPath(areaPath, fillPaint)
        }
        for (sIdx in series.indices) {
            val s = series[sIdx]
            if (s.values.isEmpty()) continue
            linePaint.color = s.color
            canvas.drawPath(linePaths[sIdx], linePaint)
            if (hasMark[sIdx]) {
                dotPaint.color = s.color
                canvas.drawCircle(markXs[sIdx], markYs[sIdx], dotRadius, dotPaint)
            }
        }
        if (!isSparkline && firstLabel != null) {
            val y = height - labelYOffset
            labelPaint.textAlign = Paint.Align.LEFT
            canvas.drawText(firstLabel, padH, y, labelPaint)
            if (midLabel != null) {
                labelPaint.textAlign = Paint.Align.CENTER
                canvas.drawText(midLabel, width / 2f, y, labelPaint)
            }
            if (lastLabel != null) {
                labelPaint.textAlign = Paint.Align.RIGHT
                canvas.drawText(lastLabel, width - padH, y, labelPaint)
            }
        }
    }
}

/** Native Canvas Bar Chart view supporting negative values, `from` baselines, highlights, and zero-alloc `onDraw`. */
internal class CirBarChartView(
    context: Context,
    private val theme: CirTheme,
    internal val values: List<Double>,
    labels: List<String>,
    highlight: Set<Int>,
    private val accentColor: Int,
    maxOverride: Double?,
    private val chartHeightDp: Float,
    private val fromValues: List<Double> = emptyList(),
) : View(context) {
    private val shortLabels: Array<String> = Array(labels.size) { labels[it].take(6) }
    internal val loV: Double
    internal val spanV: Double
    internal val highlightMask: BooleanArray
    internal val hasHighlight: Boolean
    private val dimColor = CirTheme.withAlpha(accentColor, if (theme.dark) 0.32f else 0.24f)
    private val padTop = theme.dpf(4f)
    private val padBottom = theme.dpf(if (shortLabels.isNotEmpty()) 18f else 4f)
    private val minBarH = theme.dpf(3f)
    private val labelYOffset = theme.dpf(3f)
    private val barPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = theme.textTertiary
        textSize = theme.sp(10f)
        textAlign = Paint.Align.CENTER
        typeface = DesignFonts.inter(context, DesignFonts.regular)
        fontFeatureSettings = "tnum"
    }
    private val rect = RectF()

    init {
        var least = Double.POSITIVE_INFINITY
        var most = Double.NEGATIVE_INFINITY
        var maxIdx = -1
        var maxFinite = Double.NEGATIVE_INFINITY
        for (i in values.indices) {
            val v = values[i]
            if (v.isFinite()) {
                if (v < least) least = v
                if (v > most) most = v
                if (v > maxFinite) {
                    maxFinite = v
                    maxIdx = i
                }
            }
        }
        for (v in fromValues) {
            if (v.isFinite()) {
                if (v < least) least = v
                if (v > most) most = v
            }
        }
        if (maxOverride != null && maxOverride.isFinite() && maxOverride > most) {
            most = maxOverride
        }
        loV = when {
            !least.isFinite() -> 0.0
            fromValues.isNotEmpty() -> least
            else -> min(0.0, least)
        }
        spanV = if (!most.isFinite() || most <= loV) 0.0 else most - loV
        highlightMask = BooleanArray(values.size)
        if (highlight.isNotEmpty()) {
            var any = false
            for (i in values.indices) {
                if (i in highlight) {
                    highlightMask[i] = true
                    any = true
                }
            }
            hasHighlight = any
        } else if (fromValues.isEmpty() && maxOverride == null && maxIdx >= 0) {
            highlightMask[maxIdx] = true
            hasHighlight = true
        } else {
            hasHighlight = false
        }
    }

    private fun norm(v: Double): Float =
        if (spanV <= 1e-12) 0f else ((v - loV) / spanV).toFloat().coerceIn(0f, 1f)

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec).coerceAtLeast(theme.dp(80f))
        val h = theme.dp(chartHeightDp + if (shortLabels.isNotEmpty()) 18f else 0f)
        setMeasuredDimension(w, resolveSize(h, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val count = values.size
        if (count == 0) return
        val plotH = (height - padTop - padBottom).coerceAtLeast(1f)
        val gap = theme.dpf(if (count > 10) 3f else 6f)
        val barW = ((width - gap * (count - 1)) / count.toFloat()).coerceAtLeast(theme.dpf(4f))
        val radius = min(theme.dpf(4f), barW / 2f)

        for (i in 0 until count) {
            val v = values[i].takeIf { it.isFinite() } ?: 0.0
            val base = fromValues.getOrNull(i)?.takeIf { it.isFinite() } ?: 0.0
            val topFrac = norm(max(v, base))
            val botFrac = norm(min(v, base))
            val topY = padTop + plotH * (1f - topFrac)
            val botY = padTop + plotH * (1f - botFrac)
            val adjustedTop = if (botY - topY < minBarH) {
                if (v < base) topY else min(topY, botY - minBarH)
            } else topY
            val adjustedBot = if (botY - adjustedTop < minBarH) adjustedTop + minBarH else botY
            val left = i * (barW + gap)
            rect.set(left, adjustedTop, left + barW, adjustedBot)
            barPaint.color = if (!hasHighlight || highlightMask[i]) accentColor else dimColor
            canvas.drawRoundRect(rect, radius, radius, barPaint)
            if (i < shortLabels.size && (count <= 7 || i == 0 || i == count - 1 || i == count / 2)) {
                canvas.drawText(shortLabels[i], left + barW / 2f, height - labelYOffset, labelPaint)
            }
        }
    }
}

/** Native Canvas Dots / Scatter Chart view (`chart: "dots"`). Unified zero-based range; zero allocations in `onDraw`. */
internal class CirDotsChartView(
    context: Context,
    private val theme: CirTheme,
    internal val values: List<Double>,
    labels: List<String>,
    highlight: Set<Int>,
    private val accentColor: Int,
    private val chartHeightDp: Float,
    maxOverride: Double? = null,
) : View(context) {
    private val shortLabels: Array<String> = Array(labels.size) { labels[it].take(6) }
    internal val minV: Double
    internal val span: Double
    internal val highlightMask: BooleanArray = BooleanArray(values.size) { it in highlight }
    internal val hasHighlight: Boolean = highlight.any { it in values.indices }
    private val dimColor = CirTheme.withAlpha(accentColor, if (theme.dark) 0.42f else 0.35f)
    private val dotRadius = theme.dpf(4.5f)
    private val hiRadius = theme.dpf(6f)
    private val padTop = theme.dpf(10f)
    private val padBottom = theme.dpf(if (shortLabels.isNotEmpty()) 18f else 10f)
    private val padH = theme.dpf(12f)
    private val dotPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val gridPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = theme.dpf(0.75f)
        color = theme.hairline
    }
    private val labelPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = theme.textTertiary
        textSize = theme.sp(10f)
        textAlign = Paint.Align.CENTER
        typeface = DesignFonts.inter(context, DesignFonts.regular)
        fontFeatureSettings = "tnum"
    }

    init {
        var lo = Double.POSITIVE_INFINITY
        var hi = Double.NEGATIVE_INFINITY
        for (v in values) if (v.isFinite()) {
            if (v < lo) lo = v
            if (v > hi) hi = v
        }
        if (maxOverride != null && maxOverride.isFinite() && maxOverride > hi) hi = maxOverride
        minV = if (lo.isFinite()) min(0.0, lo) else 0.0
        span = if (lo.isFinite() && hi.isFinite()) (hi - minV).takeIf { it > 1e-9 } ?: 1.0 else 1.0
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec).coerceAtLeast(theme.dp(80f))
        val h = theme.dp(chartHeightDp + if (shortLabels.isNotEmpty()) 18f else 0f)
        setMeasuredDimension(w, resolveSize(h, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val count = values.size
        if (count == 0) return
        val plotW = (width - padH * 2f).coerceAtLeast(1f)
        val plotH = (height - padTop - padBottom).coerceAtLeast(1f)
        canvas.drawLine(padH, padTop + plotH / 2f, width - padH, padTop + plotH / 2f, gridPaint)
        for (i in 0 until count) {
            val v = values[i].takeIf { it.isFinite() } ?: minV
            val x = if (count == 1) padH + plotW / 2f else padH + plotW * (i.toFloat() / (count - 1).toFloat())
            val y = padTop + plotH * (1f - ((v - minV) / span).toFloat().coerceIn(0f, 1f))
            val isHi = !hasHighlight || highlightMask[i]
            dotPaint.color = if (isHi) accentColor else dimColor
            canvas.drawCircle(x, y, if (isHi && hasHighlight) hiRadius else dotRadius, dotPaint)
            if (i < shortLabels.size && (count <= 7 || i == 0 || i == count - 1 || i == count / 2)) {
                canvas.drawText(shortLabels[i], x, height - theme.dpf(3f), labelPaint)
            }
        }
    }
}

/** Native Canvas Donut / Ring Chart view. Pre-computes sum in `init`; zero allocations in `onDraw`. */
internal class CirDonutChartView(
    context: Context,
    private val theme: CirTheme,
    private val values: List<Double>,
    private val colors: IntArray,
    private val centerLabel: String?,
    private val sizeDp: Float,
) : View(context) {
    private val total: Double = values.sumOf { if (it.isFinite() && it > 0.0) it else 0.0 }
    private val stroke = theme.dpf(10f)
    private val arcPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.BUTT
        strokeWidth = stroke
    }
    private val textPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = theme.textPrimary
        textSize = theme.sp(13f)
        textAlign = Paint.Align.CENTER
        typeface = DesignFonts.inter(context, DesignFonts.semibold)
        fontFeatureSettings = "tnum"
    }
    private val oval = RectF()
    private val textOffsetY: Float = -(textPaint.fontMetrics.ascent + textPaint.fontMetrics.descent) / 2f

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val sz = theme.dp(sizeDp)
        setMeasuredDimension(resolveSize(sz, widthMeasureSpec), resolveSize(sz, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        if (total <= 0.0) return
        val d = min(width, height).toFloat() - stroke
        val left = (width - d) / 2f
        val top = (height - d) / 2f
        oval.set(left, top, left + d, top + d)
        var startAngle = -90f
        for (i in values.indices) {
            val v = values[i].coerceAtLeast(0.0)
            val sweep = (v / total * 360.0).toFloat()
            if (sweep <= 0f) continue
            arcPaint.color = colors[i % colors.size]
            canvas.drawArc(oval, startAngle, sweep - 1.5f.coerceAtMost(sweep * 0.2f), false, arcPaint)
            startAngle += sweep
        }
        if (!centerLabel.isNullOrEmpty()) {
            canvas.drawText(centerLabel, width / 2f, height / 2f + textOffsetY, textPaint)
        }
    }
}

/** Native Canvas Gauge (arc / semicircle) view. Zero allocations in `onDraw`. */
internal class CirGaugeView(
    context: Context,
    private val theme: CirTheme,
    private val fraction: Float,
    private val valueText: String,
    private val label: String?,
    ends: List<String>,
    accentColor: Int,
    private val compact: Boolean,
) : View(context) {
    private val leftEnd: String? = ends.getOrNull(0)
    private val rightEnd: String? = ends.getOrNull(1)
    private val stroke = theme.dpf(if (compact) 7f else 9f)
    private val trackPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        color = theme.pillBg
        strokeWidth = stroke
    }
    private val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeCap = Paint.Cap.ROUND
        color = accentColor
        strokeWidth = stroke
    }
    private val valuePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = theme.textPrimary
        textSize = theme.sp(if (compact) 16f else 20f)
        textAlign = Paint.Align.CENTER
        typeface = DesignFonts.inter(context, DesignFonts.semibold)
        fontFeatureSettings = "tnum"
    }
    private val subPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        color = theme.textTertiary
        textSize = theme.sp(11f)
        textAlign = Paint.Align.CENTER
        typeface = DesignFonts.inter(context, DesignFonts.regular)
    }
    private val oval = RectF()
    private val pad18 = theme.dpf(18f)
    private val minR = theme.dpf(20f)
    private val pad2 = theme.dpf(2f)
    private val pad4 = theme.dpf(4f)
    private val pad14 = theme.dpf(14f)

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec).coerceAtLeast(theme.dp(100f))
        val h = theme.dp(if (compact) 74f else 92f)
        setMeasuredDimension(w, resolveSize(h, heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val r = min((width - stroke * 2f) / 2f, height - stroke - pad18).coerceAtLeast(minR)
        val cx = width / 2f
        val cy = stroke / 2f + r + pad2
        oval.set(cx - r, cy - r, cx + r, cy + r)
        canvas.drawArc(oval, 180f, 180f, false, trackPaint)
        val sweep = (180f * fraction.coerceIn(0f, 1f)).coerceAtLeast(if (fraction > 0f) 4f else 0f)
        if (sweep > 0f) canvas.drawArc(oval, 180f, sweep, false, fillPaint)

        canvas.drawText(valueText, cx, cy - pad4, valuePaint)
        if (!label.isNullOrEmpty()) {
            subPaint.textAlign = Paint.Align.CENTER
            canvas.drawText(label, cx, cy + pad14, subPaint)
        }
        if (leftEnd != null && rightEnd != null) {
            subPaint.textAlign = Paint.Align.LEFT
            canvas.drawText(leftEnd, cx - r, cy + pad14, subPaint)
            subPaint.textAlign = Paint.Align.RIGHT
            canvas.drawText(rightEnd, cx + r, cy + pad14, subPaint)
        }
    }
}

/** Native Canvas Progress bar (continuous, stepped, or multi-segment). Zero allocations in `onDraw`. */
internal class CirProgressBarView(
    context: Context,
    private val theme: CirTheme,
    private val fraction: Float,
    private val accentColor: Int,
    private val steps: Int,
    private val segments: List<Pair<Float, Int>>,
) : View(context) {
    private val segmentTotal: Float = segments.sumOf { it.first.toDouble() }.toFloat().coerceAtLeast(1e-6f)
    private val gap2 = theme.dpf(2f)
    private val gap3 = theme.dpf(3f)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val rect = RectF()

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val w = MeasureSpec.getSize(widthMeasureSpec)
        setMeasuredDimension(w, resolveSize(theme.dp(8f), heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val h = height.toFloat()
        val r = h / 2f
        if (segments.isNotEmpty()) {
            val usable = (width - gap2 * (segments.size - 1)).coerceAtLeast(1f)
            var x = 0f
            for (i in segments.indices) {
                val (v, col) = segments[i]
                val segW = (usable * (v / segmentTotal)).coerceAtLeast(gap3)
                rect.set(x, 0f, min(x + segW, width.toFloat()), h)
                paint.color = col
                canvas.drawRoundRect(rect, r, r, paint)
                x += segW + gap2
            }
            return
        }
        if (steps > 1) {
            val clampedSteps = steps.coerceAtMost(24)
            val segW = ((width - gap3 * (clampedSteps - 1)) / clampedSteps.toFloat()).coerceAtLeast(2f)
            val filled = (fraction * clampedSteps).toInt()
            for (i in 0 until clampedSteps) {
                val left = i * (segW + gap3)
                rect.set(left, 0f, left + segW, h)
                paint.color = if (i < filled) accentColor else theme.pillBg
                canvas.drawRoundRect(rect, r, r, paint)
            }
            return
        }
        rect.set(0f, 0f, width.toFloat(), h)
        paint.color = theme.pillBg
        canvas.drawRoundRect(rect, r, r, paint)
        val fillW = width * fraction.coerceIn(0f, 1f)
        if (fillW > 0f) {
            rect.set(0f, 0f, max(fillW, h), h)
            paint.color = accentColor
            canvas.drawRoundRect(rect, r, r, paint)
        }
    }
}

/** Native Canvas RangeBar view. Zero allocations in `onDraw`. */
internal class CirRangeBarView(
    context: Context,
    private val theme: CirTheme,
    private val minVal: Double,
    maxVal: Double,
    private val ranges: List<Range>,
) : View(context) {
    data class Range(val start: Double, val end: Double, val color: Int)

    private val span = (maxVal - minVal).takeIf { it > 1e-9 } ?: 1.0
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply { style = Paint.Style.FILL }
    private val rect = RectF()

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        setMeasuredDimension(MeasureSpec.getSize(widthMeasureSpec), resolveSize(theme.dp(10f), heightMeasureSpec))
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val h = height.toFloat()
        val r = h / 2f
        rect.set(0f, 0f, width.toFloat(), h)
        paint.color = theme.pillBg
        canvas.drawRoundRect(rect, r, r, paint)
        for (i in ranges.indices) {
            val rg = ranges[i]
            val f0 = ((rg.start - minVal) / span).toFloat().coerceIn(0f, 1f)
            val f1 = ((rg.end - minVal) / span).toFloat().coerceIn(f0, 1f)
            val x0 = width * f0
            val x1 = max(x0 + h, width * f1).coerceAtMost(width.toFloat())
            rect.set(x0, 0f, x1, h)
            paint.color = rg.color
            canvas.drawRoundRect(rect, r, r, paint)
        }
    }
}

/** Small vector status dot / glyph drawn directly on Canvas (zero allocations in `onDraw`). */
internal class CirStatusGlyphView(
    context: Context,
    private val theme: CirTheme,
    status: String,
) : View(context) {
    private val normalized = status.lowercase()
    private val col = theme.statusColor(status)
    private val ringCol = CirTheme.withAlpha(col, 0.22f)
    private val r55 = theme.dpf(5.5f)
    private val r45 = theme.dpf(4.5f)
    private val r6 = theme.dpf(6f)
    private val r32 = theme.dpf(3.2f)
    private val sw15 = theme.dpf(1.5f)
    private val sw16 = theme.dpf(1.6f)
    private val d21 = theme.dpf(2.1f)
    private val d24 = theme.dpf(2.4f)
    private val d06 = theme.dpf(0.6f)
    private val d18 = theme.dpf(1.8f)
    private val d26 = theme.dpf(2.6f)
    private val paint = Paint(Paint.ANTI_ALIAS_FLAG)
    private val checkPath = Path()

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val sz = theme.dp(14f)
        setMeasuredDimension(sz, sz)
    }

    override fun onDraw(canvas: Canvas) {
        super.onDraw(canvas)
        val cx = width / 2f
        val cy = height / 2f
        when (normalized) {
            "done", "completed", "ok" -> {
                paint.style = Paint.Style.FILL
                paint.color = col
                canvas.drawCircle(cx, cy, r55, paint)
                paint.style = Paint.Style.STROKE
                paint.color = theme.cardBg
                paint.strokeWidth = sw15
                paint.strokeCap = Paint.Cap.ROUND
                paint.strokeJoin = Paint.Join.ROUND
                checkPath.reset()
                checkPath.moveTo(cx - d24, cy)
                checkPath.lineTo(cx - d06, cy + d18)
                checkPath.lineTo(cx + d26, cy - d18)
                canvas.drawPath(checkPath, paint)
            }
            "todo", "open" -> {
                paint.style = Paint.Style.STROKE
                paint.color = col
                paint.strokeWidth = sw16
                canvas.drawCircle(cx, cy, r45, paint)
            }
            "failed", "error", "blocked" -> {
                paint.style = Paint.Style.FILL
                paint.color = col
                canvas.drawCircle(cx, cy, r55, paint)
                paint.style = Paint.Style.STROKE
                paint.color = theme.cardBg
                paint.strokeWidth = sw15
                paint.strokeCap = Paint.Cap.ROUND
                canvas.drawLine(cx - d21, cy - d21, cx + d21, cy + d21, paint)
                canvas.drawLine(cx + d21, cy - d21, cx - d21, cy + d21, paint)
            }
            else -> {
                paint.style = Paint.Style.FILL
                paint.color = ringCol
                canvas.drawCircle(cx, cy, r6, paint)
                paint.color = col
                canvas.drawCircle(cx, cy, r32, paint)
            }
        }
    }
}
