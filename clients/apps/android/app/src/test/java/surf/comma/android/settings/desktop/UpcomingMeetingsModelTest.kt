package surf.comma.android.settings.desktop

import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import java.time.Instant

class UpcomingMeetingsModelTest {
    private val nowMs = Instant.parse("2026-12-08T09:59:30Z").toEpochMilli()

    @Test
    fun parsesUpcomingMeetingAndEvaluatesDueWindow() {
        val json = JSONObject(
            """
            {
              "id": "gcal-1",
              "occurrenceKey": "gcal-1:2026-12-08T10:00:00Z",
              "title": "AFK All-Hands Meeting",
              "startAt": "2026-12-08T10:00:00Z",
              "endAt": "2026-12-08T10:30:00Z",
              "attendeeCount": 14,
              "meetingUrl": "https://meet.google.com/abc-defg-hij",
              "meetingPlatform": "google_meet",
              "meetCode": "abc-defg-hij",
              "htmlLink": "https://calendar.google.com/event?eid=1",
              "sourceToolkit": "googlecalendar",
              "organizerSelf": false,
              "botEligible": true
            }
            """.trimIndent(),
        )
        val meeting = UpcomingMeeting.read(json)!!
        assertEquals("AFK All-Hands Meeting", meeting.title)
        assertEquals(14, meeting.attendeeCount)
        assertTrue(meeting.isDue(nowMs))
        assertTrue(meeting.botEligible)

        val later = meeting.copy(
            startAt = "2026-12-08T11:00:00Z",
            endAt = "2026-12-08T11:30:00Z",
        )
        assertFalse(later.isDue(nowMs))

        val ended = meeting.copy(
            startAt = "2026-12-08T09:00:00Z",
            endAt = "2026-12-08T09:30:00Z",
        )
        assertFalse(ended.isDue(nowMs))
    }

    @Test
    fun matchesActiveBotByMeetCodeAndIgnoresEndedBot() {
        val meeting = UpcomingMeeting(
            id = "gcal-1",
            occurrenceKey = "gcal-1:2026-12-08T10:00:00Z",
            title = "AFK All-Hands Meeting",
            startAt = "2026-12-08T10:00:00Z",
            endAt = "2026-12-08T10:30:00Z",
            attendeeCount = 14,
            meetingUrl = "https://meet.google.com/abc-defg-hij",
            meetingPlatform = "google_meet",
            meetCode = "abc-defg-hij",
            htmlLink = null,
            sourceToolkit = "googlecalendar",
            organizerSelf = false,
            botEligible = true,
        )
        val activeBot = PersonalMeeting(
            meetingId = "mtg-1",
            groupId = "grp-1",
            status = "in_meeting",
            meetUrl = "https://meet.google.com/abc-defg-hij",
            meetCode = "ABC-DEFG-HIJ",
            title = "AFK All-Hands Meeting",
            botName = "Lin's Comma",
            conversationId = "cnv1_task_1",
            startedAt = null,
            endedAt = null,
            errorReason = null,
        )
        val endedBot = activeBot.copy(meetingId = "mtg-2", status = "ended")

        assertTrue(meeting.matchesBot(activeBot))
        assertFalse(meeting.matchesBot(endedBot))
        assertTrue(UpcomingMeeting.coversActiveBot(activeBot, listOf(meeting)))
        assertFalse(UpcomingMeeting.coversActiveBot(endedBot, listOf(meeting)))
        assertFalse(UpcomingMeeting.coversActiveBot(activeBot, emptyList()))
    }
}
