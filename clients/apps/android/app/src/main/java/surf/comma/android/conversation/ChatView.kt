package surf.comma.android.conversation

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.CoroutineStart
import kotlinx.coroutines.Job
import kotlinx.coroutines.NonCancellable
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.async
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.filter
import kotlinx.coroutines.flow.mapNotNull
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.selects.select
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.media.AttachmentFailure
import surf.comma.android.auth.ConversationScope
import surf.comma.android.core.CoreApi
import surf.comma.android.core.CoreError
import surf.comma.android.core.TopicValue
import surf.comma.android.settings.devices.DeviceSetupOffer
import surf.comma.android.core.CoreBytes
import surf.comma.android.ui.Background
import java.util.IdentityHashMap
import java.util.UUID

/**
 * One conversation as the client core shows it to a window: its `chatView` topic and the `chatView.*` calls, the
 * same ones the desktop's windows use. The core keeps the conversation (the event stream, history and its gaps, the
 * streaming reply, what is being sent, the composer's draft and files); this class shows the topic while the chat is
 * on screen (or while a [Hold] keeps it in the background) and passes on what the person does.
 *
 * The main chat's view follows the session's scope. A view made with [main] false shows the conversation given to
 * [open] instead (a task's), in the same Group.
 *
 * Every value is tied to the scope it was read for, so one that arrives after a sign-out or an account switch is
 * discarded instead of reaching the new account's state.
 */
