package surf.comma.android.chat.live

import surf.comma.android.chat.model.ChatAttachment
import surf.comma.android.media.*
import surf.comma.android.conversation.WorkspaceFile
import surf.comma.android.conversation.MessageAttachment
import surf.comma.android.chat.model.ChatMessage
import surf.comma.android.chat.model.ChatRole
import surf.comma.android.chat.model.SPEAKER_NOTICE
import surf.comma.android.chat.model.SPEAKER_PERSON
import surf.comma.android.chat.model.SPEAKER_ROUTER
import surf.comma.android.chat.model.SPEAKER_WORKER
import surf.comma.android.chat.model.MessageStatus
import surf.comma.android.chat.model.TimelineBlockKinds
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.chat.render.MarkdownText
import surf.comma.android.chat.render.MarkdownTree
import surf.comma.android.chat.render.MessageContent
import surf.comma.android.conversation.AgentRequest
import surf.comma.android.conversation.AgentRequestStatus
import surf.comma.android.conversation.Connection
import surf.comma.android.conversation.ChatMessage as LiveMessage
import surf.comma.android.conversation.ConversationState
import surf.comma.android.conversation.MessagePart
import surf.comma.android.conversation.PendingMessage
import surf.comma.android.conversation.PendingStatus
import surf.comma.android.conversation.TimelineEntry
import surf.comma.android.tasks.ui.KnownTasks

/** Row kinds the live chat adds to the timeline. Payloads are plain delimited fields. */
object LiveRowKinds {
    const val TASK_REF = "task.ref"
    /** Compact bordered list view card for messages outputting more than two Tasks (3+). */
    const val TASK_LIST = "task.list"
    const val ATTACHMENT = "attachment"
    /** A message's generated UI: its summary, opened by a tap. The payload is its [surf.comma.android.dynamicui.DynamicUiTarget]'s JSON, if any. */
    const val INTERACTIVE_SUMMARY = "ui.summary"

    /**
     * A finished voice call, on the user's side: the row's text is what it says ("2:13 · Call
     * ended"). Kept on this device only; see [surf.comma.android.voice.ui.CallLogStore].
     */
    const val CALL_LOG = "call.log"

    /**
     * An Agent's question, after the message that asks it: an open card, or the receipt it closes into. The payload
     * is a [QuestionCardPayload]: the question and the images its other answer holds.
     */
    const val QUESTION = "question"

    /**
     * An Agent's request to the person (connect an account): an open card, or the receipt it closes into. It sits
     * after the Agent's reply to the message its turn served. The payload is the [AgentRequest]'s JSON.
     */
    const val AGENT_REQUEST = "agent.request"

    /** A Mini App Version's launch card, after the message that names it. The payload is the card's JSON. */
    const val MINI_APP = "mini.app"

    /** Dedicated building placeholder under a Router Chat Task card while a Comma App's first version is building. */
    const val MINI_APP_BUILDING = "mini.app.building"
    const val IMAGE_GENERATING = "image.generating"

    /**
     * Under a Router Chat root whose replies fold out of the main chat: the thread's bar, which opens the thread. The
     * payload is a [ThreadBarPayload].
     */
    const val THREAD_REPLIES = "thread.replies"

    /** On a thread's own page, between its root and its replies: a hairline with the reply count. Payload: the count. */
    const val THREAD_DIVIDER = "thread.divider"

    private const val SEPARATOR = '\u001F'

    /** [suffix] is punctuation that followed the reference in the text and stays on its line. */
    class TaskRef(val conversationId: String?, val title: String?, val status: String?, val unavailable: Boolean,
                  val suffix: String = "")
    class Attachment(val image: Boolean, val name: String, val widthPx: Int?, val heightPx: Int?)

    fun encode(task: TaskRef) = listOf(task.conversationId.orEmpty(), task.title.orEmpty(), task.status.orEmpty(),
        if (task.unavailable) "1" else "0", task.suffix).joinToString(SEPARATOR.toString())

    fun decodeTask(payload: String?): TaskRef {
        val fields = payload.orEmpty().split(SEPARATOR)
        return TaskRef(fields.getOrNull(0)?.ifEmpty { null }, fields.getOrNull(1)?.ifEmpty { null },
            fields.getOrNull(2)?.ifEmpty { null }, fields.getOrNull(3) == "1", fields.getOrNull(4).orEmpty())
    }

    fun encodeTaskList(tasks: List<TaskRef>): String {
        val array = JSONArray()
        for (task in tasks) {
            array.put(
                JSONObject()
                    .put("id", task.conversationId.orEmpty())
                    .put("title", task.title.orEmpty())
                    .put("status", task.status.orEmpty())
                    .put("unavailable", task.unavailable)
            )
        }
        return array.toString()
    }

    fun decodeTaskList(payload: String?): List<TaskRef> {
        if (payload.isNullOrBlank()) return emptyList()
        val array = runCatching { JSONArray(payload) }.getOrNull() ?: return emptyList()
        val out = ArrayList<TaskRef>(array.length())
        for (index in 0 until array.length()) {
            val obj = array.optJSONObject(index) ?: continue
            out += TaskRef(
                conversationId = obj.optString("id").ifEmpty { null },
                title = obj.optString("title").ifEmpty { null },
                status = obj.optString("status").ifEmpty { null },
                unavailable = obj.optBoolean("unavailable"),
            )
        }
        return out
    }

    fun encode(attachment: Attachment) = listOf(if (attachment.image) "image" else "file", attachment.name,
        attachment.widthPx?.toString().orEmpty(), attachment.heightPx?.toString().orEmpty()).joinToString(SEPARATOR.toString())

    fun decodeAttachment(payload: String?): Attachment {
        val fields = payload.orEmpty().split(SEPARATOR)
        return Attachment(fields.getOrNull(0) == "image", fields.getOrNull(1).orEmpty(),
            fields.getOrNull(2)?.toIntOrNull()?.takeIf { it > 0 }, fields.getOrNull(3)?.toIntOrNull()?.takeIf { it > 0 })
    }
}

/** Another person as People knows them: their name, and where their avatar is read (a `files.read` source, as JSON). */
data class WriterFace(val name: String, val avatar: String? = null)

/**
 * Who wrote a person's message in a Task together. [selfId] is the account's user id; a message by anyone else is
 * another person's, shown by [face] (null while unknown: [LiveLabels.someone], initials only). The Router's chat calls
 * its one user `current`, which is the account.
 */
class MessageWriters(
    val selfId: String? = null,
    /** The conversation is a Task: its left-side rows show who says them, beside an avatar gutter. */
    val task: Boolean = false,
    val face: (String) -> WriterFace? = { null },
) {
    /** The user id of the other person who wrote [message], or null for the account's own and for an Agent's. */
    fun other(message: LiveMessage): String? {
        if (message.role != surf.comma.android.conversation.ChatRole.USER) return null
        val writer = message.createdBy ?: return null
        val self = selfId ?: return null
        return writer.takeIf { it != self && it != CURRENT_USER }
    }

    private companion object {
        const val CURRENT_USER = "current"
    }
}

/** Display strings the mapping needs; the defaults are only for tests. */
data class LiveLabels(
    val meetingWaiting: String = "Meeting detected. Waiting for recording.",
    val meetingSaved: String = "Meeting recording saved.",
    val meetingOff: String = "Meeting audio saved. Smart summary is off.",
    val meetingFailed: String = "Could not import the meeting recording from the desktop device after retries. Keep Comma open on the recording device, or upload the audio file directly to this task.",
    val replyErrorTitle: String = "回复出错了",
    val replyErrorDetail: String = "请稍后再试。",
    val interactiveUnavailable: String = "交互内容暂不可用",
    val file: String = "文件",
    /** Another person in a Task together whose name is not known. */
    val someone: String = "Someone",
    /** A task in running text whose title is not known yet. */
    val task: String = "任务",
    /** A task in running text that cannot be opened. */
    val taskUnavailable: String = "任务不可用",
    val historyGap: String = "正在加载错过的消息…",
    /** Quoted reply preview when the target message has only attachments and no text. */
    val replyAttachment: String = "附件",
    /** Quoted reply preview when the target message is not yet in the loaded history window. */
    val replyLoadEarlier: String = "加载更早的消息",
)

