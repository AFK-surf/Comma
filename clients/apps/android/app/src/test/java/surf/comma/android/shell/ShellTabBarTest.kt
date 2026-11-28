package surf.comma.android.shell

import android.animation.ValueAnimator
import android.view.HapticFeedbackConstants
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import org.robolectric.util.ReflectionHelpers
import surf.comma.android.R
import surf.comma.android.ui.widget.LiquidGlass
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w402dp-h874dp-xxhdpi")
class ShellTabBarTest {
    private val selections = mutableListOf<AppTab>()
    private var clock = 1_000L

    @After fun reset() {
        LiquidGlass.enabled = false
        setAnimatorScale(1f)
    }

    @Test fun `a tap on the selected tab selects it again`() {
        val bar = bar()
        bar.tap(R.id.tab_home)
        assertEquals(listOf(AppTab.HOME), selections)
    }

    @Test fun `a gesture the system cancels selects nothing`() {
        val bar = bar()
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_home))
        bar.touch(MotionEvent.ACTION_CANCEL, bar.x(R.id.tab_home))
        assertEquals(emptyList<AppTab>(), selections)
    }

    @Test fun `a drag away and back to the selected tab selects nothing`() {
        val bar = bar()
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_home))
        bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_inbox))
        bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_home))
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_home))
        assertEquals(emptyList<AppTab>(), selections)
    }

    @Test fun `a drag to another tab selects it`() {
        val bar = bar()
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_home))
        bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_inbox))
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_inbox))
        assertEquals(listOf(AppTab.INBOX), selections)
        assertTrue(bar.findViewById<View>(R.id.tab_inbox).isSelected)
    }

    @Test fun `a tap on another tab ticks once, as the finger lets go`() {
        for (glass in listOf(true, false)) {
            val bar = bar(glass)
            assertFalse("as the finger lands, glass $glass", bar.ticks { bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_inbox)) })
            assertTrue("as it lets go, glass $glass", bar.ticks { bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_inbox)) })
        }
    }

    @Test fun `a finger that moves on to another tab ticks there, and not again as it lets go`() {
        val bar = bar()
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_home))
        assertTrue(bar.ticks { bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_inbox)) })
        assertFalse(bar.ticks { bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_inbox)) })
        assertEquals(listOf(AppTab.INBOX), selections)
    }

    @Test fun `a flight lands on arriving at its tab`() {
        val bar = bar()
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_home))
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_people))
        setAnimatorScale(0f)
        bar.lens().moveTo(bar.x(R.id.tab_people))
        assertEquals(View.GONE, bar.lens().visibility)
    }

    @Test fun `a press during a flight keeps the lens up on arriving at its tab`() {
        val bar = bar()
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_home))
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_people))
        setAnimatorScale(0f)
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_people))
        assertEquals(View.VISIBLE, bar.lens().visibility)
    }

    @Test fun `only a press on a tab presses the bar's glass`() {
        val bar = bar()
        val pressed = mutableListOf<Int>()
        bar.onGlassTouch = { pressed += it.actionMasked }

        bar.tap(R.id.tab_router)
        assertEquals(emptyList<Int>(), pressed)

        bar.tap(R.id.tab_home)
        assertEquals(listOf(MotionEvent.ACTION_DOWN, MotionEvent.ACTION_UP), pressed)

        // The last slot is a button: it opens the menu and lifts nothing.
        pressed.clear()
        bar.tap(R.id.tab_more)
        assertEquals(emptyList<Int>(), pressed)
    }

    @Test fun `without the glass the bar builds no lens and a tap on a tab selects it`() {
        val bar = bar(glass = false)
        assertTrue(bar.children().none { it is TabBarLens })
        bar.tap(R.id.tab_people)
        assertEquals(listOf(AppTab.PEOPLE), selections)
    }

    @Test fun `a touch off the glass goes through the bar`() {
        val bar = bar()
        assertFalse(bar.touch(MotionEvent.ACTION_DOWN, bar.width / 2f, bar.height / 3f))
    }

    @Test fun `a press on the last slot opens the menu, and lifting there leaves it open`() {
        val bar = bar(still = true)
        val opened = mutableListOf<Boolean>()
        bar.onMenuOpen = { opened += it }
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_more))
        assertTrue("it opens as the finger lands", bar.menuOpen)
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_more))
        assertTrue(bar.menuOpen)
        assertEquals(listOf(true), opened)
        assertEquals(emptyList<AppTab>(), selections)
    }

    @Test fun `a tap on a row of the open menu shows its page, and the last slot stands for it`() {
        val bar = bar(still = true)
        bar.tap(R.id.tab_more)
        bar.tap(R.id.tab_drive)
        assertFalse(bar.menuOpen)
        assertEquals(listOf(AppTab.DRIVE), selections)
        val more = bar.findViewById<View>(R.id.tab_more)
        assertTrue(more.isSelected)
        assertEquals(more.context.getString(R.string.shell_tab_more, more.context.getString(R.string.ds_drive)), more.contentDescription)
        assertFalse(bar.findViewById<View>(R.id.tab_home).isSelected)
    }

    @Test fun `a tap off the open menu closes it and chooses nothing`() {
        val bar = bar(still = true)
        bar.tap(R.id.tab_more)
        bar.touch(MotionEvent.ACTION_DOWN, bar.width / 2f, bar.height / 3f)
        bar.touch(MotionEvent.ACTION_UP, bar.width / 2f, bar.height / 3f)
        assertFalse(bar.menuOpen)
        assertEquals(emptyList<AppTab>(), selections)
    }

    @Test fun `the finger that opened the menu slides up and picks the row it lets go on`() {
        val bar = bar(still = true)
        val x = bar.x(R.id.tab_more)
        bar.touch(MotionEvent.ACTION_DOWN, x)
        val row = bar.findViewById<View>(R.id.tab_plugins)
        bar.touch(MotionEvent.ACTION_MOVE, x, bar.y(row))
        bar.touch(MotionEvent.ACTION_UP, x, bar.y(row))
        assertFalse(bar.menuOpen)
        assertEquals(listOf(AppTab.PLUGINS), selections)
    }

    @Test fun `the finger that opened the menu chooses nothing once the menu has closed under it`() {
        val bar = bar(still = true)
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_more))
        // As Back does while the finger is still down.
        bar.closeMenu()
        bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_inbox))
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_inbox))
        assertFalse(bar.menuOpen)
        assertEquals(emptyList<AppTab>(), selections)
    }

    @Test fun `a lens let go on the last slot opens the menu and selects nothing`() {
        val bar = bar(still = true)
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_home))
        bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_more))
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_more))
        assertTrue(bar.menuOpen)
        assertEquals(emptyList<AppTab>(), selections)
    }

    @Test fun `a lens held still on the last slot opens the menu after a moment, and the finger goes on to pick`() {
        val bar = bar(still = true)
        val x = bar.x(R.id.tab_more)
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_inbox))
        bar.touch(MotionEvent.ACTION_MOVE, x)
        assertFalse("not at once", bar.menuOpen)
        ShadowLooper.idleMainLooper(TabBarMetrics.MENU_DWELL_MS, TimeUnit.MILLISECONDS)
        assertTrue(bar.menuOpen)
        val row = bar.findViewById<View>(R.id.tab_apps)
        bar.touch(MotionEvent.ACTION_MOVE, x, bar.y(row))
        bar.touch(MotionEvent.ACTION_UP, x, bar.y(row))
        assertEquals(listOf(AppTab.APPS), selections)
    }

    @Test fun `a lens dragged off the last slot before the moment is up opens no menu`() {
        val bar = bar(still = true)
        bar.touch(MotionEvent.ACTION_DOWN, bar.x(R.id.tab_inbox))
        bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_more))
        ShadowLooper.idleMainLooper(TabBarMetrics.MENU_DWELL_MS / 2, TimeUnit.MILLISECONDS)
        bar.touch(MotionEvent.ACTION_MOVE, bar.x(R.id.tab_people))
        ShadowLooper.idleMainLooper(TabBarMetrics.MENU_DWELL_MS, TimeUnit.MILLISECONDS)
        assertFalse(bar.menuOpen)
        bar.touch(MotionEvent.ACTION_UP, bar.x(R.id.tab_people))
        assertEquals(listOf(AppTab.PEOPLE), selections)
    }

    @Test fun `showing a menu page from outside puts it on the last slot`() {
        val bar = bar()
        bar.select(AppTab.SETTINGS)
        val more = bar.findViewById<View>(R.id.tab_more)
        assertTrue(more.isSelected)
        assertEquals(more.context.getString(R.string.shell_tab_more, more.context.getString(R.string.shell_tab_settings)), more.contentDescription)
    }

    @Test fun `on the glass the selection is the glass's to draw, under the selected tab`() {
        val bar = bar()
        val mark = bar.glassMarks().single()
        assertEquals(bar.x(R.id.tab_home), mark.bounds.centerX(), 1f)
        assertEquals(mark.bounds.height() / 2f, mark.radius, 0f)
        assertEquals(1f, mark.alpha, 0f)
    }

    @Test fun `without the glass the bar draws its selection itself`() {
        assertEquals(emptyList<Any>(), bar(glass = false).glassMarks())
    }

    @Test fun `last slot shows standalone large chevron unselected and icon with muted small chevron selected`() {
        val bar = bar(still = true)
        val more = bar.findViewById<ViewGroup>(R.id.tab_more)
        val content = more.getChildAt(0) as ViewGroup
        val icon = content.getChildAt(0)
        val chevron = content.getChildAt(content.childCount - 1)

        // Unselected (Home active): standalone large double chevron centered, overflow icon hidden at 0.5 scale / 0 alpha.
        assertEquals(more.context.getString(R.string.shell_tab_more_unselected), more.contentDescription)
        assertEquals(0f, chevron.translationX, 0.01f)
        assertEquals(1f, chevron.scaleX, 0.01f)
        assertTrue("unselected chevron uses resting alpha", chevron.alpha > 0.9f)
        assertEquals(0f, icon.alpha, 0.01f)
        assertEquals(0.5f, icon.scaleX, 0.01f)

        // Selected (Apps active): Apps glyph full scale/alpha + small muted chevron shifted right.
        bar.select(AppTab.APPS)
        assertEquals(more.context.getString(R.string.shell_tab_more, more.context.getString(AppTab.APPS.title)), more.contentDescription)
        assertTrue("selected chevron shifts right beside icon", chevron.translationX > 4f)
        assertEquals(0.58f, chevron.scaleX, 0.02f)
        assertEquals(0.42f, chevron.alpha, 0.02f)
        assertEquals(1f, icon.alpha, 0.01f)
        assertEquals(1f, icon.scaleX, 0.01f)

        // Returning to Home restores the standalone large chevron.
        bar.select(AppTab.HOME)
        assertEquals(more.context.getString(R.string.shell_tab_more_unselected), more.contentDescription)
        assertEquals(0f, chevron.translationX, 0.01f)
        assertEquals(1f, chevron.scaleX, 0.01f)
        assertTrue(chevron.alpha > 0.9f)
        assertEquals(0f, icon.alpha, 0.01f)
    }

    /** [still]: with the system's animations off, so the menu is open or shut at once. */
    private fun bar(glass: Boolean = true, still: Boolean = false): ShellTabBar {
        LiquidGlass.enabled = glass
        if (still) setAnimatorScale(0f)
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        return ShellTabBar(activity).apply {
            onSelect = { selections += it; select(it) }
            activity.setContentView(this, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            val metrics = resources.displayMetrics
            measure(View.MeasureSpec.makeMeasureSpec(metrics.widthPixels, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(metrics.heightPixels, View.MeasureSpec.EXACTLY))
            layout(0, 0, measuredWidth, measuredHeight)
        }
    }

    /** The middle of the view [id] along the bar, in the bar's coordinates. */
    private fun ShellTabBar.x(id: Int): Float = findViewById<View>(id).let { view -> offset(view, true) + view.width / 2f }

    private fun ShellTabBar.y(view: View): Float = offset(view, false) + view.height / 2f

    private fun ShellTabBar.offset(view: View, horizontal: Boolean): Float {
        var at = 0f
        var current: View = view
        while (current !== this) {
            at += if (horizontal) current.left + current.translationX else current.top + current.translationY
            current = current.parent as View
        }
        return at
    }

    private fun ShellTabBar.tap(id: Int) {
        val view = findViewById<View>(id)
        touch(MotionEvent.ACTION_DOWN, x(id), y(view))
        touch(MotionEvent.ACTION_UP, x(id), y(view))
    }

    /** A touch at [x] along the bar, on the bar unless [y] says otherwise. */
    private fun ShellTabBar.touch(action: Int, x: Float, y: Float = y(findViewById(R.id.tab_home))): Boolean {
        val event = MotionEvent.obtain(clock, clock, action, x, y, 0)
        return dispatchTouchEvent(event).also { event.recycle() }
    }

    /**
     * Whether the bar ticks while [step] runs, on itself or on one of its tabs. A view tells only of the last feedback
     * it gave, so each gives another kind first.
     */
    private fun ShellTabBar.ticks(step: () -> Unit): Boolean {
        val views = listOf(this) + listOf(R.id.tab_home, R.id.tab_inbox, R.id.tab_people, R.id.tab_more).map { findViewById<View>(it) }
        views.forEach { it.performHapticFeedback(HapticFeedbackConstants.VIRTUAL_KEY) }
        step()
        return views.any { shadowOf(it).lastHapticFeedbackPerformed() == HapticFeedbackConstants.CLOCK_TICK }
    }

    private fun ViewGroup.children() = (0 until childCount).map(::getChildAt)

    private fun ShellTabBar.lens() = children().filterIsInstance<TabBarLens>().single()

    private fun setAnimatorScale(scale: Float) {
        ReflectionHelpers.callStaticMethod<Unit>(ValueAnimator::class.java, "setDurationScale",
            ReflectionHelpers.ClassParameter.from(Float::class.javaPrimitiveType, scale))
    }
}
