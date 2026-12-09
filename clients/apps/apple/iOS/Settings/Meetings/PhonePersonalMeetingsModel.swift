import Foundation
import Observation
import CommaCore

/// A Google Meet link or a bare meeting code (`abc-defg-hij`), as the desktop's join dialog accepts them
/// (`normalizeGoogleMeetInput`): the canonical `https://meet.google.com/<code>` URL, or nil for anything else.
enum PersonalMeetingLink {
    private static let host = "meet.google.com/"
    private static let codeLength = 12

    static func normalize(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if isCode(trimmed) { return url(trimmed) }
        var rest = Substring(trimmed)
        for scheme in ["https://", "http://"] where rest.prefix(scheme.count).lowercased() == scheme {
            rest = rest.dropFirst(scheme.count)
            break
        }
        guard rest.prefix(host.count).lowercased() == host else { return nil }
        rest = rest.dropFirst(host.count)
        let code = rest.prefix(codeLength)
        guard isCode(code) else { return nil }
        // After the code only a path, query or fragment may follow (`?authuser=0`, `/`).
        guard let next = rest.dropFirst(codeLength).first else { return url(code) }
        return "/?#".contains(next) ? url(code) : nil
    }

    /// The first Meet link or code in a pasted text, such as a calendar invitation's.
    static func find(in text: String) -> String? {
        if let whole = normalize(text) { return whole }
        let separators = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "<>\"'()[]"))
        return text.components(separatedBy: separators).lazy.compactMap(normalize).first
    }

    /// The meeting code of a canonical link: `abc-defg-hij`.
    static func code(of link: String) -> String? {
        guard let normalized = normalize(link) else { return nil }
        return String(normalized.suffix(codeLength))
    }

    private static func isCode(_ text: some StringProtocol) -> Bool {
        let parts = text.split(separator: "-", omittingEmptySubsequences: false)
        return parts.map(\.count) == [3, 4, 3]
            && parts.allSatisfy { $0.allSatisfy { $0.isASCII && $0.isLetter } }
    }

    private static func url(_ code: some StringProtocol) -> String { "https://meet.google.com/" + code.lowercased() }
}

/// When the bot joins calendar meetings by itself (`calendarAutojoinMode`, the server's five modes).
enum PersonalMeetingAutojoin: String, CaseIterable, Identifiable, Sendable {
    case off
    case selected
    case organizedByMe = "organized_by_me"
    case externalOnly = "external_only"
    case allNonSolo = "all_non_solo"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .off: String(localized: "Off")
        case .selected: String(localized: "Selected meetings")
        case .organizedByMe: String(localized: "Meetings I host")
        case .externalOnly: String(localized: "With external guests")
        case .allNonSolo: String(localized: "All meetings")
        }
    }
}

/// The caption and summary languages the bot offers (BCP-47), each named in its own language.
struct PersonalMeetingCaptionLanguage: Identifiable, Sendable {
    let id: String
    let name: String

    static let auto = "auto"
    static let all: [Self] = [
        .init(id: "en-US", name: "English (US)"), .init(id: "en-GB", name: "English (UK)"),
        .init(id: "cmn-Hans-CN", name: "简体中文"), .init(id: "cmn-Hant-TW", name: "繁體中文"),
        .init(id: "ja-JP", name: "日本語"), .init(id: "ko-KR", name: "한국어"), .init(id: "fr-FR", name: "Français"),
        .init(id: "de-DE", name: "Deutsch"), .init(id: "es-ES", name: "Español (España)"),
        .init(id: "es-MX", name: "Español (México)"), .init(id: "ru-RU", name: "Русский"),
    ]
}

/// The bot's saved settings, as the `personalMeetings` topic gives them.
struct PersonalMeetingSettings: Equatable, Sendable {
    var enabled: Bool = false
    var botName: String?
    var effectiveBotName: String
    var captionLanguage: String
    var autojoin: PersonalMeetingAutojoin
    var preferLocalWhenDesktopActive: Bool
    var retainAudio: Bool
    var maxActiveMeetings: Int
    var revision: Int