/**
 * The list rows for one conversation state. [retryTargets] maps a failed send's row id to the
 * client request id the data layer retries with; [entryRows] maps a timeline entry's key to the
 * id of its first row.
 */
class LiveTimeline(
    val rows: List<ChatMessage>,
    val retryTargets: Map<Long, String>,
    val entryRows: Map<String, Long> = emptyMap(),
    /** The timeline entry each message row came from; see [entryText]. */
    val rowEntries: Map<Long, String> = emptyMap(),
    /** Canonical message id to its timeline entry key, so reply previews find sends keyed by `r:<requestId>`. */
    val messageEntries: Map<String, String> = emptyMap(),
)

/**
 * Maps the data layer's timeline to list rows, off the main thread.
 *
 * Row ids hash stable keys: a user message and the pending send it came from share the
 * `r:<client request id>` key, so the row keeps its id (and its view) when the send is confirmed.
 * A message whose content mixes text with task references or attachments becomes several
 * consecutive rows, each keyed by the message key and the part it shows.
 *
 * A reply is shown one whole message at a time: each canonical message appears complete as soon
 * as it arrives. The streamed draft is still received, reconnected and deduplicated by the data
 * layer, but its text is never shown or copied; while it streams, the typing bubble stands in for
 * it. A draft the server ended (cancelled) waits for its canonical message, if any, and on its
 * own shows nothing. Messages from the system are status lines, never agent bubbles.
 *
 * The typing bubble shows while the agent works on a message, a send waits for its reply or a
 * draft streams; not while the conversation is cut off (the connection notice says so instead),
 * and never next to a reply error.
 */
fun mapConversation(
    state: ConversationState,
    labels: LiveLabels = LiveLabels(),
    /** What this device knows of the question cards' images beyond the core's rows: previews and images being made ready. */
    questionImages: QuestionImagesShown = QuestionImagesShown(),
    /** The Agent's requests in this conversation (the core's `agentRequests`), for their cards. */
    requests: List<AgentRequest> = emptyList(),
    /** What the page's task directory knows: the titles of tasks in running text, and IDs that are not tasks. */
    tasks: KnownTasks = KnownTasks(),
    /** Who wrote each person's message, so another person's sits on the left under their name. */
    writers: MessageWriters = MessageWriters(),
    /** How the Router Chat shows its threads; null for every other conversation, which never folds. */
    threads: ThreadPresentation? = null,
    resolveMedia: (ChatAttachment) -> ChatAttachment = { it },
): LiveTimeline {
    val builder = RowBuilder(state.groupId?.takeIf(String::isNotBlank), state.conversationId.orEmpty(), tasks, resolveMedia, writers, state.workerSessions) { question ->
        QuestionCardPayload.of(question, state.questionAttachments[question.messageId].orEmpty(), questionImages)
    }
    // The core folded the thread replies out of this window: each root with replies shows its thread's bar instead.
    val folded = threads != null && state.appliedScope == ThreadPresentation.SCOPE_MAIN
    val placed = placeRequests(state.timeline, if (folded) mainChatRequests(state.timeline, requests) else requests)
    val replyPreviews = resolveReplyPreviews(state.timeline, tasks, labels, userReplies = threads != null && !folded,
        threadAnchors = threads != null)
    val streamingInto = state.timeline.firstNotNullOfOrNull { entry ->
        (entry as? TimelineEntry.Draft)?.draft?.takeIf { !it.ended }?.threadRootMessageId
    }
    // A reply streaming into any folded thread, its root in this window or scrolled out of it, is no reply here.
    val threadReplying = folded && streamingInto != null
    for (entry in state.timeline) {
        when (entry) {
            is TimelineEntry.Message -> {
                builder.message(entry.key, entry.message, labels, replyPreviews[entry.key])
                placed.byEntry[entry.key]?.let(builder::requests)
                if (folded) {
                    val streaming = streamingInto == entry.message.messageId
                    ThreadBarPayload.of(entry.message, streaming, threads!!)?.let { builder.threadBar(entry.key, entry.message, it) }
                }
            }
            is TimelineEntry.Pending -> builder.pending(entry.key, entry.pending, labels)
            is TimelineEntry.Gap -> builder.gap(entry.key, labels.historyGap)
            // Never a row: the text is incomplete until its canonical message replaces it.
            is TimelineEntry.Draft -> Unit
        }
    }
    builder.requests(placed.waiting)
    val reply = state.reply
    when {
        reply.failed -> builder.replyError(labels.replyErrorTitle,
            state.participant?.issue?.let(::shortIssue) ?: labels.replyErrorDetail)
        isCutOff(state) -> Unit
        // A reply streaming into a folded thread shows on that thread's bar, not at the foot of the main chat.
        threadReplying -> Unit
        // Waiting for a reply is shown as the typing bubble alone; the status text is not used.
        reply.pending -> builder.typing()
    }
    if (!writers.task && !reply.failed && !isCutOff(state) && !threadReplying) {
        val imageGenTaskId = activeImageGeneratingTaskId(
            timeline = state.timeline,
            tasks = tasks,
            replyPending = reply.pending || state.participant?.state == "active",
        )
        if (imageGenTaskId != null) {
            builder.imageGenerating(imageGenTaskId)
        }
    }
    markSpeakerRuns(builder.rows)
    return LiveTimeline(builder.rows, builder.retryTargets, builder.entryRows, builder.rowEntries, builder.messageEntries)
}

/**
 * One speaker's consecutive rows are one run, as desktop and iOS group them: another person's name (or a worker
 * session's label in a multi-session Task) goes over the run's first row, and the speaker's avatar beside its last.
 * Rows carrying distinct non-empty [ChatMessage.participantId] values never merge into one run.
 */
internal fun sameRunSpeaker(a: ChatMessage?, b: ChatMessage?): Boolean {
    if (a == null || b == null) return false
    val speaker = a.speaker ?: return false
    if (speaker != b.speaker) return false
    val aPid = a.participantId?.takeIf { it.isNotEmpty() }
    val bPid = b.participantId?.takeIf { it.isNotEmpty() }
    if (aPid != null && bPid != null && aPid != bPid) return false
    return true
}

internal fun markSpeakerRuns(rows: MutableList<ChatMessage>) {
    for (index in rows.indices) {
        val row = rows[index]
        val speaker = row.speaker
        val first = speaker != null && !sameRunSpeaker(rows.getOrNull(index - 1), row)
        val last = speaker != null && speaker != SPEAKER_NOTICE && !sameRunSpeaker(row, rows.getOrNull(index + 1))
        val label = first && (row.otherWriterId != null || row.otherWriterName != null)
        if (label != row.writerLabel || last != row.speakerAvatar) rows[index] = row.copy(writerLabel = label, speakerAvatar = last)
    }
}

/**
 * The requests a folded Router Chat shows: a request asked for in a thread (its message is a folded reply, or the root
 * of a thread with replies or with its first reply streaming in) belongs to the thread's page, not under the next main
 * message nor on the newest turn.
 */
internal fun mainChatRequests(timeline: List<TimelineEntry>, requests: List<AgentRequest>): List<AgentRequest> {
    if (requests.isEmpty()) return requests
    val main = HashSet<String>()
    val roots = HashSet<String>()
    for (entry in timeline) {
        when (entry) {
            is TimelineEntry.Message -> {
                main += entry.message.messageId
                if ((entry.message.threadSummary?.replyCount ?: 0) > 0) roots += entry.message.messageId
            }
            is TimelineEntry.Draft -> entry.draft.takeIf { !it.ended }?.threadRootMessageId?.let { roots += it }
            else -> Unit
        }
    }
    return requests.filter { request ->
        val source = request.sourceMessageId ?: return@filter true
        source in main && source !in roots
    }
}

/** Where the request cards go: after the entry of the reply that owns each, or on the newest turn. */
internal class PlacedRequests(val byEntry: Map<String, List<AgentRequest>>, val waiting: List<AgentRequest>)

/**
 * Places each request after the reply that owns its card: the Agent's first message after the person's message the
 * request's turn served. A pending request whose reply has not come (the Agent waits on it) goes on the newest turn.
 * A finished one with no reply among the messages shown (its turn is not loaded) shows nowhere: its receipt belongs
 * to that turn. Oldest request first within a reply.
 */
