package surf.comma.android.shell

import android.annotation.SuppressLint
import android.content.res.ColorStateList
import android.view.Gravity
import android.view.MotionEvent
import android.view.VelocityTracker
import android.view.View
import android.view.ViewConfiguration
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import androidx.activity.OnBackPressedCallback
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.isVisible
import androidx.dynamicanimation.animation.FloatPropertyCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.chat.live.LiveChatScreen
import surf.comma.android.labels.LabelDot
import surf.comma.android.labels.TaskLabelsSheet
import surf.comma.android.routines.ProviderMarks
import surf.comma.android.tasks.TaskLabel
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.list.FlowLayout
import surf.comma.android.tasks.list.deviceName
import surf.comma.android.tasks.list.originName
import surf.comma.android.tasks.list.statusTint
import surf.comma.android.tasks.ui.TaskStatusIconView
import surf.comma.android.tasks.ui.TaskTheme
import surf.comma.android.remote.RemoteBrowser
import surf.comma.android.remote.RemoteBrowserSheet
import surf.comma.android.remote.RemoteBrowserView
import surf.comma.android.ui.ActionMenu
import surf.comma.android.ui.kit.CornerRadii
import surf.comma.android.ui.kit.DisplayCorners
import surf.comma.android.ui.kit.GlassIconButton
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.dpf
import surf.comma.android.ui.kit.glass
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignLabelColors
import surf.comma.android.ui.theme.DesignMotion
import surf.comma.android.ui.theme.DesignSpring
import surf.comma.android.ui.theme.DesignTypography.Level
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * The open Task as a panel over the app, as the iOS app's dock: minimized, only its bar (close, title and status,
 * actions) shows at the bottom edge and the app ends above it; dragging the bar, or tapping it, follows the finger
 * up into a full sheet holding the Task's conversation, which can be read and replied to. Tapping the title on the
 * open sheet grows the Task's details (status, where it came from, labels) out of the header; the close button
 * slides the sheet away. Another Task opened while one is docked takes over the same dock.
 */
@SuppressLint("ViewConstructor", "ClickableViewAccessibility")
class TaskDock(private val shell: Shell, private val onState: (open: Boolean, raised: Boolean) -> Unit) : FrameLayout(shell.activity) {
    private val activity = shell.activity
    private val store = shell.store
    private val theme = TaskTheme(activity)
    private val dimmer = View(activity).apply {
        setBackgroundColor(activity.getColor(R.color.token_bg_overlay))
        alpha = 0f
        isClickable = false
    }
    /** The panel's corners now: the bar's beside the display's bottom corners, growing to the sheet's. */
    private var panelRadii = CornerRadii(0f, 0f, 0f, 0f)
    private val panel = FrameLayout(activity).apply {
        id = R.id.task_dock
        background = rounded(activity.getColor(R.color.token_bg_primary), activity.dpf(BAR_RADIUS_DP))
        outlineProvider = object : android.view.ViewOutlineProvider() {
            override fun getOutline(view: View, outline: android.graphics.Outline) = panelRadii.outline(view, outline)
        }
        clipToOutline = true
        elevation = activity.dpf(16f)
        isClickable = true
    }
    private val content = FrameLayout(activity)
    /** The Task's conversation, header and details; on a wide screen with the browser open, the leading column. */
    private val column = FrameLayout(activity).apply { clipChildren = false }
    /** The remote browser beside the conversation on a wide screen. */
    private val browserFrame = FrameLayout(activity).apply { visibility = GONE }
    private var browser: RemoteBrowser? = null
    private var browserSheet: RemoteBrowserSheet? = null
    private var browserInline: RemoteBrowserView? = null
    private var safeEnd = 0
    private var displayCorners = DisplayCorners.UNKNOWN
    private val header = Header()
    /** Only a sign that the sheet drags: the header under it takes the touches. */
    private val grabber = View(activity).apply {
        id = R.id.task_dock_grabber
        background = rounded(androidx.core.graphics.ColorUtils.setAlphaComponent(activity.getColor(R.color.token_text_placeholder),
            (0.6f * 255).roundToInt()), activity.dpf(2.5f))
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
    }
    private val capsule = android.graphics.RectF()
    /** 0 while the details card covers the grabber's spot, 1 once it closes; the sheet's rise scales it. */
    private var grabberShown = 1f
    /** Where [grabberShown] is going: a fade already on its way there goes on. */
    private var grabberTarget = 1f
    private var grabberFade: android.animation.ValueAnimator? = null
    private val details = Details()
    private val outside = View(activity).apply {
        visibility = GONE
        isClickable = true
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        setOnClickListener { details.toggle(false) }
    }
    private val slide = DesignSpring(this, PROGRESS, DesignMotion.springSpatial, 0.001f)
    private val touchSlop = ViewConfiguration.get(activity).scaledTouchSlop
    private var conversation: TaskConversation? = null
    private var chat: LiveChatScreen? = null
    private var chatLife: ChildLifecycle? = null
    private var taskId: String? = null
    private var taskGroup: String? = null
    private var safeTop = 0
    private var safeBottom = 0
    private var dismissing = false
    /** Where a closing sheet comes to rest: just past the foot of the screen, its shadow with it. */
    private var leaveAt = 0f
    /**
     * How much of the minimized bar's room the dock takes at the foot of the app: 1 while the bar (or the sheet) is
     * there, falling to 0 as a leaving sheet comes to rest below the screen and rising as a new one comes up. The app's foot
     * follows it ([onFoot]), so nothing jumps when the Task goes.
     */
    var foot = 0f
        private set
    var onFoot: ((Float) -> Unit)? = null
    /** Whether the app is on screen; the Task's conversation keeps its stream only while it is, like the router's. */
    private var foreground = true
    private val back = object : OnBackPressedCallback(false) {
        override fun handleOnBackPressed() {
            if (details.open) details.toggle(false) else minimize()
        }
    }

    /** 0 minimized, 1 expanded; past 0 downwards while it leaves. */
    private var progress = 0f
        set(value) {
            field = value
            applyProgress()
        }

    val isOpen: Boolean get() = taskId != null

