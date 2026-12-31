package surf.comma.android.chat.live

import android.content.res.ColorStateList
import android.content.res.Configuration
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.view.Gravity
import android.view.View
import android.view.inputmethod.EditorInfo
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import androidx.activity.ComponentActivity
import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.core.view.isVisible
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.conflate
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withContext
import surf.comma.android.R
import surf.comma.android.auth.ConversationScope
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.render.ChatPalette
import surf.comma.android.chat.render.ChatTimelineView
import surf.comma.android.chat.render.MessageActionLabels
import surf.comma.android.chat.render.MessageLayoutPrecomputer
import surf.comma.android.chat.render.PreparedChatMessage
import surf.comma.android.chat.render.codeLabels
import surf.comma.android.chat.render.codeSyntaxTheme
import surf.comma.android.conversation.AgentRequest
import surf.comma.android.conversation.AgentRequests
import surf.comma.android.conversation.DraftAttachment
import surf.comma.android.conversation.RouterThreadDetail
import surf.comma.android.conversation.RouterThreads
import surf.comma.android.conversation.ThreadsStatus
import surf.comma.android.conversation.sameRouterChat
import surf.comma.android.media.viewer.ChatMediaLink
import surf.comma.android.settings.SettingsPage
import surf.comma.android.settings.SettingsPageLayout
import surf.comma.android.tasks.ui.TaskRefCardLayout
import surf.comma.android.tasks.ui.TaskTheme
import surf.comma.android.ui.Background
import surf.comma.android.ui.kit.EmptyStateView
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignMotion
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.UiSansTypeface
import kotlin.coroutines.resume

/**
 * What the Router Chat's question and request cards do, shared with its thread pages: a card the Agent sent into a
 * thread is answered there as it is in the chat.
 */
internal class ThreadCards(
    val questions: QuestionCardHost,
    val requests: AgentRequestCardHost,
    /** The images added to question cards' other answers, as the chat shows them. */
    val questionImages: StateFlow<QuestionImagesShown>,
    /** The Agent's requests in the Router conversation, for their cards. */
    val agentRequests: StateFlow<AgentRequests>,
    /** The Router conversation as the chat reads it: the images its question cards' answers carry. */
    val chat: StateFlow<surf.comma.android.conversation.ConversationState>,
)

/**
 * One Router Chat thread on a page of its own, pushed over the Router Chat or the Inbox: the root message, a hairline
 * with the reply count, the replies (older ones read as the list nears its top), the reply streaming in, and a
 * composer of its own that sends into the thread. The bar mutes the thread or marks it unread.
 *
 * What the page shows is the core's `routerThreadMessages`; a send shows at once as being sent and keeps its row when
 * the server's copy replaces it. The thread is read up to its newest reply while the page is on top, never back.
 * Every value and call is for [scope]'s Workspace and Router conversation only: the owner closes the page when the
 * account or Workspace changes.
 */
