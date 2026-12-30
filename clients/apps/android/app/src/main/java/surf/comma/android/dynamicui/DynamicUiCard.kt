package surf.comma.android.dynamicui

import android.app.Activity
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.ContextWrapper
import android.content.res.ColorStateList
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.activity.ComponentActivity
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import kotlin.math.max
import kotlin.math.roundToInt
import surf.comma.android.R
import surf.comma.android.chat.live.LiveRowKinds
import surf.comma.android.chat.live.QuestionText
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.render.ChatCardHeights
import surf.comma.android.chat.render.ChatCardRenderer
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.settings.color
import surf.comma.android.settings.roundRect
import surf.comma.android.ui.AppearanceStore
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.DesignTypography.Level

/**
 * The card's type and geometry, shared by the view and [DynamicUiCardLayout] so they cannot disagree. Read the
 * typography when it is made: a page makes its own after the scale is configured.
 */
internal class DynamicUiCardStyle(context: Context) {
    private val metrics = context.resources.displayMetrics
    private fun dp(value: Float): Int = (value * metrics.density).roundToInt()

    val summary: QuestionText = DesignTypography.size(Level.REGULAR).let { size ->
        QuestionText(
            TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, size.sp, metrics),
            TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_SP, size.lineHeightSp, metrics).roundToInt(),
            DesignFonts.inter(context, DesignFonts.regular),
        )
    }
    val padH = context.resources.getDimensionPixelSize(R.dimen.spacing_xl)
    val padV = dp(12f)
    val chevron = dp(20f)
    val chevronGap = dp(4f)
    val minHeight = dp(MIN_HEIGHT_DP)

    /** The summary's width in a card [cardWidthPx] wide. */
    fun textWidth(cardWidthPx: Int): Int = (cardWidthPx - padH * 2 - chevron - chevronGap).coerceAtLeast(1)

    /** The summary's height on its lines; the card is at least [minHeight] and centres a short summary in it. */
    fun textHeight(text: CharSequence, cardWidthPx: Int): Int = summary.height(text, textWidth(cardWidthPx))

    /** The inline CIR card's width in a row: all of it between the margins, on a wide screen up to a card's own most. */
    fun cardWidth(rowWidthPx: Int, sideMarginPx: Int): Int =
        (rowWidthPx - sideMarginPx * 2).coerceIn(0, dp(DynamicUiInlineStore.MAX_WIDTH_DP.toFloat()))

    fun cardHeight(textHeight: Int): Int = max(minHeight, textHeight + padV * 2)

    private companion object {
        const val MIN_HEIGHT_DP = 72f
    }
}

/**
 * Card heights known ahead of time: the native inline CIR card's measured height once loaded,
 * and the summary's until then (or for legacy script widgets).
 */
internal class DynamicUiCardLayout(private val activity: ComponentActivity) : ChatCardHeights {
    private val style = DynamicUiCardStyle(activity)

    override fun bodyHeightPx(message: ChatMessage, rowWidthPx: Int, sideMarginPx: Int): Int? {
        if (message.cardKind != LiveRowKinds.INTERACTIVE_SUMMARY) return null
        val width = (rowWidthPx - sideMarginPx * 2).coerceAtLeast(1)
        return style.cardHeight(style.textHeight(message.text, width))
    }

    override fun drawnHeightPx(message: ChatMessage, rowWidthPx: Int, sideMarginPx: Int): Int? {
        if (message.cardKind != LiveRowKinds.INTERACTIVE_SUMMARY) return null
        val target = DynamicUiTarget.decode(message.cardPayload) ?: return null
        val store = DynamicUiInlineStore.get()
        val key = store.key(activity, target, style.cardWidth(rowWidthPx, sideMarginPx), AppearanceStore.isNight(activity)) ?: return null
        store.ask(activity, target, key)
        return store.heightPx(key)
    }
}

/**
 * A message's generated UI in the transcript: rendered natively inline via [CirCardView] for CIR v1
 * and legacy v4/v5 payloads, or its summary + chevron until loaded (and for legacy script widgets).
 * Zero hidden WebView or static bitmap screenshot queue.
 */
internal class DynamicUiCardRenderer(override val viewType: Int) : ChatCardRenderer {
    override val kind = LiveRowKinds.INTERACTIVE_SUMMARY

    /** Used only where a page measures no [DynamicUiCardLayout]. */
    override fun bodyHeightDp(message: ChatMessage, cardWidthDp: Float) = CARD_HEIGHT_DP

    override fun create(context: Context): View = DynamicUiChatRow(context)

    override fun bind(view: View, item: PreparedChatMessage) = (view as DynamicUiChatRow).bind(item)

    private companion object {
        const val CARD_HEIGHT_DP = 72f
    }
}

