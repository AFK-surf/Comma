package surf.comma.android.chat.render

import android.graphics.Canvas
import android.graphics.Paint
import android.text.Layout
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.style.CharacterStyle
import android.text.style.MetricAffectingSpan
import android.text.style.ReplacementSpan
import android.text.style.TypefaceSpan
import kotlin.math.roundToInt

/**
 * The small space between a Chinese character and a Latin word or number set right
 * against it, which the other clients' text engines add and this one does not. The text itself is
 * unchanged, so what is copied, read aloud and searched is what was written.
 *
 * The space belongs to the Chinese character, so the Latin word keeps its own shaping and breaks.
 */
internal object HanLatinGap {
    /** As CSS `text-autospace` sets it. */
    const val EM = 0.125f
    private const val CODE_FAMILY = "monospace"

    fun addTo(text: SpannableStringBuilder) {
        var at = 0
        while (at < text.length) {
            val char = Character.codePointAt(text, at)
            val next = at + Character.charCount(char)
            if (isHan(char)) {
                val before = at > 0 && isWord(Character.codePointBefore(text, at))
                val after = next < text.length && isWord(Character.codePointAt(text, next))
                if ((before || after) && isPlain(text, at, next)) {
                    text.setSpan(HanGapSpan(before, after), at, next, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                }
            }
            at = next
        }
    }

    /**
     * Takes the space off where [text] breaks into lines: at a line's edge it sets nothing apart.
     * True when there was one, and the text has to be laid out again.
     * A word that then just fits on the line above stays there, without the space.
     */
    fun trimLineEdges(text: CharSequence, layout: Layout): Boolean {
        if (text !is Spanned || layout.lineCount < 2) return false
        var trimmed = false
        for (line in 0 until layout.lineCount) {
            val start = layout.getLineStart(line)
            val end = layout.getLineEnd(line)
            for (span in text.getSpans(start, end, HanGapSpan::class.java)) {
                if (span.before && text.getSpanStart(span) == start) {
                    span.before = false
                    trimmed = true
                }
                if (span.after && text.getSpanEnd(span) == end) {
                    span.after = false
                    trimmed = true
                }
            }
        }
        return trimmed
    }

    /**
     * A character drawn by its own span takes the size and weight of the text around it but not a
     * colour, a line or a block, so words in a link, struck out or in code keep their own drawing.
     */
    private fun isPlain(text: Spanned, start: Int, end: Int) =
        text.getSpans(start, end, CharacterStyle::class.java)
            .all {
                it is MetricAffectingSpan && it !is InlineCodeSpan && it !is ReplacementSpan &&
                    (it as? TypefaceSpan)?.family != CODE_FAMILY
            }

    private fun isHan(char: Int) = Character.isLetter(char) && when (Character.UnicodeScript.of(char)) {
        Character.UnicodeScript.HAN, Character.UnicodeScript.HIRAGANA, Character.UnicodeScript.KATAKANA -> true
        else -> false
    }

    private fun isWord(char: Int) = Character.isDigit(char) || Character.isLetter(char) &&
        when (Character.UnicodeScript.of(char)) {
            Character.UnicodeScript.LATIN, Character.UnicodeScript.GREEK, Character.UnicodeScript.CYRILLIC -> true
            else -> false
        }
}

/** One Chinese character with [HanLatinGap] on the sides that touch a Latin word. */
private class HanGapSpan(var before: Boolean, var after: Boolean) : ReplacementSpan() {
    override fun getSize(paint: Paint, text: CharSequence, start: Int, end: Int, metrics: Paint.FontMetricsInt?): Int {
        // The line keeps the height of the lines around it: the metrics are the text's own, not those
        // of the font the character falls back to.
        metrics?.let(paint::getFontMetricsInt)
        val gaps = (if (before) 1 else 0) + (if (after) 1 else 0)
        return (paint.measureText(text, start, end) + gaps * gap(paint)).roundToInt()
    }

    override fun draw(
        canvas: Canvas, text: CharSequence, start: Int, end: Int,
        x: Float, top: Int, y: Int, bottom: Int, paint: Paint,
    ) {
        canvas.drawText(text, start, end, if (before) x + gap(paint) else x, y.toFloat(), paint)
    }

    private fun gap(paint: Paint) = paint.textSize * HanLatinGap.EM
}
