import SwiftUI

/// The line under a Router chat root whose replies are folded: how many replies, then when the newest came, or an
/// orange Unread while one is unread. A Router chat has only the Router and the user, so it shows no faces; a chat with more people passes
/// `showParticipants` to lead with who wrote. A reply on its way shows here as it streams. No frame of its own: it sits 4pt under its
/// bubble, and a clear hit area at least 44pt high takes in the bubble's bottom edge and the room below the line, never
/// the next row: the transcript starts that row `spacingAfter` below the line's laid-out end.
struct ThreadReplyBar: View {
    let store: CommaStore
    let state: ThreadBarState
    var showParticipants: Bool = false
    let open: () -> Void

    private static let avatar: CGFloat = 16
    /// The clear hit area above the line, over the bubble's bottom edge, and below it, which makes up the 44pt with
    /// the line (19pt at the default text size).
    static let slackAbove: CGFloat = 10
    static let slackBelow: CGFloat = 15
    /// The line sits this far under its bubble, inside the row's 6pt spacing.
    static let gapAbove: CGFloat = 4
    /// The room the line keeps below itself in layout; the next row is `spacingAfter` further on.
    static let roomBelow: CGFloat = 3
    /// The transcript's spacing after a row with a bar: with `roomBelow`, it holds the hit area below the line.
    static let spacingAfter: CGFloat = slackBelow - roomBelow

    var body: some View {
        let unread = marksUnread
        Button(action: open) {
            HStack(alignment: .center, spacing: 6) {
                if showParticipants {
                    ThreadParticipants(store: store, participants: participants, size: Self.avatar,
                                       ring: CommaTheme.bgPrimary, overlap: 4)
                }
                if state.replyCount > 0 {
                    Text("\(state.replyCount) replies")
                        .font(.footnote.weight(.medium).monospacedDigit())
                        .foregroundStyle(unread ? CommaTheme.textPrimary : CommaTheme.textSecondary)
                        .layoutPriority(1)
                }
                Group {
                    switch trail {
                    case .replying: Text("Replying…")
                    case .waiting: Text("Waiting for you")
                    case .age(let date):
                        TimelineView(.everyMinute) { context in Text(InboxRow.age(of: date, now: context.date)) }
                    case .none: EmptyView()
                    }
                }
                .font(.footnote.monospacedDigit())
                .foregroundStyle(CommaTheme.textTertiary)
                if unread {
                    HStack(spacing: 4) {
                        Circle().fill(CommaTheme.threadUnread).frame(width: 6, height: 6)
                        Text("Unread").font(.footnote.weight(.medium))
                    }
                    .foregroundStyle(CommaTheme.threadUnread)
                    // A narrow line cuts the words before it, never Unread.
                    .fixedSize()
                }
            }
            .lineLimit(1)
            // Hugs its words, but a narrow screen or a large text size cuts the age rather than the screen's edge.
            .fixedSize(horizontal: false, vertical: true)
            .padding(.top, Self.slackAbove).padding(.bottom, Self.slackBelow)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(scale: 0.97))
        // The hit area takes little room: the line is laid out `gapAbove` under its bubble (inside the row's 6pt
        // spacing) and keeps `roomBelow` under itself.
        .padding(.top, -Self.slackAbove - (6 - Self.gapAbove)).padding(.bottom, Self.roomBelow - Self.slackBelow)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText)
        .accessibilityHint(Text("Opens the thread"))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("threadReplyBar-" + state.rootID)
    }

    /// What follows the reply count: the reply on its way, a question waiting, or the newest reply's age while
    /// nothing is unread.
    enum Trail: Equatable { case replying, waiting, age(Date), none }

    var trail: Trail {
        if state.streaming != nil { return .replying }
        guard let summary = state.summary else { return .none }
        if summary.hasPendingCard { return .waiting }
        return marksUnread ? .none : .age(summary.lastReplyDate)
    }

    /// An unread, unmuted thread ends its line with an orange Unread, unless a reply is streaming in.
    var marksUnread: Bool {
        state.streaming == nil && state.summary?.unread == true && state.summary?.muted != true
    }

    /// The newest reply as one line, or the reply streaming in.
    private var previewLine: String? {
        if let streaming = state.streaming {
            let line = ChatTranscriptModel.quote(streaming, limit: 200)
            return line.isEmpty ? nil : line
        }
        return state.summary?.lastReplyLine
    }

    /// The Router speaks first while it replies; a thread with no summary yet is the Router's.
    private var participants: [ChatThreadParticipant] {
        var list = state.summary?.participants ?? []
        if state.streaming != nil, !(list.first?.isAgent ?? false) {
            list.insert(ChatThreadParticipant(actorType: "agent"), at: 0)
        }
        return list.isEmpty ? [ChatThreadParticipant(actorType: "agent")] : list
    }

    private var accessibilityText: Text {
        var parts: [Text] = []
        if state.summary?.unread == true, state.summary?.muted != true { parts.append(Text("Unread")) }
        if state.replyCount > 0 { parts.append(Text("\(state.replyCount) replies")) }
        if state.streaming != nil {
            parts.append(Text("Replying…"))
        } else if state.summary?.hasPendingCard == true {
            parts.append(Text("Waiting for you"))
        }
        if let line = previewLine { parts.append(Text(verbatim: line)) }
        return parts.dropFirst().reduce(parts.first ?? Text("Thread")) { $0 + Text(verbatim: ", ") + $1 }
    }
}

/// The faces of a thread's writers, newest first, each over the one before with a ring of the surface under them:
/// the Router's mark for an agent, a person's initials or photo for a person. At most three, then a count.
struct ThreadParticipants: View {
    let store: CommaStore
    let participants: [ChatThreadParticipant]
    var size: CGFloat = 20
    var ring: Color = CommaTheme.bgPrimary
    /// How far each face lies over the one before; a third of its size when nil.
    var overlap: CGFloat? = nil
    var max = 3

    var body: some View {
        let unique = Self.unique(participants)
        HStack(spacing: -(overlap ?? size * 0.3)) {
            ForEach(Array(unique.prefix(max).enumerated()), id: \.offset) { _, person in
                face(person).padding(1.5).background(ring, in: Circle())
            }
            if unique.count > max {
                Text(verbatim: "+\(unique.count - max)").font(.system(size: size * 0.4, weight: .semibold).monospacedDigit())
                    .foregroundStyle(CommaTheme.textSecondary)
                    .frame(width: size, height: size).background(CommaTheme.bgQuaternary, in: Circle())
                    .padding(1.5).background(ring, in: Circle())
            }
        }
        .accessibilityHidden(true)
    }

    @ViewBuilder private func face(_ person: ChatThreadParticipant) -> some View {
        if person.isAgent {
            AgentAvatar(role: .router, size: size)
        } else {
            PersonAvatar(store: store, name: person.name ?? "", size: size)
        }
    }

    /// One face per writer: the Router once however many agents, each person once.
    static func unique(_ participants: [ChatThreadParticipant]) -> [ChatThreadParticipant] {
        var seen = Set<String>()
        return participants.filter { person in
            let key = person.isAgent ? "agent" : "user:" + (person.userID ?? person.name ?? "")
            return seen.insert(key).inserted
        }
    }
}
