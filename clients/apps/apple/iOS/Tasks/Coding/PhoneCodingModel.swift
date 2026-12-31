import Foundation
import Observation
import CommaCore

struct PhoneCodingRepo: Identifiable, Equatable {
    let owner: String
    let name: String
    let base: String?
    var id: String { owner + "/" + name }
    init(owner: String, name: String, base: String?) {
        self.owner = owner; self.name = name; self.base = base
    }
    init?(_ json: NSDictionary) {
        guard let owner = json.string("owner"), let name = json.string("name") else { return nil }
        self.owner = owner; self.name = name; base = json.string("defaultBranch")
    }
}

struct PhoneRepositoryOwner: Identifiable, Equatable {
    let login: String
    let kind: String
    let avatarURL: URL?
    var id: String { login.lowercased() }
    init?(_ json: NSDictionary) {
        guard let login = json.string("login"), let kind = json.string("kind") else { return nil }
        self.login = login; self.kind = kind
        avatarURL = json.string("avatarUrl").flatMap(URL.init(string:))
    }
}

/// A sheet-local draft. Each search reads one page; typing waits 300 ms, with no polling or owner fan-out.
@MainActor @Observable final class PhoneRepositoryPickerModel: Identifiable {
    let scope: WorkspaceSettingsScope
    var selected: PhoneCodingRepo?
    var owner: PhoneRepositoryOwner? {
        didSet { if owner != oldValue { query = ""; resetSearch() } }
    }
    var query = "" {
        didSet { if query != oldValue { resetSearch() } }
    }
    private(set) var owners: [PhoneRepositoryOwner] = []
    private(set) var repos: [PhoneCodingRepo] = []
    private(set) var ownersLoaded = false
    private(set) var ownersLoading = false
    private(set) var loading = false
    private(set) var loaded = false
    private(set) var moreOwners = false
    private(set) var moreRepos = false
    private(set) var limited = false
    private(set) var error: String?
    private var ownersPage = 0
    private var repoPage = 0
    private var generation = 0

    init(scope: WorkspaceSettingsScope, selected: PhoneCodingRepo?) {
        self.scope = scope; self.selected = selected
    }

    var searchKey: String { (owner?.id ?? "") + "\t" + query }
    var visibleOwners: [PhoneRepositoryOwner] {
        owners.filter { query.isEmpty || $0.login.localizedStandardContains(query) }
    }

    private func resetSearch() {
        generation += 1; repos = []; repoPage = 0; moreRepos = false
        loaded = false; loading = false; limited = false; error = nil
    }

    func loadOwners(more: Bool = false) async {
        guard scope.current, !ownersLoading, !more || moreOwners else { return }
        ownersLoading = true; defer { ownersLoading = false }
        let page = more ? ownersPage + 1 : 1
        do {
            let answer = try await scope.call("coding.repoOwners", ["workspaceId": scope.workspace.id, "page": page], workspaceParameter: false)
            let next = answer.object?.objects("owners").compactMap(PhoneRepositoryOwner.init) ?? []
            var seen = Set<String>()
            owners = ((more ? owners : []) + next).filter { seen.insert($0.id).inserted }
            ownersPage = page; moreOwners = answer.object?.bool("hasMore") == true; ownersLoaded = true
            error = nil
        } catch is CancellationError { }
        catch { if scope.current { self.error = error.localizedDescription } }
    }

    func search(debounce: Bool = true) async {
        guard owner != nil else { if !ownersLoaded { await loadOwners() }; return }
        let version = generation
        if debounce, !query.isEmpty {
            do { try await Task.sleep(for: .milliseconds(300)) } catch { return }
        }
        guard version == generation, !Task.isCancelled else { return }
        await loadRepos()
    }

    func loadRepos(more: Bool = false) async {
        guard scope.current, let owner, !loading, !more || moreRepos else { return }
        let version = generation
        let page = more ? repoPage + 1 : 1
        loading = true; error = nil
        defer { if generation == version { loading = false } }
        do {
            let answer = try await scope.call("coding.repoSearch", ["workspaceId": scope.workspace.id,
                "owner": owner.login, "kind": owner.kind, "query": query.trimmingCharacters(in: .whitespacesAndNewlines), "page": page], workspaceParameter: false)
            guard version == generation, !Task.isCancelled else { return }
            let next = answer.object?.objects("repos").compactMap(PhoneCodingRepo.init) ?? []
            var seen = Set<String>()
            repos = ((more ? repos : []) + next).filter { seen.insert($0.id).inserted }
            repoPage = page; moreRepos = answer.object?.bool("hasMore") == true
            limited = answer.object?.bool("limited") == true; loaded = true
        } catch is CancellationError { }
        catch { if scope.current, generation == version { self.error = error.localizedDescription } }
    }
}

enum PhoneStationRuntimes {
    static let order = [
        "claude", "codex", "agy", "grok", "devin",
        "hermes", "kiro", "dsh", "pi", "cursor", "copilot",
    ]
    static let names: [String: String] = [
        "claude": "Claude Code",
        "codex": "Codex",
        "agy": "Antigravity CLI",
        "grok": "Grok Build",
        "devin": "Devin",
        "hermes": "Hermes Agent",
        "kiro": "Kiro",
        "dsh": "DeepSeek Harness",
        "pi": "Pi",
        "cursor": "Cursor",
        "copilot": "GitHub Copilot",
    ]
    static func label(_ runtime: String) -> String { names[runtime] ?? runtime }
    static func sortKey(_ runtime: String) -> (Int, String) {
        if let index = order.firstIndex(of: runtime) { return (index, runtime) }
        return (order.count, runtime)
    }
}

