import SwiftUI
import CommaCore

/// One Inbox notification, laid out the same for every kind, as the desktop's `InboxItem`: who it is from (a 32pt
/// face or the mark of where it came from, with what happened as a badge on its corner), then a small line over the
/// message (whose or what it is, with the time) or the message over one line of what came of it, and where it was
/// said under it all.
struct InboxItem: Equatable {
    var avatar: InboxAvatar
    var badge: InboxBadge?
    var unread: Bool
    /// A small line over the message naming who spoke in a Task together; the time then stands at its end.
    var eyebrow: String?
    var title: String
    /// What waits on the member stands in for the message.
    var waiting = false
    /// A muted thread's message reads quieter.
    var quiet = false
    /// The second line of a row with no eyebrow: what came of it.
    var subtitle: String?
    /// Where it was said.
    var footer: InboxSource?
    var date: Date
    var muted = false
    var pinned = false

    /// A row of three lines hangs from the top; one of two sits centred.
    var layered: Bool { eyebrow != nil }
}

/// Who an Inbox notification is from.
enum InboxAvatar: Equatable {
    /// A person: their face, or their initials.
    case person(name: String, source: NSDictionary?)
    /// No person: the app it came from, or Comma.
    case origin(String?)
}

/// The one solid colour of an Inbox badge, the desktop's.
enum InboxBadgeTone: Equatable {
    case gray, brand, success, warning, error, orange, purple, pink

    var color: Color {
        switch self {
        case .gray: CommaTheme.dynamic(light: 0x4A4C50, dark: 0xD1D1D1)
        case .brand: CommaTheme.dynamic(light: 0x062389, dark: 0x3B7CFF)
        case .success: CommaTheme.dynamic(light: 0x079455, dark: 0x17B26A)
        case .warning: CommaTheme.dynamic(light: 0xDC6803, dark: 0xF79009)
        case .error: CommaTheme.dynamic(light: 0xD92D20, dark: 0xF04438)
        case .orange: CommaTheme.dynamic(light: 0xB93815, dark: 0xF7B27A)
        case .purple: CommaTheme.dynamic(light: 0x5925DC, dark: 0xBDB4FE)
        case .pink: CommaTheme.dynamic(light: 0xC11574, dark: 0xFAA7E0)
        }
    }
}

/// How a badge's glyph makes the badge: always one solid shape, never a round glyph in a second disc.
enum InboxBadgeShape: Equatable {
    /// A glyph of any shape, small on a disc of the tone.
    case disc
    /// A round filled glyph, the badge whole, its sign cut out of it.
    case round
    /// A glyph with no ground at all: a loader's spokes.
    case bare
}

/// What happened, as a filled glyph on the avatar's corner.
struct InboxBadge: Equatable {
    let icon: String
    let tone: InboxBadgeTone
    var shape = InboxBadgeShape.disc
    /// An in-progress Task's glyph turns.
    var spins = false

    /// A Task's status.
    static func status(_ bucket: TaskBucket, spins: Bool = true) -> InboxBadge {
        switch bucket {
        case .inProgress: InboxBadge(icon: "central-loader-fill", tone: .gray, shape: .bare, spins: spins)
        case .needsReview: InboxBadge(icon: "central-exclamation-circle-fill", tone: .warning, shape: .round)
        case .done: InboxBadge(icon: "central-circle-check-fill", tone: .success, shape: .round)
        case .cancelled: InboxBadge(icon: "central-circle-x-fill", tone: .error, shape: .round)
        case .loops: InboxBadge(icon: "central-infinity-fill", tone: .brand)
        case .archived: InboxBadge(icon: "central-archive-fill", tone: .gray)
        }
    }

    /// Someone spoke in a Task together, or asked the member into one.
    static let together = InboxBadge(icon: "central-people-group-2-fill", tone: .purple)
    /// A Task request: waiting, or settled.
    static func request(settled: Bool) -> InboxBadge {
        InboxBadge(icon: "central-note-text-fill", tone: settled ? .gray : .orange)
    }
    /// Someone joined the member's People.
    static let joined = InboxBadge(icon: "central-people-circle-fill", tone: .pink)
}

