package surf.comma.android.shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test

class TabBarLensTest {
    private val centers = listOf(50f, 150f, 250f, 350f)

    @Test fun `the lens grows from the selection's size to its lifted size`() {
        assertEquals(50f, lensSize(50f, 80f, 0f), 0f)
        assertEquals(80f, lensSize(50f, 80f, 1f), 0f)
    }

    @Test fun `a finger that stops near a tab rests the lens on it`() {
        assertEquals(250f, lensRest(240f, centers, 100f), 0f)
        assertEquals(250f, lensRest(260f, centers, 100f), 0f)
    }

    @Test fun `a finger that stops between tabs leaves the lens there`() {
        assertEquals(200f, lensRest(200f, centers, 100f), 0f)
    }

    @Test fun `a release on its tab lands at once unless a tap has barely shown the lens`() {
        assertEquals(0L, lensLandDelay(900L))
        assertEquals(TabBarLens.MIN_UP_MS - 20L, lensLandDelay(20L))
    }

    @Test fun `moving stretches the lens flat and rebounding makes it narrow and tall`() {
        assertTrue(lensWidthShare(0.1f) > 1f && lensHeightShare(0.1f) < 1f)
        assertTrue(lensWidthShare(-0.1f) < 1f && lensHeightShare(-0.1f) > 1f)
        assertEquals(1f, lensWidthShare(0f) * lensHeightShare(0f), 0f)
    }

    @Test fun `the lens keeps its outer end smooth until its rim clears the bar's edge`() {
        val clear = 48f
        assertEquals(1f, lensEndShare(-12f, clear), 0f)
        assertEquals(1f, lensEndShare(0f, clear), 0f)
        assertTrue(lensEndShare(6f, clear) > 0.8f)
        assertEquals(0.5f, lensEndShare(24f, clear), 0.001f)
        assertEquals(0f, lensEndShare(48f, clear), 0f)
        assertEquals(0f, lensEndShare(80f, clear), 0f)
    }

    @Test fun `a glyph grows in place as the lens comes over it and stays its size outside`() {
        val lens = 92f
        assertEquals(TabBarMetrics.LENS_ZOOM, lensGlyphZoom(0f, lens, 1f, 14f), 0.0001f)
        assertEquals(1f, lensGlyphZoom(lens / 2f + 14f, lens, 1f, 14f), 0f)
        assertEquals(1f, lensGlyphZoom(0f, lens, 0f, 14f), 0f)
        // Half way across the lens's edge it is half way grown, the same on either side.
        val edge = lensGlyphZoom(lens / 2f, lens, 1f, 14f)
        assertEquals(1f + (TabBarMetrics.LENS_ZOOM - 1f) / 2f, edge, 0.0001f)
        assertEquals(edge, lensGlyphZoom(-lens / 2f, lens, 1f, 14f), 0f)
    }
}