struct PhoneCodingRun: Identifiable, Equatable {
    let runtime: String
    let profile: String?
    let model: String?
    let label: String
    var id: String { [runtime, profile ?? "", model ?? ""].joined(separator: "\t") }
}

struct PhoneCloudModelOption: Identifiable, Equatable {
    let id: String
    let name: String
    let vendor: String
    /// True when the Workspace is a Team Workspace and built-in must be sent explicitly as `model: null`.
    let explicit: Bool
}

struct PhoneStillfailStationChoice: Identifiable, Equatable {
    let id: String
    let name: String
    init?(_ json: NSDictionary) {
        guard let id = json.string("id"), let name = json.string("name") else { return nil }
        self.id = id; self.name = name
    }
    init(id: String, name: String) { self.id = id; self.name = name }
}

struct PhoneStillfailRuntimeGroup: Identifiable, Equatable {
    let provider: String
    let label: String
    let models: [String]
    var id: String { provider }
}

struct PhoneStillfailRun: Identifiable, Equatable {
    static let defaultID = "workspace_default"
    let provider: String?
    let model: String?
    let label: String
    var id: String {
        guard let provider else { return Self.defaultID }
        return "\(provider)\t\(model ?? "")"
    }
}

struct PhoneNewTaskStillfailWorkspace: Identifiable, Equatable {
    let id: String
    let name: String?
    let workspace: String?
    let station: String?
    let connected: Bool
    let connectedAt: String?
    let stations: [PhoneStillfailStationChoice]
    let taskModels: [PhoneStillfailRuntimeGroup]

    init?(_ json: NSDictionary) {
        guard let id = json.string("id") else { return nil }
        self.id = id
        name = json.string("name")
        workspace = json.string("workspace")
        station = json.string("station")
        connected = json.bool("connected")
        connectedAt = json.string("connectedAt")
        stations = json.objects("stations").compactMap(PhoneStillfailStationChoice.init)
        var groups: [PhoneStillfailRuntimeGroup] = []
        if let raw = json.object("taskModels") {
            let keys = (raw.allKeys as? [String] ?? []).sorted {
                PhoneStationRuntimes.sortKey($0) < PhoneStationRuntimes.sortKey($1)
            }
            for provider in keys {
                let models = raw.strings(provider)
                groups.append(.init(provider: provider, label: PhoneStationRuntimes.label(provider), models: models))
            }
        }
        taskModels = groups
    }

    var displayName: String { workspace ?? name ?? "Monoid" }
    var isWaiting: Bool { connectedAt == nil }
    var isOnline: Bool { connected && connectedAt != nil }

    /// The workspace's stations ordered with the connected home station first, only when online with 2+ stations.
    var stationChoices: [PhoneStillfailStationChoice]? {
        guard isOnline, stations.count >= 2 else { return nil }
        if let home = stations.first(where: { $0.name == station }) {
            return [home] + stations.filter { $0.id != home.id }
        }
        return stations
    }
}

struct PhoneTaskEnvironment: Identifiable, Equatable {
    let id: String
    let name: String
    let subtitle: String?
    let online: Bool
    let isDevice: Bool
    init(id: String, name: String, subtitle: String? = nil, online: Bool, isDevice: Bool = false) {
        self.id = id; self.name = name; self.subtitle = subtitle; self.online = online; self.isDevice = isDevice
    }
}

struct PhoneNewTaskChoice: Codable, Equatable {
    var machine: String?
    var cloudModel: String?
    var sandboxRun: String?
    var repo: String?
    var base: String?
    var stillfailRuns: [String: String]?
    var stationRuns: [String: String]?
}

@MainActor final class PhoneNewTaskChoiceStore {
    static let standard = PhoneNewTaskChoiceStore(defaults: .standard)
    private static let storageKey = "comma.newTaskChoice"
    private static let maxWorkspaces = 32
    private static let maxRunEntries = 32

    private let defaults: UserDefaults?
    private var memoryOrder: [String] = []
    private var memoryChoices: [String: PhoneNewTaskChoice] = [:]

    private init(defaults: UserDefaults?) { self.defaults = defaults }
    static func ephemeral() -> PhoneNewTaskChoiceStore { PhoneNewTaskChoiceStore(defaults: nil) }

    func read(_ workspace: String) -> PhoneNewTaskChoice? {
        guard !workspace.isEmpty else { return nil }
        if let defaults {
            return loadAll(defaults).choices[workspace]
        }
        return memoryChoices[workspace]
    }

    @discardableResult
    func update(_ workspace: String, _ mutate: (inout PhoneNewTaskChoice) -> Void) -> PhoneNewTaskChoice {
        guard !workspace.isEmpty else { return PhoneNewTaskChoice() }
        var state: (order: [String], choices: [String: PhoneNewTaskChoice])
        if let defaults {
            state = loadAll(defaults)
        } else {
            state = (memoryOrder, memoryChoices)
        }
        var next = state.choices[workspace] ?? PhoneNewTaskChoice()
        mutate(&next)
        next.stillfailRuns = bounded(next.stillfailRuns)
        next.stationRuns = bounded(next.stationRuns)
        state.order.removeAll { $0 == workspace }
        state.order.append(workspace)
        state.choices[workspace] = next
        if state.order.count > Self.maxWorkspaces {
            let dropped = state.order.prefix(state.order.count - Self.maxWorkspaces)
            for id in dropped { state.choices.removeValue(forKey: id) }
            state.order = Array(state.order.suffix(Self.maxWorkspaces))
        }
        if let defaults {
            saveAll(state, to: defaults)
        } else {
            memoryOrder = state.order
            memoryChoices = state.choices
        }
        return next
    }

