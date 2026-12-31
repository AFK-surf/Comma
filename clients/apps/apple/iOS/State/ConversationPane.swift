import CommaCore
import Foundation
import Observation

@MainActor
private final class ViewDrain {
    var draining = false
}

/**
 * One open conversation as the client core shows it to this app: its `chatView` topic and the `chatView.*` calls, the
 * same ones the desktop's windows and the Android app use. The core keeps the conversation (the event stream, history
 * and its gaps, the streaming reply, what is being sent, the draft and its files); the pane shows the topic while the
 * conversation is on screen and passes on what the member does. The router chat and an open Task each own a pane, so
 * opening or closing a Task never reloads the router.
 */
@MainActor @Observable
final class ConversationPane {
    enum Kind: Equatable { case router, task(String) }

    /// The window this app is to the core: it has one.
    static let surface = "ios"
    static let maxAttachments = 8

    let kind: Kind
    private(set) var workspace: Workspace
    let conversationID: String
    /// What the core shows of the conversation, read off its `chatView` topic.
    private(set) var state = ChatViewState()
    /// The server's conversation as the core holds it (title, status, review version, labels).
    private(set) var conversation: Conversation?
    /// A Task's summary as the core keeps it (`taskSummaries`): its facts and the section its status folds into.
    private(set) var summary: TaskSummary?
    private(set) var error: String?
    /// What `error` reports, which decides what retrying it means.
    private(set) var errorOrigin: ErrorOrigin?
    /// Advances with every failure reported, so the same failure again still reaches the toast.
    private(set) var errorRevision = 0
    /// The Group's label catalog, read when the Task details first open.
    var labelCatalog: [TaskLabel]?
    var labelsBusy = false
    var draftText = "" {
        didSet { if draftText != oldValue { scheduleDraftSave() } }
    }
    /// Text a pre-task just placed at the end of the draft, until the composer reveals it (`fillDraft`).
    var draftFill: DraftFill?
    /// Routine items staged for the next message, each a tile above the text, sent as attached texts.
    private(set) var draftTexts: [DraftText] = [] {
        didSet { if draftRestored, !closed, draftTexts != oldValue { draftVersion &+= 1 } }
    }
    /// Tasks picked from the @ menu, shown as @Title; sent and saved as `[Title](comma:task/<id>)`.
    @ObservationIgnored var draftMentions: [TaskMention] = [] {
        didSet { if draftRestored, !closed, draftMentions != oldValue { draftVersion &+= 1 } }
    }
    /// Models picked from the router chat's @ menu, shown as @GPT 5.5; sent and saved as `[GPT 5.5](comma:model/<id>)`.
    @ObservationIgnored var draftModels: [ModelMention] = [] {
        didSet { if draftRestored, !closed, draftModels != oldValue { draftVersion &+= 1 } }
    }
    /// Agent commands picked from the / menu, shown as /status; sent as `<salix-command>status</salix-command>`.
    @ObservationIgnored var draftCommands: [AgentCommand] = [] {
        didSet { if draftRestored, !closed, draftCommands != oldValue { draftVersion &+= 1 } }
    }
    /// The thread gathered above the composer for a reply, iMessage style; nil when no thread is open.
    var replyThread: ReplyThreadSelection?
    /// Sends this pane started that the core has not shown yet, by request id: their text for the send motion.
    private(set) var pendingSends: [PendingSend] = []
    /// Keeps a reply in one transcript row from thinking bubble to committed message.
    private(set) var replyRows = ReplyRowIdentity()
    /// The images each question card's other answer holds, by the question's message id, as the core uploads them.
    /// Kept apart from `state`, so a card redraws when its images change and not on every update of the conversation.
    private(set) var questionAttachments: [String: [ChatDraftAttachment]] = [:]
    /// The pictures of the images picked for question cards on this phone, by the core's attachment id.
    private(set) var questionThumbnails: [String: Data] = [:]
    /// The Agent's requests in this conversation (the core's `agentRequests` topic), for their cards.
    private(set) var requests: [AgentRequest] = []
    /// The requests whose page was opened on this phone: their cards wait for the browser.
    var openedRequests: Set<String> = []
    private(set) var suggestions: [ChatSuggestion] = []
    @ObservationIgnored private var suggestionWatch: Task<Void, Never>?
    @ObservationIgnored private var suggestionKey: String?
    @ObservationIgnored private var dismissedSuggestionKey: String?
    @ObservationIgnored private var suggestionLocale = ConversationPane.suggestionLanguage(Bundle.main.preferredLocalizations.first ?? "en")
    @ObservationIgnored private var suggestionsVisible = false

    @ObservationIgnored weak var store: CommaStore?
    @ObservationIgnored private(set) var closed = false
    @ObservationIgnored private var showing: (task: Task<Void, Never>, drain: ViewDrain)?
    @ObservationIgnored private var requestWatch: Task<Void, Never>?
    @ObservationIgnored private var foreground = true
    @ObservationIgnored private var draftRestored = false
    @ObservationIgnored private var draftVersion = 0
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    @ObservationIgnored private var lastDraftWrite: Task<Void, Never>?
    @ObservationIgnored private var lastDraftWriteToken: UUID?
    @ObservationIgnored private var preSendDraftSave: [String: Task<Void, Never>] = [:]
    /// A read problem was reported, and no read has succeeded since.
    @ObservationIgnored private var problemReported = false
    /// A `suspect-empty` sync warning was reported, and has not cleared since.
    @ObservationIgnored private var suspectEmptyReported = false
    @ObservationIgnored private var hasInstalledState = false
    /// The files picked for the draft, by the core's attachment id: what their tiles show.
    @ObservationIgnored private var localFiles: [String: (file: AttachmentPayload, thumbnail: Data?)] = [:]
    @ObservationIgnored private var labelWatch: Task<Void, Never>?
    @ObservationIgnored private var summaryWatch: Task<Void, Never>?
    /// Callers waiting for a value at least as new as a call's receipt.
    @ObservationIgnored private var revisionWaiters: [(revision: Int, resume: CheckedContinuation<Void, Never>)] = []

