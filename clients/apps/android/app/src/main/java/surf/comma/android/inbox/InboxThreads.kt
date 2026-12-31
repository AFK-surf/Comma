package surf.comma.android.inbox

import android.content.Context
import android.text.TextUtils
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.core.view.isVisible
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.flowOf
import surf.comma.android.R
import surf.comma.android.auth.ConversationScope
import surf.comma.android.conversation.RouterThreadList
import surf.comma.android.conversation.sameRouterChat
import surf.comma.android.chat.live.collapseReplyQuote
import surf.comma.android.conversation.ThreadSummary
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.list.TaskRowView
import surf.comma.android.ui.kit.AttentionDot
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.glyph
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.pressedFill
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.kit.selectionTick
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.DesignTypography.Level

/**
 * The Router Chat's threads for the session's scope now, read as the Unread only toggle says: the server keeps only the
 * unread ones then, so a page of read threads never stands between the member and the next unread one. A new scope of
 * the same account's Router Chat in the same Workspace (a renewed session) keeps the list and follows the new scope;
 * another Workspace or account drops the list at once, so its threads never show here.
 */
internal class RouterThreadFeed(private val read: (ConversationScope, Boolean) -> Flow<RouterThreadList>) {
    var scope: ConversationScope? = null
        private set
    /** Whether [list] holds only the unread threads: what to pass on when reading more of it. */
    var unreadOnly = false
        private set
    var list = RouterThreadList()
        private set

    /** Follows [scopes] and [unreadOnly] until cancelled; [changed] after each change to [list]. */
    suspend fun follow(scopes: Flow<ConversationScope?>, unreadOnly: Flow<Boolean> = flowOf(false), changed: () -> Unit) {
        combine(scopes, unreadOnly.distinctUntilChanged(), ::Pair).collectLatest { (next, unread) ->
            val another = !sameRouterChat(next, scope)
            scope = next
            this.unreadOnly = unread
            if (another) {
                list = RouterThreadList()
                changed()
            }
            next ?: return@collectLatest
            read(next, unread).collect { value ->
                if (scope !== next || this.unreadOnly != unread) return@collect
                list = value
                changed()
            }
        }
    }
}

/** The Inbox's lists: everything by time, Tasks with Task Requests and the other people items, or the Router Chat's threads. */
enum class InboxCategory { ALL, TASKS, THREADS }

/**
 * The Inbox's choice of list: a row of separate capsules, the chosen one on a neutral fill, the others outlined. Each
 * capsule is a 48dp touch target. While Tasks or Threads is chosen, the other one carries a small dot when something
 * in it is unread; All shows everything, so then no capsule has a dot.
 */
class InboxCategorySwitch(context: Context, private val onSelect: (InboxCategory) -> Unit) : LinearLayout(context) {
    private val segments = InboxCategory.entries.associateWith { category -> Segment(context, category) }
    private val unread = HashSet<InboxCategory>()
    var selected = InboxCategory.ALL
        private set

    /** The capsule's view, for tests. */
    fun segment(category: InboxCategory): View = segments.getValue(category)

    /** Whether [category]'s capsule shows its unread dot, for tests. */
    fun dotShown(category: InboxCategory): Boolean = segments.getValue(category).dotShown

    init {
        orientation = HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        segments.values.forEachIndexed { index, segment ->
            addView(segment, LayoutParams(LayoutParams.WRAP_CONTENT, context.dp(48)).apply {
                if (index > 0) marginStart = context.dp(GAP_DP)
            })
            segment.setOnClickListener {
                if (selected == segment.category) return@setOnClickListener
                it.selectionTick()
                select(segment.category)
                onSelect(segment.category)
            }
        }
        segments.getValue(InboxCategory.ALL).id = R.id.inbox_tab_all
        segments.getValue(InboxCategory.TASKS).id = R.id.inbox_tab_tasks
        segments.getValue(InboxCategory.THREADS).id = R.id.inbox_tab_threads
        render()
    }

    /** Shows [category] as chosen. Choosing changes what is read, not where: the fills change at once. */
    fun select(category: InboxCategory) {
        selected = category
        render()
    }

    /** Whether [category] holds something unread; its dot shows only while the other of Tasks and Threads is chosen. */
    fun setUnread(category: InboxCategory, value: Boolean) {
        if (value) unread += category else unread -= category
        render()
    }

    private fun render() = segments.values.forEach { segment ->
        val dot = segment.category != InboxCategory.ALL && selected != InboxCategory.ALL &&
            selected != segment.category && segment.category in unread
        segment.render(selected == segment.category, dot)
    }