    private func bounded(_ map: [String: String]?) -> [String: String]? {
        guard let map, !map.isEmpty else { return nil }
        if map.count <= Self.maxRunEntries { return map }
        var out: [String: String] = [:]
        for key in map.keys.sorted().suffix(Self.maxRunEntries) { out[key] = map[key] }
        return out
    }

    private struct Stored: Codable {
        var order: [String]
        var choices: [String: PhoneNewTaskChoice]
    }

    private func loadAll(_ defaults: UserDefaults) -> (order: [String], choices: [String: PhoneNewTaskChoice]) {
        guard let data = defaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode(Stored.self, from: data) else {
            return ([], [:])
        }
        return (decoded.order, decoded.choices)
    }

    private func saveAll(_ state: (order: [String], choices: [String: PhoneNewTaskChoice]), to defaults: UserDefaults) {
        if let data = try? JSONEncoder().encode(Stored(order: state.order, choices: state.choices)) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }
}

@MainActor @Observable final class PhoneNewTaskModel {
    static let salixID = "salix"
    static let workDevicePrefix = "work-device:"
    static let sandboxID = "sandbox"
    static let retiredPlainSandboxID = "plain_sandbox"
    static let stillfailPrefix = "stillfail:"
    static let stillfailStationSeparator = "\t"
    /// Comma's built-in model among the cloud's (no catalog id is empty), started with no model (or `null` when explicit).
    static let builtinModel = ""

    let scope: WorkspaceSettingsScope
    let models: PhoneModelsModel
    private let choiceStore: PhoneNewTaskChoiceStore
    var text = ""
    var environmentID = ""
    var cloudModelID = ""
    var stillfailRunID = ""
    private var enrolledStations: [NSDictionary] = []
    private var ownComputers: [NSDictionary] = []
    private var devices: [NSDictionary] = []
    private(set) var stillfailStations: [PhoneNewTaskStillfailWorkspace] = []
    private(set) var environmentsLoaded = false
    private(set) var stillfailLoaded = false
    private(set) var stationProfiles: [NSDictionary] = []
    private(set) var profilesStation: String?
    private(set) var profilesLoaded = false
    private(set) var profilesError: String?
    private var profileGeneration = 0
    private(set) var starting = false
    var repoID = "" {
        didSet {
            guard repoID != oldValue else { return }
            branchGeneration += 1; branch = ""; branches = []; moreBranches = false
        }
    }
    var branch = ""
    var runID = ""
    private var pickedRepo: PhoneCodingRepo?
    private(set) var repos: [PhoneCodingRepo] = []
    private(set) var branches: [String] = []
    private(set) var loading = false
    private(set) var reposLoaded = false
    private(set) var moreRepos = false
    private(set) var moreBranches = false
    private var repoPage = 1
    private var branchPage = 1
    private var branchGeneration = 0
    private var autoPickedStation: String?
    private var exhaustedAutoStations: Set<String> = []
    // Kept across an ambiguous failure. Retrying cannot create a second Task.
    private var key = UUID().uuidString
    private(set) var created: String?

    init(store: CommaStore, workspace: Workspace, choiceStore: PhoneNewTaskChoiceStore = .ephemeral()) {
        scope = WorkspaceSettingsScope(store: store, workspace: workspace)
        models = PhoneModelsModel(store: store, workspace: workspace)
        self.choiceStore = choiceStore
    }

    /// Mirrors `getWorkspaceCapabilities`: personal (`standard`, `guest`, legacy nil) and Team (`team`) workspaces allow local machines and Monoid.
    var localMachines: Bool {
        let kind = scope.workspace.kind
        return kind == nil || kind == "standard" || kind == "guest" || kind == "team"
    }

    static func stillfailMachineKey(deviceId: String, stationId: String? = nil) -> String {
        if let stationId, !stationId.isEmpty {
            return "\(stillfailPrefix)\(deviceId)\(stillfailStationSeparator)\(stationId)"
        }
        return "\(stillfailPrefix)\(deviceId)"
    }

    static func stillfailMachine(of key: String) -> (deviceId: String, stationId: String?)? {
        guard key.hasPrefix(stillfailPrefix) else { return nil }
        let rest = String(key.dropFirst(stillfailPrefix.count))
        guard !rest.isEmpty else { return nil }
        if let sep = rest.firstIndex(of: Character(stillfailStationSeparator)) {
            let deviceId = String(rest[..<sep])
            let stationPart = String(rest[rest.index(after: sep)...])
            return (deviceId, stationPart.isEmpty ? nil : stationPart)
        }
        return (rest, nil)
    }

    static func deviceShortId(_ id: String) -> String {
        let stripped: String
        if let range = id.range(of: "^[a-z]+_", options: .regularExpression) {
            stripped = String(id[range.upperBound...])
        } else {
            stripped = id
        }
        return "ID \(stripped.suffix(4))"
    }