    init?(_ object: NSDictionary?) {
        guard let object else { return nil }
        enabled = object.optionalBool("enabled") ?? false
        botName = object.string("botName")
        effectiveBotName = object.string("effectiveBotName") ?? "Comma"
        captionLanguage = object.string("captionLanguage") ?? PersonalMeetingCaptionLanguage.auto
        autojoin = object.string("calendarAutojoinMode").flatMap(PersonalMeetingAutojoin.init(rawValue:)) ?? .off
        preferLocalWhenDesktopActive = object.optionalBool("preferLocalWhenDesktopActive") ?? true
        retainAudio = object.optionalBool("retainAudio") ?? true
        maxActiveMeetings = max(1, object.int("maxActiveMeetings") ?? 1)
        revision = object.int("revision") ?? 0
    }
}

/// One change to the bot's settings: only the fields set are sent.
struct PersonalMeetingSettingsChange: Equatable, Sendable {
    var enabled: Bool?
    /// `.some(nil)` goes back to the default name.
    var botName: String??
    var captionLanguage: String?
    var autojoin: PersonalMeetingAutojoin?
    var preferLocalWhenDesktopActive: Bool?
    var retainAudio: Bool?

    /// The `personalMeetings.updateSettings` fields of this change, beside the group and the revision it was made on.
    func params(groupID: String, revision: Int?) -> [String: Any] {
        var params: [String: Any] = ["groupId": groupID]
        if let enabled { params["enabled"] = enabled }
        if let botName { params["botName"] = botName.map { $0 as Any } ?? NSNull() }
        if let captionLanguage { params["captionLanguage"] = captionLanguage }
        if let autojoin { params["calendarAutojoinMode"] = autojoin.rawValue }
        if let preferLocalWhenDesktopActive { params["preferLocalWhenDesktopActive"] = preferLocalWhenDesktopActive }
        if let retainAudio { params["retainAudio"] = retainAudio }
        if let revision { params["revision"] = revision }
        return params
    }

    func applied(to settings: PersonalMeetingSettings) -> PersonalMeetingSettings {
        var next = settings
        if let enabled { next.enabled = enabled }
        if let botName {
            next.botName = botName
            if let name = botName { next.effectiveBotName = name }
        }
        if let captionLanguage { next.captionLanguage = captionLanguage }
        if let autojoin { next.autojoin = autojoin }
        if let preferLocalWhenDesktopActive { next.preferLocalWhenDesktopActive = preferLocalWhenDesktopActive }
        if let retainAudio { next.retainAudio = retainAudio }
        return next
    }
}

/// One cloud bot session.
struct PersonalMeeting: Identifiable, Equatable, Sendable {
    /// Where the bot is, as the person reads it. The core already folds `provisioning`/`scheduled` into joining and
    /// `active` into in-meeting; an older core's raw statuses read the same.
    enum Phase: Equatable, Sendable {
        case joining, waitingRoom, inMeeting, leaving, ended, failed

        init(_ status: String) {
            switch status {
            case "provisioning", "scheduled", "joining": self = .joining
            case "waiting_room": self = .waitingRoom
            case "active", "in_meeting": self = .inMeeting
            case "leaving": self = .leaving
            case "failed", "error", "rejected", "denied", "timed_out": self = .failed
            default: self = .ended
            }
        }

        var label: String {
            switch self {
            case .joining: String(localized: "Bot joining…")
            case .waitingRoom: String(localized: "Waiting to be admitted")
            case .inMeeting: String(localized: "Cloud bot recording")
            case .leaving: String(localized: "Bot leaving…")
            case .ended: String(localized: "Ended")
            case .failed: String(localized: "Failed")
            }
        }
    }

    static let activeStatuses: Set<String> = ["provisioning", "scheduled", "joining", "waiting_room", "active", "in_meeting", "leaving"]

