package surf.comma.android.tasks.ui

import android.annotation.SuppressLint
import android.content.Context
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.RectF
import android.text.TextUtils
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.graphics.ColorUtils
import androidx.dynamicanimation.animation.DynamicAnimation
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.chat.live.LiveRowKinds
import surf.comma.android.chat.live.TaskRefDisplay
import surf.comma.android.chat.live.WriterFace
import surf.comma.android.chat.live.taskRefDisplay
import surf.comma.android.core.CoreApi
import surf.comma.android.people.PersonAvatarView
import surf.comma.android.people.avatarStack
import surf.comma.android.settings.AvatarView
import surf.comma.android.shell.ModelLogos
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.theme.DesignMotion
import surf.comma.android.ui.theme.DesignSpring

/** Geometry for a compact chat Task list card, shared by background height precomputation and the view. */
class TaskListCardMetrics(theme: TaskTheme) {
    val padH = theme.dpInt(4f)
    val padV = theme.dpInt(4f)
    val rowPadH = theme.dpInt(10f)
    val rowHeight = theme.dpInt(40f)
    val icon = theme.dpInt(18f)
    val modelIcon = theme.dpInt(16f)
    val avatar = theme.dpInt(18f)
    val gap = theme.dpInt(10f)
    val tailGap = theme.dpInt(8f)
    val trailingGap = theme.dpInt(6f)
    val radius = theme.dp(12f)
    val rowRadius = theme.dp(8f)

    fun heightPx(rowCount: Int): Int = padV * 2 + rowCount.coerceAtLeast(1) * rowHeight
}

/**
 * Single bordered card hosting a compact vertical list of Tasks in chat when an agent outputs
 * more than two Tasks at once: status icon, single-line title, model badge, and user avatar.
 * Built purely in code with no nested scrolling container.
 */
@SuppressLint("ViewConstructor")
class TaskListCardView(context: Context, private val theme: TaskTheme = TaskTheme(context)) : ViewGroup(context) {
    val metrics = TaskListCardMetrics(theme)
    private val strings = TaskStrings(context)
    private val bounds = RectF()
    private val fill = Paint(Paint.ANTI_ALIAS_FLAG).apply { color = theme.bgPrimary }
    private val stroke = Paint(Paint.ANTI_ALIAS_FLAG).apply {
        style = Paint.Style.STROKE
        strokeWidth = theme.hairlinePx
        color = theme.borderPrimary
    }
    private val rows = ArrayList<CompactTaskRowView>()

    var onOpenTask: ((String) -> Unit)? = null

    val rowCount: Int get() = rows.size

    fun rowAt(index: Int): CompactTaskRowView = rows[index]

    init {
        setWillNotDraw(false)
    }

    fun bind(
        items: List<LiveRowKinds.TaskRef>,
        known: KnownTasks?,
        userAvatar: TaskListUserAvatar? = null,
        peopleFaces: Map<String, WriterFace> = emptyMap(),
        selfUserId: String? = null,
        avatarCore: CoreApi? = null,
    ) {
        while (rows.size > items.size) {
            val removed = rows.removeAt(rows.lastIndex)
            removeView(removed)
        }
        while (rows.size < items.size) {
            val row = CompactTaskRowView(context, theme, metrics, strings) { id ->
                onOpenTask?.invoke(id)
            }
            rows += row
            addView(row)
        }
        items.forEachIndexed { index, ref ->
            rows[index].bind(ref, taskRefDisplay(ref, known), userAvatar, peopleFaces, selfUserId, avatarCore)
        }
        requestLayout()
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val count = rows.size.coerceAtLeast(1)
        val desiredHeight = metrics.heightPx(count)
        val height = if (MeasureSpec.getMode(heightMeasureSpec) == MeasureSpec.EXACTLY) {
            MeasureSpec.getSize(heightMeasureSpec)
        } else {
            desiredHeight
        }
        setMeasuredDimension(width, height)
        val innerWidth = (width - metrics.padH * 2).coerceAtLeast(0)
        val widthSpec = MeasureSpec.makeMeasureSpec(innerWidth, MeasureSpec.EXACTLY)
        val rowHeightSpec = MeasureSpec.makeMeasureSpec(metrics.rowHeight, MeasureSpec.EXACTLY)
        for (row in rows) {
            row.measure(widthSpec, rowHeightSpec)
        }
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        var top = metrics.padV
        val left = metrics.padH
        for (row in rows) {
            row.layout(left, top, left + row.measuredWidth, top + row.measuredHeight)
            top += row.measuredHeight
        }
    }

    override fun onDraw(canvas: Canvas) {
        val inset = theme.hairlinePx / 2f
        bounds.set(inset, inset, width - inset, height - inset)
        canvas.drawRoundRect(bounds, metrics.radius, metrics.radius, fill)
        canvas.drawRoundRect(bounds, metrics.radius, metrics.radius, stroke)
    }
}

