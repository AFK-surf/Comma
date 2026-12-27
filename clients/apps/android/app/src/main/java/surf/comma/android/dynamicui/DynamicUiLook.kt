package surf.comma.android.dynamicui

import android.content.Context
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.ui.theme.NativeWebTokens
import java.util.Locale
import java.util.TimeZone

/** The look, words and clock a widget runs with, in its sheet and when it is drawn for the transcript. */
internal object DynamicUiLook {
    fun initialization(context: Context, model: DynamicUiModel, dark: Boolean): JSONObject {
        fun css(dimen: Int) = (context.resources.getDimension(dimen) / context.resources.displayMetrics.density).toInt()
        val theme = NativeWebTokens.values(context, dark).mapKeys { it.key.removePrefix("--comma-") } +
            mapOf("scheme" to (if (dark) "dark" else "light"),
                "space" to "${css(R.dimen.spacing_xl)}px", "radius" to "${css(R.dimen.card_corner)}px")
        return model.initialization(theme, copy(context), Locale.getDefault().toLanguageTag(), TimeZone.getDefault().id)
    }

    /** The runtime's words, as the iOS app gives them. */
    private fun copy(context: Context): Map<String, String> = mapOf(
        "recommended" to R.string.dynamic_ui_copy_recommended, "alternatives" to R.string.dynamic_ui_copy_alternatives,
        "high" to R.string.dynamic_ui_copy_high, "low" to R.string.dynamic_ui_copy_low,
        "feelsLike" to R.string.dynamic_ui_copy_feels_like, "humidity" to R.string.dynamic_ui_copy_humidity,
        "ongoing" to R.string.dynamic_ui_copy_ongoing, "directions" to R.string.dynamic_ui_copy_directions,
        "range" to R.string.dynamic_ui_copy_range, "days" to R.string.dynamic_ui_copy_days,
        "attribute" to R.string.dynamic_ui_copy_attribute, "option" to R.string.dynamic_ui_copy_option,
        "checklistProgress" to R.string.dynamic_ui_copy_checklist_progress, "focus" to R.string.dynamic_ui_copy_focus,
        "rest" to R.string.dynamic_ui_copy_rest, "paused" to R.string.dynamic_ui_copy_paused,
        "timeUp" to R.string.dynamic_ui_copy_time_up, "timerCycle" to R.string.dynamic_ui_copy_timer_cycle,
        "arrivesBy" to R.string.dynamic_ui_copy_arrives_by, "orderHeadline" to R.string.dynamic_ui_copy_order_headline,
        "offline" to R.string.dynamic_ui_copy_offline, "upNext" to R.string.dynamic_ui_copy_up_next,
        "partFailed" to R.string.dynamic_ui_copy_part_failed,
        "diffRemoved" to R.string.dynamic_ui_copy_diff_removed,
        "diffAdded" to R.string.dynamic_ui_copy_diff_added,
    ).mapValues { context.getString(it.value) } + ("versus" to "VS")
}
