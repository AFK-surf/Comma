package surf.comma.android.chat.share

/** How the selected words meet the text beside them on a share card. */
internal enum class ShareJoin { INLINE, INLINE_SPACE, PARAGRAPH }

/** A selection in a message with the text around it in the same message, as the share card takes it. */
internal data class SelectionShare(
    val selectedText: String,
    val beforeContext: String = "",
    val afterContext: String = "",
    val beforeJoin: ShareJoin = ShareJoin.PARAGRAPH,
    val afterJoin: ShareJoin = ShareJoin.PARAGRAPH,
)

/** What one share card shows: the selection, and about two lines of the text before and after it. */
internal data class ShareCardSlice(
    val beforeContext: String,
    val beforeJoin: ShareJoin,
    val selectedText: String,
    val afterContext: String,
    val afterJoin: ShareJoin,
)

/**
 * The share card's text rules, the same as the desktop's (`shareTextLayout.ts`): how much one card holds, and how the
 * context around a selection is cut.
 */
internal object ShareCardText {
    /** The visible characters one card holds. A longer selection is refused with a notice, not split. */
    const val MAX_CHARS = 600
    /** About two lines of context above and below the selection. */
    const val CONTEXT_MAX_UNITS = 42.0

    private const val PARAGRAPH_BREAK_UNITS = 22.0
    private const val SINGLE_BREAK_UNITS = 10.0
    private const val NEWLINE = '\n'.code

    private fun isWideGlyph(code: Int) = code in 0x1100..0x115F || code in 0x2E80..0xA4CF || code in 0xAC00..0xD7A3 ||
        code in 0xF900..0xFAFF || code in 0xFE10..0xFE6F || code in 0xFF00..0xFF60 || code in 0x20000..0x3FFFF

    private fun isSpace(code: Int) = Character.isWhitespace(code) || Character.isSpaceChar(code)

    private fun units(code: Int): Double = when {
        code == NEWLINE -> SINGLE_BREAK_UNITS
        isWideGlyph(code) -> 1.0
        isSpace(code) -> 0.35
        else -> 0.55
    }

    private fun String.points(): IntArray = codePoints().toArray()
    private fun IntArray.text(from: Int = 0, to: Int = size): String = String(this, from, to - from)

    /** The visual length in CJK-width units; a blank line between paragraphs counts as a gap. */
    fun measureUnits(text: String): Double {
        val points = text.points()
        var total = 0.0
        var index = 0
        while (index < points.size) {
            if (points[index] == NEWLINE && points.getOrNull(index + 1) == NEWLINE) {
                total += PARAGRAPH_BREAK_UNITS
                while (index < points.size && points[index] == NEWLINE) index++
                continue
            }
            total += units(points[index])
            index++
        }
        return total
    }

    /** The visible, non-whitespace characters. */
    fun countDisplayChars(text: String): Int = text.points().count { !isSpace(it) }

    fun exceedsLimit(text: String): Boolean = countDisplayChars(text) > MAX_CHARS

    private fun Int.isIn(set: String) = this <= 0xFFFF && set.indexOf(toChar()) >= 0
    private fun isStrongBreak(code: Int?) = code != null && code.isIn("。！？.!?\n")
    private fun isSoftBreak(code: Int?) = code != null && (code.isIn("，；：、,;:") || isSpace(code))
    private fun isLatinWord(code: Int?) = code != null && (code in 'A'.code..'Z'.code || code in 'a'.code..'z'.code ||
        code in '0'.code..'9'.code || code == '_'.code || code == '\''.code || code == '-'.code)

    private fun takePrefix(text: String, maxUnits: Double): String {
        val points = text.points()
        var total = 0.0
        var cut = points.size
        for (index in points.indices) {
            val next = total + if (points[index] == NEWLINE && points.getOrNull(index + 1) == NEWLINE) PARAGRAPH_BREAK_UNITS
                else units(points[index])
            if (next > maxUnits && index > 0) {
                cut = index
                break
            }
            total = next
        }
        if (cut >= points.size) return text

        val minWindow = maxOf(1, (cut * 0.72).toInt())
        var paragraph = -1
        var sentence = -1
        var soft = -1
        for (index in cut downTo minWindow) {
            val previous = points.getOrNull(index - 1)
            val current = points.getOrNull(index)
            if (previous == NEWLINE && points.getOrNull(index - 2) == NEWLINE && paragraph == -1) paragraph = index
            if (isStrongBreak(previous) && sentence == -1) sentence = index
            if (isSoftBreak(previous) && soft == -1) soft = index
            if (soft == -1 && isLatinWord(previous) && !isLatinWord(current)) soft = index
        }
        var resolved = when {
            paragraph != -1 -> paragraph
            sentence != -1 -> sentence
            soft != -1 -> soft
            else -> cut
        }
        if (resolved > 1 && isLatinWord(points.getOrNull(resolved - 1)) && isLatinWord(points.getOrNull(resolved))) {
            var walk = resolved
            while (walk > minWindow && isLatinWord(points.getOrNull(walk - 1))) walk--
            if (walk > minWindow) resolved = walk
        }
        return points.text(to = resolved).trimEnd()
    }

