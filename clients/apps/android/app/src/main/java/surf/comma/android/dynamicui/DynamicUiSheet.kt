package surf.comma.android.dynamicui

import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.text.TextUtils
import android.view.Gravity
import android.widget.FrameLayout
import android.widget.LinearLayout
import androidx.activity.ComponentActivity
import androidx.core.view.isVisible
import androidx.lifecycle.lifecycleScope
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.launch
import surf.comma.android.BuildConfig
import surf.comma.android.R
import surf.comma.android.auth.AuthGraph
import surf.comma.android.scroll.widget.ScrollContainer
import surf.comma.android.settings.SettingsDialog
import surf.comma.android.ui.AppearanceStore
import surf.comma.android.ui.kit.ActivityIndicator
import surf.comma.android.ui.kit.CapsuleButton
import surf.comma.android.ui.kit.CommaSheet
import surf.comma.android.ui.kit.dp
import surf.comma.android.ui.kit.label
import surf.comma.android.ui.kit.rounded
import surf.comma.android.ui.theme.DesignTypography.Level
import surf.comma.android.workspace.WorkspaceGraph

/**
 * One chat widget in a full-height sheet, after a tap: renders CIR v1 and legacy v4/v5 payloads
 * natively in Kotlin via [CirCardView], falling back to [DynamicUiWebHost] only for legacy
 * script/HTML widgets. Proposals reach the chat draft only through Add to draft; links open
 * only after member confirmation.
 */
