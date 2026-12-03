import SwiftUI
import CommaCore

/// Settings › Meetings: the personal cloud meeting bot, as the desktop's Settings › Meeting › Cloud meeting bot.
/// The bot's sessions in progress come first with their actions, then inviting it, its settings, and the meetings it
/// recorded last, each opening its Meeting Task.
struct PhoneMeetingsSettingsView: View {
    @State var model: PhonePersonalMeetingsModel
    @State private var joinOpen = false
    @State private var nameOpen = false

    /// The recent meetings shown; the topic carries the last 20.
    private static let recentLimit = 10

    var body: some View {
        SettingsPage {
            if let error = model.scope.error {
                InlineError(message: error, retry: { Task { await model.refresh() } }, dismiss: { model.scope.error = nil })
            }
            if !model.loaded {
                ProgressView().frame(maxWidth: .infinity)
            } else if !model.supported {
                SettingsSection {
                    SettingsNote(icon: "icon-info") { Text("The cloud meeting bot is available in your personal workspace.") }
                }
            } else {
                active
                invite
                if model.settingsError, model.settings == nil {
                    InlineError(message: String(localized: "Could not load cloud bot settings."),
                                retry: { Task { await model.refresh() } })
                }
                if let settings = model.settings { configuration(settings) }
                recent
            }
        }
        .pageTitle("Meetings")
        .task { await model.follow() }
        .refreshable { await model.refresh() }
        .disabled(!model.scope.current)
        .sheet(isPresented: $joinOpen) { PhonePersonalMeetingJoinSheet(model: model) }
        .sheet(isPresented: $nameOpen) { PhoneMeetingBotNameSheet(model: model) }
    }

    // MARK: Sessions in progress

    @ViewBuilder private var active: some View {
        SettingsSection(Text("In a meeting")) {
            ForEach(model.activeMeetings) { meeting in
                PhoneActiveMeetingCard(model: model, meeting: meeting)
            }
        }
    }

    private var invite: some View {
        SettingsSection(footer: model.atMeetingLimit
            ? Text("Your bot is already in a meeting. Let it leave before inviting it again.")
            : Text("Your bot joins Google Meet calls for you and records them in the cloud.")) {
            Button { joinOpen = true } label: {
                SettingsRow(Text("Invite meeting bot"), provider: "googlemeet", role: .action) { EmptyView() }
            }
            .buttonStyle(SurfaceRowButtonStyle())
            .disabled(model.atMeetingLimit)
            .accessibilityIdentifier("inviteMeetingBot")
        }
    }

    // MARK: Settings

    @ViewBuilder private func configuration(_ settings: PersonalMeetingSettings) -> some View {
        let busy = model.saving
        SettingsSection(Text("Meeting bot"),
                        footer: Text("Participants see this name in Google Meet. The language is used for live captions and meeting notes.")) {
            Button { nameOpen = true } label: {
                SettingsRow(Text("Bot name"), value: Text(verbatim: settings.effectiveBotName)) { SettingsChevron() }
            }
            .buttonStyle(SurfaceRowButtonStyle())
            .accessibilityIdentifier("editMeetingBotName")
            Picker("Caption & summary language", selection: Binding(get: { settings.captionLanguage }, set: { language in
                Task { await model.update(PersonalMeetingSettingsChange(captionLanguage: language)) }
            })) {
                Text("Account language").tag(PersonalMeetingCaptionLanguage.auto)
                ForEach(PersonalMeetingCaptionLanguage.all) { language in
                    Text(verbatim: language.name).tag(language.id)
                }
                // A language another client chose that this list does not name keeps its row.
                if settings.captionLanguage != PersonalMeetingCaptionLanguage.auto,
                   !PersonalMeetingCaptionLanguage.all.contains(where: { $0.id == settings.captionLanguage }) {
                    Text(verbatim: settings.captionLanguage).tag(settings.captionLanguage)
                }
            }
            .labelsHidden().pickerStyle(.menu)
            .settingsPickerRow("Caption & summary language")
            .accessibilityIdentifier("meetingCaptionLanguage")
        }
        .disabled(busy)
        SettingsSection(Text("Calendar"), footer: Text("Joins calendar meetings that have a Google Meet link.")) {
            Picker("Calendar auto-join", selection: Binding(get: { settings.autojoin }, set: { mode in
                Task { await model.update(PersonalMeetingSettingsChange(autojoin: mode)) }
            })) {
                ForEach(PersonalMeetingAutojoin.allCases) { mode in Text(verbatim: mode.title).tag(mode) }
            }
            .labelsHidden().pickerStyle(.menu)
            .settingsPickerRow("Calendar auto-join")
            .accessibilityIdentifier("meetingAutojoin")
        }
        .disabled(busy)
        SettingsSection(Text("Recording"),
                        footer: Text("Saved audio stays with the transcript and summary. While Comma on your computer is recording a meeting, the bot does not join it by itself.")) {
            SettingsToggle(title: Text("Save meeting audio"), isOn: Binding(get: { settings.retainAudio }, set: { on in
                Task { await model.update(PersonalMeetingSettingsChange(retainAudio: on)) }
            }))
            .accessibilityIdentifier("meetingRetainAudio")
            SettingsToggle(title: Text("Prefer desktop recording"), isOn: Binding(get: { settings.preferLocalWhenDesktopActive }, set: { on in
                Task { await model.update(PersonalMeetingSettingsChange(preferLocalWhenDesktopActive: on)) }
            }))
            .accessibilityIdentifier("meetingPreferLocal")
        }
        .disabled(busy)
    }

