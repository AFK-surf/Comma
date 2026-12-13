package surf.comma.android.chat.live

import android.graphics.Bitmap
import android.graphics.Canvas
import android.view.View
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.core.view.descendants
import androidx.core.view.isVisible
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.emptyFlow
import kotlinx.coroutines.flow.filterNotNull
import kotlinx.coroutines.flow.flowOf
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.runBlocking
import org.json.JSONArray
import org.json.JSONObject
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import org.robolectric.annotation.GraphicsMode
import org.robolectric.shadows.ShadowLooper
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.AuthState
import surf.comma.android.auth.MemorySessions
import surf.comma.android.auth.TestAuthRepository
import surf.comma.android.auth.TestSessionCore
import surf.comma.android.auth.awaitState
import surf.comma.android.conversation.AuthConversationSessions
import surf.comma.android.conversation.ChatView
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue
import surf.comma.android.shell.AppShell
import surf.comma.android.tasks.data.ServerTaskRepository
import surf.comma.android.workspace.CommaApi
import surf.comma.android.workspace.WorkspaceStore
import java.io.File
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.TimeUnit

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35], qualifiers = "en-rUS-w411dp-h891dp-xxhdpi")
@GraphicsMode(GraphicsMode.Mode.NATIVE)
class RouterOnboardingViewTest {
    private class OnboardingCore(initialTasks: JSONObject? = null) : CoreApi {
        val calls = CopyOnWriteArrayList<Pair<String, JSONObject>>()
        val plugins = MutableStateFlow<JSONObject?>(pluginsPayload(githubInstalled = false, googleInstalled = false))
        val onboardingTasks = MutableStateFlow<JSONObject?>(initialTasks)
        val recommendations = MutableStateFlow<JSONObject?>(JSONObject().put("refreshing", false).put("envelope", JSONObject(
            """{"state":"fresh","settings":{"sources":[]},"snapshot":{"generation":1,"summary":[],"cards":[]}}"""
        )))

        override suspend fun call(name: String, params: JSONObject): Any? {
            calls += name to params
            return when (name) {
                "plugin.install" -> JSONObject().put("authorizationUrl", "https://github.com/login/oauth/authorize")
                "recommendations.start" -> JSONObject().put("ok", true)
                else -> JSONObject().put("ok", true).put("id", "msg_1")
            }
        }

        override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> = when (topic.optString("topic")) {
            "plugins" -> plugins.filterNotNull().map { TopicValue.Value(read(it)) }
            "onboardingTasks" -> onboardingTasks.filterNotNull().map { TopicValue.Value(read(it)) }
            "pluginNotices" -> flowOf(TopicValue.Value(read(JSONObject().put("notices", JSONArray()))))
            "recommendations" -> recommendations.filterNotNull().map { TopicValue.Value(read(it)) }
            "tasks" -> flowOf(TopicValue.Value(read(JSONObject()
                .put("status", "ready").put("loaded", true).put("hasMore", false)
                .put("tasks", JSONArray()).put("labels", JSONArray()))))
            "chatView" -> flowOf(TopicValue.Value(read(JSONObject()
                .put("revision", 1)
                .put("state", JSONObject().put("status", "ready").put("loaded", true).put("conversation", JSONObject().put("id", "router"))))))
            else -> emptyFlow()
        }

