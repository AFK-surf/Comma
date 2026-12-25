package surf.comma.android.chat.render

import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.DesignTypography.Level

/**
 * The sizes a message's headings take, on the design scale: three steps over the body text, then
 * the body size. A heading is never smaller than the text it opens, and large type sits a little
 * tighter (docs/DESIGN.md §3.1).
 */
internal object ChatHeadings {
    /** Message body text. */
    const val BODY_SP = 16f

    data class Style(val scale: Float, val letterSpacingEm: Float)

    private val steps = listOf(Level.TITLE2, Level.TITLE3, Level.LARGE)
        .map { DesignTypography.size(it, promote = false) }
        .map { Style(it.sp / BODY_SP, it.letterSpacingEm) }
    private val body = Style(1f, 0f)

    /** The style of a heading of [level], 1 to 6. */
    fun of(level: Int): Style = steps.getOrElse(level.coerceAtLeast(1) - 1) { body }
}
