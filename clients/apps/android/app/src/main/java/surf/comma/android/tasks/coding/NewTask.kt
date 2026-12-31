package surf.comma.android.tasks.coding

import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.delay
import org.json.JSONArray
import org.json.JSONObject
import surf.comma.android.core.CoreError
import surf.comma.android.core.TopicValue
import surf.comma.android.workspace.WorkspaceCalls
import java.util.UUID

/** A GitHub repository the Workspace's connected account reaches. */
data class CodingRepo(val owner: String, val name: String, val base: String?) {
    val id: String get() = "$owner/$name"

    companion object {
        fun parse(json: JSONObject): CodingRepo? {
            val owner = json.text("owner") ?: return null
            val name = json.text("name") ?: return null
            return CodingRepo(owner, name, json.text("defaultBranch"))
        }
    }
}

/** The connected GitHub account (`user`) or one of its organizations, with its avatar's https address. */
data class RepositoryOwner(val login: String, val kind: String, val avatarUrl: String?) {
    val id: String get() = login.lowercase()

    companion object {
        fun parse(json: JSONObject): RepositoryOwner? {
            val login = json.text("login") ?: return null
            val kind = json.text("kind") ?: return null
            return RepositoryOwner(login, kind, json.text("avatarUrl")?.takeIf { it.startsWith("https://") })
        }
    }
}

/**
 * The repository picker's draft, local to its sheet until Confirm. Owners and repositories are read a page at a time
 * (at most 100 rows); a name search runs on the server within the chosen owner once typing pauses for 300 ms. Nothing
 * polls and no request is made per row or per owner.
 */
class RepositoryPicker(private val calls: WorkspaceCalls, var selected: CodingRepo?) {
    var onChange: () -> Unit = {}
    var owners: List<RepositoryOwner> = emptyList(); private set
    var repos: List<CodingRepo> = emptyList(); private set
    var ownersLoaded = false; private set
    var ownersLoading = false; private set
    var loading = false; private set
    var loaded = false; private set
    var moreOwners = false; private set
    var moreRepos = false; private set
    var limited = false; private set
    var error: String? = null; private set
    private var ownersPage = 0
    private var repoPage = 0
    private var generation = 0

    var owner: RepositoryOwner? = null
        private set
    var query = ""
        private set

    /** Organizations filter by name as the member types; inside an owner the server searches. */
    val visibleOwners: List<RepositoryOwner> get() = owners.filter { query.isEmpty() || it.login.contains(query, ignoreCase = true) }

    fun choose(next: RepositoryOwner?) {
        if (next == owner) return
        owner = next
        query = ""
        resetSearch()
    }

    fun type(next: String) {
        if (next == query) return
        query = next
        resetSearch()
    }

    private fun resetSearch() {
        generation++
        repos = emptyList(); repoPage = 0; moreRepos = false
        loaded = false; loading = false; limited = false; error = null
        onChange()
    }

