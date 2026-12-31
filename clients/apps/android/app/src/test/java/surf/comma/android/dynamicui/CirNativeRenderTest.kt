package surf.comma.android.dynamicui

import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.LinearGradient
import android.graphics.Paint
import android.graphics.Shader
import android.view.View
import android.view.ViewGroup
import android.widget.LinearLayout
import androidx.activity.ComponentActivity
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import java.io.File
import java.io.FileOutputStream

/**
 * Robolectric `@GraphicsMode(NATIVE)` offscreen native render verification for Light & Dark themes
 * covering Chat inline CIR cards and Apple HIG Small / Medium / Large tiles.
 *
 * When `-Dcomma.cirShotDir=<dir>` is provided, saves crisp native PNGs outside git for visual QA.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class CirNativeRenderTest {
    private val activity = Robolectric.buildActivity(ComponentActivity::class.java).setup().get()
    private val density = activity.resources.displayMetrics.density

    @Before
    fun setupMedia() {
        CirMediaLoader.installOverride { src, w, h ->
            val bw = w.coerceIn(64, 480)
            val bh = h.coerceIn(64, 320)
            Bitmap.createBitmap(bw, bh, Bitmap.Config.ARGB_8888).apply {
                val c = Canvas(this)
                val p = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    shader = LinearGradient(
                        0f, 0f, bw.toFloat(), bh.toFloat(),
                        if ("cas" in src) Color.parseColor("#205BFF") else Color.parseColor("#079455"),
                        Color.parseColor("#7A5AF8"),
                        Shader.TileMode.CLAMP,
                    )
                }
                c.drawRect(0f, 0f, bw.toFloat(), bh.toFloat(), p)
                val ring = Paint(Paint.ANTI_ALIAS_FLAG).apply {
                    color = Color.argb(90, 255, 255, 255)
                    style = Paint.Style.STROKE
                    strokeWidth = 6f
                }
                c.drawCircle(bw * 0.72f, bh * 0.35f, bh * 0.28f, ring)
            }
        }
    }

    @After
    fun teardownMedia() {
        CirMediaLoader.installOverride(null)
    }

    @Test
    fun `renders chat inline CIR card in light and dark themes with full native visual grammar`() {
        val cir = parseCir(chatInlinePayload())
        val lightBmp = renderToBitmap(CirCardView(activity).apply {
            bind(cir, CirSize.CHAT, nowMs = NOW_MS, dark = false)
        }, widthDp = 380f, dark = false)
        val darkBmp = renderToBitmap(CirCardView(activity).apply {
            bind(cir, CirSize.CHAT, nowMs = NOW_MS, dark = true)
        }, widthDp = 380f, dark = true)

        assertTrue("light bitmap should have substantial height", lightBmp.height > (300 * density).toInt())
        assertEquals(lightBmp.width, darkBmp.width)
        assertNoSubAlphaProtrusion(CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = NOW_MS, dark = false) })
        assertDifferentThemePixels(lightBmp, darkBmp)

        maybeSave("cir-chat-inline-light.png", lightBmp)
        maybeSave("cir-chat-inline-dark.png", darkBmp)
    }

    @Test
    fun `renders Small, Medium, and Large HIG tiles in light and dark themes`() {
        val smallCir = parseCir(smallTilePayload())
        val mediumCir = parseCir(mediumTilePayload())
        val largeCir = parseCir(largeTilePayload())

        for (dark in listOf(false, true)) {
            val board = LinearLayout(activity).apply {
                orientation = LinearLayout.VERTICAL
                val pad = (16 * density).toInt()
                setPadding(pad, pad, pad, pad)
                setBackgroundColor(if (dark) Color.parseColor("#0F0F10") else Color.parseColor("#F5F5F5"))
            }
            val topRow = LinearLayout(activity).apply { orientation = LinearLayout.HORIZONTAL }
            val smallView = CirCardView(activity).apply { bind(smallCir, CirSize.SMALL, nowMs = NOW_MS, dark = dark) }
            val smallView2 = CirCardView(activity).apply { bind(smallCir, CirSize.SMALL, nowMs = NOW_MS, dark = dark) }
            topRow.addView(smallView)
            topRow.addView(smallView2, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                marginStart = (12 * density).toInt()
            })
            val mediumView = CirCardView(activity).apply { bind(mediumCir, CirSize.MEDIUM, nowMs = NOW_MS, dark = dark) }
            val largeView = CirCardView(activity).apply { bind(largeCir, CirSize.LARGE, nowMs = NOW_MS, dark = dark) }

            board.addView(topRow)
            board.addView(mediumView, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = (12 * density).toInt()
            })
            board.addView(largeView, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = (12 * density).toInt()
            })

            val bmp = renderToBitmap(board, widthDp = 384f, dark = dark)
            assertEquals((CirTheme.SMALL_TILE_DP * density).toInt(), smallView.measuredWidth)
            assertEquals((CirTheme.SMALL_TILE_DP * density).toInt(), smallView.measuredHeight)
            assertEquals((CirTheme.MEDIUM_TILE_W_DP * density).toInt(), mediumView.measuredWidth)
            assertEquals((CirTheme.MEDIUM_TILE_H_DP * density).toInt(), mediumView.measuredHeight)
            assertEquals((CirTheme.LARGE_TILE_DP * density).toInt(), largeView.measuredWidth)
            assertEquals((CirTheme.LARGE_TILE_DP * density).toInt(), largeView.measuredHeight)

            maybeSave(if (dark) "cir-tiles-sml-dark.png" else "cir-tiles-sml-light.png", bmp)
        }
    }

    @Test
    fun `legacy regular-only Match falls back cleanly at medium size with zero blank card`() {
        val legacyMatch = baseCir(
            JSONArray()
                .put(
                    JSONObject().put("type", "Match").put(
                        "cases",
                        JSONObject().put("regular", 1).put("large", 2)
                    )
                )
                .put(
                    JSONObject().put("type", "Surface")
                        .put("props", JSONObject().put("title", "Legacy Regular Fallback"))
                        .put("children", JSONArray())
                )
                .put(
                    JSONObject().put("type", "Surface")
                        .put("props", JSONObject().put("title", "Large View"))
                        .put("children", JSONArray())
                )
        )
        val cir = parseCir(legacyMatch)
        val mediumView = CirCardView(activity).apply { bind(cir, CirSize.MEDIUM, nowMs = NOW_MS, dark = false) }
        assertTrue("MEDIUM must render legacy regular branch instead of blank", mediumView.childCount > 0)
        val renderedTexts = collectAllTextViews(mediumView).map { it.text.toString() }
        assertTrue("MEDIUM must resolve 'regular' before 'large' per viewTree.ts", renderedTexts.contains("Legacy Regular Fallback"))
        assertTrue("MEDIUM must not skip 'regular' to 'large'", !renderedTexts.contains("Large View"))
    }

    @Test
    fun `Match fallback strictly aligns with viewTree MATCH_CASE_FALLBACK across all 5 sizes`() {
        assertEquals(listOf(1), CirMatchResolver.resolve(mapOf("regular" to listOf(1)), CirSize.SMALL))
        assertEquals(listOf(1), CirMatchResolver.resolve(mapOf("regular" to listOf(1)), CirSize.MEDIUM))
        assertEquals(null, CirMatchResolver.resolve(mapOf("regular" to listOf(1)), CirSize.LARGE))
        assertEquals(null, CirMatchResolver.resolve(mapOf("regular" to listOf(1)), CirSize.EXPANDED))
        assertEquals(null, CirMatchResolver.resolve(mapOf("regular" to listOf(1)), CirSize.CHAT))

        // Full Medium priority chain: medium > regular > small > default > large
        assertEquals(listOf(2), CirMatchResolver.resolve(mapOf("medium" to listOf(2), "regular" to listOf(1), "small" to listOf(5), "default" to listOf(9), "large" to listOf(3)), CirSize.MEDIUM))
        assertEquals(listOf(1), CirMatchResolver.resolve(mapOf("regular" to listOf(1), "small" to listOf(5), "default" to listOf(9), "large" to listOf(3)), CirSize.MEDIUM))
        assertEquals(listOf(5), CirMatchResolver.resolve(mapOf("small" to listOf(5), "default" to listOf(9), "large" to listOf(3)), CirSize.MEDIUM))
        assertEquals(listOf(9), CirMatchResolver.resolve(mapOf("default" to listOf(9), "large" to listOf(3)), CirSize.MEDIUM))
        assertEquals(listOf(3), CirMatchResolver.resolve(mapOf("large" to listOf(3)), CirSize.MEDIUM))

        // Expanded & Chat fallback order
        assertEquals(listOf(4), CirMatchResolver.resolve(mapOf("expanded" to listOf(4), "large" to listOf(3)), CirSize.CHAT))
        assertEquals(listOf(3), CirMatchResolver.resolve(mapOf("large" to listOf(3)), CirSize.CHAT))
        assertEquals(listOf(3), CirMatchResolver.resolve(mapOf("large" to listOf(3)), CirSize.EXPANDED))
    }

    private fun collectAllTextViews(root: View): List<android.widget.TextView> {
        val out = ArrayList<android.widget.TextView>()
        fun walk(v: View) {
            if (v is android.widget.TextView) out.add(v)
            if (v is ViewGroup) {
                for (i in 0 until v.childCount) walk(v.getChildAt(i))
            }
        }
        walk(root)
        return out
    }

    private fun parseCir(json: JSONObject): CirPayload =
        (CirContract.validateAndParse(json) as CirContract.ValidationResult.Ok).payload

    private fun renderToBitmap(view: View, widthDp: Float, dark: Boolean): Bitmap {
        val pad = (12 * density).toInt()
        val host = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(if (dark) Color.parseColor("#0F0F10") else Color.parseColor("#F5F5F5"))
            setPadding(pad, pad, pad, pad)
            addView(view, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))
        }
        val wPx = (widthDp * density).toInt()
        host.measure(
            View.MeasureSpec.makeMeasureSpec(wPx, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
        )
        host.layout(0, 0, host.measuredWidth, host.measuredHeight)
        val bmp = Bitmap.createBitmap(host.measuredWidth, host.measuredHeight, Bitmap.Config.ARGB_8888)
        host.draw(Canvas(bmp))
        return bmp
    }

    private fun assertNoSubAlphaProtrusion(view: View) {
        assertEquals("RenderNode safety: view.alpha must remain 1f", 1f, view.alpha, 0.001f)
        if (view is ViewGroup) {
            for (i in 0 until view.childCount) assertNoSubAlphaProtrusion(view.getChildAt(i))
        }
    }

    private fun assertDifferentThemePixels(light: Bitmap, dark: Bitmap) {
        var diff = 0
        val step = 16
        for (y in 0 until minOf(light.height, dark.height) step step) {
            for (x in 0 until minOf(light.width, dark.width) step step) {
                if (light.getPixel(x, y) != dark.getPixel(x, y)) diff++
            }
        }
        assertTrue("Light and Dark renders should differ visually", diff > 50)
    }

    private fun maybeSave(name: String, bitmap: Bitmap) {
        val dir = System.getProperty("comma.cirShotDir")?.takeIf { it.isNotBlank() }
            ?: System.getenv("COMMA_CIR_SHOT_DIR")?.takeIf { it.isNotBlank() }
            ?: return
        val outDir = File(dir).apply { mkdirs() }
        FileOutputStream(File(outDir, name)).use { out ->
            bitmap.compress(Bitmap.CompressFormat.PNG, 100, out)
        }
    }

    private fun baseCir(nodes: JSONArray): JSONObject = JSONObject()
        .put("version", CirContract.VERSION)
        .put("format", CirContract.FORMAT)
        .put("summary", "Render showcase")
        .put("consts", JSONArray().put("Open PRs"))
        .put("data", JSONObject())
        .put("state", JSONObject().put("tab", JSONObject().put("type", "string").put("init", "overview").put("persist", true)))
        .put("exprs", JSONArray().put(JSONArray().put("const").put(0)))
        .put("handlers", JSONArray().put(JSONArray().put(JSONArray().put("request").put(0))))
        .put("nodes", nodes)
        .put("root", 0)

    private fun chatInlinePayload(): JSONObject = baseCir(
        JSONArray()
            .put(
                JSONObject().put("type", "Surface").put(
                    "props",
                    JSONObject()
                        .put("title", "Release v2.14")
                        .put("subtitle", "Production Gate")
                        .put("icon", "github")
                        .put("status", "active")
                        .put("badge", "Canary 25%")
                        .put(
                            "people",
                            JSONArray()
                                .put(JSONObject().put("name", "Lin Chen"))
                                .put(JSONObject().put("name", "Maya Patel"))
                                .put(JSONObject().put("name", "Kenji Sato"))
                                .put(JSONObject().put("name", "Alex Kim"))
                        )
                ).put("children", JSONArray().put(1).put(2).put(3).put(4).put(5).put(6))
            )
            .put(
                JSONObject().put("type", "Row").put("props", JSONObject().put("gap", "md"))
                    .put("children", JSONArray().put(7).put(8))
            )
            .put(
                JSONObject().put("type", "Chart").put(
                    "props",
                    JSONObject()
                        .put("chart", "sparkline")
                        .put("title", "P95 Latency (ms)")
                        .put("tone", "brand")
                        .put("values", JSONArray(listOf(42, 39, 44, 37, 35, 31, 29, 28)))
                )
            )
            .put(
                JSONObject().put("type", "Tabs")
                    .put("props", JSONObject().put("id", "main_tabs").put("bind", "tab"))
                    .put("children", JSONArray().put(9).put(10).put(11).put(12))
            )
            .put(
                JSONObject().put("type", "Media").put(
                    "props",
                    JSONObject()
                        .put("src", "/v1/comma/cas/ui/canary_heatmap_v1.png")
                        .put("caption", "Authenticated CAS UI telemetry preview")
                )
            )
            .put(
                JSONObject().put("type", "Progress").put(
                    "props",
                    JSONObject().put("label", "Rollout progress").put("value", 75).put("max", 100).put("valueText", "75%").put("tone", "success")
                )
            )
            .put(
                JSONObject().put("type", "Row").put("props", JSONObject().put("gap", "sm"))
                    .put("children", JSONArray().put(13).put(14))
            )
            .put(
                JSONObject().put("type", "Metric").put(
                    "props",
                    JSONObject()
                        .put("label", "Crash-free")
                        .put("value", "99.94")
                        .put("unit", "%")
                        .put("delta", JSONObject().put("value", "+0.12%").put("direction", "up"))
                )
            )
            .put(
                JSONObject().put("type", "Metric").put(
                    "props",
                    JSONObject()
                        .put("label", "Error rate")
                        .put("value", "0.08")
                        .put("unit", "%")
                        .put("delta", JSONObject().put("value", "−0.03%").put("direction", "down").put("good", true))
                )
            )
            .put(
                JSONObject().put("type", "Tab")
                    .put("props", JSONObject().put("id", "overview").put("label", "Overview"))
                    .put("children", JSONArray().put(15))
            )
            .put(
                JSONObject().put("type", "Tab")
                    .put("props", JSONObject().put("id", "checks").put("label", "Checks").put("badge", "8"))
                    .put("children", JSONArray().put(15))
            )
            .put(
                JSONObject().put("type", "Tab")
                    .put("props", JSONObject().put("id", "regions").put("label", "Regions"))
                    .put("children", JSONArray().put(15))
            )
            .put(
                JSONObject().put("type", "Tab")
                    .put("props", JSONObject().put("id", "history").put("label", "Deploy History"))
                    .put("children", JSONArray().put(15))
            )
            .put(
                JSONObject().put("type", "Button")
                    .put("props", JSONObject().put("label", "Promote to 100%").put("variant", "primary"))
                    .put("onPress", 0)
            )
            .put(
                JSONObject().put("type", "Button")
                    .put("props", JSONObject().put("label", "Hold Canary").put("variant", "secondary"))
                    .put("onPress", 0)
            )
            .put(
                JSONObject().put("type", "List").put(
                    "props",
                    JSONObject().put(
                        "items",
                        JSONArray()
                            .put(
                                JSONObject().put("lead", "09:42").put("title", "Queue Gate CI").put("status", "done")
                                    .put("badge", "Passed").put("meta", "2m ago")
                            )
                            .put(
                                JSONObject().put("lead", "09:38").put("title", "iOS TestFlight").put("status", "waiting")
                                    .put("badge", "Review").put("meta", "6m ago")
                            )
                            .put(
                                JSONObject().put("lead", "09:31").put("title", "Android Play Beta").put("status", "active")
                                    .put("meta", "13m ago")
                            )
                    )
                )
            )
    )

    private fun smallTilePayload(): JSONObject = baseCir(
        JSONArray()
            .put(
                JSONObject().put("type", "Surface")
                    .put("props", JSONObject().put("title", "MRR").put("icon", "stripe"))
                    .put("children", JSONArray().put(1).put(2))
            )
            .put(
                JSONObject().put("type", "Metric").put(
                    "props",
                    JSONObject().put("value", "$48.2K").put("delta", JSONObject().put("value", "+14%").put("direction", "up"))
                )
            )
            .put(
                JSONObject().put("type", "Chart").put(
                    "props",
                    JSONObject().put("chart", "sparkline").put("tone", "success")
                        .put("values", JSONArray(listOf(31, 34, 33, 39, 42, 45, 48)))
                )
            )
    )

    private fun mediumTilePayload(): JSONObject = baseCir(
        JSONArray()
            .put(
                JSONObject().put("type", "Surface")
                    .put("props", JSONObject().put("title", "Cluster Load").put("icon", "linear").put("badge", "Healthy").put("tone", "success"))
                    .put("children", JSONArray().put(1))
            )
            .put(
                JSONObject().put("type", "Row").put("props", JSONObject().put("gap", "md"))
                    .put("children", JSONArray().put(2).put(3))
            )
            .put(
                JSONObject().put("type", "Gauge").put(
                    "props",
                    JSONObject().put("value", 68).put("min", 0).put("max", 100).put("valueText", "68%").put("label", "CPU").put("tone", "brand")
                )
            )
            .put(
                JSONObject().put("type", "Chart").put(
                    "props",
                    JSONObject().put("chart", "bar").put("tone", "info")
                        .put("labels", JSONArray(listOf("M", "T", "W", "T", "F")))
                        .put("values", JSONArray(listOf(42, 58, 76, 61, 68)))
                        .put("highlight", JSONArray(listOf(2, 4)))
                )
            )
    )

    private fun largeTilePayload(): JSONObject = baseCir(
        JSONArray()
            .put(
                JSONObject().put("type", "Surface")
                    .put("props", JSONObject().put("title", "Weekly Metrics").put("subtitle", "Top Services").put("icon", "github"))
                    .put("children", JSONArray().put(1))
            )
            .put(
                JSONObject().put("type", "Table").put(
                    "props",
                    JSONObject()
                        .put("columns", JSONArray(listOf("Service", "P95", "Uptime")))
                        .put(
                            "rows",
                            JSONArray()
                                .put(JSONArray(listOf("Gateway", "18ms", "99.99%")))
                                .put(JSONArray(listOf("CIR Compiler", "11ms", "99.98%")))
                                .put(JSONArray(listOf("Media CAS", "24ms", "99.95%")))
                                .put(JSONArray(listOf("Sync Mesh", "31ms", "99.97%")))
                                .put(JSONArray(listOf("Auth Edge", "9ms", "100%")))
                                .put(JSONArray(listOf("Push Relay", "42ms", "99.92%")))
                                .put(JSONArray(listOf("Search Index", "27ms", "99.94%")))
                        )
                )
            )
    )

    private companion object {
        const val NOW_MS = 1798500000000L
    }

    @Test
    fun leadRailAlignmentScopeIsolationCollapseAndBarHeight() {
        fun collectTagged(root: View, tagName: String, out: MutableList<View> = ArrayList()): List<View> {
            if (root.tag == tagName) out.add(root)
            if (root is ViewGroup) {
                for (i in 0 until root.childCount) collectTagged(root.getChildAt(i), tagName, out)
            }
            return out
        }

        fun layoutCard(payload: JSONObject, sz: CirSize, widthDp: Float): CirCardView {
            val view = CirCardView(activity)
            view.bind(parseCir(payload), sz, nowMs = NOW_MS, dark = false)
            val wPx = (widthDp * density).toInt()
            view.measure(
                View.MeasureSpec.makeMeasureSpec(wPx, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
            )
            view.layout(0, 0, view.measuredWidth, view.measuredHeight)
            return view
        }

        // 1. Weekday plan: two sibling Lists share exact lead width & bar left; lead before bar; leadless list has 0 lead slot; bar stretches tall on multi-line item.
        val weekday = baseCir(
            JSONArray()
                .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Weekday plan")).put("children", JSONArray().put(1).put(2).put(3)))
                .put(
                    JSONObject().put("type", "List").put(
                        "props",
                        JSONObject().put("marker", "bar").put(
                            "items",
                            JSONArray()
                                .put(JSONObject().put("lead", "Tue Dec 29").put("title", "AFK All-Hands").put("subtitle", "11:00–11:30 · Past"))
                                .put(JSONObject().put("lead", "Fri Jan 1").put("title", "Stand-up RSVP").put("tone", "warning"))
                        )
                    )
                )
                .put(
                    JSONObject().put("type", "List").put(
                        "props",
                        JSONObject().put("marker", "bar").put(
                            "items",
                            JSONArray()
                                .put(JSONObject().put("lead", "After meeting").put("title", "Leave 10 minutes for notes").put("subtitle", "Bring a design question, stand-up blocker or all-hands update for the whole team."))
                                .put(JSONObject().put("title", "Mixed row without lead"))
                        )
                    )
                )
                .put(
                    JSONObject().put("type", "List").put(
                        "props",
                        JSONObject().put("marker", "bar").put(
                            "items",
                            JSONArray().put(JSONObject().put("title", "Leadless list item"))
                        )
                    )
                )
        )
        val weekdayView = layoutCard(weekday, CirSize.EXPANDED, 400f)
        val leads = collectTagged(weekdayView, "cir_lead_slot")
        val bars = collectTagged(weekdayView, "cir_bar")
        assertEquals(4, leads.size)
        assertEquals(5, bars.size)
        val leadWidths = leads.map { it.measuredWidth }.distinct()
        assertEquals("All 4 rows across both sibling lists must share one exact lead width", 1, leadWidths.size)
        assertTrue("Lead width must be >= 40dp", leadWidths.first() >= (40f * density).toInt())
        // Lead sits strictly to the left of bar in every aligned row.
        for (i in 0 until 4) {
            assertTrue("Lead must appear before bar", leads[i].left < bars[i].left)
            assertEquals("All 4 aligned bars must share identical left x", bars[0].left, bars[i].left)
        }
        // Leadless list's bar sits flush left compared to aligned bars.
        assertTrue("Leadless bar must sit flush left", bars[4].left < bars[0].left - (30f * density).toInt())
        // Multi-line row's bar must stretch taller than a single line (> 24dp).
        assertTrue("Bar on wrapped row must stretch full row height", bars[2].measuredHeight > (24f * density).toInt())

        // 2. Grid isolation + Collapse runtime toggle.
        val scoped = baseCir(
            JSONArray()
                .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Scope")).put("children", JSONArray().put(1).put(2).put(3)))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar").put("items", JSONArray().put(JSONObject().put("lead", "9:00").put("title", "Outer")))))
                .put(JSONObject().put("type", "Grid").put("props", JSONObject().put("cols", 2)).put("children", JSONArray().put(4).put(5)))
                .put(JSONObject().put("type", "Collapse").put("props", JSONObject().put("title", "More").put("open", false)).put("children", JSONArray().put(6)))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar").put("items", JSONArray().put(JSONObject().put("lead", "10:00").put("title", "Left col")))))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar").put("items", JSONArray().put(JSONObject().put("lead", "Super extremely long lead label").put("title", "Right col")))))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar").put("items", JSONArray().put(JSONObject().put("lead", "After meeting").put("title", "Collapsed row")))))
        )
        val scopedView = layoutCard(scoped, CirSize.EXPANDED, 400f)
        val scopedLeads = collectTagged(scopedView, "cir_lead_slot")
        assertEquals(3, scopedLeads.size)
        // Outer "9:00" stays at 40dp (collapsed "After meeting" skipped, Grid right long lead isolated).
        assertEquals((40f * density).toInt(), scopedLeads[0].measuredWidth)
        assertEquals((40f * density).toInt(), scopedLeads[1].measuredWidth)
        // Right grid column is capped at <= 32% of half-width (~62dp).
        assertTrue("Grid right col capped by ratio", scopedLeads[2].measuredWidth <= (72f * density).toInt())

        // 3. Small 3-row scan cap + spanStart.
        val smallTile = baseCir(
            JSONArray()
                .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Small")).put("children", JSONArray().put(1)))
                .put(
                    JSONObject().put("type", "List").put(
                        "props",
                        JSONObject().put("marker", "bar").put(
                            "items",
                            JSONArray()
                                .put(JSONObject().put("lead", "09:00–10:30").put("title", "R1"))
                                .put(JSONObject().put("lead", "10:45–11:00").put("title", "R2"))
                                .put(JSONObject().put("lead", "11:15–12:00").put("title", "R3"))
                                .put(JSONObject().put("lead", "Very long fourth row").put("title", "R4"))
                        )
                    )
                )
        )
        val smallView = layoutCard(smallTile, CirSize.SMALL, 170f)
        val smallLeads = collectTagged(smallView, "cir_lead_slot")
        assertTrue(smallLeads.isNotEmpty())
        assertEquals("09:00", (smallLeads[0] as android.widget.TextView).text.toString())
        assertEquals((40f * density).toInt(), smallLeads[0].measuredWidth)

        // 4. P1-6: Nested Collapse (.col path) + P2-1: standalone Item inherits scopeLeadWidthPx.
        val nestedCollapse = baseCir(
            JSONArray()
                .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Nested")).put("children", JSONArray().put(1).put(2)))
                .put(JSONObject().put("type", "Item").put("props", JSONObject().put("lead", "9:00").put("title", "Standalone")))
                .put(JSONObject().put("type", "Collapse").put("props", JSONObject().put("title", "Outer").put("open", true)).put("children", JSONArray().put(3)))
                .put(JSONObject().put("type", "Collapse").put("props", JSONObject().put("title", "Inner").put("open", false)).put("children", JSONArray().put(4)))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar").put("items", JSONArray().put(JSONObject().put("lead", "After meeting").put("title", "Deep row")))))
        )
        val nestedLocal = CirLocalUiState().apply { collapse["collapse:r.c1.col.c0"] = true }
        val nestedView = CirCardView(activity).apply {
            bind(parseCir(nestedCollapse), CirSize.EXPANDED, nowMs = NOW_MS, dark = false, localState = nestedLocal)
            val wPx = (400f * density).toInt()
            measure(View.MeasureSpec.makeMeasureSpec(wPx, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
            layout(0, 0, measuredWidth, measuredHeight)
        }
        val nestedLeads = collectTagged(nestedView, "cir_lead_slot")
        assertEquals(2, nestedLeads.size)
        assertEquals("Standalone Item and deep nested Collapse List must share exact rail width", nestedLeads[0].measuredWidth, nestedLeads[1].measuredWidth)
        assertTrue("Expanded nested Collapse widens standalone Item past 40dp", nestedLeads[0].measuredWidth > (40f * density).toInt())

        // 5. P1-7 + P1-3: Hidden Tab.when=false skipped in renderTabs + Row each column cap.
        val tabAndRowEach = baseCir(
            JSONArray()
                .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "TabRow")).put("children", JSONArray().put(1).put(4)))
                .put(JSONObject().put("type", "Row").put("each", JSONObject().put("listExpr", 0).put("templateNode", 2)))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar")).put("children", JSONArray().put(3)))
                .put(JSONObject().put("type", "Item").put("props", JSONObject().put("lead", JSONObject().put("\$expr", 1)).put("title", JSONObject().put("\$expr", 2))))
                .put(JSONObject().put("type", "Tabs").put("props", JSONObject().put("id", "ht")).put("children", JSONArray().put(5).put(6)))
                .put(JSONObject().put("type", "Tab").put("when", 3).put("props", JSONObject().put("id", "h").put("label", "Hidden")).put("children", JSONArray().put(7)))
                .put(JSONObject().put("type", "Tab").put("props", JSONObject().put("id", "v").put("label", "Visible")).put("children", JSONArray().put(8)))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("items", JSONArray().put(JSONObject().put("lead", "Hidden super wide lead").put("title", "H")))))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("items", JSONArray().put(JSONObject().put("lead", "9:00").put("title", "V")))))
        ).apply {
            put(
                "data",
                JSONObject().put(
                    "cols",
                    JSONArray()
                        .put(JSONObject().put("lead", "Super extremely long col A").put("title", "A"))
                        .put(JSONObject().put("lead", "Super extremely long col B").put("title", "B"))
                        .put(JSONObject().put("lead", "Super extremely long col C").put("title", "C"))
                )
            )
            put(
                "exprs",
                JSONArray()
                    .put(JSONArray(listOf("data", "cols")))
                    .put(JSONArray(listOf("get", JSONArray(listOf("item")), "lead")))
                    .put(JSONArray(listOf("get", JSONArray(listOf("item")), "title")))
                    .put(JSONArray(listOf("lit", false)))
            )
        }
        val tabRowView = layoutCard(tabAndRowEach, CirSize.CHAT, 392f)
        val tabRowLeads = collectTagged(tabRowView, "cir_lead_slot")
        assertEquals(4, tabRowLeads.size)
        // Row each 3 columns -> each col capped around 40dp (not 96dp); Hidden Tab skipped so Visible Tab stays at 40dp.
        assertTrue("Row each 3-col lead capped <= 48dp", tabRowLeads[0].measuredWidth <= (48f * density).toInt())
        assertEquals("Visible Tab must ignore hidden Tab lead and stay at 40dp", (40f * density).toInt(), tabRowLeads[3].measuredWidth)

        // 6. P1-R2-2: Unbound Collapse with onChange updates localState on click and widens scopeLeadWidthPx.
        val unboundOnChange = baseCir(
            JSONArray()
                .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Unbound")).put("children", JSONArray().put(1).put(2)))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar").put("items", JSONArray().put(JSONObject().put("lead", "9:00").put("title", "Top")))))
                .put(JSONObject().put("type", "Collapse").put("props", JSONObject().put("title", "Tap to expand").put("open", false)).put("onChange", 0).put("children", JSONArray().put(3)))
                .put(JSONObject().put("type", "List").put("props", JSONObject().put("marker", "bar").put("items", JSONArray().put(JSONObject().put("lead", "After meeting").put("title", "Expanded row")))))
        ).apply {
            put("handlers", JSONArray().put(JSONArray()))
        }
        val ocView = layoutCard(unboundOnChange, CirSize.EXPANDED, 400f)
        val beforeLeads = collectTagged(ocView, "cir_lead_slot")
        assertEquals(1, beforeLeads.size)
        val beforeW = beforeLeads[0].measuredWidth
        // Find clickable Collapse header ("Tap to expand") and click it.
        fun findClickableWithText(v: View, target: String): View? {
            if (v is android.widget.TextView && v.text.toString() == target) return v.parent as? View
            if (v is ViewGroup) {
                for (i in 0 until v.childCount) findClickableWithText(v.getChildAt(i), target)?.let { return it }
            }
            return null
        }
        val colHeader = findClickableWithText(ocView, "Tap to expand")
        assertTrue("Collapse header must exist", colHeader != null)
        colHeader!!.performClick()
        val wPx = (400f * density).toInt()
        ocView.measure(View.MeasureSpec.makeMeasureSpec(wPx, View.MeasureSpec.EXACTLY), View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED))
        ocView.layout(0, 0, ocView.measuredWidth, ocView.measuredHeight)
        val afterLeads = collectTagged(ocView, "cir_lead_slot")
        assertEquals("Unbound Collapse with onChange must expand on click", 2, afterLeads.size)
        assertTrue("Expanded onChange Collapse must widen outer lead slot", afterLeads[0].measuredWidth > beforeW)
        assertEquals("Both rows must align after click", afterLeads[0].measuredWidth, afterLeads[1].measuredWidth)
    }

    @Test
    fun `metric Grid autoshrinks uniformly, folds 3-4 cols to 2 when narrow, and never ellipsizes across 240-420dp`() {
        fun makeMetricGrid(cols: Int, metrics: List<Triple<String, String, String?>>, wrapInset: Boolean = false): JSONObject {
            val nodes = JSONArray()
            nodes.put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Daily Sales")).put("children", JSONArray().put(1)))
            val gridChildren = JSONArray()
            nodes.put(JSONObject().put("type", "Grid").put("props", JSONObject().put("cols", cols).put("gap", "sm")).put("children", gridChildren))
            for ((label, value, unit) in metrics) {
                val props = JSONObject().put("label", label).put("value", value)
                if (unit != null) props.put("unit", unit)
                val mIdx = nodes.length()
                nodes.put(JSONObject().put("type", "Metric").put("props", props))
                if (wrapInset) {
                    val iIdx = nodes.length()
                    nodes.put(JSONObject().put("type", "Inset").put("props", JSONObject().put("gap", "sm")).put("children", JSONArray().put(mIdx)))
                    gridChildren.put(iIdx)
                } else {
                    gridChildren.put(mIdx)
                }
            }
            return baseCir(nodes)
        }

        fun layoutAtWidth(payload: JSONObject, sz: CirSize, widthDp: Float): CirCardView {
            val view = CirCardView(activity)
            val wPx = (widthDp * density).toInt()
            activity.setContentView(view, ViewGroup.LayoutParams(wPx, ViewGroup.LayoutParams.WRAP_CONTENT))
            view.bind(parseCir(payload), sz, nowMs = NOW_MS, dark = false)
            view.measure(
                View.MeasureSpec.makeMeasureSpec(wPx, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
            )
            view.layout(0, 0, view.measuredWidth, view.measuredHeight)
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
            view.measure(
                View.MeasureSpec.makeMeasureSpec(wPx, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
            )
            view.layout(0, 0, view.measuredWidth, view.measuredHeight)
            org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
            return view
        }

        fun findGridRowChildCount(root: View, valueText: String): Int {
            val tv = collectAllTextViews(root).first { it.text.toString() == valueText }
            // Hierarchy: TextView -> valueGroup -> Metric box -> (optional Inset) -> Grid row LinearLayout
            var cur: View? = tv
            while (cur != null) {
                val p = cur.parent as? LinearLayout
                if (p != null && p.orientation == LinearLayout.HORIZONTAL && p.childCount in 1..4) {
                    val gp = p.parent as? LinearLayout
                    if (gp != null && gp.orientation == LinearLayout.VERTICAL && p.getChildAt(0) !== tv) {
                        return p.childCount
                    }
                }
                cur = p
            }
            return 0
        }

        val allowedSp = CirCardView.METRIC_FONT_STEPS.toSet()

        // 1. 3-col narrow cards (295dp / 310dp) with 12,580 / $2,280 / -$48,920
        val threeCol = makeMetricGrid(
            cols = 3,
            metrics = listOf(
                Triple("Orders", "12,580", null),
                Triple("Revenue", "\$2,280", null),
                Triple("Delta", "-\$48,920", null),
            ),
        )
        for (widthDp in listOf(295f, 310f)) {
            val card = layoutAtWidth(threeCol, CirSize.CHAT, widthDp)
            val vals = listOf("12,580", "\$2,280", "-\$48,920")
            val tvs = vals.map { target -> collectAllTextViews(card).first { it.text.toString() == target } }
            val sizesSp = tvs.map { it.textSize / activity.resources.displayMetrics.scaledDensity }
            assertEquals("All metrics in 3-col Grid at ${widthDp}dp must share one font size", 1, sizesSp.toSet().size)
            assertTrue("Font size ${sizesSp[0]}sp must be in token ladder", allowedSp.any { kotlin.math.abs(it - sizesSp[0]) < 0.05f })
            assertTrue("Font size must be >= 12sp", sizesSp[0] >= 12f - 0.05f)
            for (tv in tvs) {
                assertEquals("Metric value must never ellipsize", null, tv.ellipsize)
                val measured = tv.paint.measureText(tv.text.toString())
                val colBox = (tv.parent?.parent as? View)!!
                assertTrue("Measured ${measured}px must fit col width ${colBox.width}px at ${widthDp}dp", measured <= colBox.width + 1f)
            }
        }

        // 2. 4-col with long currency ($123,456.78 / $1,234,567 / units) across 240..420dp sweep
        val fourColLong = makeMetricGrid(
            cols = 4,
            metrics = listOf(
                Triple("Volume", "12,580", "ops"),
                Triple("Avg", "\$2,280", null),
                Triple("Gross", "\$123,456.78", null),
                Triple("Annual", "\$1,234,567", "USD"),
            ),
        )
        val longVals = listOf("12,580", "\$2,280", "\$123,456.78", "\$1,234,567")
        var wDp = 240f
        while (wDp <= 420f) {
            val card = layoutAtWidth(fourColLong, CirSize.CHAT, wDp)
            val tvs = longVals.map { target -> collectAllTextViews(card).first { it.text.toString() == target } }
            val sizesSp = tvs.map { it.textSize / activity.resources.displayMetrics.scaledDensity }
            assertEquals("All metrics in 4-col Grid at ${wDp}dp must share one font size", 1, sizesSp.toSet().size)
            assertTrue("Font size ${sizesSp[0]}sp must be >= 12sp", sizesSp[0] >= 12f - 0.05f)
            val rowCols = findGridRowChildCount(card, "\$123,456.78")
            assertTrue("Effective cols must be 2 or 4 (got $rowCols)", rowCols == 2 || rowCols == 4)
            if (wDp <= 295f) {
                assertEquals("4-col long currency at ${wDp}dp must auto-fold to 2 cols", 2, rowCols)
            }
            for (tv in tvs) {
                assertEquals("Metric value must never ellipsize at ${wDp}dp", null, tv.ellipsize)
                val measured = tv.paint.measureText(tv.text.toString())
                val colBox = (tv.parent?.parent as? View)!!
                assertTrue("Measured ${measured}px must fit col width ${colBox.width}px at ${wDp}dp", measured <= colBox.width + 1f)
            }
            wDp += 20f
        }

        // 3. 4-col metrics in Small tile cap to 2 cols; inset-wrapped wide values fold to 1 col without clipping
        val smallFourCol = makeMetricGrid(
            cols = 4,
            metrics = listOf(
                Triple("A", "128", null),
                Triple("B", "\$28", null),
                Triple("C", "98%", null),
                Triple("D", "42", null),
            ),
            wrapInset = true,
        )
        val smallCard = layoutAtWidth(smallFourCol, CirSize.SMALL, CirTheme.SMALL_TILE_DP)
        val smallRowCols = findGridRowChildCount(smallCard, "128")
        assertEquals("Small tile must cap 4-col Grid to 2 cols", 2, smallRowCols)

        val smallWideInset = makeMetricGrid(
            cols = 4,
            metrics = listOf(
                Triple("A", "12,580", null),
                Triple("B", "\$2,280", null),
                Triple("C", "-\$4,320", null),
                Triple("D", "98.5%", null),
            ),
            wrapInset = true,
        )
        val smallWideCard = layoutAtWidth(smallWideInset, CirSize.SMALL, CirTheme.SMALL_TILE_DP)
        assertEquals("Overflowing inset metrics in Small tile fold to 1 col", 1, findGridRowChildCount(smallWideCard, "-\$4,320"))

        // 4. Offscreen single-pass bind() + measure(EXACTLY, AT_MOST) height MUST equal onscreen layout height
        for (probeW in listOf(296f, 328f, 347f, 360f, 392f)) {
            val wPx = (probeW * density).toInt()
            val offscreen = CirCardView(activity)
            offscreen.bind(parseCir(fourColLong), CirSize.CHAT, nowMs = NOW_MS, dark = false)
            offscreen.measure(
                View.MeasureSpec.makeMeasureSpec(wPx, View.MeasureSpec.EXACTLY),
                View.MeasureSpec.makeMeasureSpec(4000, View.MeasureSpec.AT_MOST),
            )
            val onscreen = layoutAtWidth(fourColLong, CirSize.CHAT, probeW)
            assertEquals(
                "Offscreen single-pass measuredHeight must match onscreen height at ${probeW}dp",
                onscreen.measuredHeight,
                offscreen.measuredHeight,
            )
        }

        // 5. Narrow 295dp / 310dp container clamps MEDIUM and LARGE tile width (no right-edge clipping)
        for (tileSize in listOf(CirSize.MEDIUM, CirSize.LARGE)) {
            for (narrowW in listOf(295f, 310f)) {
                val card = layoutAtWidth(fourColLong, tileSize, narrowW)
                val rootChild = card.getChildAt(0)
                assertTrue(
                    "$tileSize root child width ${rootChild.width}px must fit clamped card width ${card.width}px at ${narrowW}dp",
                    rootChild.width <= card.width,
                )
            }
        }

        // 6. Extreme negative currency & fontScale=2.0f: single line, zero UAX #14 swallowed digits, zero ellipsis
        val extremeNegative = makeMetricGrid(
            cols = 3,
            metrics = listOf(
                Triple("Extreme", "-\$123,456,789,012.34", "USD"),
                Triple("Short", "980", null),
                Triple("Mid", "\$2,280", null),
            ),
        )
        val extCard = layoutAtWidth(extremeNegative, CirSize.CHAT, 260f)
        val extTv = collectAllTextViews(extCard).first { it.text.toString() == "-\$123,456,789,012.34" }
        assertEquals(null, extTv.ellipsize)
        assertEquals("Extreme negative currency must remain on 1 line", 1, extTv.layout.lineCount)
        assertEquals("No digits may be swallowed onto hidden line 1", extTv.text.length, extTv.layout.getLineEnd(0))

        val origFontScale = activity.resources.configuration.fontScale
        try {
            activity.resources.configuration.fontScale = 2.0f
            @Suppress("DEPRECATION")
            activity.resources.updateConfiguration(activity.resources.configuration, activity.resources.displayMetrics)
            val scaledCard = layoutAtWidth(extremeNegative, CirSize.CHAT, 260f)
            val scaledTv = collectAllTextViews(scaledCard).first { it.text.toString() == "-\$123,456,789,012.34" }
            assertEquals(1, scaledTv.layout.lineCount)
            assertEquals(scaledTv.text.length, scaledTv.layout.getLineEnd(0))
        } finally {
            activity.resources.configuration.fontScale = origFontScale
            @Suppress("DEPRECATION")
            activity.resources.updateConfiguration(activity.resources.configuration, activity.resources.displayMetrics)
        }

        // 7. Inline unit hiding preserves accessibility contentDescription; mixed Grid folds to 2 cols; Row siblings share sp; Tabs/Collapse reset scope
        val unitHidePayload = makeMetricGrid(
            cols = 3,
            metrics = listOf(
                Triple("A", "12,580", "units/mo"),
                Triple("B", "\$2,280", "USD/mo"),
                Triple("C", "9,410", "req/sec"),
            ),
        )
        val unitHideCard = layoutAtWidth(unitHidePayload, CirSize.CHAT, 240f)
        val allUnitTexts = collectAllTextViews(unitHideCard).map { it.text.toString() }
        assertTrue("Inline long unit should hide when narrow", !allUnitTexts.contains("units/mo"))
        val metricValTv = collectAllTextViews(unitHideCard).first { it.text.toString() == "12,580" }
        assertEquals("Accessibility contentDescription must preserve hidden unit", "12,580 units/mo", (metricValTv.parent as View).contentDescription)

        val mixedNodes = JSONArray()
            .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Mixed + Row + Collapse")).put("children", JSONArray().put(1).put(6).put(9)))
            .put(JSONObject().put("type", "Grid").put("props", JSONObject().put("cols", 4).put("gap", "sm")).put("children", JSONArray().put(2).put(3).put(4).put(5)))
            .put(JSONObject().put("type", "Metric").put("props", JSONObject().put("label", "Gross").put("value", "\$123,456.78").put("delta", JSONObject().put("value", "+12%").put("direction", "up"))))
            .put(JSONObject().put("type", "Metric").put("props", JSONObject().put("label", "Net").put("value", "\$1,234,567")))
            .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "MixedText")))
            .put(JSONObject().put("type", "Metric").put("props", JSONObject().put("label", "Avg").put("value", "\$2,280")))
            .put(JSONObject().put("type", "Row").put("props", JSONObject().put("gap", "sm")).put("children", JSONArray().put(7).put(8)))
            .put(JSONObject().put("type", "Metric").put("props", JSONObject().put("label", "SmallNum").put("value", "980")))
            .put(JSONObject().put("type", "Metric").put("props", JSONObject().put("label", "BigNum").put("value", "\$1,234,567.89")))
            .put(JSONObject().put("type", "Collapse").put("props", JSONObject().put("title", "Details").put("open", true)).put("children", JSONArray().put(10)))
            .put(JSONObject().put("type", "Metric").put("props", JSONObject().put("label", "InsideCollapse").put("value", "42")))
        val mixedCard = layoutAtWidth(baseCir(mixedNodes), CirSize.CHAT, 280f)
        assertEquals("Mixed 4-col Grid with overflowing Metric must fold to 2 cols", 2, findGridRowChildCount(mixedCard, "\$123,456.78"))
        val rowSmallTv = collectAllTextViews(mixedCard).first { it.text.toString() == "980" }
        val rowBigTv = collectAllTextViews(mixedCard).first { it.text.toString() == "\$1,234,567.89" }
        assertEquals("Row sibling Metrics must share identical font size", rowSmallTv.textSize, rowBigTv.textSize, 0.1f)
        val collapseTv = collectAllTextViews(mixedCard).first { it.text.toString() == "42" }
        assertTrue("Metric inside Collapse must reset shared font and use larger size", collapseTv.textSize >= rowBigTv.textSize)

        // 8. Non-Metric MEDIUM tile at 295dp clamps width, and interactive Collapse click (no-arg rebuild) preserves clamp
        val nonMetricMedium = baseCir(
            JSONArray()
                .put(JSONObject().put("type", "Surface").put("props", JSONObject().put("title", "Text-Only Tile")).put("children", JSONArray().put(1).put(2)))
                .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "Plain summary without metrics")))
                .put(JSONObject().put("type", "Collapse").put("props", JSONObject().put("title", "Toggle Details").put("open", false)).put("children", JSONArray().put(3)))
                .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "Expanded body content")))
        )
        val clampedTile = layoutAtWidth(nonMetricMedium, CirSize.MEDIUM, 295f)
        assertTrue(
            "Non-Metric MEDIUM tile root child width ${clampedTile.getChildAt(0).width}px must fit clamped card width ${clampedTile.width}px at 295dp",
            clampedTile.getChildAt(0).width <= clampedTile.width,
        )
        val toggleHeader = collectAllTextViews(clampedTile).first { it.text.toString() == "Toggle Details" }.parent as View
        toggleHeader.performClick()
        val w295 = (295f * density).toInt()
        clampedTile.measure(
            View.MeasureSpec.makeMeasureSpec(w295, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(0, View.MeasureSpec.UNSPECIFIED),
        )
        clampedTile.layout(0, 0, clampedTile.measuredWidth, clampedTile.measuredHeight)
        org.robolectric.Shadows.shadowOf(android.os.Looper.getMainLooper()).idle()
        assertTrue(
            "Interactive Collapse rebuild in 295dp MEDIUM tile must keep root child clamped (${clampedTile.getChildAt(0).width}px <= ${clampedTile.width}px)",
            clampedTile.getChildAt(0).width <= clampedTile.width,
        )
    }
}