        companion object {
            fun pluginsPayload(
                githubInstalled: Boolean = false,
                googleInstalled: Boolean = false,
                workspaceId: String = "ws_default",
            ) = JSONObject()
                .put("status", "ready")
                .put("workspace", workspaceId)
                .put("plugins", JSONArray()
                    .put(JSONObject()
                        .put("id", "google-workspace").put("name", "Google Workspace").put("brand", "google")
                        .put("summary", "Use your mail, calendar and files")
                        .put("description", "Connect your Google account")
                        .put("installed", googleInstalled).put("locked", false).put("activity", "idle"))
                    .put(JSONObject()
                        .put("id", "github").put("name", "GitHub").put("brand", "github")
                        .put("summary", "Work with repositories, issues and pull requests")
                        .put("description", "Connect GitHub")
                        .put("installed", githubInstalled).put("locked", false).put("activity", "idle"))
                    .put(JSONObject()
                        .put("id", "slack").put("name", "Slack").put("brand", "slack")
                        .put("summary", "Read channels and reply to threads")
                        .put("description", "Connect Slack")
                        .put("installed", false).put("locked", false).put("activity", "idle")))

            fun computerTasksPayload() = JSONObject()
                .put("source", "computer")
                .put("deviceName", "Alex’s MacBook Pro")
                .put("observedAt", 1795627000)
                .put("tasks", JSONArray()
                    .put(JSONObject()
                        .put("id", "repo:my-saas-app")
                        .put("title", "Review open PRs & issues in my-saas-app")
                        .put("reason", "Recently active (feat/billing) on Alex’s MacBook Pro")
                        .put("prompt", "Check open pull requests and issues in my-saas-app (feat/billing) and summarize what needs my attention first.")
                        .put("brand", "github")
                        .put("requiredPlugins", JSONArray().put(
                            JSONObject().put("id", "github").put("name", "GitHub").put("brand", "github").put("installed", false)
                        )))
                    .put(JSONObject()
                        .put("id", "app:slack")
                        .put("title", "Catch up on unread Slack threads")
                        .put("reason", "Found Slack on Alex’s MacBook Pro")
                        .put("prompt", "Check my recent unread Slack messages and mentions.")
                        .put("brand", "slack")
                        .put("requiredPlugins", JSONArray().put(
                            JSONObject().put("id", "slack").put("name", "Slack").put("brand", "slack").put("installed", false)
                        )))
                    .put(JSONObject()
                        .put("id", "starter:inbox")
                        .put("title", "Triage my inbox & draft replies")
                        .put("reason", JSONObject.NULL)
                        .put("prompt", "Scan my recent unread emails, highlight the important ones that need a reply, and draft responses for me to review.")
                        .put("brand", "gmail")
                        .put("requiredPlugins", JSONArray().put(
                            JSONObject().put("id", "google-workspace").put("name", "Gmail").put("brand", "gmail").put("installed", false)
                        ))))
        }
    }

    @Test fun computerDiscoveredTasksAuthorizeOnDemandAutoStartTaskAndOpenPluginsFromHome(): Unit =
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val outDir = System.getenv("COMMA_AFTER_OUT")?.let { File(it).apply { mkdirs() } }
            val activity = controller.get().apply { setTheme(R.style.Theme_Chat) }
            controller.create()
            val sessions = MemorySessions()
            val sessionCore = TestSessionCore(sessions)
            val core = OnboardingCore(initialTasks = OnboardingCore.computerTasksPayload())
            val delegatedCore = object : CoreApi {
                override suspend fun call(name: String, params: JSONObject): Any? =
                    if (name.startsWith("plugin") || name.startsWith("recommendations") || name.startsWith("chat") || name.startsWith("conversation") || name.startsWith("message")) {
                        core.call(name, params)
                    } else {
                        sessionCore.call(name, params)
                    }

                override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> =
                    when (topic.optString("topic")) {
                        "plugins", "onboardingTasks", "pluginNotices", "recommendations", "tasks", "chatView" -> core.subscribe(topic, read)
                        else -> sessionCore.subscribe(topic, read)
                    }
            }
            AuthGraph.install(TestAuthRepository(sessions, core = sessionCore), CoroutineScope(SupervisorJob() + Dispatchers.Unconfined), delegatedCore)
            val auth = AuthGraph.get(activity)
            runBlocking {
                auth.start()
                auth.awaitState<AuthState.Login>()
                auth.sendCode("alex@example.test")
                auth.awaitState<AuthState.Login> { it.challengeId != null }
                auth.verify("123456")
                auth.awaitState<AuthState.Connected>()
            }
            val wsId = (auth.state.value as AuthState.Connected).selection.workspace.id
            core.plugins.value = OnboardingCore.pluginsPayload(githubInstalled = false, googleInstalled = false, workspaceId = wsId)

