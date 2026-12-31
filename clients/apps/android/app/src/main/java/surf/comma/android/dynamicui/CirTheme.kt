package surf.comma.android.dynamicui

import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.util.TypedValue
import android.widget.TextView
import androidx.annotation.ColorInt
import surf.comma.android.R
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.DesignTypography.Level
import kotlin.math.roundToInt

/**
 * Comma Android design tokens, semantic color resolution, status/badge deduplication,
 * and tile geometry/pagination rules for native CIR rendering.
 */
internal class CirTheme(context: Context, val dark: Boolean) {
    val themedContext: Context = context.createConfigurationContext(
        Configuration(context.resources.configuration).apply {
            uiMode = (uiMode and Configuration.UI_MODE_NIGHT_MASK.inv()) or
                if (dark) Configuration.UI_MODE_NIGHT_YES else Configuration.UI_MODE_NIGHT_NO
        }
    )
    val density: Float = context.resources.displayMetrics.density
    val metrics = context.resources.displayMetrics

    @ColorInt fun color(resId: Int): Int = themedContext.getColor(resId)

    @ColorInt val bgPrimary = color(R.color.token_bg_primary)
    @ColorInt val bgSecondary = color(R.color.token_bg_secondary)
    @ColorInt val bgTertiary = color(R.color.token_bg_tertiary)
    @ColorInt val bgQuaternary = color(R.color.token_bg_quaternary)
    @ColorInt val cardBg = color(R.color.token_card_primary)
    @ColorInt val textPrimary = color(R.color.token_text_primary)
    @ColorInt val textSecondary = color(R.color.token_text_secondary)
    @ColorInt val textTertiary = color(R.color.token_text_tertiary)
    @ColorInt val textQuaternary = color(R.color.token_text_quaternary)
    @ColorInt val borderPrimary = color(R.color.token_border_primary)
    @ColorInt val borderSecondary = color(R.color.token_border_secondary)
    @ColorInt val brand = color(R.color.token_bg_brand_solid)
    @ColorInt val success = color(R.color.token_fg_success)
    @ColorInt val warning = color(R.color.token_text_warning_primary)
    @ColorInt val error = color(R.color.token_fg_error)
    @ColorInt val info = color(R.color.token_label_blue)
    @ColorInt val hairline = withAlpha(textPrimary, if (dark) 0.10f else 0.08f)
    @ColorInt val pillBg = withAlpha(textPrimary, if (dark) 0.09f else 0.06f)

