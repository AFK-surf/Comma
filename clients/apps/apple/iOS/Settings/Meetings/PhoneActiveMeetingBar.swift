import SwiftUI
import CommaCore

/// The cloud bot's session in progress, floating over Home just above the status switcher in the switcher's glass:
/// the meeting and where the bot is, which opens its Meeting Task, and Leave, which sends the bot out. It is the
/// in-app side of what the Lock Screen's Live Activity shows. It keeps one height at every text size, as the
/// switcher does, so Home can keep its last rows clear of both.
struct PhoneActiveMeetingBar: View {
    let model: PhonePersonalMeetingsModel
    let meeting: PersonalMeeting

    static let height: CGFloat = 56
    private static let tile: CGFloat = 36

    var body: some View {
        let store = model.scope.store
        let leaving = model.leaving.contains(meeting.id) || meeting.phase == .leaving
        HStack(spacing: 8) {
            Button { store.openMeetingTask(meeting) } label: {
                HStack(spacing: 10) {
                    MeetingPlatformMark(size: Self.tile, tile: true)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(verbatim: meeting.displayTitle)
                            .font(.subheadline.weight(.semibold)).foregroundStyle(CommaTheme.textPrimary)
                            .lineLimit(1)
                        PersonalMeetingStatusLabel(phase: leaving ? .leaving : meeting.phase, font: .footnote)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(TactileButtonStyle(scale: 0.98))
            .disabled(meeting.conversationID == nil)
            .accessibilityElement(children: .combine)
            .accessibilityHint(meeting.conversationID == nil ? Text(verbatim: "") : Text("View task"))
            .accessibilityIdentifier("activeMeetingBarOpen")
            Button {
                Task { if !(await model.leave(meeting)) { store.reportMeetingLeaveFailed(meeting) } }
            } label: {
                if leaving { ProgressView().controlSize(.small).tint(CommaTheme.errorPrimary) } else { Text("Leave") }
            }
            .buttonStyle(PersonalMeetingLeaveButtonStyle(compact: true))
            .disabled(leaving)
            .accessibilityLabel("Leave meeting")
            .accessibilityIdentifier("activeMeetingBarLeave")
        }
        .padding(.leading, 10).padding(.trailing, 10)
        .frame(height: Self.height)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .commaGlass(in: Capsule())
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("activeMeetingBar")
    }
}

/// Home's follow of the cloud bot: only on the Home tab, in a personal workspace, for the account and workspace
/// shown. The model outlives a tab switch, so coming back shows the last state at once while the topic catches up.
struct PhoneActiveMeetingFollow: ViewModifier {
    let store: CommaStore
    @Binding var model: PhonePersonalMeetingsModel?
    @AppStorage(DebugFeatureFlags.personalMeetingBotKey) private var personalMeetingBotEnabled = false

    func body(content: Content) -> some View {
        let key = "\(store.boundaryToken)-\(store.workspace?.id ?? "")-\(personalMeetingBotEnabled)-\(store.workspace?.offersPersonalMeetingBot == true)"
        content.task(whileShowing: .home, id: key) {
            guard personalMeetingBotEnabled, let workspace = store.workspace, workspace.offersPersonalMeetingBot, store.session != nil else {
                model = nil
                return
            }
            let following: PhonePersonalMeetingsModel
            if let model, model.scope.current, model.scope.workspace.id == workspace.id {
                following = model
            } else {
                following = PhonePersonalMeetingsModel(store: store, workspace: workspace)
                model = following
            }
            await following.follow()
        }
    }
}