    /** The last [maxUnits] of the text before the selection, so it runs into the selection's first word. */
    fun trimBefore(context: String, maxUnits: Double = CONTEXT_MAX_UNITS): String {
        val trimmed = context.trim()
        if (trimmed.isEmpty()) return ""
        if (measureUnits(trimmed) <= maxUnits) return trimmed

        val points = trimmed.points()
        var total = 0.0
        var start = 0
        for (index in points.indices.reversed()) {
            total += if (points[index] == NEWLINE && points.getOrNull(index - 1) == NEWLINE) PARAGRAPH_BREAK_UNITS else units(points[index])
            if (total >= maxUnits) {
                start = index
                break
            }
        }
        // Not in the middle of a Latin word: on to the next word.
        if (start > 0 && isLatinWord(points.getOrNull(start - 1)) && isLatinWord(points.getOrNull(start))) {
            var walk = start
            val limit = minOf(points.size - 1, start + 18)
            while (walk < limit && isLatinWord(points[walk])) walk++
            while (walk < limit && points[walk] == ' '.code) walk++
            if (walk < points.size) start = walk
        }
        // Nor on the punctuation the cut left in front.
        while (start < points.size - 1 && (isSpace(points[start]) || points[start].isIn("，。！？；：、.,!?;:"))) start++
        return points.text(from = start).trimStart()
    }

    /** The first [maxUnits] of the text after the selection, cut at a sentence or word end. */
    fun trimAfter(context: String, maxUnits: Double = CONTEXT_MAX_UNITS): String {
        val trimmed = context.trim()
        if (trimmed.isEmpty()) return ""
        return if (measureUnits(trimmed) <= maxUnits) trimmed else takePrefix(trimmed, maxUnits)
    }

    fun plan(share: SelectionShare): ShareCardSlice {
        val before = trimBefore(share.beforeContext)
        val after = trimAfter(share.afterContext)
        return ShareCardSlice(
            beforeContext = before,
            beforeJoin = if (before.isEmpty()) ShareJoin.PARAGRAPH else share.beforeJoin,
            selectedText = share.selectedText.trim(),
            afterContext = after,
            afterJoin = if (after.isEmpty()) ShareJoin.PARAGRAPH else share.afterJoin,
        )
    }

    /**
     * The selection from [start] to [end] of a message's selectable [text] with the text around it; null when it
     * covers no words. The text parts its blocks with a blank line and its list items with a line break
     * (`SelectableText`), which the card keeps.
     */
    fun selection(text: String, start: Int, end: Int): SelectionShare? {
        if (start < 0 || end > text.length || start >= end) return null
        val rawBefore = normalized(text.substring(0, start))
        val rawSelected = normalized(text.substring(start, end))
        val rawAfter = normalized(text.substring(end))
        val selected = rawSelected.trim()
        if (selected.isEmpty()) return null
        val before = rawBefore.trim()
        val after = rawAfter.trim()
        fun join(empty: Boolean, left: String, right: String) = when {
            empty || left.trimEnd(' ').endsWith('\n') || right.trimStart(' ').startsWith('\n') -> ShareJoin.PARAGRAPH
            left.endsWith(' ') || right.startsWith(' ') -> ShareJoin.INLINE_SPACE
            else -> ShareJoin.INLINE
        }
        return SelectionShare(selected, before, after, join(before.isEmpty(), rawBefore, rawSelected),
            join(after.isEmpty(), rawSelected, rawAfter))
    }

    private val lineEnds = Regex("\r\n?")
    private val spaces = Regex("[ \\t\\u000B\\u000C\\u00A0]+")
    private val spacedBreaks = Regex(" *\\n *")
    private val manyBreaks = Regex("\\n{3,}")

    private fun normalized(raw: String): String = raw.replace(lineEnds, "\n").replace("￼", "")
        .replace(spaces, " ").replace(spacedBreaks, "\n").replace(manyBreaks, "\n\n")
}
