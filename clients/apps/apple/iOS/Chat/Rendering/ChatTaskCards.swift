import SwiftUI
import CommaCore

/// A Task presented under a chat message (either as an individual card for 1–2 Tasks
/// or as a row inside the compact list card for 3+ Tasks).
struct ChatPresentedTask: Equatable, Sendable, Identifiable {
    let conversationID: String
    let groupID: String?
    let title: String?
    let bucket: TaskBucket?

    var id: String { conversationID }
}

/// How a message presents its output Tasks below its prose.
struct ChatTaskPresentation: Equatable, Sendable {
    enum Mode: Equatable, Sendable { case cards, list }
    let mode: Mode
    let tasks: [ChatPresentedTask]
}

enum ChatTaskPresentations {
    static let listThreshold = 3

    private static let trivialSeparators = CharacterSet.whitespacesAndNewlines
        .union(CharacterSet(charactersIn: ".,;:!?·•-–—()[]【】、，。；："))

    /// Computes each message's Task presentation in transcript order, matching `@comma/core`'s
    /// `messageTaskPresentations`:
    /// - 1–2 Tasks → `.cards`
    /// - 3+ Tasks (block-level `agent_task` refs, newly announced inline Tasks, or 3+ inline Tasks) → `.list`
    static func compute(for rows: [ChatRow]) -> [String: ChatTaskPresentation] {
        var result: [String: ChatTaskPresentation] = [:]
        var seen = Set<String>()

        for row in rows {
            guard let message = row.message else { continue }
            let announces = !message.isUser || message.messageType == "quick_chat"
            guard announces else { continue }

            var blockTasks: [ChatPresentedTask] = []
            var blockIDs = Set<String>()
            for ref in message.refs {
                guard ref.kind == "agent_task", !ref.conversationID.isEmpty,
                      blockIDs.insert(ref.conversationID).inserted else { continue }
                let bucket = ref.status.map { TaskBucket(section: Self.statusSection($0)) }
                blockTasks.append(ChatPresentedTask(
                    conversationID: ref.conversationID,
                    groupID: ref.groupID,
                    title: ref.title,
                    bucket: bucket
                ))
            }

            var inlineTasks: [ChatPresentedTask] = []
            var inlineIDs = Set<String>()
            for part in message.parts {
                guard case .task(let id, let groupID, let title, let section, let unavailable) = part,
                      !unavailable, let id, !id.isEmpty,
                      inlineIDs.insert(id).inserted else { continue }
                inlineTasks.append(ChatPresentedTask(
                    conversationID: id,
                    groupID: groupID,
                    title: title,
                    bucket: section.map { TaskBucket(section: $0) }
                ))
            }

            var presented = blockTasks
            var presentedIDs = blockIDs
            let includeAllInline = inlineTasks.count >= listThreshold
            let listedInlineIDs: Set<String> = if !includeAllInline, !inlineTasks.isEmpty, let tree = message.markdown?.array {
                pureListedInlineTaskIDs(tree: tree, parts: message.parts)
            } else {
                []
            }

            for task in inlineTasks
            where (includeAllInline || listedInlineIDs.contains(task.conversationID) || !seen.contains(task.conversationID))
                && presentedIDs.insert(task.conversationID).inserted {
                presented.append(task)
            }

            if !presented.isEmpty {
                result[message.id] = ChatTaskPresentation(
                    mode: presented.count >= listThreshold ? .list : .cards,
                    tasks: presented
                )
            }

            seen.formUnion(blockIDs)
            seen.formUnion(inlineIDs)
        }

        return result
    }

