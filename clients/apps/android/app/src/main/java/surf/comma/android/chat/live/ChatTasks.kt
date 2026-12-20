package surf.comma.android.chat.live

import android.view.View
import androidx.activity.ComponentActivity
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.ProcessLifecycleOwner
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.launch
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.AuthState
import surf.comma.android.conversation.ChatMessage
import surf.comma.android.conversation.ConversationState
import surf.comma.android.conversation.TimelineEntry
import surf.comma.android.people.PeopleModel
import surf.comma.android.people.peopleScope
import surf.comma.android.settings.SettingsGraph
import surf.comma.android.tasks.TaskSummary
import surf.comma.android.tasks.data.ServerTaskRepository
import surf.comma.android.tasks.data.TaskGraph
import surf.comma.android.tasks.pages.TaskPages
import surf.comma.android.tasks.ui.KnownTasks
import surf.comma.android.tasks.ui.TaskDemand
import surf.comma.android.tasks.ui.TaskListUserAvatar
import surf.comma.android.tasks.ui.TaskRefDirectory
import surf.comma.android.tasks.ui.referencedTaskIds

/**
 * The main chat's task surface, fed by the shared task data layer: task cards in the transcript,
 * through a [TaskRefDirectory] installed on the timeline.
 *
 * The full list lives in the sidebar. Nothing here reads a task on a timer: the data layer's one
 * group stream keeps it all current.
 */
internal class ChatTasks(
    private val activity: ComponentActivity,
    private val owner: androidx.lifecycle.LifecycleOwner = activity,
    /** Reference key for the cards on this chat page, apart from the conversation's own task list. */
    private val cardRefs: String = "chat#cards",
    private val sessions: StateFlow<Any?> = AuthGraph.get(activity).conversationScope,
    private val repository: ServerTaskRepository = TaskGraph.get(activity, AuthGraph.get(activity)),
    /**
     * Whether the messages shown are the conversation's own transcript, which the data layer reads the Tasks it
     * created from. False for a part of it shown apart (a Router Chat thread): only its cards are kept current.
     */
    private val publishTranscript: Boolean = true,
) {
    private val refs = TaskRefDirectory(sessions, repository.state) { ids -> repository.setConversationTaskIds(cardRefs, ids) }
    /** What the directory knows of the transcript's tasks; tasks in its running text take their titles from it. */
    val known: StateFlow<KnownTasks> = refs.knownChanges()
    /** The conversation shown and its canonical messages; streaming drafts do not count. */
    private val transcript = MutableStateFlow<Pair<String, List<ChatMessage>>?>(null)
    /** Hands the transcript to the data layer, again for each new session. */
    private val created = TaskDemand<Pair<String, List<ChatMessage>>>(sessions, repository.state) { (id, messages) ->
        repository.setConversationMessages(id, messages)
    }
    private var peopleModel: PeopleModel? = null

    /**
     * A task card in the transcript was tapped, with what the card shows about it. Unset, the
     * task opens as a full page.
     */
    var onOpenCard: ((taskId: String, known: TaskSummary?) -> Unit)? = null

    init {
        refs.onOpenTask = { id -> onOpenCard?.invoke(id, refs.summary(id)) ?: openTask(id) }
    }

    fun openTask(taskId: String) = TaskPages.openDetail(activity, taskId)

    /** The isolated Group id carried on an inline task chip or ref in the transcript, if any. */
    fun referencedGroup(taskId: String): String? {
        val messages = transcript.value?.second ?: return null
        for (message in messages) {
            for (part in message.parts) {
                val chip = part as? surf.comma.android.conversation.MessagePart.TaskChip ?: continue
                if (!chip.unavailable && chip.conversationId == taskId && !chip.groupId.isNullOrEmpty()) return chip.groupId
            }
            for (ref in message.refs) {
                if (ref.conversationId == taskId && !ref.groupId.isNullOrEmpty()) return ref.groupId
            }
        }
        return null
    }

    /** [timeline] gets the directory its task cards look up. */
    fun attach(timeline: View) {
        refs.install(timeline)
    }

    /** Each state the chat renders. Only a change in canonical messages reaches the data layer. */
    fun onConversation(state: ConversationState) {
        val conversationId = state.conversationId ?: return
        val messages = state.timeline.mapNotNull { (it as? TimelineEntry.Message)?.message }
        val next = conversationId to messages
        // Streaming updates leave the canonical messages alone; those do not reach the data layer.
        if (transcript.value == next) return
        transcript.value = next
        if (publishTranscript) created.update(next)
        refs.track(referencedTaskIds(messages))
    }

    /** What [bind] runs, until [release]: a page shorter-lived than its owner (a thread's) must not leave it running. */
    private var bindJob: kotlinx.coroutines.Job? = null

    /** Whether the bound work runs; for tests. */
    internal val bound: Boolean get() = bindJob?.isActive == true

    fun bind() {
        val account = SettingsGraph.account(activity)
        val auth = AuthGraph.get(activity)
        refs.avatarCore = AuthGraph.core(activity)
        val onRefsChanged: () -> Unit = { ensurePeopleModel() }
        // Bound again, the earlier binding ends; [release] ends the last one, before the owner's lifetime does.
        bindJob?.cancel()
        bindJob = owner.lifecycleScope.launch {
            owner.repeatOnLifecycle(Lifecycle.State.STARTED) {
                refs.addListener(onRefsChanged)
                try {
                    launch { refs.run() }
                    launch { created.run() }
                    launch {
                        combine(account.state, auth.state) { settings, session -> settings to session }
                            .collect { (settings, session) ->
                                val signedIn = (session as? AuthState.Connected)?.account ?: auth.savedAccount
                                refs.selfUserId = signedIn?.id
                                refs.avatarCore = AuthGraph.core(activity)
                                val name = settings.profile?.displayName(signedIn?.name)
                                    ?: signedIn?.name?.takeIf(String::isNotBlank)
                                    ?: signedIn?.email.orEmpty()
                                refs.userAvatar = if (name.isEmpty()) {
                                    null
                                } else {
                                    TaskListUserAvatar(settings.avatar, name, settings.generation)
                                }
                                ensurePeopleModel()
                            }
                    }
                    ensurePeopleModel()
                } finally {
                    refs.removeListener(onRefsChanged)
                    closePeopleModel()
                }
            }
        }
    }

    private fun ensurePeopleModel() {
        val needsPeople = refs.known.summaries.values.any { it.together.isNotEmpty() }
        if (!needsPeople) return
        val existing = peopleModel
        if (existing != null && existing.scope.current) {
            refs.peopleFaces = existing.faces()
            return
        }
        closePeopleModel()
        peopleModel = peopleScope(activity)?.let { scope ->
            PeopleModel(scope, refs.selfUserId).also { model ->
                scope.onChange { refs.peopleFaces = model.faces() }
                model.follow()
                refs.peopleFaces = model.faces()
            }
        }
    }

    private fun closePeopleModel() {
        peopleModel?.scope?.close()
        peopleModel = null
        refs.peopleFaces = emptyMap()
    }

    /** The chat page is gone: its references no longer need their tasks kept current. */
    fun release() {
        bindJob?.cancel()
        bindJob = null
        closePeopleModel()
        val conversationId = transcript.value?.first
        val repository = repository
        ProcessLifecycleOwner.get().lifecycleScope.launch {
            repository.setConversationTaskIds(cardRefs, emptyList())
            if (publishTranscript) conversationId?.let { repository.setConversationTaskIds(it, emptyList()) }
        }
    }
}