class ChatView internal constructor(
    private val sessions: ConversationSessions,
    private val core: CoreApi?,
    private val main: Boolean = true,
    private val io: CoroutineDispatcher = Background.files,
    private val newRequestId: () -> String = { UUID.randomUUID().toString() },
    /**
     * The Router Chat's own view only: whether its thread replies show in the main chat (true) or fold behind their
     * root's thread bar (false), as the local setting says. The window then asks the core for scope `all` or `main`.
     * Null for every other conversation (a Task, a Task together): those never pass a scope and never fold.
     */
    private val threadReplies: ThreadRepliesSetting? = null,
) {
    private val root = CoroutineScope(SupervisorJob() + io)
    private val lock = Any()
    private val mutableState = MutableStateFlow(ConversationState())
    val state: StateFlow<ConversationState> = mutableState.asStateFlow()
    private val mutableRequests = MutableStateFlow(AgentRequests())
    /** The Agent's requests in the conversation shown (the core's `agentRequests` topic), for their cards. */
    val requests: StateFlow<AgentRequests> = mutableRequests.asStateFlow()

    /** A UI preparation can outlive the account that produced its snapshot. */
    fun isCurrent(state: ConversationState): Boolean = state.scope?.let(sessions::isCurrent) ?: (state.groupId == null)

    private class Target(val scope: ConversationScope, val conversationId: String, val messageScope: String? = null) {
        fun json(): JSONObject = JSONObject().put("workspace", scope.workspaceId).put("group", scope.groupId)
            .put("conversation", conversationId).put("surface", SURFACE)

        /** The `chatView` topic: the calls name the window without the scope, which only the topic takes. */
        fun topic(): JSONObject = json().put("topic", "chatView").apply { messageScope?.let { put("scope", it) } }
    }

    // Guarded by [lock].
    private var scope: ConversationScope? = null
    private var opened: String? = null
    private var target: Target? = null
    /** `main` or `all` for the Router Chat's view once [threadReplies] said; null otherwise. */
    private var messageScope: String? = null
    private var foreground = false
    /** What keeps the conversation shown to the core while the chat is hidden; see [setHold]. */
    private val holds = mutableSetOf<Hold>()
    private var showing: Job? = null
    private var started = false
    /** The draft as last edited here, not handed to the core yet; see [editDraft]. */
    private var unsavedDraft: String? = null
    /** One file is attached at a time, so the row the core makes for it is known. */
    private val attaching = Mutex()
    private val mutableDraftEdits = MutableStateFlow(0)
    /**
     * Draft edits made here that [state] does not show yet: the one not handed to the core, and those the core has
     * not answered. Until none is left, [ConversationState.draft] may be older than the composer's text.
     */
    val draftEdits: StateFlow<Int> = mutableDraftEdits.asStateFlow()

    /** Follows [ConversationSessions.scopes] until [close]. Call once. */
    fun start() {
        synchronized(lock) {
            if (started) return
            started = true
        }
        // The thread setting there is now applies to the first window too: it is never asked for twice.
        threadReplies?.now?.invoke()?.let { synchronized(lock) { messageScope = scopeOf(it) } }
        // The scope there is now applies before this returns: what is asked right after finds it.
        switchTo(sessions.scopes.value)
        root.launch { sessions.scopes.collect(::switchTo) }
        threadReplies?.let { setting -> root.launch { setting.changes.collect(::showThreadReplies) } }
    }

    /**
     * Shows the Router Chat's thread replies in the main chat ([inMain]) or folds them behind their root's thread bar.
     * The window keeps what it shows until the core's next value for the new scope replaces it: a scope change is a
     * new reading of the same conversation, not a move, so nothing animates.
     */
    fun showThreadReplies(inMain: Boolean) = synchronized(lock) {
        val next = scopeOf(inMain)
        if (messageScope == next) return@synchronized
        messageScope = next
        val current = target ?: return@synchronized
        flushDraft()
        target = Target(current.scope, current.conversationId, next)
        // The window for the new scope takes over the conversation before the old one lets it go, so the core keeps
        // it (and its stream) throughout; the old window's last values are not this target's and are dropped.
        val previous = showing
        showing = null
        show(replacing = previous)
    }

    /** Whether the Router Chat's thread replies fold behind their root's thread bar; false for any other view. */
    val foldsThreadReplies: Boolean get() = synchronized(lock) { messageScope == SCOPE_MAIN }

    private fun switchTo(next: ConversationScope?) = synchronized(lock) {
        val wanted = next?.takeIf(sessions::isCurrent)
        if (scope === wanted) return@synchronized
        scope = wanted
        if (!main) opened = null
        retarget()
    }

    /** Shows [conversationId] of the scope's Group, or nothing; for a view that is not the main chat's. */
    fun open(conversationId: String?) = synchronized(lock) {
        check(!main)
        if (opened == conversationId) return@synchronized
        opened = conversationId
        retarget()
    }

    /** Call under [lock]. */
    private fun retarget() {
        // The last edit is the conversation's it was typed for, or of an account that is gone.
        flushDraft()
        if (unsavedDraft != null) {
            unsavedDraft = null
            mutableDraftEdits.update { it - 1 }
        }
        // A picker opened over the conversation shown before holds nothing of the next one.
        holds -= Hold.PICKER
        val current = scope
        val conversation = if (main) current?.conversationId else opened
        target = if (current != null && conversation != null) Target(current, conversation, messageScope) else null
        showing?.cancel()
        showing = null
        mutableState.value = target?.let { ConversationState(groupId = it.scope.groupId, conversationId = it.conversationId, scope = it.scope) }
            ?: ConversationState()
        mutableRequests.value = AgentRequests()
        show()
    }

    /** The core keeps the event stream only while the chat is visible; returning resumes and fills any gap. */
    fun setForeground(visible: Boolean) = synchronized(lock) {
        foreground = visible
        mutableShown.value = visible
        show()
    }

    private val mutableShown = MutableStateFlow(false)
    /** Whether the chat is on screen, as [setForeground] last said; holds do not count. */
    val shown: StateFlow<Boolean> = mutableShown.asStateFlow()

    /**
     * The core's follow-up suggestions for the settled agent message [messageId] of the conversation [state] shows, in
     * [locale] (`chatSuggestions`). Values for another account or conversation are dropped.
     */
    fun suggestions(state: ConversationState, messageId: String, locale: String): Flow<List<surf.comma.android.chat.live.ChatSuggestion>> {
        val scope = state.scope ?: return emptyFlow()
        val conversation = state.conversationId ?: return emptyFlow()
        val core = core ?: return emptyFlow()
        val topic = JSONObject().put("topic", "chatSuggestions").put("group", scope.groupId).put("conversation", conversation)
            .put("message", messageId).put("locale", locale)
        return core.subscribe(topic, surf.comma.android.chat.live.ChatSuggestion::list)
            .mapNotNull { (it as? TopicValue.Value)?.value }
            .filter { sessions.isCurrent(scope) && this.state.value.conversationId == conversation }
    }

    /** Why the conversation stays shown to the core while the chat is hidden. Each is held and let go on its own. */
    enum class Hold {
        /** A reply the person waits on, so it still arrives and can be notified. */
        REPLY,
        /**
         * A picker or the camera opened from the composer: the core keeps the draft's files only while it shows the
         * conversation. Showing another conversation lets it go.
         */
        PICKER,
    }

    /**
     * Keeps the event stream open while the chat is hidden, for [hold]'s reason; the stream stays while any reason
     * holds it. Letting the last one go while the chat is hidden lets the stream go exactly as leaving does.
     */
    fun setHold(hold: Hold, held: Boolean) = synchronized(lock) {
        if (held) holds += hold else holds -= hold
        show()
    }

    /** Shows the conversation to the core while it is wanted, and lets it go when it is not. Call under [lock]. */
    /** [replacing]: a window this one takes over from, let go once this one has the conversation. */
    private fun show(replacing: Job? = null) {
        val current = target
        val wanted = current != null && (foreground || holds.isNotEmpty()) && core != null
        if (!wanted) {
            replacing?.cancel()
            // The core takes an edit only for a conversation it shows.
            flushDraft()
            showing?.cancel()
            showing = null
            val shown = mutableState.value
            if (shown.scope != null && shown.connection != Connection.PAUSED && shown.connection != Connection.IDLE)
                mutableState.value = shown.copy(connection = Connection.BACKGROUND)
            return
        }
        if (showing?.isActive == true) {
            replacing?.cancel()
            return
        }
        val reader = ChatViewReader(current!!.scope, current.conversationId)
        showing = root.launch {
            // However this window ends, the one it replaces does not outlive it.
            coroutineContext[Job]?.invokeOnCompletion { replacing?.cancel() }
            launch {
                val topic = JSONObject().put("topic", "agentRequests").put("group", current.scope.groupId)
                    .put("conversation", current.conversationId)
                core!!.subscribe(topic, AgentRequest::list).collect { value ->
                    if (value !is TopicValue.Value) return@collect
                    synchronized(lock) {
                        if (target === current && sessions.isCurrent(current.scope))
                            mutableRequests.value = AgentRequests(current.scope, current.conversationId, value.value)
                    }
                }
            }
            core!!.subscribe(current.topic(), reader::read).collect { value ->
                if (value !is TopicValue.Value) return@collect
                replacing?.cancel()
                synchronized(lock) {
                    if (target === current && sessions.isCurrent(current.scope)) mutableState.value = value.value
                }
            }
        }
    }

    private fun current(): Target? = synchronized(lock) { target?.takeIf { sessions.isCurrent(it.scope) } }

    /** One of the core's calls for the conversation shown; null when there is none or the core refused. */
    private suspend fun call(name: String, fill: JSONObject.() -> Unit = {}): Any? {
        val current = current() ?: return null
        return call(current, name, fill)
    }

    /** One of the core's calls for [current]; null when the core refused. */
    private suspend fun call(current: Target, name: String, fill: JSONObject.() -> Unit): Any? {
        return try {
            core?.call("chatView.$name", current.json().apply(fill))
        } catch (e: CancellationException) {
            throw e
        } catch (_: CoreError) {
            null
        }
    }

    /**
     * The words in [audio], a dictation in an m4a file: empty when none were heard. It belongs to no conversation.
     * Throws the core's [CoreError] when there is no transcript.
     */
    suspend fun transcribeDictation(audio: ByteArray): String {
        val running = core ?: throw CoreError("unavailable", "No client core")
        val answer = running.call("recordings.transcribe",
            JSONObject().put("audio", CoreBytes.json(audio)).put("purpose", "dictation"))
        return (answer as? JSONObject)?.optString("transcript").orEmpty()
    }

    /**
     * Ends the Task this view shows by hand: `completed` or `cancelled`, at the version the member saw. Throws the
     * core's [CoreError] when the server refused it.
     */
    suspend fun setTaskStatus(status: String, expectedUpdatedAt: Long) {
        val current = current() ?: throw CoreError("unavailable", "No conversation")
        val running = core ?: throw CoreError("unavailable", "No client core")
        running.call("chatView.setTaskStatus", current.json().put("status", status).put("expectedUpdatedAt", expectedUpdatedAt))
    }

    /**
     * Adds message attachments of the Group to the draft by reference (the server stores each as a composer file),
     * keeping the draft's words; nothing is sent. Throws the core's [CoreError] when it refused.
     */
    suspend fun attachConversationFiles(files: org.json.JSONArray) {
        val current = current() ?: throw CoreError("unavailable", "No conversation")
        val running = core ?: throw CoreError("unavailable", "No client core")
        running.call("chatView.attachConversationFiles", current.json().put("files", files))
    }

    /** Retries a paused stream or interrupts network backoff after an explicit recovery action. */
    fun reconnect() {
        root.launch { call("refresh") }
    }

    /** The device's network came back or went away: the core tries its stream again at once. */
    fun networkChanged(@Suppress("UNUSED_PARAMETER") available: Boolean) = reconnect()

    /** Loads the page before the oldest visible message. */
    suspend fun loadOlder() {
        call("older")
    }

    /**
     * Sends [text] with the files of the draft. Returns the client request id once the message is in the
     * conversation as being sent, or null when the core took nothing (nothing to send, no conversation, a file not
     * uploaded). The message goes on to its server outside this call.
     */
    suspend fun send(
        text: String,
        replyToMessageId: String? = null,
        clientRequestId: String = newRequestId(),
        /** The locations of the skills the message names, which activates them. */
        skills: List<String> = emptyList(),
        /** Rechecked just before the message is handed over, so a draft cannot cross sessions. */
        canSend: () -> Boolean = { true },
        /** False sends only [text]: the draft's text and files stay, as for a suggested reply. */
        consumeDraft: Boolean = true,
    ): String? {
        require(clientRequestId.isNotBlank())
        if (!canSend()) return null
        // The send takes the draft as it is now: the last edit first.
        saveDraft()
        val sent = root.async {
            call("send") {
                put("text", text)
                put("clientRequestId", clientRequestId)
                replyToMessageId?.let { put("replyToMessageId", it) }
                if (skills.isNotEmpty()) put("skills", JSONArray(skills.map { JSONObject().put("location", it) }))
                if (!consumeDraft) put("consumeDraft", false)
            }
        }
        val shown = root.async { state.first { it.has(clientRequestId) } }
        // The call answers once the server has the message; the message shows as soon as the core took it.
        val admitted = try {
            select {
                shown.onAwait { true }
                sent.onAwait { receipt ->
                    // Answered already: the state that has the receipt's revision says whether the core took it.
                    val settled = (receipt as? JSONObject)?.optLong("revision")
                        ?.let { revision -> state.first { it.revision >= revision || it.scope == null } }
                    (settled ?: state.value).has(clientRequestId)
                }
            }
        } finally {
            shown.cancel()
        }
        return clientRequestId.takeIf { admitted }
    }

    /**
     * The person changed the draft of [conversationId] of [scope], the conversation the composer showed, to [draft],
     * with each mention as its link. [saveDraft] hands it to the core, which keeps it on the device; so do a send and
     * the conversation going out of sight. An edit for a conversation this view no longer shows is dropped: the
     * composer typed it before it showed the switch.
     */
    fun editDraft(scope: ConversationScope, conversationId: String, draft: String) = synchronized(lock) {
        if (target?.let { it.scope === scope && it.conversationId == conversationId } != true) return@synchronized
        if (unsavedDraft == null) mutableDraftEdits.update { it + 1 }
        unsavedDraft = draft
    }

    /** Hands the draft's last edit to the core now. */
    fun saveDraft() = synchronized(lock) { flushDraft() }

    /**
     * Hands the draft's last edit to the core, ahead of any call or release asked after it: the call is queued before
     * this returns. An edit waits while the conversation is not shown to the core, which takes edits only then. Call
     * under [lock].
     */
    private fun flushDraft() {
        val draft = unsavedDraft ?: return
        val current = target?.takeIf { showing?.isActive == true && sessions.isCurrent(it.scope) } ?: return
        unsavedDraft = null
        // The core has it already, such as an empty draft after a send, and nothing else is on its way.
        if (mutableDraftEdits.value == 1 && mutableState.value.draft == draft) {
            mutableDraftEdits.update { it - 1 }
            return
        }
        root.launch(start = CoroutineStart.UNDISPATCHED) {
            try {
                val receipt = withContext(NonCancellable) { call(current, "setDraft") { put("draft", draft) } } as? JSONObject
                val revision = receipt?.optLong("revision") ?: return@launch
                state.first { it.revision >= revision || it.scope !== current.scope || it.conversationId != current.conversationId }
            } finally {
                mutableDraftEdits.update { it - 1 }
            }
        }
    }

    /** Resends a failed message with its original id and text. */
    suspend fun retry(clientRequestId: String) {
        call("retry") { put("clientRequestId", clientRequestId) }
    }

    /** Drops a failed message. A message that may still be in flight cannot be discarded. */
    suspend fun discard(clientRequestId: String) {
        call("discard") { put("clientRequestId", clientRequestId) }
    }

    /**
     * Adds a file to the draft, or with [questionMessageId] to that question card's other answer (apart from the
     * draft), which the core uploads. Returns its row ([ConversationState.attachments], or the card's
     * [ConversationState.questionAttachments], says how its upload goes), or null when the core took none.
     */
    suspend fun attach(name: String, bytes: ByteArray, questionMessageId: String? = null): String? = attaching.withLock {
        fun rows(state: ConversationState) =
            if (questionMessageId == null) state.attachments else state.questionAttachments[questionMessageId].orEmpty()
        val before = rows(state.value).mapTo(HashSet()) { it.id }
        val receipt = call("attach") {
            questionMessageId?.let { put("questionMessageId", it) }
            put("files", JSONArray().put(JSONObject().put("name", name).put("size", bytes.size)
                .put("bytes", CoreBytes.json(bytes))))
        } as? JSONObject ?: return null
        val revision = receipt.optLong("revision")
        rows(state.first { it.revision >= revision || it.scope == null }).firstOrNull { it.id !in before }?.id
    }

    /**
     * Adds a file the app holds by [localFileRef] (see `PickedLocalFiles`) to the draft: the core has the app upload
     * it from where it is, as it is read. Returns its row, whose id is the ref, or null when the core took none.
     */
    suspend fun attachLocalFile(localFileRef: String, name: String, mediaType: String, size: Long): String? =
        attaching.withLock {
            val receipt = call("attachLocalFiles") {
                put("files", JSONArray().put(JSONObject().put("localFileRef", localFileRef).put("mediaType", mediaType)
                    .put("name", name).put("size", size)))
            } as? JSONObject ?: return null
            val revision = receipt.optLong("revision")
            state.first { it.revision >= revision || it.scope == null }.attachments
                .firstOrNull { it.id == localFileRef }?.id
        }

    /** Removes a file from the draft, or from question card [questionMessageId]. */
    suspend fun removeAttachment(id: String, questionMessageId: String? = null) {
        call("removeAttachment") {
            put("attachmentId", id)
            questionMessageId?.let { put("questionMessageId", it) }
        }
    }

    /** Uploads a failed file of the draft, or of question card [questionMessageId], again. */
    suspend fun retryAttachment(id: String, questionMessageId: String? = null) {
        call("retryAttachment") {
            put("attachmentId", id)
            questionMessageId?.let { put("questionMessageId", it) }
        }
    }

    /**
     * Answers question card [questionMessageId]: the core words the answer and sends it as one message replying to
     * the question, with the images the card holds; the card's state then says how it goes. [skipped] answers
     * nothing and leaves the choice to the Agent. False when the core took no answer (one is on its way, an image
     * is not uploaded yet, or it says nothing).
     */
    suspend fun answerQuestion(questionMessageId: String, choiceIds: List<String>, other: String? = null, skipped: Boolean = false): Boolean =
        call("answerQuestion") {
            put("questionMessageId", questionMessageId).put("choiceIds", JSONArray(choiceIds))
            other?.let { put("other", it) }
            if (skipped) put("skipped", true)
        } != null

    /**
     * Declines the Agent's request [requestId] in the conversation shown; the Agent's waiting call returns that the
     * person declined, and the request's card closes as the core reads its ending. False when the core refused.
     */
    suspend fun declineRequest(requestId: String): Boolean {
        val current = current() ?: return false
        return try {
            core?.call("agentRequests.decline", JSONObject().put("group", current.scope.groupId)
                .put("conversation", current.conversationId).put("request", requestId))
            core != null
        } catch (e: CancellationException) {
            throw e
        } catch (_: CoreError) {
            false
        }
    }

    /**
     * The Workspace of the conversation shown, as a Settings page sees it, for a plugin install started from a request's
     * card; it retires with the account or Workspace, and its owner closes it. Null when no conversation is shown.
     */
    internal fun workspaceScope(parent: CoroutineScope): surf.comma.android.settings.desktop.WorkspaceScope? {
        val current = current() ?: return null
        return surf.comma.android.settings.desktop.WorkspaceScope(core ?: return null, sessions, current.scope, parent)
    }

    /**
     * Sends what the person filled in on request [requestId]'s card to the server, through the core, which keeps none
     * of it. False when it was refused; the card goes on as the core reads the request's answer.
     */
    suspend fun fillRequest(requestId: String, values: Map<String, Any>): Boolean {
        val current = current() ?: return false
        return try {
            core?.call("agentRequests.fill", JSONObject().put("group", current.scope.groupId)
                .put("conversation", current.conversationId).put("request", requestId)
                .put("values", JSONObject(values.toMap())))
            core != null
        } catch (e: CancellationException) {
            throw e
        } catch (_: CoreError) {
            false
        }
    }

    /**
     * Sends this device's position for request [requestId] to the server, through the core, which keeps none of it.
     * False when it was refused; the card closes as the core reads the request's answer.
     */
    suspend fun shareLocation(requestId: String, latitude: Double, longitude: Double, accuracy: Float?): Boolean {
        val current = current() ?: return false
        return try {
            core?.call("agentRequests.shareLocation", JSONObject().put("group", current.scope.groupId)
                .put("conversation", current.conversationId).put("request", requestId)
                .put("latitude", latitude).put("longitude", longitude)
                .apply { accuracy?.let { put("accuracy", it.toDouble()) } })
            core != null
        } catch (e: CancellationException) {
            throw e
        } catch (_: CoreError) {
            false
        }
    }

    fun close() {
        saveDraft()
        root.cancel()
    }

    private companion object {
        /** The window this app is to the core: it has one. */
        const val SURFACE = "android"
        const val SCOPE_MAIN = "main"
        const val SCOPE_ALL = "all"

        fun scopeOf(inMain: Boolean) = if (inMain) SCOPE_ALL else SCOPE_MAIN
    }
}

