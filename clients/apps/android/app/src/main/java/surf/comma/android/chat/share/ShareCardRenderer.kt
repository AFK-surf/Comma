package surf.comma.android.chat.share

import android.content.Context
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Shader
import android.graphics.Typeface
import android.util.Base64
import androidx.core.graphics.PathParser
import surf.comma.android.ui.theme.DesignFonts
import java.util.Calendar
import kotlin.math.abs
import kotlin.math.ceil
import kotlin.math.pow
import kotlin.math.roundToInt

/** A rendered share card: the picture, its height in the card's own units, and where its two store codes are. */
internal class ShareCardImage(val bitmap: Bitmap, val height: Float, val iosCode: RectF, val androidCode: RectF)

/**
 * Draws the share card of a selection, the desktop's card (`renderShareCardCanvas.ts`) on the same grid: a 440-unit
 * page with 40-unit margins, the date, the selection in ink with the context around it fading into the paper, and a
 * footer with the Task's title, Comma's lockup and the two store codes. The colours are the desktop card's and fixed,
 * not theme tokens: an exported picture has no theme. Text is set in the app's Inter.
 */
internal object ShareCardRenderer {
    private const val PAPER = 0xFFF5F5F5.toInt()
    private const val INK = 0xFF1A1B1E.toInt()
    private const val INK_SECONDARY = 0xFF4A4C50.toInt()
    private const val META = 0xFF7F8286.toInt()
    private fun context(alpha: Float) = Color.argb((alpha * 255).roundToInt().coerceIn(0, 255), 182, 184, 187)
    private val PLATE_HAIRLINE = Color.argb(20, 26, 27, 30)

    const val PAGE_WIDTH = 440f
    private const val MARGIN = 40f
    private const val CONTENT_WIDTH = PAGE_WIDTH - MARGIN * 2
    private const val COLUMN = 78f
    private const val GUTTER = 16f
    private const val MIN_PAGE_HEIGHT = 560f
    private const val HEADER_BASELINE = MARGIN + 8
    private const val QR_SIDE = 68f
    private const val QR_PLATE_PAD = 8f
    private const val QR_GAP = 8f
    /** Free space between the body's fade and the footer: no rule, the fade parts them. */
    private const val FOOTER_GAP = 17f
    private const val PLATE_WIDTH = QR_PLATE_PAD * 2 + QR_SIDE * 2 + QR_GAP
    private const val PLATE_HEIGHT = QR_PLATE_PAD * 2 + QR_SIDE
    private const val PLATE_RIGHT = MARGIN + CONTENT_WIDTH
    private const val PLATE_X = PLATE_RIGHT - PLATE_WIDTH
    private const val FOOTER_CHROME = FOOTER_GAP + PLATE_HEIGHT + MARGIN
    /** A selection this short (a few words) is set larger and never wrapped mid-phrase. */
    private const val SHORT_SELECTION_UNITS = 16.0

    private class BodyType(val fontSize: Float, val lineHeight: Float, val paragraphGap: Float)

    /** Type scales with the passage: a short line reads as a headline, a long one as text. */
    private fun bodyType(slice: ShareCardSlice): BodyType {
        val units = ShareCardText.measureUnits(slice.selectedText)
        return when {
            units <= SHORT_SELECTION_UNITS -> BodyType(22f, 36f, 14f)
            units <= 48 -> BodyType(20f, 34f, 14f)
            units <= 120 -> BodyType(19f, 33f, 14f)
            units <= 320 -> BodyType(17.5f, 31f, 13f)
            else -> BodyType(16f, 28.5f, 12f)
        }
    }

    // Lines

    data class Segment(val text: String, val selected: Boolean)

    data class Line(val segments: List<Segment>, val paragraphEnd: Boolean) {
        val hasSelected get() = segments.any { it.selected }
        val text get() = segments.joinToString("") { it.text }
    }

    /** One character (a code point) of the card, selected or context. */
    private class Glyph(val char: String, val selected: Boolean)

    private class Token(val glyphs: List<Glyph>, val isSpace: Boolean = false, val isNewline: Boolean = false) {
        val text get() = glyphs.joinToString("") { it.char }
    }

