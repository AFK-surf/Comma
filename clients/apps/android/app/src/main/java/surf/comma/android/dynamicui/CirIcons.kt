package surf.comma.android.dynamicui

import android.graphics.Canvas
import android.graphics.ColorFilter
import android.graphics.Matrix
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.drawable.Drawable
import androidx.annotation.ColorInt
import androidx.core.graphics.PathParser

/**
 * Native 24x24 vector icon table for all 27 contract `VIEW_ICONS`
 * (`clients/packages/chat-contract/src/dynamic-ui/viewTree.ts`).
 * Paths are parsed once per icon key and cached; [Drawable.draw] performs zero allocations.
 */
internal object CirIcons {
    private val PATH_DATA: Map<String, String> = mapOf(
        "sun" to "M12 8a4 4 0 1 0 0 8a4 4 0 1 0 0-8M12 2v2M12 20v2M4.93 4.93l1.41 1.41M17.66 17.66l1.41 1.41M2 12h2M20 12h2M6.34 17.66l-1.41 1.41M19.07 4.93l-1.41 1.41",
        "moon" to "M21 12.79A9 9 0 1 1 11.21 3 7 7 0 0 0 21 12.79z",
        "cloud" to "M17.5 19H9a7 7 0 1 1 6.71-9h1.79a4.5 4.5 0 1 1 0 9z",
        "partly-cloudy" to "M12 2v2M4.93 4.93l1.41 1.41M20 12h2M19.07 4.93l-1.41 1.41M15.95 10A4 4 0 0 0 8.5 8.5M17.5 19H9a5 5 0 1 1 4.7-6.7A3.5 3.5 0 1 1 17.5 19z",
        "rain" to "M4 14.9A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.24M8 19v2M12 19v2M16 19v2",
        "snow" to "M4 14.9A7 7 0 1 1 15.71 8h1.79a4.5 4.5 0 0 1 2.5 8.24M8 18h.01M12 20h.01M16 18h.01",
        "clock" to "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20M12 6v6l4 2",
        "calendar" to "M8 2v4M16 2v4M3 10h18M5 4h14a2 2 0 0 1 2 2v14a2 2 0 0 1-2 2H5a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2z",
        "location" to "M20 10c0 6-8 12-8 12s-8-6-8-12a8 8 0 0 1 16 0zM12 7a3 3 0 1 0 0 6a3 3 0 1 0 0-6",
        "bell" to "M18 8A6 6 0 0 0 6 8c0 7-3 9-3 9h18s-3-2-3-9M13.73 21a2 2 0 0 1-3.46 0",
        "check" to "M20 6L9 17l-5-5",
        "info" to "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20M12 16v-4M12 8h.01",
        "tag" to "M20.59 13.41l-7.17 7.17a2 2 0 0 1-2.83 0L2 12V2h10l8.59 8.59a2 2 0 0 1 0 2.82zM7 7h.01",
        "train" to "M6 4h12a2 2 0 0 1 2 2v10a2 2 0 0 1-2 2H6a2 2 0 0 1-2-2V6a2 2 0 0 1 2-2zM4 11h16M12 4v7M8 18l-2 4M16 18l2 4M8 15h.01M16 15h.01",
        "airplane" to "M17.8 19.2L16 11l3.5-3.5C21 6 21.5 4 21 3c-1-.5-3 0-4.5 1.5L13 8 4.8 6.2c-.5-.1-.9.1-1.1.5l-.3.5c-.2.5-.1 1 .3 1.3L9 12l-2 3H4l-1 1 3 2 2 3 1-1v-3l3-2 3.5 5.3c.3.4.8.5 1.3.3l.5-.2c.4-.3.6-.7.5-1.2z",
        "car" to "M19 17h2c.6 0 1-.4 1-1v-3c0-.9-.7-1.7-1.5-1.9L18.7 10l-2-4.2A2 2 0 0 0 14.9 4.5H9.1a2 2 0 0 0-1.8 1.3L5.3 10l-1.8 1.1C2.7 11.3 2 12.1 2 13v3c0 .6.4 1 1 1h2M7 17a2 2 0 1 0 0 4a2 2 0 1 0 0-4M17 17a2 2 0 1 0 0 4a2 2 0 1 0 0-4M9 17h6",
        "shopping-bag" to "M6 2L3 6v14a2 2 0 0 0 2 2h14a2 2 0 0 0 2-2V6l-3-4zM3 6h18M16 10a4 4 0 0 1-8 0",
        "git-pr" to "M6 3a3 3 0 1 0 0 6a3 3 0 1 0 0-6M18 15a3 3 0 1 0 0 6a3 3 0 1 0 0-6M6 9v12M13 6h3a2 2 0 0 1 2 2v7",
        "git-merge" to "M6 3a3 3 0 1 0 0 6a3 3 0 1 0 0-6M18 15a3 3 0 1 0 0 6a3 3 0 1 0 0-6M6 9v12M6 9a9 9 0 0 0 9 9",
        "git-commit" to "M12 9a3 3 0 1 0 0 6a3 3 0 1 0 0-6M3 12h6M15 12h6",
        "git-branch" to "M6 3v12M18 3a3 3 0 1 0 0 6a3 3 0 1 0 0-6M6 15a3 3 0 1 0 0 6a3 3 0 1 0 0-6M18 9a9 9 0 0 1-9 9",
        "circle-dot" to "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20M12 11a1 1 0 1 0 0 2a1 1 0 1 0 0-2",
        "file-text" to "M14 2H6a2 2 0 0 0-2 2v16a2 2 0 0 0 2 2h12a2 2 0 0 0 2-2V8zM14 2v6h6M16 13H8M16 17H8M10 9H8",
        "users" to "M16 21v-2a4 4 0 0 0-4-4H6a4 4 0 0 0-4 4v2M9 3a4 4 0 1 0 0 8a4 4 0 1 0 0-8M22 21v-2a4 4 0 0 0-3-3.87M16 3.13a4 4 0 0 1 0 7.75",
        "message-square" to "M21 15a2 2 0 0 1-2 2H7l-4 4V5a2 2 0 0 1 2-2h14a2 2 0 0 1 2 2z",
        "check-circle" to "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20M9 12l2 2 4-4",
        "alert-circle" to "M12 2a10 10 0 1 0 0 20a10 10 0 1 0 0-20M12 8v4M12 16h.01",
    )