private fun ConversationState.has(clientRequestId: String): Boolean = timeline.any { entry ->
    when (entry) {
        is TimelineEntry.Pending -> entry.pending.clientRequestId == clientRequestId
        is TimelineEntry.Message -> entry.message.clientRequestId == clientRequestId
        else -> false
    }
}

/**
 * Reads the core's `chatView` value into the chat's state. It runs on the core client's thread, one value at a
 * time, and keeps what it read: a part of the value the topic did not change is the same object as before, so a
 * message is read again only when it changed, and the rows are made again only when the messages or the history's
 * ranges did. A streaming reply costs nothing but its own text.
 */
internal class ChatViewReader(private val scope: ConversationScope, private val conversationId: String) {
    private var read = IdentityHashMap<JSONObject, ChatMessage?>()
    private var messagesRead: JSONArray? = null
    private var rangesRead: JSONArray? = null
    private var canonical: List<TimelineEntry> = emptyList()

    fun read(value: Any?): ConversationState {
        val empty = ConversationState(groupId = scope.groupId, conversationId = conversationId, scope = scope)
        val view = value as? JSONObject ?: return empty
        val revision = view.optLong("revision")
        val json = view.optJSONObject("state") ?: return empty.copy(revision = revision)
        val history = json.optJSONObject("history")
        val rows = visible(json.optJSONArray("serverMessages") ?: JSONArray(), history?.optJSONArray("ranges"))
        val keys = rows.mapTo(HashSet()) { it.key }
        val timeline = ArrayList<TimelineEntry>(rows.size + 2)
        timeline += rows
        val pending = json.optJSONArray("pending") ?: JSONArray()
        val shown = pendingDisplays(json.optJSONArray("messages"))
        for (index in 0 until pending.length()) {
            val item = pending.optJSONObject(index)?.let { pending(it, shown) } ?: continue
            val key = requestKey(item.clientRequestId)
            if (key !in keys) timeline += TimelineEntry.Pending(key, item)
        }
        json.optJSONObject("assistantDraft")?.let { draft ->
            val reply = ReplyDraft(draft.optString("responseKey"), strings(draft.optJSONArray("sourceMessageIds")),
                draft.optString("draftId"), draft.optLongOrNull("revision"), draft.optString("text"),
                ended = draft.optString("status") == "completed", threadRootMessageId = draft.string("threadRootMessageId"))
            timeline += TimelineEntry.Draft(reply.key, reply)
        }
        val conversation = json.optJSONObject("conversation")
        val status = json.optString("status")
        val problem = when (json.string("errorKind")) {
            "network" -> ConversationProblem.NETWORK
            "unauthorized" -> ConversationProblem.UNAUTHORIZED
            "forbidden" -> ConversationProblem.FORBIDDEN
            "not-found" -> ConversationProblem.NOT_FOUND
            else -> ConversationProblem.SERVER.takeIf { status == "error" }
        }
        val loaded = rows.isNotEmpty() || status == "ready" || status == "error"
        return ConversationState(
            groupId = scope.groupId,
            conversationId = conversationId,
            title = conversation?.string("title"),
            status = conversation?.string("status"),
            timeline = timeline,
            participant = json.optJSONObject("participantStatus")?.let { said ->
                ParticipantStatus(said.optString("participantId"), said.optString("state"), said.string("status"),
                    said.string("issue"), said.string("workingProvider"), said.optLongOrNull("updatedAt"),
                    loopWake = said.optBoolean("loopWake"))
            },
            workerSessions = objects(json.optJSONArray("workerSessions")).mapNotNull { session ->
                val participantId = session.string("participantId") ?: return@mapNotNull null
                val slot = session.string("slot") ?: return@mapNotNull null
                val label = session.string("label") ?: return@mapNotNull null
                val issueDetail = session.optJSONObject("issueDetail")?.let { d ->
                    ParticipantIssueDetail(
                        source = d.string("source"),
                        profileId = d.string("profileId"),
                        profileName = d.string("profileName"),
                        resetAt = d.optLongOrNull("resetAt"),
                        credits = if (d.has("credits") && !d.isNull("credits")) d.optBoolean("credits") else null,
                        trigger = d.string("trigger"),
                    )
                }
                WorkerSession(
                    participantId = participantId,
                    actorId = session.string("actorId"),
                    slot = slot,
                    label = label,
                    model = session.string("model"),
                    runtime = session.string("runtime"),
                    isPrimary = session.optBoolean("isPrimary"),
                    subscribed = if (session.has("subscribed") && !session.isNull("subscribed")) session.optBoolean("subscribed") else null,
                    state = session.string("state") ?: "stopped",
                    status = session.optString("status"),
                    updatedAt = session.optLongOrNull("updatedAt"),
                    issue = session.string("issue"),
                    issueDetail = issueDetail,
                )
            }.take(6),
            activity = json.optJSONObject("activity")?.let { activity ->
                ReplyActivity(activity.optString("responseKey"), strings(activity.optJSONArray("sourceMessageIds")),
                    activity.optString("phase"), activity.optString("status"), activity.optString("summaryClass"),
                    activity.string("summary"), activity.string("toolName"))
            },
            connection = when (json.optString("connection")) {
                "connecting" -> Connection.CONNECTING
                "live" -> Connection.LIVE
                "reconnecting" -> Connection.RECONNECTING
                "paused" -> Connection.PAUSED
                else -> Connection.IDLE
            },
            problem = problem,
            // What the device kept shows before the server answered; an empty conversation is known once it did.
            cacheLoaded = loaded,
            draft = json.optString("draft").takeIf { conversation != null || loaded },
            hasOlder = history?.optBoolean("hasOlder") == true,
            loadingOlder = history?.optBoolean("loadingOlder") == true,
            reply = json.optJSONObject("reply")?.let { said ->
                ReplyState(said.optBoolean("coming"), said.optBoolean("thinking"), said.optBoolean("streaming"),
                    said.optBoolean("working"), said.optBoolean("failed"), said.optBoolean("timedOut"))
            } ?: ReplyState(),
            attachments = attachments(json.optJSONArray("draftAttachments")),
            questionAttachments = json.optJSONObject("questionAttachments")?.let { byQuestion ->
                byQuestion.keys().asSequence().associateWith { attachments(byQuestion.optJSONArray(it)) }.filterValues { it.isNotEmpty() }
            }.orEmpty(),
            codingSandbox = json.optJSONObject("taskRun")?.optJSONObject("place")?.let { place ->
                place.optString("kind") == "sandbox" && place.optJSONObject("repo") != null
            } == true,
            revision = revision,
            unreadThreadCount = json.optLongOrNull("unreadThreadCount")?.toInt(),
            threadsIndexed = if (json.has("threadsIndexed")) json.optBoolean("threadsIndexed") else null,
            appliedScope = json.string("appliedScope"),
            scope = scope,
        )
    }

