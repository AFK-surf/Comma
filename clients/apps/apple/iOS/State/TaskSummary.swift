import CommaCore
import Foundation

/// A Task as the core's `tasks` topic lists it: its facts, and the section its status folds into, as every client shows
/// it (the core says the section; the app does not work it out).
struct TaskSummary: Identifiable, Equatable, Sendable {
    let id: String
    let groupID: String
    let workspaceID: String
    let title: String
    let status: String
    let bucket: TaskBucket
    /// The status is a failure the section `cancelled` folds in.
    let failed: Bool
    let kind: String
    let labels: [String]
    let origin: String?
    let clientPlatform: String?
    /// When it last changed, epoch milliseconds.
    let updatedAt: Double
    /// The version an archive or unarchive names (the server's `updated_at`).
    let archiveVersion: Int?
    let archiveAvailability: ArchiveAvailability?
    /// The version an acceptance of its review names, while it waits for one.
    let reviewVersion: Int?
    /// Its Loop: set on a Loop Task, while the Loop runs it and after it ended.
    let loop: TaskLoop?
    /// The model the Task runs on, when known.
    let model: TaskModelSummary?
    /// Where a Task a station hosts runs; nil for any other.
    let host: TaskHost?
    /// What the core says this Task cannot take (`archive`, `pin`, `share`): not offered.
    let unsupported: Set<String>
    /// A Collaborative Task the member hosts: the User ids of the people it was started with. Empty for any other Task.
    let together: [String]
    /// How many people that Task has now, its host included; `together` names only the first 8. Nil when not said.
    let togetherCount: Int?
    /// For a Task created from an incoming Task Request, the requester's display name.
    let requestedByName: String?
    /// For a Task created from an incoming Task Request, the requester's `sender-avatar` file descriptor.
    let requestedByAvatar: TaskRequesterAvatar?
    /// For a Task started from a Router chat thread, that thread's first message.
    let originThreadPreview: String?
    let originThreadRootMessageID: String?
    /// The newest message a member wrote in a Collaborative Task.
    let latestCollabMessage: CollabLatestMessage?
    /// What the Task's Worker said last, as one line.
    let latestAgentText: String?
    /// The Comma App linked to this build Task, when active and visible to the member.
    let miniApp: TaskMiniApp?
    /// True when this Task's primary deliverable is generating or editing an image.
    let imageGeneration: Bool

    var isTask: Bool { kind == "agent_task" }
    /// Its Loop still runs it: it never waits for a review to accept.
    var scheduled: Bool { loop?.runs == true }
    var canAcceptReview: Bool { isTask && status == "ready_for_review" && (reviewVersion ?? 0) > 0 && !scheduled }
    /// A member can end the Task by hand, a Loop too. The server also refuses Workflow and Triage Tasks.
    var canSetStatus: Bool {
        isTask && !isArchived && ["active", "ready_for_review", "escalated"].contains(status) && archiveVersion != nil
    }
    var isArchived: Bool { bucket == .archived }
    /// The section a list shows it in: an archived Task keeps the one it was archived from.
    let listBucket: TaskBucket
    var updatedDate: Date? { updatedAt > 0 ? Date(wireTimestamp: updatedAt) : nil }

    /// A row that stands in for a Task while the list loads. Its status is not known, so it shows In progress, standing
    /// still.
    init(placeholder id: String, title: String) {
        self.id = id
        groupID = ""; workspaceID = ""; self.title = title; status = ""; bucket = .inProgress; listBucket = .inProgress
        failed = false; kind = "agent_task"; labels = []; origin = nil; clientPlatform = nil; updatedAt = 0
        archiveVersion = nil; archiveAvailability = nil; reviewVersion = nil; loop = nil; model = nil; host = nil
        unsupported = []; together = []; togetherCount = nil; requestedByName = nil; requestedByAvatar = nil
        originThreadPreview = nil; originThreadRootMessageID = nil; latestCollabMessage = nil; latestAgentText = nil
        miniApp = nil; imageGeneration = false
    }

