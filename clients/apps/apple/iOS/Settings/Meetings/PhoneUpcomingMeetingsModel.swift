import Foundation
import Observation
import CommaCore

/// Video-conferencing platform parsed from the core's `upcomingMeetings` topic.
enum UpcomingMeetingPlatform: String, Equatable, Sendable {
    case googleMeet = "google_meet"
    case zoom
    case teams
    case lark
}

/// One upcoming or in-progress calendar meeting projected by `@comma/core`.
struct UpcomingMeeting: Identifiable, Equatable, Sendable {
    let id: String
    let occurrenceKey: String
    let title: String
    let startAt: String
    let endAt: String
    let attendeeCount: Int
    let meetingURL: String?
    let meetingPlatform: UpcomingMeetingPlatform?
    let meetCode: String?
    let htmlLink: String?
    let sourceToolkit: String
    let organizerSelf: Bool
    let botEligible: Bool

    static let defaultLeadSeconds: TimeInterval = 15 * 60

    var startDate: Date? { Self.parseISO8601(startAt) }
    var endDate: Date? { Self.parseISO8601(endAt) }
    var joinTargetURL: URL? { (meetingURL ?? htmlLink).flatMap(URL.init(string:)) }

    init?(_ object: NSDictionary) {
        guard let id = object.string("id"),
              let startAt = object.string("startAt"),
              let endAt = object.string("endAt") else { return nil }
        self.id = id
        self.occurrenceKey = object.string("occurrenceKey") ?? "\(id):\(startAt)"
        self.title = object.string("title") ?? String(localized: "Meeting")
        self.startAt = startAt
        self.endAt = endAt
        self.attendeeCount = max(0, object.int("attendeeCount") ?? 0)
        self.meetingURL = object.string("meetingUrl")
        self.meetingPlatform = object.string("meetingPlatform").flatMap(UpcomingMeetingPlatform.init(rawValue:))
        self.meetCode = object.string("meetCode")
        self.htmlLink = object.string("htmlLink")
        self.sourceToolkit = object.string("sourceToolkit") ?? "googlecalendar"
        self.organizerSelf = object.optionalBool("organizerSelf") ?? false
        self.botEligible = object.optionalBool("botEligible") ?? false
    }

    init(
        id: String,
        occurrenceKey: String? = nil,
        title: String,
        startAt: String,
        endAt: String,
        attendeeCount: Int = 0,
        meetingURL: String? = nil,
        meetingPlatform: UpcomingMeetingPlatform? = nil,
        meetCode: String? = nil,
        htmlLink: String? = nil,
        sourceToolkit: String = "googlecalendar",
        organizerSelf: Bool = false,
        botEligible: Bool = false
    ) {
        self.id = id
        self.occurrenceKey = occurrenceKey ?? "\(id):\(startAt)"
        self.title = title
        self.startAt = startAt
        self.endAt = endAt
        self.attendeeCount = max(0, attendeeCount)
        self.meetingURL = meetingURL
        self.meetingPlatform = meetingPlatform
        self.meetCode = meetCode
        self.htmlLink = htmlLink
        self.sourceToolkit = sourceToolkit
        self.organizerSelf = organizerSelf
        self.botEligible = botEligible
    }

    func isDue(at now: Date, leadSeconds: TimeInterval = Self.defaultLeadSeconds) -> Bool {
        guard let start = startDate, let end = endDate else { return false }
        return end > now && start.timeIntervalSince(now) <= leadSeconds
    }

    func countdownText(at now: Date) -> String {
        guard let start = startDate else { return String(localized: "Now") }
        let diff = start.timeIntervalSince(now)
        if diff > 0 {
            if diff < 60 { return String(localized: "In < 1m") }
            let minutes = Int(ceil(diff / 60))
            if minutes >= 60 {
                let hours = minutes / 60
                let rem = minutes % 60
                return String(localized: "In \(hours)h \(rem)m")
            }
            return String(localized: "In \(minutes)m")
        }
        let started = Int(floor(-diff / 60))
        if started < 1 { return String(localized: "Now") }
        return String(localized: "Started \(started)m ago")
    }

    func metaLine(at now: Date) -> String {
        let countdown = countdownText(at: now)
        if attendeeCount > 1 {
            return "\(countdown) • \(String(localized: "\(attendeeCount) people invited"))"
        }
        if attendeeCount == 1 {
            return "\(countdown) • \(String(localized: "1 person invited"))"
        }
        return countdown
    }

