package surf.comma.android.shell

import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.annotation.SuppressLint
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Outline
import android.graphics.Paint
import android.graphics.Path
import android.graphics.Rect
import android.graphics.RectF
import android.graphics.RenderEffect
import android.graphics.Shader
import android.os.SystemClock
import android.view.Choreographer
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.view.ViewOutlineProvider
import android.view.ViewTreeObserver
import android.view.animation.PathInterpolator
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.TextView
import androidx.core.view.isVisible
import androidx.dynamicanimation.animation.DynamicAnimation
import androidx.dynamicanimation.animation.FloatPropertyCompat
import surf.comma.android.R
import surf.comma.android.settings.AvatarSource
import surf.comma.android.settings.AvatarView
import surf.comma.android.ui.kit.AttentionDot
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.glass
import surf.comma.android.ui.kit.glyph
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.kit.selectionTick
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignMotion
import surf.comma.android.ui.theme.DesignSpring
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.widget.GlassMark
import surf.comma.android.ui.widget.GlassShape
import surf.comma.android.ui.widget.LiquidGlass
import surf.comma.android.ui.widget.mixVeil
import kotlin.math.abs
import kotlin.math.exp
import kotlin.math.hypot
import kotlin.math.max
import kotlin.math.min
import kotlin.math.roundToInt

/**
 * The floating tab bar, as the iOS app draws it: one glass capsule holding Home, Inbox and People and a last slot that
 * stands for the menu's pages (Apps, Drive, Plugins and Settings), glyphs only, with the selected tab on a grey
 * selection, and beside it its own glass circle with Comma's mark, which opens the router chat. The last slot shows
 * the menu page last chosen (the member's avatar for Settings) and a chevron, and opens the menu: the bar's own
 * glass grows up into a panel of rows while the glyphs blur out and the rows blur in.
 *
 * A press on a tab lifts the selection into a clear lens that follows the finger and zooms each glyph it comes over;
 * letting go on a tab selects it. The selection and the lens are one thing: lifted, the lens covers the selection and
 * shows it inside itself until it has cleared, and landed it lies on the selection until that shows whole again.
 * Dragged onto the last slot and held, or let go there, the lens opens the menu and turns into its indicator; a press
 * on the last slot opens it at once, and the same finger can slide up to pick a row.
 * Inbox carries a dot while a row it shows is unread and the last slot while Settings needs the member; the circle
 * counts router replies not yet seen and breathes while Comma is replying.
 *
 * The view fills its host with the bar along its bottom edge. A touch passes through it except on the glass, or
 * anywhere while the menu is open.
 */
@SuppressLint("ViewConstructor")
class ShellTabBar(context: Context) : ViewGroup(context) {
    /** A tab the member chose: another one, or the one shown again, which asks it to go back to its top. */
    var onSelect: ((AppTab) -> Unit)? = null
    var onRouter: (() -> Unit)? = null
    /** Sees every touch of a press on a tab, for the glass under the bar: that glass presses as the bar. */
    var onGlassTouch: ((MotionEvent) -> Unit)? = null
    /** Runs as the glass under the bar changes its shape: the page frosts it again ([frostShapes]). */
    var onGlassChanged: (() -> Unit)? = null
    /** Runs as the menu opens, and as it starts to close. */
    var onMenuOpen: ((Boolean) -> Unit)? = null
    /** Draws what the page shows under this bar, in the bar's coordinates. */
    var backdrop: ((Canvas) -> Unit)? = null

    private val density = resources.displayMetrics.density
    private val liquid = LiquidGlass.enabled
    private var geometry = TabBarGeometry(0f, 0f, SLOTS, AppTab.menu.size, false, density)
    private var selected = AppTab.HOME
    /** The menu page the last slot stands for. */
    private var overflowTab = AppTab.menu.first()
    private val selectedSlot: Int get() = if (selected.inMenu) OVERFLOW_SLOT else AppTab.primary.indexOf(selected)

    // MARK: Views

    private val chrome = Chrome()
    private val tabRow = Box(context)
    private val pill = Selection()
    private val glyphs = Box(context)
    private val slots = List(SLOTS) { Slot(it) }
    private val panel = Box(context)
    private val indicator = Selection()
    private val rows = Box(context)
    private val rowViews = AppTab.menu.mapIndexed { index, tab -> MenuRow(index, tab) }
    private val inboxDot = AttentionDot(context).apply { isVisible = false }
    private val settingsDot = AttentionDot(context).apply { isVisible = false }
    private val router = FrameLayout(context).apply {
        id = R.id.tab_router
        contentDescription = context.getString(R.string.shell_router)
        isClickable = true
        isFocusable = true
        glass(fill = R.color.token_glass_frosted, lens = true)
    }
    private val mark = context.glyph(R.drawable.ic_cue_mark, R.color.token_text_primary)
    private var routerHidden = false
    private val badge = TextView(context).apply {
        DesignTypography.applyTo(this, DesignTypography.Level.MICRO, DesignFonts.semibold)
        setTextColor(Color.WHITE)
        includeFontPadding = false
        gravity = Gravity.CENTER
        minWidth = context.dp(18)
        setPadding(context.dp(5), 0, context.dp(5), 0)
        background = rounded(context.getColor(R.color.token_bg_brand_solid), context.dp(9).toFloat())
        isVisible = false
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }
    /** The clear glass the selection lifts into under a finger; only with the experimental glass, as it compiles a shader. */
    private val lens = if (liquid) TabBarLens(context, ::recordUnderLens) else null
    /** The selection and the menu's indicator as the glass last drew them, checked without allocating on steady frames. */
    private val lastPillBox = RectF()
    private var lastPillAlpha = 0f
    private val lastIndicatorBox = RectF()
    private var lastIndicatorAlpha = 0f
    private val scratchMarkBox = RectF()
    /** Before each frame is drawn: the glass draws the selections, and takes them where they are now. */
    private val syncMarks = ViewTreeObserver.OnPreDrawListener {
        var changed = false
        val pillAlphaNow = resolveMark(pill, scratchMarkBox)
        if (pillAlphaNow != lastPillAlpha || (pillAlphaNow > 0f && scratchMarkBox != lastPillBox)) {
            lastPillAlpha = pillAlphaNow
            if (pillAlphaNow > 0f) lastPillBox.set(scratchMarkBox) else lastPillBox.setEmpty()
            changed = true
        }
        val indAlphaNow = resolveMark(indicator, scratchMarkBox)
        if (indAlphaNow != lastIndicatorAlpha || (indAlphaNow > 0f && scratchMarkBox != lastIndicatorBox)) {
            lastIndicatorAlpha = indAlphaNow
            if (indAlphaNow > 0f) lastIndicatorBox.set(scratchMarkBox) else lastIndicatorBox.setEmpty()
            changed = true
        }
        if (changed) onGlassChanged?.invoke()
        true
    }
    private var breathing: ObjectAnimator? = null

    // MARK: A press

    /** The slot a finger came down on, or -1 while none is down on the bar. */
    private var pressSlot = -1
    private var pressStartX = 0f
    private var pressStartY = 0f
    private var pressBeganAt = 0L
    private var moved = false
    /** The slot the finger is over while the lens is lifted. */
    private var hovered = -1
    /** The slot this press last ticked on: the selected one, which needs no tick, until the finger moves on to another. */
    private var ticked = -1
    /** How far the lens stays from the finger: where it was grabbed, if it was. */
    private var grab = 0f
    private var fingerX = 0f
    /** The glass under the bar is pressed with this press. */
    private var glassPressed = false
    private var lastTouch: MotionEvent? = null
    private val settle = Runnable {
        val bar = geometry.bar
        val rest = lensRest(fingerX + grab - bar.left, restCenters(), geometry.stride) + bar.left
        lens?.moveTo(lensTravel(rest))
    }
    private var dwellX = 0f
    private var dwellY = 0f
    private var dwellAnchorX = 0f
    private var dwellAnchorY = 0f
    private var dwelling = false
    private val dwell = Runnable {
        dwelling = false
        if (pressSlot >= 0 && !menuOpen) openMenu(tracking = true, x = dwellX, y = dwellY)
    }
    /** Without the glass a pressed tab's glyph shrinks a little, and the selection glides to the tab chosen. */
    private val pillX = DesignSpring(pill, DynamicAnimation.TRANSLATION_X, DesignMotion.springSpatial)
    private val tapScale = slots.map { slot ->
        DesignSpring(slot.content, DynamicAnimation.SCALE_X, DesignMotion.springScale) to
            DesignSpring(slot.content, DynamicAnimation.SCALE_Y, DesignMotion.springScale)
    }
    private var tapped = -1

    // MARK: The selection riding the lens

    /** How far the pressed bar has grown, 0 to 1: the lens's lift while it is up, and let down by itself once the lens is taken away. */
    private var pressAmount = 0f
    /** How far the last slot has moved from standalone large double chevron (0) to active overflow glyph + small muted chevron (1). */
    private var overflowProgress = 0f
    private val overflowSpring = DesignSpring(this, OVERFLOW_PROGRESS, OVERFLOW_SPRING_TOKEN, 0.002f)
    /** Queued when picking an overflow row from a primary tab so the Large -> Small morph plays as the menu lands. */
    private var pendingMoreTransition = false

    private val pressDown = DesignSpring(this, PRESS, PRESS_DOWN, 0.002f)
    private var pillAlpha = 1f
    private var pillAlphaVelocity = 0f
    private var pillLifting = false
    private var lastLift = 0f
    private val lensFrame = RectF()

    // MARK: The menu

