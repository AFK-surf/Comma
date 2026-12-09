package surf.comma.android.settings.desktop

import android.content.Context
import java.time.Instant
import kotlin.math.ceil
import kotlin.math.floor
import kotlinx.coroutines.CancellationException
import org.json.JSONObject
import surf.comma.android.R

/** One upcoming or in-progress calendar meeting from the core's `upcomingMeetings` topic. */
internal data class UpcomingMeeting(
    val id: String,
    val occurrenceKey: String,
    val title: String,
    val startAt: String,
    val endAt: String,
    val attendeeCount: Int,
    val meetingUrl: String?,
    val meetingPlatform: String?,
    val meetCode: String?,
    val htmlLink: String?,
    val sourceToolkit: String,
    val organizerSelf: Boolean,
    val botEligible: Boolean,
) {
    val startMs: Long? get() = parseEpochMs(startAt)
    val endMs: Long? get() = parseEpochMs(endAt)
    val joinTargetUrl: String? get() = meetingUrl ?: htmlLink

    fun isDue(nowMs: Long, leadMs: Long = DEFAULT_LEAD_MS): Boolean {
        val start = startMs ?: return false
        val end = endMs ?: return false
        return end > nowMs && start - nowMs <= leadMs
    }

    fun countdownText(context: Context, nowMs: Long): String {
        val start = startMs ?: return context.getString(R.string.ds_upcoming_meeting_now)
        val diffMs = start - nowMs
        if (diffMs > 0L) {
            if (diffMs < 60_000L) return context.getString(R.string.ds_upcoming_meeting_in_less_than_min)
            val totalMinutes = ceil(diffMs.toDouble() / 60_000.0).toInt()
            if (totalMinutes >= 60) {
                val hours = totalMinutes / 60
                val minutes = totalMinutes % 60
                return context.getString(R.string.ds_upcoming_meeting_in_hours_minutes, hours, minutes)
            }
            return context.getString(R.string.ds_upcoming_meeting_in_minutes, totalMinutes)
        }
        val startedMinutes = floor((-diffMs).toDouble() / 60_000.0).toInt()
        if (startedMinutes < 1) return context.getString(R.string.ds_upcoming_meeting_now)
        return context.getString(R.string.ds_upcoming_meeting_started_minutes_ago, startedMinutes)
    }

    fun metaLine(context: Context, nowMs: Long): String {
        val countdown = countdownText(context, nowMs)
        return when {
            attendeeCount > 1 -> "$countdown • ${context.getString(R.string.ds_upcoming_meeting_people_invited, attendeeCount)}"
            attendeeCount == 1 -> "$countdown • ${context.getString(R.string.ds_upcoming_meeting_one_person_invited)}"
            else -> countdown
        }
    }

    fun joinLabel(context: Context): String {
        if (meetingUrl == null) return context.getString(R.string.ds_upcoming_meeting_open_calendar)
        return when (meetingPlatform) {
            "google_meet" -> context.getString(R.string.ds_upcoming_meeting_join_google_meet)
            "zoom" -> context.getString(R.string.ds_upcoming_meeting_join_zoom)
            "teams" -> context.getString(R.string.ds_upcoming_meeting_join_teams)
            "lark" -> context.getString(R.string.ds_upcoming_meeting_join_lark)
            else -> context.getString(R.string.ds_upcoming_meeting_join_generic)
        }
    }

    fun matchesBot(bot: PersonalMeeting): Boolean {
        if (!bot.phase.active) return false
        val code = meetCode?.lowercase()
        val botCode = bot.meetCode?.lowercase()
        if (code != null && botCode != null && code == botCode) return true
        val url = meetingUrl?.lowercase()
        val botUrl = bot.meetUrl?.lowercase()
        return url != null && botUrl != null && url == botUrl
    }

    companion object {
        const val DEFAULT_LEAD_MS = 15 * 60_000L

        /**
         * Returns true when [dueMeetings] already contains a bot-eligible upcoming reminder
         * covering [bot], so Home avoids inserting a duplicate `MeetingBotBar`.
         */
        fun coversActiveBot(bot: PersonalMeeting, dueMeetings: List<UpcomingMeeting>): Boolean {
            if (!bot.phase.active) return false
            return dueMeetings.any { it.botEligible && it.meetingUrl != null && it.matchesBot(bot) }
        }

        fun parseEpochMs(iso: String): Long? = try {
            Instant.parse(iso).toEpochMilli()
        } catch (_: Exception) {
            null
        }

        fun read(json: JSONObject): UpcomingMeeting? {
            val id = json.string("id") ?: return null
            val startAt = json.string("startAt") ?: return null
            val endAt = json.string("endAt") ?: return null
            return UpcomingMeeting(
                id = id,
                occurrenceKey = json.string("occurrenceKey") ?: "$id:$startAt",
                title = json.string("title") ?: "Meeting",
                startAt = startAt,
                endAt = endAt,
                attendeeCount = json.optInt("attendeeCount", 0).coerceAtLeast(0),
                meetingUrl = json.string("meetingUrl"),
                meetingPlatform = json.string("meetingPlatform"),
                meetCode = json.string("meetCode"),
                htmlLink = json.string("htmlLink"),
                sourceToolkit = json.string("sourceToolkit") ?: "googlecalendar",
                organizerSelf = json.optBoolean("organizerSelf", false),
                botEligible = json.optBoolean("botEligible", false),
            )
        }
    }
}

