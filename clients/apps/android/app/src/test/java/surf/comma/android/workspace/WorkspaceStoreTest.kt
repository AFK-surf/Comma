package surf.comma.android.workspace

import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config
import surf.comma.android.auth.AuthState
import surf.comma.android.auth.MemorySessions
import surf.comma.android.auth.TestAuthRepository
import surf.comma.android.auth.TestSessionCore
import surf.comma.android.auth.awaitState
import surf.comma.android.conversation.AuthConversationSessions
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue
import surf.comma.android.tasks.data.ServerTaskRepository
import surf.comma.android.tasks.files.TaskFilesModel

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class WorkspaceStoreTest {
    @Test fun `a reader that runs at once gets the Task each request asks for`() {
        val auth = TestAuthRepository(MemorySessions())
        val tasks = ServerTaskRepository(AuthConversationSessions(auth), null, io = Dispatchers.Unconfined)
        val store = WorkspaceStore(RuntimeEnvironment.getApplication(), auth, tasks, CommaApi(null))
        val asked = mutableListOf<String?>()
        // The shell reads the requests on the main thread's immediate dispatcher: a tap's request reaches it at once.
        val reader = CoroutineScope(Dispatchers.Unconfined).launch {
            var handled = store.openTask.value.reveal
            store.openTask.collect { open ->
                if (open.reveal == handled) return@collect
                handled = open.reveal
                asked += open.id
            }
        }
        try {
            store.openTask("a")
            store.openTask("b")
            assertEquals(listOf("a", "b"), asked)
            store.closeTask()
            assertNull("a reader that starts after the close finds no Task to show", store.openTask.value.id)
            store.openTask("c")
            store.openTask("c")
            assertEquals("a closed dock and the Task already open still show the Task asked for",
                listOf("a", "b", "c", "c"), asked)
        } finally {
            reader.cancel()
            tasks.close()
        }
    }

    @Test fun `workspaceCalls targets an isolated collaborative task group for taskFiles`() = runBlocking {
        val sessions = MemorySessions()
        val auth = TestAuthRepository(sessions, core = TestSessionCore(sessions), io = Dispatchers.Unconfined)
        auth.start()
        auth.awaitState<AuthState.Login>()
        auth.sendCode("alice@example.test")
        auth.awaitState<AuthState.Login> { it.challengeId != null }
        auth.verify("123456")
        auth.awaitState<AuthState.Connected>()

        val sent = mutableListOf<Pair<String, JSONObject>>()
        val core = object : CoreApi {
            override suspend fun call(name: String, params: JSONObject): Any? {
                sent += name to params
                return JSONObject().put("status", "ready").put("files", JSONArray())
            }
            override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> = emptyFlow()
        }
        val tasks = ServerTaskRepository(AuthConversationSessions(auth), null, io = Dispatchers.Unconfined)
        val store = WorkspaceStore(RuntimeEnvironment.getApplication(), auth, tasks, CommaApi(core)).apply { start() }
        try {
            val calls = store.workspaceCalls("g-collab-iso")
            assertNotNull(calls)
            assertEquals("g-collab-iso", calls!!.groupId)
            val model = TaskFilesModel(calls, "collab-1") {}
            model.load()
            val listCall = sent.single { it.first == "taskFiles.list" }.second
            assertEquals("g-collab-iso", listCall.getString("group"))
            assertEquals("collab-1", listCall.getString("conversation"))
        } finally {
            tasks.close()
        }
    }
}
