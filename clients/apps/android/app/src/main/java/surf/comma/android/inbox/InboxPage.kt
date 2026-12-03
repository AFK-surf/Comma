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
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.auth.AuthState
import surf.comma.android.people.InvitationSheet
import surf.comma.android.people.PeopleModel
import surf.comma.android.people.PersonAvatarView
import surf.comma.android.people.peopleScope
import surf.comma.android.people.personRow
import surf.comma.android.people.rowGlyph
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
import surf.comma.android.tasks.ui.statusIconRes
import surf.comma.android.tasks.ui.statusTintRes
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
    }
    private val empty = EmptyStateView(activity).apply { isVisible = false }
    private val filterCount: TextView = activity.label(Level.REGULAR, R.color.token_text_primary, DesignFonts.medium).apply { fontFeatureSettings = "tnum" }
    private val bar = FrameLayout(activity)
    private var filter = InboxProjection.DEFAULT_FILTER
        set(value) {
            if (field != value) fillPages = 0
            field = value
        }
    private var unreadOnly = false
        set(value) {
            if (field != value) fillPages = 0
            field = value
        }
    private var filterSheet: FilterSheet? = null
    private var workspaceId: String? = null
    private var fillPages = 0
    /** People & requests model for the active workspace (`taskRequests` + `collaborations`). */
    private var people: PeopleModel? = null
    private val mutableHasWaiting = MutableStateFlow(false)

    /** True while an incoming Task Request or Collaborative Task invitation waits on the member (lights the tab dot). */
    val hasWaiting: StateFlow<Boolean> = mutableHasWaiting.asStateFlow()

    /** Opens a Task Request's detail page in the shell's Inbox stack. */
    internal var onOpenRequest: ((TaskRequestsModel, JSONObject, Boolean) -> Unit)? = null

    /** Opens a person's page in the People tab (when tapping a people-joined notice). */
    internal var onOpenPerson: ((String) -> Unit)? = null

    init {
        orientation = VERTICAL
        setBackgroundColor(activity.getColor(R.color.token_bg_primary))
        bar.addView(activity.label(Level.LARGE, R.color.token_text_primary, DesignFonts.semibold).apply {
            setText(R.string.inbox_title)
            isAccessibilityHeading = true
        }, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, FrameLayout.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
        val tools = surf.comma.android.ui.widget.GlassCapsule(activity).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            glassOver(R.color.token_bg_primary) { glass(elevated = false) }
            addView(LinearLayout(activity).apply {
                orientation = HORIZONTAL
                gravity = Gravity.CENTER
                minimumWidth = activity.dp(44)
                setPadding(activity.dp(12), 0, activity.dp(6), 0)
                addView(icon(R.drawable.ic_list_filter))
                addView(filterCount, LayoutParams(-2, -2).apply { marginStart = activity.dp(4) })
                contentDescription = activity.getString(R.string.home_filters)
                tactile(0.92f)
                setOnClickListener { openFilters() }
            }, LayoutParams(-2, activity.dp(44)))
            addView(FrameLayout(activity).apply {
                setPadding(activity.dp(6), 0, activity.dp(12), 0)
                minimumWidth = activity.dp(44)
                addView(icon(R.drawable.ic_inbox_actions), FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
                contentDescription = activity.getString(R.string.inbox_actions)
                tactile(0.92f)
                setOnClickListener { bulkMenu(it) }
            }, LayoutParams(-2, activity.dp(44)))
        }
        bar.addView(tools, FrameLayout.LayoutParams(FrameLayout.LayoutParams.WRAP_CONTENT, activity.dp(44), Gravity.CENTER_VERTICAL or Gravity.END).apply {
            marginEnd = activity.dp(16)
        })
        addView(bar, LayoutParams(LayoutParams.MATCH_PARENT, activity.dp(56)))
        addView(FrameLayout(activity).apply {
            addView(list)
            addView(empty)
        }, LayoutParams(LayoutParams.MATCH_PARENT, 0, 1f))
        list.addOnScrollListener(object : RecyclerView.OnScrollListener() {
            override fun onScrolled(recyclerView: RecyclerView, dx: Int, dy: Int) { if (!list.canScrollVertically(1)) loadMore() }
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
                        launch { while (true) { delay(60_000); render(force = true) } }
                        launch {
                            // Collecting again on each return to the foreground re-reads the same workspace, which keeps its filter.
                            store.auth.state.collect { state ->
                                val id = (state as? AuthState.Connected)?.selection?.workspace?.id
                                if (id != workspaceId || people?.scope?.current != true) followPeople()
                                if (id != workspaceId) {
                                    workspaceId = id
                                    // A new workspace opens on the default filter again.
                                    filter = InboxProjection.DEFAULT_FILTER
                                    unreadOnly = false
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
        requestLayout()
    }

    fun reselected() = list.smoothScrollToPosition(0)

    private val marks get() = store.inboxMarks.value
    private val tasks get() = store.tasks.state.value.snapshot.tasks

    private val appliedCount get() = listOf(filter.statuses != InboxProjection.DEFAULT_FILTER.statuses, filter.origins != null, unreadOnly).count { it }

    private var minute = 0L

    private fun render(force: Boolean = false) {
        if (force) minute = System.currentTimeMillis() / 60_000
        val state = store.tasks.state.value
        val peopleData = peopleData()
        mutableHasWaiting.value = peopleData.hasWaiting
        val entries = InboxProjection.entries(tasks, peopleData, marks, filter, unreadOnly)
        val taskCount = entries.count { it is InboxEntry.Task }
        val now = System.currentTimeMillis()
        val out = mutableListOf<Row>()
        var day: Long? = null
        entries.forEach { entry ->
            val start = startOfDay(entry.timestampMillis)
            if (start != day) {
                day = start
                out += Row("day:$start", TYPE_DAY, start, create = {
                    activity.label(Level.SMALL, R.color.token_text_quaternary, DesignFonts.semibold).apply {
                        isAccessibilityHeading = true
                        setPadding(activity.dp(20), activity.dp(16), activity.dp(20), activity.dp(8))
                    }
                }) { view -> (view as TextView).text = dayTitle(start) }
            }
            when (entry) {
                is InboxEntry.Task -> {
                    val task = entry.task
                    val unread = marks.isUnread(task)
                    val pinned = task.id in store.pinned.value
                    val age = TaskRowView.age(activity, entry.timestampMillis, now)
                    out += Row(entry.entryId, TYPE_TASK, listOf(task, unread, pinned, age), create = ::taskRow) { view ->
                        bindRow(view as SwipeRow, task, unread, pinned, age)
                    }
                }
                is InboxEntry.IncomingRequest -> {
                    val age = TaskRowView.age(activity, entry.timestampMillis, now)
                    out += Row(entry.entryId, TYPE_PEOPLE_ENTRY, listOf(entry.request, age), create = ::peopleEntryContainer) { view ->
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
                    val trailing = when (entry.request.status) {
                        "declined" -> activity.getString(R.string.ds_requests_declined)
                        "expired" -> activity.getString(R.string.ds_requests_expired)
                        else -> TaskRowView.age(activity, entry.timestampMillis, now)
                    }
                    out += Row(entry.entryId, TYPE_PEOPLE_ENTRY, listOf(entry.request, trailing), create = ::peopleEntryContainer) { view ->
                        bindSentRequest(view as FrameLayout, entry.request, trailing)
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
        if (loading) out += Row("footer", TYPE_FOOTER, minute, create = {
            FrameLayout(activity).apply {
                minimumHeight = activity.dp(56)
                addView(surf.comma.android.ui.kit.ActivityIndicator(activity), FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
            }
        }) else if (state.hasMore) out += Row("more", TYPE_MORE, null, create = {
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
        adapter.show(out) { list.post { if (!list.canScrollVertically(1)) loadMore() } }
        filterCount.isVisible = appliedCount > 0
        filterCount.text = appliedCount.toString()
        empty.isVisible = entries.isEmpty() && !loading && !state.hasMore && requests?.hasMoreIncoming != true
        if (empty.isVisible) bindEmpty(peopleData)
    }

    private fun peopleEntryContainer(parent: ViewGroup): View = FrameLayout(parent.context).apply {
        layoutParams = RecyclerView.LayoutParams(RecyclerView.LayoutParams.MATCH_PARENT, RecyclerView.LayoutParams.WRAP_CONTENT).apply {
            marginStart = activity.dp(10); marginEnd = activity.dp(10); topMargin = activity.dp(1); bottomMargin = activity.dp(1)
        }
    }

    private fun bindIncomingRequest(frame: FrameLayout, req: InboxIncomingRequest, age: String) {
        frame.removeAllViews()
        val model = people ?: return
        val pending = model.requests.rows("incoming").firstOrNull { it.string("id") == req.id }
        val raw = pending ?: model.requests.rows("received").firstOrNull { it.string("id") == req.id }
        val reply = raw?.optJSONObject("cft")?.optJSONObject("reply")?.string("status")
        val needsAttention = pending != null || reply == "pending_review" || reply == "publish_uncertain"
        val avatarSource = raw?.optJSONObject("sender")?.optJSONObject("avatar")
            ?: req.senderId?.let(model::person)?.avatar
        val avatar = PersonAvatarView(activity, 28).apply {
            show(req.senderName.ifBlank { req.title }, avatarSource, model.scope.core)
            layoutParams = LayoutParams(activity.dp(28), activity.dp(28))
        }
        val detail = req.senderName.takeIf { it.isNotBlank() }?.let { activity.getString(R.string.ds_requests_from_person, it) }
        val row = activity.personRow(avatar, req.title, detail, waiting = needsAttention, trailing = age) {
            val current = model.requests.rows("incoming").firstOrNull { it.string("id") == req.id }
                ?: model.requests.rows("received").firstOrNull { it.string("id") == req.id }
                ?: raw ?: return@personRow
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
        val avatar = PersonAvatarView(activity, 28).apply {
            show(item.hostName, item.hostId?.let(model::person)?.avatar, model.scope.core)
            layoutParams = LayoutParams(activity.dp(28), activity.dp(28))
        }
        frame.addView(activity.personRow(
            avatar,
            item.title,
            activity.getString(R.string.people_invited_to_collaborate, item.hostName),
            waiting = true,
            trailing = age,
        ) {
            InvitationSheet(activity, model, item) { store.openTask(item.taskId, item.groupId) }.show()
        }.apply { id = R.id.people_invitation })
    }

    private fun bindSentRequest(frame: FrameLayout, req: InboxSentRequest, trailing: String) {
        frame.removeAllViews()
        val model = people ?: return
        val raw = model.requests.rows("sent").firstOrNull { it.string("id") == req.id }
        val bucket = req.taskStatus?.takeIf { it.isNotBlank() }?.let(TaskStatusBucket::fromTaskStatus)
        val glyph = when (req.status) {
            "pending" -> activity.rowGlyph(statusIconRes(null), R.color.token_label_orange, sizeDp = 18)
            "accepted" -> {
                val resolved = bucket ?: TaskStatusBucket.IN_PROGRESS
                activity.rowGlyph(statusIconRes(resolved), statusTintRes(resolved), sizeDp = 18)
            }
            else -> activity.rowGlyph(statusIconRes(TaskStatusBucket.CANCELLED), R.color.token_fg_quaternary, sizeDp = 18)
        }
        val detail = req.recipientName.takeIf { it.isNotBlank() }?.let { activity.getString(R.string.ds_requests_to_person, it) }
        val clearPair = req.entryId to req.updatedAtMillis
        val row = activity.personRow(glyph, req.title, detail, waiting = false, trailing = trailing) {
            val current = model.requests.rows("sent").firstOrNull { it.string("id") == req.id } ?: raw ?: return@personRow
            onOpenRequest?.invoke(model.requests, current, false)
        }
        row.setOnLongClickListener { anchor ->
            val menu = ActionMenu(activity)
            if (req.isPending) {
                menu.item(activity.getString(R.string.ds_requests_withdraw), destructive = true) {
                    model.scope.launch("taskRequests.withdraw", json("request" to req.id), workspaceParameter = false)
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
                model.scope.launch("taskRequests.withdraw", json("request" to req.id), workspaceParameter = false)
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
        val avatar = PersonAvatarView(activity, 28).apply {
            show(joined.granteeName, avatarSource, model.scope.core)
            layoutParams = LayoutParams(activity.dp(28), activity.dp(28))
        }
        val clearPair = joined.entryId to joined.acceptedAtMillis
        val row = activity.personRow(
            avatar,
            activity.getString(R.string.people_joined_your_people, joined.granteeName),
            null,
            waiting = false,
            trailing = age,
        ) {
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
        val clear = activity.getString(R.string.home_clear_filters) to { filter = InboxProjection.DEFAULT_FILTER; unreadOnly = false; render() }
        val hidesRead = InboxProjection.hidesRead(tasks, peopleData, marks, filter, unreadOnly)
        when (val reason = InboxProjection.emptyState(tasks, peopleData, marks, filter)) {
            InboxEmptyState.NothingYet -> empty.show(R.drawable.ic_tab_inbox, activity.getString(R.string.inbox_empty_nothing),
                activity.getString(R.string.inbox_empty_nothing_detail),
                *listOfNotNull(shell.notificationsOff()?.let { turnOn -> activity.getString(R.string.inbox_turn_on_notifications) to turnOn }).toTypedArray())
            InboxEmptyState.CaughtUp -> empty.show(R.drawable.ic_tab_inbox, activity.getString(R.string.inbox_empty_caught_up),
                activity.getString(if (hidesRead) R.string.inbox_empty_hides_read else R.string.inbox_empty_caught_up_detail),
                *listOfNotNull(if (hidesRead) clear else null).toTypedArray())
            is InboxEmptyState.Filtered -> empty.show(R.drawable.ic_list_filter, activity.getString(R.string.inbox_empty_filtered, reason.hidden), null, clear)
        }
    }

    private fun taskRow(parent: ViewGroup): View = SwipeRow(parent.context, TaskRowView(parent.context)).apply {
        layoutParams = RecyclerView.LayoutParams(RecyclerView.LayoutParams.MATCH_PARENT, RecyclerView.LayoutParams.WRAP_CONTENT).apply {
            marginStart = activity.dp(10); marginEnd = activity.dp(10); topMargin = activity.dp(1); bottomMargin = activity.dp(1)
        }
    }

    private fun bindRow(swipe: SwipeRow, task: TaskSummary, unread: Boolean, pinned: Boolean, age: String) {
        val row = swipe.row as TaskRowView
        row.bind(task, pinned, unread = unread, age = age)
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
        val entries = InboxProjection.entries(tasks, peopleData(), marks, filter, unreadOnly)
        val rows = entries.filterIsInstance<InboxEntry.Task>().map { it.task }
        val read = rows.filterNot(marks::isUnread)
        val clearableExtras = entries.mapNotNull { it.clearableEntry }
        val hasClearableRead = read.isNotEmpty() || clearableExtras.isNotEmpty()
        val hasClearableAll = rows.isNotEmpty() || clearableExtras.isNotEmpty()
        ActionMenu(activity)
            .item(activity.getString(R.string.inbox_mark_all_read), R.drawable.ic_inbox_mark_unread, enabled = read.size != rows.size) {
                store.changeMarks { it.markRead(rows) }
            }
            .item(activity.getString(R.string.inbox_clear_read), R.drawable.ic_inbox_clear, enabled = hasClearableRead) { clear(read, clearableExtras) }
            .item(activity.getString(R.string.inbox_clear_all), R.drawable.ic_inbox_clear, destructive = true, enabled = hasClearableAll) {
                ConfirmDialog(activity, activity.getString(R.string.inbox_clear_all_confirm), activity.getString(R.string.inbox_clear_all_detail),
                    activity.getString(R.string.inbox_clear_all), destructive = true) { clear(rows, clearableExtras) }.show()
            }
            .show(anchor)
    }

    /** Status and Platform, with Unread only above them. Changes apply to the list behind as they are made. */
    private fun openFilters() {
        val state = store.tasks.state.value
        filterSheet = FilterSheet(activity, filter, listOf(TaskListFilter.Field.STATUS, TaskListFilter.Field.PLATFORM),
            FilterChoices(activity, InboxProjection.listed(tasks, marks), state.snapshot.labels), onChange = { filter = it; render() },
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
                        render()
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
        val today = startOfDay(System.currentTimeMillis())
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
        const val FILL_TARGET = 20
        const val FILL_LIMIT = 5
    }
}