extension InboxItem {
    /// A Task's row: who spoke in it over what they said, in the Task; else its title over its Worker's latest line,
    /// or its status, with the time at the end. A person's face when someone spoke or asked for it; else where it came
    /// from. `face` finds the speaker's name and photo by their User id; the member's own is `own`.
    static func task(_ task: TaskSummary, unread: Bool, pinned: Bool, context: InboxRowContext?,
                     own: (id: String?, name: String?), face: (String) -> (name: String, avatar: NSDictionary?)?) -> InboxItem {
        let date = InboxProjection.date(of: task)
        let status = InboxBadge.status(task.listBucket, spins: !task.isArchived && !task.status.isEmpty)
        let requester = task.origin == "task_request" ? task.requestedByName.flatMap(InboxRowContext.oneLine) : nil
        let fallback: InboxAvatar = requester.map { .person(name: $0, source: task.requestedByAvatar?.fileSource) }
            ?? .origin(task.origin)
        let title = InboxRowContext.oneLine(task.title) ?? String(localized: "Task")
        switch context {
        case .collab(let speaker, let text, _)?:
            let id = task.latestCollabMessage?.userID
            let known = id.flatMap(face)
            let name = id != nil && id == own.id ? (own.name ?? speaker) : (known?.name ?? speaker)
            return InboxItem(avatar: .person(name: name, source: id == own.id ? nil : known?.avatar), badge: .together,
                             unread: unread, eyebrow: speaker, title: text,
                             footer: context?.source, date: date, pinned: pinned)
        case nil:
            return InboxItem(avatar: fallback, badge: status, unread: unread, title: title,
                             subtitle: task.latestAgentText.map { meetingNoticePlainText($0) ?? $0 }.flatMap(InboxRowContext.oneLine)
                                ?? String(localized: task.listBucket.label),
                             date: date, pinned: pinned)
        }
    }

    /// A Router thread's row, in two lines as a Task's: its newest reply (or what waits on the member) over the thread
    /// its first message names, with the time; the mark of where it was asked from, and no badge.
    static func thread(_ thread: ChatThreadSummary) -> InboxItem {
        let lines = InboxThreadRow.lines(thread)
        return InboxItem(avatar: .origin(thread.rootPlatformSource), badge: nil, unread: thread.unread && !thread.muted,
                         title: lines.main, waiting: lines.waiting, quiet: thread.muted, footer: lines.source,
                         date: thread.lastReplyDate, muted: thread.muted)
    }
}

/// The geometry every Inbox row shares.
extension InboxRowMetrics {
    /// The face or mark.
    static let avatar: CGFloat = 32
    /// The badge, on the avatar's corner and 5pt past it.
    static let badge: CGFloat = 16
    /// The badge glyph's box. A round glyph fills 20 of its 24 box, so its round is the badge.
    static func badgeGlyph(_ shape: InboxBadgeShape) -> CGFloat {
        switch shape {
        case .disc: 10
        case .round: badge * 24 / 20
        case .bare: 14
        }
    }
    /// The page's colour under a round glyph, which its sign shows whatever the row's ground is.
    static let badgeSign: CGFloat = 12
    /// The hole cut around the badge, so whatever is behind the row shows between them.
    static let badgeHole: CGFloat = 20
    /// The badge's centre, from the avatar's top left.
    static let badgeCentre: CGFloat = avatar + 5 - badge / 2
    /// A row of three lines drops its avatar to sit level with the first.
    static let layeredDrop: CGFloat = 2
}

