import Foundation

// Router Chat threads as the client core's `chatView` (a root message's `threadSummary`), `routerThreads` and
// `routerThreadMessages` topics give them (`@comma/core` router-threads.ts), read into Swift values. A thread is no
// conversation of its own: it is a root message of the Router chat and the replies the server threaded under it.

/// Whether the Router chat's main timeline shows only thread roots (`main`) or every message (`all`).
enum ChatThreadScope: String, Sendable {
    case main, all
}

/// Someone who wrote in a thread, newest first, as the server bounds them (at most 8).
struct ChatThreadParticipant: Sendable, Equatable, Hashable {
    /// `user`, `agent` or `system`.
    let actorType: String
    let userID: String?
    let agentID: String?
    let name: String?
    let platformSource: String?

    var isAgent: Bool { actorType != "user" }

    init(actorType: String, userID: String? = nil, agentID: String? = nil, name: String? = nil, platformSource: String? = nil) {
        self.actorType = actorType; self.userID = userID; self.agentID = agentID; self.name = name
        self.platformSource = platformSource
    }

    init?(_ json: NSDictionary) {
        guard let actorType = json.string("actorType") else { return nil }
        self.init(actorType: actorType, userID: json.string("userId"), agentID: json.string("agentId"),
                  name: json.string("authorName"), platformSource: json.string("platformSource"))
    }
}

/// One thread's summary: how many replies, the newest one, who wrote, and this account's read and mute state.
struct ChatThreadSummary: Sendable, Equatable {
    let rootMessageID: String
    let rootSeq: Int
    let rootPreview: String?
    let rootActorType: String?
    let rootPlatformSource: String?
    let rootCreatedAt: Double?
    let replyCount: Int
    let lastReplySeq: Int
    let lastReplyMessageID: String
    /// Milliseconds since 1970.
    let lastReplyAt: Double
    let lastReplyPreview: String?
    let lastReplyActorType: String?
    let lastReplyPlatformSource: String?
    let participants: [ChatThreadParticipant]
    /// The newest reply asks a question or waits for an approval.
    let hasPendingCard: Bool
    let unread: Bool
    let muted: Bool
    let readSeq: Int
    /// The Task the thread started, when there is one.
    let taskTitle: String?
    let taskConversationID: String?

    init?(_ json: NSDictionary?) {
        guard let json, let root = json.string("rootMessageId"), let last = json.string("lastReplyMessageId") else { return nil }
        rootMessageID = root
        rootSeq = json.int("rootSeq") ?? 0
        rootPreview = json.string("rootPreview")
        rootActorType = json.string("rootActorType")
        rootPlatformSource = json.string("rootPlatformSource")
        rootCreatedAt = json.double("rootCreatedAt")
        replyCount = max(0, json.int("replyCount") ?? 0)
        lastReplySeq = json.int("lastReplySeq") ?? 0
        lastReplyMessageID = last
        lastReplyAt = json.double("lastReplyAt") ?? 0
        lastReplyPreview = json.string("lastReplyPreview")
        lastReplyActorType = json.string("lastReplyActorType")
        lastReplyPlatformSource = json.string("lastReplyPlatformSource")
        participants = json.objects("participants").compactMap(ChatThreadParticipant.init)
        hasPendingCard = json.bool("hasPendingCard")
        unread = json.bool("unread")
        muted = json.bool("muted")
        readSeq = json.int("readSeq") ?? 0
        taskTitle = json.trimmed("taskTitle") ?? json.trimmed("task_title")
        taskConversationID = json.trimmed("taskConversationId") ?? json.trimmed("task_conversation_id")
    }

    /// When the newest reply came.
    var lastReplyDate: Date { Date(timeIntervalSince1970: lastReplyAt / 1000) }
    /// The newest reply as one line, with nothing but a single space between words.
    var lastReplyLine: String? {
        lastReplyPreview.map { ChatTranscriptModel.quote($0, limit: 200) }.flatMap { $0.isEmpty ? nil : $0 }
    }
    var rootLine: String? {
        rootPreview.map { ChatTranscriptModel.quote($0, limit: 200) }.flatMap { $0.isEmpty ? nil : $0 }
    }
}