    suspend fun loadOwners(more: Boolean = false) {
        if (!calls.current || ownersLoading || (more && !moreOwners)) return
        ownersLoading = true
        onChange()
        val page = if (more) ownersPage + 1 else 1
        try {
            val answer = calls.call("coding.repoOwners", JSONObject().put("workspaceId", calls.workspaceId).put("page", page)) as? JSONObject
            val next = answer?.objects("owners").orEmpty().mapNotNull(RepositoryOwner::parse)
            owners = ((if (more) owners else emptyList()) + next).distinctBy { it.id }
            ownersPage = page
            moreOwners = answer?.optBoolean("hasMore") == true
            ownersLoaded = true
            error = null
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (failure: Exception) {
            if (calls.current) error = WorkspaceCalls.message(failure)
        } finally {
            ownersLoading = false
            onChange()
        }
    }

    /** Reads the chosen owner's repositories for the current words, after the typing pause when [debounce]. */
    suspend fun search(debounce: Boolean = true) {
        if (owner == null) { if (!ownersLoaded) loadOwners(); return }
        val version = generation
        if (debounce && query.isNotEmpty()) delay(SEARCH_PAUSE_MS)
        if (version != generation) return
        loadRepos()
    }

    suspend fun loadRepos(more: Boolean = false) {
        val owner = owner ?: return
        if (!calls.current || loading || (more && !moreRepos)) return
        val version = generation
        val page = if (more) repoPage + 1 else 1
        loading = true
        error = null
        onChange()
        try {
            val answer = calls.call("coding.repoSearch", JSONObject().put("workspaceId", calls.workspaceId).put("owner", owner.login)
                .put("kind", owner.kind).put("query", query.trim()).put("page", page)) as? JSONObject
            if (version != generation) return
            val next = answer?.objects("repos").orEmpty().mapNotNull(CodingRepo::parse)
            repos = ((if (more) repos else emptyList()) + next).distinctBy { it.id }
            repoPage = page
            moreRepos = answer?.optBoolean("hasMore") == true
            limited = answer?.optBoolean("limited") == true
            loaded = true
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (failure: Exception) {
            if (calls.current && version == generation) error = WorkspaceCalls.message(failure)
        } finally {
            if (version == generation) loading = false
            onChange()
        }
    }

    private companion object { const val SEARCH_PAUSE_MS = 300L }
}

/** Display names and stable ordering for the 11 station agent runtimes (`STATION_RUNTIME_NAMES`). */
object StationRuntimes {
    val order = listOf(
        "claude", "codex", "agy", "grok", "devin",
        "hermes", "kiro", "dsh", "pi", "cursor", "copilot",
    )
    private val names = mapOf(
        "claude" to "Claude Code",
        "codex" to "Codex",
        "agy" to "Antigravity CLI",
        "grok" to "Grok Build",
        "devin" to "Devin",
        "hermes" to "Hermes Agent",
        "kiro" to "Kiro",
        "dsh" to "DeepSeek Harness",
        "pi" to "Pi",
        "cursor" to "Cursor",
        "copilot" to "GitHub Copilot",
    )

    fun label(runtime: String): String = names[runtime] ?: runtime

    fun sortIndex(runtime: String): Int = order.indexOf(runtime).let { if (it >= 0) it else order.size }
}

/** One way to run a Task: its runtime, the account (profile) and model, as the menu names it. */
data class CodingRun(val runtime: String, val profile: String?, val model: String?, val label: String) {
    val id: String get() = listOf(runtime, profile.orEmpty(), model.orEmpty()).joinToString("\t")
}

/** Where a Task can run: Cloud computer, Write code, a Workspace computer, or a connected Monoid workspace. */
data class TaskEnvironment(
    val id: String,
    val name: String,
    val online: Boolean,
    val subtitle: String? = null,
    val isDevice: Boolean = false,
)

/** A model the Workspace serves. */
data class ModelOption(val id: String, val name: String, val serving: List<String>, val explicit: Boolean = false, val listed: Boolean = true)

/** One station inside a connected Monoid workspace that a Task can be sent to. */
data class StillfailStationChoice(val id: String, val name: String) {
    companion object {
        fun parse(json: JSONObject): StillfailStationChoice? {
            val id = json.text("id") ?: return null
            val name = json.text("name") ?: return null
            return StillfailStationChoice(id, name)
        }
    }
}

/** One runtime and its reported model ids on a connected Monoid workspace. */
data class StillfailRuntimeGroup(val provider: String, val label: String, val models: List<String>)

/** One runnable runtime/model selection on a connected Monoid workspace (`provider == null` means workspace default). */
data class StillfailRun(val provider: String?, val model: String?, val label: String) {
    val id: String get() = if (provider == null) DEFAULT_ID else "$provider\t${model.orEmpty()}"

    companion object {
        const val DEFAULT_ID = "workspace_default"
    }
}

/** A Monoid (`stillfail`) workspace connected through the `pluginStations` topic. */
data class NewTaskStillfailWorkspace(
    val id: String,
    val name: String?,
    val workspace: String?,
    val station: String?,
    val connected: Boolean,
    val connectedAt: String?,
    val stations: List<StillfailStationChoice>,
    val taskModels: List<StillfailRuntimeGroup>,
) {
    val displayName: String get() = workspace ?: name ?: "Monoid"
    val isWaiting: Boolean get() = connectedAt == null
    val isOnline: Boolean get() = connected && connectedAt != null

    /** Stations ordered with the home station first, only when online with 2+ stations. */
    val stationChoices: List<StillfailStationChoice>?
        get() {
            if (!isOnline || stations.size < 2) return null
            val home = stations.firstOrNull { it.name == station }
            return if (home != null) listOf(home) + stations.filter { it.id != home.id } else stations
        }

    companion object {
        fun parse(json: JSONObject): NewTaskStillfailWorkspace? {
            val id = json.text("id") ?: return null
            val rawModels = json.optJSONObject("taskModels")
            val groups = if (rawModels != null) {
                val keys = mutableListOf<String>()
                val iter = rawModels.keys()
                while (iter.hasNext()) keys += iter.next()
                keys.sortedWith(compareBy<String> { StationRuntimes.sortIndex(it) }.thenBy { it }).map { provider ->
                    val arr = rawModels.optJSONArray(provider)
                    val models = if (arr == null) emptyList() else (0 until arr.length()).mapNotNull {
                        arr.optString(it).takeIf(String::isNotEmpty)
                    }
                    StillfailRuntimeGroup(provider, StationRuntimes.label(provider), models)
                }
            } else emptyList()
            return NewTaskStillfailWorkspace(
                id = id,
                name = json.text("name"),
                workspace = json.text("workspace"),
                station = json.text("station"),
                connected = json.optBoolean("connected"),
                connectedAt = json.text("connectedAt"),
                stations = json.objects("stations").mapNotNull(StillfailStationChoice::parse),
                taskModels = groups,
            )
        }
    }
}

/** Remembered New task selection per workspace (`newTaskChoice.ts`). */
data class NewTaskChoice(
    val machine: String? = null,
    val cloudModel: String? = null,
    val sandboxRun: String? = null,
    val repo: String? = null,
    val base: String? = null,
    val stillfailRuns: Map<String, String> = emptyMap(),
    val stationRuns: Map<String, String> = emptyMap(),
)

/** Bounded per-workspace storage for the member's last New task selection (32 workspaces, 32 runs per map). */
class NewTaskChoiceStore(
    private val readRaw: () -> String?,
    private val writeRaw: (String) -> Unit,
) {
    fun read(workspace: String): NewTaskChoice? {
        if (workspace.isEmpty()) return null
        return loadAll()[workspace]
    }

    fun update(workspace: String, transform: (NewTaskChoice) -> NewTaskChoice): NewTaskChoice {
        if (workspace.isEmpty()) return NewTaskChoice()
        val all = loadAll()
        val prev = all.remove(workspace) ?: NewTaskChoice()
        val updated = transform(prev).let { next ->
            next.copy(
                stillfailRuns = boundMap(next.stillfailRuns),
                stationRuns = boundMap(next.stationRuns),
            )
        }
        all[workspace] = updated
        while (all.size > MAX_WORKSPACES) {
            val firstKey = all.keys.firstOrNull() ?: break
            all.remove(firstKey)
        }
        saveAll(all)
        return updated
    }

    private fun boundMap(map: Map<String, String>): Map<String, String> {
        if (map.size <= MAX_RUN_ENTRIES) return map
        return map.entries.toList().takeLast(MAX_RUN_ENTRIES).associate { it.key to it.value }
    }

    private fun loadAll(): LinkedHashMap<String, NewTaskChoice> {
        val out = LinkedHashMap<String, NewTaskChoice>()
        val raw = readRaw()?.takeIf(String::isNotBlank) ?: return out
        val root = runCatching { JSONObject(raw) }.getOrNull() ?: return out
        val keys = root.keys()
        while (keys.hasNext()) {
            val ws = keys.next()
            val obj = root.optJSONObject(ws) ?: continue
            out[ws] = NewTaskChoice(
                machine = obj.text("machine"),
                cloudModel = obj.text("cloudModel"),
                sandboxRun = obj.text("sandboxRun"),
                repo = obj.text("repo"),
                base = obj.text("base"),
                stillfailRuns = readMap(obj.optJSONObject("stillfailRuns")),
                stationRuns = readMap(obj.optJSONObject("stationRuns")),
            )
        }
        return out
    }

    private fun saveAll(all: LinkedHashMap<String, NewTaskChoice>) {
        val root = JSONObject()
        for ((ws, c) in all) {
            val obj = JSONObject()
            c.machine?.let { obj.put("machine", it) }
            c.cloudModel?.let { obj.put("cloudModel", it) }
            c.sandboxRun?.let { obj.put("sandboxRun", it) }
            c.repo?.let { obj.put("repo", it) }
            c.base?.let { obj.put("base", it) }
            if (c.stillfailRuns.isNotEmpty()) obj.put("stillfailRuns", writeMap(c.stillfailRuns))
            if (c.stationRuns.isNotEmpty()) obj.put("stationRuns", writeMap(c.stationRuns))
            root.put(ws, obj)
        }
        writeRaw(root.toString())
    }

    private fun readMap(obj: JSONObject?): Map<String, String> {
        if (obj == null) return emptyMap()
        val map = LinkedHashMap<String, String>()
        val keys = obj.keys()
        while (keys.hasNext()) {
            val k = keys.next()
            val v = obj.text(k) ?: continue
            map[k] = v
        }
        return map
    }

    private fun writeMap(map: Map<String, String>): JSONObject = JSONObject().apply {
        for ((k, v) in map) put(k, v)
    }

    companion object {
        const val STORAGE_KEY = "comma.newTaskChoice"
        private const val MAX_WORKSPACES = 32
        private const val MAX_RUN_ENTRIES = 32

        fun memory(): NewTaskChoiceStore {
            var stored: String? = null
            return NewTaskChoiceStore({ stored }, { stored = it })
        }
    }
}

/**
 * The New task form, aligned with desktop (`NewStationTaskDialog.tsx`) and iOS (`PhoneNewTaskModel`):
 * Cloud computer, Write code, and (in personal Workspaces) enrolled stations, own computers over device mesh,
 * and connected Monoid workspaces with per-station and runtime/model selection.
 */
class NewTaskForm(
    private val calls: WorkspaceCalls,
    private val labels: Labels,
    private val choiceStore: NewTaskChoiceStore = NewTaskChoiceStore.memory(),
) {
    data class Labels(
        val cloud: String,
        val code: String,
        val defaultModel: String,
        val modelsUnavailable: String,
        val builtinModel: String,
        val monoidDefault: String = "Monoid default",
        val waiting: String = "Not connected yet",
        val offline: String = "Offline",
        val viaStation: (String) -> String = { "via $it" },
        val stationCount: (Int) -> String = { "$it stations" },
    )

    var onChange: () -> Unit = {}
    var text = ""
    var environmentId = ""
        private set
    var cloudModelId = ""
    var stillfailRunId = ""
    var runId = ""
    var branch = ""
    private var enrolledStations: List<JSONObject> = emptyList()
    private var ownComputers: List<JSONObject> = emptyList()
    private var devices: List<JSONObject> = emptyList()
    var stillfailStations: List<NewTaskStillfailWorkspace> = emptyList(); private set
    var environmentsLoaded = false; private set
    var stillfailLoaded = false; private set
    var modelsValue: JSONObject? = null; private set
    var modelsLoaded = false; private set
    private var stationProfiles: List<JSONObject> = emptyList()
    var profilesStation: String? = null; private set
    var profilesLoaded = false; private set
    var profilesError: String? = null; private set
    private var profileGeneration = 0
    private var autoPickedStation: String? = null
    private val exhaustedAutoStations = HashSet<String>()
    var starting = false; private set
    var repoId = ""
        private set
    private var pickedRepo: CodingRepo? = null
    var repos: List<CodingRepo> = emptyList(); private set
    var branches: List<String> = emptyList(); private set
    var reposLoaded = false; private set
    var moreBranches = false; private set
    private var repoLoading = false
    private var branchPage = 1
    private var branchGeneration = 0
    private var key = UUID.randomUUID().toString()
    var created: String? = null; private set
    var error: String? = null; private set

    /** Mirrors `getWorkspaceCapabilities`: personal (`standard`, `guest`, legacy null) and Team (`team`) workspaces allow local machines and Monoid. */
    val localMachines: Boolean
        get() = calls.workspaceKind == null || calls.workspaceKind == "standard" || calls.workspaceKind == "guest" || calls.workspaceKind == "team"

    val inCoding: Boolean get() = environmentId == SANDBOX
    val inSandbox: Boolean get() = inCoding
    /**
     * A Team Workspace has no personal CLI accounts: a Task on a member's computer runs in its cloud, on the org's
     * model and credits, and its Worker works on that computer (`chat.startTask` `computer`).
     */
    val onComputer: Boolean
        get() = calls.workspaceKind == "team" && environmentId.isNotEmpty() && environmentId != SALIX &&
            environmentId != SANDBOX && parseStillfailMachine(environmentId) == null
    /** The Connector device of the chosen computer's station, as the person's own computers and the devices name it. */
    val computerDevice: String?
        get() {
            if (!onComputer) return null
            if (environmentId.startsWith(WORK_DEVICE_PREFIX)) return environmentId.removePrefix(WORK_DEVICE_PREFIX)
            ownComputers.firstOrNull { it.text("id") == environmentId }?.text("deviceId")?.let { return it }
            return devices.firstOrNull { it.text("station_id") == environmentId }?.text("device_id")
        }
    val inCloud: Boolean get() = environmentId == SALIX || onComputer
    val chosenStillfailMachine: Pair<String, String?>? get() = parseStillfailMachine(environmentId)
    val inStillfail: Boolean get() = chosenStillfailMachine != null
    val chosenStillfail: NewTaskStillfailWorkspace?
        get() = chosenStillfailMachine?.first?.let { id -> stillfailStations.firstOrNull { it.id == id } }
    val chosenStillfailStation: StillfailStationChoice?
        get() {
            val choices = chosenStillfail?.stationChoices ?: return null
            val wanted = chosenStillfailMachine?.second
            return (wanted?.let { id -> choices.firstOrNull { it.id == id } }) ?: choices.firstOrNull()
        }

    init {
        if (!localMachines) {
            environmentsLoaded = true
            stillfailLoaded = true
            resolveEnvironmentIfNeeded()
        }
    }

    /** Enrolled stations merged with the person's own computers over device mesh, excluding unready devices. */
    val mergedStations: List<TaskEnvironment>
        get() {
            if (!localMachines) return emptyList()
            val seen = HashSet<String>()
            data class Raw(val id: String, val name: String, val online: Boolean)
            val raw = mutableListOf<Raw>()
            for (station in enrolledStations) {
                val id = station.text("id") ?: continue
                if (!seen.add(id)) continue
                raw += Raw(id, station.text("name") ?: id, station.optJSONObject("link")?.text("state") == "online")
            }
            if (ownComputers.isNotEmpty()) {
                val devicesById = HashMap<String, JSONObject>()
                val devicesByStation = HashMap<String, JSONObject>()
                for (device in devices) {
                    device.text("device_id")?.let { devicesById[it] = device }
                    device.text("station_id")?.let { devicesByStation[it] = device }
                }
                for (computer in ownComputers) {
                    val id = computer.text("id") ?: continue
                    if (seen.contains(id)) continue
                    val device = computer.text("deviceId")?.let { devicesById[it] } ?: devicesByStation[id]
                    val readiness = device?.text("tasks_readiness")
                    if (readiness == "device_needs_station" || readiness == "station_outdated") continue
                    seen.add(id)
                    val name = computer.text("name") ?: device?.text("name") ?: id
                    raw += Raw(id, name, computer.optJSONObject("link")?.text("state") == "online")
                }
            }
            val counts = raw.groupingBy { it.name }.eachCount()
            return raw.map { entry ->
                val parts = mutableListOf<String>()
                if ((counts[entry.name] ?: 0) > 1) parts += deviceShortId(entry.id)
                if (!entry.online) parts += labels.offline
                TaskEnvironment(
                    id = entry.id,
                    name = entry.name,
                    online = entry.online,
                    subtitle = parts.takeIf { it.isNotEmpty() }?.joinToString(" · "),
                    isDevice = true,
                )
            }
        }

    /**
     * A Team Workspace's connected computers that have no station: its Task runs in the cloud and only works on the
     * computer, so it needs none there.
     */
    private val teamComputerDevices: List<TaskEnvironment>
        get() {
            if (calls.workspaceKind != "team" || !localMachines) return emptyList()
            val stationIds = mergedStations.map { it.id }.toSet()
            return devices.filter { d ->
                d.text("status") == "connected" && d.optBoolean("isStillfailStation", false).not() &&
                    d.text("tasks_readiness").let { it == "device_needs_station" || it == "station_outdated" } &&
                    (d.text("station_id")?.let { it !in stationIds } ?: true) &&
                    !(d.text("station_id") != null && d.text("access").let { it == "off" || it == "read" })
            }.mapNotNull { d ->
                val id = d.text("device_id") ?: return@mapNotNull null
                TaskEnvironment(id = WORK_DEVICE_PREFIX + id, name = d.text("name") ?: id, online = true, isDevice = true)
            }
        }

    val environments: List<TaskEnvironment>
        get() {
            val list = mutableListOf(
                TaskEnvironment(SALIX, labels.cloud, true),
                TaskEnvironment(SANDBOX, labels.code, true),
            )
            list += mergedStations
            list += teamComputerDevices
            if (localMachines) {
                for (ws in stillfailStations) {
                    val subtitle = when {
                        ws.isWaiting -> labels.waiting
                        !ws.connected -> labels.offline
                        ws.stationChoices != null -> labels.stationCount(ws.stationChoices!!.size)
                        ws.station != null -> labels.viaStation(ws.station)
                        else -> "Monoid"
                    }
                    list += TaskEnvironment(
                        id = stillfailMachineKey(ws.id),
                        name = ws.displayName,
                        online = ws.isOnline,
                        subtitle = subtitle,
                        isDevice = true,
                    )
                }
            }
            return list
        }

    val selectedEnvironmentLabel: String
        get() {
            val ws = chosenStillfail
            if (ws != null) {
                val st = chosenStillfailStation
                return if (st != null) "${ws.displayName} · ${st.name}" else ws.displayName
            }
            return environments.firstOrNull { it.id == environmentId }?.name.orEmpty()
        }

    val models: List<ModelOption>
        get() = modelsValue?.objects("models").orEmpty().mapNotNull { json ->
            val id = json.text("id") ?: return@mapNotNull null
            ModelOption(id, json.text("name") ?: return@mapNotNull null, strings(json.optJSONArray("serving")), listed = json.optBoolean("listed", true))
        }

    /**
     * The Workspace's cloud Task models, preferring core-computed `cloudTaskModels` (including explicit built-in in
     * Team Workspaces) and falling back to `models` + `agents.task_model`.
     */
    val cloudModels: List<ModelOption>
        get() {
            val shown = modelsValue
            if (shown?.optJSONArray("cloudTaskModels") != null) {
                return shown.objects("cloudTaskModels").map { item ->
                    val id = item.text("id")
                    if (id != null) {
                        ModelOption(id, item.text("name") ?: id, emptyList(), explicit = false)
                    } else {
                        ModelOption(BUILTIN_MODEL, labels.builtinModel, emptyList(), explicit = item.optBoolean("explicit"))
                    }
                }
            }
            val selection = shown?.optJSONObject("agents")?.optJSONObject("task_model")?.optJSONObject("selection")
            val preferred = selection?.takeIf { it.text("kind") == "catalog" }?.text("model")
            val served = models.filter { it.serving.isNotEmpty() && (it.listed || it.id == preferred) }
            val builtin = if (selection?.text("kind") == "builtin") listOf(ModelOption(BUILTIN_MODEL, labels.builtinModel, emptyList()))
            else emptyList()
            return builtin + served.filter { it.id == preferred } + served.filter { it.id != preferred }
        }
    val cloudModel: ModelOption? get() = cloudModels.firstOrNull { it.id == cloudModelId } ?: cloudModels.firstOrNull()
    val repo: CodingRepo? get() = repos.firstOrNull { it.id == repoId } ?: pickedRepo?.takeIf { it.id == repoId }

    private val catalogModelNames: Map<String, String>
        get() = buildMap {
            for (m in models) put(m.id, m.name)
            for (m in cloudModels) if (m.id.isNotEmpty()) put(m.id, m.name)
        }

    val stillfailRuntimeGroups: List<StillfailRuntimeGroup> get() = chosenStillfail?.taskModels.orEmpty()

    val stillfailRuns: List<StillfailRun>
        get() {
            val names = catalogModelNames
            val list = mutableListOf<StillfailRun>()
            for (group in stillfailRuntimeGroups) {
                if (group.models.isEmpty()) {
                    list += StillfailRun(group.provider, null, group.label)
                } else {
                    for (m in group.models) list += StillfailRun(group.provider, m, names[m] ?: m)
                }
            }
            return list.ifEmpty { listOf(StillfailRun(null, null, labels.monoidDefault)) }
        }

    val chosenStillfailRun: StillfailRun?
        get() = stillfailRuns.firstOrNull { it.id == stillfailRunId } ?: stillfailRuns.firstOrNull()

    fun stillfailModelLabel(modelId: String): String = catalogModelNames[modelId] ?: modelId

    private fun isRunnableStationProfile(profile: JSONObject): Boolean {
        val id = profile.text("id") ?: return false
        if (strings(profile.optJSONArray("runtimes")).isEmpty()) return false
        if (id.startsWith("local-model-") && strings(profile.optJSONArray("models")).isEmpty() && profile.text("model").isNullOrEmpty()) {
            return false
        }
        return true
    }

    val runs: List<CodingRun>
        get() {
            if (!inSandbox) {
                if (profilesStation != environmentId) return emptyList()
                return stationProfiles.flatMap { profile ->
                    if (!isRunnableStationProfile(profile)) return@flatMap emptyList()
                    val id = profile.text("id") ?: return@flatMap emptyList()
                    val runtime = strings(profile.optJSONArray("runtimes")).firstOrNull() ?: return@flatMap emptyList()
                    val name = profile.text("name") ?: StationRuntimes.label(runtime)
                    val listed = strings(profile.optJSONArray("models"))
                    if (listed.isEmpty()) listOf(CodingRun(runtime, id, profile.text("model"), name))
                    else listed.map { CodingRun(runtime, id, it, "$name · $it") }
                }
            }
            val shown = modelsValue
            if (shown?.optJSONArray("sandboxTaskRuns") == null) {
                return listOf(CodingRun("codex", null, null, "Codex"), CodingRun("claude", null, null, "Claude Code"))
            }
            return shown.objects("sandboxTaskRuns").mapNotNull { run ->
                val runtime = run.text("runtime") ?: return@mapNotNull null
                val account = run.text("accountName")
                val label = account?.let { "$it · ${run.text("modelName") ?: labels.defaultModel}" }
                    ?: StationRuntimes.label(runtime)
                CodingRun(runtime, run.text("accountId"), run.text("model"), label)
            }
        }
    val run: CodingRun? get() = runs.firstOrNull { it.id == runId } ?: runs.firstOrNull()

    val canStart: Boolean
        get() {
            if (!calls.current || !environmentsLoaded || starting || created != null || text.isBlank()) return false
            if (inStillfail) {
                return chosenStillfail?.isOnline == true
            }
            if (!modelsLoaded) return false
            if (environments.none { it.id == environmentId && it.online }) return false
            return when {
                inCloud -> cloudModel != null && (!onComputer || computerDevice != null)
                inCoding -> repo != null && run != null
                else -> run != null
            }
        }

    /** The `models` topic's value for this Workspace. */
    fun modelsChanged(value: TopicValue<JSONObject?>) {
        when (value) {
            is TopicValue.Value -> {
                val json = value.value ?: return
                if (json.text("workspace") != calls.workspaceId) {
                    if (json.optBoolean("error") || json.has("workspace")) { modelsLoaded = true; error = labels.modelsUnavailable }
                    onChange(); return
                }
                modelsValue = json
                modelsLoaded = json.has("catalog") || json.optBoolean("error")
            }
            is TopicValue.Failed -> { modelsLoaded = true; error = WorkspaceCalls.message(value.error) }
        }
        onChange()
    }

    /** The `stations` topic's value; the first resolved environment holds through later presence updates. */
    fun stationsChanged(value: TopicValue<JSONObject?>) {
        if (!localMachines) return
        when (value) {
            is TopicValue.Value -> {
                val json = value.value ?: return
                if (json.text("workspace") != calls.workspaceId) return
                enrolledStations = json.objects("stations")
                ownComputers = json.objects("ownComputers")
                environmentsLoaded = !json.optBoolean("loading") || json.text("error") != null
            }
            is TopicValue.Failed -> environmentsLoaded = true
        }
        resolveEnvironmentIfNeeded()
        onChange()
    }

    /** The `devices` topic's value, used to filter out unready ownComputers. */
    fun devicesChanged(value: TopicValue<JSONObject?>) {
        if (!localMachines) return
        if (value is TopicValue.Value) {
            val json = value.value ?: return
            devices = json.objects("devices")
            resolveEnvironmentIfNeeded()
            onChange()
        }
    }

    /** The `pluginStations` (`stillfail`) topic's value for connected Monoid workspaces. */
    fun stillfailChanged(value: TopicValue<JSONObject?>) {
        if (!localMachines) return
        when (value) {
            is TopicValue.Value -> {
                val json = value.value ?: return
                if (json.optJSONArray("stations") != null) {
                    stillfailStations = json.objects("stations").mapNotNull(NewTaskStillfailWorkspace::parse)
                    stillfailLoaded = true
                } else if (json.text("error") != null) {
                    stillfailLoaded = true
                }
            }
            is TopicValue.Failed -> stillfailLoaded = true
        }
        resolveEnvironmentIfNeeded()
        onChange()
    }

    private fun resolveEnvironmentIfNeeded() {
        if (!environmentsLoaded || environmentId.isNotEmpty()) return
        val firstReached = if (calls.workspaceKind == "team") SALIX else mergedStations.firstOrNull { it.online }?.id ?: SALIX
        val saved = choiceStore.read(calls.workspaceId)
        val preferred = saved?.machine
        var autoPicked = false
        val resolved = when {
            preferred.isNullOrEmpty() -> {
                autoPicked = true
                firstReached
            }
            preferred == SALIX || preferred == SANDBOX -> preferred
            preferred == RETIRED_PLAIN_SANDBOX -> SALIX
            parseStillfailMachine(preferred) != null -> {
                if (!localMachines) SALIX
                else {
                    if (!stillfailLoaded) return
                    val (deviceId, stationId) = parseStillfailMachine(preferred)!!
                    val ws = stillfailStations.firstOrNull { it.id == deviceId }
                    if (ws != null && ws.isOnline) {
                        if (stationId != null && ws.stationChoices?.any { it.id == stationId } == true) preferred
                        else stillfailMachineKey(ws.id)
                    } else {
                        autoPicked = true
                        firstReached
                    }
                }
            }
            mergedStations.any { it.id == preferred && it.online } -> {
                autoPicked = true
                preferred
            }
            else -> {
                autoPicked = true
                firstReached
            }
        }
        environmentId = resolved
        autoPickedStation = if (autoPicked && calls.workspaceKind != "team" && resolved != SALIX) resolved else null
        if (saved != null &&
            (resolved == preferred ||
                (parseStillfailMachine(resolved)?.first != null &&
                    parseStillfailMachine(resolved)?.first == parseStillfailMachine(preferred.orEmpty())?.first))) {
            restoreSelections(resolved, saved)
        }
    }

    private fun restoreSelections(machine: String, saved: NewTaskChoice) {
        when {
            machine == SALIX -> cloudModelId = saved.cloudModel.orEmpty()
            machine == SANDBOX -> {
                runId = saved.sandboxRun.orEmpty()
                val savedRepo = saved.repo
                if (!savedRepo.isNullOrEmpty()) {
                    val parts = savedRepo.split("/", limit = 2)
                    if (parts.size == 2) pickedRepo = CodingRepo(parts[0], parts[1], null)
                    repoId = savedRepo
                    branch = saved.base.orEmpty()
                }
            }
            parseStillfailMachine(machine) != null -> {
                val deviceId = parseStillfailMachine(machine)!!.first
                stillfailRunId = saved.stillfailRuns[deviceId].orEmpty()
            }
            else -> runId = saved.stationRuns[machine].orEmpty()
        }
    }

    /** Picks where the Task runs; remembers per workspace and restores saved model/repo for it. */
    fun chooseEnvironment(id: String) {
        if (id == environmentId) {
            val probingOther = autoPickedStation != null && autoPickedStation != id && id in exhaustedAutoStations
            autoPickedStation = null
            exhaustedAutoStations.clear()
            if (probingOther) {
                profileGeneration++
                stationProfiles = emptyList()
                profilesStation = id
                profilesLoaded = true
                profilesError = null
                onChange()
            }
            return
        }
        profileGeneration++
        autoPickedStation = null
        exhaustedAutoStations.clear()
        environmentId = id
        val saved = choiceStore.update(calls.workspaceId) { it.copy(machine = id) }
        restoreSelections(id, saved)
        onChange()
    }

    fun chooseCloudModel(id: String) {
        cloudModelId = id
        choiceStore.update(calls.workspaceId) { it.copy(machine = environmentId.ifEmpty { SALIX }, cloudModel = id) }
        onChange()
    }

    fun chooseStillfailRun(id: String) {
        stillfailRunId = id
        val deviceId = chosenStillfailMachine?.first
        if (deviceId != null) {
            choiceStore.update(calls.workspaceId) {
                it.copy(machine = environmentId, stillfailRuns = it.stillfailRuns + (deviceId to id))
            }
        }
        onChange()
    }

    fun chooseRun(id: String) {
        runId = id
        choiceStore.update(calls.workspaceId) {
            when {
                inCoding -> it.copy(machine = SANDBOX, sandboxRun = id)
                environmentId.isNotEmpty() -> it.copy(machine = environmentId, stationRuns = it.stationRuns + (environmentId to id))
                else -> it
            }
        }
        onChange()
    }

    fun chooseBranch(name: String) {
        branch = name
        choiceStore.update(calls.workspaceId) {
            it.copy(
                machine = SANDBOX,
                repo = repoId.ifEmpty { it.repo },
                base = name.ifEmpty { null },
            )
        }
        onChange()
    }

    suspend fun loadEnvironment() {
        val mine = ++profileGeneration
        stationProfiles = emptyList(); profilesStation = null; profilesLoaded = false; profilesError = null
        onChange()
        if (inCloud || inSandbox || inStillfail || environmentId.isEmpty()) return
        val initialStation = environmentId
        var candidate = initialStation
        while (true) {
            try {
                val answer = calls.call("stations.profiles", JSONObject().put("station", candidate).put("workspace", calls.workspaceId))
                if (mine != profileGeneration || environmentId != initialStation) return
                if (candidate != initialStation && autoPickedStation != candidate) return
                val fetched = (answer as? JSONArray).objects()
                val hasRuns = fetched.any(::isRunnableStationProfile)
                val stillAutoProbing = autoPickedStation == candidate && calls.workspaceKind != "team"
                if (stillAutoProbing && !hasRuns) {
                    exhaustedAutoStations.add(candidate)
                    val saved = choiceStore.read(calls.workspaceId)
                    val nextStation = mergedStations.firstOrNull { it.online && it.id != candidate && it.id !in exhaustedAutoStations }
                    if (nextStation != null) {
                        autoPickedStation = nextStation.id
                        candidate = nextStation.id
                        if (saved != null) restoreSelections(nextStation.id, saved) else runId = ""
                        continue
                    }
                    autoPickedStation = null
                    environmentId = SALIX
                    if (saved != null) restoreSelections(SALIX, saved) else cloudModelId = ""
                    stationProfiles = emptyList()
                    profilesStation = null
                    profilesLoaded = false
                    profilesError = null
                    break
                }
                environmentId = candidate
                stationProfiles = fetched
                profilesStation = candidate
                profilesLoaded = true
                break
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (failure: Exception) {
                if (calls.current && mine == profileGeneration && environmentId == initialStation) {
                    if (candidate != initialStation && autoPickedStation != candidate) return
                    environmentId = candidate
                    profilesStation = candidate
                    profilesError = WorkspaceCalls.message(failure)
                    profilesLoaded = true
                }
                break
            }
        }
        onChange()
    }

    fun selectRepository(next: CodingRepo) {
        pickedRepo = next
        if (repos.none { it.id == next.id }) repos = repos + next
        if (repoId != next.id) {
            repoId = next.id
            branchGeneration++
            branch = ""; branches = emptyList(); moreBranches = false
        }
        choiceStore.update(calls.workspaceId) { it.copy(machine = SANDBOX, repo = next.id, base = null) }
        onChange()
    }

    /** The connected account's first page of repositories, so a choice made before can show. */
    suspend fun loadRepos() {
        if (repoLoading || !calls.current || !inCoding) return
        repoLoading = true
        try {
            val answer = calls.call("coding.repos", JSONObject().put("workspaceId", calls.workspaceId).put("page", 1))
            val next = (answer as? JSONArray).objects().mapNotNull(CodingRepo::parse)
            repos = (repos + next).distinctBy { it.id }
            reposLoaded = true
            error = null
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (failure: Exception) {
            if (calls.current) error = WorkspaceCalls.message(failure)
        } finally {
            repoLoading = false
            onChange()
        }
    }

    suspend fun loadBranches(more: Boolean = false) {
        val mine = ++branchGeneration
        val repo = repo ?: run { branches = emptyList(); branch = ""; moreBranches = false; onChange(); return }
        val savedBase = if (!more && choiceStore.read(calls.workspaceId)?.repo == repo.id) {
            choiceStore.read(calls.workspaceId)?.base
        } else null
        if (!more) { branches = emptyList(); branch = savedBase.orEmpty(); moreBranches = false }
        val page = if (more) branchPage + 1 else 1
        try {
            val answer = calls.call("coding.branches", JSONObject().put("workspaceId", calls.workspaceId).put("owner", repo.owner)
                .put("name", repo.name).put("page", page))
            if (mine != branchGeneration) return
            val next = strings(answer as? JSONArray)
            branches = ((if (more) branches else emptyList()) + next).distinct()
            if (branch.isNotEmpty() && !branches.contains(branch) && branch != repo.base) branch = ""
            branchPage = page
            moreBranches = page < 100 && next.size == 100
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (failure: Exception) {
            if (calls.current && mine == branchGeneration) error = WorkspaceCalls.message(failure)
        }
        onChange()
    }

    /** The new Task's conversation; the same one again after it was made. */
    suspend fun start(): String? {
        if (!calls.current) return null
        created?.let { return it }
        if (!canStart) return null
        val params = JSONObject().put("key", key).put("text", text.trim())
        val method: String
        val run = run
        val cloud = cloudModel
        val stillfailWs = chosenStillfail
        when {
            inCloud && cloud != null -> {
                method = "chat.startTask"
                params.put("workspaceId", calls.workspaceId)
                if (cloud.id == BUILTIN_MODEL) {
                    if (cloud.explicit) params.put("model", JSONObject.NULL)
                } else {
                    params.put("model", JSONObject().put("id", cloud.id).put("name", cloud.name))
                }
                computerDevice?.let { params.put("computer", JSONObject().put("deviceId", it)) }
            }
            inStillfail && stillfailWs != null -> {
                method = "chat.startTask"
                params.put("workspaceId", calls.workspaceId)
                val sf = JSONObject().put("deviceId", stillfailWs.id)
                chosenStillfailStation?.let { sf.put("station", it.id) }
                chosenStillfailRun?.let { selected ->
                    if (selected.provider != null) {
                        sf.put("provider", selected.provider)
                        selected.model?.let { sf.put("model", it) }
                    }
                }
                params.put("stillfail", sf)
            }
            inSandbox && run != null -> {
                method = "coding.start"
                params.put("workspaceId", calls.workspaceId)
                params.put("model", JSONObject().put("provider", run.runtime).apply { run.model?.let { put("model", it) } })
                val repo = repo
                if (inCoding && repo != null) {
                    params.put("repo", JSONObject().put("owner", repo.owner).put("name", repo.name).apply {
                        if (branch.isNotEmpty()) put("baseRef", branch)
                    })
                }
                run.profile?.let { params.put("accountId", it) }
            }
            run?.profile != null -> {
                method = "stations.newTask"
                params.put("workspace", calls.workspaceId).put("station", environmentId).put("profile", run.profile)
                    .put("runtime", run.runtime)
                run.model?.let { params.put("model", it) }
            }
            else -> return null
        }
        starting = true
        error = null
        onChange()
        try {
            val answer = calls.call(method, params) as? JSONObject
            created = answer?.text(if (method == "coding.start") "taskId" else "conversationId")
            return created
        } catch (cancel: CancellationException) {
            return null
        } catch (failure: Exception) {
            if (calls.current) {
                // A refused start made nothing: the next one is a new request.
                if ((failure as? CoreError)?.code == "refused") key = UUID.randomUUID().toString()
                error = WorkspaceCalls.message(failure)
            }
            return null
        } finally {
            starting = false
            onChange()
        }
    }

    /** The key the next start sends; tests read it. */
    internal val creationKey: String get() = key

    companion object {
        const val SALIX = "salix"
        const val WORK_DEVICE_PREFIX = "work-device:"
        const val SANDBOX = "sandbox"
        const val RETIRED_PLAIN_SANDBOX = "plain_sandbox"
        const val STILLFAIL_PREFIX = "stillfail:"
        const val STILLFAIL_STATION_SEPARATOR = "\t"
        /** Comma's built-in model among the cloud's, started with no model (or `null` when explicit). */
        const val BUILTIN_MODEL = ""

        fun stillfailMachineKey(deviceId: String, stationId: String? = null): String =
            if (!stationId.isNullOrEmpty()) "$STILLFAIL_PREFIX$deviceId$STILLFAIL_STATION_SEPARATOR$stationId"
            else "$STILLFAIL_PREFIX$deviceId"

        fun parseStillfailMachine(key: String): Pair<String, String?>? {
            if (!key.startsWith(STILLFAIL_PREFIX)) return null
            val rest = key.removePrefix(STILLFAIL_PREFIX)
            if (rest.isEmpty()) return null
            val at = rest.indexOf(STILLFAIL_STATION_SEPARATOR)
            return if (at < 0) rest to null
            else rest.substring(0, at) to rest.substring(at + 1).ifEmpty { null }
        }

        fun deviceShortId(id: String): String =
            "ID ${id.replaceFirst(Regex("^[a-z]+_"), "").takeLast(4)}"

        private fun strings(array: JSONArray?): List<String> =
            if (array == null) emptyList() else (0 until array.length()).mapNotNull { array.optString(it).takeIf(String::isNotEmpty) }
    }
}