    var inCoding: Bool { environmentID == Self.sandboxID }
    var inSandbox: Bool { inCoding }
    /// A Team Workspace has no personal CLI accounts: a Task on a member's computer runs in its cloud, on the org's
    /// model and credits, and its Worker works on that computer (`chat.startTask` `computer`).
    var onComputer: Bool {
        scope.workspace.kind == "team" && !environmentID.isEmpty && environmentID != Self.salixID
            && environmentID != Self.sandboxID && Self.stillfailMachine(of: environmentID) == nil
    }
    /// The Connector device of the chosen computer's station, as the person's own computers and the devices name it.
    var computerDevice: String? {
        guard onComputer else { return nil }
        if environmentID.hasPrefix(Self.workDevicePrefix) { return String(environmentID.dropFirst(Self.workDevicePrefix.count)) }
        if let id = ownComputers.first(where: { $0.string("id") == environmentID })?.string("deviceId") { return id }
        return devices.first(where: { $0.string("station_id") == environmentID })?.string("device_id")
    }
    var inCloud: Bool { environmentID == Self.salixID || onComputer }
    var chosenStillfailMachine: (deviceId: String, stationId: String?)? { Self.stillfailMachine(of: environmentID) }
    var inStillfail: Bool { chosenStillfailMachine != nil }
    var chosenStillfail: PhoneNewTaskStillfailWorkspace? {
        guard let deviceId = chosenStillfailMachine?.deviceId else { return nil }
        return stillfailStations.first { $0.id == deviceId }
    }
    var chosenStillfailStation: PhoneStillfailStationChoice? {
        guard let choices = chosenStillfail?.stationChoices else { return nil }
        if let sid = chosenStillfailMachine?.stationId, let found = choices.first(where: { $0.id == sid }) {
            return found
        }
        return choices.first
    }

    /// Enrolled Comma stations merged with the person's own computers over device mesh, excluding unready devices.
    var mergedStations: [PhoneTaskEnvironment] {
        guard localMachines else { return [] }
        var seen = Set<String>()
        var raw: [(id: String, name: String, online: Bool)] = []
        for station in enrolledStations {
            guard let id = station.string("id"), seen.insert(id).inserted else { continue }
            raw.append((id, station.string("name") ?? id, station.object("link")?.string("state") == "online"))
        }
        if !ownComputers.isEmpty {
            var devicesById: [String: NSDictionary] = [:]
            var devicesByStation: [String: NSDictionary] = [:]
            for device in devices {
                if let did = device.string("device_id") { devicesById[did] = device }
                if let sid = device.string("station_id") { devicesByStation[sid] = device }
            }
            for computer in ownComputers {
                guard let id = computer.string("id"), !seen.contains(id) else { continue }
                let device = computer.string("deviceId").flatMap { devicesById[$0] } ?? devicesByStation[id]
                let readiness = device?.string("tasks_readiness")
                if readiness == "device_needs_station" || readiness == "station_outdated" { continue }
                seen.insert(id)
                let name = computer.string("name") ?? device?.string("name") ?? id
                raw.append((id, name, computer.object("link")?.string("state") == "online"))
            }
        }
        var nameCounts: [String: Int] = [:]
        for entry in raw { nameCounts[entry.name, default: 0] += 1 }
        return raw.map { entry in
            var parts: [String] = []
            if (nameCounts[entry.name] ?? 0) > 1 { parts.append(Self.deviceShortId(entry.id)) }
            if !entry.online { parts.append(String(localized: "Offline")) }
            return PhoneTaskEnvironment(
                id: entry.id,
                name: entry.name,
                subtitle: parts.isEmpty ? nil : parts.joined(separator: " · "),
                online: entry.online,
                isDevice: true
            )
        }
    }

    /// A Team Workspace's connected computers that have no station: its Task runs in the cloud and only works on the
    /// computer, so it needs none there.
    private var teamComputerDevices: [PhoneTaskEnvironment] {
        guard scope.workspace.kind == "team", localMachines else { return [] }
        let stationIDs = Set(mergedStations.map(\.id))
        return devices.compactMap { device in
            guard device.string("status") == "connected", !device.bool("isStillfailStation"),
                  let id = device.string("device_id") else { return nil }
            let readiness = device.string("tasks_readiness")
            guard readiness == "device_needs_station" || readiness == "station_outdated" else { return nil }
            if let station = device.string("station_id") {
                if stationIDs.contains(station) { return nil }
                let access = device.string("access")
                if access == "off" || access == "read" { return nil }
            }
            return .init(id: Self.workDevicePrefix + id, name: device.string("name") ?? id, online: true, isDevice: true)
        }
    }

    var environments: [PhoneTaskEnvironment] {
        var list: [PhoneTaskEnvironment] = [
            .init(id: Self.salixID, name: String(localized: "Cloud computer"), online: true),
            .init(id: Self.sandboxID, name: String(localized: "Write code"), online: true),
        ]
        list.append(contentsOf: mergedStations)
        list.append(contentsOf: teamComputerDevices)
        if localMachines {
            for ws in stillfailStations {
                let subtitle: String?
                if ws.isWaiting { subtitle = String(localized: "Not connected yet") }
                else if !ws.connected { subtitle = String(localized: "Offline") }
                else if let choices = ws.stationChoices { subtitle = String(localized: "\(choices.count) stations") }
                else if let station = ws.station { subtitle = String(localized: "via \(station)") }
                else { subtitle = "Monoid" }
                list.append(.init(
                    id: Self.stillfailMachineKey(deviceId: ws.id),
                    name: ws.displayName,
                    subtitle: subtitle,
                    online: ws.isOnline,
                    isDevice: true
                ))
            }
        }
        return list
    }

    var selectedEnvironmentLabel: String {
        if let ws = chosenStillfail {
            if let st = chosenStillfailStation {
                return "\(ws.displayName) · \(st.name)"
            }
            return ws.displayName
        }
        return environments.first { $0.id == environmentID }?.name ?? String(localized: "Run in")
    }

