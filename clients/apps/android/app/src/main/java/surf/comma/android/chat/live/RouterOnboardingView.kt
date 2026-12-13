package surf.comma.android.chat.live

import android.annotation.SuppressLint
import android.content.Context
import android.content.res.ColorStateList
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.content.res.Configuration
import android.animation.ObjectAnimator
import android.animation.ValueAnimator
import android.graphics.RectF
import android.view.animation.PathInterpolator
import android.text.TextUtils
import android.util.TypedValue
import surf.comma.android.ui.kit.pressedFill
import android.graphics.drawable.GradientDrawable
import android.view.Gravity
import android.view.View
import android.widget.FrameLayout
import android.widget.ImageView
import android.widget.LinearLayout
import android.widget.ProgressBar
import android.widget.TextView
import androidx.activity.ComponentActivity
import androidx.core.view.isVisible
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.LifecycleOwner
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.auth.AuthState
import surf.comma.android.auth.ConversationScope
import surf.comma.android.chat.render.BubbleTail
import surf.comma.android.conversation.AuthConversationSessions
import surf.comma.android.core.CoreApi
import surf.comma.android.core.TopicValue
import surf.comma.android.home.LogoStack
import surf.comma.android.routines.ProviderMarks
import surf.comma.android.routines.RecommendationAction
import surf.comma.android.routines.RecommendationFeed
import surf.comma.android.routines.RecommendationPart
import surf.comma.android.routines.RecommendationSource
import surf.comma.android.scroll.widget.ScrollContainer
import surf.comma.android.settings.SettingsGraph
import surf.comma.android.settings.color
import surf.comma.android.settings.desktop.Plugin
import surf.comma.android.settings.desktop.PluginsModel
import surf.comma.android.settings.desktop.WorkspaceScope
import surf.comma.android.settings.desktop.describe
import surf.comma.android.settings.desktop.openLink
import surf.comma.android.settings.dp
import surf.comma.android.ui.kit.tactile
import surf.comma.android.ui.theme.DesignFonts
import surf.comma.android.ui.theme.DesignTypography
import surf.comma.android.ui.theme.DesignTypography.Level
import surf.comma.android.workspace.WorkspaceStore
import java.util.Locale
import java.util.TimeZone

internal data class OnboardingRequiredPlugin(
    val id: String,
    val name: String,
    val brand: String,
    val installed: Boolean,
)

internal data class RecommendedOnboardingTask(
    val id: String,
    val title: String,
    val platformName: String,
    val brandKey: String,
    val prompt: String,
)

internal data class OnboardingStarterTask(
    val id: String,
    val brandKey: String,
    val title: String,
    val reason: String?,
    val prompt: String,
    val requiredPlugins: List<OnboardingRequiredPlugin>,
)

/**
 * Task-first, chat-native onboarding rendered inside an empty Router conversation:
 * follows `onboardingTasks` (computer-discovered tasks when Desktop has reported local context,
 * otherwise pure-mobile starter tasks) and triggers demand-driven OAuth on tap, automatically
 * sending the chosen task into the Router chat once its required app connects.
 */
