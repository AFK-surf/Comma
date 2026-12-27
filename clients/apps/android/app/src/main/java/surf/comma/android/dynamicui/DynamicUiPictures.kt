package surf.comma.android.dynamicui

import android.content.ComponentCallbacks2
import android.content.Context
import android.content.res.Configuration
import android.graphics.Bitmap
import android.util.LruCache
import androidx.activity.ComponentActivity
import androidx.annotation.VisibleForTesting
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeoutOrNull
import org.json.JSONObject
import surf.comma.android.BuildConfig
import surf.comma.android.auth.AuthGraph
import surf.comma.android.core.CoreApi
import surf.comma.android.workspace.WorkspaceGraph
import java.lang.ref.WeakReference
import java.util.Collections
import java.util.Locale
import java.util.TimeZone
import java.util.WeakHashMap
import java.util.concurrent.ConcurrentHashMap

/** A drawn card: its picture at the width it was asked for. */
internal class DynamicUiPicture(val bitmap: Bitmap)

/** One card at one width and look, whatever state the widget saved. */
internal data class DynamicUiPictureKey(val state: String, val widthPx: Int, val dark: Boolean,
    /** The display density, language and time zone it is drawn with. */
    val setting: String)

/** Draws one widget; null when it has no picture now. */
internal interface DynamicUiPainter {
    suspend fun draw(activity: ComponentActivity, model: DynamicUiModel, key: DynamicUiPictureKey): DynamicUiPicture?
    /** No card waits to be drawn. */
    fun rest() = Unit
    /** [activity] is being destroyed. */
    fun leave(activity: ComponentActivity) = Unit
}

/** Whose cards are drawn. */
internal class DynamicUiAccount(val core: CoreApi, val groupId: String, val accountId: String, val workspaceId: String)

/**
 * Pictures of declarative generated UI for the transcript, as on iOS. One hidden runtime draws them, one at a time, so
 * a chat full of cards holds bitmaps and no WebViews. A widget with a script of its own is not drawn: a picture of a
 * running program would show a stale moment of it, so it keeps its summary and runs in its sheet.
 *
 * The page's layout asks for a card when it prepares its rows, before the row is on screen, and lays it out again when
 * [version] grows. A card's height outlives its picture, so a row that comes back keeps its height.
 */
