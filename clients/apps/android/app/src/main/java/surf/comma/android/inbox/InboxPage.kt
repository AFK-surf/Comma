package surf.comma.android.inbox

import android.content.res.ColorStateList
import android.text.format.DateUtils
import android.view.Gravity
import android.view.View
import android.view.ViewGroup
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.TextView
import androidx.core.view.isVisible
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.auth.AuthState
import surf.comma.android.auth.ConversationScope
import surf.comma.android.conversation.RouterThreadList
import surf.comma.android.conversation.RouterThreads
import surf.comma.android.conversation.ThreadSummary
import surf.comma.android.conversation.ThreadsStatus
import surf.comma.android.people.InvitationSheet
import surf.comma.android.people.PeopleModel
import surf.comma.android.people.peopleScope
import surf.comma.android.scroll.widget.LinearLayoutManager
import surf.comma.android.scroll.widget.RecyclerView
import surf.comma.android.settings.ConfirmDialog
import surf.comma.android.settings.desktop.TaskRequestsModel
import surf.comma.android.settings.desktop.int
import surf.comma.android.settings.desktop.json
import surf.comma.android.settings.desktop.string
import surf.comma.android.shell.Shell
import surf.comma.android.tasks.TaskStatusBucket
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.list.Checkbox
import surf.comma.android.tasks.list.FilterChoices
import surf.comma.android.tasks.list.FilterSheet
import surf.comma.android.tasks.list.SwipeAction
import surf.comma.android.tasks.list.SwipeRow
import surf.comma.android.tasks.list.TaskListFilter
import surf.comma.android.tasks.list.TaskRowView
import surf.comma.android.ui.ActionMenu
import surf.comma.android.ui.kit.CapsuleButton
import surf.comma.android.ui.kit.EmptyStateView
import surf.comma.android.ui.kit.Row
import surf.comma.android.ui.kit.RowsAdapter
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.glass
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.pressedFill
import surf.comma.android.ui.kit.selectionTick
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography.Level
import java.util.Calendar

/**
 * The Inbox tab: Tasks that finished or need the member's review plus incoming and sent Task Requests,
 * Collaborative Task invitations, and People joined notices, merged chronologically by day as on the desktop.
 * Read, unread and cleared are this device's marks. Tapping the tab again scrolls to the top.
 *
 * Capsules over the list choose what it shows: everything ([InboxCategory.ALL], the default), with the Router Chat's
 * threads among the rest by the time of their newest reply; only Tasks & Requests; or only the threads, as the core
 * lists them for the Workspace shown. A thread row opens its thread's page. Unread only, beside the capsules, applies
 * to every list.
 */
class InboxPage(private val shell: Shell) : LinearLayout(shell.activity) {
    private val activity = shell.activity
    private val store = shell.store
    private val adapter = RowsAdapter()
    private val list = RecyclerView(activity).apply {
        id = R.id.inbox_list
        layoutManager = LinearLayoutManager(activity)
        adapter = this@InboxPage.adapter
        clipToPadding = false
        itemAnimator = surf.comma.android.scroll.widget.DefaultItemAnimator()
        addItemDecoration(InboxDividers(ROW_TYPES))
    }
    private val empty = EmptyStateView(activity).apply { isVisible = false }
    private val threadsAdapter = RowsAdapter()
    private val threadsList = RecyclerView(activity).apply {
        id = R.id.inbox_threads_list
        layoutManager = LinearLayoutManager(activity)
        adapter = this@InboxPage.threadsAdapter
        clipToPadding = false
        itemAnimator = surf.comma.android.scroll.widget.DefaultItemAnimator()
        addItemDecoration(InboxDividers(ROW_TYPES))
        isVisible = false
    }
    private val threadsEmpty = EmptyStateView(activity).apply { isVisible = false }
    private val categories = InboxCategorySwitch(activity) { showCategory(it) }
    /** Which list shows; a new Workspace shows All again. */
    var category = InboxCategory.ALL
        private set
    private val routerThreads = RouterThreads(surf.comma.android.auth.AuthGraph.core(activity))
    /** The threads of the Router Chat shown now; another Workspace's list is dropped at once. */
    private val threadFeed = RouterThreadFeed(routerThreads::list)
    private val threadScope: ConversationScope? get() = threadFeed.scope
    private val threadList: RouterThreadList get() = threadFeed.list
    private lateinit var tools: View
    private lateinit var filterButton: View
    /** Unread only, for every list: a 40dp by 48dp target with a quiet brand fill while on. */
    private lateinit var unreadButton: FrameLayout
    private val unreadIcon = ImageView(activity).apply { setImageResource(R.drawable.ic_inbox_mark_unread) }
    private val filterCount: TextView = activity.label(Level.REGULAR, R.color.token_text_primary, DesignFonts.medium).apply { fontFeatureSettings = "tnum" }
    private val bar = FrameLayout(activity)
    private var filter = InboxProjection.DEFAULT_FILTER
        set(value) {
            if (field != value) fillPages = 0
            field = value
        }
    /** Unread only, as the thread list reads it: the server keeps the unread threads. */
    private val unreadOnlyState = MutableStateFlow(false)
    private var unreadOnly = false
        set(value) {
            if (field != value) fillPages = 0
            field = value
            unreadOnlyState.value = value
        }
    private var filterSheet: FilterSheet? = null
    private var workspaceId: String? = null
    private var fillPages = 0
    /** People & requests model for the active workspace (`taskRequests` + `collaborations`). */
    private var people: PeopleModel? = null
    private val mutableHasWaiting = MutableStateFlow(false)

    /** True while an incoming Task Request or Collaborative Task invitation waits on the member (lights the tab dot). */
    val hasWaiting: StateFlow<Boolean> = mutableHasWaiting.asStateFlow()
    private val mutableHasUnreadThreads = MutableStateFlow(false)

    /**
     * True while the Router Chat of the Workspace shown now has an unread thread that is not muted (lights the tab dot).
     * It follows the thread list the Inbox already reads, so it adds no request, and goes false with another Workspace.
     */
    val hasUnreadThreads: StateFlow<Boolean> = mutableHasUnreadThreads.asStateFlow()

    /** Opens a Task Request's detail page in the shell's Inbox stack. */
    internal var onOpenRequest: ((TaskRequestsModel, JSONObject, Boolean) -> Unit)? = null

    /** Opens a person's page in the People tab (when tapping a people-joined notice). */
    internal var onOpenPerson: ((String) -> Unit)? = null

    /** Opens a Router Chat thread's page in the shell's Inbox stack, in the Workspace it was listed for. */
    internal var onOpenThread: ((ConversationScope, String) -> Unit)? = null

