package surf.comma.android.settings

import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import androidx.activity.ComponentActivity
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.shadows.ShadowLooper
import java.util.concurrent.TimeUnit

/**
 * A stack without a root of its own (the pages over the Router Chat): back is its own only while it has a page, and
 * once the last page is off it takes pages again.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class PageHostStackTest {
    private class Page(override val key: String, activity: ComponentActivity) : SettingsPage {
        override val view: View = View(activity)
        var removed = false
        override fun onRemoved() { removed = true }
    }

    private fun host(): Pair<ComponentActivity, PageHost> {
        val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
        val host = PageHost(activity) {}
        activity.setContentView(FrameLayout(activity).apply { addView(host, FrameLayout.LayoutParams(-1, -1)) },
            ViewGroup.LayoutParams(-1, -1))
        settle()
        return activity to host
    }

    private fun settle() = ShadowLooper.idleMainLooper(2, TimeUnit.SECONDS)

    @Test
    fun backIsTheStacksOnlyWhileItHasAPage() {
        val (activity, host) = host()
        assertFalse("an empty stack leaves back to what is under it", host.backCallback.isEnabled)
        host.push(Page("a", activity))
        settle()
        assertTrue(host.backCallback.isEnabled)
        host.pop()
        settle()
        assertTrue(host.pages().isEmpty())
        assertFalse(host.backCallback.isEnabled)
        host.push(Page("b", activity))
        settle()
        host.clear()
        assertFalse(host.backCallback.isEnabled)
    }

    @Test
    fun aStackThatClosedTakesPagesAgain() {
        val (activity, host) = host()
        host.push(Page("a", activity))
        settle()
        host.pop()
        settle()
        val second = Page("b", activity)
        host.push(second)
        settle()
        assertEquals(listOf("b"), host.pages().map { it.key })
        assertFalse(second.removed)

        // Cleared while its last page was still leaving: the next page shows too.
        host.pop()
        host.clear()
        val third = Page("c", activity)
        host.push(third)
        settle()
        assertEquals(listOf("c"), host.pages().map { it.key })
        assertFalse(third.removed)
    }
}
