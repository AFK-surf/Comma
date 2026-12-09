package surf.comma.android.settings.desktop

import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import surf.comma.android.core.CoreError

/**
 * Google Meet links as the desktop accepts them: a full link (with or without the scheme) or a bare meeting code,
 * always sent as `https://meet.google.com/<code>`.
 */
internal object GoogleMeet {
    private val CODE = Regex("^[a-z]{3}-[a-z]{4}-[a-z]{3}$", RegexOption.IGNORE_CASE)
    private val LINK = Regex("^(?:https?://)?meet\\.google\\.com/([a-z]{3}-[a-z]{4}-[a-z]{3})(?:[/?#].*)?$", RegexOption.IGNORE_CASE)
    private val IN_TEXT = Regex("(?:https?://)?meet\\.google\\.com/([a-z]{3}-[a-z]{4}-[a-z]{3})(?![a-z])", RegexOption.IGNORE_CASE)

    /** The canonical link for [raw], or null when it is neither a Meet link nor a meeting code. */
    fun normalize(raw: String): String? {
        val text = raw.trim()
        if (text.isEmpty()) return null
        val code = if (CODE.matches(text)) text else LINK.matchEntire(text)?.groupValues?.get(1) ?: return null
        return "https://meet.google.com/${code.lowercase()}"
    }

    /** The first Meet link in a longer text, such as a pasted invitation; else [text] itself when it is one. */
    fun find(text: String): String? =
        normalize(text) ?: IN_TEXT.find(text)?.groupValues?.get(1)?.let { "https://meet.google.com/${it.lowercase()}" }

    /** The link as shown: without the scheme. */
    fun shown(link: String): String = link.removePrefix("https://").removePrefix("http://")
}

/** Where a cloud bot is in its meeting, as the core reports it (it folds `provisioning`/`scheduled`/`active` in). */
internal enum class MeetingPhase {
    JOINING, WAITING_ROOM, IN_MEETING, LEAVING, ENDED, FAILED;

    val active: Boolean get() = this != ENDED && this != FAILED

    companion object {
        fun of(status: String?): MeetingPhase = when (status) {
            "joining", "provisioning", "scheduled" -> JOINING
            "waiting_room" -> WAITING_ROOM
            "in_meeting", "active" -> IN_MEETING
            "leaving" -> LEAVING
            "failed", "error", "rejected", "denied", "timed_out" -> FAILED
            else -> ENDED
        }
    }
}

/** One cloud bot session of the `personalMeetings` topic. */
internal data class PersonalMeeting(
    val meetingId: String,
    val groupId: String?,
    val status: String,
    val meetUrl: String?,
    val meetCode: String?,
    val title: String?,
    val botName: String?,
    val conversationId: String?,
    val startedAt: String?,
    val endedAt: String?,
    val errorReason: String?,
) {
    val phase: MeetingPhase get() = MeetingPhase.of(status)

    /** What the meeting is called: its title, else its code, else its link. */
    val name: String? get() = title ?: meetCode ?: meetUrl?.let(GoogleMeet::shown)

    companion object {
        fun read(json: JSONObject): PersonalMeeting? {
            val id = json.string("meetingId") ?: return null
            return PersonalMeeting(id, json.string("groupId"), json.string("status") ?: "joining", json.string("meetUrl"),
                json.string("meetCode"), json.string("title"), json.string("botName"), json.string("conversationId"),
                json.string("startedAt"), json.string("endedAt"), json.string("errorReason"))
        }
    }
}

/** The member's cloud bot settings (core `PersonalMeetingSettings`). */
internal data class PersonalMeetingSettings(
    val enabled: Boolean = false,
    val botName: String?,
    val effectiveBotName: String,
    val captionLanguage: String,
    val calendarAutojoinMode: String,
    val preferLocalWhenDesktopActive: Boolean,
    val retainAudio: Boolean,
    val maxActiveMeetings: Int,
    val revision: Long,
) {
    companion object {
        fun read(json: JSONObject?): PersonalMeetingSettings? = json?.let {
            PersonalMeetingSettings(
                enabled = it.optBoolean("enabled", false),
                botName = it.string("botName"),
                effectiveBotName = it.string("effectiveBotName") ?: "Comma",
                captionLanguage = it.string("captionLanguage") ?: "auto",
                calendarAutojoinMode = it.string("calendarAutojoinMode") ?: "off",
                preferLocalWhenDesktopActive = it.optBoolean("preferLocalWhenDesktopActive", true),
                retainAudio = it.optBoolean("retainAudio", true),
                maxActiveMeetings = it.optInt("maxActiveMeetings", 1).coerceAtLeast(1),
                revision = it.optLong("revision", 0),
            )
        }

        /** The calendar auto-join modes the server knows, in the order the menu lists them. */
        val AUTOJOIN_MODES = listOf("off", "selected", "organized_by_me", "external_only", "all_non_solo")

        /** Caption languages (BCP-47) the server knows; `auto` follows the account. */
        val CAPTION_LANGUAGES = listOf("auto", "en-US", "en-GB", "cmn-Hans-CN", "cmn-Hant-TW", "ja-JP", "ko-KR", "fr-FR", "de-DE",
            "es-ES", "es-MX", "ru-RU")
    }
}