    private val PARSED: Map<String, Path> by lazy {
        PATH_DATA.mapValues { (_, d) ->
            runCatching { PathParser.createPathFromPathData(d) }.getOrElse { Path() }
        }
    }

    val allNames: Set<String> get() = PATH_DATA.keys

    fun has(name: String?): Boolean = name != null && name.trim().lowercase() in PATH_DATA

    fun drawable(name: String?, @ColorInt color: Int): Drawable? {
        val key = name?.trim()?.lowercase() ?: return null
        val path = PARSED[key] ?: return null
        return VectorGlyphDrawable(path, color)
    }

    private class VectorGlyphDrawable(
        private val sourcePath: Path,
        @ColorInt color: Int,
    ) : Drawable() {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            this.color = color
            strokeWidth = 2f
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }
        private val scaledPath = Path()
        private val matrix = Matrix()

        override fun onBoundsChange(bounds: android.graphics.Rect) {
            super.onBoundsChange(bounds)
            val w = bounds.width().toFloat().coerceAtLeast(1f)
            val h = bounds.height().toFloat().coerceAtLeast(1f)
            val s = minOf(w, h) / 24f
            matrix.reset()
            matrix.setScale(s, s)
            matrix.postTranslate(bounds.left + (w - 24f * s) / 2f, bounds.top + (h - 24f * s) / 2f)
            sourcePath.transform(matrix, scaledPath)
            paint.strokeWidth = (1.9f * s).coerceAtLeast(1f)
        }

        override fun draw(canvas: Canvas) {
            canvas.drawPath(scaledPath, paint)
        }

        override fun setAlpha(alpha: Int) {
            paint.alpha = alpha
        }

        override fun setColorFilter(colorFilter: ColorFilter?) {
            paint.colorFilter = colorFilter
        }

        @Deprecated("Deprecated in Java")
        override fun getOpacity(): Int = PixelFormat.TRANSLUCENT
    }
}