@SuppressLint("ViewConstructor", "ClickableViewAccessibility")
class CompactTaskRowView(
    context: Context,
    private val theme: TaskTheme,
    private val metrics: TaskListCardMetrics,
    private val strings: TaskStrings,
    private val onOpen: (String) -> Unit,
) : FrameLayout(context) {
    private val icon = TaskStatusIconView(context)
    private val title = TextView(context).apply {
        theme.applyTo(this, TaskType.cardTitle, theme.textPrimary)
        includeFontPadding = false
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
    }
    private val modelIcon = ImageView(context).apply {
        scaleType = ImageView.ScaleType.FIT_CENTER
        importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        visibility = GONE
    }
    private val avatarView = AvatarView(context).apply {
        visibility = GONE
    }
    private val requesterAvatarView = PersonAvatarView(context, 18).apply {
        visibility = GONE
    }
    private val collaboratorStackHolder = FrameLayout(context).apply {
        visibility = GONE
    }
    private val avatarSlot = FrameLayout(context).apply {
        visibility = GONE
    }
    private val row = LinearLayout(context).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        setPadding(metrics.rowPadH, 0, metrics.rowPadH, 0)
    }
    private val pressFill = rounded(0, metrics.rowRadius)
    private val pressColor = ColorUtils.setAlphaComponent(context.getColor(R.color.token_sidebar_item), 179)
    private val scaleX = DesignSpring(row, DynamicAnimation.SCALE_X, DesignMotion.springScale)
    private val scaleY = DesignSpring(row, DynamicAnimation.SCALE_Y, DesignMotion.springScale)

    private var taskId: String? = null
    private var collaboratorKey: String? = null

    val titleText: CharSequence get() = title.text
    val hasModelIcon: Boolean get() = modelIcon.visibility == VISIBLE && modelIcon.drawable != null
    val hasUserAvatar: Boolean get() = avatarView.visibility == VISIBLE
    val hasAvatar: Boolean get() = avatarSlot.visibility == VISIBLE
    var avatarKind: String = "none"
        private set
    var avatarLabel: String = ""
        private set
    val glyphBucket: TaskStatusBucket? get() = icon.bucket

    init {
        isFocusable = true
        row.background = pressFill
        row.addView(icon, LinearLayout.LayoutParams(metrics.icon, metrics.icon))
        row.addView(
            title,
            LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = metrics.gap
            },
        )
        row.addView(
            modelIcon,
            LinearLayout.LayoutParams(metrics.modelIcon, metrics.modelIcon).apply {
                marginStart = metrics.tailGap
            },
        )
        avatarSlot.addView(avatarView, LayoutParams(metrics.avatar, metrics.avatar, Gravity.CENTER))
        avatarSlot.addView(requesterAvatarView, LayoutParams(metrics.avatar, metrics.avatar, Gravity.CENTER))
        avatarSlot.addView(
            collaboratorStackHolder,
            LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT, Gravity.CENTER),
        )
        row.addView(
            avatarSlot,
            LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
                marginStart = metrics.trailingGap
            },
        )
        addView(row, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))
    }

    internal fun bind(
        ref: LiveRowKinds.TaskRef,
        display: TaskRefDisplay,
        userAvatar: TaskListUserAvatar? = null,
        peopleFaces: Map<String, WriterFace> = emptyMap(),
        selfUserId: String? = null,
        avatarCore: CoreApi? = null,
    ) {
        when (display) {
            is TaskRefDisplay.Ready -> {
                val task = display.task
                val bucket = task.bucket
                taskId = task.id
                isClickable = true
                icon.setStatus(bucket, theme.statusTint(bucket), spin = !task.isArchived)
                val titleValue = strings.title(task)
                if (title.text.toString() != titleValue) title.text = titleValue
                title.setTextColor(if (task.isArchived) theme.textTertiary else theme.textPrimary)
                val builtinLabel = context.getString(R.string.new_task_builtin_model)
                val model = task.model
                val modelName = model?.displayName(builtinLabel).orEmpty()
                val logo = model?.let { ModelLogos.drawable(context, it.resolvedVendor) }
                if (logo != null) {
                    modelIcon.setImageDrawable(logo)
                    modelIcon.visibility = VISIBLE
                } else {
                    modelIcon.setImageDrawable(null)
                    modelIcon.visibility = GONE
                }
                bindAvatar(task, userAvatar, peopleFaces, selfUserId, avatarCore)
                contentDescription = if (modelName.isEmpty()) {
                    "$titleValue, ${theme.statusLabel(bucket)}"
                } else {
                    "$titleValue, ${theme.statusLabel(bucket)}, $modelName"
                }
            }
            is TaskRefDisplay.Loading -> {
                taskId = display.taskId
                isClickable = true
                icon.setStatus(null, theme.fgQuaternary, spin = false)
                val titleValue = display.title ?: context.getString(R.string.chat_task_ref)
                if (title.text.toString() != titleValue) title.text = titleValue
                title.setTextColor(theme.textPrimary)
                clearTrailing()
                contentDescription = titleValue
            }
            TaskRefDisplay.Unavailable -> {
                taskId = null
                isClickable = false
                icon.setStatus(null, theme.fgQuaternary, spin = false)
                val titleValue = context.getString(R.string.chat_task_unavailable)
                if (title.text.toString() != titleValue) title.text = titleValue
                title.setTextColor(theme.textTertiary)
                clearTrailing()
                contentDescription = titleValue
            }
        }
    }

    private fun bindAvatar(
        task: TaskSummary,
        userAvatar: TaskListUserAvatar?,
        peopleFaces: Map<String, WriterFace>,
        selfUserId: String?,
        avatarCore: CoreApi?,
    ) {
        if (task.together.isNotEmpty()) {
            val fallbackName = context.getString(R.string.chat_someone)
            val faces = task.together.map { id ->
                val known = peopleFaces[id]
                val name = known?.name?.takeIf(String::isNotBlank)
                    ?: userAvatar?.name?.takeIf { id == selfUserId && it.isNotBlank() }
                    ?: fallbackName
                val source = known?.avatar?.let { raw -> runCatching { JSONObject(raw) }.getOrNull() }
                name to source
            }
            val total = maxOf(task.togetherCount, faces.size)
            val key = buildString {
                append(total)
                for ((name, source) in faces) {
                    append('|').append(name).append('=').append(source?.toString().orEmpty())
                }
            }
            if (collaboratorKey != key || collaboratorStackHolder.childCount == 0) {
                collaboratorKey = key
                collaboratorStackHolder.removeAllViews()
                collaboratorStackHolder.addView(
                    context.avatarStack(
                        faces = faces,
                        sizeDp = 18,
                        ring = R.color.token_bg_primary,
                        core = avatarCore,
                        max = 3,
                        total = total,
                    ),
                    LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT),
                )
            }
            avatarView.visibility = GONE
            requesterAvatarView.visibility = GONE
            collaboratorStackHolder.visibility = VISIBLE
            avatarSlot.visibility = VISIBLE
            avatarKind = "collaborators"
            avatarLabel = faces.joinToString(", ") { it.first }
            return
        }
        val requesterName = task.requestedByName?.takeIf { task.origin == "task_request" && it.isNotBlank() }
        if (requesterName != null) {
            val source = task.requestedByAvatar?.let { raw -> runCatching { JSONObject(raw) }.getOrNull() }
            requesterAvatarView.show(requesterName, source, avatarCore)
            avatarView.visibility = GONE
            collaboratorStackHolder.visibility = GONE
            requesterAvatarView.visibility = VISIBLE
            avatarSlot.visibility = VISIBLE
            avatarKind = "requester"
            avatarLabel = requesterName
            return
        }
        if (userAvatar != null && userAvatar.name.isNotBlank()) {
            avatarView.show(userAvatar.source, userAvatar.name, userAvatar.generation)
            requesterAvatarView.visibility = GONE
            collaboratorStackHolder.visibility = GONE
            avatarView.visibility = VISIBLE
            avatarSlot.visibility = VISIBLE
            avatarKind = "user"
            avatarLabel = userAvatar.name
        } else {
            clearAvatar()
        }
    }

    private fun clearAvatar() {
        avatarView.visibility = GONE
        requesterAvatarView.visibility = GONE
        collaboratorStackHolder.visibility = GONE
        avatarSlot.visibility = GONE
        avatarKind = "none"
        avatarLabel = ""
    }

    private fun clearTrailing() {
        modelIcon.setImageDrawable(null)
        modelIcon.visibility = GONE
        clearAvatar()
    }

    override fun onTouchEvent(event: MotionEvent): Boolean {
        if (isClickable) {
            when (event.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    pressFill.setColor(pressColor)
                    scaleX.animateTo(0.985f)
                    scaleY.animateTo(0.985f)
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    pressFill.setColor(0)
                    scaleX.animateTo(1f)
                    scaleY.animateTo(1f)
                }
            }
        }
        return super.onTouchEvent(event)
    }

    override fun performClick(): Boolean {
        super.performClick()
        taskId?.let(onOpen)
        return true
    }

    override fun onDetachedFromWindow() {
        scaleX.cancel()
        scaleY.cancel()
        row.scaleX = 1f
        row.scaleY = 1f
        pressFill.setColor(0)
        super.onDetachedFromWindow()
    }
}