    /// The Workspace's cloud Task models (preferring `cloudTaskModels` computed by core, falling back to `models` + `agents.task_model`).
    var cloudModels: [PhoneCloudModelOption] {
        if let shown = models.value.object, shown.array("cloudTaskModels") != nil {
            return shown.objects("cloudTaskModels").map { item in
                if let id = item.string("id") {
                    return PhoneCloudModelOption(
                        id: id,
                        name: item.string("name") ?? id,
                        vendor: item.string("vendor") ?? "",
                        explicit: false
                    )
                }
                return PhoneCloudModelOption(
                    id: Self.builtinModel,
                    name: String(localized: "Comma built-in"),
                    vendor: "comma",
                    explicit: item.bool("explicit")
                )
            }
        }
        let selection = models.taskSelection
        let preferred = selection.kind == "catalog" ? selection.model : nil
        let served = models.models.filter { !$0.serving.isEmpty && ($0.listed || $0.id == preferred) }.map {
            PhoneCloudModelOption(id: $0.id, name: $0.name, vendor: $0.vendor, explicit: false)
        }
        let hasAgents = models.value.object?.object("agents")?.object("task_model") != nil
        let builtin: [PhoneCloudModelOption] = hasAgents && selection.kind == "builtin"
            ? [.init(id: Self.builtinModel, name: String(localized: "Comma built-in"), vendor: "comma", explicit: false)]
            : []
        return builtin + served.filter { $0.id == preferred } + served.filter { $0.id != preferred }
    }
    var cloudModel: PhoneCloudModelOption? { cloudModels.first { $0.id == cloudModelID } ?? cloudModels.first }

    private var catalogModelNames: [String: String] {
        var map: [String: String] = [:]
        for model in models.models { map[model.id] = model.name }
        for model in cloudModels where !model.id.isEmpty { map[model.id] = model.name }
        return map
    }

    var stillfailRuntimeGroups: [PhoneStillfailRuntimeGroup] { chosenStillfail?.taskModels ?? [] }

    var stillfailRuns: [PhoneStillfailRun] {
        let names = catalogModelNames
        var list: [PhoneStillfailRun] = []
        for group in stillfailRuntimeGroups {
            if group.models.isEmpty {
                list.append(.init(provider: group.provider, model: nil, label: group.label))
            } else {
                for model in group.models {
                    list.append(.init(provider: group.provider, model: model, label: names[model] ?? model))
                }
            }
        }
        return list.isEmpty ? [.init(provider: nil, model: nil, label: String(localized: "Monoid default"))] : list
    }

    var chosenStillfailRun: PhoneStillfailRun? {
        stillfailRuns.first { $0.id == stillfailRunID } ?? stillfailRuns.first
    }

    func stillfailModelLabel(_ modelId: String) -> String {
        catalogModelNames[modelId] ?? modelId
    }

    var canStart: Bool {
        guard scope.current, environmentsLoaded, !starting, created == nil,
              !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if inStillfail {
            guard let ws = chosenStillfail else { return false }
            return ws.isOnline
        }
        guard models.loaded,
              environments.contains(where: { $0.id == environmentID && $0.online }) else { return false }
        if inCloud { return cloudModel != nil && (!onComputer || computerDevice != nil) }
        if inCoding { return repo != nil && run != nil }
        return run != nil
    }

    func followEnvironments() async {
        guard localMachines else {
            environmentsLoaded = true
            stillfailLoaded = true
            resolveEnvironmentIfNeeded()
            return
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { await self.followStations() }
            group.addTask { await self.followDevices() }
            group.addTask { await self.followStillfail() }
        }
    }

    private func followStations() async {
        for await update in scope.store.core.subscribe(["topic": "stations", "workspace": scope.workspace.id], read: { CoreJSON(value: $0) }) {
            guard scope.current, !Task.isCancelled else { return }
            switch update {
            case .value(let value):
                guard let json = value.object, json.string("workspace") == scope.workspace.id else { continue }
                enrolledStations = json.objects("stations")
                ownComputers = json.objects("ownComputers")
                environmentsLoaded = !json.bool("loading") || json.string("error") != nil
            case .failed: environmentsLoaded = true
            }
            resolveEnvironmentIfNeeded()
        }
    }

    private func followDevices() async {
        for await update in scope.store.core.subscribe(["topic": "devices", "prefer": scope.workspace.id], read: { CoreJSON(value: $0) }) {
            guard scope.current, !Task.isCancelled else { return }
            if case .value(let value) = update, let json = value.object {
                devices = json.objects("devices")
                resolveEnvironmentIfNeeded()
            }
        }
    }

    private func followStillfail() async {
        for await update in scope.store.core.subscribe(
            ["topic": "pluginStations", "workspace": scope.workspace.id, "plugin": "stillfail"],
            read: { CoreJSON(value: $0) }
        ) {
            guard scope.current, !Task.isCancelled else { return }
            switch update {
            case .value(let value):
                guard let json = value.object else { continue }
                if let raw = json.array("stations") {
                    stillfailStations = raw.compactMap { ($0 as? NSDictionary).flatMap(PhoneNewTaskStillfailWorkspace.init) }
                    stillfailLoaded = true
                } else if json.string("error") != nil {
                    stillfailLoaded = true
                }
            case .failed: stillfailLoaded = true
            }
            resolveEnvironmentIfNeeded()
        }
    }