internal class DynamicUiChatRow(context: Context) : FrameLayout(context) {
    /** What a press / expand does on this page; null leaves the card inert. */
    var hostOf: () -> ((DynamicUiTarget) -> Unit)? = { null }
    private val style = DynamicUiCardStyle(context)
    private val card = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        // Top, with the padding centring the text block: the chevron stays on the first line of a long summary.
        gravity = Gravity.TOP
        background = roundRect(context.color(R.color.token_bg_secondary), context.resources.getDimension(R.dimen.card_corner))
        setPadding(style.padH, 0, style.padH, 0)
        tactile()
    }
    private val summary = TextView(context).apply {
        style.summary.applyTo(this)
        setTextColor(context.color(R.color.token_text_primary))
    }
    /** Native Kotlin inline CIR card rendered directly in the transcript. */
    private val inlineCir = CirCardView(context).apply {
        visibility = INVISIBLE
    }

    private var following: Job? = null
    private var item: PreparedChatMessage? = null
    private var target: DynamicUiTarget? = null
    private var boundKey: DynamicUiInlineKey? = null
    private var boundEntry: DynamicUiInlineEntry? = null

    init {
        card.addView(summary, LinearLayout.LayoutParams(0, -2, 1f))
        card.addView(ImageView(context).apply {
            setImageResource(R.drawable.ic_settings_chevron)
            imageTintList = ColorStateList.valueOf(context.color(R.color.token_fg_quaternary))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }, LinearLayout.LayoutParams(style.chevron, style.chevron).apply {
            marginStart = style.chevronGap
            // Centred on the first line.
            topMargin = (style.summary.fontHeight - style.chevron) / 2
        })
        card.setOnClickListener { target?.let { hostOf()?.invoke(it) } }
        addView(card)
        addView(inlineCir)
    }

    fun bind(item: PreparedChatMessage) {
        this.item = item
        target = DynamicUiTarget.decode(item.message.cardPayload)
        summary.text = item.message.text
        card.isClickable = target != null
        card.isEnabled = target != null
        boundKey = null
        boundEntry = null
        requestLayout()
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        following = CoroutineScope(Dispatchers.Main.immediate).launch {
            DynamicUiInlineStore.get().version.collect { showInline() }
        }
    }

    override fun onDetachedFromWindow() {
        following?.cancel()
        following = null
        super.onDetachedFromWindow()
    }

    private fun showInline() {
        val current = item?.takeIf { measuredWidth > 0 } ?: return
        val currentTarget = target
        val store = DynamicUiInlineStore.get()
        val dark = AppearanceStore.isNight(context)
        val key = currentTarget?.let { store.key(context, it, style.cardWidth(measuredWidth, current.sideMarginPx), dark) }
        val placed = key != null && store.heightPx(key) == current.cellHeightPx - current.topMarginPx
        val entry = key?.takeIf { placed }?.let(store::entry)
        if (key != null) {
            activity()?.let { store.ask(it, currentTarget!!, key, seen = true) }
        }
        val showCir = placed && entry != null
        card.visibility = if (showCir) INVISIBLE else VISIBLE
        inlineCir.visibility = if (showCir) VISIBLE else INVISIBLE
        if (showCir && (boundKey != key || boundEntry != entry)) {
            val activeKey = key!!
            val activeEntry = entry!!
            boundKey = activeKey
            boundEntry = activeEntry
            val openHost = hostOf()
            inlineCir.contentDescription = current.message.text
            inlineCir.bind(
                payload = activeEntry.payload,
                size = CirSize.CHAT,
                state = activeEntry.state,
                nowMs = store.nowMs(),
                dark = dark,
                localState = store.localState(activeKey.stateKey),
                enableMediaLoading = true,
                accountId = store.activeAccountId(context),
                callbacks = CirCallbacks(
                    onStateChanged = { next -> store.saveState(context, activeKey.stateKey, activeEntry.payload, next) },
                    onCopy = { text ->
                        val cm = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                        cm?.setPrimaryClip(ClipData.newPlainText("comma", text))
                    },
                    onRequest = { text ->
                        val host = openHost ?: return@CirCallbacks
                        currentTarget?.let {
                            store.stageInlineEvent(it.id, DynamicUiEvent.Request(text))
                            host(it)
                        }
                    },
                    onOpenUrl = { url ->
                        val host = openHost ?: return@CirCallbacks
                        if (DynamicUiEvent.isOpenableLink(url)) {
                            currentTarget?.let {
                                store.stageInlineEvent(it.id, DynamicUiEvent.OpenLink(url))
                                host(it)
                            }
                        }
                    },
                    onExpand = { currentTarget?.let { openHost?.invoke(it) } },
                    onLayoutChanged = { store.localLayoutChanged(activeKey.stateKey) },
                ),
            )
            inlineCir.isClickable = openHost != null
            inlineCir.setOnClickListener(
                if (openHost != null) View.OnClickListener { currentTarget?.let(openHost::invoke) }
                else null
            )
        }
    }

    private fun activity(): ComponentActivity? =
        generateSequence(context) { (it as? ContextWrapper)?.baseContext }.firstOrNull { it is Activity } as? ComponentActivity

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val current = item
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val height = current?.cellHeightPx ?: 0
        setMeasuredDimension(width, height)
        showInline()
        val side = current?.sideMarginPx ?: 0
        val cardWidth = (width - side * 2).coerceAtLeast(0)
        val cardHeight = (height - (current?.topMarginPx ?: 0)).coerceAtLeast(0)
        val widthSpec = MeasureSpec.makeMeasureSpec(cardWidth, MeasureSpec.EXACTLY)
        val heightSpec = MeasureSpec.makeMeasureSpec(cardHeight, MeasureSpec.EXACTLY)
        inlineCir.measure(MeasureSpec.makeMeasureSpec(style.cardWidth(width, side), MeasureSpec.EXACTLY), heightSpec)
        card.measure(widthSpec, heightSpec)
        // Centre the text block from its own layout, whose height a recycled row's larger padding cannot clip.
        val text = summary.layout?.height ?: summary.measuredHeight
        val top = ((cardHeight - text) / 2).coerceAtLeast(0)
        if (top != card.paddingTop) {
            card.setPadding(style.padH, top, style.padH, 0)
            card.measure(widthSpec, heightSpec)
        }
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val current = item ?: return
        val left = if (current.message.role == ChatRole.USER) width - current.sideMarginPx - card.measuredWidth else current.sideMarginPx
        card.layout(left, current.topMarginPx, left + card.measuredWidth, current.topMarginPx + card.measuredHeight)
        inlineCir.layout(
            current.sideMarginPx,
            current.topMarginPx,
            current.sideMarginPx + inlineCir.measuredWidth,
            current.topMarginPx + inlineCir.measuredHeight,
        )
    }
}