internal fun placeRequests(timeline: List<TimelineEntry>, requests: List<AgentRequest>): PlacedRequests {
    if (requests.isEmpty()) return PlacedRequests(emptyMap(), emptyList())
    val messages = timeline.filterIsInstance<TimelineEntry.Message>()
    val index = HashMap<String, Int>()
    messages.forEachIndexed { at, entry -> index[entry.message.messageId] = at }
    fun replyAfter(source: String?): String? {
        val start = source?.let(index::get) ?: return null
        for (at in start + 1 until messages.size) {
            val message = messages[at].message
            if (message.role != surf.comma.android.conversation.ChatRole.USER && message.actorType != SYSTEM_ACTOR)
                return messages[at].key
        }
        return null
    }
    val byEntry = LinkedHashMap<String, MutableList<AgentRequest>>()
    val waiting = ArrayList<AgentRequest>()
    for (request in requests.sortedBy { it.createdAt ?: 0L }) {
        val anchor = replyAfter(request.sourceMessageId)
        when {
            anchor != null -> byEntry.getOrPut(anchor) { ArrayList() } += request
            request.status == AgentRequestStatus.PENDING -> waiting += request
        }
    }
    return PlacedRequests(byEntry, waiting)
}

private class RowBuilder(
    private val groupId: String?,
    private val conversationId: String,
    private val tasks: KnownTasks,
    private val resolveMedia: (ChatAttachment) -> ChatAttachment,
    private val writers: MessageWriters,
    private val workerSessions: List<surf.comma.android.conversation.WorkerSession>,
    private val questionPayload: (surf.comma.android.conversation.AgentQuestion) -> QuestionCardPayload,
) {
    val rows = ArrayList<ChatMessage>()
    val retryTargets = HashMap<Long, String>()
    val entryRows = HashMap<String, Long>()
    val rowEntries = HashMap<Long, String>()
    val messageEntries = HashMap<String, String>()
    private var turn = ""
    /** The chat platform of the person's message whose rows are being added; null for every other row. */
    private var platform: String? = null
    /** The other person whose message's rows are being added, by id and face; null for every other row. */
    private var writerId: String? = null
    private var writerFace: WriterFace? = null
    /** The Agent whose message's rows are being added ([SPEAKER_ROUTER] or [SPEAKER_WORKER]); null otherwise. */
    private var agentSpeaker: String? = null
    /** The Participant row that authored the current message, if present. */
    private var messageParticipantId: String? = null
    /** Task conversation IDs already announced earlier in this chat. */
    private val seenTaskIds = HashSet<String>()

    fun message(key: String, message: LiveMessage, labels: LiveLabels, replyPreview: ReplyPreviewRef? = null) {
        val start = rows.size
        messageEntries[message.messageId] = key
        messageRows(key, message.forDisplay(labels, bubble = true), labels)
        if (rows.size > start) {
            entryRows[key] = rows[start].id
            if (replyPreview != null && rows[start].cardKind == null) {
                rows[start] = rows[start].copy(
                    replyPreviewText = replyPreview.text,
                    replyPreviewTargetKey = replyPreview.targetKey,
                    replyPreviewTargetMessageId = replyPreview.targetMessageId,
                )
            }
        }
        for (index in start until rows.size) rowEntries[rows[index].id] = key
    }

    private fun messageRows(key: String, message: LiveMessage, labels: LiveLabels) {
        val user = message.role == surf.comma.android.conversation.ChatRole.USER
        val other = writers.other(message)
        // Another person's message starts no turn of the account's: the next reply still answers the account's own.
        if (user && other == null) turn = key
        platform = message.platformSource.takeIf { user }
        writerId = other
        agentSpeaker = if (user || message.actorType == SYSTEM_ACTOR) null
            else if (message.actorRole == "router") SPEAKER_ROUTER else SPEAKER_WORKER
        messageParticipantId = message.participantId?.takeIf { it.isNotEmpty() }
        val sessionLabel = if (other == null && agentSpeaker == SPEAKER_WORKER && workerSessions.size > 1 && messageParticipantId != null) {
            workerSessions.firstOrNull { it.participantId == messageParticipantId }?.let { session ->
                val trimmed = session.label.trim()
                val showSlot = !trimmed.equals(session.slot, ignoreCase = true) && !trimmed.equals("@${session.slot}", ignoreCase = true)
                if (showSlot) "$trimmed @${session.slot}" else trimmed
            }
        } else null
        writerFace = other?.let { id ->
            val known = writers.face(id)
            WriterFace(known?.name?.takeIf(String::isNotBlank) ?: labels.someone, known?.avatar)
        } ?: sessionLabel?.let { WriterFace(it, null) }
        try {
            messageParts(key, message, labels, user && other == null)
        } finally {
            platform = null
            writerId = null
            writerFace = null
            agentSpeaker = null
            messageParticipantId = null
        }
    }

    private class TaskPresentation(
        val taskList: List<LiveRowKinds.TaskRef>?,
        val extraInlineCards: List<LiveRowKinds.TaskRef>,
        val stripIds: Set<String>?,
        val suppressStandaloneIds: Set<String>?,
    )

    private fun messageParts(key: String, message: LiveMessage, labels: LiveLabels, user: Boolean) {
        val role = when {
            user -> ChatRole.USER
            message.actorType == SYSTEM_ACTOR -> ChatRole.SYSTEM
            else -> ChatRole.AGENT
        }
        val createdAt = message.createdAt ?: 0L
        // An agent's message as the core parsed it: its runs of text, and the parts between them.
        val rawTree = message.markdown?.let(::JSONArray) ?: partsTree(message.parts)
        val presentation = computeTaskPresentation(message, rawTree)
        val effectiveTree = if (presentation.stripIds != null) {
            stripRedundantInlineTaskLists(rawTree, message.parts, presentation.stripIds)
        } else {
            rawTree
        }
        treeRows(key, message, effectiveTree, role, createdAt, labels, suppressStandaloneTaskIds = presentation.suppressStandaloneIds)
        mediaAndRefRows(key, message, role, createdAt, labels, presentation.taskList, presentation.extraInlineCards)
        miniAppRows(key, message, role, createdAt)
        questionRows(key, message, role, createdAt)
    }

    /**
     * Computes how an announcing message's Tasks present below the text:
     * - 3+ Tasks collapse into a single compact list card (`taskList`).
     * - 1–2 Tasks stay individual cards (including historical 1–2 item bare inline Task lists,
     *   promoted via `extraInlineCards` and stripped from the markdown body so listing existing
     *   Tasks never repeats inline).
     * - Ordinary user messages (including another member's messages in a collaborative Task) never
     *   announce Tasks; Quick Chat user messages (`messageType == "quick_chat"`) do.
     */
    private fun computeTaskPresentation(message: LiveMessage, rawTree: JSONArray): TaskPresentation {
        if (!announcesTasks(message)) {
            return TaskPresentation(null, emptyList(), null, null)
        }
        val blockTasks = ArrayList<LiveRowKinds.TaskRef>()
        val blockIds = HashSet<String>()
        for (ref in message.refs) {
            if (ref.kind != "agent_task" || ref.conversationId.isBlank()) continue
            if (blockIds.add(ref.conversationId)) {
                blockTasks += LiveRowKinds.TaskRef(ref.conversationId, ref.title, ref.status, unavailable = false)
            }
        }
        val inlineTasks = ArrayList<LiveRowKinds.TaskRef>()
        val inlineIds = HashSet<String>()
        for (part in message.parts) {
            if (part !is MessagePart.TaskChip || part.unavailable) continue
            val id = part.conversationId ?: continue
            if (id.isNotBlank() && inlineIds.add(id)) {
                inlineTasks += LiveRowKinds.TaskRef(id, part.title, part.status, unavailable = false)
            }
        }

        val listedInlineIds = pureListedInlineTaskIds(rawTree, message.parts)
        val presented = ArrayList<LiveRowKinds.TaskRef>(blockTasks)
        val presentedIds = HashSet<String>(blockIds)
        val includeAllInline = inlineTasks.size >= TASK_LIST_THRESHOLD
        for (task in inlineTasks) {
            val id = task.conversationId ?: continue
            if ((includeAllInline || id in listedInlineIds || !seenTaskIds.contains(id)) && presentedIds.add(id)) {
                presented += task
            }
        }
        seenTaskIds.addAll(blockIds)
        seenTaskIds.addAll(inlineIds)

        if (presented.size >= TASK_LIST_THRESHOLD) {
            return TaskPresentation(
                taskList = presented,
                extraInlineCards = emptyList(),
                stripIds = presentedIds,
                suppressStandaloneIds = presentedIds,
            )
        }
        val extraInlineCards = inlineTasks.filter { task ->
            val id = task.conversationId
            id != null && id in listedInlineIds && id !in blockIds
        }
        val cardIds = HashSet<String>(blockIds)
        extraInlineCards.mapNotNullTo(cardIds) { it.conversationId }
        val nonEmptyCardIds = cardIds.takeIf { it.isNotEmpty() }
        return TaskPresentation(
            taskList = null,
            extraInlineCards = extraInlineCards,
            stripIds = nonEmptyCardIds,
            suppressStandaloneIds = nonEmptyCardIds,
        )
    }

    /** Request cards, each a row of its own in the current turn. */
    fun requests(requests: List<AgentRequest>) {
        for (request in requests)
            add("request:${request.id}", ChatRole.AGENT, request.reason, request.createdAt ?: 0L, LiveRowKinds.AGENT_REQUEST,
                request.json().toString())
    }

    /** The Mini App Versions a message names, each a launch card after its text, files and task cards. */
    private fun miniAppRows(key: String, message: LiveMessage, role: ChatRole, createdAt: Long) {
        message.parts.forEachIndexed { index, part ->
            if (part is MessagePart.MiniApp)
                add("$key#m$index", role, part.app.name, createdAt, LiveRowKinds.MINI_APP, part.app.json().toString())
        }
    }

    /** The questions a message asks, each a card of its own after its text, files and task cards. */
    private fun questionRows(key: String, message: LiveMessage, role: ChatRole, createdAt: Long) {
        message.parts.forEach { part ->
            if (part is MessagePart.Question)
                add("$key#q${part.question.messageId}", role, part.question.prompt, createdAt, LiveRowKinds.QUESTION,
                    questionPayload(part.question).encode())
        }
    }

    private fun treeRows(
        key: String, message: LiveMessage, tree: JSONArray, role: ChatRole, createdAt: Long, labels: LiveLabels,
        suppressStandaloneTaskIds: Set<String>? = null,
    ) {
        val parts = message.parts
        // A part deeper in the text than a paragraph of its own (interactive content in a list item) is read as its words.
        fun words(element: String): String? = MarkdownTree.partIndex(element)?.let(parts::getOrNull)?.let { part ->
            when (part) {
                is MessagePart.InteractiveSummary -> part.summary ?: labels.interactiveUnavailable
                else -> null
            }
        }
        // Punctuation right after a task chip belongs to the chip's line, not the next row.
        var chipAwaitingText = -1
        MarkdownTree.pieces(inlineTasks(tree, parts, labels, tasks)).forEachIndexed { index, piece ->
            when (piece) {
                is MarkdownTree.Piece.Tree -> {
                    var nodes = MarkdownTree.withElements(piece.nodes, ::words)
                    if (chipAwaitingText >= 0) {
                        val (suffix, rest) = MarkdownTree.leadingPunctuation(nodes, ::attachedPunctuationLength)
                        if (suffix.isNotEmpty()) attachSuffix(chipAwaitingText, suffix)
                        nodes = rest
                        chipAwaitingText = -1
                    }
                    val shown = MarkdownTree.blocks(nodes)
                    if (shown.isNotEmpty())
                        add("$key#${if (index == 0) "p0" else "t$index"}", role, MarkdownTree.plainText(shown),
                            createdAt, markdown = nodes.toString())
                }
                is MarkdownTree.Piece.Element -> {
                    chipAwaitingText = -1
                    val at = MarkdownTree.partIndex(piece.key) ?: return@forEachIndexed
                    when (val part = parts.getOrNull(at)) {
                        is MessagePart.TaskChip -> {
                            if (suppressStandaloneTaskIds != null && part.conversationId in suppressStandaloneTaskIds) {
                                return@forEachIndexed
                            }
                            add("$key#p$at", role, "", createdAt, LiveRowKinds.TASK_REF, LiveRowKinds.encode(
                                LiveRowKinds.TaskRef(part.conversationId, part.title, part.status, part.unavailable)))
                            chipAwaitingText = rows.lastIndex
                        }
                        is MessagePart.InteractiveSummary -> add("$key#p$at", role,
                            part.summary ?: labels.interactiveUnavailable, createdAt, LiveRowKinds.INTERACTIVE_SUMMARY,
                            part.target?.json()?.toString())
                        is MessagePart.SetupOffer -> add("$key#p$at", role, "", createdAt,
                            surf.comma.android.settings.devices.DeviceSetupOffer.TYPE, part.offer.json().toString())
                        else -> Unit
                    }
                }
            }
        }
    }

    private fun mediaAndRefRows(
        key: String, message: LiveMessage, role: ChatRole, createdAt: Long, labels: LiveLabels,
        taskList: List<LiveRowKinds.TaskRef>?,
        extraInlineCards: List<LiveRowKinds.TaskRef>,
    ) {
        val attachments = message.attachments.mapIndexed { index, attachment ->
            "$key#a${attachment.blockIndex.takeIf { it >= 0 } ?: "n$index"}" to attachment.toChatAttachment(conversationId, message.messageId, labels.file, groupId)
        } + workspaceAttachments(key, message.workspaceFiles)
        mediaRows(attachments, role, createdAt)
        if (taskList != null) {
            add("$key#tl", role, "", createdAt, LiveRowKinds.TASK_LIST, LiveRowKinds.encodeTaskList(taskList))
            message.refs.forEachIndexed { index, ref ->
                if (ref.kind == "agent_task") return@forEachIndexed
                add("$key#r$index", role, "", createdAt, LiveRowKinds.TASK_REF, LiveRowKinds.encode(
                    LiveRowKinds.TaskRef(ref.conversationId, ref.title, ref.status, unavailable = false)))
            }
        } else {
            val existingMiniAppIds = HashSet<String>()
            for (part in message.parts) {
                if (part is MessagePart.MiniApp) existingMiniAppIds.add(part.app.appId)
            }
            message.refs.forEachIndexed { index, ref ->
                add("$key#r$index", role, "", createdAt, LiveRowKinds.TASK_REF, LiveRowKinds.encode(
                    LiveRowKinds.TaskRef(ref.conversationId, ref.title, ref.status, unavailable = false)))
                taskMiniAppRow("$key#rm$index", ref.conversationId, role, createdAt, existingMiniAppIds)
            }
            extraInlineCards.forEachIndexed { index, task ->
                add("$key#ri$index", role, "", createdAt, LiveRowKinds.TASK_REF, LiveRowKinds.encode(task))
                task.conversationId?.let {
                    taskMiniAppRow("$key#rim$index", it, role, createdAt, existingMiniAppIds)
                }
            }
        }
    }

    private fun taskMiniAppRow(
        rowKey: String,
        conversationId: String,
        role: ChatRole,
        createdAt: Long,
        existingMiniAppIds: MutableSet<String>,
    ) {
        val summary = tasks.summary(conversationId) ?: return
        val miniApp = summary.miniApp
        if (miniApp != null) {
            if (!existingMiniAppIds.add(miniApp.appId)) return
            if (miniApp.latestVersion > 0) {
                val card = surf.comma.android.miniapps.MiniAppCardValue(
                    appId = miniApp.appId,
                    version = miniApp.latestVersion,
                    name = miniApp.name,
                    summary = "",
                    conversationId = conversationId,
                )
                add(rowKey, role, card.name, createdAt, LiveRowKinds.MINI_APP, card.json().toString())
            } else if (summary.bucket == surf.comma.android.tasks.TaskStatusBucket.IN_PROGRESS) {
                val payload = JSONObject()
                    .put("appId", miniApp.appId)
                    .put("taskId", conversationId)
                    .put("name", miniApp.name)
                    .put("status", summary.progress.orEmpty())
                    .toString()
                add(rowKey, role, miniApp.name, createdAt, LiveRowKinds.MINI_APP_BUILDING, payload)
            }
            return
        }
    }

    private fun attachSuffix(rowIndex: Int, suffix: String) {
        val row = rows[rowIndex]
        val task = LiveRowKinds.decodeTask(row.cardPayload)
        rows[rowIndex] = row.copy(cardPayload = LiveRowKinds.encode(LiveRowKinds.TaskRef(task.conversationId, task.title,
            task.status, task.unavailable, task.suffix + suffix)))
    }

    fun pending(key: String, pending: PendingMessage, labels: LiveLabels) {
        turn = key
        val failed = pending.status == PendingStatus.FAILED
        // Same key as the confirmed message's first text part, so the row survives confirmation.
        if (pending.text.isNotBlank() || (failed && pending.workspaceFiles.isEmpty())) {
            val id = add("$key#p0", ChatRole.USER, pending.text, pending.createdAt, status = when (pending.status) {
                PendingStatus.SENDING -> MessageStatus.PENDING
                PendingStatus.FAILED -> MessageStatus.FAILED
            }, requestId = pending.clientRequestId, retryable = failed)
            rowEntries[id] = key
            if (failed) retryTargets[id] = pending.clientRequestId
        }
        mediaRows(workspaceAttachments(key, pending.workspaceFiles), ChatRole.USER, pending.createdAt, pending)
    }

    private fun workspaceAttachments(key: String, files: List<WorkspaceFile>) =
        files.mapIndexed { index, file -> "$key#f$index" to file.toChatAttachment(groupId) }

    /**
     * Unread messages between two shown ranges: a status line that starts a turn of its own, so
     * replies after it never join the turn before it.
     */
    fun gap(key: String, text: String) {
        turn = key
        add(key, ChatRole.SYSTEM, text, 0L)
    }

    /** A folded thread's bar, right under its root's rows and on the root's side. */
    fun threadBar(key: String, message: LiveMessage, payload: ThreadBarPayload) {
        val user = message.role == surf.comma.android.conversation.ChatRole.USER
        val id = add("$key#thread", if (user) ChatRole.USER else ChatRole.AGENT, "", message.createdAt ?: 0L,
            LiveRowKinds.THREAD_REPLIES, payload.encode())
        rowEntries[id] = key
    }

    /** The typing bubble: a status row without text. */
    fun typing() {
        add(STATUS_KEY, ChatRole.AGENT, "", 0L, TimelineBlockKinds.LIVE_STATUS)
    }

    fun imageGenerating(taskId: String) {
        val payload = JSONObject().put("taskId", taskId).toString()
        add("$STATUS_KEY#img", ChatRole.AGENT, "", 0L, LiveRowKinds.IMAGE_GENERATING, payload)
    }

    /** Replying failed. There is no way to ask for the reply again yet, so no retry control. */
    fun replyError(title: String, detail: String) {
        add(ERROR_KEY, ChatRole.AGENT, title, 0L, TimelineBlockKinds.REPLY_ERROR, detail, retryable = false)
    }

    private fun mediaRows(
        files: List<Pair<String, ChatAttachment>>, role: ChatRole, createdAt: Long, pending: PendingMessage? = null,
    ) {
        val resolved = files.map { (key, file) -> key to resolveMedia(file) }
        // View the whole message in original attachment order, using the authenticated originals.
        val gallery = resolved.mapNotNull { (_, file) -> file.copy(preview = null).image() }
        val (images, others) = resolved.partition { (_, file) -> file.display == AttachmentDisplay.IMAGE }
        val failed = pending?.status == PendingStatus.FAILED
        val status = when (pending?.status) {
            PendingStatus.SENDING -> MessageStatus.PENDING
            PendingStatus.FAILED -> MessageStatus.FAILED
            else -> MessageStatus.COMPLETED
        }

        if (images.isNotEmpty()) {
            val group = images.mapIndexed { idx, (_, file) ->
                file.copy(gallery = gallery, galleryIndex = idx)
            }
            val firstKey = images.first().first
            val first = group.first()
            val id = add(
                key = firstKey,
                role = role,
                text = "",
                createdAt = createdAt,
                cardKind = LiveRowKinds.ATTACHMENT,
                payload = LiveRowKinds.encode(
                    LiveRowKinds.Attachment(true, first.file.displayName, first.dimensions?.width, first.dimensions?.height),
                ),
                status = status,
                requestId = pending?.clientRequestId,
                retryable = failed,
                attachment = first,
                attachments = group,
            )
            if (failed) retryTargets[id] = pending!!.clientRequestId
        }

        others.forEach { (key, file) ->
            val attachment = file.copy(gallery = gallery, galleryIndex = 0)
            val id = add(
                key = key,
                role = role,
                text = "",
                createdAt = createdAt,
                cardKind = LiveRowKinds.ATTACHMENT,
                payload = LiveRowKinds.encode(
                    LiveRowKinds.Attachment(false, file.file.displayName, file.dimensions?.width, file.dimensions?.height),
                ),
                status = status,
                requestId = pending?.clientRequestId,
                retryable = failed,
                attachment = attachment,
            )
            if (failed) retryTargets[id] = pending!!.clientRequestId
        }
    }

    private fun add(
        key: String,
        role: ChatRole,
        text: String,
        createdAt: Long,
        cardKind: String? = null,
        payload: String? = null,
        status: MessageStatus = MessageStatus.COMPLETED,
        requestId: String? = null,
        retryable: Boolean = false,
        attachment: ChatAttachment? = null,
        attachments: List<ChatAttachment> = emptyList(),
        markdown: String? = null,
    ): Long {
        val id = rowId(key)
        rows += ChatMessage(id = id, conversationId = conversationId, turnId = turn, role = role, text = text,
            createdAt = createdAt, status = status, requestId = requestId, retryable = retryable,
            cardKind = cardKind, cardPayload = payload, attachment = attachment, attachments = attachments,
            markdown = markdown, platformSource = platform, otherWriterName = writerFace?.name, otherWriterId = writerId,
            otherWriterAvatar = writerFace?.avatar, speaker = speakerOf(role), participantId = messageParticipantId)
        return id
    }

    /** Who says a left-side row in a Task: another person, the Agent of its message, else the Task's Worker. */
    private fun speakerOf(role: ChatRole): String? {
        if (!writers.task || role == ChatRole.USER) return null
        if (role == ChatRole.SYSTEM) return SPEAKER_NOTICE
        return writerId?.let { SPEAKER_PERSON + it } ?: agentSpeaker ?: SPEAKER_WORKER
    }

    private companion object {
        const val STATUS_KEY = "live-status"
        const val ERROR_KEY = "live-error"
    }
}

