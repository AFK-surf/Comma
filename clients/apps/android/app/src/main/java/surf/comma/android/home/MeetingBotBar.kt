package surf.comma.android.home

import android.content.Context
import android.text.TextUtils
import android.view.Gravity
import android.widget.LinearLayout
import android.widget.TextView
import kotlinx.coroutines.awaitCancellation
import kotlinx.coroutines.flow.collectLatest
import kotlinx.coroutines.flow.combine
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.AuthState
import surf.comma.android.conversation.AuthConversationSessions
import surf.comma.android.settings.ConfirmDialog
import surf.comma.android.settings.SettingsGraph
import surf.comma.android.settings.desktop.MeetingPhase
import surf.comma.android.settings.desktop.MeetingStatusDot
import surf.comma.android.settings.desktop.PersonalMeeting
import surf.comma.android.settings.desktop.PersonalMeetingsModel
import surf.comma.android.settings.desktop.WorkspaceScope
import surf.comma.android.settings.desktop.hasMeetingBot
import surf.comma.android.settings.desktop.meetTile
import surf.comma.android.settings.desktop.meetingButton
import surf.comma.android.settings.desktop.meetingStatus
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.dpf
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography.Level
import surf.comma.android.workspace.WorkspaceStore

/**
 * The cloud bot's meeting on Home, one row under the greeting while the bot is in a call or on its way in or out:
 * the meeting's tile, its name over where the bot is (a breathing dot while it records), then Leave. A tap on the
 * row opens the Meeting Task, as the iOS app's bar does, so the name keeps the room a second button would take.
 * It lies in Home's list, so it never covers the tab bar, the switcher or a keyboard.
 */
internal class MeetingBotBar(context: Context) : LinearLayout(context) {
    private val title = context.label(Level.REGULAR, R.color.token_text_primary, DesignFonts.semibold).apply {
        ellipsize = TextUtils.TruncateAt.END
    }
    private val dot = MeetingStatusDot(context)
    private val status = context.label(Level.SMALL, R.color.token_text_secondary)
    val leave: TextView = context.meetingButton(context.getString(R.string.ds_meetings_leave_short), destructive = true, Level.SMALL).apply {
        id = R.id.home_meeting_leave
        setPadding(context.dp(14), 0, context.dp(14), 0)
        contentDescription = context.getString(R.string.ds_meetings_leave)
    }

    init {
        id = R.id.home_meeting_bar
        orientation = HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        minimumHeight = context.dp(HEIGHT_DP)
        background = rounded(context.getColor(R.color.token_bg_tertiary), context.dpf(RADIUS_DP))
        setPadding(context.dp(10), context.dp(10), context.dp(12), context.dp(10))
        addView(context.meetTile(TILE_DP))
        addView(LinearLayout(context).apply {
            orientation = VERTICAL
            addView(title)
            addView(LinearLayout(context).apply {
                orientation = HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                // The dot's box is wider than the dot: its edge, not its box, lines up with the title.
                addView(dot, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply { marginStart = -context.dp(4); marginEnd = context.dp(2) })
                addView(status, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f))
            }, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply { topMargin = context.dp(2) })
        }, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply { marginStart = context.dp(10); marginEnd = context.dp(10) })
        addView(leave, LayoutParams(LayoutParams.WRAP_CONTENT, context.dp(CAPSULE_DP)))
        tactile(0.98f)
    }

    fun show(meeting: PersonalMeeting, leaving: Boolean) {
        val phase = if (leaving) MeetingPhase.LEAVING else meeting.phase
        val name = meeting.name ?: context.getString(R.string.ds_meetings_untitled)
        title.text = name
        dot.show(phase)
        status.text = context.meetingStatus(phase)
        isClickable = meeting.conversationId != null
        val canLeave = phase != MeetingPhase.LEAVING
        leave.isEnabled = canLeave
        leave.alpha = if (canLeave) 1f else 0.4f
        contentDescription = "$name, ${status.text}"
    }

    companion object {
        const val HEIGHT_DP = 60
        const val TILE_DP = 36
        const val CAPSULE_DP = 32
        const val RADIUS_DP = 20f
    }
}

/**
 * Home's view of the cloud bot: the `personalMeetings` topic of the signed-in personal Workspace while Home's
 * activity is started, followed again on each account or Workspace change. Following adds no polling of its own:
 * the core reads settings and meetings once, and every 5 s only while a meeting is active.
 */
internal class HomeMeetings(
    private val activity: androidx.activity.ComponentActivity,
    private val store: WorkspaceStore,
    private val changed: () -> Unit,
) {
    private val sessions = AuthConversationSessions(store.auth)
    private var model: PersonalMeetingsModel? = null

    val active: PersonalMeeting? get() = model?.takeIf { it.supported == true }?.active
    val botModel: PersonalMeetingsModel? get() = model?.takeIf { it.supported == true }
    val botSupported: Boolean get() = model?.supported == true
    val botName: String get() = model?.settings?.effectiveBotName ?: "Comma"
    val botMeetings: List<PersonalMeeting> get() = model?.takeIf { it.supported == true }?.meetings.orEmpty()
    fun leaving(meeting: PersonalMeeting): Boolean = model?.leaving?.contains(meeting.meetingId) == true

    /** Follows until cancelled (the activity stopping). */
    suspend fun follow() {
        val flag = SettingsGraph.local(activity).state.map { it.personalMeetingBot }.distinctUntilChanged()
        combine(sessions.scopes, flag) { session, enabled -> session to enabled }.collectLatest { (session, enabled) ->
            val workspace = (store.auth.state.value as? AuthState.Connected)?.selection?.workspace
            val core = AuthGraph.core(activity)
            if (!enabled || session == null || session.workspaceId.isEmpty() || core == null || workspace == null || !hasMeetingBot(workspace)) {
                drop()
                return@collectLatest
            }
            kotlinx.coroutines.coroutineScope {
                val scope = WorkspaceScope(core, sessions, session, this)
                val next = PersonalMeetingsModel(scope)
                model = next
                val unlisten = scope.onChange(changed)
                next.feed.follow()
                try {
                    awaitCancellation()
                } finally {
                    unlisten()
                    scope.close()
                    if (model === next) drop()
                }
            }
        }
    }

    private fun drop() {
        if (model == null) return
        model = null
        changed()
    }

    /** Asks the bot to leave once the member confirms; a failure says so as a toast. */
    fun leave(meeting: PersonalMeeting) {
        val model = model ?: return
        ConfirmDialog(activity, activity.getString(R.string.ds_meetings_leave_title), activity.getString(R.string.ds_meetings_leave_message),
            activity.getString(R.string.ds_meetings_leave_confirm), destructive = true) {
            model.scope.work.launch {
                if (!model.leave(meeting.meetingId) && model.scope.current) {
                    store.showToast(activity.getString(R.string.ds_meetings_leave_failed), error = true)
                }
            }
        }.show()
    }
}
