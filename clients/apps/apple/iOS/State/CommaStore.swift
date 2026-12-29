import CommaCore
import Foundation
import Observation
import UIKit

enum InboxDeepLink: Equatable, Sendable {
    case taskRequest(id: String)
    case collaborationInvite(id: String)
}

/**
 * The phone's account, Workspace and task list, as the client core shows them. The core runs the session, the
 * Workspace's chat, the task list and the account's settings; the store reads their topics into what the screens draw
 * and passes on what the person does as the core's calls. Each open conversation is a `ConversationPane` (the
 * core's `chatView`): the Router chat stays open while a Task opens and closes beside it.
 */
@MainActor @Observable
final class CommaStore {
    /// The core said what the session is: the shell or the login can show.
    var initialized = false { didSet { signalReadiness() } }

    /// True once cold start has enough to leave `LaunchLoading` without flashing a second chat loader:
    /// signed out, workspace resolution failed, another destination (Task/Inbox/Mini App) is opening, or the
    /// Router chat pane has finished its initial load or already has messages to show.
    var isLaunchChatReady: Bool {
        guard initialized else { return false }
        guard session != nil else { return true }
        if productFailed || task != nil || miniAppPresentation != nil || pendingInboxRoute != nil {
            return true
        }
        guard let pane = router.pane else { return false }
        return !pane.loading || !pane.messages.isEmpty
    }
    /// The signed-in session, or the kept account's while the core checks it (shown offline too).
    var session: CommaSession?
    /// The sign-in under way, as the core keeps it (any screen continues it).
    var signIn: SignInAttempt?
    /// The other accounts signed in on this iPhone, set aside: switching to one needs no sign-in.
    var otherAccounts: [CommaUser] = []
    /// Why the core cannot tell what the session is (it could not read this iPhone's credential store, or reach the
    /// server): the login says so and offers to try again.
    var sessionProblem: SignInProblem?
    /// Seconds the server asked to wait before another code, counted down from when they were said.
    var resendAt: Date?
    var workspaces: [Workspace] = []
    var workspace: Workspace?
    /// One foreground Mini App runtime or shared-link page.
    var miniAppPresentation: MiniAppPresentation?
    var miniAppSessions: [String: MiniAppSession] = [:]
    @ObservationIgnored var miniAppMemoryObserver: NSObjectProtocol?
    var miniAppTarget: MiniAppTarget? {
        get { if case .run(let target) = miniAppPresentation { target } else { nil } }
        set { miniAppPresentation = newValue.map(MiniAppPresentation.run) }
    }
    var tasks: [TaskSummary] = []
    /// Tasks pinned in the Group, as the core's task list says.
    var pinnedTaskIDs: Set<String> = []
    /// The Group's Tasks in the order every client lists them (the core's `taskOrder` sections, one after another):
    /// the statuses in their order, each one's cards as the board has them.
    var taskBoardOrder: [String] = []
    /// The member's editable profile and avatar bytes.
    var profile: UserProfile?
    /// The profile was read (or could not be): the email may stand in for a missing name.
    var profileRead = false
    var avatarData: Data?
    /// The workspace's Routines briefing, shared by every Routines surface.
    let routines = RoutinesModel()
    /// The workspace's skills, which the composer's / menu lists and sends tag.
    let skills = SkillsModel()
    /// The workspace's models, which the router chat's @ menu offers to start a Task with.
    let mentionModels = MentionModelsModel()
    /// The router chat ("Comma"), its visibility and unread replies.
    let router: RouterChatModel
    /// Pending notification tap into Inbox (an incoming task request or collaboration invitation).
    private(set) var pendingInboxRoute: (id: Int, target: InboxDeepLink)?
    /// The notice over the app; iPhone and iPad draw it (`ToastStage`).
    let toasts = ToastCenter()
    /// The Task shown in the bottom sheet. Opening another Task replaces it; the router chat is untouched.
    private(set) var task: ConversationPane?
    /// A Task shown over a voice call. It is the open Task's own pane when both show the same Task, so they share one
    /// conversation and one draft; the store suspends, resumes and clears it with the others.
    private(set) var callTask: ConversationPane?
    /// Advances on every request to show a Task, including the one already open, so the sheet expands.
    private(set) var taskRevealRequest = 0
    var loading = false
    var loadingMore = false
    var hasMoreTasks = false
    /// The Workspace's task list has been read (or the read failed). Until then an empty `tasks` means not read yet.
    var tasksLoaded = false
    /// The task list could not be read and the device kept none.
    var taskListFailed = false
    /// No Workspace could be found or made, so there is neither a router chat nor a task list to wait for.
    var productFailed = false
    var error: String?
    /// Push enrollment is optional and independent of chat, so its failure is reported in Settings.
    private(set) var pushRegistrationError: String?
    var taskNotifications: TaskNotificationController?
    var automaticallyFollowTasks = UserDefaults.standard.object(forKey: "comma.auto-follow-phone-tasks") as? Bool ?? true {
        didSet {
            UserDefaults.standard.set(automaticallyFollowTasks, forKey: "comma.auto-follow-phone-tasks")
            onAutomaticFollowingChanged?(automaticallyFollowTasks)
        }
    }
    /// The Tasks the Live Activity follows, as the core last read them.
    var taskActivity: [TaskActivityTask]?
    /// The generalized Live Status items, as the core last read them.
    var liveStatuses: [LiveStatusItem]?