/**
 * Upcoming calendar meetings for one signed-in workspace: subscribes to the core's
 * `upcomingMeetings` topic (3-minute bounded refresh) and supports dismissal and bot dispatch.
 */
internal class UpcomingMeetingsModel(val scope: WorkspaceScope) {
    val feed = WorkspaceTopic(scope, "upcomingMeetings", json("prefer" to scope.workspaceId), workspaceField = true)

    val calendarConnected: Boolean get() = feed.value?.optBoolean("calendarConnected") == true
    val meetings: List<UpcomingMeeting> get() = feed.value?.objects("meetings").orEmpty().mapNotNull(UpcomingMeeting::read)
    val dismissedKeys: Set<String>
        get() {
            val arr = feed.value?.optJSONArray("dismissedKeys") ?: return emptySet()
            return buildSet {
                for (i in 0 until arr.length()) {
                    arr.optString(i)?.takeIf { it.isNotEmpty() }?.let(::add)
                }
            }
        }

    var localDismissed: Set<String> = emptySet()
        private set
    var sendingOccurrenceKey: String? = null
        private set

    fun dueMeetings(nowMs: Long): List<UpcomingMeeting> {
        val dismissed = dismissedKeys + localDismissed
        return meetings.filter { it.occurrenceKey !in dismissed && it.isDue(nowMs) }
    }

    suspend fun dismiss(occurrenceKey: String) {
        localDismissed = localDismissed + occurrenceKey
        scope.changed()
        try {
            scope.call("upcomingMeetings.dismiss", json("occurrenceKey" to occurrenceKey), workspaceParameter = false)
        } catch (e: CancellationException) {
            throw e
        } catch (_: Exception) {
            Unit
        }
    }

    suspend fun sendBot(meeting: UpcomingMeeting, botModel: PersonalMeetingsModel): JoinOutcome {
        val url = meeting.meetingUrl ?: return JoinOutcome.NotSent
        if (sendingOccurrenceKey != null) return JoinOutcome.NotSent
        sendingOccurrenceKey = meeting.occurrenceKey
        scope.changed()
        return try {
            if (botModel.settings?.enabled == false) {
                botModel.update(json("enabled" to true))
            }
            botModel.join(url, meeting.title)
        } finally {
            if (sendingOccurrenceKey == meeting.occurrenceKey) sendingOccurrenceKey = null
            scope.changed()
        }
    }
}