    /**
     * The messages in the order the core gives them (by seq). Between two ranges of the history read sits one
     * [TimelineEntry.Gap], keyed by the newer range's start, which the core keeps fixed until the ranges meet.
     */
    private fun visible(messages: JSONArray, ranges: JSONArray?): List<TimelineEntry> {
        if (messages === messagesRead && ranges === rangesRead) return canonical
        messagesRead = messages
        rangesRead = ranges
        val next = IdentityHashMap<JSONObject, ChatMessage?>(messages.length())
        val gaps = (1 until (ranges?.length() ?: 0)).mapNotNull { ranges!!.optJSONArray(it)?.optLong(0) }.sorted().toMutableList()
        val keys = HashSet<String>()
        val out = ArrayList<TimelineEntry>(messages.length() + gaps.size)
        for (index in 0 until messages.length()) {
            val json = messages.optJSONObject(index) ?: continue
            val message = if (read.containsKey(json)) read[json] else message(json)
            next[json] = message
            message ?: continue
            // A gap sits before the first message of each range but the oldest.
            while (message.seq > 0 && gaps.isNotEmpty() && message.seq >= gaps.first()) out += TimelineEntry.Gap("gap:${gaps.removeAt(0)}")
            val preferred = message.clientRequestId?.let(::requestKey)
            val key = if (preferred != null && keys.add(preferred)) preferred else "m:${message.messageId}".also { keys += it }
            out += TimelineEntry.Message(key, message)
        }
        read = next
        canonical = out
        return out
    }