    @ObservationIgnored let configuration: AppConfiguration
    /// The client core: the process's (`CoreRuntime`), or a test's.
    @ObservationIgnored let core: any CoreAPI
    /// This phone's own answers to location requests, while the app is open.
    @ObservationIgnored let locationAnswers: AgentLocationAnswers
    /// Settings › Share location: this phone's position with each message, while the person shares it.
    let locationSharing: LocationSharing
    /// Where the core keeps the bearer, whose account shows while the core checks it.
    @ObservationIgnored let custody: SessionCustody
    /// The file a core download names (`download` topic's `path`) in its download directory; nil for one outside it.
    @ObservationIgnored let downloadedFile: @Sendable (String) -> URL?
    /// Where picked files wait to upload from disk (`chatView.attachLocalFiles`); nil when the host sends none.
    @ObservationIgnored let localFiles: HostLocalFiles?
    /// Account-isolated persistent JPEG disk cache for extracted video covers; nil in lightweight unit tests.
    @ObservationIgnored let videoCovers: VideoCoverCache?
    /// Monotonic generation stamped onto `VideoCoverCache.retainAccounts(_:generation:)` so out-of-order tasks cannot regress.
    @ObservationIgnored var videoCoverRetainGeneration = 0
    @ObservationIgnored let apple: AppleSignInSheet
    @ObservationIgnored let workspacePreferences: UserDefaults
    /// Where the share extension reads what the app shows (`publishShareSnapshot`).
    @ObservationIgnored var shareSnapshots = ShareExtensionStore.appGroup()
    /// Advances with each change of the account shown, so work for the one before writes nothing.
    @ObservationIgnored var boundary = 0
    @ObservationIgnored var lifecycle: SessionSnapshot?
    @ObservationIgnored var resolving: Task<Void, Never>? { didSet { signalReadiness() } }
    @ObservationIgnored private var readinessWaiters: [UUID: AsyncStream<Void>.Continuation] = [:]
    @ObservationIgnored var taskList: Task<Void, Never>?
    @ObservationIgnored var pinWatch: Task<Void, Never>?
    @ObservationIgnored var orderWatch: Task<Void, Never>?
    /// The task list as the core last said it, which a Workspace shown later reads.
    @ObservationIgnored var lastTaskList: TaskList?
    /// The account and session whose Workspace was looked for.
    @ObservationIgnored var connected: String?
    @ObservationIgnored var profileWatch: Task<Void, Never>?
    @ObservationIgnored var activityRequest = 0
    @ObservationIgnored var liveStatusesRequest = 0
    @ObservationIgnored var onActivitySnapshot: (([TaskActivityTask], Workspace) -> Void)?
    @ObservationIgnored var onActivityFailure: ((String) -> Void)?
    @ObservationIgnored var onLiveStatusesSnapshot: (([LiveStatusItem], Workspace) -> Void)?
    @ObservationIgnored var onLiveStatusesFailure: ((String) -> Void)?
    @ObservationIgnored var onAuthBoundaryChanged: (() -> Void)?
    @ObservationIgnored var onSessionChanged: ((CommaSession?) -> Void)?
    @ObservationIgnored var onWorkspaceChanged: ((Workspace) -> Void)?
    @ObservationIgnored var validateSession: ((CommaSession) async throws -> Bool)?
    @ObservationIgnored var onAutomaticFollowingChanged: ((Bool) -> Void)?
    /// The member accepted a Task's result: Mark as done, or ending the Task as Done.
    @ObservationIgnored var onWorkAccepted: (() -> Void)?
    /// Runs before sign-out revokes the session, while it can still authorize cleanup requests.
    @ObservationIgnored var beforeLogout: (() async -> Void)?
    /// Runs before switching to another backend, while the current backend's session can still retire its push tokens.
    @ObservationIgnored var beforeBackendSwitch: (() async -> Void)?
    @ObservationIgnored private var started = false
    /// The app is in the foreground: a conversation opened now follows its stream (a background launch opens none).
    @ObservationIgnored private(set) var foreground = true
    /// Incremented on each `suspend()` so an in-flight `resume()` does not run session recovery after backgrounding.
    @ObservationIgnored private var foregroundEpoch = 0
    /// `resume()` arrived while `!initialized`; if the first snapshot is `indeterminate`, recover once.
    @ObservationIgnored var needsForegroundRecovery = false
    /// Deduplicates automatic `session.recover` to at most once per foreground entry.
    @ObservationIgnored var foregroundRecoveryAttempted = false
    /// Pending cold-start foreground recovery task; cancelled on `suspend()`.
    @ObservationIgnored var foregroundRecoveryTask: Task<Void, Never>?