    private fun startsNoLine(char: String?) = char != null && char in "，。！？；：、）》」』】”’…—.,!?;:)]}"
    private fun endsNoLine(char: String?) = char != null && char in "（《「『【“‘([{"
    private fun isLatinToken(char: String) = char.length == 1 && (char[0] in 'A'..'Z' || char[0] in 'a'..'z' || char[0] in '0'..'9' ||
        char[0] in "_@#%&+/'-")
    private fun isLetter(char: String) = Character.isLetterOrDigit(char.codePointAt(0))
    private fun String.glyphs(selected: Boolean) = codePoints().toArray().map { Glyph(String(Character.toChars(it)), selected) }

    /**
     * The card's text as paragraphs of glyphs. A blank line parts paragraphs; a single break stays a break in its
     * paragraph.
     */
    private fun paragraphs(slice: ShareCardSlice): List<List<Glyph>> {
        val raw = ArrayList<Glyph>()
        fun push(join: ShareJoin) {
            when (join) {
                ShareJoin.PARAGRAPH -> repeat(2) { raw += Glyph("\n", false) }
                ShareJoin.INLINE_SPACE -> raw += Glyph(" ", false)
                ShareJoin.INLINE -> Unit
            }
        }
        if (slice.beforeContext.isNotEmpty()) {
            raw += slice.beforeContext.glyphs(false)
            push(slice.beforeJoin)
        }
        raw += slice.selectedText.glyphs(true)
        if (slice.afterContext.isNotEmpty()) {
            push(slice.afterJoin)
            raw += slice.afterContext.glyphs(false)
        }
        val out = ArrayList<List<Glyph>>()
        var current = ArrayList<Glyph>()
        var index = 0
        while (index < raw.size) {
            if (raw[index].char == "\n" && raw.getOrNull(index + 1)?.char == "\n") {
                if (current.isNotEmpty()) out += current
                current = ArrayList()
                while (index < raw.size && raw[index].char == "\n") index++
                continue
            }
            current += raw[index]
            index++
        }
        if (current.isNotEmpty()) out += current
        return out
    }

    private fun tokens(glyphs: List<Glyph>, keepSelectedTogether: Boolean): List<Token> {
        val out = ArrayList<Token>()
        var index = 0
        while (index < glyphs.size) {
            val glyph = glyphs[index]
            when {
                glyph.char == "\n" -> {
                    out += Token(listOf(glyph), isNewline = true)
                    index++
                }
                // A selection of a few words wraps as one unit.
                keepSelectedTogether && glyph.selected -> {
                    val from = index
                    while (index < glyphs.size && glyphs[index].selected && glyphs[index].char != "\n") index++
                    out += Token(glyphs.subList(from, index))
                }
                glyph.char == " " || glyph.char == "\t" -> {
                    while (index < glyphs.size && (glyphs[index].char == " " || glyphs[index].char == "\t")) index++
                    out += Token(listOf(Glyph(" ", glyph.selected)), isSpace = true)
                }
                isLatinToken(glyph.char) -> {
                    val from = index
                    while (index < glyphs.size && isLatinToken(glyphs[index].char)) index++
                    out += Token(glyphs.subList(from, index))
                }
                else -> {
                    out += Token(listOf(glyph))
                    index++
                }
            }
        }
        return out
    }

    /**
     * Keeps a paragraph from ending on fewer than three letters by pulling the line above's last glyphs down, never
     * splitting a Latin word or leaving closing punctuation at a line's start.
     */
    private fun avoidShortLastLine(rows: MutableList<MutableList<Glyph>>, maxWidth: Float, width: (String) -> Float) {
        if (rows.size < 2) return
        fun letters(row: List<Glyph>) = row.count { isLetter(it.char) }
        val above = ArrayList(rows[rows.size - 2])
        val last = ArrayList(rows[rows.size - 1])
        if (letters(last) >= 3 || last.any { isLatinToken(it.char) }) return
        val keep = above.size
        while (letters(last) < 3 || startsNoLine(last.firstOrNull()?.char)) {
            val moved = above.lastOrNull() ?: break
            if (above.size <= keep - 4 || above.size < 6) break
            if (isLatinToken(moved.char) || moved.char == " ") break
            last.add(0, above.removeAt(above.size - 1))
        }
        if (letters(last) < 3 || startsNoLine(last.firstOrNull()?.char) || width(last.joinToString("") { it.char }) > maxWidth) return
        rows[rows.size - 2] = above
        rows[rows.size - 1] = last
    }