    /** Null for a message with nothing to show. */
    private fun message(json: JSONObject): ChatMessage? {
        val id = json.string("messageId") ?: return null
        val user = json.optString("role") == "user"
        val listed = json.optJSONArray("parts")
        val parts = ArrayList<MessagePart>()
        // A person's message as the core read it: its parts are their words, the quotes and files beside them.
        val display = json.optJSONObject("display")
        quoted(display)?.let { parts += MessagePart.Text(it) }
        if (listed == null) parts += MessagePart.Text(display?.optString("body")?.let(ModelMentionLinks::asWords) ?: json.optString("text"))
        else for (index in 0 until listed.length()) part(listed.optJSONObject(index) ?: continue)?.let(parts::add)
        trimEdges(parts)
        val files = files(display)
        parts.removeAll { it is MessagePart.Text && it.text.isEmpty() }
        val attachments = objects(json.optJSONArray("attachments")).mapIndexed(::attachment)
        val refs = objects(json.optJSONArray("refs")).mapNotNull { ref ->
            ConversationRef(ref.string("conversationId") ?: return@mapNotNull null, ref.string("kind"), ref.string("title"),
                ref.string("status"), ref.string("activityStatus"), ref.string("groupId"))
        }
        if (parts.isEmpty() && attachments.isEmpty() && refs.isEmpty() && files.isEmpty()) return null
        return ChatMessage(
            messageId = id, seq = json.optLongOrNull("seq") ?: 0, role = if (user) ChatRole.USER else ChatRole.ASSISTANT,
            actorType = json.string("actorType") ?: if (user) "user" else "agent", agentId = json.string("actorId"),
            clientRequestId = json.string("clientRequestId"), replyToMessageId = json.string("replyToMessageId"),
            threadRootMessageId = json.string("threadRootMessageId"),
            replyPreview = json.optJSONObject("replyPreview")?.let { preview ->
                val targetId = preview.string("messageId") ?: return@let null
                ReplyPreviewData(
                    messageId = targetId,
                    text = preview.optString("text"),
                    attachmentName = preview.string("attachmentName"),
                )
            },
            createdAt = json.optLongOrNull("createdAt"),
            parts = parts, attachments = attachments, refs = refs, workspaceFiles = files,
            brief = json.optBoolean("brief"),
            createdTaskIds = objects(json.optJSONArray("createdTasks")).mapNotNull { it.string("conversationId") },
            markdown = json.optJSONArray("markdown")?.toString(),
            platformSource = json.string("platformSource"),
            createdBy = json.string("createdBy").takeIf { user },
            actorRole = json.string("actorRole"),
            participantId = json.string("participantId"),
            messageType = json.string("messageType"),
            threadSummary = readThreadSummary(json.optJSONObject("threadSummary")),
        )
    }