    init(configuration: AppConfiguration, core: any CoreAPI, custody: SessionCustody, apple: AppleSignInSheet,
         workspacePreferences: UserDefaults = .standard,
         downloadedFile: @escaping @Sendable (String) -> URL? = { _ in nil }, localFiles: HostLocalFiles? = nil,
         videoCovers: VideoCoverCache? = nil) {
        self.configuration = configuration
        self.core = core
        let sharing = LocationSharing(core: core)
        let answers = AgentLocationAnswers(core: core, shared: { [weak sharing] in sharing?.enabled == true })
        sharing.onChange = { [weak answers] in answers?.sharingChanged() }
        locationSharing = sharing
        locationAnswers = answers
        self.custody = custody
        self.downloadedFile = downloadedFile
        self.localFiles = localFiles
        self.videoCovers = videoCovers
        self.apple = apple
        self.workspacePreferences = workspacePreferences
        router = RouterChatModel(preferences: workspacePreferences)
    }

    convenience init(configuration: AppConfiguration, runtime: CoreRuntime, workspacePreferences: UserDefaults = .standard) {
        let host = runtime.host
        let downloads = host.downloads
        self.init(configuration: configuration, core: runtime.core, custody: runtime.custody, apple: runtime.apple,
                  workspacePreferences: workspacePreferences, downloadedFile: { downloads.file($0) },
                  localFiles: host.localFiles, videoCovers: runtime.videoCovers)
    }

    /// The session boundary a pane operation captures; sign-in, sign-out and account changes advance it.
    var boundaryToken: Int { boundary }
    func isCurrent(_ value: Int) -> Bool { boundary == value }

    /// The member's name as the profile, else the session, has it; nil while neither has one.
    var memberName: String? {
        [profile?.name, session?.user.name]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { !$0.isEmpty }
    }

    /// The member's email as the profile, else the session, has it.
    var memberEmail: String { profile?.email ?? session?.user.email ?? "" }

    /// The language the core words chat messages in, matching this app's active localization.
    static func coreLocale(for identifier: String? = Bundle.main.preferredLocalizations.first ?? Locale.preferredLanguages.first) -> String {
        guard let identifier else { return "en" }
        return Locale(identifier: identifier).language.languageCode?.identifier == "zh" ? "zh-CN" : "en"
    }

    /// Starts following the core's session. Safe to call again.
    func start() async {
        guard !started else { return }
        started = true
        _ = try? await core.call("chat.locale", ["locale": Self.coreLocale()])
        let updates = core.subscribe(["topic": "session"], read: SessionSnapshot.init)
        Task { [weak self] in
            for await value in updates {
                guard let self, case .value(let snapshot) = value else { continue }
                self.observe(snapshot)
            }
        }
        // While the app shows the connection's recovery, the core finds the session out again by itself.
        let recovery = core.subscribe(["topic": "sessionRecovery"]) { _ in 0 }
        Task { for await _ in recovery {} }
    }

