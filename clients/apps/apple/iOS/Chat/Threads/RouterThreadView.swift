import SwiftUI
import UIKit
import QuickLook
import CommaCore

/**
 * One Router chat thread as a pushed page, as Slack opens a thread on the phone: the root message, a hairline with
 * how many replies, the replies (earlier ones a tap away), the reply streaming in, and a composer that answers in
 * the thread. Pushed from the Router chat, the Inbox's Threads, or a notification; the toolbar mutes it, marks it
 * unread, or (from the Router chat) shows its root in place.
 */
struct RouterThreadView: View {
    let store: CommaStore
    let route: RouterThreadRoute
    /// Show in Chat: back to the Router chat at the root message. Nil hides the action.
    var onShowInChat: (() -> Void)? = nil
    @State private var model: RouterThreadModel
    @FocusState private var composerFocused: Bool
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.displayScale) private var displayScale
    @State private var onScreen = false
    @State private var images = ChatMediaGallery()
    @State private var previewURL: URL?
    @State private var contentWidth: CGFloat = 358

    init(store: CommaStore, route: RouterThreadRoute, onShowInChat: (() -> Void)? = nil) {
        self.store = store
        self.route = route
        self.onShowInChat = onShowInChat
        _model = State(initialValue: RouterThreadModel(route: route, store: store))
    }

    var body: some View {
        let detail = model.detail
        let selfID = store.session?.user.id
        let root = detail.root.map { ChatTranscriptModel.rows(timeline: [.message(key: "root", $0)], isTask: false, selfID: selfID) } ?? []
        let replies = ChatTranscriptModel.rows(timeline: detail.timeline, isTask: false, selfID: selfID)
        let pane = Self.requestPane(store: store, route: route)
        let placement = Self.requestPlacement(pane: pane, detail: detail)
        ScrollView {
            VStack(spacing: 0) {
                if let first = root.first {
                    ThreadMessageRow(store: store, route: route, row: first, width: contentWidth, open: openAttachment,
                                     pane: pane, requests: first.message.flatMap { placement.byMessage[$0.id] } ?? [])
                    divider(count: model.replyCount)
                } else if detail.status == .notFound || detail.status == .error {
                    unavailable(detail.status == .notFound)
                } else {
                    ProgressView().controlSize(.regular).frame(maxWidth: .infinity).padding(.vertical, 40)
                }
                if detail.hasOlder {
                    earlier(loading: detail.loadingOlder)
                }
                ForEach(Array(replies.enumerated()), id: \.element.id) { index, row in
                    ThreadMessageRow(store: store, route: route, row: row, width: contentWidth, open: openAttachment,
                                     pane: pane, requests: row.message.flatMap { placement.byMessage[$0.id] } ?? [])
                        .padding(.top, index == 0 ? 0 : spacing(before: row, after: replies[index - 1]))
                        .id(row.id)
                }
                // A request the Router waits on before its reply in this thread has come.
                if let pane, !placement.waiting.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(placement.waiting) { request in AgentRequestCard(request: request, pane: pane) }
                    }
                    .frame(maxWidth: 560, alignment: .leading)
                    .padding(.trailing, 42)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.top, 12)
                }
                Color.clear.frame(height: 12)
            }
            .padding(.horizontal, 16).padding(.top, 12)
        }
        .onGeometryChange(for: CGFloat.self) { max(0, $0.size.width - 32) } action: { contentWidth = $0 }
        .onChange(of: root + replies, initial: true) { _, rows in
            images.items = ChatMediaItem.items(in: rows, group: route.groupID, conversation: route.conversationID)
        }
        // Short threads read from the top, the root first; a long one opens at its newest reply and follows new ones.
        .defaultScrollAnchor(.top, for: .alignment)
        .defaultScrollAnchor(.bottom, for: .initialOffset)
        .defaultScrollAnchor(.bottom, for: .sizeChanges)
        .scrollDismissesKeyboard(.interactively)
        // Its own view: typing redraws the composer, not the thread.
        .safeAreaInset(edge: .bottom, spacing: 0) { ThreadComposer(model: model, focus: $composerFocused) }
        .background(CommaTheme.bgPrimary)
        .environment(\.chatMedia, ChatMediaContext(gallery: images, store: store, group: route.groupID,
                                                    conversation: route.conversationID))
        .background { ChatMediaPresentation(gallery: images, store: store) }
        .quickLookPreview($previewURL)
        .navigationTitle(Text("Thread"))
        .navigationBarTitleDisplayMode(.inline)
        .toolbar { toolbar }
        .environment(\.inlineTaskStore, store)
        .onAppear {
            model.open()
            onScreen = true
            model.setViewing(scenePhase == .active)
        }
        .onDisappear {
            onScreen = false
            model.close()
        }
        .onChange(of: scenePhase) { _, phase in model.setViewing(onScreen && phase == .active) }
        .accessibilityIdentifier("routerThread")
    }

    /// The Router chat this thread belongs to, whose Agent requests its cards answer; never another Workspace's.
    static func requestPane(store: CommaStore, route: RouterThreadRoute) -> ConversationPane? {
        guard let pane = store.router.pane, pane.workspace.id == route.workspaceID, pane.workspace.groupID == route.groupID,
              pane.conversationID == route.conversationID else { return nil }
        return pane
    }

    /// The request cards the page shows: those its root or replies asked for, under the reply that answers each.
    static func requestPlacement(pane: ConversationPane?, detail: RouterThreadDetail) -> AgentRequestPlacement {
        guard let pane else { return AgentRequestPlacement() }
        return AgentRequestPlacement(thread: pane.requests, messages: [detail.root].compactMap { $0 } + detail.replies)
    }

    // MARK: Parts

    /// The hairline under the root with how many replies follow, as Slack draws it.
    private func divider(count: Int) -> some View {
        HStack(spacing: 12) {
            Text("\(count) replies")
                .font(.footnote.weight(.medium).monospacedDigit())
                .foregroundStyle(CommaTheme.textTertiary)
                .fixedSize()
            Rectangle().fill(CommaTheme.borderPrimary).frame(height: 1 / max(displayScale, 1))
        }
        .padding(.vertical, 16)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("threadReplyCount")
    }

    private func earlier(loading: Bool) -> some View {
        Button { model.loadOlder() } label: {
            HStack(spacing: 6) {
                if loading { ProgressView().controlSize(.small) }
                Text("Show earlier replies").font(.footnote.weight(.medium))
            }
            .foregroundStyle(CommaTheme.textSecondary)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(scale: 0.98))
        .disabled(loading)
        .padding(.bottom, 8)
        .accessibilityIdentifier("threadLoadOlder")
    }

    private func unavailable(_ gone: Bool) -> some View {
        EmptyState(Text(gone ? "This thread is no longer available" : "Couldn’t load this thread"),
                   icon: "central-exclamation-triangle",
                   description: Text(gone ? "Its first message was deleted." : "Check your connection, then try again."))
        .padding(.vertical, 40)
    }

    /// Downloads attachment `attachment` of `message` and shows it in Quick Look.
    private func openAttachment(_ message: ChatItem, _ attachment: ChatAttachment) {
        guard let index = attachment.index, previewURL == nil else { return }
        let session = store.session?.id
        Task {
            do {
                let path = try await AttachmentDownload.path(
                    core: store.core,
                    source: ["source": "attachment", "group": route.groupID, "conversation": route.conversationID,
                             "message": message.id, "index": index],
                    name: attachment.name)
                guard store.session?.id == session, session != nil, let file = store.downloadedFile(path) else { return }
                previewURL = file
            } catch is CancellationError {
            } catch { store.showError(error.localizedDescription) }
        }
    }

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                if model.muted {
                    Button { model.setMuted(false) } label: { Label("Unmute thread", image: "icon-bell") }
                } else {
                    Button { model.setMuted(true) } label: { Label("Mute thread", image: "central-bell-off") }
                }
                Button { model.markUnread() } label: { Label("Mark as unread", image: "inbox-mark-unread") }
                    .disabled(model.heldUnread)
                if let onShowInChat {
                    Button(action: onShowInChat) {
                        Label("Show in chat", image: "central-chat-bubble-7")
                    }
                }
            } label: {
                CentralIcon("inbox-actions").foregroundStyle(CommaTheme.textPrimary)
            }
            .accessibilityLabel("Thread actions")
            .accessibilityIdentifier("threadActions")
        }
    }

    /// Same sender 6pt, a reply under its prompt 12pt, a new turn 20pt, as in the chat.
    private func spacing(before row: ChatRow, after previous: ChatRow) -> CGFloat {
        if row.isMine == previous.isMine { return 6 }
        return row.isMine ? 20 : 12
    }
}