    init(kind: Kind, workspace: Workspace, conversationID: String, store: CommaStore) {
        self.kind = kind
        self.workspace = workspace
        self.conversationID = conversationID
        self.store = store
        foreground = store.foreground
    }

    var isTask: Bool { if case .task = kind { true } else { false } }
    /// The core shows the conversation now: it follows its stream (only while the app is in the foreground).
    var isShown: Bool { showing != nil }
    var taskID: String? { if case .task(let id) = kind { id } else { nil } }
    var target: ConversationTarget? {
        ConversationTarget(workspaceID: workspace.id, groupID: workspace.groupID, conversationID: conversationID)
    }
    private var view: [String: Any] {
        var view: [String: Any] = ["workspace": workspace.id, "group": workspace.groupID, "conversation": conversationID,
                                   "surface": Self.surface]
        // Only the Router chat folds its threads; a Task keeps every message, a Task together's included.
        if kind == .router { view["scope"] = threadScope.rawValue }
        return view
    }

    /// The Router chat's main timeline: thread roots only (`main`), or every message (`all`). A Task ignores it.
    private(set) var threadScope: ChatThreadScope = .all
    /// Thread replies are folded behind their root's thread bar.
    var foldsThreads: Bool { kind == .router && threadScope == .main }

    /// Shows the Router chat with thread replies folded or inline. The core keeps the draft, its files and sends
    /// under way; only the timeline is read again.
    func setThreadScope(_ scope: ChatThreadScope) {
        guard kind == .router, scope != threadScope else { return }
        threadScope = scope
        guard let previous = showing, let store else { return }
        // The new timeline is followed before the old one is let go, so the core keeps the conversation (its lease and
        // event stream) throughout; the Agent's requests do not depend on the scope and keep their watch.
        showing = followView(store)
        previous.task.cancel()
    }

    // MARK: What the core shows

    /// The canonical messages, in order.
    var messages: [ChatItem] {
        state.timeline.compactMap { if case .message(_, let item) = $0 { item } else { nil } }
    }
    var assistantDraft: ChatDraft? {
        state.timeline.lazy.compactMap { if case .draft(_, let draft) = $0 { draft } else { nil } }.first
    }
    var streamingReply: Bool { assistantDraft != nil }
    var loading: Bool { !state.loaded && state.problem == nil }
    var hasOlderMessages: Bool { state.hasOlder }
    var loadingMore: Bool { state.loadingOlder }
    var boundWorker: BoundWorker? {
        state.boundWorker.map { BoundWorker(participantID: $0.participantID, actorID: $0.actorID, name: $0.name) }
    }
    /// Active worker sessions on a multi-session Task (up to 6 entries).
    var workerSessions: [ChatWorkerSession] { state.workerSessions }
    /// The maker of the model the Task runs, whose logo stands for its Worker.
    var workerVendor: String? { state.workerVendor }
    /// The server permanently refused this conversation as gone or inaccessible.
    var isUnavailable: Bool {
        state.problem == .notFound || state.problem == .forbidden
    }
    /// Already-loaded conversation whose live stream has been reconnecting past Core's silent recovery window.
    /// Shown as a quiet tappable status pill (aligned with Web/Desktop) instead of a failure toast.
    var isSyncStale: Bool {
        state.syncWarning == .stale && state.conversation != nil && !isUnavailable
    }
    var canSend: Bool { store?.session != nil && !closed && !isUnavailable }

    /// What the reply bubble says while a reply is coming: this device's own send waiting, then the agent working.
    var replyActivity: String? {
        Self.replyActivity(for: state, streaming: streamingReply, messages: messages)
    }

    static func replyActivity(for state: ChatViewState, streaming: Bool, messages: [ChatItem]) -> String? {
        guard !streaming, state.reply.pending else { return nil }
        if state.reply.thinking { return String(localized: "Thinking…") }
        if state.reply.working {
            if state.participant?.state == "active", state.participant?.loopWake != true, state.participant?.waiting == true {
                return String(localized: "Waiting for an update")
            }
            if let summary = state.activity?.summary, state.activity?.summaryClass == "public" { return summary }
            let answered = messages.last.map { !$0.isUser } ?? false
            return answered ? String(localized: "Working…") : String(localized: "Thinking…")
        }
        return state.reply.coming ? String(localized: "Thinking…") : nil
    }

    /// Thinking about or streaming a reply: the Comma mark plays its animation instead of standing still.
    var isReplying: Bool { replyActivity != nil || streamingReply }

    var suggestionPlaceholder: String? { replyThread == nil ? suggestions.first?.prompt : nil }

    func setSuggestionLocale(_ locale: String) {
        let locale = Self.suggestionLanguage(locale)
        guard locale != suggestionLocale else { return }
        suggestionLocale = locale
        updateSuggestions()
    }

    private static func suggestionLanguage(_ locale: String) -> String {
        Locale(identifier: locale).language.languageCode?.identifier == "zh" ? "zh-CN" : "en"
    }

    func setSuggestionsVisible(_ visible: Bool) {
        suggestionsVisible = visible
        updateSuggestions()
    }

    /// Hardware Tab or Right Arrow accepts only into an empty draft. It never sends a message.
    func acceptSuggestion() -> Bool {
        guard draftText.isEmpty, replyThread == nil, let prompt = suggestions.first?.prompt else { return false }
        draftText = prompt
        dismissSuggestions()
        return true
    }

    /// A capsule sends only its own prompt; text, files, Routine tiles, and mention picks stay in the draft.
    func enqueueSuggestion(_ suggestion: ChatSuggestion) -> PendingSend? {
        guard canSend, replyThread == nil, suggestions.contains(suggestion) else { return nil }
        var attempt = PendingSend(text: suggestion.prompt, files: [], skills: [], attachedTexts: [], replyToMessageID: nil)
        attempt.consumeDraft = false
        pendingSends.append(attempt)
        dismissSuggestions()
        return attempt
    }