    /// Removes top-level bare inline-task bullet lists (or bare 2+ task paragraphs) whose items
    /// contain no prose beyond the presented Task chips already rendered below.
    static func stripRedundantInlineTaskLists(tree: NSArray, parts: [ChatPart], listedIDs: Set<String>) -> NSArray {
        guard !listedIDs.isEmpty else { return tree }
        var keyToTaskID: [String: String] = [:]
        for (index, part) in parts.enumerated() {
            if case .task(let id, _, _, _, let unavailable) = part, !unavailable, let id, !id.isEmpty {
                keyToTaskID["element-" + String(index, radix: 36)] = id
            }
        }
        guard !keyToTaskID.isEmpty else { return tree }

        var kept: [Any] = []
        var changed = false
        for node in tree {
            if isPureListedTaskList(node, keyToTaskID: keyToTaskID, listedIDs: listedIDs)
                || isPureMultiTaskParagraph(node, keyToTaskID: keyToTaskID, listedIDs: listedIDs) {
                changed = true
                continue
            }
            kept.append(node)
        }
        return changed ? kept as NSArray : tree
    }

    /// Returns inline Task IDs appearing in top-level bare Task bullet lists (1+ items) or bare
    /// multi-Task paragraphs (2+ items) so repeated lists of existing Tasks never stay inline.
    static func pureListedInlineTaskIDs(tree: NSArray, parts: [ChatPart]) -> Set<String> {
        var keyToTaskID: [String: String] = [:]
        var allInlineIDs = Set<String>()
        for (index, part) in parts.enumerated() {
            if case .task(let id, _, _, _, let unavailable) = part, !unavailable, let id, !id.isEmpty {
                keyToTaskID["element-" + String(index, radix: 36)] = id
                allInlineIDs.insert(id)
            }
        }
        guard !keyToTaskID.isEmpty else { return [] }
        var out = Set<String>()
        for node in tree {
            if isPureListedTaskList(node, keyToTaskID: keyToTaskID, listedIDs: allInlineIDs)
                || isPureMultiTaskParagraph(node, keyToTaskID: keyToTaskID, listedIDs: allInlineIDs) {
                collectInlineTaskIDs(node, keyToTaskID: keyToTaskID, into: &out)
            }
        }
        return out
    }

    private static func collectInlineTaskIDs(_ node: Any, keyToTaskID: [String: String], into out: inout Set<String>) {
        guard let arr = node as? NSArray, let kind = arr.firstObject as? String else { return }
        if kind == "comma-inline" {
            let attrs = (arr.count >= 2 ? arr[1] as? NSDictionary : nil)
                ?? (arr.count >= 3 ? arr[2] as? NSDictionary : nil)
            if let key = attrs?["key"] as? String, let taskID = keyToTaskID[key] {
                out.insert(taskID)
            }
            return
        }
        if arr.count >= 2, let kids = arr[1] as? NSArray {
            for child in kids {
                collectInlineTaskIDs(child, keyToTaskID: keyToTaskID, into: &out)
            }
        }
    }

    /// Which avatar identity a compact Task list row renders, matching desktop `TaskListRowAvatar`.
    enum ListAvatarKind: Equatable, Sendable {
        case collaborators(ids: [String], total: Int?)
        case requester(name: String, avatar: TaskRequesterAvatar?)
        case selfUser
        case none
    }

    static func resolvedAvatarKind(summary: TaskSummary?, hasStore: Bool) -> ListAvatarKind {
        guard hasStore else { return .none }
        if let summary, !summary.together.isEmpty {
            return .collaborators(ids: summary.together, total: summary.togetherCount)
        }
        if let summary, summary.origin == "task_request",
           let name = summary.requestedByName, !name.isEmpty {
            return .requester(name: name, avatar: summary.requestedByAvatar)
        }
        return .selfUser
    }

    private static func isPureListedTaskList(_ node: Any, keyToTaskID: [String: String], listedIDs: Set<String>) -> Bool {
        guard let arr = node as? NSArray, arr.count >= 2,
              (arr[0] as? String) == "list",
              let items = arr[1] as? NSArray, items.count > 0 else { return false }
        for item in items {
            guard let li = item as? NSArray, li.count >= 2,
                  (li[0] as? String) == "li",
                  let kids = li[1] as? NSArray, kids.count > 0 else { return false }
            let check = inspectPureListedTasks(kids, keyToTaskID: keyToTaskID, listedIDs: listedIDs)
            if !check.pure || check.taskCount == 0 { return false }
        }
        return true
    }