/** How inviting the bot went. */
internal sealed interface JoinOutcome {
    data class Joined(val meeting: PersonalMeeting) : JoinOutcome
    /** The bot is already in as many meetings as it may be. */
    data object Limit : JoinOutcome
    data object Failed : JoinOutcome
    /** The page retired or another invitation is under way: nothing was sent. */
    data object NotSent : JoinOutcome
}

/**
 * The member's cloud meeting bot in one personal Workspace: the core's `personalMeetings` topic (settings, the bot's
 * meetings) and its calls. Team and guest Workspaces read as unsupported, and the core asks the server nothing for
 * them. The core refreshes the list every 5 s only while a meeting is active and someone follows the topic.
 */
internal class PersonalMeetingsModel(val scope: WorkspaceScope) {
    val feed = WorkspaceTopic(scope, "personalMeetings", json("prefer" to scope.workspaceId), workspaceField = true)

    /** Null until the topic has said; false for team and guest Workspaces. */
    val supported: Boolean? get() = feed.value?.optBoolean("supported")
    val groupId: String get() = feed.value?.string("groupId") ?: scope.groupId
    val settings: PersonalMeetingSettings? get() = PersonalMeetingSettings.read(feed.value?.optJSONObject("settings"))
    val meetings: List<PersonalMeeting> get() = feed.value?.objects("meetings").orEmpty().mapNotNull(PersonalMeeting::read)
    val settingsError: Boolean get() = feed.value?.optBoolean("settingsError") == true
    val meetingsError: Boolean get() = feed.value?.optBoolean("meetingsError") == true

    /** The meeting the bot is in or on its way in or out of; the newest first. */
    val active: PersonalMeeting? get() = meetings.firstOrNull { it.phase.active }
    val recent: List<PersonalMeeting> get() = meetings.filterNot { it.phase.active }
    /** Whether the bot may take another meeting now. */
    val canInvite: Boolean get() = supported == true && meetings.count { it.phase.active } < (settings?.maxActiveMeetings ?: 1)

    /** The meetings asked to leave whose answer has not come; their leave button waits. */
    var leaving: Set<String> = emptySet()
        private set
    var joining = false
        private set

    /** Sends the bot into [meetUrl] (already [GoogleMeet.normalize]d). */
    suspend fun join(meetUrl: String, title: String?): JoinOutcome {
        if (!scope.current || joining) return JoinOutcome.NotSent
        joining = true
        scope.changed()
        return try {
            val params = json("groupId" to groupId, "meetUrl" to meetUrl)
            title?.trim()?.takeIf { it.isNotEmpty() }?.let { params.put("title", it.take(MAX_TITLE)) }
            val answer = scope.call("personalMeetings.join", params, workspaceParameter = false) as? JSONObject
            answer?.let(PersonalMeeting::read)?.let { JoinOutcome.Joined(it) } ?: JoinOutcome.Failed
        } catch (e: CancellationException) {
            JoinOutcome.NotSent
        } catch (e: CoreError) {
            if (e.code == "personal_meeting_concurrency_limit" || e.status == 429) JoinOutcome.Limit else JoinOutcome.Failed
        } catch (e: Exception) {
            JoinOutcome.Failed
        } finally {
            joining = false
            scope.changed()
        }
    }

    /** Asks the bot to leave [meetingId]; false when the ask did not go through. */
    suspend fun leave(meetingId: String): Boolean {
        if (!scope.current || meetingId in leaving) return false
        leaving = leaving + meetingId
        scope.changed()
        return try {
            scope.call("personalMeetings.leave", json("groupId" to groupId, "meetingId" to meetingId), workspaceParameter = false)
            true
        } catch (e: CancellationException) {
            false
        } catch (e: Exception) {
            false
        } finally {
            leaving = leaving - meetingId
            scope.changed()
        }
    }

    /**
     * Changes settings: [changes] holds only the fields that change, as the call names them. The settings' revision
     * goes with them, so a change made elsewhere since is not overwritten. Failure is the page's error.
     */
    suspend fun update(changes: JSONObject): Boolean {
        val params = JSONObject(changes.toString()).put("groupId", groupId)
        settings?.let { params.put("revision", it.revision) }
        return scope.perform("personalMeetings.updateSettings", params, workspaceParameter = false) != null
    }

    /** A blank name goes back to the default one. */
    suspend fun rename(name: String): Boolean = update(json("botName" to name.trim().takeIf { it.isNotEmpty() }?.take(MAX_BOT_NAME)))

    suspend fun refresh() {
        try {
            scope.call("personalMeetings.refresh", json("prefer" to scope.workspaceId), workspaceParameter = false)
        } catch (e: CancellationException) {
            Unit
        } catch (e: Exception) {
            Unit
        }
    }

    companion object {
        const val MAX_TITLE = 200
        const val MAX_BOT_NAME = 60
    }
}

/**
 * Whether [workspace] can have a cloud meeting bot: a personal (`standard`) Workspace, which older servers send
 * without a kind. Team and guest Workspaces cannot; the core says the same as `supported: false`.
 */
internal fun hasMeetingBot(workspace: surf.comma.android.auth.Workspace): Boolean =
    workspace.kind == null || workspace.kind == "standard"