    var joinButtonTitle: String {
        guard meetingURL != nil else { return String(localized: "Open in Calendar") }
        switch meetingPlatform {
        case .googleMeet: return String(localized: "Join Google Meet")
        case .zoom: return String(localized: "Join Zoom")
        case .teams: return String(localized: "Join Microsoft Teams")
        case .lark: return String(localized: "Join Feishu")
        case nil: return String(localized: "Join meeting")
        }
    }

    func matchesBot(_ bot: PersonalMeeting) -> Bool {
        guard bot.isActive else { return false }
        if let code = meetCode?.lowercased(), let botCode = bot.meetCode?.lowercased(), code == botCode {
            return true
        }
        if let url = meetingURL?.lowercased(), let botURL = bot.meetURL?.lowercased(), url == botURL {
            return true
        }
        return false
    }

    /// True when `dueMeetings` already displays a bot-eligible upcoming reminder covering `bot`,
    /// so `HomeView` avoids rendering a duplicate `PhoneActiveMeetingBar`.
    static func coversActiveBot(_ bot: PersonalMeeting, in dueMeetings: [UpcomingMeeting]) -> Bool {
        guard bot.isActive else { return false }
        return dueMeetings.contains { $0.botEligible && $0.meetingURL != nil && $0.matchesBot(bot) }
    }

    private static func parseISO8601(_ value: String) -> Date? {
        if let date = try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(value) {
            return date
        }
        return try? Date.ISO8601FormatStyle(includingFractionalSeconds: false).parse(value)
    }
}

/// Follows the core's `upcomingMeetings` topic for one workspace while Home is visible.
@MainActor @Observable
final class PhoneUpcomingMeetingsModel {
    let feed: WorkspaceTopic
    var scope: WorkspaceSettingsScope { feed.scope }
    private(set) var calendarConnected = false
    private(set) var meetings: [UpcomingMeeting] = []
    private(set) var dismissedKeys: Set<String> = []
    private(set) var now = Date()
    private(set) var sendingOccurrenceKey: String?

    init(store: CommaStore, workspace: Workspace) {
        feed = WorkspaceTopic(store: store, workspace: workspace, topic: "upcomingMeetings",
                              parameters: ["prefer": workspace.id], workspaceField: true)
    }

    var dueMeetings: [UpcomingMeeting] {
        meetings.filter { !dismissedKeys.contains($0.occurrenceKey) && $0.isDue(at: now) }
    }

    func coversActiveBot(_ bot: PersonalMeeting) -> Bool {
        UpcomingMeeting.coversActiveBot(bot, in: dueMeetings)
    }

    func follow() async {
        let ticker = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(15))
                guard let self, !Task.isCancelled else { break }
                if !self.meetings.isEmpty { self.now = Date() }
            }
        }
        defer { ticker.cancel() }
        await feed.follow { [weak self] value in self?.read(value) }
    }

    func read(_ value: CoreJSON) {
        guard let object = value.object else { return }
        now = Date()
        calendarConnected = object.bool("calendarConnected")
        meetings = object.objects("meetings").compactMap(UpcomingMeeting.init)
        let keys = (object["dismissedKeys"] as? [String]) ?? []
        dismissedKeys = Set(keys)
    }

    func dismiss(_ meeting: UpcomingMeeting) async {
        dismissedKeys.insert(meeting.occurrenceKey)
        _ = await scope.perform("upcomingMeetings.dismiss",
                                ["occurrenceKey": meeting.occurrenceKey],
                                workspaceParameter: false)
    }

    func refresh() async {
        _ = await scope.perform("upcomingMeetings.refresh",
                                ["prefer": scope.workspace.id],
                                workspaceParameter: false)
    }

    func sendBot(for meeting: UpcomingMeeting, using botModel: PhonePersonalMeetingsModel) async -> PersonalMeeting? {
        guard let url = meeting.meetingURL, sendingOccurrenceKey == nil else { return nil }
        sendingOccurrenceKey = meeting.occurrenceKey
        defer { sendingOccurrenceKey = nil }
        if let settings = botModel.settings, !settings.enabled {
            var enable = PersonalMeetingSettingsChange()
            enable.enabled = true
            _ = await botModel.update(enable)
        }
        return await botModel.join(link: url, title: meeting.title)
    }
}
