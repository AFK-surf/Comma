import SwiftUI
import CommaCore

/// Upcoming calendar meeting reminder strip on Home, designed natively for iOS:
/// aligns to `PlatformCarousel`'s 20pt margins and `PlatformCard`'s 20pt continuous hairline surface,
/// keeps idle actions on a single thumb-friendly capsule row, embeds active cloud bot status in a
/// recessed well with an inline Join shortcut, and uses native horizontal paging (`viewAligned`)
/// when multiple meetings are due.
struct PhoneUpcomingMeetingCard: View {
    let model: PhoneUpcomingMeetingsModel
    let botModel: PhonePersonalMeetingsModel?
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeKey: String?

    private static let tileSize: CGFloat = 38
    private static let soonThreshold: TimeInterval = 5 * 60
    private static let cardSpacing: CGFloat = 10

    var body: some View {
        let due = model.dueMeetings
        if due.isEmpty {
            EmptyView()
        } else {
            let currentKey = activeKey.flatMap { key in due.contains(where: { $0.occurrenceKey == key }) ? key : nil }
                ?? due.first?.occurrenceKey

            VStack(alignment: .leading, spacing: 8) {
                if due.count == 1, let meeting = due.first {
                    meetingCard(for: meeting)
                        .padding(.horizontal, PlatformCarousel.margin)
                } else {
                    ScrollView(.horizontal) {
                        LazyHStack(alignment: .top, spacing: Self.cardSpacing) {
                            ForEach(due, id: \.occurrenceKey) { meeting in
                                meetingCard(for: meeting)
                                    .containerRelativeFrame(.horizontal) { width, _ in
                                        max(260, width - PlatformCarousel.margin * 2 - 14)
                                    }
                                    .id(meeting.occurrenceKey)
                            }
                        }
                        .scrollTargetLayout()
                    }
                    .scrollIndicators(.hidden)
                    .scrollTargetBehavior(.viewAligned)
                    .scrollPosition(id: $activeKey)
                    .contentMargins(.horizontal, PlatformCarousel.margin, for: .scrollContent)

                    HStack(spacing: 5) {
                        ForEach(due, id: \.occurrenceKey) { meeting in
                            let selected = meeting.occurrenceKey == currentKey
                            Capsule()
                                .fill(selected ? CommaTheme.textSecondary : CommaTheme.borderPrimary)
                                .frame(width: selected ? 14 : 5, height: 5)
                        }
                    }
                    .frame(maxWidth: .infinity)
                    .animation(CommaMotion.settle(reduced: reduceMotion), value: currentKey)
                    .accessibilityHidden(true)
                }
            }
            .onChange(of: due.map(\.occurrenceKey)) { _, keys in
                if let activeKey, !keys.contains(activeKey) {
                    self.activeKey = keys.first
                }
            }
            .accessibilityElement(children: .contain)
            .accessibilityIdentifier("upcomingMeetingCard")
        }
    }

