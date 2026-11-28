package surf.comma.android.ui.widget

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.ColorFilter
import android.graphics.Paint
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.drawable.ColorDrawable
import android.graphics.drawable.Drawable
import android.os.Handler
import android.os.Looper
import android.view.PixelCopy
import android.view.View
import android.view.ViewGroup
import androidx.activity.ComponentActivity
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper
import surf.comma.android.R
import java.util.concurrent.TimeUnit
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * The experimental glass against the system's own, drawn by the hardware renderer so the shader really runs. The
 * levels expected here were read off the system's regular glass over the same pages; a shape is a control up to
 * 64 dp across and a panel from 160. The window is 402 by 874 dp at 3 px a dp.
 */
@RunWith(RobolectricTestRunner::class)
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class GlassSheetTest {
    @After fun restore() {
        LiquidGlass.enabled = false
    }

    @Config(sdk = [35], qualifiers = LIGHT)
    @Test fun `in the light a control and a panel lift a page towards white by their size`() {
        assertTones(Color.BLACK, control = 133, panel = 136)
        assertTones(GREY, control = 195, panel = 203)
        assertTones(Color.WHITE, control = 253, panel = 254)
    }

    @Config(sdk = [35], qualifiers = DARK)
    @Test fun `in the dark a control and a panel sink a page, a panel further`() {
        assertTones(Color.BLACK, control = 32, panel = 32)
        assertTones(GREY, control = 133, panel = 116)
        assertTones(Color.WHITE, control = 185, panel = 122)
    }

    @Config(sdk = [35], qualifiers = LIGHT)
    @Test fun `in the light a selection is the glass under it, darker`() = assertSelection(selection = 167, glass = 195)

    @Config(sdk = [35], qualifiers = DARK)
    @Test fun `in the dark a selection is the glass under it, sunk towards black`() = assertSelection(selection = 98, glass = 133)

    @Config(sdk = [35], qualifiers = LIGHT)
    @Test fun `what passes under a control stays sharp and under a panel is a haze`() {
        val shot = shoot(Stripes()) { density ->
            setFloatingPatch("control", dp(CONTROL, density), CONTROL.height() * density / 2f)
            setFloatingPatch("panel", dp(PANEL, density), 31f * density)
        }
        assertTrue("stripes under a control keep their edges", contrast(shot, CONTROL) > 20)
        assertTrue("stripes under a panel are blurred away", contrast(shot, PANEL) <= 3)
    }

    @Config(sdk = [35], qualifiers = LIGHT)
    @Test fun `a glass at the window's edge takes in nothing from past it`() {
        // Over black the page colour, which is white here, must not reach the glass from past the edge it lies at.
        val atEdge = RectF(4f, 300f, 294f, 362f)
        val shot = shoot(ColorDrawable(Color.BLACK)) { density -> setFloatingPatch("control", dp(atEdge, density), atEdge.height() * density / 2f) }
        val inside = level(shot, atEdge.left + 6f, atEdge.centerY())
        assertTrue("the glass by the edge is $inside, lit from past the window", abs(inside - 130) <= TOLERANCE)
    }

    @Config(sdk = [35], qualifiers = DARK)
    @Test fun `the outermost dp of a glass shows the page from outside it`() {
        // A green band on a black page, clear of the glass: from 24 to 6 dp above its top edge.
        val shot = shoot(Band(CONTROL.top - 24f, CONTROL.top - 6f)) { density ->
            setFloatingPatch("control", dp(CONTROL, density), CONTROL.height() * density / 2f)
        }
        fun green(depth: Float): Int {
            val pixel = shot.bitmap.getPixel((CONTROL.centerX() * shot.density).toInt(), ((CONTROL.top + depth) * shot.density).toInt())
            return Color.green(pixel) - Color.red(pixel)
        }
        val edge = green(1f / 6f)
        val deeper = green(3f)
        assertTrue("the edge shows $edge of the green outside it", edge >= 100)
        // Further in the rim looks inward, where the page is black: only the glass's wide blur brings a little green.
        assertTrue("3 dp in, the rim shows $deeper of it", deeper < 60)
    }

    @Config(sdk = [35], qualifiers = LIGHT)
    @Test fun `a corner leaves its straight side before a circle would`() {
        val radius = 31f
        val shot = shoot(ColorDrawable(Color.BLACK)) { density -> setFloatingPatch("panel", dp(PANEL, density), radius * density) }
        val top = PANEL.top + 1f / 6f
        // Where a circular corner would only begin to turn, the system's has already left the top edge.
        assertTrue("the straight top edge is glass", level(shot, PANEL.centerX(), top) > 100)
        assertTrue("the corner's shoulder is still page", level(shot, PANEL.left + radius, top) < 40)
        assertTrue("and glass a dp further in", level(shot, PANEL.left + radius, top + 1f) > 100)
    }

    private fun assertTones(page: Int, control: Int, panel: Int) {
        val shot = shoot(ColorDrawable(page)) { density ->
            setFloatingPatch("control", dp(CONTROL, density), CONTROL.height() * density / 2f)
            setFloatingPatch("panel", dp(PANEL, density), 31f * density)
        }
        val name = "#%06X".format(page and 0xFFFFFF)
        val shownControl = level(shot, CONTROL.centerX(), CONTROL.centerY())
        val shownPanel = level(shot, PANEL.centerX(), PANEL.centerY())
        assertTrue("a control over $name shows $shownControl, the system's shows $control", abs(shownControl - control) <= TOLERANCE)
        assertTrue("a panel over $name shows $shownPanel, the system's shows $panel", abs(shownPanel - panel) <= TOLERANCE)
    }

    private fun assertSelection(selection: Int, glass: Int) {
        val mark = RectF(CONTROL.left + 4f, CONTROL.top + 4f, CONTROL.left + 80f, CONTROL.bottom - 4f)
        val shot = shoot(ColorDrawable(GREY)) { density ->
            setFloatingGroup("tabs", listOf(GlassShape(dp(CONTROL, density), CONTROL.height() * density / 2f)), 0f)
            setFloatingMarks("tabs", listOf(GlassMark(RectF(mark.left * density, mark.top * density, mark.right * density, mark.bottom * density),
                mark.height() * density / 2f, 1f)))
        }
        val shown = level(shot, mark.centerX(), mark.centerY())
        assertTrue("the selection shows $shown, the system's shows $selection", abs(shown - selection) <= TOLERANCE)
        val beside = level(shot, CONTROL.centerX(), CONTROL.centerY())
        assertTrue("beside its selection the glass shows $beside, the system's shows $glass", abs(beside - glass) <= TOLERANCE)
    }

    /** Glass over [page] in a window 402 by 874 dp at 3 px a dp, as [place] lays it. */
    private fun shoot(page: Drawable, place: BackdropBlurLayout.(density: Float) -> Unit): Shot {
        LiquidGlass.enabled = true
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val activity = controller.get()
            activity.setTheme(R.style.Theme_Chat)
            controller.create()
            val density = activity.resources.displayMetrics.density
            val layout = BackdropBlurLayout(activity)
            layout.addView(View(activity).apply { background = page }, ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            layout.place(density)
            activity.setContentView(layout)
            controller.start().resume().visible()
            repeat(3) { ShadowLooper.idleMainLooper(16, TimeUnit.MILLISECONDS) }
            val decor = activity.window.decorView
            val bitmap = Bitmap.createBitmap(decor.width, decor.height, Bitmap.Config.ARGB_8888)
            var result = -1
            PixelCopy.request(activity.window, bitmap, { result = it }, Handler(Looper.getMainLooper()))
            ShadowLooper.idleMainLooper()
            assertEquals(PixelCopy.SUCCESS, result)
            return Shot(bitmap, density)
        }
    }

    @Config(sdk = [35], qualifiers = LIGHT)
    @Test fun `a panel keeps its bottom brightness steady across single-pixel height changes`() {
        val levels = (0 until 8).map { extraPx ->
            val shot = shoot(ColorDrawable(Color.WHITE)) { density ->
                val panel = Rect(
                    (56f * density).roundToInt(),
                    (630f * density).roundToInt() - extraPx,
                    (312f * density).roundToInt(),
                    (838f * density).roundToInt(),
                )
                setFloatingGroup("panel", listOf(GlassShape(panel, 31f * density)), 0f)
            }
            level(shot, 184f, 822f)
        }
        assertTrue("expected steady bottom brightness across 1 px steps, got $levels", levels.max() - levels.min() <= 1)
    }

    @Config(sdk = [35], qualifiers = LIGHT)
    @Test fun `a panel shadow flows smoothly towards a neighbouring circle without cutting off`() {
        val shot = shoot(ColorDrawable(Color.WHITE)) { density ->
            val menu = dp(RectF(20f, 560f, 308f, 768f), density)
            val circle = dp(RectF(320f, 706f, 382f, 768f), density)
            setFloatingGroup("tabs", listOf(GlassShape(menu, 31f * density), GlassShape(circle, 31f * density)), 0f)
        }
        // In the gap between the menu (right=308) and the circle (left=320), just above the circle (y=696), the menu's
        // soft shadow stays darker than the white page right up to the circle's x range instead of cutting off cleanly.
        val nearMenu = level(shot, 312f, 696f)
        val nearCircle = level(shot, 318f, 696f)
        assertTrue("expected menu shadow near menu ($nearMenu) and near circle ($nearCircle) both visible", nearMenu < 252 && nearCircle < 253)
        assertTrue("expected no sharp shadow cutoff near circle: nearMenu=$nearMenu nearCircle=$nearCircle", abs(nearCircle - nearMenu) <= 4)
    }

    @Config(sdk = [35], qualifiers = DARK)
    @Test fun `a clear lens keeps its top rim highlight narrow and leaves vertical sides unlit`() {
        LiquidGlass.enabled = true
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val activity = controller.get()
            activity.setTheme(R.style.Theme_Chat)
            controller.create()
            val density = activity.resources.displayMetrics.density
            val box = dp(RectF(150f, 300f, 246f, 374f), density)
            val lens = GlassLens(activity, R.color.token_glass_tint_lens, highlightDp = 1.7f, clearEdge = true, rimShare = 1.25f, inset = 0f)
            lens.setShapes(GlassShape(box, box.height() / 2f), null, 0, 0, 0f)
            val view = View(activity).apply {
                background = ColorDrawable(Color.rgb(36, 36, 36))
                setRenderEffect(lens.effect())
            }
            activity.setContentView(view)
            controller.start().resume().visible()
            repeat(3) { ShadowLooper.idleMainLooper(16, TimeUnit.MILLISECONDS) }
            val decor = activity.window.decorView
            val bitmap = Bitmap.createBitmap(decor.width, decor.height, Bitmap.Config.ARGB_8888)
            var result = -1
            PixelCopy.request(activity.window, bitmap, { result = it }, Handler(Looper.getMainLooper()))
            ShadowLooper.idleMainLooper()
            assertEquals(PixelCopy.SUCCESS, result)
            val shot = Shot(bitmap, density)

            // Peak sits right inside the ~0.65 dp outer contour and decays well before 2.3 dp (no thick flat shelf).
            val peak = level(shot, 198f, 300f + 0.9f)
            val inner = level(shot, 198f, 300f + 2.3f)
            assertTrue("expected crisp top specular peak ($peak) above 36 backdrop", peak >= 60)
            assertTrue("expected top highlight to decay rapidly by 2.3 dp: peak=$peak inner=$inner", inner - 36 <= (peak - 36) / 3)

            // Vertical side at mid-height stays unlit (no bright white stripe along left/right edges).
            val sideRim = level(shot, 150f + 1.0f, 337f)
            assertTrue("expected vertical side unlit near backdrop 36, got $sideRim", sideRim <= 42)
        }
    }

    private class Shot(val bitmap: Bitmap, val density: Float)

    private fun dp(rect: RectF, density: Float) =
        Rect((rect.left * density).roundToInt(), (rect.top * density).roundToInt(), (rect.right * density).roundToInt(), (rect.bottom * density).roundToInt())

    /** The green level at a place given in dp. */
    private fun level(shot: Shot, x: Float, y: Float): Int = Color.green(shot.bitmap.getPixel((x * shot.density).toInt(), (y * shot.density).toInt()))

    /** How far apart the lightest and the darkest point lie along the middle of [shape], clear of its rim. */
    private fun contrast(shot: Shot, shape: RectF): Int {
        val levels = (0 until 120).map { level(shot, shape.centerX() - 20f + it / 3f, shape.centerY()) }
        return levels.max() - levels.min()
    }

    /** Black and white stripes 6 px wide, 2 dp here, drawn as shapes: finer than any blur a panel has. */
    private class Stripes : Drawable() {
        private val paint = Paint()

        override fun draw(canvas: Canvas) {
            val step = 6f
            var x = 0f
            var black = true
            while (x < bounds.width()) {
                paint.color = if (black) Color.BLACK else Color.WHITE
                canvas.drawRect(x, 0f, x + step, bounds.height().toFloat(), paint)
                x += step
                black = !black
            }
        }

        override fun setAlpha(alpha: Int) = Unit
        override fun setColorFilter(colorFilter: ColorFilter?) = Unit
        @Deprecated("Deprecated in Java")
        override fun getOpacity() = PixelFormat.OPAQUE
    }

    /** A black page with a green band across it from [top] to [bottom], in dp of a window [WIDTH_DP] wide. */
    private class Band(private val top: Float, private val bottom: Float) : Drawable() {
        private val paint = Paint().apply { color = Color.GREEN }

        override fun draw(canvas: Canvas) {
            val density = bounds.width() / WIDTH_DP
            canvas.drawColor(Color.BLACK)
            canvas.drawRect(0f, top * density, bounds.width().toFloat(), bottom * density, paint)
        }

        override fun setAlpha(alpha: Int) = Unit
        override fun setColorFilter(colorFilter: ColorFilter?) = Unit
        @Deprecated("Deprecated in Java")
        override fun getOpacity() = PixelFormat.OPAQUE
    }

    private companion object {
        const val WIDTH_DP = 402f
        const val LIGHT = "w402dp-h874dp-xxhdpi"
        const val DARK = "w402dp-h874dp-night-xxhdpi"
        /** The middle grey the system's glass was read over: the platform's own grey is lighter. */
        val GREY = Color.rgb(128, 128, 128)
        /** Levels of 255 a tone may differ from the system's by. */
        const val TOLERANCE = 2
        /** A bar 62 dp across, a control, and a card 208 dp across, a panel: in dp. */
        val CONTROL = RectF(56f, 300f, 346f, 362f)
        val PANEL = RectF(56f, 420f, 346f, 628f)
    }
}