    private func dismissSuggestions() {
        dismissedSuggestionKey = suggestionKey
        suggestionWatch?.cancel(); suggestionWatch = nil
        suggestions = []
    }

    private func updateSuggestions() {
        let busy = !state.loaded || streamingReply || state.reply.pending || state.activity != nil ||
            state.participant?.state == "active" || !pendingSends.isEmpty || state.timeline.contains {
                if case .pending = $0 { return true }; return false
            }
        let message = !busy && suggestionsVisible && foreground && !closed && showing != nil && conversation?.status != "archived"
            ? messages.last(where: { $0.actorType == "agent" })?.id : nil
        let key = message.map { "\($0) \(suggestionLocale)" }
        guard key != suggestionKey else { return }
        suggestionWatch?.cancel(); suggestionWatch = nil
        suggestionKey = key; suggestions = []
        guard let key, key != dismissedSuggestionKey, let message, let store else { return }
        let boundary = store.boundaryToken
        let updates = store.core.subscribe(["topic": "chatSuggestions", "group": workspace.groupID,
            "conversation": conversationID, "message": message, "locale": suggestionLocale]) { value in
                (value as? [NSDictionary] ?? []).compactMap(ChatSuggestion.init).prefix(4).map { $0 }
            }
        suggestionWatch = Task { [weak self] in
            for await update in updates {
                guard let self, !self.closed, self.suggestionKey == key, self.dismissedSuggestionKey != key,
                      self.store?.isCurrent(boundary) == true else { return }
                if case .value(let next) = update { self.suggestions = next }
            }
        }
    }

    // MARK: Lifecycle

    /// Shows the conversation to the core: it opens its stream and history, and keeps them while the pane is shown.
    func open() {
        closed = false
        show()
        followSummary()
    }

    /// Updates Workspace metadata in place when resolution confirms the same pre-mounted conversation.
    func updateWorkspace(_ value: Workspace) {
        guard workspace.id == value.id, workspace.groupID == value.groupID else { return }
        workspace = value
    }

    /// A Task's summary, from the list in focus or the core's summary cache.
    private func followSummary() {
        guard let store, isTask, summaryWatch == nil else { return }
        let id = conversationID
        let updates = store.core.subscribe(["topic": "taskSummaries", "group": workspace.groupID, "ids": id]) { value in
            (value as? NSDictionary)?.objects("summaries").lazy.compactMap(TaskSummary.init(summary:)).first { $0.id == id }
        }
        summaryWatch = Task { [weak self] in
            for await value in updates {
                guard let self, !self.closed else { return }
                if case .value(let next?) = value, next != self.summary { self.summary = next }
            }
        }
    }

    /// Retires the pane: the core lets the conversation go, and late values reach nothing.
    func close() {
        let holdingPendingDraft = outgoingDraft.isEmpty && pendingSends.contains {
            $0.consumeDraft
                && $0.draftSnapshot?.versionAfterClear == draftVersion
                && !($0.draftSnapshot?.outgoing.isEmpty ?? true)
        }
        if !holdingPendingDraft {
            _ = flushDraft()
        } else {
            draftSave?.cancel(); draftSave = nil
        }
        let pendingWrite = lastDraftWrite
        lastDraftWrite = nil
        lastDraftWriteToken = nil
        preSendDraftSave.removeAll()
        retireShowing(waitingFor: pendingWrite)
        closed = true
        let waiting = revisionWaiters
        revisionWaiters = []
        for waiter in waiting { waiter.resume.resume() }
        requestWatch?.cancel(); requestWatch = nil
        labelWatch?.cancel(); labelWatch = nil
        summaryWatch?.cancel(); summaryWatch = nil
        suggestionWatch?.cancel(); suggestionWatch = nil
        suggestionKey = nil; suggestionsVisible = false; suggestions = []
        replyRows = ReplyRowIdentity()
    }

    private func retireShowing(waitingFor write: Task<Void, Never>?) {
        guard let sub = showing else { return }
        showing = nil
        guard let write else {
            sub.task.cancel()
            return
        }
        sub.drain.draining = true
        Task {
            await write.value
            sub.task.cancel()
        }
    }

    /// The core keeps the event stream only while the conversation is visible; coming back resumes it and fills any gap.
    func setForeground(_ visible: Bool) {
        foreground = visible
        show()
        updateSuggestions()
    }

    private func show() {
        guard !closed, foreground, let store else {
            retireShowing(waitingFor: lastDraftWrite)
            requestWatch?.cancel(); requestWatch = nil
            return
        }
        guard showing == nil else { return }
        let boundary = store.boundaryToken
        showing = followView(store)
        let requestUpdates = store.core.subscribe(["topic": "agentRequests", "group": workspace.groupID,
                                                   "conversation": conversationID], read: AgentRequest.list)
        requestWatch = Task { [weak self] in
            for await value in requestUpdates {
                guard let self, !self.closed, self.store?.isCurrent(boundary) == true else { return }
                if case .value(let next) = value, next != self.requests { self.requests = next }
            }
        }
    }

    /// Follows the `chatView` topic for the current scope. A value read for a scope the pane has since left is
    /// dropped, so the old timeline's last values never land over the new one.
    private func followView(_ store: CommaStore) -> (task: Task<Void, Never>, drain: ViewDrain) {
        let reader = ChatViewReader()
        let boundary = store.boundaryToken
        let scope = threadScope
        var topic = view
        topic["topic"] = "chatView"
        let updates = store.core.subscribe(topic, read: reader.read)
        let drain = ViewDrain()
        let task = Task { [weak self, weak store] in
            for await value in updates {
                if Task.isCancelled { return }
                guard let store, store.isCurrent(boundary) else { return }
                if drain.draining { continue }
                guard let self, !self.closed else { return }
                guard self.threadScope == scope else { continue }
                switch value {
                case .value(let next): self.install(next)
                case .failed(let failure): self.present(failure, as: .server)
                }
            }
        }
        return (task, drain)
    }