/// One message of a thread: a person's bubble on the right, the Router's Markdown bubbles, Task cards and question on
/// the left, a send under way or the reply streaming in.
private struct ThreadMessageRow: View {
    let store: CommaStore
    let route: RouterThreadRoute
    let row: ChatRow
    /// The room a row has across the page.
    let width: CGFloat
    let open: (ChatItem, ChatAttachment) -> Void
    /// The thread's Router chat, when it is the one shown, and the request cards under this reply.
    let pane: ConversationPane?
    let requests: [AgentRequest]
    @Environment(\.chatMedia) private var media

    var body: some View {
        let text = row.text
        if row.isMine {
            VStack(alignment: .trailing, spacing: 6) {
                mediaAndFiles
                ForEach(Array(row.attachedTexts.enumerated()), id: \.offset) { _, attached in AttachedTextChip(attached: attached) }
                if !text.isEmpty {
                    MessageBubbles(text: text, isUser: true, tail: row.bubbleTail, platform: row.message?.platformSource)
                        .contentShape(.contextMenuPreview, RoundedRectangle(cornerRadius: CommaTheme.bubbleRadius, style: .continuous))
                        .contextMenu { copy(text) }
                        .padding(.leading, 42)
                }
                if case .pending(let pending) = row.content, pending.failed {
                    Label { Text("Not delivered") } icon: { CentralIcon("central-exclamation-triangle", size: 14, relativeTo: .footnote) }
                        .font(.footnote.weight(.medium)).foregroundStyle(CommaTheme.errorPrimary)
                        .frame(minHeight: 32)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            VStack(alignment: .leading, spacing: 6) {
                if row.isDraft && text.isEmpty {
                    ThinkingBubble(label: String(localized: "Typing…"))
                        .padding(.trailing, 42)
                } else if !text.isEmpty, row.otherWriter != nil || row.isUser {
                    MessageBubbles(text: text, isUser: true, tail: false, incoming: true)
                        .contextMenu { copy(text) }
                        .padding(.trailing, 42)
                } else if !text.isEmpty || (row.markdown?.array?.count ?? 0) > 0 {
                    MessageBubbles(text: text, isUser: false, tail: row.bubbleTail, markdown: row.markdown,
                                   parts: row.message?.parts ?? [], trailingBubbleInset: 42)
                }
                if let message = row.message {
                    // A Task the reply started shows as its card, as in the Router chat.
                    MessageExtras(message: message, taskPresentation: row.taskPresentation, store: store,
                                  workspace: store.workspaces.first { $0.id == route.workspaceID },
                                  taskSummary: { store.taskSummary(id: $0) },
                                  openTask: { id in Task { await store.openTask(id: id, group: nil) } },
                                  openAttachment: { open(message, $0) }, availableWidth: width)
                    // A question is answered through this thread's own Router chat, never another Workspace's.
                    if let question = message.question, let pane {
                        QuestionCard(question: question, pane: pane)
                            .frame(maxWidth: 560, alignment: .leading)
                            .padding(.trailing, 42)
                    }
                    if let pane {
                        // After the reply's text and question, as the Router chat places them.
                        ForEach(requests) { request in
                            AgentRequestCard(request: request, pane: pane)
                                .frame(maxWidth: 560, alignment: .leading)
                                .padding(.trailing, 42)
                        }
                    }
                }
            }
            .environment(\.messageContextMenu, text.isEmpty ? nil : MessageContextMenuProvider(
                rowID: row.id, isSelecting: false, canReply: false, text: text, build: { AnyView(copy(text)) }))
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    /// A person's photos, videos and files, above their words, as the chat shows them.
    @ViewBuilder private var mediaAndFiles: some View {
        let parts = ChatTranscriptView.partitionUserMedia(row: row, target: (groupID: route.groupID, conversationID: route.conversationID),
                                                          context: media)
        if let media, let message = row.message, !parts.images.isEmpty {
            ChatMediaImageGroupView(messageID: message.id, items: parts.images, context: media, isUser: true,
                                    availableWidth: width, openAttachment: { open(message, $0) })
        }
        if let media, !parts.videos.isEmpty {
            FlowLayout(spacing: CommaTheme.imageSpacing) {
                ForEach(parts.videos) { item in
                    ChatMediaThumbnail(item: item, context: media) {
                        if let message = row.message { open(message, item.attachment) }
                    }
                    .id(item.cacheKey)
                }
            }
        }
        if !parts.attachments.isEmpty || !parts.fileNames.isEmpty {
            VStack(alignment: .trailing, spacing: 6) {
                ForEach(Array(parts.attachments.enumerated()), id: \.offset) { _, attachment in
                    if let message = row.message {
                        Button { open(message, attachment) } label: {
                            FileChip(name: attachment.name, icon: attachment.blockType == "image" ? "central-images-1" : "central-file-bend")
                        }
                        .buttonStyle(TactileButtonStyle())
                        .disabled(attachment.index == nil)
                    }
                }
                ForEach(Array(parts.fileNames.enumerated()), id: \.offset) { _, name in FileChip(name: name) }
            }
        }
    }

    @ViewBuilder private func copy(_ text: String) -> some View {
        Button { UIPasteboard.general.string = text } label: {
            Label { Text("Copy") } icon: { Image(decorative: "central-square-behind-square-6") }
        }
    }
}

/// The thread's composer: a quiet solid well with Send in its trailing 44pt corner. A view of its own, so a keystroke
/// redraws it alone and not the thread above.
private struct ThreadComposer: View {
    @Bindable var model: RouterThreadModel
    var focus: FocusState<Bool>.Binding

    var body: some View {
        HStack(alignment: .bottom, spacing: 0) {
            TextField("", text: $model.draftText, prompt: Text("Reply in thread").foregroundStyle(CommaTheme.textPlaceholder),
                      axis: .vertical)
                .font(.body).foregroundStyle(CommaTheme.textPrimary)
                .lineLimit(1...6)
                .focused(focus)
                .padding(.leading, 16).padding(.vertical, 11)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("threadComposer")
            Button { model.send() } label: {
                CentralIcon("central-arrow-up", size: 18)
                    .foregroundStyle(.white)
                    .frame(width: 32, height: 32)
                    .background(model.canSend ? CommaTheme.brandSolid : CommaTheme.textPlaceholder, in: Circle())
                    .animation(CommaMotion.stateChange, value: model.canSend)
                    // The circle is 32pt; the touch target is the full 44pt corner.
                    .padding(6)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TactileButtonStyle(scale: 0.9))
            .disabled(!model.canSend)
            .accessibilityLabel("Send message")
            .accessibilityIdentifier("threadSend")
        }
        .frame(minHeight: 44)
        .background(CommaTheme.bgTertiary, in: RoundedRectangle(cornerRadius: 22, style: .continuous))
        .padding(.horizontal, 16).padding(.top, 8).padding(.bottom, 8)
        .background(CommaTheme.bgPrimary)
    }
}