    private class Segment(context: Context, val category: InboxCategory) : FrameLayout(context) {
        private val title = context.label(Level.SMALL, R.color.token_text_primary, DesignFonts.medium).apply {
            setText(when (category) {
                InboxCategory.ALL -> R.string.inbox_tab_all
                InboxCategory.TASKS -> R.string.inbox_tab_tasks
                InboxCategory.THREADS -> R.string.inbox_tab_threads
            })
        }
        private val dot = AttentionDot(context)
        private val capsule = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(context.dp(14), 0, context.dp(14), 0)
            addView(title)
            addView(dot, LinearLayout.LayoutParams(LinearLayout.LayoutParams.WRAP_CONTENT, LinearLayout.LayoutParams.WRAP_CONTENT)
                .apply { marginStart = context.dp(6) })
        }
        private val radius = context.dp(CAPSULE_DP / 2).toFloat()
        private val chosenFill = rounded(context.getColor(R.color.token_bg_quaternary), radius)
        private val outline = rounded(android.graphics.Color.TRANSPARENT, radius, context.getColor(R.color.token_border_primary), context.dp(1))
        val dotShown: Boolean get() = dot.isVisible

        init {
            isClickable = true
            isFocusable = true
            addView(capsule, LayoutParams(LayoutParams.WRAP_CONTENT, context.dp(CAPSULE_DP), Gravity.CENTER_VERTICAL))
            tactile(0.96f)
        }

        fun render(chosen: Boolean, unread: Boolean) {
            isSelected = chosen
            capsule.background = if (chosen) chosenFill else outline
            title.setTextColor(context.getColor(if (chosen) R.color.token_text_primary else R.color.token_text_secondary))
            dot.isVisible = unread
            contentDescription = listOfNotNull(title.text, if (unread) context.getString(R.string.shell_unread) else null)
                .joinToString(", ")
        }
    }

    private companion object {
        const val CAPSULE_DP = 32
        const val GAP_DP = 6
    }
}

/**
 * What an Inbox row says, for each kind, as the desktop's Inbox says it. Every kind lays out on [InboxItemView]; these
 * choose its avatar, badge and lines.
 */
internal object InboxContext {
    /**
     * A Task's row. A member spoke in it (a Task together): who, over what they said, in the Task, with their face and a
     * people badge. Else its title over its Worker's latest line or where it stands, whatever thread it came from. The
     * avatar is who asked for it, else the app it came from; the badge, where it stands.
     */
    fun task(
        context: Context, task: TaskSummary, unread: Boolean, pinned: Boolean, age: String,
        self: Self?, faceOf: (String) -> surf.comma.android.chat.live.WriterFace?,
    ): InboxItem {
        val title = oneLine(task.title).ifEmpty { context.getString(R.string.task_title_fallback) }
        val latest = task.latestAgentText?.let { text ->
            oneLine(surf.comma.android.chat.live.meetingExcerpt(text)?.let { context.getString(it.resource) } ?: text)
        }?.takeIf(String::isNotEmpty)
        val bucket = task.listBucket.takeIf { !task.isArchived } ?: TaskStatusBucket.ARCHIVED
        val requester = task.requestedByName?.let(::oneLine)?.takeIf { task.origin == "task_request" && it.isNotEmpty() }
        val avatar = if (requester != null) InboxAvatar.Person(requester, task.requestedByAvatar) else InboxAvatar.Origin(task.origin)
        task.latestCollabMessage?.takeIf { oneLine(it.text).isNotEmpty() }?.let { message ->
            val isSelf = message.userId != null && message.userId == self?.id
            val face = message.userId?.takeIf { !isSelf }?.let(faceOf)
            val named = message.userName?.let(::oneLine)?.takeIf(String::isNotEmpty) ?: face?.name?.let(::oneLine)?.takeIf(String::isNotEmpty)
            val speaker = when {
                isSelf -> context.getString(R.string.inbox_you)
                else -> named ?: context.getString(R.string.inbox_someone)
            }
            // The face is the person's own: the member's name for their own words, not "You".
            val faceName = if (isSelf) self?.name ?: speaker else named ?: speaker
            val said = oneLine(message.text)
            val where = context.getString(R.string.inbox_collab_in, title)
            return InboxItem(
                avatar = InboxAvatar.Person(faceName, if (isSelf) self?.avatar else face?.avatar),
                badge = InboxBadge(R.drawable.ic_tab_people_group_fill, InboxBadgeTone.PURPLE),
                title = said, unread = unread,
                eyebrow = speaker,
                time = age, pinned = pinned,
                footer = InboxFooter(R.drawable.ic_tab_people_group, where),
                description = describe(context, unread, pinned, age, speaker, said, where, statusLabel(context, bucket)),
            )
        }
        val badge = statusBadge(bucket)
        val line = latest ?: statusLabel(context, bucket)
        return InboxItem(
            avatar = avatar, badge = badge, title = title, subtitle = line,
            unread = unread, time = age, pinned = pinned,
            description = describe(context, unread, pinned, age, title, line,
                requester?.let { context.getString(R.string.ds_requests_from_person, it) }),
        )
    }

