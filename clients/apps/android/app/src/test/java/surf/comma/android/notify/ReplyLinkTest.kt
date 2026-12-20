package surf.comma.android.notify

import android.content.Intent
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import surf.comma.android.MainActivity
import surf.comma.android.chat.live.mapConversation
import surf.comma.android.conversation.TimelineEntry

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class ReplyLinkTest {
    private val context = RuntimeEnvironment.getApplication()

    @Test fun `a reply link survives the intent and brings the chat to the front`() {
        val link = ReplyLink(accountTag(ACCOUNT_A), CHAT, "m:msg_test_4")
        val intent = link.intent(context)
        assertEquals(MainActivity::class.java.name, intent.component?.className)
        assertTrue(intent.flags and Intent.FLAG_ACTIVITY_SINGLE_TOP != 0)
        assertEquals(link, ReplyLink.from(intent))
    }

    @Test fun `anything but a complete reply link is ignored`() {
        assertNull(ReplyLink.from(null))
        assertNull(ReplyLink.from(Intent(context, MainActivity::class.java)))
        assertNull(ReplyLink.from(Intent(ReplyLink.ACTION).putExtra("reply.account", accountTag(ACCOUNT_A))))
    }

    @Test fun `the link carries no account id and routes only to its own account and chat`() {
        val link = ReplyLink.of(ReplyNotice(ACCOUNT_A, CHAT, "Comma", "hi", "m:msg_test_4"))
        val extras = link.intent(context).extras!!
        assertFalse(extras.keySet().any { extras.getString(it)?.contains(ACCOUNT_A) == true })
        assertEquals("m:msg_test_4", link.targetFor(scope()))
        assertNull(link.targetFor(scope(account = ACCOUNT_B)))
        assertNull(link.targetFor(scope(chat = "cnv_test_other")))
        assertNull(link.targetFor(null))
    }

    @Test fun `a thread reply's link opens its thread, only in its own account and Workspace`() {
        val link = ReplyLink.of(ReplyNotice(ACCOUNT_A, CHAT, "Comma", "hi", "m:msg_test_9", threadRootMessageId = "msg_test_1",
            workspaceId = "wsp_test_1"))
        assertEquals(link, ReplyLink.from(link.intent(context)))
        val here = surf.comma.android.auth.ConversationScope(1, ACCOUNT_A, "grp_test_1", CHAT, "wsp_test_1")
        assertEquals("msg_test_1", link.threadFor(here))
        assertNull(link.threadFor(surf.comma.android.auth.ConversationScope(1, ACCOUNT_A, "grp_test_1", CHAT, "wsp_test_2")))
        assertNull(link.threadFor(surf.comma.android.auth.ConversationScope(1, ACCOUNT_B, "grp_test_1", CHAT, "wsp_test_1")))
        // A main-chat reply's link opens no thread.
        assertNull(ReplyLink.of(ReplyNotice(ACCOUNT_A, CHAT, "Comma", "hi", "m:msg_test_4")).threadFor(here))
    }

    @Test fun `a reply notice finds its thread from the reply itself or from its root's summary`() {
        val inline = userEntry(1).let { it.copy(message = it.message.copy()) }
        val reply = agentEntry(2).let { TimelineEntry.Message(it.key, it.message.copy(threadRootMessageId = "msg_test_1")) }
        assertEquals("msg_test_1", threadRootOf(listOf(inline, reply), "msg_test_2"))
        val folded = TimelineEntry.Message(inline.key, inline.message.copy(threadSummary = surf.comma.android.conversation
            .readThreadSummary(surf.comma.android.conversation.summaryJson(root = "msg_test_1"))))
        assertEquals("msg_test_1", threadRootOf(listOf(folded), "msg_test_9"))
        assertNull(threadRootOf(listOf(inline, agentEntry(3)), "msg_test_3"))
    }

    @Test fun `notification tags are per account and conversation`() {
        val tag = replyTag(accountTag(ACCOUNT_A), CHAT)
        assertEquals(accountTag(ACCOUNT_A), replyTagAccount(tag))
        assertNull(replyTagAccount("other"))
        assertNull(replyTagAccount(null))
    }

    @Test fun `a reply's entry key leads to its first row on the list`() {
        val timeline = mapConversation(state(userEntry(3), agentEntry(4, "first"), agentEntry(5, "second")))
        val row = timeline.entryRows.getValue("m:msg_test_4")
        assertEquals("first", timeline.rows.first { it.id == row }.text)
    }
}
