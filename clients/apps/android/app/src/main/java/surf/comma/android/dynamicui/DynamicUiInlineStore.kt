package surf.comma.android.dynamicui

import android.content.Context
import android.util.LruCache
import android.view.View
import androidx.activity.ComponentActivity
import androidx.annotation.VisibleForTesting
import androidx.lifecycle.DefaultLifecycleObserver
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleOwner
import kotlinx.coroutines.CancellationException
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
import kotlinx.coroutines.withContext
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

/** One inline CIR card at one width, theme, font scale, and display setting. */
internal data class DynamicUiInlineKey(
    val stateKey: String,
    val widthPx: Int,
    val dark: Boolean,
    val setting: String,
)

/** Loaded and validated native CIR payload + current reactive state for an inline card. */
internal data class DynamicUiInlineEntry(
    val payload: CirPayload,
    val state: Map<String, CirValue>,
    val version: Long = 0L,
)

/** Whose inline CIR cards are loaded. */
internal class DynamicUiAccount(
    val core: CoreApi,
    val groupId: String,
    val accountId: String,
    val workspaceId: String,
)

/**
 * Native inline CIR store replacing the retired hidden WebView static-picture queue.
 *
 * Threading & consistency invariants:
 * - [heightPx] and [ask] are safe to call from worker threads (e.g. `MessageLayoutPrecomputer`
 *   on `Background.compute`): they NEVER construct Android Views on a worker thread.
 * - Offscreen height measurement always runs on [Dispatchers.Main.immediate] outside locks, with
 *   `enableMediaLoading = false` so measuring never initiates network or core media loads.
 * - Per-`stateKey` monotonic version fence discards stale in-flight reads after newer local writes,
 *   and serializes `dynamicUiState.save` calls in order.
 * - All caches are bounded via [LruCache] and cleared on account switch.
 */
