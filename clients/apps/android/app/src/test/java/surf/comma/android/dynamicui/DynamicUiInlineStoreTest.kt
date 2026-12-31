package surf.comma.android.dynamicui

import android.graphics.Bitmap
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.EditText
import android.widget.SeekBar
import android.widget.TextView
import androidx.activity.ComponentActivity
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import okio.buffer
import okio.source
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import surf.comma.android.chat.live.LiveRowKinds
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.render.MessageLayoutPrecomputer
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue

/**
 * Native inline CIR store, transcript integration, short-Tabs touch dispatch, empty Table,
 * in-place Input focus, and stale-read version fence tests.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "w411dp-h891dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class DynamicUiInlineStoreTest {
    private val page = Robolectric.buildActivity(ComponentActivity::class.java).setup()
    private val activity = page.get()
    private val screenWidth = activity.resources.displayMetrics.widthPixels
    private val density = activity.resources.displayMetrics.density
    private val scope = CoroutineScope(SupervisorJob() + Dispatchers.Main)
    private val saves = mutableListOf<JSONObject>()
    private var reading: CompletableDeferred<Unit>? = null
    private var payload: JSONObject = cirCounterPayload()

    private val core = object : CoreApi {
        override suspend fun call(name: String, params: JSONObject): Any? {
            if (name == "dynamicUiState.save") saves += JSONObject(params.toString())
            return null
        }

        override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> = flow {
            reading?.await()
            emit(
                TopicValue.Value(
                    read(
                        if (topic.getString("topic") == "dynamicUi") JSONObject().put("status", "ready").put("ui", payload)
                        else JSONObject().put("state", JSONObject.NULL).put("cards", JSONObject.NULL)
                    )
                )
            )
        }
    }

    private var account: DynamicUiAccount? = DynamicUiAccount(core, "group", "account", "workspace")
    private lateinit var store: DynamicUiInlineStore
    private val precomputer = MessageLayoutPrecomputer(cardHeights = DynamicUiCardLayout(activity), bubbles = true)

    @Before
    fun install() {
        store = DynamicUiInlineStore({ account }, scope, clockMs = { 1798500000000L })
        DynamicUiInlineStore.install(store)
    }

    @After
    fun remove() {
        DynamicUiInlineStore.install(null)
        scope.cancel()
    }

    private fun target(id: String) = DynamicUiTarget(id, "c", "m-$id", 0, "Summary of $id")

    private fun message(id: String, row: Long = 1) = ChatMessage(
        id = row,
        conversationId = "c",
        role = ChatRole.AGENT,
        text = "Summary of $id",
        createdAt = 0,
        cardKind = LiveRowKinds.INTERACTIVE_SUMMARY,
        cardPayload = target(id).json().toString(),
    )

    private fun layout(vararg messages: ChatMessage, previous: List<PreparedChatMessage> = emptyList()) =
        runBlocking { precomputer.prepareChanged(previous, messages.toList(), screenWidth, density, 1f, false) }

    private fun settle() = shadowOf(android.os.Looper.getMainLooper()).idle()

    private fun row(item: PreparedChatMessage, view: DynamicUiChatRow = DynamicUiChatRow(activity)) = view.apply {
        bind(item)
        measure(View.MeasureSpec.makeMeasureSpec(screenWidth, View.MeasureSpec.EXACTLY), View.MeasureSpec.UNSPECIFIED)
        layout(0, 0, measuredWidth, measuredHeight)
    }

    private val DynamicUiChatRow.summaryShown get() = getChildAt(0).visibility == View.VISIBLE
    private val DynamicUiChatRow.inlineCir get() = (getChildAt(1) as CirCardView).takeIf { it.visibility == View.VISIBLE }

    @Test
    fun `renders native CIR card inline once loaded and supports interactive state persistence`() {
        val before = layout(message("a"))
        assertTrue(row(before.single()).summaryShown)
        settle()
        val after = layout(message("a"), previous = before)
        val shown = row(after.single())
        assertEquals(false, shown.summaryShown)
        val cirView = shown.inlineCir
        assertNotNull(cirView)
        assertTrue(cirView!!.height > 0)

        val incBtn = findTextView(cirView, "Increment")
        assertNotNull(incBtn)
        incBtn!!.performClick()
        settle()
        assertEquals(1, saves.size)
        assertEquals("""{"count":1}""", saves.single().getString("text"))
    }

    @Test
    fun `delayed read completing after newer local write does not overwrite newer state`() {
        val cir = (CirContract.validateAndParse(cirCounterPayload()) as CirContract.ValidationResult.Ok).payload
        val key = store.key(activity, target("fence"), screenWidth, false)!!
        reading = CompletableDeferred()
        store.ask(activity, target("fence"), key)
        settle()
        // Newer local write lands while initial read is still in flight
        store.saveState(activity, key.stateKey, cir, mapOf("count" to CirValue.Num(7.0)))
        reading!!.complete(Unit)
        settle()
        assertEquals(CirValue.Num(7.0), store.entry(key)!!.state["count"])
    }

    @Test
    fun `short Tabs respond to real ACTION_DOWN and ACTION_UP touch events`() {
        val tabsJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Tabs")
            .put("consts", JSONArray())
            .put("data", JSONObject())
            .put("state", JSONObject())
            .put("exprs", JSONArray())
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray()
                    .put(JSONObject().put("type", "Tabs").put("props", JSONObject().put("id", "t")).put("children", JSONArray().put(1).put(2)))
                    .put(JSONObject().put("type", "Tab").put("props", JSONObject().put("id", "a").put("label", "One")).put("children", JSONArray().put(3)))
                    .put(JSONObject().put("type", "Tab").put("props", JSONObject().put("id", "b").put("label", "Two")).put("children", JSONArray().put(4)))
                    .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "Body One")))
                    .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "Body Two")))
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(tabsJson) as CirContract.ValidationResult.Ok).payload
        var layoutNotified = 0
        val card = CirCardView(activity).apply {
            bind(cir, CirSize.CHAT, nowMs = 1798500000000L, dark = false, callbacks = CirCallbacks(onLayoutChanged = { layoutNotified++ }))
        }
        activity.setContentView(card)
        card.measure(View.MeasureSpec.makeMeasureSpec(screenWidth, View.MeasureSpec.EXACTLY), View.MeasureSpec.UNSPECIFIED)
        card.layout(0, 0, card.measuredWidth, card.measuredHeight)
        assertNotNull(findTextView(card, "Body One"))
        val twoPill = findTextView(card, "Two")!!
        var rx = twoPill.width / 2f
        var ry = twoPill.height / 2f
        var cur: View? = twoPill
        while (cur != null && cur !== card) {
            rx += cur.left - cur.scrollX
            ry += cur.top - cur.scrollY
            cur = cur.parent as? View
        }
        val downTime = 1000L
        card.dispatchTouchEvent(MotionEvent.obtain(downTime, downTime, MotionEvent.ACTION_DOWN, rx, ry, 0))
        card.dispatchTouchEvent(MotionEvent.obtain(downTime, downTime + 20, MotionEvent.ACTION_UP, rx, ry, 0))
        settle()
        assertNotNull("short Tab Two must switch active body on real touch", findTextView(card, "Body Two"))
        assertTrue(layoutNotified >= 1)
    }

    @Test
    fun `empty Table at small and medium sizes renders without crashing`() {
        val emptyTable = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Empty table")
            .put("consts", JSONArray())
            .put("data", JSONObject())
            .put("state", JSONObject())
            .put("exprs", JSONArray())
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray().put(
                    JSONObject().put("type", "Table").put(
                        "props",
                        JSONObject().put("columns", JSONArray(listOf("A", "B"))).put("rows", JSONArray())
                    )
                )
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(emptyTable) as CirContract.ValidationResult.Ok).payload
        for (sz in listOf(CirSize.SMALL, CirSize.MEDIUM, CirSize.LARGE)) {
            val view = CirCardView(activity).apply {
                bind(cir, sz, nowMs = 1798500000000L, dark = false)
                measure(View.MeasureSpec.makeMeasureSpec(screenWidth, View.MeasureSpec.EXACTLY), View.MeasureSpec.UNSPECIFIED)
                layout(0, 0, measuredWidth, measuredHeight)
            }
            assertTrue(view.childCount > 0)
        }
    }

    @Test
    fun `input control preserves EditText instance and updates dependent Text reactively`() {
        val inputJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Input")
            .put("consts", JSONArray().put("Echo: "))
            .put("data", JSONObject())
            .put("state", JSONObject().put("q", JSONObject().put("type", "string").put("init", "").put("persist", true)))
            .put("exprs", JSONArray().put(JSONArray().put("concat").put(JSONArray().put("const").put(0)).put(JSONArray().put("state").put("q"))))
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray()
                    .put(JSONObject().put("type", "Stack").put("children", JSONArray().put(1).put(2)))
                    .put(JSONObject().put("type", "Input").put("props", JSONObject().put("bind", "q")))
                    .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", JSONObject().put("\$expr", 0))))
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(inputJson) as CirContract.ValidationResult.Ok).payload
        val card = CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = 1798500000000L, dark = false) }
        val edit = findEditText(card)!!
        edit.setText("abc")
        assertEquals(CirValue.Str("abc"), card.currentState()["q"])
        assertSame("EditText instance must stay intact while typing", edit, findEditText(card))
        assertNotNull("Dependent Text must update reactively", findTextView(card, "Echo: abc"))
        edit.setText("")
        assertEquals(CirValue.Str(""), card.currentState()["q"])
        assertNotNull(findTextView(card, "Echo: "))
    }

    @Test
    fun `decodeBoundedBitmap decodes valid 2x2 PNG with exact dimensions`() {
        val srcBmp = Bitmap.createBitmap(2, 2, Bitmap.Config.ARGB_8888)
        srcBmp.eraseColor(0xFF336699.toInt())
        val out = java.io.ByteArrayOutputStream()
        assertTrue(srcBmp.compress(Bitmap.CompressFormat.PNG, 100, out))
        val decoded = CirMediaLoader.decodeBoundedBitmap(out.toByteArray(), 64, 64)
        assertNotNull("Valid 2x2 PNG must decode to non-null Bitmap", decoded)
        assertEquals(2, decoded!!.width)
        assertEquals(2, decoded.height)
    }

    @Test
    fun `consecutive main-thread height invalidations both re-measure without deadlocking measuring flag`() {
        val item = layout(message("remeasure")).single()
        settle()
        val cardW = DynamicUiCardStyle(activity).cardWidth(screenWidth, item.sideMarginPx)
        val key = store.key(activity, target("remeasure"), cardW, false)!!
        val h1 = store.heightPx(key)
        assertNotNull(h1)

        // First invalidation + synchronous ask on main thread
        store.localLayoutChanged(key.stateKey)
        assertNull(store.heightPx(key))
        store.ask(activity, target("remeasure"), key, seen = true)
        settle()
        assertNotNull("First main-thread re-measure must complete", store.heightPx(key))

        // Second consecutive invalidation + ask on main thread (would deadlock if measuring Job leaked)
        store.localLayoutChanged(key.stateKey)
        assertNull(store.heightPx(key))
        store.ask(activity, target("remeasure"), key, seen = true)
        settle()
        assertNotNull("Second consecutive main-thread re-measure must complete", store.heightPx(key))
    }

    @Test
    fun `slider maps full discrete step range 0 to 2000 with step 1`() {
        val sliderJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Slider")
            .put("consts", JSONArray())
            .put("data", JSONObject())
            .put("state", JSONObject().put("v", JSONObject().put("type", "number").put("init", 0).put("persist", true)))
            .put("exprs", JSONArray())
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray().put(
                    JSONObject().put("type", "Slider").put(
                        "props",
                        JSONObject().put("bind", "v").put("min", 0).put("max", 2000).put("step", 1)
                    )
                )
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(sliderJson) as CirContract.ValidationResult.Ok).payload
        val card = CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = 1798500000000L, dark = false) }
        val seekBar = findSeekBar(card)!!
        assertEquals(2000, seekBar.max)
    }

    @Test
    fun `Match aligns with viewTree MATCH_CASE_FALLBACK across large medium chat and expanded`() {
        val matchJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Match")
            .put("consts", JSONArray())
            .put("data", JSONObject())
            .put("state", JSONObject())
            .put("exprs", JSONArray())
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray()
                    .put(JSONObject().put("type", "Match").put("cases", JSONObject().put("large", JSONArray().put(1))))
                    .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", "LargeOnly")))
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(matchJson) as CirContract.ValidationResult.Ok).payload
        val onLarge = CirCardView(activity).apply { bind(cir, CirSize.LARGE, nowMs = 0L, dark = false) }
        val onMedium = CirCardView(activity).apply { bind(cir, CirSize.MEDIUM, nowMs = 0L, dark = false) }
        val onChat = CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = 0L, dark = false) }
        val onExpanded = CirCardView(activity).apply { bind(cir, CirSize.EXPANDED, nowMs = 0L, dark = false) }
        assertNotNull(findTextView(onLarge, "LargeOnly"))
        assertNotNull("medium falls back to large", findTextView(onMedium, "LargeOnly"))
        assertNotNull("chat falls back to large per MATCH_CASE_FALLBACK", findTextView(onChat, "LargeOnly"))
        assertNotNull("expanded falls back to large per MATCH_CASE_FALLBACK", findTextView(onExpanded, "LargeOnly"))
    }

    @Test
    fun `Chart evaluates array expr elements, handles negative bars, duplicate labels lastIndexOf, and non-last line highlight`() {
        val chartJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Charts")
            .put("consts", JSONArray().put(-15).put(25).put(10))
            .put("data", JSONObject())
            .put("state", JSONObject())
            .put(
                "exprs",
                JSONArray()
                    .put(JSONArray().put("const").put(0))
                    .put(JSONArray().put("const").put(1))
                    .put(JSONArray().put("const").put(2))
            )
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray()
                    .put(JSONObject().put("type", "Stack").put("children", JSONArray().put(1).put(2)))
                    .put(
                        JSONObject().put("type", "Chart").put(
                            "props",
                            JSONObject()
                                .put("chart", "bar")
                                .put("labels", JSONArray().put("A").put("B").put("A"))
                                .put("values", JSONArray().put(JSONObject().put("\$expr", 0)).put(JSONObject().put("\$expr", 1)).put(JSONObject().put("\$expr", 2)))
                                .put("highlight", "A")
                        )
                    )
                    .put(
                        JSONObject().put("type", "Chart").put(
                            "props",
                            JSONObject()
                                .put("chart", "line")
                                .put("labels", JSONArray().put("Mon").put("Tue").put("Wed"))
                                .put("values", JSONArray().put(10).put(30).put(20))
                                .put("highlight", "Tue")
                        )
                    )
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(chartJson) as CirContract.ValidationResult.Ok).payload
        val card = CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = 0L, dark = false) }
        val bar = findViewOfType<CirBarChartView>(card)!!
        assertEquals(listOf(-15.0, 25.0, 10.0), bar.values)
        assertEquals(-15.0, bar.loV, 1e-6)
        assertEquals(40.0, bar.spanV, 1e-6)
        assertFalse("duplicate label must highlight lastIndexOf, not first", bar.highlightMask[0])
        assertTrue("duplicate label lastIndexOf == 2 must be highlighted", bar.highlightMask[2])

        val line = findViewOfType<CirSparklineView>(card)!!
        assertEquals("non-last line highlight must mark Tue (index 1)", 1, line.markIndex)
    }

    @Test
    fun `legacy v4 and v5 declarative payloads render natively inline`() {
        payload = JSONObject().put("version", 5).put("summary", "Legacy card").put(
            "view",
            JSONObject().put("type", "surface").put("title", "Legacy V5").put(
                "children",
                JSONArray().put(JSONObject().put("type", "text").put("text", "Converted to CIR"))
            )
        )
        val before = layout(message("v5"))
        settle()
        val after = layout(message("v5"), previous = before)
        val shown = row(after.single())
        assertNotNull(shown.inlineCir)
        assertNotNull(findTextView(shown.inlineCir!!, "Converted to CIR"))
    }

    @Test
    fun `legacy script html widget stays on summary card`() {
        payload = JSONObject().put("version", 1).put("html", "<p>Hi</p>").put("script", "run()")
        val before = layout(message("html"))
        settle()
        val after = layout(message("html"), previous = before)
        assertTrue(row(after.single()).summaryShown)
        assertNull(row(after.single()).inlineCir)
    }

    @Test
    fun `switching accounts clears cached inline entries and drops stale reads`() {
        layout(message("b"))
        settle()
        val cardW = DynamicUiCardStyle(activity).cardWidth(screenWidth, 0)
        val earlierKey = store.key(activity, target("b"), cardW, false)!!
        assertNotNull(store.entry(earlierKey))

        reading = CompletableDeferred()
        layout(message("a"))
        settle()
        account = DynamicUiAccount(core, "group", "other", "workspace")
        reading!!.complete(Unit)
        settle()
        assertTrue(row(layout(message("a")).single()).summaryShown)
        assertNull(store.entry(earlierKey))
    }

    @Test
    fun `inline request and openUrl events stage for DynamicUiSheet handoff`() {
        store.stageInlineEvent("t1", DynamicUiEvent.Request("Deploy now"))
        assertEquals(DynamicUiEvent.Request("Deploy now"), store.consumeInlineEvent("t1"))
        assertNull(store.consumeInlineEvent("t1"))
    }

    @Test
    fun `dual same-bind sibling Inputs, each-loop Inputs, and cross-branch hint and onChange refresh do not crash`() {
        // 1) Two sibling Inputs bound to the same key + an each loop with 2 Inputs
        val dualJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Dual inputs")
            .put("consts", JSONArray().put(JSONArray().put("x").put("y")).put("Hint A").put("Hint B").put(1))
            .put("data", JSONObject())
            .put(
                "state",
                JSONObject()
                    .put("q", JSONObject().put("type", "string").put("init", "").put("persist", true))
                    .put("branch", JSONObject().put("type", "boolean").put("init", false).put("persist", true))
                    .put("hits", JSONObject().put("type", "number").put("init", 0).put("persist", true))
            )
            .put(
                "exprs",
                JSONArray()
                    .put(JSONArray().put("const").put(0))
                    .put(JSONArray().put("if").put(JSONArray().put("state").put("branch")).put(JSONArray().put("const").put(2)).put(JSONArray().put("const").put(1)))
                    .put(JSONArray().put("const").put(3))
            )
            .put("handlers", JSONArray().put(JSONArray().put(JSONArray().put("inc").put("hits").put(2))))
            .put(
                "nodes",
                JSONArray()
                    .put(
                        JSONObject().put("type", "Stack")
                            .put("children", JSONArray().put(1).put(2))
                            .put("each", JSONObject().put("listExpr", 0).put("templateNode", 3))
                    )
                    .put(JSONObject().put("type", "Input").put("props", JSONObject().put("bind", "q").put("placeholder", JSONObject().put("\$expr", 1))).put("onChange", 0))
                    .put(JSONObject().put("type", "Input").put("props", JSONObject().put("bind", "q").put("placeholder", "Mirror")))
                    .put(JSONObject().put("type", "Input").put("props", JSONObject().put("bind", "q").put("placeholder", "Item")))
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(dualJson) as CirContract.ValidationResult.Ok).payload
        val card = CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = 0L, dark = false) }
        val edits = findAllEditTexts(card)
        assertEquals("2 sibling + 2 each Inputs must all mount without IllegalStateException", 4, edits.size)
        assertEquals("Hint A", edits[0].hint.toString())

        // Typing in first Input syncs sibling Input and fires onChange
        edits[0].setText("hello")
        assertEquals(CirValue.Str("hello"), card.currentState()["q"])
        assertEquals(CirValue.Num(1.0), card.currentState()["hits"])
        val afterEdits = findAllEditTexts(card)
        assertEquals("hello", afterEdits[1].text.toString())

        // Rebinding with branch=true refreshes hint on reused EditText instance
        val nextState = card.currentState().toMutableMap().apply { put("branch", CirValue.Bool(true)) }
        card.bind(cir, CirSize.CHAT, state = nextState, nowMs = 0L, dark = false)
        val reboundEdits = findAllEditTexts(card)
        assertSame(edits[0], reboundEdits[0])
        assertEquals("Hint B", reboundEdits[0].hint.toString())
    }

    @Test
    fun `Clock and Text depending on env_now update in place on tick without tearing down EditText`() {
        val t0 = 1_798_500_000_000L
        val clockJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Clock + env.now Text")
            .put("clock", "1s")
            .put("consts", JSONArray().put(t0).put("Now: "))
            .put("data", JSONObject())
            .put("state", JSONObject().put("note", JSONObject().put("type", "string").put("init", "hi").put("persist", true)))
            .put(
                "exprs",
                JSONArray()
                    .put(JSONArray().put("env").put("now"))
                    .put(JSONArray().put("concat").put(JSONArray().put("const").put(1)).put(JSONArray().put("relTime").put(JSONArray().put("const").put(0))))
            )
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray()
                    .put(JSONObject().put("type", "Stack").put("children", JSONArray().put(1).put(2).put(3)))
                    .put(JSONObject().put("type", "Clock").put("props", JSONObject().put("time", JSONObject().put("\$expr", 0)).put("tz", "UTC")))
                    .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", JSONObject().put("\$expr", 1))))
                    .put(JSONObject().put("type", "Input").put("props", JSONObject().put("bind", "note")))
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(clockJson) as CirContract.ValidationResult.Ok).payload
        val card = CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = t0, dark = false) }
        val editBefore = findEditText(card)!!
        val initialClock = findTextViewMatching(card) { it.matches(Regex("\\d{2}:\\d{2}:\\d{2}")) }!!.text.toString()
        val initialRel = findTextViewMatching(card) { it.startsWith("Now: ") }!!.text.toString()

        // Advance clock by 2 minutes in place
        card.tickClockInPlace(t0 + 125_000L)
        assertSame("Clock tick must NOT tear down active EditText", editBefore, findEditText(card))
        val updatedClock = findTextViewMatching(card) { it.matches(Regex("\\d{2}:\\d{2}:\\d{2}")) }!!.text.toString()
        val updatedRel = findTextViewMatching(card) { it.startsWith("Now: ") }!!.text.toString()
        assertTrue("Clock with env.now expr must update in place", updatedClock != initialClock)
        assertTrue("Text with relTime must update in place ($initialRel -> $updatedRel)", updatedRel != initialRel)
    }

    @Test
    fun `Clock and Text referencing env_now via ref expr update in place on tick without rebuilding EditText`() {
        val t0 = 1_798_500_000_000L
        val refClockJson = JSONObject()
            .put("version", CirContract.VERSION)
            .put("format", CirContract.FORMAT)
            .put("summary", "Ref env.now")
            .put("clock", "1s")
            .put("consts", JSONArray().put("TS="))
            .put("data", JSONObject())
            .put("state", JSONObject().put("note", JSONObject().put("type", "string").put("init", "keep").put("persist", true)))
            .put(
                "exprs",
                JSONArray()
                    .put(JSONArray().put("env").put("now"))
                    .put(JSONArray().put("ref").put(0))
                    .put(JSONArray().put("concat").put(JSONArray().put("const").put(0)).put(JSONArray().put("ref").put(1)))
            )
            .put("handlers", JSONArray())
            .put(
                "nodes",
                JSONArray()
                    .put(JSONObject().put("type", "Stack").put("children", JSONArray().put(1).put(2).put(3)))
                    .put(JSONObject().put("type", "Clock").put("props", JSONObject().put("time", JSONObject().put("\$expr", 1)).put("tz", "UTC")))
                    .put(JSONObject().put("type", "Text").put("props", JSONObject().put("text", JSONObject().put("\$expr", 2))))
                    .put(JSONObject().put("type", "Input").put("props", JSONObject().put("bind", "note")))
            )
            .put("root", 0)
        val cir = (CirContract.validateAndParse(refClockJson) as CirContract.ValidationResult.Ok).payload
        val card = CirCardView(activity).apply { bind(cir, CirSize.CHAT, nowMs = t0, dark = false) }
        val editBefore = findEditText(card)!!
        val clockBefore = findTextViewMatching(card) { it.matches(Regex("\\d{2}:\\d{2}:\\d{2}")) }!!.text.toString()
        val textBefore = findTextViewMatching(card) { it.startsWith("TS=") }!!.text.toString()

        card.tickClockInPlace(t0 + 5_000L)
        assertSame("Clock tick via ref must preserve EditText instance", editBefore, findEditText(card))
        val clockAfter = findTextViewMatching(card) { it.matches(Regex("\\d{2}:\\d{2}:\\d{2}")) }!!.text.toString()
        val textAfter = findTextViewMatching(card) { it.startsWith("TS=") }!!.text.toString()
        assertTrue("Clock referencing [ref,0] must update in place", clockAfter != clockBefore)
        assertTrue("Text referencing [ref,1] must update in place", textAfter != textBefore)
    }

    @Test
    fun `failed write A does not block newer write B and closing sheet releases error callback`() {
        val gateA = CompletableDeferred<Unit>()
        var callNum = 0
        val savedTexts = mutableListOf<String>()
        val flakyCore = object : CoreApi {
            override suspend fun call(method: String, params: JSONObject): Any? {
                if (method == "dynamicUiState.save") {
                    val idx = ++callNum
                    if (idx == 1) {
                        gateA.await()
                        throw RuntimeException("transient network error")
                    }
                    savedTexts.add(params.getString("text"))
                }
                return null
            }

            override fun <T> subscribe(request: JSONObject, decode: (Any?) -> T): Flow<TopicValue<T>> = flow {}
        }
        val flakyStore = DynamicUiInlineStore(
            account = { DynamicUiAccount(flakyCore, "g", "acc", "ws") },
            scope = scope,
        )
        val cir = (CirContract.validateAndParse(cirCounterPayload()) as CirContract.ValidationResult.Ok).payload
        val stateKey = "key-fail-then-newer"
        val errorsA = mutableListOf<String?>()
        val errorsB = mutableListOf<String?>()

        // Enqueue write A (blocks on gateA), then enqueue newer write B
        flakyStore.saveState(activity, stateKey, cir, mapOf("count" to CirValue.Num(1.0))) { errorsA.add(it) }
        flakyStore.saveState(activity, stateKey, cir, mapOf("count" to CirValue.Num(2.0))) { errorsB.add(it) }
        // Fail write A -> B must automatically flush and succeed, and stale errorsA must NOT fire
        gateA.complete(Unit)
        settle()
        assertEquals(listOf("""{"count":2}"""), savedTexts)
        assertTrue("Stale error callback A must not fire when superseded by B", errorsA.isEmpty())
        assertTrue("Write B succeeded so errorsB must be empty", errorsB.isEmpty())

        // Sheet close releases error callback even if a subsequent write fails
        val gateC = CompletableDeferred<Unit>()
        val failingCore = object : CoreApi {
            override suspend fun call(method: String, params: JSONObject): Any? {
                gateC.await()
                throw RuntimeException("offline")
            }
            override fun <T> subscribe(request: JSONObject, decode: (Any?) -> T): Flow<TopicValue<T>> = flow {}
        }
        val store2 = DynamicUiInlineStore({ DynamicUiAccount(failingCore, "g", "acc", "ws") }, scope)
        var sheetErrorFired = false
        store2.saveState(activity, "key-close", cir, mapOf("count" to CirValue.Num(3.0))) { sheetErrorFired = true }
        store2.clearSaveErrorCallback("key-close")
        gateC.complete(Unit)
        settle()
        assertFalse("Cleared error callback must not fire after Sheet closes", sheetErrorFired)
    }

    @Test
    fun `CirMediaLoader cancels blocked response body read immediately when coroutine is cancelled`() = runBlocking {
        val streamEntered = CompletableDeferred<Unit>()
        val streamClosed = CompletableDeferred<Unit>()
        val cancelCalled = java.util.concurrent.atomic.AtomicBoolean(false)
        val blockingStream = object : java.io.InputStream() {
            private val lock = Object()
            @Volatile private var closed = false
            override fun read(): Int {
                streamEntered.complete(Unit)
                synchronized(lock) {
                    while (!closed) lock.wait()
                }
                throw java.io.IOException("stream cancelled")
            }
            override fun close() {
                closed = true
                synchronized(lock) { lock.notifyAll() }
                streamClosed.complete(Unit)
            }
        }
        val req = okhttp3.Request.Builder().url("https://example.com/slow.png").build()
        val resp = okhttp3.Response.Builder()
            .request(req)
            .protocol(okhttp3.Protocol.HTTP_1_1)
            .code(200)
            .message("OK")
            .body(okhttp3.ResponseBody.create(null, -1L, blockingStream.source().buffer()))
            .build()
        val fakeCall = object : okhttp3.Call {
            override fun request() = req
            override fun execute(): okhttp3.Response = resp
            override fun enqueue(responseCallback: okhttp3.Callback) {
                Thread { responseCallback.onResponse(this, resp) }.start()
            }
            override fun cancel() { cancelCalled.set(true) }
            override fun isExecuted() = true
            override fun isCanceled() = cancelCalled.get()
            override fun timeout() = okio.Timeout.NONE
            override fun clone() = this
        }

        val job = kotlinx.coroutines.CoroutineScope(Dispatchers.IO).launch {
            CirMediaLoader.awaitCallAndReadBody(fakeCall, 1024)
        }
        streamEntered.await()
        job.cancel()
        streamClosed.await()
        assertTrue("call.cancel() must be invoked during body read cancellation", cancelCalled.get())
    }

    private fun findAllEditTexts(root: View): List<EditText> {
        val out = ArrayList<EditText>()
        fun walk(v: View) {
            if (v is EditText) out.add(v)
            if (v is ViewGroup) for (i in 0 until v.childCount) walk(v.getChildAt(i))
        }
        walk(root)
        return out
    }

    private fun findTextViewMatching(root: View, predicate: (String) -> Boolean): TextView? {
        if (root is TextView && predicate(root.text?.toString().orEmpty())) return root
        if (root is ViewGroup) {
            for (i in 0 until root.childCount) findTextViewMatching(root.getChildAt(i), predicate)?.let { return it }
        }
        return null
    }

    private fun findTextView(root: View, text: String): TextView? {
        if (root is TextView && root.text?.toString() == text) return root
        if (root is ViewGroup) {
            for (i in 0 until root.childCount) findTextView(root.getChildAt(i), text)?.let { return it }
        }
        return null
    }

    private fun findEditText(root: View): EditText? {
        if (root is EditText) return root
        if (root is ViewGroup) {
            for (i in 0 until root.childCount) findEditText(root.getChildAt(i))?.let { return it }
        }
        return null
    }

    private fun findSeekBar(root: View): SeekBar? {
        if (root is SeekBar) return root
        if (root is ViewGroup) {
            for (i in 0 until root.childCount) findSeekBar(root.getChildAt(i))?.let { return it }
        }
        return null
    }

    private inline fun <reified T : View> findViewOfType(root: View): T? {
        val queue = ArrayDeque<View>()
        queue.add(root)
        while (queue.isNotEmpty()) {
            val cur = queue.removeFirst()
            if (cur is T) return cur
            if (cur is ViewGroup) {
                for (i in 0 until cur.childCount) queue.add(cur.getChildAt(i))
            }
        }
        return null
    }

    private fun cirCounterPayload(): JSONObject = JSONObject()
        .put("version", CirContract.VERSION)
        .put("format", CirContract.FORMAT)
        .put("summary", "Counter")
        .put("consts", JSONArray().put(1))
        .put("data", JSONObject())
        .put("state", JSONObject().put("count", JSONObject().put("type", "number").put("init", 0).put("persist", true)))
        .put("exprs", JSONArray().put(JSONArray().put("const").put(0)))
        .put("handlers", JSONArray().put(JSONArray().put(JSONArray().put("inc").put("count").put(0))))
        .put(
            "nodes",
            JSONArray()
                .put(
                    JSONObject().put("type", "Surface")
                        .put("props", JSONObject().put("title", "Counter"))
                        .put("children", JSONArray().put(1))
                )
                .put(
                    JSONObject().put("type", "Button")
                        .put("props", JSONObject().put("label", "Increment").put("variant", "primary"))
                        .put("onPress", 0)
                )
        )
        .put("root", 0)
}
