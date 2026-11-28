package surf.comma.android.shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class TabMenuMorphTest {
    private val bar = 62f
    private val menu = 208f
    private val frame = 1f / 120f

    /** Runs the glass frame by frame until it settles, and gives what it was on the way: time, height, pinch. */
    private fun TabMenuMorph.run(limit: Float = 3f): List<Triple<Float, Float, Float>> {
        val path = mutableListOf<Triple<Float, Float, Float>>()
        var time = 0f
        while (running && time < limit) {
            step(frame)
            time += frame
            path += Triple(time, height, pinch)
        }
        return path
    }

    @Test fun `opening grows the bar into the menu with a little spring past it, and settles there`() {
        val morph = TabMenuMorph().apply { rest(bar); open(menu) }
        val path = morph.run()
        assertFalse(morph.running)
        assertEquals(menu, morph.height, 0f)
        assertEquals(1f, morph.progress(bar, menu), 0f)
        val highest = path.maxOf { it.second }
        assertTrue("it springs a little past the menu: $highest", highest > menu + 2f && highest < menu + 12f)
        assertTrue("and is nearly there within a quarter of a second", path.first { it.second >= menu - 1f }.first < 0.25f)
    }

    @Test fun `the opening pinch draws the bar in by a fifth at once and lets it out without passing its length`() {
        val morph = TabMenuMorph().apply { rest(bar); open(menu) }
        val path = morph.run()
        val peak = path.maxByOrNull { it.third }!!
        assertEquals(TabMenuMorph.PINCH_OPEN, peak.third, 0.015f)
        assertEquals("the peak comes about 80 ms in", 0.08f, peak.first, 0.012f)
        assertTrue("never wider than the bar", path.all { it.third >= 0f })
        assertEquals(1f, morph.majorScale, 0f)
    }

    @Test fun `closing folds the menu back to the bar without dipping under it, pinched on the way`() {
        val morph = TabMenuMorph().apply { rest(menu); close(bar) }
        val path = morph.run()
        assertFalse(morph.running)
        assertEquals(bar, morph.height, 0f)
        assertEquals(0f, morph.pinch, 0f)
        assertTrue("it does not dip visibly under the bar: ${path.minOf { it.second }}", path.minOf { it.second } > bar - 1f)
        assertEquals(TabMenuMorph.PINCH_CLOSE, path.maxOf { it.third }, 0.015f)
    }

    @Test fun `a close during the opening turns the glass round from where it is, at the speed it has`() {
        val morph = TabMenuMorph().apply { rest(bar); open(menu) }
        repeat(8) { morph.step(frame) }
        val turned = morph.height
        assertTrue(turned > bar + 20f && turned < menu)
        morph.close(bar)
        morph.step(frame)
        assertTrue("it is still on its way up for a moment", morph.height > turned)
        morph.run()
        assertEquals(bar, morph.height, 0f)
    }

    @Test fun `a glass still drawn in is not struck as hard again when it closes`() {
        val fresh = TabMenuMorph().apply { rest(menu); close(bar) }
        val struck = TabMenuMorph().apply { rest(bar); open(menu) }
        // At the height of the opening pinch.
        repeat(10) { struck.step(frame) }
        struck.close(bar)
        val drawnIn = struck.pinch
        assertTrue("already past what a close draws it in", drawnIn >= TabMenuMorph.PINCH_CLOSE)
        assertTrue("it only lets out from there", struck.run().maxOf { it.third } <= drawnIn)
        assertEquals(TabMenuMorph.PINCH_CLOSE, fresh.run().maxOf { it.third }, 0.015f)
    }

    @Test fun `the tab row has gone before the rows are whole, and the glass is never empty`() {
        assertEquals(1f, TabMenuMorph.tabsOpacity(0f), 0f)
        assertEquals(0f, TabMenuMorph.tabsOpacity(0.6f), 0f)
        assertEquals(0f, TabMenuMorph.rowsOpacity(0.2f), 0f)
        assertEquals(1f, TabMenuMorph.rowsOpacity(0.9f), 0f)
        for (step in 0..20) {
            val progress = step / 20f
            assertTrue(TabMenuMorph.tabsOpacity(progress) + TabMenuMorph.rowsOpacity(progress) > 0.3f)
        }
    }

    @Test fun `with nothing to animate the glass is at once where it was going`() {
        val morph = TabMenuMorph().apply { rest(bar); open(menu); finish() }
        assertFalse(morph.running)
        assertEquals(menu, morph.height, 0f)
        assertEquals(0f, morph.pinch, 0f)
    }
}
