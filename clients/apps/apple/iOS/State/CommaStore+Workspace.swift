import CommaCore
import Foundation

/// The Workspace and its Router chat: the core resolves them (`chat.resolveWorkspaceChat`), the task list follows the
/// Workspace in focus (`tasks.focus`).
extension CommaStore {
    private struct CachedWorkspaceChat: Codable, Equatable {
        let workspaceID: String
        let groupID: String
        let conversationID: String
        let workspaceName: String
    }

    /// How many times a Workspace still being made is asked about again before the app says it could not.
    private static let maxResolutions = 30

    private var workspacePreferenceKey: String? {
        session.map { "comma.selected-workspace." + configuration.baseURL.absoluteString + "." + $0.user.id }
    }

    private var cachedWorkspaceChatKey: String? {
        session.map { "comma.cached-workspace-chat." + configuration.baseURL.absoluteString + "." + $0.user.id }
    }

    func rememberWorkspace(_ workspace: Workspace) {
        if let key = workspacePreferenceKey { workspacePreferences.set(workspace.id, forKey: key) }
    }

    private func rememberWorkspaceChat(_ workspace: Workspace, chat: String) {
        guard let key = cachedWorkspaceChatKey else { return }
        let entry = CachedWorkspaceChat(
            workspaceID: workspace.id,
            groupID: workspace.groupID,
            conversationID: chat,
            workspaceName: workspace.name
        )
        if let data = try? JSONEncoder().encode(entry) {
            workspacePreferences.set(data, forKey: key)
        }
    }

    private func loadCachedWorkspaceChat() -> CachedWorkspaceChat? {
        guard let key = cachedWorkspaceChatKey,
              let data = workspacePreferences.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(CachedWorkspaceChat.self, from: data)
    }

    private func clearCachedWorkspaceChat(matching workspaceID: String? = nil) {
        guard let key = cachedWorkspaceChatKey else { return }
        if let workspaceID, let cached = loadCachedWorkspaceChat(), cached.workspaceID != workspaceID { return }
        workspacePreferences.removeObject(forKey: key)
    }

    /// Finds the account's Workspace and its Router chat once signed in: the one chosen last on this phone, else the
    /// default one, which the server makes when there is none.
    func connect(_ shown: CommaSession) {
        let current = boundary
        resolving?.cancel()
        followProfile()
        let preferred = workspacePreferenceKey.flatMap { workspacePreferences.string(forKey: $0) }
        if workspace == nil, router.pane == nil,
           let cached = loadCachedWorkspaceChat(),
           preferred == nil || preferred == cached.workspaceID {
            let cachedWorkspace = Workspace(id: cached.workspaceID, groupID: cached.groupID, name: cached.workspaceName)
            let pane = ConversationPane(kind: .router, workspace: cachedWorkspace, conversationID: cached.conversationID, store: self)
            router.install(pane)
            pane.open()
        }
        resolving = Task { [weak self] in
            guard let self else { return }
            defer { if self.boundary == current, !Task.isCancelled { self.resolving = nil } }
            await self.resolve(preferred: preferred, boundary: current)
        }
    }

    func chooseWorkspace(_ value: Workspace) async {
        let current = boundary
        if value.id == workspace?.id {
            guard let inFlight = resolving else { return }
            inFlight.cancel()
            let task = Task { [weak self] in
                guard let self else { return }
                defer { if self.boundary == current, !Task.isCancelled { self.resolving = nil } }
                _ = await self.selectCoreWorkspace(value.id, boundary: current, allowOfflineError: false)
            }
            resolving = task
            await task.value
            return
        }
        resolving?.cancel()
        let task = Task { [weak self] in
            guard let self else { return }
            defer { if self.boundary == current, !Task.isCancelled { self.resolving = nil } }
            await self.resolve(preferred: value.id, boundary: current)
        }
        resolving = task
        await task.value
    }