    init?(_ item: NSDictionary) {
        guard let id = item.string("conversationId"), let group = item.string("groupId") else { return nil }
        self.id = id
        groupID = group
        workspaceID = item.text("workspaceId") ?? ""
        title = item.text("title") ?? ""
        status = item.text("status") ?? ""
        bucket = TaskBucket(section: item.string("statusBucket"))
        failed = item.bool("statusFailed")
        kind = item.text("kind") ?? "agent_task"
        labels = item.strings("labels")
        origin = item.string("origin")
        clientPlatform = item.string("clientPlatform")
        updatedAt = item.double("updatedAt") ?? 0
        archiveVersion = item.int("archiveVersion")
        archiveAvailability = item.object("archiveAvailability").map {
            ArchiveAvailability(allowed: $0.bool("allowed"), reason: $0.string("reason"))
        }
        reviewVersion = item.int("reviewVersion")
        loop = TaskLoop(item.object("loop"))
        model = TaskModelSummary(item.object("model"))
        host = item.object("host").map(TaskHost.init)
        unsupported = Set(item.strings("unsupported"))
        together = item.strings("together")
        togetherCount = item.int("togetherCount")
        let requestedBy = item.object("requestedBy")
        requestedByName = requestedBy?.string("name")
        requestedByAvatar = TaskRequesterAvatar(requestedBy?.object("avatar"))
        originThreadPreview = item.trimmed("originThreadPreview") ?? item.trimmed("origin_thread_preview")
        originThreadRootMessageID = item.trimmed("originThreadRootMessageId") ?? item.trimmed("origin_thread_root_message_id")
        latestCollabMessage = CollabLatestMessage(item.object("latestCollabMessage") ?? item.object("latest_collab_message"))
        latestAgentText = item.trimmed("latestAgentText") ?? item.trimmed("latest_agent_text")
        miniApp = TaskMiniApp(item.object("miniApp") ?? item.object("mini_app"))
        imageGeneration = item.bool("imageGeneration") || item.bool("image_generation")
        listBucket = bucket
    }

    /// A Task as the core's summaries have it (the server's summary): `taskSummaries` with the section its status folds
    /// into, `archivedTasks` with the section it was archived from.
    init?(summary item: NSDictionary) {
        guard let id = item.string("id"), let group = item.string("group_id") else { return nil }
        self.id = id
        groupID = group
        workspaceID = ""
        title = item.text("title") ?? ""
        status = item.text("status") ?? ""
        let archived = item.string("archived_from_bucket")
        bucket = archived != nil ? .archived : TaskBucket(section: item.string("status_bucket"))
        listBucket = archived.map { TaskBucket(section: $0) } ?? bucket
        failed = item.bool("status_failed")
        kind = item.text("kind") ?? "agent_task"
        labels = item.strings("labels")
        origin = item.string("origin")
        clientPlatform = item.string("client_platform")
        updatedAt = item.double("updated_at") ?? 0
        archiveVersion = item.int("updated_at")
        archiveAvailability = item.object("archive_availability").map {
            ArchiveAvailability(allowed: $0.bool("allowed"), reason: $0.string("reason"))
        }
        reviewVersion = item.int("review_version") ?? item.int("reviewVersion")
        loop = TaskLoop(item.object("loop"))
        model = TaskModelSummary(item.object("model"))
        host = nil
        unsupported = []
        together = item.strings("together")
        togetherCount = item.int("together_count")
        requestedByName = item.string("requested_by")
        requestedByAvatar = TaskRequesterAvatar(item.object("requested_by_avatar"))
        originThreadPreview = item.trimmed("origin_thread_preview") ?? item.trimmed("originThreadPreview")
        originThreadRootMessageID = item.trimmed("origin_thread_root_message_id") ?? item.trimmed("originThreadRootMessageId")
        latestCollabMessage = CollabLatestMessage(item.object("latest_collab_message") ?? item.object("latestCollabMessage"))
        latestAgentText = item.trimmed("latest_agent_text") ?? item.trimmed("latestAgentText")
        miniApp = TaskMiniApp(item.object("mini_app") ?? item.object("miniApp"))
        imageGeneration = item.bool("image_generation") || item.bool("imageGeneration")
    }
}