private const val SYSTEM_ACTOR = "system"
private const val REPLY_QUOTE_MAX_CHARS = 180

private data class ReplyPreviewRef(
    val text: String,
    val targetKey: String?,
    val targetMessageId: String,
)

/**
 * Quotes the thread target over an assistant reply that does not immediately follow its own thread
 * (another thread intervened, a history gap sits in between, or the target is off-page).
 * Android draws no vertical reply connectors, so any thread jump surfaces as a compact quoted pill.
 */
private fun resolveReplyPreviews(
    timeline: List<TimelineEntry>,
    tasks: KnownTasks,
    labels: LiveLabels,
    /**
     * The Router Chat with its thread replies shown inline: a person's reply that resumes an earlier thread quotes its
     * root too, as an Agent's does, so the link to its thread is never silently lost.
     */
    userReplies: Boolean = false,
    /** The Router Chat: a quote is its thread's anchor and names the thread's root, whichever message it shows. */
    threadAnchors: Boolean = false,
): Map<String, ReplyPreviewRef> {
    val byMessageId = HashMap<String, TimelineEntry.Message>()
    for (entry in timeline) {
        if (entry is TimelineEntry.Message) byMessageId[entry.message.messageId] = entry
    }
    val previews = HashMap<String, ReplyPreviewRef>()
    var previousThreadRoot: String? = null
    for (entry in timeline) {
        when (entry) {
            is TimelineEntry.Draft -> Unit
            is TimelineEntry.Gap -> previousThreadRoot = null
            is TimelineEntry.Pending -> previousThreadRoot = entry.key
            is TimelineEntry.Message -> {
                val message = entry.message
                val rootId = message.threadRootMessageId?.takeIf { it.isNotEmpty() }
                    ?: message.replyToMessageId?.takeIf { it.isNotEmpty() }
                    ?: message.messageId
                val isAssistantReply = (userReplies || message.role != surf.comma.android.conversation.ChatRole.USER) &&
                    message.actorType != SYSTEM_ACTOR &&
                    rootId != message.messageId
                if (isAssistantReply && previousThreadRoot != rootId) {
                    val target = byMessageId[rootId] ?: message.replyToMessageId?.let(byMessageId::get)
                    if (target != null) {
                        val quoted = collapseReplyQuote(entryText(target, tasks, labels))
                            .ifEmpty { labels.replyAttachment }
                        previews[entry.key] = ReplyPreviewRef(quoted, target.key,
                            if (threadAnchors) rootId else target.message.messageId)
                    } else {
                        val preview = message.replyPreview?.takeIf {
                            it.messageId == rootId || it.messageId == message.replyToMessageId
                        }
                        val quoted = if (preview != null) {
                            collapseReplyQuote(meetingExcerpt(preview.text)?.label(labels) ?: preview.text)
                                .ifEmpty { preview.attachmentName?.trim().orEmpty() }
                                .ifEmpty { labels.replyAttachment }
                        } else {
                            labels.replyLoadEarlier
                        }
                        previews[entry.key] = ReplyPreviewRef(quoted, null, rootId)
                    }
                }
                previousThreadRoot = rootId
            }
        }
    }
    return previews
}