    /** One message of a thread's page ([RouterThreads]), read the way this chat reads its own. */
    fun readMessage(json: JSONObject): ChatMessage? = if (read.containsKey(json)) read[json] else message(json)

    /** One send of a thread's page still on its way. */
    fun readPending(json: JSONObject): PendingMessage? = pending(json, emptyMap())

    private fun part(json: JSONObject): MessagePart? = when (json.optString("kind")) {
        "markdown" -> MessagePart.Text(json.optString("text"))
        "inline-task" -> json.optJSONObject("task")?.let { task ->
            val unavailable = task.optBoolean("unavailable")
            MessagePart.TaskChip(task.string("conversationId").takeIf { !unavailable }, task.string("title"),
                task.string("status"), task.string("activityStatus"), unavailable || task.string("conversationId") == null,
                task.string("groupId"))
        }
        "dynamic-ui" -> MessagePart.InteractiveSummary(json.string("summary"), json.string("uiRef"),
            json.optLongOrNull("version"), json.string("originTaskId"), json.optInt("attachmentIndex"),
            surf.comma.android.dynamicui.DynamicUiTarget.parse(json))
        "device-setup-offer" -> json.optJSONObject("offer")?.let(DeviceSetupOffer::parse)?.let(MessagePart::SetupOffer)
        "question" -> AgentQuestion.parse(json)?.let(MessagePart::Question)
        "mini-app" -> surf.comma.android.miniapps.MiniAppCardValue.parse(json)?.let(MessagePart::MiniApp)
        // A person's answer to a question card shows as their words alone.
        "question-answer" -> null
        else -> null
    }