    // MARK: Recent meetings

    @ViewBuilder private var recent: some View {
        if model.meetingsError {
            InlineError(message: String(localized: "Could not load recent meetings."), retry: { Task { await model.refresh() } })
        }
        SettingsSection(Text("Recent meetings")) {
            ForEach(model.recentMeetings.prefix(Self.recentLimit)) { meeting in
                PhoneRecentMeetingRow(meeting: meeting) { model.scope.store.openMeetingTask(meeting) }
            }
        }
    }
}

/// A session in progress: its meeting and the bot's state, then opening its Task or sending the bot out.
private struct PhoneActiveMeetingCard: View {
    let model: PhonePersonalMeetingsModel
    let meeting: PersonalMeeting
    @ScaledMetric(relativeTo: .body) private var tile: CGFloat = 40

    var body: some View {
        let leaving = model.leaving.contains(meeting.id) || meeting.phase == .leaving
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                MeetingPlatformMark(size: tile, tile: true)
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: meeting.displayTitle)
                        .font(.body.weight(.semibold)).foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(2)
                    PersonalMeetingStatusLabel(phase: leaving ? .leaving : meeting.phase)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .accessibilityElement(children: .combine)
            HStack(spacing: 8) {
                if meeting.conversationID != nil {
                    Button { model.scope.store.openMeetingTask(meeting) } label: {
                        Label { Text("View task") } icon: { CentralIcon("central-arrow-up-right", size: 16, relativeTo: .body) }
                    }
                    .buttonStyle(CommaButtonStyle(hierarchy: .secondary))
                    .accessibilityIdentifier("viewMeetingTask")
                }
                Button {
                    Task { if !(await model.leave(meeting)) { model.scope.store.reportMeetingLeaveFailed(meeting) } }
                } label: {
                    if leaving { ProgressView().tint(CommaTheme.errorPrimary) } else { Text("Leave meeting") }
                }
                .buttonStyle(PersonalMeetingLeaveButtonStyle())
                .disabled(leaving)
                .accessibilityIdentifier("leaveMeeting")
            }
        }
        .surfaceRowFrame(vertical: 14)
    }
}

/// A meeting the bot recorded: its title, when, and how it ended when it did not end well. A row with a Task opens it.
private struct PhoneRecentMeetingRow: View {
    let meeting: PersonalMeeting
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 12) {
                MeetingPlatformMark(size: 20)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: meeting.displayTitle).font(.body).foregroundStyle(CommaTheme.textPrimary).lineLimit(1)
                    HStack(spacing: 6) {
                        if let date = meeting.startedAt ?? meeting.endedAt {
                            Text(date, format: .dateTime.month(.abbreviated).day().hour().minute())
                                .foregroundStyle(CommaTheme.textTertiary)
                        }
                        if meeting.phase == .failed {
                            Text(verbatim: meeting.phase.label).foregroundStyle(CommaTheme.errorPrimary)
                        }
                    }
                    .font(.subheadline)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                if meeting.conversationID != nil { SettingsChevron() }
            }
            .surfaceRowFrame()
            .accessibilityElement(children: .combine)
        }
        .buttonStyle(SurfaceRowButtonStyle())
        .disabled(meeting.conversationID == nil)
    }
}

/// The bot's name in Google Meet. Blank goes back to the default name.
struct PhoneMeetingBotNameSheet: View {
    let model: PhonePersonalMeetingsModel
    @Environment(\.dismiss) private var dismiss
    @State private var draft = ""
    @FocusState private var focused: Bool

    static let maxLength = 60

    private var trimmed: String { draft.trimmingCharacters(in: .whitespacesAndNewlines) }
    private var unchanged: Bool { (trimmed.isEmpty ? nil : trimmed) == model.settings?.botName }

    var body: some View {
        NavigationStack {
            SettingsPage(background: GroupedSurface.sheet) {
                SettingsSection(footer: Text("Leave blank to use the default name.")) {
                    TextField("Bot name", text: $draft,
                              prompt: model.settings?.botName == nil ? Text(verbatim: model.settings?.effectiveBotName ?? "Comma") : Text("Default name"))
                        .font(.body).foregroundStyle(CommaTheme.textPrimary)
                        .textInputAutocapitalization(.words).autocorrectionDisabled()
                        .submitLabel(.done).focused($focused)
                        .onSubmit(save)
                        .surfaceRowFrame()
                        .accessibilityIdentifier("meetingBotName")
                }
                if let error = model.scope.error { InlineError(message: error, dismiss: { model.scope.error = nil }) }
            }
            .pageTitle("Bot name")
            .sheetCloseButton(id: "meetingBotNameClose") { dismiss() }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    if model.saving { ProgressView() } else {
                        Button("Save", action: save).fontWeight(.semibold).tint(CommaTheme.textPrimary).disabled(unchanged)
                    }
                }
            }
            .onChange(of: draft) { _, value in
                if value.count > Self.maxLength { draft = String(value.prefix(Self.maxLength)) }
            }
        }
        .commaSheet([.medium])
        .interactiveDismissDisabled(model.saving)
        .onAppear {
            draft = model.settings?.botName ?? ""
            model.scope.error = nil
            focused = true
        }
    }

    private func save() {
        guard !unchanged, !model.saving else { return dismiss() }
        Task {
            if await model.update(PersonalMeetingSettingsChange(botName: .some(trimmed.isEmpty ? nil : trimmed))) { dismiss() }
        }
    }
}