private const val REPLY_CODE_SENTINEL = '\u0001'
private val REPLY_CODE_SENTINEL_REGEX = Regex("${REPLY_CODE_SENTINEL}(\\d+)${REPLY_CODE_SENTINEL}")
private val REPLY_FENCED_CODE_REGEX = Regex("```[^\\n]*\\n?([\\s\\S]*?)```")
private val REPLY_INLINE_CODE_REGEX = Regex("`([^`\\n]+)`")
private val REPLY_HR_REGEX = Regex("^\\s*([-*_])(?:\\s*\\1){2,}\\s*$")
private val REPLY_QUOTE_PREFIX_REGEX = Regex("^\\s*(?:>\\s*)+")
private val REPLY_HEADING_PREFIX_REGEX = Regex("^\\s*#{1,6}\\s+")
private val REPLY_TASK_BULLET_REGEX = Regex("^\\s*[-*+]\\s+\\[[ xX]]\\s+")
private val REPLY_BULLET_REGEX = Regex("^\\s*[-*+]\\s+")
private val REPLY_IMAGE_REGEX = Regex("!\\[([^\\]]*)]\\([^)\\n]+\\)")
private val REPLY_LINK_REGEX = Regex("\\[([^\\]]+)]\\([^)\\n]+\\)")
private val REPLY_BOLD_STAR_REGEX = Regex("\\*\\*([^*\\n]+?)\\*\\*")
private val REPLY_BOLD_UNDER_REGEX = Regex("(^|[^\\w])__([^_\\n]+?)__(?=[^\\w]|$)")
private val REPLY_STRIKE_REGEX = Regex("~~([^~\\n]+?)~~")
private val REPLY_ITALIC_STAR_REGEX = Regex("(^|[^\\w*])\\*([^\\s*](?:[^*\\n]*?[^\\s*])?)\\*(?=[^\\w*]|$)")
private val REPLY_ITALIC_UNDER_REGEX = Regex("(^|[^\\w])_([^\\s_](?:[^_\\n]*?[^\\s_])?)_(?=[^\\w]|$)")
private val REPLY_ESCAPED_PUNCT_REGEX = Regex("\\\\([\\\\`*_{}\\[\\]()#+\\-.!~|>])")