    private func resolveEnvironmentIfNeeded() {
        guard environmentsLoaded, environmentID.isEmpty else { return }
        let firstReached = scope.workspace.kind == "team" ? Self.salixID : (mergedStations.first(where: \.online)?.id ?? Self.salixID)
        let saved = choiceStore.read(scope.workspace.id)
        let preferred = saved?.machine
        let resolved: String
        var autoPicked = false
        if let preferred, !preferred.isEmpty {
            if preferred == Self.salixID || preferred == Self.sandboxID {
                resolved = preferred
            } else if preferred == Self.retiredPlainSandboxID {
                resolved = Self.salixID
            } else if let target = Self.stillfailMachine(of: preferred) {
                guard localMachines else {
                    environmentID = Self.salixID
                    autoPickedStation = nil
                    return
                }
                guard stillfailLoaded else { return }
                if let ws = stillfailStations.first(where: { $0.id == target.deviceId }), ws.isOnline {
                    if let sid = target.stationId, ws.stationChoices?.contains(where: { $0.id == sid }) == true {
                        resolved = preferred
                    } else {
                        resolved = Self.stillfailMachineKey(deviceId: ws.id)
                    }
                } else {
                    resolved = firstReached
                    autoPicked = true
                }
            } else if mergedStations.contains(where: { $0.id == preferred && $0.online }) {
                resolved = preferred
                autoPicked = true
            } else {
                resolved = firstReached
                autoPicked = true
            }
        } else {
            resolved = firstReached
            autoPicked = true
        }
        environmentID = resolved
        autoPickedStation = (autoPicked && scope.workspace.kind != "team" && resolved != Self.salixID) ? resolved : nil
        if let saved,
           resolved == preferred ||
           (Self.stillfailMachine(of: resolved)?.deviceId != nil &&
            Self.stillfailMachine(of: resolved)?.deviceId == Self.stillfailMachine(of: preferred ?? "")?.deviceId) {
            restoreSelections(for: resolved, from: saved)
        }
    }

    private func restoreSelections(for machine: String, from saved: PhoneNewTaskChoice) {
        if machine == Self.salixID {
            cloudModelID = saved.cloudModel ?? ""
        } else if machine == Self.sandboxID {
            runID = saved.sandboxRun ?? ""
            if let savedRepo = saved.repo, !savedRepo.isEmpty {
                let parts = savedRepo.split(separator: "/", maxSplits: 1).map(String.init)
                if parts.count == 2 {
                    pickedRepo = PhoneCodingRepo(owner: parts[0], name: parts[1], base: nil)
                }
                repoID = savedRepo
                branch = saved.base ?? ""
            }
        } else if let target = Self.stillfailMachine(of: machine) {
            stillfailRunID = saved.stillfailRuns?[target.deviceId] ?? ""
        } else {
            runID = saved.stationRuns?[machine] ?? ""
        }
    }

    func selectEnvironment(_ next: String) {
        if next == environmentID {
            let probingOther = autoPickedStation != nil && autoPickedStation != next && exhaustedAutoStations.contains(next)
            autoPickedStation = nil
            exhaustedAutoStations.removeAll()
            if probingOther {
                profileGeneration += 1
                stationProfiles = []
                profilesStation = next
                profilesLoaded = true
                profilesError = nil
            }
            return
        }
        profileGeneration += 1
        autoPickedStation = nil
        exhaustedAutoStations.removeAll()
        environmentID = next
        let saved = choiceStore.update(scope.workspace.id) { $0.machine = next }
        restoreSelections(for: next, from: saved)
    }

    func selectCloudModel(_ id: String) {
        cloudModelID = id
        let machine = environmentID.isEmpty ? Self.salixID : environmentID
        choiceStore.update(scope.workspace.id) {
            $0.machine = machine
            $0.cloudModel = id
        }
    }

    func selectStillfailRun(_ id: String) {
        stillfailRunID = id
        guard let deviceId = chosenStillfailMachine?.deviceId else { return }
        choiceStore.update(scope.workspace.id) {
            $0.machine = environmentID
            var map = $0.stillfailRuns ?? [:]
            map[deviceId] = id
            $0.stillfailRuns = map
        }
    }

    func selectRun(_ id: String) {
        runID = id
        choiceStore.update(scope.workspace.id) {
            if inCoding {
                $0.machine = Self.sandboxID
                $0.sandboxRun = id
            } else if !environmentID.isEmpty {
                $0.machine = environmentID
                var map = $0.stationRuns ?? [:]
                map[environmentID] = id
                $0.stationRuns = map
            }
        }
    }

    func selectBranch(_ next: String) {
        branch = next
        choiceStore.update(scope.workspace.id) {
            $0.machine = Self.sandboxID
            if !repoID.isEmpty { $0.repo = repoID }
            $0.base = next.isEmpty ? nil : next
        }
    }

    private static func isRunnableStationProfile(_ profile: NSDictionary) -> Bool {
        guard let id = profile.string("id"), !profile.strings("runtimes").isEmpty else { return false }
        if id.hasPrefix("local-model-"), profile.strings("models").isEmpty, (profile.string("model") ?? "").isEmpty {
            return false
        }
        return true
    }

    func loadEnvironment() async {
        profileGeneration += 1
        let generation = profileGeneration
        stationProfiles = []; profilesStation = nil; profilesLoaded = false; profilesError = nil
        guard !inCloud, !inSandbox, !inStillfail, !environmentID.isEmpty else { return }
        let initialStation = environmentID
        var candidate = initialStation
        while true {
            do {
                let answer = try await scope.call("stations.profiles", ["station": candidate])
                guard generation == profileGeneration, environmentID == initialStation else { return }
                if candidate != initialStation, autoPickedStation != candidate { return }
                let fetched = answer.array?.compactMap { $0 as? NSDictionary } ?? []
                let hasRuns = fetched.contains(where: Self.isRunnableStationProfile)
                let stillAutoProbing = autoPickedStation == candidate && scope.workspace.kind != "team"
                if stillAutoProbing, !hasRuns {
                    exhaustedAutoStations.insert(candidate)
                    let saved = choiceStore.read(scope.workspace.id)
                    if let nextStation = mergedStations.first(where: { $0.online && $0.id != candidate && !exhaustedAutoStations.contains($0.id) }) {
                        autoPickedStation = nextStation.id
                        candidate = nextStation.id
                        if let saved {
                            restoreSelections(for: nextStation.id, from: saved)
                        } else {
                            runID = ""
                        }
                        continue
                    }
                    autoPickedStation = nil
                    environmentID = Self.salixID
                    if let saved {
                        restoreSelections(for: Self.salixID, from: saved)
                    } else {
                        cloudModelID = ""
                    }
                    stationProfiles = []
                    profilesStation = nil
                    profilesLoaded = false
                    profilesError = nil
                    return
                }
                environmentID = candidate
                stationProfiles = fetched
                profilesStation = candidate
                profilesLoaded = true
                return
            } catch is CancellationError {
                return
            } catch {
                guard scope.current, generation == profileGeneration, environmentID == initialStation else { return }
                if candidate != initialStation, autoPickedStation != candidate { return }
                environmentID = candidate
                profilesStation = candidate
                profilesError = error.localizedDescription
                profilesLoaded = true
                return
            }
        }
    }