    fun dp(v: Float): Int = (v * density).roundToInt()
    fun dpf(v: Float): Float = v * density
    fun sp(v: Float): Float = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, v, metrics)

    @ColorInt
    fun toneColor(tone: String?): Int = when (tone?.lowercase()) {
        "brand", "accent" -> brand
        "info" -> info
        "success" -> success
        "warning" -> warning
        "error", "danger" -> error
        "muted" -> textTertiary
        "fg", "fg-primary" -> textPrimary
        "fg-secondary" -> textSecondary
        "fg-muted", "fg-tertiary" -> textTertiary
        "bg", "bg-primary" -> bgPrimary
        "bg-secondary" -> bgSecondary
        else -> textPrimary
    }

    @ColorInt
    fun toneSoftBg(tone: String?): Int = when (tone?.lowercase()) {
        "brand", "accent" -> withAlpha(brand, if (dark) 0.22f else 0.11f)
        "info" -> withAlpha(info, if (dark) 0.22f else 0.12f)
        "success" -> withAlpha(success, if (dark) 0.22f else 0.12f)
        "warning" -> withAlpha(warning, if (dark) 0.22f else 0.14f)
        "error", "danger" -> withAlpha(error, if (dark) 0.22f else 0.12f)
        else -> pillBg
    }

    @ColorInt
    fun statusColor(status: String?): Int = when (status?.lowercase()) {
        "done", "completed", "ok", "passed" -> success
        "active", "running", "in_progress" -> brand
        "waiting", "pending" -> warning
        "failed", "error", "blocked" -> error
        else -> textQuaternary
    }

    @ColorInt
    fun resolvePaint(light: String?, darkOverride: String?, fallback: Int): Int {
        val chosen = if (dark && darkOverride != null && CirContract.isSafePaint(darkOverride)) darkOverride else light
        if (chosen == null || !CirContract.isSafePaint(chosen)) return fallback
        if (chosen == "none") return Color.TRANSPARENT
        if (chosen.startsWith("#")) return parseHexColor(chosen) ?: fallback
        return toneColor(chosen)
    }

    fun roundedBg(@ColorInt fill: Int, radiusDp: Float, @ColorInt stroke: Int = Color.TRANSPARENT, strokeDp: Float = 0f): GradientDrawable =
        GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = dpf(radiusDp)
            setColor(fill)
            if (stroke != Color.TRANSPARENT && strokeDp > 0f) setStroke(dp(strokeDp).coerceAtLeast(1), stroke)
        }

    fun applyType(view: TextView, level: Level, weight: Int = DesignFonts.regular, tabular: Boolean = false) {
        DesignTypography.applyTo(view, level, weight, promote = false)
        if (tabular) view.fontFeatureSettings = "tnum"
    }

    fun chartPalette(): IntArray = intArrayOf(
        brand,
        info,
        success,
        warning,
        color(R.color.token_label_purple),
        color(R.color.token_label_orange),
        color(R.color.token_label_pink),
    )

    fun faceTint(name: String): Int {
        val palette = intArrayOf(
            color(R.color.token_inbox_badge_brand),
            color(R.color.token_inbox_badge_success),
            color(R.color.token_inbox_badge_warning),
            color(R.color.token_inbox_badge_purple),
            color(R.color.token_inbox_badge_orange),
            color(R.color.token_inbox_badge_pink),
        )
        var h = 0
        for (ch in name) h = 31 * h + ch.code
        return palette[kotlin.math.abs(h) % palette.size]
    }

    companion object {
        const val SMALL_TILE_DP = 158f
        const val MEDIUM_TILE_W_DP = 328f
        const val MEDIUM_TILE_H_DP = 158f
        const val LARGE_TILE_DP = 328f
        const val PAGINATOR_HEIGHT_DP = 28f

        val NUMERIC_CELL = Regex("^[-+−]?[\$€£¥]?\\d[\\d,.\\s]*(%|[a-zA-Z°]{0,4})$")

        private val STATUS_ICON_REDUNDANT_BADGES: Map<String, Set<String>> = mapOf(
            "git-merge" to setOf("merged", "merge"),
            "check-circle" to setOf("done", "ready", "pass", "passed", "ok", "completed"),
            "alert-circle" to setOf("failed", "error", "blocked", "warning"),
        )

        private val STATUS_REDUNDANT_BADGES: Map<String, Set<String>> = mapOf(
            "done" to setOf("done", "completed", "passed", "pass", "ok", "ready", "merged"),
            "waiting" to setOf("waiting", "pending"),
            "active" to setOf("active", "running", "in progress"),
            "todo" to setOf("todo", "open"),
            "failed" to setOf("failed", "error", "blocked", "warning"),
        )

        private val BRAND_SOURCE_NAMES: Map<String, Set<String>> = mapOf(
            "github" to setOf("github"),
            "jira" to setOf("jira"),
            "linear" to setOf("linear"),
            "slack" to setOf("slack"),
            "notion" to setOf("notion"),
            "figma" to setOf("figma"),
            "stripe" to setOf("stripe"),
            "google" to setOf("google"),
            "gmail" to setOf("gmail"),
            "google-calendar" to setOf("googlecalendar", "gcal"),
            "google-drive" to setOf("googledrive", "drive"),
            "google-meet" to setOf("googlemeet", "meet"),
            "zoom" to setOf("zoom"),
            "microsoft-teams" to setOf("microsoftteams", "teams"),
            "outlook" to setOf("outlook"),
            "telegram" to setOf("telegram"),
            "wechat" to setOf("wechat", "微信"),
            "feishu" to setOf("feishu", "lark", "飞书"),
            "dropbox" to setOf("dropbox"),
            "hubspot" to setOf("hubspot"),
            "monoid" to setOf("monoid", "stillfail", "still.fail"),
        )

        @ColorInt
        fun withAlpha(@ColorInt color: Int, fraction: Float): Int {
            val a = (fraction.coerceIn(0f, 1f) * 255f).roundToInt()
            return Color.argb(a, Color.red(color), Color.green(color), Color.blue(color))
        }

        /** Parses `#RRGGBB` or CSS `#RRGGBBAA` into Android ARGB int. */
        @ColorInt
        fun parseHexColor(hex: String): Int? = runCatching {
            when (hex.length) {
                7 -> Color.parseColor(hex)
                9 -> {
                    val r = hex.substring(1, 3).toInt(16)
                    val g = hex.substring(3, 5).toInt(16)
                    val b = hex.substring(5, 7).toInt(16)
                    val a = hex.substring(7, 9).toInt(16)
                    Color.argb(a, r, g, b)
                }
                else -> null
            }
        }.getOrNull()

        fun isRedundantStatusMark(icon: String?, status: String?): Boolean {
            if (icon.isNullOrBlank() || status.isNullOrBlank()) return false
            val ic = icon.trim().lowercase()
            val st = status.trim().lowercase()
            if ((ic == "git-merge" || ic == "check-circle") && st == "done") return true
            if (ic == "alert-circle" && st in setOf("waiting", "failed", "blocked")) return true
            return false
        }

        fun isRedundantStatusBadge(badge: String?, icon: String?, status: String?): Boolean {
            if (badge.isNullOrBlank()) return false
            val norm = badge.trim().lowercase()
            val ic = icon?.trim()?.lowercase()
            val st = status?.trim()?.lowercase()
            if (ic != null && STATUS_ICON_REDUNDANT_BADGES[ic]?.contains(norm) == true) return true
            if (st != null && STATUS_REDUNDANT_BADGES[st]?.contains(norm) == true) return true
            return false
        }

        fun isRedundantBrandSource(icon: String?, source: String?): Boolean {
            if (icon.isNullOrBlank() || source.isNullOrBlank()) return false
            val names = BRAND_SOURCE_NAMES[icon.trim().lowercase()] ?: return false
            val norm = source.trim().lowercase().replace(Regex("[\\s_-]+"), "")
            return norm in names
        }

        /** Height-aware pagination matching Web/Pion PR 3B: guarantees >= 1 row per page when paginated. */
        fun computeHeightPages(rowHeights: List<Int>, availH: Int, paginatorH: Int): List<IntRange> {
            if (rowHeights.isEmpty()) return listOf(0 until 0)
            val totalH = rowHeights.sum()
            if (availH <= 0 || totalH <= availH) return listOf(rowHeights.indices)
            val pageBudget = (availH - paginatorH).coerceAtLeast(1)
            val pages = ArrayList<IntRange>()
            var start = 0
            while (start < rowHeights.size) {
                var end = start
                var used = 0
                while (end < rowHeights.size) {
                    val nextH = rowHeights[end]
                    if (end > start && used + nextH > pageBudget) break
                    used += nextH
                    end++
                }
                if (end == start) end = start + 1
                pages.add(start until end)
                start = end
            }
            return pages
        }

        /** Drop-header-first rule for tight Large tiles when header + row0 + paginator overflows availH. */
        fun shouldHideTableHeader(size: CirSize, rowHeights: List<Int>, headH: Int, availH: Int, paginatorH: Int): Boolean {
            if (size != CirSize.LARGE || availH <= 0 || rowHeights.size <= 1) return false
            val naturalH = headH + rowHeights.sum()
            return naturalH > availH && availH < headH + rowHeights[0] + paginatorH
        }

        fun defaultTablePageSize(size: CirSize): Int = when (size) {
            CirSize.SMALL -> 2
            CirSize.MEDIUM -> 3
            CirSize.LARGE -> 5
            CirSize.CHAT -> 6
            CirSize.EXPANDED -> 10
        }

        fun defaultListPageSize(size: CirSize): Int = when (size) {
            CirSize.SMALL -> 3
            CirSize.MEDIUM -> 4
            CirSize.LARGE -> 6
            CirSize.CHAT -> 8
            CirSize.EXPANDED -> 16
        }
    }
}
