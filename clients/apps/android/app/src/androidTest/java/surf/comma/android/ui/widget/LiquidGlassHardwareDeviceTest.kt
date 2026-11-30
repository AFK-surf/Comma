package surf.comma.android.ui.widget

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Rect
import android.graphics.RectF
import android.os.Handler
import android.os.HandlerThread
import android.view.PixelCopy
import android.view.View
import android.view.ViewGroup
import android.view.Window
import android.widget.FrameLayout
import androidx.core.view.isVisible
import androidx.test.core.app.ActivityScenario
import androidx.test.ext.junit.runners.AndroidJUnit4
import androidx.test.platform.app.InstrumentationRegistry
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import surf.comma.android.chat.demo.ChatBubblesDemoActivity
import surf.comma.android.scroll.widget.LinearLayoutManager
import surf.comma.android.scroll.widget.RecyclerView
import java.util.concurrent.CountDownLatch
import kotlin.math.roundToInt

/**
 * Hardware-GPU HWUI regressions for [BackdropBlurLayout] + [LiquidGlass]: verifies that real GPU RenderLayers
 * (`GlassSelection`, nested `BackdropBlurLayout`, and split-panel `halfOut`) and partial damage updates never leave
 * stale pixels in the lower half of the tab bar, selection pill, router circle, switcher, or split panel after a tab
 * switch, child-only [RecyclerView] scroll, or local subview invalidation.
 */
@RunWith(AndroidJUnit4::class)
class LiquidGlassHardwareDeviceTest {
    private val instrumentation = InstrumentationRegistry.getInstrumentation()

    @After fun tearDown() {
        LiquidGlass.enabled = false
    }

    private fun <T> onMain(block: () -> T): T {
        var result: T? = null
        instrumentation.runOnMainSync { result = block() }
        @Suppress("UNCHECKED_CAST")
        return result as T
    }

    /** Waits until [view]'s next [frames] hardware frames have committed on RenderThread. */
    private fun awaitFrames(view: View, frames: Int = 3) {
        repeat(frames) {
            val committed = CountDownLatch(1)
            instrumentation.runOnMainSync {
                view.viewTreeObserver.registerFrameCommitCallback { committed.countDown() }
                view.postInvalidateOnAnimation()
            }
            committed.await()
        }
        instrumentation.waitForIdleSync()
    }

    private fun snap(window: Window, view: View): Bitmap {
        awaitFrames(view, frames = 3)
        val decor = onMain { window.decorView }
        val bmp = Bitmap.createBitmap(decor.width, decor.height, Bitmap.Config.ARGB_8888)
        val thread = HandlerThread("pixel-copy").apply { start() }
        try {
            val done = CountDownLatch(1)
            var status = -1
            PixelCopy.request(window, bmp, { code ->
                status = code
                done.countDown()
            }, Handler(thread.looper))
            done.await()
            assertEquals("PixelCopy failed with $status", PixelCopy.SUCCESS, status)
        } finally {
            thread.quitSafely()
        }
        return bmp
    }

    private fun px(bmp: Bitmap, x: Int, y: Int): Int =
        bmp.getPixel(x.coerceIn(0, bmp.width - 1), y.coerceIn(0, bmp.height - 1))

    private fun fmt(c: Int): String = "(${Color.red(c)},${Color.green(c)},${Color.blue(c)})"

    private fun isGreen(c: Int) = Color.green(c) > Color.blue(c) + 40 && Color.green(c) > Color.red(c) + 40
    private fun isBlue(c: Int) = Color.blue(c) > Color.green(c) + 30 && Color.blue(c) > Color.red(c) + 30
    private fun isRed(c: Int) = Color.red(c) > Color.green(c) + 40 && Color.red(c) > Color.blue(c) + 40

