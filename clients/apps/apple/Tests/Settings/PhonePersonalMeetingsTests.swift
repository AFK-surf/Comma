import XCTest
import CommaCore
@testable import Comma

/// The personal cloud meeting bot against the core's `personalMeetings` topic and calls (core `personal-meetings.ts`).
@MainActor final class PhonePersonalMeetingsTests: XCTestCase {
    func testMeetLinksAndCodesBecomeTheCanonicalLinkAndOtherLinksAreRefused() {
        let canonical = "https://meet.google.com/abc-defg-hij"
        for input in ["https://meet.google.com/abc-defg-hij", "meet.google.com/abc-defg-hij", "  ABC-DEFG-HIJ \n",
                      "http://Meet.Google.com/abc-defg-hij/", "https://meet.google.com/abc-defg-hij?authuser=1#x"] {
            XCTAssertEqual(PersonalMeetingLink.normalize(input), canonical, input)
        }
        for input in ["", "https://meet.google.com.example.com/abc-defg-hij", "https://example.com/meet.google.com/abc-defg-hij",
                      "meet.google.com/abc-defg-hijk", "abc-defg-hi", "abc-dé fg-hij", "https://zoom.us/j/123456789",
                      "meet.google.com/lookup/abc"] {
            XCTAssertNil(PersonalMeetingLink.normalize(input), input)
        }
        // A calendar invitation pasted whole still gives its link.
        let invitation = "Weekly sync\nJoin with Google Meet: <https://meet.google.com/abc-defg-hij>\nOr dial +1 555 0100"
        XCTAssertEqual(PersonalMeetingLink.find(in: invitation), canonical)
        XCTAssertNil(PersonalMeetingLink.find(in: "No meeting here: https://example.com/abc-defg-hij-x"))
    }

    func testTopicGivesEachAutojoinModeAndOnlyActiveSessionsAreInProgress() async throws {
        let harness = try StoreHarness(); harness.core.serve("personalMeetings") { _ in Self.value() }; await harness.start()
        let model = PhonePersonalMeetingsModel(store: harness.store, workspace: try XCTUnwrap(harness.store.workspace))
        let following = Task { await model.follow() }; defer { following.cancel() }
        try await ready { model.loaded && model.settings != nil }
        XCTAssertEqual(harness.core.topics("personalMeetings").first?["prefer"] as? String, "w1")
        XCTAssertTrue(model.supported)
        XCTAssertEqual(model.settings?.effectiveBotName, "Lin’s notes")
        XCTAssertEqual(model.settings?.captionLanguage, "cmn-Hans-CN")
        XCTAssertEqual(model.settings?.revision, 3)
        // Joining, admitted-waiting, recording and leaving are in progress; ended and failed are recent.
        XCTAssertEqual(model.activeMeetings.map(\.id), ["joining", "waiting", "recording", "leaving"])
        XCTAssertEqual(model.activeMeetings.map(\.phase), [.joining, .waitingRoom, .inMeeting, .leaving])
        XCTAssertEqual(model.recentMeetings.map(\.id), ["ended", "failed"])
        XCTAssertEqual(model.recentMeetings.last?.phase, .failed)
        XCTAssertEqual(PersonalMeeting.Phase("cancelled"), .ended)
        XCTAssertEqual(model.activeMeeting?.conversationID, "task-joining")
        XCTAssertTrue(model.atMeetingLimit)

        // The server's five modes, as it names them.
        let modes: [(String, PersonalMeetingAutojoin)] = [("off", .off), ("selected", .selected), ("organized_by_me", .organizedByMe),
                                                          ("external_only", .externalOnly), ("all_non_solo", .allNonSolo)]
        for (wire, mode) in modes {
            harness.core.publish("personalMeetings", Self.value(mode: wire))
            try await ready { model.settings?.autojoin == mode }
        }
        // A mode this app does not know reads as off rather than a choice it cannot show.
        harness.core.publish("personalMeetings", Self.value(mode: "every_meeting"))
        try await ready { model.settings?.autojoin == .off }

        // A team workspace's topic says it has no bot.
        harness.core.publish("personalMeetings", ["workspace": "w1", "groupId": "g1", "supported": false, "settings": NSNull(),
                                                  "meetings": [], "settingsError": false, "meetingsError": false])
        try await ready { !model.supported }
        XCTAssertNil(model.settings)
        XCTAssertTrue(model.activeMeetings.isEmpty)
    }

