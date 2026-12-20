package surf.comma.android.chat.live

import androidx.activity.ComponentActivity
import surf.comma.android.chat.model.ChatAttachment
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.media.AttachmentDisplay
import surf.comma.android.media.ImageDimensions
import surf.comma.android.media.MediaComponents
import surf.comma.android.media.MediaSource
import surf.comma.android.media.ViewerImage
import surf.comma.android.media.mediaCacheKey
import surf.comma.android.media.viewer.ChatMediaLink
import surf.comma.android.media.viewer.ImageViewerActivity

/** The expanded and browsed state of a list's multi-image groups, kept while the list is shown. */
internal class ChatImageGroups : ImageGroupHost {
    private val expanded = HashMap<Long, Boolean>()
    private val browse = HashMap<Long, MediaImageGroupBrowseState>()

    override fun isExpanded(rowId: Long): Boolean = expanded[rowId] == true
    override fun setExpanded(rowId: Long, expanded: Boolean) {
        this.expanded[rowId] = expanded
    }
    override fun browseState(rowId: Long): MediaImageGroupBrowseState = browse[rowId] ?: MediaImageGroupBrowseState()
    override fun setBrowseState(rowId: Long, state: MediaImageGroupBrowseState) {
        browse[rowId] = state
    }

    /** The viewer paged to [imageIndex] of [rowId]'s group: its front card follows. */
    fun align(rows: List<PreparedChatMessage>, rowId: Long, imageIndex: Int) {
        val count = rows.firstOrNull { it.message.id == rowId }?.message?.imageGroup?.size ?: return
        browse[rowId] = browseState(rowId).alignPreview(count, imageIndex)
    }
}

/**
 * Gives a list's attachments what they show with: the media session they are read in, and a size that stays the same
 * for as long as the list keeps [frozen] (read once from the message, the image cache or the video cover).
 */
internal suspend fun chatMediaResolver(
    media: MediaComponents,
    frozen: MutableMap<MediaSource, ImageDimensions>,
    previews: Map<MediaSource, ViewerImage.Local> = emptyMap(),
): (ChatAttachment) -> ChatAttachment {
    val captured = media.http.session.value
    val images = media.images()
    val covers = media.covers()
    return { attachment ->
        val source = attachment.file.source
        if (source == null || attachment.display == AttachmentDisplay.FILE) attachment.copy(session = captured?.id) else {
            val dimensions = frozen.getOrPut(source) {
                attachment.dimensions ?: images.dimensions(source) ?:
                captured?.let { covers.dimensions(mediaCacheKey(it, source)) } ?:
                if (attachment.display == AttachmentDisplay.VIDEO) ImageDimensions(16, 9) else ImageDimensions(1, 1)
            }
            attachment.copy(dimensions = dimensions, preview = previews[source], session = captured?.id)
        }
    }
}

/**
 * Opens the viewer at [item] (and [imageIndex] inside a multi-image group) over the images and videos of [rows], in
 * list order: at most [window] on either side of it. Paging there calls [align] for the source group's front card and
 * [reveal] for each page's tile.
 */
internal fun openChatMedia(
    activity: ComponentActivity,
    media: MediaComponents,
    rows: List<PreparedChatMessage>,
    item: PreparedChatMessage,
    imageIndex: Int,
    reveal: (Long) -> Unit,
    align: (Long, Int) -> Unit,
    window: Int = 100,
) {
    val session = media.http.session.value ?: return
    data class Entry(val rowId: Long, val groupIndex: Int, val viewer: ViewerImage)
    val flattened = ArrayList<Entry>()
    for (row in rows) {
        val group = row.message.imageGroup
        if (group.isNotEmpty()) {
            group.forEachIndexed { idx, att ->
                if (att.file.source != null && (att.session == null || att.session == session.id)) {
                    att.viewerItem()?.let { flattened += Entry(row.message.id, idx, it) }
                }
            }
        } else {
            val attachment = row.message.attachment
            if (attachment != null && attachment.file.source != null && attachment.display != AttachmentDisplay.FILE &&
                (attachment.session == null || attachment.session == session.id)
            ) {
                attachment.viewerItem()?.let { flattened += Entry(row.message.id, -1, it) }
            }
        }
    }
    val targetGroupIndex = if (item.message.imageGroup.isNotEmpty()) imageIndex else -1
    val at = flattened.indexOfFirst { it.rowId == item.message.id && it.groupIndex == targetGroupIndex }
    if (at < 0) return
    val shown = flattened.subList((at - window).coerceAtLeast(0), (at + window + 1).coerceAtMost(flattened.size))
    val index = shown.indexOfFirst { it.rowId == item.message.id && it.groupIndex == targetGroupIndex }
    if (index < 0) return
    ChatMediaLink.reveal = reveal
    ChatMediaLink.onAlignGroup = align
    ImageViewerActivity.startFromChat(
        context = activity,
        items = shown.map { it.viewer },
        rows = shown.map { it.rowId },
        index = index,
        groupIndices = shown.map { it.groupIndex },
    )
}
