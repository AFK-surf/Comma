package surf.comma.android.settings

import android.view.View
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import surf.comma.android.R

/**
 * Where a row puts its value, control and chevron. A row with a description used to set its value on the title's
 * line and its chevron at the row's middle, so on a two- or three-line row the two stood at different heights.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-w360dp-h740dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class SettingsRowLayoutTest {
    private val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get().apply { setTheme(R.style.Theme_Chat) }

    /** Lays [row] out at the width a row gets in its card (the screen less the page's 16 dp margins). */
    private fun laidOut(row: SettingsRow): SettingsRow {
        val width = activity.resources.displayMetrics.widthPixels - activity.dp(32)
        activity.setContentView(FrameLayout(activity).apply { addView(row, FrameLayout.LayoutParams(width, -2)) })
        row.measure(View.MeasureSpec.makeMeasureSpec(width, View.MeasureSpec.EXACTLY), View.MeasureSpec.UNSPECIFIED)
        row.layout(0, 0, row.measuredWidth, row.measuredHeight)
        return row
    }

    private fun View.rectIn(row: View): IntArray {
        var x = 0
        var y = 0
        var view: View = this
        while (view !== row) {
            x += view.left
            y += view.top
            view = view.parent as View
        }
        return intArrayOf(x, y, x + width, y + height)
    }

    private fun View.centerYIn(row: View) = rectIn(row).let { (it[1] + it[3]) / 2f }

    private fun assertWhole(text: android.widget.TextView) {
        val layout = requireNotNull(text.layout) { "${text.text} is laid out" }
        assertEquals("\"${text.text}\" is cut short", 0, (0 until layout.lineCount).sumOf(layout::getEllipsisCount))
    }

    @Test fun aDescribedRowCentresItsValueAndChevronTogether() {
        val row = laidOut(SettingsRow(activity, null, "Calendar auto-join")
            .detail("The bot joins calendar meetings that have a Google Meet link, and leaves when they end.")
            .value("External calls", chevron = true))
        assertTrue("the description takes more than one line", row.detail.lineCount > 1)
        val middle = row.height / 2f
        val tolerance = activity.dp(1)
        assertEquals("the value sits on the row's middle", middle, row.value.centerYIn(row), tolerance.toFloat())
        assertEquals("the chevron sits on the row's middle", middle, row.chevron.centerYIn(row), tolerance.toFloat())
        // Nothing of the texts runs under the value or the chevron.
        val texts = row.title.parent as View
        assertTrue("the value starts after the texts end", texts.rectIn(row)[2] <= row.value.rectIn(row)[0])
        assertTrue("the chevron starts after the value ends", row.value.rectIn(row)[2] <= row.chevron.rectIn(row)[0])
        listOf(row.title, row.value).forEach(::assertWhole)
    }

    @Test fun aValueAndAControlShareTheRowsMiddleWithASwitchRow() {
        val switch = SettingsSwitch(activity)
        val row = laidOut(SettingsRow(activity, null, "Save meeting audio")
            .detail("Keep the recording with the transcript and summary in the Meeting Task.")
            .trailing(switch))
        assertEquals(row.height / 2f, switch.centerYIn(row), activity.dp(1).toFloat())
        val texts = row.title.parent as View
        assertTrue("the switch keeps clear of the texts", switch.rectIn(row)[0] - texts.rectIn(row)[2] >= activity.dp(8))
    }

    @Test fun aOneLineRowKeepsTitleValueAndChevronOnOneLine() {
        val row = laidOut(SettingsRow(activity, null, "Bot name").value("Ada's Notetaker", chevron = true))
        val title = row.title.centerYIn(row)
        assertEquals(title, row.value.centerYIn(row), activity.dp(1).toFloat())
        assertEquals(title, row.chevron.centerYIn(row), activity.dp(1).toFloat())
        assertEquals("one line, at the row's height", activity.dp(50), row.height)
        listOf(row.title, row.value).forEach(::assertWhole)
    }
}