    let id: String
    let groupID: String
    let status: String
    let meetURL: String?
    let meetCode: String?
    let title: String?
    let botName: String?
    let conversationID: String?
    let startedAt: Date?
    let endedAt: Date?

    init?(_ object: NSDictionary, fallbackGroupID: String) {
        guard let id = object.string("meetingId") else { return nil }
        self.id = id
        groupID = object.string("groupId") ?? fallbackGroupID
        status = object.string("status") ?? "joining"
        meetURL = object.string("meetUrl")
        meetCode = object.string("meetCode")
        title = object.string("title")
        botName = object.string("botName")
        conversationID = object.string("conversationId")
        startedAt = object.string("startedAt").flatMap(Self.date)
        endedAt = object.string("endedAt").flatMap(Self.date)
    }

    var phase: Phase { Phase(status) }
    var isActive: Bool { Self.activeStatuses.contains(status) }

    /// The meeting's title, else its code, else the platform.
    var displayTitle: String {
        title ?? meetCode ?? meetURL.flatMap(PersonalMeetingLink.code(of:)) ?? "Google Meet"
    }

    private static func date(_ text: String) -> Date? {
        (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(text)) ?? (try? Date(text, strategy: .iso8601))
    }
}

extension Workspace {
    /// The personal cloud meeting bot belongs to personal (`standard`) workspaces only, as the core's capabilities
    /// say; older servers leave a personal workspace's kind out. The server still authorizes each call.
    var offersPersonalMeetingBot: Bool { (kind ?? "standard") == "standard" }
}

/**
 * The personal cloud meeting bot of one Workspace: its settings and recent sessions from the core's
 * `personalMeetings` topic, and the person's join, leave and settings changes.
 *
 * Bounds (the core's `personal-meetings.ts`): a subscription reads the settings and the last 20 sessions once; the
 * core refreshes the list every 5 s only while a session is active and the page or Home bar follows the topic.
 */
@MainActor @Observable
final class PhonePersonalMeetingsModel {
    let feed: WorkspaceTopic
    var scope: WorkspaceSettingsScope { feed.scope }
    private(set) var supported = false
    private(set) var groupID: String
    private(set) var meetings: [PersonalMeeting] = []
    private(set) var settingsError = false
    private(set) var meetingsError = false
    /// The settings the topic gave last.
    private(set) var savedSettings: PersonalMeetingSettings?
    /// A change on its way, shown until the topic carries it or the save fails.
    private(set) var pendingSettings: PersonalMeetingSettings?
    private(set) var saving = false
    private(set) var joining = false
    private(set) var leaving: Set<String> = []
    /// Why the last join failed, for the join sheet to show under its link.
    var joinError: String?
    /// The topic has given one value only: what it shows arrived with the page, not while the person watched, so it
    /// appears in place rather than moving in.
    private(set) var firstRead = true
    @ObservationIgnored private var hasRead = false

    init(store: CommaStore, workspace: Workspace) {
        feed = WorkspaceTopic(store: store, workspace: workspace, topic: "personalMeetings",
                              parameters: ["prefer": workspace.id], workspaceField: true)
        groupID = workspace.groupID
    }

    var loaded: Bool { feed.loaded }
    var settings: PersonalMeetingSettings? { pendingSettings ?? savedSettings }
    var activeMeetings: [PersonalMeeting] { meetings.filter(\.isActive) }
    var activeMeeting: PersonalMeeting? { meetings.first(where: \.isActive) }
    var recentMeetings: [PersonalMeeting] { meetings.filter { !$0.isActive } }
    /// The bot is in as many meetings as it may be at once.
    var atMeetingLimit: Bool { activeMeetings.count >= (settings?.maxActiveMeetings ?? 1) }

    func follow() async {
        await feed.follow { [weak self] value in self?.read(value) }
    }