    /**
     * Whitespace between inline elements is content; only the message's outer edges are trimmed. A question card is
     * drawn after the text, so the text before it ends the message.
     */
    private fun trimEdges(parts: MutableList<MessagePart>) {
        (parts.firstOrNull() as? MessagePart.Text)?.let { parts[0] = MessagePart.Text(it.text.trimStart()) }
        val last = parts.indexOfLast { it !is MessagePart.Question && it !is MessagePart.MiniApp }
        if (last >= 0 && parts[last] is MessagePart.Text) parts[last] = MessagePart.Text((parts[last] as MessagePart.Text).text.trimEnd())
    }

    private fun attachment(index: Int, json: JSONObject): MessageAttachment {
        val blob = json.optJSONObject("blobRef")?.let { ref ->
            BlobRef(ref.string("uuid") ?: return@let null, ref.string("hash") ?: return@let null, ref.optLongOrNull("size") ?: return@let null)
        }
        val served = json.optLongOrNull("attachmentIndex")?.toInt()
        return MessageAttachment(
            blockType = json.optString("blockType"), blockIndex = served ?: -(index + 1), fileName = json.string("fileName"),
            title = json.string("title"), mimeType = json.string("mimeType"), size = json.optLongOrNull("size"),
            workspacePath = json.string("workspacePath"), widthPx = json.optLongOrNull("width")?.toInt(),
            heightPx = json.optLongOrNull("height")?.toInt(), blobRef = blob, agentId = json.string("agentId")?.takeIf { blob != null },
            // One the core reads by its place (a Task a station hosts) names no blob: its download is checked by nothing more.
            downloadable = served != null,
        )
    }