internal class RouterThreadScreen(
    private val activity: ComponentActivity,
    private val threads: RouterThreads,
    val scope: ConversationScope,
    val rootMessageId: String,
    private val onBack: () -> Unit,
    /** A Task card in the thread was tapped. */
    private val onOpenTask: (taskId: String, groupId: String?) -> Unit = { _, _ -> },
    /**
     * Opened outside the Router Chat (the Inbox): the bar offers to show the thread in the chat, where it was written.
     * Null over the Router Chat itself.
     */
    private val onOpenInChat: (() -> Unit)? = null,
    private val owner: LifecycleOwner = activity,
    private val media: surf.comma.android.media.MediaComponents = surf.comma.android.media.MediaGraph.get(activity),
    /** What its question and request cards do; without it they only show. */
    private val cards: ThreadCards? = null,
) : SettingsPage {
    override val key = "thread:$rootMessageId"
    private val density = activity.resources.displayMetrics.density
    private val layout = SettingsPageLayout(activity, activity.getString(R.string.thread_title)) { onBack() }
    override val view: View get() = layout
    private val imageGroups = ChatImageGroups()
    val timeline = ChatTimelineView(activity).apply {
        id = R.id.thread_timeline
        clipToPadding = false
        // A thread reads from its root down, right under the bar, however short it is.
        stacksFromEnd = false
        imageGroupHost = imageGroups
    }
    /** Over the Inbox only: shows the thread in the Router Chat. */
    val openInChatButton: ImageView? = onOpenInChat?.let { open ->
        barButton(R.drawable.ic_history_reply, R.string.thread_open_in_chat).apply {
            id = R.id.thread_open_in_chat
            setOnClickListener { open() }
        }
    }
    private val empty = EmptyStateView(activity).apply { isVisible = false }
    val muteButton = barButton(R.drawable.ic_settings_bell, R.string.thread_mute).apply { id = R.id.thread_mute }
    val unreadButton = barButton(R.drawable.ic_inbox_mark_unread, R.string.thread_mark_unread).apply { id = R.id.thread_mark_unread }
    val field = EditText(activity).apply {
        id = R.id.thread_composer_field
        DesignTypography.applyTo(this, DesignTypography.Level.REGULAR)
        typeface = UiSansTypeface
        setTextColor(activity.getColor(R.color.token_text_primary))
        setHintTextColor(activity.getColor(R.color.token_text_placeholder))
        setHint(R.string.thread_reply_hint)
        // A solid soft well, no resting outline.
        background = rounded(activity.getColor(R.color.token_bg_tertiary), dp(20).toFloat())
        setPadding(dp(16), dp(10), dp(16), dp(10))
        minHeight = dp(40)
        maxLines = 5
        inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_FLAG_MULTI_LINE or InputType.TYPE_TEXT_FLAG_CAP_SENTENCES
        imeOptions = EditorInfo.IME_FLAG_NO_EXTRACT_UI
    }
    val sendButton = ImageView(activity).apply {
        id = R.id.thread_send
        setImageResource(R.drawable.ic_composer_arrow_up)
        scaleType = ImageView.ScaleType.CENTER_INSIDE
        setPadding(dp(8), dp(8), dp(8), dp(8))
        contentDescription = activity.getString(R.string.thread_send)
        tactile(0.9f)
        setOnClickListener { send() }
    }
    private val composer = LinearLayout(activity).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.BOTTOM
        setPadding(dp(12), dp(8), dp(8), dp(8))
        setBackgroundColor(activity.getColor(R.color.token_bg_primary))
        addView(field, LinearLayout.LayoutParams(0, LinearLayout.LayoutParams.WRAP_CONTENT, 1f))
        // A 36dp disc in a 48dp target.
        addView(FrameLayout(activity).apply {
            addView(sendButton, FrameLayout.LayoutParams(dp(36), dp(36), Gravity.CENTER))
        }, LinearLayout.LayoutParams(dp(48), dp(48)).apply { marginStart = dp(4); bottomMargin = -dp(4) })
    }
    private val tasks = ChatTasks(activity, owner, cardRefs = "thread#cards#${System.identityHashCode(this)}", publishTranscript = false)
    private val precomputer = MessageLayoutPrecomputer(
        cardHeights = surf.comma.android.chat.live.MediaImageGroupLayout(density, imageGroups::isExpanded)
            .then(TaskRefCardLayout(TaskTheme(activity), activity.getString(R.string.chat_task_ref), UiSansTypeface)
            .then(QuestionCardLayout(activity, interactive = cards != null))
            .then(AgentRequestCardLayout(activity))
            .then(surf.comma.android.dynamicui.DynamicUiCardLayout(activity))
            .then(ThreadRepliesLayout(activity))),
        bubbles = true,
    )
    /** Each attachment's size as first read, so the rows never change height while the page shows. */
    private val frozenSizes = HashMap<surf.comma.android.media.MediaSource, surf.comma.android.media.ImageDimensions>()
    /** The last value laid out, apart from the composer's words: a new value with only new words lays nothing out. */
    private var laidOut: RouterThreadDetail? = null
    /** The question images and requests the last rows were laid out with. */
    private var laidOutCards: CardsShown? = null
    private var shownCards = CardsShown()
    /** What the media viewer calls back while it shows this page's images; cleared when the page goes. */
    private val revealMedia: (Long) -> Unit = { row -> timeline.revealMediaRow(row) }
    private val alignMedia: (Long, Int) -> Unit = { row, image -> imageGroups.align(prepared, row, image) }
    /** The callbacks the viewer gets from this page; for tests. */
    internal val mediaCallbacks: Pair<(Long) -> Unit, (Long, Int) -> Unit> get() = revealMedia to alignMedia
    private val palette = ChatPalette.from(activity)
    private val syntax = codeSyntaxTheme(activity)
    private val codeHeaderLabels = codeLabels(activity)
    private val labels = LiveLabels(
        meetingWaiting = activity.getString(R.string.meeting_context_awaiting_recording),
        meetingSaved = activity.getString(R.string.meeting_recording_saved),
        meetingOff = activity.getString(R.string.meeting_recording_saved_summary_off),
        meetingFailed = activity.getString(R.string.meeting_recording_import_failed),
        task = activity.getString(R.string.chat_task_ref),
        taskUnavailable = activity.getString(R.string.chat_task_unavailable),
        interactiveUnavailable = activity.getString(R.string.chat_interactive_unavailable),
        file = activity.getString(R.string.chat_file),
        someone = activity.getString(R.string.chat_someone),
        replyErrorTitle = activity.getString(R.string.chat_reply_error_title),
        replyErrorDetail = activity.getString(R.string.chat_reply_error_detail),
        historyGap = activity.getString(R.string.chat_history_gap),
        replyAttachment = activity.getString(R.string.chat_reply_attachment),
        replyLoadEarlier = activity.getString(R.string.chat_reply_load_earlier),
    )
    private var prepared: List<PreparedChatMessage> = emptyList()
    private var following: Job? = null
    private var draftSave: Job? = null
    /** The words in the field were taken from the core once; after that the field is the person's. */
    private var draftShown = false
    private var applyingDraft = false
    private var top = true
    /** The newest reply the core took this page's read up to. */
    private var readUpTo = 0L
    /** A read on its way to the core, so the same one is not sent twice. */
    private var readingUpTo: Long? = null
    /** Marked unread here: not read again until a newer reply comes. */
    private var keptUnreadAt: Long? = null

    /** Whether the page's Task cards are still followed; for tests. */
    internal val tasksBound: Boolean get() = tasks.bound
    /** How many times the rows were laid out; for tests. */
    internal var layouts = 0
        private set

    /** The last value shown, for tests. */
    var detail: RouterThreadDetail = RouterThreadDetail()
        private set

    init {
        openInChatButton?.let { layout.trailing.addView(it, LinearLayout.LayoutParams(dp(48), dp(48))) }
        layout.trailing.addView(muteButton, LinearLayout.LayoutParams(dp(48), dp(48)))
        layout.trailing.addView(unreadButton, LinearLayout.LayoutParams(dp(48), dp(48)))
        layout.overlay(timeline)
        layout.overlay(empty)
        layout.footer(LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            // The composer's top edge: a hairline, one physical pixel.
            addView(View(activity).apply { setBackgroundColor(activity.getColor(R.color.token_border_primary)) },
                LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, 1))
            addView(composer)
        })
        muteButton.setOnClickListener {
            val muted = detail.summary?.muted == true
            owner.lifecycleScope.launch { threads.setMuted(scope, rootMessageId, !muted) }
        }
        unreadButton.setOnClickListener {
            keptUnreadAt = latestSeq(detail)
            owner.lifecycleScope.launch { threads.markUnread(scope, rootMessageId) }
            onBack()
        }
        field.addTextChangedListener(object : TextWatcher {
            override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) = Unit
            override fun onTextChanged(s: CharSequence?, start: Int, before: Int, count: Int) = Unit
            override fun afterTextChanged(s: Editable?) {
                renderSend()
                if (!applyingDraft) saveDraftSoon()
            }
        })
        timeline.onLoadOlderHistory = { owner.lifecycleScope.launch { threads.loadOlder(scope, rootMessageId) } }
        timeline.onCopyCode = { surf.comma.android.ui.MessageActionsPopup.copyCode(activity, it) }
        timeline.onOpenMedia = { item, index ->
            openChatMedia(activity, media, prepared, item, index, revealMedia, alignMedia)
        }
        cards?.let {
            timeline.questionHost = it.questions
            timeline.requestHost = it.requests
            // Touching the thread outside a question card's field lets the field go.
            timeline.addOnItemTouchListener(object : surf.comma.android.scroll.widget.RecyclerView.SimpleOnItemTouchListener() {
                override fun onInterceptTouchEvent(rv: surf.comma.android.scroll.widget.RecyclerView, e: android.view.MotionEvent): Boolean {
                    if (e.actionMasked == android.view.MotionEvent.ACTION_DOWN && !QuestionCardView.isOnField(rv, e.x, e.y)) {
                        QuestionCardView.releaseFields(rv)
                    }
                    return false
                }
            })
        }
        timeline.onLongPressMessage = { anchor, item -> surf.comma.android.ui.MessageActionsPopup.show(anchor, item, item.contents) }
        timeline.onSendFailed = { rowId ->
            // There is no resend of a thread reply: its words go back into the composer to send again.
            prepared.firstOrNull { it.message.id == rowId }?.message?.text?.takeIf { it.isNotBlank() }?.let { text ->
                if (field.text.isNullOrBlank()) field.setText(text)
                field.requestFocus()
            }
        }
        tasks.onOpenCard = { id, summary -> onOpenTask(id, summary?.groupId ?: tasks.referencedGroup(id)) }
        tasks.attach(timeline)
        ViewCompat.setOnApplyWindowInsetsListener(composer) { view, insets ->
            // The keyboard lifts the composer by what it covers beyond the page's own bottom inset.
            val ime = insets.getInsets(WindowInsetsCompat.Type.ime()).bottom
            val footer = (view.parent as? View)?.layoutParams as? android.view.ViewGroup.MarginLayoutParams
            val lift = (ime - (footer?.bottomMargin ?: 0)).coerceAtLeast(0)
            view.setPadding(view.paddingLeft, view.paddingTop, view.paddingRight, dp(8) + lift)
            insets
        }
        renderSend()
        renderBar()
        start()
        // Leaving the app while this thread's reply is on its way keeps the chat receiving, so its notice still comes.
        surf.comma.android.notify.OpenThreadPages.shown(this) {
            detail.asConversation(scope).reply.coming
        }
    }

    /** Status and navigation bar insets, for a host that does not hand them to pages itself. */
    fun applyInsets(top: Int, bottom: Int) = layout.applyInsets(top, bottom)

    private fun barButton(icon: Int, label: Int) = ImageView(activity).apply {
        setImageResource(icon)
        imageTintList = ColorStateList.valueOf(activity.getColor(R.color.token_fg_primary))
        scaleType = ImageView.ScaleType.CENTER_INSIDE
        setPadding(dp(14), dp(14), dp(14), dp(14))
        contentDescription = activity.getString(label)
        background = rounded(0, dp(24).toFloat())
        tactile(0.9f)
    }

    private fun start() {
        tasks.bind()
        following = owner.lifecycleScope.launch {
            owner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                val images = cards?.questionImages ?: flowOf(QuestionImagesShown())
                val requests = cards?.agentRequests ?: flowOf(AgentRequests())
                // The images the core keeps for the question cards' answers, while the chat reads this Router Chat.
                val attachments = cards?.chat?.map { chat ->
                    if (sameRouterChat(chat.scope, scope)) chat.questionAttachments else emptyMap()
                }?.distinctUntilChanged() ?: flowOf(emptyMap())
                val pictures = surf.comma.android.dynamicui.DynamicUiInlineStore.get().version
                combine(threads.thread(scope, rootMessageId), images, requests, attachments, pictures) { detail, shown, all, attached, drawn ->
                    // Requests read for another account, Workspace or conversation are not this thread's; of the Router
                    // conversation's requests, the thread shows those its own messages asked for.
                    val asked = detail.messages.mapTo(HashSet()) { it.messageId }.apply { detail.root?.let { add(it.messageId) } }
                    val own = all.takeIf { sameRouterChat(it.scope, scope) && it.conversationId == scope.conversationId }
                        ?.requests.orEmpty().filter { it.sourceMessageId in asked }
                    detail to CardsShown(shown, own, attached, drawn)
                }.conflate().collect { (detail, cardsShown) ->
                    shownCards = cardsShown
                    render(detail)
                }
            }
        }
    }

    private suspend fun render(next: RouterThreadDetail) {
        detail = next
        renderBar()
        if (!draftShown && next.status != ThreadsStatus.LOADING) {
            draftShown = true
            if (next.draft.isNotEmpty() && field.text.isNullOrEmpty()) {
                applyingDraft = true
                field.setText(next.draft)
                field.setSelection(field.text.length)
                applyingDraft = false
            }
        }
        empty.isVisible = next.root == null && (next.status == ThreadsStatus.ERROR || next.status == ThreadsStatus.NOT_FOUND)
        if (empty.isVisible) empty.show(R.drawable.ic_warning_triangle, activity.getString(
            if (next.status == ThreadsStatus.NOT_FOUND) R.string.thread_not_found else R.string.thread_load_failed), null)
        // Only the composer's words changed (the draft kept as the person types): the rows stay as they are.
        val withCards = shownCards
        if (laidOut?.copy(draft = next.draft) == next && laidOutCards == withCards) {
            laidOut = next
            markRead(next)
            return
        }
        val state = next.asConversation(scope).let { thread ->
            if (withCards.attachments.isEmpty()) thread else thread.copy(questionAttachments = withCards.attachments)
        }
        tasks.onConversation(state)
        val known = tasks.known.value
        val resolve = chatMediaResolver(media, frozenSizes)
        val mapped = withContext(Background.compute) {
            mapConversation(state, labels, questionImages = withCards.images, requests = withCards.requests, tasks = known,
                resolveMedia = resolve)
        }
        val (rows, pinned) = withDivider(mapped, next)
        awaitLaidOut()
        val laid = precomputer.prepareChanged(
            previous = prepared, messages = rows, viewportWidthPx = timeline.width, density = density,
            fontScale = activity.resources.configuration.fontScale * DesignTypography.chatScale(), darkTheme = isDark(),
            syntaxTheme = syntax, palette = palette, actionLabels = MessageActionLabels(), codeLabels = codeHeaderLabels,
        )
        if (detail !== next) return
        prepared = laid
        laidOut = next
        laidOutCards = withCards
        layouts++
        timeline.hasMoreHistory = next.hasOlder && !next.loadingOlder
        suspendCancellableCoroutine { continuation ->
            // The root and the line under it stay first: older replies come in after them, where the reader is.
            timeline.pinnedHead = pinned
            timeline.submitPrepared(laid) { if (continuation.isActive) continuation.resume(Unit) }
        }
        markRead(next)
    }

    /** The root's rows, the hairline with the count, then the replies; and how many rows come before the replies. */
    private fun withDivider(mapped: LiveTimeline, next: RouterThreadDetail): Pair<List<ChatMessage>, Int> {
        val root = next.root ?: return mapped.rows to 0
        val rootKey = mapped.messageEntries[root.messageId] ?: return mapped.rows to 0
        val last = mapped.rows.indexOfLast { mapped.rowEntries[it.id] == rootKey }
        if (last < 0) return mapped.rows to 0
        val count = next.summary?.replyCount ?: next.messages.size
        val divider = ChatMessage(id = rowId("thread-divider"), conversationId = scope.conversationId, turnId = rootKey,
            role = ChatRole.SYSTEM, text = "", createdAt = 0L, cardKind = LiveRowKinds.THREAD_DIVIDER, cardPayload = count.toString())
        return mapped.rows.toMutableList().apply { add(last + 1, divider) } to last + 2
    }

    private fun latestSeq(detail: RouterThreadDetail): Long =
        maxOf(detail.summary?.lastReplySeq ?: 0L, detail.messages.maxOfOrNull { it.seq } ?: 0L, detail.root?.seq ?: 0L)

    /**
     * Reads the thread up to its newest reply while this page is on top: only forward, one read on its way at a time.
     * A read the core refused is sent again with the next value.
     */
    private fun markRead(next: RouterThreadDetail) {
        if (!top || next.status != ThreadsStatus.READY) return
        val seq = latestSeq(next)
        keptUnreadAt?.let { if (seq <= it) return else keptUnreadAt = null }
        if (seq <= 0L || seq <= (readingUpTo ?: 0L)) return
        if (seq <= readUpTo && next.summary?.unread != true) return
        readingUpTo = seq
        owner.lifecycleScope.launch {
            val read = try {
                threads.markRead(scope, rootMessageId, seq)
            } finally {
                if (readingUpTo == seq) readingUpTo = null
            }
            if (read) readUpTo = maxOf(readUpTo, seq)
        }
    }

    private fun renderBar() {
        val muted = detail.summary?.muted == true
        muteButton.setImageResource(if (muted) R.drawable.ic_settings_bell_off else R.drawable.ic_settings_bell)
        muteButton.contentDescription = activity.getString(if (muted) R.string.thread_unmute else R.string.thread_mute)
        muteButton.isSelected = muted
        muteButton.isEnabled = detail.root != null
        unreadButton.isEnabled = detail.root != null
    }

    private fun renderSend() {
        val ready = !field.text.isNullOrBlank()
        sendButton.isEnabled = ready
        sendButton.background = rounded(activity.getColor(if (ready) R.color.token_bg_brand_solid else R.color.token_bg_quaternary),
            dp(18).toFloat())
        sendButton.imageTintList = ColorStateList.valueOf(if (ready) android.graphics.Color.WHITE else activity.getColor(R.color.token_text_quaternary))
    }

    private fun saveDraftSoon() {
        draftSave?.cancel()
        val words = field.text.toString()
        draftSave = owner.lifecycleScope.launch {
            delay(DRAFT_SAVE_MS)
            threads.setDraft(scope, rootMessageId, words)
        }
    }

    private fun send() {
        val text = field.text.toString().trim()
        if (text.isEmpty()) return
        draftSave?.cancel()
        sendButton.selectionTickIfEnabled()
        applyingDraft = true
        field.setText("")
        applyingDraft = false
        owner.lifecycleScope.launch {
            if (threads.send(scope, rootMessageId, text) == null) {
                android.widget.Toast.makeText(activity, R.string.thread_send_failed, android.widget.Toast.LENGTH_SHORT).show()
                if (field.text.isNullOrEmpty()) field.setText(text)
            } else {
                timeline.followLatest()
            }
        }
    }

    private fun View.selectionTickIfEnabled() {
        if (isEnabled) performHapticFeedback(android.view.HapticFeedbackConstants.CLOCK_TICK)
    }

    override fun onTopChanged(top: Boolean) {
        this.top = top
        if (top) markRead(detail)
    }

    override fun onRemoved() {
        // The composer's last words stay with the thread.
        draftSave?.cancel()
        val words = field.text.toString()
        if (draftShown && words != detail.draft) {
            val threads = threads
            androidx.lifecycle.ProcessLifecycleOwner.get().lifecycleScope.launch { threads.setDraft(scope, rootMessageId, words) }
        }
        following?.cancel()
        following = null
        surf.comma.android.notify.OpenThreadPages.hidden(this)
        // The viewer may still hold this page's callbacks: they go with it.
        if (ChatMediaLink.reveal === revealMedia) ChatMediaLink.reveal = null
        if (ChatMediaLink.onAlignGroup === alignMedia) ChatMediaLink.onAlignGroup = null
        tasks.release()
        timeline.release()
    }

    private suspend fun awaitLaidOut() {
        if (timeline.isLaidOut && timeline.width > 0) return
        suspendCancellableCoroutine { continuation ->
            val listener = object : View.OnLayoutChangeListener {
                override fun onLayoutChange(v: View, l: Int, t: Int, r: Int, b: Int, ol: Int, ot: Int, or: Int, ob: Int) {
                    if (timeline.width == 0) return
                    timeline.removeOnLayoutChangeListener(this)
                    // After this layout pass, not inside it: rows handed over during a pass would wait for the next one.
                    timeline.post { if (continuation.isActive) continuation.resume(Unit) }
                }
            }
            timeline.addOnLayoutChangeListener(listener)
            continuation.invokeOnCancellation { timeline.removeOnLayoutChangeListener(listener) }
        }
    }

    private fun isDark() = activity.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK ==
        Configuration.UI_MODE_NIGHT_YES

    private fun dp(value: Int) = activity.dp(value)

    /** What the page's cards show beyond the thread itself. */
    private data class CardsShown(
        val images: QuestionImagesShown = QuestionImagesShown(),
        val requests: List<AgentRequest> = emptyList(),
        val attachments: Map<String, List<DraftAttachment>> = emptyMap(),
        /** Grows with each generated card drawn, whose row then takes the card's height. */
        val pictures: Int = 0,
    )

    private companion object {
        const val DRAFT_SAVE_MS = 400L
    }
}