    /// Where the request cards go among the messages shown.
    var requestPlacement: AgentRequestPlacement {
        requests.isEmpty ? AgentRequestPlacement()
            : AgentRequestPlacement(requests: requests, messages: messages, foldsThreads: foldsThreads)
    }

    /// Declines the Agent's request `id`; its waiting call returns that the person declined, and the card closes as
    /// the core reads the ending. False when the core refused.
    func declineRequest(_ id: String) async -> Bool {
        guard let store, !closed else { return false }
        do {
            _ = try await store.core.call("agentRequests.decline",
                                          ["group": workspace.groupID, "conversation": conversationID, "request": id])
            return true
        } catch {
            return false
        }
    }

    /// Sends what the person filled in on request `id`'s card to the server, through the core, which keeps none of it.
    /// False when it was refused; the card goes on as the core reads the request's answer.
    func fillRequest(_ id: String, values: [String: Any]) async -> Bool {
        guard let store, !closed else { return false }
        do {
            _ = try await store.core.call("agentRequests.fill",
                                          ["group": workspace.groupID, "conversation": conversationID, "request": id,
                                           "values": values])
            return true
        } catch {
            return false
        }
    }

    /// Sends this device's position for request `id` to the server, through the core, which keeps none of it. False
    /// when it was refused; the card closes as the core reads the request's answer.
    func shareLocation(_ id: String, position: DeviceLocation.Position) async -> Bool {
        guard let store, !closed else { return false }
        var params: [String: Any] = ["group": workspace.groupID, "conversation": conversationID, "request": id,
                                     "latitude": position.latitude, "longitude": position.longitude]
        if let accuracy = position.accuracy { params["accuracy"] = accuracy }
        do {
            _ = try await store.core.call("agentRequests.shareLocation", params)
            return true
        } catch {
            return false
        }
    }

    private func install(_ next: ChatViewState) {
        var previousStatuses: [String: ChatDraftAttachment.Status] = [:]
        for item in state.attachments { previousStatuses[item.id] = item.status }
        for item in questionAttachments.values.joined() { previousStatuses[item.id] = item.status }
        let newlyFailedAttachment = (next.attachments + Array(next.questionAttachments.values.joined())).first { item in
            item.status == .failed
                && previousStatuses[item.id] != .failed
                && (hasInstalledState || previousStatuses[item.id] == .uploading)
        }
        if let shown = assistantDraft, !next.timeline.contains(where: { if case .draft(_, let draft) = $0 { draft == shown } else { false } }) {
            var rows = replyRows
            rows.handOff(shown, from: messages, to: next.timeline.compactMap { if case .message(_, let item) = $0 { item } else { nil } })
            if rows != replyRows { replyRows = rows }
        }
        let decoded = next.conversation?.value as AnyObject? === state.conversation?.value as AnyObject?
            ? conversation : next.conversation?.decode(Conversation.self)
        state = next
        if conversation != decoded { conversation = decoded }
        if questionAttachments != next.questionAttachments {
            questionAttachments = next.questionAttachments
            let kept = Set(next.questionAttachments.values.joined().map(\.id))
            if questionThumbnails.keys.contains(where: { !kept.contains($0) }) {
                questionThumbnails = questionThumbnails.filter { kept.contains($0.key) }
            }
        }
        hasInstalledState = true
        if let failed = newlyFailedAttachment {
            showAttachmentError(Self.uploadFailureMessage(failed.error))
        }
        let ready = revisionWaiters.filter { $0.revision <= next.revision }
        revisionWaiters.removeAll { $0.revision <= next.revision }
        for waiter in ready { waiter.resume.resume() }
        let shown = Set(next.timeline.map(\.key))
        pendingSends.removeAll { shown.contains(ChatViewReader.requestKey($0.id)) || shown.contains("m:" + $0.id) }
        if !draftRestored, next.conversation != nil || next.loaded {
            draftRestored = true
            restoreDraft(next.draft)
        }
        // Align with Web/Desktop: network reconnects on an already-loaded conversation never pop a red error toast
        // (once retries cross `STALE_WARNING_BACKOFF_MS`, `isSyncStale` shows a quiet tappable reconnecting pill).
        // Initial load failures (`conversation == nil`) and non-network errors still report immediately.
        let silentReconnect = next.problem == .network && next.conversation != nil
        if next.syncWarning != .suspectEmpty {
            suspectEmptyReported = false
            if errorOrigin == .syncWarning { dismissError() }
        }
        if next.problem == nil {
            // A read that succeeded; the core reading again after a failure passes through no problem while it reads.
            if next.loaded { problemReported = false }
            if next.loaded, errorOrigin?.answeredByRead == true,
               errorOrigin != .syncWarning || next.syncWarning != .suspectEmpty {
                dismissError()
            }
            if next.syncWarning == .suspectEmpty, next.conversation != nil, !suspectEmptyReported, errorOrigin == nil {
                suspectEmptyReported = true
                error = String(localized: "Some messages may be missing. Retry to sync.")
                errorOrigin = .syncWarning
                errorRevision += 1
            }
        } else if let problem = next.problem, !silentReconnect, !problemReported,
                  errorOrigin == nil || errorOrigin == .syncWarning {
            // Once until a read succeeds: the core reading again brings the problem back, perhaps named otherwise, and
            // a dismissed toast stays dismissed. Fatal non-network errors override an active syncWarning toast.
            problemReported = true
            report(problem)
        }
        updateSuggestions()
    }

    private func report(_ problem: ChatProblem) {
        let message: String = switch problem {
        // The core names every failure that is not a refusal a network one, a server's 5xx too.
        case .network, .server: String(localized: "Comma could not load this conversation.")
        case .unauthorized: String(localized: "Your session ended. Sign in again.")
        case .forbidden: String(localized: "You can’t open this conversation.")
        case .notFound: String(localized: "This conversation is no longer available.")
        }
        error = message
        errorOrigin = .server
        errorRevision += 1
    }

