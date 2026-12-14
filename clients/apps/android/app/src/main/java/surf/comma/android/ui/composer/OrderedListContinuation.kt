package surf.comma.android.ui.composer

/** Result of applying plain-text ordered-list continuation to a draft. */
data class OrderedListEdit(
    val text: String,
    val caret: Int,
    val replaceStart: Int,
    val replaceEnd: Int,
    val insertText: String,
)

private fun isInlineSpace(c: Char): Boolean = c == ' ' || c == '\t'

private fun isBlankSpan(text: String, start: Int, end: Int): Boolean {
    for (i in start until end) {
        if (!isInlineSpace(text[i])) return false
    }
    return true
}

/**
 * Computes the plain-text ordered-list edit for a newline replacing `[start, end)` in [text],
 * or `null` when the line is not an ordered-list item.
 */
fun orderedListNewline(text: String, start: Int, end: Int): OrderedListEdit? {
    val n = text.length
    val from = minOf(start, end).coerceIn(0, n)
    val to = maxOf(start, end).coerceIn(0, n)

    var lineStart = from
    while (lineStart > 0 && text[lineStart - 1] != '\n') {
        lineStart--
    }
    var lineEnd = to
    while (lineEnd < n && text[lineEnd] != '\n') {
        lineEnd++
    }

    var i = lineStart
    while (i < from && isInlineSpace(text[i])) {
        i++
    }
    val indentEnd = i

    var num = 0
    var digits = 0
    while (i < from) {
        val c = text[i]
        if (c in '0'..'9') {
            digits++
            if (digits > 9) return null
            num = num * 10 + (c - '0')
            i++
        } else {
            break
        }
    }
    if (digits == 0 || i + 1 >= from) return null
    if (text[i] != '.' || text[i + 1] != ' ') return null
    val itemStart = i + 2

    if (from == to && isBlankSpan(text, itemStart, from) && isBlankSpan(text, to, lineEnd)) {
        val next = text.substring(0, lineStart) + text.substring(lineEnd)
        return OrderedListEdit(next, lineStart, lineStart, lineEnd, "")
    }

    val indent = text.substring(lineStart, indentEnd)
    val insert = "\n$indent${num + 1}. "
    val next = text.substring(0, from) + insert + text.substring(to)
    return OrderedListEdit(next, from + insert.length, from, to, insert)
}