    /** The card's lines for [slice], each no wider than [maxWidth] by [width]. */
    fun lines(slice: ShareCardSlice, maxWidth: Float, width: (String) -> Float): List<Line> {
        val keepSelectedTogether = ShareCardText.measureUnits(slice.selectedText) <= SHORT_SELECTION_UNITS
        val all = paragraphs(slice)
        val out = ArrayList<Line>()
        all.forEachIndexed { paragraphIndex, paragraph ->
            val rows = ArrayList<MutableList<Glyph>>()
            var current = ArrayList<Glyph>()
            var currentWidth = 0f
            fun flush() {
                while (current.lastOrNull()?.char == " ") current.removeAt(current.size - 1)
                if (current.isNotEmpty()) rows += current
                current = ArrayList()
                currentWidth = 0f
            }
            fun push(token: Token, tokenWidth: Float) {
                if (tokenWidth > maxWidth && token.glyphs.size > 1) {
                    // An unbroken token wider than the measure breaks per glyph.
                    for (glyph in token.glyphs) {
                        val glyphWidth = width(glyph.char)
                        if (currentWidth + glyphWidth > maxWidth && current.isNotEmpty()) flush()
                        current += glyph
                        currentWidth += glyphWidth
                    }
                    return
                }
                current += token.glyphs
                currentWidth += tokenWidth
            }
            for (token in tokens(paragraph, keepSelectedTogether)) {
                if (token.isNewline) {
                    flush()
                    continue
                }
                if (token.isSpace && current.isEmpty()) continue
                val tokenWidth = width(token.text)
                if (currentWidth + tokenWidth <= maxWidth || current.isEmpty()) {
                    push(token, tokenWidth)
                    continue
                }
                // Closing punctuation hangs at the line's end instead of starting a line.
                if (token.glyphs.size == 1 && startsNoLine(token.glyphs[0].char)) {
                    current += token.glyphs
                    flush()
                    continue
                }
                // An opening bracket moves down with the text it opens.
                val carry = if (current.size > 1 && endsNoLine(current.last().char)) current.removeAt(current.size - 1) else null
                flush()
                if (carry != null) {
                    current += carry
                    currentWidth = width(carry.char)
                }
                if (!token.isSpace) push(token, tokenWidth)
            }
            flush()
            avoidShortLastLine(rows, maxWidth, width)
            rows.forEachIndexed { rowIndex, row ->
                val segments = ArrayList<Segment>()
                for (glyph in row) {
                    val last = segments.lastOrNull()
                    if (last != null && last.selected == glyph.selected) segments[segments.size - 1] = last.copy(text = last.text + glyph.char)
                    else segments += Segment(glyph.char, glyph.selected)
                }
                out += Line(segments, paragraphEnd = rowIndex == rows.size - 1 && paragraphIndex < all.size - 1)
            }
        }
        return out
    }

    /** [text] on at most [maxLines] lines of [maxWidth], the last ending in an ellipsis when it does not fit. */
    private fun wrap(text: String, maxWidth: Float, maxLines: Int, width: (String) -> Float): List<String> {
        val cleaned = text.trim().replace(Regex("\\s+"), " ")
        if (cleaned.isEmpty()) return emptyList()
        val out = ArrayList<String>()
        var current = ""
        for (glyph in cleaned.glyphs(false)) {
            if (width(current + glyph.char) <= maxWidth || current.isEmpty()) {
                current += glyph.char
                continue
            }
            if (out.size == maxLines - 1) {
                var cut = current.trimEnd()
                while (cut.codePointCount(0, cut.length) > 1 && width("$cut…") > maxWidth) {
                    cut = cut.substring(0, cut.offsetByCodePoints(cut.length, -1)).trimEnd()
                }
                out += "$cut…"
                return out
            }
            out += current.trimEnd()
            current = if (glyph.char == " ") "" else glyph.char
        }
        if (current.isNotBlank()) out += current.trim()
        return out.take(maxLines)
    }