    /** The threads the list shows now, for tests. */
    internal val threads: RouterThreadList get() = threadList

    init {
        orientation = VERTICAL
        setBackgroundColor(activity.getColor(R.color.token_bg_primary))
        bar.addView(activity.label(Level.LARGE, R.color.token_text_primary, DesignFonts.semibold).apply {
            setText(R.string.inbox_title)
            isAccessibilityHeading = true
        }, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
        tools = surf.comma.android.ui.widget.GlassCapsule(activity).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            glassOver(R.color.token_bg_primary) { glass(elevated = false) }
            addView(FrameLayout(activity).apply {
                addView(icon(R.drawable.ic_inbox_actions), FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
                contentDescription = activity.getString(R.string.inbox_actions)
                tactile(0.92f)
                setOnClickListener { bulkMenu(it) }
            }, LayoutParams(activity.dp(44), activity.dp(44)))
        }
        bar.addView(tools, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, activity.dp(44), Gravity.CENTER_VERTICAL or Gravity.END).apply {
            marginEnd = activity.dp(16)
        })
        addView(bar, LayoutParams(LayoutParams.MATCH_PARENT, activity.dp(56)))
        unreadButton = FrameLayout(activity).apply {
            id = R.id.inbox_unread_only
            addView(View(activity).apply {
                background = surf.comma.android.ui.kit.rounded(androidx.core.graphics.ColorUtils.setAlphaComponent(
                    activity.getColor(R.color.token_bg_brand_solid), 0x24), activity.dp(16).toFloat())
                importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            }, FrameLayout.LayoutParams(activity.dp(32), activity.dp(32), Gravity.CENTER))
            addView(unreadIcon, FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
            contentDescription = activity.getString(R.string.filter_unread_only)
            tactile(0.92f)
            setOnClickListener {
                it.selectionTick()
                unreadOnly = !unreadOnly
                renderUnreadButton()
                render()
                renderThreads()
            }
        }
        filterButton = LinearLayout(activity).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER
            minimumWidth = activity.dp(40)
            setPadding(activity.dp(10), 0, activity.dp(10), 0)
            addView(icon(R.drawable.ic_list_filter))
            addView(filterCount, LayoutParams(-2, -2).apply { marginStart = activity.dp(4) })
            contentDescription = activity.getString(R.string.home_filters)
            tactile(0.92f)
            setOnClickListener { openFilters() }
        }
        addView(LinearLayout(activity).apply {
            id = R.id.inbox_category_bar
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(categories, LayoutParams(0, activity.dp(48), 1f))
            addView(unreadButton, LayoutParams(activity.dp(40), activity.dp(48)).apply { marginStart = activity.dp(4) })
            addView(filterButton, LayoutParams(LayoutParams.WRAP_CONTENT, activity.dp(48)))
        }, LayoutParams(LayoutParams.MATCH_PARENT, activity.dp(48)).apply {
            // The first capsule's edge is the avatars' and the days' column.
            marginStart = activity.dp(InboxItemView.AVATAR_START_DP); marginEnd = activity.dp(6); bottomMargin = activity.dp(4)
        })
        renderUnreadButton()
        addView(FrameLayout(activity).apply {
            addView(list)
            addView(empty)
            addView(threadsList)
            addView(threadsEmpty)
        }, LayoutParams(LayoutParams.MATCH_PARENT, 0, 1f))
        list.addOnScrollListener(object : RecyclerView.OnScrollListener() {
            override fun onScrolled(recyclerView: RecyclerView, dx: Int, dy: Int) {
                if (list.canScrollVertically(1)) return
                loadMore()
                if (allThreadsHaveMore) loadMoreThreads()
            }
        })
        threadsList.addOnScrollListener(object : RecyclerView.OnScrollListener() {
            override fun onScrolled(recyclerView: RecyclerView, dx: Int, dy: Int) { if (!threadsList.canScrollVertically(1)) loadMoreThreads() }
        })
        bind()
    }