    /// Takes the topic's value in. Settings older than a change still on its way keep the change shown. Only what
    /// changed is set, so the 5 s refresh of a session in progress redraws nothing when the list is the same.
    func read(_ value: CoreJSON) {
        guard let object = value.object else { return }
        if hasRead, firstRead { firstRead = false }
        hasRead = true
        set(\.supported, object.bool("supported"))
        set(\.groupID, object.string("groupId") ?? scope.workspace.groupID)
        set(\.settingsError, object.bool("settingsError"))
        set(\.meetingsError, object.bool("meetingsError"))
        let next = PersonalMeetingSettings(object.object("settings"))
        set(\.savedSettings, next)
        if let pending = pendingSettings, let next, !saving, next == pending || next.revision > pending.revision {
            pendingSettings = nil
        }
        set(\.meetings, object.objects("meetings").compactMap { PersonalMeeting($0, fallbackGroupID: groupID) })
        set(\.leaving, leaving.filter { id in meetings.contains { $0.id == id && $0.isActive && $0.phase != .leaving } })
    }

    private func set<T: Equatable>(_ key: ReferenceWritableKeyPath<PhonePersonalMeetingsModel, T>, _ value: T) {
        if self[keyPath: key] != value { self[keyPath: key] = value }
    }

    func refresh() async {
        _ = await scope.perform("personalMeetings.refresh", ["prefer": scope.workspace.id], workspaceParameter: false)
    }

    /// Sends the bot into the meeting at `link`. Nil when it could not, with `joinError` saying why.
    func join(link: String, title: String) async -> PersonalMeeting? {
        guard !joining, let url = PersonalMeetingLink.normalize(link) else { return nil }
        joining = true
        joinError = nil
        defer { joining = false }
        var params: [String: Any] = ["groupId": groupID, "meetUrl": url]
        let title = title.trimmingCharacters(in: .whitespacesAndNewlines)
        if !title.isEmpty { params["title"] = String(title.prefix(200)) }
        do {
            let answer = try await scope.call("personalMeetings.join", params, workspaceParameter: false)
            return answer.object.flatMap { PersonalMeeting($0, fallbackGroupID: groupID) }
        } catch is CancellationError {
            return nil
        } catch let refusal as CoreError where refusal.code == "personal_meeting_concurrency_limit" || refusal.status == 429 {
            joinError = String(localized: "Your bot is already in a meeting. Let it leave before inviting it again.")
        } catch {
            joinError = String(localized: "Could not invite your meeting bot. Check the link and try again.")
        }
        return nil
    }

    /// Asks the bot to leave `meeting`. False when the request failed.
    func leave(_ meeting: PersonalMeeting) async -> Bool {
        guard meeting.isActive, !leaving.contains(meeting.id) else { return false }
        leaving.insert(meeting.id)
        do {
            _ = try await scope.call("personalMeetings.leave", ["groupId": meeting.groupID, "meetingId": meeting.id],
                                     workspaceParameter: false)
            return true
        } catch {
            leaving.remove(meeting.id)
            return false
        }
    }

    /// Saves `change` on the settings shown now, which show it at once; a refusal puts the saved ones back.
    @discardableResult
    func update(_ change: PersonalMeetingSettingsChange) async -> Bool {
        guard let current = settings, !saving, scope.current else { return false }
        saving = true
        pendingSettings = change.applied(to: current)
        scope.error = nil
        defer { saving = false }
        do {
            let answer = try await scope.call("personalMeetings.updateSettings",
                                              change.params(groupID: groupID, revision: savedSettings?.revision),
                                              workspaceParameter: false)
            // The core publishes the saved settings too; until they reach the topic, the answer stands for them.
            let saved = PersonalMeetingSettings(answer.object)
            pendingSettings = saved == nil || saved == savedSettings ? nil : saved
            return true
        } catch is CancellationError {
            pendingSettings = nil
            return false
        } catch {
            pendingSettings = nil
            if scope.current { scope.error = String(localized: "Could not save cloud bot settings. Try again.") }
            return false
        }
    }
}