/// An Inbox row's content, as `InboxItem` describes it. A row that acts wraps it in a `Button` styled with
/// `InboxRowButtonStyle`.
struct InboxItemLabel: View {
    let item: InboxItem
    /// Reads people's photos; without it, their initials.
    var store: CommaStore?
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let drop = item.layered ? InboxRowMetrics.layeredDrop : 0
        HStack(alignment: item.layered ? .top : .center, spacing: 0) {
            InboxAvatarView(avatar: item.avatar, badge: item.badge, store: store)
                .inboxColumn(.lead)
                .padding(.top, drop)
                .padding(.trailing, InboxRowMetrics.gap)
            lines.inboxColumn(.text)
        }
        .padding(.inboxRow)
        .frame(minHeight: 44)
        .contentShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    /// At accessibility sizes a line's time drops under it rather than crowd it.
    private var pair: AnyLayout {
        typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 2))
            : AnyLayout(HStackLayout(alignment: .firstTextBaseline, spacing: 12))
    }

    private var lines: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let eyebrow = item.eyebrow {
                // Three lines: who spoke with the time, what they said, and where.
                pair {
                    Text(verbatim: eyebrow).font(.footnote).foregroundStyle(CommaTheme.textSecondary)
                        .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                    if item.pinned { pin }
                    tail
                }
                title.padding(.top, 3)
                if let footer = item.footer { InboxSourceLine(source: footer).padding(.top, 4) }
            } else {
                // Two lines: the message, then what came of it or where it was said, with the time at its end.
                pair {
                    title.frame(maxWidth: .infinity, alignment: .leading)
                    if item.pinned { pin }
                    // One line only: the time ends it.
                    if item.subtitle == nil && item.footer == nil { tail }
                }
                if let subtitle = item.subtitle {
                    pair {
                        Text(verbatim: subtitle).font(.subheadline).foregroundStyle(CommaTheme.textTertiary)
                            .lineLimit(1).frame(maxWidth: .infinity, alignment: .leading)
                        tail
                    }
                    .padding(.top, 2)
                } else if let footer = item.footer {
                    pair {
                        InboxSourceLine(source: footer).frame(maxWidth: .infinity, alignment: .leading)
                        tail
                    }
                    .padding(.top, 4)
                }
            }
        }
    }

    /// The message, after the unread dot while unread, as on the desktop: read, it starts where every line does.
    private var title: some View {
        HStack(alignment: .center, spacing: 6) {
            if item.unread {
                AttentionDot()
                    .inboxColumn(.dot)
                    // Invisible at half its size, whole at full size.
                    .transition(.scale(scale: 0.5).combined(with: .opacity))
            }
            Text(verbatim: item.title).font(.subheadline)
                .fontWeight(item.unread ? .medium : .regular)
                .foregroundStyle(titleInk)
                .lineLimit(1).truncationMode(.tail)
                .inboxColumn(.title)
        }
        .animation(CommaMotion.stateChange, value: item.unread)
    }

    /// Under who spoke the title is their words, in full ink read or not; else it reads quiet once read.
    private var titleInk: Color {
        if item.waiting { return CommaTheme.textWarning }
        if item.eyebrow != nil { return item.quiet ? CommaTheme.textSecondary : CommaTheme.textPrimary }
        return item.unread ? CommaTheme.textPrimary : CommaTheme.textSecondary
    }

    /// The bell of a muted thread and the time, kept whole; at accessibility sizes they wrap under the line instead.
    private var tail: some View {
        HStack(alignment: .firstTextBaseline, spacing: 6) {
            if item.muted {
                CentralIcon("central-bell-off", size: 12, relativeTo: .footnote).foregroundStyle(CommaTheme.textQuaternary)
            }
            age
        }
        .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: true)
    }

    private var age: some View {
        TimelineView(.everyMinute) { context in
            Text(InboxRow.age(of: item.date, now: context.date))
                .font(.footnote.monospacedDigit()).foregroundStyle(CommaTheme.textQuaternary)
        }
        .fixedSize()
        .inboxColumn(.time)
    }

    private var pin: some View {
        CentralIcon("central-pin-fill", size: 12, relativeTo: .footnote)
            .foregroundStyle(CommaTheme.textQuaternary)
            .accessibilityRepresentation { Text("Pinned") }
    }
}

/// An Inbox row's press surface, as a Task row's, over an unread row's own surface: unread rows stand on a soft fill
/// (which shows through the badge's hole), read rows on the page.
struct InboxRowButtonStyle: ButtonStyle {
    let unread: Bool

    func makeBody(configuration: Configuration) -> some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        configuration.label
            .background {
                ZStack {
                    if unread { shape.fill(CommaTheme.inboxUnreadBg) }
                    shape.fill(CommaTheme.sidebarItem.opacity(configuration.isPressed ? 0.7 : 0))
                }
                .animation(CommaMotion.stateChange, value: unread)
            }
            .scaleEffect(configuration.isPressed ? 0.985 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.05) : CommaMotion.release,
                       value: configuration.isPressed)
    }
}

/// The face or mark, 32pt, with its badge in a hole cut from its corner by a mask, not a painted ring: whatever is
/// behind the row (a press, the page) shows around the badge.
struct InboxAvatarView: View {
    let avatar: InboxAvatar
    let badge: InboxBadge?
    var store: CommaStore?

    var body: some View {
        let size = InboxRowMetrics.avatar
        let centre = InboxRowMetrics.badgeCentre
        face
            .frame(width: size, height: size)
            .mask {
                if badge != nil {
                    BadgeHole(centre: centre, radius: InboxRowMetrics.badgeHole / 2).fill(style: FillStyle(eoFill: true))
                } else {
                    Rectangle()
                }
            }
            .overlay {
                if let badge {
                    InboxBadgeView(badge: badge).position(x: centre, y: centre)
                }
            }
            .frame(width: size, height: size)
    }

    @ViewBuilder private var face: some View {
        switch avatar {
        case .person(let name, let source):
            if let store {
                PersonAvatar(store: store, name: name, source: source, size: InboxRowMetrics.avatar, quiet: true)
            } else {
                InboxInitials(name: name)
            }
        case .origin(let origin):
            InboxOriginAvatar(origin: origin)
        }
    }
}

