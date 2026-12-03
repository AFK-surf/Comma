package surf.comma.android.settings.desktop

import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import surf.comma.android.core.CoreError

/**
 * The cloud meeting bot's model on a fake core: Meet links are read as the desktop reads them, calls carry the
 * topic's group and the settings' revision, a full bot says so, and a page retired by a Workspace change sends nothing.
 */
// All identifiers, names and links below are invented test data.
class PersonalMeetingsModelTest {
    private val h = DesktopHarness()

    @After fun tearDown() = h.owner.cancel()

    private fun meeting(id: String, status: String, title: String? = "Weekly sync", conversation: String? = "cnv_$id") = json(
        "meetingId" to id, "groupId" to "grp_test_1", "provider" to "google_meet", "status" to status,
        "meetUrl" to "https://meet.google.com/abc-defg-hij", "meetCode" to "abc-defg-hij", "title" to title, "botName" to null,
        "conversationId" to conversation, "startedAt" to "2026-12-01T09:30:00Z", "endedAt" to null, "errorReason" to null)

    private fun value(workspace: String = "wsp_test", supported: Boolean = true, revision: Int = 4, meetings: List<JSONObject> = emptyList()) = json(
        "workspace" to workspace, "groupId" to "grp_test_1", "supported" to supported,
        "settings" to if (!supported) null else json("botName" to null, "effectiveBotName" to "Ada's Notetaker",
            "captionLanguage" to "auto", "calendarAutojoinMode" to "off", "preferLocalWhenDesktopActive" to true,
            "retainAudio" to true, "maxDurationSeconds" to 10_800, "maxActiveMeetings" to 1, "revision" to revision),
        "meetings" to JSONArray(meetings), "settingsError" to false, "meetingsError" to false)

    private fun followed(value: JSONObject): PersonalMeetingsModel {
        h.core.publish("personalMeetings", value)
        return PersonalMeetingsModel(h.scope).also { it.feed.follow() }
    }

    @Test
    fun meetLinksAndCodesBecomeOneCanonicalLink() {
        val canonical = "https://meet.google.com/abc-defg-hij"
        listOf(canonical, "meet.google.com/abc-defg-hij", "http://meet.google.com/ABC-DEFG-HIJ?authuser=1", "  abc-defg-hij ",
            "https://meet.google.com/abc-defg-hij/").forEach { assertEquals(it, canonical, GoogleMeet.normalize(it)) }
        listOf("", "abc-defg", "https://zoom.us/j/123", "https://meet.google.com/abcd-efg-hij", "https://meet.google.com.evil.test/abc-defg-hij",
            "https://example.test/?next=meet.google.com/abc-defg-hij").forEach { assertNull(it, GoogleMeet.normalize(it)) }
        assertEquals("a pasted invitation yields its link", canonical,
            GoogleMeet.find("Join the call:\nhttps://meet.google.com/abc-defg-hij\nOr dial +1 555 0100"))
        assertNull(GoogleMeet.find("no link here"))
    }

    @Test
    fun theTopicSaysTheActiveMeetingAndKeepsOtherWorkspacesOut() {
        val model = followed(value(meetings = listOf(meeting("mtg_new", "waiting_room"), meeting("mtg_old", "ended"))))
        assertEquals(true, model.supported)
        assertEquals("mtg_new", model.active?.meetingId)
        assertEquals(MeetingPhase.WAITING_ROOM, model.active?.phase)
        assertEquals(listOf("mtg_old"), model.recent.map { it.meetingId })
        assertFalse("one meeting at a time: the bot is busy", model.canInvite)
        assertEquals("Ada's Notetaker", model.settings?.effectiveBotName)
        assertTrue(h.core.subscribed.any { it.getString("topic") == "personalMeetings" && it.getString("prefer") == "wsp_test" })

        h.core.publish("personalMeetings", value(workspace = "wsp_elsewhere"))
        assertEquals("another Workspace's value is not shown", "mtg_new", model.active?.meetingId)
    }

