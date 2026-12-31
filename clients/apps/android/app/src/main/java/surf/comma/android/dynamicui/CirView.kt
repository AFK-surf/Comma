package surf.comma.android.dynamicui

import android.content.Context
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.RectF
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.os.Handler
import android.os.Looper
import android.text.SpannableStringBuilder
import android.text.Spanned
import android.text.TextPaint
import android.text.TextUtils
import android.text.style.StyleSpan
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.SeekBar
import android.widget.TextView
import androidx.core.widget.doAfterTextChanged
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.routines.ProviderMarks
import surf.comma.android.scroll.widget.ScrollContainer
import surf.comma.android.ui.AppearanceStore
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography.Level
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import kotlin.math.ceil
import kotlin.math.floor
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/** Host callbacks invoked when a CIR interactive control fires a handler op or changes local layout. */
data class CirCallbacks(
    val onStateChanged: (Map<String, CirValue>) -> Unit = {},
    val onCopy: (String) -> Unit = {},
    val onRequest: (String) -> Unit = {},
    val onOpenUrl: (String) -> Unit = {},
    val onExpand: () -> Unit = {},
    val onRefresh: (() -> Unit)? = null,
    val onLayoutChanged: () -> Unit = {},
)

/** Local ephemeral UI state (un-bound Tabs, Collapse, Table/List pagination) retained per card key. */
internal class CirLocalUiState {
    val tabs = HashMap<String, String>()
    val collapse = HashMap<String, Boolean>()
    val pages = HashMap<String, Int>()
    fun clear() {
        tabs.clear()
        collapse.clear()
        pages.clear()
    }
}

/**
 * Native Kotlin inline `CIR v1` renderer. Renders validated [CirPayload] directly into
 * Comma Android views and Canvas primitives without any hidden WebView or static bitmap queue.
 */
class CirCardView(context: Context) : FrameLayout(context) {
    private var payload: CirPayload? = null
    private var size: CirSize = CirSize.CHAT
    private var state: Map<String, CirValue> = emptyMap()
    private var darkOverride: Boolean? = null
    private var nowMs: Long = 0L
    private var enableMediaLoading: Boolean = true
    private var accountId: String? = null
    private var callbacks: CirCallbacks = CirCallbacks()
    private var localState: CirLocalUiState = CirLocalUiState()
    private var mediaScope: CoroutineScope? = null
    private class InputBinding(var bindKey: String?, var onChange: Int?, var env: CirVm.Env)