    private func signalReadiness() {
        for waiter in readinessWaiters.values { waiter.yield(()) }
    }

    /// One timeout per shortcut. A new Workspace selection can replace the task we were waiting for.
    func waitUntilReady(timeout: Duration) async -> Bool {
        func ready() -> Bool { initialized && (session == nil || resolving == nil) }
        if ready() { return true }
        let id = UUID()
        let (changes, waiter) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        readinessWaiters[id] = waiter
        let timer = Task {
            try? await Task.sleep(for: timeout)
            waiter.finish()
        }
        defer {
            timer.cancel()
            readinessWaiters.removeValue(forKey: id)
        }
        for await _ in changes where ready() { return true }
        return false
    }

    // MARK: Conversations

    /// Opens a Task in its own pane. The router chat keeps its transcript and draft.
    /// `group`: the Group of a Collaborative Task another person hosts, which the member reads through that Task's
    /// own routes (the core picks them by its Group); nil for a Task of the member's own Group.
    func openTask(id: String, group: String? = nil) async {
        guard let own = workspace else { return }
        let resolvedGroup = group.flatMap { $0.isEmpty ? nil : $0 }
            ?? taskSummary(id: id).flatMap { $0.groupID.isEmpty ? nil : $0.groupID }
        let workspace = resolvedGroup.map { Workspace(id: own.id, groupID: $0, name: own.name, status: own.status) } ?? own
        router.setObscured("task", true)
        taskRevealRequest += 1
        if task?.taskID == id, task?.workspace.groupID == workspace.groupID, task?.closed == false { return }
        if task !== callTask { task?.close() }
        // The core keeps one view of a conversation per Group and Task, whichever Workspace shows it: the call's pane
        // of this Task is the one the app shows too, never a second view that closing either would take from both.
        if let shared = callTask, shared.taskID == id, shared.workspace.groupID == workspace.groupID, !shared.closed {
            task = shared
            return
        }
        let pane = ConversationPane(kind: .task(id), workspace: workspace, conversationID: id, store: self)
        task = pane
        pane.open()
    }

    /// Latest known state of a Task: its task-list entry.
    func taskSummary(id: String) -> TaskSummary? { tasks.first { $0.id == id } }

    /// True for a Task hosted in the active Workspace (either in its home Group or an isolated Collaborative Task Group).
    func isOwnTask(_ pane: ConversationPane) -> Bool {
        guard let own = workspace else { return false }
        if pane.workspace.groupID == own.groupID { return true }
        guard let id = pane.taskID else { return false }
        if let summary = taskSummary(id: id) {
            return summary.workspaceID == own.id && summary.groupID == pane.workspace.groupID
        }
        if let summary = pane.summary,
           summary.id == id,
           summary.groupID == pane.workspace.groupID,
           let userID = session?.user.id,
           summary.together.first == userID {
            return true
        }
        return false
    }

    /// Summary for an own Task pane (active list entry, or the pane's own summary for archived/unlisted hosted Tasks).
    func ownTaskSummary(for pane: ConversationPane) -> TaskSummary? {
        guard isOwnTask(pane), let id = pane.taskID else { return nil }
        return taskSummary(id: id) ?? pane.summary
    }

    func closeTask() {
        if task !== callTask { task?.close() }
        task = nil
        router.setObscured("task", false)
    }

    /// A notification tap: the Task sheet closes and the router chat comes forward.
    func revealRouter() {
        closeTask()
        router.requestReveal()
    }

    /// A notification tap: the Task sheet closes and Inbox opens to the target request or invitation.
    func revealInbox(_ target: InboxDeepLink) {
        closeTask()
        let next = (pendingInboxRoute?.id ?? 0) + 1
        pendingInboxRoute = (next, target)
    }

    func consumePendingInboxRoute(id: Int) {
        if pendingInboxRoute?.id == id { pendingInboxRoute = nil }
    }

    func dismissError() { error = nil }
    func showError(_ value: String) { error = value }
    func dismissPushRegistrationError() { pushRegistrationError = nil }
    func reportPushRegistration(_ failure: String?) { pushRegistrationError = failure }

    func present(_ failure: any Error, boundary current: Int) {
        guard boundary == current, !(failure is CancellationError) else { return }
        if let error = failure as? CoreError, error.code == "cancelled" { return }
        error = failure.localizedDescription
    }

    // MARK: Pane support