/// The Comma App a build Task creates or updates, projected onto its summary.
struct TaskMiniApp: Equatable, Sendable {
    let appID: String
    let name: String
    let latestVersion: Int

    init(appID: String, name: String, latestVersion: Int) {
        self.appID = appID
        self.name = name
        self.latestVersion = latestVersion
    }

    init?(_ dict: NSDictionary?) {
        guard let dict, let appID = dict.trimmed("appId") ?? dict.trimmed("app_id") else { return nil }
        self.appID = appID
        name = dict.trimmed("name") ?? ""
        latestVersion = dict.int("latestVersion") ?? dict.int("latest_version") ?? 0
    }
}

/// The newest message a member wrote in a Collaborative Task: who wrote it and its words.
struct CollabLatestMessage: Equatable, Sendable {
    let userID: String?
    let userName: String?
    let text: String

    init(userID: String?, userName: String?, text: String) {
        self.userID = userID; self.userName = userName; self.text = text
    }

    /// Reads a message with words, its writer's keys in the core's camelCase or the server's snake_case.
    init?(_ dict: NSDictionary?) {
        guard let dict, let text = dict.trimmed("text") else { return nil }
        self.init(userID: dict.trimmed("userId") ?? dict.trimmed("user_id"),
                  userName: dict.trimmed("userName") ?? dict.trimmed("user_name"), text: text)
    }
}

extension NSDictionary {
    /// The string at `key` without surrounding whitespace; nil when that leaves nothing.
    func trimmed(_ key: String) -> String? {
        let value = (self[key] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        return value?.isEmpty == false ? value : nil
    }
}

/// Sender avatar reference for a Task created from a Task Request (`files.read` `sender-avatar` source).
struct TaskRequesterAvatar: Equatable, Sendable {
    let workspace: String
    let request: String
    let revision: String

    init?(_ dict: NSDictionary?) {
        guard let dict,
              let workspace = dict.string("workspace"), !workspace.isEmpty,
              let request = dict.string("request"), !request.isEmpty,
              let revision = dict.string("revision"), !revision.isEmpty else {
            return nil
        }
        self.workspace = workspace
        self.request = request
        self.revision = revision
    }

    var fileSource: NSDictionary {
        ["source": "sender-avatar", "workspace": workspace, "request": request, "revision": revision]
    }
}

/// The model a Task runs on, as its summary and list carry it.
struct TaskModelSummary: Equatable, Sendable {
    let kind: String
    let name: String?
    let provider: String?
    let vendor: String?

    init?(_ dict: NSDictionary?) {
        guard let dict, let kind = dict.string("kind"), !kind.isEmpty else { return nil }
        self.kind = kind
        self.name = dict.string("name")
        self.provider = dict.string("provider")
        self.vendor = dict.string("vendor")
    }

    var displayName: String? {
        switch kind {
        case "platform":
            return String(localized: "Official model")
        case "catalog":
            return name
        case "runtime":
            return name ?? provider
        default:
            return name
        }
    }

    var resolvedVendor: String? {
        if kind == "platform" { return "comma" }
        if let vendor, !vendor.isEmpty { return vendor }
        switch provider?.lowercased() {
        case "claude": return "anthropic"
        case "codex": return "openai"
        case "gemini": return "google"
        default: return nil
        }
    }
}

/// Where a Task a station hosts runs: its machine as this device knows it.
struct TaskHost: Equatable, Sendable {
    /// The machine's name; nil where this device knows none.
    let machine: String?
    /// Whether the machine is online; nil where this device knows none.
    let online: Bool?

    init(_ host: NSDictionary) {
        let machine = host.object("machine")
        self.machine = machine?.string("name")
        online = machine?["online"] as? Bool
    }
}

extension TaskBucket {
    /// The section the core names (`taskStatusBucket` in `@comma/i18n`): `in_progress`, `needs_review` and the rest.
    /// Any other section, such as the retired `backlog`, reads as In progress.
    init(section: String?) {
        switch section {
        case "in_progress": self = .inProgress
        case "loops": self = .loops
        case "needs_review": self = .needsReview
        case "done": self = .done
        case "cancelled": self = .cancelled
        case "archived": self = .archived
        default: self = .inProgress
        }
    }
}