@SuppressLint("ViewConstructor")
internal class RouterOnboardingView(
    private val activity: ComponentActivity,
    private val owner: LifecycleOwner,
    private val workspace: WorkspaceStore,
    private val coreProvider: () -> CoreApi? = { AuthGraph.core(activity) },
    private val onStartTask: (String) -> Unit,
    private val onOpenPlugins: () -> Unit,
    private val onDismissInput: () -> Unit,
    private val onAuthorizeUrl: (String) -> Unit = { activity.openLink(it) },
) : FrameLayout(activity) {
    private val style = QuestionCardStyle(activity)
    private val density = activity.resources.displayMetrics.density
    private val isDark =
        (activity.resources.configuration.uiMode and Configuration.UI_MODE_NIGHT_MASK) == Configuration.UI_MODE_NIGHT_YES
    private val surfaceCardFill = if (isDark) style.cardFill else style.bgPrimary
    private val surfaceElevatedPill = if (isDark) activity.color(R.color.token_bg_tertiary) else style.bgPrimary
    private val surfaceAuthElevated = if (isDark) activity.color(R.color.token_bg_quaternary) else activity.color(R.color.token_bg_primary)
    private val surfaceAuthRowFill = if (isDark) activity.color(R.color.token_bg_tertiary) else style.cardFill

    private var boundScope: ConversationScope? = null
    private var workspaceScope: WorkspaceScope? = null
    private var pluginsModel: PluginsModel? = null
    private var tasksJob: Job? = null
    private var recommendationsJob: Job? = null
    private var recommendationsFeed: RecommendationFeed? = null
    private var recommendationsRefreshing = false
    private var lastConnectedCount = 0
    private var lastScanningBrands: List<String> = emptyList()
    private var scanningPulse: ObjectAnimator? = null
    private var entrancePlayed = false
    private var remoteSource: String? = null
    private var deviceName: String? = null
    private var remoteTasks: List<OnboardingStarterTask>? = null
    private var pendingTask: OnboardingStarterTask? = null
    private var routinesStartedForWorkspace: String? = null
    private var accountJob: Job? = null
    private var topInsetPx = 0
    private var bottomInsetPx = 0

    private val resumeObserver = object : DefaultLifecycleObserver {
        override fun onResume(owner: LifecycleOwner) {
            val model = pluginsModel ?: return
            workspaceScope?.work?.launch { model.checkAuthorization() }
        }
    }

    // ---- Views ----
    private val content = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        clipChildren = false
        clipToPadding = false
    }
    private val scroll = ScrollContainer(activity).apply {
        clipToPadding = false
        addView(content, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
    }

    private val speakerLabel = TextView(activity).apply {
        DesignTypography.applyTo(this, Level.MINI, DesignFonts.medium)
        setTextColor(activity.color(R.color.token_text_tertiary))
        text = activity.getString(R.string.shell_router)
    }

    private val bubbleGreeting = OnboardingBubbleView(activity, hasTail = false)
    private val bubbleValue = OnboardingBubbleView(activity, hasTail = false)
    private val bubblePrompt = OnboardingBubbleView(activity, hasTail = true)

    internal val taskList = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        clipChildren = false
        clipToPadding = false
    }

    private val cardViews = LinkedHashMap<String, TaskCardView>()
    private var lastRecommendedIds: List<String> = emptyList()

    private val scanningLogos = FrameLayout(activity)
    private val scanningText = TextView(activity).apply {
        DesignTypography.applyTo(this, Level.MINI, DesignFonts.regular)
        setTextColor(activity.color(R.color.token_text_tertiary))
        maxLines = 1
        ellipsize = TextUtils.TruncateAt.END
        text = activity.getString(R.string.onboarding_weekly_scanning)
    }
    private val scanningBar = LinearLayout(activity).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        addView(scanningLogos, LinearLayout.LayoutParams(-2, -2))
        addView(scanningText, LinearLayout.LayoutParams(-2, -2).apply { marginStart = activity.dp(8) })
        isVisible = false
    }

    // ---- Integrated card footer ("Connect other apps") ----
    private val moreAppsLogos = FrameLayout(activity)
    private val moreAppsText = TextView(activity).apply {
        DesignTypography.applyTo(this, Level.MINI, DesignFonts.medium)
        setTextColor(activity.color(R.color.token_text_secondary))
        text = activity.getString(R.string.onboarding_connect_other_apps)
    }
    val moreAppsButton = LinearLayout(activity).apply {
        orientation = LinearLayout.HORIZONTAL
        gravity = Gravity.CENTER_VERTICAL
        minimumHeight = activity.dp(48)
        setPadding(activity.dp(14), activity.dp(12), activity.dp(14), activity.dp(12))
        addView(moreAppsLogos, LinearLayout.LayoutParams(-2, -2))
        addView(moreAppsText, LinearLayout.LayoutParams(0, -2, 1f).apply { marginStart = activity.dp(8) })
        addView(ImageView(activity).apply {
            setImageResource(R.drawable.ic_settings_chevron)
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
            imageTintList = ColorStateList.valueOf(activity.color(R.color.token_text_quaternary))
        }, LinearLayout.LayoutParams(activity.dp(16), activity.dp(16)).apply { marginStart = activity.dp(4) })
        isClickable = true
        isFocusable = true
        pressedFill()
        setOnClickListener {
            onDismissInput()
            onOpenPlugins()
        }
    }

    private val unifiedCard = object : LinearLayout(activity) {
        private val clipPath = Path()
        private val clipRect = RectF()
        private val cornerPx = activity.dp(20).toFloat()

        override fun onSizeChanged(w: Int, h: Int, oldw: Int, oldh: Int) {
            super.onSizeChanged(w, h, oldw, oldh)
            clipRect.set(0f, 0f, w.toFloat(), h.toFloat())
            clipPath.reset()
            clipPath.addRoundRect(clipRect, cornerPx, cornerPx, Path.Direction.CW)
        }

        override fun dispatchDraw(canvas: Canvas) {
            val save = canvas.save()
            canvas.clipPath(clipPath)
            super.dispatchDraw(canvas)
            canvas.restoreToCount(save)
        }
    }.apply {
        orientation = LinearLayout.VERTICAL
        val cornerPx = activity.dp(20).toFloat()
        background = GradientDrawable().apply {
            cornerRadius = cornerPx
            setColor(surfaceCardFill)
        }
        foreground = GradientDrawable().apply {
            cornerRadius = cornerPx
            setColor(android.graphics.Color.TRANSPARENT)
            setStroke(style.hairline, style.border)
        }
        clipToOutline = true
        elevation = density * 2f
        outlineAmbientShadowColor = SHADOW_XS
        outlineSpotShadowColor = SHADOW_XS
        addView(taskList, LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        addView(View(activity).apply {
            setBackgroundColor(style.border)
            alpha = 0.65f
        }, LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, style.hairline))
        addView(moreAppsButton, LinearLayout.LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
    }

    init {
        setBackgroundColor(activity.color(R.color.token_bg_primary))
        val avatarGutter = activity.dp(32)
        val sidePad = activity.dp(16)
        val trailingBubbleAllowance = activity.dp(20)

        content.addView(speakerLabel, LinearLayout.LayoutParams(-2, -2).apply {
            marginStart = avatarGutter + activity.dp(12)
            bottomMargin = activity.dp(6)
        })

        val bubbleStack = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            clipChildren = false
            clipToPadding = false
            addView(bubbleGreeting, LinearLayout.LayoutParams(-2, -2).apply { bottomMargin = activity.dp(4) })
            addView(bubbleValue, LinearLayout.LayoutParams(-2, -2).apply { bottomMargin = activity.dp(4) })
            addView(bubblePrompt, LinearLayout.LayoutParams(-2, -2))
        }

        val avatar = ImageView(activity).apply {
            setImageResource(R.drawable.ic_cue_mark)
            imageTintList = ColorStateList.valueOf(activity.color(R.color.token_text_primary))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        val threadRow = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.BOTTOM
            clipChildren = false
            clipToPadding = false
            addView(avatar, LinearLayout.LayoutParams(activity.dp(16), activity.dp(16)).apply {
                marginStart = activity.dp(4)
                marginEnd = avatarGutter - activity.dp(20)
                bottomMargin = activity.dp(8)
            })
            addView(bubbleStack, LinearLayout.LayoutParams(0, -2, 1f).apply { marginEnd = trailingBubbleAllowance })
        }
        content.addView(threadRow, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))

        content.addView(scanningBar, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
            marginStart = activity.dp(4)
            marginEnd = activity.dp(4)
            topMargin = activity.dp(12)
        })

        content.addView(unifiedCard, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT).apply {
            topMargin = activity.dp(14)
        })

        content.setPadding(sidePad, activity.dp(20), sidePad, activity.dp(24))
        content.setOnClickListener { onDismissInput() }

        addView(scroll, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.MATCH_PARENT))

        owner.lifecycle.addObserver(resumeObserver)
        accountJob = owner.lifecycleScope.launch {
            SettingsGraph.account(activity).state.collect { render() }
        }
        updateLogos(DEFAULT_OTHER_BRANDS)
        render()
    }

    /** Follows the workspace's plugin catalog and onboarding tasks for [scope]. */
    fun bindScope(scope: ConversationScope?) {
        if (scope === boundScope) return
        boundScope = scope
        pendingTask = null
        remoteSource = null
        deviceName = null
        remoteTasks = null
        tasksJob?.cancel()
        tasksJob = null
        recommendationsJob?.cancel()
        recommendationsJob = null
        recommendationsFeed = null
        recommendationsRefreshing = false
        lastConnectedCount = 0
        lastScanningBrands = emptyList()
        scanningPulse?.cancel()
        scanningPulse = null
        lastRecommendedIds = emptyList()
        workspaceScope?.close()
        workspaceScope = null
        pluginsModel = null
        if (scope != null && scope.workspaceId.isNotEmpty()) {
            val core = coreProvider()
            if (core != null) {
                val sessions = AuthConversationSessions(AuthGraph.get(activity))
                val wsScope = WorkspaceScope(core, sessions, scope, owner.lifecycleScope)
                val model = PluginsModel(wsScope)
                wsScope.onChange { render() }
                workspaceScope = wsScope
                pluginsModel = model
                model.follow()
                model.followNotices()

                val topic = JSONObject()
                    .put("topic", "onboardingTasks")
                    .put("workspace", scope.workspaceId)
                    .put("locale", Locale.getDefault().toLanguageTag())
                tasksJob = owner.lifecycleScope.launch {
                    core.subscribe(topic) { it as? JSONObject }.collect { value ->
                        val payload = (value as? TopicValue.Value)?.value
                        if (payload != null) {
                            applyRemotePayload(payload)
                            render()
                        }
                    }
                }

                val recTopic = JSONObject()
                    .put("topic", "recommendations")
                    .put("workspace", scope.workspaceId)
                    .put("timezone", TimeZone.getDefault().id)
                recommendationsJob = owner.lifecycleScope.launch {
                    core.subscribe(recTopic) { it as? JSONObject }.collect { value ->
                        val payload = (value as? TopicValue.Value)?.value
                        if (payload != null) {
                            recommendationsRefreshing =
                                payload.optBoolean("discovering", false) ||
                                    payload.optBoolean("refreshing", false)
                            val env = payload.optJSONObject("envelope")
                            if (env != null) {
                                recommendationsFeed = runCatching { RecommendationFeed.parse(env) }.getOrNull()
                            }
                            render()
                        }
                    }
                }
            }
        }
        render()
    }

    private fun applyRemotePayload(json: JSONObject) {
        remoteSource = json.optString("source").takeIf { it.isNotBlank() }
        deviceName = json.optString("deviceName").takeIf { it.isNotBlank() && it != "null" }
        val arr = json.optJSONArray("tasks") ?: return
        val parsed = ArrayList<OnboardingStarterTask>(arr.length())
        for (i in 0 until arr.length()) {
            val item = arr.optJSONObject(i) ?: continue
            val id = item.optString("id")
            val title = item.optString("title")
            val prompt = item.optString("prompt")
            if (id.isBlank() || title.isBlank() || prompt.isBlank()) continue
            val brand = item.optString("brand").ifBlank { "comma" }
            val reason = item.optString("reason").takeIf { it.isNotBlank() && it != "null" }
            val reqArr = item.optJSONArray("requiredPlugins") ?: JSONArray()
            val reqs = ArrayList<OnboardingRequiredPlugin>(reqArr.length())
            for (j in 0 until reqArr.length()) {
                val r = reqArr.optJSONObject(j) ?: continue
                val rid = r.optString("id")
                val rname = r.optString("name")
                if (rid.isBlank() || rname.isBlank()) continue
                reqs += OnboardingRequiredPlugin(
                    id = rid,
                    name = rname,
                    brand = r.optString("brand").ifBlank { rid },
                    installed = r.optBoolean("installed", false),
                )
            }
            parsed += OnboardingStarterTask(
                id = id,
                brandKey = brand,
                title = title,
                reason = reason,
                prompt = prompt,
                requiredPlugins = reqs,
            )
        }
        if (parsed.isNotEmpty()) remoteTasks = parsed
    }

    fun setInsets(top: Int, bottom: Int) {
        if (top == topInsetPx && bottom == bottomInsetPx) return
        topInsetPx = top
        bottomInsetPx = bottom
        val sidePad = activity.dp(16)
        content.setPadding(sidePad, top + activity.dp(16), sidePad, bottom + activity.dp(24))
    }

    fun release() {
        owner.lifecycle.removeObserver(resumeObserver)
        accountJob?.cancel()
        accountJob = null
        tasksJob?.cancel()
        tasksJob = null
        recommendationsJob?.cancel()
        recommendationsJob = null
        recommendationsFeed = null
        recommendationsRefreshing = false
        lastConnectedCount = 0
        lastScanningBrands = emptyList()
        scanningPulse?.cancel()
        scanningPulse = null
        workspaceScope?.close()
        workspaceScope = null
        pluginsModel = null
        pendingTask = null
    }

    internal fun cardForId(id: String): View? = cardViews[id]?.headerRow

    internal fun cancelButtonForId(id: String): View? = cardViews[id]?.cancelButton

    private fun unconnectedPlugin(task: OnboardingStarterTask, plugins: List<Plugin>): OnboardingRequiredPlugin? {
        for (req in task.requiredPlugins) {
            val live = plugins.firstOrNull { it.id == req.id }
            if (live != null) {
                if (!live.installed) return req
            } else if (!req.installed) {
                return req
            }
        }
        return null
    }

    private fun localFallbackTasks(plugins: List<Plugin>, loaded: Boolean): List<OnboardingStarterTask> {
        val list = ArrayList<OnboardingStarterTask>(3)
        val google = plugins.firstOrNull { !it.locked && isGoogle(it) }
        if (google != null) {
            list += OnboardingStarterTask(
                id = "starter:inbox",
                brandKey = "gmail",
                title = activity.getString(R.string.onboarding_task_inbox_title),
                reason = null,
                prompt = activity.getString(R.string.onboarding_task_inbox_prompt),
                requiredPlugins = listOf(
                    OnboardingRequiredPlugin(google.id, activity.getString(R.string.onboarding_service_gmail), "gmail", google.installed)
                ),
            )
            list += OnboardingStarterTask(
                id = "starter:meetings",
                brandKey = "googlecalendar",
                title = activity.getString(R.string.onboarding_task_meetings_title),
                reason = null,
                prompt = activity.getString(R.string.onboarding_task_meetings_prompt),
                requiredPlugins = listOf(
                    OnboardingRequiredPlugin(google.id, activity.getString(R.string.onboarding_service_calendar), "googlecalendar", google.installed)
                ),
            )
        } else if (!loaded) {
            list += OnboardingStarterTask(
                id = "starter:inbox",
                brandKey = "gmail",
                title = activity.getString(R.string.onboarding_task_inbox_title),
                reason = null,
                prompt = activity.getString(R.string.onboarding_task_inbox_prompt),
                requiredPlugins = listOf(
                    OnboardingRequiredPlugin("google", activity.getString(R.string.onboarding_service_gmail), "gmail", false)
                ),
            )
            list += OnboardingStarterTask(
                id = "starter:meetings",
                brandKey = "googlecalendar",
                title = activity.getString(R.string.onboarding_task_meetings_title),
                reason = null,
                prompt = activity.getString(R.string.onboarding_task_meetings_prompt),
                requiredPlugins = listOf(
                    OnboardingRequiredPlugin("google", activity.getString(R.string.onboarding_service_calendar), "googlecalendar", false)
                ),
            )
        } else {
            val unlocked = plugins.filterNot { it.locked }
            val github = unlocked.firstOrNull { it.id == "github" || it.brand.equals("github", ignoreCase = true) }
            if (github != null) {
                list += OnboardingStarterTask(
                    id = "starter:github",
                    brandKey = "github",
                    title = activity.getString(R.string.onboarding_task_github_title),
                    reason = null,
                    prompt = activity.getString(R.string.onboarding_task_github_prompt),
                    requiredPlugins = listOf(OnboardingRequiredPlugin(github.id, github.name, "github", github.installed)),
                )
            }
            val other = FALLBACK_PLUGIN_ORDER
                .firstNotNullOfOrNull { id -> unlocked.firstOrNull { it.id == id && it.id != "github" } }
                ?: unlocked.firstOrNull { it.id != "github" }
            if (other != null) {
                list += OnboardingStarterTask(
                    id = "starter:custom:${other.id}",
                    brandKey = other.brand,
                    title = activity.getString(R.string.onboarding_task_custom_title, other.name),
                    reason = null,
                    prompt = activity.getString(R.string.onboarding_task_custom_prompt, other.name),
                    requiredPlugins = listOf(OnboardingRequiredPlugin(other.id, other.name, other.brand, other.installed)),
                )
            }
        }

        list += OnboardingStarterTask(
            id = "starter:news",
            brandKey = "comma",
            title = activity.getString(R.string.onboarding_task_news_title),
            reason = null,
            prompt = activity.getString(R.string.onboarding_task_news_prompt),
            requiredPlugins = emptyList(),
        )
        return list
    }

    private fun render() {
        val model = pluginsModel
        val plugins = model?.plugins.orEmpty()
        val connected = plugins.filter { it.installed }
        val hasConnected = connected.isNotEmpty()
        val loaded = model?.loaded == true
        val isComputer = remoteSource == "computer" && !remoteTasks.isNullOrEmpty()

        val recommended = extractRecommendedTasks(recommendationsFeed)
        val showingRecommendations = recommended.isNotEmpty()
        val isScanning = hasConnected && !showingRecommendations &&
            (recommendationsRefreshing || recommendationsFeed?.isRefreshing == true)

        val name = firstName()
        bubbleGreeting.isVisible = !showingRecommendations && !isComputer
        bubbleGreeting.text = if (name != null) {
            activity.getString(R.string.onboarding_greeting_named, name)
        } else {
            activity.getString(R.string.onboarding_greeting)
        }
        bubbleValue.text = when {
            showingRecommendations ->
                activity.getString(R.string.onboarding_weekly_found)
            isComputer && !deviceName.isNullOrBlank() ->
                activity.getString(R.string.onboarding_computer_value_prop_named, deviceName)
            isComputer ->
                activity.getString(R.string.onboarding_computer_value_prop)
            else ->
                activity.getString(R.string.onboarding_value_prop)
        }
        bubblePrompt.text = activity.getString(
            when {
                showingRecommendations -> R.string.onboarding_weekly_pick
                isComputer -> R.string.onboarding_computer_pick_prompt
                else -> R.string.onboarding_pick_task_prompt
            }
        )

        scanningBar.isVisible = isScanning
        if (isScanning) {
            val scanBrands = connected.map { it.brand }.take(4).ifEmpty { DEFAULT_OTHER_BRANDS }
            if (scanBrands != lastScanningBrands) {
                lastScanningBrands = scanBrands
                scanningLogos.removeAllViews()
                scanningLogos.addView(LogoStack(activity, scanBrands))
            }
            if (scanningPulse == null && ValueAnimator.areAnimatorsEnabled()) {
                scanningPulse = ObjectAnimator.ofFloat(scanningText, View.ALPHA, 1f, 0.48f).apply {
                    duration = 1050L
                    repeatMode = ValueAnimator.REVERSE
                    repeatCount = ValueAnimator.INFINITE
                    start()
                }
            }
        } else {
            scanningPulse?.cancel()
            scanningPulse = null
            scanningText.alpha = 1f
        }
        maybePlayEntranceAnimation()

        if (hasConnected) {
            startRoutinesIfNeeded(plugins.count { it.installed })
        } else {
            lastConnectedCount = 0
        }

        val pending = pendingTask
        if (pending != null && unconnectedPlugin(pending, plugins) == null) {
            pendingTask = null
            onStartTask(pending.prompt)
        }

        val tasks = remoteTasks?.takeIf { it.isNotEmpty() } ?: localFallbackTasks(plugins, loaded)
        if (showingRecommendations) {
            val recKeys = recommended.map { it.id }
            if (lastRecommendedIds != recKeys || cardViews.isNotEmpty()) {
                cardViews.clear()
                taskList.removeAllViews()
                lastRecommendedIds = recKeys
                recommended.forEachIndexed { index, item ->
                    taskList.addView(
                        buildRecommendedRow(item, showTopDivider = index > 0),
                        LinearLayout.LayoutParams(
                            LinearLayout.LayoutParams.MATCH_PARENT,
                            LinearLayout.LayoutParams.WRAP_CONTENT,
                        ),
                    )
                }
            }
        } else {
            val desiredKeys = tasks.map { it.id }
            if (lastRecommendedIds.isNotEmpty() || cardViews.keys.toList() != desiredKeys) {
                lastRecommendedIds = emptyList()
                cardViews.clear()
                taskList.removeAllViews()
                tasks.forEachIndexed { index, task ->
                    val card = TaskCardView(task, showTopDivider = index > 0)
                    cardViews[task.id] = card
                    taskList.addView(card, LinearLayout.LayoutParams(
                        LinearLayout.LayoutParams.MATCH_PARENT,
                        LinearLayout.LayoutParams.WRAP_CONTENT,
                    ))
                }
            }

            var prevAuthorizing = false
            for (task in tasks) {
                val card = cardViews[task.id] ?: continue
                val missing = unconnectedPlugin(task, plugins)
                val activeReq = missing ?: task.requiredPlugins.firstOrNull()
                val livePlugin = activeReq?.let { r -> plugins.firstOrNull { it.id == r.id } }
                val isConnected = missing == null
                val isPending = pendingTask?.id == task.id
                val authorizing = isPending && livePlugin != null && model != null &&
                    (livePlugin.authorizing || (model.authorizationPlugin == livePlugin.id && model.authorizationUrl != null))
                val working = isPending && livePlugin?.working == true
                val error = if (isPending) model?.scope?.error else null
                card.bind(
                    task = task,
                    activeReq = activeReq,
                    loaded = loaded,
                    connected = isConnected,
                    authorizing = authorizing,
                    prevAuthorizing = prevAuthorizing,
                    working = working,
                    busy = model?.scope?.busy == true,
                    errorText = error?.let { activity.describe(it) },
                )
                prevAuthorizing = authorizing
            }
        }

        moreAppsText.text = activity.getString(
            if (hasConnected) R.string.onboarding_manage_apps else R.string.onboarding_connect_other_apps
        )

        val excluded = tasks.flatMap { t -> t.requiredPlugins.map { it.id } }.toSet()
        val otherBrands = plugins
            .filter { it.id !in excluded && !it.locked }
            .map { it.brand }
            .take(3)
            .ifEmpty { DEFAULT_OTHER_BRANDS }
        updateLogos(otherBrands)
    }

    private fun handleTaskTap(task: OnboardingStarterTask) {
        onDismissInput()
        val model = pluginsModel
        val plugins = model?.plugins.orEmpty()
        val missing = unconnectedPlugin(task, plugins)
        if (missing == null) {
            pendingTask = null
            onStartTask(task.prompt)
            return
        }
        if (model == null || !model.loaded) return
        val plugin = model.plugins.firstOrNull { it.id == missing.id } ?: return
        if (plugin.installed) {
            pendingTask = null
            onStartTask(task.prompt)
            return
        }
        model.scope.error = null
        pendingTask = task
        render()
        workspaceScope?.work?.launch {
            val url = model.install(plugin, origin = "onboarding")
            if (url != null) {
                onAuthorizeUrl(url)
            } else if (model.plugins.any { it.id == missing.id && it.installed }) {
                pendingTask = null
                onStartTask(task.prompt)
            }
            render()
        }
    }

    private fun handleReopen(task: OnboardingStarterTask) {
        val model = pluginsModel ?: return
        val req = unconnectedPlugin(task, model.plugins) ?: task.requiredPlugins.firstOrNull() ?: return
        val plugin = model.plugins.firstOrNull { it.id == req.id } ?: return
        val url = model.authorizationUrl?.takeIf { model.authorizationPlugin == plugin.id }
        if (url != null) {
            onAuthorizeUrl(url)
        } else {
            workspaceScope?.work?.launch {
                val fresh = model.install(plugin, origin = "onboarding")
                if (fresh != null) onAuthorizeUrl(fresh)
            }
        }
    }

    private fun handleCancel(task: OnboardingStarterTask) {
        val model = pluginsModel ?: return
        val req = unconnectedPlugin(task, model.plugins) ?: task.requiredPlugins.firstOrNull() ?: return
        val plugin = model.plugins.firstOrNull { it.id == req.id } ?: return
        pendingTask = null
        render()
        workspaceScope?.work?.launch { model.cancel(plugin) }
    }

    override fun onVisibilityChanged(changedView: View, visibility: Int) {
        super.onVisibilityChanged(changedView, visibility)
        if (visibility == View.VISIBLE) {
            maybePlayEntranceAnimation()
        }
    }

    private fun maybePlayEntranceAnimation() {
        if (entrancePlayed || visibility != View.VISIBLE) return
        entrancePlayed = true
        playEntranceAnimation()
    }

    private fun playEntranceAnimation() {
        if (!ValueAnimator.areAnimatorsEnabled()) return
        val ease = PathInterpolator(0.22f, 1f, 0.36f, 1f)
        val rise = activity.dp(8).toFloat()
        val targets = if (bubbleGreeting.isVisible) {
            listOf(
                bubbleGreeting to 0L,
                bubbleValue to 120L,
                bubblePrompt to 240L,
                unifiedCard to 300L,
            )
        } else {
            listOf(
                bubbleValue to 0L,
                bubblePrompt to 120L,
                unifiedCard to 200L,
            )
        }
        for ((view, delayMs) in targets) {
            view.alpha = 0f
            view.translationY = rise
            view.animate()
                .alpha(1f)
                .translationY(0f)
                .setStartDelay(delayMs)
                .setDuration(340L)
                .setInterpolator(ease)
                .start()
        }
    }

    private fun extractRecommendedTasks(feed: RecommendationFeed?): List<RecommendedOnboardingTask> {
        if (feed == null) return emptyList()
        val rows = ArrayList<RecommendedOnboardingTask>()
        val seen = HashSet<String>()
        for (platform in feed.platforms) {
            val brandKey = RecommendationSource.brandKey(platform.source?.appId)
                ?: RecommendationSource.brandKey(platform.name)
                ?: "comma"
            for (card in platform.cards) {
                for (item in card.items) {
                    val action = item.action as? RecommendationAction.Prompt ?: continue
                    val prompt = action.prompt.trim()
                    if (prompt.isEmpty()) continue
                    val title = (item.objective ?: item.title ?: RecommendationPart.plainText(item.parts)).trim()
                    if (title.isEmpty()) continue
                    val key = "${card.id}:${item.id}"
                    if (!seen.add(key)) continue
                    rows += RecommendedOnboardingTask(
                        id = key,
                        title = title,
                        platformName = platform.name,
                        brandKey = brandKey,
                        prompt = prompt,
                    )
                }
            }
        }
        return rows
    }

    private fun buildRecommendedRow(item: RecommendedOnboardingTask, showTopDivider: Boolean): View {
        val container = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
        }
        if (showTopDivider) {
            container.addView(View(activity).apply {
                setBackgroundColor(style.border)
                alpha = 0.65f
            }, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, style.hairline).apply {
                marginStart = activity.dp(58)
                marginEnd = activity.dp(14)
            })
        }

        val iconView = ImageView(activity).apply {
            scaleType = ImageView.ScaleType.FIT_CENTER
            setImageDrawable(ProviderMarks.drawable(activity, item.brandKey))
        }
        val iconFrame = FrameLayout(activity).apply {
            background = GradientDrawable().apply {
                cornerRadius = style.dp(9f).toFloat()
                setColor(surfaceElevatedPill)
                setStroke(style.hairline, style.border)
            }
            addView(iconView, LayoutParams(style.dp(18f), style.dp(18f), Gravity.CENTER))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        val titleView = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.REGULAR, DesignFonts.medium)
            textSize = 14.5f
            setLineHeight(TypedValue.COMPLEX_UNIT_SP, 20f)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(style.textPrimary)
            text = item.title
        }
        val platformView = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.MINI)
            setTextColor(activity.color(R.color.token_text_tertiary))
            text = item.platformName
        }
        val textColumn = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            addView(titleView)
            addView(platformView, LinearLayout.LayoutParams(-1, -2).apply { topMargin = activity.dp(2) })
        }
        val chevron = ImageView(activity).apply {
            setImageResource(R.drawable.ic_settings_chevron)
            imageTintList = ColorStateList.valueOf(activity.color(R.color.token_text_quaternary))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        val row = LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = activity.dp(56)
            setPadding(activity.dp(14), activity.dp(12), activity.dp(14), activity.dp(12))
            isClickable = true
            isFocusable = true
            pressedFill()
            contentDescription = "${item.title}, ${item.platformName}"
            setOnClickListener {
                onDismissInput()
                onStartTask(item.prompt)
            }
            addView(iconFrame, LinearLayout.LayoutParams(activity.dp(32), activity.dp(32)))
            addView(textColumn, LinearLayout.LayoutParams(0, -2, 1f).apply {
                marginStart = activity.dp(12)
                marginEnd = activity.dp(8)
            })
            addView(chevron, LinearLayout.LayoutParams(activity.dp(16), activity.dp(16)))
        }
        container.addView(row, LinearLayout.LayoutParams(LinearLayout.LayoutParams.MATCH_PARENT, LinearLayout.LayoutParams.WRAP_CONTENT))
        return container
    }

    private var lastBrands: List<String> = emptyList()

    private fun updateLogos(brands: List<String>) {
        if (brands == lastBrands) return
        lastBrands = brands
        moreAppsLogos.removeAllViews()
        moreAppsLogos.addView(LogoStack(activity, brands))
    }

    private fun startRoutinesIfNeeded(connectedCount: Int) {
        val wsScope = workspaceScope ?: return
        if (!wsScope.current) return
        val isFirstStart = routinesStartedForWorkspace != wsScope.workspaceId
        val newlyConnected = lastConnectedCount in 0 until connectedCount
        lastConnectedCount = connectedCount
        if (!isFirstStart && !newlyConnected) return
        routinesStartedForWorkspace = wsScope.workspaceId
        val method = if (isFirstStart) "recommendations.start" else "recommendations.refresh"
        val params = if (isFirstStart) {
            JSONObject().put("timezone", TimeZone.getDefault().id)
        } else {
            JSONObject()
        }
        wsScope.work.launch {
            runCatching {
                wsScope.call(
                    method,
                    params,
                    workspaceParameter = true,
                )
            }
            workspace.routines.load()
        }
    }

    private fun firstName(): String? {
        val settings = SettingsGraph.account(activity).state.value
        val account = (AuthGraph.get(activity).state.value as? AuthState.Connected)?.account
        val name = settings.profile?.name?.takeIf { it.isNotBlank() } ?: account?.name?.takeIf { it.isNotBlank() }
        if (name != null) return name.trim().split(Regex("\\s+")).first()
        val email = settings.profile?.email ?: account?.email ?: return null
        return email.substringBefore('@').takeIf { it.isNotBlank() }
    }

    private inner class TaskCardView(
        initial: OnboardingStarterTask,
        private val showTopDivider: Boolean,
    ) : LinearLayout(activity) {
        private var currentTask = initial

        private val topDivider = View(activity).apply {
            setBackgroundColor(style.border)
            alpha = 0.65f
            isVisible = showTopDivider
        }

        private val rowSurface = GradientDrawable().apply {
            cornerRadius = 0f
            setColor(android.graphics.Color.TRANSPARENT)
        }

        private val markGlyph = ImageView(activity)
        private val markTileBg = GradientDrawable().apply {
            cornerRadius = style.dp(9f).toFloat()
            setColor(surfaceElevatedPill)
            setStroke(style.hairline, style.border)
        }
        private val markTile = FrameLayout(activity).apply {
            background = markTileBg
            addView(markGlyph, LayoutParams(style.dp(18f), style.dp(18f), Gravity.CENTER))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }

        private val titleView = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.REGULAR, DesignFonts.medium)
            textSize = 14.5f
            setLineHeight(TypedValue.COMPLEX_UNIT_SP, 20f)
            maxLines = 2
            ellipsize = TextUtils.TruncateAt.END
            setTextColor(style.textPrimary)
        }
        private val reasonView = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.MINI)
            setTextColor(activity.color(R.color.token_text_tertiary))
            isVisible = false
        }
        private val subtitleView = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.MINI)
            setTextColor(activity.color(R.color.token_text_tertiary))
        }
        private val actionPill = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.MINI, DesignFonts.medium)
            textSize = 13f
            setTextColor(style.textPrimary)
            gravity = Gravity.CENTER
            minHeight = activity.dp(30)
            setPadding(activity.dp(12), activity.dp(5), activity.dp(12), activity.dp(5))
            background = GradientDrawable().apply {
                cornerRadius = activity.dp(999).toFloat()
                setColor(surfaceAuthRowFill)
                setStroke(style.hairline, style.border)
            }
        }
        private val chevron = ImageView(activity).apply {
            setImageResource(R.drawable.ic_settings_chevron)
            imageTintList = ColorStateList.valueOf(activity.color(R.color.token_text_quaternary))
            importantForAccessibility = IMPORTANT_FOR_ACCESSIBILITY_NO
        }
        private val spinner = ProgressBar(activity).apply {
            isIndeterminate = true
            indeterminateTintList = ColorStateList.valueOf(style.textSecondary)
            isVisible = false
        }

        val headerRow = LinearLayout(activity).apply {
            orientation = HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            minimumHeight = activity.dp(56)
            setPadding(activity.dp(14), activity.dp(12), activity.dp(14), activity.dp(12))
            addView(markTile, LayoutParams(activity.dp(32), activity.dp(32)))
            addView(LinearLayout(activity).apply {
                orientation = VERTICAL
                addView(titleView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
                addView(reasonView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                    topMargin = activity.dp(2)
                })
                addView(subtitleView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                    topMargin = activity.dp(2)
                })
            }, LayoutParams(0, LayoutParams.WRAP_CONTENT, 1f).apply {
                marginStart = activity.dp(12)
                marginEnd = activity.dp(8)
            })
            addView(actionPill, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
            addView(chevron, LayoutParams(activity.dp(16), activity.dp(16)))
            addView(spinner, LayoutParams(activity.dp(18), activity.dp(18)))
            isClickable = true
            isFocusable = true
            pressedFill()
            setOnClickListener { handleTaskTap(currentTask) }
        }

        private val errorView = TextView(activity).apply {
            style.note.applyTo(this)
            setTextColor(activity.color(R.color.token_text_error_primary))
            setPadding(activity.dp(58), 0, activity.dp(14), activity.dp(10))
            isVisible = false
        }

        val reopenButton = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.MINI, DesignFonts.medium)
            textSize = 13f
            setTextColor(style.textPrimary)
            gravity = Gravity.CENTER
            text = activity.getString(R.string.chat_request_reopen)
            minHeight = activity.dp(34)
            setPadding(activity.dp(14), activity.dp(6), activity.dp(14), activity.dp(6))
            background = GradientDrawable().apply {
                cornerRadius = activity.dp(999).toFloat()
                setColor(surfaceAuthElevated)
                setStroke(style.hairline, style.border)
            }
            isClickable = true
            isFocusable = true
            tactile(0.98f)
        }
        val cancelButton = TextView(activity).apply {
            DesignTypography.applyTo(this, Level.MINI, DesignFonts.medium)
            textSize = 13f
            setTextColor(activity.color(R.color.token_text_secondary))
            gravity = Gravity.CENTER
            text = activity.getString(R.string.shell_cancel)
            minHeight = activity.dp(34)
            setPadding(activity.dp(12), activity.dp(6), activity.dp(12), activity.dp(6))
            isClickable = true
            isFocusable = true
            tactile(0.98f)
        }
        private val authorizingBox = LinearLayout(activity).apply {
            orientation = VERTICAL
            setPadding(activity.dp(58), 0, activity.dp(14), activity.dp(12))
            addView(TextView(activity).apply {
                style.note.applyTo(this)
                setTextColor(style.textSecondary)
                text = activity.getString(R.string.chat_request_waiting_browser)
            }, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
            addView(LinearLayout(activity).apply {
                orientation = HORIZONTAL
                gravity = Gravity.CENTER_VERTICAL
                addView(reopenButton, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
                addView(cancelButton, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT).apply {
                    marginStart = activity.dp(8)
                })
            }, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT).apply {
                topMargin = activity.dp(10)
            })
            isVisible = false
        }

        private val rowContent = LinearLayout(activity).apply {
            orientation = VERTICAL
            background = rowSurface
            addView(headerRow, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
            addView(errorView, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
            addView(authorizingBox, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
        }

        init {
            orientation = VERTICAL
            addView(topDivider, LayoutParams(LayoutParams.MATCH_PARENT, style.hairline).apply {
                marginStart = activity.dp(58)
                marginEnd = activity.dp(14)
            })
            addView(rowContent, LayoutParams(LayoutParams.MATCH_PARENT, LayoutParams.WRAP_CONTENT))
            cancelButton.setOnClickListener { handleCancel(currentTask) }
            reopenButton.setOnClickListener { handleReopen(currentTask) }
        }

        fun bind(
            task: OnboardingStarterTask,
            activeReq: OnboardingRequiredPlugin?,
            loaded: Boolean,
            connected: Boolean,
            authorizing: Boolean,
            prevAuthorizing: Boolean,
            working: Boolean,
            busy: Boolean,
            errorText: String?,
        ) {
            currentTask = task
            markGlyph.setImageDrawable(ProviderMarks.drawable(activity, task.brandKey))
            titleView.text = task.title
            val reason = task.reason?.takeIf { it.isNotBlank() }
            reasonView.text = reason.orEmpty()
            reasonView.isVisible = reason != null

            val sub = when {
                activeReq == null -> activity.getString(R.string.onboarding_task_no_app)
                connected -> activity.getString(R.string.onboarding_task_service_ready, activeReq.name)
                else -> activity.getString(R.string.onboarding_task_requires_service, activeReq.name)
            }
            subtitleView.text = sub
            subtitleView.isVisible = sub.isNotBlank()
            subtitleView.setTextColor(activity.color(R.color.token_text_tertiary))

            val needsConnect = activeReq != null && !connected
            actionPill.text = activity.getString(R.string.onboarding_action_connect)

            val needsLoading = task.requiredPlugins.isNotEmpty() && !loaded
            headerRow.isEnabled = !needsLoading && !authorizing && !working
            headerRow.alpha = if (needsLoading) 0.65f else 1f
            spinner.isVisible = working
            actionPill.isVisible = !working && !authorizing && needsConnect
            chevron.isVisible = !working && !authorizing && !needsConnect

            errorView.text = errorText.orEmpty()
            errorView.isVisible = errorText != null
            authorizingBox.isVisible = errorText == null && authorizing
            cancelButton.isEnabled = !busy
            cancelButton.alpha = if (busy) 0.5f else 1f

            topDivider.isVisible = showTopDivider && !authorizing && !prevAuthorizing
            rowSurface.setColor(if (authorizing) surfaceAuthRowFill else android.graphics.Color.TRANSPARENT)
            markTileBg.setColor(if (authorizing) surfaceAuthElevated else surfaceElevatedPill)
        }
    }

    /** A single native assistant bubble matching ChatMessageCell's fill, radius, padding, and leading tail. */
    private class OnboardingBubbleView(context: Context, private val hasTail: Boolean) : FrameLayout(context) {
        private val density = context.resources.displayMetrics.density
        private val radiusPx = BubbleTail.RADIUS_DP * density
        private val tailDepthPx = if (hasTail) (BubbleTail.DEPTH_DP * density).toInt() else 0
        private val paint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            color = context.color(R.color.token_markdown_bg_message)
            style = Paint.Style.FILL
        }
        private val path = Path()
        private val scratch = Path()
        private val rect = RectF()

        private val label = TextView(context).apply {
            DesignTypography.applyTo(this, Level.REGULAR)
            setTextColor(context.color(R.color.token_markdown_text_primary))
        }

        var text: CharSequence
            get() = label.text
            set(value) { label.text = value }

        init {
            setWillNotDraw(false)
            setPadding(context.dp(13), context.dp(9), context.dp(13), context.dp(9) + tailDepthPx)
            addView(label, LayoutParams(LayoutParams.WRAP_CONTENT, LayoutParams.WRAP_CONTENT))
        }

        override fun onDraw(canvas: Canvas) {
            rect.set(0f, 0f, width.toFloat(), (height - tailDepthPx).toFloat())
            if (hasTail) {
                BubbleTail.outline(path, scratch, rect, radiusPx, right = false, density = density)
                canvas.drawPath(path, paint)
            } else {
                canvas.drawRoundRect(rect, radiusPx, radiusPx, paint)
            }
            super.onDraw(canvas)
        }
    }

    internal companion object {
        private const val SHADOW_XS = 0xFF101828.toInt()
        private val FALLBACK_PLUGIN_ORDER = listOf("github", "slack", "linear", "notion", "feishu")
        private val DEFAULT_OTHER_BRANDS = listOf("github", "slack", "notion")

        fun isGoogle(plugin: Plugin): Boolean {
            val id = plugin.id.lowercase()
            val brand = plugin.brand.lowercase()
            return id == "google" || id == "google-workspace" || brand == "google" || brand == "google-workspace" || brand == "googleworkspace"
        }
    }
}