private fun stripMarkdownForReplyQuote(markdown: String): String {
    val codeSpans = ArrayList<String>()
    fun placeholder(body: String): String {
        val index = codeSpans.size
        codeSpans.add(body)
        return "$REPLY_CODE_SENTINEL$index$REPLY_CODE_SENTINEL"
    }
    var text = markdown.replace(REPLY_CODE_SENTINEL.toString(), "")
    text = REPLY_FENCED_CODE_REGEX.replace(text) { " ${placeholder(it.groupValues[1])} " }
    text = REPLY_INLINE_CODE_REGEX.replace(text) { placeholder(it.groupValues[1]) }
    text = text.lineSequence().joinToString(" ") { line ->
        if (REPLY_HR_REGEX.matches(line)) {
            ""
        } else {
            line
                .replace(REPLY_QUOTE_PREFIX_REGEX, "")
                .replace(REPLY_HEADING_PREFIX_REGEX, "")
                .replace(REPLY_TASK_BULLET_REGEX, "")
                .replace(REPLY_BULLET_REGEX, "")
        }
    }
    text = REPLY_IMAGE_REGEX.replace(text, "$1")
    text = REPLY_LINK_REGEX.replace(text, "$1")
    text = REPLY_BOLD_STAR_REGEX.replace(text, "$1")
    text = REPLY_BOLD_UNDER_REGEX.replace(text, "$1$2")
    text = REPLY_STRIKE_REGEX.replace(text, "$1")
    text = REPLY_ITALIC_STAR_REGEX.replace(text, "$1$2")
    text = REPLY_ITALIC_UNDER_REGEX.replace(text, "$1$2")
    text = REPLY_ESCAPED_PUNCT_REGEX.replace(text, "$1")
    return REPLY_CODE_SENTINEL_REGEX.replace(text) {
        codeSpans.getOrNull(it.groupValues[1].toIntOrNull() ?: -1).orEmpty()
    }
}

/** Strips Markdown framing and flattens [text] onto one line with single spaces, capped at [limit] characters. */
internal fun collapseReplyQuote(text: String, limit: Int = REPLY_QUOTE_MAX_CHARS): String {
    val plain = stripMarkdownForReplyQuote(text)
    val out = StringBuilder(minOf(plain.length, limit))
    var gap = false
    for (ch in plain) {
        if (ch.isWhitespace()) {
            gap = out.isNotEmpty()
            continue
        }
        if (gap && out.length < limit) out.append(' ')
        gap = false
        if (out.length >= limit) break
        out.append(ch)
    }
    return out.toString()
}

/**
 * Nothing new can arrive: the stream is down with a problem (offline, or stopped by the server).
 * A typing bubble would spin until the connection is back, so it waits for the next snapshot.
 */
private fun isCutOff(state: ConversationState): Boolean =
    state.problem != null && state.problem != surf.comma.android.conversation.ConversationProblem.STORAGE &&
        state.connection != Connection.LIVE

private fun partsTree(parts: List<MessagePart>): JSONArray {
    val tree = JSONArray()
    var paragraph = JSONArray()
    fun flushParagraph() {
        if (paragraph.length() > 0) tree.put(JSONArray().put("p").put(paragraph))
        paragraph = JSONArray()
    }
    parts.forEachIndexed { index, part ->
        when (part) {
            is MessagePart.Text -> {
                val runs = part.text.split(PARAGRAPH_BREAK)
                runs.forEachIndexed { at, run ->
                    if (at > 0) flushParagraph()
                    // Blank space at a paragraph break is the paragraph's edge.
                    var text = run
                    if (at > 0) text = text.trimStart()
                    if (at < runs.lastIndex) text = text.trimEnd()
                    if (text.isNotEmpty()) paragraph.put(text)
                }
            }
            // Cards drawn after the message; see [miniAppRows] and [questionRows].
            is MessagePart.Question, is MessagePart.MiniApp -> Unit
            else -> paragraph.put(JSONArray().put("comma-inline")
                .put(JSONObject().put("key", "element-${index.toString(36)}")))
        }
    }
    flushParagraph()
    return tree
}

/**
 * Keeps a task alone in a top-level paragraph (closing punctuation may follow it) as a card. Every other task, in a
 * sentence, a list item, a heading or a quote, becomes words in its text before pieces would split the paragraph
 * around it ([inlineTask]).
 */