    /// Reads the conversation again now, as a pull to refresh or Try Again asks.
    func refresh() {
        Task { _ = try? await call("refresh") }
    }

    /// Reads again after a failed read or sync warning; resets single-shot suppression so a persistent failure reports again.
    func retryRead() async {
        problemReported = false
        suspectEmptyReported = false
        dismissError()
        _ = try? await call("refresh")
    }

    func dismissError() { error = nil; errorOrigin = nil }
    func showError(_ value: String) { error = value; errorOrigin = .local; errorRevision += 1 }
    private func showAttachmentError(_ value: String) { error = value; errorOrigin = .attachment; errorRevision += 1 }

    static func uploadFailureMessage(_ failure: ChatDraftAttachment.Failure?) -> String {
        switch failure {
        case .picker(let raw):
            let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !text.isEmpty { return text }
        case .core(let code, let limit):
            switch code {
            case "too_large":
                guard let bytes = limit, bytes > 0 else { break }
                let mib = 1024 * 1024
                let size: String
                if bytes.isMultiple(of: mib) {
                    size = String(bytes / mib)
                } else if bytes.isMultiple(of: 1_000_000) {
                    size = String(bytes / 1_000_000)
                } else {
                    size = String(Double(bytes) / 1_000_000)
                }
                return String(localized: "The file exceeds the \(size) MB limit")
            case "timeout": return String(localized: "Upload timed out")
            case "network": return String(localized: "Network error, couldn’t upload")
            case "station_size": return String(localized: "This file is larger than 8 MB.")
            case "too_many": return String(localized: "A message can include up to 8 attachments")
            case "unsupported": return String(localized: "This file type is not supported")
            case "server_unsupported": return String(localized: "This server does not support attachment uploads")
            case "bad_response": return String(localized: "The server sent an invalid response.")
            case "admission": return String(localized: "The attachment could not be added.")
            default: break
            }
        case nil: break
        }
        return String(localized: "The file could not be uploaded.")
    }

    func present(_ failure: any Error, as origin: ErrorOrigin = .request) {
        guard !closed, !(failure is CancellationError) else { return }
        if let error = failure as? CoreError, error.code == "cancelled" { return }
        error = failure.localizedDescription
        errorOrigin = origin
        errorRevision += 1
    }

    /// Loads the page before the oldest message shown.
    func loadEarlierMessages() async {
        guard hasOlderMessages, !loadingMore else { return }
        _ = try? await call("older")
    }

    /// One of the core's calls for this conversation.
    @discardableResult
    func call(_ name: String, _ params: [String: Any] = [:]) async throws -> CoreJSON {
        guard let store, !closed else { throw CancellationError() }
        var all = view
        for (key, value) in params { all[key] = value }
        return try await store.core.call("chatView." + name, all)
    }

    // MARK: Draft

