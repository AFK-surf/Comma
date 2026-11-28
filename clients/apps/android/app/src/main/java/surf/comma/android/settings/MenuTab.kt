package surf.comma.android.settings

import androidx.core.view.ViewCompat
import androidx.core.view.WindowInsetsCompat
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.lifecycleScope
import androidx.lifecycle.repeatOnLifecycle
import kotlinx.coroutines.launch
import surf.comma.android.auth.AuthGraph

/**
 * A page of the tab bar's menu that Settings pushes on its own stack where there is no menu (Drive, Plugins): here
 * it has a stack of its own, starting at the page [first] makes, with everything else a page needs from Settings'
 * host. The first page is made when the tab is first shown, as it starts its work at once. Another account or
 * Workspace starts the tab again from its first page.
 */
internal class MenuTab(
    private val settings: SettingsHost,
    private val first: (SettingsContext) -> SettingsPage,
) : SettingsContext by settings {
    val host = PageHost(activity) {}.apply { keepsRoot = true; splits = false }
    private var insetTop = 0
    private var insetBottom = 0
    private val graph = AuthGraph.get(activity)
    /** The scope the pages shown were made in; null before there are any. */
    private var shownScope: Any? = null
    private var built = false

    var bottomReserve = 0
        set(value) {
            field = value
            host.pages().forEach(::inset)
        }

    var active: Boolean
        get() = host.active
        set(value) {
            host.active = value
            if (value) show()
        }

    init {
        // Hidden until it is the page chosen: back then belongs to the tab that is shown.
        host.active = false
        ViewCompat.setOnApplyWindowInsetsListener(host) { _, insets ->
            val bars = insets.getInsets(WindowInsetsCompat.Type.systemBars() or WindowInsetsCompat.Type.displayCutout())
            insetTop = bars.top
            insetBottom = bars.bottom
            host.pages().forEach(::inset)
            insets
        }
        activity.onBackPressedDispatcher.addCallback(activity, host.backCallback)
        activity.lifecycleScope.launch {
            activity.repeatOnLifecycle(Lifecycle.State.STARTED) {
                // Its pages belong to the account and Workspace they opened in.
                graph.conversationScope.collect { if (active) show() else if (built && it !== shownScope) clear() }
            }
        }
    }

    /** Makes the first page for the scope there is now, unless the pages shown are already its. */
    private fun show() {
        val scope = graph.conversationScope.value
        if (built && scope === shownScope) return
        clear()
        shownScope = scope
        built = true
        first(this).also {
            inset(it)
            host.push(it, animate = false)
        }
    }

    private fun clear() {
        host.clear()
        built = false
    }

    /** A second press on the tab returns to its first page, at its top. */
    fun reselected() {
        if (host.pages().size > 1) host.popToRoot()
        else (host.pages().firstOrNull()?.view as? SettingsPageLayout)?.list?.smoothScrollToPosition(0)
    }

    override fun open(page: SettingsPage) {
        inset(page)
        host.push(page)
    }

    override fun openFromList(page: SettingsPage) = open(page)

    override val shownBesideList: String? get() = null

    override fun back() = host.pop()

    override fun onRender(page: SettingsPage, render: () -> Unit) = host.onRender(page, render)

    private fun inset(page: SettingsPage) {
        (page.view as? SettingsPageLayout)?.applyInsets(insetTop, insetBottom + bottomReserve)
    }
}
