import Foundation
import Observation

/**
 * One Router chat thread while its page is open: the core's `routerThreadMessages` topic and the `routerThreads.*`
 * calls for it. The core keeps the thread (its replies, older pages, the reply streaming into it, sends under way and
 * the composer's draft); the page shows the topic and passes on what the member does.
 */
@MainActor @Observable
final class RouterThreadModel {
    let route: RouterThreadRoute
    private(set) var detail = RouterThreadDetail()
    var draftText = "" {
        didSet { if draftText != oldValue { scheduleDraftSave() } }
    }
    /// The member marked the thread unread here: it is not read again until a newer reply comes or the page reopens.
    private(set) var heldUnread = false

    @ObservationIgnored private weak var store: CommaStore?
    @ObservationIgnored private var watch: Task<Void, Never>?
    @ObservationIgnored private var draftSave: Task<Void, Never>?
    @ObservationIgnored private var draftRestored = false
    @ObservationIgnored private var readSent = 0
    @ObservationIgnored private var heldAt = 0
    @ObservationIgnored private var boundary = 0
    /// The page is on screen with the app in front: replies shown count as read.
    @ObservationIgnored private var viewing = false

    init(route: RouterThreadRoute, store: CommaStore) {
        self.route = route
        self.store = store
    }

    private var target: [String: Any] {
        ["workspace": route.workspaceID, "group": route.groupID, "conversation": route.conversationID,
         "rootMessageId": route.rootID]
    }

    var summary: ChatThreadSummary? { detail.summary }
    var replyCount: Int { max(detail.summary?.replyCount ?? 0, detail.replies.count) }
    var muted: Bool { detail.summary?.muted ?? false }
    var canSend: Bool { !draftText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && store?.session != nil }

    // MARK: Lifecycle

    func open() {
        guard watch == nil, let store else { return }
        boundary = store.boundaryToken
        var topic = target
        topic["topic"] = "routerThreadMessages"
        let reader = RouterThreadReader()
        let updates = store.core.subscribe(topic, read: reader.read)
        watch = Task { [weak self] in
            for await value in updates {
                guard let self, let store = self.store, store.isCurrent(self.boundary) else { return }
                if case .value(let next) = value { self.install(next) }
            }
        }
    }

    func close() {
        flushDraft()
        watch?.cancel(); watch = nil
        viewing = false
    }

    /// The page is shown (or not) to the member; while it is, the replies it shows are read.
    func setViewing(_ visible: Bool) {
        viewing = visible
        if visible { markRead() }
    }

    private func install(_ next: RouterThreadDetail) {
        detail = next
        if !draftRestored, next.status != .loading {
            draftRestored = true
            if draftText.isEmpty { draftText = next.draft }
        }
        if heldUnread, next.newestSeq > heldAt { heldUnread = false }
        markRead()
    }

    // MARK: Read state

    /// Reads the thread up to its newest reply, once per newer reply, and only for a thread that is unread. A thread
    /// with no reply yet (just opened to write the first) has nothing to read.
    private func markRead() {
        guard viewing, !heldUnread, detail.status == .ready, let store,
              let summary = detail.summary, summary.replyCount > 0 else { return }
        let seq = detail.newestSeq
        guard seq > readSent, summary.unread || seq > summary.readSeq else { return }
        let previous = readSent
        readSent = seq
        var params = target
        params["readSeq"] = seq
        Task { [weak self] in
            do {
                _ = try await store.core.call("routerThreads.markRead", params)
                store.router.threadsReadChanged()
            } catch {
                // Not read after all: the next value of the thread tries again.
                guard let self, self.readSent == seq else { return }
                self.readSent = previous
            }
        }
    }

    func markUnread() {
        guard let store else { return }
        heldUnread = true
        heldAt = detail.newestSeq
        readSent = 0
        var params = target
        params["unread"] = true
        Task { _ = try? await store.core.call("routerThreads.markRead", params) }
    }

    func setMuted(_ muted: Bool) {
        guard let store else { return }
        var params = target
        params["muted"] = muted
        Task {
            do {
                _ = try await store.core.call("routerThreads.setMuted", params)
                // A muted thread no longer counts as unread.
                if muted { store.router.threadsReadChanged() }
            } catch { store.present(error, boundary: boundary) }
        }
    }

    // MARK: Replies

    func loadOlder() {
        guard detail.hasOlder, !detail.loadingOlder, let store else { return }
        let params = target
        Task { _ = try? await store.core.call("routerThreads.loadOlder", params) }
    }

    /// Sends the draft into the thread. The core shows it at once as a send under way; a refused send gives the words
    /// back to the composer.
    func send() {
        let text = draftText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, let store else { return }
        draftSave?.cancel(); draftSave = nil
        draftText = ""
        var params = target
        params["text"] = text
        params["clientRequestId"] = UUID().uuidString.lowercased()
        let boundary = boundary
        Task { [weak self] in
            do { _ = try await store.core.call("routerThreads.send", params) }
            catch {
                guard let self, store.isCurrent(boundary) else { return }
                if self.draftText.isEmpty { self.draftText = text }
                store.present(error, boundary: boundary)
            }
        }
    }

    // MARK: Draft

    private func scheduleDraftSave() {
        draftSave?.cancel()
        draftSave = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard !Task.isCancelled else { return }
            self?.flushDraft()
        }
    }

    private func flushDraft() {
        draftSave?.cancel(); draftSave = nil
        guard let store, draftRestored, draftText != detail.draft else { return }
        var params = target
        params["draft"] = draftText
        Task { _ = try? await store.core.call("routerThreads.setDraft", params) }
    }
}