    @ViewBuilder
    private func meetingCard(for meeting: UpcomingMeeting) -> some View {
        let matchedBot = botModel?.supported == true
            ? botModel?.meetings.first(where: { meeting.matchesBot($0) })
            : nil
        let showBot = botModel?.supported == true && meeting.botEligible && meeting.meetingURL != nil
        let sendingBot = model.sendingOccurrenceKey == meeting.occurrenceKey
        let urgencyTint = Self.urgencyTint(for: meeting, at: model.now)
        let shape = RoundedRectangle(cornerRadius: PlatformCard.radius, style: .continuous)
        let sessionShape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let hasActiveBot = showBot && matchedBot != nil

        VStack(alignment: .leading, spacing: 11) {
            HStack(alignment: .center, spacing: 11) {
                ZStack(alignment: .bottomTrailing) {
                    UpcomingMeetingPlatformTile(meeting: meeting, size: Self.tileSize)
                    if let bot = matchedBot, showBot {
                        let leaving = botModel?.leaving.contains(bot.id) == true || bot.phase == .leaving
                        let badgeTint: Color = leaving
                            ? CommaTheme.textQuaternary
                            : (bot.phase == .inMeeting ? CommaTheme.successPrimary
                               : (bot.phase == .waitingRoom ? CommaTheme.attention : CommaTheme.brandSolid))
                        Circle()
                            .fill(badgeTint)
                            .frame(width: 8, height: 8)
                            .padding(2)
                            .background(CommaTheme.cardPrimary, in: Circle())
                            .offset(x: 3, y: 3)
                            .transition(.scale(scale: 0.5).combined(with: .opacity))
                            .accessibilityHidden(true)
                    }
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: meeting.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(CommaTheme.textPrimary)
                        .lineLimit(1)
                    HStack(spacing: 6) {
                        if !hasActiveBot, let urgencyTint {
                            Circle()
                                .fill(urgencyTint)
                                .frame(width: 6, height: 6)
                                .accessibilityHidden(true)
                        }
                        Text(verbatim: meeting.metaLine(at: model.now))
                            .font(.footnote.monospacedDigit())
                            .foregroundStyle(CommaTheme.textSecondary)
                            .lineLimit(1)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)

                Button {
                    Task { await model.dismiss(meeting) }
                } label: {
                    CentralIcon("icon-close", size: 15)
                        .foregroundStyle(CommaTheme.textQuaternary)
                        .frame(width: 32, height: 32)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TactileButtonStyle(scale: 0.92))
                .accessibilityLabel("Dismiss reminder")
                .accessibilityIdentifier("upcomingMeetingDismiss")
            }

            if let bot = matchedBot, showBot, let botModel {
                let leaving = botModel.leaving.contains(bot.id) || bot.phase == .leaving
                let phase: PersonalMeeting.Phase = leaving ? .leaving : bot.phase

                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        PersonalMeetingStatusLabel(phase: phase, font: .footnote)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if let url = meeting.joinTargetURL {
                            Button {
                                openURL(url)
                            } label: {
                                HStack(spacing: 3) {
                                    Text("Join")
                                        .font(.footnote.weight(.medium))
                                    CentralIcon("central-arrow-up-right", size: 12, relativeTo: .footnote)
                                }
                                .foregroundStyle(CommaTheme.brandSolid)
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .background(CommaTheme.cardPrimary, in: Capsule())
                                .overlay(Capsule().strokeBorder(CommaTheme.borderPrimary, lineWidth: 0.5))
                            }
                            .buttonStyle(TactileButtonStyle(scale: 0.96))
                            .accessibilityLabel(meeting.joinButtonTitle)
                            .accessibilityIdentifier("upcomingMeetingJoin")
                        }
                    }

                    HStack(spacing: 8) {
                        if bot.conversationID != nil {
                            Button {
                                botModel.scope.store.openMeetingTask(bot)
                            } label: {
                                Label { Text("View task") } icon: {
                                    CentralIcon("central-arrow-up-right", size: 15, relativeTo: .footnote)
                                }
                                .font(.footnote.weight(.medium))
                                .lineLimit(1)
                            }
                            .buttonStyle(CommaButtonStyle(hierarchy: .secondary))
                            .accessibilityIdentifier("upcomingMeetingViewBotTask")
                        }
                        Button {
                            Task {
                                if !(await botModel.leave(bot)) {
                                    botModel.scope.store.reportMeetingLeaveFailed(bot)
                                }
                            }
                        } label: {
                            if leaving {
                                ProgressView().controlSize(.small).tint(CommaTheme.errorPrimary)
                            } else {
                                Text("Leave")
                                    .font(.footnote.weight(.medium))
                            }
                        }
                        .buttonStyle(PersonalMeetingLeaveButtonStyle())
                        .disabled(leaving)
                        .accessibilityLabel("Leave meeting")
                        .accessibilityIdentifier("upcomingMeetingLeaveBot")
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                .background(CommaTheme.bgSecondary, in: sessionShape)
                .overlay(sessionShape.strokeBorder(CommaTheme.borderPrimary.opacity(0.6), lineWidth: 0.5))
                .transition(.opacity.combined(with: .scale(scale: 0.97, anchor: .top)))
            } else {
                HStack(spacing: 8) {
                    if let url = meeting.joinTargetURL {
                        Button {
                            openURL(url)
                        } label: {
                            Text(verbatim: meeting.joinButtonTitle)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.white)
                                .lineLimit(1)
                                .minimumScaleFactor(0.9)
                                .frame(maxWidth: .infinity)
                                .frame(height: 40)
                                .padding(.horizontal, 12)
                                .background(CommaTheme.brandSolid, in: Capsule())
                        }
                        .buttonStyle(TactileButtonStyle(scale: 0.97))
                        .accessibilityIdentifier("upcomingMeetingJoin")
                    }

                    if showBot, let botModel {
                        Button {
                            Task { _ = await model.sendBot(for: meeting, using: botModel) }
                        } label: {
                            HStack(spacing: 6) {
                                if sendingBot {
                                    ProgressView().controlSize(.small)
                                } else {
                                    CommaMark(size: 15)
                                        .foregroundStyle(CommaTheme.textPrimary)
                                }
                                Text(verbatim: sendingBot
                                     ? String(localized: "Sending…")
                                     : String(localized: "Comma Bot"))
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(CommaTheme.textPrimary)
                                    .lineLimit(1)
                            }
                            .frame(height: 40)
                            .padding(.horizontal, 14)
                            .background(CommaTheme.bgPrimary, in: Capsule())
                            .overlay(Capsule().strokeBorder(CommaTheme.borderPrimary, lineWidth: 1))
                        }
                        .buttonStyle(TactileButtonStyle(scale: 0.97))
                        .disabled(sendingBot || botModel.joining)
                        .opacity(sendingBot || botModel.joining ? 0.6 : 1)
                        .accessibilityLabel(String(localized: "Have Comma Bot join"))
                        .accessibilityIdentifier("upcomingMeetingSendBot")
                    }
                }
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 13)
        .background(CommaTheme.cardPrimary, in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(CommaTheme.borderPrimary, lineWidth: 1))
        .animation(CommaMotion.settle(reduced: reduceMotion), value: hasActiveBot)
    }

    private static func urgencyTint(for meeting: UpcomingMeeting, at now: Date) -> Color? {
        guard let start = meeting.startDate else { return CommaTheme.successPrimary }
        let diff = start.timeIntervalSince(now)
        if diff <= 0 { return CommaTheme.successPrimary }
        if diff <= soonThreshold { return CommaTheme.attention }
        return nil
    }
}

/// Home's follow of upcoming calendar meetings for any signed-in non-guest workspace.
struct PhoneUpcomingMeetingsFollow: ViewModifier {
    let store: CommaStore
    @Binding var model: PhoneUpcomingMeetingsModel?

    func body(content: Content) -> some View {
        let key = "\(store.boundaryToken)-\(store.workspace?.id ?? "")"
        content.task(whileShowing: .home, id: key) {
            guard let workspace = store.workspace, workspace.kind != "guest", store.session != nil else {
                model = nil
                return
            }
            let following: PhoneUpcomingMeetingsModel
            if let model, model.scope.current, model.scope.workspace.id == workspace.id {
                following = model
            } else {
                following = PhoneUpcomingMeetingsModel(store: store, workspace: workspace)
                model = following
            }
            await following.follow()
        }
    }
}