    /** The core's reading of each message still being sent, by its request id: they close the `messages` list. */
    private fun pendingDisplays(messages: JSONArray?): Map<String, JSONObject> {
        val out = HashMap<String, JSONObject>()
        if (messages == null) return out
        for (index in messages.length() - 1 downTo 0) {
            val message = messages.optJSONObject(index) ?: continue
            if (message.optString("source") != "pending") break
            val id = message.string("clientRequestId") ?: continue
            message.optJSONObject("display")?.let { out[id] = it }
        }
        return out
    }

    /**
     * The passages a message quotes, then the texts it attaches (a Routine item, headed by its app's name), as Markdown
     * quotes ahead of its words.
     */
    private fun quoted(display: JSONObject?): String? {
        val attached = objects(display?.optJSONArray("texts")).mapNotNull { text ->
            val body = text.opt("text") as? String ?: return@mapNotNull null
            text.string("source")?.let { "**$it**\n\n$body" } ?: body
        }
        return (strings(display?.optJSONArray("quotes")) + attached).takeIf { it.isNotEmpty() }?.joinToString("\n\n") { quote ->
            quote.lines().joinToString("\n") { if (it.isEmpty()) ">" else "> $it" }
        }
    }

    private fun files(display: JSONObject?): List<WorkspaceFile> = objects(display?.optJSONArray("files")).mapNotNull {
        WorkspaceFile(it.string("name") ?: return@mapNotNull null, it.string("path") ?: return@mapNotNull null)
    }

    private fun pending(json: JSONObject, shown: Map<String, JSONObject>): PendingMessage? {
        val id = json.string("clientRequestId") ?: return null
        val display = shown[id]
        // A model the person named shows as `@name`, as it will once sent.
        val words = ModelMentionLinks.asWords(display?.let { d -> d.string("command")?.let { "/$it" } ?: d.optString("body") } ?: json.optString("text"))
        val text = listOfNotNull(quoted(display), words.trimEnd().takeIf { it.isNotEmpty() }).joinToString("\n\n")
        return PendingMessage(
            clientRequestId = id, text = text, workspaceFiles = files(display),
            replyToMessageId = json.string("replyToMessageId"), createdAt = json.optLong("createdAt"),
            status = if (json.optString("status") == "failed") PendingStatus.FAILED else PendingStatus.SENDING,
            error = json.string("error"), billing = json.string("failureAction") == "billing",
        )
    }

    private fun attachments(array: JSONArray?): List<DraftAttachment> = objects(array).mapNotNull { json ->
        DraftAttachment(json.string("id") ?: return@mapNotNull null, json.optString("name"), json.optLong("size"),
            when (json.optString("status")) {
                "uploaded" -> DraftAttachmentStatus.UPLOADED
                "failed" -> DraftAttachmentStatus.FAILED
                else -> DraftAttachmentStatus.UPLOADING
            }, json.string("path"), attachmentFailure(json), json.optBoolean("isImage"))
    }

    private fun attachmentFailure(row: JSONObject): AttachmentFailure? {
        val failure = row.optJSONObject("error") ?: return row.string("error")?.let { AttachmentFailure.Picker(it) }
        return AttachmentFailure.Core(failure.string("code") ?: return null, failure.optLongOrNull("limit"))
    }

    private fun objects(array: JSONArray?): List<JSONObject> =
        if (array == null) emptyList() else (0 until array.length()).mapNotNull(array::optJSONObject)

    private fun strings(array: JSONArray?): List<String> =
        if (array == null) emptyList() else (0 until array.length()).mapNotNull { array.opt(it) as? String }
}

/** The timeline key of the turn a request opens, pending or confirmed. */
internal fun requestKey(clientRequestId: String) = "r:$clientRequestId"

/** A non-blank string value; JSON null, numbers and blanks are absent. */
internal fun JSONObject.string(key: String): String? = (opt(key) as? String)?.takeIf { it.isNotBlank() }
internal fun JSONObject.optLongOrNull(key: String): Long? = when (val value = opt(key)) {
    is Int -> value.toLong()
    is Long -> value
    is Number -> value.toDouble().takeIf { it % 1.0 == 0.0 && it in -9.0e15..9.0e15 }?.toLong()
    else -> null
}

/**
 * The Router Chat's device setting for its thread replies: whether they show in the main chat [now], and its
 * [changes]. The view reads it in its own scope, so nothing outlives the view.
 */
class ThreadRepliesSetting(val now: () -> Boolean, val changes: Flow<Boolean>)
