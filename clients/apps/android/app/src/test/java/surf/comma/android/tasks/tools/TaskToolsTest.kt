package surf.comma.android.tasks.tools

import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import surf.comma.android.conversation.ChatViewReader
import surf.comma.android.conversation.scope
import surf.comma.android.core.CoreApi
import surf.comma.android.core.CoreError
import surf.comma.android.core.TopicValue
import surf.comma.android.remote.RemoteBrowser
import surf.comma.android.tasks.coding.CodingRepo
import surf.comma.android.tasks.coding.CodingReview
import surf.comma.android.tasks.coding.NewTaskChoiceStore
import surf.comma.android.tasks.coding.NewTaskForm
import surf.comma.android.tasks.coding.RepositoryOwner
import surf.comma.android.tasks.coding.RepositoryPicker
import surf.comma.android.tasks.files.TaskFilesModel
import surf.comma.android.workspace.CommaApi
import surf.comma.android.workspace.WorkspaceCalls

/**
 * The Task tools' contracts with the client core: which calls they make with which arguments, what a page keeps of an
 * answer, and that an answer for an account or Workspace no longer shown changes nothing.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class TaskToolsTest {
    private class Core : CoreApi {
        val calls = mutableListOf<Pair<String, JSONObject>>()
        var answer: suspend (String, JSONObject) -> Any? = { _, _ -> null }
        /** The values of each topic, by its name; none by default. */
        var topics: (String) -> Flow<TopicValue<Any?>> = { emptyFlow() }

        override suspend fun call(name: String, params: JSONObject): Any? {
            calls += name to JSONObject(params.toString())
            return answer(name, params)
        }

        @Suppress("UNCHECKED_CAST")
        override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> =
            topics(topic.getString("topic")) as Flow<TopicValue<T>>

        fun named(name: String) = calls.filter { it.first == name }.map { it.second }
    }

    private var current = true
    private fun calls(core: Core) = WorkspaceCalls(CommaApi(core), "wsp_1", "grp_1") { current }

    private fun file(conversation: String, message: String, index: Int, name: String) = JSONObject()
        .put("conversation_id", conversation).put("message_id", message).put("index", index).put("file_name", name)
        .put("size", 12).put("mime_type", "image/png")

    // MARK: Task files

    @Test
    fun taskFilesKeepOnlyThisTasksFilesAndAppendTheNextPageWithoutRepeats() = runBlocking {
        val core = Core()
        var page = 0
        core.answer = { name, _ ->
            assertEquals("taskFiles.list", name)
            page++
            if (page == 1) JSONObject().put("status", "ready").put("nextCursor", "c2")
                .put("files", JSONArray().put(file("task", "m1", 0, "a.png")).put(file("other", "m9", 0, "x.png")))
            else JSONObject().put("status", "ready").put("nextCursor", JSONObject.NULL)
                .put("files", JSONArray().put(file("task", "m1", 0, "a.png")).put(file("task", "m2", 1, "b.txt")))
        }
        val model = TaskFilesModel(calls(core), "task") {}
        model.load()
        assertEquals(listOf("task/m1/0"), model.state.value.files.map { it.id })
        assertEquals("c2", model.state.value.cursor)
        model.load(more = true)
        assertEquals(listOf("task/m1/0", "task/m2/1"), model.state.value.files.map { it.id })
        assertNull(model.state.value.cursor)
        val params = core.named("taskFiles.list")
        assertEquals("grp_1", params[0].getString("group"))
        assertEquals("task", params[0].getString("conversation"))
        assertFalse(params[0].has("cursor"))
        assertEquals("c2", params[1].getString("cursor"))
        // Without a cursor there is no further page to ask for.
        model.load(more = true)
        assertEquals(2, core.named("taskFiles.list").size)
    }

    @Test
    fun taskFilesSayWhenOlderFilesAreStillIndexedAndWhenTheIndexFailed() = runBlocking {
        val core = Core()
        core.answer = { _, _ -> JSONObject().put("status", "indexing").put("files", JSONArray()) }
        val model = TaskFilesModel(calls(core), "task") {}
        model.load()
        assertTrue(model.state.value.indexing)
        assertNull(model.state.value.failed)
        core.answer = { _, _ -> JSONObject().put("status", "error").put("files", JSONArray()) }
        model.load()
        assertFalse(model.state.value.indexing)
        assertEquals(TaskFilesModel.Failure.Unavailable, model.state.value.failed)
    }

    @Test
    fun addingAFileToContextStagesItsReferenceAndAnAnswerAfterTheScopeEndedIsDropped() = runBlocking {
        val core = Core()
        core.answer = { _, _ -> JSONObject().put("status", "ready").put("files", JSONArray().put(file("task", "m1", 2, "a.png"))) }
        val staged = mutableListOf<JSONArray>()
        val model = TaskFilesModel(calls(core), "task") { staged += it }
        model.load()
        assertTrue(model.attach(model.state.value.files.single()))
        val reference = staged.single().getJSONObject(0)
        assertEquals("task", reference.getString("conversationId"))
        assertEquals("m1", reference.getString("messageId"))
        assertEquals(2, reference.getInt("index"))
        assertEquals("a.png", reference.getString("name"))
        assertEquals(12L, reference.getLong("size"))
        // Another account or Workspace: the next page's answer does not reach this page.
        core.answer = { _, _ -> current = false; JSONObject().put("status", "ready").put("files", JSONArray()) }
        try { model.load() } catch (_: kotlinx.coroutines.CancellationException) {}
        assertEquals(1, model.state.value.files.size)
        assertFalse(model.attach(model.state.value.files.single()))
        assertEquals(1, staged.size)
    }

    @Test
    fun theNameFilterSearchesOnlyTheLoadedNames() {
        val files = listOf("Report.PDF", "notes.txt").mapIndexed { index, name ->
            surf.comma.android.tasks.files.TaskFile("t", "m", index, name, 1, null, 0.0)
        }
        assertEquals(listOf("Report.PDF"), TaskFilesModel.filter(files, " report ").map { it.name })
        assertEquals(2, TaskFilesModel.filter(files, "").size)
    }

    // MARK: Code review

    @Test
    fun aCommitsChangesKeepTheBranchsPullRequestAndMergeNamesTheReviewedHead() = runBlocking {
        val core = Core()
        core.answer = { name, params ->
            when (name) {
                "coding.session" -> JSONObject().put("state", "ready")
                "coding.changes" -> if (params.has("commit")) JSONObject().put("files", JSONArray())
                else JSONObject().put("files", JSONArray().put(JSONObject().put("path", "a.kt")))
                    .put("commits", JSONArray().put(JSONObject().put("sha", "a".repeat(40)).put("title", "Fix")))
                    .put("pullRequest", JSONObject().put("number", 7).put("headSha", "b".repeat(40)).put("state", "open").put("title", "PR"))
                else -> JSONObject()
            }
        }
        val review = CodingReview(calls(core), "task")
        review.load()
        assertEquals("PR", review.prTitle)
        review.select("a".repeat(40))
        assertEquals("a".repeat(40), core.named("coding.changes").last().getString("commit"))
        assertEquals(7, review.pullRequest?.getInt("number"))
        assertTrue(review.files.isEmpty())
        review.merge(7, "b".repeat(40))
        val merge = core.named("coding.mergePullRequest").single()
        assertEquals(7, merge.getInt("number"))
        assertEquals("b".repeat(40), merge.getString("headSha"))
        assertEquals("wsp_1", merge.getString("workspaceId"))
        // After the merge the page reads the whole branch again.
        assertFalse(core.named("coding.changes").last().has("commit"))
    }

    @Test
    fun aNewPullRequestSaysWhetherItIsADraftAnEditedOneDoesNot() = runBlocking {
        val core = Core()
        core.answer = { name, _ -> if (name == "coding.changes") JSONObject().put("files", JSONArray()) else JSONObject() }
        val review = CodingReview(calls(core), "task")
        review.loadChanges()
        review.prTitle = "Title"
        review.prDraft = false
        assertTrue(review.savePullRequest())
        assertEquals(false, core.named("coding.pullRequest").single().getBoolean("draft"))
        core.answer = { name, _ ->
            if (name == "coding.changes") JSONObject().put("files", JSONArray()).put("pullRequest", JSONObject().put("state", "open"))
            else JSONObject()
        }
        review.loadChanges()
        review.prTitle = "Edited"
        assertTrue(review.savePullRequest())
        val update = core.named("coding.updatePullRequest").single()
        assertEquals("Edited", update.getString("title"))
        assertFalse(update.has("draft"))
    }

    @Test
    fun aLateAnswerForAnEarlierCommitDoesNotShowUnderTheCurrentOne() = runBlocking {
        val core = Core()
        val answers = mutableMapOf<String, CompletableDeferred<Unit>>()
        core.answer = { name, params ->
            if (name != "coding.changes") JSONObject()
            else {
                val commit = params.optString("commit")
                answers.getOrPut(commit) { CompletableDeferred() }.await()
                JSONObject().put("files", JSONArray().put(JSONObject().put("path", "$commit.kt")))
            }
        }
        val review = CodingReview(calls(core), "task")
        answers[""] = CompletableDeferred(Unit)
        review.load()
        // The member picks commit a, then commit b before a's changes came back; b answers first.
        val first = launch(Dispatchers.Unconfined) { review.select("a") }
        val second = launch(Dispatchers.Unconfined) { review.select("b") }
        answers.getValue("b").complete(Unit)
        answers.getValue("a").complete(Unit)
        first.join()
        second.join()
        assertEquals("b", review.selection)
        assertEquals(listOf("b.kt"), review.files.map { it.getString("path") })
    }

    @Test
    fun onlyAnHttpsTerminalLinkOpens() {
        assertEquals("https://term.example/s", CodingReview.terminalLink(JSONObject().put("url", "https://term.example/s")))
        assertNull(CodingReview.terminalLink(JSONObject().put("url", "http://term.example/s")))
        assertNull(CodingReview.terminalLink(JSONObject().put("url", "javascript:alert(1)")))
    }

    // MARK: New task

    private fun form(
        core: Core,
        workspaceKind: String? = null,
        choiceStore: NewTaskChoiceStore = NewTaskChoiceStore.memory(),
    ) = NewTaskForm(
        WorkspaceCalls(CommaApi(core), "wsp_1", "grp_1", workspaceKind) { current },
        NewTaskForm.Labels("Cloud computer", "Write code", "Default", "Unavailable", "Comma built-in"),
        choiceStore,
    )

    private fun models() = TopicValue.Value<JSONObject?>(JSONObject().put("workspace", "wsp_1").put("catalog", JSONObject())
        .put("models", JSONArray().put(JSONObject().put("id", "gpt").put("name", "GPT").put("serving", JSONArray().put("p1"))))
        .put("profiles", JSONArray()))

    @Test
    fun theFirstOnlineComputerIsChosenAndOfflineOnesCannotStart() {
        val form = form(Core())
        form.modelsChanged(models())
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray()
            .put(JSONObject().put("id", "st_off").put("name", "Old").put("link", JSONObject().put("state", "offline")))
            .put(JSONObject().put("id", "st_on").put("name", "Mac").put("link", JSONObject().put("state", "online"))))))
        assertEquals("st_on", form.environmentId)
        assertFalse(form.environments.first { it.id == "st_off" }.online)
        form.chooseEnvironment("st_off")
        form.text = "Do it"
        assertFalse(form.canStart)
        // A later presence update keeps the member's choice.
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        assertEquals("st_off", form.environmentId)
    }

    @Test
    fun aCodingTaskNamesItsRepositoryBranchAndAccountAndARetryKeepsItsKey() = runBlocking {
        val core = Core()
        val form = form(core)
        val shown = models().value!!.put("sandboxTaskRuns", JSONArray()
            .put(JSONObject().put("runtime", "codex").put("accountId", "p1").put("accountName", "Me"))
            .put(JSONObject().put("runtime", "codex").put("accountId", "p1").put("accountName", "Me").put("model", "gpt").put("modelName", "GPT"))
            .put(JSONObject().put("runtime", "claude")))
        form.modelsChanged(TopicValue.Value<JSONObject?>(shown))
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        form.chooseEnvironment("sandbox")
        form.selectRepository(CodingRepo("acme", "app", "main"))
        form.branch = "dev"
        form.text = "  Fix the bug  "
        form.runId = form.runs.first { it.model == "gpt" }.id
        assertTrue(form.canStart)
        core.answer = { _, _ -> throw CoreError("unavailable", "Network") }
        assertNull(form.start())
        val first = core.named("coding.start").single()
        assertEquals("Fix the bug", first.getString("text"))
        assertEquals("acme", first.getJSONObject("repo").getString("owner"))
        assertEquals("dev", first.getJSONObject("repo").getString("baseRef"))
        assertEquals("p1", first.getString("accountId"))
        assertEquals("codex", first.getJSONObject("model").getString("provider"))
        assertEquals("gpt", first.getJSONObject("model").getString("model"))
        // An ambiguous failure may have made the Task: the retry names the same key.
        core.answer = { _, _ -> JSONObject().put("taskId", "task_9") }
        assertEquals("task_9", form.start())
        assertEquals(first.getString("key"), core.named("coding.start")[1].getString("key"))
        // Made once, it is not made again.
        assertEquals("task_9", form.start())
        assertEquals(2, core.named("coding.start").size)
    }

    @Test
    fun aSandboxIsOfferedNoRuntimeWithoutAnAccountItCanRunOn() {
        val form = form(Core())
        val shown = models().value!!.put("agents", JSONObject().put("task_place", JSONObject()
            .put("place", JSONObject().put("kind", "salix")).put("sandboxes", true)))
            .put("sandboxTaskRuns", JSONArray().put(JSONObject().put("runtime", "codex")))
        form.modelsChanged(TopicValue.Value<JSONObject?>(shown))
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        assertTrue(form.environments.none { it.id == NewTaskForm.RETIRED_PLAIN_SANDBOX })
        form.chooseEnvironment(NewTaskForm.SANDBOX)
        // Claude Code has no subscription, and nothing Salix lends the sandbox runs it.
        assertEquals(listOf("codex"), form.runs.map { it.runtime })
    }

    @Test
    fun aMonoidWorkspaceRoutesStationsModelsAndRestoresRememberedChoice() = runBlocking {
        val core = Core()
        val store = NewTaskChoiceStore.memory()
        val form = form(core, choiceStore = store)
        form.modelsChanged(models())
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        val stillfailPayload = TopicValue.Value<JSONObject?>(JSONObject().put("stations", JSONArray()
            .put(JSONObject().put("id", "sf_1").put("name", "AFK").put("workspace", "AFK").put("station", "tokyo")
                .put("connected", true).put("connectedAt", "2026-12-01T00:00:00Z")
                .put("stations", JSONArray()
                    .put(JSONObject().put("id", "st_us").put("name", "us-west"))
                    .put(JSONObject().put("id", "st_jp").put("name", "tokyo")))
                .put("taskModels", JSONObject()
                    .put("claude", JSONArray().put("claude-opus-4-6"))
                    .put("codex", JSONArray())))
            .put(JSONObject().put("id", "sf_off").put("workspace", "Lab").put("connected", false).put("connectedAt", "2026-12-01T00:00:00Z"))
            .put(JSONObject().put("id", "sf_wait").put("workspace", "Pending").put("connected", false))))
        form.stillfailChanged(stillfailPayload)

        assertEquals(listOf("st_jp", "st_us"), form.stillfailStations.first().stationChoices?.map { it.id })
        assertFalse(form.environments.first { it.id == "stillfail:sf_off" }.online)
        assertFalse(form.environments.first { it.id == "stillfail:sf_wait" }.online)

        val targetKey = NewTaskForm.stillfailMachineKey("sf_1", "st_us")
        form.chooseEnvironment(targetKey)
        assertTrue(form.inStillfail)
        assertEquals("AFK · us-west", form.selectedEnvironmentLabel)
        val claudeRun = form.stillfailRuns.first { it.provider == "claude" && it.model == "claude-opus-4-6" }
        form.chooseStillfailRun(claudeRun.id)
        form.text = "Check station logs"
        assertTrue(form.canStart)
        core.answer = { _, _ -> JSONObject().put("conversationId", "task_sf_1") }
        assertEquals("task_sf_1", form.start())

        val sent = core.named("chat.startTask").single()
        val sf = sent.getJSONObject("stillfail")
        assertEquals("sf_1", sf.getString("deviceId"))
        assertEquals("st_us", sf.getString("station"))
        assertEquals("claude", sf.getString("provider"))
        assertEquals("claude-opus-4-6", sf.getString("model"))
        assertFalse(sent.has("model"))
        form.loadEnvironment()
        assertTrue(core.named("stations.profiles").isEmpty())

        // Reopening restores the remembered Monoid workspace, station, and model once pluginStations resolves.
        val reopened = form(Core(), choiceStore = store)
        reopened.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        assertEquals("", reopened.environmentId)
        reopened.stillfailChanged(stillfailPayload)
        assertEquals(targetKey, reopened.environmentId)
        assertEquals(claudeRun.id, reopened.chosenStillfailRun?.id)
    }

    @Test
    fun ownComputersMergeExcludesUnreadyAndDisambiguatesDuplicateNames() {
        val form = form(Core())
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray().put(JSONObject().put("id", "st_abcd1111").put("name", "Studio").put("link", JSONObject().put("state", "online"))))
            .put("ownComputers", JSONArray()
                .put(JSONObject().put("id", "st_efgh2222").put("deviceId", "dev_2").put("name", "Studio").put("link", JSONObject().put("state", "online")))
                .put(JSONObject().put("id", "st_old").put("deviceId", "dev_3").put("name", "Old Mac").put("link", JSONObject().put("state", "online"))))))
        form.devicesChanged(TopicValue.Value(JSONObject().put("devices", JSONArray()
            .put(JSONObject().put("device_id", "dev_2").put("name", "Studio").put("tasks_readiness", "ready"))
            .put(JSONObject().put("device_id", "dev_3").put("name", "Old Mac").put("tasks_readiness", "station_outdated")))))
        assertEquals(listOf("st_abcd1111", "st_efgh2222"), form.mergedStations.map { it.id })
        assertEquals(listOf("ID 1111", "ID 2222"), form.mergedStations.map { it.subtitle })
    }

    @Test
    fun aTeamWorkspaceAllowsLocalMachinesAndDefaultsToSalixWhenOnlineStationHasNoProfiles() = runBlocking {
        val core = Core()
        val store = NewTaskChoiceStore.memory()
        val form = form(core, workspaceKind = "team", choiceStore = store)
        assertTrue(form.localMachines)
        val onlineStudio = JSONObject().put("id", "st_studio").put("name", "Studio").put("link", JSONObject().put("state", "online"))
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray().put(onlineStudio))))
        assertEquals(NewTaskForm.SALIX, form.environmentId)
        assertEquals(listOf(NewTaskForm.SALIX, NewTaskForm.SANDBOX, "st_studio"), form.environments.map { it.id })
        form.modelsChanged(TopicValue.Value<JSONObject?>(JSONObject().put("workspace", "wsp_1").put("catalog", JSONObject())
            .put("models", JSONArray())
            .put("cloudTaskModels", JSONArray()
                .put(JSONObject().put("id", JSONObject.NULL).put("explicit", true))
                .put(JSONObject().put("id", "gpt-5.5").put("name", "GPT-5.5").put("vendor", "openai")))))
        form.text = "Run team task"
        assertTrue(form.canStart)
        core.answer = { _, _ -> JSONObject().put("conversationId", "task_team") }
        assertEquals("task_team", form.start())
        val sent = core.named("chat.startTask").single()
        assertTrue(sent.has("model"))
        assertTrue(sent.isNull("model"))
    }

    @Test
    fun aTeamWorkspaceRunsATaskOnAMembersComputerInItsCloud() = runBlocking {
        val core = Core()
        val form = form(core, workspaceKind = "team", choiceStore = NewTaskChoiceStore.memory())
        val studio = JSONObject().put("id", "st_studio").put("name", "Studio").put("deviceId", "dev_studio")
            .put("link", JSONObject().put("state", "online"))
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())
            .put("ownComputers", JSONArray().put(studio))))
        form.modelsChanged(TopicValue.Value<JSONObject?>(JSONObject().put("workspace", "wsp_1").put("catalog", JSONObject())
            .put("models", JSONArray())
            .put("cloudTaskModels", JSONArray().put(JSONObject().put("id", JSONObject.NULL).put("explicit", true)))))
        form.chooseEnvironment("st_studio")
        assertTrue(form.inCloud)
        form.loadEnvironment()
        assertTrue(core.named("stations.profiles").isEmpty())
        form.text = "Open my report folder"
        assertTrue(form.canStart)
        core.answer = { _, _ -> JSONObject().put("conversationId", "task_on_studio") }
        assertEquals("task_on_studio", form.start())
        val sent = core.named("chat.startTask").single()
        assertTrue(sent.isNull("model"))
        assertEquals("dev_studio", sent.getJSONObject("computer").getString("deviceId"))
    }

    @Test
    fun aTeamWorkspaceRunsATaskOnAConnectedComputerWithoutAStation() = runBlocking {
        val core = Core()
        val form = form(core, workspaceKind = "team", choiceStore = NewTaskChoiceStore.memory())
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        form.devicesChanged(TopicValue.Value(JSONObject().put("devices", JSONArray()
            .put(JSONObject().put("device_id", "dev_laptop").put("name", "Laptop").put("status", "connected")
                .put("tasks_readiness", "device_needs_station")))))
        form.modelsChanged(TopicValue.Value<JSONObject?>(JSONObject().put("workspace", "wsp_1").put("catalog", JSONObject())
            .put("models", JSONArray())
            .put("cloudTaskModels", JSONArray().put(JSONObject().put("id", JSONObject.NULL).put("explicit", true)))))
        val laptop = form.environments.single { it.name == "Laptop" }
        form.chooseEnvironment(laptop.id)
        form.text = "Open my report folder"
        assertTrue(form.canStart)
        core.answer = { _, _ -> JSONObject().put("conversationId", "task_on_laptop") }
        assertEquals("task_on_laptop", form.start())
        assertEquals("dev_laptop", core.named("chat.startTask").single().getJSONObject("computer").getString("deviceId"))
    }

    @Test
    fun personalWorkspaceAutoPickedLocalStationWithoutProfilesFallsBackToCloudWithoutPersisting() = runBlocking {
        // 1. Single online station with no profiles falls back to SALIX without writing choiceStore.
        val core1 = Core()
        val store1 = NewTaskChoiceStore.memory()
        val form1 = form(core1, choiceStore = store1)
        form1.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray().put(JSONObject().put("id", "st_empty").put("name", "MacBook").put("link", JSONObject().put("state", "online"))))))
        assertEquals("st_empty", form1.environmentId)
        core1.answer = { name, _ -> if (name == "stations.profiles") JSONArray() else null }
        form1.loadEnvironment()
        assertEquals(NewTaskForm.SALIX, form1.environmentId)
        assertNull(store1.read("wsp_1")?.machine)

        // 2. Two online stations: skips empty first station and picks second station with profiles.
        val core2 = Core()
        val store2 = NewTaskChoiceStore.memory()
        val form2 = form(core2, choiceStore = store2)
        form2.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray()
                .put(JSONObject().put("id", "st_empty").put("name", "MacBook").put("link", JSONObject().put("state", "online")))
                .put(JSONObject().put("id", "st_ready").put("name", "Studio").put("link", JSONObject().put("state", "online"))))))
        core2.answer = { name, params ->
            if (name == "stations.profiles" && params.optString("station") == "st_ready") {
                JSONArray().put(JSONObject().put("id", "p1").put("name", "Claude").put("runtimes", JSONArray().put("claude")))
            } else JSONArray()
        }
        form2.loadEnvironment()
        assertEquals("st_ready", form2.environmentId)
        assertEquals("st_ready", form2.profilesStation)
        assertTrue(form2.profilesLoaded)
        assertEquals(1, form2.runs.size)
        assertEquals(listOf("st_empty", "st_ready"), core2.named("stations.profiles").map { it.getString("station") })
        assertNull(store2.read("wsp_1")?.machine)

        // 2b. Delayed probe: A empty -> B in flight -> user manually picks C -> B's late response does not overwrite C.
        val coreDelay = Core()
        val formDelay = form(coreDelay, choiceStore = NewTaskChoiceStore.memory())
        formDelay.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray()
                .put(JSONObject().put("id", "st_a").put("name", "A").put("link", JSONObject().put("state", "online")))
                .put(JSONObject().put("id", "st_b").put("name", "B").put("link", JSONObject().put("state", "online")))
                .put(JSONObject().put("id", "st_c").put("name", "C").put("link", JSONObject().put("state", "online"))))))
        val bStarted = CompletableDeferred<Unit>()
        val releaseB = CompletableDeferred<Unit>()
        coreDelay.answer = { name, params ->
            if (name == "stations.profiles") {
                when (params.optString("station")) {
                    "st_a" -> JSONArray()
                    "st_b" -> {
                        bStarted.complete(Unit)
                        releaseB.await()
                        JSONArray().put(JSONObject().put("id", "pb").put("name", "Claude").put("runtimes", JSONArray().put("claude")))
                    }
                    else -> JSONArray().put(JSONObject().put("id", "pc").put("name", "Codex").put("runtimes", JSONArray().put("codex")))
                }
            } else null
        }
        val probe = launch(Dispatchers.Unconfined) { formDelay.loadEnvironment() }
        try {
            assertTrue(bStarted.isCompleted)
            formDelay.chooseEnvironment("st_c")
            releaseB.complete(Unit)
            probe.join()
        } finally {
            releaseB.complete(Unit)
            probe.cancel()
        }
        assertEquals("st_c", formDelay.environmentId)
        assertEquals(listOf("st_a", "st_b"), coreDelay.named("stations.profiles").map { it.getString("station") })

        // 2c. Clicking A while A is in flight settles A's result without hanging or auto-falling back to Cloud.
        val coreSameA = Core()
        val formSameA = form(coreSameA, choiceStore = NewTaskChoiceStore.memory())
        formSameA.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray().put(JSONObject().put("id", "st_a").put("name", "A").put("link", JSONObject().put("state", "online"))))))
        val aStarted = CompletableDeferred<Unit>()
        val releaseA = CompletableDeferred<Unit>()
        coreSameA.answer = { name, _ ->
            if (name == "stations.profiles") {
                aStarted.complete(Unit)
                releaseA.await()
                JSONArray()
            } else null
        }
        val probeA = launch(Dispatchers.Unconfined) { formSameA.loadEnvironment() }
        try {
            assertTrue(aStarted.isCompleted)
            formSameA.chooseEnvironment("st_a")
            releaseA.complete(Unit)
            probeA.join()
        } finally {
            releaseA.complete(Unit)
            probeA.cancel()
        }
        assertEquals("st_a", formSameA.environmentId)
        assertEquals("st_a", formSameA.profilesStation)
        assertTrue(formSameA.profilesLoaded)
        assertTrue(formSameA.runs.isEmpty())

        // 2d. Clicking A after A returned empty while B is in flight immediately settles A's empty state and discards B.
        val coreSameDuringB = Core()
        val formSameDuringB = form(coreSameDuringB, choiceStore = NewTaskChoiceStore.memory())
        formSameDuringB.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray()
                .put(JSONObject().put("id", "st_a").put("name", "A").put("link", JSONObject().put("state", "online")))
                .put(JSONObject().put("id", "st_b").put("name", "B").put("link", JSONObject().put("state", "online"))))))
        val b2Started = CompletableDeferred<Unit>()
        val releaseB2 = CompletableDeferred<Unit>()
        coreSameDuringB.answer = { name, params ->
            if (name == "stations.profiles") {
                if (params.optString("station") == "st_a") JSONArray()
                else {
                    b2Started.complete(Unit)
                    releaseB2.await()
                    JSONArray().put(JSONObject().put("id", "pb").put("name", "Claude").put("runtimes", JSONArray().put("claude")))
                }
            } else null
        }
        val probeB2 = launch(Dispatchers.Unconfined) { formSameDuringB.loadEnvironment() }
        try {
            assertTrue(b2Started.isCompleted)
            formSameDuringB.chooseEnvironment("st_a")
            assertEquals("st_a", formSameDuringB.environmentId)
            assertEquals("st_a", formSameDuringB.profilesStation)
            assertTrue(formSameDuringB.profilesLoaded)
            releaseB2.complete(Unit)
            probeB2.join()
        } finally {
            releaseB2.complete(Unit)
            probeB2.cancel()
        }
        assertEquals("st_a", formSameDuringB.environmentId)
        assertEquals("st_a", formSameDuringB.profilesStation)
        assertTrue(formSameDuringB.runs.isEmpty())

        // 2e. A empty, B throws: sets profilesStation == "st_b" and profilesLoaded == true so sheet does not re-fetch B.
        val coreErrB = Core()
        val formErrB = form(coreErrB, choiceStore = NewTaskChoiceStore.memory())
        formErrB.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray()
                .put(JSONObject().put("id", "st_a").put("name", "A").put("link", JSONObject().put("state", "online")))
                .put(JSONObject().put("id", "st_b").put("name", "B").put("link", JSONObject().put("state", "online"))))))
        coreErrB.answer = { name, params ->
            if (name == "stations.profiles") {
                if (params.optString("station") == "st_a") JSONArray()
                else throw CoreError("unreachable", "B offline")
            } else null
        }
        formErrB.loadEnvironment()
        assertEquals("st_b", formErrB.environmentId)
        assertEquals("st_b", formErrB.profilesStation)
        assertTrue(formErrB.profilesLoaded)
        assertNotNull(formErrB.profilesError)

        // 3. Manual selection of an empty station stays on that station; once it recovers with runs,
        //    clicking it again keeps its valid runs intact (exhaustedAutoStations was cleared).
        form1.chooseEnvironment("st_empty")
        form1.loadEnvironment()
        assertEquals("st_empty", form1.environmentId)
        core1.answer = { name, _ ->
            if (name == "stations.profiles") JSONArray().put(JSONObject().put("id", "p1").put("name", "Claude").put("runtimes", JSONArray().put("claude")))
            else null
        }
        form1.loadEnvironment()
        assertEquals(1, form1.runs.size)
        form1.chooseEnvironment("st_empty")
        assertEquals(1, form1.runs.size)
        assertTrue(form1.profilesLoaded)

        // 4. Remembered online station with 0 profiles falls back non-destructively without overwriting choiceStore.
        val core4 = Core()
        val store4 = NewTaskChoiceStore.memory()
        store4.update("wsp_1") { it.copy(machine = "st_empty", cloudModel = "gpt-5.5") }
        val form4 = form(core4, choiceStore = store4)
        form4.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray().put(JSONObject().put("id", "st_empty").put("name", "MacBook").put("link", JSONObject().put("state", "online"))))))
        core4.answer = { name, _ -> if (name == "stations.profiles") JSONArray() else null }
        form4.loadEnvironment()
        assertEquals(NewTaskForm.SALIX, form4.environmentId)
        assertEquals("gpt-5.5", form4.cloudModelId)
        assertEquals("st_empty", store4.read("wsp_1")?.machine)

        val store4b = NewTaskChoiceStore.memory()
        store4b.update("wsp_1") { it.copy(machine = "st_empty") }
        val form4b = form(core2, choiceStore = store4b)
        form4b.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1")
            .put("stations", JSONArray()
                .put(JSONObject().put("id", "st_empty").put("name", "MacBook").put("link", JSONObject().put("state", "online")))
                .put(JSONObject().put("id", "st_ready").put("name", "Studio").put("link", JSONObject().put("state", "online"))))))
        form4b.loadEnvironment()
        assertEquals("st_ready", form4b.environmentId)
        assertEquals("st_empty", store4b.read("wsp_1")?.machine)
    }

    @Test
    fun aRefusedStartTakesANewKey() = runBlocking {
        val core = Core()
        val form = form(core)
        form.modelsChanged(models())
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        form.text = "Hello"
        assertEquals("salix", form.environmentId)
        val before = form.creationKey
        core.answer = { _, _ -> throw CoreError("refused", "No") }
        assertNull(form.start())
        assertEquals("chat.startTask", core.calls.single().first)
        assertEquals("gpt", core.calls.single().second.getJSONObject("model").getString("id"))
        assertNotEquals(before, form.creationKey)
    }

    @Test
    fun theBuiltInModelStartsACloudTaskWithNoModel() = runBlocking {
        val core = Core()
        val form = form(core)
        form.modelsChanged(TopicValue.Value<JSONObject?>(JSONObject().put("workspace", "wsp_1").put("catalog", JSONObject())
            .put("models", JSONArray().put(JSONObject().put("id", "gpt").put("name", "GPT").put("serving", JSONArray())))
            .put("agents", JSONObject().put("task_model", JSONObject().put("selection", JSONObject().put("kind", "builtin"))))))
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        form.text = "Plan the offsite"
        assertEquals("salix", form.environmentId)
        assertEquals(listOf("Comma built-in"), form.cloudModels.map { it.name })
        assertTrue(form.canStart)
        core.answer = { _, _ -> JSONObject().put("conversationId", "task_1") }
        assertEquals("task_1", form.start())
        val sent = core.named("chat.startTask").single()
        assertEquals("Plan the offsite", sent.getString("text"))
        assertFalse(sent.has("model"))
    }

    @Test
    fun aCatalogModelNamedDefaultIsSentAsThatModel() = runBlocking {
        val core = Core()
        val form = form(core)
        form.modelsChanged(TopicValue.Value<JSONObject?>(JSONObject().put("workspace", "wsp_1").put("catalog", JSONObject())
            .put("models", JSONArray().put(JSONObject().put("id", "default").put("name", "My endpoint").put("serving", JSONArray().put("p1"))))
            .put("agents", JSONObject().put("task_model", JSONObject().put("selection", JSONObject().put("kind", "builtin"))))))
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        form.text = "Plan the offsite"
        assertEquals(listOf("Comma built-in", "My endpoint"), form.cloudModels.map { it.name })
        form.cloudModelId = "default"
        core.answer = { _, _ -> JSONObject().put("conversationId", "task_1") }
        assertEquals("task_1", form.start())
        assertEquals("default", core.named("chat.startTask").single().getJSONObject("model").getString("id"))
    }

    @Test
    fun anUnservedCatalogTaskModelOffersNoDefaultToSend() {
        val form = form(Core())
        form.modelsChanged(TopicValue.Value<JSONObject?>(JSONObject().put("workspace", "wsp_1").put("catalog", JSONObject())
            .put("models", JSONArray().put(JSONObject().put("id", "a").put("name", "A").put("serving", JSONArray())))
            .put("agents", JSONObject().put("task_model", JSONObject().put("selection", JSONObject().put("kind", "catalog").put("model", "a"))))))
        form.stationsChanged(TopicValue.Value(JSONObject().put("workspace", "wsp_1").put("stations", JSONArray())))
        form.text = "Plan the offsite"
        assertTrue(form.cloudModels.isEmpty())
        assertFalse(form.canStart)
    }

    @Test
    fun repositorySearchStaysWithinTheChosenOwner() = runBlocking {
        val core = Core()
        core.answer = { name, _ ->
            when (name) {
                "coding.repoOwners" -> JSONObject().put("owners", JSONArray()
                    .put(JSONObject().put("login", "me").put("kind", "user").put("avatarUrl", "http://insecure/a.png"))
                    .put(JSONObject().put("login", "Acme").put("kind", "organization").put("avatarUrl", "https://avatars.example/a.png")))
                "coding.repoSearch" -> JSONObject().put("repos", JSONArray().put(JSONObject().put("owner", "Acme").put("name", "app")))
                    .put("hasMore", false).put("limited", true)
                else -> null
            }
        }
        val picker = RepositoryPicker(calls(core), null)
        picker.loadOwners()
        assertEquals(listOf("me", "Acme"), picker.owners.map(RepositoryOwner::login))
        // Only an https avatar is read.
        assertNull(picker.owners[0].avatarUrl)
        picker.type("ac")
        assertEquals(listOf("Acme"), picker.visibleOwners.map(RepositoryOwner::login))
        picker.choose(picker.owners[1])
        assertEquals("", picker.query)
        picker.type("ap")
        picker.search(debounce = false)
        val search = core.named("coding.repoSearch").single()
        assertEquals("Acme", search.getString("owner"))
        assertEquals("organization", search.getString("kind"))
        assertEquals("ap", search.getString("query"))
        assertEquals(listOf("Acme/app"), picker.repos.map(CodingRepo::id))
        assertTrue(picker.limited)
    }

    // MARK: Remote browser

    @Test
    fun aTapClicksInsideTheFrameAndNothingIsSentWithoutControl() = runBlocking {
        val events = RemoteBrowser.tapEvents(1.4, 0.5, 1280.0, 800.0)!!
        assertEquals(listOf("mousePressed", "mouseReleased"), events.map { it.getString("type") })
        assertEquals(1280.0, events[0].getDouble("x"), 0.0)
        assertEquals(400.0, events[0].getDouble("y"), 0.0)
        assertNull(RemoteBrowser.tapEvents(0.5, 0.5, 0.0, 800.0))
        val core = Core()
        val browser = RemoteBrowser(calls(core), "conv", "prt")
        browser.type("hello")
        browser.key(RemoteBrowser.NavigationKey.ENTER)
        assertTrue(core.named("browserView.input").isEmpty())
    }

    @Test
    fun typedTextIsSentOnlyOnceNoOtherInputIsSending() = runBlocking {
        val core = Core()
        core.topics = { topic ->
            when (topic) {
                "sessionBrowser" -> flowOf(TopicValue.Value<Any?>(JSONObject().put("browser",
                    JSONObject().put("agent_id", "agt").put("session_id", "ses"))))
                "browserView" -> flowOf(TopicValue.Value<Any?>(JSONObject().put("controlling", true)
                    .put("frame", JSONObject().put("seq", 1).put("width", 1280).put("height", 800))))
                else -> emptyFlow()
            }
        }
        val tapSent = CompletableDeferred<Unit>()
        core.answer = { name, params ->
            if (name == "browserView.input" && params.getJSONObject("input").getString("type") == "mousePressed") tapSent.await()
            null
        }
        val browser = RemoteBrowser(calls(core), "conv", "prt")
        browser.start(Any(), CoroutineScope(Dispatchers.Unconfined))
        assertTrue(browser.controlling)
        // A tap is still sending: the text is not sent, and the page keeps it.
        val tap = launch(Dispatchers.Unconfined) { browser.tap(0.5, 0.5) }
        assertFalse(browser.type("hello"))
        tapSent.complete(Unit)
        tap.join()
        assertTrue(browser.type("hello"))
        assertEquals(listOf("mousePressed", "mouseReleased", "text"),
            core.named("browserView.input").map { it.getJSONObject("input").getString("type") })
        browser.stop()
    }

    // MARK: Conversation state

    @Test
    fun aTaskOnACodingSandboxWithARepositoryOffersItsCodeReview() {
        val reader = ChatViewReader(scope(1), "task")
        fun read(place: JSONObject) = reader.read(JSONObject().put("revision", 1)
            .put("state", JSONObject().put("taskRun", JSONObject().put("place", place)))).codingSandbox
        assertTrue(read(JSONObject().put("kind", "sandbox").put("repo", JSONObject().put("owner", "a").put("name", "b"))))
        assertFalse(read(JSONObject().put("kind", "sandbox")))
        assertFalse(read(JSONObject().put("kind", "station").put("repo", JSONObject())))
    }
}