    /// Keeps the draft, picks included, in the core (which keeps it on the device) a moment after the last edit.
    private func scheduleDraftSave() {
        guard draftRestored, !closed else { return }
        draftVersion &+= 1
        draftSave?.cancel()
        draftSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(400))
            guard let self, !Task.isCancelled else { return }
            self.flushDraft()
        }
    }

    @discardableResult
    private func enqueueDraftWrite(_ draft: String) -> Task<Void, Never>? {
        guard let store, !closed else { return nil }
        let previous = lastDraftWrite
        var params = view
        params["draft"] = draft
        let token = UUID()
        let task = Task { [weak self] in
            await previous?.value
            _ = try? await store.core.call("chatView.setDraft", params)
            if let self, self.lastDraftWriteToken == token {
                self.lastDraftWrite = nil
                self.lastDraftWriteToken = nil
            }
        }
        lastDraftWrite = task
        lastDraftWriteToken = token
        return task
    }

    @discardableResult
    private func flushDraft() -> Task<Void, Never>? {
        guard draftRestored, !closed else { return nil }
        draftSave?.cancel(); draftSave = nil
        return enqueueDraftWrite(outgoingDraft)
    }

    /// Installs the draft the core kept once the conversation shows. Text typed meanwhile joins it.
    private func restoreDraft(_ saved: String) {
        let typed = draftText, typedMentions = draftMentions, typedModels = draftModels, typedCommands = draftCommands
        let projected = Self.project(saved)
        draftText = Self.fieldText(projected.text)
        draftMentions = projected.mentions
        draftModels = projected.models
        draftCommands = projected.commands
        if !typed.isEmpty, typed != draftText {
            appendDraft(typed)
            draftMentions += typedMentions
            draftModels += typedModels
            draftCommands += typedCommands
        }
        if let store, Self.namesSkill(draftText) { Task { await store.skills.loadIfStale(store: store) } }
    }

    /// Adds text to the draft after a blank line, like the desktop's appendRecommendationPrompt.
    func appendDraft(_ text: String) {
        draftText = Self.fieldText(draftText.isEmpty ? text : draftText + "\n\n" + text)
    }

    /// Appends a pre-task's prompt as `appendDraft` does and notes it, so the composer reveals it with the fill motion.
    func fillDraft(_ text: String) {
        appendDraft(text)
        draftFill = text.isEmpty ? nil : DraftFill(inserted: text)
    }

    /// Stages a Routine item for the next message, as the desktop stages its tile; the same text is staged once.
    func attachText(_ attached: ChatAttachedText) {
        guard !isUnavailable, !draftTexts.contains(where: { $0.attached.text == attached.text }) else { return }
        draftTexts.append(DraftText(attached: attached))
    }

    func removeDraftText(_ id: String) {
        draftTexts.removeAll { $0.id == id }
    }

    /// Moves a staged item's text into the field after the draft, as the desktop's "Show in text field" does.
    func showDraftTextInField(_ id: String) {
        guard let staged = draftTexts.first(where: { $0.id == id }) else { return }
        removeDraftText(id)
        fillDraft(staged.attached.text)
    }

    /// `text` as UIKit hands the composer's field its text: NSString-backed, its indices counted in UTF-16.
    static func fieldText(_ text: String) -> String { NSString(string: text) as String }

    /// Whether `text` holds a token the desktop skill pattern could read: `/` at the start or after whitespace, then an
    /// ASCII letter or digit.
    static func namesSkill(_ text: String) -> Bool {
        var afterWhitespace = true, slash = false
        for character in text {
            if slash, character.isASCII, character.isLetter || character.isNumber { return true }
            slash = character == "/" && afterWhitespace
            afterWhitespace = character.isWhitespace
        }
        return false
    }

    // MARK: Sending

    /// Sends a standalone prompt (such as an onboarding starter task) without altering the composer's draft.
    func sendPrompt(_ raw: String) async {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, !text.isEmpty else { return }
        let skills = Skill.mentionedLocations(in: text, catalog: store?.skills.catalog ?? [])
        var attempt = PendingSend(text: text, files: [], skills: skills, attachedTexts: [], replyToMessageID: nil)
        attempt.consumeDraft = false
        pendingSends.append(attempt)
        dismissSuggestions()
        await deliver(attempt)
    }

    private static let preEnqueueSendErrorCodes: Set<String> = [
        "chat_refused", "attachment_not_ready", "draft_changed",
        "send_not_reserved", "send_in_progress", "not_retained",
    ]

    /// Takes the draft as a send without waiting for the core, so the view can start the send motion for this exact
    /// send before `deliver(_:)`. Picked Tasks go as their links, picked agent commands as their control text, and each
    /// catalog skill the text names is tagged, as on the desktop.
    func enqueueSend() -> PendingSend? {
        let outgoing = outgoingDraft
        let text = outgoing.trimmingCharacters(in: .whitespacesAndNewlines)
        guard canSend, !attachmentsBlockSend, !text.isEmpty || !drafts.isEmpty || !draftTexts.isEmpty else { return nil }
        let skills = Skill.mentionedLocations(in: text, catalog: store?.skills.catalog ?? [])
        let snapshot = PendingSend.DraftSnapshot(
            text: draftText, mentions: draftMentions, models: draftModels, commands: draftCommands,
            outgoing: outgoing, versionAfterClear: draftVersion
        )
        let attempt = PendingSend(text: text, files: drafts.map(\.file.filename), skills: skills, attachedTexts: draftTexts,
                                  replyToMessageID: replyTargetID, draftSnapshot: snapshot)
        pendingSends.append(attempt)
        dismissSuggestions()
        // The first reply answers the chosen message; later ones answer the thread's newest message.
        if replyThread?.targetID != nil { replyThread?.targetID = nil }
        draftSave?.cancel(); draftSave = nil
        let wasRestored = draftRestored
        draftRestored = false
        draftTexts = []
        draftText = ""
        draftMentions = []
        draftModels = []
        draftCommands = []
        draftRestored = wasRestored
        if attempt.consumeDraft, !outgoing.isEmpty, !closed, let save = enqueueDraftWrite(outgoing) {
            preSendDraftSave[attempt.id] = save
        }
        return attempt
    }

    /// Sends `attempt` with the draft's files: the core shows it as being sent, then sent.
    func deliver(_ attempt: PendingSend) async {
        if let save = preSendDraftSave[attempt.id] {
            await save.value
            preSendDraftSave.removeValue(forKey: attempt.id)
        }
        var params: [String: Any] = ["text": attempt.text, "clientRequestId": attempt.id]
        if !attempt.consumeDraft { params["consumeDraft"] = false }
        if let reply = attempt.replyToMessageID { params["replyToMessageId"] = reply }
        if !attempt.skills.isEmpty { params["skills"] = attempt.skills.map { ["location": $0] } }
        if !attempt.attachedTexts.isEmpty {
            params["attachedTexts"] = attempt.attachedTexts.map { staged -> [String: Any] in
                var text: [String: Any] = ["text": staged.attached.text]
                if let source = staged.attached.source { text["source"] = source }
                return text
            }
        }
        do {
            try await call("send", params)
        } catch {
            pendingSends.removeAll { $0.id == attempt.id }
            let rejectedBeforeEnqueue = (error is CancellationError)
                || ((error as? CoreError).map { Self.preEnqueueSendErrorCodes.contains($0.code) } ?? false)
            let requestKey = ChatViewReader.requestKey(attempt.id)
            let messageKey = "m:" + attempt.id
            let enqueuedInCore = state.timeline.contains { $0.key == requestKey || $0.key == messageKey }
            if !closed, rejectedBeforeEnqueue, !enqueuedInCore,
               attempt.consumeDraft, let snapshot = attempt.draftSnapshot,
               snapshot.versionAfterClear == draftVersion,
               draftText.isEmpty, draftTexts.isEmpty, draftMentions.isEmpty, draftModels.isEmpty, draftCommands.isEmpty {
                draftSave?.cancel(); draftSave = nil
                let wasRestored = draftRestored
                draftRestored = false
                draftTexts = attempt.attachedTexts
                draftText = snapshot.text
                draftMentions = snapshot.mentions
                draftModels = snapshot.models
                draftCommands = snapshot.commands
                draftRestored = wasRestored
                if !outgoingDraft.isEmpty, let write = enqueueDraftWrite(outgoingDraft) {
                    await write.value
                }
            }
            present(error, as: .send(attempt.id))
        }
    }

    func retry(_ clientRequestID: String) async {
        guard !isUnavailable else { return }
        if errorOrigin == .send(clientRequestID) { dismissError() }
        do { try await call("retry", ["clientRequestId": clientRequestID]) } catch { present(error, as: .send(clientRequestID)) }
    }

    func discard(_ clientRequestID: String) async {
        _ = try? await call("discard", ["clientRequestId": clientRequestID])
    }

    // MARK: Attachments

    /// The draft's files, as the core uploads them, each with what this phone picked for its tile.
    var drafts: [DraftAttachment] {
        state.attachments.map { item in
            let local = localFiles[item.id]
            let file = local?.file ?? AttachmentPayload(filename: item.name, contentType: "application/octet-stream", data: Data())
            let state: DraftAttachment.State = switch item.status {
            case .uploading: .uploading
            case .uploaded: .ready
            case .failed: .failed(Self.uploadFailureMessage(item.error))
            }
            return DraftAttachment(id: item.id, file: file, thumbnail: local?.thumbnail, state: state)
        }
    }

    /// An upload is still on its way, or failed and waits to be retried or removed; the message waits for it.
    var attachmentsBlockSend: Bool { state.attachments.contains { $0.status != .uploaded } }
    var attachmentRoom: Int { attachmentRoom(nil) }

    /// Adds `file` to the draft at once, or with `questionMessageID` to that question card's other answer (apart from
    /// the draft); the core uploads it. The task ends once the core shows its row.
    @discardableResult
    func attach(_ file: AttachmentPayload, thumbnail: Data?, questionMessageID: String? = nil) -> Task<Void, Never> {
        guard !isUnavailable else { return Task {} }
        guard attachmentRoom(questionMessageID) > 0 else {
            showError(String(localized: "You can attach up to eight files to a message."))
            return Task {}
        }
        let before = Set(attachments(questionMessageID).map(\.id))
        return Task {
            do {
                var params: [String: Any] = ["files": [["name": file.filename, "size": file.data.count,
                                                        "bytes": CoreBytes.json(file.data)]]]
                if let questionMessageID { params["questionMessageId"] = questionMessageID }
                let receipt = try await call("attach", params)
                // The value with the receipt's revision has the new row.
                await reach(receipt.object?.int("revision") ?? 0)
                // Its row: a new one of its name and size not yet given its file (photos picked together attach at once).
                let row = attachments(questionMessageID).first { row in
                    !before.contains(row.id) && localFiles[row.id] == nil && questionThumbnails[row.id] == nil
                        && row.name == file.filename && row.size == file.data.count
                }
                guard let id = row?.id else { return }
                if questionMessageID == nil { localFiles[id] = (file, thumbnail) } else if let thumbnail { questionThumbnails[id] = thumbnail }
            } catch {
                present(error, as: .local)
            }
        }
    }

    /// Adds a file a pick left with the app (`HostLocalFiles`, its `ref`) to the draft: the core uploads it from disk as
    /// it is read, of any size the server takes. The draft row's id is its ref.
    @discardableResult
    func attachLocalFile(ref: String, name: String, size: Int64, mediaType: String) -> Task<Void, Never> {
        guard !isUnavailable else {
            store?.localFiles?.release(ref)
            return Task {}
        }
        guard attachmentRoom > 0 else {
            store?.localFiles?.release(ref)
            showError(String(localized: "You can attach up to eight files to a message."))
            return Task {}
        }
        return Task {
            do {
                let receipt = try await call("attachLocalFiles", [
                    "files": [["localFileRef": ref, "mediaType": mediaType, "name": name, "size": size]],
                ])
                await reach(receipt.object?.int("revision") ?? 0)
            } catch {
                store?.localFiles?.release(ref)
                present(error, as: .local)
            }
        }
    }

    /// Uploads a failed file of the draft, or of question card `questionMessageID`, again.
    func retryAttachment(_ id: String, questionMessageID: String? = nil) {
        if errorOrigin == .attachment { dismissError() }
        var params: [String: Any] = ["attachmentId": id]
        if let questionMessageID { params["questionMessageId"] = questionMessageID }
        Task { _ = try? await call("retryAttachment", params) }
    }

    /// Removes a file from the draft, or from question card `questionMessageID`.
    func removeAttachment(_ id: String, questionMessageID: String? = nil) {
        if errorOrigin == .attachment { dismissError() }
        localFiles[id] = nil
        // A file picked from Files waits on disk under its row's id; nothing else is held for it.
        store?.localFiles?.release(id)
        questionThumbnails[id] = nil
        var params: [String: Any] = ["attachmentId": id]
        if let questionMessageID { params["questionMessageId"] = questionMessageID }
        Task { _ = try? await call("removeAttachment", params) }
    }

    // MARK: Question cards

    /// Answers the question card `questionMessageID` asks with the choices picked, the other answer (its text and the
    /// card's images) or a skip. The core words the answer and sends it as one message; the card shows it as being
    /// sent at once, and again as open with the answer kept when it fails.
    func answerQuestion(_ questionMessageID: String, choiceIDs: [String], other: String? = nil, skipped: Bool = false) {
        guard canSend else { return }
        var params: [String: Any] = ["questionMessageId": questionMessageID, "choiceIds": choiceIDs]
        if let other { params["other"] = other }
        if skipped { params["skipped"] = true }
        Task {
            do { try await call("answerQuestion", params) } catch { present(error, as: .request) }
        }
    }

    /// How many more files the draft, or question card `questionMessageID`'s other answer, takes.
    func attachmentRoom(_ questionMessageID: String?) -> Int {
        guard !isUnavailable else { return 0 }
        return max(0, Self.maxAttachments - attachments(questionMessageID).count)
    }

    /// The draft's files, or question card `questionMessageID`'s, as the core uploads them.
    private func attachments(_ questionMessageID: String?) -> [ChatDraftAttachment] {
        guard let questionMessageID else { return state.attachments }
        return questionAttachments[questionMessageID] ?? []
    }

    /// Returns once the core shows a value at least as new as `revision` (or the pane closed).
    private func reach(_ revision: Int) async {
        guard state.revision < revision, !closed else { return }
        await withCheckedContinuation { revisionWaiters.append((revision, $0)) }
    }

    // MARK: Replying

    /// The committed message the next send answers.
    var replyTargetID: String? {
        guard let replyThread else { return nil }
        if let target = replyThread.targetID { return target }
        return messages.last { ($0.threadRootMessageID ?? $0.id) == replyThread.rootID }?.id ?? replyThread.rootID
    }

    func openReplyThread(on message: ChatItem) {
        guard !closed else { return }
        replyThread = ReplyThreadSelection(rootID: message.threadRootMessageID ?? message.id, targetID: message.id)
    }

    func closeReplyThread() { replyThread = nil }

    // MARK: Task actions

    /// Ends the Task by hand as Done or Cancelled, against the version the member saw.
    func setStatus(_ status: ManualTaskStatus) async {
        guard let detail = conversation, detail.canSetStatus, let version = detail.archiveVersion else { return }
        do {
            try await call("setTaskStatus", ["status": status.rawValue, "expectedUpdatedAt": version])
            if status == .completed { store?.onWorkAccepted?() }
        } catch { present(error) }
    }

    /// Accepts the Task's review: it is done.
    func acceptReview() async {
        guard let detail = conversation, detail.canAcceptReview, let version = detail.reviewVersion else { return }
        do { try await call("acceptTaskReview", ["reviewVersion": version]) } catch { present(error) }
    }

    /// Stops the Task its Worker runs.
    func cancelTask() async {
        guard let store, isTask else { return }
        do { _ = try await store.core.call("tasks.cancel", ["group": workspace.groupID, "conversation": conversationID]) }
        catch { present(error) }
    }

    /// Follows the Group's label catalog (the core's `taskLabels`), once the Task details first open.
    func loadLabelCatalog() async {
        guard let store, labelWatch == nil, isTask else { return }
        let catalogGroup = store.workspace?.groupID ?? workspace.groupID
        let updates = store.core.subscribe(["topic": "taskLabels", "group": catalogGroup]) { value -> [TaskLabel]? in
            CoreJSON(value: (value as? NSDictionary)?.object("catalog")).decode(TaskLabelCatalog.self)?.labels
        }
        labelWatch = Task { [weak self] in
            for await value in updates {
                guard let self, !self.closed else { return }
                if case .value(let labels?) = value { self.labelCatalog = labels }
            }
        }
    }

    /// Replaces the Task's labels. Ids deleted from the catalog are dropped first: the server refuses any write that
    /// names one.
    func setLabels(_ ids: [String]) async {
        guard let store, isTask, !labelsBusy else { return }
        let known = Set(labelCatalog?.map(\.id) ?? [])
        labelsBusy = true
        defer { labelsBusy = false }
        do {
            _ = try await store.core.call("taskLabels.assign", ["group": workspace.groupID, "conversation": conversationID,
                                                                "labels": ids.filter(known.contains)])
        } catch { present(error) }
    }
}