            val convSessions = AuthConversationSessions(auth)
            val chat = ChatView(convSessions, delegatedCore, io = Dispatchers.Unconfined)
            val tasks = ServerTaskRepository(convSessions, delegatedCore, io = Dispatchers.Unconfined)
            val store = WorkspaceStore(activity, auth, tasks, CommaApi(delegatedCore))
            store.start()
            val screen = LiveChatScreen(activity, chat, auth.state, retrySession = {}, onOpenAccount = {}, router = true, taskData = tasks)
            val shell = AppShell(activity, screen, chat, store)
            activity.setContentView(shell)
            controller.start().resume().visible()
            shell.setForeground(true)
            chat.start()
            screen.bind()
            try {
                settle(40)
                val onboarding = screen.root.descendants.filterIsInstance<RouterOnboardingView>().single()
                assertTrue("empty router chat should show onboarding", onboarding.isVisible)
                assertEquals(3, onboarding.taskList.childCount)

                val allTexts = onboarding.descendants.filterIsInstance<TextView>().map { it.text.toString() }
                assertTrue("should mention discovered computer", allTexts.any { it.contains("Alex’s MacBook Pro") })
                assertTrue("should show discovered repo task", allTexts.any { it.contains("my-saas-app") })
                assertTrue("should show specific GitHub requirement", allTexts.any { it == "Requires GitHub" })
                assertTrue("should show specific Gmail requirement", allTexts.any { it == "Requires Gmail" })
                assertTrue("should never show generic Connect Google", allTexts.none { it == "Connect Google" })
                outDir?.let { save(shell, File(it, "android-chat-computer.png")) }

                // Tap discovered GitHub repo task -> calls plugin.install(github, origin=onboarding) & expands auth inline
                val repoCard = onboarding.cardForId("repo:my-saas-app")
                assertNotNull(repoCard)
                repoCard!!.performClick()
                settle(20)
                val installCall = core.calls.firstOrNull { it.first == "plugin.install" }
                assertEquals("github", installCall?.second?.optString("plugin"))
                assertEquals("onboarding", installCall?.second?.optString("origin"))
                outDir?.let { save(shell, File(it, "android-chat-authorizing.png")) }

                // Simulate GitHub connected -> recommendations.start fires once AND repo task prompt auto-sends to chat
                core.plugins.value = OnboardingCore.pluginsPayload(githubInstalled = true, googleInstalled = false, workspaceId = wsId)
                settle(30)
                assertEquals(1, core.calls.count { it.first == "recommendations.start" })
                assertTrue("connecting GitHub should auto-send the chosen repo task prompt; calls=${core.calls}",
                    core.calls.any { (n, p) -> n.contains("send", ignoreCase = true) && p.toString().contains("my-saas-app") })

                // Go back to Home -> empty apps card shows "Connect your apps" and opens Plugins on tap
                activity.onBackPressedDispatcher.onBackPressed()
                settle(40)
                runBlocking { store.routines.load() }
                settle(30)
                val connectTitle = shell.descendants.filterIsInstance<TextView>()
                    .firstOrNull { it.isShown && it.text.toString() == activity.getString(R.string.routines_connect_apps) }
                assertTrue("Home should show Connect your apps card", connectTitle != null)
                outDir?.let { save(shell, File(it, "android-home-after.png")) }

                var clickable: View? = connectTitle
                while (clickable != null && !clickable.isClickable) clickable = clickable.parent as? View
                assertTrue("Connect your apps card should be clickable", clickable != null)
                clickable!!.performClick()
                settle(30)
                val pluginsTitle = shell.descendants.filterIsInstance<TextView>()
                    .any { it.isShown && it.text.toString() == activity.getString(R.string.ds_plugins) }
                assertTrue("Tapping Connect your apps should open Plugins", pluginsTitle)
            } finally {
                shell.release()
                screen.release()
                chat.close()
                tasks.close()
            }
        }

    @Test fun mobileOnlyStarterTasksRunZeroAuthImmediately(): Unit =
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val outDir = System.getenv("COMMA_AFTER_OUT")?.let { File(it).apply { mkdirs() } }
            val activity = controller.get().apply { setTheme(R.style.Theme_Chat) }
            controller.create()
            val sessions = MemorySessions()
            val sessionCore = TestSessionCore(sessions)
            val core = OnboardingCore(initialTasks = null)
            val delegatedCore = object : CoreApi {
                override suspend fun call(name: String, params: JSONObject): Any? =
                    if (name.startsWith("plugin") || name.startsWith("recommendations") || name.startsWith("chat") || name.startsWith("conversation") || name.startsWith("message")) {
                        core.call(name, params)
                    } else {
                        sessionCore.call(name, params)
                    }

                override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> =
                    when (topic.optString("topic")) {
                        "plugins", "onboardingTasks", "pluginNotices", "recommendations", "tasks", "chatView" -> core.subscribe(topic, read)
                        else -> sessionCore.subscribe(topic, read)
                    }
            }
            AuthGraph.install(TestAuthRepository(sessions, core = sessionCore), CoroutineScope(SupervisorJob() + Dispatchers.Unconfined), delegatedCore)
            val auth = AuthGraph.get(activity)
            runBlocking {
                auth.start()
                auth.awaitState<AuthState.Login>()
                auth.sendCode("alex@example.test")
                auth.awaitState<AuthState.Login> { it.challengeId != null }
                auth.verify("123456")
                auth.awaitState<AuthState.Connected>()
            }
            val wsId = (auth.state.value as AuthState.Connected).selection.workspace.id
            core.plugins.value = OnboardingCore.pluginsPayload(githubInstalled = false, googleInstalled = false, workspaceId = wsId)

            val convSessions = AuthConversationSessions(auth)
            val chat = ChatView(convSessions, delegatedCore, io = Dispatchers.Unconfined)
            val tasks = ServerTaskRepository(convSessions, delegatedCore, io = Dispatchers.Unconfined)
            val store = WorkspaceStore(activity, auth, tasks, CommaApi(delegatedCore))
            store.start()
            val screen = LiveChatScreen(activity, chat, auth.state, retrySession = {}, onOpenAccount = {}, router = true, taskData = tasks)
            val shell = AppShell(activity, screen, chat, store)
            activity.setContentView(shell)
            controller.start().resume().visible()
            shell.setForeground(true)
            chat.start()
            screen.bind()
            try {
                settle(40)
                val onboarding = screen.root.descendants.filterIsInstance<RouterOnboardingView>().single()
                assertTrue(onboarding.isVisible)
                assertEquals(3, onboarding.taskList.childCount)
                val allTexts = onboarding.descendants.filterIsInstance<TextView>().map { it.text.toString() }
                assertTrue(allTexts.any { it == "Requires Gmail" })
                assertTrue(allTexts.any { it == "Requires Google Calendar" })
                assertTrue(allTexts.any { it.contains("No app needed") })
                outDir?.let { save(shell, File(it, "android-chat-starter.png")) }

                val newsCard = onboarding.cardForId("starter:news")
                assertNotNull(newsCard)
                newsCard!!.performClick()
                settle(20)
                assertTrue("zero-auth task should send immediately without installing any plugin; calls=${core.calls}",
                    core.calls.any { (n, p) -> n.contains("send", ignoreCase = true) && p.toString().contains("tech and AI news") })
                assertTrue(core.calls.none { it.first == "plugin.install" })
            } finally {
                shell.release()
                screen.release()
                chat.close()
                tasks.close()
            }
        }

    @Test
    @Config(sdk = [35], qualifiers = "en-rUS-w411dp-h891dp-night-xxhdpi")
    fun rendersDarkModeComputerOnboarding(): Unit = Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
        val outDir = System.getenv("COMMA_AFTER_OUT")?.let { File(it).apply { mkdirs() } }
        val activity = controller.get().apply { setTheme(R.style.Theme_Chat) }
        controller.create()
        val sessions = MemorySessions()
        val sessionCore = TestSessionCore(sessions)
        val core = OnboardingCore(initialTasks = OnboardingCore.computerTasksPayload())
        val delegatedCore = object : CoreApi {
            override suspend fun call(name: String, params: JSONObject): Any? =
                if (name.startsWith("plugin") || name.startsWith("recommendations")) core.call(name, params)
                else sessionCore.call(name, params)

            override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> =
                when (topic.optString("topic")) {
                    "plugins", "onboardingTasks", "pluginNotices", "recommendations", "tasks", "chatView" -> core.subscribe(topic, read)
                    else -> sessionCore.subscribe(topic, read)
                }
        }
        AuthGraph.install(TestAuthRepository(sessions, core = sessionCore), CoroutineScope(SupervisorJob() + Dispatchers.Unconfined), delegatedCore)
        val auth = AuthGraph.get(activity)
        runBlocking {
            auth.start()
            auth.awaitState<AuthState.Login>()
            auth.sendCode("alex@example.test")
            auth.awaitState<AuthState.Login> { it.challengeId != null }
            auth.verify("123456")
            auth.awaitState<AuthState.Connected>()
        }
        val wsId = (auth.state.value as AuthState.Connected).selection.workspace.id
        core.plugins.value = OnboardingCore.pluginsPayload(githubInstalled = false, googleInstalled = false, workspaceId = wsId)

        val convSessions = AuthConversationSessions(auth)
        val chat = ChatView(convSessions, delegatedCore, io = Dispatchers.Unconfined)
        val tasks = ServerTaskRepository(convSessions, delegatedCore, io = Dispatchers.Unconfined)
        val store = WorkspaceStore(activity, auth, tasks, CommaApi(delegatedCore))
        store.start()
        val screen = LiveChatScreen(activity, chat, auth.state, retrySession = {}, onOpenAccount = {}, router = true, taskData = tasks)
        val shell = AppShell(activity, screen, chat, store)
        activity.setContentView(shell)
        controller.start().resume().visible()
        shell.setForeground(true)
        chat.start()
        screen.bind()
        try {
            settle(40)
            val onboarding = screen.root.descendants.filterIsInstance<RouterOnboardingView>().single()
            assertTrue("dark mode empty router chat should show onboarding", onboarding.isVisible)
            assertEquals(3, onboarding.taskList.childCount)
            outDir?.let { save(shell, File(it, "android-chat-dark.png")) }
            onboarding.cardForId("repo:my-saas-app")?.performClick()
            settle(20)
            outDir?.let { save(shell, File(it, "android-chat-authorizing-dark.png")) }
        } finally {
            shell.release()
            screen.release()
            chat.close()
            tasks.close()
        }
    }


    @Test fun listsPast7DaysRecommendedTasksWithPlatformLogosAfterAuthorization(): Unit =
        Robolectric.buildActivity(ComponentActivity::class.java).use { controller ->
            val outDir = System.getenv("COMMA_AFTER_OUT")?.let { File(it).apply { mkdirs() } }
            val activity = controller.get().apply { setTheme(R.style.Theme_Chat) }
            controller.create()
            val sessions = MemorySessions()
            val sessionCore = TestSessionCore(sessions)
            val core = OnboardingCore(initialTasks = OnboardingCore.computerTasksPayload())
            val delegatedCore = object : CoreApi {
                override suspend fun call(name: String, params: JSONObject): Any? =
                    if (name.startsWith("plugin") || name.startsWith("recommendations") || name.startsWith("chat") || name.startsWith("conversation") || name.startsWith("message")) {
                        core.call(name, params)
                    } else {
                        sessionCore.call(name, params)
                    }

                override fun <T> subscribe(topic: JSONObject, read: (Any?) -> T): Flow<TopicValue<T>> =
                    when (topic.optString("topic")) {
                        "plugins", "onboardingTasks", "pluginNotices", "recommendations", "tasks", "chatView" -> core.subscribe(topic, read)
                        else -> sessionCore.subscribe(topic, read)
                    }
            }
            AuthGraph.install(TestAuthRepository(sessions, core = sessionCore), CoroutineScope(SupervisorJob() + Dispatchers.Unconfined), delegatedCore)
            val auth = AuthGraph.get(activity)
            runBlocking {
                auth.start()
                auth.awaitState<AuthState.Login>()
                auth.sendCode("alex@example.test")
                auth.awaitState<AuthState.Login> { it.challengeId != null }
                auth.verify("123456")
                auth.awaitState<AuthState.Connected>()
            }
            val wsId = (auth.state.value as AuthState.Connected).selection.workspace.id
            core.plugins.value = OnboardingCore.pluginsPayload(githubInstalled = true, googleInstalled = true, workspaceId = wsId)
            core.recommendations.value = JSONObject().put("refreshing", false).put("envelope", JSONObject(
                """{
                  "state": "fresh",
                  "settings": {
                    "sources": [
                      {"connectionId": "conn_gh", "appId": "github", "appName": "GitHub", "enabled": true},
                      {"connectionId": "conn_gmail", "appId": "gmail", "appName": "Gmail", "enabled": true},
                      {"connectionId": "conn_slack", "appId": "slack", "appName": "Slack", "enabled": true},
                      {"connectionId": "conn_linear", "appId": "linear", "appName": "Linear", "enabled": true}
                    ]
                  },
                  "snapshot": {
                    "generation": 2,
                    "summary": [],
                    "cards": [
                      {
                        "id": "card_gh",
                        "template": "text-list@1",
                        "title": "GitHub",
                        "fallbackText": "GitHub recommendations",
                        "sourceIds": ["conn_gh"],
                        "items": [
                          {
                            "id": "gh_1",
                            "parts": [{"kind": "inline-link", "link": {"label": "PR #412", "objective": "Review billing retry PR #412 before release", "href": "https://github.com/acme/app/pull/412", "sourceId": "conn_gh"}}],
                            "action": {"type": "send_to_comma", "label": "Create task", "prompt": "Review billing retry PR #412 before release"}
                          }
                        ]
                      },
                      {
                        "id": "card_gmail",
                        "template": "text-list@1",
                        "title": "Gmail",
                        "fallbackText": "Gmail recommendations",
                        "sourceIds": ["conn_gmail"],
                        "items": [
                          {
                            "id": "mail_1",
                            "parts": [{"kind": "inline-link", "link": {"label": "Q4 renewal", "objective": "Draft reply to Acme Corp on Q4 renewal terms", "href": "https://mail.google.com/mail/u/0/#inbox/123", "sourceId": "conn_gmail"}}],
                            "action": {"type": "send_to_comma", "label": "Create task", "prompt": "Draft reply to Acme Corp on Q4 renewal terms"}
                          }
                        ]
                      },
                      {
                        "id": "card_slack",
                        "template": "text-list@1",
                        "title": "Slack",
                        "fallbackText": "Slack recommendations",
                        "sourceIds": ["conn_slack"],
                        "items": [
                          {
                            "id": "slack_1",
                            "parts": [{"kind": "inline-link", "link": {"label": "#launch", "objective": "Follow up on mobile release blockers in #launch", "href": "https://slack.com/archives/C1/p1", "sourceId": "conn_slack"}}],
                            "action": {"type": "send_to_comma", "label": "Create task", "prompt": "Follow up on mobile release blockers in #launch"}
                          }
                        ]
                      },
                      {
                        "id": "card_linear",
                        "template": "text-list@1",
                        "title": "Linear",
                        "fallbackText": "Linear recommendations",
                        "sourceIds": ["conn_linear"],
                        "items": [
                          {
                            "id": "lin_1",
                            "parts": [{"kind": "inline-link", "link": {"label": "ENG-284", "objective": "Track ENG-284 onboarding latency regression", "href": "https://linear.app/acme/issue/ENG-284", "sourceId": "conn_linear"}}],
                            "action": {"type": "send_to_comma", "label": "Create task", "prompt": "Track ENG-284 onboarding latency regression"}
                          }
                        ]
                      }
                    ]
                  }
                }"""
            ))

            val convSessions = AuthConversationSessions(auth)
            val chat = ChatView(convSessions, delegatedCore, io = Dispatchers.Unconfined)
            val tasks = ServerTaskRepository(convSessions, delegatedCore, io = Dispatchers.Unconfined)
            val store = WorkspaceStore(activity, auth, tasks, CommaApi(delegatedCore))
            store.start()
            val screen = LiveChatScreen(activity, chat, auth.state, retrySession = {}, onOpenAccount = {}, router = true, taskData = tasks)
            val shell = AppShell(activity, screen, chat, store)
            activity.setContentView(shell)
            controller.start().resume().visible()
            shell.setForeground(true)
            chat.start()
            screen.bind()
            try {
                settle(40)
                val onboarding = screen.root.descendants.filterIsInstance<RouterOnboardingView>().single()
                assertTrue(onboarding.isVisible)
                assertEquals(4, onboarding.taskList.childCount)
                val allTexts = onboarding.descendants.filterIsInstance<TextView>().map { it.text.toString() }
                assertTrue(allTexts.any { it.contains("busy week") })
                assertTrue(allTexts.any { it.contains("Review billing retry PR #412") })
                assertTrue(allTexts.any { it.contains("Draft reply to Acme Corp") })
                assertTrue(allTexts.any { it.contains("Follow up on mobile release blockers") })
                assertTrue(allTexts.any { it.contains("Track ENG-284") })
                assertTrue(
                    "recommended state should hide redundant greeting bubble",
                    onboarding.descendants.filterIsInstance<TextView>().none { it.isShown && it.text.toString().startsWith("Hi ") },
                )
                outDir?.let { save(shell, File(it, "android-chat-weekly-recs.png")) }
                // Tapping anywhere on a recommended row starts the task directly
                val firstRecRow = onboarding.taskList.getChildAt(0)
                val tapTarget = if (firstRecRow.isClickable) firstRecRow else (firstRecRow as android.view.ViewGroup).descendants.first { it.isClickable }
                tapTarget.performClick()
                settle(20)
                assertTrue(
                    "tapping recommended row should send its prompt; calls=${core.calls}",
                    core.calls.any { (n, p) -> n.contains("send", ignoreCase = true) && p.toString().contains("Review billing retry PR #412") },
                )
            } finally {
                shell.release()
                screen.release()
                chat.close()
                tasks.close()
            }
        }

    private fun settle(frames: Int) = repeat(frames) { ShadowLooper.idleMainLooper(16, TimeUnit.MILLISECONDS) }

    private fun save(view: View, file: File) {
        val bitmap = Bitmap.createBitmap(view.width, view.height, Bitmap.Config.ARGB_8888)
        view.draw(Canvas(bitmap))
        file.outputStream().use { bitmap.compress(Bitmap.CompressFormat.PNG, 100, it) }
    }
}
