import XCTest
import AVFAudio
import SwiftUI
import UIKit
import CommaCore
@testable import Comma

@MainActor final class PhoneMigrationTests: XCTestCase {
    func testVoicePreviewUsesNativeMediaSessionAndPlaysWAVToCompletion() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".wav")
        defer { try? FileManager.default.removeItem(at: url) }
        let format = try XCTUnwrap(AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 24_000, channels: 1, interleaved: true))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 12_000))
        buffer.frameLength = buffer.frameCapacity
        let samples = try XCTUnwrap(buffer.int16ChannelData)[0]
        for index in 0..<Int(buffer.frameLength) {
            samples[index] = Int16(sin(Double(index) * 2 * .pi * 440 / format.sampleRate) * 1000)
        }
        do {
            let file = try AVAudioFile(forWriting: url, settings: format.settings, commonFormat: .pcmFormatInt16, interleaved: true)
            try file.write(from: buffer)
        }
        let wav = try Data(contentsOf: url).base64EncodedString()
        h.core.on("voice.preview") { _ in ["audio": wav, "contentType": "audio/wav"] }
        let session = AVAudioSession.sharedInstance()
        let previous = (session.category, session.mode, session.categoryOptions)
        let model = PhoneVoiceModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        defer {
            model.stop()
            try? session.setActive(false, options: .notifyOthersOnDeactivation)
            try? session.setCategory(previous.0, mode: previous.1, options: previous.2)
        }
        try session.setActive(false)
        try session.setCategory(.soloAmbient, mode: .default)
        await model.preview("quartz")
        XCTAssertEqual(session.category, .playback, "Explicit preview must use media playback, which is audible with the Silent switch on")
        XCTAssertEqual(session.mode, .default)
        XCTAssertEqual(model.preview, .playing("quartz"))
        try await ready { model.preview == nil }
        XCTAssertNil(model.previewError, "The real AVAudioPlayer must decode and finish the local WAV")
        try session.setCategory(.playAndRecord, mode: .voiceChat)
        await model.preview("quartz")
        XCTAssertEqual(session.category, .playback, "A finished call's audio category must not carry over into preview")
        XCTAssertEqual(session.mode, .default)
        XCTAssertFalse(session.currentRoute.outputs.isEmpty)
        try await ready { model.preview == nil }
        XCTAssertNil(model.previewError)
    }

    func testVoicePickerPreviewsEachChoiceWithoutSavingAndStopsOnSelection() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let audio = VoicePlaybackSpy()
        let model = PhoneVoiceModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace), audio: audio)
        let follow = Task { await model.feed.follow() }; defer { follow.cancel(); model.stop() }
        try await ready { model.feed.loaded }
        h.core.on("voice.preview") { _ in ["audio": Data([1, 2, 3]).base64EncodedString()] }
        XCTAssertEqual(model.selectedTitle, "Coral")
        XCTAssertEqual(model.customVoice?.detail, "Warm and clear")
        await model.preview("alloy")
        XCTAssertEqual(model.preview, .playing("alloy"))
        XCTAssertEqual(h.core.calls("voice.preview").last?["voice"] as? [String: String], ["kind": "preset", "name": "alloy"])
        XCTAssertEqual(h.core.calls("voice.preview").last?["workspace"] as? String, "w1")
        XCTAssertEqual(model.selected, "coral")
        XCTAssertTrue(h.core.calls("voice.setPreferences").isEmpty, "Preview must not select the voice")
        let oldCompletion = audio.finished
        await model.preview("custom")
        XCTAssertEqual(h.core.calls("voice.preview").last?["voice"] as? [String: String], ["kind": "custom"])
        oldCompletion?(true)
        XCTAssertEqual(model.preview, .playing("custom"), "An earlier sample cannot clear the newer row's playback state")
        audio.finished?(true)
        XCTAssertNil(model.preview)
        await model.preview("")
        XCTAssertTrue(h.core.calls("voice.preview").last?["voice"] is NSNull)
        h.core.on("voice.setPreferences") { _ in [:] }
        let saved = await model.select("sage")
        XCTAssertTrue(saved); XCTAssertNil(model.preview); XCTAssertFalse(audio.playing)
        XCTAssertEqual(h.core.calls("voice.setPreferences").last?["voice"] as? [String: String], ["kind": "preset", "name": "sage"])
        h.store.workspace = Workspace(id: "other", groupID: "g2", name: "Other")
        let count = h.core.calls("voice.preview").count
        await model.preview("alloy")
        XCTAssertEqual(h.core.calls("voice.preview").count, count)
        XCTAssertNil(model.preview)
    }

    func testVoicePreviewFailureCanRetryWithoutChangingCallPreferences() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let audio = VoicePlaybackSpy()
        let model = PhoneVoiceModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace), audio: audio)
        h.core.on("voice.preview") { _ in ["audio": "invalid"] }
        await model.preview("quartz")
        XCTAssertNotNil(model.previewError); XCTAssertNil(model.preview); XCTAssertFalse(audio.playing)
        h.core.on("voice.preview") { _ in ["audio": Data([1]).base64EncodedString()] }
        await model.preview("quartz")
        XCTAssertNil(model.previewError); XCTAssertEqual(model.preview, .playing("quartz"))
        await model.preview("quartz")
        XCTAssertNil(model.preview); XCTAssertFalse(audio.playing)
        XCTAssertEqual(h.core.calls("voice.preview").count, 2, "Pressing the playing row stops it without another sample request")
        XCTAssertTrue(h.core.calls("voice.setPreferences").isEmpty)
    }

    func testVoiceOptionFormatsNewPresetsAndAccentedNames() {
        let locale = Locale(identifier: "en_US")
        let bailin = PhoneVoiceOption.preset("bailin", locale: locale)
        XCTAssertEqual(bailin.title, "Bailin")
        XCTAssertFalse(bailin.detail.isEmpty)
        XCTAssertEqual(PhoneVoiceOption.preset("compas", locale: locale).title, "Compás")
        XCTAssertEqual(PhoneVoiceOption.preset("luciernaga", locale: locale).title, "Luciérnaga")
    }

    func testSwarmRequestRefusalsAreWordsNotTheServersCode() {
        let whitelist = PhoneSendRequestView.swarmRefusal(CoreError(code: "inbound_whitelist_denied", message: "inbound_whitelist_denied", status: 403))
        XCTAssertEqual(whitelist, String(localized: "cft_swarm_request_whitelist_denied"))
        XCTAssertNotEqual(whitelist, "cft_swarm_request_whitelist_denied", "the catalog has words for it")
        XCTAssertEqual(PhoneSendRequestView.swarmRefusal(CoreError(code: "forbidden", message: "forbidden", status: 403)),
                       String(localized: "cft_swarm_request_forbidden"))
        XCTAssertNil(PhoneSendRequestView.swarmRefusal(CoreError(code: "rate_limited", message: "Too many", status: 429)))
    }

    func testRepositoryOwnerKeepsAvatarAndAllowsMissingPhoto() throws {
        let url = "https://avatars.githubusercontent.com/u/2?v=4"
        let owner = try XCTUnwrap(PhoneRepositoryOwner(["login": "AFK-surf", "kind": "organization", "avatarUrl": url] as NSDictionary))
        XCTAssertEqual(owner.avatarURL?.absoluteString, url)
        let fallback = try XCTUnwrap(PhoneRepositoryOwner(["login": "alex", "kind": "user"] as NSDictionary))
        XCTAssertNil(fallback.avatarURL)
    }

    func testRepositoryPickerScopesSearchPaginatesAndCommitsOnlyOnConfirmation() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let task = PhoneNewTaskModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        task.environmentID = "sandbox"; await task.loadRepos(); task.repoID = "fixture/ios"; task.branch = "release/ios"
        let picker = PhoneRepositoryPickerModel(scope: task.scope, selected: task.repo)
        await picker.loadOwners()
        XCTAssertEqual(picker.owners.map(\.login), ["alex", "AFK-surf", "Comma"])
        picker.query = "afk"; XCTAssertEqual(picker.visibleOwners.map(\.login), ["AFK-surf"])
        picker.owner = picker.visibleOwners.first
        XCTAssertEqual(picker.query, "")
        await picker.search(debounce: false)
        picker.query = "ios"
        XCTAssertTrue(picker.repos.isEmpty)
        await picker.search(debounce: false)
        XCTAssertEqual(picker.repos.map(\.name), ["comma-ios"])
        let request = try XCTUnwrap(h.core.calls("coding.repoSearch").last)
        XCTAssertEqual(request["owner"] as? String, "AFK-surf"); XCTAssertEqual(request["query"] as? String, "ios")
        XCTAssertEqual(request["page"] as? Int, 1)
        picker.selected = try XCTUnwrap(picker.repos.first)
        XCTAssertEqual(task.repoID, "fixture/ios", "Draft selection must not apply before confirmation")
        XCTAssertEqual(task.branch, "release/ios")
        task.selectRepository(try XCTUnwrap(picker.selected))
        XCTAssertEqual(task.repoID, "AFK-surf/comma-ios"); XCTAssertEqual(task.repo?.base, "main")
        XCTAssertTrue(task.branch.isEmpty)
        h.core.on("coding.repoSearch") { p in ["repos": [["owner": p["owner"] ?? "", "name": "page-\(p["page"] ?? 0)"]], "hasMore": (p["page"] as? Int ?? 0) < 2, "limited": false] }
        picker.query = "page"; await picker.search(debounce: false); await picker.loadRepos(more: true); await picker.loadRepos(more: true)
        XCTAssertEqual(picker.repos.map(\.name), ["page-1", "page-2"])
        XCTAssertFalse(picker.moreRepos)
        picker.owner = picker.owners.last
        XCTAssertTrue(picker.query.isEmpty); XCTAssertTrue(picker.repos.isEmpty)
        await picker.search(debounce: false)
        XCTAssertEqual(h.core.calls("coding.repoSearch").last?["owner"] as? String, "Comma")
        h.store.workspace = Workspace(id: "other", groupID: "g2", name: "Other")
        let count = h.core.calls("coding.repoSearch").count
        await picker.loadRepos()
        XCTAssertEqual(h.core.calls("coding.repoSearch").count, count)
    }

    func testCodingCreationKeepsRepositoryAccountAndRetryIdentity() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let m = PhoneNewTaskModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let follow = Task { await m.models.follow() }; let environments = Task { await m.followEnvironments() }; defer { follow.cancel(); environments.cancel() }
        try await ready { m.models.loaded && m.environmentsLoaded }; m.environmentID = "sandbox"
        await m.loadRepos(); m.repoID = try XCTUnwrap(m.repos.first).id; await m.loadBranches()
        m.branch = "release/ios"; m.text = "Review the Duo settings"
        let first = await m.start(), retry = await m.start()
        XCTAssertEqual(first, "code-1"); XCTAssertEqual(retry, "code-1")
        let calls = h.core.calls("coding.start")
        XCTAssertEqual(calls.count, 1)
        let sent = try XCTUnwrap(calls.first)
        XCTAssertEqual(sent["accountId"] as? String, "profile-1")
        XCTAssertEqual((sent["repo"] as? [String: String])?["baseRef"], "release/ios")
        XCTAssertEqual(sent["workspaceId"] as? String, "w1")
        XCTAssertNil(sent["workspace"])
        h.core.on("coding.branches") { _ in throw CoreError(code: "unavailable", message: "Branches unavailable") }
        await m.loadBranches()
        XCTAssertTrue(m.branches.isEmpty, "A new repository must never offer the old repository's branches")
        XCTAssertTrue(m.branch.isEmpty)

    }

    func testTaskCreationRoutesCloudAndRetiresPlainSandbox() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let workspace = try XCTUnwrap(h.store.workspace)
        let cloud = PhoneNewTaskModel(store: h.store, workspace: workspace)
        let models = Task { await cloud.models.follow() }, places = Task { await cloud.followEnvironments() }
        defer { models.cancel(); places.cancel() }
        try await ready { cloud.environmentsLoaded && cloud.models.loaded }
        XCTAssertEqual(cloud.environmentID, "salix")
        XCTAssertFalse(cloud.environments.contains { $0.id == "plain_sandbox" })
        cloud.text = "Summarize the release"
        let cloudTask = await cloud.start(); XCTAssertEqual(cloudTask, "cloud-task")
        let sent = try XCTUnwrap(h.core.calls("chat.startTask").first)
        // The Workspace runs Tasks on Comma's built-in model: listed first, it starts the Task with no model.
        XCTAssertEqual(cloud.cloudModels.map(\.name), ["Comma built-in", "GPT-5.5"])
        XCTAssertNil(sent["model"])
        XCTAssertEqual(sent["workspaceId"] as? String, "w1")
        XCTAssertTrue(h.core.calls("coding.start").isEmpty)
    }

    func testMonoidWorkspaceSelectionStationsModelsAndPersistence() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("pluginStations") { _ in
            ["stations": [
                ["id": "sf_1", "name": "AFK", "workspace": "AFK", "station": "tokyo", "connected": true,
                 "connectedAt": "2026-12-01T00:00:00Z",
                 "stations": [["id": "st_us", "name": "us-west"], ["id": "st_jp", "name": "tokyo"]],
                 "taskModels": ["claude": ["claude-opus-4-6"], "codex": []]],
                ["id": "sf_off", "name": "Lab", "workspace": "Lab", "connected": false, "connectedAt": "2026-12-01T00:00:00Z"],
                ["id": "sf_wait", "name": "Pending", "workspace": "Pending", "connected": false]
            ]]
        }
        await h.start()
        let workspace = try XCTUnwrap(h.store.workspace)
        let store = PhoneNewTaskChoiceStore.ephemeral()
        let m = PhoneNewTaskModel(store: h.store, workspace: workspace, choiceStore: store)
        let models = Task { await m.models.follow() }, places = Task { await m.followEnvironments() }
        defer { models.cancel(); places.cancel() }
        try await ready { m.environmentsLoaded && m.stillfailLoaded && m.models.loaded }

        XCTAssertEqual(m.stillfailStations.map(\.id), ["sf_1", "sf_off", "sf_wait"])
        // Home station is ordered first for multi-station workspaces.
        XCTAssertEqual(m.stillfailStations.first?.stationChoices?.map(\.id), ["st_jp", "st_us"])
        XCTAssertFalse(m.environments.first { $0.id == "stillfail:sf_off" }?.online ?? true)
        XCTAssertFalse(m.environments.first { $0.id == "stillfail:sf_wait" }?.online ?? true)

        let targetKey = PhoneNewTaskModel.stillfailMachineKey(deviceId: "sf_1", stationId: "st_us")
        m.selectEnvironment(targetKey)
        XCTAssertTrue(m.inStillfail)
        XCTAssertEqual(m.selectedEnvironmentLabel, "AFK · us-west")
        let claudeRun = try XCTUnwrap(m.stillfailRuns.first { $0.provider == "claude" && $0.model == "claude-opus-4-6" })
        m.selectStillfailRun(claudeRun.id)
        m.text = "Check the station status"
        XCTAssertTrue(m.canStart)
        let made = await m.start()
        XCTAssertEqual(made, "cloud-task")
        let sent = try XCTUnwrap(h.core.calls("chat.startTask").last)
        let sf = try XCTUnwrap(sent["stillfail"] as? [String: Any])
        XCTAssertEqual(sf["deviceId"] as? String, "sf_1")
        XCTAssertEqual(sf["station"] as? String, "st_us")
        XCTAssertEqual(sf["provider"] as? String, "claude")
        XCTAssertEqual(sf["model"] as? String, "claude-opus-4-6")
        XCTAssertNil(sent["model"])
        // No stations.profiles call is made for Monoid workspaces.
        await m.loadEnvironment()
        XCTAssertTrue(h.core.calls("stations.profiles").isEmpty)

        // Reopening restores the remembered Monoid workspace, station and runtime/model once pluginStations resolves.
        let m2 = PhoneNewTaskModel(store: h.store, workspace: workspace, choiceStore: store)
        let places2 = Task { await m2.followEnvironments() }
        defer { places2.cancel() }
        try await ready { m2.environmentID == targetKey }
        XCTAssertEqual(m2.chosenStillfailRun?.id, claudeRun.id)
    }

    func testOwnComputersMergeExcludesUnreadyAndDisambiguatesDuplicateNames() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("stations") { _ in
            ["workspace": "w1", "loading": false,
             "stations": [["id": "st_abcd1111", "name": "Studio", "link": ["state": "online"]]],
             "ownComputers": [
                ["id": "st_efgh2222", "deviceId": "dev_2", "name": "Studio", "link": ["state": "online"]],
                ["id": "st_unready", "deviceId": "dev_3", "name": "Old Mac", "link": ["state": "online"]]
             ]]
        }
        h.core.serve("devices") { _ in
            ["devices": [
                ["device_id": "dev_2", "name": "Studio", "tasks_readiness": "ready"],
                ["device_id": "dev_3", "name": "Old Mac", "tasks_readiness": "station_outdated"]
             ]]
        }
        await h.start()
        let m = PhoneNewTaskModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let places = Task { await m.followEnvironments() }
        defer { places.cancel() }
        try await ready { m.environmentsLoaded && m.mergedStations.count == 2 }
        XCTAssertEqual(m.mergedStations.map(\.id), ["st_abcd1111", "st_efgh2222"])
        XCTAssertEqual(m.mergedStations.map(\.subtitle), ["ID 1111", "ID 2222"])
    }

    func testPersonalWorkspaceAutoPickedLocalStationWithoutProfilesFallsBackToCloudWithoutPersisting() async throws {
        // 1. Single online station with no profiles falls back to Cloud computer without persisting.
        let h1 = try StoreHarness(); PhoneMigrationFixtures.configure(h1.core)
        h1.core.serve("stations") { _ in
            ["workspace": "w1", "loading": false, "stations": [["id": "st_empty", "name": "MacBook", "link": ["state": "online"]]]]
        }
        h1.core.on("stations.profiles") { _ in [] }
        await h1.start()
        let store1 = PhoneNewTaskChoiceStore.ephemeral()
        let m1 = PhoneNewTaskModel(store: h1.store, workspace: try XCTUnwrap(h1.store.workspace), choiceStore: store1)
        let places1 = Task { await m1.followEnvironments() }
        defer { places1.cancel() }
        try await ready { m1.environmentID == "st_empty" }
        await m1.loadEnvironment()
        XCTAssertEqual(m1.environmentID, PhoneNewTaskModel.salixID)
        XCTAssertNil(store1.read("w1")?.machine)

        // 2. Two online stations: skips empty first station and picks second online station with profiles.
        let h2 = try StoreHarness(); PhoneMigrationFixtures.configure(h2.core)
        h2.core.serve("stations") { _ in
            ["workspace": "w1", "loading": false, "stations": [
                ["id": "st_empty", "name": "MacBook", "link": ["state": "online"]],
                ["id": "st_ready", "name": "Studio", "link": ["state": "online"]],
            ]]
        }
        h2.core.on("stations.profiles") { params in
            if (params["station"] as? String) == "st_ready" {
                return [["id": "p1", "name": "Claude", "runtimes": ["claude"]]]
            }
            return []
        }
        await h2.start()
        let store2 = PhoneNewTaskChoiceStore.ephemeral()
        let m2 = PhoneNewTaskModel(store: h2.store, workspace: try XCTUnwrap(h2.store.workspace), choiceStore: store2)
        let places2 = Task { await m2.followEnvironments() }
        defer { places2.cancel() }
        try await ready { m2.environmentID == "st_empty" }
        await m2.loadEnvironment()
        XCTAssertEqual(m2.environmentID, "st_ready")
        XCTAssertEqual(m2.profilesStation, "st_ready")
        XCTAssertTrue(m2.profilesLoaded)
        XCTAssertEqual(m2.runs.count, 1)
        XCTAssertEqual(h2.core.calls("stations.profiles").compactMap { $0["station"] as? String }, ["st_empty", "st_ready"])
        XCTAssertNil(store2.read("w1")?.machine)

        // 2b. Delayed probe: A empty -> B in flight -> user manually picks C -> B's late response does not overwrite C.
        let hDelay = try StoreHarness(); PhoneMigrationFixtures.configure(hDelay.core)
        hDelay.core.serve("stations") { _ in
            ["workspace": "w1", "loading": false, "stations": [
                ["id": "st_a", "name": "A", "link": ["state": "online"]],
                ["id": "st_b", "name": "B", "link": ["state": "online"]],
                ["id": "st_c", "name": "C", "link": ["state": "online"]],
            ]]
        }
        actor ProbeGate {
            private var started = false
            private var released = false
            private var continuation: CheckedContinuation<Void, Never>?
            func isStarted() -> Bool { started }
            func wait() async {
                started = true
                if released { return }
                await withCheckedContinuation { continuation = $0 }
            }
            func release() {
                released = true
                continuation?.resume()
                continuation = nil
            }
        }
        let gate = ProbeGate()
        hDelay.core.onAsync("stations.profiles") { params in
            switch params["station"] as? String {
            case "st_a": return []
            case "st_b":
                await gate.wait()
                return [["id": "pb", "name": "Claude", "runtimes": ["claude"]]]
            default:
                return [["id": "pc", "name": "Codex", "runtimes": ["codex"]]]
            }
        }
        await hDelay.start()
        let mDelay = PhoneNewTaskModel(store: hDelay.store, workspace: try XCTUnwrap(hDelay.store.workspace), choiceStore: .ephemeral())
        let placesDelay = Task { await mDelay.followEnvironments() }
        defer { placesDelay.cancel() }
        try await ready { mDelay.environmentID == "st_a" }
        let probe = Task { await mDelay.loadEnvironment() }
        defer {
            Task { await gate.release() }
            probe.cancel()
        }
        for _ in 0..<1000 {
            if await gate.isStarted() { break }
            await Task.yield()
        }
        let startedB = await gate.isStarted()
        guard startedB else { XCTFail("timed out waiting for st_b probe"); return }
        mDelay.selectEnvironment("st_c")
        await gate.release()
        await probe.value
        XCTAssertEqual(mDelay.environmentID, "st_c")
        XCTAssertEqual(hDelay.core.calls("stations.profiles").compactMap { $0["station"] as? String }, ["st_a", "st_b"])

        // 2c. Clicking A while A is in flight settles A's result without hanging or auto-falling back to Cloud.
        let hSameA = try StoreHarness(); PhoneMigrationFixtures.configure(hSameA.core)
        hSameA.core.serve("stations") { _ in
            ["workspace": "w1", "loading": false, "stations": [["id": "st_a", "name": "A", "link": ["state": "online"]]]]
        }
        let gateA = ProbeGate()
        hSameA.core.onAsync("stations.profiles") { _ in
            await gateA.wait()
            return []
        }
        await hSameA.start()
        let mSameA = PhoneNewTaskModel(store: hSameA.store, workspace: try XCTUnwrap(hSameA.store.workspace), choiceStore: .ephemeral())
        let placesSameA = Task { await mSameA.followEnvironments() }
        defer { placesSameA.cancel() }
        try await ready { mSameA.environmentID == "st_a" }
        let probeA = Task { await mSameA.loadEnvironment() }
        defer {
            Task { await gateA.release() }
            probeA.cancel()
        }
        for _ in 0..<1000 {
            if await gateA.isStarted() { break }
            await Task.yield()
        }
        let startedA = await gateA.isStarted()
        guard startedA else { XCTFail("timed out waiting for st_a probe"); return }
        mSameA.selectEnvironment("st_a")
        await gateA.release()
        await probeA.value
        XCTAssertEqual(mSameA.environmentID, "st_a")
        XCTAssertEqual(mSameA.profilesStation, "st_a")
        XCTAssertTrue(mSameA.profilesLoaded)
        XCTAssertTrue(mSameA.runs.isEmpty)

        // 2d. Clicking A after A returned empty while B is in flight immediately settles A's empty state and discards B.
        let hSameB = try StoreHarness(); PhoneMigrationFixtures.configure(hSameB.core)
        hSameB.core.serve("stations") { _ in
            ["workspace": "w1", "loading": false, "stations": [
                ["id": "st_a", "name": "A", "link": ["state": "online"]],
                ["id": "st_b", "name": "B", "link": ["state": "online"]],
            ]]
        }
        let gateB2 = ProbeGate()
        hSameB.core.onAsync("stations.profiles") { params in
            if (params["station"] as? String) == "st_a" { return [] }
            await gateB2.wait()
            return [["id": "pb", "name": "Claude", "runtimes": ["claude"]]]
        }
        await hSameB.start()
        let mSameB = PhoneNewTaskModel(store: hSameB.store, workspace: try XCTUnwrap(hSameB.store.workspace), choiceStore: .ephemeral())
        let placesSameB = Task { await mSameB.followEnvironments() }
        defer { placesSameB.cancel() }
        try await ready { mSameB.environmentID == "st_a" }
        let probeB2 = Task { await mSameB.loadEnvironment() }
        defer {
            Task { await gateB2.release() }
            probeB2.cancel()
        }
        for _ in 0..<1000 {
            if await gateB2.isStarted() { break }
            await Task.yield()
        }
        let startedB2 = await gateB2.isStarted()
        guard startedB2 else { XCTFail("timed out waiting for st_b2 probe"); return }
        mSameB.selectEnvironment("st_a")
        XCTAssertEqual(mSameB.environmentID, "st_a")
        XCTAssertEqual(mSameB.profilesStation, "st_a")
        XCTAssertTrue(mSameB.profilesLoaded)
        await gateB2.release()
        await probeB2.value
        XCTAssertEqual(mSameB.environmentID, "st_a")
        XCTAssertEqual(mSameB.profilesStation, "st_a")
        XCTAssertTrue(mSameB.runs.isEmpty)

        // 2e. A empty, B throws: sets profilesStation == "st_b" and profilesLoaded == true so view does not re-fetch B.
        let hErrB = try StoreHarness(); PhoneMigrationFixtures.configure(hErrB.core)
        hErrB.core.serve("stations") { _ in
            ["workspace": "w1", "loading": false, "stations": [
                ["id": "st_a", "name": "A", "link": ["state": "online"]],
                ["id": "st_b", "name": "B", "link": ["state": "online"]],
            ]]
        }
        hErrB.core.on("stations.profiles") { params in
            if (params["station"] as? String) == "st_a" { return [] }
            throw CoreError(code: "unreachable", message: "B offline")
        }
        await hErrB.start()
        let mErrB = PhoneNewTaskModel(store: hErrB.store, workspace: try XCTUnwrap(hErrB.store.workspace), choiceStore: .ephemeral())
        let placesErrB = Task { await mErrB.followEnvironments() }
        defer { placesErrB.cancel() }
        try await ready { mErrB.environmentID == "st_a" }
        await mErrB.loadEnvironment()
        XCTAssertEqual(mErrB.environmentID, "st_b")
        XCTAssertEqual(mErrB.profilesStation, "st_b")
        XCTAssertTrue(mErrB.profilesLoaded)
        XCTAssertNotNil(mErrB.profilesError)

        // 3. Manual selection of an empty station stays on that station; once it recovers with runs,
        //    selecting it again keeps its valid runs intact (exhaustedAutoStations was cleared).
        m1.selectEnvironment("st_empty")
        await m1.loadEnvironment()
        XCTAssertEqual(m1.environmentID, "st_empty")
        h1.core.on("stations.profiles") { _ in [["id": "p1", "name": "Claude", "runtimes": ["claude"]]] }
        await m1.loadEnvironment()
        XCTAssertEqual(m1.runs.count, 1)
        m1.selectEnvironment("st_empty")
        XCTAssertEqual(m1.runs.count, 1)
        XCTAssertTrue(m1.profilesLoaded)

        // 4. Remembered online station with 0 profiles falls back non-destructively without overwriting choiceStore.
        h1.core.on("stations.profiles") { _ in [] }
        let store4 = PhoneNewTaskChoiceStore.ephemeral()
        store4.update("w1") {
            $0.machine = "st_empty"
            $0.cloudModel = "gpt-5.5"
        }
        let m4 = PhoneNewTaskModel(store: h1.store, workspace: try XCTUnwrap(h1.store.workspace), choiceStore: store4)
        let places4 = Task { await m4.followEnvironments() }
        defer { places4.cancel() }
        try await ready { m4.environmentID == "st_empty" }
        await m4.loadEnvironment()
        XCTAssertEqual(m4.environmentID, PhoneNewTaskModel.salixID)
        XCTAssertEqual(m4.cloudModelID, "gpt-5.5")
        XCTAssertEqual(store4.read("w1")?.machine, "st_empty")

        let store4b = PhoneNewTaskChoiceStore.ephemeral()
        store4b.update("w1") { $0.machine = "st_empty" }
        let m4b = PhoneNewTaskModel(store: h2.store, workspace: try XCTUnwrap(h2.store.workspace), choiceStore: store4b)
        let places4b = Task { await m4b.followEnvironments() }
        defer { places4b.cancel() }
        try await ready { m4b.environmentID == "st_empty" }
        await m4b.loadEnvironment()
        XCTAssertEqual(m4b.environmentID, "st_ready")
        XCTAssertEqual(store4b.read("w1")?.machine, "st_empty")
    }

    func testTeamWorkspaceAllowsLocalMachinesAndDefaultsToSalixWhenOnlineStationHasNoProfiles() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("stations") { _ in
            ["workspace": "w_team", "loading": false, "stations": [["id": "st_studio", "name": "Studio", "link": ["state": "online"]]]]
        }
        h.core.serve("models") { _ in
            ["workspace": "w_team", "catalog": PhoneFeatureFixtures.catalog, "presets": [], "profiles": [], "models": [],
             "cloudTaskModels": [["id": NSNull(), "explicit": true], ["id": "gpt-5.5", "name": "GPT-5.5", "vendor": "openai"]],
             "error": false]
        }
        await h.start()
        let team = Workspace(id: "w_team", groupID: "g_team", name: "Acme Team", kind: "team")
        h.store.workspace = team
        let store = PhoneNewTaskChoiceStore.ephemeral()
        let m = PhoneNewTaskModel(store: h.store, workspace: team, choiceStore: store)
        let models = Task { await m.models.follow() }, places = Task { await m.followEnvironments() }
        defer { models.cancel(); places.cancel() }
        try await ready { m.environmentsLoaded && m.models.loaded }
        XCTAssertTrue(m.localMachines)
        XCTAssertEqual(m.environmentID, "salix")
        XCTAssertEqual(m.environments.map(\.id), ["salix", "sandbox", "st_studio"])
        XCTAssertFalse(h.core.topics("stations").isEmpty)
        XCTAssertFalse(h.core.topics("pluginStations").isEmpty)
        m.text = "Run team check"
        XCTAssertTrue(m.canStart)
        let created = await m.start()
        XCTAssertEqual(created, "cloud-task")
        let sent = try XCTUnwrap(h.core.calls("chat.startTask").last)
        XCTAssertTrue(sent["model"] is NSNull)
    }

    func testSandboxOffersNoRuntimeWithoutAnAccountItCanRunOn() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("models") { _ in
            var agents = PhoneFeatureFixtures.agents
            agents["task_place"] = ["place": ["kind": "salix"], "sandboxes": true]
            return ["workspace": "w1", "catalog": PhoneFeatureFixtures.catalog, "presets": [], "profiles": [], "models": [], "sandboxTaskRuns": [["runtime": "codex"]], "agents": agents, "error": false]
        }
        await h.start()
        let m = PhoneNewTaskModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let models = Task { await m.models.follow() }; defer { models.cancel() }
        try await ready { m.models.loaded }
        m.environmentID = "sandbox"
        // Claude Code has no subscription, and nothing Salix lends the sandbox runs it.
        XCTAssertEqual(m.runs.map(\.runtime), ["codex"])
    }

    func testStationEnvironmentKeepsChoiceAndBlocksCreationAfterItGoesOffline() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("stations") { _ in ["workspace": "w1", "loading": false, "stations": [["id": "mac", "name": "Alex’s Mac", "link": ["state": "online"]]]] }
        await h.start()
        let m = PhoneNewTaskModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let models = Task { await m.models.follow() }, places = Task { await m.followEnvironments() }
        defer { models.cancel(); places.cancel() }
        try await ready { m.environmentsLoaded && m.models.loaded }
        XCTAssertEqual(m.environmentID, "mac")
        await m.loadEnvironment(); m.text = "Review the change"
        XCTAssertTrue(m.canStart)
        h.core.publish("stations", ["workspace": "w1", "loading": false, "stations": [["id": "mac", "name": "Alex’s Mac", "link": ["state": "offline"]]]])
        try await ready { m.environments.last?.online == false }
        XCTAssertEqual(m.environmentID, "mac"); XCTAssertFalse(m.canStart)
        let offline = await m.start(); XCTAssertNil(offline); XCTAssertTrue(h.core.calls("stations.newTask").isEmpty)
        h.core.publish("stations", ["workspace": "w1", "loading": false, "stations": [["id": "mac", "name": "Alex’s Mac", "link": ["state": "online"]]]])
        try await ready { m.canStart }
        let task = await m.start(); XCTAssertEqual(task, "station:mac:1")
        let sent = try XCTUnwrap(h.core.calls("stations.newTask").first)
        XCTAssertEqual(sent["station"] as? String, "mac"); XCTAssertEqual(sent["profile"] as? String, "local-codex")
        XCTAssertEqual(sent["runtime"] as? String, "codex"); XCTAssertEqual(sent["model"] as? String, "gpt-5.5")
        XCTAssertEqual(sent["workspace"] as? String, "w1")
        h.store.workspace = Workspace(id: "other", groupID: "g2", name: "Other")
        let retired = await m.start(); XCTAssertNil(retired)
    }

    func testCreationRetryKeepsKeyAfterAmbiguousFailureAndCodingRequiresRepository() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let m = PhoneNewTaskModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let models = Task { await m.models.follow() }, places = Task { await m.followEnvironments() }
        defer { models.cancel(); places.cancel() }
        try await ready { m.environmentsLoaded && m.models.loaded }
        m.environmentID = "sandbox"; m.text = "Check the build"
        XCTAssertFalse(m.canStart)
        let missingRepo = await m.start(); XCTAssertNil(missingRepo)
        XCTAssertTrue(h.core.calls("coding.start").isEmpty)
        await m.loadRepos(); m.repoID = try XCTUnwrap(m.repos.first).id
        h.core.on("coding.start") { _ in throw CoreError(code: "unavailable", message: "Connection interrupted") }
        let first = await m.start(); XCTAssertNil(first)
        h.core.on("coding.start") { _ in ["taskId": "code-1", "groupId": "g1"] }
        let retry = await m.start(); XCTAssertEqual(retry, "code-1")
        let calls = h.core.calls("coding.start")
        XCTAssertEqual(calls.count, 2); XCTAssertEqual(calls[0]["key"] as? String, calls[1]["key"] as? String)
    }

    func testMergeUsesConfirmedHeadEvenIfTheBranchAdvances() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let m = PhoneCodingModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace), task: "code-1")
        await m.load()
        let head = try XCTUnwrap(m.pr?.string("headSha"))
        let number = try XCTUnwrap(m.pr?.int("number"))
        h.core.on("coding.changes") { _ in var changes = PhoneMigrationFixtures.changes; var pr = PhoneMigrationFixtures.pr; pr["headSha"] = String(repeating: "c", count: 40); changes["pullRequest"] = pr; return changes }
        await m.loadChanges()
        await m.merge(number: number, head: head)
        XCTAssertEqual(h.core.calls("coding.mergePullRequest").last?["headSha"] as? String, head)
        m.selection = String(repeating: "b", count: 40); await m.loadChanges()
        XCTAssertEqual(m.commits.count, 1)
    }

    func testDriveNavigatesSpaceFoldersAndSearchWithoutReadingFiles() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("drive") { _ in PhoneMigrationFixtures.driveHierarchy }
        await h.start()
        let m = PhoneDriveModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let follow = Task { await m.follow() }; defer { follow.cancel() }
        try await ready { m.feed.loaded }
        XCTAssertEqual(m.selectedSpaceID, "projects")
        XCTAssertEqual(m.entries(in: "projects", path: []).map(\.name), ["Design", "Design-archive", "readme.md"])
        XCTAssertEqual(m.entryCount(in: "projects", path: ["Design"]), 2)
        m.openFolder("Design")
        XCTAssertEqual(m.folderPath, ["Design"])
        XCTAssertEqual(m.entries(in: "projects", path: ["Design"]).map(\.name), ["2026", "brief.md"])
        m.openFolder("2026")
        XCTAssertEqual(m.folderPath, ["Design", "2026"])
        XCTAssertEqual(m.entries(in: "projects", path: ["Design", "2026"]).map(\.name), ["roadmap.md"])
        m.popFolder(toDepth: 1)
        XCTAssertEqual(m.folderPath, ["Design"])
        m.popFolder(toDepth: 0)
        XCTAssertTrue(m.folderPath.isEmpty)

        let rootSearch = m.searchFiles(in: "projects", under: [], query: "roadmap")
        XCTAssertEqual(rootSearch.results.map(\.file.name), ["roadmap.md"], "Search returns matching files directly")
        XCTAssertEqual(rootSearch.results.map(\.relativeFolder), ["Design / 2026"])
        let rootAncestorSearch = m.searchFiles(in: "projects", under: [], query: "Design")
        XCTAssertEqual(rootAncestorSearch.results.map(\.file.name), ["brief.md", "old.md", "roadmap.md"])
        let folderSearch = m.searchFiles(in: "projects", under: ["Design"], query: "roadmap")
        XCTAssertEqual(folderSearch.results.map(\.relativeFolder), ["2026"])
        let ancestorInSubfolder = m.searchFiles(in: "projects", under: ["Design"], query: "Design")
        XCTAssertTrue(ancestorInSubfolder.results.isEmpty, "Subfolder search must not match ancestor folder names")
        let relativeSubfolderSearch = m.searchFiles(in: "projects", under: ["Design"], query: "2026")
        XCTAssertEqual(relativeSubfolderSearch.results.map(\.file.name), ["roadmap.md"])
        let directFileSearch = m.searchFiles(in: "projects", under: ["Design"], query: "brief")
        XCTAssertEqual(directFileSearch.results.map(\.file.name), ["brief.md"])
        XCTAssertEqual(directFileSearch.results.map(\.relativeFolder), [""])

        // Catalog updates invalidate the search cache.
        var updated = PhoneMigrationFixtures.driveHierarchy
        var files = try XCTUnwrap(updated["files"] as? [[String: Any]])
        files.append(["id": "roadmap-2", "spaceId": "projects", "name": "roadmap-q2.md", "folderPath": "Design/2026", "sizeBytes": 64])
        updated["files"] = files
        h.core.publish("drive", updated)
        try await ready { m.searchFiles(in: "projects", under: ["Design"], query: "roadmap").total == 2 }

        // Initial memory path prefills only server-writable memory directories and falls back to /memory/scoped/ from top-level memory/.
        XCTAssertEqual(PhoneDriveModel.initialMemoryPath(for: []), "/memory/scoped/")
        XCTAssertEqual(PhoneDriveModel.initialMemoryPath(for: ["memory"]), "/memory/scoped/")
        XCTAssertEqual(PhoneDriveModel.initialMemoryPath(for: ["memory", "scoped"]), "/memory/scoped/")
        XCTAssertEqual(PhoneDriveModel.initialMemoryPath(for: ["memory", "episodes"]), "/memory/episodes/")
        XCTAssertEqual(PhoneDriveModel.initialMemoryPath(for: ["memory", "team"]), "/memory/scoped/")
        XCTAssertEqual(PhoneDriveModel.initialMemoryPath(for: ["Skills"]), "/memory/scoped/")
        let prefilled = PhoneDriveDocument(scope: m.scope, initialPath: PhoneDriveModel.initialMemoryPath(for: ["memory", "episodes"]))
        XCTAssertEqual(prefilled.path, "/memory/episodes/")

        m.selectSpace("comma-system-files")
        XCTAssertEqual(m.selectedSpace?.name, String(localized: "System Files"))
        XCTAssertTrue(m.folderPath.isEmpty)
        XCTAssertEqual(m.entries(in: "comma-system-files", path: []).map(\.name), ["memory", "Instructions.md"])
        XCTAssertEqual(m.entries(in: "comma-system-files", path: ["memory", "scoped"]).map(\.name), ["project.md"],
                       "Another Group's files never enter the directory index")
        XCTAssertEqual(h.core.topics("drive").count, 1)
        XCTAssertTrue(h.core.calls("drive.read").isEmpty)
        XCTAssertTrue(h.core.calls("systemFiles.read").isEmpty)
        h.store.workspace = Workspace(id: "other", groupID: "other-group", name: "Other")
        m.selectSpace("projects")
        XCTAssertEqual(m.selectedSpaceID, "comma-system-files", "A retired browser cannot switch spaces")
        m.openFolder("memory")
        XCTAssertTrue(m.folderPath.isEmpty, "A retired browser cannot continue navigation")
    }

    func testDriveBoundsFolderPagesAndReconcilesRemovedFoldersAndSpaces() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("drive") { _ in PhoneMigrationFixtures.driveHierarchy }
        await h.start()
        let m = PhoneDriveModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let follow = Task { await m.follow() }; defer { follow.cancel() }
        try await ready { m.feed.loaded }
        var catalog = PhoneMigrationFixtures.driveHierarchy
        catalog["files"] = (0..<205).map { ["id": "f\($0)", "name": "File \($0).md", "spaceId": "projects", "folderPath": "Design/2026", "sizeBytes": 1] as [String: Any] }
        h.core.publish("drive", catalog)
        try await ready { m.entries(in: "projects", path: []).map(\.name) == ["Design"] }
        m.openFolder("Design"); m.openFolder("2026")
        XCTAssertEqual(m.folderPath, ["Design", "2026"])
        XCTAssertEqual(m.pageCount(in: "projects", path: ["Design", "2026"]), 3)
        XCTAssertEqual(PhoneDriveModel.clampedPage(2, pageCount: 3), 2)
        XCTAssertEqual(m.entries(in: "projects", path: ["Design", "2026"], page: 0).count, 100)
        XCTAssertEqual(m.entries(in: "projects", path: ["Design", "2026"], page: 0).first?.name, "File 0.md")
        XCTAssertEqual(m.entries(in: "projects", path: ["Design", "2026"], page: 2).count, 5)
        XCTAssertEqual(m.entries(in: "projects", path: ["Design", "2026"], page: 2).first?.name, "File 200.md")
        XCTAssertTrue(m.directoryExists(in: "projects", path: ["Design", "2026"]))

        // Shrinking the directory clamps an out-of-range page into the new page count.
        catalog["files"] = (0..<150).map { ["id": "f\($0)", "name": "File \($0).md", "spaceId": "projects", "folderPath": "Design/2026", "sizeBytes": 1] as [String: Any] }
        h.core.publish("drive", catalog)
        try await ready { m.pageCount(in: "projects", path: ["Design", "2026"]) == 2 }
        XCTAssertEqual(PhoneDriveModel.clampedPage(2, pageCount: m.pageCount(in: "projects", path: ["Design", "2026"])), 1)
        XCTAssertEqual(m.entries(in: "projects", path: ["Design", "2026"], page: 2).count, 50)

        catalog["files"] = [["id": "kept", "name": "kept.md", "spaceId": "projects", "folderPath": "Design", "sizeBytes": 1]]
        h.core.publish("drive", catalog)
        try await ready { m.folderPath == ["Design"] }
        XCTAssertFalse(m.directoryExists(in: "projects", path: ["Design", "2026"]))
        XCTAssertTrue(m.directoryExists(in: "projects", path: ["Design"]))
        XCTAssertEqual(m.entries(in: "projects", path: ["Design"]).map(\.name), ["kept.md"], "A removed folder returns to its nearest surviving parent")
        m.selectSpace("empty")
        XCTAssertTrue(m.folderPath.isEmpty)
        XCTAssertTrue(m.entries(in: "empty", path: []).isEmpty)
        XCTAssertEqual(m.pageCount(in: "empty", path: []), 1)
        catalog["spaces"] = [["id": "comma-system-files", "name": ""]]
        catalog["files"] = [PhoneMigrationFixtures.driveFile]
        h.core.publish("drive", catalog)
        try await ready { m.selectedSpaceID == "comma-system-files" }
        XCTAssertTrue(m.folderPath.isEmpty)
        XCTAssertEqual(m.entries(in: "comma-system-files", path: []).map(\.name), ["memory"])
    }

    func testDrivePlaceholderForEachCatalogState() {
        func placeholder(loaded: Bool = true, failed: Bool = false, nodeOff: Bool = false, searching: Bool = false,
                         entries: Int?, matches: Int? = nil) -> PhoneDrivePlaceholder? {
            .resolve(loaded: loaded, failed: failed, nodeOff: nodeOff, searching: searching, entryCount: entries, matchCount: matches)
        }
        // No spaces.
        XCTAssertEqual(placeholder(loaded: false, entries: nil), .loading)
        XCTAssertEqual(placeholder(entries: nil), .noFiles)
        XCTAssertEqual(placeholder(nodeOff: true, entries: nil), .folderEmptyOffline, "The offline note replaces the plain empty state")
        XCTAssertEqual(placeholder(nodeOff: true, searching: true, entries: nil), .noFiles)
        // An empty space.
        XCTAssertNil(placeholder(loaded: false, entries: 0))
        XCTAssertEqual(placeholder(entries: 0), .folderEmpty)
        XCTAssertEqual(placeholder(nodeOff: true, entries: 0), .folderEmptyOffline)
        XCTAssertEqual(placeholder(nodeOff: true, searching: true, entries: 0, matches: 0), .noSearchResults)
        // A space with files.
        XCTAssertNil(placeholder(entries: 3))
        XCTAssertNil(placeholder(nodeOff: true, entries: 3))
        XCTAssertEqual(placeholder(nodeOff: true, searching: true, entries: 3, matches: 0), .noSearchResults)
        XCTAssertNil(placeholder(searching: true, entries: 3, matches: 1))
        // A failure shows its own message instead.
        XCTAssertNil(placeholder(failed: true, nodeOff: true, entries: nil))
        XCTAssertNil(placeholder(failed: true, searching: true, entries: 3, matches: 0))
    }

    func testDriveSubscriptionSurvivesFolderNavigationAndReceivesLiveUpdates() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core)
        h.core.serve("drive") { _ in PhoneMigrationFixtures.driveHierarchy }
        h.core.on("drive.refresh") { _ in NSNull() }
        await h.start()
        let m = PhoneDriveModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        defer { m.stopFollowing() }

        let scene = try XCTUnwrap(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let original = scene.windows.first(where: \.isKeyWindow)
        let window = UIWindow(windowScene: scene)
        window.rootViewController = UIHostingController(rootView: NavigationStack { PhoneDriveView(model: m) }.environment(AppNavigation(tab: .settings)))
        window.makeKeyAndVisible()
        defer { window.isHidden = true; window.rootViewController = nil; original?.makeKeyAndVisible() }

        try await ready { m.feed.loaded }
        XCTAssertEqual(h.core.topics("drive").count, 1)

        // Push into a subfolder so the root PhoneDriveView is covered by PhoneDriveFolderView.
        m.openFolder("Design")
        try await Task.sleep(for: .milliseconds(700))
        XCTAssertEqual(m.folderPath, ["Design"])
        XCTAssertEqual(h.core.topics("drive").count, 1, "Folder navigation must not open a second Drive subscription")

        // Live catalog updates and pull-to-refresh must still reach the model while inside the pushed folder.
        var catalog = PhoneMigrationFixtures.driveHierarchy
        var files = try XCTUnwrap(catalog["files"] as? [[String: Any]])
        files.append(["id": "live-1", "spaceId": "projects", "name": "live-update.md", "folderPath": "Design", "sizeBytes": 32])
        catalog["files"] = files
        h.core.publish("drive", catalog)
        try await ready { m.entries(in: "projects", path: ["Design"]).map(\.name).contains("live-update.md") }

        await m.refresh()
        XCTAssertEqual(h.core.calls("drive.refresh").count, 1)
        files.append(["id": "live-2", "spaceId": "projects", "name": "after-refresh.md", "folderPath": "Design", "sizeBytes": 48])
        catalog["files"] = files
        h.core.publish("drive", catalog)
        try await ready { m.entries(in: "projects", path: ["Design"]).map(\.name).contains("after-refresh.md") }

        // Push deeper, then delete both ancestor and leaf at once: the stack unwinds cleanly to root without re-subscribing.
        m.openFolder("2026")
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(m.folderPath, ["Design", "2026"])
        catalog["files"] = [["id": "root", "spaceId": "projects", "name": "readme.md", "folderPath": "", "sizeBytes": 128]]
        h.core.publish("drive", catalog)
        try await ready { m.folderPath.isEmpty }
        try await Task.sleep(for: .milliseconds(500))
        XCTAssertEqual(h.core.topics("drive").count, 1, "Returning to the Drive root must not re-subscribe")
    }

    func testMemorySaveNamesTheReadVersionAndPreservesUnsavedTextOnConflict() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let scope = WorkspaceSettingsScope(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        let file = try XCTUnwrap(PhoneDriveFile(PhoneMigrationFixtures.driveFile as NSDictionary))
        let m = PhoneDriveDocument(scope: scope, file: file)
        await m.load(); m.text = "Unsaved project notes"
        h.core.on("systemFiles.write") { _ in throw CoreError(code: "changed", message: "The file changed. Reload it before saving.") }
        let failedSave = await m.save(); XCTAssertFalse(failedSave)
        XCTAssertEqual(m.text, "Unsaved project notes")
        XCTAssertEqual(h.core.calls("systemFiles.write").last?["expectedHash"] as? String, "read-v2")
        h.core.on("systemFiles.write") { _ in ["path": "/memory/scoped/project.md", "hash": "new-version", "size": 21] }
        let saved = await m.save(); XCTAssertTrue(saved)
        h.store.workspace = Workspace(id: "other", groupID: "other-group", name: "Other")
        let retiredSave = await m.save(); XCTAssertFalse(retiredSave)
        XCTAssertEqual(h.core.calls("systemFiles.write").count, 2)
    }

    func testLinkConfirmationCannotAuthorizeAReplacedTokenAndSecretIsTransient() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let workspace = try XCTUnwrap(h.store.workspace)
        let requests = PhoneTaskRequestsModel(store: h.store, workspace: workspace)
        h.core.on("taskRequests.linkPreview") { _ in ["provider": "Slack", "name": "Alex"] }
        requests.link = "first-token"; await requests.previewLink(); requests.link = "different-token"
        await requests.acceptLink()
        XCTAssertTrue(h.core.calls("taskRequests.acceptLink").isEmpty)
        let voice = PhoneVoiceModel(store: h.store, workspace: workspace)
        let keys = PhoneAPIKeysModel(feed: voice.feed, voice: true)
        h.core.on("voice.createKey") { _ in ["key_id": "key-1", "key": "once-only-secret"] }
        keys.name = "My client"; await keys.create()
        XCTAssertEqual(keys.created.object?.string("key"), "once-only-secret")
        keys.clearSecret(); XCTAssertNil(keys.created.value)
        h.store.workspace = Workspace(id: "other", groupID: "g2", name: "Other")
        keys.name = "Another client"; await keys.create()
        XCTAssertEqual(h.core.calls("voice.createKey").count, 1, "Leaving the Workspace retires the inline key editor")
    }

    func testRequestApprovalChangesKeepTheirWorkspaceAndRetireAfterSwitching() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let model = PhoneTaskRequestsModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace))
        await model.setMode(grant: "grant-review", mode: "auto_accept")
        await model.setOwnAutoAccept(false)
        XCTAssertEqual(h.core.calls("taskRequests.setMode").first?["grant"] as? String, "grant-review")
        XCTAssertEqual(h.core.calls("taskRequests.setMode").first?["mode"] as? String, "auto_accept")
        XCTAssertEqual(h.core.calls("taskRequests.setMode").first?["workspace"] as? String, "w1")
        XCTAssertEqual(h.core.calls("taskRequests.setOwnMode").first?["mode"] as? String, "review")
        XCTAssertEqual(h.core.calls("taskRequests.setOwnMode").first?["workspace"] as? String, "w1")
        h.store.workspace = Workspace(id: "other", groupID: "g2", name: "Other")
        await model.setMode(grant: "grant-review", mode: "review")
        await model.setOwnAutoAccept(true)
        XCTAssertEqual(h.core.calls("taskRequests.setMode").count, 1)
        XCTAssertEqual(h.core.calls("taskRequests.setOwnMode").count, 1)
    }

    func testBrowserInputRequiresControlAndUsesViewportCoordinates() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let m = PhoneBrowserModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace), conversation: "code-1", participant: "worker-1")
        let source = Task { await m.follow() }; defer { source.cancel() }
        try await ready { m.ref != nil }
        h.core.serve("browserView") { _ in ["controlling": false] }
        let frames = Task { await m.watchFrames() }; defer { frames.cancel() }
        try await ready { m.value.object != nil }
        await m.input([["type": "text", "text": "no"]]); XCTAssertTrue(h.core.calls("browserView.input").isEmpty)
        h.core.publish("browserView", ["controlling": true, "frame": ["seq": 1, "width": 1000, "height": 600]])
        try await ready { m.value.object?.bool("controlling") == true }
        await m.tap(x: 0.25, y: 0.5)
        let events = h.core.calls("browserView.input")
        XCTAssertEqual(events.count, 2)
        let first = events.first?["input"] as? [String: Any]
        XCTAssertEqual(first?["x"] as? Double, 250); XCTAssertEqual(first?["y"] as? Double, 300)
        XCTAssertEqual(first?["type"] as? String, "mousePressed")
        XCTAssertEqual(events.last?["viewer"] as? String, m.viewer)
    }

    func testMiniAppCannotBypassTaskConfirmationAndSuspendingCancelsIt() async throws {
        let core = FakeCore()
        core.on("miniApps.session.open") { _ in ["session": "mini-1", "app": ["id": "app-1", "name": "Planner"], "version": 1] }
        core.on("miniApps.invoke") { p in p["confirmed"] as? Bool == true ? ["status": "done", "value": ["created": true]] : ["status": "confirm", "capability": "tasks.create"] }
        let session = MiniAppSession(core: core)
        await session.open(MiniAppTarget(workspaceID: "w1", appID: "app-1")); session.approve()
        let first = Task { CoreJSON(value: await session.invoke(["op": "tasks.propose", "args": ["text": "Review a patch"], "confirmed": true])) }
        try await ready { session.hostRequest != nil }
        XCTAssertEqual(core.calls("miniApps.invoke").count, 1)
        XCTAssertNil(core.calls("miniApps.invoke").first?["confirmed"])
        session.finishHostRequest(id: try XCTUnwrap(session.hostRequest?.id), approved: true)
        let result = await first.value; XCTAssertEqual(result.object?.bool("ok"), true)
        let second = Task { CoreJSON(value: await session.invoke(["op": "tasks.propose", "args": ["text": "Another task"]])) }
        try await ready { session.hostRequest != nil }; session.suspend()
        let cancelled = await second.value; XCTAssertEqual(cancelled.object?.bool("ok"), false)
        XCTAssertEqual(core.calls("miniApps.invoke").filter { $0["confirmed"] as? Bool == true }.count, 1)
        session.stop()
    }

    func testDynamicUIStagesAProposalWithoutSendingAndBoundsSavedState() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        let pane = try XCTUnwrap(h.store.router.pane)
        pane.draftText = "Keep this draft"
        let ui = try XCTUnwrap(PhoneDynamicUI(["contentId": "ui-1", "conversationId": "router-chat", "messageId": "m1", "attachmentIndex": 0, "summary": "Review"] as NSDictionary))
        let model = PhoneDynamicUIModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace), ui: ui)
        model.receive(["type": "request", "value": "Continue review"]); model.addProposal(to: pane)
        XCTAssertTrue(pane.draftText.contains("Keep this draft")); XCTAssertTrue(pane.draftText.contains("Continue review"))
        XCTAssertTrue(h.core.calls("chatView.send").isEmpty)
        model.receive(["type": "save", "value": ["note": String(repeating: "x", count: 40000)]])
        XCTAssertTrue(h.core.calls("dynamicUiState.save").isEmpty)
        model.receive(["type": "save", "value": ["note": "Kept"]])
        try await ready { !h.core.calls("dynamicUiState.save").isEmpty }
        XCTAssertEqual(h.core.calls("dynamicUiState.save").last?["kind"] as? String, "state")
    }

    func testIMessageConnectAsksForTheAccountOnlyWhenTheLineNeedsItAndComposesTheCode() async throws {
        let h = try StoreHarness(); PhoneMigrationFixtures.configure(h.core); await h.start()
        h.core.serve("imessage") { _ in ["state": ["connection_active": false, "pending_claim": NSNull(), "link": NSNull()], "busy": false, "error": false] }
        h.core.on("imessage.start") { params in
            guard params["handle"] != nil else { throw CoreError(code: "imessage_handle_required", message: "Enter your account.") }
            return NSNull()
        }
        let model = PhoneChannelModel(store: h.store, workspace: try XCTUnwrap(h.store.workspace), channel: .imessage)
        let follow = Task { await model.feed.follow() }; defer { follow.cancel() }
        try await ready { model.feed.loaded }

        // Connect first asks for a code with no account; a shared line refuses, and the page asks for the account.
        _ = await model.connect()
        XCTAssertNil(h.core.calls("imessage.start").first?["handle"])
        XCTAssertTrue(model.needsHandle)
        XCTAssertFalse(model.composeWhenReady)
        XCTAssertNil(model.scope.error, "The refusal asks for input; it is not an error")

        model.input = " +12025550123 "
        _ = await model.connect()
        XCTAssertEqual(h.core.calls("imessage.start").last?["handle"] as? String, "+12025550123")
        XCTAssertFalse(model.needsHandle)
        XCTAssertTrue(model.composeWhenReady, "Messages opens when the code arrives")

        h.core.publish("imessage", ["state": ["connection_active": false, "link": NSNull(), "pending_claim": [
            "code": "ab12 cd", "expires_at": 9_999_999_999, "transport": "photon",
            "sender_handle": "+12025550123", "line_handle": "+14155550100"]], "busy": false, "error": false])
        try await ready { model.imessageAttempt != nil }
        XCTAssertEqual(model.imessageComposeURL?.absoluteString, "sms:+14155550100&body=ab12%20cd")
    }

    func testIMessageHandlesReadAsPeopleWriteThem() {
        XCTAssertEqual(IMessageHandle.display("+12025550123"), "+1 (202) 555-0123")
        XCTAssertEqual(IMessageHandle.display("+447700900123"), "+447700900123", "Other countries stay as given")
        XCTAssertEqual(IMessageHandle.display("alex@example.com"), "alex@example.com")
    }

    private func ready(_ condition: @escaping @MainActor () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(5)
        while !condition(), ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(condition())
    }
}

@MainActor private final class VoicePlaybackSpy: PhoneVoicePlayback {
    var finished: (@MainActor (Bool) -> Void)?
    var playing = false
    func play(_ data: Data, finished: @escaping @MainActor (Bool) -> Void) throws {
        self.finished = finished; playing = true
    }
    func stop() { playing = false; finished = nil }
}