    private func resolve(preferred initial: String?, boundary current: Int) async {
        var preferred = initial
        var wait: Int?
        loading = workspace == nil
        defer { if boundary == current { loading = false } }
        for _ in 0..<Self.maxResolutions {
            var params: [String: Any] = [:]
            if let preferred { params["workspaceId"] = preferred }
            if let wait { params["afterProvisioning"] = wait }
            let answer: NSDictionary
            do {
                answer = try await core.object("chat.resolveWorkspaceChat", params)
            } catch {
                guard boundary == current, !Task.isCancelled else { return }
                if workspace == nil { productFailed = true; tasksLoaded = true; taskListFailed = true }
                present(error, boundary: current)
                return
            }
            guard boundary == current, !Task.isCancelled else { return }
            switch answer.string("status") {
            case "ready":
                guard let id = answer.string("workspaceId"), let group = answer.string("groupId"),
                      let chat = answer.string("conversationId") else { return }
                if workspace?.id != id {
                    let selected = await selectCoreWorkspace(id, boundary: current, allowOfflineError: workspace == nil)
                    guard boundary == current, !Task.isCancelled else { return }
                    guard selected else {
                        if workspace == nil {
                            if let rejected = preferred {
                                clearCachedWorkspaceChat(matching: rejected)
                                preferred = nil
                                continue
                            }
                            clearCachedWorkspaceChat(matching: id)
                            productFailed = true; tasksLoaded = true; taskListFailed = true
                        }
                        return
                    }
                }
                let matched = workspaces.first { $0.id == id }
                install(
                    Workspace(
                        id: id,
                        groupID: group,
                        name: matched?.name ?? "",
                        kind: matched?.kind,
                        orgID: matched?.orgID,
                        orgName: matched?.orgName,
                        cftConnected: matched?.cftConnected
                    ),
                    chat: chat
                )
                productFailed = false
                return
            case "provisioning":
                let seconds = max(1, answer.int("retryAfterSeconds") ?? 2)
                wait = seconds
            case "hidden":
                // The Workspace chosen last is no longer this account's: the default one, then.
                if let hiddenID = preferred {
                    clearCachedWorkspaceChat(matching: hiddenID)
                    preferred = nil
                    continue
                }
                clearCachedWorkspaceChat()
                if workspace == nil {
                    router.pane?.close()
                    router.reset()
                }
                productFailed = true; tasksLoaded = true; taskListFailed = true
                return
            default:
                // The core's session lifecycle hears the same refusal and ends the session.
                return
            }
        }
        productFailed = workspace == nil
    }

    /// Shows `value` and its Router chat `chat`; a Task of the Workspace before closes.
    private func install(_ value: Workspace, chat: String) {
        let reuseRouterPane = router.pane?.workspace.id == value.id
            && router.pane?.workspace.groupID == value.groupID
            && router.pane?.conversationID == chat
            && router.pane?.closed == false
        if reuseRouterPane {
            router.pane?.updateWorkspace(value)
        }
        if workspace?.id != value.id || router.pane?.conversationID != chat {
            if !reuseRouterPane {
                closeTask()
                router.pane?.close()
                let pane = ConversationPane(kind: .router, workspace: value, conversationID: chat, store: self)
                router.install(pane)
                pane.open()
            }
            routines.reset()
            skills.reset()
            mentionModels.reset()
            taskActivity = nil
            activityRequest += 1
            liveStatuses = nil
            liveStatusesRequest += 1
        }
        // Initial Workspace restoration must not discard a public link already opened after sign-in.
        let preservesIncomingShare: Bool
        if case .shared = miniAppPresentation { preservesIncomingShare = workspace == nil }
        else { preservesIncomingShare = false }
        let changed = workspace?.id != value.id
        workspace = value
        rememberWorkspace(value)
        rememberWorkspaceChat(value, chat: chat)
        if changed {
            closeMiniApps()
            if !preservesIncomingShare { miniAppPresentation = nil }
            tasks = []; tasksLoaded = false; taskListFailed = false; hasMoreTasks = false
            pinnedTaskIDs = []; taskBoardOrder = []
            lastTaskList = nil
            followTasks(value)
            followPins(value)
            followTaskOrder(value)
            onWorkspaceChanged?(value)
        }
        publishShareSnapshot()
    }