extension ConversationPane {
    /// Where an error came from. Only a failed read is worth repeating as it was: a failed send is retried from its own
    /// row, a refused change is made again, and a file that could not be attached is chosen again.
    enum ErrorOrigin: Equatable {
        /// A read of the conversation.
        case server
        /// A sync consistency warning (`suspect-empty`) on an already-loaded conversation.
        case syncWarning
        /// A change the member asked for that the server refused.
        case request
        /// The send, by request id, that could not be delivered.
        case send(String)
        /// Work on this device: a file too large, a photo that would not load.
        case local
        /// An attachment upload that failed in the core.
        case attachment

        /// A later read of the conversation that works clears it.
        var answeredByRead: Bool {
            switch self {
            case .server, .syncWarning, .send: true
            case .request, .local, .attachment: false
            }
        }
    }
}

/// A send this pane started, until the core shows it (then its row is the core's).
struct PendingSend: Identifiable, Equatable {
    struct DraftSnapshot: Equatable {
        let text: String
        let mentions: [TaskMention]
        let models: [ModelMention]
        let commands: [AgentCommand]
        let outgoing: String
        let versionAfterClear: Int
    }

    let id = UUID().uuidString.lowercased()
    let text: String
    /// The names of the draft's files it carries.
    let files: [String]
    /// Locations of the catalog skills the text names, sent as the desktop `skills` field.
    let skills: [String]
    /// The Routine items staged with it.
    let attachedTexts: [DraftText]
    /// The message this send answers.
    let replyToMessageID: String?
    var consumeDraft = true
    /// The composer draft consumed when this send was enqueued, restored if core refuses before enqueueing.
    var draftSnapshot: DraftSnapshot? = nil
}