    private static func isPureMultiTaskParagraph(_ node: Any, keyToTaskID: [String: String], listedIDs: Set<String>) -> Bool {
        guard let arr = node as? NSArray, arr.count >= 2,
              (arr[0] as? String) == "p",
              let kids = arr[1] as? NSArray, kids.count > 0 else { return false }
        let check = inspectPureListedTasks(kids, keyToTaskID: keyToTaskID, listedIDs: listedIDs)
        return check.pure && check.taskCount >= 2
    }

    private static func inspectPureListedTasks(
        _ nodes: NSArray,
        keyToTaskID: [String: String],
        listedIDs: Set<String>
    ) -> (pure: Bool, taskCount: Int) {
        var count = 0
        for node in nodes {
            if let text = node as? String {
                if !text.unicodeScalars.allSatisfy({ trivialSeparators.contains($0) }) {
                    return (false, 0)
                }
                continue
            }
            guard let arr = node as? NSArray, let kind = arr.firstObject as? String else {
                return (false, 0)
            }
            if kind == "comma-inline" {
                let attrs = (arr.count >= 2 ? arr[1] as? NSDictionary : nil)
                    ?? (arr.count >= 3 ? arr[2] as? NSDictionary : nil)
                guard let attrs,
                      let key = attrs["key"] as? String,
                      let taskID = keyToTaskID[key],
                      listedIDs.contains(taskID) else {
                    return (false, 0)
                }
                count += 1
                continue
            }
            if kind == "br" { continue }
            if kind == "p" || kind == "b" || kind == "i" || kind == "s" {
                if arr.count >= 2, let kids = arr[1] as? NSArray {
                    let inner = inspectPureListedTasks(kids, keyToTaskID: keyToTaskID, listedIDs: listedIDs)
                    if !inner.pure { return (false, 0) }
                    count += inner.taskCount
                }
                continue
            }
            return (false, 0)
        }
        return (true, count)
    }

    private static func statusSection(_ status: String) -> String {
        switch status.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "ready_for_review", "needs_review", "escalated": "needs_review"
        case "completed", "done": "done"
        case "cancelled", "canceled", "failed": "cancelled"
        case "archived": "archived"
        default: "in_progress"
        }
    }
}

/// Renders 1–2 output Tasks as individual bordered cards, or 3+ Tasks as one compact bordered list view.
struct ChatTaskCardsView: View {
    let presentation: ChatTaskPresentation
    var store: CommaStore? = nil
    var people: PeopleModel? = nil
    var taskSummary: ((String) -> TaskSummary?)?
    var openTask: ((String) -> Void)?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        switch presentation.mode {
        case .cards:
            VStack(alignment: .leading, spacing: 8) {
                ForEach(presentation.tasks) { item in
                    ChatTaskCardButton(
                        item: item,
                        summary: taskSummary?(item.conversationID),
                        openTask: openTask
                    )
                }
            }
        case .list:
            let card = RoundedRectangle(cornerRadius: 12, style: .continuous)
            VStack(spacing: 0) {
                ForEach(presentation.tasks) { item in
                    ChatTaskListCardRow(
                        item: item,
                        store: store,
                        people: people,
                        summary: taskSummary?(item.conversationID),
                        openTask: openTask
                    )
                }
            }
            .padding(4)
            .background(CommaTheme.cardPrimary, in: card)
            .overlay(card.strokeBorder(CommaTheme.borderPrimary, lineWidth: max(0.5, 1 / displayScale)))
            .accessibilityIdentifier("chat-task-list")
        }
    }
}

private struct ChatTaskCardButton: View {
    let item: ChatPresentedTask
    let summary: TaskSummary?
    var openTask: ((String) -> Void)?
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let bucket = summary?.bucket ?? item.bucket
        let title = summary?.title.isEmpty == false ? summary!.title : (item.title ?? String(localized: "Task"))
        let subtitle: String? = {
            if let summary {
                return summary.progressLabel ?? summary.updatedLabel
            }
            return bucket.map { String(localized: $0.label) }
        }()
        let card = RoundedRectangle(cornerRadius: 12, style: .continuous)