/// The `routerThreads` topic: the Router chat's threads with replies, newest reply first.
struct RouterThreadsList: Sendable, Equatable {
    enum Status: String, Sendable { case loading, ready, error }
    var status: Status = .loading
    var items: [ChatThreadSummary] = []
    var hasMore = false
    var loadingMore = false
    var unreadThreadCount = 0
    var threadsIndexed = true
    var error: String?

    static func read(_ value: Any?) -> RouterThreadsList {
        guard let json = value as? NSDictionary else { return RouterThreadsList() }
        var list = RouterThreadsList()
        list.status = json.string("status").flatMap(Status.init(rawValue:)) ?? .loading
        list.items = json.objects("items").compactMap(ChatThreadSummary.init)
        list.hasMore = json.bool("hasMore")
        list.loadingMore = json.bool("loadingMore")
        list.unreadThreadCount = max(0, json.int("unreadThreadCount") ?? 0)
        list.threadsIndexed = json.optionalBool("threadsIndexed") ?? true
        list.error = json.string("error")
        return list
    }
}

/// The `routerThreadMessages` topic: one thread's root, its replies, sends under way and the reply streaming into it.
struct RouterThreadDetail: Sendable {
    enum Status: String, Sendable { case loading, ready, error, notFound = "not-found" }
    var status: Status = .loading
    var root: ChatItem?
    var summary: ChatThreadSummary?
    /// The replies in seq order, then sends under way, then at most one streaming reply; the root is not among them.
    var timeline: [ChatEntry] = []
    var hasOlder = false
    var loadingOlder = false
    /// The thread composer's draft as the core keeps it.
    var draft = ""
    var error: String?

    var replies: [ChatItem] { timeline.compactMap { if case .message(_, let item) = $0 { item } else { nil } } }
    /// The newest committed message of the thread, which marks it read.
    var newestSeq: Int { max(replies.last?.seq ?? 0, summary?.lastReplySeq ?? 0, root?.seq ?? 0) }
}

/**
 * Reads `routerThreadMessages` values on the core client's queue. The replies go through the same reader as the
 * conversation's (`ChatViewReader`), so a reply reads as it does in the main chat, and a message the topic did not
 * change is not read again.
 */
final class RouterThreadReader: @unchecked Sendable {
    private let messages = ChatViewReader()
    private let root = ChatViewReader()

    func read(_ value: Any?) -> RouterThreadDetail {
        guard let json = value as? NSDictionary else { return RouterThreadDetail() }
        var detail = RouterThreadDetail()
        detail.status = json.string("status").flatMap(RouterThreadDetail.Status.init(rawValue:)) ?? .loading
        let rootJSON = json.object("root")
        let rootID = rootJSON?.string("messageId")
        if let rootJSON {
            detail.root = root.read(["revision": 0, "state": ["serverMessages": [rootJSON], "status": "ready"]] as NSDictionary)
                .timeline.lazy.compactMap { if case .message(_, let item) = $0 { item } else { nil } }.first
        }
        detail.summary = ChatThreadSummary(json.object("summary"))
        var state: [String: Any] = [
            "serverMessages": (json.array("messages") ?? []).filter { ($0 as? NSDictionary)?.string("messageId") != rootID },
            "pending": json.array("pending") ?? [],
            "status": "ready",
        ]
        if let draft = json.object("assistantDraft") { state["assistantDraft"] = draft }
        detail.timeline = messages.read(["revision": 0, "state": state] as NSDictionary).timeline
        detail.hasOlder = json.bool("hasOlder")
        detail.loadingOlder = json.bool("loadingOlder")
        detail.draft = json.text("draft") ?? ""
        detail.error = json.string("error")
        return detail
    }
}