/// The thread a member chose to reply in. `targetID` is the message they picked; once their first reply is sent it
/// clears, and later replies answer the thread's newest message.
struct ReplyThreadSelection: Equatable {
    let rootID: String
    var targetID: String?
}

/// One file of the draft: what was picked, its tile, and how its upload goes.
struct DraftAttachment: Identifiable, Equatable {
    enum State: Equatable {
        case uploading
        case failed(String)
        case ready
    }

    let id: String
    let file: AttachmentPayload
    /// A small JPEG for a photo's tile.
    let thumbnail: Data?
    var state: State = .uploading

    var isImage: Bool { file.contentType.hasPrefix("image/") }
}

/// What is attached: the file's name, type and contents.
struct AttachmentPayload: Equatable, Sendable {
    let filename: String
    let contentType: String
    let data: Data
}

/// Text another surface placed at the end of the draft, which the composer reveals once.
/// A Routine item staged for the next message.
struct DraftText: Identifiable, Equatable {
    let id = UUID().uuidString
    let attached: ChatAttachedText
}

struct DraftFill: Equatable {
    let id = UUID()
    let inserted: String
    let at = ContinuousClock.now

    /// Whether `draft` still ends with the filled text, and the fill is recent enough to reveal.
    func applies(to draft: String, now: ContinuousClock.Instant = .now) -> Bool {
        draft.hasSuffix(inserted) && now - at < .seconds(4)
    }
}