    private val morph = TabMenuMorph()
    var menuOpen = false
        private set
    /** The finger that opened the menu, or came down on it, is still down and picks a row by where it is. */
    private var menuTracking = false
    private var hoveredRow = -1
    /** Where the finger was when it opened the menu: rows answer only once it has moved up off it. */
    private var menuOpenX = Float.NaN
    private var menuOpenY = Float.NaN
    /** A finger has picked through the rows during this press: off the menu it points at nothing. */
    private var fingerInRows = false
    /** The row under a finger that dragged the lens to the last slot and has not moved into the menu yet. */
    private var openRow = -1
    private var lastPickedRow = -1
    /** Whether the page shown as the menu opened, or picked in it, is one of the menu's. */
    private var anchorOverflow = false
    /** How much of the tab row shows, 1 at rest and 0 while the bar is the menu. */
    private var tabsShown = 1f
    /**
     * The zoom each glyph had under the lens that opened the menu, and how much of it the glyphs still hold: all of
     * it while the tab row fades away with the lens, none once the row is hidden. A row that comes back shows its
     * glyphs at their own size.
     */
    private val heldZoom = FloatArray(SLOTS) { 1f }
    private var zoomHeld = 0f
    /** How far the glass had grown when a close began while the glyphs still held their zoom: they let it go by the way back. */
    private var zoomCloseFrom = 0f
    private var rowsClosing = true
    private val rowRise = rowViews.map { DesignSpring(it, DynamicAnimation.TRANSLATION_Y, DesignMotion.tabMenuRow) }
    private val rowFades = arrayOfNulls<ValueAnimator>(rowViews.size)
    private val rowStarts = arrayOfNulls<Runnable>(rowViews.size)

    private var leg: Leg? = null
    /** The row the indicator points at, kept from the glass's bottom edge, eased towards a new row as the finger moves. */
    private var indicatorTarget: RectF? = null
    /** The indicator in the glass's coordinates, along the bar's full length. */
    private val indicatorRect = RectF()
    private var indicatorShown = 0f
    private var indicatorAlpha = 0f

    private val frame = Choreographer.FrameCallback(::tick)
    private var ticking = false
    private var lastTick = 0L
    private val glassRect = RectF()
    private val scratch = RectF()