private fun inlineTasks(
    tree: JSONArray, parts: List<MessagePart>, labels: LiveLabels, tasks: KnownTasks,
    words: MutableMap<Int, String>? = null,
): JSONArray {
    fun chipIndex(node: Any?): Int? {
        val array = node as? JSONArray ?: return null
        if (array.optString(0) != "comma-inline") return null
        return MarkdownTree.partIndex(array.optJSONObject(1)?.optString("key").orEmpty())
    }
    fun chip(node: Any?) = chipIndex(node)?.let(parts::getOrNull) as? MessagePart.TaskChip
    fun transform(node: Any?, root: Boolean): Any? {
        val array = node as? JSONArray ?: return node
        val kids = array.opt(1) as? JSONArray ?: return node
        val values = (0 until kids.length()).map { kids.opt(it) }
        val before = values.takeWhile { chip(it) == null }
        val card = root && array.optString(0) == "p" && values.count { chip(it) != null } == 1 &&
            before.all { it is String && it.isBlank() } &&
            values.filter { chip(it) == null }.all { it is String && it.drop(attachedPunctuationLength(it)).isBlank() }
        if (card) return node
        val out = JSONArray().put(array.opt(0)).put(JSONArray().apply {
            values.forEach { child ->
                val part = chip(child)
                if (part == null) put(transform(child, root = false)) else {
                    val replacement = inlineTask(part, labels, tasks)
                    chipIndex(child)?.let { words?.put(it, MarkdownTree.text(listOf(replacement)).text) }
                    put(replacement)
                }
            }
        })
        for (at in 2 until array.length()) out.put(array.opt(at))
        return out
    }
    return JSONArray().apply { for (at in 0 until tree.length()) put(transform(tree.opt(at), root = true)) }
}

/**
 * A task in running text: a link titled as the directory names the task, else as the chip does, else [LiveLabels.task].
 * A task that cannot be opened, by the card's own rule ([taskRefDisplay]), is plain words.
 */
private fun inlineTask(chip: MessagePart.TaskChip, labels: LiveLabels, tasks: KnownTasks): Any {
    val ref = LiveRowKinds.TaskRef(chip.conversationId, chip.title, chip.status, chip.unavailable)
    val (id, title) = when (val display = taskRefDisplay(ref, tasks)) {
        TaskRefDisplay.Unavailable -> return labels.taskUnavailable
        is TaskRefDisplay.Ready -> display.task.id to
            (display.task.title.takeIf { it.isNotBlank() } ?: chip.title?.takeIf { it.isNotBlank() })
        is TaskRefDisplay.Loading -> display.taskId to display.title
    }
    return JSONArray().put("a").put(JSONArray().put(title ?: labels.task)).put(JSONObject().put("href", "comma:task/$id"))
}

private fun taskCopyText(chip: MessagePart.TaskChip, labels: LiveLabels, tasks: KnownTasks): String =
    MarkdownTree.text(listOf(inlineTask(chip, labels, tasks))).text

/**
 * The markdown source of one timeline entry, as the user would copy it: text parts in order, a
 * task reference as its title, interactive content as its summary. Null when there is no entry
 * [key].
 */
fun entryText(
    state: ConversationState, key: String, tasks: KnownTasks = KnownTasks(), labels: LiveLabels = LiveLabels(),
): String? = state.timeline.firstOrNull { it.key == key }?.let { entryText(it, tasks, labels) }

internal enum class MeetingExcerpt(val resource: Int) {
    WAITING(surf.comma.android.R.string.meeting_context_awaiting_recording),
    SAVED(surf.comma.android.R.string.meeting_recording_saved),
    OFF(surf.comma.android.R.string.meeting_recording_saved_summary_off),
    FAILED(surf.comma.android.R.string.meeting_recording_import_failed);

    fun label(labels: LiveLabels): String = when (this) {
        WAITING -> labels.meetingWaiting
        SAVED -> labels.meetingSaved
        OFF -> labels.meetingOff
        FAILED -> labels.meetingFailed
    }
}

internal fun meetingExcerpt(text: String): MeetingExcerpt? {
    val body = text.trim()
    return when {
        body == "Meeting detected. Waiting for recording." -> MeetingExcerpt.WAITING
        body.startsWith(RECORDING_PROMPT) -> MeetingExcerpt.SAVED
        body == "Meeting audio saved. Smart summary is off." -> MeetingExcerpt.OFF
        body.startsWith("Could not import the meeting recording from the desktop device after retries.") -> MeetingExcerpt.FAILED
        else -> null
    }
}

private const val RECORDING_PROMPT = "Process this saved meeting recording"

private fun LiveMessage.forDisplay(labels: LiveLabels, bubble: Boolean = false): LiveMessage {
    if (platformSource != null || messageType !in setOf("meeting_context", "meeting_recording", "meeting_recording_failed")) return this
    val body = parts.filterIsInstance<MessagePart.Text>().joinToString("\n") { it.text }.trim()
    val notice = when {
        messageType == "meeting_recording_failed" -> labels.meetingFailed
        messageType == "meeting_context" && body == "Meeting detected. Waiting for recording." -> labels.meetingWaiting
        messageType == "meeting_recording" && body == "Meeting audio saved. Smart summary is off." -> labels.meetingOff
        messageType == "meeting_recording" && body.startsWith(RECORDING_PROMPT) ->
            if (bubble && attachments.isNotEmpty()) "" else labels.meetingSaved
        else -> return this
    }
    return copy(parts = if (notice.isEmpty()) emptyList() else listOf(MessagePart.Text(notice)), markdown = null)
}

private fun entryText(entry: TimelineEntry, tasks: KnownTasks, labels: LiveLabels): String = when (entry) {
    is TimelineEntry.Message -> buildString {
        val words = HashMap<Int, String>()
        val message = entry.message.forDisplay(labels)
        inlineTasks(message.markdown?.let(::JSONArray) ?: partsTree(message.parts), message.parts, labels, tasks, words)
        message.parts.forEachIndexed { index, part ->
            when (part) {
                is MessagePart.Text -> append(part.text)
                is MessagePart.TaskChip -> append(words[index] ?: taskCopyText(part, labels, tasks))
                is MessagePart.InteractiveSummary -> part.summary?.let(::append)
                is MessagePart.SetupOffer -> Unit
                // The card is not part of the message's words.
                is MessagePart.Question, is MessagePart.MiniApp -> Unit
            }
        }
    }.trim()
    is TimelineEntry.Pending -> entry.pending.text.trim()
    is TimelineEntry.Draft -> entry.draft.text.trim()
    is TimelineEntry.Gap -> ""
}

/**
 * The blocks of one timeline entry for text selection: an agent's message as the core parsed it,
 * a task reference as its title; anything else as written. Null when there is no entry [key].
 */
fun entryBlocks(
    state: ConversationState, key: String, tasks: KnownTasks = KnownTasks(), labels: LiveLabels = LiveLabels(),
): List<MessageContent>? {
    val entry = state.timeline.firstOrNull { it.key == key } ?: return null
    val message = (entry as? TimelineEntry.Message)?.message?.forDisplay(labels)
    val markdown = message?.markdown
        ?: return listOf(MessageContent.Paragraph(MarkdownText.plain(entryText(entry, tasks, labels))))
    return MarkdownTree.blocks(inlineTasks(JSONArray(markdown), message.parts, labels, tasks)) { element ->
        MarkdownTree.partIndex(element)?.let(message.parts::getOrNull)?.let { part ->
            when (part) {
                is MessagePart.TaskChip -> taskCopyText(part, labels, tasks)
                is MessagePart.InteractiveSummary -> part.summary
                else -> null
            }
        }
    }
}

/**
 * How many leading characters of [text] are closing punctuation that must stay on the line of
 * whatever precedes it: full stops, commas, closing brackets and quotes, in Latin and CJK forms.
 */
internal fun attachedPunctuationLength(text: String): Int {
    var end = 0
    while (end < text.length && text[end] in ATTACHED_PUNCTUATION) end++
    return end
}

/** A blank line between paragraphs, in text the core did not parse. */
private val PARAGRAPH_BREAK = Regex("\n{2,}")

private const val ATTACHED_PUNCTUATION = ".,;:!?…)]}’”»›%。，、；：！？）】」』》〉〕］｝"

private const val TASK_LIST_THRESHOLD = 3
private const val QUICK_CHAT_MESSAGE_TYPE = "quick_chat"
private val TRIVIAL_TASK_LIST_SEPARATOR = Regex("^[\\s.,;:!?·•\\-–—()\\[\\]【】、，。；：]*$")

private fun announcesTasks(message: LiveMessage): Boolean =
    message.role != surf.comma.android.conversation.ChatRole.USER || message.messageType == QUICK_CHAT_MESSAGE_TYPE

private fun taskChipKeyMap(parts: List<MessagePart>): Map<String, String> {
    val map = HashMap<String, String>()
    parts.forEachIndexed { index, part ->
        if (part is MessagePart.TaskChip && !part.unavailable && !part.conversationId.isNullOrBlank()) {
            map["element-${index.toString(36)}"] = part.conversationId
        }
    }
    return map
}