    var repo: PhoneCodingRepo? {
        repos.first { $0.id == repoID } ?? (pickedRepo?.id == repoID ? pickedRepo : nil)
    }
    func selectRepository(_ repo: PhoneCodingRepo) {
        pickedRepo = repo
        if !repos.contains(where: { $0.id == repo.id }) { repos.append(repo) }
        repoID = repo.id
        choiceStore.update(scope.workspace.id) {
            $0.machine = Self.sandboxID
            $0.repo = repo.id
            $0.base = nil
        }
    }

    var runs: [PhoneCodingRun] {
        guard inSandbox else {
            guard profilesStation == environmentID else { return [] }
            return stationProfiles.flatMap { profile -> [PhoneCodingRun] in
                guard Self.isRunnableStationProfile(profile),
                      let id = profile.string("id"),
                      let runtime = profile.strings("runtimes").first else { return [] }
                let name = profile.string("name") ?? PhoneStationRuntimes.label(runtime)
                let models = profile.strings("models")
                if models.isEmpty { return [.init(runtime: runtime, profile: id, model: profile.string("model"), label: name)] }
                return models.map { .init(runtime: runtime, profile: id, model: $0, label: name + " · " + $0) }
            }
        }
        guard let shown = models.value.object, shown.array("sandboxTaskRuns") != nil else {
            return [.init(runtime: "codex", profile: nil, model: nil, label: "Codex"),
                    .init(runtime: "claude", profile: nil, model: nil, label: "Claude Code")]
        }
        return shown.objects("sandboxTaskRuns").compactMap { run in
            guard let runtime = run.string("runtime") else { return nil }
            let account = run.string("accountName")
            let label = account.map { $0 + " · " + (run.string("modelName") ?? String(localized: "Default")) }
                ?? PhoneStationRuntimes.label(runtime)
            return .init(runtime: runtime, profile: run.string("accountId"), model: run.string("model"), label: label)
        }
    }
    var run: PhoneCodingRun? { runs.first { $0.id == runID } ?? runs.first }

    func loadRepos(more: Bool = false) async {
        guard !loading, scope.current, inCoding else { return }
        loading = true; defer { loading = false }
        let page = more ? repoPage + 1 : 1
        do {
            let result = try await scope.call("coding.repos", ["workspaceId": scope.workspace.id, "page": page], workspaceParameter: false)
            let next = result.array?.compactMap { ($0 as? NSDictionary).flatMap(PhoneCodingRepo.init) } ?? []
            var seen = Set<String>()
            repos = ((more ? repos : []) + next).filter { seen.insert($0.id).inserted }
            repoPage = page; moreRepos = page < 100 && next.count == 100; reposLoaded = true; scope.error = nil
        } catch is CancellationError { }
        catch { if scope.current { scope.error = error.localizedDescription } }
    }

    func loadBranches(more: Bool = false) async {
        branchGeneration += 1
        let generation = branchGeneration
        guard let repo else { branches = []; branch = ""; moreBranches = false; return }
        let savedBase = (!more && choiceStore.read(scope.workspace.id)?.repo == repo.id)
            ? choiceStore.read(scope.workspace.id)?.base : nil
        if !more { branches = []; branch = savedBase ?? ""; moreBranches = false }
        let page = more ? branchPage + 1 : 1
        do {
            let result = try await scope.call("coding.branches", ["workspaceId": scope.workspace.id, "owner": repo.owner, "name": repo.name, "page": page], workspaceParameter: false)
            guard generation == branchGeneration else { return }
            let next = result.array?.compactMap { $0 as? String } ?? []
            var seen = Set<String>()
            branches = ((more ? branches : []) + next).filter { seen.insert($0).inserted }
            if !branch.isEmpty, !branches.contains(branch), branch != repo.base { branch = "" }
            branchPage = page; moreBranches = page < 100 && next.count == 100
        } catch is CancellationError { }
        catch { if scope.current, generation == branchGeneration { scope.error = error.localizedDescription } }
    }

