import Foundation
import Observation

/**
 * The Router chat's threads with replies, as the Inbox's Threads lists them: the core's `routerThreads` topic for the
 * active Workspace's Router chat, and the `routerThreads.*` calls on its rows. Following another Workspace's chat lets
 * the one before go, so no row, unread count or action crosses Workspaces.
 */
@MainActor @Observable
final class RouterThreadsModel {
    /// The Workspace's Router chat the list is for.
    struct Chat: Equatable {
        let workspaceID: String
        let groupID: String
        let conversationID: String
    }

    private(set) var chat: Chat?
    private(set) var list = RouterThreadsList()
    var unreadOnly = false {
        didSet { if unreadOnly != oldValue { restart() } }
    }
    @ObservationIgnored private weak var store: CommaStore?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var boundary = 0

    var unreadThreadCount: Int { list.unreadThreadCount }
    var hasUnread: Bool { list.unreadThreadCount > 0 }

    /// Follows `chat`'s threads, with Unread only as `unreadOnly` for a new chat; nil lets them go.
    func follow(_ next: Chat?, store: CommaStore, unreadOnly keep: Bool = false) {
        self.store = store
        guard next != chat || watch == nil else { return }
        let changed = next != chat
        chat = next
        if changed { list = RouterThreadsList() }
        // A new chat starts with the Unread only its owner asks for; setting it follows the chat.
        if changed && unreadOnly != keep { unreadOnly = keep } else { restart() }
    }

    func stop() {
        watch?.cancel(); watch = nil
        chat = nil
        list = RouterThreadsList()
    }

    private func restart() {
        watch?.cancel(); watch = nil
        guard let chat, let store else { return }
        boundary = store.boundaryToken
        var topic = params(chat)
        topic["topic"] = "routerThreads"
        topic["unreadOnly"] = unreadOnly ? "true" : ""
        topic["includeMuted"] = ""
        topic["platform"] = ""
        let updates = store.core.subscribe(topic, read: RouterThreadsList.read)
        let following = chat
        watch = Task { [weak self] in
            for await value in updates {
                guard let self, self.chat == following, store.isCurrent(self.boundary) else { return }
                switch value {
                case .value(let next): if next != self.list { self.list = next }
                case .failed(let error):
                    self.list.status = .error
                    self.list.error = error.localizedDescription
                }
            }
        }
    }

    private func params(_ chat: Chat) -> [String: Any] {
        ["workspace": chat.workspaceID, "group": chat.groupID, "conversation": chat.conversationID]
    }

    /// The route that pushes thread `rootID`.
    func route(_ rootID: String) -> RouterThreadRoute? {
        chat.map { RouterThreadRoute(workspaceID: $0.workspaceID, groupID: $0.groupID, conversationID: $0.conversationID, rootID: rootID) }
    }

    // MARK: Calls

    func refresh() async {
        guard let chat, let store else { return }
        var params = params(chat)
        if unreadOnly { params["unreadOnly"] = true }
        _ = try? await store.core.call("routerThreads.refresh", params)
    }

    func loadMore() {
        guard let chat, let store, list.hasMore, !list.loadingMore else { return }
        var params = params(chat)
        if unreadOnly { params["unreadOnly"] = true }
        Task { _ = try? await store.core.call("routerThreads.loadMore", params) }
    }

    func markRead(_ thread: ChatThreadSummary) {
        perform("routerThreads.markRead", thread, ["readSeq": thread.lastReplySeq], readsUnread: true)
    }

    func markUnread(_ thread: ChatThreadSummary) {
        perform("routerThreads.markRead", thread, ["unread": true])
    }

    func setMuted(_ thread: ChatThreadSummary, _ muted: Bool) {
        // A muted thread no longer counts as unread.
        perform("routerThreads.setMuted", thread, ["muted": muted], readsUnread: muted)
    }

    func markAllRead() {
        guard let chat, let store else { return }
        let boundary = boundary
        let params = params(chat)
        Task {
            do {
                _ = try await store.core.call("routerThreads.markAllRead", params)
                store.router.threadsReadChanged()
            } catch { store.present(error, boundary: boundary) }
        }
    }

    /// Calls `call` on `thread`; once it succeeds, `readsUnread` has the Router's unread count and the badge read again.
    private func perform(_ call: String, _ thread: ChatThreadSummary, _ extra: [String: Any], readsUnread: Bool = false) {
        guard let chat, let store else { return }
        var params = params(chat)
        params["rootMessageId"] = thread.rootMessageID
        params.merge(extra) { _, new in new }
        let boundary = boundary
        Task {
            do {
                _ = try await store.core.call(call, params)
                if readsUnread { store.router.threadsReadChanged() }
            } catch { store.present(error, boundary: boundary) }
        }
    }
}