    private val mediaJobs = ArrayList<Job>()
    private val clockHandler = Handler(Looper.getMainLooper())
    private var clockTickRunnable: Runnable? = null
    private val clockUpdaters = ArrayList<() -> Unit>()
    private val liveInputs = HashMap<String, Pair<EditText, InputBinding>>()
    private var updatingInputProgrammatically = false
    private var lastBuiltRoomPx: Int = 0
    private var hasLeadRail: Boolean = false
    private var hasResponsiveRoom: Boolean = false

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val mode = MeasureSpec.getMode(widthMeasureSpec)
        val specW = MeasureSpec.getSize(widthMeasureSpec)
        val specAvail = specW - paddingLeft - paddingRight
        if (payload != null && (hasLeadRail || hasResponsiveRoom || size.isTile) && specAvail > 0) {
            val targetRoom = targetRoomForWidthPx(specAvail)
            val shouldRebuild = when (mode) {
                MeasureSpec.EXACTLY, MeasureSpec.AT_MOST -> targetRoom != lastBuiltRoomPx
                else -> false
            }
            if (shouldRebuild) {
                rebuild(roomOverridePx = targetRoom)
            }
        }
        super.onMeasure(widthMeasureSpec, heightMeasureSpec)
    }

    override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
        super.onSizeChanged(w, h, oldw, oldh)
        val avail = w - paddingLeft - paddingRight
        if (payload != null && (hasLeadRail || hasResponsiveRoom || size.isTile) && avail > 0) {
            val targetRoom = targetRoomForWidthPx(avail)
            if (targetRoom != lastBuiltRoomPx) {
                post {
                    val curAvail = width - paddingLeft - paddingRight
                    if (payload != null && isAttachedToWindow && curAvail > 0) {
                        val curTarget = targetRoomForWidthPx(curAvail)
                        if (curTarget != lastBuiltRoomPx) rebuild(roomOverridePx = curTarget)
                    }
                }
            }
        }
    }

    private fun targetRoomForWidthPx(availPx: Int): Int {
        if (!size.isTile) return availPx
        val tileDp = when (size) {
            CirSize.SMALL -> CirTheme.SMALL_TILE_DP
            CirSize.MEDIUM -> CirTheme.MEDIUM_TILE_W_DP
            else -> CirTheme.LARGE_TILE_DP
        }
        val defaultTilePx = (tileDp * resources.displayMetrics.density).roundToInt()
        return min(defaultTilePx, availPx)
    }

    init {
        clipChildren = true
        clipToPadding = true
    }

    internal fun bind(
        payload: CirPayload,
        size: CirSize = CirSize.CHAT,
        state: Map<String, CirValue> = CirVm.initState(payload),
        nowMs: Long = 0L,
        dark: Boolean? = null,
        callbacks: CirCallbacks = CirCallbacks(),
        localState: CirLocalUiState? = null,
        enableMediaLoading: Boolean = true,
        accountId: String? = null,
    ) {
        val payloadChanged = this.payload != payload
        val localChanged = localState != null && this.localState !== localState
        val unchanged = !payloadChanged &&
            !localChanged &&
            this.size == size &&
            this.state == state &&
            this.darkOverride == dark &&
            this.enableMediaLoading == enableMediaLoading &&
            this.accountId == accountId &&
            (payload.clock == "none" || this.nowMs == nowMs) &&
            childCount > 0
        this.payload = payload
        this.size = size
        this.state = state
        this.nowMs = nowMs
        this.darkOverride = dark
        this.enableMediaLoading = enableMediaLoading
        this.accountId = accountId
        this.callbacks = callbacks
        if (localState != null) {
            this.localState = localState
        } else if (payloadChanged) {
            this.localState.clear()
        }
        if (payloadChanged) liveInputs.clear()
        if (unchanged) return
        rebuild()
        scheduleClockIfNeeded()
    }

    fun currentState(): Map<String, CirValue> = state

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        val avail = width - paddingLeft - paddingRight
        val targetRoom = if (avail > 0) targetRoomForWidthPx(avail) else 0
        val needsRoomRebuild = payload != null && (hasLeadRail || hasResponsiveRoom || size.isTile) && targetRoom > 0 && targetRoom != lastBuiltRoomPx
        if (mediaScope == null) {
            mediaScope = CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate)
            if (payload != null && (enableMediaLoading || needsRoomRebuild)) {
                rebuild(roomOverridePx = if (needsRoomRebuild) targetRoom else 0)
            }
        } else if (needsRoomRebuild) {
            rebuild(roomOverridePx = targetRoom)
        }
        scheduleClockIfNeeded()
    }

    override fun onDetachedFromWindow() {
        stopClock()
        cancelMedia()
        mediaScope?.cancel()
        mediaScope = null
        super.onDetachedFromWindow()
    }

    private fun cancelMedia() {
        mediaJobs.forEach { it.cancel() }
        mediaJobs.clear()
    }

    private fun activeScope(): CoroutineScope =
        mediaScope ?: CoroutineScope(SupervisorJob() + Dispatchers.Main.immediate).also { mediaScope = it }

    private fun stopClock() {
        clockTickRunnable?.let(clockHandler::removeCallbacks)
        clockTickRunnable = null
    }

    /** Advances clock time and refreshes `env.now`-dependent Clock/Text views in place without rebuilding. */
    internal fun tickClockInPlace(newNowMs: Long) {
        nowMs = newNowMs
        clockUpdaters.forEach { it() }
    }

    private fun scheduleClockIfNeeded() {
        stopClock()
        val p = payload ?: return
        if (!isAttachedToWindow || !enableMediaLoading) return
        val stepMs = when (p.clock) {
            "1s" -> 1_000L
            "1m" -> 60_000L
            else -> return
        }
        val tick = object : Runnable {
            override fun run() {
                if (!isAttachedToWindow) return
                // Update Clock and env.now-dependent TextViews in place without tearing down Input/Slider controls.
                tickClockInPlace(System.currentTimeMillis())
                clockHandler.postDelayed(this, stepMs)
            }
        }
        clockTickRunnable = tick
        clockHandler.postDelayed(tick, stepMs)
    }

    private fun rebuild(roomOverridePx: Int = 0) {
        cancelMedia()
        clockUpdaters.clear()
        val focusedEdit = findFocus() as? EditText
        val focusedKey = focusedEdit?.tag as? String
        val selStart = focusedEdit?.selectionStart ?: -1
        val selEnd = focusedEdit?.selectionEnd ?: -1
        removeAllViews()
        val p = payload ?: return
        hasLeadRail = false
        hasResponsiveRoom = false
        val dark = darkOverride ?: AppearanceStore.isNight(context)
        val theme = CirTheme(context, dark)
        val defaultRoom = defaultScopeRoomPx(theme, size)
        val effectiveRoom = if (roomOverridePx > 0) {
            if (size.isTile) min(defaultRoom, roomOverridePx) else roomOverridePx
        } else {
            defaultRoom
        }
        lastBuiltRoomPx = effectiveRoom
        val env = CirVm.Env(size = size, nowMs = nowMs, state = state)
        val ctx = RenderCtx(p, theme, env)
        ctx.scopeRoomPx = effectiveRoom
        val rootNode = p.nodes.getOrNull(p.root)
        if (rootNode != null && rootNode.type != "Surface") {
            ctx.scopeLeadWidthPx = computeScopeLeadWidthPx(ctx, rootNode, "r", env, ctx.scopeRoomPx, includeSelf = true)
        }
        val rootView = renderNode(ctx, p.root, env, 0, "r")
        if (rootView != null) {
            val lp = when (size) {
                CirSize.SMALL -> LayoutParams(
                    min(theme.dp(CirTheme.SMALL_TILE_DP), effectiveRoom),
                    theme.dp(CirTheme.SMALL_TILE_DP)
                )
                CirSize.MEDIUM -> LayoutParams(
                    min(theme.dp(CirTheme.MEDIUM_TILE_W_DP), effectiveRoom),
                    theme.dp(CirTheme.MEDIUM_TILE_H_DP)
                )
                CirSize.LARGE -> LayoutParams(
                    min(theme.dp(CirTheme.LARGE_TILE_DP), effectiveRoom),
                    theme.dp(CirTheme.LARGE_TILE_DP)
                )
                CirSize.CHAT, CirSize.EXPANDED -> LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT)
            }
            addView(rootView, lp)
            if (focusedKey != null) {
                liveInputs[focusedKey]?.first?.takeIf { it.parent != null }?.let { et ->
                    et.requestFocus()
                    val len = et.text?.length ?: 0
                    if (selStart >= 0 && selEnd >= 0) {
                        et.setSelection(selStart.coerceIn(0, len), selEnd.coerceIn(0, len))
                    }
                }
            }
        }
    }

    private fun invokeHandler(handlerIdx: Int?, env: CirVm.Env) {
        val p = payload ?: return
        if (handlerIdx == null) return
        val outcome = CirVm.runHandler(p, handlerIdx, env.copy(state = state))
        if (outcome.exhausted) return
        if (outcome.stateChanged) {
            state = outcome.nextState
            callbacks.onStateChanged(state)
            rebuild()
        }
        outcome.copied?.let(callbacks.onCopy)
        outcome.request?.let(callbacks.onRequest)
        outcome.openUrl?.let(callbacks.onOpenUrl)
        if (outcome.expand) callbacks.onExpand()
        if (outcome.refresh) callbacks.onRefresh?.invoke()
    }

    /**
     * Unified single-commit path for all bound controls (`Toggle`, `Tabs`, `Collapse`,
     * `Segmented`, `Stepper`, `Slider`, `Input`): writes `bindKey` first, then executes
     * `onChangeHandler` with the updated state + `eventValue`, emitting one state change.
     */
    private fun commitBoundControl(
        bindKey: String?,
        newValue: CirValue,
        onChangeHandler: Int?,
        env: CirVm.Env,
        rebuildUi: Boolean = true,
    ) {
        val p = payload ?: return
        var working = state
        var changed = false
        if (bindKey != null && CirContract.isValidStateKey(bindKey)) {
            if (working[bindKey]?.let { CirVm.deepEqual(it, newValue) } != true) {
                val candidate = LinkedHashMap(working).apply { put(bindKey, newValue) }
                if (!CirContract.isStateWithinBudget(candidate)) return
                working = candidate
                changed = true
            }
        }
        var outcome: CirVm.HandlerOutcome? = null
        if (onChangeHandler != null) {
            val res = CirVm.runHandler(p, onChangeHandler, env.copy(state = working, eventValue = newValue))
            if (!res.exhausted) {
                outcome = res
                if (res.stateChanged) {
                    working = res.nextState
                    changed = true
                }
            }
        }
        if (changed) {
            state = working
            callbacks.onStateChanged(state)
            if (rebuildUi) rebuild()
        }
        outcome?.copied?.let(callbacks.onCopy)
        outcome?.request?.let(callbacks.onRequest)
        outcome?.openUrl?.let(callbacks.onOpenUrl)
        if (outcome?.expand == true) callbacks.onExpand()
        if (outcome?.refresh == true) callbacks.onRefresh?.invoke()
    }

    private fun isPureExpandHandler(p: CirPayload, handlerIdx: Int?): Boolean {
        if (handlerIdx == null) return false
        val ops = p.handlers.getOrNull(handlerIdx) ?: return false
        return ops.isNotEmpty() && ops.all { it.opt(0) == "expand" }
    }

    private fun isPureRefreshHandler(p: CirPayload, handlerIdx: Int?): Boolean {
        if (handlerIdx == null) return false
        val ops = p.handlers.getOrNull(handlerIdx) ?: return false
        return ops.isNotEmpty() && ops.all { it.opt(0) == "refresh" }
    }

    private class RenderCtx(
        val payload: CirPayload,
        val theme: CirTheme,
        val rootEnv: CirVm.Env,
    ) {
        var renderedNodes = 0
        var compact = rootEnv.size.isTile
        var inMultiColRow = false
        var scopeRoomPx: Int = 0
        var scopeLeadWidthPx: Int? = null
        var metricSharedSp: Float? = null
        var metricHideUnit: Boolean = false
        val leadWidthCache = HashMap<String, Int>()
        var leadPaint: TextPaint? = null
        val metricWidthCache = HashMap<String, Int>()
        val metricPaintCache = HashMap<Int, TextPaint>()
        var metricBasePaint: TextPaint? = null
        var metricUnitPaint: TextPaint? = null
        var titleLineHeightPx: Int = 0

        fun canRender(): Boolean = ++renderedNodes <= CirContract.MAX_RENDERED_NODES

        fun evalProp(raw: Any?, env: CirVm.Env): CirValue {
            if (raw == null || raw === JSONObject.NULL) return CirValue.Null
            if (raw is JSONObject && raw.has("\$expr")) {
                return CirVm.evalExpr(payload, raw.opt("\$expr"), env).value
            }
            return CirJson.decodeValue(raw)
        }

        fun str(props: JSONObject, key: String, env: CirVm.Env): String? {
            if (!props.has(key) || props.isNull(key)) return null
            val v = evalProp(props.opt(key), env)
            return if (v is CirValue.Null) null else CirVm.toStr(v)
        }

        fun num(props: JSONObject, key: String, env: CirVm.Env): Double? {
            if (!props.has(key) || props.isNull(key)) return null
            val v = evalProp(props.opt(key), env)
            return if (v is CirValue.Null) null else CirVm.toNum(v)
        }

        fun bool(props: JSONObject, key: String, env: CirVm.Env, default: Boolean = false): Boolean {
            if (!props.has(key) || props.isNull(key)) return default
            return CirVm.toBool(evalProp(props.opt(key), env))
        }

        fun numList(raw: Any?, env: CirVm.Env): List<Double> {
            // Check JSONArray before evalProp so per-element `{"$expr": id}` refs are evaluated instead of decoded as Obj.
            if (raw is JSONArray) {
                val lim = min(raw.length(), CirContract.MAX_LIST_ITEMS)
                return List(lim) { CirVm.toNum(evalProp(raw.opt(it), env)) }
            }
            val evaluated = evalProp(raw, env)
            if (evaluated is CirValue.Arr) {
                return evaluated.items.take(CirContract.MAX_LIST_ITEMS).map(CirVm::toNum)
            }
            return emptyList()
        }

        fun strList(raw: Any?, env: CirVm.Env): List<String> {
            if (raw is JSONArray) {
                val lim = min(raw.length(), CirContract.MAX_LIST_ITEMS)
                return List(lim) { CirVm.toStr(evalProp(raw.opt(it), env)) }
            }
            val evaluated = evalProp(raw, env)
            if (evaluated is CirValue.Arr) {
                return evaluated.items.take(CirContract.MAX_LIST_ITEMS).map(CirVm::toStr)
            }
            return emptyList()
        }
    }

    private fun renderNode(ctx: RenderCtx, nodeIdx: Int, env: CirVm.Env, depth: Int, path: String): View? {
        if (depth > CirContract.MAX_DEPTH || !ctx.canRender()) return null
        val node = ctx.payload.nodes.getOrNull(nodeIdx) ?: return null
        if (node.whenExpr != null) {
            val res = CirVm.evalExpr(ctx.payload, node.whenExpr, env)
            if (res.exhausted || !CirVm.toBool(res.value)) return null
        }
        return when (node.type) {
            "Surface" -> renderSurface(ctx, node, env, depth, path)
            "Inset" -> renderInset(ctx, node, env, depth, path)
            "Stack" -> renderStack(ctx, node, env, depth, path)
            "Row" -> renderRow(ctx, node, env, depth, path)
            "Grid" -> renderGrid(ctx, node, env, depth, path)
            "Divider" -> renderDivider(ctx)
            "Match" -> renderMatch(ctx, node, env, depth, path)
            "Text" -> renderText(ctx, node, env)
            "Metric" -> renderMetric(ctx, node, env)
            "Badge" -> renderBadge(ctx, node, env)
            "Progress" -> renderProgress(ctx, node, env)
            "Gauge" -> renderGauge(ctx, node, env)
            "Kv" -> renderKv(ctx, node, env)
            "Table" -> renderTable(ctx, node, path, env)
            "List" -> renderList(ctx, node, path, env)
            "Item" -> renderStandaloneItem(ctx, node, env)
            "Chart" -> renderChart(ctx, node, env)
            "RangeBar" -> renderRangeBar(ctx, node, env)
            "Clock" -> renderClock(ctx, node, env)
            "Svg" -> renderSvg(ctx, node)
            "Media" -> renderMedia(ctx, node, env)
            "LinkCard" -> renderLinkCard(ctx, node, env)
            "Diff" -> renderDiff(ctx, node, env, depth, path)
            "Tabs" -> renderTabs(ctx, node, path, env, depth)
            "Collapse" -> renderCollapse(ctx, node, path, env, depth)
            "Button" -> renderButton(ctx, node, env)
            "Toggle" -> renderToggle(ctx, node, env)
            "Segmented" -> renderSegmented(ctx, node, env)
            "Stepper" -> renderStepper(ctx, node, env)
            "Slider" -> renderSlider(ctx, node, env)
            "Input" -> renderInput(ctx, nodeIdx, node, path, env)
            else -> null
        }
    }

    private fun gapPx(theme: CirTheme, raw: String?, defaultDp: Float): Int = when (raw) {
        "none" -> 0
        "xs" -> theme.dp(4f)
        "sm" -> theme.dp(6f)
        "md" -> theme.dp(10f)
        "lg" -> theme.dp(14f)
        "xl" -> theme.dp(18f)
        else -> theme.dp(defaultDp)
    }

    private fun renderSurface(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): View {
        val t = ctx.theme
        val p = node.props
        val prevCompact = ctx.compact
        val density = p.optString("density")
        if (density == "compact") ctx.compact = true
        else if (density == "comfortable") ctx.compact = false

        val padDp = when (env.size) {
            CirSize.SMALL -> 12f
            CirSize.MEDIUM -> 14f
            CirSize.LARGE, CirSize.CHAT, CirSize.EXPANDED -> 16f
        }
        val padPx = t.dp(padDp)
        val cornerDp = if (env.size.isTile) 22f else 20f
        val root = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = t.roundedBg(t.cardBg, cornerDp, t.borderPrimary, 0.75f)
            setPadding(padPx, padPx, padPx, padPx)
            clipChildren = true
            clipToPadding = true
        }

        val title = ctx.str(p, "title", env) ?: ctx.payload.title
        val subtitle = ctx.str(p, "subtitle", env)
        val icon = ctx.str(p, "icon", env) ?: ctx.payload.icon
        val source = ctx.str(p, "source", env) ?: ctx.payload.source
        val meta = ctx.str(p, "meta", env)
        val status = ctx.str(p, "status", env)
        val rawBadge = ctx.str(p, "badge", env)
        val tone = ctx.str(p, "tone", env)
        val people = resolvePeople(ctx, p.optJSONArray("people"), env)

        val showStatus = !status.isNullOrBlank() && !CirTheme.isRedundantStatusMark(icon, status)
        val showBadge = !rawBadge.isNullOrBlank() && !CirTheme.isRedundantStatusBadge(rawBadge, icon, status)
        val showSource = !source.isNullOrBlank() && !CirTheme.isRedundantBrandSource(icon, source)

        val hasHeader = !title.isNullOrBlank() || !subtitle.isNullOrBlank() || !icon.isNullOrBlank() ||
            showStatus || showBadge || people.isNotEmpty() || !meta.isNullOrBlank()

        if (hasHeader) {
            val headRow = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            if (!icon.isNullOrBlank()) {
                val iconView = buildAppIcon(t, icon, if (env.size == CirSize.SMALL) 18f else 20f, tone)
                headRow.addView(iconView, LinearLayout.LayoutParams(iconView.layoutParams.width, iconView.layoutParams.height).apply {
                    marginEnd = t.dp(8f)
                })
            }
            val titleCol = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
            if (!title.isNullOrBlank()) {
                titleCol.addView(TextView(context).apply {
                    text = title
                    t.applyType(this, if (env.size == CirSize.SMALL) Level.SMALL else Level.REGULAR, DesignFonts.semibold)
                    setTextColor(t.textPrimary)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                })
            }
            val subText = subtitle ?: if (showSource) source else null
            if (!subText.isNullOrBlank()) {
                titleCol.addView(TextView(context).apply {
                    text = subText
                    t.applyType(this, Level.MINI, DesignFonts.regular)
                    setTextColor(t.textTertiary)
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                })
            }
            headRow.addView(titleCol, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))

            if (people.isNotEmpty() || !meta.isNullOrBlank() || showBadge || showStatus) {
                val endRow = LinearLayout(context).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                }
                if (people.isNotEmpty()) {
                    endRow.addView(buildFaces(t, people))
                }
                if (!meta.isNullOrBlank()) {
                    endRow.addView(TextView(context).apply {
                        text = meta
                        t.applyType(this, Level.MINI, DesignFonts.regular, tabular = true)
                        setTextColor(t.textTertiary)
                        maxLines = 1
                    }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                        if (endRow.childCount > 0) marginStart = t.dp(6f)
                    })
                }
                if (showBadge) {
                    endRow.addView(buildBadgePill(t, rawBadge!!, tone ?: statusTone(status), if (showStatus) status else null),
                        LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                            if (endRow.childCount > 0) marginStart = t.dp(6f)
                        })
                } else if (showStatus) {
                    endRow.addView(CirStatusGlyphView(context, t, status!!),
                        LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                            if (endRow.childCount > 0) marginStart = t.dp(6f)
                        })
                }
                headRow.addView(endRow, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                    marginStart = t.dp(8f)
                })
            }
            root.addView(headRow, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = t.dp(if (env.size == CirSize.SMALL) 8f else 10f)
            })
        }

        val bodyGap = t.dp(if (ctx.compact) 8f else 10f)
        val prevRoom = ctx.scopeRoomPx
        val prevLead = ctx.scopeLeadWidthPx
        val prevMetricSp = ctx.metricSharedSp
        val prevMetricHideUnit = ctx.metricHideUnit
        val outerRoom = if (prevRoom > 0) prevRoom else defaultScopeRoomPx(t, env.size)
        val surfaceRoom = max(1, outerRoom - padPx * 2)
        ctx.scopeRoomPx = surfaceRoom
        ctx.scopeLeadWidthPx = computeScopeLeadWidthPx(ctx, node, path, env, surfaceRoom, includeSelf = false)
        ctx.metricSharedSp = null
        ctx.metricHideUnit = false
        val children = expandChildren(ctx, node, env, depth, path)
        ctx.scopeRoomPx = prevRoom
        ctx.scopeLeadWidthPx = prevLead
        ctx.metricSharedSp = prevMetricSp
        ctx.metricHideUnit = prevMetricHideUnit
        for ((idx, child) in children.withIndex()) {
            val lp = LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (idx > 0) topMargin = bodyGap
            }
            root.addView(child, lp)
        }

        if (node.onPress != null) {
            root.setOnClickListener { invokeHandler(node.onPress, env) }
        }
        ctx.compact = prevCompact
        return root
    }

    private fun buildAppIcon(t: CirTheme, icon: String, sizeDp: Float, tone: String? = null): ImageView {
        val sz = t.dp(sizeDp)
        val iv = ImageView(context).apply {
            layoutParams = ViewGroup.LayoutParams(sz, sz)
            scaleType = ImageView.ScaleType.FIT_CENTER
        }
        val semanticColor = if (!tone.isNullOrBlank() && tone != "neutral") t.toneColor(tone) else t.textPrimary
        val vector = CirIcons.drawable(icon, semanticColor)
        if (vector != null) {
            iv.setImageDrawable(vector)
            return iv
        }
        if (icon.startsWith("https://") || icon.startsWith("/v1/comma/cas/ui/") || icon.startsWith("cas:")) {
            if (enableMediaLoading) {
                CirMediaLoader.bind(context, activeScope(), iv, icon, sz, sz, accountId)?.let(mediaJobs::add)
            }
        } else {
            iv.setImageDrawable(ProviderMarks.drawable(t.themedContext, icon))
        }
        return iv
    }

    private fun expandChildren(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): List<View> {
        val out = ArrayList<View>()
        for ((ci, childIdx) in node.children.withIndex()) {
            renderNode(ctx, childIdx, env, depth + 1, "$path.c$ci")?.let(out::add)
        }
        val each = node.each
        if (each != null) {
            val listVal = CirVm.evalExpr(ctx.payload, each.listExpr, env).value
            if (listVal is CirValue.Arr) {
                val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                for (i in 0 until lim) {
                    val itemEnv = env.copy(item = listVal.items[i], index = i)
                    renderNode(ctx, each.templateNode, itemEnv, depth + 1, "$path.e$i")?.let(out::add)
                }
            }
        }
        return out
    }

    private fun renderInset(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): View {
        val t = ctx.theme
        val pad = t.dp(if (ctx.compact) 10f else 12f)
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            background = t.roundedBg(t.bgSecondary, 14f, t.borderSecondary, 0.5f)
            setPadding(pad, pad, pad, pad)
            clipChildren = true
            clipToPadding = true
        }
        val gap = gapPx(t, node.props.optString("gap"), 6f)
        val prevRoom = ctx.scopeRoomPx
        val outerRoom = if (prevRoom > 0) prevRoom else defaultScopeRoomPx(t, env.size)
        ctx.scopeRoomPx = max(1, outerRoom - pad * 2)
        val children = expandChildren(ctx, node, env, depth, path)
        ctx.scopeRoomPx = prevRoom
        for ((idx, child) in children.withIndex()) {
            box.addView(child, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (idx > 0) topMargin = gap
            })
        }
        return box
    }

    private fun renderStack(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): View {
        val t = ctx.theme
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            gravity = when (node.props.optString("align")) {
                "center" -> Gravity.CENTER_HORIZONTAL
                "end" -> Gravity.END
                else -> Gravity.START
            }
        }
        val gap = gapPx(t, node.props.optString("gap"), if (ctx.compact) 6f else 8f)
        val children = expandChildren(ctx, node, env, depth, path)
        for ((idx, child) in children.withIndex()) {
            box.addView(child, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (idx > 0) topMargin = gap
            })
        }
        return box
    }

    private fun renderRow(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): View {
        val t = ctx.theme
        val gap = gapPx(t, node.props.optString("gap"), 8f)
        val wrap = node.props.optBoolean("wrap", false)
        val childTypes = node.children.mapNotNull { ctx.payload.nodes.getOrNull(it)?.type }
        val isBlockRow = childTypes.size > 1 && childTypes.none { it == "Button" || it == "Badge" || it == "Text" }
        val prevMulti = ctx.inMultiColRow
        val prevRoom = ctx.scopeRoomPx
        val prevLead = ctx.scopeLeadWidthPx
        val outerRoom = if (prevRoom > 0) prevRoom else defaultScopeRoomPx(t, env.size)
        var visibleCount = node.children.count { idx ->
            val child = ctx.payload.nodes.getOrNull(idx) ?: return@count false
            child.whenExpr == null || CirVm.toBool(CirVm.evalExpr(ctx.payload, child.whenExpr, env).value)
        }
        val rowEach = node.each
        if (rowEach != null) {
            val listVal = CirVm.evalExpr(ctx.payload, rowEach.listExpr, env).value
            val tpl = ctx.payload.nodes.getOrNull(rowEach.templateNode)
            if (listVal is CirValue.Arr && tpl != null) {
                val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                for (i in 0 until lim) {
                    val itemEnv = env.copy(item = listVal.items[i], index = i)
                    if (tpl.whenExpr == null || CirVm.toBool(CirVm.evalExpr(ctx.payload, tpl.whenExpr, itemEnv).value)) {
                        visibleCount += 1
                    }
                }
            }
        }
        val childRoom = if (!wrap && visibleCount > 1) {
            max(1, (outerRoom - gap * (visibleCount - 1)) / visibleCount)
        } else {
            outerRoom
        }
        val prevMetricSp = ctx.metricSharedSp
        val prevMetricHideUnit = ctx.metricHideUnit
        val rowPlan = if (!wrap) planRowMetrics(ctx, node, env, childRoom) else null
        if (rowPlan != null) {
            hasResponsiveRoom = true
            ctx.metricSharedSp = rowPlan.first
            ctx.metricHideUnit = rowPlan.second
        } else {
            ctx.metricSharedSp = null
            ctx.metricHideUnit = false
        }
        if (isBlockRow && !wrap) ctx.inMultiColRow = true
        val children = expandScopedChildren(ctx, node, env, depth, path, childRoom)
        ctx.inMultiColRow = prevMulti
        ctx.scopeRoomPx = prevRoom
        ctx.scopeLeadWidthPx = prevLead
        ctx.metricSharedSp = prevMetricSp
        ctx.metricHideUnit = prevMetricHideUnit

        if (wrap) {
            return WrapRowLayout(context, gap, gap).apply {
                children.forEach { addView(it) }
            }
        }
        val justify = node.props.optString("justify")
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = when (node.props.optString("align")) {
                "start" -> Gravity.TOP
                "end" -> Gravity.BOTTOM
                "center" -> Gravity.CENTER_VERTICAL
                else -> if (isBlockRow) Gravity.TOP else Gravity.CENTER_VERTICAL
            }
        }
        val weighted = justify == "between" || (children.size > 1 && justify.isEmpty() && (isBlockRow || children.all { it is LinearLayout }))
        for ((idx, child) in children.withIndex()) {
            val lp = if (justify == "between" && children.size == 2 && idx == 0) {
                LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            } else if (weighted && justify != "between") {
                LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f)
            } else {
                LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
            }
            if (idx > 0) lp.marginStart = gap
            row.addView(child, lp)
        }
        return row
    }

    private fun renderGrid(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): View {
        val t = ctx.theme
        hasResponsiveRoom = true
        val gap = gapPx(t, node.props.optString("gap"), 6f)
        val prevMulti = ctx.inMultiColRow
        val prevRoom = ctx.scopeRoomPx
        val prevLead = ctx.scopeLeadWidthPx
        val prevMetricSp = ctx.metricSharedSp
        val prevMetricHideUnit = ctx.metricHideUnit
        val outerRoom = if (prevRoom > 0) prevRoom else defaultScopeRoomPx(t, env.size)
        val plan = planMetricGrid(ctx, node, env, outerRoom, gap)
        val cols = plan.effectiveCols
        val colRoom = plan.colRoomPx
        if (cols > 1) ctx.inMultiColRow = true
        ctx.metricSharedSp = plan.sharedSp
        ctx.metricHideUnit = plan.hideInlineUnit
        val children = expandScopedChildren(ctx, node, env, depth, path, colRoom)
        ctx.inMultiColRow = prevMulti
        ctx.scopeRoomPx = prevRoom
        ctx.scopeLeadWidthPx = prevLead
        ctx.metricSharedSp = prevMetricSp
        ctx.metricHideUnit = prevMetricHideUnit
        val outer = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            clipChildren = true
            clipToPadding = true
        }
        var idx = 0
        while (idx < children.size) {
            val row = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                clipChildren = true
                clipToPadding = true
            }
            for (c in 0 until cols) {
                val cell = if (idx < children.size) children[idx++] else View(context)
                if (cell is ViewGroup) {
                    cell.clipChildren = true
                    cell.clipToPadding = true
                }
                row.addView(cell, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                    if (c > 0) marginStart = gap
                })
            }
            outer.addView(row, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (outer.childCount > 0) topMargin = gap
            })
        }
        return outer
    }

    private fun renderDivider(ctx: RenderCtx): View = View(context).apply {
        setBackgroundColor(ctx.theme.hairline)
        layoutParams = ViewGroup.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, max(1, ctx.theme.dp(0.75f)))
    }

    /**
     * Exact Match fallback aligned 1:1 with `MATCH_CASE_FALLBACK` in `viewTree.ts`.
     */
    private fun renderMatch(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): View? {
        val cases = node.cases ?: return null
        val target = CirMatchResolver.resolve(cases, env.size) ?: return null
        if (target.size == 1) return renderNode(ctx, target[0], env, depth + 1, "$path.m0")
        val stack = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        val gap = ctx.theme.dp(8f)
        for ((mi, idx) in target.withIndex()) {
            val v = renderNode(ctx, idx, env, depth + 1, "$path.m$mi") ?: continue
            stack.addView(v, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (stack.childCount > 0) topMargin = gap
            })
        }
        return stack
    }

    private fun exprUsesNow(payload: CirPayload, rawProp: Any?): Boolean {
        val obj = rawProp as? JSONObject ?: return false
        val id = obj.opt("\$expr") as? Number ?: return false
        val expr = payload.exprs.getOrNull(id.toInt()) ?: return false
        return exprNodeUsesNow(expr, payload.exprs, 0, HashSet())
    }

    private fun exprIdxUsesNow(idx: Int, exprs: List<Any?>, depth: Int, visiting: MutableSet<Int>): Boolean {
        if (depth > 24 || !visiting.add(idx)) return false
        return try {
            exprNodeUsesNow(exprs.getOrNull(idx), exprs, depth + 1, visiting)
        } finally {
            visiting.remove(idx)
        }
    }

    private fun exprNodeUsesNow(expr: Any?, exprs: List<Any?>, depth: Int, visiting: MutableSet<Int>): Boolean {
        if (depth > 24 || expr == null) return false
        if (expr is JSONObject) {
            val id = expr.opt("\$expr") as? Number
            if (id != null && exprIdxUsesNow(id.toInt(), exprs, depth, visiting)) return true
            return false
        }
        if (expr !is JSONArray || expr.length() == 0) return false
        val op = expr.optString(0)
        if (op == "env" && expr.optString(1) == "now") return true
        if (op == "relTime") return true
        if (op == "ref") {
            val refIdx = expr.opt(1) as? Number
            return refIdx != null && exprIdxUsesNow(refIdx.toInt(), exprs, depth, visiting)
        }
        val callbackArgIdx = when (op) {
            "map", "filter", "find", "some", "every", "sortBy", "groupBy", "sumBy" -> 2
            "reduce" -> 3
            else -> -1
        }
        if (callbackArgIdx > 0) {
            val cb = expr.opt(callbackArgIdx)
            if (cb is Number && exprIdxUsesNow(cb.toInt(), exprs, depth, visiting)) return true
        }
        for (i in 1 until expr.length()) {
            if (exprNodeUsesNow(expr.opt(i), exprs, depth + 1, visiting)) return true
        }
        return false
    }

    private fun renderText(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val role = p.optString("role")
        val tone = ctx.str(p, "tone", env)
        val muted = ctx.bool(p, "muted", env, false)
        val bold = ctx.bool(p, "bold", env, false)
        val lines = if (p.has("lines") && !p.isNull("lines")) p.optInt("lines", 0).coerceIn(0, 6) else 0

        val level = when (role) {
            "title" -> Level.LARGE
            "heading" -> Level.REGULAR
            "caption", "muted", "eyebrow" -> Level.MINI
            "code" -> Level.SMALL
            else -> Level.SMALL
        }
        val weight = when {
            bold || role == "title" || role == "heading" -> DesignFonts.semibold
            role == "eyebrow" -> DesignFonts.medium
            else -> DesignFonts.regular
        }
        val tv = TextView(context).apply {
            t.applyType(this, level, weight, tabular = role == "code")
            if (role == "code") typeface = Typeface.MONOSPACE
            setTextColor(
                when {
                    !tone.isNullOrBlank() -> t.toneColor(tone)
                    muted || role == "muted" || role == "caption" || role == "eyebrow" -> t.textTertiary
                    else -> t.textPrimary
                }
            )
            if (lines > 0) {
                maxLines = lines
                ellipsize = TextUtils.TruncateAt.END
            }
        }
        val emphasis = p.optJSONArray("emphasis")
        fun applyText(curEnv: CirVm.Env) {
            val rawText = ctx.str(p, "text", curEnv).orEmpty()
            if (emphasis != null && emphasis.length() > 0) {
                val ssb = SpannableStringBuilder(rawText)
                for (i in 0 until emphasis.length()) {
                    val em = CirVm.toStr(ctx.evalProp(emphasis.opt(i), curEnv))
                    if (em.isEmpty()) continue
                    val start = rawText.indexOf(em)
                    if (start >= 0) {
                        ssb.setSpan(StyleSpan(Typeface.BOLD), start, start + em.length, Spanned.SPAN_EXCLUSIVE_EXCLUSIVE)
                    }
                }
                tv.text = ssb
            } else {
                tv.text = rawText
            }
        }
        applyText(env)
        if (ctx.payload.clock != "none" && exprUsesNow(ctx.payload, p.opt("text"))) {
            clockUpdaters.add { applyText(env.copy(nowMs = nowMs, state = state)) }
        }
        return tv
    }

    private fun renderMetric(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        hasResponsiveRoom = true
        val p = node.props
        val label = ctx.str(p, "label", env)
        val value = ctx.str(p, "value", env).orEmpty()
        val unit = ctx.str(p, "unit", env)?.trim()?.takeIf { it.isNotEmpty() }
        val caption = ctx.str(p, "caption", env)
        val deltaObj = p.optJSONObject("delta")

        val box = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            clipChildren = true
            clipToPadding = true
        }
        if (!label.isNullOrBlank()) {
            box.addView(TextView(context).apply {
                text = label
                t.applyType(this, Level.MINI, DesignFonts.medium)
                setTextColor(t.textTertiary)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            })
        }
        val (valueSp, hideUnit) = if (ctx.metricSharedSp != null) {
            ctx.metricSharedSp!! to ctx.metricHideUnit
        } else {
            val roomPx = if (ctx.scopeRoomPx > 0) ctx.scopeRoomPx else defaultScopeRoomPx(t, env.size)
            fitSingleMetric(ctx, value, unit, roomPx, env.size)
        }
        val valueGroup = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.BOTTOM
            clipChildren = true
            clipToPadding = true
            if (!unit.isNullOrBlank()) {
                contentDescription = "$value $unit"
            }
        }
        valueGroup.addView(TextView(context).apply {
            text = value
            typeface = DesignFonts.inter(context, DesignFonts.semibold)
            fontFeatureSettings = "tnum"
            setTextSize(TypedValue.COMPLEX_UNIT_SP, valueSp)
            setLineHeight(TypedValue.COMPLEX_UNIT_SP, valueSp * 1.12f)
            letterSpacing = -0.02f
            setTextColor(t.textPrimary)
            includeFontPadding = false
            maxLines = 1
            ellipsize = null
            setHorizontallyScrolling(true)
        })
        if (!hideUnit && !unit.isNullOrBlank()) {
            valueGroup.addView(TextView(context).apply {
                text = unit
                t.applyType(this, Level.SMALL, DesignFonts.medium, tabular = true)
                setTextColor(t.textTertiary)
                maxLines = 1
                setHorizontallyScrolling(true)
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                marginStart = t.dp(3f)
                bottomMargin = t.dp(2f)
            })
        }

        val deltaPill: TextView? = deltaObj?.let { d ->
            val deltaVal = ctx.str(d, "value", env).orEmpty()
            if (deltaVal.isEmpty()) return@let null
            val dir = d.optString("direction").ifEmpty { d.optString("trend") }
            val explicitTone = d.optString("tone")
            val deltaTone = if (explicitTone.isNotEmpty()) explicitTone else when {
                dir == "flat" || dir == "neutral" -> "muted"
                d.has("good") && !d.isNull("good") -> if (d.optBoolean("good")) "success" else "error"
                dir == "down" || dir == "negative" -> "error"
                dir == "up" || dir == "positive" -> "success"
                else -> "success"
            }
            val arrow = when (dir) {
                "up", "positive" -> "↑ "
                "down", "negative" -> "↓ "
                else -> ""
            }
            TextView(context).apply {
                text = "$arrow$deltaVal"
                t.applyType(this, Level.MICRO, DesignFonts.semibold, tabular = true)
                setTextColor(t.toneColor(deltaTone))
                background = t.roundedBg(t.toneSoftBg(deltaTone), 6f)
                setPadding(t.dp(6f), t.dp(2f), t.dp(6f), t.dp(2f))
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            }
        }

        // Keep 2-column Row Metrics and Small tiles symmetrically aligned: delta sits consistently below value.
        val stackDeltaBelow = ctx.inMultiColRow || env.size == CirSize.SMALL
        if (stackDeltaBelow) {
            box.addView(valueGroup, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (!label.isNullOrBlank()) topMargin = t.dp(2f)
            })
            if (deltaPill != null) {
                box.addView(deltaPill, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                    topMargin = t.dp(4f)
                })
            }
        } else {
            val valueRow = WrapRowLayout(context, t.dp(6f), t.dp(4f)).apply {
                addView(valueGroup)
                if (deltaPill != null) addView(deltaPill)
            }
            box.addView(valueRow, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (!label.isNullOrBlank()) topMargin = t.dp(2f)
            })
        }

        if (!caption.isNullOrBlank()) {
            box.addView(TextView(context).apply {
                text = caption
                t.applyType(this, Level.MINI, DesignFonts.regular)
                setTextColor(t.textTertiary)
                maxLines = 2
                ellipsize = TextUtils.TruncateAt.END
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = t.dp(3f)
            })
        }
        return box
    }

    private fun statusTone(status: String?): String = when (status?.lowercase()) {
        "done", "completed", "ok", "passed" -> "success"
        "active", "running" -> "brand"
        "waiting", "pending" -> "warning"
        "failed", "error", "blocked" -> "error"
        else -> "neutral"
    }

    private fun buildBadgePill(t: CirTheme, label: String, tone: String?, status: String?): View {
        val pill = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = t.roundedBg(t.toneSoftBg(tone), 99f)
            setPadding(t.dp(8f), t.dp(2f), t.dp(8f), t.dp(2f))
        }
        if (!status.isNullOrBlank()) {
            pill.addView(View(context).apply {
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(t.statusColor(status))
                }
            }, LinearLayout.LayoutParams(t.dp(6f), t.dp(6f)).apply { marginEnd = t.dp(5f) })
        }
        pill.addView(TextView(context).apply {
            text = label
            t.applyType(this, Level.MICRO, DesignFonts.medium)
            setTextColor(t.toneColor(tone))
            maxLines = 1
        })
        return pill
    }

    private fun renderBadge(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val label = ctx.str(p, "label", env).orEmpty()
        val status = ctx.str(p, "status", env)
        val tone = ctx.str(p, "tone", env) ?: statusTone(status)
        return buildBadgePill(t, label, tone, status)
    }

    private fun renderProgress(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val label = ctx.str(p, "label", env)
        val valueText = ctx.str(p, "valueText", env)
        val value = ctx.num(p, "value", env) ?: 0.0
        val maxVal = (ctx.num(p, "max", env) ?: 100.0).coerceAtLeast(1e-6)
        val tone = ctx.str(p, "tone", env) ?: "brand"
        val steps = p.optInt("steps", 0)
        val segsArr = p.optJSONArray("segments")
        val palette = t.chartPalette()
        val segments = ArrayList<Pair<Float, Int>>()
        if (segsArr != null) {
            for (i in 0 until segsArr.length()) {
                val seg = segsArr.optJSONObject(i) ?: continue
                val v = seg.optDouble("value", 0.0).toFloat().coerceAtLeast(0f)
                val segTone = seg.opt("tone") as? String
                val col = if (segTone != null) t.toneColor(segTone) else palette[i % palette.size]
                segments.add(v to col)
            }
        }
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        if (!label.isNullOrBlank() || !valueText.isNullOrBlank()) {
            val head = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
            head.addView(TextView(context).apply {
                text = label.orEmpty()
                t.applyType(this, Level.MINI, DesignFonts.medium)
                setTextColor(t.textSecondary)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            if (!valueText.isNullOrBlank()) {
                head.addView(TextView(context).apply {
                    text = valueText
                    t.applyType(this, Level.MINI, DesignFonts.medium, tabular = true)
                    setTextColor(t.textPrimary)
                    maxLines = 1
                })
            }
            box.addView(head, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = t.dp(5f)
            })
        }
        box.addView(CirProgressBarView(context, t, (value / maxVal).toFloat().coerceIn(0f, 1f), t.toneColor(tone), steps, segments))
        return box
    }

    private fun renderGauge(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val value = ctx.num(p, "value", env) ?: 0.0
        val minVal = ctx.num(p, "min", env) ?: 0.0
        val maxVal = (ctx.num(p, "max", env) ?: 100.0).let { if (it <= minVal) minVal + 1.0 else it }
        val frac = ((value - minVal) / (maxVal - minVal)).toFloat().coerceIn(0f, 1f)
        val valueText = ctx.str(p, "valueText", env) ?: CirVm.formatFiniteNumber(value)
        val label = ctx.str(p, "label", env)
        val tone = ctx.str(p, "tone", env) ?: "brand"
        val ends = ArrayList<String>()
        p.optJSONArray("ends")?.let { arr ->
            for (i in 0 until arr.length()) ends.add(CirVm.toStr(ctx.evalProp(arr.opt(i), env)))
        }
        return CirGaugeView(context, t, frac, valueText, label, ends, t.toneColor(tone), ctx.compact)
    }

    private fun renderKv(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val items = node.props.optJSONArray("items") ?: JSONArray()
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        for (i in 0 until items.length()) {
            val it = items.optJSONObject(i) ?: continue
            if (i > 0) box.addView(renderDivider(ctx))
            val row = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, t.dp(6f), 0, t.dp(6f))
            }
            row.addView(TextView(context).apply {
                text = ctx.str(it, "label", env).orEmpty()
                t.applyType(this, Level.SMALL, DesignFonts.regular)
                setTextColor(t.textTertiary)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
            val valStr = ctx.str(it, "value", env).orEmpty()
            row.addView(TextView(context).apply {
                text = valStr
                t.applyType(this, Level.SMALL, DesignFonts.medium, tabular = true)
                setTextColor(t.textPrimary)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            })
            val badge = ctx.str(it, "badge", env)
            if (!badge.isNullOrBlank()) {
                row.addView(buildBadgePill(t, badge, ctx.str(it, "tone", env), null),
                    LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                        marginStart = t.dp(6f)
                    })
            }
            box.addView(row)
        }
        return box
    }

    private fun renderTable(ctx: RenderCtx, node: CirNode, path: String, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val colsArr = p.optJSONArray("columns") ?: JSONArray()
        val rowsArr = p.optJSONArray("rows") ?: JSONArray()
        val alignArr = p.optJSONArray("align")

        val columns = List(colsArr.length()) { CirVm.toStr(ctx.evalProp(colsArr.opt(it), env)) }
        val allRows = ArrayList<List<Pair<String, String?>>>()
        for (ri in 0 until min(rowsArr.length(), CirContract.MAX_LIST_ITEMS)) {
            val r = rowsArr.optJSONArray(ri) ?: continue
            val cells = List(columns.size) { ci ->
                when (val rawCell = r.opt(ci)) {
                    is JSONObject -> {
                        if (rawCell.has("\$expr")) CirVm.toStr(ctx.evalProp(rawCell, env)) to null
                        else (ctx.str(rawCell, "text", env).orEmpty()) to ctx.str(rawCell, "badge", env)
                    }
                    else -> CirVm.toStr(ctx.evalProp(rawCell, env)) to null
                }
            }
            allRows.add(cells)
        }
        val aligns = columns.indices.map { col ->
            val explicit = alignArr?.optString(col).orEmpty()
            if (explicit.isNotEmpty()) explicit
            else if (col == 0 || allRows.isEmpty()) "left"
            else if (allRows.all { CirTheme.NUMERIC_CELL.matches(it[col].first.trim()) }) "right"
            else "left"
        }

        val rowH = t.dp(30f)
        val headH = t.dp(22f)
        val paginatorH = t.dp(CirTheme.PAGINATOR_HEIGHT_DP)
        val availH = when (env.size) {
            CirSize.SMALL -> t.dp(92f)
            CirSize.MEDIUM -> t.dp(96f)
            CirSize.LARGE -> t.dp(220f)
            else -> 0
        }
        val rowHeights = List(allRows.size) { rowH }
        val hideHeader = CirTheme.shouldHideTableHeader(env.size, rowHeights, headH, availH, paginatorH)

        val canPaginate = env.size == CirSize.LARGE || env.size == CirSize.CHAT || env.size == CirSize.EXPANDED
        val pages: List<IntRange> = when {
            allRows.isEmpty() -> listOf(0 until 0)
            (env.size == CirSize.SMALL || env.size == CirSize.MEDIUM) && availH > 0 -> {
                val bodyAvail = (availH - headH).coerceAtLeast(0)
                val fit = (bodyAvail / rowH).coerceIn(1, allRows.size)
                listOf(0 until fit)
            }
            canPaginate && env.size == CirSize.LARGE && availH > 0 -> {
                val bodyAvail = if (hideHeader) availH else (availH - headH).coerceAtLeast(0)
                CirTheme.computeHeightPages(rowHeights, bodyAvail, paginatorH)
            }
            canPaginate -> {
                val pageSize = CirTheme.defaultTablePageSize(env.size)
                if (allRows.size <= pageSize) listOf(allRows.indices)
                else (0 until allRows.size step pageSize).map { it until min(allRows.size, it + pageSize) }
            }
            else -> listOf(allRows.indices)
        }

        val pageKey = "table:$path"
        val pageIdx = (localState.pages[pageKey] ?: 0).coerceIn(0, max(0, pages.size - 1))
        val slice = pages.getOrElse(pageIdx) { allRows.indices }

        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        if (!hideHeader && columns.isNotEmpty()) {
            val headRow = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                setPadding(0, t.dp(2f), 0, t.dp(6f))
            }
            for (ci in columns.indices) {
                headRow.addView(TextView(context).apply {
                    text = columns[ci]
                    t.applyType(this, Level.MICRO, DesignFonts.medium)
                    setTextColor(t.textTertiary)
                    gravity = when (aligns[ci]) {
                        "right" -> Gravity.END
                        "center" -> Gravity.CENTER_HORIZONTAL
                        else -> Gravity.START
                    }
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, if (ci == 0) 1.4f else 1f).apply {
                    if (ci > 0) marginStart = t.dp(6f)
                })
            }
            box.addView(headRow)
        }

        for (ri in slice) {
            if (!hideHeader || ri > slice.first) box.addView(renderDivider(ctx))
            val r = allRows[ri]
            val rowView = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                setPadding(0, t.dp(6f), 0, t.dp(6f))
            }
            for (ci in columns.indices) {
                val (cellText, cellBadge) = r[ci]
                rowView.addView(TextView(context).apply {
                    text = if (!cellBadge.isNullOrBlank()) "$cellText · $cellBadge" else cellText
                    t.applyType(this, Level.MINI, if (ci == 0) DesignFonts.medium else DesignFonts.regular, tabular = true)
                    setTextColor(if (ci == 0) t.textPrimary else t.textSecondary)
                    gravity = when (aligns[ci]) {
                        "right" -> Gravity.END
                        "center" -> Gravity.CENTER_HORIZONTAL
                        else -> Gravity.START
                    }
                    maxLines = 1
                    ellipsize = TextUtils.TruncateAt.END
                }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, if (ci == 0) 1.4f else 1f).apply {
                    if (ci > 0) marginStart = t.dp(6f)
                })
            }
            box.addView(rowView)
        }

        if (pages.size > 1) {
            box.addView(buildPaginator(t, pageIdx, pages.size) { next ->
                localState.pages[pageKey] = next
                rebuild()
                callbacks.onLayoutChanged()
            })
        }
        return box
    }

    private fun buildPaginator(t: CirTheme, pageIdx: Int, totalPages: Int, onPage: (Int) -> Unit): View {
        val bar = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL or Gravity.END
            setPadding(0, t.dp(4f), 0, 0)
        }
        val touch48 = t.dp(48f)
        fun navButton(glyph: String, enabled: Boolean, action: () -> Unit): FrameLayout {
            val visual = TextView(context).apply {
                text = glyph
                t.applyType(this, Level.SMALL, DesignFonts.semibold)
                setTextColor(if (enabled) t.textPrimary else t.textQuaternary)
                background = t.roundedBg(t.pillBg, 6f)
                setPadding(t.dp(10f), t.dp(4f), t.dp(10f), t.dp(4f))
                minWidth = t.dp(32f)
                gravity = Gravity.CENTER
            }
            return FrameLayout(context).apply {
                isEnabled = enabled
                isClickable = enabled
                layoutParams = LinearLayout.LayoutParams(touch48, touch48)
                addView(visual, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
                setOnClickListener { if (enabled) action() }
            }
        }
        val indicator = TextView(context).apply {
            text = "${pageIdx + 1} / $totalPages"
            t.applyType(this, Level.MICRO, DesignFonts.medium, tabular = true)
            setTextColor(t.textTertiary)
            setPadding(t.dp(4f), 0, t.dp(4f), 0)
        }
        bar.addView(navButton("‹", pageIdx > 0) { onPage(pageIdx - 1) })
        bar.addView(indicator)
        bar.addView(navButton("›", pageIdx + 1 < totalPages) { onPage(pageIdx + 1) })
        return bar
    }

    private data class ResolvedItem(
        val title: String,
        val subtitle: String?,
        val lead: String?,
        val icon: String?,
        val status: String?,
        val tone: String?,
        val meta: String?,
        val badge: String?,
        val people: List<Pair<String, String?>>,
        val onPress: Int?,
        val env: CirVm.Env,
    )

    /** Single source of truth for visible `List` entries (`each -> props.items -> children`, `when` filter, `MAX_LIST_ITEMS` cap). */
    private fun resolveListEntries(ctx: RenderCtx, node: CirNode, env: CirVm.Env): List<ResolvedItem> {
        val items = ArrayList<ResolvedItem>()
        when {
            node.each != null -> {
                val each = node.each
                val listVal = CirVm.evalExpr(ctx.payload, each.listExpr, env).value
                val tpl = ctx.payload.nodes.getOrNull(each.templateNode)
                if (listVal is CirValue.Arr && tpl != null) {
                    val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                    for (i in 0 until lim) {
                        val itemEnv = env.copy(item = listVal.items[i], index = i)
                        if (tpl.whenExpr != null && !CirVm.toBool(CirVm.evalExpr(ctx.payload, tpl.whenExpr, itemEnv).value)) continue
                        items.add(extractItem(ctx, tpl.props, tpl.onPress, itemEnv))
                    }
                }
            }
            node.props.optJSONArray("items") != null -> {
                val arr = node.props.getJSONArray("items")
                for (i in 0 until min(arr.length(), CirContract.MAX_LIST_ITEMS)) {
                    val it = arr.optJSONObject(i) ?: continue
                    if (it.has("when") && !it.isNull("when")) {
                        val cond = CirVm.evalExpr(ctx.payload, it.opt("when"), env)
                        if (cond.exhausted || !CirVm.toBool(cond.value)) continue
                    }
                    items.add(extractItem(ctx, it, if (it.has("onPress")) it.optInt("onPress") else null, env))
                }
            }
            else -> {
                for (childIdx in node.children) {
                    if (items.size >= CirContract.MAX_LIST_ITEMS) break
                    val child = ctx.payload.nodes.getOrNull(childIdx) ?: continue
                    if (child.whenExpr != null && !CirVm.toBool(CirVm.evalExpr(ctx.payload, child.whenExpr, env).value)) continue
                    if (child.type == "Item") items.add(extractItem(ctx, child.props, child.onPress, env))
                }
            }
        }
        return items
    }

    private fun defaultScopeRoomPx(t: CirTheme, sz: CirSize): Int {
        val measured = width - paddingLeft - paddingRight
        if (measured > 0) return targetRoomForWidthPx(measured)
        return when (sz) {
            CirSize.SMALL -> t.dp(CirTheme.SMALL_TILE_DP)
            CirSize.MEDIUM -> t.dp(CirTheme.MEDIUM_TILE_W_DP)
            CirSize.LARGE -> t.dp(CirTheme.LARGE_TILE_DP)
            CirSize.CHAT -> t.dp(392f)
            CirSize.EXPANDED -> t.dp(432f)
        }
    }

    private fun leadScanLimit(sz: CirSize): Int = when (sz) {
        CirSize.SMALL -> 3
        CirSize.MEDIUM -> 5
        else -> CirContract.MAX_LIST_ITEMS
    }

    private fun spanStart(lead: String): String {
        val trimmed = lead.trim()
        val m = SPAN_START_RE.find(trimmed)
        return m?.groupValues?.getOrNull(1) ?: trimmed
    }

    private fun ensureLeadMetrics(ctx: RenderCtx) {
        if (ctx.leadPaint == null) {
            val probeLead = TextView(context)
            ctx.theme.applyType(probeLead, Level.MINI, DesignFonts.regular, tabular = true)
            ctx.leadPaint = TextPaint(probeLead.paint)
        }
        if (ctx.titleLineHeightPx <= 0) {
            val probeTitle = TextView(context)
            ctx.theme.applyType(probeTitle, Level.SMALL, DesignFonts.medium)
            ctx.titleLineHeightPx = max(ctx.theme.dp(18f), probeTitle.lineHeight)
        }
    }

    private fun measureLeadTextPx(ctx: RenderCtx, text: String): Int {
        val trimmed = text.trim()
        if (trimmed.isEmpty()) return 0
        ctx.leadWidthCache[trimmed]?.let { return it }
        ensureLeadMetrics(ctx)
        val measured = ceil(ctx.leadPaint!!.measureText(trimmed)).toInt() + 1
        if (ctx.leadWidthCache.size >= 512) ctx.leadWidthCache.clear()
        ctx.leadWidthCache[trimmed] = measured
        return measured
    }

    private fun clampLeadWidthPx(t: CirTheme, rawPx: Int, sz: CirSize, roomPx: Int): Int {
        if (rawPx <= 0) return 0
        hasLeadRail = true
        val minLead = t.dp(40f)
        val isSmall = sz == CirSize.SMALL
        val hardCap = t.dp(if (isSmall) 72f else 96f)
        val ratio = if (isSmall) 0.45f else 0.32f
        val roomCap = if (roomPx > 0) floor(roomPx * ratio).toInt() else hardCap
        val maxLead = max(minLead, min(hardCap, roomCap))
        return max(minLead, min(maxLead, rawPx))
    }

    private fun measureEntriesLeadRawPx(ctx: RenderCtx, entries: List<ResolvedItem>, sz: CirSize): Int {
        val lim = min(entries.size, leadScanLimit(sz))
        val isSmall = sz == CirSize.SMALL
        var maxW = 0
        for (i in 0 until lim) {
            val lead = entries[i].lead?.trim() ?: continue
            if (lead.isEmpty()) continue
            val display = if (isSmall) spanStart(lead) else lead
            val w = measureLeadTextPx(ctx, display)
            if (w > maxW) maxW = w
        }
        return maxW
    }

    private fun isCollapseOpen(node: CirNode, path: String): Boolean {
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val localKey = "collapse:$path"
        return when {
            bindKey != null && state[bindKey] != null -> CirVm.toBool(state[bindKey]!!)
            localState.collapse[localKey] != null -> localState.collapse[localKey]!!
            else -> p.optBoolean("open", false)
        }
    }

    /**
     * Computes shared `lead` rail width (px) for one alignment scope.
     * Penetrates `Stack`, `Inset`, matched `Match`, all visible `Tab`s in `Tabs`, and currently open `Collapse`.
     * Stops at isolated width-splitting boundaries (`Surface`, `Grid`, `Row`, `Diff`).
     */
    private fun computeScopeLeadWidthPx(
        ctx: RenderCtx,
        rootNode: CirNode,
        rootPath: String,
        env: CirVm.Env,
        roomPx: Int,
        includeSelf: Boolean = false,
    ): Int {
        var maxRaw = 0
        var visited = 0

        fun visitNode(node: CirNode, path: String, curEnv: CirVm.Env, depth: Int, skipSelf: Boolean = false) {
            if (depth > CirContract.MAX_DEPTH || visited >= CirContract.MAX_RENDERED_NODES) return
            if (!skipSelf) {
                visited += 1
                if (node.whenExpr != null && !CirVm.toBool(CirVm.evalExpr(ctx.payload, node.whenExpr, curEnv).value)) return
                when (node.type) {
                    "Item" -> {
                        val lead = ctx.str(node.props, "lead", curEnv)?.trim()
                        if (!lead.isNullOrEmpty()) {
                            val display = if (curEnv.size == CirSize.SMALL) spanStart(lead) else lead
                            val w = measureLeadTextPx(ctx, display)
                            if (w > maxRaw) maxRaw = w
                        }
                        return
                    }
                    "List" -> {
                        val entries = resolveListEntries(ctx, node, curEnv)
                        val w = measureEntriesLeadRawPx(ctx, entries, curEnv.size)
                        if (w > maxRaw) maxRaw = w
                        return
                    }
                    "Surface", "Grid", "Row", "Diff" -> return
                    "Match" -> {
                        val cases = node.cases ?: return
                        val target = CirMatchResolver.resolve(cases, curEnv.size) ?: return
                        for ((mi, childIdx) in target.withIndex()) {
                            val child = ctx.payload.nodes.getOrNull(childIdx) ?: continue
                            visitNode(child, "$path.m$mi", curEnv, depth + 1)
                        }
                        return
                    }
                    "Tabs" -> {
                        for ((origIdx, childIdx) in node.children.withIndex()) {
                            val tab = ctx.payload.nodes.getOrNull(childIdx)?.takeIf { it.type == "Tab" } ?: continue
                            if (tab.whenExpr != null && !CirVm.toBool(CirVm.evalExpr(ctx.payload, tab.whenExpr, curEnv).value)) continue
                            visitNode(tab, "$path.t$origIdx", curEnv, depth + 1, skipSelf = true)
                        }
                        return
                    }
                    "Collapse" -> {
                        if (!isCollapseOpen(node, path)) return
                        visitNode(node, "$path.col", curEnv, depth, skipSelf = true)
                        return
                    }
                    "Stack", "Inset", "Tab" -> Unit
                    else -> return
                }
            }
            for ((ci, childIdx) in node.children.withIndex()) {
                val child = ctx.payload.nodes.getOrNull(childIdx) ?: continue
                visitNode(child, "$path.c$ci", curEnv, depth + 1)
            }
            val each = node.each
            if (each != null) {
                val listVal = CirVm.evalExpr(ctx.payload, each.listExpr, curEnv).value
                val tpl = ctx.payload.nodes.getOrNull(each.templateNode)
                if (listVal is CirValue.Arr && tpl != null) {
                    val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                    for (i in 0 until lim) {
                        visitNode(tpl, "$path.e$i", curEnv.copy(item = listVal.items[i], index = i), depth + 1)
                    }
                }
            }
        }

        visitNode(rootNode, rootPath, env, 0, skipSelf = !includeSelf)
        return clampLeadWidthPx(ctx.theme, maxRaw, env.size, roomPx)
    }

    private fun expandScopedChildren(
        ctx: RenderCtx,
        node: CirNode,
        env: CirVm.Env,
        depth: Int,
        path: String,
        childRoomPx: Int,
    ): List<View> {
        val out = ArrayList<View>()
        for ((ci, childIdx) in node.children.withIndex()) {
            val child = ctx.payload.nodes.getOrNull(childIdx) ?: continue
            val childPath = "$path.c$ci"
            ctx.scopeRoomPx = childRoomPx
            ctx.scopeLeadWidthPx = computeScopeLeadWidthPx(ctx, child, childPath, env, childRoomPx, includeSelf = true)
            renderNode(ctx, childIdx, env, depth + 1, childPath)?.let(out::add)
        }
        val each = node.each
        if (each != null) {
            val listVal = CirVm.evalExpr(ctx.payload, each.listExpr, env).value
            val tpl = ctx.payload.nodes.getOrNull(each.templateNode)
            if (listVal is CirValue.Arr && tpl != null) {
                val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                for (i in 0 until lim) {
                    val itemEnv = env.copy(item = listVal.items[i], index = i)
                    val itemPath = "$path.e$i"
                    ctx.scopeRoomPx = childRoomPx
                    ctx.scopeLeadWidthPx = computeScopeLeadWidthPx(ctx, tpl, itemPath, itemEnv, childRoomPx, includeSelf = true)
                    renderNode(ctx, each.templateNode, itemEnv, depth + 1, itemPath)?.let(out::add)
                }
            }
        }
        return out
    }

    /** Strict 3-way priority matching Web/Pion: `each -> props.items -> children`. */
    private fun renderList(ctx: RenderCtx, node: CirNode, path: String, env: CirVm.Env): View {
        val t = ctx.theme
        val marker = node.props.optString("marker")
        val items = resolveListEntries(ctx, node, env)

        val pageSize = CirTheme.defaultListPageSize(env.size)
        val pages = if (items.size <= pageSize) listOf(items.indices)
        else (0 until items.size step pageSize).map { it until min(items.size, it + pageSize) }
        val pageKey = "list:$path"
        val pageIdx = (localState.pages[pageKey] ?: 0).coerceIn(0, max(0, pages.size - 1))
        val slice = pages.getOrElse(pageIdx) { items.indices }
        val visible = slice.map { items[it] }

        val roomPx = if (ctx.scopeRoomPx > 0) ctx.scopeRoomPx else defaultScopeRoomPx(t, env.size)
        val listRawLeadPx = measureEntriesLeadRawPx(ctx, items, env.size)
        val effectiveLeadWidthPx = when {
            listRawLeadPx <= 0 -> 0
            (ctx.scopeLeadWidthPx ?: 0) > 0 -> ctx.scopeLeadWidthPx!!
            else -> clampLeadWidthPx(t, listRawLeadPx, env.size, roomPx)
        }
        val hasLeadGlyph = marker == "number" || visible.any { !it.icon.isNullOrBlank() || !it.status.isNullOrBlank() }

        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        for ((localIdx, item) in visible.withIndex()) {
            val globalIdx = slice.first + localIdx
            if (localIdx > 0) box.addView(renderDivider(ctx))
            box.addView(buildItemRow(ctx, item, globalIdx, marker, effectiveLeadWidthPx, hasLeadGlyph))
        }
        if (pages.size > 1 && env.size != CirSize.SMALL) {
            box.addView(buildPaginator(t, pageIdx, pages.size) { next ->
                localState.pages[pageKey] = next
                rebuild()
                callbacks.onLayoutChanged()
            })
        }
        return box
    }

    private fun renderStandaloneItem(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val item = extractItem(ctx, node.props, node.onPress, env)
        val roomPx = if (ctx.scopeRoomPx > 0) ctx.scopeRoomPx else defaultScopeRoomPx(ctx.theme, env.size)
        val rawPx = item.lead?.trim()?.takeIf { it.isNotEmpty() }?.let {
            measureLeadTextPx(ctx, if (env.size == CirSize.SMALL) spanStart(it) else it)
        } ?: 0
        val scopeW = ctx.scopeLeadWidthPx
        val leadW = if (rawPx <= 0) 0 else if (scopeW != null && scopeW > 0) scopeW else clampLeadWidthPx(ctx.theme, rawPx, env.size, roomPx)
        return buildItemRow(ctx, item, 0, "", leadW, !item.icon.isNullOrBlank() || !item.status.isNullOrBlank())
    }

    private fun extractItem(ctx: RenderCtx, p: JSONObject, onPress: Int?, env: CirVm.Env): ResolvedItem {
        val atStr = ctx.str(p, "at", env)
        val meta = ctx.str(p, "meta", env) ?: atStr?.let { CirVm.formatRelTime(CirValue.Str(it), env.nowMs).takeIf { s -> s.isNotEmpty() } }
        return ResolvedItem(
            title = ctx.str(p, "title", env).orEmpty(),
            subtitle = ctx.str(p, "subtitle", env),
            lead = ctx.str(p, "lead", env),
            icon = ctx.str(p, "icon", env),
            status = ctx.str(p, "status", env),
            tone = ctx.str(p, "tone", env),
            meta = meta,
            badge = ctx.str(p, "badge", env),
            people = resolvePeople(ctx, p.optJSONArray("people"), env),
            onPress = onPress,
            env = env,
        )
    }

    private fun buildItemRow(
        ctx: RenderCtx,
        item: ResolvedItem,
        index: Int,
        marker: String,
        effectiveLeadWidthPx: Int,
        hasLeadGlyph: Boolean,
    ): View {
        val t = ctx.theme
        ensureLeadMetrics(ctx)
        val isSmall = size == CirSize.SMALL
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.TOP
            val py = t.dp(if (size == CirSize.SMALL || size == CirSize.MEDIUM) 5f else 7f)
            setPadding(0, py, 0, py)
        }
        if (effectiveLeadWidthPx > 0) {
            val leadDisplay = item.lead?.trim()?.takeIf { it.isNotEmpty() }?.let {
                if (isSmall) spanStart(it) else it
            }.orEmpty()
            row.addView(TextView(context).apply {
                tag = "cir_lead_slot"
                text = leadDisplay
                t.applyType(this, Level.MINI, DesignFonts.regular, tabular = true)
                setTextColor(t.textTertiary)
                gravity = Gravity.CENTER_VERTICAL or Gravity.START
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            }, LinearLayout.LayoutParams(effectiveLeadWidthPx, ctx.titleLineHeightPx).apply {
                marginEnd = t.dp(8f)
            })
        }
        if (marker == "bar") {
            val barColor = if (!item.tone.isNullOrBlank() && item.tone != "neutral") t.toneColor(item.tone) else t.borderPrimary
            row.addView(View(context).apply {
                tag = "cir_bar"
                background = t.roundedBg(barColor, 2f)
                minimumHeight = t.dp(18f)
            }, LinearLayout.LayoutParams(t.dp(3f), LinearLayout.LayoutParams.MATCH_PARENT).apply {
                marginEnd = t.dp(8f)
            })
        }
        if (hasLeadGlyph) {
            val slot = FrameLayout(context)
            when {
                marker == "number" -> {
                    slot.addView(TextView(context).apply {
                        text = (index + 1).toString()
                        t.applyType(this, Level.MICRO, DesignFonts.semibold, tabular = true)
                        setTextColor(t.textSecondary)
                        gravity = Gravity.CENTER
                        background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(t.pillBg) }
                    }, FrameLayout.LayoutParams(t.dp(18f), t.dp(18f), Gravity.CENTER))
                }
                !item.icon.isNullOrBlank() -> {
                    val iv = buildAppIcon(t, item.icon, 16f, item.tone)
                    slot.addView(iv, FrameLayout.LayoutParams(t.dp(16f), t.dp(16f), Gravity.CENTER))
                }
                !item.status.isNullOrBlank() -> {
                    slot.addView(CirStatusGlyphView(context, t, item.status), FrameLayout.LayoutParams(t.dp(14f), t.dp(14f), Gravity.CENTER))
                }
            }
            row.addView(slot, LinearLayout.LayoutParams(t.dp(20f), t.dp(20f)).apply {
                marginEnd = t.dp(8f)
            })
        }

        val textCol = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        textCol.addView(TextView(context).apply {
            text = item.title
            t.applyType(this, Level.SMALL, DesignFonts.medium)
            setTextColor(t.textPrimary)
            maxLines = if (size.isTile) 1 else 2
            ellipsize = TextUtils.TruncateAt.END
        })
        if (!item.subtitle.isNullOrBlank()) {
            textCol.addView(TextView(context).apply {
                text = item.subtitle
                t.applyType(this, Level.MINI, DesignFonts.regular)
                setTextColor(t.textTertiary)
                maxLines = if (size.isTile) 1 else 2
                ellipsize = TextUtils.TruncateAt.END
            })
        }
        row.addView(textCol, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))

        val statusUsedAsLead = item.icon.isNullOrBlank() && !item.status.isNullOrBlank() && marker != "number"
        val showEndStatus = !statusUsedAsLead && !item.status.isNullOrBlank() && !CirTheme.isRedundantStatusMark(item.icon, item.status)
        val showBadge = !item.badge.isNullOrBlank() && !CirTheme.isRedundantStatusBadge(item.badge, item.icon, item.status)

        if (!item.meta.isNullOrBlank() || item.people.isNotEmpty() || showBadge || showEndStatus) {
            val endRow = LinearLayout(context).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
            }
            if (!item.meta.isNullOrBlank()) {
                endRow.addView(TextView(context).apply {
                    text = item.meta
                    t.applyType(this, Level.MINI, DesignFonts.regular, tabular = true)
                    setTextColor(t.textTertiary)
                    maxLines = 1
                })
            }
            if (item.people.isNotEmpty()) {
                endRow.addView(buildFaces(t, item.people), LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                    if (endRow.childCount > 0) marginStart = t.dp(6f)
                })
            }
            if (showBadge) {
                endRow.addView(buildBadgePill(t, item.badge!!, item.tone ?: statusTone(item.status), if (showEndStatus) item.status else null),
                    LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                        if (endRow.childCount > 0) marginStart = t.dp(6f)
                    })
            } else if (showEndStatus) {
                endRow.addView(CirStatusGlyphView(context, t, item.status!!),
                    LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                        if (endRow.childCount > 0) marginStart = t.dp(6f)
                    })
            }
            row.addView(endRow, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                marginStart = t.dp(8f)
            })
        }
        if (item.onPress != null) {
            row.minimumHeight = t.dp(44f)
            row.setOnClickListener { invokeHandler(item.onPress, item.env) }
        }
        return row
    }

    private fun renderChart(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val kind = p.optString("chart").ifEmpty { "bar" }
        val title = ctx.str(p, "title", env)
        val unit = ctx.str(p, "unit", env)
        val tone = ctx.str(p, "tone", env) ?: "brand"
        val labels = ctx.strList(p.opt("labels"), env)
        val values = ctx.numList(p.opt("values"), env)
        val fromValues = ctx.numList(p.opt("from"), env)

        val highlight = LinkedHashSet<Int>()
        when (val rawHi = p.opt("highlight")) {
            is JSONArray -> for (i in 0 until rawHi.length()) {
                when (val el = rawHi.opt(i)) {
                    is Number -> highlight.add(el.toInt())
                    is String -> labels.lastIndexOf(el).takeIf { it >= 0 }?.let(highlight::add)
                }
            }
            is String -> labels.lastIndexOf(rawHi).takeIf { it >= 0 }?.let(highlight::add)
            is JSONObject -> if (rawHi.has("\$expr")) {
                val s = CirVm.toStr(ctx.evalProp(rawHi, env))
                labels.lastIndexOf(s).takeIf { it >= 0 }?.let(highlight::add)
            }
        }

        val chartH = when (env.size) {
            CirSize.SMALL -> 54f
            CirSize.MEDIUM -> 68f
            CirSize.LARGE -> 96f
            else -> 112f
        }
        val palette = t.chartPalette()
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        if (!title.isNullOrBlank()) {
            box.addView(TextView(context).apply {
                text = if (!unit.isNullOrBlank()) "$title ($unit)" else title
                t.applyType(this, Level.MINI, DesignFonts.medium)
                setTextColor(t.textTertiary)
                maxLines = 1
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = t.dp(4f)
            })
        }
        val chartView: View = when (kind) {
            "sparkline", "line" -> {
                val seriesList = ArrayList<CirSparklineView.Series>()
                val seriesArr = p.optJSONArray("series")
                if (seriesArr != null && seriesArr.length() > 0) {
                    for (si in 0 until seriesArr.length()) {
                        val sObj = seriesArr.optJSONObject(si) ?: continue
                        val vals = ctx.numList(sObj.opt("values"), env)
                        val col = (sObj.opt("tone") as? String)?.let(t::toneColor) ?: palette[si % palette.size]
                        seriesList.add(CirSparklineView.Series(ctx.str(sObj, "name", env).orEmpty(), vals, col))
                    }
                } else {
                    seriesList.add(CirSparklineView.Series(title.orEmpty(), values, t.toneColor(tone)))
                }
                CirSparklineView(context, t, seriesList, labels, kind == "sparkline", chartH, highlight)
            }
            "dots" -> {
                val maxOverride = ctx.num(p, "max", env)?.takeIf { it.isFinite() }
                CirDotsChartView(context, t, values, labels, highlight, t.toneColor(tone), chartH, maxOverride)
            }
            "donut", "pie" -> {
                val sum = values.filter { it.isFinite() && it > 0 }.sum()
                val center = if (sum > 0) CirVm.formatFiniteNumber(sum) else null
                val row = LinearLayout(context).apply {
                    orientation = LinearLayout.HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                }
                row.addView(CirDonutChartView(context, t, values, palette, center, if (env.size == CirSize.SMALL) 64f else 84f))
                if (labels.isNotEmpty()) {
                    val legend = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
                    for (i in 0 until min(labels.size, 4)) {
                        val item = LinearLayout(context).apply {
                            orientation = LinearLayout.HORIZONTAL
                            gravity = Gravity.CENTER_VERTICAL
                        }
                        item.addView(View(context).apply {
                            background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(palette[i % palette.size]) }
                        }, LinearLayout.LayoutParams(t.dp(7f), t.dp(7f)).apply { marginEnd = t.dp(6f) })
                        item.addView(TextView(context).apply {
                            text = labels[i]
                            t.applyType(this, Level.MICRO, DesignFonts.regular)
                            setTextColor(t.textSecondary)
                            maxLines = 1
                        })
                        legend.addView(item, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                            if (i > 0) topMargin = t.dp(3f)
                        })
                    }
                    row.addView(legend, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                        marginStart = t.dp(12f)
                    })
                }
                row
            }
            else -> {
                val maxOverride = ctx.num(p, "max", env)?.takeIf { it.isFinite() }
                CirBarChartView(context, t, values, labels, highlight, t.toneColor(tone), maxOverride, chartH, fromValues)
            }
        }
        box.addView(chartView)
        return box
    }

    private fun renderRangeBar(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val label = ctx.str(p, "label", env)
        val minVal = ctx.num(p, "min", env) ?: 0.0
        val maxVal = ctx.num(p, "max", env) ?: 100.0
        val ranges = ArrayList<CirRangeBarView.Range>()
        p.optJSONArray("ranges")?.let { arr ->
            for (i in 0 until arr.length()) {
                val r = arr.optJSONObject(i) ?: continue
                val start = ctx.num(r, "start", env) ?: ctx.num(r, "from", env) ?: minVal
                val end = ctx.num(r, "end", env) ?: ctx.num(r, "to", env) ?: maxVal
                val tone = r.opt("tone") as? String ?: "brand"
                ranges.add(CirRangeBarView.Range(start, end, t.toneColor(tone)))
            }
        }
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        if (!label.isNullOrBlank()) {
            box.addView(TextView(context).apply {
                text = label
                t.applyType(this, Level.MINI, DesignFonts.medium)
                setTextColor(t.textTertiary)
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = t.dp(4f)
            })
        }
        box.addView(CirRangeBarView(context, t, minVal, maxVal, ranges))
        return box
    }

    /** Formats `props.time` (fallback `env.nowMs`), `props.tz`, and `props.showSeconds || clock == "1s"`. */
    private fun renderClock(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val tzName = ctx.str(p, "tz", env)
        val zone = tzName?.let { runCatching { ZoneId.of(it) }.getOrNull() } ?: ZoneId.systemDefault()
        val showSeconds = ctx.bool(p, "showSeconds", env, default = false) || ctx.payload.clock == "1s"
        val formatter = DateTimeFormatter.ofPattern(if (showSeconds) "HH:mm:ss" else "HH:mm", Locale.getDefault()).withZone(zone)
        fun formatFor(curEnv: CirVm.Env): String {
            val label = ctx.str(p, "label", curEnv)
            val ms = ctx.num(p, "time", curEnv)?.toLong() ?: curEnv.nowMs
            val formatted = runCatching { formatter.format(Instant.ofEpochMilli(ms)) }.getOrElse { "" }
            return if (!label.isNullOrBlank()) "$label · $formatted" else formatted
        }
        val tv = TextView(context).apply {
            text = formatFor(env)
            t.applyType(this, Level.MINI, DesignFonts.medium, tabular = true)
            setTextColor(t.textSecondary)
        }
        val timeProp = p.opt("time")
        val dependsOnNow = timeProp == null || timeProp === JSONObject.NULL ||
            exprUsesNow(ctx.payload, timeProp) || exprUsesNow(ctx.payload, p.opt("label"))
        if (ctx.payload.clock != "none" && dependsOnNow) {
            clockUpdaters.add { tv.text = formatFor(env.copy(nowMs = nowMs, state = state)) }
        }
        return tv
    }

    private fun renderSvg(ctx: RenderCtx, node: CirNode): View? {
        val p = node.props
        val vb = CirContract.parseViewBox(p.opt("viewBox")) ?: return null
        val shapes = p.optJSONArray("shapes") ?: return null
        return CirSvgView(context, ctx.theme, vb, shapes).apply {
            contentDescription = p.opt("ariaLabel") as? String
        }
    }

    /** Canvas-clipped rounded media image ensuring crisp concentric 12dp corners in both HW and SW renderers. */
    private class RoundedMediaImageView(context: Context, private val radiusPx: Float) :
        androidx.appcompat.widget.AppCompatImageView(context) {
        private val clipPath = Path()
        private val clipRect = RectF()

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            clipPath.reset()
            clipRect.set(0f, 0f, w.toFloat(), h.toFloat())
            clipPath.addRoundRect(clipRect, radiusPx, radiusPx, Path.Direction.CW)
        }

        override fun onDraw(canvas: Canvas) {
            val save = canvas.save()
            canvas.clipPath(clipPath)
            super.onDraw(canvas)
            canvas.restoreToCount(save)
        }
    }

    private fun renderMedia(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View? {
        val t = ctx.theme
        val p = node.props
        val src = p.opt("src") as? String ?: return null
        if (!CirContract.isSafeMediaSrc(src)) return null
        val alt = ctx.str(p, "alt", env)
        val caption = ctx.str(p, "caption", env)
        val aspectH = when (env.size) {
            CirSize.SMALL -> 72f
            CirSize.MEDIUM -> 88f
            CirSize.LARGE -> 132f
            else -> 180f
        }
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        val cornerRadiusDp = if (env.size.isTile) 10f else 12f
        val img = RoundedMediaImageView(context, t.dpf(cornerRadiusDp)).apply {
            scaleType = ImageView.ScaleType.CENTER_CROP
            background = t.roundedBg(t.bgTertiary, cornerRadiusDp)
            contentDescription = alt ?: caption
        }
        val hPx = t.dp(aspectH)
        box.addView(img, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, hPx))
        if (enableMediaLoading) {
            CirMediaLoader.bind(context, activeScope(), img, src, t.dp(320f), hPx, accountId)?.let(mediaJobs::add)
        }
        if (!caption.isNullOrBlank()) {
            box.addView(TextView(context).apply {
                text = caption
                t.applyType(this, Level.MICRO, DesignFonts.regular)
                setTextColor(t.textTertiary)
                maxLines = 2
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                topMargin = t.dp(4f)
            })
        }
        return box
    }

    private fun resolvePeople(ctx: RenderCtx, arr: JSONArray?, env: CirVm.Env): List<Pair<String, String?>> {
        arr ?: return emptyList()
        val out = ArrayList<Pair<String, String?>>()
        for (i in 0 until min(arr.length(), 8)) {
            when (val el = arr.opt(i)) {
                is String -> out.add(el to null)
                is JSONObject -> {
                    if (el.has("\$expr")) {
                        val v = CirVm.toStr(ctx.evalProp(el, env))
                        if (v.isNotEmpty()) out.add(v to null)
                    } else {
                        val name = ctx.str(el, "name", env).orEmpty()
                        val src = (el.opt("src") as? String)?.takeIf { CirContract.isSafeMediaSrc(it) }
                        if (name.isNotEmpty() || src != null) out.add(name to src)
                    }
                }
            }
        }
        return out
    }

    private fun buildFaces(t: CirTheme, people: List<Pair<String, String?>>): View {
        val shown = people.take(3)
        val extra = (people.size - shown.size).coerceAtLeast(0)
        val sz = t.dp(22f)
        val ring = t.dp(2f)
        val overlap = t.dp(4f)
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            // Keep view.alpha == 1f so hardware RenderNode never clips overlapping separation rings.
            clipChildren = false
        }
        for ((idx, person) in shown.withIndex()) {
            val (name, src) = person
            val frame = FrameLayout(context).apply {
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(t.faceTint(name))
                    setStroke(ring, t.cardBg)
                }
                setPadding(ring, ring, ring, ring)
            }
            val initials = name.trim().split(Regex("\\s+")).take(2).mapNotNull { it.firstOrNull()?.uppercaseChar() }.joinToString("")
            frame.addView(TextView(context).apply {
                text = initials.ifEmpty { "?" }
                typeface = DesignFonts.inter(context, DesignFonts.semibold)
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 8.5f)
                includeFontPadding = false
                setTextColor(Color.WHITE)
                gravity = Gravity.CENTER
            }, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT, Gravity.CENTER))
            if (src != null) {
                val iv = RoundedMediaImageView(context, sz / 2f).apply {
                    scaleType = ImageView.ScaleType.CENTER_CROP
                }
                frame.addView(iv, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.MATCH_PARENT))
                if (enableMediaLoading) {
                    CirMediaLoader.bind(context, activeScope(), iv, src, sz, sz, accountId)?.let(mediaJobs::add)
                }
            }
            row.addView(frame, LinearLayout.LayoutParams(sz, sz).apply {
                if (idx > 0) marginStart = -overlap
            })
        }
        if (extra > 0) {
            row.addView(TextView(context).apply {
                text = "+$extra"
                typeface = DesignFonts.inter(context, DesignFonts.semibold)
                fontFeatureSettings = "tnum"
                setTextSize(TypedValue.COMPLEX_UNIT_SP, 8.5f)
                includeFontPadding = false
                setTextColor(t.textSecondary)
                gravity = Gravity.CENTER
                background = GradientDrawable().apply {
                    shape = GradientDrawable.OVAL
                    setColor(t.bgQuaternary)
                    setStroke(ring, t.cardBg)
                }
            }, LinearLayout.LayoutParams(sz, sz).apply { marginStart = -overlap })
        }
        return row
    }

    private fun renderLinkCard(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View? {
        val t = ctx.theme
        val p = node.props
        val href = ctx.str(p, "href", env) ?: return null
        if (!CirContract.isSafeHttpsUrl(href)) return null
        val title = ctx.str(p, "title", env) ?: href
        val detail = ctx.str(p, "detail", env) ?: runCatching { java.net.URI(href).host }.getOrNull()
        val card = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = t.dp(48f)
            background = t.roundedBg(t.bgSecondary, 12f, t.borderPrimary, 0.75f)
            setPadding(t.dp(12f), t.dp(10f), t.dp(12f), t.dp(10f))
            setOnClickListener { callbacks.onOpenUrl(href) }
        }
        val col = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        col.addView(TextView(context).apply {
            text = title
            t.applyType(this, Level.SMALL, DesignFonts.medium)
            setTextColor(t.textPrimary)
            maxLines = 1
            ellipsize = TextUtils.TruncateAt.END
        })
        if (!detail.isNullOrBlank()) {
            col.addView(TextView(context).apply {
                text = detail
                t.applyType(this, Level.MINI, DesignFonts.regular)
                setTextColor(t.textTertiary)
                maxLines = 1
                ellipsize = TextUtils.TruncateAt.END
            })
        }
        card.addView(col, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        card.addView(TextView(context).apply {
            text = "↗"
            t.applyType(this, Level.SMALL, DesignFonts.medium)
            setTextColor(t.textTertiary)
        }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
            marginStart = t.dp(8f)
        })
        return card
    }

    private fun renderDiff(ctx: RenderCtx, node: CirNode, env: CirVm.Env, depth: Int, path: String): View {
        val t = ctx.theme
        val p = node.props
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        ctx.str(p, "title", env)?.let { title ->
            box.addView(TextView(context).apply {
                text = title
                t.applyType(this, Level.MINI, DesignFonts.medium)
                setTextColor(t.textTertiary)
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                bottomMargin = t.dp(4f)
            })
        }
        val segments = p.optJSONArray("segments")
        if (segments != null) {
            for (i in 0 until segments.length()) {
                val seg = segments.optJSONObject(i) ?: continue
                val kind = seg.optString("kind")
                val text = seg.optString("text")
                val bg = when (kind) {
                    "add", "added" -> t.toneSoftBg("success")
                    "del", "remove", "removed" -> t.toneSoftBg("error")
                    else -> Color.TRANSPARENT
                }
                val fg = when (kind) {
                    "add", "added" -> t.success
                    "del", "remove", "removed" -> t.error
                    else -> t.textSecondary
                }
                val prefix = when (kind) {
                    "add", "added" -> "+ "
                    "del", "remove", "removed" -> "− "
                    else -> "  "
                }
                box.addView(TextView(context).apply {
                    this.text = "$prefix$text"
                    t.applyType(this, Level.MINI, DesignFonts.regular)
                    typeface = Typeface.MONOSPACE
                    setTextColor(fg)
                    setBackgroundColor(bg)
                    setPadding(t.dp(6f), t.dp(2f), t.dp(6f), t.dp(2f))
                })
            }
        } else if (node.children.size >= 2) {
            val prevRoom = ctx.scopeRoomPx
            val prevLead = ctx.scopeLeadWidthPx
            val prevMetricSp = ctx.metricSharedSp
            val prevMetricHideUnit = ctx.metricHideUnit
            ctx.metricSharedSp = null
            ctx.metricHideUnit = false
            val outerRoom = if (prevRoom > 0) prevRoom else defaultScopeRoomPx(t, env.size)
            val isSplit = p.optString("mode") == "split"
            val paneRoom = if (isSplit) max(1, (outerRoom - t.dp(8f)) / 2) else outerRoom
            for (slot in 0..1) {
                val childIdx = node.children[slot]
                val childNode = ctx.payload.nodes.getOrNull(childIdx)
                val panePath = "$path.d$slot"
                ctx.scopeRoomPx = paneRoom
                ctx.scopeLeadWidthPx = childNode?.let {
                    computeScopeLeadWidthPx(ctx, it, panePath, env, paneRoom, includeSelf = true)
                } ?: 0
                renderNode(ctx, childIdx, env, depth + 1, panePath)?.let { paneView ->
                    if (slot == 0) {
                        box.addView(paneView)
                    } else {
                        box.addView(paneView, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                            topMargin = t.dp(6f)
                        })
                    }
                }
            }
            ctx.scopeRoomPx = prevRoom
            ctx.scopeLeadWidthPx = prevLead
            ctx.metricSharedSp = prevMetricSp
            ctx.metricHideUnit = prevMetricHideUnit
        }
        return box
    }

    /** Single-line horizontally scrollable Tabs using `:scroll`'s [ScrollContainer]. */
    private fun renderTabs(ctx: RenderCtx, node: CirNode, path: String, env: CirVm.Env, depth: Int): View {
        val t = ctx.theme
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val tabEntries = node.children.mapIndexedNotNull { origIdx, idx ->
            val tab = ctx.payload.nodes.getOrNull(idx)?.takeIf { it.type == "Tab" } ?: return@mapIndexedNotNull null
            if (tab.whenExpr != null && !CirVm.toBool(CirVm.evalExpr(ctx.payload, tab.whenExpr, env).value)) return@mapIndexedNotNull null
            origIdx to tab
        }
        if (tabEntries.isEmpty()) return View(context)

        val tabIds = tabEntries.map { (origIdx, tab) -> tab.props.optString("id").ifEmpty { "tab_$origIdx" } }
        val localKey = "tabs:${p.optString("id").ifEmpty { path }}"
        val activeId = when {
            bindKey != null && state[bindKey] != null -> CirVm.toStr(state[bindKey]!!)
            localState.tabs[localKey] != null -> localState.tabs[localKey]!!
            p.optString("active").isNotEmpty() -> p.optString("active")
            else -> tabIds.first()
        }.let { id -> if (id in tabIds) id else tabIds.first() }

        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        val strip = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            background = t.roundedBg(t.pillBg, 10f)
            setPadding(t.dp(3f), t.dp(3f), t.dp(3f), t.dp(3f))
        }
        for ((i, entry) in tabEntries.withIndex()) {
            val tab = entry.second
            val id = tabIds[i]
            val selected = id == activeId
            val label = ctx.str(tab.props, "label", env).orEmpty()
            val badge = ctx.str(tab.props, "badge", env)
            val pill = TextView(context).apply {
                text = if (!badge.isNullOrBlank()) "$label $badge" else label
                t.applyType(this, Level.MINI, if (selected) DesignFonts.semibold else DesignFonts.medium)
                setTextColor(if (selected) t.textPrimary else t.textTertiary)
                background = if (selected) t.roundedBg(t.cardBg, 8f) else null
                setPadding(t.dp(12f), t.dp(7f), t.dp(12f), t.dp(7f))
                gravity = Gravity.CENTER
                maxLines = 1
                setOnClickListener {
                    if (bindKey != null) {
                        commitBoundControl(bindKey, CirValue.Str(id), node.onChange, env)
                    } else {
                        localState.tabs[localKey] = id
                        if (node.onChange != null) {
                            commitBoundControl(null, CirValue.Str(id), node.onChange, env, rebuildUi = false)
                        }
                        rebuild()
                        callbacks.onLayoutChanged()
                    }
                }
            }
            strip.addView(pill, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (i > 0) marginStart = t.dp(2f)
            })
        }
        // yieldsWhenContentFits MUST stay false so short tab strips still receive ACTION_DOWN clicks.
        val scroller = ScrollContainer(context).apply {
            orientation = ScrollContainer.HORIZONTAL
            yieldsWhenContentFits = false
            addView(strip, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT))
        }
        box.addView(scroller, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
            bottomMargin = t.dp(8f)
        })

        val activeIdx = tabIds.indexOf(activeId)
        val (activeOrigIdx, activeTab) = tabEntries[activeIdx]
        val bodyGap = t.dp(8f)
        val prevMetricSp = ctx.metricSharedSp
        val prevMetricHideUnit = ctx.metricHideUnit
        ctx.metricSharedSp = null
        ctx.metricHideUnit = false
        val bodyViews = expandChildren(ctx, activeTab, env, depth, "$path.t$activeOrigIdx")
        ctx.metricSharedSp = prevMetricSp
        ctx.metricHideUnit = prevMetricHideUnit
        for ((idx, child) in bodyViews.withIndex()) {
            box.addView(child, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                if (idx > 0) topMargin = bodyGap
            })
        }
        return box
    }

    private fun renderCollapse(ctx: RenderCtx, node: CirNode, path: String, env: CirVm.Env, depth: Int): View {
        val t = ctx.theme
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val localKey = "collapse:$path"
        val isOpen = isCollapseOpen(node, path)
        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        val head = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = t.dp(44f)
            setPadding(0, t.dp(6f), 0, t.dp(6f))
            setOnClickListener {
                if (bindKey != null) {
                    commitBoundControl(bindKey, CirValue.Bool(!isOpen), node.onChange, env)
                } else {
                    localState.collapse[localKey] = !isOpen
                    if (node.onChange != null) {
                        commitBoundControl(null, CirValue.Bool(!isOpen), node.onChange, env, rebuildUi = false)
                    }
                    rebuild()
                    callbacks.onLayoutChanged()
                }
            }
        }
        head.addView(TextView(context).apply {
            text = ctx.str(p, "title", env).orEmpty()
            t.applyType(this, Level.SMALL, DesignFonts.medium)
            setTextColor(t.textPrimary)
        }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        head.addView(TextView(context).apply {
            text = if (isOpen) "▾" else "▸"
            t.applyType(this, Level.SMALL, DesignFonts.medium)
            setTextColor(t.textTertiary)
        })
        box.addView(head)
        if (isOpen) {
            val prevMetricSp = ctx.metricSharedSp
            val prevMetricHideUnit = ctx.metricHideUnit
            ctx.metricSharedSp = null
            ctx.metricHideUnit = false
            val bodyViews = expandChildren(ctx, node, env, depth, "$path.col")
            ctx.metricSharedSp = prevMetricSp
            ctx.metricHideUnit = prevMetricHideUnit
            for (child in bodyViews) {
                box.addView(child, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                    topMargin = t.dp(6f)
                })
            }
        }
        return box
    }

    private fun renderButton(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View? {
        if ((env.size == CirSize.EXPANDED && isPureExpandHandler(ctx.payload, node.onPress)) ||
            (callbacks.onRefresh == null && isPureRefreshHandler(ctx.payload, node.onPress))
        ) {
            return null
        }
        val t = ctx.theme
        val p = node.props
        val label = ctx.str(p, "label", env).orEmpty()
        val variant = p.optString("variant").ifEmpty { "secondary" }
        val (bg, fg, stroke) = when (variant) {
            "primary" -> Triple(t.brand, Color.WHITE, Color.TRANSPARENT)
            "danger" -> Triple(t.error, Color.WHITE, Color.TRANSPARENT)
            "ghost" -> Triple(Color.TRANSPARENT, t.textPrimary, Color.TRANSPARENT)
            else -> Triple(t.bgSecondary, t.textPrimary, t.borderPrimary)
        }
        return TextView(context).apply {
            text = label
            t.applyType(this, Level.MINI, DesignFonts.semibold)
            setTextColor(fg)
            gravity = Gravity.CENTER
            minHeight = t.dp(40f)
            background = t.roundedBg(bg, 10f, stroke, if (stroke != Color.TRANSPARENT) 0.75f else 0f)
            setPadding(t.dp(14f), t.dp(8f), t.dp(14f), t.dp(8f))
            maxLines = 1
            isClickable = node.onPress != null
            setOnClickListener { invokeHandler(node.onPress, env) }
        }
    }

    private fun renderToggle(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val style = p.optString("style")
        val checked = bindKey != null && CirVm.toBool(state[bindKey] ?: CirValue.Bool(false))
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = t.dp(44f)
            setPadding(0, t.dp(5f), 0, t.dp(5f))
            setOnClickListener {
                commitBoundControl(bindKey, CirValue.Bool(!checked), node.onChange ?: node.onPress, env)
            }
        }
        row.addView(TextView(context).apply {
            text = ctx.str(p, "label", env).orEmpty()
            t.applyType(this, Level.SMALL, DesignFonts.regular)
            setTextColor(t.textPrimary)
        }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        if (style == "switch") {
            val trackW = t.dp(38f)
            val trackH = t.dp(22f)
            val thumbSz = t.dp(18f)
            val pad = t.dp(2f)
            val track = FrameLayout(context).apply {
                background = t.roundedBg(if (checked) t.brand else t.bgQuaternary, 99f)
                setPadding(pad, pad, pad, pad)
                addView(View(context).apply {
                    background = GradientDrawable().apply { shape = GradientDrawable.OVAL; setColor(Color.WHITE) }
                }, FrameLayout.LayoutParams(thumbSz, thumbSz, if (checked) Gravity.END or Gravity.CENTER_VERTICAL else Gravity.START or Gravity.CENTER_VERTICAL))
            }
            row.addView(track, LinearLayout.LayoutParams(trackW, trackH))
        } else {
            row.addView(TextView(context).apply {
                text = if (checked) "✓" else ""
                t.applyType(this, Level.MICRO, DesignFonts.semibold)
                setTextColor(Color.WHITE)
                gravity = Gravity.CENTER
                background = t.roundedBg(if (checked) t.brand else t.pillBg, 6f, if (checked) Color.TRANSPARENT else t.borderPrimary, 1f)
            }, LinearLayout.LayoutParams(t.dp(20f), t.dp(20f)))
        }
        return row
    }

    private fun renderSegmented(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val current = bindKey?.let { state[it] }?.let(CirVm::toStr).orEmpty()
        val opts = p.optJSONArray("options") ?: JSONArray()
        val strip = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            background = t.roundedBg(t.pillBg, 10f)
            setPadding(t.dp(3f), t.dp(3f), t.dp(3f), t.dp(3f))
        }
        for (i in 0 until opts.length()) {
            val o = opts.optJSONObject(i) ?: continue
            val value = o.optString("value")
            val label = ctx.str(o, "label", env).orEmpty()
            val selected = value == current
            strip.addView(TextView(context).apply {
                text = label
                t.applyType(this, Level.MINI, if (selected) DesignFonts.semibold else DesignFonts.medium)
                setTextColor(if (selected) t.textPrimary else t.textTertiary)
                gravity = Gravity.CENTER
                minHeight = t.dp(36f)
                background = if (selected) t.roundedBg(t.cardBg, 8f) else null
                setPadding(t.dp(10f), t.dp(5f), t.dp(10f), t.dp(5f))
                maxLines = 1
                setOnClickListener {
                    commitBoundControl(bindKey, CirValue.Str(value), node.onChange, env)
                }
            }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        }
        return strip
    }

    private fun renderStepper(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val minVal = p.optDouble("min", 0.0)
        val maxVal = p.optDouble("max", 100.0)
        val step = p.optDouble("step", 1.0).coerceAtLeast(1e-6)
        val unit = ctx.str(p, "unit", env).orEmpty()
        val cur = bindKey?.let { state[it] }?.let(CirVm::toNum) ?: minVal
        val row = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = t.dp(48f)
        }
        row.addView(TextView(context).apply {
            text = ctx.str(p, "label", env).orEmpty()
            t.applyType(this, Level.SMALL, DesignFonts.regular)
            setTextColor(t.textPrimary)
        }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val touch48 = t.dp(48f)
        fun stepButton(glyph: String, action: () -> Unit): FrameLayout {
            val visual = TextView(context).apply {
                text = glyph
                t.applyType(this, Level.SMALL, DesignFonts.semibold)
                setTextColor(t.textPrimary)
                gravity = Gravity.CENTER
                background = t.roundedBg(t.pillBg, 8f)
            }
            return FrameLayout(context).apply {
                isClickable = true
                layoutParams = LinearLayout.LayoutParams(touch48, touch48)
                addView(visual, FrameLayout.LayoutParams(t.dp(36f), t.dp(36f), Gravity.CENTER))
                setOnClickListener { action() }
            }
        }
        val dec = stepButton("−") {
            commitBoundControl(bindKey, CirValue.Num(max(minVal, CirVm.cleanNum(cur - step))), node.onChange, env)
        }
        val valView = TextView(context).apply {
            text = "${CirVm.formatFiniteNumber(cur)}$unit"
            t.applyType(this, Level.SMALL, DesignFonts.semibold, tabular = true)
            setTextColor(t.textPrimary)
            setPadding(t.dp(6f), 0, t.dp(6f), 0)
        }
        val inc = stepButton("+") {
            commitBoundControl(bindKey, CirValue.Num(min(maxVal, CirVm.cleanNum(cur + step))), node.onChange, env)
        }
        row.addView(dec)
        row.addView(valView)
        row.addView(inc)
        return row
    }

    /** Discrete-step slider mapped to `((max - min) / step)` steps so every integer step (e.g. 0..2000) is reachable. */
    private fun renderSlider(ctx: RenderCtx, node: CirNode, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val minVal = p.optDouble("min", 0.0)
        val maxVal = p.optDouble("max", 100.0).let { if (it <= minVal) minVal + 1.0 else it }
        val step = p.optDouble("step", 1.0).coerceAtLeast(1e-6)
        val unit = ctx.str(p, "unit", env).orEmpty()
        val cur = (bindKey?.let { state[it] }?.let(CirVm::toNum) ?: minVal).coerceIn(minVal, maxVal)

        val box = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        val head = LinearLayout(context).apply { orientation = LinearLayout.HORIZONTAL }
        head.addView(TextView(context).apply {
            text = ctx.str(p, "label", env).orEmpty()
            t.applyType(this, Level.MINI, DesignFonts.medium)
            setTextColor(t.textSecondary)
        }, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        val valLabel = TextView(context).apply {
            text = "${CirVm.formatFiniteNumber(cur)}$unit"
            t.applyType(this, Level.MINI, DesignFonts.semibold, tabular = true)
            setTextColor(t.textPrimary)
        }
        head.addView(valLabel)
        box.addView(head)

        val steps = ((maxVal - minVal) / step).roundToInt().coerceIn(1, 1_000_000)
        var latestValue = cur
        box.addView(SeekBar(context).apply {
            max = steps
            progress = ((cur - minVal) / step).roundToInt().coerceIn(0, steps)
            setOnSeekBarChangeListener(object : SeekBar.OnSeekBarChangeListener {
                override fun onProgressChanged(seekBar: SeekBar?, progress: Int, fromUser: Boolean) {
                    if (!fromUser) return
                    val snapped = (minVal + progress * step).coerceIn(minVal, maxVal)
                    latestValue = CirVm.cleanNum(snapped)
                    valLabel.text = "${CirVm.formatFiniteNumber(latestValue)}$unit"
                    commitBoundControl(bindKey, CirValue.Num(latestValue), node.onChange, env, rebuildUi = false)
                }
                override fun onStartTrackingTouch(seekBar: SeekBar?) = Unit
                override fun onStopTrackingTouch(seekBar: SeekBar?) {
                    rebuild()
                }
            })
        })
        return box
    }

    /**
     * Reuses each node instance's live [EditText] across rebuilds keyed by `(path, nodeIdx, bind)` so sibling
     * same-bind Inputs and `each` loop Inputs never collide, while refreshing `hint`, `onChange`, and `env`.
     */
    private fun renderInput(ctx: RenderCtx, nodeIdx: Int, node: CirNode, path: String, env: CirVm.Env): View {
        val t = ctx.theme
        val p = node.props
        val bindKey = p.opt("bind") as? String
        val initial = bindKey?.let { state[it] }?.let(CirVm::toStr).orEmpty()
        val placeholder = ctx.str(p, "placeholder", env).orEmpty()
        val inputKey = "$path#$nodeIdx#${bindKey.orEmpty()}"
        val existing = liveInputs[inputKey]
        if (existing != null) {
            val (et, binding) = existing
            (et.parent as? ViewGroup)?.removeView(et)
            binding.bindKey = bindKey
            binding.onChange = node.onChange
            binding.env = env
            if (et.hint?.toString().orEmpty() != placeholder) {
                et.hint = placeholder
            }
            if (et.text?.toString().orEmpty() != initial) {
                updatingInputProgrammatically = true
                try {
                    et.setText(initial)
                    et.setSelection(initial.length)
                } finally {
                    updatingInputProgrammatically = false
                }
            }
            return et
        }
        val binding = InputBinding(bindKey, node.onChange, env)
        val et = EditText(context).apply {
            tag = inputKey
            hint = placeholder
            setText(initial)
            t.applyType(this, Level.SMALL, DesignFonts.regular)
            setTextColor(t.textPrimary)
            setHintTextColor(t.textQuaternary)
            minHeight = t.dp(44f)
            background = t.roundedBg(t.bgSecondary, 10f, t.borderPrimary, 0.75f)
            setPadding(t.dp(10f), t.dp(8f), t.dp(10f), t.dp(8f))
            doAfterTextChanged { editable ->
                if (updatingInputProgrammatically) return@doAfterTextChanged
                val next = editable?.toString().orEmpty()
                val activeBind = binding.bindKey
                val cur = activeBind?.let { state[it] }?.let(CirVm::toStr).orEmpty()
                if (activeBind != null && next == cur) return@doAfterTextChanged
                commitBoundControl(activeBind, CirValue.Str(next), binding.onChange, binding.env, rebuildUi = true)
            }
        }
        liveInputs[inputKey] = et to binding
        return et
    }

    /** Lightweight wrapping flex row for `Row(wrap = true)`. */
    private class WrapRowLayout(context: Context, private val hGap: Int, private val vGap: Int) : ViewGroup(context) {
        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val maxW = MeasureSpec.getSize(widthMeasureSpec)
            val childWidthSpec = MeasureSpec.makeMeasureSpec(maxW, MeasureSpec.AT_MOST)
            val childHeightSpec = MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED)
            var lineW = 0
            var lineH = 0
            var totalH = 0
            var maxLineW = 0
            for (i in 0 until childCount) {
                val child = getChildAt(i)
                if (child.visibility == GONE) continue
                child.measure(childWidthSpec, childHeightSpec)
                val cw = child.measuredWidth
                val ch = child.measuredHeight
                if (lineW > 0 && lineW + hGap + cw > maxW) {
                    totalH += lineH + vGap
                    maxLineW = max(maxLineW, lineW)
                    lineW = cw
                    lineH = ch
                } else {
                    if (lineW > 0) lineW += hGap
                    lineW += cw
                    lineH = max(lineH, ch)
                }
            }
            totalH += lineH
            maxLineW = max(maxLineW, lineW)
            setMeasuredDimension(resolveSize(maxLineW, widthMeasureSpec), resolveSize(totalH, heightMeasureSpec))
        }

        override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
            val maxW = r - l
            var x = 0
            var y = 0
            var lineH = 0
            for (i in 0 until childCount) {
                val child = getChildAt(i)
                if (child.visibility == GONE) continue
                val cw = child.measuredWidth
                val ch = child.measuredHeight
                if (x > 0 && x + hGap + cw > maxW) {
                    y += lineH + vGap
                    x = 0
                    lineH = 0
                }
                if (x > 0) x += hGap
                child.layout(x, y, x + cw, y + ch)
                x += cw
                lineH = max(lineH, ch)
            }
        }
    }

    private data class MetricEntry(
        val value: String,
        val unit: String?,
        val insetPadPx: Int,
    )

    private data class MetricGridPlan(
        val effectiveCols: Int,
        val colRoomPx: Int,
        val sharedSp: Float?,
        val hideInlineUnit: Boolean,
        val isPureMetricGrid: Boolean,
        val fitsAll: Boolean,
    )

    private fun metricValuePaint(ctx: RenderCtx, sp: Float): TextPaint {
        val key = (sp * 10f).toInt()
        ctx.metricPaintCache[key]?.let { return it }
        val base = ctx.metricBasePaint ?: TextPaint(TextView(context).paint).also { ctx.metricBasePaint = it }
        val tp = TextPaint(base).apply {
            typeface = DesignFonts.inter(context, DesignFonts.semibold)
            fontFeatureSettings = "tnum"
            textSize = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, sp, resources.displayMetrics)
            letterSpacing = -0.02f
        }
        ctx.metricPaintCache[key] = tp
        return tp
    }

    private fun metricUnitPaint(ctx: RenderCtx): TextPaint {
        ctx.metricUnitPaint?.let { return it }
        val probe = TextView(context)
        ctx.theme.applyType(probe, Level.SMALL, DesignFonts.medium, tabular = true)
        val tp = TextPaint(probe.paint)
        ctx.metricUnitPaint = tp
        return tp
    }

    private fun measureMetricValuePx(ctx: RenderCtx, text: String, sp: Float): Int {
        if (text.isEmpty()) return 0
        val key = "v:${(sp * 10f).toInt()}:$text"
        ctx.metricWidthCache[key]?.let { return it }
        val measured = ceil(metricValuePaint(ctx, sp).measureText(text)).toInt() + 1
        if (ctx.metricWidthCache.size >= 512) ctx.metricWidthCache.clear()
        ctx.metricWidthCache[key] = measured
        return measured
    }

    private fun measureMetricUnitPx(ctx: RenderCtx, unit: String): Int {
        val trimmed = unit.trim()
        if (trimmed.isEmpty()) return 0
        val key = "u:$trimmed"
        ctx.metricWidthCache[key]?.let { return it }
        val measured = ceil(metricUnitPaint(ctx).measureText(trimmed)).toInt() + 1
        if (ctx.metricWidthCache.size >= 512) ctx.metricWidthCache.clear()
        ctx.metricWidthCache[key] = measured
        return measured
    }

    private fun maxMetricSp(size: CirSize, cols: Int): Float =
        if (size == CirSize.SMALL || cols >= 2) 24f else 30f

    private fun collectGridMetrics(
        ctx: RenderCtx,
        gridNode: CirNode,
        env: CirVm.Env,
    ): Pair<List<MetricEntry>, Boolean> {
        val metrics = ArrayList<MetricEntry>()
        var isPure = true
        var visited = 0
        val insetPadPx = ctx.theme.dp(if (ctx.compact) 10f else 12f) * 2

        fun visit(nodeIdx: Int, curEnv: CirVm.Env, curInsetPadPx: Int, depth: Int) {
            if (depth > CirContract.MAX_DEPTH || visited >= CirContract.MAX_RENDERED_NODES) return
            val node = ctx.payload.nodes.getOrNull(nodeIdx) ?: return
            visited += 1
            if (node.whenExpr != null && !CirVm.toBool(CirVm.evalExpr(ctx.payload, node.whenExpr, curEnv).value)) {
                return
            }
            when (node.type) {
                "Metric" -> {
                    val value = ctx.str(node.props, "value", curEnv).orEmpty()
                    val unit = ctx.str(node.props, "unit", curEnv)?.trim()?.takeIf { it.isNotEmpty() }
                    metrics.add(MetricEntry(value = value, unit = unit, insetPadPx = curInsetPadPx))
                }
                "Inset" -> {
                    val nextPad = curInsetPadPx + insetPadPx
                    for (ci in node.children) visit(ci, curEnv, nextPad, depth + 1)
                    node.each?.let { each ->
                        val listVal = CirVm.evalExpr(ctx.payload, each.listExpr, curEnv).value
                        if (listVal is CirValue.Arr) {
                            val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                            for (i in 0 until lim) {
                                visit(each.templateNode, curEnv.copy(item = listVal.items[i], index = i), nextPad, depth + 1)
                            }
                        }
                    }
                }
                "Stack" -> {
                    for (ci in node.children) visit(ci, curEnv, curInsetPadPx, depth + 1)
                    node.each?.let { each ->
                        val listVal = CirVm.evalExpr(ctx.payload, each.listExpr, curEnv).value
                        if (listVal is CirValue.Arr) {
                            val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                            for (i in 0 until lim) {
                                visit(each.templateNode, curEnv.copy(item = listVal.items[i], index = i), curInsetPadPx, depth + 1)
                            }
                        }
                    }
                }
                "Match" -> {
                    val cases = node.cases ?: return
                    val target = CirMatchResolver.resolve(cases, curEnv.size) ?: return
                    for (childIdx in target) visit(childIdx, curEnv, curInsetPadPx, depth + 1)
                }
                "Grid", "Row", "Tabs", "Surface", "Diff" -> {
                    isPure = false
                    return
                }
                else -> {
                    isPure = false
                    return
                }
            }
        }

        for (ci in gridNode.children) visit(ci, env, 0, 0)
        gridNode.each?.let { each ->
            val listVal = CirVm.evalExpr(ctx.payload, each.listExpr, env).value
            if (listVal is CirValue.Arr) {
                val lim = min(listVal.items.size, CirContract.MAX_LIST_ITEMS)
                for (i in 0 until lim) {
                    visit(each.templateNode, env.copy(item = listVal.items[i], index = i), 0, 0)
                }
            }
        }
        return metrics to (isPure && metrics.isNotEmpty())
    }

    private fun fitMetricEntries(
        ctx: RenderCtx,
        entries: List<MetricEntry>,
        colRoomPx: Int,
        maxSp: Float,
        includeUnit: Boolean,
    ): Pair<Float, Boolean> {
        val safetyPx = ctx.theme.dp(2f)
        val unitGapPx = ctx.theme.dp(3f)
        for (step in METRIC_FONT_STEPS) {
            if (step > maxSp) continue
            var allFit = true
            for (entry in entries) {
                val avail = max(1, colRoomPx - entry.insetPadPx - safetyPx)
                var needed = measureMetricValuePx(ctx, entry.value, step)
                if (includeUnit && !entry.unit.isNullOrBlank()) {
                    needed += unitGapPx + measureMetricUnitPx(ctx, entry.unit)
                }
                if (needed > avail) {
                    allFit = false
                    break
                }
            }
            if (allFit) return step to true
        }
        return METRIC_MIN_SP to false
    }

    private fun fitMetricEntriesProportional(
        ctx: RenderCtx,
        entries: List<MetricEntry>,
        colRoomPx: Int,
        includeUnit: Boolean,
    ): Pair<Float, Boolean> {
        val safetyPx = ctx.theme.dp(2f)
        val unitGapPx = ctx.theme.dp(3f)
        var minScale = 1f
        for (entry in entries) {
            val avail = max(1, colRoomPx - entry.insetPadPx - safetyPx)
            val needed = measureMetricValuePx(ctx, entry.value, METRIC_MIN_SP) +
                (if (includeUnit && !entry.unit.isNullOrBlank()) unitGapPx + measureMetricUnitPx(ctx, entry.unit) else 0)
            if (needed > avail) {
                minScale = min(minScale, avail.toFloat() / needed.toFloat())
            }
        }
        var sp = max(METRIC_EMERGENCY_MIN_SP, floor((METRIC_MIN_SP * minScale) * 2f) / 2f)
        while (sp > METRIC_EMERGENCY_MIN_SP) {
            var allFit = true
            for (entry in entries) {
                val avail = max(1, colRoomPx - entry.insetPadPx - safetyPx)
                val needed = measureMetricValuePx(ctx, entry.value, sp) +
                    (if (includeUnit && !entry.unit.isNullOrBlank()) unitGapPx + measureMetricUnitPx(ctx, entry.unit) else 0)
                if (needed > avail) {
                    allFit = false
                    break
                }
            }
            if (allFit) return sp to true
            sp = max(METRIC_EMERGENCY_MIN_SP, sp - 0.5f)
        }
        var fitsAtFloor = true
        for (entry in entries) {
            val avail = max(1, colRoomPx - entry.insetPadPx - safetyPx)
            val needed = measureMetricValuePx(ctx, entry.value, METRIC_EMERGENCY_MIN_SP) +
                (if (includeUnit && !entry.unit.isNullOrBlank()) unitGapPx + measureMetricUnitPx(ctx, entry.unit) else 0)
            if (needed > avail) {
                fitsAtFloor = false
                break
            }
        }
        return METRIC_EMERGENCY_MIN_SP to fitsAtFloor
    }

    private fun planRowMetrics(
        ctx: RenderCtx,
        rowNode: CirNode,
        env: CirVm.Env,
        childRoomPx: Int,
    ): Pair<Float, Boolean>? {
        val (metrics, _) = collectGridMetrics(ctx, rowNode, env)
        if (metrics.isEmpty()) return null
        val hasAnyUnit = metrics.any { !it.unit.isNullOrBlank() }
        val maxSp = 24f
        val (spWithUnit, fitsWithUnit) = fitMetricEntries(ctx, metrics, childRoomPx, maxSp, includeUnit = true)
        if (fitsWithUnit) return spWithUnit to false
        val (spNoUnit, fitsNoUnit) = if (hasAnyUnit) {
            fitMetricEntries(ctx, metrics, childRoomPx, maxSp, includeUnit = false)
        } else {
            spWithUnit to false
        }
        if (fitsNoUnit) return spNoUnit to hasAnyUnit
        val (emergSp, _) = fitMetricEntriesProportional(ctx, metrics, childRoomPx, includeUnit = false)
        return emergSp to hasAnyUnit
    }

    private fun fitSingleMetric(
        ctx: RenderCtx,
        value: String,
        unit: String?,
        roomPx: Int,
        size: CirSize,
    ): Pair<Float, Boolean> {
        val cleanUnit = unit?.trim()?.takeIf { it.isNotEmpty() }
        val entries = listOf(MetricEntry(value = value, unit = cleanUnit, insetPadPx = 0))
        val maxSp = maxMetricSp(size, cols = 1)
        val (spWithUnit, fitsWithUnit) = fitMetricEntries(ctx, entries, roomPx, maxSp, includeUnit = true)
        if (fitsWithUnit) return spWithUnit to false
        val (spNoUnit, fitsNoUnit) = if (cleanUnit != null) {
            fitMetricEntries(ctx, entries, roomPx, maxSp, includeUnit = false)
        } else {
            spWithUnit to false
        }
        if (fitsNoUnit) return spNoUnit to (cleanUnit != null)
        val (emergSp, _) = fitMetricEntriesProportional(ctx, entries, roomPx, includeUnit = false)
        return emergSp to (cleanUnit != null)
    }

    private fun planMetricGrid(
        ctx: RenderCtx,
        gridNode: CirNode,
        env: CirVm.Env,
        outerRoomPx: Int,
        gapPx: Int,
    ): MetricGridPlan {
        val maxCols = if (env.size == CirSize.SMALL) 2 else 4
        val initialCols = gridNode.props.optInt("cols", 2).coerceIn(1, maxCols)
        val initialColRoom = max(1, (outerRoomPx - gapPx * (initialCols - 1)) / initialCols)
        val (metrics, isPure) = collectGridMetrics(ctx, gridNode, env)
        if (metrics.isEmpty()) {
            return MetricGridPlan(
                effectiveCols = initialCols,
                colRoomPx = initialColRoom,
                sharedSp = null,
                hideInlineUnit = false,
                isPureMetricGrid = false,
                fitsAll = true,
            )
        }

        val hasAnyUnit = metrics.any { !it.unit.isNullOrBlank() }

        fun tryCols(cols: Int): MetricGridPlan? {
            val colRoom = max(1, (outerRoomPx - gapPx * (cols - 1)) / cols)
            val maxSp = maxMetricSp(env.size, cols)
            val (spWithUnit, fitsWithUnit) = fitMetricEntries(ctx, metrics, colRoom, maxSp, includeUnit = true)
            if (fitsWithUnit) {
                return MetricGridPlan(
                    effectiveCols = cols,
                    colRoomPx = colRoom,
                    sharedSp = spWithUnit,
                    hideInlineUnit = false,
                    isPureMetricGrid = isPure,
                    fitsAll = true,
                )
            }
            if (hasAnyUnit) {
                val (spNoUnit, fitsNoUnit) = fitMetricEntries(ctx, metrics, colRoom, maxSp, includeUnit = false)
                if (fitsNoUnit) {
                    return MetricGridPlan(
                        effectiveCols = cols,
                        colRoomPx = colRoom,
                        sharedSp = spNoUnit,
                        hideInlineUnit = true,
                        isPureMetricGrid = isPure,
                        fitsAll = true,
                    )
                }
            }
            return null
        }

        // Stage 1 & 2: try requested cols (with unit, then without inline unit).
        tryCols(initialCols)?.let { return it }

        // Stage 3a: 3/4-col Grid containing Metrics overflows at 12sp -> fold to 2 columns.
        if (initialCols >= 3) {
            tryCols(2)?.let { return it }
        }

        // Stage 3b: still overflows at 2 columns -> fold to 1 column.
        if (initialCols >= 2) {
            tryCols(1)?.let { return it }
        }

        // Stage 4: single-column proportional shrink down to 7sp so digits stay complete on line 0.
        val finalCols = 1
        val finalColRoom = max(1, outerRoomPx)
        val (emergSp, emergFits) = fitMetricEntriesProportional(ctx, metrics, finalColRoom, includeUnit = false)
        return MetricGridPlan(
            effectiveCols = finalCols,
            colRoomPx = finalColRoom,
            sharedSp = emergSp,
            hideInlineUnit = hasAnyUnit,
            isPureMetricGrid = isPure,
            fitsAll = emergFits,
        )
    }

    companion object {
        private val SPAN_START_RE = Regex("^(\\d{1,2}:\\d{2})\\s*[-–—~～至]")
        internal val METRIC_FONT_STEPS = floatArrayOf(36f, 30f, 24f, 20f, 18f, 15f, 13f, 12f)
        internal const val METRIC_MIN_SP = 12f
        internal const val METRIC_EMERGENCY_MIN_SP = 7f
    }
}

/**
 * Single-source `Match.cases` size fallback order aligned 1:1 with `MATCH_CASE_FALLBACK` in `viewTree.ts`.
 */
internal object CirMatchResolver {
    private val FALLBACKS: Map<CirSize, List<String>> = mapOf(
        CirSize.SMALL to listOf("small", "regular", "default"),
        CirSize.MEDIUM to listOf("medium", "regular", "small", "default", "large"),
        CirSize.LARGE to listOf("large", "default"),
        CirSize.EXPANDED to listOf("expanded", "default", "large"),
        CirSize.CHAT to listOf("chat", "default", "expanded", "large"),
    )

    fun resolve(cases: Map<String, List<Int>>, size: CirSize): List<Int>? {
        val order = FALLBACKS[size] ?: return null
        for (key in order) {
            cases[key]?.let { return it }
        }
        return null
    }
}