    /**
     * A Router Chat thread's row: its newest reply (or what waits for the member), over the thread its first words name.
     * Its avatar is the app it came from, with no badge.
     */
    fun thread(context: Context, thread: ThreadSummary, now: Long): InboxItem {
        val unread = thread.unread && !thread.muted
        val root = oneLine(thread.rootPreview.orEmpty())
        val reply = oneLine(thread.lastReplyPreview.orEmpty())
        // The newest reply is the row's words; without one, the root's, so the footer then names the Router.
        val usesRoot = !thread.hasPendingCard && reply.isEmpty()
        val message = when {
            thread.hasPendingCard -> context.getString(R.string.inbox_thread_pending)
            reply.isNotEmpty() -> reply
            else -> root.ifEmpty { context.getString(R.string.thread_title) }
        }
        val target = if (!usesRoot && root.isNotEmpty()) root else context.getString(R.string.inbox_router)
        val where = context.getString(R.string.inbox_thread_in, target)
        val age = if (thread.lastReplyAt > 0) TaskRowView.age(context, thread.lastReplyAt, now) else null
        return InboxItem(
            avatar = InboxAvatar.Origin(thread.rootPlatformSource ?: "comma"), badge = null,
            title = message, unread = unread,
            time = age, muted = thread.muted, pending = thread.hasPendingCard,
            footer = InboxFooter(R.drawable.ic_chat_bubble, where),
            description = listOfNotNull(
                if (unread) context.getString(R.string.shell_unread) else null,
                if (thread.muted) context.getString(R.string.thread_muted) else null,
                message, where, age,
            ).joinToString(", "),
        )
    }

    /** A Task's status as a badge: its filled glyph in its colour. In progress turns while motion is on. */
    fun statusBadge(bucket: TaskStatusBucket): InboxBadge = when (bucket) {
        TaskStatusBucket.IN_PROGRESS -> InboxBadge(R.drawable.ic_inbox_badge_loader, InboxBadgeTone.GRAY, InboxBadgeShape.BARE, spins = true)
        TaskStatusBucket.NEEDS_REVIEW -> InboxBadge(R.drawable.ic_inbox_badge_exclamation_circle, InboxBadgeTone.WARNING, InboxBadgeShape.ROUND)
        TaskStatusBucket.DONE -> InboxBadge(R.drawable.ic_inbox_badge_circle_check, InboxBadgeTone.SUCCESS, InboxBadgeShape.ROUND)
        TaskStatusBucket.CANCELLED -> InboxBadge(R.drawable.ic_inbox_badge_circle_x, InboxBadgeTone.ERROR, InboxBadgeShape.ROUND)
        TaskStatusBucket.LOOPS -> InboxBadge(R.drawable.ic_inbox_badge_infinity, InboxBadgeTone.BRAND)
        TaskStatusBucket.ARCHIVED -> InboxBadge(R.drawable.ic_inbox_badge_archive, InboxBadgeTone.GRAY)
    }

    /** The member, as their own words in a Task together show them: their user id, name and avatar source. */
    data class Self(val id: String, val name: String?, val avatar: String? = null)

    private fun statusLabel(context: Context, bucket: TaskStatusBucket) = context.getString(surf.comma.android.tasks.ui.statusLabelRes(bucket))

    /** What a reader hears for a row: unread first, its words, then pinned and its age. */
    private fun describe(context: Context, unread: Boolean, pinned: Boolean, age: String?, vararg words: String?): String =
        (listOf(if (unread) context.getString(R.string.shell_unread) else null) + words +
            listOf(if (pinned) context.getString(R.string.task_pinned) else null, age)).filterNotNull().joinToString(", ")

    /** [text] on one line: its breaks and runs of spaces become single spaces, as a one-line row shows it. */
    fun oneLine(text: String): String = collapseReplyQuote(text, LINE_CHARS)

    private const val LINE_CHARS = 200
}
