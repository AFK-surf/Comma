package surf.comma.android.conversation

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.UnconfinedTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Test
import surf.comma.android.auth.ConversationScope

// All identifiers below are invented test data.
@OptIn(ExperimentalCoroutinesApi::class)
class RouterReadSyncTest {
    private fun scope(workspace: String = "wsp_test_1", account: String = "usr_test_a", generation: Long = 1) =
        ConversationScope(generation, account, "grp_$workspace", "cnv_test_main", workspace)

    private fun message(seq: Long, role: ChatRole, id: String = "msg_test_$seq") =
        TimelineEntry.Message("m:$id", ChatMessage(
            messageId = id, seq = seq, role = role, actorType = if (role == ChatRole.USER) "user" else "agent", agentId = null,
            clientRequestId = null, replyToMessageId = null, threadRootMessageId = null, createdAt = null,
            parts = listOf(MessagePart.Text("words $seq")), attachments = emptyList(), refs = emptyList(), workspaceFiles = emptyList(),
        ))

    private fun state(vararg entries: TimelineEntry, scope: ConversationScope? = scope(), applied: String? = "main") =
        ConversationState(groupId = scope?.groupId, conversationId = scope?.conversationId, timeline = entries.toList(),
            appliedScope = applied, scope = scope)

    private class Server {
        val reads = mutableListOf<Triple<String, String, String>>()
        var fail = false
        /** A read for this group waits until [hold] completes. */
        var holdGroup: String? = null
        val hold = CompletableDeferred<Unit>()
        suspend fun read(group: String, messageId: String, readScope: String): Boolean {
            reads += Triple(group, messageId, readScope)
            // As a call already on the wire: it answers though the caller moved on.
            if (group == holdGroup) kotlinx.coroutines.withContext(kotlinx.coroutines.NonCancellable) { hold.await() }
            if (fail) throw IllegalStateException("offline")
            return true
        }
    }

    private fun TestScope.sync(server: Server) = RouterReadSync(backgroundScope, server::read)

    @Test fun `the main chat on screen confirms its newest Router reply once, never the member's own message`() =
        runTest(UnconfinedTestDispatcher()) {
            val server = Server()
            val sync = sync(server)
            val shown = state(message(1, ChatRole.ASSISTANT), message(2, ChatRole.ASSISTANT), message(3, ChatRole.USER))
            sync.update(shown, visible = true, showsAll = false)
            sync.update(shown, visible = true, showsAll = false)
            assertEquals(listOf(Triple("grp_wsp_test_1", "msg_test_2", "main")), server.reads)
        }

    @Test fun `closed, behind a thread page or with nothing committed, nothing is read`() = runTest(UnconfinedTestDispatcher()) {
        val server = Server()
        val sync = sync(server)
        sync.update(state(message(1, ChatRole.ASSISTANT)), visible = false, showsAll = false)
        // Not on the server yet: no place in the chat.
        sync.update(state(message(0, ChatRole.ASSISTANT, "local")), visible = true, showsAll = false)
        sync.update(state(message(1, ChatRole.USER)), visible = true, showsAll = false)
        assertEquals(emptyList<Any>(), server.reads)
    }

    @Test fun `showing thread replies inline reads the same reply again with all, once the window shows all`() =
        runTest(UnconfinedTestDispatcher()) {
            val server = Server()
            val sync = sync(server)
            sync.update(state(message(5, ChatRole.ASSISTANT)), visible = true, showsAll = false)
            // The setting changed, the window still the folded one: wait for it.
            sync.update(state(message(5, ChatRole.ASSISTANT)), visible = true, showsAll = true)
            sync.update(state(message(5, ChatRole.ASSISTANT), applied = "all"), visible = true, showsAll = true)
            assertEquals(listOf("main", "all"), server.reads.map { it.third })
            assertEquals(listOf("msg_test_5", "msg_test_5"), server.reads.map { it.second })
        }

    @Test fun `a failed read confirms nothing and is tried again on the next change`() = runTest(UnconfinedTestDispatcher()) {
        val server = Server().apply { fail = true }
        val sync = sync(server)
        val shown = state(message(5, ChatRole.ASSISTANT))
        sync.update(shown, visible = true, showsAll = false)
        assertNull(sync.lastConfirmed)
        server.fail = false
        sync.update(shown, visible = true, showsAll = false)
        assertEquals(2, server.reads.size)
        assertEquals("msg_test_5", sync.lastConfirmed?.messageId)
        sync.update(shown, visible = true, showsAll = false)
        assertEquals(2, server.reads.size)
    }

    @Test fun `another Workspace or account reads its own chat again, and a read still on its way for the old one confirms nothing`() =
        runTest(UnconfinedTestDispatcher()) {
            val server = Server()
            val sync = sync(server)
            sync.update(state(message(5, ChatRole.ASSISTANT)), visible = true, showsAll = false)
            server.holdGroup = "grp_wsp_test_2"
            val other = scope(workspace = "wsp_test_2")
            sync.update(state(message(5, ChatRole.ASSISTANT), scope = other), visible = true, showsAll = false)
            // Back before that read returned: the first Workspace is read again, the late answer counts for nothing.
            sync.update(state(message(5, ChatRole.ASSISTANT)), visible = true, showsAll = false)
            assertEquals("grp_wsp_test_1", sync.lastConfirmed?.groupId)
            server.hold.complete(Unit)
            assertEquals(listOf("grp_wsp_test_1", "grp_wsp_test_2", "grp_wsp_test_1"), server.reads.map { it.first })
            assertEquals("grp_wsp_test_1", sync.lastConfirmed?.groupId)
            server.holdGroup = null
            sync.update(state(message(5, ChatRole.ASSISTANT), scope = scope(account = "usr_test_b")), visible = true,
                showsAll = false)
            assertEquals(4, server.reads.size)
            // Signed out: nothing is kept.
            sync.update(state(scope = null), visible = true, showsAll = false)
            assertNull(sync.lastConfirmed)
        }
}