        Button { openTask?(item.conversationID) } label: {
            HStack(alignment: .top, spacing: 10) {
                Group {
                    if let bucket {
                        TaskStatusIcon(bucket: bucket, size: 18, spins: summary != nil && !summary!.isArchived)
                    } else {
                        Image("status-neutral").renderingMode(.template).resizable().interpolation(.high)
                            .foregroundStyle(CommaTheme.sidebarIcon)
                            .frame(width: 18, height: 18)
                    }
                }
                .padding(.top, 2)

                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(bucket == .archived ? CommaTheme.textTertiary : CommaTheme.textPrimary)
                        .lineLimit(2)
                        .multilineTextAlignment(.leading)
                    if let subtitle {
                        Text(subtitle)
                            .font(.footnote)
                            .foregroundStyle(CommaTheme.textQuaternary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(CommaTheme.cardPrimary, in: card)
            .overlay(card.strokeBorder(CommaTheme.borderPrimary, lineWidth: max(0.5, 1 / displayScale)))
            .contentShape(card)
        }
        .buttonStyle(TactileButtonStyle())
        .disabled(openTask == nil)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-task-card-" + item.conversationID)
    }
}

private struct ChatTaskListCardRow: View {
    let item: ChatPresentedTask
    var store: CommaStore? = nil
    var people: PeopleModel? = nil
    let summary: TaskSummary?
    var openTask: ((String) -> Void)?

    var body: some View {
        let bucket = summary?.bucket ?? item.bucket
        let title = summary?.title.isEmpty == false ? summary!.title : (item.title ?? String(localized: "Task"))
        let model = summary?.model
        let avatarKind = ChatTaskPresentations.resolvedAvatarKind(summary: summary, hasStore: store != nil)

        Button { openTask?(item.conversationID) } label: {
            HStack(alignment: .center, spacing: 8) {
                if let bucket {
                    TaskStatusIcon(bucket: bucket, size: 18, spins: summary != nil && !summary!.isArchived)
                } else {
                    Image("status-neutral").renderingMode(.template).resizable().interpolation(.high)
                        .foregroundStyle(CommaTheme.sidebarIcon)
                        .frame(width: 18, height: 18)
                }

                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(bucket == .archived ? CommaTheme.textTertiary : CommaTheme.textPrimary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if model != nil || avatarKind != .none {
                    HStack(spacing: 6) {
                        if let model {
                            WorkerAvatar(vendor: model.resolvedVendor, size: 18)
                        }
                        if let store {
                            rowAvatar(store: store, kind: avatarKind)
                        }
                    }
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 7)
            .frame(minHeight: 36)
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(TaskRowButtonStyle())
        .disabled(openTask == nil)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-task-list-item-" + item.conversationID)
    }

    @ViewBuilder private func rowAvatar(store: CommaStore, kind: ChatTaskPresentations.ListAvatarKind) -> some View {
        switch kind {
        case .collaborators(let ids, let total):
            let selfID = store.session?.user.id
            let faces: [(name: String, source: NSDictionary?)] = ids.compactMap { id in
                if let face = people?.face(id) {
                    return (name: face.name, source: face.avatar)
                }
                if id == selfID, let name = store.memberName, !name.isEmpty {
                    return (name: name, source: nil)
                }
                return (name: String(localized: "Someone"), source: nil)
            }
            if !faces.isEmpty {
                PersonAvatarStack(store: store, people: faces, size: 18, max: 3, ring: CommaTheme.cardPrimary, total: total)
            } else {
                UserAvatar(store: store, size: 18)
            }
        case .requester(let name, let avatar):
            PersonAvatar(store: store, name: name, source: avatar?.fileSource, size: 18)
        case .selfUser:
            UserAvatar(store: store, size: 18)
        case .none:
            EmptyView()
        }
    }
}
