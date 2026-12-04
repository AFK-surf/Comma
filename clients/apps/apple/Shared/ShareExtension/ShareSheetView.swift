import CommaCore
import SwiftUI
import UIKit

/**
 * The share sheet's content, in the full-height sheet the system presents the extension in, laid out as the app's chat:
 * a bar (close and the app's name) at the top, what was shared under it, and at the bottom, on the keyboard or above
 * the home indicator, the message to Comma, typed or dictated with the composer's microphone and waveform
 * (`DictationControl`). Without the app's session, or without the server, it says so in the middle. Ready, the field
 * takes the keyboard as the sheet opens. It never opens the app.
 */
struct ShareSheetView: View {
    let model: ShareComposerModel
    var close: () -> Void = {}
    var send: () -> Void = {}
    /// The field takes the keyboard once the account is ready (off for renderings of the sheet without it).
    var autoFocus = true
    @FocusState private var focused: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.verticalSizeClass) private var verticalSizeClass
    @ScaledMetric(relativeTo: .body) private var barButton: CGFloat = 40

    /// The app's name as this build has it (a staging build's own).
    private static let appName = Bundle.main.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String ?? "Comma"

    var body: some View {
        VStack(spacing: 0) {
            header
                .padding(.horizontal, 16).padding(.top, 16).padding(.bottom, 8)
            content
            if model.account == .ready {
                bottom
                    .padding(.top, 8).padding(.bottom, 8)
                    // Its whole height or nothing, as the app's composer: the content above gives way.
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: 600)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(CommaTheme.bgPrimary.ignoresSafeArea())
        .animation(reduceMotion ? nil : CommaMotion.stateChange, value: model.sending)
        // The keyboard comes up as the sheet opens, and again as the account turns ready and when the extension
        // appears; a view service's first frame can drop focus set at once, so it is tried again a moment after.
        .task(id: model.account) { await takeKeyboard() }
        .onChange(of: model.focusRequests) { _, _ in Task { await takeKeyboard() } }
    }

    /// At once; once more a moment later only if a view service's first frame dropped it.
    private func takeKeyboard() async {
        guard autoFocus, model.account == .ready, model.dictationPhase == .idle else { return }
        focused = true
        try? await Task.sleep(for: .milliseconds(80))
        guard !focused, model.account == .ready, model.dictationPhase == .idle, !Task.isCancelled else { return }
        focused = true
    }

    /// Between the bar and the field: what was shared, at the top, or the account's state in the middle. A tap on it
    /// puts the keyboard away; when the keyboard leaves it little room, it scrolls.
    private var content: some View {
        ScrollView {
            Group {
                switch model.account {
                case .loading:
                    ProgressView()
                case .signedOut, .expired:
                    signedOut
                case .offline:
                    offline
                case .ready:
                    if model.isLoadingPayload {
                        SharePreviewPlaceholder()
                    } else if let payload = model.payload, !payload.isEmpty {
                        SharePreviewCard(payload: payload)
                    }
                }
            }
            .padding(.horizontal, 16).padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .containerRelativeFrame(.vertical, alignment: model.account == .ready ? .top : .center)
        }
        .scrollBounceBehavior(.basedOnSize)
        .scrollDismissesKeyboard(.interactively)
        .contentShape(Rectangle())
        .onTapGesture { focused = false }
    }

    /// A notice when there is one, centred over the field, then the field: on the keyboard, or above the home
    /// indicator.
    private var bottom: some View {
        VStack(spacing: 0) {
            status
            input
        }
        .padding(.horizontal, 16)
    }

    // MARK: Bar

    private var header: some View {
        HStack {
            roundButton("icon-close", label: Text("Close"), action: close)
                .disabled(model.sending == .sending)
            Spacer()
            HStack(spacing: 6) {
                CommaMark(size: 18)
                Text(verbatim: Self.appName).font(.headline).lineLimit(1)
            }
            .foregroundStyle(CommaTheme.textPrimary)
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            Spacer()
            // The sheet never opens the app: the corner keeps its room, empty, so the name stays centred.
            Color.clear.frame(width: barButton, height: barButton)
        }
    }

    private func roundButton(_ icon: String, label: Text, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            CentralIcon(icon, size: 20, relativeTo: .body)
                .foregroundStyle(CommaTheme.textPrimary)
                .frame(width: barButton, height: barButton)
                .commaGlass(in: Circle(), interactive: true)
                .contentShape(Circle())
        }
        .buttonStyle(GlassButtonStyle())
        .accessibilityLabel(label)
    }

    // MARK: States

    private var signedOut: some View {
        stateMessage(
            title: model.account == .expired ? Text("Your session expired") : Text("Sign in to Comma"),
            detail: model.account == .expired
                ? (model.text.isEmpty ? Text("Open Comma and sign in again to share here.")
                   : Text("Open Comma and sign in again. Your message is copied, so you can paste it there."))
                : Text("Open Comma and sign in, then share to Comma from any app."),
            action: Text("Close")) {
                // The words would go with the sheet: they go to the clipboard to paste in the app.
                if !model.text.isEmpty { UIPasteboard.general.string = model.text }
                close()
            }
    }

    private var offline: some View {
        stateMessage(title: Text("Can’t reach Comma"), detail: Text("Check your connection and try again."), action: Text("Retry")) {
            Task { await model.retryStart() }
        }
    }

    private func stateMessage(title: Text, detail: Text, action: Text, perform: @escaping () -> Void) -> some View {
        VStack(spacing: 10) {
            CommaMark(size: 40).foregroundStyle(CommaTheme.textPrimary).padding(.bottom, 6)
            title.font(.title3.weight(.semibold)).foregroundStyle(CommaTheme.textPrimary).multilineTextAlignment(.center)
            detail.font(.subheadline).foregroundStyle(CommaTheme.textTertiary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            Button(action: perform) { action }
                .buttonStyle(CommaButtonStyle(compact: true))
                .padding(.top, 10)
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: Composer

    /// The notice over the field, as the app's toast: a glass capsule hugging its words, which rises from the field
    /// and sinks back into it. VoiceOver reads each new one out without moving its focus.
    private var status: some View {
        ZStack {
            if let notice {
                ShareNotice(notice: notice)
                    // 12pt over the field, in the notice's own height, so without one the field has no gap above it.
                    .padding(.bottom, 12)
                    .id(notice.id)
                    .transition(reduceMotion ? .opacity
                        : .scale(scale: 0.92, anchor: .bottom).combined(with: .offset(y: 12)).combined(with: .opacity))
            }
        }
        .frame(maxWidth: .infinity)
        .animation(CommaMotion.settle(reduced: reduceMotion), value: notice?.id)
        .onChange(of: notice?.id) { _, _ in
            if let notice { AccessibilityNotification.Announcement(notice.spoken).post() }
        }
    }

    /// What the notice says now: the message sent, a failure (with Retry), or something left out.
    private var notice: ShareNotice.Content? {
        if model.sending == .sent {
            // The bar above already says Comma; the sheet closes by itself a moment after.
            return .init(id: "sent", tone: .success,
                         message: String(localized: "share.sent", defaultValue: "Sent", comment: "The share sheet's Send once the message went."))
        }
        if case .failed(let message) = model.sending {
            return .init(id: "failed-" + message, tone: .error, message: message, action: String(localized: "Retry"), perform: send)
        }
        if let failure = model.dictationFailure {
            return .init(id: "dictation-" + failure.message, tone: .warning, message: failure.message)
        }
        if model.workspace == nil {
            return .init(id: "workspace", tone: .info, message: String(localized: "Open Comma once to choose a Workspace, then share again."))
        }
        if let skipped = skippedMessage {
            return .init(id: "skipped-" + skipped, tone: .warning, message: skipped)
        }
        return nil
    }

    /// What was left out, by why.
    private var skippedMessage: String? {
        let names = { (reason: SkippedAttachment.Reason) in model.skipped.filter { $0.reason == reason }.map(\.name).joined(separator: ", ") }
        var lines: [String] = []
        if !names(.tooLarge).isEmpty { lines.append(String(localized: "Files over 10 MB are left out: \(names(.tooLarge))")) }
        if !names(.totalTooLarge).isEmpty { lines.append(String(localized: "Over 25 MB together, so these are left out: \(names(.totalTooLarge))")) }
        if !names(.unsupported).isEmpty { lines.append(String(localized: "These can’t be read, so they are left out: \(names(.unsupported))")) }
        return lines.isEmpty ? nil : lines.joined(separator: "\n")
    }

    private var busy: Bool { model.dictationPhase != .idle }
    /// As the app's composer (`ConversationComposer`): typing, or with words in it, the field is a card with the text
    /// above a row for the microphone and Send; otherwise one 44pt capsule. Dictating, it is the capsule whatever else
    /// is true, and the waveform fills it.
    private var expanded: Bool { !busy && (focused || !model.text.isEmpty) }
    private var fieldRadius: CGFloat { expanded ? 24 : 22 }
    /// In a compact height (an iPhone in landscape), the card keeps to two lines, so the bar stays on screen.
    private var lines: ClosedRange<Int> { expanded ? (verticalSizeClass == .compact ? 1...2 : 1...5) : 1...1 }

    /// The message: one glass surface with the text, the microphone and Send. Dictating, an × beside it drops the
    /// recording, as the composer's + turned an eighth does.
    private var input: some View {
        ZStack(alignment: .bottomLeading) {
            field
                .padding(.leading, busy ? 52 : 0)
                // The microphone and, while it records, the waveform over the capsule. Over the glass, not in it: in
                // it, it would draw under the glass. Idle, only the microphone takes touches.
                .overlay(alignment: .bottomTrailing) {
                    DictationControl(model: model.dictation, phase: model.dictationPhase, toggle: {
                        if model.dictationPhase == .idle { focused = false }
                        model.toggleDictation()
                    }, level: model.stagedDictation?.level, preloadRenderer: false)
                    .frame(height: 44)
                    .padding(.leading, busy ? 52 : 0)
                }
            if busy {
                Button { model.cancelDictation() } label: {
                    CentralIcon("icon-close", size: 22).foregroundStyle(CommaTheme.textPrimary)
                        .frame(width: 44, height: 44)
                        .commaGlass(in: Circle())
                        .contentShape(Circle())
                }
                .buttonStyle(GlassButtonStyle())
                .accessibilityLabel(Text("Cancel dictation"))
                .transition(.scaleUnseenBelowHalf(0.5))
            }
        }
        .animation(reduceMotion ? nil : CommaMotion.composerExpand, value: expanded)
        .animation(reduceMotion ? nil : CommaMotion.composerExpand, value: busy)
    }

    private var field: some View {
        ZStack(alignment: .bottomTrailing) {
            // While a send is under way the words hold still, but the field keeps the keyboard: taking it away would
            // drop the card to the bottom and back.
            TextField("", text: Binding(get: { model.text }, set: { if model.sending != .sending && model.sending != .sent { model.text = $0 } }),
                      prompt: Text("Ask Comma…").foregroundStyle(CommaTheme.textPlaceholder), axis: .vertical)
                .font(.body)
                .foregroundStyle(CommaTheme.textPrimary)
                .lineLimit(lines)
                .focused($focused)
                .disabled(busy)
                // Dictating, the waveform takes the text's place, one row high.
                .opacity(busy ? 0 : 1)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, expanded ? 14 : 11).padding(.bottom, expanded ? 52 : 11)
                .padding(.leading, expanded ? 14 : 16).padding(.trailing, expanded ? 14 : 88)
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityIdentifier("shareMessage")
            // The microphone (`DictationControl`, over the glass) takes the 44pt just before Send.
            HStack(spacing: 0) {
                Color.clear.frame(width: 44, height: 44)
                sendButton
                    .opacity(busy ? 0 : 1)
                    .allowsHitTesting(!busy)
            }
        }
        .frame(minHeight: 44)
        // Collapsed, the capsule is the button that starts a message and its glass answers the touch; expanded, the
        // card stays still under the microphone and Send.
        .commaGlass(in: RoundedRectangle(cornerRadius: fieldRadius, style: .continuous), interactive: !expanded)
        .contentShape(RoundedRectangle(cornerRadius: fieldRadius, style: .continuous))
        .onTapGesture { if !busy { focused = true } }
    }

    private var sendButton: some View {
        Button(action: send) {
            ZStack {
                Circle().fill(model.canSend || model.sending == .sent || model.sending == .sending
                              ? CommaTheme.brandSolid : CommaTheme.textPlaceholder)
                switch model.sending {
                case .sending: ProgressView().tint(.white).controlSize(.small)
                case .sent: CentralIcon("central-checkmark-1", size: 18).foregroundStyle(.white)
                default: CentralIcon("central-arrow-up", size: 18).foregroundStyle(.white)
                }
            }
            .frame(width: 32, height: 32)
            .scaleEffect(model.canSend || model.sending != .idle ? 1 : 0.92)
            .animation(CommaMotion.stateChange, value: model.canSend)
            // The visible circle is 32pt; the touch target is the full 44pt corner.
            .padding(6)
            .contentShape(Rectangle())
        }
        .buttonStyle(TactileButtonStyle(scale: 0.9))
        .disabled(!model.canSend)
        .accessibilityLabel(model.sending == .sent
                            ? Text(String(localized: "share.sent", defaultValue: "Sent", comment: "The share sheet's Send once the message went."))
                            : Text("Send"))
        .accessibilityIdentifier("shareSend")
    }
}

/// Where the preview card goes while what was shared is still being read.
struct SharePreviewPlaceholder: View {
    var body: some View {
        HStack(spacing: 12) {
            RoundedRectangle(cornerRadius: 10, style: .continuous).fill(CommaTheme.bgTertiary).frame(width: 48, height: 48)
            VStack(alignment: .leading, spacing: 8) {
                Capsule().fill(CommaTheme.bgTertiary).frame(width: 180, height: 10)
                Capsule().fill(CommaTheme.bgTertiary).frame(width: 110, height: 10)
            }
            Spacer(minLength: 0)
            ProgressView().controlSize(.small)
        }
        .padding(12)
        .background(CommaTheme.bgSecondary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(CommaTheme.borderSecondary, lineWidth: 1))
        .accessibilityElement()
        .accessibilityLabel(Text("Loading what you shared…"))
    }
}

/// What was shared, as a card: its picture, its title, and where it is from when the title does not already say so.
struct SharePreviewCard: View {
    let payload: SharePayload

    var body: some View {
        HStack(spacing: 12) {
            thumbnail
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.subheadline.weight(.semibold)).foregroundStyle(CommaTheme.textPrimary).lineLimit(2)
                if let subtitle {
                    Text(subtitle).font(.footnote).foregroundStyle(CommaTheme.textTertiary).lineLimit(1)
                }
            }
            Spacer(minLength: 0)
            trailing
        }
        .padding(12)
        .background(CommaTheme.bgSecondary, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 16, style: .continuous).strokeBorder(CommaTheme.borderSecondary, lineWidth: 1))
        .accessibilityElement(children: .combine)
    }

    private var title: String {
        if let title = payload.title { return title }
        if let host { return host }
        if let text = payload.text { return text }
        let images = payload.images.count, files = payload.files.count
        if images > 0 && files == 0 { return images == 1 ? String(localized: "1 photo") : String(localized: "\(images) photos") }
        if files == 1 && images == 0, let file = payload.files.first { return file.filename }
        return String(localized: "\(images + files) items")
    }

    /// The page's site, without `www.`.
    private var host: String? {
        payload.url?.host.map { $0.hasPrefix("www.") ? String($0.dropFirst(4)) : $0 }
    }

    /// Where the page is from, under its own title; nothing when the title is the site or the text itself.
    private var subtitle: String? {
        if let url = payload.url {
            guard payload.title != nil else { return host == nil ? url.absoluteString : nil }
            return host ?? url.absoluteString
        }
        if payload.text != nil { return nil }
        let bytes = payload.totalBytes
        guard bytes > 0 else { return nil }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }

    @ViewBuilder private var thumbnail: some View {
        if let data = payload.thumbnail, let image = UIImage(data: data) {
            Image(uiImage: image).resizable().scaledToFill()
                .frame(width: 48, height: 48)
                .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        } else {
            CentralIcon(icon, size: 22)
                .foregroundStyle(CommaTheme.textTertiary)
                .frame(width: 48, height: 48)
                .background(CommaTheme.bgTertiary, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private var icon: String {
        if payload.url != nil { return "central-chain-link-4" }
        if !payload.images.isEmpty { return "central-images-1" }
        if !payload.files.isEmpty { return "central-file-bend" }
        return "central-text-select"
    }

    /// How many photos and files, when more than one.
    @ViewBuilder private var trailing: some View {
        if payload.attachments.count > 1 {
            Text(verbatim: "\(payload.attachments.count)")
                .font(.caption.weight(.semibold)).foregroundStyle(CommaTheme.textSecondary)
                .padding(.horizontal, 8).padding(.vertical, 3)
                .background(CommaTheme.bgTertiary, in: Capsule())
                .accessibilityHidden(true)
        }
    }
}

/// A notice over the field, drawn as the app's toast (`ToastCard`): a glass capsule hugging its words, the status
/// glyph carrying the colour, the words in the text colour, and at most one thing to do right after them. One line is
/// a capsule; two grow into the same corners. At the accessibility text sizes the words take the full width and the
/// action goes under them.
struct ShareNotice: View {
    enum Tone {
        case info, success, warning, error

        /// The toast's filled status glyphs.
        var glyph: String {
            switch self {
            case .info: "central-circle-info-fill"
            case .success: "central-circle-check-fill"
            case .warning: "central-exclamation-circle-fill"
            case .error: "central-circle-x-fill"
            }
        }

        var tint: Color {
            switch self {
            case .info: CommaTheme.textTertiary
            case .success: CommaTheme.successPrimary
            case .warning: CommaTheme.attention
            case .error: CommaTheme.errorPrimary
            }
        }
    }

    struct Content {
        /// The same id updates the notice in place; a new one replaces it.
        let id: String
        let tone: Tone
        let message: String
        var action: String?
        var perform: (() -> Void)?

        /// What VoiceOver reads: the kind of trouble first, as the glyph shows it, then the message.
        var spoken: String {
            switch tone {
            case .info, .success: message
            case .warning: String(localized: "Warning") + ", " + message
            case .error: String(localized: "Error") + ", " + message
            }
        }
    }

    let notice: Content
    @Environment(\.dynamicTypeSize) private var typeSize
    /// Half the message's cap height, which puts the glyph's centre on the middle of its first line.
    @ScaledMetric(relativeTo: .subheadline) private var halfCapHeight: CGFloat = 5.3

    private static let shape = RoundedRectangle(cornerRadius: 22, style: .continuous)
    /// The action's own inset, which a stacked action hangs outside the message's edge so its words line up.
    private static let actionInset: CGFloat = 12

    var body: some View {
        let action = notice.perform.flatMap { perform in notice.action.map { (title: $0, perform: perform) } }
        let stacked = typeSize.isAccessibilitySize && action != nil
        let layout = stacked ? AnyLayout(VStackLayout(alignment: .noticeMessage, spacing: 0))
            : AnyLayout(HStackLayout(spacing: 4))
        layout {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                CentralIcon(notice.tone.glyph, size: 20, relativeTo: .subheadline)
                    .foregroundStyle(notice.tone.tint)
                    // The words grow without bound; the glyph stops at the largest standard size.
                    .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                    .alignmentGuide(.firstTextBaseline) { $0[VerticalAlignment.center] + halfCapHeight }
                    .accessibilityHidden(true)
                Text(notice.message)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(CommaTheme.textPrimary)
                    .lineLimit(typeSize.isAccessibilitySize ? nil : 2)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: typeSize.isAccessibilitySize)
                    .alignmentGuide(.noticeMessage) { $0[.leading] }
                    .padding(.top, 12).padding(.bottom, stacked ? 0 : 12)
            }
            .frame(maxWidth: stacked ? .infinity : nil, alignment: .leading)
            if let action {
                Button(action: action.perform) {
                    Text(action.title).font(.subheadline.weight(.semibold)).padding(.horizontal, Self.actionInset)
                        .frame(minHeight: 44).contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle(scale: 0.92))
                .foregroundStyle(CommaTheme.brandSolid)
                // The action never breaks; the message gives way instead.
                .fixedSize()
                .alignmentGuide(.noticeMessage) { $0[.leading] + Self.actionInset }
                .accessibilityIdentifier("shareNoticeAction")
            }
        }
        .frame(minHeight: 44)
        .padding(.leading, 14).padding(.trailing, action == nil || stacked ? 18 : 4)
        .padding(.bottom, stacked ? 4 : 0)
        .commaGlass(in: Self.shape)
        .modifier(MaterializingGlass())
        .contentShape(Self.shape)
        .accessibilityElement(children: action == nil ? .combine : .contain)
        .accessibilityLabel(Text(notice.spoken))
        .accessibilityIdentifier("shareNotice")
        // At most 420pt wide; the capsule keeps its own width inside, centred over the field.
        .frame(maxWidth: 420)
    }
}

private extension HorizontalAlignment {
    /// The notice's message's leading edge, which a stacked action's words line up with.
    private enum NoticeMessage: AlignmentID {
        static func defaultValue(in context: ViewDimensions) -> CGFloat { context[.leading] }
    }
    static let noticeMessage = HorizontalAlignment(NoticeMessage.self)
}

/// On iOS 26 the notice's glass materializes in and out rather than fading, which glass does not do.
private struct MaterializingGlass: ViewModifier {
    func body(content: Content) -> some View {
        if #available(iOS 26.0, *) {
            GlassEffectContainer { content.glassEffectTransition(.materialize) }
        } else {
            content
        }
    }
}
