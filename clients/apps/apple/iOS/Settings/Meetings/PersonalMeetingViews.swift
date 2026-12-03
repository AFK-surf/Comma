import SwiftUI

/// Google Meet's mark, the desktop's artwork (`GoogleMeetProviderLogo`). On a `tile` it stands on a small rounded
/// card, as the desktop's app tiles stand in for the meeting app's icon.
struct MeetingPlatformMark: View {
    var size: CGFloat = 20
    var tile = false

    var body: some View {
        if tile {
            Image(decorative: "provider-googlemeet").resizable().scaledToFit()
                .frame(width: size * 0.6, height: size * 0.6)
                .frame(width: size, height: size)
                .background(CommaTheme.cardPrimary, in: RoundedRectangle(cornerRadius: size * 0.28, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                        .strokeBorder(CommaTheme.borderPrimary, lineWidth: 0.5)
                }
                .accessibilityHidden(true)
        } else {
            Image(decorative: "provider-googlemeet").resizable().scaledToFit()
                .frame(width: size, height: size)
                .accessibilityHidden(true)
        }
    }
}

extension PersonalMeeting.Phase {
    var tint: Color {
        switch self {
        case .joining: CommaTheme.brandSolid
        case .waitingRoom: CommaTheme.attention
        case .inMeeting: CommaTheme.successPrimary
        case .leaving: CommaTheme.textTertiary
        case .ended: CommaTheme.textQuaternary
        case .failed: CommaTheme.errorPrimary
        }
    }

    /// The bot is working toward the call or recording it: its dot breathes. Waiting and leaving rest.
    var pulses: Bool { self == .joining || self == .inMeeting }
}

/// Where the bot is: a dot in the state's colour, breathing while the bot joins or records, then the state's name.
struct PersonalMeetingStatusLabel: View {
    let phase: PersonalMeeting.Phase
    var font: Font = .subheadline

    var body: some View {
        HStack(spacing: 6) {
            PersonalMeetingStatusDot(phase: phase)
            Text(verbatim: phase.label).font(font).foregroundStyle(CommaTheme.textSecondary).lineLimit(1)
        }
        .accessibilityElement(children: .combine)
    }
}

struct PersonalMeetingStatusDot: View {
    let phase: PersonalMeeting.Phase
    @ScaledMetric(relativeTo: .subheadline) private var side: CGFloat = 8
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        ZStack {
            if phase.pulses && !reduceMotion {
                // A halo grows out of the dot and fades, then starts over at once.
                PhaseAnimator([false, true]) { expanded in
                    Circle().fill(phase.tint)
                        .scaleEffect(expanded ? 2.6 : 1)
                        .opacity(expanded ? 0 : 0.45)
                } animation: { expanded in expanded ? .easeOut(duration: 1.4) : nil }
            }
            Circle().fill(phase.tint)
        }
        .frame(width: side, height: side)
        .accessibilityHidden(true)
    }
}

/// The red action that sends the bot out of a call, in the capsule of `CommaButtonStyle`: tinted rather than
/// filled, so it reads as destructive without outweighing the page. Full width it takes `CommaButtonStyle`'s type too,
/// so beside View task the two labels match.
struct PersonalMeetingLeaveButtonStyle: ButtonStyle {
    var compact = false
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(compact ? .subheadline.weight(.semibold) : .body)
            .lineLimit(1)
            .padding(.horizontal, compact ? 14 : 0)
            .frame(maxWidth: compact ? nil : .infinity, minHeight: compact ? 32 : 44)
            .foregroundStyle(isEnabled ? CommaTheme.errorPrimary : CommaTheme.textPlaceholder)
            .background((isEnabled ? CommaTheme.errorPrimary : CommaTheme.textPlaceholder).opacity(0.12), in: Capsule())
            .contentShape(Capsule())
            .scaleEffect(configuration.isPressed ? 0.98 : 1)
            .opacity(configuration.isPressed ? 0.85 : 1)
            .animation(configuration.isPressed ? .easeOut(duration: 0.05) : CommaMotion.release, value: configuration.isPressed)
    }
}

extension CommaStore {
    /// Opens a cloud bot session's Meeting Task.
    func openMeetingTask(_ meeting: PersonalMeeting) {
        guard let conversation = meeting.conversationID else { return }
        Task { await openTask(id: conversation, group: meeting.groupID) }
    }

    /// Says that the bot could not be asked to leave `meeting`.
    func reportMeetingLeaveFailed(_ meeting: PersonalMeeting) {
        toasts.show(Toast(id: "personal-meeting-leave-\(meeting.id)", intent: .error,
                          message: String(localized: "Could not ask the meeting bot to leave. Try again."),
                          answersMember: true))
    }
}