    // Drawing

    /** Text set at the card's own sizes under the export scale, on advances that are not rounded to pixels first. */
    private fun textPaint(typeface: Typeface, size: Float, color: Int = INK) = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        this.typeface = typeface
        textSize = size
        this.color = color
        isSubpixelText = true
        isLinearText = true
    }

    /**
     * The context's colour from alpha [from] at [top] to [to] at [bottom] on an ease-in-out curve, so a fade has no
     * visible start or end band.
     */
    private fun ramp(top: Float, bottom: Float, from: Float, to: Float): Shader {
        val steps = 12
        val stops = FloatArray(steps + 1) { it / steps.toFloat() }
        val colors = IntArray(steps + 1) {
            val t = stops[it]
            val eased = if (t < 0.5f) 4 * t * t * t else 1 - (-2 * t + 2).pow(3) / 2
            context(from + (to - from) * eased)
        }
        return LinearGradient(0f, top, 0f, bottom, colors, stops, Shader.TileMode.CLAMP)
    }

    /** Where the store codes are on a card [height] tall. */
    fun codeRects(height: Float): Pair<RectF, RectF> {
        val y = height - FOOTER_CHROME + FOOTER_GAP + QR_PLATE_PAD
        return RectF(PLATE_X + QR_PLATE_PAD, y, PLATE_X + QR_PLATE_PAD + QR_SIDE, y + QR_SIDE) to
            RectF(PLATE_RIGHT - QR_PLATE_PAD - QR_SIDE, y, PLATE_RIGHT - QR_PLATE_PAD, y + QR_SIDE)
    }

    /** The card for [slice], [scale] pixels to a unit: 1,320 pixels wide at 3. */
    fun render(context: Context, slice: ShareCardSlice, title: String, date: Calendar = Calendar.getInstance(), scale: Float = 3f): ShareCardImage {
        val type = bodyType(slice)
        val body = textPaint(DesignFonts.inter(context, DesignFonts.regular), type.fontSize)
        val rows = lines(slice, CONTENT_WIDTH, body::measureText)

        val bodyTop = HEADER_BASELINE + 4 + if (slice.beforeContext.isEmpty()) 42 else 34
        val bodyHeight = rows.fold(0f) { sum, row -> sum + type.lineHeight + if (row.paragraphEnd) type.paragraphGap else 0f }
        val naturalHeight = bodyTop + bodyHeight + 36 + FOOTER_CHROME
        val height = ceil(maxOf(MIN_PAGE_HEIGHT, naturalHeight))
        // A short passage sits just above the optical centre of the free space.
        val bodyShift = (height - naturalHeight) * 0.42f
        val (iosCode, androidCode) = codeRects(height)

        val bitmap = Bitmap.createBitmap((PAGE_WIDTH * scale).roundToInt(), (height * scale).roundToInt(), Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        canvas.scale(scale, scale)
        canvas.drawColor(PAPER)

        // Header, on one baseline: the address on the left, the date on the right.
        canvas.drawText("comma.surf", MARGIN, HEADER_BASELINE, textPaint(DesignFonts.inter(context, DesignFonts.medium), 10f, INK_SECONDARY))
        val dateText = dateLabel(date)
        val datePaint = textPaint(Typeface.create(Typeface.MONOSPACE, 500, false), 9.5f, META).apply { letterSpacing = 0.4f / 9.5f }
        // Letter spacing is half before and half after each glyph; the last glyph's ends at the margin.
        canvas.drawText(dateText, MARGIN + CONTENT_WIDTH - datePaint.measureText(dateText) + 0.2f, HEADER_BASELINE, datePaint)

        // Body. The selection in ink; the context around it ramps from paper to grey toward the selection, so it
        // reads as the page it was cut from.
        val baselineOffset = type.lineHeight / 2 + type.fontSize * 0.36f
        val tops = FloatArray(rows.size)
        var cursor = bodyTop + bodyShift
        rows.forEachIndexed { index, row ->
            tops[index] = cursor
            cursor += type.lineHeight + if (row.paragraphEnd) type.paragraphGap else 0f
        }
        val textBottom = cursor
        val firstSelected = rows.indexOfFirst { it.hasSelected }
        val lastSelected = rows.indexOfLast { it.hasSelected }
        val fadeIn = if (firstSelected > 0) ramp(tops[0], tops[firstSelected], 0.12f, 1f) else null
        val fadeOut = if (lastSelected in 0 until rows.size - 1) ramp(tops[lastSelected] + type.lineHeight, textBottom, 1f, 0f) else null
        rows.forEachIndexed { index, row ->
            var x = MARGIN
            for (segment in row.segments) {
                body.shader = null
                when {
                    segment.selected -> body.color = INK
                    fadeIn != null && index <= firstSelected -> body.shader = fadeIn
                    fadeOut != null && index >= lastSelected -> body.shader = fadeOut
                    else -> body.color = context(1f)
                }
                if (body.shader != null) body.color = Color.BLACK
                canvas.drawText(segment.text, x, tops[index] + baselineOffset, body)
                x += body.measureText(segment.text)
            }
        }

        // Footer, on the same paper with no rule. The Task's title top left, the lockup bottom left; the store codes
        // on columns 3 and 4.
        val footerTop = height - FOOTER_CHROME + FOOTER_GAP
        val titlePaint = textPaint(DesignFonts.inter(context, DesignFonts.medium), 12f)
        var titleBaseline = footerTop + 12
        for (row in wrap(title, COLUMN * 2 + GUTTER, 2, titlePaint::measureText)) {
            canvas.drawText(row, MARGIN, titleBaseline, titlePaint)
            titleBaseline += 17
        }

        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = INK }
        val lockupHeight = 16f
        canvas.save()
        canvas.translate(MARGIN, iosCode.bottom - lockupHeight)
        canvas.scale(lockupHeight / ShareCardArt.LOCKUP_HEIGHT, lockupHeight / ShareCardArt.LOCKUP_HEIGHT)
        canvas.drawPath(PathParser.createPathFromPathData(ShareCardArt.LOCKUP), fill)
        canvas.restore()

        // The store codes share one raised plate.
        val plate = RectF(PLATE_X, footerTop, PLATE_RIGHT, footerTop + PLATE_HEIGHT)
        canvas.drawRoundRect(plate, 6f, 6f, Paint(Paint.ANTI_ALIAS_FLAG).apply { color = Color.WHITE })
        canvas.drawRoundRect(plate, 6f, 6f, Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 0.5f
            color = PLATE_HAIRLINE
        })
        ShareCardCode(ShareCardCodes.IOS, ShareCardCodes.SIZE).draw(canvas, iosCode, ShareCardCode.Mark.APPLE, INK)
        ShareCardCode(ShareCardCodes.ANDROID, ShareCardCodes.SIZE).draw(canvas, androidCode, ShareCardCode.Mark.ANDROID, INK)
        return ShareCardImage(bitmap, height, iosCode, androidCode)
    }

    /** `2026.11.27`, in the device's time zone. */
    fun dateLabel(date: Calendar): String =
        "%04d.%02d.%02d".format(java.util.Locale.ROOT, date[Calendar.YEAR], date[Calendar.MONTH] + 1, date[Calendar.DAY_OF_MONTH])
}