    func start() async -> String? {
        guard scope.current else { return nil }
        if let created { return created }
        guard canStart else { return nil }
        starting = true; scope.error = nil
        defer { starting = false }
        let method: String
        var params: [String: Any] = ["key": key, "text": text.trimmingCharacters(in: .whitespacesAndNewlines)]
        if inCloud, let model = cloudModel {
            method = "chat.startTask"
            params["workspaceId"] = scope.workspace.id
            if model.id == Self.builtinModel {
                if model.explicit { params["model"] = NSNull() }
            } else {
                params["model"] = ["id": model.id, "name": model.name]
            }
            if let device = computerDevice { params["computer"] = ["deviceId": device] }
        } else if inStillfail, let ws = chosenStillfail {
            method = "chat.startTask"
            params["workspaceId"] = scope.workspace.id
            var stillfail: [String: Any] = ["deviceId": ws.id]
            if let station = chosenStillfailStation { stillfail["station"] = station.id }
            if let chosenRun = chosenStillfailRun, let provider = chosenRun.provider {
                stillfail["provider"] = provider
                if let model = chosenRun.model { stillfail["model"] = model }
            }
            params["stillfail"] = stillfail
        } else if inSandbox, let run {
            method = "coding.start"
            params["workspaceId"] = scope.workspace.id
            var runtime: [String: Any] = ["provider": run.runtime]
            if let model = run.model { runtime["model"] = model }
            params["model"] = runtime
            if inCoding, let repo {
                var value = ["owner": repo.owner, "name": repo.name]
                if !branch.isEmpty { value["baseRef"] = branch }
                params["repo"] = value
            }
            if let account = run.profile { params["accountId"] = account }
        } else if let run, let profile = run.profile {
            method = "stations.newTask"
            params["workspace"] = scope.workspace.id
            params["station"] = environmentID; params["profile"] = profile; params["runtime"] = run.runtime
            if let model = run.model { params["model"] = model }
        } else { return nil }
        do {
            let answer = try await scope.call(method, params, workspaceParameter: false)
            created = answer.object?.string(method == "coding.start" ? "taskId" : "conversationId")
            return created
        } catch is CancellationError { return nil }
        catch {
            if scope.current {
                if (error as? CoreError)?.code == "refused" { key = UUID().uuidString }
                scope.error = error.localizedDescription
            }
            return nil
        }
    }

}

@MainActor @Observable final class PhoneCodingModel {
    let scope: WorkspaceSettingsScope
    let task: String
    private(set) var session = CoreJSON(value: nil)
    private(set) var changes = CoreJSON(value: nil)
    private(set) var history = CoreJSON(value: nil)
    private(set) var historyItems: [CoreJSON] = []
    private(set) var loaded = false
    private(set) var loading = false
    private(set) var branchCommits: [CoreJSON] = []
    private(set) var hasUncommitted = false
    var selection = ""
    var prTitle = ""
    var prBody = ""
    var prDraft = true
    private(set) var reviewedPR = CoreJSON(value: nil)

    init(store: CommaStore, workspace: Workspace, task: String) {
        scope = WorkspaceSettingsScope(store: store, workspace: workspace); self.task = task
    }
    var params: [String: Any] { ["workspaceId": scope.workspace.id, "taskId": task] }
    var pr: NSDictionary? { reviewedPR.object }
    var files: [NSDictionary] { changes.object?.objects("files") ?? [] }
    var commits: [NSDictionary] { branchCommits.compactMap(\.object) }

    func load() async {
        guard !loading else { return }
        loading = true; defer { loading = false }
        do {
            session = try await scope.call("coding.session", params, workspaceParameter: false)
            await loadChanges()
            loaded = true
        } catch is CancellationError { }
        catch { if scope.current { loaded = true; scope.error = error.localizedDescription } }
    }

    func loadChanges() async {
        var params = params
        if selection == "uncommitted" { params["uncommitted"] = true }
        else if !selection.isEmpty { params["commit"] = selection }
        do {
            let answer = try await scope.call("coding.changes", params, workspaceParameter: false)
            changes = answer
            if selection.isEmpty {
                branchCommits = answer.object?.objects("commits").map { CoreJSON(value: $0) } ?? []
                hasUncommitted = answer.object?.bool("uncommitted") == true
                reviewedPR = CoreJSON(value: answer.object?.object("pullRequest"))
                prTitle = pr?.text("title") ?? ""; prBody = pr?.text("body") ?? ""
            }
            scope.error = nil
        } catch is CancellationError { }
        catch { if scope.current { scope.error = error.localizedDescription } }
    }

    func loadHistory(more: Bool = false) async {
        var params = params
        if more, let start = history.object?.int("start"), start > 0 { params["before"] = start }
        do {
            let answer = try await scope.call("coding.history", params, workspaceParameter: false)
            let next = answer.object?.objects("items").map { CoreJSON(value: $0) } ?? []
            historyItems = more ? historyItems + next : next; history = answer
        } catch is CancellationError { }
        catch { if scope.current { scope.error = error.localizedDescription } }
    }

    func savePR() async -> Bool {
        var params = params
        params["title"] = prTitle; params["body"] = prBody
        if pr == nil || pr?.bool("newCommits") == true { params["draft"] = prDraft }
        let method = pr == nil || pr?.bool("newCommits") == true ? "coding.pullRequest" : "coding.updatePullRequest"
        guard await scope.perform(method, params, workspaceParameter: false) != nil else { return false }
        selection = ""; await loadChanges(); return true
    }

    func readyPR() async {
        var params = params; params["ready"] = true
        if await scope.perform("coding.updatePullRequest", params, workspaceParameter: false) != nil { selection = ""; await loadChanges() }
    }

    /// The confirmation holds the exact PR and head the person reviewed. Refreshes cannot advance it.
    func merge(number: Int, head: String) async {
        var params = params; params["number"] = number; params["headSha"] = head
        if await scope.perform("coding.mergePullRequest", params, workspaceParameter: false) != nil { selection = ""; await loadChanges() }
    }

    func terminal() async -> URL? {
        let answer = await scope.perform("coding.terminal", params, workspaceParameter: false)
        guard let text = answer?.object?.string("url"), let url = URL(string: text), url.scheme == "https" else { return nil }
        return url
    }
}
