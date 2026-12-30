package surf.comma.android.chat.render

import android.animation.ValueAnimator
import android.content.Context
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.view.View
import android.view.animation.AccelerateDecelerateInterpolator
import android.widget.FrameLayout
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.chat.live.LiveRowKinds
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.tactile

/**
 * Dedicated 4:3 image-generation placeholder shown under a delegated image-generation Task card while in progress.
 * Matches Desktop's `#9259` `ChatImageGeneratingCard` geometry: up to 320dp wide, 4:3 aspect ratio, 12dp radius,
 * hairline border, and a soft diagonal refraction sheen.
 */
internal class ImageGeneratingCardRenderer(override val viewType: Int) : ChatCardRenderer {
    override val kind = LiveRowKinds.IMAGE_GENERATING

    override fun bodyHeightDp(message: ChatMessage, cardWidthDp: Float): Float {
        val w = cardWidthDp.coerceIn(120f, MAX_WIDTH_DP)
        return w * 3f / 4f
    }

    override fun create(context: Context): View = ImageGeneratingChatRow(context)

    override fun bind(view: View, item: PreparedChatMessage) = (view as ImageGeneratingChatRow).bind(item)

    private companion object {
        const val MAX_WIDTH_DP = 320f
    }
}

internal class ImageGeneratingChatRow(context: Context) : FrameLayout(context) {
    private val borderWidthPx = (context.resources.displayMetrics.density * 0.5f).toInt().coerceAtLeast(1)
    private val cardRadiusPx = context.dp(12).toFloat()
    private val maxWidthPx = context.dp(320)

    private val card = FrameLayout(context).apply {
        clipToOutline = true
        isClickable = true
        tactile()
    }
    private val sheen = View(context)
    private var item: PreparedChatMessage? = null
    private var taskId: String? = null
    private var animator: ValueAnimator? = null

    init {
        applySheenTheme()
        sheen.rotation = 14f
        sheen.translationX = -maxWidthPx.toFloat()
        card.addView(sheen, LayoutParams(context.dp(160), context.dp(320)).apply {
            gravity = Gravity.START or Gravity.CENTER_VERTICAL
        })
        card.setOnClickListener {
            val id = taskId?.takeIf { it.isNotBlank() } ?: return@setOnClickListener
            surf.comma.android.tasks.ui.TaskRefDirectory.find(this)?.open(id)
        }
        addView(card)
    }

    private fun applySheenTheme() {
        card.background = GradientDrawable().apply {
            shape = GradientDrawable.RECTANGLE
            cornerRadius = cardRadiusPx
            setColor(context.getColor(R.color.image_placeholder))
            setStroke(borderWidthPx, context.getColor(R.color.token_border_primary))
        }
        val dark = (context.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
        val sheenPeak = if (dark) Color.argb(24, 255, 255, 255) else Color.argb(140, 255, 255, 255)
        sheen.background = GradientDrawable(
            GradientDrawable.Orientation.LEFT_RIGHT,
            intArrayOf(Color.TRANSPARENT, sheenPeak, Color.TRANSPARENT),
        )
    }

    fun bind(item: PreparedChatMessage) {
        this.item = item
        val json = runCatching { JSONObject(item.message.cardPayload.orEmpty()) }.getOrNull()
        this.taskId = json?.optString("taskId")?.takeIf { it.isNotBlank() }
        card.contentDescription = context.getString(R.string.chat_generating_image)
        applySheenTheme()
        requestLayout()
    }

    override fun onAttachedToWindow() {
        super.onAttachedToWindow()
        startShimmer()
    }

    override fun onDetachedFromWindow() {
        animator?.cancel()
        animator = null
        super.onDetachedFromWindow()
    }

    private var lastShimmerWidthPx = 0

    private fun startShimmer() {
        animator?.cancel()
        if (!ValueAnimator.areAnimatorsEnabled()) {
            sheen.visibility = View.GONE
            return
        }
        val cw = card.measuredWidth.takeIf { it > 0 } ?: maxWidthPx
        val sw = (cw * 0.5f).toInt().coerceAtLeast(1)
        val lp = sheen.layoutParams
        if (lp != null && (lp.width != sw || lp.height != cw)) {
            lp.width = sw
            lp.height = cw
            sheen.layoutParams = lp
        }
        lastShimmerWidthPx = cw
        sheen.visibility = View.VISIBLE
        val start = -sw.toFloat() * 1.25f
        val end = cw.toFloat() + sw.toFloat() * 0.5f
        animator = ValueAnimator.ofFloat(start, end).apply {
            duration = 2000L
            repeatCount = ValueAnimator.INFINITE
            interpolator = AccelerateDecelerateInterpolator()
            addUpdateListener { sheen.translationX = it.animatedValue as Float }
            start()
        }
    }

    override fun onMeasure(widthMeasureSpec: Int, heightMeasureSpec: Int) {
        val current = item
        val width = MeasureSpec.getSize(widthMeasureSpec)
        val height = current?.cellHeightPx ?: 0
        setMeasuredDimension(width, height)
        val side = current?.sideMarginPx ?: 0
        val cardWidth = (width - side * 2).coerceIn(0, maxWidthPx)
        val cardHeight = (height - (current?.topMarginPx ?: 0)).coerceAtLeast(0)
        card.measure(
            MeasureSpec.makeMeasureSpec(cardWidth, MeasureSpec.EXACTLY),
            MeasureSpec.makeMeasureSpec(cardHeight, MeasureSpec.EXACTLY),
        )
    }

    override fun onLayout(changed: Boolean, l: Int, t: Int, r: Int, b: Int) {
        val current = item ?: return
        val left = if (current.message.role == ChatRole.USER) width - current.sideMarginPx - card.measuredWidth else current.sideMarginPx
        card.layout(left, current.topMarginPx, left + card.measuredWidth, current.topMarginPx + card.measuredHeight)
        if (isAttachedToWindow && card.measuredWidth > 0 && card.measuredWidth != lastShimmerWidthPx) {
            startShimmer()
        }
    }
}