    private fun icon(res: Int) = ImageView(activity).apply {
        setImageResource(res)
        imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_primary))
        layoutParams = LayoutParams(activity.dp(20), activity.dp(20))
    }

    private fun bind() {
        activity.lifecycleScope.launch {
            activity.repeatOnLifecycle(Lifecycle.State.STARTED) {
                try {
                    kotlinx.coroutines.coroutineScope {
                        launch { combine(store.tasks.state, store.pinned, store.inboxMarks) { _, _, _ -> }.collect { render() } }
                        // The compact ages move on by the minute.
                        launch { while (true) { delay(60_000); render(force = true); renderThreads() } }
                        // The threads of the Router Chat shown now; another Workspace's list is dropped at once. With
                        // the threads off (their Debug flag) none is read: no list, no Threads, no thread rows in All.
                        val threadsOn = surf.comma.android.settings.SettingsGraph.local(activity).state
                            .map { it.routerThreads }.distinctUntilChanged()
                        launch {
                            threadsOn.collect { on ->
                                categories.visibility = if (on) View.VISIBLE else View.INVISIBLE
                                if (!on && category != InboxCategory.ALL) showCategory(InboxCategory.ALL)
                            }
                        }
                        launch {
                            val scopes = combine(store.auth.conversationScope, threadsOn) { scope, on -> scope?.takeIf { on } }
                            threadFeed.follow(scopes, unreadOnlyState) {
                                renderThreads()
                                if (category == InboxCategory.ALL) render()
                            }
                        }
                        launch {
                            // Collecting again on each return to the foreground re-reads the same workspace, which keeps its filter.
                            store.auth.state.collect { state ->
                                val id = (state as? AuthState.Connected)?.selection?.workspace?.id
                                if (id != workspaceId || people?.scope?.current != true) followPeople()
                                if (id != workspaceId) {
                                    workspaceId = id
                                    // A new workspace opens on the default filter again, on All.
                                    filter = InboxProjection.DEFAULT_FILTER
                                    unreadOnly = false
                                    renderUnreadButton()
                                    showCategory(InboxCategory.ALL)
                                    render()
                                }
                            }
                        }
                    }
                } finally {
                    people?.scope?.close()
                    people = null
                    mutableHasWaiting.value = false
                }
            }
        }
    }

    private fun followPeople() {
        people?.scope?.close()
        people = peopleScope(activity)?.let { scope ->
            PeopleModel(scope, (store.auth.state.value as? AuthState.Connected)?.account?.id).also { model ->
                scope.onChange { render() }
                model.follow()
            }
        }
        mutableHasWaiting.value = peopleData().hasWaiting
    }

    /** Refreshes `taskRequests` and `collaborations` when the Inbox tab is shown. */
    fun refreshPeople() {
        val model = people ?: return
        model.scope.work.launch { model.refresh() }
    }

    private fun peopleData(): InboxPeopleData {
        val model = people ?: return InboxPeopleData.EMPTY
        val fallbackTitle = activity.getString(R.string.ds_requests_request)
        val reviewable = model.requests.rows("incoming") + model.requests.rows("received").filter {
            it.string("status") != "pending" && when (it.optJSONObject("cft")?.optJSONObject("reply")?.string("status")) {
                "pending_review", "publishing", "publish_uncertain" -> true
                else -> false
            }
        }
        val incoming = reviewable.mapNotNull { raw ->
            val id = raw.string("id") ?: return@mapNotNull null
            val sender = raw.optJSONObject("sender")
            val senderName = raw.optJSONObject("cft")?.string("org_name") ?: sender?.string("name") ?: sender?.string("email").orEmpty()
            val title = raw.string("title")?.takeIf { it.isNotBlank() } ?: fallbackTitle
            InboxIncomingRequest(
                id = id,
                title = title,
                senderId = sender?.string("id"),
                senderName = senderName,
                createdAtMillis = (raw.int("created_at") ?: 0L) * 1000L,
            )
        }
        val invitations = model.collaborations.filter { it.invited }.map { item ->
            InboxCollaborationInvite(
                id = item.id,
                title = item.title,
                hostId = item.hostId,
                hostName = item.hostName,
                invitedAtMillis = (item.invitedAt ?: 0L) * 1000L,
            )
        }
        val sent = model.requests.rows("sent").mapNotNull { raw ->
            val id = raw.string("id") ?: return@mapNotNull null
            val status = raw.string("status") ?: "pending"
            if (status == "withdrawn") return@mapNotNull null
            val workspace = raw.optJSONObject("workspace")
            val owner = workspace?.optJSONObject("owner")
            val recipient = owner?.string("name") ?: owner?.string("email") ?: workspace?.string("name").orEmpty()
            val title = raw.string("title")?.takeIf { it.isNotBlank() } ?: fallbackTitle
            val atSec = raw.int("task_updated_at") ?: raw.int("decided_at") ?: raw.int("created_at") ?: 0L
            InboxSentRequest(
                id = id,
                title = title,
                recipientName = recipient,
                status = status,
                taskStatus = raw.string("task_status"),
                updatedAtMillis = atSec * 1000L,
            )
        }
        val joined = model.requests.rows("grants").mapNotNull { raw ->
            if (raw.string("status") != "active" || !raw.optBoolean("from_invite")) return@mapNotNull null
            val id = raw.string("id") ?: return@mapNotNull null
            val grantee = raw.optJSONObject("grantee") ?: return@mapNotNull null
            val granteeId = grantee.string("id") ?: return@mapNotNull null
            val acceptedAt = raw.int("accepted_at") ?: return@mapNotNull null
            val name = grantee.string("name") ?: grantee.string("email").orEmpty()
            if (name.isBlank()) return@mapNotNull null
            InboxPeopleJoined(
                id = id,
                granteeId = granteeId,
                granteeName = name,
                acceptedAtMillis = acceptedAt * 1000L,
            )
        }
        return InboxPeopleData(incoming = incoming, invitations = invitations, sent = sent, joined = joined)
    }

    fun setInsets(top: Int, bottom: Int) {
        (bar.layoutParams as LayoutParams).topMargin = top
        list.setPadding(0, 0, 0, bottom + activity.dp(12))
        empty.setPadding(0, 0, 0, bottom)
        threadsList.setPadding(0, 0, 0, bottom + activity.dp(12))
        threadsEmpty.setPadding(0, 0, 0, bottom)
        requestLayout()
    }

    fun reselected() = (if (category == InboxCategory.THREADS) threadsList else list).smoothScrollToPosition(0)

    /**
     * Shows [next]'s list. Switching is a change of what is read, not a move: the lists swap at once. All and Tasks &
     * Requests share one list; Threads has its own, where the Task filters do not apply.
     */
    fun showCategory(next: InboxCategory) {
        if (categories.selected != next) categories.select(next)
        if (category == next) return
        category = next
        val threads = next == InboxCategory.THREADS
        list.isVisible = !threads
        threadsList.isVisible = threads
        // Threads keeps the filters' place, so Unread only stays where it is.
        filterButton.visibility = if (threads) View.INVISIBLE else View.VISIBLE
        filterButton.isClickable = !threads
        filterButton.isFocusable = !threads
        render()
        renderThreads()
        if (next != InboxCategory.TASKS) threadScope?.let { scope -> val unread = threadFeed.unreadOnly; activity.lifecycleScope.launch { routerThreads.refresh(scope, unread) } }
    }

    private fun renderUnreadButton() {
        unreadButton.getChildAt(0).isVisible = unreadOnly
        unreadButton.stateDescription = activity.getString(if (unreadOnly) R.string.ds_on else R.string.ds_off)
        unreadIcon.imageTintList = ColorStateList.valueOf(activity.getColor(
            if (unreadOnly) R.color.token_bg_brand_solid else R.color.token_text_primary))
    }

    /** Whether the unread-only toggle is on, for tests. */
    internal val unreadOnlyShown: Boolean get() = unreadOnly

    /**
     * The threads a list shows: with Unread only, those unread and not muted. In All, a chosen platform keeps the
     * threads whose root came from it, and a narrowed status leaves them out, as statuses are Tasks' own.
     */
    private fun shownThreads(inAll: Boolean, unread: Boolean = unreadOnly): List<ThreadSummary> {
        if (inAll && !showsThreadsInAll) return emptyList()
        val origins = filter.origins.takeIf { inAll }
        return threadList.items.filter { thread ->
            (!unread || thread.unread && !thread.muted) &&
                (origins == null || TaskListFilter.originKey(thread.rootPlatformSource) in origins)
        }
    }

    /** Whether All can show threads at all: a narrowed status leaves them out. A platform may match later pages. */
    private val showsThreadsInAll get() = filter.statuses == InboxProjection.DEFAULT_FILTER.statuses

    /** All waits on the Router Chat's first page of threads; with no Router Chat there is none to wait on. */
    private val allThreadsLoading get() = category == InboxCategory.ALL && showsThreadsInAll && threadScope != null &&
        threadList.status == ThreadsStatus.LOADING

    /** All has more threads to read; only then does reaching its end read them. Not after a failed read: see [threadsFailed]. */
    private val allThreadsHaveMore get() = category == InboxCategory.ALL && showsThreadsInAll && threadList.hasMore && !threadsFailed

    /**
     * The last read of threads failed while more remain. Reaching the list's end then reads nothing by itself, or each
     * failure's update would ask again at once; the member asks with the list's Try Again.
     */
    private val threadsFailed get() = threadList.error != null && threadList.hasMore

    /** Reads the next page of threads, when the list's end comes into view; never again by itself after a failure. */
    private fun loadMoreThreads() {
        if (threadList.error != null) return
        readMoreThreads()
    }

    private fun readMoreThreads() {
        val scope = threadScope ?: return
        if (!threadList.hasMore || threadList.loadingMore) return
        val unread = threadFeed.unreadOnly
        activity.lifecycleScope.launch { routerThreads.loadMore(scope, unread) }
    }

    /** The row that reads the threads again after a failed read, on the member's tap. */
    private fun threadsRetryRow() = Row("thread-retry", TYPE_RETRY, null, create = {
        FrameLayout(activity).apply {
            minimumHeight = activity.dp(60)
            addView(CapsuleButton(activity, activity.getString(R.string.shell_try_again)).apply {
                id = R.id.inbox_threads_retry
                setOnClickListener { readMoreThreads() }
            }, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
        }
    })

    /** Reads the threads again: the next page after a failed one, else the first. */
    private fun retryThreads() {
        if (threadList.status != ThreadsStatus.ERROR && threadList.hasMore) return readMoreThreads()
        val scope = threadScope ?: return
        val unread = threadFeed.unreadOnly
        activity.lifecycleScope.launch { routerThreads.refresh(scope, unread) }
    }

    /** The Threads list by day of the newest reply; swipes read or unread and mute or unmute a thread. */
    private fun renderThreads() {
        val showing = category == InboxCategory.THREADS
        mutableHasUnreadThreads.value = threadList.unreadThreadCount > 0
        categories.setUnread(InboxCategory.THREADS, threadList.unreadThreadCount > 0)
        if (!showing) {
            threadsEmpty.isVisible = false
            return
        }
        val now = surf.comma.android.ui.WallClock.now()
        val out = mutableListOf<Row>()
        var day: Long? = null
        val shown = shownThreads(inAll = false)
        shown.forEach { thread ->
            val start = startOfDay(thread.lastReplyAt)
            if (start != day) {
                day = start
                out += dayRow("thread-day:$start", start)
            }
            out += threadEntry(thread, now)
        }
        val loading = threadList.status == ThreadsStatus.LOADING && threadList.items.isEmpty() || threadList.loadingMore
        if (loading) out += Row("thread-footer", TYPE_FOOTER, minute, create = {
            FrameLayout(activity).apply {
                minimumHeight = activity.dp(56)
                addView(surf.comma.android.ui.kit.ActivityIndicator(activity), FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
            }
        })
        else if (threadsFailed && shown.isNotEmpty()) out += threadsRetryRow()
        threadsAdapter.show(out) { threadsList.post { if (!threadsList.canScrollVertically(1)) loadMoreThreads() } }
        // A page that Unread only empties is no empty list while more pages follow; a failed read with nothing shown is.
        val failed = threadList.status == ThreadsStatus.ERROR || threadsFailed
        threadsEmpty.isVisible = shown.isEmpty() && !loading && (!threadList.hasMore || failed)
        if (threadsEmpty.isVisible) {
            if (failed) {
                threadsEmpty.show(R.drawable.ic_warning_triangle, activity.getString(R.string.inbox_threads_failed), null,
                    activity.getString(R.string.shell_try_again) to { retryThreads(); Unit })
            } else if (threadList.items.isNotEmpty()) {
                threadsEmpty.show(R.drawable.ic_tab_inbox, activity.getString(R.string.inbox_empty_caught_up),
                    activity.getString(R.string.inbox_empty_hides_read),
                    activity.getString(R.string.home_clear_filters) to { unreadOnly = false; renderUnreadButton(); renderThreads(); render() })
            } else {
                threadsEmpty.show(R.drawable.ic_history_reply, activity.getString(R.string.inbox_threads_empty),
                    activity.getString(R.string.inbox_threads_empty_detail))
            }
        }
    }

    private fun dayRow(key: String, start: Long) = Row(key, TYPE_DAY, start, create = {
        activity.label(Level.SMALL, R.color.token_text_quaternary, DesignFonts.semibold).apply {
            isAccessibilityHeading = true
            // A day starts on the avatars' column, under the first capsule's edge.
            setPaddingRelative(activity.dp(InboxItemView.AVATAR_START_DP), activity.dp(16), activity.dp(InboxItemView.AVATAR_START_DP), activity.dp(8))
        }
    }) { view -> (view as TextView).text = dayTitle(start) }

    private fun threadEntry(thread: ThreadSummary, now: Long) =
        Row("thread:${thread.rootMessageId}", TYPE_THREAD, listOf(thread, minute), create = ::itemRow) { view ->
            bindThread(view as SwipeRow, thread, now)
        }

    /** Whether an incoming request waits on the member: still pending, or its reply awaits review or is unsure. */
    private fun incomingNeedsAttention(req: InboxIncomingRequest): Boolean {
        val model = people ?: return false
        val pending = model.requests.rows("incoming").firstOrNull { it.string("id") == req.id }
        val raw = pending ?: model.requests.rows("received").firstOrNull { it.string("id") == req.id }
        val reply = raw?.optJSONObject("cft")?.optJSONObject("reply")?.string("status")
        return pending != null || reply == "pending_review" || reply == "publish_uncertain"
    }

    /** A row of the lists: an [InboxItemView] that slides aside over its actions, 4dp in from the page's sides. */
    private fun itemRow(parent: ViewGroup): View = SwipeRow(parent.context, InboxItemView(parent.context)).apply {
        layoutParams = rowParams()
    }

    private fun rowParams() = RecyclerView.LayoutParams(RecyclerView.LayoutParams.MATCH_PARENT, RecyclerView.LayoutParams.WRAP_CONTENT).apply {
        marginStart = activity.dp(InboxItemView.INSET_DP); marginEnd = activity.dp(InboxItemView.INSET_DP); topMargin = activity.dp(1); bottomMargin = activity.dp(1)
    }

    private fun bindThread(swipe: SwipeRow, thread: ThreadSummary, now: Long) {
        val row = swipe.row as InboxItemView
        row.bind(InboxContext.thread(activity, thread, now))
        row.tag = "thread:${thread.rootMessageId}"
        val scope = threadScope
        row.setOnClickListener { scope?.let { onOpenThread?.invoke(it, thread.rootMessageId) } }
        val unread = thread.unread
        val read = SwipeAction(activity.getString(if (unread) R.string.thread_read else R.string.thread_unread), R.drawable.ic_inbox_mark_unread,
            activity.getColor(R.color.token_bg_brand_solid), android.graphics.Color.WHITE) { toggleThreadRead(thread) }
        val mute = SwipeAction(activity.getString(if (thread.muted) R.string.thread_unmute else R.string.thread_mute),
            if (thread.muted) R.drawable.ic_settings_bell else R.drawable.ic_settings_bell_off,
            activity.getColor(R.color.token_border_primary), activity.getColor(R.color.token_text_primary)) { toggleThreadMuted(thread) }
        swipe.setActions(listOf(read), listOf(mute), fullLeading = true, fullTrailing = true)
    }

    private fun toggleThreadRead(thread: ThreadSummary) {
        val scope = threadScope ?: return
        activity.lifecycleScope.launch {
            if (thread.unread) routerThreads.markRead(scope, thread.rootMessageId, thread.lastReplySeq)
            else routerThreads.markUnread(scope, thread.rootMessageId)
        }
    }

    private fun toggleThreadMuted(thread: ThreadSummary) {
        val scope = threadScope ?: return
        activity.lifecycleScope.launch { routerThreads.setMuted(scope, thread.rootMessageId, !thread.muted) }
    }

    private val marks get() = store.inboxMarks.value
    private val tasks get() = store.tasks.state.value.snapshot.tasks

    private val appliedCount get() = listOf(filter.statuses != InboxProjection.DEFAULT_FILTER.statuses, filter.origins != null).count { it }

    private var minute = 0L

    private fun render(force: Boolean = false) {
        if (force) minute = surf.comma.android.ui.WallClock.now() / 60_000
        val state = store.tasks.state.value
        val peopleData = peopleData()
        mutableHasWaiting.value = peopleData.hasWaiting
        val entries = InboxProjection.entries(tasks, peopleData, marks, filter, unreadOnly)
        val taskCount = entries.count { it is InboxEntry.Task }
        val account = (store.auth.state.value as? AuthState.Connected)?.account
        val self = account?.let { InboxContext.Self(it.id, it.name?.takeIf(String::isNotBlank) ?: it.email) }
        // Names from People and from the collaborations the member is in.
        val faces = people?.faces()
        val now = surf.comma.android.ui.WallClock.now()
        val out = mutableListOf<Row>()
        var day: Long? = null
        // In All the threads go among the rest, newest first; a tie keeps a Task or request ahead.
        val threads = if (category == InboxCategory.ALL) shownThreads(inAll = true) else emptyList()
        val merged: List<Pair<Long, Any>> = (entries.map { it.timestampMillis to it } + threads.map { it.lastReplyAt to it })
            .sortedByDescending { it.first }
        merged.forEach { (at, item) ->
            val start = startOfDay(at)
            if (start != day) {
                day = start
                out += dayRow("day:$start", start)
            }
            val entry = item as? InboxEntry ?: run {
                out += threadEntry(item as ThreadSummary, now)
                return@forEach
            }
            when (entry) {
                is InboxEntry.Task -> {
                    val task = entry.task
                    val unread = marks.isUnread(task)
                    val pinned = task.id in store.pinned.value
                    val age = TaskRowView.age(activity, entry.timestampMillis, now)
                    // Who wrote last may be named only once People or the collaborations arrive: the row's content
                    // holds what it shows, so it binds again then.
                    val item = InboxContext.task(activity, task, unread, pinned, age, self) { id -> faces?.get(id) }
                    out += Row(entry.entryId, TYPE_TASK, listOf(task, item), create = ::itemRow) { view ->
                        bindRow(view as SwipeRow, task, unread, item)
                    }
                }
                is InboxEntry.IncomingRequest -> {
                    val age = TaskRowView.age(activity, entry.timestampMillis, now)
                    val waiting = incomingNeedsAttention(entry.request)
                    out += Row(entry.entryId, TYPE_PEOPLE_ENTRY, listOf(entry.request, age, waiting), create = ::peopleEntryContainer) { view ->
                        bindIncomingRequest(view as FrameLayout, entry.request, age)
                    }
                }
                is InboxEntry.CollaborationInvite -> {
                    val age = TaskRowView.age(activity, entry.timestampMillis, now)
                    out += Row(entry.entryId, TYPE_PEOPLE_ENTRY, listOf(entry.invite, age), create = ::peopleEntryContainer) { view ->
                        bindCollaborationInvite(view as FrameLayout, entry.invite, age)
                    }
                }
                is InboxEntry.SentRequest -> {
                    val status = when (entry.request.status) {
                        "declined" -> activity.getString(R.string.ds_requests_declined)
                        "expired" -> activity.getString(R.string.ds_requests_expired)
                        else -> null
                    }
                    val age = TaskRowView.age(activity, entry.timestampMillis, now)
                    out += Row(entry.entryId, TYPE_PEOPLE_ENTRY, listOf(entry.request, status, age), create = ::peopleEntryContainer) { view ->
                        bindSentRequest(view as FrameLayout, entry.request, status, age)
                    }
                }
                is InboxEntry.PeopleJoined -> {
                    val age = TaskRowView.age(activity, entry.timestampMillis, now)
                    out += Row(entry.entryId, TYPE_PEOPLE_ENTRY, listOf(entry.joined, age), create = ::peopleEntryContainer) { view ->
                        bindPeopleJoined(view as FrameLayout, entry.joined, age)
                    }
                }
            }
        }
        val filling = state.hasMore && (state.loading || needsMore(taskCount))
        val loading = filling || !(state.listLoaded || state.problem != null)
        val reading = loading || allThreadsLoading || allThreadsHaveMore
        if (reading) out += Row("footer", TYPE_FOOTER, minute, create = {
            FrameLayout(activity).apply {
                minimumHeight = activity.dp(56)
                addView(surf.comma.android.ui.kit.ActivityIndicator(activity), FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
            }
        })
        // The threads' failed read and the Tasks' next page are asked for apart: neither hides the other's button.
        if (!reading && category == InboxCategory.ALL && showsThreadsInAll && threadsFailed) out += threadsRetryRow()
        if (!reading && state.hasMore) out += Row("more", TYPE_MORE, null, create = {
            // Past the pages read by themselves, older Tasks are read when the member asks.
            FrameLayout(activity).apply {
                minimumHeight = activity.dp(60)
                addView(CapsuleButton(activity, activity.getString(R.string.home_load_more)).apply {
                    setOnClickListener { activity.lifecycleScope.launch { store.tasks.loadMore() } }
                }, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
            }
        })
        val requests = people?.requests
        if (requests?.hasMoreIncoming == true) {
            out += Row("more-requests", TYPE_MORE, requests.scope.busy, create = {
                FrameLayout(activity).apply {
                    minimumHeight = activity.dp(60)
                    addView(CapsuleButton(activity, activity.getString(R.string.inbox_load_more_requests)).apply {
                        isEnabled = !requests.scope.busy
                        setOnClickListener {
                            requests.scope.work.launch {
                                requests.moreIncoming()
                                if (requests.scope.error != null)
                                    store.showToast(activity.getString(R.string.ds_error_load_page), error = true)
                            }
                        }
                    }, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
                }
            })
        }
        adapter.show(out) {
            list.post {
                if (list.canScrollVertically(1)) return@post
                loadMore()
                if (allThreadsHaveMore) loadMoreThreads()
            }
        }
        filterCount.isVisible = appliedCount > 0
        filterCount.text = appliedCount.toString()
        empty.isVisible = category != InboxCategory.THREADS && merged.isEmpty() && !loading && !state.hasMore &&
            requests?.hasMoreIncoming != true && !allThreadsLoading && !allThreadsHaveMore
        categories.setUnread(InboxCategory.TASKS, peopleData.hasWaiting || InboxProjection.hasUnread(tasks, marks))
        if (empty.isVisible) bindEmpty(peopleData)
    }

    private fun peopleEntryContainer(parent: ViewGroup): View = FrameLayout(parent.context).apply { layoutParams = rowParams() }

    /** A people row: who it is from, what happened as a badge, its title over what came of it, and its time. */
    private fun peopleItem(name: String, avatar: org.json.JSONObject?, badge: InboxBadge, title: String, subtitle: String?,
                           time: String, unread: Boolean, onClick: () -> Unit): InboxItemView =
        InboxItemView(activity).apply {
            bind(InboxItem(
                avatar = InboxAvatar.Person(name, avatar?.toString()), badge = badge, title = title, subtitle = subtitle,
                time = time, unread = unread,
                description = listOfNotNull(if (unread) activity.getString(R.string.shell_unread) else null, title, subtitle, time)
                    .joinToString(", "),
            ), people?.scope?.core)
            setOnClickListener { onClick() }
        }

    private fun bindIncomingRequest(frame: FrameLayout, req: InboxIncomingRequest, age: String) {
        frame.removeAllViews()
        val model = people ?: return
        val pending = model.requests.rows("incoming").firstOrNull { it.string("id") == req.id }
        val raw = pending ?: model.requests.rows("received").firstOrNull { it.string("id") == req.id }
        val needsAttention = incomingNeedsAttention(req)
        val avatarSource = raw?.optJSONObject("sender")?.optJSONObject("avatar")
            ?: req.senderId?.let(model::person)?.avatar
        val detail = req.senderName.takeIf { it.isNotBlank() }?.let { activity.getString(R.string.ds_requests_from_person, it) }
        val row = peopleItem(req.senderName.ifBlank { req.title }, avatarSource, InboxBadge(R.drawable.ic_inbox_badge_note, InboxBadgeTone.ORANGE),
            req.title, detail, age, unread = needsAttention) {
            val current = model.requests.rows("incoming").firstOrNull { it.string("id") == req.id }
                ?: model.requests.rows("received").firstOrNull { it.string("id") == req.id }
                ?: raw ?: return@peopleItem
            onOpenRequest?.invoke(model.requests, current, true)
        }
        if (pending == null) {
            frame.addView(row)
            return
        }
        row.setOnLongClickListener { anchor ->
            ActionMenu(activity)
                .item(activity.getString(R.string.ds_requests_decline), destructive = true) {
                    model.scope.launch("taskRequests.decline", json("request" to req.id))
                }
                .show(anchor, haptic = true)
            true
        }
        val decline = SwipeAction(activity.getString(R.string.ds_requests_decline), R.drawable.ic_action_close,
            activity.getColor(R.color.token_text_error_primary), android.graphics.Color.WHITE) {
            model.scope.launch("taskRequests.decline", json("request" to req.id))
        }
        val swipe = SwipeRow(activity, row).apply {
            setActions(emptyList(), listOf(decline), fullLeading = false, fullTrailing = false)
        }
        frame.addView(swipe)
    }

    private fun bindCollaborationInvite(frame: FrameLayout, invite: InboxCollaborationInvite, age: String) {
        frame.removeAllViews()
        val model = people ?: return
        val item = model.collaborations.firstOrNull { it.id == invite.id } ?: return
        frame.addView(peopleItem(item.hostName, item.hostId?.let(model::person)?.avatar,
            InboxBadge(R.drawable.ic_tab_people_group_fill, InboxBadgeTone.BRAND), item.title,
            activity.getString(R.string.people_invited_to_collaborate, item.hostName), age, unread = true) {
            InvitationSheet(activity, model, item) { store.openTask(item.taskId, item.groupId) }.show()
        }.apply { id = R.id.people_invitation })
    }

    private fun bindSentRequest(frame: FrameLayout, req: InboxSentRequest, status: String?, age: String) {
        frame.removeAllViews()
        val model = people ?: return
        val raw = model.requests.rows("sent").firstOrNull { it.string("id") == req.id }
        val bucket = req.taskStatus?.takeIf { it.isNotBlank() }?.let(TaskStatusBucket::fromTaskStatus)
        // Accepted, it shows where its Task stands; else a request, waiting or answered no.
        val badge = when {
            req.status == "accepted" && bucket != null -> InboxContext.statusBadge(bucket)
            req.status == "declined" || req.status == "expired" -> InboxBadge(R.drawable.ic_inbox_badge_note, InboxBadgeTone.GRAY)
            else -> InboxBadge(R.drawable.ic_inbox_badge_note, InboxBadgeTone.ORANGE)
        }
        val detail = listOfNotNull(
            req.recipientName.takeIf { it.isNotBlank() }?.let { activity.getString(R.string.ds_requests_to_person, it) },
            status,
        ).joinToString(" · ").ifEmpty { null }
        val clearPair = req.entryId to req.updatedAtMillis
        val row = peopleItem(req.recipientName.ifBlank { req.title }, null, badge, req.title, detail, age, unread = false) {
            val current = model.requests.rows("sent").firstOrNull { it.string("id") == req.id } ?: raw ?: return@peopleItem
            onOpenRequest?.invoke(model.requests, current, false)
        }
        row.setOnLongClickListener { anchor ->
            val menu = ActionMenu(activity)
            if (req.isPending) {
                menu.item(activity.getString(R.string.ds_requests_withdraw), destructive = true) {
                    model.scope.launch("taskRequests.withdraw", json("request" to req.id))
                }
            } else {
                menu.item(activity.getString(R.string.inbox_clear), R.drawable.ic_inbox_clear) {
                    clear(emptyList(), listOf(clearPair))
                }
            }
            menu.show(anchor, haptic = true)
            true
        }
        val trailingAction = if (req.isPending) {
            SwipeAction(activity.getString(R.string.ds_requests_withdraw), R.drawable.ic_action_close,
                activity.getColor(R.color.token_text_error_primary), android.graphics.Color.WHITE) {
                model.scope.launch("taskRequests.withdraw", json("request" to req.id))
            }
        } else {
            SwipeAction(activity.getString(R.string.inbox_clear), R.drawable.ic_inbox_clear,
                activity.getColor(R.color.token_border_primary), activity.getColor(R.color.token_text_primary)) {
                clear(emptyList(), listOf(clearPair))
            }
        }
        val swipe = SwipeRow(activity, row).apply {
            setActions(emptyList(), listOf(trailingAction), fullLeading = false, fullTrailing = !req.isPending)
        }
        frame.addView(swipe)
    }

    private fun bindPeopleJoined(frame: FrameLayout, joined: InboxPeopleJoined, age: String) {
        frame.removeAllViews()
        val model = people ?: return
        val avatarSource = model.requests.rows("grants").firstOrNull { it.string("id") == joined.id }
            ?.optJSONObject("grantee")?.optJSONObject("avatar")
            ?: model.person(joined.granteeId)?.avatar
        val clearPair = joined.entryId to joined.acceptedAtMillis
        val row = peopleItem(joined.granteeName, avatarSource, InboxBadge(R.drawable.ic_inbox_badge_people_circle, InboxBadgeTone.SUCCESS),
            activity.getString(R.string.people_joined_your_people, joined.granteeName), null, age, unread = false) {
            onOpenPerson?.invoke(joined.granteeId)
        }
        row.setOnLongClickListener { anchor ->
            ActionMenu(activity)
                .item(activity.getString(R.string.inbox_clear), R.drawable.ic_inbox_clear) {
                    clear(emptyList(), listOf(clearPair))
                }
                .show(anchor, haptic = true)
            true
        }
        val clearAction = SwipeAction(activity.getString(R.string.inbox_clear), R.drawable.ic_inbox_clear,
            activity.getColor(R.color.token_border_primary), activity.getColor(R.color.token_text_primary)) {
            clear(emptyList(), listOf(clearPair))
        }
        val swipe = SwipeRow(activity, row).apply {
            setActions(emptyList(), listOf(clearAction), fullLeading = false, fullTrailing = true)
        }
        frame.addView(swipe)
    }

    /** A full list reads on at its end; a short one reads at most [FILL_LIMIT] pages per filter by itself, as on Home. */
    private fun needsMore(visible: Int): Boolean = store.tasks.state.value.hasMore && (visible >= FILL_TARGET || fillPages < FILL_LIMIT)

    private fun loadMore() {
        val state = store.tasks.state.value
        val visible = InboxProjection.rows(tasks, marks, filter, unreadOnly).size
        if (state.loading || !needsMore(visible)) return
        if (visible < FILL_TARGET) fillPages++
        activity.lifecycleScope.launch { store.tasks.loadMore() }
    }

    private fun bindEmpty(peopleData: InboxPeopleData) {
        val state = store.tasks.state.value
        if (state.problem != null && tasks.isEmpty()) {
            empty.show(R.drawable.ic_warning_triangle, activity.getString(R.string.home_tasks_failed),
                activity.getString(R.string.home_tasks_failed_detail), activity.getString(R.string.shell_try_again) to { store.refresh(); Unit })
            return
        }
        val clear = activity.getString(R.string.home_clear_filters) to {
            filter = InboxProjection.DEFAULT_FILTER; unreadOnly = false; renderUnreadButton(); render(); renderThreads()
        }
        val inAll = category == InboxCategory.ALL
        // In All the threads count too: those the filters hide, and those Unread only hides.
        val filteredThreads = if (inAll) threadList.items.size - shownThreads(inAll = true, unread = false).size else 0
        val readThreadsHidden = inAll && unreadOnly &&
            (shownThreads(inAll = true, unread = false).isNotEmpty() || showsThreadsInAll && threadScope != null)
        val hidesRead = InboxProjection.hidesRead(tasks, peopleData, marks, filter, unreadOnly) || readThreadsHidden
        val base = InboxProjection.emptyState(tasks, peopleData, marks, filter)
        val shown = when {
            base is InboxEmptyState.Filtered -> InboxEmptyState.Filtered(base.hidden + filteredThreads)
            filteredThreads > 0 -> InboxEmptyState.Filtered(filteredThreads)
            base == InboxEmptyState.NothingYet && readThreadsHidden -> InboxEmptyState.CaughtUp
            else -> base
        }
        when (val reason = shown) {
            InboxEmptyState.NothingYet -> empty.show(R.drawable.ic_tab_inbox, activity.getString(R.string.inbox_empty_nothing),
                activity.getString(R.string.inbox_empty_nothing_detail),
                *listOfNotNull(shell.notificationsOff()?.let { turnOn -> activity.getString(R.string.inbox_turn_on_notifications) to turnOn }).toTypedArray())
            InboxEmptyState.CaughtUp -> empty.show(R.drawable.ic_tab_inbox, activity.getString(R.string.inbox_empty_caught_up),
                activity.getString(if (hidesRead) R.string.inbox_empty_hides_read else R.string.inbox_empty_caught_up_detail),
                *listOfNotNull(if (hidesRead) clear else null).toTypedArray())
            is InboxEmptyState.Filtered -> empty.show(R.drawable.ic_list_filter, activity.getString(R.string.inbox_empty_filtered, reason.hidden), null, clear)
        }
    }

    private fun bindRow(swipe: SwipeRow, task: TaskSummary, unread: Boolean, item: InboxItem) {
        val row = swipe.row as InboxItemView
        row.bind(item, people?.scope?.core)
        row.tag = "task:${task.id}"
        row.setOnClickListener {
            store.changeMarks { it.markRead(listOf(task)) }
            store.openTask(task.id, task.groupId)
        }
        row.setOnLongClickListener {
            shell.actions.menu(task, leading = {
                item(activity.getString(if (unread) R.string.inbox_mark_read else R.string.inbox_mark_unread), R.drawable.ic_inbox_mark_unread) { toggleRead(task) }
                item(activity.getString(R.string.inbox_clear), R.drawable.ic_inbox_clear) { clear(listOf(task)) }
            }, archiveChanged = ::archived).show(it, haptic = true)
            true
        }
        val read = SwipeAction(activity.getString(if (unread) R.string.inbox_read else R.string.inbox_unread), R.drawable.ic_inbox_mark_unread,
            activity.getColor(R.color.token_bg_brand_solid), android.graphics.Color.WHITE) { toggleRead(task) }
        val clear = SwipeAction(activity.getString(R.string.inbox_clear), R.drawable.ic_inbox_clear,
            activity.getColor(R.color.token_border_primary), activity.getColor(R.color.token_text_primary)) { clear(listOf(task)) }
        swipe.setActions(listOf(read), listOfNotNull(clear, shell.actions.doneSwipe(task)), fullLeading = true, fullTrailing = true)
    }

    private fun toggleRead(task: TaskSummary) =
        store.changeMarks { if (it.isUnread(task)) it.markRead(listOf(task)) else it.markUnread(listOf(task)) }

    /** Hides rows until their Tasks or People items update again, with Undo; nothing on the server changes. */
    private fun clear(rows: List<TaskSummary>, entries: List<Pair<String, Long>> = emptyList()) {
        val total = rows.size + entries.size
        if (total == 0) return
        store.changeMarks { it.clear(rows).clearEntries(entries) }
        store.showToast(if (total > 1) activity.getString(R.string.inbox_cleared_many, total) else activity.getString(R.string.inbox_cleared),
            undo = { store.changeMarks { it.undoClear(rows).undoClearIds(entries.map { pair -> pair.first }) } })
    }

    /** An archive from the menu, with Undo. */
    private fun archived(task: TaskSummary) {
        store.showToast(activity.getString(R.string.task_archived_toast), undo = { store.setArchived(task, false) })
    }

    private fun bulkMenu(anchor: View) {
        if (category == InboxCategory.THREADS) {
            val scope = threadScope
            ActionMenu(activity)
                .item(activity.getString(R.string.inbox_threads_mark_all_read), R.drawable.ic_inbox_mark_unread,
                    enabled = scope != null && threadList.unreadThreadCount > 0) {
                    scope?.let { activity.lifecycleScope.launch { routerThreads.markAllRead(it) } }
                }
                .show(anchor)
            return
        }
        val entries = InboxProjection.entries(tasks, peopleData(), marks, filter, unreadOnly)
        val rows = entries.filterIsInstance<InboxEntry.Task>().map { it.task }
        val read = rows.filterNot(marks::isUnread)
        val clearableExtras = entries.mapNotNull { it.clearableEntry }
        val hasClearableRead = read.isNotEmpty() || clearableExtras.isNotEmpty()
        val hasClearableAll = rows.isNotEmpty() || clearableExtras.isNotEmpty()
        // In All, the threads are read with the Tasks.
        val scope = threadScope?.takeIf { category == InboxCategory.ALL && threadList.unreadThreadCount > 0 }
        ActionMenu(activity)
            .item(activity.getString(R.string.inbox_mark_all_read), R.drawable.ic_inbox_mark_unread,
                enabled = read.size != rows.size || scope != null) {
                store.changeMarks { it.markRead(rows) }
                scope?.let { activity.lifecycleScope.launch { routerThreads.markAllRead(it) } }
            }
            .item(activity.getString(R.string.inbox_clear_read), R.drawable.ic_inbox_clear, enabled = hasClearableRead) { clear(read, clearableExtras) }
            .item(activity.getString(R.string.inbox_clear_all), R.drawable.ic_inbox_clear, destructive = true, enabled = hasClearableAll) {
                ConfirmDialog(activity, activity.getString(R.string.inbox_clear_all_confirm), activity.getString(R.string.inbox_clear_all_detail),
                    activity.getString(R.string.inbox_clear_all), destructive = true) { clear(rows, clearableExtras) }.show()
            }
            .show(anchor)
    }

    /** Applies [next] as the filter sheet does. */
    internal fun applyFilter(next: TaskListFilter) {
        filter = next
        render()
    }

    /** Status and Platform, with Unread only above them. Changes apply to the list behind as they are made. */
    private fun openFilters() {
        val state = store.tasks.state.value
        filterSheet = FilterSheet(activity, filter, listOf(TaskListFilter.Field.STATUS, TaskListFilter.Field.PLATFORM),
            FilterChoices(activity, InboxProjection.listed(tasks, marks), state.snapshot.labels), onChange = ::applyFilter,
            leading = { sheet ->
                listOf(LinearLayout(activity).apply {
                    orientation = HORIZONTAL
                    gravity = Gravity.CENTER_VERTICAL
                    minimumHeight = activity.dp(50)
                    setPadding(activity.dp(14), activity.dp(6), activity.dp(14), activity.dp(6))
                    addView(Checkbox(activity, unreadOnly), LayoutParams(activity.dp(20), activity.dp(20)))
                    addView(ImageView(activity).apply {
                        setImageResource(R.drawable.ic_inbox_mark_unread)
                        imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_text_secondary))
                    }, LayoutParams(activity.dp(18), activity.dp(18)).apply { marginStart = activity.dp(12) })
                    addView(activity.label(Level.REGULAR, R.color.token_text_primary).apply { setText(R.string.filter_unread_only) },
                        LayoutParams(0, -2, 1f).apply { marginStart = activity.dp(10) })
                    isSelected = unreadOnly
                    pressedFill()
                    setOnClickListener {
                        it.selectionTick()
                        unreadOnly = !unreadOnly
                        renderUnreadButton()
                        render()
                        renderThreads()
                        sheet.refresh()
                    }
                })
            }).apply {
            onDismissed = { filterSheet = null }
            show()
        }
    }

    /** Today, Yesterday, then the date; the year only when it is not this year's. */
    private fun dayTitle(start: Long): String {
        val today = startOfDay(surf.comma.android.ui.WallClock.now())
        return when (start) {
            today -> activity.getString(R.string.inbox_today)
            today - DAY -> activity.getString(R.string.inbox_yesterday)
            else -> DateUtils.formatDateTime(activity, start, DateUtils.FORMAT_SHOW_DATE or DateUtils.FORMAT_ABBREV_MONTH)
        }
    }

    private fun startOfDay(millis: Long): Long = Calendar.getInstance().apply {
        timeInMillis = millis
        set(Calendar.HOUR_OF_DAY, 0); set(Calendar.MINUTE, 0); set(Calendar.SECOND, 0); set(Calendar.MILLISECOND, 0)
    }.timeInMillis

    private companion object {
        const val DAY = 24 * 60 * 60 * 1000L
        const val TYPE_DAY = 1
        const val TYPE_TASK = 2
        const val TYPE_FOOTER = 3
        const val TYPE_MORE = 4
        const val TYPE_PEOPLE_ENTRY = 5
        const val TYPE_THREAD = 6
        const val TYPE_RETRY = 7
        /** The lists' rows, between which a day draws its hairlines. */
        val ROW_TYPES = setOf(TYPE_TASK, TYPE_PEOPLE_ENTRY, TYPE_THREAD)
        const val FILL_TARGET = 20
        const val FILL_LIMIT = 5
    }
}