    @Test
    fun teamWorkspacesHaveNoBot() {
        val model = followed(value(supported = false))
        assertEquals(false, model.supported)
        assertNull(model.active)
        assertFalse(model.canInvite)
    }

    @Test
    fun inviteSendsTheGroupLinkAndTitleAndAFullBotSaysSo() = runBlocking {
        val model = followed(value())
        h.core.on("personalMeetings.join") { meeting("mtg_1", "joining") }
        val joined = model.join("https://meet.google.com/abc-defg-hij", "  Design review  ")
        assertEquals("mtg_1", (joined as JoinOutcome.Joined).meeting.meetingId)
        val sent = h.core.called("personalMeetings.join").single()
        assertEquals("grp_test_1", sent.getString("groupId"))
        assertEquals("https://meet.google.com/abc-defg-hij", sent.getString("meetUrl"))
        assertEquals("Design review", sent.getString("title"))
        assertFalse("the call names its group, not a Workspace", sent.has("workspace"))

        model.join("https://meet.google.com/abc-defg-hij", " ")
        assertFalse("a blank title is left out", h.core.called("personalMeetings.join").last().has("title"))

        h.core.on("personalMeetings.join") { throw CoreError("personal_meeting_concurrency_limit", "busy", 429) }
        assertEquals(JoinOutcome.Limit, model.join("https://meet.google.com/abc-defg-hij", null))
        h.core.on("personalMeetings.join") { throw CoreError("upstream", "bad gateway", 502) }
        assertEquals(JoinOutcome.Failed, model.join("https://meet.google.com/abc-defg-hij", null))
        assertFalse(model.joining)
    }

    @Test
    fun settingsCarryTheirRevisionAndABlankNameGoesBackToTheDefault() = runBlocking {
        val model = followed(value(revision = 7))
        h.core.on("personalMeetings.updateSettings") { it }
        assertTrue(model.update(json("calendarAutojoinMode" to "external_only")))
        val sent = h.core.called("personalMeetings.updateSettings").last()
        assertEquals("grp_test_1", sent.getString("groupId"))
        assertEquals(7L, sent.getLong("revision"))
        assertEquals("external_only", sent.getString("calendarAutojoinMode"))
        assertFalse(sent.has("workspace"))

        assertTrue(model.rename("   "))
        assertTrue("a blank name clears it", h.core.called("personalMeetings.updateSettings").last().isNull("botName"))
        assertTrue(model.rename("  Minutes  "))
        assertEquals("Minutes", h.core.called("personalMeetings.updateSettings").last().getString("botName"))
    }

    @Test
    fun leavingIsAskedOnceAndARetiredPageSendsNothing() = runBlocking {
        val model = followed(value(meetings = listOf(meeting("mtg_live", "in_meeting"))))
        h.core.on("personalMeetings.leave") { json("meetingId" to "mtg_live", "status" to "leaving") }
        assertTrue(model.leave("mtg_live"))
        val asked = h.core.called("personalMeetings.leave").single()
        assertEquals("grp_test_1", asked.getString("groupId"))
        assertEquals("mtg_live", asked.getString("meetingId"))
        assertTrue(model.leaving.isEmpty())

        h.core.on("personalMeetings.leave") { throw CoreError("upstream", "bad gateway", 502) }
        assertFalse("a failed ask says so", model.leave("mtg_live"))

        h.switch()
        assertFalse(model.leave("mtg_live"))
        assertEquals(JoinOutcome.NotSent, model.join("https://meet.google.com/abc-defg-hij", null))
        assertFalse(model.update(json("retainAudio" to false)))
        assertEquals(2, h.core.called("personalMeetings.leave").size)
        assertTrue(h.core.called("personalMeetings.join").isEmpty())
        assertTrue(h.core.called("personalMeetings.updateSettings").isEmpty())
    }
}
