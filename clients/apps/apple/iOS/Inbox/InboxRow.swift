import SwiftUI
import CommaCore

/// An Inbox Task row, as every Inbox row: the unread dot, who it is from with its status on their corner, and its
/// lines (`InboxItem.task`). The press surface appears on touch-down; the action runs on touch-up.
struct InboxRow: View {
    let task: TaskSummary
    let unread: Bool
    let pinned: Bool
    var context: InboxRowContext? = nil
    /// Reads people's photos; without it, their initials.
    var store: CommaStore? = nil
    /// The member: their User id and name, for their own face.
    var own: (id: String?, name: String?) = (nil, nil)
    /// Someone's name and photo by their User id.
    var face: (String) -> (name: String, avatar: NSDictionary?)? = { _ in nil }
    let action: () -> Void

    var body: some View {
        let date = InboxProjection.date(of: task)
        Button(action: action) {
            InboxItemLabel(item: InboxItem.task(task, unread: unread, pinned: pinned, context: context, own: own, face: face),
                           store: store)
        }
        .buttonStyle(InboxRowButtonStyle(unread: unread))
        .accessibilityLabel(Text(verbatim: Self.spoken(task: task, context: context, unread: unread)))
        .accessibilityValue(Text(verbatim: details(date: date)))
        .accessibilityIdentifier("inbox-" + task.id)
    }

    /// What VoiceOver reads first: unread, then the row's lines as they show.
    static func spoken(task: TaskSummary, context: InboxRowContext?, unread: Bool) -> String {
        spoken(InboxItem.task(task, unread: unread, pinned: false, context: context, own: (nil, nil)) { _ in nil })
    }

    /// Localized VoiceOver separator between spoken row segments.
    static var accessibilitySeparator: String { String(localized: "inbox_accessibility_separator") }

    /// An Inbox row's lines as VoiceOver reads them: unread, then each line in the order it shows.
    static func spoken(_ item: InboxItem) -> String {
        ([item.unread ? String(localized: "Unread") : nil, item.eyebrow, item.title, item.subtitle, item.footer?.spoken]
            as [String?]).compactMap { $0 }.joined(separator: Self.accessibilitySeparator)
    }

    /// What VoiceOver reads after the title: the status, the Loop's kind on a Loop Task, whether it is pinned,
    /// where it was asked for and when it changed.
    private func details(date: Date) -> String {
        [String(localized: task.bucket.label),
         task.loop?.kind.label,
         pinned ? String(localized: "Pinned") : nil,
         task.origin.flatMap(TaskOrigin.init(rawValue:))?.label,
         date.formatted(.relative(presentation: .named))]
            .compactMap { $0 }.joined(separator: Self.accessibilitySeparator)
    }

    /// The desktop's compact age: "now" under a minute, then whole minutes, hours and days, each rounded.
    static func age(of date: Date, now: Date) -> String {
        let seconds = max(0, now.timeIntervalSince(date))
        if seconds < 60 { return String(localized: "now") }
        let minutes = (seconds / 60).rounded()
        if minutes < 60 { return Duration.seconds(minutes * 60).formatted(.units(allowed: [.minutes], width: .narrow)) }
        let hours = (minutes / 60).rounded()
        if hours < 24 { return Duration.seconds(hours * 3600).formatted(.units(allowed: [.hours], width: .narrow)) }
        return Duration.seconds((hours / 24).rounded() * 86_400).formatted(.units(allowed: [.days], width: .narrow))
    }
}

/// The line under an Inbox row's words, naming where they were written: a Router thread, or a Task.
struct InboxSource: Equatable {
    enum Kind: Equatable { case thread, task }
    let kind: Kind
    let target: String

    var icon: String { kind == .thread ? "central-chat-bubble-7" : "central-people" }
    var label: String {
        switch kind {
        case .thread: String(localized: "inbox_source_thread \(target)")
        case .task: String(localized: "inbox_source_task \(target)")
        }
    }
    var spoken: String { label }
}

/// A source line: a small glyph, then where, all in one quiet colour.
struct InboxSourceLine: View {
    let source: InboxSource

    var body: some View {
        HStack(spacing: 4) {
            CentralIcon(source.icon, size: 12, relativeTo: .footnote).foregroundStyle(CommaTheme.textTertiary)
            // One quiet colour for the whole line, the glyph's.
            Text(verbatim: source.label).foregroundStyle(CommaTheme.textTertiary)
                .font(.footnote).lineLimit(1).truncationMode(.tail)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(verbatim: source.spoken))
    }
}

/// What an Inbox Task row says beyond its title: a member wrote in a Collaborative Task. Who, small above; their
/// words in the title's place; the Task under. Any other Task reads as its title over its Worker's latest line.
enum InboxRowContext: Equatable {
    case collab(speaker: String, text: String, place: String)

    var overline: String? { if case .collab(let speaker, _, _) = self { speaker } else { nil } }
    var text: String? { if case .collab(_, let text, _) = self { text } else { nil } }

    var source: InboxSource {
        switch self {
        case .collab(_, _, let place): InboxSource(kind: .task, target: place)
        }
    }

    /// The context `task` shows: a member's words, if one wrote last. `selfID` is the signed-in member; `name` finds
    /// someone's name by their User id.
    static func of(_ task: TaskSummary, selfID: String?, name: (String) -> String?) -> InboxRowContext? {
        // One line, as the row shows it, so a title that only differs in line breaks or spaces still matches.
        let title = ChatTranscriptModel.quote(task.title, limit: 200)
        if let message = task.latestCollabMessage, let text = oneLine(message.text) {
            let speaker: String
            if let id = message.userID, id == selfID {
                speaker = String(localized: "You")
            } else if let known = message.userName.flatMap(oneLine) ?? message.userID.flatMap(name).flatMap(oneLine) {
                speaker = known
            } else {
                speaker = String(localized: "Someone")
            }
            return .collab(speaker: speaker, text: text, place: title.isEmpty ? String(localized: "Task") : title)
        }
        return nil
    }

    /// `text` on one line with its spaces run together; nil when nothing is left.
    static func oneLine(_ text: String) -> String? {
        let line = ChatTranscriptModel.quote(text, limit: 200)
        return line.isEmpty ? nil : line
    }
}
