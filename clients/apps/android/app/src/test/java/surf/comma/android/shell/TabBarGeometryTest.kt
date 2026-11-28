package surf.comma.android.shell

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/** The bar's measures against the system bar's they are taken from, at one pixel a dp. */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class TabBarGeometryTest {
    private fun phone() = TabBarGeometry(402f, 874f, slotCount = 4, menuRows = 4, compact = false, density = 1f)

    @Test fun `on a phone the bar and the circle fill the width, and the slots overlap`() {
        val geometry = phone()
        assertEquals(21f, geometry.bar.left, 0f)
        assertEquals(290f, geometry.bar.width(), 0f)
        assertEquals(62f, geometry.bar.height(), 0f)
        assertEquals(874f, geometry.bar.bottom, 0f)
        assertEquals("the circle stands 8 after the bar", geometry.bar.right + 8f, geometry.accessory.left, 0f)
        assertEquals(62f, geometry.accessory.width(), 0f)
        assertEquals("and ends a margin short of the edge", 402f - 21f, geometry.accessory.right, 0f)
        assertEquals(76f, geometry.itemLength, 0f)
        assertEquals("76 wide and 68.67 apart, as the system bar's", 68.667f, geometry.stride, 0.001f)
        assertEquals(4f + 38f, geometry.slotCenter(0), 0f)
        assertEquals(290f - 4f - 38f, geometry.slotCenter(3), 0.001f)
    }

    @Test fun `with room to spare the bar stops growing, its slots at their widest, in the middle with the circle`() {
        val geometry = TabBarGeometry(900f, 700f, slotCount = 4, menuRows = 4, compact = false, density = 1f)
        assertEquals(4f * 2 + 76f * 3 + 94f, geometry.bar.width(), 0f)
        assertEquals(94f, geometry.itemLength, 0f)
        assertEquals(76f, geometry.stride, 0.001f)
        assertEquals("the same room either side of the bar and its circle", geometry.bar.left, 900f - geometry.accessory.right, 0.001f)
    }

    @Test fun `sideways on a phone the bar is slim and stands at the leading end, the circle at the other`() {
        val geometry = TabBarGeometry(874f, 402f, slotCount = 4, menuRows = 4, compact = true, density = 1f)
        assertEquals(44f, geometry.thickness, 0f)
        assertEquals(38f, geometry.bar.left, 0f)
        assertEquals(4f * 2 + 70f * 3 + 66f, geometry.bar.width(), 0f)
        assertEquals(874f - 38f, geometry.accessory.right, 0f)
        assertEquals(66f, geometry.restLensWidth, 0f)
        assertEquals(36f, geometry.restLensHeight, 0f)
        assertEquals(82f, geometry.liftedLensWidth, 0f)
        assertEquals(52f, geometry.liftedLensHeight, 0f)
    }

    @Test fun `the lens lifts from the slot's size to twenty larger each way`() {
        val geometry = phone()
        assertEquals(76f, geometry.restLensWidth, 0f)
        assertEquals(54f, geometry.restLensHeight, 0f)
        assertEquals(96f, geometry.liftedLensWidth, 0f)
        assertEquals(74f, geometry.liftedLensHeight, 0f)
    }

    @Test fun `a finger is on the slot whose middle is nearest, and past the bar's end still on the last`() {
        val geometry = phone()
        assertEquals(0, geometry.slotAt(-40f))
        assertEquals(1, geometry.slotAt(geometry.slotCenter(1) + 20f))
        assertEquals(3, geometry.slotAt(900f))
        assertFalse(geometry.onLastSlot(geometry.slotCenter(2)))
        assertTrue(geometry.onLastSlot(geometry.slotCenter(3) - geometry.stride / 2f + 1f))
        assertTrue(geometry.onLastSlot(900f))
    }

    @Test fun `the menu is as long as the bar and grows up from its bottom edge, a row for each page`() {
        val geometry = phone()
        assertEquals(4 * 48f + 16f, geometry.menuHeight, 0f)
        assertEquals(geometry.bar.left, geometry.menu.left, 0f)
        assertEquals(geometry.bar.right, geometry.menu.right, 0f)
        assertEquals(geometry.bar.bottom, geometry.menu.bottom, 0f)
        val row = geometry.row(1)
        assertEquals(8f, row.left, 0f)
        assertEquals(8f + 48f, row.top, 0f)
        assertEquals(290f - 8f, row.right, 0f)
        assertEquals(48f, row.height(), 0f)
    }

    @Test fun `a finger picks the row it is on, a little to either side too, and nothing off the menu`() {
        val geometry = phone()
        val x = geometry.menu.centerX()
        assertEquals(0, geometry.rowAt(x, geometry.menu.top + 2f))
        assertEquals(2, geometry.rowAt(x, geometry.menu.top + 8f + 48f * 2 + 10f))
        assertEquals(3, geometry.rowAt(x, geometry.menu.bottom - 1f))
        assertEquals(1, geometry.rowAt(geometry.menu.left - 20f, geometry.menu.top + 8f + 48f + 10f))
        assertEquals(-1, geometry.rowAt(geometry.menu.left - 30f, geometry.menu.top + 60f))
        assertEquals(-1, geometry.rowAt(x, geometry.menu.top - 1f))
    }
}