    init {
        clipChildren = false
        clipToPadding = false
        addView(chrome)
        // The selection lies under everything the glass holds; the menu's indicator over it, then the rows and the
        // glyphs, which keep on top of whichever of the two they stand on.
        chrome.addView(tabRow)
        tabRow.addView(pill)
        chrome.addView(panel)
        panel.addView(indicator)
        panel.addView(rows)
        rowViews.forEach { rows.addView(it) }
        panel.addView(glyphs)
        slots.forEach { glyphs.addView(it) }
        panel.outlineProvider = object : ViewOutlineProvider() {
            override fun getOutline(view: View, outline: Outline) {
                val menu = geometry.menu
                outline.setRoundRect((glassRect.left - menu.left).roundToInt(), (glassRect.top - menu.top).roundToInt(),
                    (glassRect.right - menu.left).roundToInt(), (glassRect.bottom - menu.top).roundToInt(), geometry.thickness / 2f)
            }
        }
        rows.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        rows.visibility = INVISIBLE
        indicator.visibility = INVISIBLE
        router.addView(mark, FrameLayout.LayoutParams(context.dp(MARK_DP), context.dp(MARK_DP), Gravity.CENTER))
        router.addView(badge, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, context.dp(18), Gravity.TOP or Gravity.END).apply {
            topMargin = context.dp(4); marginEnd = context.dp(4)
        })
        addView(router)
        router.setOnClickListener { it.selectionTick(); onRouter?.invoke() }
        router.tactile(0.92f)
        lens?.let { lens ->
            addView(lens)
            lens.growth = TabBarMetrics.PRESS_GROWTH
            lens.onChanged = {
                // A lens taken away before it lands lets the glass under the bar go, as one that lands does.
                if (!lens.isUp && pressSlot < 0) releaseGlass(null)
                followLens(0f)
                track()
            }
            lens.onLanding = { if (pressSlot < 0) releaseGlass(null) }
            lens.onLanded = { followLens(0f); track() }
        }
        // Over the lens and the menu: a dot is the owner's mark on a tab, and no glass bends or covers it. The frosted
        // plate is raised for its shadow, which would draw it over the dots: they are raised past it.
        addView(inboxDot)
        addView(settingsDot)
        if (!liquid) listOf(inboxDot, settingsDot).forEach { it.translationZ = chrome.elevation + 1f }
        refreshSlots()
    }

    // MARK: Layout

    private fun dp(value: Float) = value * density

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        // With no height to fill, the bar's own.
        val height = if (MeasureSpec.getMode(heightMeasureSpec) == MeasureSpec.UNSPECIFIED) dp(TabBarMetrics.HEIGHT).roundToInt()
            else MeasureSpec.getSize(heightMeasureSpec)
        setMeasuredDimension(width, height)
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        val width = (right - left).toFloat()
        val height = (bottom - top).toFloat()
        // A window with little height and room along it is a phone held sideways, where the bar is slimmer and stands at the leading end.
        val compact = resources.configuration.screenHeightDp < TabBarMetrics.COMPACT_BELOW_HEIGHT &&
            width / density >= COMPACT_MIN_WIDTH_DP
        val next = TabBarGeometry(width, height, SLOTS, AppTab.menu.size, compact, density)
        val resized = next.bar != geometry.bar || next.compact != geometry.compact
        geometry = next
        if (resized && (menuOpen || morph.running)) dismissMenu()
        if (!morph.running) morph.rest(if (menuOpen) next.menuHeight / density else next.thickness / density)
        place(chrome, 0f, 0f, width, height)
        val bar = next.bar
        place(tabRow, bar.left, bar.top, bar.right, bar.bottom)
        place(pill, 0f, (bar.height() - next.restLensHeight) / 2f, next.restLensWidth, (bar.height() + next.restLensHeight) / 2f)
        val menu = next.menu
        place(panel, menu.left, menu.top, menu.right, menu.bottom)
        // The tab row's glyphs, on the menu's bottom edge, where the bar is.
        place(glyphs, 0f, menu.height() - bar.height(), bar.width(), menu.height())
        val nudge = if (compact) dp(TabBarMetrics.COMPACT_NUDGE) else 0f
        slots.forEachIndexed { index, slot ->
            next.slot(index, scratch)
            place(slot, scratch.left + nudge, scratch.top, scratch.right + nudge, scratch.bottom)
        }
        place(rows, 0f, 0f, menu.width(), menu.height())
        rowViews.forEachIndexed { index, row ->
            next.row(index, scratch)
            place(row, scratch.left, scratch.top, scratch.right, scratch.bottom)
        }
        val accessory = next.accessory
        place(router, accessory.left, accessory.top, accessory.right, accessory.bottom)
        val dot = dp(AttentionDot.SIZE_DP.toFloat())
        place(inboxDot, 0f, 0f, dot, dot)
        place(settingsDot, 0f, 0f, dot, dot)
        lens?.let {
            place(it, 0f, 0f, width, height)
            it.bar.set(bar)
            it.setSizes(next.restLensWidth, next.restLensHeight, next.liftedLensWidth, next.liftedLensHeight)
        }
        if (resized) {
            lens?.dismiss()
            pillX.cancel()
            pressDown.cancel()
            pressAmount = 0f
            pillLifting = false
            pillAlpha = 1f
            pillAlphaVelocity = 0f
        }
        applyGlass()
        followLens(0f)
    }

    /** Lays [view] out at a place given in its parent's coordinates, at whole pixels. */
    private fun place(view: View, left: Float, top: Float, right: Float, bottom: Float) {
        val l = left.roundToInt()
        val t = top.roundToInt()
        val r = max(l, right.roundToInt())
        val b = max(t, bottom.roundToInt())
        view.measure(MeasureSpec.makeMeasureSpec(r - l, MeasureSpec.EXACTLY), MeasureSpec.makeMeasureSpec(b - t, MeasureSpec.EXACTLY))
        view.layout(l, t, r, b)
    }

    /** Where the lens rests on each slot, along the bar. */
    private fun restCenters(): List<Float> = List(SLOTS) { geometry.restCenter(it) }

    /** The bar's glass as it is now, on its way to the menu or back, in this view's coordinates. */
    private fun measureGlass() {
        val bar = geometry.bar
        val inset = bar.width() * max(morph.pinch, 0f) / 2f
        glassRect.set(bar.left + inset, bar.bottom - morph.height * density, bar.right - inset, bar.bottom)
    }

    private val progress: Float get() = morph.progress(geometry.thickness / density, geometry.menuHeight / density)

    // MARK: Model

    fun select(tab: AppTab) {
        if (tab == selected) return
        selected = tab
        if (tab.inMenu) overflowTab = tab
        refreshSlots()
        if (menuOpen || morph.running) {
            anchorOverflow = tab.inMenu
            return
        }
        // While the lens is up the selection rides in it, and lands with it. One that has landed is only waiting for
        // the selection to show whole, and gives way.
        if (lens?.isLanded == true) lens.dismiss()
        if (lens?.isUp == true) return
        val target = pillRest()
        if (isLaidOut && width > 0) pillX.animateTo(target) else { pillX.cancel(); pill.translationX = target }
        pill.invalidate()
    }

    /** Where the selection rests along the bar: on the selected tab's slot. */
    private fun pillRest(): Float = geometry.restLeft(selectedSlot)

    private fun refreshSlots() {
        val primary = context.getColor(R.color.token_text_primary)
        // Glyphs not selected: 94 % by day, 99 % by night, as the system bar draws them.
        val resting = if (resources.configuration.isNightModeActive) 0.99f else 0.94f
        slots.forEachIndexed { index, slot ->
            val tab = if (index == OVERFLOW_SLOT) overflowTab else AppTab.primary[index]
            val chosen = index == selectedSlot
            slot.tab = tab
            slot.id = if (index == OVERFLOW_SLOT) R.id.tab_more else tab.id
            slot.icon.setImageResource(if (chosen) tab.selectedIcon else tab.icon)
            slot.icon.imageTintList = ColorStateList.valueOf(primary)
            if (index == OVERFLOW_SLOT) {
                slot.icon.isVisible = !tab.showsAvatar
                slot.avatar?.isVisible = tab.showsAvatar
                slot.contentDescription = if (chosen) context.getString(R.string.shell_tab_more, context.getString(tab.title))
                    else context.getString(R.string.shell_tab_more_unselected)
            } else {
                slot.icon.alpha = if (chosen) 1f else resting
                slot.icon.isVisible = true
                slot.avatar?.isVisible = false
                slot.contentDescription = context.getString(tab.title)
            }
            slot.isSelected = chosen
        }
        val targetOverflow = if (selected.inMenu && !pendingMoreTransition) 1f else 0f
        if (isLaidOut && width > 0 && ValueAnimator.areAnimatorsEnabled() && !menuOpen && !morph.running) {
            overflowSpring.animateTo(targetOverflow)
        } else {
            overflowSpring.cancel()
            setOverflowProgress(targetOverflow)
        }
        applyOverflowProgress()
        rowViews.forEach { row ->
            val chosen = row.tab == selected
            row.icon.setImageResource(if (chosen) row.tab.selectedIcon else row.tab.icon)
            row.isSelected = chosen
        }
        describeDots()
    }

    private fun setOverflowProgress(value: Float) {
        overflowProgress = value
        applyOverflowProgress()
    }

    private fun applyOverflowProgress() {
        val slot = slots[OVERFLOW_SLOT]
        val resting = if (resources.configuration.isNightModeActive) 0.99f else 0.94f
        slot.applyOverflowTransition(overflowProgress, resting)
    }

    private fun describeDots() {
        slots[AppTab.primary.indexOf(AppTab.INBOX)].stateDescription =
            if (inboxDot.isVisible) context.getString(R.string.shell_unread) else null
        val attention = if (settingsDot.isVisible) context.getString(R.string.shell_needs_attention) else null
        slots[OVERFLOW_SLOT].stateDescription = attention
        rowViews.first { it.tab == AppTab.SETTINGS }.stateDescription = attention
    }

    fun setAvatar(source: AvatarSource, name: String, generation: Long?) {
        slots[OVERFLOW_SLOT].avatar?.show(source, name, generation)
        rowViews.forEach { it.avatar?.show(source, name, generation) }
    }

    /** Whether the Inbox tab shows its unread dot, for tests. */
    val inboxUnreadShown: Boolean get() = inboxDot.isVisible

    fun setInboxUnread(unread: Boolean) {
        inboxDot.isVisible = unread
        describeDots()
    }

    fun setSettingsAttention(attention: Boolean) {
        settingsDot.isVisible = attention
        describeDots()
    }

    /** Router replies not yet seen while the chat is closed, and whether Comma is replying now. */
    fun setRouter(unread: Int, replying: Boolean) {
        badge.isVisible = unread > 0
        badge.text = if (unread > 99) "99+" else unread.toString()
        router.stateDescription = when {
            replying -> context.getString(R.string.shell_router_thinking)
            unread > 0 -> context.getString(R.string.shell_router_unread, unread)
            else -> null
        }
        if (replying && breathing == null && ValueAnimator.areAnimatorsEnabled()) {
            breathing = ObjectAnimator.ofFloat(mark, View.ALPHA, 1f, 0.35f).apply {
                duration = BREATH_MS
                repeatMode = ValueAnimator.REVERSE
                repeatCount = ValueAnimator.INFINITE
                interpolator = DesignMotion.softInOut
                start()
            }
        } else if (!replying) {
            stopBreathing()
        }
    }

    private fun stopBreathing() {
        breathing?.cancel()
        breathing = null
        mark.alpha = 1f
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        if (liquid) viewTreeObserver.addOnPreDrawListener(syncMarks)
    }

    /** An infinite animator and the frame callback hold the bar until cancelled; a bar taken off screen lets them go. */
    override fun onDetachedFromWindow() {
        if (liquid) viewTreeObserver.removeOnPreDrawListener(syncMarks)
        stopBreathing()
        overflowSpring.cancel()
        if (ticking) Choreographer.getInstance().removeFrameCallback(frame)
        ticking = false
        removeCallbacks(settle)
        cancelDwell()
        super.onDetachedFromWindow()
    }

    /** The bar's glass and the circle in this view's coordinates, with their corner radii: what the page frosts under them. */
    fun frostShapes(): List<GlassShape> {
        measureGlass()
        val accessory = geometry.accessory
        return listOfNotNull(
            GlassShape(Rect(glassRect.left.roundToInt(), glassRect.top.roundToInt(), glassRect.right.roundToInt(), glassRect.bottom.roundToInt()),
                geometry.thickness / 2f),
            if (routerHidden) null else GlassShape(Rect(accessory.left.roundToInt(), accessory.top.roundToInt(),
                accessory.right.roundToInt(), accessory.bottom.roundToInt()), accessory.height() / 2f),
        )
    }

    /**
     * The selection and the menu's indicator as they lie in the bar's glass now, in this view's coordinates. On the
     * experimental glass the glass draws them itself, out of what it shows under them; empty without it.
     */
    fun glassMarks(): List<GlassMark> = if (liquid) listOfNotNull(markOf(pill), markOf(indicator)) else emptyList()

    /** Computes [view]'s visible box in this view's coordinates into [out], returning its effective alpha (or 0 if hidden). */
    private fun resolveMark(view: View, out: RectF): Float {
        if (view.width == 0 || view.height == 0) return 0f
        out.set(0f, 0f, view.width.toFloat(), view.height.toFloat())
        var alpha = 1f
        var at = view
        while (at !== this) {
            if (at.visibility != VISIBLE) return 0f
            alpha *= at.alpha
            at.matrix.mapRect(out)
            out.offset(at.left.toFloat(), at.top.toFloat())
            at = at.parent as? View ?: return 0f
        }
        return if (alpha <= 0.004f) 0f else alpha
    }

    private fun markOf(view: View): GlassMark? {
        val box = RectF()
        val alpha = resolveMark(view, box)
        if (alpha <= 0f) return null
        return GlassMark(box, min(box.width(), box.height()) / 2f, alpha)
    }

    /** The bar at rest in this view's coordinates: what a press on the glass grows from. */
    fun barBounds(): RectF = RectF(geometry.bar)

    /** How high the bar is, in px: slimmer along the bottom of a phone held sideways. */
    val thickness: Int get() = geometry.thickness.roundToInt()

    /**
     * The router circle in the window, where the router chat comes out of and goes back into: where it is laid out,
     * whatever its press does to it.
     */
    fun routerBounds(into: IntArray): Pair<Int, Int> {
        getLocationInWindow(into)
        into[0] += router.left
        into[1] += router.top
        return router.width to router.height
    }

    /**
     * Takes the circle and its frost away while the router chat is out of it or on its way, as the chat's shape stands
     * in for it. Hidden, it still takes a tap, so the chat comes back out while it is still closing. The caller
     * frosts the page again ([frostShapes]).
     */
    fun setRouterHidden(hidden: Boolean) {
        if (hidden == routerHidden) return
        routerHidden = hidden
        router.alpha = if (hidden) 0f else 1f
    }

    // MARK: Touches

    private fun onBar(x: Float, y: Float) = geometry.bar.contains(x, y)

    /** The bar takes every touch on it as one gesture, and every touch while its menu is open. */
    override fun onInterceptTouchEvent(event: MotionEvent): Boolean =
        event.actionMasked == MotionEvent.ACTION_DOWN && (menuOpen || onBar(event.x, event.y))

    @SuppressLint("ClickableViewAccessibility")
    override fun onTouchEvent(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                if (!menuOpen && !onBar(event.x, event.y)) return false
                parent?.requestDisallowInterceptTouchEvent(true)
                pressBegan(event)
            }
            MotionEvent.ACTION_MOVE -> pressMoved(event)
            MotionEvent.ACTION_UP -> pressEnded(event)
            MotionEvent.ACTION_CANCEL -> pressCancelled(event)
            else -> return false
        }
        return true
    }

    private fun pressBegan(event: MotionEvent) {
        val x = event.x
        val y = event.y
        moved = false
        pressStartX = x
        pressStartY = y
        pressBeganAt = event.eventTime
        if (menuOpen) {
            menuTracking = true
            fingerInRows = false
            menuOpenX = Float.NaN
            menuOpenY = Float.NaN
            trackMenu(x, y)
            track()
            return
        }
        val bar = geometry.bar
        val slot = geometry.slotAt(x - bar.left)
        // A press on the last slot opens the menu at once, and the same finger can slide up to pick a row.
        if (slot == OVERFLOW_SLOT) {
            pressSlot = slot
            openMenu(tracking = true, x = x, y = y)
            return
        }
        // A press on a tab while the menu is still folding away ends that at once: the bar is the bar under a finger.
        if (morph.running) dismissMenu()
        pressSlot = slot
        // A finger that lands on a tab ticks nothing: the lens flies there by itself, and the tab ticks once it is chosen.
        hovered = slot
        ticked = selectedSlot
        glassPressed = true
        onGlassTouch?.invoke(event)
        val lens = lens
        if (lens == null) {
            tapped = pressSlot
            tapScale[tapped].let { (sx, sy) -> sx.animateTo(TAP_SCALE); sy.animateTo(TAP_SCALE) }
            return
        }
        pillX.cancel()
        pressDown.cancel()
        // The lens lifts where the selection rests, and flies under the finger from there.
        val from = bar.left + geometry.restCenter(selectedSlot)
        grab = if (pressSlot == selectedSlot) from - x else 0f
        lens.lift(lensTravel(from))
        follow(x)
        track()
    }

    private fun pressMoved(event: MotionEvent) {
        val x = event.x
        val y = event.y
        if (hypot(x - pressStartX, y - pressStartY) > dp(TabBarMetrics.DRAG_SLOP)) moved = true
        if (menuOpen) {
            if (menuTracking) trackMenu(x, y)
            return
        }
        if (pressSlot < 0) return
        if (glassPressed) onGlassTouch?.invoke(event)
        if (lens != null) follow(x)
        // Resting on the last slot a moment opens the menu, and the same finger goes on to pick a row. Until then
        // the lens can be dragged back.
        if (onMenuSlot(x, y)) armDwell(x, y) else cancelDwell()
    }

    private fun pressEnded(event: MotionEvent) {
        val x = event.x
        val y = event.y
        cancelDwell()
        if (menuOpen) {
            if (menuTracking) releaseMenu(x, y)
            endPress(event)
            return
        }
        val start = pressSlot
        if (start < 0) {
            // The menu this press opened has closed under it: the press chose nothing.
            endPress(event)
            return
        }
        // A lens let go on the last slot opens the menu, as a tap there does.
        if (onMenuSlot(x, y)) {
            endPress(event)
            openMenu(tracking = false)
            return
        }
        val bar = geometry.bar
        val under = geometry.slotAt(x - bar.left)
        val lens = lens
        when {
            // Past the bar's end but too far above it for the menu: the press chose nothing.
            under == OVERFLOW_SLOT -> lens?.drop(bar.left + geometry.restCenter(selectedSlot))
            under == selectedSlot -> {
                // A quick tap on the selected tab only pulses its selection: the lens comes straight back down. A
                // longer hold has lifted it whole, and it lands as after any press.
                if (!moved && start == selectedSlot && event.eventTime - pressBeganAt < TabBarMetrics.RESELECT_TAP_MS) lens?.landNow()
                else lens?.drop(bar.left + geometry.restCenter(under))
                if (!moved && start == selectedSlot) onSelect?.invoke(selected)
            }
            else -> {
                lens?.drop(bar.left + geometry.restCenter(under))
                choose(AppTab.primary[under])
            }
        }
        endPress(event)
    }

    private fun pressCancelled(event: MotionEvent) {
        cancelDwell()
        if (menuOpen && menuTracking) closeMenu()
        if (pressSlot >= 0) lens?.drop(geometry.bar.left + geometry.restCenter(selectedSlot))
        endPress(event)
    }

    private fun endPress(event: MotionEvent?) {
        removeCallbacks(settle)
        cancelDwell()
        pressSlot = -1
        menuTracking = false
        if (tapped >= 0) {
            tapScale[tapped].let { (sx, sy) -> sx.animateTo(1f); sy.animateTo(1f) }
            tapped = -1
        }
        // The glass stays pressed for as long as the lens is lifted, as the system bar's does: a lens still flying to
        // its tab lets it go as it starts to land.
        val lens = lens
        if (lens == null || !lens.isUp || lens.isDescending) releaseGlass(event)
        track()
    }

    /**
     * Lets the glass under the bar go: with the touch that ended the press, or as cancelled when the lens lands after
     * it or the menu takes the finger.
     */
    private fun releaseGlass(event: MotionEvent?) {
        if (!glassPressed) return
        glassPressed = false
        if (event != null && event.actionMasked != MotionEvent.ACTION_MOVE && event.actionMasked != MotionEvent.ACTION_DOWN) {
            onGlassTouch?.invoke(event)
            return
        }
        val now = SystemClock.uptimeMillis()
        val cancel = MotionEvent.obtain(now, now, MotionEvent.ACTION_CANCEL, fingerX, geometry.bar.centerY(), 0)
        onGlassTouch?.invoke(cancel)
        cancel.recycle()
    }

    /** Whether a finger from a tab is on the last slot, or past it beyond the bar's end, and near enough to the bar. */
    private fun onMenuSlot(x: Float, y: Float): Boolean {
        val bar = geometry.bar
        return pressSlot in 0 until OVERFLOW_SLOT && y > bar.top - dp(TabBarMetrics.MENU_SLOT_REACH) && geometry.onLastSlot(x - bar.left)
    }

    /** The lens goes from the first slot's middle to the last's, and no further. */
    private fun lensTravel(x: Float): Float {
        val bar = geometry.bar
        return x.coerceIn(bar.left + geometry.restCenter(0), bar.left + geometry.restCenter(SLOTS - 1))
    }

    private fun follow(x: Float) {
        fingerX = x
        lens?.moveTo(lensTravel(x + grab))
        removeCallbacks(settle)
        postDelayed(settle, LENS_SETTLE_MS)
        // Each slot the finger moves on to ticks, as a detent does.
        val under = geometry.slotAt(x - geometry.bar.left)
        if (under != hovered) {
            hovered = under
            ticked = under
            slots[under].selectionTick()
        }
    }

    /** Opens the menu once the finger has held still on the last slot; stirring further starts the wait again. */
    private fun armDwell(x: Float, y: Float) {
        dwellX = x
        dwellY = y
        if (dwelling && hypot(x - dwellAnchorX, y - dwellAnchorY) <= dp(TabBarMetrics.DWELL_SLOP)) return
        cancelDwell()
        dwellAnchorX = x
        dwellAnchorY = y
        dwelling = true
        postDelayed(dwell, TabBarMetrics.MENU_DWELL_MS)
    }

    private fun cancelDwell() {
        dwelling = false
        removeCallbacks(dwell)
    }

    /** The member chose [tab], a tab with a slot of its own that is not the one shown. */
    private fun choose(tab: AppTab) {
        selected = tab
        refreshSlots()
        // One tick for a tab chosen: a finger that moved on to it has had it there.
        if (ticked != selectedSlot) slots[selectedSlot].selectionTick()
        if (lens == null) pillX.animateTo(pillRest())
        onSelect?.invoke(tab)
    }

    /** A slot acted on as a button, as an accessibility service does. */
    private fun activate(index: Int) {
        if (index == OVERFLOW_SLOT) {
            if (menuOpen) closeMenu() else openMenu(tracking = false)
            return
        }
        val tab = AppTab.primary[index]
        if (tab == selected) {
            onSelect?.invoke(tab)
            return
        }
        if (menuOpen) closeMenu()
        selected = tab
        refreshSlots()
        slots[index].selectionTick()
        if (lens?.isLanded == true) lens.dismiss()
        if (lens?.isUp != true && !morph.running) {
            if (isLaidOut && width > 0) pillX.animateTo(pillRest()) else pill.translationX = pillRest()
        }
        onSelect?.invoke(tab)
    }

    // MARK: Frames

    /** Asks for frames for as long as something of the bar moves by itself. */
    private fun track() {
        if (ticking || !isAttachedToWindow) return
        ticking = true
        if (lastTick == 0L) lastTick = System.nanoTime()
        Choreographer.getInstance().postFrameCallback(frame)
    }

    private fun tick(nanos: Long) {
        ticking = false
        val seconds = ((nanos - lastTick) / 1e9f).coerceIn(0f, 0.05f)
        lastTick = nanos
        if (morph.running) stepMorph(seconds)
        followLens(seconds)
        updateIndicator(seconds)
        if (moving()) track() else lastTick = 0L
    }

    /**
     * Whether the bar still has something to ease by itself. The lens tells of its own moves ([TabBarLens.onChanged]),
     * so a lens held up and still asks for no frames: a frame loop that never ends by itself would never let a
     * looper run dry.
     */
    private fun moving(): Boolean {
        if (morph.running) return true
        if (lens != null && !menuOpen && pillAlpha != (if (pillLifting) 0f else 1f)) return true
        // A lens that has landed is taken away on the frame after the selection shows whole.
        if (lens?.isSettled == true && !menuOpen && pressSlot < 0) return true
        // Open and at rest the indicator still eases to the row it points at, and fades in or out.
        if (menuOpen) {
            val row = indicatorRow()
            if (abs(indicatorShown - (if (row < 0) 0f else 1f)) > 0.004f) return true
            val target = indicatorTarget
            if (row >= 0 && target != null && abs(target.top - (rowFromBottom(row).top - glassRect.height())) > 0.25f) return true
        }
        return false
    }

    // MARK: The selection riding the lens

    /**
     * Puts the selection and the glyphs where the lens is. The selection is the lens at rest: lifted, the lens covers
     * it and shows it inside itself, fading as fast as the system bar's does, and the selection under it keeps the
     * lens's shape so the two are one to the pixel when the lens lands and is taken away. Each glyph grows in place
     * as the lens comes over it.
     */
    private fun followLens(seconds: Float) {
        if (width == 0) return
        if (menuOpen || morph.running) return
        val bar = geometry.bar
        val lens = lens
        val up = lens?.isUp == true
        val lift = if (up) lens!!.lift.coerceIn(0f, 1f) else 0f
        if (lens != null) {
            if (!up) pillLifting = false
            else if (pressSlot >= 0 || lift > lastLift + 0.003f || lift > 0.94f) pillLifting = true
            else if (lift < lastLift - 0.003f || lift < 0.02f) pillLifting = false
            lastLift = lift
            // A critically damped spring, quicker out than back in: fitted to the system bar's selection.
            val target = if (pillLifting) 0f else 1f
            if (!ValueAnimator.areAnimatorsEnabled()) {
                pillAlpha = target
                pillAlphaVelocity = 0f
            } else if (seconds > 0f) {
                val omega = (2 * Math.PI).toFloat() / (if (pillLifting) PILL_FADE_OUT else PILL_FADE_IN)
                val decay = exp(-omega * seconds)
                val from = pillAlpha - target
                val c2 = pillAlphaVelocity + omega * from
                pillAlpha = (target + (from + c2 * seconds) * decay).coerceIn(0f, 1f)
                pillAlphaVelocity = (pillAlphaVelocity - omega * c2 * seconds) * decay
                if (abs(pillAlpha - target) < 0.008f && abs(pillAlphaVelocity) < 0.02f) {
                    pillAlpha = target
                    pillAlphaVelocity = 0f
                }
            }
            showPill(pillAlpha)
        }
        if (up) {
            lens!!.frame(lensFrame)
            lensFrame.offset(-bar.left, -bar.top)
            val restWidth = geometry.restLensWidth
            val restHeight = geometry.restLensHeight
            pill.translationX = lensFrame.centerX() - restWidth / 2f
            pill.scaleX = lensFrame.width() / restWidth
            pill.scaleY = lensFrame.height() / restHeight
            pill.invalidate()
            val half = dp(TabBarMetrics.GLYPH_HALF)
            slots.forEachIndexed { index, slot ->
                val zoom = lensGlyphZoom(geometry.slotCenter(index) - lensFrame.centerX(), lensFrame.width(), lift, half)
                slot.scaleX = zoom
                slot.scaleY = zoom
            }
            if (!pressDown.isRunning) setPress(lift)
            // The lens shows the selection inside itself, as much as there is of it now.
            lens.invalidate()
            // Landed and still, with the selection whole under it: nothing changes as it goes.
            if (lens.isSettled && pillAlpha == 1f && pressSlot < 0) lens.dismiss()
        } else if (lens != null) {
            if (!pillX.isRunning) pill.translationX = pillRest()
            pill.scaleX = 1f
            pill.scaleY = 1f
            slots.forEach { it.scaleX = 1f; it.scaleY = 1f }
            if (!pressDown.isRunning && pressAmount != 0f) pressDown.animateTo(0f)
        } else if (!pillX.isRunning) {
            pill.translationX = pillRest()
        }
    }

    private fun setPress(amount: Float) {
        pressAmount = amount
        applyRowScale()
        placeDots()
    }

    /** The tab row grows with the pressed bar, and draws in along the bar with the glass on its way to the menu. */
    private fun applyRowScale() {
        val grown = 1f + TabBarMetrics.PRESS_GROWTH * pressAmount.coerceIn(0f, 1f)
        tabRow.scaleX = grown * morph.majorScale
        tabRow.scaleY = grown
        glyphs.scaleX = tabRow.scaleX
        glyphs.scaleY = tabRow.scaleY
    }

    private fun showPill(alpha: Float) {
        val shown = alpha.coerceIn(0f, 1f)
        if (pill.alpha != shown) pill.alpha = shown
        val visible = if (shown <= 0.015f) INVISIBLE else VISIBLE
        if (pill.visibility != visible) pill.visibility = visible
    }

    /**
     * What lies under the lens, in this view's coordinates: the page, the bar's glass as it shows pressed with the
     * selection in it, and the glyphs. The selection keeps the lens's own shape while the lens is up, so the lens's
     * rim, which looks inward, never meets the selection's edge and draws no second ring of it.
     */
    private fun recordUnderLens(canvas: Canvas) {
        backdrop?.invoke(canvas)
        val bar = geometry.bar
        // The glyphs whole, each as it stands: the tab row may be fading into the menu, and a lens that is carried
        // off then fades by itself with the glyph it holds.
        canvas.save()
        canvas.translate(bar.left, bar.top)
        canvas.scale(glyphs.scaleX, glyphs.scaleY, bar.width() / 2f, bar.height() / 2f)
        slots.forEach { glyphs.drawOnly(canvas, it) }
        canvas.restore()
    }

    // MARK: The menu

    /**
     * The bar grows up into the menu, its glyphs blurring out as the rows blur in. With [tracking] the finger that
     * opened it at ([x], [y]) is still down and goes on to pick a row.
     */
    private fun openMenu(tracking: Boolean, x: Float = Float.NaN, y: Float = Float.NaN) {
        if (menuOpen || width == 0) return
        menuOpen = true
        menuTracking = tracking
        fingerInRows = false
        menuOpenX = if (tracking) x else Float.NaN
        menuOpenY = if (tracking) y else Float.NaN
        hoveredRow = -1
        cancelDwell()
        removeCallbacks(settle)
        releaseGlass(null)
        pillX.cancel()
        val thickness = geometry.thickness / density
        if (!morph.running) morph.rest(thickness)
        anchorOverflow = selected.inMenu
        // The lens a finger dragged here is what the indicator starts as.
        val lens = lens
        var lift = 0f
        if (lens != null && lens.isUp) {
            lift = lens.lift.coerceIn(0f, 1f)
            lens.shape(lensFrame)
        }
        if (lift <= HANDOFF_LIFT) lens?.dismiss()
        // The glyphs keep the size the lens gave them for as long as the tab row is still seen fading away.
        slots.forEachIndexed { index, slot -> heldZoom[index] = slot.scaleX }
        zoomHeld = if (heldZoom.any { it != 1f }) 1f else 0f
        zoomCloseFrom = 0f
        if (!anchorOverflow && lift <= HANDOFF_LIFT) {
            pill.translationX = pillRest()
            pill.scaleX = 1f
            pill.scaleY = 1f
            pillAlpha = 1f
        } else {
            pillAlpha = 0f
        }
        pillAlphaVelocity = 0f
        pillLifting = false
        showPill(pillAlpha)
        // The bar lets its press go by itself: the lens no longer carries it.
        if (pressAmount != 0f) pressDown.animateTo(0f)
        measureGlass()
        startIndicator(tracking, lift)
        rows.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_YES
        selectionTick()
        onMenuOpen?.invoke(true)
        morph.open(geometry.menuHeight / density)
        riseRows()
        startMorph()
    }

    /** Folds the menu back into the bar, from wherever the glass has got to. */
    fun closeMenu() {
        if (!menuOpen) return
        menuOpen = false
        endMenuPress()
        rows.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        onMenuOpen?.invoke(false)
        // From here the rows leave together, by how far the glass has folded; one still rising goes on rising.
        rowsClosing = true
        measureGlass()
        endIndicator()
        if (!anchorOverflow) {
            pill.translationX = pillRest()
            pill.scaleX = 1f
            pill.scaleY = 1f
        }
        zoomCloseFrom = if (zoomHeld > 0f) progress else 0f
        morph.close(geometry.thickness / density)
        startMorph()
    }

    /** Takes the menu away at once, as when another layer comes over the tabs. */
    fun dismissMenu() {
        if (!menuOpen && !morph.running) return
        val wasOpen = menuOpen
        menuOpen = false
        endMenuPress()
        morph.rest(geometry.thickness / density)
        rows.importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO_HIDE_DESCENDANTS
        if (wasOpen) onMenuOpen?.invoke(false)
        rowsClosing = true
        lens?.dismiss()
        finishMorph()
        applyGlass()
    }

    /**
     * The finger that opened the menu, if it is still down, has nothing more to say once the menu closes: what it
     * does until it lifts neither moves a lens nor chooses a tab.
     */
    private fun endMenuPress() {
        menuTracking = false
        menuOpenX = Float.NaN
        menuOpenY = Float.NaN
        pressSlot = -1
        cancelDwell()
        removeCallbacks(settle)
    }

    private fun startMorph() {
        if (!ValueAnimator.areAnimatorsEnabled()) {
            // With the system's animations off the glass is at once what it was going to be.
            morph.finish()
            settleRows()
            applyGlass()
            updateIndicator(1f)
            finishMorph()
            return
        }
        applyGlass()
        updateIndicator(0f)
        track()
    }

    private fun stepMorph(seconds: Float) {
        val settled = morph.step(seconds)
        applyGlass()
        if (settled) finishMorph()
    }

    /** Lays the glass and what it holds out at its height now. */
    private fun applyGlass() {
        if (width == 0) return
        measureGlass()
        val menu = geometry.menu
        val p = progress
        val active = menuOpen || morph.running
        // At rest the glass is the bar and holds everything; a pressed bar grows past its place, and is not cut there.
        if (panel.clipToOutline != active) panel.clipToOutline = active
        panel.invalidateOutline()
        chrome.invalidateOutline()
        chrome.invalidate()
        // The rows ride the glass's top edge; the tab row keeps the bottom edge, drawn in with the glass.
        rows.translationY = glassRect.top - menu.top
        applyRowScale()
        val shown = if (active) TabMenuMorph.tabsOpacity(p) else 1f
        tabsShown = shown
        chrome.menuShare = 1f - shown
        glyphs.alpha = shown
        glyphs.visibility = if (shown <= 0.001f) INVISIBLE else VISIBLE
        blur(glyphs, dp(TabBarMetrics.MORPH_BLUR) * (1f - shown))
        if (zoomHeld > 0f) holdZoom(shown, p)
        if (active) {
            // The selection belongs to the tab row: it shows as the row does, and opening never brings it back.
            val target = when {
                anchorOverflow -> 0f
                menuOpen -> min(pillAlpha, shown)
                else -> shown
            }
            pillAlpha = target
            pillAlphaVelocity = 0f
            showPill(target)
        }
        if (rowsClosing) {
            val rowsShown = if (active) TabMenuMorph.rowsOpacity(p) else 0f
            rows.alpha = rowsShown
            rows.visibility = if (rowsShown <= 0.001f) INVISIBLE else VISIBLE
            blur(rows, dp(TabBarMetrics.MORPH_BLUR) * (1f - rowsShown))
        }
        placeDots()
        onGlassChanged?.invoke()
    }

    /**
     * The glyphs the lens had zoomed when it opened the menu: they keep that size while the tab row fades away,
     * and are their own size again once it is hidden. A close that comes before that lets the zoom go with the
     * glass's way back to the bar, so nothing changes size as the bar is the bar again.
     */
    private fun holdZoom(shown: Float, progress: Float) {
        val share = when {
            shown <= 0.001f -> 0f
            !menuOpen && zoomCloseFrom > 0f -> zoomHeld * (progress / zoomCloseFrom).coerceIn(0f, 1f)
            else -> zoomHeld
        }
        if (shown <= 0.001f) zoomHeld = 0f
        slots.forEachIndexed { index, slot ->
            val zoom = 1f + (heldZoom[index] - 1f) * share
            slot.scaleX = zoom
            slot.scaleY = zoom
        }
    }

    private fun finishMorph() {
        zoomHeld = 0f
        if (menuOpen) {
            glyphs.visibility = INVISIBLE
            slots.forEach { it.scaleX = 1f; it.scaleY = 1f }
            showPill(0f)
        } else {
            // The bar is the bar again: its own selection takes over where the indicator landed.
            leg = null
            indicatorTarget = null
            indicatorShown = 0f
            showIndicator(0f)
            hoveredRow = -1
            openRow = -1
            lastPickedRow = -1
            anchorOverflow = false
            lens?.dismiss()
            pillX.cancel()
            pill.translationX = pillRest()
            pill.scaleX = 1f
            pill.scaleY = 1f
            pillAlpha = 1f
            pillAlphaVelocity = 0f
            pillLifting = false
            showPill(1f)
            slots.forEach { it.scaleX = 1f; it.scaleY = 1f }
            settleRows()
            rows.visibility = INVISIBLE
            tabsShown = 1f
            glyphs.alpha = 1f
            glyphs.visibility = VISIBLE
            blur(glyphs, 0f)
            placeDots()
            if (pendingMoreTransition) {
                pendingMoreTransition = false
                if (selected.inMenu && isLaidOut && width > 0 && ValueAnimator.areAnimatorsEnabled()) {
                    overflowSpring.animateTo(1f)
                } else {
                    overflowSpring.cancel()
                    setOverflowProgress(if (selected.inMenu) 1f else 0f)
                }
            }
        }
    }

    private val viewBlurRadii = java.util.IdentityHashMap<View, Float>(8)

    private fun blur(view: View, radius: Float) {
        val effective = if (radius >= 1f) radius else 0f
        if (viewBlurRadii[view] == effective) return
        viewBlurRadii[view] = effective
        view.setRenderEffect(if (effective >= 1f) RenderEffect.createBlurEffect(effective, effective, Shader.TileMode.DECAL) else null)
    }

    /** Drops every row a little and lets each spring back up in turn, from the row nearest the bar to the top. */
    private fun riseRows() {
        rowsClosing = false
        settleRows()
        rows.alpha = 1f
        rows.visibility = VISIBLE
        blur(rows, 0f)
        val count = rowViews.size
        rowViews.forEachIndexed { index, row ->
            row.translationY = dp(ROW_RISE)
            row.alpha = 0f
            blur(row, dp(TabBarMetrics.MORPH_BLUR))
            val order = count - 1 - index
            val start = Runnable {
                rowStarts[index] = null
                rowRise[index].animateTo(0f)
                rowFades[index] = ValueAnimator.ofFloat(0f, 1f).apply {
                    duration = ROW_FADE_MS
                    interpolator = EASE_OUT
                    addUpdateListener {
                        val shown = it.animatedValue as Float
                        row.alpha = shown
                        blur(row, dp(TabBarMetrics.MORPH_BLUR) * (1f - shown))
                    }
                    start()
                }
            }
            rowStarts[index] = start
            postDelayed(start, ROW_DELAY_MS + ROW_STAGGER_MS * order)
        }
    }

    /** Puts every row whole in its place, and stops what was still bringing it there. */
    private fun settleRows() {
        rowViews.forEachIndexed { index, row ->
            rowStarts[index]?.let { removeCallbacks(it) }
            rowStarts[index] = null
            rowFades[index]?.cancel()
            rowFades[index] = null
            rowRise[index].cancel()
            row.translationY = 0f
            row.alpha = 1f
            blur(row, 0f)
        }
    }

    private fun trackMenu(x: Float, y: Float) {
        // The finger that opened the menu is on the tab row, under the bottom row: it picks nothing until it moves
        // up into the menu. Sliding along the tab row is not a choice.
        if (!menuOpenY.isNaN()) {
            if (menuOpenY - y <= dp(TabBarMetrics.MENU_REACH) / 2f) return
            menuOpenX = Float.NaN
            menuOpenY = Float.NaN
            openRow = -1
        }
        val row = geometry.rowAt(x, y)
        if (row == hoveredRow) return
        hoveredRow = row
        if (row >= 0) {
            fingerInRows = true
            selectionTick()
        }
        track()
    }

    private fun releaseMenu(x: Float, y: Float) {
        menuTracking = false
        // Lifted where it opened the menu: the menu stays open for a tap, its indicator on the page shown, if any.
        if (!menuOpenY.isNaN()) {
            menuOpenX = Float.NaN
            menuOpenY = Float.NaN
            openRow = -1
            track()
            return
        }
        val row = geometry.rowAt(x, y)
        if (row >= 0) pickRow(row) else closeMenu()
    }

    private fun pickRow(index: Int) {
        val tab = AppTab.menu[index]
        if (!menuOpen) {
            // Acted on as a button while the menu is shut: the page is chosen as any tab is.
            select(tab)
            onSelect?.invoke(tab)
            return
        }
        lastPickedRow = index
        val wasInMenu = selected.inMenu
        selected = tab
        overflowTab = tab
        anchorOverflow = true
        pendingMoreTransition = !wasInMenu && ValueAnimator.areAnimatorsEnabled()
        // The last slot takes the page's glyph before the tab row shows again.
        refreshSlots()
        closeMenu()
        onSelect?.invoke(tab)
    }

    // MARK: The menu's indicator

    /**
     * A rect in the glass's coordinates, kept either from its top edge, as the rows are, or from its bottom edge,
     * which does not move on screen while the glass grows.
     */
    private class Anchored(rect: RectF, val fromBottom: Boolean, height: Float) {
        private val kept = RectF(rect).apply { if (fromBottom) offsetTo(rect.left, height - rect.top) }

        fun resolve(height: Float, out: RectF): RectF {
            out.set(kept)
            if (fromBottom) out.offsetTo(kept.left, height - kept.top)
            return out
        }
    }

    /**
     * The indicator travels from [from] to [to] (the row it points at, when null) as the glass's growth goes from
     * [fromProgress] to [toProgress]: tied to the glass, it starts where it is and turns round with it.
     */
    private class Leg(
        val from: Anchored,
        val fromProgress: Float,
        val to: Anchored?,
        val toProgress: Float,
        val startAlpha: Float,
        /** It began as the lens: clear glass turning grey. */
        val fromGlass: Boolean = false,
        val closing: Boolean = false,
        /** Closing into the bar's selection, which it becomes where it ends. */
        val intoSelection: Boolean = false,
    )

    private val activeRow: Int get() = AppTab.menu.indexOf(selected)

    private fun indicatorRow(): Int {
        if (!menuOpen) return -1
        if (menuTracking && fingerInRows) return hoveredRow
        return if (hoveredRow >= 0) hoveredRow else if (openRow >= 0) openRow else activeRow
    }

    /** Row [index] as it stands once the menu is open, in the glass's coordinates at its height now. */
    private fun rowFromBottom(index: Int): RectF {
        geometry.row(index, scratch)
        // Kept from the bottom edge: the open menu's top is the glass's top less what the glass has still to grow.
        scratch.offset(0f, glassRect.height() - geometry.menuHeight)
        return scratch
    }

    /** The selection at rest on slot [index], in the glass's coordinates at its height now. */
    private fun restingSelection(index: Int, out: RectF): RectF {
        val left = geometry.restLeft(index)
        val top = glassRect.height() - geometry.thickness / 2f - geometry.restLensHeight / 2f
        out.set(left, top, left + geometry.restLensWidth, top + geometry.restLensHeight)
        return out
    }

    /**
     * Where the indicator starts as the menu opens: the lifted lens, the bar's selection on the last slot, or what it
     * showed when a close is turned round.
     */
    private fun startIndicator(tracking: Boolean, lift: Float) {
        val height = glassRect.height()
        val p = progress
        lastPickedRow = -1
        // A finger that dragged the lens to the last slot points at the row nearest it until it moves.
        openRow = if (tracking && lift > HANDOFF_LIFT) (if (activeRow >= 0) activeRow else AppTab.menu.size - 1) else -1
        indicatorTarget = null
        val bar = geometry.bar
        leg = when {
            indicatorAlpha > 0.01f && leg != null -> Leg(Anchored(indicatorRect, true, height), p, null, 1f, indicatorAlpha)
            lift > HANDOFF_LIFT -> {
                // The lens in the glass's coordinates: along the bar's full length, from the glass's top.
                scratch.set(lensFrame)
                scratch.offset(-bar.left, -glassRect.top)
                showPill(0f)
                Leg(Anchored(scratch, true, height), p, null, 1f, 1f, fromGlass = true)
            }
            anchorOverflow -> {
                showPill(0f)
                Leg(Anchored(restingSelection(OVERFLOW_SLOT, scratch), true, height), p, null, 1f, 1f)
            }
            else -> null
        }
        indicatorShown = if (leg == null) 0f else 1f
    }

    /**
     * As the menu closes the indicator stays on its row and fades with it, or folds back into the bar's selection
     * when the page shown is in the menu.
     */
    private fun endIndicator() {
        val height = glassRect.height()
        val p = progress
        if (p <= 0.01f) {
            showIndicator(0f)
            lens?.dismiss()
            leg = null
            return
        }
        if (anchorOverflow) {
            val from = RectF()
            val startAlpha: Float
            val row = if (lastPickedRow >= 0) lastPickedRow else if (hoveredRow >= 0) hoveredRow else activeRow
            if (indicatorAlpha > 0.05f) {
                from.set(indicatorRect)
                startAlpha = indicatorAlpha
            } else if (row >= 0) {
                from.set(rowFromBottom(row))
                startAlpha = 0f
            } else {
                restingSelection(OVERFLOW_SLOT, from)
                startAlpha = 0f
            }
            val rest = restingSelection(OVERFLOW_SLOT, RectF())
            leg = Leg(Anchored(from, true, height), p, Anchored(rest, true, height), 0f, startAlpha, closing = true, intoSelection = true)
            return
        }
        if (indicatorAlpha <= 0.01f) {
            showIndicator(0f)
            lens?.dismiss()
            leg = null
            return
        }
        val current = Anchored(indicatorRect, false, height)
        leg = Leg(current, p, current, 0f, indicatorAlpha, closing = true)
    }

    private val legStart = RectF()
    private val legEnd = RectF()

    private fun updateIndicator(elapsed: Float) {
        if (width == 0) return
        val closing = leg?.closing == true
        if (!menuOpen && !closing) return
        // With the system's animations off it is at once where it was easing to.
        val seconds = if (ValueAnimator.areAnimatorsEnabled()) elapsed else Float.POSITIVE_INFINITY
        val height = glassRect.height()
        val p = progress
        val row = indicatorRow()
        var target: RectF? = null
        if (row >= 0) {
            // Where the row stands once the menu is open: while the glass grows the rows ride its top edge from
            // below the bar, and the indicator heads straight for their resting place.
            val want = rowFromBottom(row)
            val kept = indicatorTarget
            if (kept == null) {
                indicatorTarget = RectF(want).apply { offset(0f, -height) }
            } else {
                val ease = 1f - exp(-seconds / INDICATOR_FOLLOW)
                // Kept from the bottom edge, so a glass still growing does not carry it along.
                val wantTop = want.top - height
                kept.set(kept.left + (want.left - kept.left) * ease, kept.top + (wantTop - kept.top) * ease,
                    kept.right + (want.right - kept.right) * ease, kept.bottom + (want.bottom - height - kept.bottom) * ease)
            }
        }
        indicatorTarget?.let { target = RectF(it).apply { offset(0f, height) } }

        var alpha: Float
        var grey = 1f
        var clear = 0f
        val leg = leg
        if (leg != null) {
            val span = leg.toProgress - leg.fromProgress
            val t = if (span == 0f) 1f else ((p - leg.fromProgress) / span).coerceIn(0f, 1f)
            leg.from.resolve(height, legStart)
            val to = leg.to
            if (to != null) to.resolve(height, legEnd) else legEnd.set(target ?: legStart)
            indicatorRect.set(lerp(legStart.left, legEnd.left, t), lerp(legStart.top, legEnd.top, t),
                lerp(legStart.right, legEnd.right, t), lerp(legStart.bottom, legEnd.bottom, t))
            if (leg.closing) {
                // Into the selection it comes up whole before it lands, so the bar's own takes over unseen.
                alpha = if (leg.intoSelection) leg.startAlpha + (1f - leg.startAlpha) * smoothstep(0f, 0.45f, t)
                    else leg.startAlpha * min(1f, (1f - t) * 1.5f)
            } else {
                indicatorShown += ((if (row < 0) 0f else 1f) - indicatorShown) * (1f - exp(-seconds / INDICATOR_FADE))
                alpha = leg.startAlpha + (indicatorShown - leg.startAlpha) * t
                if (leg.fromGlass) {
                    grey = smoothstep(0f, LENS_TO_GREY, t)
                    clear = 1f - grey
                }
            }
        } else {
            target?.let(indicatorRect::set)
            indicatorShown += ((if (row < 0) 0f else 1f) - indicatorShown) * (1f - exp(-seconds / INDICATOR_FADE))
            alpha = indicatorShown * TabMenuMorph.rowsOpacity(p)
        }
        // Drawn in along the bar with the glass.
        val scale = morph.majorScale
        val menu = geometry.menu
        val left = glassRect.left - menu.left + indicatorRect.left * scale
        val top = glassRect.top - menu.top + indicatorRect.top
        indicator.setLeftTopRightBottom(left.roundToInt(), top.roundToInt(),
            (left + indicatorRect.width() * scale).roundToInt(), (top + indicatorRect.height()).roundToInt())
        indicator.invalidateOutline()
        indicator.invalidate()
        showIndicator(alpha * grey)
        indicatorAlpha = alpha.coerceIn(0f, 1f)
        // The lens the indicator began as goes with it, clearing as the grey comes in.
        val lens = lens
        if (lens != null && lens.isUp) {
            val shown = (clear * alpha).coerceIn(0f, 1f)
            scratch.set(glassRect.left + indicatorRect.left * scale, glassRect.top + indicatorRect.top,
                glassRect.left + indicatorRect.right * scale, glassRect.top + indicatorRect.bottom)
            lens.carry(scratch, shown)
        }
    }

    private fun showIndicator(alpha: Float) {
        val shown = alpha.coerceIn(0f, 1f)
        if (indicator.alpha != shown) indicator.alpha = shown
        val visible = if (shown <= 0.001f) INVISIBLE else VISIBLE
        if (indicator.visibility != visible) indicator.visibility = visible
        if (shown <= 0.001f) indicatorAlpha = 0f
    }

    private fun lerp(from: Float, to: Float, t: Float) = from + (to - from) * t

    /**
     * Each dot on its glyph's top trailing corner, where the tab row puts that glyph now: grown with the pressed bar
     * and drawn in with the glass. It shows as much as the tab row does.
     */
    private fun placeDots() {
        val bar = geometry.bar
        val reach = dp(TabBarMetrics.DOT_REACH)
        val nudge = if (geometry.compact) dp(TabBarMetrics.COMPACT_NUDGE) else 0f
        placeDot(inboxDot, AppTab.primary.indexOf(AppTab.INBOX), bar, reach, nudge)
        placeDot(settingsDot, OVERFLOW_SLOT, bar, reach, nudge)
    }

    private fun placeDot(dot: View, slot: Int, bar: RectF, reach: Float, nudge: Float) {
        val along = bar.left + geometry.slotCenter(slot) + nudge + reach - bar.centerX()
        dot.translationX = bar.centerX() + along * tabRow.scaleX - dot.width / 2f
        dot.translationY = bar.centerY() - reach * tabRow.scaleY - dot.height / 2f
        dot.alpha = tabsShown
    }

    // MARK: Parts

    /** A group whose owner lays its children out. */
    private class Box(context: Context) : ViewGroup(context) {
        init {
            clipChildren = false
            clipToPadding = false
        }

        override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) = Unit

        /** Draws one child as this group would, where it lies in it and as it shows: on a canvas at this group's origin. */
        fun drawOnly(canvas: Canvas, child: View) {
            if (child.visibility == VISIBLE) drawChild(canvas, child, drawingTime)
        }
    }

    /**
     * Holds everything of the bar. Without the experimental glass it also draws the bar: the colour the glass shows
     * over the frosted page, with a hairline edge and a soft shadow, in the shape the glass has now.
     */
    private inner class Chrome : ViewGroup(context) {
        private val frosted = context.getColor(R.color.token_glass_frosted)
        private val overPage = context.getColor(R.color.token_glass_over_page)
        private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = frosted }
        /** How far the plate has turned from the bar's into a menu's, which hides more of the page so its rows read. */
        var menuShare = 0f
            set(value) {
                if (field == value) return
                field = value
                fill.color = mixVeil(frosted, overPage, value)
                invalidateOutline()
                invalidate()
            }
        private val edge = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = max(1f, (density * 0.5f).toInt().toFloat())
            color = context.getColor(R.color.token_glass_border)
        }

        init {
            clipChildren = false
            clipToPadding = false
            setWillNotDraw(liquid)
            if (!liquid) {
                outlineProvider = object : ViewOutlineProvider() {
                    override fun getOutline(view: View, outline: Outline) {
                        outline.setRoundRect(glassRect.left.roundToInt(), glassRect.top.roundToInt(), glassRect.right.roundToInt(),
                            glassRect.bottom.roundToInt(), geometry.thickness / 2f)
                        // The fill is see-through: an outline taken as opaque leaves the shadow out where the fill covers it.
                        outline.alpha = Color.alpha(fill.color) / 255f
                    }
                }
                elevation = context.dp(12).toFloat()
                outlineAmbientShadowColor = context.getColor(R.color.token_composer_shadow_ambient)
                outlineSpotShadowColor = context.getColor(R.color.token_composer_shadow_spot)
            }
        }

        override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) = Unit

        override fun onDraw(canvas: Canvas) {
            val radius = geometry.thickness / 2f
            canvas.drawRoundRect(glassRect, radius, radius, fill)
            val half = edge.strokeWidth / 2f
            canvas.drawRoundRect(glassRect.left + half, glassRect.top + half, glassRect.right - half, glassRect.bottom - half,
                radius - half, radius - half, edge)
        }
    }

    /**
     * The selection's capsule: the grey a tab or a menu row lies on. On the experimental glass this only holds its
     * place: the glass under the bar draws it ([glassMarks]), as the glass it shows there through the system
     * selection's own colours, so it is a shade of whatever the bar shows and never a layer of grey over it.
     */
    private inner class Selection : View(context) {
        private val tint = context.getColor(R.color.token_glass_tab_selection)

        init {
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            outlineProvider = object : ViewOutlineProvider() {
                override fun getOutline(view: View, outline: Outline) =
                    outline.setRoundRect(0, 0, view.width, view.height, min(view.width, view.height) / 2f)
            }
            clipToOutline = true
        }

        override fun onDraw(canvas: Canvas) {
            if (!liquid) canvas.drawColor(tint)
        }
    }

    /** One tab's glyph, with the last slot's chevron. An accessibility service activates it as a button. */
    private inner class Slot(val index: Int) : ViewGroup(context) {
        var tab: AppTab = AppTab.HOME
        /** What a press shrinks without the glass. */
        val content = Box(context)
        val icon: ImageView = context.glyph(R.drawable.ic_tab_home, R.color.token_text_primary)
        val avatar: AvatarView? = if (index == OVERFLOW_SLOT) AvatarView(context) else null
        val chevron: Chevron? = if (index == OVERFLOW_SLOT) Chevron() else null
        private var smallChevronOffsetX = 0f

        init {
            isFocusable = true
            clipChildren = false
            addView(content)
            content.addView(icon)
            avatar?.let { content.addView(it) }
            chevron?.let { content.addView(it) }
            setOnClickListener { activate(index) }
        }

        fun applyOverflowTransition(progress: Float, restingAlpha: Float) {
            val chevron = chevron ?: return
            val clamped = progress.coerceIn(0f, 1f)
            chevron.translationX = smallChevronOffsetX * progress
            val chevScale = (1f + (SMALL_CHEVRON_SCALE - 1f) * progress).coerceAtLeast(0.4f)
            chevron.scaleX = chevScale
            chevron.scaleY = chevScale
            chevron.alpha = restingAlpha + (MUTED_CHEVRON_ALPHA - restingAlpha) * clamped

            val glyphScale = (0.5f + 0.5f * progress).coerceIn(0.5f, 1.15f)
            val glyphAlpha = ((glyphScale - 0.5f) / 0.5f).coerceIn(0f, 1f)
            val activeGlyph: View = if (tab.showsAvatar && avatar != null) avatar else icon
            activeGlyph.scaleX = glyphScale
            activeGlyph.scaleY = glyphScale
            activeGlyph.alpha = glyphAlpha
        }

        override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
            val width = right - left
            val height = bottom - top
            content.layout(0, 0, width, height)
            val side = dp(TabBarMetrics.GLYPH)
            val middle = height / 2f
            val chevron = chevron
            if (chevron == null) {
                val start = width / 2f - side / 2f
                place(icon, start, middle - side / 2f, start + side, middle + side / 2f)
                return
            }
            val largeW = dp(LARGE_CHEVRON_WIDTH_DP)
            val largeH = dp(LARGE_CHEVRON_HEIGHT_DP)
            val smallW = largeW * SMALL_CHEVRON_SCALE
            val total = side + dp(TabBarMetrics.CHEVRON_GAP) + smallW
            val start = width / 2f - total / 2f
            place(icon, start, middle - side / 2f, start + side, middle + side / 2f)
            avatar?.let {
                val half = dp(AVATAR_DP) / 2f
                place(it, start + side / 2f - half, middle - half, start + side / 2f + half, middle + half)
            }
            // Place the double chevron centered at its large standalone size; `applyOverflowTransition` slides and
            // scales it smoothly right into its small muted companion position beside the active overflow glyph.
            val cx = width / 2f
            place(chevron, cx - largeW / 2f, middle - largeH / 2f, cx + largeW / 2f, middle + largeH / 2f)
            val smallCenterX = start + side + dp(TabBarMetrics.CHEVRON_GAP) + smallW / 2f
            smallChevronOffsetX = smallCenterX - cx
            applyOverflowProgress()
        }
    }

    /** Up-and-down double chevron for the last slot: standalone large when unselected, small muted beside the active overflow glyph. */
    private inner class Chevron : View(context) {
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = dp(LARGE_CHEVRON_STROKE_DP)
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
            color = context.getColor(R.color.token_text_primary)
        }
        private val path = Path()

        init { importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO }

        /** Two non-overlapping strokes: fades by its paint with no layer of its own. */
        override fun hasOverlappingRendering() = false

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            val cx = w / 2f
            val cy = h / 2f
            val reach = dp(LARGE_CHEVRON_REACH_DP)
            val leg = dp(LARGE_CHEVRON_LEG_DP)
            val gap = dp(LARGE_CHEVRON_HALF_GAP_DP)
            path.reset()
            // Upper chevron (pointing up)
            path.moveTo(cx - reach, cy - gap)
            path.lineTo(cx, cy - gap - leg)
            path.lineTo(cx + reach, cy - gap)
            // Lower chevron (pointing down)
            path.moveTo(cx - reach, cy + gap)
            path.lineTo(cx, cy + gap + leg)
            path.lineTo(cx + reach, cy + gap)
        }

        override fun onDraw(canvas: Canvas) = canvas.drawPath(path, paint)
    }

    /** One page of the menu: its glyph, or the member's avatar for Settings, and its name. */
    private inner class MenuRow(val index: Int, val tab: AppTab) : ViewGroup(context) {
        val icon: ImageView = context.glyph(tab.icon, R.color.token_text_primary)
        val avatar: AvatarView? = if (tab.showsAvatar) AvatarView(context) else null
        private val label = TextView(context).apply {
            DesignTypography.applyTo(this, DesignTypography.Level.REGULAR)
            setTextColor(context.getColor(R.color.token_text_primary))
            includeFontPadding = false
            maxLines = 1
            text = context.getString(tab.title)
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }

        init {
            id = tab.id
            isFocusable = true
            contentDescription = context.getString(tab.title)
            icon.isVisible = avatar == null
            addView(icon)
            avatar?.let { addView(it) }
            addView(label)
            setOnClickListener { pickRow(index) }
        }

        override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
            val width = MeasureSpec.getSize(widthMeasureSpec)
            label.measure(MeasureSpec.makeMeasureSpec(max(0, width - dp(TabBarMetrics.ROW_LABEL_X).roundToInt() - dp(TabBarMetrics.ROW_ICON_X).roundToInt()), MeasureSpec.AT_MOST),
                MeasureSpec.makeMeasureSpec(0, MeasureSpec.UNSPECIFIED))
            setMeasuredDimension(width, MeasureSpec.getSize(heightMeasureSpec))
        }

        override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
            val height = bottom - top
            val side = dp(TabBarMetrics.GLYPH)
            val middle = height / 2f
            val x = dp(TabBarMetrics.ROW_ICON_X)
            place(icon, x, middle - side / 2f, x + side, middle + side / 2f)
            avatar?.let {
                val half = dp(AVATAR_DP) / 2f
                place(it, x + side / 2f - half, middle - half, x + side / 2f + half, middle + half)
            }
            val labelX = dp(TabBarMetrics.ROW_LABEL_X).roundToInt()
            val labelTop = ((height - label.measuredHeight) / 2f).roundToInt()
            label.layout(labelX, labelTop, labelX + label.measuredWidth, labelTop + label.measuredHeight)
        }
    }

    companion object {
        /** Home, Inbox, People, and the slot the menu's pages share. */
        private const val SLOTS = 4
        private const val OVERFLOW_SLOT = SLOTS - 1
        /** The bar's height along the bottom of a phone held upright, which is what the pages keep clear under them. */
        const val HEIGHT_DP = 62
        /** Comma's mark in the router circle. */
        const val MARK_DP = 26
        const val BREATH_MS = 900L
        /** The member's avatar in the last slot and on its row: a little larger than a glyph, as on iOS. */
        private const val AVATAR_DP = 28f
        /** Double chevron drawn at its large standalone size, matching iOS's 17pt chevron.up.chevron.down. */
        private const val LARGE_CHEVRON_WIDTH_DP = 14f
        private const val LARGE_CHEVRON_HEIGHT_DP = 20f
        private const val LARGE_CHEVRON_REACH_DP = 4.6f
        private const val LARGE_CHEVRON_LEG_DP = 4.2f
        private const val LARGE_CHEVRON_HALF_GAP_DP = 2.6f
        private const val LARGE_CHEVRON_STROKE_DP = 1.9f
        private const val SMALL_CHEVRON_SCALE = 0.58f
        private const val MUTED_CHEVRON_ALPHA = 0.42f
        private val OVERFLOW_SPRING_TOKEN = DesignMotion.SpringToken(360f, 0.86f)
        /** Without the glass, how far a pressed tab's glyph shrinks. */
        private const val TAP_SCALE = 0.88f
        /** A window this wide has room for the sideways bar at one end and the circle at the other. */
        private const val COMPACT_MIN_WIDTH_DP = 480f
        /**
         * How much larger the whole bar goes while the selection is lifted: enough to all but touch the circle, which
         * it joins by a narrow pinch.
         */
        const val LENS_BAR_SCALE = TabBarMetrics.PRESS_GROWTH
        const val LENS_BLEND_DP = 3f
        private const val LENS_SETTLE_MS = 120L
        /** How much whiter the bar goes then: a lot on a light page, hardly at all on a dark one. */
        const val LENS_VEIL = 0.75f
        const val LENS_VEIL_DARK = 0.07f
        /** The selection fades out as the lens lifts and back in as it lands: the responses of two critically damped springs, in seconds. */
        private const val PILL_FADE_OUT = 0.25f
        private const val PILL_FADE_IN = 0.40f
        /** A lens lifted less than this when the menu opens has not left the selection, and hands nothing over. */
        private const val HANDOFF_LIFT = 0.05f
        /** The bar letting its press go once the lens that carried it has been taken away. */
        private val PRESS_DOWN = DesignMotion.SpringToken(520f, 0.9f)
        /** Each row rises from this far below and settles, one after another from the bottom, fading in as it comes. */
        private const val ROW_RISE = 14f
        private const val ROW_DELAY_MS = 45L
        private const val ROW_STAGGER_MS = 32L
        private const val ROW_FADE_MS = 160L
        private val EASE_OUT = PathInterpolator(0f, 0f, 0.58f, 1f)
        /**
         * The menu's indicator: how fast it follows the finger to a new row and fades in or out, in seconds, and by how
         * far into the glass's growth a lens it starts from has turned grey.
         */
        private const val INDICATOR_FOLLOW = 0.05f
        private const val INDICATOR_FADE = 0.08f
        private const val LENS_TO_GREY = 0.35f

        private val PRESS = object : FloatPropertyCompat<ShellTabBar>("tabBarPress") {
            override fun getValue(bar: ShellTabBar) = bar.pressAmount
            override fun setValue(bar: ShellTabBar, value: Float) = bar.setPress(value)
        }

        private val OVERFLOW_PROGRESS = object : FloatPropertyCompat<ShellTabBar>("tabBarOverflowProgress") {
            override fun getValue(bar: ShellTabBar) = bar.overflowProgress
            override fun setValue(bar: ShellTabBar, value: Float) = bar.setOverflowProgress(value)
        }
    }
}