class DynamicUiSheet private constructor(
    activity: ComponentActivity,
    private val model: DynamicUiModel,
    private val scope: CoroutineScope,
    private val fillDraft: (String) -> Unit,
) : CommaSheet(activity, activity.getString(R.string.dynamic_ui_title), Detent.LARGE) {
    private val stage = FrameLayout(activity)
    private val progress = ActivityIndicator(activity)
    private val failure = activity.label(Level.REGULAR, R.color.token_text_secondary, lines = 4).apply {
        gravity = Gravity.CENTER
        isVisible = false
    }
    private val proposalText = activity.label(Level.REGULAR, R.color.token_text_primary, lines = 6).apply {
        ellipsize = TextUtils.TruncateAt.END
    }
    private val proposal = LinearLayout(activity).apply {
        orientation = LinearLayout.VERTICAL
        background = rounded(activity.getColor(R.color.token_bg_secondary), activity.resources.getDimension(R.dimen.card_corner))
        val margin = activity.resources.getDimensionPixelSize(R.dimen.spacing_xl)
        setPadding(margin, margin, margin, margin)
        isVisible = false
    }
    private var nativeHost: ScrollContainer? = null
    private var host: DynamicUiWebHost? = null
    private var linkDialog: SettingsDialog? = null
    private var shownLink: String? = null

    init {
        val margin = activity.resources.getDimensionPixelSize(R.dimen.spacing_xl)
        stage.addView(progress, FrameLayout.LayoutParams(activity.dp(20), activity.dp(20), Gravity.CENTER))
        stage.addView(failure, FrameLayout.LayoutParams(-1, -2, Gravity.CENTER).apply {
            marginStart = margin
            marginEnd = margin
        })
        proposal.addView(proposalText, LinearLayout.LayoutParams(-1, -2))
        proposal.addView(LinearLayout(activity).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.END
            addView(CapsuleButton(activity, activity.getString(R.string.settings_cancel)).apply {
                setOnClickListener { model.dismissProposal() }
            })
            addView(CapsuleButton(activity, activity.getString(R.string.dynamic_ui_add_to_draft)).apply {
                setOnClickListener {
                    model.takeProposal()?.let(fillDraft)
                    dismiss()
                }
            }, LinearLayout.LayoutParams(-2, -2).apply { marginStart = activity.dp(8) })
        }, LinearLayout.LayoutParams(-1, -2).apply { topMargin = activity.dp(12) })
        setContent(LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(activity.getColor(R.color.token_card_primary))
            addView(stage, LinearLayout.LayoutParams(-1, 0, 1f))
            addView(proposal, LinearLayout.LayoutParams(-1, -2).apply {
                marginStart = margin
                marginEnd = margin
                bottomMargin = margin
            })
        })
    }

    override fun onShown() {
        model.start()
        DynamicUiInlineStore.get().consumeInlineEvent(model.target.id)?.let(model::receive)
        scope.launch { model.state.collect(::render) }
    }

    private fun render(state: DynamicUiModel.State) {
        val ui = state.ui
        if (nativeHost == null && host == null && ui != null && state.stateLoaded && state.unavailable == null && state.failure == null) {
            val cir = V5ToCir.normalize(ui)
            if (cir != null) startNativeCir(cir, state.savedState) else startWebFallback()
        }
        val reason = when {
            state.failure != null -> activity.getString(state.failure)
            state.unavailable != null -> activity.getString(state.unavailable)
            else -> null
        }
        failure.text = reason
        failure.isVisible = reason != null
        nativeHost?.isVisible = reason == null
        host?.webView?.isVisible = reason == null
        progress.isVisible = reason == null && !state.runtimeReady
        proposalText.text = state.proposal
        proposal.isVisible = state.proposal != null
        if (state.link != shownLink) {
            shownLink = state.link
            linkDialog?.dismiss()
            linkDialog = state.link?.let { link ->
                LinkDialog(activity, link, open = { model.takeLink(link)?.let(::open) }, close = { model.dismissLink(link) })
                    .also { it.show() }
            }
        }
    }

    private fun startNativeCir(cir: CirPayload, savedState: Any?) {
        val dark = AppearanceStore.isNight(activity)
        val margin = activity.resources.getDimensionPixelSize(R.dimen.spacing_xl)
        val initState = CirVm.initState(cir, CirJson.decodeStateMap(savedState))
        val cirView = CirCardView(activity).apply {
            setPadding(margin, margin, margin, margin)
            bind(
                payload = cir,
                size = CirSize.EXPANDED,
                state = initState,
                nowMs = DynamicUiInlineStore.get().nowMs(),
                dark = dark,
                accountId = DynamicUiInlineStore.get().activeAccountId(activity),
                callbacks = CirCallbacks(
                    onStateChanged = { next ->
                        DynamicUiInlineStore.get().saveState(
                            context = activity,
                            stateKey = model.stateKey,
                            payload = cir,
                            nextState = next,
                            onError = { model.fail() },
                        )
                    },
                    onCopy = { text ->
                        val cm = activity.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
                        cm?.setPrimaryClip(ClipData.newPlainText("comma", text))
                    },
                    onRequest = { text -> model.receive(DynamicUiEvent.Request(text)) },
                    onOpenUrl = { url ->
                        if (DynamicUiEvent.isOpenableLink(url)) model.receive(DynamicUiEvent.OpenLink(url))
                    },
                ),
            )
        }
        val scroller = ScrollContainer(activity).apply {
            orientation = ScrollContainer.VERTICAL
            addView(cirView, FrameLayout.LayoutParams(FrameLayout.LayoutParams.MATCH_PARENT, FrameLayout.LayoutParams.WRAP_CONTENT))
        }
        nativeHost = scroller
        stage.addView(scroller, 0, FrameLayout.LayoutParams(-1, -1))
        model.receive(DynamicUiEvent.Ready)
    }

    private fun startWebFallback() {
        val dark = AppearanceStore.isNight(activity)
        val runtime = runCatching { DynamicUiWebHost(activity) { frame -> receive(frame) } }.getOrElse {
            model.fail(R.string.dynamic_ui_runtime_missing)
            return
        }
        host = runtime
        stage.addView(runtime.webView, 0, FrameLayout.LayoutParams(-1, -1))
        runtime.start(DynamicUiLook.initialization(activity, model, dark))
    }

    private fun receive(frame: DynamicUiFrame) {
        when (frame) {
            is DynamicUiFrame.Event -> model.receive(frame.event)
            is DynamicUiFrame.Failed -> model.fail()
            is DynamicUiFrame.HostFailure -> model.fail(frame.message)
            DynamicUiFrame.Started, DynamicUiFrame.Connected -> Unit
        }
    }

    private fun open(url: String) {
        if (!DynamicUiEvent.isOpenableLink(url)) return
        try {
            activity.startActivity(Intent(Intent.ACTION_VIEW, Uri.parse(url)).addCategory(Intent.CATEGORY_BROWSABLE))
        } catch (_: ActivityNotFoundException) {
        }
    }

    override fun onRemoved() {
        DynamicUiInlineStore.get().clearSaveErrorCallback(model.stateKey)
        linkDialog?.dismiss()
        linkDialog = null
        nativeHost?.let { (it.parent as? android.view.ViewGroup)?.removeView(it) }
        nativeHost = null
        host?.let { (it.webView.parent as? android.view.ViewGroup)?.removeView(it.webView) }
        host?.stop()
        host = null
        model.stop()
        scope.cancel()
    }

    private class LinkDialog(activity: Activity, link: String, private val open: () -> Unit, private val close: () -> Unit) :
        SettingsDialog(activity) {
        init {
            card.addView(title(activity.getString(R.string.dynamic_ui_open_link_title)))
            card.addView(message(link).apply {
                maxLines = 6
                ellipsize = TextUtils.TruncateAt.END
            }, LinearLayout.LayoutParams(-1, -2).apply { topMargin = activity.dp(8) })
            card.addView(buttons(activity.getString(R.string.dynamic_ui_open_link), destructive = false) { open() },
                LinearLayout.LayoutParams(-1, -2).apply { topMargin = activity.dp(20) })
        }

        override fun onClosing() = close()
    }

    companion object {
        /** Opens [target] over [activity] in the current account and Workspace; nothing without them. */
        fun open(activity: ComponentActivity, target: DynamicUiTarget, fillDraft: (String) -> Unit) {
            val core = AuthGraph.core(activity) ?: return
            val workspaces = WorkspaceGraph.get(activity)
            val workspace = workspaces.workspace ?: return
            val account = workspaces.accountId ?: return
            val current = { workspaces.workspace?.id == workspace.id && workspaces.accountId == account }
            val scope = CoroutineScope(SupervisorJob(activity.lifecycleScope.coroutineContext[Job]) +
                kotlinx.coroutines.Dispatchers.Main.immediate)
            val model = DynamicUiModel(core, target, workspace.groupId,
                DynamicUiModel.stateKey(BuildConfig.BACKEND_BASE_URL, account, workspace.id, target.id), current, scope,
                onSaved = DynamicUiInlineStore.get()::changed)
            DynamicUiSheet(activity, model, scope, fillDraft).show()
        }
    }
}
