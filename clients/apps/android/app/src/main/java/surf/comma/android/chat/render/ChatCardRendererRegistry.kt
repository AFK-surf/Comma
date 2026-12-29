package surf.comma.android.chat.render

import android.content.Context
import android.view.View
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.live.AgentRequestCardRenderer
import surf.comma.android.chat.live.AttachmentCardRenderer
import surf.comma.android.chat.live.CallLogCardRenderer
import surf.comma.android.chat.live.QuestionCardRenderer
import surf.comma.android.chat.live.TaskRefCardRenderer
import surf.comma.android.chat.model.TimelineBlockKinds
import surf.comma.android.tasks.ui.TaskInfoCardRenderer

/** 卡片比它所在的行左右各窄 20dp。每个 Cell 的 onMeasure 里都是这个数。 */
internal const val CARD_SIDE_INSET_DP = 40f

/**
 * Renderer boundary for structured timeline cards.
 *
 * Markdown, photos and status blocks use [ChatMessageCell]. A renderer is registered only when a
 * card needs a real native view (MapView today; weather and stock can be added without changing
 * ChatTimelineAdapter or the turn ordering code). The body height is known before the view loads,
 * which prevents network/image completion from reflowing the conversation.
 */
internal interface ChatCardRenderer {
    val kind: String
    val viewType: Int

    /** [cardWidthDp] 是卡片自己的宽度，也就是行宽减掉 [CARD_SIDE_INSET_DP]。 */
    fun bodyHeightDp(message: ChatMessage, cardWidthDp: Float): Float

    /**
     * Empty space at the bottom of the card's body that is part of its touch target. It counts toward the gap to the
     * next row, as a bubble's tail does, so the next row does not add its full gap below it.
     */
    fun bottomSlackDp(): Float = 0f

    fun create(context: Context): View
    fun bind(view: View, item: PreparedChatMessage)
    fun release(view: View) = Unit
}

/**
 * Card heights that depend on text, measured ahead of time with the screen's own type. Returns
 * null for a card it does not measure, which then keeps its renderer's fixed height.
 */
fun interface ChatCardHeights {
    fun bodyHeightPx(message: ChatMessage, rowWidthPx: Int, sideMarginPx: Int): Int?

    /** The height of a card drawn since its message came, read once on every layout; null leaves [bodyHeightPx]. */
    fun drawnHeightPx(message: ChatMessage, rowWidthPx: Int, sideMarginPx: Int): Int? = null

    /** These heights, and [other]'s for the cards these do not measure. */
    fun then(other: ChatCardHeights): ChatCardHeights {
        val first = this
        return object : ChatCardHeights {
            override fun bodyHeightPx(message: ChatMessage, rowWidthPx: Int, sideMarginPx: Int): Int? =
                first.bodyHeightPx(message, rowWidthPx, sideMarginPx) ?: other.bodyHeightPx(message, rowWidthPx, sideMarginPx)

            override fun drawnHeightPx(message: ChatMessage, rowWidthPx: Int, sideMarginPx: Int): Int? =
                first.drawnHeightPx(message, rowWidthPx, sideMarginPx) ?: other.drawnHeightPx(message, rowWidthPx, sideMarginPx)
        }
    }
}

internal object ChatCardRendererRegistry {
    const val MESSAGE_VIEW_TYPE = 0
    private const val PHOTO_VIEW_TYPE = 104
    private const val TASK_REF_VIEW_TYPE = 105
    private const val ATTACHMENT_VIEW_TYPE = 106
    private const val TASK_INFO_VIEW_TYPE = 109
    private const val CALL_LOG_VIEW_TYPE = 110
    private const val QUESTION_VIEW_TYPE = 112
    private const val AGENT_REQUEST_VIEW_TYPE = 113
    private const val MINI_APP_VIEW_TYPE = 114
    private const val SUGGESTIONS_VIEW_TYPE = 115
    private const val DYNAMIC_UI_VIEW_TYPE = 116
    private const val TASK_LIST_VIEW_TYPE = 117
    private const val THREAD_REPLIES_VIEW_TYPE = 118
    private const val THREAD_DIVIDER_VIEW_TYPE = 119
    private const val MINI_APP_BUILDING_VIEW_TYPE = 120
    private const val IMAGE_GENERATING_VIEW_TYPE = 121
    private val renderers: List<ChatCardRenderer> = listOf(
        surf.comma.android.settings.devices.DeviceSetupOfferCardRenderer(111),
        PhotoCardRenderer(TimelineBlockKinds.PHOTO_GRID, PHOTO_VIEW_TYPE),
        PhotoCardRenderer(TimelineBlockKinds.INLINE_PHOTO, PHOTO_VIEW_TYPE),
        TaskRefCardRenderer(TASK_REF_VIEW_TYPE),
        surf.comma.android.chat.live.TaskListCardRenderer(TASK_LIST_VIEW_TYPE),
        AttachmentCardRenderer(ATTACHMENT_VIEW_TYPE),
        TaskInfoCardRenderer(TASK_INFO_VIEW_TYPE),
        CallLogCardRenderer(CALL_LOG_VIEW_TYPE),
        QuestionCardRenderer(QUESTION_VIEW_TYPE),
        AgentRequestCardRenderer(AGENT_REQUEST_VIEW_TYPE),
        surf.comma.android.miniapps.MiniAppCardRenderer(MINI_APP_VIEW_TYPE),
        surf.comma.android.miniapps.MiniAppBuildingCardRenderer(MINI_APP_BUILDING_VIEW_TYPE),
        ImageGeneratingCardRenderer(IMAGE_GENERATING_VIEW_TYPE),
        surf.comma.android.chat.live.ChatSuggestionsRenderer(SUGGESTIONS_VIEW_TYPE),
        surf.comma.android.dynamicui.DynamicUiCardRenderer(DYNAMIC_UI_VIEW_TYPE),
        surf.comma.android.chat.live.ThreadRepliesRenderer(THREAD_REPLIES_VIEW_TYPE),
        surf.comma.android.chat.live.ThreadDividerRenderer(THREAD_DIVIDER_VIEW_TYPE),
    )

    fun forKind(kind: String?): ChatCardRenderer? =
        kind?.let { value -> renderers.firstOrNull { it.kind == value } }

    fun forViewType(viewType: Int): ChatCardRenderer? =
        renderers.firstOrNull { it.viewType == viewType }

    fun viewTypeFor(kind: String?): Int = forKind(kind)?.viewType ?: MESSAGE_VIEW_TYPE
}

private class PhotoCardRenderer(
    override val kind: String,
    override val viewType: Int,
) : ChatCardRenderer {
    // 照片格子同理：2×2 的图块自己决定高度。
    override fun bodyHeightDp(message: ChatMessage, cardWidthDp: Float): Float =
        PHOTO_CARD_BODY_HEIGHT_DP
    override fun create(context: Context): View = PhotoGridCell(context)
    override fun bind(view: View, item: PreparedChatMessage) = (view as PhotoGridCell).bind(item)
    override fun release(view: View) = (view as PhotoGridCell).releaseMedia()
}