    private class ColorBandsAdapter(private val colors: List<Int>, private val rowHeightPx: Int) :
        RecyclerView.Adapter<ColorBandsAdapter.Holder>() {
        class Holder(val box: View) : RecyclerView.ViewHolder(box)
        override fun onCreateViewHolder(parent: ViewGroup, viewType: Int): Holder =
            Holder(View(parent.context).apply {
                layoutParams = RecyclerView.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, rowHeightPx)
            })
        override fun onBindViewHolder(holder: Holder, position: Int) {
            holder.box.setBackgroundColor(colors[position])
        }
        override fun getItemCount(): Int = colors.size
    }

    @Test fun tabSwitchAndChildScrollUpdatesEntireTabBarSelectionRouterAndSplitPanel() {
        LiquidGlass.enabled = true
        val report = StringBuilder()
        ActivityScenario.launch(ChatBubblesDemoActivity::class.java).use { scenario ->
            lateinit var window: Window
            lateinit var pages: BackdropBlurLayout
            lateinit var pageA: FrameLayout
            lateinit var pageB: FrameLayout
            lateinit var listB: RecyclerView
            lateinit var pillHotspot: View
            var pillHotspotColor = Color.rgb(30, 210, 50)
            var barRect = Rect()
            var routerRect = Rect()
            var markRect = RectF()
            var panelRect = Rect()
            var winLeft = 0
            var winTop = 0

            scenario.onActivity { activity ->
                window = activity.window
                val d = activity.resources.displayMetrics.density
                val rowH = (120 * d).roundToInt()
                val tabBColors = List(12) { Color.rgb(30, 60, 220) } + List(20) { Color.rgb(30, 210, 50) }
                listB = RecyclerView(activity).apply {
                    layoutManager = LinearLayoutManager(activity)
                    adapter = ColorBandsAdapter(tabBColors, rowH)
                    itemAnimator = null
                }
                pillHotspot = object : View(activity) {
                    override fun onDraw(canvas: Canvas) { canvas.drawColor(pillHotspotColor) }
                }.apply { isVisible = false }
                pageA = FrameLayout(activity).apply { setBackgroundColor(Color.rgb(220, 30, 30)) }
                pageB = FrameLayout(activity).apply {
                    isVisible = false
                    addView(listB, FrameLayout.LayoutParams(-1, -1))
                    addView(pillHotspot, FrameLayout.LayoutParams((110 * d).roundToInt(), (40 * d).roundToInt()))
                }
                pages = BackdropBlurLayout(activity).apply {
                    addView(pageA, FrameLayout.LayoutParams(-1, -1))
                    addView(pageB, FrameLayout.LayoutParams(-1, -1))
                }
                activity.setContentView(pages)
            }
            awaitFrames(pages, frames = 4)

            onMain {
                val d = pages.resources.displayMetrics.density
                val w = pages.width
                val h = pages.height
                val barBottom = h - (40 * d).roundToInt()
                val barTop = barBottom - (62 * d).roundToInt()
                val margin = (16 * d).roundToInt()
                val gap = (12 * d).roundToInt()
                val circleSize = (62 * d).roundToInt()
                routerRect = Rect(w - margin - circleSize, barTop, w - margin, barBottom)
                barRect = Rect(margin, barTop, routerRect.left - gap, barBottom)
                panelRect = Rect(barRect.left, barRect.bottom - (260 * d).roundToInt(), barRect.right, barRect.bottom)
                markRect = RectF(
                    barRect.left + 4 * d,
                    barRect.top + 4 * d,
                    barRect.left + 84 * d,
                    barRect.bottom - 4 * d,
                )
                val plp = pillHotspot.layoutParams as FrameLayout.LayoutParams
                plp.leftMargin = barRect.left
                plp.topMargin = barRect.centerY()
                pillHotspot.layoutParams = plp
                pages.setFloatingGroup("tabs", listOf(
                    GlassShape(barRect, barRect.height() / 2f),
                    GlassShape(routerRect, routerRect.height() / 2f),
                ), 0f)
                pages.setFloatingMarks("tabs", listOf(GlassMark(markRect, markRect.height() / 2f, 1f)))
                val loc = IntArray(2)
                pages.getLocationInWindow(loc)
                winLeft = loc[0]
                winTop = loc[1]
            }

            fun sampleReport(tag: String, bmp: Bitmap): Map<String, Int> {
                val d = pages.resources.displayMetrics.density
                val barX = winLeft + barRect.centerX()
                val barTopY = winTop + barRect.top + (12 * d).roundToInt()
                val barBotY = winTop + barRect.bottom - (12 * d).roundToInt()
                val pillX = winLeft + markRect.centerX().roundToInt()
                val pillTopY = winTop + markRect.top.roundToInt() + (10 * d).roundToInt()
                val pillBotY = winTop + markRect.bottom.roundToInt() - (10 * d).roundToInt()
                val rX = winLeft + routerRect.centerX()
                val rTopY = winTop + routerRect.top + (12 * d).roundToInt()
                val rBotY = winTop + routerRect.bottom - (12 * d).roundToInt()
                val panelMidY = winTop + panelRect.centerY()
                val m = mapOf(
                    "barTop" to px(bmp, barX, barTopY),
                    "barBot" to px(bmp, barX, barBotY),
                    "pillTop" to px(bmp, pillX, pillTopY),
                    "pillBot" to px(bmp, pillX, pillBotY),
                    "routerTop" to px(bmp, rX, rTopY),
                    "routerBot" to px(bmp, rX, rBotY),
                    "panelMid" to px(bmp, barX, panelMidY),
                )
                report.appendLine("$tag: " + m.entries.joinToString(" ") { "${it.key}=${fmt(it.value)}" })
                return m
            }

            // 1. Initial Tab A (RED)
            val s1 = snap(window, pages)
            val m1 = sampleReport("S1_TABA_RED", s1)
            s1.recycle()

            // 2. Switch to Tab B (BLUE) — exactly like AppShell.showTab()
            onMain {
                pageA.isVisible = false
                pageB.isVisible = true
            }
            val s2 = snap(window, pages)
            val m2 = sampleReport("S2_TABB_BLUE", s2)
            s2.recycle()

            // 3. Scroll Tab B's RecyclerView into GREEN rows WITHOUT invalidating BackdropBlurLayout!
            onMain {
                val d = pages.resources.displayMetrics.density
                listB.scrollBy(0, (1600 * d).roundToInt())
            }
            val s3 = snap(window, listB)
            val m3 = sampleReport("S3_TABB_SCROLLED_GREEN", s3)
            s3.recycle()

            // 3b. Partial 110x40dp subview strictly under pillBot changes to RED (child-only invalidate!)
            onMain { pillHotspot.isVisible = true }
            awaitFrames(pillHotspot, frames = 2)
            onMain {
                pillHotspotColor = Color.rgb(220, 30, 30)
                pillHotspot.invalidate()
            }
            val s3b = snap(window, pillHotspot)
            val m3b = sampleReport("S3B_PARTIAL_PILLBOT_RED", s3b)
            s3b.recycle()
            onMain { pillHotspot.isVisible = false }

            // 4. Grow tabs into a large split panel over GREEN
            onMain {
                val d = pages.resources.displayMetrics.density
                pages.setFloatingGroup("tabs", listOf(
                    GlassShape(panelRect, 31 * d),
                    GlassShape(routerRect, routerRect.height() / 2f),
                ), 0f)
                pages.setFloatingMarks("tabs", emptyList())
            }
            val s4 = snap(window, pages)
            val m4 = sampleReport("S4_PANEL_GREEN", s4)
            s4.recycle()

            // 5. Scroll back to BLUE rows while split panel is open — WITHOUT invalidating BackdropBlurLayout!
            onMain {
                val d = pages.resources.displayMetrics.density
                listB.scrollBy(0, -(1600 * d).roundToInt())
            }
            val s5 = snap(window, listB)
            val m5 = sampleReport("S5_PANEL_SCROLLED_BLUE", s5)
            s5.recycle()

            assertTrue("S1 should be red:\n$report", isRed(m1["barBot"]!!) && isRed(m1["pillBot"]!!))
            assertTrue("S2 barBot and pillBot must both update to blue on tab switch:\n$report",
                isBlue(m2["barBot"]!!) && isBlue(m2["pillTop"]!!) && isBlue(m2["pillBot"]!!))
            assertTrue("S3 barTop must update to green:\n$report", isGreen(m3["barTop"]!!))
            assertTrue("S3 barBot must update to green:\n$report", isGreen(m3["barBot"]!!))
            assertTrue("S3 pillTop must update to green:\n$report", isGreen(m3["pillTop"]!!))
            assertTrue("S3 pillBot must update to green:\n$report", isGreen(m3["pillBot"]!!))
            assertTrue("S3B partial subview under pillBot must update to red:\n$report", isRed(m3b["pillBot"]!!))
            assertTrue("S3 routerTop must update to green:\n$report", isGreen(m3["routerTop"]!!))
            assertTrue("S3 routerBot must update to green:\n$report", isGreen(m3["routerBot"]!!))
            assertTrue("S4 panelMid must be lifted glass over green (R>=75):\n$report",
                isGreen(m4["panelMid"]!!) && Color.red(m4["panelMid"]!!) >= 75)
            assertTrue("S5 split panelMid must update to blue:\n$report", isBlue(m5["panelMid"]!!))
            assertTrue("S5 split panel barTop must update to blue:\n$report", isBlue(m5["barTop"]!!))
            assertTrue("S5 split panel barBot must update to blue:\n$report", isBlue(m5["barBot"]!!))
            assertTrue("S5 split panel routerBot must update to blue:\n$report", isBlue(m5["routerBot"]!!))
        }
    }

    @Test fun nestedBackdropAndPartialSubviewUpdatesNeverLeaveStalePixels() {
        LiquidGlass.enabled = true
        val report = StringBuilder()
        ActivityScenario.launch(ChatBubblesDemoActivity::class.java).use { scenario ->
            lateinit var window: Window
            lateinit var outer: BackdropBlurLayout
            lateinit var inner: BackdropBlurLayout
            lateinit var list: RecyclerView
            lateinit var localHotspot: View
            var swRect = Rect()
            var barRect = Rect()
            var routerRect = Rect()
            var winLeft = 0
            var winTop = 0
            var hotspotColor = Color.rgb(30, 210, 50)

            scenario.onActivity { activity ->
                window = activity.window
                val d = activity.resources.displayMetrics.density
                val rowH = (120 * d).roundToInt()
                val colors = List(12) { Color.rgb(30, 60, 220) } + List(20) { Color.rgb(30, 210, 50) }
                list = RecyclerView(activity).apply {
                    layoutManager = LinearLayoutManager(activity)
                    adapter = ColorBandsAdapter(colors, rowH)
                    itemAnimator = null
                }
                localHotspot = object : View(activity) {
                    override fun onDraw(canvas: Canvas) { canvas.drawColor(hotspotColor) }
                }.apply { isVisible = false }
                inner = BackdropBlurLayout(activity).apply {
                    addView(list, FrameLayout.LayoutParams(-1, -1))
                }
                outer = BackdropBlurLayout(activity).apply {
                    addView(inner, FrameLayout.LayoutParams(-1, -1))
                    addView(localHotspot, FrameLayout.LayoutParams((120 * d).roundToInt(), (100 * d).roundToInt()))
                }
                activity.setContentView(outer)
            }
            awaitFrames(outer, frames = 4)

            onMain {
                val d = outer.resources.displayMetrics.density
                val w = outer.width
                val h = outer.height
                val barBottom = h - (40 * d).roundToInt()
                val barTop = barBottom - (62 * d).roundToInt()
                val margin = (16 * d).roundToInt()
                val gap = (12 * d).roundToInt()
                val circleSize = (62 * d).roundToInt()
                routerRect = Rect(w - margin - circleSize, barTop, w - margin, barBottom)
                barRect = Rect(margin, barTop, routerRect.left - gap, barBottom)
                val swBot = barTop - (12 * d).roundToInt()
                val swTop = swBot - (44 * d).roundToInt()
                swRect = Rect(margin, swTop, w - margin, swBot)
                val lp = localHotspot.layoutParams as FrameLayout.LayoutParams
                lp.leftMargin = routerRect.left - (20 * d).roundToInt()
                lp.topMargin = barRect.centerY()
                localHotspot.layoutParams = lp

                inner.setFloatingPatch("switcher", swRect, swRect.height() / 2f)
                outer.setFloatingGroup("tabs", listOf(
                    GlassShape(barRect, barRect.height() / 2f),
                    GlassShape(routerRect, routerRect.height() / 2f),
                ), 0f)
                val loc = IntArray(2)
                outer.getLocationInWindow(loc)
                winLeft = loc[0]
                winTop = loc[1]
            }

            fun sample(tag: String, bmp: Bitmap): Map<String, Int> {
                val d = outer.resources.displayMetrics.density
                val m = mapOf(
                    "swTop" to px(bmp, winLeft + swRect.centerX(), winTop + swRect.top + (10 * d).roundToInt()),
                    "swBot" to px(bmp, winLeft + swRect.centerX(), winTop + swRect.bottom - (10 * d).roundToInt()),
                    "swRight" to px(bmp, winLeft + swRect.right - (20 * d).roundToInt(), winTop + swRect.bottom - (10 * d).roundToInt()),
                    "barTop" to px(bmp, winLeft + barRect.centerX(), winTop + barRect.top + (12 * d).roundToInt()),
                    "barBot" to px(bmp, winLeft + barRect.centerX(), winTop + barRect.bottom - (12 * d).roundToInt()),
                    "routerBot" to px(bmp, winLeft + routerRect.centerX(), winTop + routerRect.bottom - (12 * d).roundToInt()),
                )
                report.appendLine("$tag: " + m.entries.joinToString(" ") { "${it.key}=${fmt(it.value)}" })
                return m
            }

            val f1 = snap(window, outer)
            val m1 = sample("N1_BLUE", f1)
            f1.recycle()

            // 1. Scroll ONLY list inside inner — neither inner nor outer is invalidated!
            onMain {
                val d = outer.resources.displayMetrics.density
                list.scrollBy(0, (1600 * d).roundToInt())
            }
            val f2 = snap(window, list)
            val m2 = sample("N2_SCROLLED_GREEN", f2)
            f2.recycle()

            // 2. Partial subview strictly under bottom-right router circle changes to RED (child-only invalidate!)
            onMain { localHotspot.isVisible = true }
            awaitFrames(localHotspot, frames = 2)
            onMain {
                hotspotColor = Color.rgb(220, 30, 30)
                localHotspot.invalidate()
            }
            val f3 = snap(window, localHotspot)
            val m3 = sample("N3_PARTIAL_ROUTER_RED", f3)
            f3.recycle()

            assertTrue("N1 swBot and barBot should be glass-lifted blue:\n$report",
                isBlue(m1["swBot"]!!) && Color.red(m1["swBot"]!!) >= 100 && isBlue(m1["barBot"]!!) && Color.red(m1["barBot"]!!) >= 100)
            assertTrue("N2 swTop must be green:\n$report", isGreen(m2["swTop"]!!))
            assertTrue("N2 swBot must be green:\n$report", isGreen(m2["swBot"]!!))
            assertTrue("N2 swRight must be green:\n$report", isGreen(m2["swRight"]!!))
            assertTrue("N2 barTop must be green:\n$report", isGreen(m2["barTop"]!!))
            assertTrue("N2 barBot must be green:\n$report", isGreen(m2["barBot"]!!))
            assertTrue("N2 routerBot must be green:\n$report", isGreen(m2["routerBot"]!!))
            assertTrue("N3 partial subview under routerBot must update to red:\n$report", isRed(m3["routerBot"]!!))
        }
    }
}