/**
 * A store's QR code drawn as the download page draws its own: round data dots, concentric rounded finder squares,
 * solid alignment patterns, and a cleared centre that carries the platform's mark.
 */
internal class ShareCardCode(bits: String, val size: Int) {
    enum class Mark { APPLE, ANDROID }

    private val data = Base64.decode(bits, Base64.DEFAULT)

    fun dark(row: Int, col: Int): Boolean {
        val index = row * size + col
        return data[index shr 3].toInt() and (0x80 shr (index and 7)) != 0
    }

    private fun isFinder(row: Int, col: Int): Boolean {
        val top = row < FINDER
        val left = col < FINDER
        return (top && left) || (top && col >= size - FINDER) || (row >= size - FINDER && left)
    }

    /** The alignment patterns' centres for this version (ISO/IEC 18004, Annex E). */
    private fun alignmentCenters(): List<Int> {
        val version = (size - 17) / 4
        if (version <= 1) return emptyList()
        val count = version / 7 + 2
        val step = (version * 8 + count * 3 + 5) / (count * 4 - 4) * 2
        val centers = arrayListOf(6)
        var position = size - 7
        while (centers.size < count) {
            centers.add(1, position)
            position -= step
        }
        return centers
    }

    fun draw(canvas: Canvas, rect: RectF, mark: Mark, color: Int) {
        val unit = rect.width() / size
        val clearStart = (size - CENTER_CLEAR) / 2
        val clear = clearStart until clearStart + CENTER_CLEAR
        fun inCenter(row: Int, col: Int) = row in clear && col in clear
        val centers = alignmentCenters()
        val alignments = centers.flatMap { row -> centers.map { row to it } }.filter { (row, col) ->
            !isFinder(row - 2, col - 2) && !isFinder(row + 2, col + 2) && !isFinder(row - 2, col + 2) && !isFinder(row + 2, col - 2) &&
                !inCenter(row, col)
        }
        fun inAlignment(row: Int, col: Int) = alignments.any { (r, c) -> abs(row - r) <= 2 && abs(col - c) <= 2 }
        val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { this.color = color }

        canvas.save()
        canvas.translate(rect.left, rect.top)
        canvas.scale(unit, unit)
        val dots = Path()
        for (row in 0 until size) for (col in 0 until size) {
            if (dark(row, col) && !isFinder(row, col) && !inCenter(row, col) && !inAlignment(row, col)) {
                dots.addCircle(col + 0.5f, row + 0.5f, DOT_RADIUS, Path.Direction.CW)
            }
        }
        canvas.drawPath(dots, fill)

        val squares = Path().apply { fillType = Path.FillType.EVEN_ODD }
        fun square(x: Int, y: Int, side: Float, radius: Float) =
            squares.addRoundRect(x.toFloat(), y.toFloat(), x + side, y + side, radius, radius, Path.Direction.CW)
        for ((x, y) in listOf(0 to 0, size - FINDER to 0, 0 to size - FINDER)) {
            square(x, y, 7f, 2f)
            square(x + 1, y + 1, 5f, 1.4f)
            square(x + 2, y + 2, 3f, 0.9f)
        }
        for ((row, col) in alignments) {
            square(col - 2, row - 2, 5f, 1.4f)
            square(col - 1, row - 1, 3f, 0.9f)
            square(col, row, 1f, 0.5f)
        }
        canvas.drawPath(squares, fill)
        canvas.restore()

        val markStart = (size - CENTER_MARK) / 2f * unit
        val markScale = CENTER_MARK * unit / 24f
        canvas.save()
        canvas.translate(rect.left + markStart, rect.top + markStart)
        canvas.scale(markScale, markScale)
        when (mark) {
            Mark.APPLE -> canvas.drawPath(PathParser.createPathFromPathData(ShareCardArt.APPLE), fill)
            Mark.ANDROID -> {
                canvas.drawPath(PathParser.createPathFromPathData(ShareCardArt.ANDROID_HEAD).apply { fillType = Path.FillType.EVEN_ODD }, fill)
                canvas.drawPath(PathParser.createPathFromPathData(ShareCardArt.ANDROID_ANTENNAE), Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    style = Paint.Style.STROKE
                    strokeWidth = 2f
                    strokeCap = Paint.Cap.ROUND
                    this.color = color
                })
            }
        }
        canvas.restore()
    }

    private companion object {
        const val FINDER = 7
        /** Modules cleared around the centre mark, and the modules the mark spans. */
        const val CENTER_CLEAR = 11
        const val CENTER_MARK = 9
        const val DOT_RADIUS = 0.42f
    }
}