private fun inspectPureTaskNodes(
    nodes: JSONArray,
    keyToTaskId: Map<String, String>,
    allowedIds: Set<String>?,
): Pair<Boolean, List<String>> {
    val found = ArrayList<String>()
    for (i in 0 until nodes.length()) {
        val node = nodes.opt(i)
        if (node is String) {
            if (!TRIVIAL_TASK_LIST_SEPARATOR.matches(node)) return false to emptyList()
            continue
        }
        val arr = node as? JSONArray ?: return false to emptyList()
        when (arr.optString(0)) {
            "comma-inline" -> {
                val attrs = (arr.opt(1) as? JSONObject) ?: (arr.opt(2) as? JSONObject)
                val key = attrs?.optString("key").orEmpty()
                val taskId = keyToTaskId[key]
                if (taskId == null || (allowedIds != null && taskId !in allowedIds)) return false to emptyList()
                found += taskId
            }
            "br" -> Unit
            "p", "b", "i", "s" -> {
                val kids = arr.opt(1) as? JSONArray ?: continue
                val (pure, inner) = inspectPureTaskNodes(kids, keyToTaskId, allowedIds)
                if (!pure) return false to emptyList()
                found += inner
            }
            else -> return false to emptyList()
        }
    }
    return true to found
}

private fun pureTaskListNodeIds(
    node: Any?,
    keyToTaskId: Map<String, String>,
    allowedIds: Set<String>?,
): List<String>? {
    val arr = node as? JSONArray ?: return null
    return when (arr.optString(0)) {
        "list" -> {
            val items = arr.opt(1) as? JSONArray ?: return null
            if (items.length() == 0) return null
            val out = ArrayList<String>()
            for (i in 0 until items.length()) {
                val li = items.opt(i) as? JSONArray ?: return null
                if (li.optString(0) != "li") return null
                val kids = li.opt(1) as? JSONArray ?: return null
                if (kids.length() == 0) return null
                val (pure, ids) = inspectPureTaskNodes(kids, keyToTaskId, allowedIds)
                if (!pure || ids.isEmpty()) return null
                out += ids
            }
            out
        }
        "p" -> {
            val kids = arr.opt(1) as? JSONArray ?: return null
            if (kids.length() == 0) return null
            val (pure, ids) = inspectPureTaskNodes(kids, keyToTaskId, allowedIds)
            if (pure && ids.size >= 2) ids else null
        }
        else -> null
    }
}

/**
 * Returns Task IDs appearing inside top-level bare inline-task bullet lists (1+ items) or bare
 * multi-task paragraphs (2+ chips) with no surrounding prose.
 */
internal fun pureListedInlineTaskIds(tree: JSONArray, parts: List<MessagePart>): Set<String> {
    val keyToTaskId = taskChipKeyMap(parts)
    if (keyToTaskId.isEmpty()) return emptySet()
    val out = HashSet<String>()
    for (i in 0 until tree.length()) {
        pureTaskListNodeIds(tree.opt(i), keyToTaskId, allowedIds = null)?.let(out::addAll)
    }
    return out
}

/**
 * Strips top-level bare inline-task bullet lists (or bare 2+ task paragraphs) whose items carry
 * no prose beyond Task chips already presented as cards or in the compact list card below.
 */
internal fun stripRedundantInlineTaskLists(
    tree: JSONArray,
    parts: List<MessagePart>,
    listedIds: Set<String>,
): JSONArray {
    if (listedIds.isEmpty()) return tree
    val keyToTaskId = taskChipKeyMap(parts)
    if (keyToTaskId.isEmpty()) return tree

    val out = JSONArray()
    var changed = false
    for (i in 0 until tree.length()) {
        val node = tree.opt(i)
        if (pureTaskListNodeIds(node, keyToTaskId, allowedIds = listedIds) != null) {
            changed = true
            continue
        }
        out.put(node)
    }
    return if (changed) out else tree
}

/** The first line of the server's issue text, kept short enough for a card. */
private fun shortIssue(issue: String): String? {
    val line = issue.lineSequence().map(String::trim).firstOrNull(String::isNotEmpty) ?: return null
    return if (line.length <= ISSUE_LIMIT) line else line.take(ISSUE_LIMIT - 1).trimEnd() + "…"
}

private const val ISSUE_LIMIT = 140

internal fun MessageAttachment.toChatAttachment(
    conversationId: String,
    messageId: String,
    fallback: String,
    groupId: String? = null,
): ChatAttachment {
    val ownerGroup = groupId?.takeIf(String::isNotBlank)
    val name = fileName ?: title ?: workspacePath?.substringAfterLast('/')?.takeIf { it.isNotBlank() } ?: fallback
    val ref = blobRef?.let { runCatching { MediaBlobRef(it.uuid, it.hash, it.size) }.getOrNull() }
    val source = when {
        downloadable -> MediaSource.MessageAttachment(conversationId, messageId, blockIndex, ref, ownerGroup)
        ref != null && !agentId.isNullOrBlank() -> MediaSource.AgentResource(agentId, ref, ownerGroup)
        workspacePath != null && validUploadedPath(workspacePath) -> MediaSource.UploadedFile(workspacePath, ownerGroup)
        else -> null
    }
    val dimensions = if (widthPx != null && heightPx != null && widthPx > 0 && heightPx > 0) ImageDimensions(widthPx, heightPx) else null
    return ChatAttachment(MediaAttachment(name, mimeType, size ?: blobRef?.size, source), dimensions)
}

internal fun WorkspaceFile.toChatAttachment(groupId: String? = null): ChatAttachment {
    val ownerGroup = groupId?.takeIf(String::isNotBlank)
    val source = path.takeIf(::validUploadedPath)?.let { MediaSource.UploadedFile(it, ownerGroup) }
    val dimensions = if (width != null && height != null && width > 0 && height > 0) ImageDimensions(width, height) else null
    return ChatAttachment(MediaAttachment(name, mimeType, size, source), dimensions)
}

/**
 * Returns the active delegated image-generation Task ID to show in the unified bottom reply slot:
 * walks backwards from the end of the timeline, stopping as soon as a newer assistant image message
 * is encountered, and only considers messages that announce Tasks (never ordinary user messages).
 * Stays alive across `NEEDS_REVIEW` while the Router reply is pending delivery.
 */
private fun activeImageGeneratingTaskId(
    timeline: List<TimelineEntry>,
    tasks: KnownTasks,
    replyPending: Boolean,
): String? {
    for (i in timeline.lastIndex downTo 0) {
        val raw = timeline[i]
        if (raw is TimelineEntry.Pending) return null
        val entry = raw as? TimelineEntry.Message ?: continue
        val message = entry.message
        val isAssistant = message.role != surf.comma.android.conversation.ChatRole.USER
        if (isAssistant) {
            val hasImage = message.attachments.any {
                it.blockType == "image" || (it.mimeType?.startsWith("image/") == true)
            }
            if (hasImage) return null
        }
        // Stop scanning at ordinary user turns so prior-turn tasks never leak into later plain-text turns.
        if (!announcesTasks(message)) return null
        for (ref in message.refs) {
            val summary = tasks.summary(ref.conversationId) ?: continue
            if (summary.miniApp != null || !summary.imageGeneration) continue
            val alive = summary.bucket == surf.comma.android.tasks.TaskStatusBucket.IN_PROGRESS ||
                (summary.bucket == surf.comma.android.tasks.TaskStatusBucket.NEEDS_REVIEW && replyPending)
            if (alive) return ref.conversationId
        }
        for (part in message.parts) {
            val chip = part as? MessagePart.TaskChip ?: continue
            val cid = chip.conversationId ?: continue
            val summary = tasks.summary(cid) ?: continue
            if (summary.miniApp != null || !summary.imageGeneration) continue
            val alive = summary.bucket == surf.comma.android.tasks.TaskStatusBucket.IN_PROGRESS ||
                (summary.bucket == surf.comma.android.tasks.TaskStatusBucket.NEEDS_REVIEW && replyPending)
            if (alive) return cid
        }
    }
    return null
}

/** 64-bit FNV-1a of a row key: the list's stable id. */
fun rowId(key: String): Long {
    var hash = -0x340d631b7bdddcdbL
    for (char in key) {
        hash = hash xor char.code.toLong()
        hash *= 0x100000001b3L
    }
    return hash
}
