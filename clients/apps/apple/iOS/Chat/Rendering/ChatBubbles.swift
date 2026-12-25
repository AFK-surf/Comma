import SwiftUI
import UIKit
import CommaCore

// MARK: - Bubble Context Menu

/// Comparable wrapper around a row's context menu builder so `@Entry` does not invalidate SwiftUI dependents on
/// unrelated updates while still refreshing whenever reply eligibility, selection state, or copyable text changes.
struct MessageContextMenuProvider: Equatable {
    let rowID: String
    let isSelecting: Bool
    let canReply: Bool
    let text: String
    let build: @MainActor () -> AnyView

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.rowID == rhs.rowID && lhs.isSelecting == rhs.isSelecting
            && lhs.canReply == rhs.canReply && lhs.text == rhs.text
    }
}

extension EnvironmentValues {
    /// Message-level context menu passed down from `ChatTranscriptView` so each bubble attaches `.contextMenu`
    /// directly to its own tight surface before any outer leading/trailing inset padding is applied.
    @Entry var messageContextMenu: MessageContextMenuProvider? = nil
}

extension View {
    func messageBubbleContextMenu(radius: CGFloat = CommaTheme.bubbleRadius) -> some View {
        modifier(MessageBubbleContextMenuModifier(radius: radius))
    }
}

private struct MessageBubbleContextMenuModifier: ViewModifier {
    let radius: CGFloat
    @Environment(\.messageContextMenu) private var menu

    func body(content: Content) -> some View {
        if let menu {
            content
                .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: radius, style: .continuous))
                .contextMenu { menu.build() }
        } else {
            content
        }
    }
}

// MARK: - Bubble

extension View {
    /// Keeps a message's lines short enough to read where there is room for more (`CommaTheme.messageMaxWidth`): the
    /// view stays as wide as its words up to there, and wraps past it.
    func messageMeasure() -> some View { MessageMeasure { self } }
}

private struct MessageMeasure: Layout {
    private func capped(_ proposal: ProposedViewSize) -> ProposedViewSize {
        ProposedViewSize(width: min(proposal.width ?? .infinity, CommaTheme.messageMaxWidth), height: proposal.height)
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        subviews.first?.sizeThatFits(capped(proposal)) ?? .zero
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews.first?.place(at: bounds.origin, proposal: capped(proposal))
    }
}

enum BubbleTail { case none, leading, trailing }

/// A chat bubble with the desktop's 20pt radius and optional message tail.
/// The tail uses the same vector as `message-tail.svg`: 16×10, 8pt in from the edge, hanging 7pt below.
struct ChatBubbleSurface<Label: View>: View {
    var fill: Color
    var tail: BubbleTail = .none
    var radius: CGFloat = CommaTheme.bubbleRadius
    @ViewBuilder var label: Label

    var body: some View {
        label
            .background(alignment: tail == .leading ? .bottomLeading : .bottomTrailing) {
                ZStack(alignment: tail == .leading ? .bottomLeading : .bottomTrailing) {
                    RoundedRectangle(cornerRadius: radius, style: .continuous).fill(fill)
                    if tail != .none {
                        Image("MessageTail").renderingMode(.template).resizable()
                            .foregroundStyle(fill)
                            .frame(width: 16, height: 10)
                            .scaleEffect(x: tail == .leading ? -1 : 1, y: 1)
                            .offset(x: tail == .leading ? 8 : -8, y: 7)
                    }
                }
            }
    }
}

/// A person's message that came in from a chat platform takes that platform's bubble colour, the same values the
/// desktop and Android draw (`clients/packages/app/src/components/chat/MessagePlatformBadge.tsx`). A message typed in
/// a Comma app keeps the brand bubble.
enum PlatformBubble {
    /// `text` is nil where the default white reads on the fill.
    struct Colors { let fill: Color; let text: Color? }

    static func colors(_ platform: String?) -> Colors? {
        switch platform {
        case "wechat": Colors(fill: Color(hex: 0x9DF29F), text: Color(hex: 0x082D07))
        case "telegram": Colors(fill: Color(hex: 0xB8EAF7), text: Color(hex: 0x082B3A))
        case "signal": Colors(fill: Color(hex: 0x3B6DE3), text: nil)
        case "slack": Colors(fill: Color(hex: 0x611F69), text: nil)
        case "feishu", "lark": Colors(fill: Color(hex: 0x2C61E8), text: nil)
        // Messages green differs by theme.
        case "imessage": Colors(fill: CommaTheme.dynamic(light: 0x4BDE70, dark: 0x30D65B), text: nil)
        case "discord": Colors(fill: Color(hex: 0x5865F2), text: nil)
        default: nil
        }
    }
}