    var panes: [ConversationPane] { [router.pane, task, callTask === task ? nil : callTask].compactMap { $0 } }

    /// The pane for Task `id` of `workspace` to show over a call: the open Task's own when it is that Task, otherwise
    /// one of its own, open until `returnCallTask`.
    func borrowCallTask(id: String, workspace: Workspace) -> ConversationPane {
        func matches(_ pane: ConversationPane?) -> Bool {
            guard let pane else { return false }
            // One view per Group and Task in the core, as in `openTask`.
            return pane.taskID == id && pane.workspace.groupID == workspace.groupID && !pane.closed
        }
        if matches(callTask), let callTask { return callTask }
        // A pane the call had of its own for another Task is not left open behind the one it shows now.
        if let old = callTask, old !== task { old.close() }
        if matches(task), let task { callTask = task; return task }
        let pane = ConversationPane(kind: .task(id), workspace: workspace, conversationID: id, store: self)
        callTask = pane
        pane.open()
        return pane
    }

    /// The call no longer shows `pane`; it closes unless the app's open Task is the same pane.
    func returnCallTask(_ pane: ConversationPane) {
        guard pane === callTask else { return }
        callTask = nil
        if pane !== task { pane.close() }
    }

    /// The app went to the background: the conversations let their streams go (the core keeps what it read).
    func suspend() {
        foreground = false
        foregroundEpoch += 1
        needsForegroundRecovery = false
        foregroundRecoveryAttempted = false
        foregroundRecoveryTask?.cancel()
        foregroundRecoveryTask = nil
        locationAnswers.setForeground(false)
        locationSharing.setForeground(false)
        for session in miniAppSessions.values { session.suspend() }
        for pane in panes { pane.setForeground(false) }
    }

    /// The app came back: the core checks the session again, and the conversations follow their streams again.
    func resume() async {
        foreground = true
        guard initialized else {
            needsForegroundRecovery = true
            return
        }
        let epoch = foregroundEpoch
        needsForegroundRecovery = false
        locationAnswers.setForeground(true)
        locationSharing.setForeground(true)
        for pane in panes { pane.setForeground(true) }
        // The system may have taken the mesh's sockets while the app was away: one that only fails kept a core busy
        // (a hot phone, no station reached). The core has a bound endpoint bind them anew.
        _ = try? await core.call("stations.wake", [:])
        guard foreground, foregroundEpoch == epoch else { return }
        if lifecycle?.phase == "signed_in" {
            _ = try? await core.call("session.reconcile", ["reason": "focus"])
        } else if lifecycle?.phase == "indeterminate", !foregroundRecoveryAttempted {
            foregroundRecoveryAttempted = true
            _ = try? await core.call("session.recover")
        }
    }

    /// Everything of the account shown goes: a sign-out, or another account.
    func clearProduct() {
        resolving?.cancel(); resolving = nil
        taskList?.cancel(); taskList = nil
        lastTaskList = nil
        pinWatch?.cancel(); pinWatch = nil
        orderWatch?.cancel(); orderWatch = nil
        profileWatch?.cancel(); profileWatch = nil
        for pane in panes { pane.close() }
        router.reset(); task = nil; callTask = nil
        closeMiniApps()
        miniAppTarget = nil
        workspaces = []; workspace = nil; tasks = []; tasksLoaded = false; taskListFailed = false; productFailed = false
        hasMoreTasks = false; loadingMore = false
        pinnedTaskIDs = []; taskBoardOrder = []
        routines.reset()
        skills.reset()
        mentionModels.reset()
        profile = nil; profileRead = false; avatarData = nil
        taskActivity = nil
        activityRequest += 1
        liveStatuses = nil
        liveStatusesRequest += 1
        pushRegistrationError = nil
        toasts.clear()
        shareSnapshots.write(nil)
    }
}

/// A sign-in under way in the core: its ref fences every call that continues it.
struct SignInAttempt: Equatable, Sendable {
    /// The core's attempt ref, as JSON text.
    let ref: String
    let challengeID: String?
    /// The emailed code links an Apple ID to an existing account.
    let linkingApple: Bool
    var linkingGoogle: Bool = false
    let email: String?
    let expired: Bool
}

/// The Tasks a Live Activity follows, as the core reads them.
struct TaskActivityTask: Equatable, Sendable {
    let id: String
    let title: String
    let status: String
    let updatedAt: Double?
}