    init {
        visibility = GONE
        clipChildren = false
        addView(dimmer, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        panel.addView(column, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        panel.addView(browserFrame, LayoutParams(0, LayoutParams.MATCH_PARENT, Gravity.END))
        column.addView(content, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        // The conversation fades out under the header, so the title and its buttons read over any message.
        val page = activity.getColor(R.color.token_bg_primary)
        column.addView(View(activity).apply {
            background = android.graphics.drawable.GradientDrawable(android.graphics.drawable.GradientDrawable.Orientation.TOP_BOTTOM,
                intArrayOf(page, page, page, androidx.core.graphics.ColorUtils.setAlphaComponent(page, 0)))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }, LayoutParams(LayoutParams.MATCH_PARENT, activity.dp(BAR_DP + 24), Gravity.TOP))
        // While the details card is open, a tap anywhere outside it closes it.
        column.addView(outside, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        column.addView(details, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT, Gravity.TOP))
        column.addView(header, LayoutParams(LayoutParams.MATCH_PARENT, activity.dp(BAR_DP), Gravity.TOP))
        // The header stays over the details card that grows out of it.
        header.translationZ = activity.dpf(12f)
        column.addView(grabber, LayoutParams(activity.dp(36), activity.dp(5), Gravity.TOP or Gravity.CENTER_HORIZONTAL))
        addView(panel, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
        dimmer.setOnClickListener { minimize() }
        ViewCompat.setOnApplyWindowInsetsListener(this) { _, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars())
            safeTop = bars.top
            safeBottom = bars.bottom
            // The browser beside the conversation keeps clear of the system bars and a camera in the trailing edge.
            safeEnd = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout()).let {
                if (layoutDirection == LAYOUT_DIRECTION_RTL) it.left else it.right
            }
            displayCorners = DisplayCorners.of(insets.toWindowInsets())
            requestLayout()
            insets
        }
        activity.onBackPressedDispatcher.addCallback(activity, back)
        activity.lifecycleScope.launch {
            activity.repeatOnLifecycle(Lifecycle.State.STARTED) {
                launch { store.tasks.state.collect { header.render(); details.render() } }
                launch { store.pinned.collect { header.render() } }
            }
        }
    }

    /** Shows [id]: a new Task builds its conversation; the open one only rises. [raise] false leaves it minimized. */
    fun open(id: String, raise: Boolean = true, group: String? = null) {
        // The same Task opened again while it slides away stays.
        dismissing = false
        if (taskId != id || taskGroup != group) {
            // Another Task closes the old one's browser viewer.
            closeBrowser()
            releaseChat()
            taskId = id
            taskGroup = group
            details.reset()
            val opened = TaskConversation.open(activity, id, foreground, group)
            val life = ChildLifecycle(activity)
            val screen = LiveChatScreen(activity, opened.view, AuthGraph.get(activity).state, retrySession = { AuthGraph.get(activity).retry() },
                onOpenAccount = {}, owner = life, embedded = true)
            conversation = opened
            chatLife = life
            chat = screen
            content.removeAllViews()
            content.addView(screen.root, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
            // The window dispatched its insets before this chat existed; without them the composer sits on the gesture bar.
            ViewCompat.requestApplyInsets(screen.root)
            screen.setTopChrome(activity.dp(BAR_DP))
            screen.onOpenTaskCard = { taskId, summary ->
                store.openTask(taskId, summary?.groupId ?: screen.referencedTaskGroup(taskId) ?: store.task(taskId)?.groupId ?: taskGroup)
            }
            screen.shareTitle = { task()?.title.orEmpty() }
            screen.bind()
            life.lifecycleScope.launch {
                opened.view.state.collect {
                    if (details.open) details.render()
                    browser?.setParticipant(participant())
                }
            }
            life.lifecycleScope.launch {
                opened.worker.collect {
                    details.render()
                    browser?.setParticipant(participant())
                }
            }
            header.render()
            details.render()
            if (group == null || isOwnTask(task())) activity.lifecycleScope.launch { details.load(id) }
        }
        if (visibility != VISIBLE) {
            visibility = VISIBLE
            // A Task opens raised, from below the screen.
            progress = if (raise) -0.4f else 0f
        }
        if (raise) expand() else minimize()
    }

    fun expand() {
        slide.animateTo(1f)
        back.isEnabled = true
        onState(true, true)
    }

    fun minimize() {
        details.toggle(false)
        chat?.dismissInput()
        slide.animateTo(0f)
        back.isEnabled = false
        onState(true, false)
    }

    /** The close button: the sheet slides away, then the Task is let go. */
    fun close() {
        if (taskId == null) return
        // Not laid out yet: there is nothing on screen to slide.
        if (height == 0) { gone(); return }
        dismissing = true
        chat?.dismissInput()
        back.isEnabled = false
        leaveAt = leaveProgress()
        slide.animateTo(leaveAt)
        onState(false, false)
    }

    /** The app came on screen or left it: the open Task's stream follows, as the router chat's does. */
    fun setForeground(visible: Boolean) {
        foreground = visible
        conversation?.view?.setForeground(visible)
    }

    /**
     * The open Task is gone from the store (sign-out, another account or Workspace): the dock lets it go at once,
     * without sliding, so nothing of the old scope stays on screen.
     */
    fun dismissNow() {
        if (taskId == null) return
        gone()
    }

    /** The activity ends: the Task's conversation and chat stop, without telling the shell or the store. */
    fun release() {
        slide.cancel()
        dismissing = false
        back.isEnabled = false
        closeBrowser()
        releaseChat()
        content.removeAllViews()
        taskId = null
        taskGroup = null
    }

    private fun releaseChat() {
        chat?.release()
        chatLife?.destroy()
        conversation?.close()
        chat = null
        chatLife = null
        conversation = null
    }

    private fun gone() {
        // The spring may still be settling past its target; a Task opened next starts from rest.
        slide.cancel()
        dismissing = false
        back.isEnabled = false
        visibility = GONE
        closeBrowser()
        releaseChat()
        content.removeAllViews()
        taskId = null
        taskGroup = null
        setFoot(0f)
        store.closeTask()
        onState(false, false)
    }

    private fun setFoot(value: Float) {
        if (value == foot) return
        foot = value
        onFoot?.invoke(value)
    }

    // MARK: Remote browser

    /** The participant whose browser the Task's viewer shows: its bound Worker, else the conversation's participant. */
    private fun participant(): String = conversation?.worker?.value?.participantId
        ?: conversation?.view?.state?.value?.participant?.participantId.orEmpty()

    /** The open viewer's id, to keep it across the activity being recreated; null without one. */
    val browserViewer: String? get() = browser?.viewer

    /**
     * Opens the Task's agent browser: beside the conversation on a wide screen, else in a sheet. [viewer] continues a
     * viewer from before a rotation. [raise] false leaves a minimized dock as it is.
     */
    fun openBrowser(viewer: String? = null, raise: Boolean = true) {
        val id = taskId ?: return
        details.toggle(false)
        if (browser == null) {
            val calls = store.workspaceCalls() ?: return
            browser = if (viewer != null) RemoteBrowser(calls, id, participant(), viewer) else RemoteBrowser(calls, id, participant())
        }
        presentBrowser()
        if (raise && progress < 1f) expand()
    }

    /** Closing the viewer gives the conversation its whole width back. */
    fun closeBrowser() {
        val open = browser ?: return
        browser = null
        open.stop()
        browserInline?.let(browserFrame::removeView)
        browserInline = null
        browserSheet?.dismiss()
        browserSheet = null
        requestLayout()
    }

    /** Wide enough for two columns, held sideways: the browser goes beside the conversation. */
    private fun wide(width: Int = this.width, height: Int = this.height): Boolean =
        conversationColumn(width, height, activity.dp(MIN_COLUMN_DP)) != null

    /** Shows the open viewer the way the screen now suits; the same viewer moves between the sheet and the column. */
    private fun presentBrowser() {
        val model = browser ?: return
        if (width > 0 && wide()) {
            browserSheet?.let { sheet -> browserSheet = null; sheet.dismiss() }
            if (browserInline == null) {
                val view = RemoteBrowserView(activity, model, close = ::closeBrowser)
                browserInline = view
                browserFrame.addView(view, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
            }
        } else {
            browserInline?.let(browserFrame::removeView)
            browserInline = null
            if (browserSheet == null) {
                val sheet = RemoteBrowserSheet(activity, model)
                sheet.onDismissed = {
                    // Closed by the member, not moved beside the conversation: the viewer ends.
                    if (browserSheet === sheet) { browserSheet = null; if (browser === model) closeBrowser() }
                }
                browserSheet = sheet
                sheet.show()
            }
        }
        requestLayout()
    }

    /** The conversation keeps a column; the browser takes the rest of the width, clear of the bars and cutouts. */
    private fun placeBrowser(width: Int, height: Int) {
        val model = browser
        if (model != null && (browserInline != null) != wide(width, height)) post { if (browser === model) presentBrowser() }
        val inline = browserInline != null
        val split = conversationColumn(width, height, activity.dp(MIN_COLUMN_DP)) ?: width
        val columnWidth = if (inline) split else LayoutParams.MATCH_PARENT
        val columnParams = column.layoutParams as LayoutParams
        if (columnParams.width != columnWidth) {
            columnParams.width = columnWidth
            columnParams.gravity = Gravity.START
            column.requestLayout()
        }
        browserFrame.visibility = if (!inline) GONE else if (content.alpha > 0f) VISIBLE else INVISIBLE
        val browserWidth = if (inline) width - split else 0
        val browserParams = browserFrame.layoutParams as LayoutParams
        if (browserParams.width != browserWidth) {
            browserParams.width = browserWidth
            browserFrame.requestLayout()
        }
        browserFrame.setPaddingRelative(0, 0, safeEnd, safeBottom)
    }

    /**
     * The panel's corners at [clamped] (0 minimized, 1 open): minimized, the bar's top corners are no rounder than the
     * display's bottom corners they sit by, so a small-cornered screen gets small corners; open, the sheet's.
     */
    internal fun panelRadii(clamped: Float): CornerRadii {
        val expanded = activity.dpf(SHEET_RADIUS_DP)
        fun near(corner: Float): Float {
            val minimized = DisplayCorners.cap(activity.dpf(BAR_RADIUS_DP), corner)
            return minimized + (expanded - minimized) * clamped
        }
        val left = near(displayCorners.bottomLeft)
        val right = near(displayCorners.bottomRight)
        return CornerRadii(left, right, right, left)
    }

    private fun sheetTop(): Float = (safeTop + activity.dp(SHEET_TOP_GAP_DP)).toFloat()
    private fun barTop(): Float = (height - activity.dp(BAR_DP) - safeBottom).toFloat()

    /** The progress that puts the panel's top edge [LEAVE_MARGIN_DP] below the screen. */
    private fun leaveProgress(): Float {
        val travel = (barTop() - sheetTop()).coerceAtLeast(1f)
        return -(height - barTop() + activity.dpf(LEAVE_MARGIN_DP)) / travel
    }

    private fun applyProgress() {
        if (height == 0) return
        val p = progress
        val top = barTop() + (sheetTop() - barTop()) * p
        panel.translationY = top
        val clamped = p.coerceIn(0f, 1f)
        panelRadii = panelRadii(clamped)
        (panel.background as android.graphics.drawable.GradientDrawable).cornerRadii = panelRadii.array()
        panel.invalidateOutline()
        dimmer.alpha = 0.3f * clamped
        grabber.alpha = clamped * grabberShown
        dimmer.isClickable = clamped > 0.5f
        content.alpha = ((p - 0.1f) / 0.4f).coerceIn(0f, 1f)
        browserFrame.alpha = content.alpha
        // Minimized, the bar covers the conversation and the browser beside it alike.
        if (browserInline != null) browserFrame.visibility = if (content.alpha > 0f) VISIBLE else INVISIBLE
        // The foot reaches 0 where a closing sheet comes to rest, so it settles with the sheet's spring.
        val rest = height + activity.dpf(LEAVE_MARGIN_DP)
        setFoot(if (taskId == null) 0f else ((rest - top) / (rest - barTop()).coerceAtLeast(1f)).coerceIn(0f, 1f))
        // The Task is let go once the sheet is off the screen; [gone] clears [dismissing], so only once.
        if (dismissing && p <= leaveAt) gone()
    }

    override fun onLayout(changed: Boolean, left: Int, top: Int, right: Int, bottom: Int) {
        super.onLayout(changed, left, top, right, bottom)
        val height = (bottom - top) - sheetTop().toInt()
        if (panel.height != height) {
            panel.layoutParams.height = height
            panel.requestLayout()
        }
        placeBrowser(right - left, bottom - top)
        placeGrabber()
        applyProgress()
    }

    /** Midway between the sheet's top edge and the title capsule, and at least 2dp below the edge. */
    private fun placeGrabber() {
        header.capsuleBounds(capsule)
        grabber.translationY = maxOf(activity.dpf(2f), (capsule.top - grabber.height) / 2f)
    }

    /** The details card covers the grabber's spot: it fades out while the card is open and back once it closes. */
    private fun showGrabber(show: Boolean) {
        val target = if (show) 1f else 0f
        if (target == grabberTarget) return
        grabberTarget = target
        grabberFade?.cancel()
        grabberFade = android.animation.ValueAnimator.ofFloat(grabberShown, target).apply {
            duration = DesignMotion.durationMillis(200)
            addUpdateListener {
                grabberShown = it.animatedValue as Float
                grabber.alpha = progress.coerceIn(0f, 1f) * grabberShown
            }
            start()
        }
    }

    // MARK: Dragging the bar and the open sheet's header

    private var dragging = false
    private var downY = 0f
    private var startProgress = 0f
    private var velocity: VelocityTracker? = null

    private fun headerTouch(event: MotionEvent): Boolean {
        when (event.actionMasked) {
            MotionEvent.ACTION_DOWN -> {
                downY = event.rawY
                startProgress = progress
                dragging = false
                velocity?.recycle(); velocity = VelocityTracker.obtain()
            }
            MotionEvent.ACTION_MOVE -> {
                val dy = event.rawY - downY
                if (!dragging && abs(dy) > touchSlop) { dragging = true; slide.cancel(); header.parent.requestDisallowInterceptTouchEvent(true) }
                if (dragging) {
                    val travel = (barTop() - sheetTop()).coerceAtLeast(1f)
                    progress = (startProgress - dy / travel).coerceIn(-0.2f, 1.05f)
                }
            }
            MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> if (dragging) {
                dragging = false
                velocity?.computeCurrentVelocity(1000)
                val v = velocity?.yVelocity ?: 0f
                val travel = (barTop() - sheetTop()).coerceAtLeast(1f)
                val up = if (abs(v) > activity.dp(600)) v < 0 else progress > 0.5f
                if (up) { slide.animateTo(1f, -v / travel); back.isEnabled = true; onState(true, true) }
                else { slide.animateTo(0f, -v / travel); back.isEnabled = false; onState(true, false); chat?.dismissInput() }
                return true
            }
        }
        velocity?.addMovement(event)
        return dragging
    }

    private fun task(): TaskSummary? = taskId?.let(store::task)

    private fun isOwnTask(task: TaskSummary?): Boolean =
        task != null && (taskGroup == null || task.groupId == taskGroup || taskGroup == store.tasks.state.value.groupId)

    /** Close, title and status, and the Task's actions. Tapping the title opens the details; minimized, it raises. */
    private inner class Header : FrameLayout(activity) {
        private val close = GlassIconButton(activity, R.drawable.ic_action_close, activity.getString(R.string.task_close))
        private val more = GlassIconButton(activity, R.drawable.ic_action_more, activity.getString(R.string.task_actions))
        private val title = activity.label(Level.REGULAR, R.color.token_text_primary, DesignFonts.medium).apply { gravity = Gravity.CENTER }
        private val status = TaskStatusIconView(activity)
        private val statusText = activity.label(Level.MINI, R.color.token_text_quaternary, DesignFonts.medium)
        private val chevron = ImageView(activity).apply {
            setImageResource(R.drawable.ic_chevron_down_small)
            imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_placeholder))
        }
        private val titleBlock = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            gravity = Gravity.CENTER
            addView(title, LinearLayout.LayoutParams(-2, -2))
            addView(LinearLayout(activity).apply {
                orientation = LinearLayout.HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                addView(status, LinearLayout.LayoutParams(activity.dp(11), activity.dp(11)))
                addView(statusText, LinearLayout.LayoutParams(-2, -2).apply { marginStart = activity.dp(4) })
                addView(chevron, LinearLayout.LayoutParams(activity.dp(14), activity.dp(14)).apply { marginStart = activity.dp(2) })
            }, LinearLayout.LayoutParams(-2, -2).apply { topMargin = activity.dp(1) })
            isClickable = true
            isFocusable = true
            tactile(1.06f)
        }

        init {
            // The row centres 35dp below the sheet's top edge, as on iOS: room above the title for the grabber.
            setPadding(activity.dp(16), activity.dp(10), activity.dp(16), 0)
            addView(close, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT, Gravity.CENTER_VERTICAL or Gravity.START))
            addView(titleBlock, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT).apply {
                marginStart = activity.dp(56); marginEnd = activity.dp(56)
            })
            addView(more, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT, Gravity.CENTER_VERTICAL or Gravity.END))
            close.setOnClickListener { close() }
            titleBlock.setOnClickListener {
                if (progress < 0.5f) expand()
                else if (isOwnTask(task())) details.toggle(!details.open)
            }
            more.setOnClickListener { anchor ->
                val task = task() ?: return@setOnClickListener
                shell.actions.menu(task, leading = {
                    item(activity.getString(R.string.remote_browser_title), R.drawable.ic_settings_globe) { openBrowser() }
                }, archive = {
                    close()
                    store.setArchived(task, true) { archived ->
                        store.showToast(activity.getString(R.string.task_archived_toast), undo = { store.setArchived(archived, false) })
                    }
                }).show(anchor)
            }
            setOnTouchListener { _, event -> headerTouch(event) }
            titleBlock.setOnTouchListener { view, event ->
                if (headerTouch(event)) { view.isPressed = false; true } else false
            }
        }

        override fun onInterceptTouchEvent(event: MotionEvent): Boolean {
            if (event.actionMasked == MotionEvent.ACTION_DOWN) headerTouch(event)
            else if (event.actionMasked == MotionEvent.ACTION_MOVE && headerTouch(event)) return true
            return false
        }

        fun isOwnTask(task: TaskSummary?): Boolean = this@TaskDock.isOwnTask(task)

        fun render() {
            val task = task()
            val ownTask = isOwnTask(task)
            title.text = task?.title?.ifBlank { null } ?: activity.getString(R.string.task_title_fallback)
            status.isVisible = ownTask
            statusText.isVisible = ownTask
            chevron.isVisible = ownTask
            more.isVisible = ownTask
            if (task != null) {
                val bucket = task.bucket.takeIf { it != TaskStatusBucket.ARCHIVED } ?: TaskStatusBucket.IN_PROGRESS
                status.setStatus(bucket, statusTint(activity, bucket))
                statusText.text = theme.statusLabel(bucket).let { label ->
                    if (task.host?.online == false) activity.getString(R.string.task_offline, label) else label
                }
            }
            titleBlock.contentDescription = listOfNotNull(title.text, statusText.text.takeIf { task != null }).joinToString(", ")
            titleBlock.stateDescription = activity.getString(R.string.task_toggle)
        }

        fun setChevronFlipped(open: Boolean) = chevron.animate().rotation(if (open) 180f else 0f)
            .setDuration(DesignMotion.durationMillis(DesignMotion.stateChange)).start()

        /**
         * On the open card, which is a surface already, the buttons give up their glass and sit on it as glyphs: no
         * glass on glass. Over the conversation they have it again.
         */
        fun setButtonsOnCard(onCard: Boolean) {
            listOf(close, more).forEach { button ->
                val drawable = button.background ?: return@forEach
                android.animation.ValueAnimator.ofInt(drawable.alpha, if (onCard) 0 else 255).apply {
                    duration = DesignMotion.durationMillis(200)
                    addUpdateListener { drawable.alpha = it.animatedValue as Int }
                    start()
                }
            }
        }

        /** The capsule around the title and its status line, in this header's coordinates: where the card grows from. */
        fun capsuleBounds(into: android.graphics.RectF) {
            titleBounds(into)
            if (into.isEmpty) into.set(activity.dpf(8f), activity.dpf(8f), width - activity.dpf(8f), activity.dpf(BAR_DP - 8f))
            into.inset(-activity.dpf(14f), -activity.dpf(5f))
        }

        /** The title and its status line as they rest, in this header's coordinates. */
        private fun titleBounds(into: android.graphics.RectF) {
            val status = statusText.parent as View
            val left = titleBlock.left + minOf(title.left, status.left)
            val right = titleBlock.left + maxOf(title.right, status.right)
            val top = titleBlock.top + title.top
            val bottom = titleBlock.top + (if (status.visibility == VISIBLE) status.bottom else title.bottom)
            into.set(left.toFloat(), top.toFloat(), right.toFloat(), bottom.toFloat())
        }
    }

    /** The open details card: the Task's properties and its labels. */
    private inner class Details : LinearLayout(activity) {
        var open = false
            private set
        private val properties = FlowLayout(activity, activity.dp(6))
        private val workerCaption = caption(R.string.task_details_worker)
        private val machineCaption = caption(R.string.task_details_machine)
        private val machine = FlowLayout(activity, activity.dp(6))
        private val worker = FlowLayout(activity, activity.dp(6))
        private val labels = FlowLayout(activity, activity.dp(6))
        private val codeCaption = caption(R.string.task_details_code)
        private val code = FlowLayout(activity, activity.dp(6))
        private val browserCaption = caption(R.string.task_details_browser)
        private val browserRow = FlowLayout(activity, activity.dp(6))
        private val files = FlowLayout(activity, activity.dp(6))
        private var catalog: List<TaskLabel>? = null
        private var busy = false
        /** The label change [busy] waits for; an older change's answer or timeout leaves a newer one waiting. */
        private var busyRequest = 0

        /** How far the card has grown across (0, the title capsule's width; 1, the sheet's) and down. */
        private var wide = 0f
            set(value) { field = value; place() }
        private var tall = 0f
            set(value) { field = value; place() }
        private val wideMotion = androidx.dynamicanimation.animation.SpringAnimation(this, WIDE)
        private val tallMotion = androidx.dynamicanimation.animation.SpringAnimation(this, TALL)
        private val surface = android.graphics.drawable.GradientDrawable()
        private val shape = android.graphics.RectF()
        private val closed = android.graphics.RectF()
        private val glassColor = activity.getColor(R.color.token_glass_over_page)
        private val cardColor = activity.getColor(R.color.token_card_primary)
        private var fade: android.animation.ValueAnimator? = null

        init {
            orientation = VERTICAL
            // The card sits 8dp in from the sheet's edges; its rows start under the header row.
            setPadding(activity.dp(28), activity.dp(BAR_DP + 6), activity.dp(28), activity.dp(28))
            setWillNotDraw(false)
            surface.setStroke(1, activity.getColor(R.color.token_glass_border))
            outlineAmbientShadowColor = activity.getColor(R.color.token_composer_shadow_ambient)
            outlineSpotShadowColor = activity.getColor(R.color.token_composer_shadow_spot)
            outlineProvider = object : android.view.ViewOutlineProvider() {
                override fun getOutline(view: View, outline: android.graphics.Outline) {
                    outline.setRoundRect(shape.left.toInt(), shape.top.toInt(), shape.right.toInt(), shape.bottom.toInt(), radius())
                }
            }
            // The rows show only inside the growing surface.
            clipToOutline = true
            listOf(wideMotion, tallMotion).forEach {
                it.spring = androidx.dynamicanimation.animation.SpringForce(0f).setDampingRatio(1f)
                // A 0-to-1 progress: the default pixel threshold would call it finished at once.
                it.setMinimumVisibleChange(androidx.dynamicanimation.animation.DynamicAnimation.MIN_VISIBLE_CHANGE_SCALE)
            }
            tallMotion.addEndListener { _, canceled, _, _ ->
                // Closing narrows and lifts fully opaque; only then do the rows fade.
                if (!canceled && !open) fadeContent(0f, 120)
            }
            addView(caption(R.string.task_details_properties))
            addView(properties, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = activity.dp(8) })
            addView(workerCaption, LayoutParams(-2, -2).apply { topMargin = activity.dp(18) })
            addView(worker, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = activity.dp(8) })
            addView(machineCaption, LayoutParams(-2, -2).apply { topMargin = activity.dp(18) })
            addView(machine, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = activity.dp(8) })
            addView(codeCaption, LayoutParams(-2, -2).apply { topMargin = activity.dp(18) })
            addView(code, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = activity.dp(8) })
            addView(browserCaption, LayoutParams(-2, -2).apply { topMargin = activity.dp(18) })
            addView(browserRow, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = activity.dp(8) })
            addView(caption(R.string.task_details_labels), LayoutParams(-2, -2).apply { topMargin = activity.dp(18) })
            addView(labels, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = activity.dp(8) })
            addView(caption(R.string.task_details_files), LayoutParams(-2, -2).apply { topMargin = activity.dp(18) })
            addView(files, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = activity.dp(8) })
            setContentAlpha(0f)
        }

        var wideValue: Float
            get() = wide
            set(value) { wide = value }
        var tallValue: Float
            get() = tall
            set(value) { tall = value }

        private fun radius(): Float = minOf(activity.dpf(30f), shape.height() / 2f)

        /** The card between the title capsule and the full card, each axis on its own spring. */
        private fun place() {
            header.capsuleBounds(closed)
            val inset = activity.dpf(8f)
            val openBottom = maxOf(height.toFloat(), activity.dpf(BAR_DP.toFloat()))
            shape.set(
                closed.left + (inset - closed.left) * wide, closed.top + (inset - closed.top) * tall,
                closed.right + (width - inset - closed.right) * wide, closed.bottom + (openBottom - closed.bottom) * tall,
            )
            val grown = maxOf(wide, tall).coerceIn(0f, 1f)
            surface.setColor(androidx.core.graphics.ColorUtils.blendARGB(glassColor, cardColor, grown))
            elevation = activity.dpf(2f + 10f * grown)
            invalidateOutline()
            invalidate()
        }

        override fun onDraw(canvas: android.graphics.Canvas) {
            if (taskId == null) return
            surface.cornerRadius = radius()
            surface.setBounds(shape.left.toInt(), shape.top.toInt(), shape.right.toInt(), shape.bottom.toInt())
            surface.draw(canvas)
        }

        override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
            super.onLayout(changed, l, t, r, b)
            post { place() }
        }

        /** Closed, the card is only the title's capsule under the header, which takes the touches. */
        override fun dispatchTouchEvent(event: MotionEvent): Boolean = open && super.dispatchTouchEvent(event)

        private fun setContentAlpha(value: Float) {
            for (i in 0 until childCount) getChildAt(i).alpha = value
        }

        private fun fadeContent(to: Float, ms: Long) {
            fade?.cancel()
            val from = if (childCount > 0) getChildAt(0).alpha else 0f
            fade = android.animation.ValueAnimator.ofFloat(from, to).apply {
                duration = DesignMotion.durationMillis(ms)
                interpolator = DesignMotion.smoothOut
                addUpdateListener { setContentAlpha(it.animatedValue as Float) }
                start()
            }
        }

        private fun axis(motion: androidx.dynamicanimation.animation.SpringAnimation, target: Float, stiffness: Float) {
            if (!android.animation.ValueAnimator.areAnimatorsEnabled()) {
                motion.cancel()
                if (motion === wideMotion) wide = target else tall = target
                return
            }
            motion.spring.stiffness = stiffness
            motion.animateToFinalPosition(target)
        }

        private fun caption(text: Int) = activity.label(Level.SMALL, R.color.token_text_quaternary, DesignFonts.semibold).apply { setText(text) }

        fun reset() {
            shown = null
            catalog = null
            busy = false
            busyRequest++
            open = false
            wideMotion.cancel(); tallMotion.cancel()
            wide = 0f; tall = 0f
            setContentAlpha(0f)
            outside.visibility = GONE
            header.setChevronFlipped(false)
            header.setButtonsOnCard(false)
            showGrabber(true)
        }

        suspend fun load(id: String) {
            try {
                val next = store.call { labelCatalog(it) }
                if (taskId == id) { catalog = next.labels; render() }
            } catch (cancel: CancellationException) { throw cancel } catch (_: Exception) {}
        }

        fun toggle(show: Boolean) {
            if (show == open) return
            open = show
            header.setChevronFlipped(show)
            header.setButtonsOnCard(show)
            showGrabber(!show)
            outside.visibility = if (show) VISIBLE else GONE
            if (show) {
                if (catalog == null && isOwnTask(task())) taskId?.let { id -> activity.lifecycleScope.launch { load(id) } }
                render()
                // Opening, the card drops down first and widens behind it; the rows come in with the growth.
                axis(tallMotion, 1f, LEADING_STIFFNESS)
                axis(wideMotion, 1f, TRAILING_STIFFNESS)
                fadeContent(1f, 160)
            } else {
                // Closing, it narrows first and lifts behind it.
                axis(wideMotion, 0f, LEADING_STIFFNESS)
                axis(tallMotion, 0f, TRAILING_STIFFNESS)
            }
        }

        /** What the card last drew; a stream update that changes none of it leaves the views alone. */
        private var shown: Any? = null

        fun render() {
            val task = task() ?: return
            val chatState = conversation?.view?.state?.value
            val workerSessions = chatState?.workerSessions.orEmpty()
            val workerSessionKey = workerSessionRenderKey(workerSessions)
            val key = listOf(task, catalog, busy, open, conversation?.worker?.value, workerSessionKey, chatState?.codingSandbox, chatState?.participant != null)
            if (key == shown) return
            shown = key
            properties.removeAllViews()
            val bucket = task.bucket.takeIf { it != TaskStatusBucket.ARCHIVED } ?: TaskStatusBucket.IN_PROGRESS
            properties.addView(pill(TaskStatusIconView(activity).apply { setStatus(bucket, statusTint(activity, bucket), spin = open) },
                theme.statusLabel(bucket), chevron = task.canSetStatus).apply {
                if (task.canSetStatus) {
                    stateDescription = activity.getString(R.string.task_details_change_status)
                    setOnClickListener { statusMenu(it, task, bucket) }
                }
            })
            originName(activity, task.origin)?.let { name ->
                properties.addView(pill(ImageView(activity).apply { setImageDrawable(ProviderMarks.drawable(activity, task.origin)) }, name))
            }
            if (task.origin == "comma" && task.clientPlatform != null) {
                properties.addView(pill(ImageView(activity).apply {
                    setImageResource(R.drawable.ic_filter_device)
                    imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_quaternary))
                }, deviceName(activity, task.clientPlatform)))
            }
            worker.removeAllViews()
            val bound = conversation?.worker?.value
            val hasMultiSessions = workerSessions.size > 1
            workerCaption.isVisible = bound != null || hasMultiSessions
            worker.isVisible = bound != null || hasMultiSessions
            if (bound != null) {
                val name = bound.name.ifEmpty { activity.getString(R.string.task_details_worker) }
                worker.addView(pill(workerAvatar(bound.vendor, name), name, chevron = true, forward = true).apply {
                    stateDescription = activity.getString(R.string.task_details_worker_steps)
                    setOnClickListener { WorkerHistorySheet(activity, store, task.id, bound, task.groupId ?: taskGroup).show() }
                })
            }
            if (hasMultiSessions) {
                for (session in workerSessions) {
                    val hasLiveState = hasLiveWorkerState(session)
                    val trimmedLabel = session.label.trim()
                    val showSlot = !trimmedLabel.equals(session.slot, ignoreCase = true) && !trimmedLabel.equals("@${session.slot}", ignoreCase = true)
                    val base = if (showSlot) "$trimmedLabel @${session.slot}" else trimmedLabel
                    val text = if (!session.model.isNullOrBlank()) "$base (${session.model})" else base
                    if (hasLiveState) {
                        val dot = View(activity).apply {
                            val color = when (session.state) {
                                "active" -> R.color.token_fg_success
                                "waiting" -> R.color.token_label_warning
                                "error" -> R.color.token_fg_error
                                else -> R.color.token_text_quaternary
                            }
                            background = rounded(activity.getColor(color), activity.dpf(3f))
                            layoutParams = LinearLayout.LayoutParams(activity.dp(6), activity.dp(6))
                            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                        }
                        val stateRes = when (session.state) {
                            "active" -> R.string.task_worker_session_state_active
                            "waiting" -> R.string.task_worker_session_state_waiting
                            "error" -> R.string.task_worker_session_state_error
                            else -> R.string.task_worker_session_state_idle
                        }
                        worker.addView(pill(dot, text).apply {
                            contentDescription = "$text, ${activity.getString(stateRes)}"
                        })
                    } else {
                        val spacer = View(activity).apply {
                            layoutParams = LinearLayout.LayoutParams(0, 0)
                            importantForAccessibility = View.IMPORTANT_FOR_ACCESSIBILITY_NO
                        }
                        worker.addView(pill(spacer, text).apply {
                            contentDescription = text
                        })
                    }
                }
            }
            // Where a Task a station hosts runs: the machine, and whether it is reached.
            val host = task.host
            machine.removeAllViews()
            machineCaption.isVisible = host != null
            machine.isVisible = host != null
            if (host != null) {
                val name = host.machine ?: activity.getString(R.string.task_machine_fallback)
                machine.addView(pill(ImageView(activity).apply {
                    setImageResource(R.drawable.ic_filter_device)
                    imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_quaternary))
                }, if (host.online == false) activity.getString(R.string.task_offline, name) else name))
            }
            // A coding Task's review, and the browser of a Task an Agent works on.
            val coding = chatState?.codingSandbox == true
            codeCaption.isVisible = coding
            code.isVisible = coding
            code.removeAllViews()
            if (coding) code.addView(pill(glyph(R.drawable.ic_media_file_code), activity.getString(R.string.task_details_code_review)).apply {
                setOnClickListener { openCodeReview(task) }
            })
            val browses = bound != null || chatState?.participant != null
            browserCaption.isVisible = browses
            browserRow.isVisible = browses
            browserRow.removeAllViews()
            if (browses) browserRow.addView(pill(glyph(R.drawable.ic_settings_globe), activity.getString(R.string.remote_browser_title)).apply {
                setOnClickListener { openBrowser() }
            })
            files.removeAllViews()
            files.addView(pill(glyph(R.drawable.ic_media_file), activity.getString(R.string.task_files_title), chevron = true, forward = true).apply {
                id = R.id.task_details_files
                setOnClickListener { openFiles(task) }
            })
            labels.removeAllViews()
            val known = catalog
            val applied = known.orEmpty().filter { it.id in task.labelIds }
            applied.forEach { label ->
                labels.addView(pill(ImageView(activity).apply {
                    setImageDrawable(LabelDot(DesignLabelColors.resolve(activity, label.color), activity.dp(18), activity.dp(8)))
                }, label.name).apply { if (known != null) setOnClickListener { labelMenu(it, task, known) } })
            }
            if (known != null && known.isEmpty() && applied.isEmpty()) {
                labels.addView(activity.label(Level.SMALL, R.color.token_text_quaternary).apply {
                    setText(R.string.task_details_no_labels)
                    minHeight = activity.dp(32); gravity = Gravity.CENTER_VERTICAL
                })
            }
            if (known == null) labels.addView(surf.comma.android.ui.kit.ActivityIndicator(activity), LayoutParams(activity.dp(20), activity.dp(20)))
            else labels.addView(ImageView(activity).apply {
                setImageResource(R.drawable.ic_plus_small)
                imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_quaternary))
                setPadding(activity.dp(6), activity.dp(6), activity.dp(6), activity.dp(6))
                contentDescription = activity.getString(R.string.task_details_add_label)
                alpha = if (busy) 0.4f else 1f
                setOnClickListener { labelMenu(it, task, known) }
            }, LayoutParams(activity.dp(32), activity.dp(32)))
        }

        private fun glyph(icon: Int) = ImageView(activity).apply {
            setImageResource(icon)
            imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_quaternary))
        }

        private fun openCodeReview(task: TaskSummary) {
            val calls = store.workspaceCalls() ?: return
            surf.comma.android.tasks.coding.CodingReviewSheet(activity, surf.comma.android.tasks.coding.CodingReview(calls, task.id)).show()
        }

        /** The Task's files; adding one stages it in this Task's draft. */
        private fun openFiles(task: TaskSummary) {
            val calls = store.workspaceCalls(task.groupId ?: taskGroup) ?: return
            val view = conversation?.view ?: return
            val model = surf.comma.android.tasks.files.TaskFilesModel(calls, task.id) { files -> view.attachConversationFiles(files) }
            surf.comma.android.tasks.files.TaskFilesSheet(activity, model) { view.state.value.attachments.size }.show()
        }

        private fun statusMenu(anchor: View, task: TaskSummary, bucket: TaskStatusBucket) {
            ActionMenu(activity)
                .item(theme.statusLabel(bucket), checked = true, enabled = false) {}
                .divider()
                .item(theme.statusLabel(TaskStatusBucket.DONE), R.drawable.ic_task_done) { conversation?.view?.let { store.setStatus(task, "completed", it) } }
                .item(theme.statusLabel(TaskStatusBucket.CANCELLED), R.drawable.ic_task_cancelled, destructive = true) {
                    conversation?.view?.let { store.setStatus(task, "cancelled", it) }
                }
                .show(anchor)
        }

        /** Each label with its dot, checked while it is on the Task, then Manage labels. */
        private fun labelMenu(anchor: View, task: TaskSummary, catalog: List<TaskLabel>) {
            if (busy) return
            val menu = ActionMenu(activity)
            catalog.forEach { label ->
                val on = label.id in task.labelIds
                menu.item(label.name, checked = on, iconDrawable = LabelDot(DesignLabelColors.resolve(activity, label.color),
                    activity.dp(20), activity.dp(10))) {
                    val current = task.labelIds.filter { id -> catalog.any { it.id == id } }
                    val request = ++busyRequest
                    val settle = { if (busy && request == busyRequest) { busy = false; render() } }
                    busy = true
                    render()
                    store.setLabels(task, if (on) current - label.id else current + label.id) { settle() }
                    postDelayed({ settle() }, 4_000)
                }
            }
            menu.divider().item(activity.getString(R.string.task_details_manage_labels), R.drawable.ic_filter_label) {
                TaskLabelsSheet(activity) { activity.lifecycleScope.launch { taskId?.let { load(it) } } }.show()
            }
            menu.show(anchor)
        }

        /** The desktop task panel's pill: a hairline capsule around a glyph and a label. */
        /**
         * A Worker as the logo of its model's maker on a plain disc, as on the desktop: Comma's mark for Comma's own
         * model, the Worker's initial while the maker is not known.
         */
        private fun workerAvatar(vendor: String?, name: String): View {
            val disc = rounded(activity.getColor(R.color.token_bg_primary), activity.dpf(9f),
                activity.getColor(R.color.token_border_primary), maxOf(1, activity.dp(1) / 2))
            val logo = ModelLogos.drawable(activity, vendor)
                ?: return activity.label(Level.MICRO, R.color.token_text_primary, DesignFonts.semibold).apply {
                    text = name.take(1).uppercase()
                    gravity = Gravity.CENTER
                    background = disc
                }
            return ImageView(activity).apply {
                setImageDrawable(logo)
                scaleType = ImageView.ScaleType.FIT_CENTER
                // The logo fills 85% of the disc, the desktop's size.
                val inset = activity.dpf(1.35f).toInt().coerceAtLeast(1)
                setPadding(inset, inset, inset, inset)
                background = disc
            }
        }

        private fun pill(glyph: View, text: String, chevron: Boolean = false, forward: Boolean = false): LinearLayout = LinearLayout(activity).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = activity.dp(32)
            setPadding(activity.dp(10), 0, activity.dp(if (chevron) 8 else 12), 0)
            background = rounded(0, activity.dpf(16f), activity.getColor(R.color.token_border_primary), maxOf(1, activity.dp(1)))
            addView(glyph, LayoutParams(activity.dp(18), activity.dp(18)))
            addView(activity.label(Level.SMALL, R.color.token_text_primary, DesignFonts.medium).apply { this.text = text },
                LayoutParams(-2, -2).apply { marginStart = activity.dp(6) })
            if (chevron) addView(ImageView(activity).apply {
                setImageResource(if (forward) R.drawable.ic_settings_chevron else R.drawable.ic_chevron_down_small)
                imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_placeholder))
            }, LayoutParams(activity.dp(16), activity.dp(16)).apply { marginStart = activity.dp(2) })
        }
    }

    companion object {
        const val BAR_DP = 60
        const val BAR_RADIUS_DP = 22f
        const val SHEET_RADIUS_DP = 38f
        const val SHEET_TOP_GAP_DP = 10
        /** How far below the screen a closing sheet goes, its shadow included. */
        private const val LEAVE_MARGIN_DP = 24f
        /** The narrowest column a wide screen splits into, as on iOS: below twice this, the browser is a sheet. */
        const val MIN_COLUMN_DP = 350
        /** Room the minimized bar takes at the foot of the app, with the gap above it. */
        fun reserve(context: android.content.Context, safeBottom: Int) = context.dp(BAR_DP + 6) + safeBottom

        /**
         * The conversation's width when the Task's browser goes beside it: half of a window held sideways that has
         * room for two columns of at least [minColumn]; null for a narrower or upright one, where it is a sheet.
         */
        fun conversationColumn(width: Int, height: Int, minColumn: Int): Int? =
            if (width > height && width >= minColumn * 2) width / 2 else null

        /** The iOS card's two axes: response 0.25 s and 0.38 s, critically damped. */
        private const val LEADING_STIFFNESS = 632f
        private const val TRAILING_STIFFNESS = 273f

        private val WIDE = object : FloatPropertyCompat<View>("wide") {
            override fun getValue(view: View) = (view as TaskDock.Details).wideValue
            override fun setValue(view: View, value: Float) { (view as TaskDock.Details).wideValue = value }
        }
        private val TALL = object : FloatPropertyCompat<View>("tall") {
            override fun getValue(view: View) = (view as TaskDock.Details).tallValue
            override fun setValue(view: View, value: Float) { (view as TaskDock.Details).tallValue = value }
        }

        private val PROGRESS = object : FloatPropertyCompat<TaskDock>("progress") {
            override fun getValue(dock: TaskDock) = dock.progress
            override fun setValue(dock: TaskDock, value: Float) { dock.progress = value }
        }
    }
}

internal fun hasLiveWorkerState(session: surf.comma.android.conversation.WorkerSession): Boolean =
    session.subscribed == true ||
        session.state != "stopped" ||
        session.status.isNotEmpty() ||
        session.updatedAt != null ||
        !session.issue.isNullOrEmpty()

internal fun workerSessionRenderKey(
    sessions: List<surf.comma.android.conversation.WorkerSession>,
): List<List<Any?>>? = sessions
    .takeIf { it.size > 1 }
    ?.map { listOf(it.participantId, it.label, it.slot, it.model, it.state, hasLiveWorkerState(it)) }