    func testJoinLeaveAndSettingsSendTheCoreCallsTheirFields() async throws {
        let harness = try StoreHarness(); harness.core.serve("personalMeetings") { _ in Self.value() }; await harness.start()
        harness.core.on("personalMeetings.join") { _ in
            ["meetingId": "m-new", "groupId": "g1", "provider": "comma", "status": "joining", "conversationId": "task-new"]
        }
        harness.core.on("personalMeetings.leave") { params in ["meetingId": params["meetingId"] as? String ?? "", "status": "leaving"] }
        harness.core.on("personalMeetings.updateSettings") { _ in Self.settings(mode: "all_non_solo", revision: 4) }
        let model = PhonePersonalMeetingsModel(store: harness.store, workspace: try XCTUnwrap(harness.store.workspace))
        let following = Task { await model.follow() }; defer { following.cancel() }
        try await ready { model.settings != nil }

        // A link the bot cannot join sends nothing.
        let refused = await model.join(link: "https://example.com/abc-defg-hij", title: "")
        XCTAssertNil(refused)
        XCTAssertTrue(harness.core.calls("personalMeetings.join").isEmpty)

        let joined = await model.join(link: "meet.google.com/XYZ-ABCD-EFG", title: "  Design review  ")
        XCTAssertEqual(joined?.conversationID, "task-new")
        let join = try XCTUnwrap(harness.core.calls("personalMeetings.join").first)
        XCTAssertEqual(join["groupId"] as? String, "g1")
        XCTAssertEqual(join["meetUrl"] as? String, "https://meet.google.com/xyz-abcd-efg")
        XCTAssertEqual(join["title"] as? String, "Design review")
        XCTAssertNil(join["workspace"], "The calls name the group, not the workspace")

        let recording = try XCTUnwrap(model.activeMeetings.first { $0.id == "recording" })
        let left = await model.leave(recording)
        XCTAssertTrue(left)
        let leave = try XCTUnwrap(harness.core.calls("personalMeetings.leave").first)
        XCTAssertEqual(leave["groupId"] as? String, "g1")
        XCTAssertEqual(leave["meetingId"] as? String, "recording")
        XCTAssertNil(leave["workspace"])

        let saved = await model.update(PersonalMeetingSettingsChange(autojoin: .allNonSolo))
        XCTAssertTrue(saved)
        let update = try XCTUnwrap(harness.core.calls("personalMeetings.updateSettings").first)
        XCTAssertEqual(update["groupId"] as? String, "g1")
        XCTAssertEqual(update["calendarAutojoinMode"] as? String, "all_non_solo")
        XCTAssertEqual(update["revision"] as? Int, 3, "The change names the revision it was made on")
        XCTAssertEqual(Set(update.keys), ["groupId", "calendarAutojoinMode", "revision"], "Only the changed setting is sent")
        // The saved settings show until the topic carries them.
        XCTAssertEqual(model.settings?.autojoin, .allNonSolo)

        // A blank name goes back to the default one: the core gets null, not an empty name.
        _ = await model.update(PersonalMeetingSettingsChange(botName: .some(nil)))
        let rename = try XCTUnwrap(harness.core.calls("personalMeetings.updateSettings").last)
        XCTAssertTrue(rename["botName"] is NSNull)
        _ = await model.update(PersonalMeetingSettingsChange(captionLanguage: "ja-JP", retainAudio: true))
        let language = try XCTUnwrap(harness.core.calls("personalMeetings.updateSettings").last)
        XCTAssertEqual(language["captionLanguage"] as? String, "ja-JP")
        XCTAssertEqual(language["retainAudio"] as? Bool, true)
        XCTAssertNil(language["botName"])

        await model.refresh()
        XCTAssertEqual(harness.core.calls("personalMeetings.refresh").first?["prefer"] as? String, "w1")
    }

    func testRefusedJoinAndSaveKeepWhatTheServerHasAndSayWhy() async throws {
        let harness = try StoreHarness(); harness.core.serve("personalMeetings") { _ in Self.value() }; await harness.start()
        harness.core.on("personalMeetings.join") { _ in
            throw CoreError(code: "personal_meeting_concurrency_limit", message: "limit", status: 429)
        }
        harness.core.on("personalMeetings.updateSettings") { _ in throw CoreError(code: "unavailable", message: "Try again") }
        harness.core.on("personalMeetings.leave") { _ in throw CoreError(code: "unavailable", message: "Try again") }
        let model = PhonePersonalMeetingsModel(store: harness.store, workspace: try XCTUnwrap(harness.store.workspace))
        let following = Task { await model.follow() }; defer { following.cancel() }
        try await ready { model.settings != nil }

        let joined = await model.join(link: "abc-defg-hij", title: "")
        XCTAssertNil(joined)
        XCTAssertEqual(model.joinError, String(localized: "Your bot is already in a meeting. Let it leave before inviting it again."))
        XCTAssertFalse(model.joining)

        let saved = await model.update(PersonalMeetingSettingsChange(retainAudio: true))
        XCTAssertFalse(saved)
        XCTAssertEqual(model.settings?.retainAudio, false, "A refused change shows the saved setting again")
        XCTAssertNotNil(model.scope.error)

        let recording = try XCTUnwrap(model.activeMeetings.first { $0.id == "recording" })
        let left = await model.leave(recording)
        XCTAssertFalse(left)
        XCTAssertFalse(model.leaving.contains("recording"), "A refused leave can be tried again")
    }

    // MARK: Fixtures

    nonisolated private static func settings(mode: String = "external_only", revision: Int = 3) -> [String: Any] {
        ["botName": NSNull(), "effectiveBotName": "Lin’s notes", "captionLanguage": "cmn-Hans-CN", "calendarAutojoinMode": mode,
         "preferLocalWhenDesktopActive": true, "retainAudio": false, "maxDurationSeconds": 10_800, "maxActiveMeetings": 1,
         "revision": revision]
    }

    nonisolated private static func meeting(_ id: String, _ status: String) -> [String: Any] {
        ["meetingId": id, "groupId": "g1", "provider": "comma", "status": status, "meetUrl": "https://meet.google.com/abc-defg-hij",
         "meetCode": "abc-defg-hij", "title": "Weekly sync", "botName": NSNull(), "conversationId": "task-\(id)",
         "startedAt": "2026-12-01T09:00:00.000Z", "endedAt": NSNull(), "errorReason": NSNull()]
    }

    nonisolated private static func value(mode: String = "external_only") -> [String: Any] {
        ["workspace": "w1", "groupId": "g1", "supported": true, "settingsError": false, "meetingsError": false,
         "settings": settings(mode: mode),
         "meetings": [meeting("joining", "joining"), meeting("waiting", "waiting_room"), meeting("recording", "in_meeting"),
                      meeting("leaving", "leaving"), meeting("ended", "ended"), meeting("failed", "failed")]]
    }

    private func ready(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(condition())
    }
}