internal class DynamicUiPictures(
    private val account: (Context) -> DynamicUiAccount?,
    private val painter: DynamicUiPainter,
    private val scope: CoroutineScope,
    maxBytes: Int = MAX_BYTES,
) {
    private class Ask(val activity: WeakReference<ComponentActivity>, val target: DynamicUiTarget, val account: DynamicUiAccount)

    private val kept = object : LruCache<DynamicUiPictureKey, DynamicUiPicture>(maxBytes) {
        override fun sizeOf(key: DynamicUiPictureKey, value: DynamicUiPicture) = value.bitmap.allocationByteCount
    }
    private val heights = ConcurrentHashMap<DynamicUiPictureKey, Int>()
    /** Cards whose state was saved after they were drawn; their old picture shows until the new one is there. */
    private val stale = ConcurrentHashMap.newKeySet<DynamicUiPictureKey>()
    /** How often a card gave no picture since its page came to the front; [NEVER] for one that has none to give. */
    private val misses = ConcurrentHashMap<DynamicUiPictureKey, Int>()
    private val waiting = LinkedHashMap<DynamicUiPictureKey, Ask>()
    private var drawing: Job? = null
    private var owner: String? = null
    private val followed = Collections.newSetFromMap(WeakHashMap<ComponentActivity, Boolean>())
    private var memory: ComponentCallbacks2? = null
    private val mutableVersion = MutableStateFlow(0)

    /** Grows when a card was drawn, or has to be drawn again. */
    val version: StateFlow<Int> = mutableVersion.asStateFlow()

    fun key(context: Context, target: DynamicUiTarget, widthPx: Int, dark: Boolean): DynamicUiPictureKey? {
        val account = account(context) ?: return null
        return DynamicUiPictureKey(DynamicUiModel.stateKey(BuildConfig.BACKEND_BASE_URL, account.accountId, account.workspaceId, target.id),
            widthPx, dark, "${context.resources.configuration.densityDpi}/${Locale.getDefault().toLanguageTag()}/${TimeZone.getDefault().id}")
    }

    fun kept(key: DynamicUiPictureKey): DynamicUiPicture? = kept.get(key)

    /** The drawn card's height; null until it was drawn once. */
    fun heightPx(key: DynamicUiPictureKey): Int? = heights[key]

    /**
     * Asks for the card. A layout needs its height, so it asks only for one never drawn or saved since; a row [seen]
     * also needs its picture, and goes first. Otherwise the last asked is drawn first: the reader is at the newest.
     */
    fun ask(activity: ComponentActivity, target: DynamicUiTarget, key: DynamicUiPictureKey, seen: Boolean = false) {
        val there = if (seen) kept.get(key) != null else heights[key] != null
        if (key.widthPx <= 0 || (there && key !in stale) || (misses[key] ?: 0) >= MAX_MISSES) return
        val account = account(activity) ?: return
        synchronized(waiting) {
            // The pictures of the account before this one are let go.
            if (owner != account.accountId) {
                if (owner != null) kept.evictAll()
                owner = account.accountId
            }
            if (seen || key !in waiting) {
                waiting.remove(key)
                waiting[key] = Ask(WeakReference(activity), target, account)
            }
            if (drawing == null) drawing = scope.launch { drawAll() }
        }
    }

    /** The widget saved new state: its next picture shows it. */
    fun changed(state: String) {
        stale.addAll(heights.keys.filter { it.state == state })
        misses.entries.removeIf { it.key.state == state && it.value != NEVER }
        mutableVersion.update { it + 1 }
    }

    private suspend fun drawAll() {
        while (true) {
            val (key, ask, activity) = next() ?: break
            if (kept.get(key) != null && key !in stale) continue
            val saved = stale.remove(key)
            val picture = draw(activity, key, ask)
            if (picture == null) {
                if (saved) stale.add(key)
                missed(key, ask, activity)
                continue
            }
            kept.put(key, picture)
            heights[key] = picture.bitmap.height
            misses.remove(key)
            mutableVersion.update { it + 1 }
        }
        painter.rest()
    }

    /** The last asked of a page in front. What a page behind asked for waits until it is back. */
    private fun next(): Triple<DynamicUiPictureKey, Ask, ComponentActivity>? = synchronized(waiting) {
        waiting.values.removeAll { ask -> ask.activity.get()?.lifecycle?.currentState.let { it == null || it == Lifecycle.State.DESTROYED } }
        waiting.values.mapNotNull { it.activity.get() }.forEach(::follow)
        val found = waiting.entries.lastOrNull { front(it.value.activity.get()) }
        if (found == null) {
            drawing = null
            return null
        }
        val picked = Triple(found.key, found.value, found.value.activity.get() ?: return null.also { drawing = null })
        waiting.remove(picked.first)
        picked
    }

    private fun front(activity: ComponentActivity?) = activity?.lifecycle?.currentState?.isAtLeast(Lifecycle.State.STARTED) == true

    /** One more try, then the card shows its summary until its page comes back to the front. */
    private fun missed(key: DynamicUiPictureKey, ask: Ask, activity: ComponentActivity) {
        if (misses[key] == NEVER || !front(activity) || !current(activity, ask)) return
        if ((misses.merge(key, 1, Int::plus) ?: 0) < MAX_MISSES) {
            synchronized(waiting) { waiting.putIfAbsent(key, ask) }
        } else if (kept.get(key) == null && heights.remove(key) != null) {
            mutableVersion.update { it + 1 }
        }
    }

    private fun follow(activity: ComponentActivity) {
        if (memory == null) {
            memory = object : ComponentCallbacks2 {
                override fun onConfigurationChanged(newConfig: Configuration) = Unit
                @Deprecated("Deprecated in Java")
                override fun onLowMemory() = kept.evictAll()
                override fun onTrimMemory(level: Int) {
                    if (level >= ComponentCallbacks2.TRIM_MEMORY_BACKGROUND) kept.evictAll()
                }
            }.also(activity.applicationContext::registerComponentCallbacks)
        }
        if (!followed.add(activity)) return
        activity.lifecycle.addObserver(object : DefaultLifecycleObserver {
            private var away = !front(activity)
            override fun onStop(owner: LifecycleOwner) {
                away = true
            }
            override fun onStart(owner: LifecycleOwner) {
                if (!away) return
                away = false
                misses.values.removeIf { it != NEVER }
                synchronized(waiting) { if (drawing == null && waiting.isNotEmpty()) drawing = scope.launch { drawAll() } }
                mutableVersion.update { it + 1 }
            }
            override fun onDestroy(owner: LifecycleOwner) = painter.leave(activity)
        })
    }

    private fun current(activity: ComponentActivity, ask: Ask) =
        account(activity)?.let { it.accountId == ask.account.accountId && it.workspaceId == ask.account.workspaceId } == true

    private suspend fun draw(activity: ComponentActivity, key: DynamicUiPictureKey, ask: Ask): DynamicUiPicture? {
        val current = { current(activity, ask) }
        val reading = CoroutineScope(SupervisorJob(scope.coroutineContext[Job]) + Dispatchers.Main.immediate)
        val model = DynamicUiModel(ask.account.core, ask.target, ask.account.groupId, key.state, current, reading)
        return try {
            model.start()
            val read = withTimeoutOrNull(READ_MS) {
                model.state.first { it.unavailable != null || (it.ui != null && it.stateLoaded) }
            }
            when {
                read == null || read.unavailable != null || !current() || !front(activity) -> null
                (read.ui as? JSONObject)?.optJSONObject("view")?.opt("type") !is String -> null.also { misses[key] = NEVER }
                else -> painter.draw(activity, model, key)?.takeIf { current() }
            }
        } finally {
            model.stop()
            reading.cancel()
        }
    }

    companion object {
        /** Points a card may show in the transcript; a longer one fades there and is read whole in its sheet. */
        const val MAX_HEIGHT_DP = 1200
        const val MAX_WIDTH_DP = 560
        private const val MAX_BYTES = 64 shl 20
        private const val MAX_MISSES = 2
        private const val NEVER = Int.MAX_VALUE
        private const val READ_MS = 15_000L
        @Volatile private var shared: DynamicUiPictures? = null

        fun get(): DynamicUiPictures = shared ?: synchronized(this) {
            shared ?: DynamicUiPictures(::signedIn, DynamicUiWebPainter(), CoroutineScope(SupervisorJob() + Dispatchers.Main))
                .also { shared = it }
        }

        @VisibleForTesting
        fun install(pictures: DynamicUiPictures?) {
            shared = pictures
        }

        private fun signedIn(context: Context): DynamicUiAccount? {
            val workspaces = WorkspaceGraph.get(context)
            val workspace = workspaces.workspace ?: return null
            return DynamicUiAccount(AuthGraph.core(context) ?: return null, workspace.groupId, workspaces.accountId ?: return null, workspace.id)
        }
    }
}
