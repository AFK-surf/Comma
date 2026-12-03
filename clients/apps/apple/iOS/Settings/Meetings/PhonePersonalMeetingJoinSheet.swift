import SwiftUI
import CommaCore

/// Invites the cloud meeting bot into a Google Meet call, as the desktop's join dialog: a Meet link or code (pasted
/// from the clipboard in one tap, checked as it is typed), an optional title, and Invite. A refusal stays under the
/// link; an invited bot closes the sheet and says so in a toast that opens its Meeting Task.
struct PhonePersonalMeetingJoinSheet: View {
    let model: PhonePersonalMeetingsModel
    @Environment(\.dismiss) private var dismiss
    @State private var link = ""
    @State private var title = ""
    @FocusState private var focus: Field?
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 48

    private enum Field { case link, title }

    static let titleLimit = 120

    private var normalized: String? { PersonalMeetingLink.normalize(link) }
    private var invalid: Bool { !link.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && normalized == nil }
    private var botName: String { model.settings?.effectiveBotName ?? "Comma" }

    var body: some View {
        NavigationStack {
            SettingsPage(background: GroupedSurface.sheet) {
                header
                SettingsSection(Text("Google Meet link"), footer: linkFooter) {
                    HStack(spacing: 8) {
                        TextField("Google Meet link", text: $link, prompt: Text(verbatim: "meet.google.com/abc-defg-hij"))
                            .font(.body).foregroundStyle(CommaTheme.textPrimary)
                            .textContentType(.URL).keyboardType(.URL)
                            .textInputAutocapitalization(.never).autocorrectionDisabled()
                            .submitLabel(.next).focused($focus, equals: .link)
                            .onSubmit { focus = .title }
                            .accessibilityIdentifier("meetingJoinLink")
                        if normalized != nil {
                            CentralIcon("central-circle-check-fill", size: 20, relativeTo: .body)
                                .foregroundStyle(CommaTheme.successPrimary)
                                .transition(.opacity)
                                .accessibilityLabel("Valid link")
                        } else {
                            PasteButton(payloadType: String.self) { values in
                                // A calendar invitation pasted whole still gives its Meet link.
                                guard let value = values.first else { return }
                                link = values.lazy.compactMap(PersonalMeetingLink.find(in:)).first ?? value
                                if normalized != nil { focus = .title }
                            }
                            .labelStyle(.iconOnly).buttonBorderShape(.capsule)
                            .accessibilityIdentifier("meetingJoinPaste")
                        }
                    }
                    .animation(CommaMotion.stateChange, value: normalized != nil)
                    .surfaceRowFrame()
                }
                SettingsSection(Text("Meeting title (optional)")) {
                    TextField("Meeting title (optional)", text: $title, prompt: Text("Weekly Sync"))
                        .font(.body).foregroundStyle(CommaTheme.textPrimary)
                        .submitLabel(.go).focused($focus, equals: .title)
                        .onSubmit(join)
                        .surfaceRowFrame()
                        .accessibilityIdentifier("meetingJoinTitle")
                }
                if let error = model.joinError {
                    InlineError(message: error, dismiss: { model.joinError = nil })
                }
                Button(action: join) {
                    if model.joining { ProgressView().tint(.white) } else { Text("Invite bot") }
                }
                .buttonStyle(CommaButtonStyle())
                .disabled(normalized == nil || model.joining || model.atMeetingLimit)
                .accessibilityIdentifier("meetingJoinSubmit")
            }
            .pageTitle("Invite meeting bot")
            .sheetCloseButton(id: "meetingJoinClose") { dismiss() }
            .onChange(of: link) { _, _ in model.joinError = nil }
            .onChange(of: title) { _, value in
                if value.count > Self.titleLimit { title = String(value.prefix(Self.titleLimit)) }
            }
            .disabled(!model.scope.current)
        }
        .commaSheet([.medium, .large])
        .interactiveDismissDisabled(model.joining)
        .onAppear {
            model.joinError = nil
            focus = .link
        }
    }

    /// Who joins and where the notes go, as the desktop's dialog says it.
    private var header: some View {
        HStack(spacing: 12) {
            MeetingPlatformMark(size: tile, tile: true)
            Text("“\(botName)” joins as a guest and saves the transcript and summary to a Meeting Task.")
                .font(.subheadline).foregroundStyle(CommaTheme.textSecondary)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(.horizontal, 4)
    }

    private var linkFooter: Text {
        if invalid {
            return Text("Enter a Google Meet link or code, like abc-defg-hij.").foregroundStyle(CommaTheme.errorPrimary)
        }
        if model.atMeetingLimit {
            return Text("Your bot is already in a meeting. Let it leave before inviting it again.")
        }
        return Text("Paste a link from your calendar, or type the meeting code.")
    }

    private func join() {
        guard normalized != nil, !model.joining else { return }
        Task {
            guard let meeting = await model.join(link: link, title: title) else { return }
            let store = model.scope.store
            let name = meeting.botName ?? botName
            var toast = Toast(id: "personal-meeting-joined-\(meeting.id)", intent: .success,
                              message: String(localized: "Invited \(name) to the meeting"))
            if meeting.conversationID != nil {
                toast.action = Toast.Action(title: String(localized: "View task")) { store.openMeetingTask(meeting) }
            }
            store.toasts.show(toast)
            dismiss()
        }
    }
}
