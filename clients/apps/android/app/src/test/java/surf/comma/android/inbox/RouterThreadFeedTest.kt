package surf.comma.android.inbox

import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.yield
import org.junit.Assert.assertEquals
import org.junit.Assert.assertSame
import org.junit.Test
import surf.comma.android.auth.ConversationScope
import surf.comma.android.conversation.RouterThreadList
import surf.comma.android.conversation.ThreadsStatus

// All identifiers below are invented test data.
class RouterThreadFeedTest {
    private fun scope(generation: Long, workspace: String = "wsp_test_1") =
        ConversationScope(generation, "usr_test_a", "grp_test_1", "cnv_test_main", workspace)

    private suspend fun settle() = repeat(10) { yield() }

    private fun list(unread: Int) = RouterThreadList(status = ThreadsStatus.READY, unreadThreadCount = unread)

    @Test fun `a renewed session keeps following the same Router Chat's threads`() = runBlocking {
        val lists = HashMap<Long, MutableStateFlow<RouterThreadList>>()
        val scopes = MutableStateFlow<ConversationScope?>(scope(1))
        val feed = RouterThreadFeed { scope, _ -> lists.getOrPut(scope.generation) { MutableStateFlow(list(1)) } }
        val job = launch { feed.follow(scopes) {} }
        settle()
        assertEquals(1, feed.list.unreadThreadCount)

        val renewed = scope(2)
        scopes.value = renewed
        settle()
        assertSame(renewed, feed.scope)
        // What the renewed session reads still shows.
        lists.getValue(2).value = list(4)
        settle()
        assertEquals(4, feed.list.unreadThreadCount)

        // Another Workspace drops the list at once.
        lists[3] = MutableStateFlow(RouterThreadList())
        scopes.value = scope(3, workspace = "wsp_test_2")
        settle()
        assertEquals(0, feed.list.unreadThreadCount)
        job.cancel()
    }

    @Test fun `Unread only reads the unread threads from the server, and a late value of the other read is dropped`() = runBlocking {
        val reads = mutableListOf<Boolean>()
        val all = MutableStateFlow(list(1))
        val unread = MutableStateFlow(list(1).copy(items = emptyList()))
        val unreadOnly = MutableStateFlow(false)
        val feed = RouterThreadFeed { _, only -> reads += only; if (only) unread else all }
        val job = launch { feed.follow(MutableStateFlow(scope(1)), unreadOnly) {} }
        settle()
        assertEquals(listOf(false), reads)
        unreadOnly.value = true
        settle()
        assertEquals(listOf(false, true), reads)
        assertEquals(true, feed.unreadOnly)
        unread.value = list(7)
        settle()
        assertEquals(7, feed.list.unreadThreadCount)
        // The list read without the filter is no longer followed.
        all.value = list(3)
        settle()
        assertEquals(7, feed.list.unreadThreadCount)
        job.cancel()
    }
}