internal class DynamicUiInlineStore(
    private val account: (Context) -> DynamicUiAccount?,
    private val scope: CoroutineScope,
    private val clockMs: () -> Long = { System.currentTimeMillis() },
) {
    private class Ask(
        val activity: WeakReference<ComponentActivity>,
        val target: DynamicUiTarget,
        val account: DynamicUiAccount,
    )

    private data class PendingSave(val version: Long, val text: String, val onError: ((String?) -> Unit)?)

    private val entries = LruCache<String, DynamicUiInlineEntry>(MAX_ENTRIES)
    private val heights = LruCache<DynamicUiInlineKey, Int>(MAX_HEIGHTS)
    private val localStates = LruCache<String, CirLocalUiState>(MAX_ENTRIES)
    private val writeVersions = ConcurrentHashMap<String, Long>()
    private val saveLock = Any()
    private val pendingSaves = HashMap<String, PendingSave>()
    private val savingKeys = HashSet<String>()
    private val activeSaveJobs = HashMap<String, Job>()
    private val stale = ConcurrentHashMap.newKeySet<String>()
    private val misses = ConcurrentHashMap<String, Int>()
    private val stagedEvents = ConcurrentHashMap<String, DynamicUiEvent>()

    private val waiting = LinkedHashMap<DynamicUiInlineKey, Ask>()
    private val pendingMeasures = LinkedHashMap<DynamicUiInlineKey, WeakReference<ComponentActivity>>()
    private var loadingRunning = false
    private var measuringRunning = false
    private var owner: String? = null
    private val followed = Collections.newSetFromMap(WeakHashMap<ComponentActivity, Boolean>())
    private val mutableVersion = MutableStateFlow(0)

    /** Increments when an inline CIR card finishes loading, changes height, or updates state. */
    val version: StateFlow<Int> = mutableVersion.asStateFlow()

    fun key(context: Context, target: DynamicUiTarget, widthPx: Int, dark: Boolean): DynamicUiInlineKey? {
        val acc = account(context) ?: return null
        val cfg = context.resources.configuration
        return DynamicUiInlineKey(
            stateKey = DynamicUiModel.stateKey(BuildConfig.BACKEND_BASE_URL, acc.accountId, acc.workspaceId, target.id),
            widthPx = widthPx,
            dark = dark,
            setting = "${cfg.densityDpi}/${cfg.fontScale}/${Locale.getDefault().toLanguageTag()}/${TimeZone.getDefault().id}",
        )
    }

    fun entry(key: DynamicUiInlineKey): DynamicUiInlineEntry? = synchronized(entries) { entries.get(key.stateKey) }

    fun heightPx(key: DynamicUiInlineKey): Int? = synchronized(heights) { heights.get(key) }

    fun localState(stateKey: String): CirLocalUiState = synchronized(localStates) {
        localStates.get(stateKey) ?: CirLocalUiState().also { localStates.put(stateKey, it) }
    }

    fun activeAccountId(context: Context): String? = account(context)?.accountId

    fun nowMs(): Long = clockMs()

    /** Stages a one-shot inline `request` or `open-link` event so [DynamicUiSheet] displays it immediately on open. */
    fun stageInlineEvent(targetId: String, event: DynamicUiEvent) {
        stagedEvents[targetId] = event
    }

    fun consumeInlineEvent(targetId: String): DynamicUiEvent? = stagedEvents.remove(targetId)

    /**
     * Thread-safe request for an inline card's payload & measured height.
     * Safe to invoke from `Background.compute`: never creates Views on the caller's thread.
     */
    fun ask(activity: ComponentActivity, target: DynamicUiTarget, key: DynamicUiInlineKey, seen: Boolean = false) {
        if (key.widthPx <= 0 || (misses[key.stateKey] ?: 0) >= MAX_MISSES) return
        val acc = account(activity) ?: return
        var startMeasure = false
        var startLoad = false
        synchronized(waiting) {
            if (owner != acc.accountId) {
                if (owner != null) clearCachesLocked()
                owner = acc.accountId
                CirMediaLoader.clearAccountCache(acc.accountId)
            }
            val existing = synchronized(entries) { entries.get(key.stateKey) }
            if (existing != null && key.stateKey !in stale) {
                val hasHeight = synchronized(heights) { heights.get(key) != null }
                if (!hasHeight) {
                    pendingMeasures[key] = WeakReference(activity)
                    if (!measuringRunning) {
                        measuringRunning = true
                        startMeasure = true
                    }
                }
            } else {
                if (seen || key !in waiting) {
                    waiting.remove(key)
                    waiting[key] = Ask(WeakReference(activity), target, acc)
                }
                if (!loadingRunning) {
                    loadingRunning = true
                    startLoad = true
                }
            }
        }
        if (startMeasure) scope.launch(Dispatchers.Main.immediate) { measurePending() }
        if (startLoad) scope.launch(Dispatchers.Main.immediate) { loadAll() }
    }

    /** External state change (e.g. from [DynamicUiSheet]): bump fence and re-read saved state. */
    fun changed(stateKey: String) {
        writeVersions.merge(stateKey, 1L, Long::plus)
        stale.add(stateKey)
        invalidateHeightsFor(stateKey)
        misses.entries.removeIf { it.key == stateKey && it.value != NEVER }
        mutableVersion.update { it + 1 }
    }

    /** Local ephemeral UI change (un-bound Tabs, Collapse, Table/List pagination): re-measure height. */
    fun localLayoutChanged(stateKey: String) {
        invalidateHeightsFor(stateKey)
        mutableVersion.update { it + 1 }
    }

    /** Waits for any in-flight save for [stateKey] to finish before a reader reads from core. */
    suspend fun flushPendingSave(stateKey: String) {
        val job = synchronized(saveLock) { activeSaveJobs[stateKey] }
        job?.join()
    }

    /** Returns the latest local/pending persistable state JSON for [stateKey], if any. */
    fun latestSavedStateJson(stateKey: String): Any? {
        val pendingText = synchronized(saveLock) { pendingSaves[stateKey]?.text }
        if (pendingText != null) {
            return runCatching { org.json.JSONTokener(pendingText).nextValue() }.getOrNull()
        }
        val entry = synchronized(entries) { entries.get(stateKey) } ?: return null
        val persistable = CirVm.persistableState(entry.payload, entry.state)
        return CirJson.encodeValue(CirValue.Obj(persistable))
    }

    /** Detaches any registered error callback for [stateKey] (e.g. when [DynamicUiSheet] closes). */
    fun clearSaveErrorCallback(stateKey: String) {
        synchronized(saveLock) {
            pendingSaves[stateKey]?.let { cur ->
                if (cur.onError != null) pendingSaves[stateKey] = cur.copy(onError = null)
            }
        }
    }

    /** Persists an interactive state change with version fencing and a single ordered write queue per [stateKey]. */
    fun saveState(
        context: Context,
        stateKey: String,
        payload: CirPayload,
        nextState: Map<String, CirValue>,
        onError: ((String?) -> Unit)? = null,
    ) {
        val acc = account(context) ?: return
        if (owner != null && owner != acc.accountId) return
        val nextVer = writeVersions.merge(stateKey, 1L, Long::plus) ?: 1L
        synchronized(entries) { entries.put(stateKey, DynamicUiInlineEntry(payload, nextState, nextVer)) }
        invalidateHeightsFor(stateKey)
        stale.remove(stateKey)
        mutableVersion.update { it + 1 }

        val persistable = CirVm.persistableState(payload, nextState)
        val encoded = CirJson.encodeValue(CirValue.Obj(persistable)).toString()
        var startSave = false
        synchronized(saveLock) {
            pendingSaves[stateKey] = PendingSave(nextVer, encoded, onError)
            if (savingKeys.add(stateKey)) {
                startSave = true
            }
        }
        if (startSave) {
            val job = scope.launch(Dispatchers.Main.immediate) { flushSaves(acc, stateKey) }
            synchronized(saveLock) {
                if (savingKeys.contains(stateKey)) activeSaveJobs[stateKey] = job
            }
        }
    }

    private suspend fun flushSaves(acc: DynamicUiAccount, stateKey: String) {
        var failedAtVersion: Long? = null
        try {
            while (true) {
                val item = synchronized(saveLock) { pendingSaves[stateKey] } ?: return
                if (owner != null && owner != acc.accountId) return
                try {
                    acc.core.call(
                        "dynamicUiState.save",
                        JSONObject().put("key", stateKey).put("kind", "state").put("text", item.text),
                    )
                    synchronized(saveLock) {
                        if (pendingSaves[stateKey]?.version == item.version) pendingSaves.remove(stateKey)
                    }
                } catch (cancelled: CancellationException) {
                    throw cancelled
                } catch (err: Throwable) {
                    val latest = synchronized(saveLock) { pendingSaves[stateKey] }
                    // If a newer write B arrived while A was in flight, continue flushing B instead of stalling.
                    if (latest != null && latest.version > item.version) {
                        continue
                    }
                    // No newer write: keep latest pendingSaves entry intact and notify its current callback if still active.
                    failedAtVersion = item.version
                    val cb = synchronized(saveLock) {
                        val cur = pendingSaves[stateKey]
                        if (cur != null && cur.version == item.version) cur.onError else null
                    }
                    cb?.invoke(err.message)
                    return
                }
            }
        } finally {
            var restart = false
            synchronized(saveLock) {
                savingKeys.remove(stateKey)
                activeSaveJobs.remove(stateKey)
                val latest = pendingSaves[stateKey]
                val hasNewerOrUnfailed = latest != null && (failedAtVersion == null || latest.version > failedAtVersion)
                if (hasNewerOrUnfailed && (owner == null || owner == acc.accountId)) {
                    if (savingKeys.add(stateKey)) restart = true
                }
            }
            if (restart) {
                val job = scope.launch(Dispatchers.Main.immediate) { flushSaves(acc, stateKey) }
                synchronized(saveLock) {
                    if (savingKeys.contains(stateKey)) activeSaveJobs[stateKey] = job
                }
            }
        }
    }

    private fun invalidateHeightsFor(stateKey: String) {
        synchronized(heights) {
            val snap = heights.snapshot()
            for (k in snap.keys) {
                if (k.stateKey == stateKey) heights.remove(k)
            }
        }
    }

    private fun clearCachesLocked() {
        synchronized(entries) { entries.evictAll() }
        synchronized(heights) { heights.evictAll() }
        synchronized(localStates) { localStates.evictAll() }
        stale.clear()
        misses.clear()
        pendingMeasures.clear()
        synchronized(saveLock) {
            pendingSaves.clear()
            savingKeys.clear()
            activeSaveJobs.values.forEach(Job::cancel)
            activeSaveJobs.clear()
        }
        stagedEvents.clear()
    }

    private suspend fun measurePending() {
        try {
            while (true) {
                val nextPair = synchronized(waiting) {
                    val it = pendingMeasures.entries.iterator()
                    if (!it.hasNext()) return
                    val e = it.next()
                    it.remove()
                    e.key to e.value.get()
                }
                val (key, activity) = nextPair
                if (activity == null || !front(activity)) continue
                val entry = synchronized(entries) { entries.get(key.stateKey) } ?: continue
                val h = measureNativeHeightOnMain(activity, entry, key)
                synchronized(heights) { heights.put(key, h) }
                mutableVersion.update { it + 1 }
            }
        } finally {
            var restart = false
            synchronized(waiting) {
                measuringRunning = false
                if (pendingMeasures.isNotEmpty()) {
                    measuringRunning = true
                    restart = true
                }
            }
            if (restart) scope.launch(Dispatchers.Main.immediate) { measurePending() }
        }
    }

    private suspend fun loadAll() {
        try {
            while (true) {
                val (key, ask, activity) = next() ?: break
                val wasStale = stale.remove(key.stateKey)
                val startVersion = writeVersions[key.stateKey] ?: 0L
                val loaded = loadOne(activity, key, ask, startVersion)
                if (loaded == null) {
                    if (wasStale) stale.add(key.stateKey)
                    missed(key, ask, activity)
                    continue
                }
                // Fence: if a newer local write landed while the read was in flight, discard stale read.
                val currentVersion = writeVersions[key.stateKey] ?: 0L
                val activeEntry = if (currentVersion > startVersion) {
                    synchronized(entries) { entries.get(key.stateKey) } ?: loaded
                } else {
                    synchronized(entries) { entries.put(key.stateKey, loaded) }
                    loaded
                }
                val measured = measureNativeHeightOnMain(activity, activeEntry, key)
                synchronized(heights) { heights.put(key, measured) }
                misses.remove(key.stateKey)
                mutableVersion.update { it + 1 }
            }
        } finally {
            var restart = false
            synchronized(waiting) {
                loadingRunning = false
                if (waiting.values.any { front(it.activity.get()) }) {
                    loadingRunning = true
                    restart = true
                }
            }
            if (restart) scope.launch(Dispatchers.Main.immediate) { loadAll() }
        }
    }

    private fun next(): Triple<DynamicUiInlineKey, Ask, ComponentActivity>? = synchronized(waiting) {
        waiting.values.removeAll { ask ->
            ask.activity.get()?.lifecycle?.currentState.let { it == null || it == Lifecycle.State.DESTROYED }
        }
        waiting.values.mapNotNull { it.activity.get() }.forEach(::follow)
        val found = waiting.entries.lastOrNull { front(it.value.activity.get()) } ?: return null
        val act = found.value.activity.get() ?: return null
        val picked = Triple(found.key, found.value, act)
        waiting.remove(picked.first)
        picked
    }

    private fun front(activity: ComponentActivity?) =
        activity?.lifecycle?.currentState?.isAtLeast(Lifecycle.State.STARTED) == true

    private fun current(activity: ComponentActivity, ask: Ask) =
        account(activity)?.let { it.accountId == ask.account.accountId && it.workspaceId == ask.account.workspaceId } == true

    private fun missed(key: DynamicUiInlineKey, ask: Ask, activity: ComponentActivity) {
        if (misses[key.stateKey] == NEVER || !front(activity) || !current(activity, ask)) return
        if ((misses.merge(key.stateKey, 1, Int::plus) ?: 0) < MAX_MISSES) {
            synchronized(waiting) { waiting.putIfAbsent(key, ask) }
        }
    }

    private fun follow(activity: ComponentActivity) {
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
                var startLoad = false
                synchronized(waiting) {
                    if (!loadingRunning && waiting.isNotEmpty()) {
                        loadingRunning = true
                        startLoad = true
                    }
                }
                if (startLoad) scope.launch(Dispatchers.Main.immediate) { loadAll() }
                mutableVersion.update { it + 1 }
            }
        })
    }

    private suspend fun loadOne(
        activity: ComponentActivity,
        key: DynamicUiInlineKey,
        ask: Ask,
        startVersion: Long,
    ): DynamicUiInlineEntry? {
        val isCurrent = { current(activity, ask) }
        val reading = CoroutineScope(SupervisorJob(scope.coroutineContext[Job]) + Dispatchers.Main.immediate)
        val model = DynamicUiModel(ask.account.core, ask.target, ask.account.groupId, key.stateKey, isCurrent, reading)
        return try {
            model.start()
            val read = withTimeoutOrNull(READ_MS) {
                model.state.first { it.unavailable != null || (it.ui != null && it.stateLoaded) }
            }
            if (read == null || read.unavailable != null || !isCurrent() || !front(activity)) {
                if (!isCurrent()) {
                    synchronized(waiting) {
                        val activeId = account(activity)?.accountId
                        if (activeId != owner) {
                            clearCachesLocked()
                            owner = activeId
                            CirMediaLoader.clearAccountCache(activeId)
                        }
                    }
                }
                return null
            }
            val cir = V5ToCir.normalize(read.ui)
            if (cir == null) {
                misses[key.stateKey] = NEVER
                return null
            }
            val savedMap = CirJson.decodeStateMap(read.savedState)
            val initState = CirVm.initState(cir, savedMap)
            DynamicUiInlineEntry(cir, initState, startVersion)
        } finally {
            model.stop()
            reading.cancel()
        }
    }

    private suspend fun measureNativeHeightOnMain(
        context: Context,
        entry: DynamicUiInlineEntry,
        key: DynamicUiInlineKey,
    ): Int = withContext(Dispatchers.Main.immediate) {
        val density = context.resources.displayMetrics.density
        val limit = (MAX_HEIGHT_DP * density).toInt()
        val view = CirCardView(context)
        view.bind(
            payload = entry.payload,
            size = CirSize.CHAT,
            state = entry.state,
            nowMs = clockMs(),
            dark = key.dark,
            localState = localState(key.stateKey),
            enableMediaLoading = false,
        )
        view.measure(
            View.MeasureSpec.makeMeasureSpec(key.widthPx, View.MeasureSpec.EXACTLY),
            View.MeasureSpec.makeMeasureSpec(limit, View.MeasureSpec.AT_MOST),
        )
        view.measuredHeight.coerceIn(1, limit)
    }

    companion object {
        const val MAX_HEIGHT_DP = 1200
        const val MAX_WIDTH_DP = 560
        private const val MAX_ENTRIES = 64
        private const val MAX_HEIGHTS = 256
        private const val MAX_MISSES = 2
        private const val NEVER = Int.MAX_VALUE
        private const val READ_MS = 15_000L

        @Volatile
        private var shared: DynamicUiInlineStore? = null

        fun get(): DynamicUiInlineStore = shared ?: synchronized(this) {
            shared ?: DynamicUiInlineStore(::signedIn, CoroutineScope(SupervisorJob() + Dispatchers.Main))
                .also { shared = it }
        }

        @VisibleForTesting
        fun install(store: DynamicUiInlineStore?) {
            shared = store
        }

        private fun signedIn(context: Context): DynamicUiAccount? {
            val workspaces = WorkspaceGraph.get(context)
            val workspace = workspaces.workspace ?: return null
            return DynamicUiAccount(
                AuthGraph.core(context) ?: return null,
                workspace.groupId,
                workspaces.accountId ?: return null,
                workspace.id,
            )
        }
    }
}