/// The avatar's whole square but a round hole about the badge's centre.
private struct BadgeHole: Shape {
    let centre: CGFloat
    let radius: CGFloat

    func path(in rect: CGRect) -> Path {
        var path = Path(rect)
        path.addEllipse(in: CGRect(x: centre - radius, y: centre - radius, width: radius * 2, height: radius * 2))
        return path
    }
}

/// A face before it can be read: the initials on the Inbox's gray.
private struct InboxInitials: View {
    let name: String

    var body: some View {
        let words = name.split(separator: " ").prefix(2)
        Text(String(words.compactMap(\.first)).uppercased())
            .font(.system(size: InboxRowMetrics.avatar * 0.4, weight: .medium))
            .foregroundStyle(CommaTheme.textSecondary)
            .frame(width: InboxRowMetrics.avatar, height: InboxRowMetrics.avatar)
            .background(CommaTheme.avatarQuiet, in: Circle())
            .accessibilityHidden(true)
    }
}

struct InboxBadgeView: View {
    let badge: InboxBadge

    var body: some View {
        Group {
            if badge.spins {
                SpinningStatusGlyph(name: badge.icon, tint: ink)
            } else {
                Image(badge.icon).renderingMode(.template).resizable().interpolation(.high)
                    .foregroundStyle(ink)
            }
        }
        .frame(width: glyph, height: glyph)
        .frame(width: InboxRowMetrics.badge, height: InboxRowMetrics.badge)
        .background { ground }
        .accessibilityHidden(true)
    }

    private var glyph: CGFloat { InboxRowMetrics.badgeGlyph(badge.shape) }
    private var ink: Color { badge.shape == .disc ? CommaTheme.bgPrimary : badge.tone.color }

    @ViewBuilder private var ground: some View {
        switch badge.shape {
        case .disc: Circle().fill(badge.tone.color)
        case .round: Circle().fill(CommaTheme.bgPrimary).frame(width: InboxRowMetrics.badgeSign, height: InboxRowMetrics.badgeSign)
        case .bare: EmptyView()
        }
    }
}

/// Where a notification came from when no person sent it: the app it was asked from, its white mark on the app's own
/// colour; or Comma, its mark in the page's colour on a disc in the ink's (dark on light, light on dark). The apps'
/// colours are brand assets: the same in light and dark.
struct InboxOriginAvatar: View {
    let origin: String?

    /// The apps a Task's or thread's `origin` names that have a mark here, and their colours.
    static let brands: [String: UInt32] = [
        "slack": 0x4A154B, "linear": 0x5E6AD2, "telegram": 0x26A5E4, "wechat": 0x07C160, "signal": 0x3B45FD,
        "feishu": 0x3370FF, "lark": 0x3370FF, "imessage": 0x34C759, "wecom": 0x0082EF, "monoid": 0x1C1D20,
    ]

    var body: some View {
        if origin == "imessage" {
            Image("provider-imessage")
                .resizable()
                .interpolation(.high)
                .scaledToFill()
                .frame(width: InboxRowMetrics.avatar, height: InboxRowMetrics.avatar)
                .clipShape(Circle())
                .accessibilityHidden(true)
        } else {
            let key = origin.flatMap { Self.brands[$0] != nil ? $0 : nil }
            let brand = key.flatMap { Self.brands[$0] }.map { Color(hex: $0) }
            mark(key)
                .foregroundStyle(brand == nil ? CommaTheme.bgPrimary : .white)
                .frame(width: InboxRowMetrics.avatar, height: InboxRowMetrics.avatar)
                .background(brand ?? CommaTheme.fgPrimary, in: Circle())
                .accessibilityHidden(true)
        }
    }

    @ViewBuilder private func mark(_ key: String?) -> some View {
        switch key {
        case "slack", "linear", "telegram", "wechat":
            glyph("inbox-origin-" + key!, size: 18)
        case "signal", "feishu", "lark", "wecom":
            // No one-colour glyph of these: their own logo, as a white silhouette.
            glyph("provider-" + key!, size: 18)
        case "monoid":
            // still.fail's mark is already white on dark.
            Image("provider-stillfail").resizable().scaledToFit().frame(width: 20, height: 20)
        default:
            glyph("inbox-origin-comma", size: 18)
        }
    }

    private func glyph(_ name: String, size: CGFloat) -> some View {
        Image(name).renderingMode(.template).resizable().interpolation(.high).scaledToFit()
            .frame(width: size, height: size)
    }
}