/// Text bubbles for one message: one bubble per Markdown block for assistants (from the tree the core parsed), one
/// bubble for users.
struct MessageBubbles: View {
    let text: String
    let isUser: Bool
    let tail: Bool
    var compact = false
    /// An agent's message as the core parsed it, and the parts its Task chips name.
    var markdown: CoreJSON? = nil
    var parts: [ChatPart] = []
    /// The chat platform a person's message came in from.
    var platform: String? = nil
    /// Another person's words in a Task together: on the left, in the incoming bubble.
    var incoming = false
    /// Trailing inset for assistant bubbles; tables inside assistant replies ignore it and span full width.
    var trailingBubbleInset: CGFloat = 0
    /// Set while this message's text is selected in (`MessageSelectionController`).
    @Environment(\.messageSelection) private var selection

    var body: some View {
        if isUser && incoming {
            ChatBubbleSurface(fill: CommaTheme.bubbleAssistant, tail: tail ? .leading : .none, radius: radius) {
                Group {
                    if let selection {
                        SelectableBubbleText(text: SelectableMessageText.person(Self.inline(text), color: UIColor(CommaTheme.textPrimary)),
                                             breaks: .lines, controller: selection)
                    } else {
                        Text(Self.inline(text)).font(font).lineSpacing(CommaTheme.personLineSpacing).foregroundStyle(CommaTheme.textPrimary)
                    }
                }
                .padding(padding)
                .fixedSize(horizontal: false, vertical: true)
            }
            .selectableMessageText()
            .messageMeasure()
        } else if isUser {
            let colors = PlatformBubble.colors(platform)
            ChatBubbleSurface(fill: colors?.fill ?? CommaTheme.brandSolid, tail: tail ? .trailing : .none, radius: radius) {
                Group {
                    if let selection {
                        let color = UIColor(colors?.text ?? .white)
                        SelectableBubbleText(text: SelectableMessageText.person(Self.inline(text), color: color), tint: color,
                                             breaks: .lines, controller: selection)
                    } else {
                        Text(Self.inline(text)).font(font).lineSpacing(CommaTheme.personLineSpacing).foregroundStyle(colors?.text ?? .white)
                            .tint(colors?.text ?? .white)
                    }
                }
                .padding(padding)
                .fixedSize(horizontal: false, vertical: true)
            }
            .selectableMessageText()
            .messageMeasure()
        } else {
            if let tree = markdown?.array {
                MarkdownBubbles(tree: tree, parts: parts, tail: tail, compact: compact,
                                trailingBubbleInset: trailingBubbleInset)
            } else {
                MarkdownBubbles(text: text, tail: tail, compact: compact,
                                trailingBubbleInset: trailingBubbleInset)
            }
        }
    }

    private var font: Font { CommaTheme.messageFont }
    private var radius: CGFloat { compact ? 16 : CommaTheme.bubbleRadius }
    private var padding: EdgeInsets {
        compact ? EdgeInsets(top: 7, leading: 10, bottom: 7, trailing: 10) : CommaTheme.bubblePadding
    }

    /// A user message's inline Markdown, as its bubble and the send flight draw it. A Task mention's
    /// `[Title](comma:task/<id>)` reads `@Title`, as the composer showed it, in semibold so it stands out from the
    /// message as the desktop's mention does, and its link opens the Task (desktop `userMessageContentWithMentions`).
    /// A model mention's `[GPT 5.5 · high](comma:model/<id>?effort=high)` reads `@GPT 5.5 · high` the same way, and
    /// opens nothing (desktop `modelMentionsAsWords`).
    static func inline(_ value: String) -> AttributedString {
        let parsed = (try? AttributedString(markdown: value, options: .init(interpretedSyntax: .inlineOnlyPreservingWhitespace)))
            ?? AttributedString(value)
        guard value.contains("](comma:task/") || value.contains("](" + ModelMention.linkPrefix) else { return parsed }
        var result = AttributedString()
        for (link, range) in parsed.runs[\.link] {
            guard let link, TaskMention.conversationID(from: link) != nil || ModelMention.isLink(link),
                  let first = parsed[range].runs.first else {
                result += parsed[range]
                continue
            }
            var mention = AttributedString("@", attributes: first.attributes) + AttributedString(parsed[range])
            mention.font = CommaTheme.messageFont.weight(.semibold)
            if ModelMention.isLink(link) { mention.link = nil }
            result += mention
        }
        return result
    }
}

/// Agent avatar: the Comma mark for the Router and a sparkle on the worker colour for Workers.
struct AgentAvatar: View {
    let role: ChatActorRole
    var size: CGFloat = 24
    /// `CommaMark.svg` draws its circle at 40.56pt inside a 48pt artboard; scale so the mark fills `size`.
    private static let commaMarkOpticalScale: CGFloat = 48.0 / 40.56
    var body: some View {
        Group {
            switch role {
            case .router:
                CommaMark(size: size * Self.commaMarkOpticalScale).foregroundStyle(CommaTheme.textPrimary)
            case .worker:
                CentralIcon("central-sparkles-two", size: size * 0.7)
                    .foregroundStyle(.white)
                    .frame(width: size, height: size)
                    .background(CommaTheme.agentAvatar, in: Circle())
                    .overlay(Circle().strokeBorder(CommaTheme.borderPrimary, lineWidth: 0.5))
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