    /// Requests Core to switch its active Workspace to `id` and waits until Core publishes `activeWorkspaceId == id`
    /// on the `workspaces` topic before native state and downstream subscribers advance.
    private func selectCoreWorkspace(_ id: String, boundary current: Int, allowOfflineError: Bool) async -> Bool {
        do {
            _ = try await core.call("workspace.select", ["workspace": id])
        } catch {
            guard boundary == current, !Task.isCancelled else { return false }
            // Refresh the Core workspace directory once in case a newly provisioned workspace was not cached yet.
            _ = try? await core.call("workspace.refresh", [:])
            guard boundary == current, !Task.isCancelled else { return false }
            do {
                _ = try await core.call("workspace.select", ["workspace": id])
            } catch {
                guard boundary == current, !Task.isCancelled else { return false }
                if workspace != nil { present(error, boundary: current) }
                return false
            }
        }
        guard boundary == current, !Task.isCancelled else { return false }
        for await update in core.subscribe(["topic": "workspaces"], read: { CoreJSON(value: $0) }) {
            guard boundary == current, !Task.isCancelled else { return false }
            guard case .value(let value) = update, let object = value.object else { continue }
            switch object.string("status") {
            case "ready":
                if object.string("activeWorkspaceId") == id { return true }
                let listed = object.objects("workspaces")
                if !listed.contains(where: { $0.string("id") == id }) { return false }
            case "error":
                // Only during initial/background bootstrap (no workspace installed yet) may an offline directory
                // error fall through after `workspace.select` succeeded synchronously; interactive switches fail closed.
                return allowOfflineError
            default:
                continue
            }
        }
        return false
    }

    /// Opens the Router chat again when it was closed (a sign-in, a Workspace chosen).
    func openRouter() async {
        guard let pane = router.pane else { return }
        if pane.closed { pane.open() }
    }

    /// Reads the task list and the open conversations again, as a pull to refresh asks.
    func refresh() async {
        guard session != nil else { return }
        guard workspace != nil else {
            if let session { connect(session) }
            return
        }
        await refreshTaskList()
        await refreshLiveStatuses()
        for pane in panes { pane.refresh() }
        await loadProfile()
    }

    // MARK: Profile

    /// Follows the account's profile (the core's `profile` topic): the name and the avatar's revision.
    func followProfile() {
        profileWatch?.cancel()
        let current = boundary
        let updates = core.subscribe(["topic": "profile"]) { value -> (UserProfile?, read: Bool) in
            let json = value as? NSDictionary
            return (CoreJSON(value: json?.object("profile")).decode(UserProfile.self), json?.string("status") != "loading")
        }
        profileWatch = Task { [weak self] in
            for await value in updates {
                guard let self, self.boundary == current, case .value(let next) = value else { continue }
                if self.profileRead != next.read { self.profileRead = next.read }
                await self.install(profile: next.0, boundary: current)
            }
        }
    }

    /// Reads the profile again, as a pull to refresh asks.
    func loadProfile() async { _ = try? await core.call("profile.refresh") }
    func reloadProfile() async { await loadProfile() }

    func updateProfile(name: String) async throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= UserProfile.maxNameLength else {
            throw CoreError(code: "invalid_params", message: String(localized: "Enter a name of at most \(UserProfile.maxNameLength) characters."))
        }
        // The core's `profile` shows the name at once, and the saved one again if the server refuses it.
        _ = try await core.call("profile.update", ["name": trimmed])
    }

    /// The core shows the new photo everywhere at once while it uploads (`files.read` answers its bytes), and the
    /// saved one again if the upload fails.
    func uploadAvatar(_ data: Data, contentType: String) async throws {
        let name = UserProfile.avatarFilename(contentType) ?? "avatar.jpg"
        _ = try await core.call("profile.uploadAvatar", ["bytes": CoreBytes.json(data), "type": contentType, "name": name])
    }

    /// The core takes the photo down at once while the server removes it, and puts it back if that fails.
    func removeAvatar() async throws {
        _ = try await core.call("profile.removeAvatar")
    }

    private func install(profile value: UserProfile?, boundary current: Int) async {
        let changedAvatar = value?.avatarID != profile?.avatarID
        profile = value
        guard changedAvatar else { return }
        guard let id = value?.avatarID else { avatarData = nil; return }
        guard let answer = try? await core.object("files.read", ["source": "avatar", "revision": id]),
              let data = CoreBytes.read(answer["bytes"]), boundary == current, profile?.avatarID == id else { return }
        avatarData = data
    }
}
