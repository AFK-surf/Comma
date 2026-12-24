import Foundation
import Testing
@testable import QuickChatCore

struct HostWireTests {
    @Test func recoveryActionsKeepTheirListeningAndIdentity() throws {
        let line = #"{"type":"cuaStatus","epoch":4,"steps":[],"running":0,"actions":[{"id":"open_debug_settings","label":"Settings","primary":true},{"id":"switch_live_control","label":"Live Control"}]}"#
        guard case let .cuaStatus(status, epoch) = try decode(line) else { Issue.record(); return }
        #expect(status.actions.map { $0.id } == [.openDebugSettings, .switchLiveControl])
        for action in status.actions {
            let data = try JSONEncoder().encode(HostEvent.cuaAction(epoch: epoch, action: action.id))
            let event = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            #expect(event["type"] as? String == "cuaAction")
            #expect(event["epoch"] as? Int == 4)
            #expect(event["action"] as? String == action.id.rawValue)
        }
    }

    private func configure(_ tap: String) throws -> HostCommand {
        let strings = #"{"listening":"","close":"","send":"","preparing":"","microphoneDenied":"","speechUnavailable":"","sendFailed":"","resume":""}"#
        let line = #"{"type":"configure","strings":\#(strings)\#(tap)}"#
        return try JSONDecoder().decode(HostCommand.self, from: Data(line.utf8))
    }

    @Test func configureCarriesTheTappedModifier() throws {
        guard case let .configure(_, tap) = try configure(#","tap":"alt""#) else { Issue.record(); return }
        #expect(tap == .alt)
    }

    @Test func aNullTapWatchesNoModifier() throws {
        guard case let .configure(_, tap) = try configure(#","tap":null"#) else { Issue.record(); return }
        #expect(tap == nil)
    }

    @Test func aConfigureWithoutTapKeepsCommand() throws {
        guard case let .configure(_, tap) = try configure("") else { Issue.record(); return }
        #expect(tap == .meta)
    }

    private func decode(_ line: String) throws -> HostCommand {
        try JSONDecoder().decode(HostCommand.self, from: Data(line.utf8))
    }

    @Test func quickCuaStringsAreEnglishUntilMainSendsThem() throws {
        guard case let .configure(strings, _) = try configure("") else { Issue.record(); return }
        #expect(strings.cua == nil)
        let cua = #""cua":{"label":"快捷控电脑","listening":"要做什么？","working":"正在处理…","stop":"停止","stopped":"已停止"}"#
        let line = #"{"type":"configure","strings":{"listening":"","close":"","send":"","preparing":"","microphoneDenied":"","speechUnavailable":"","sendFailed":"","resume":"",\#(cua)}}"#
        guard case let .configure(sent, _) = try decode(line) else { Issue.record(); return }
        #expect(sent.cua?.label == "快捷控电脑")
        #expect(sent.cua?.stopped == "已停止")
    }

    @Test func mainSummonsQuickCuaAndTellsItsRun() throws {
        #expect(try decode(#"{"type":"cuaClose"}"#) == .cuaClose)
        let line = #"{"type":"cuaStatus","steps":[{"text":"Opening Calendar","state":"past","taskId":"t1"},{"text":"Added","state":"done"}],"running":0,"epoch":3}"#
        guard case let .cuaStatus(run, epoch) = try decode(line) else { Issue.record(); return }
        #expect(epoch == 3)
        #expect(run.steps == [
            QuickCuaStep(text: "Opening Calendar", state: .past, taskId: "t1"),
            QuickCuaStep(text: "Added", state: .done),
        ])
        #expect(run.finished)
        #expect(!QuickCuaStatus(steps: [QuickCuaStep(text: "Opening", state: .working)], running: 1).finished)
        #expect(!QuickCuaStatus(steps: [QuickCuaStep(text: "Opening", state: .past)], running: 0).finished)
        #expect(!QuickCuaStatus.none.finished)
    }

    @Test func aRunCarriesItsTaskTitleAsOneLineAndNoneWhenBlank() throws {
        let run = { (title: String) throws -> QuickCuaStatus? in
            let line = #"{"type":"cuaStatus","steps":[],"running":1,"epoch":2\#(title)}"#
            guard case let .cuaStatus(run, _) = try self.decode(line) else { return nil }
            return run
        }
        #expect(try run(#","taskTitle":"  Book a\n table  for  two ""#)?.taskTitle == "Book a table for two")
        // An older Main sends none; an empty or blank one is none.
        #expect(try run("")?.taskTitle == nil)
        #expect(try run(#","taskTitle":" \n\t ""#)?.taskTitle == nil)
        #expect(try run(#","taskTitle":null"#)?.taskTitle == nil)
        // Main cuts a title at whole characters: an emoji at the end comes whole.
        let cut = String(repeating: "a", count: 118) + "👍🏽…"
        #expect(try run(#","taskTitle":"\#(cut)""#)?.taskTitle == cut)
    }

    @Test func quickCuaEventsAreWhatMainReads() throws {
        let encode = { (event: HostEvent) in
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: AnyHashable]
        }
        #expect(try encode(.cuaSubmit(requestId: "r1", text: "打开日历", epoch: 3)) ==
            ["type": "cuaSubmit", "requestId": "r1", "text": "打开日历", "epoch": 3])
        #expect(try encode(.cuaSubmit(requestId: "r2", text: "Reply to Bob", epoch: 4, activeApp: "Slack")) ==
            ["type": "cuaSubmit", "requestId": "r2", "text": "Reply to Bob", "epoch": 4, "activeApp": "Slack"])
        #expect(try encode(.cuaSubmit(requestId: "r3", text: "Empty app", epoch: 4, activeApp: "")) ==
            ["type": "cuaSubmit", "requestId": "r3", "text": "Empty app", "epoch": 4])
        #expect(try encode(.cuaWarm(epoch: 3)) == ["type": "cuaWarm", "epoch": 3])
        #expect(try encode(.cuaWarm(epoch: 3, draft: "")) == ["type": "cuaWarm", "epoch": 3])
        #expect(try encode(.cuaWarm(epoch: 3, draft: "Open")) ==
            ["type": "cuaWarm", "epoch": 3, "draft": "Open"])
        #expect(try encode(.cuaStop(epoch: 3)) == ["type": "cuaStop", "epoch": 3])
        #expect(try encode(.cuaOpenTask(taskId: "t1")) == ["type": "cuaOpenTask", "taskId": "t1"])
        #expect(try encode(.cuaDismiss(epoch: 3)) == ["type": "cuaDismiss", "epoch": 3])
        #expect(try encode(.cuaAudioBegin(epoch: 3, commandId: "u1")) ==
            ["type": "cuaAudioBegin", "epoch": 3, "commandId": "u1"])
        #expect(try encode(.cuaAudioChunk(epoch: 3, pcm: "AAE=")) == ["type": "cuaAudioChunk", "epoch": 3, "pcm": "AAE="])
        #expect(try encode(.cuaAudioEnd(epoch: 3, commandId: "u1")) ==
            ["type": "cuaAudioEnd", "epoch": 3, "commandId": "u1"])
        #expect(try encode(.cuaAudioCancel(epoch: 3, commandId: nil)) == ["type": "cuaAudioCancel", "epoch": 3])
    }

    @Test func liveControlAudioIsOnlyForAMainThatAsksAndItsWordsComeBack() throws {
        // An older Main's listenCua leaves the microphone to live dictation.
        #expect(try decode(#"{"type":"listenCua","epoch":3}"#) == .listenCua(epoch: 3, liveAudio: false))
        #expect(try decode(#"{"type":"listenCua","epoch":3,"liveAudio":true}"#) == .listenCua(epoch: 3, liveAudio: true))
        #expect(try decode(#"{"type":"cuaTranscript","epoch":3,"commandId":"u1","text":"打开","final":false}"#) ==
            .cuaTranscript(epoch: 3, commandId: "u1", text: "打开", isFinal: false))
        #expect(try decode(#"{"type":"cuaTranscript","epoch":3,"commandId":"u1","text":"打开日历","final":true}"#) ==
            .cuaTranscript(epoch: 3, commandId: "u1", text: "打开日历", isFinal: true))
        #expect(try decode(#"{"type":"cuaTranscriptError","epoch":3,"commandId":"u1","code":"asr_failed"}"#) ==
            .cuaTranscriptError(epoch: 3, commandId: "u1", code: "asr_failed"))
    }

    @Test func skydiveReplyKeepsLineBreaksAndStatusFitsOneLine() throws {
        let line = #"{"type":"cuaStatus","epoch":5,"running":0,"steps":[],"speech":"  Ready\n  for review\n","statusLabel":" All\n done "}"#
        guard case let .cuaStatus(status, _) = try decode(line) else { Issue.record(); return }
        #expect(status.speech == "Ready\n  for review")
        #expect(status.statusLabel == "All done")
        let blank = #"{"type":"cuaStatus","epoch":5,"running":0,"steps":[],"speech":" \n\t","statusLabel":""}"#
        #expect(try decode(blank) == .cuaStatus(.none, epoch: 5))
    }

    @Test func skydiveListenStatusConfirmAndReplyWire() throws {
        let encode = { (event: HostEvent) in
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(event)) as? [String: AnyHashable]
        }
        #expect(try decode(#"{"type":"listenCua","epoch":5,"skydive":true}"#) ==
            .listenCua(epoch: 5, liveAudio: false, skydive: true))
        let statusCmd = try decode(
            #"{"type":"cuaStatus","epoch":5,"running":1,"steps":[{"text":"Click Save","state":"working"}],"level":0.45,"confirm":{"id":"c1","action":"Delete file","remainingMs":4200,"totalMs":8000}}"#
        )
        #expect(statusCmd == .cuaStatus(QuickCuaStatus(
            steps: [QuickCuaStep(text: "Click Save", state: .working)],
            running: 1,
            level: 0.45,
            confirm: QuickCuaConfirm(id: "c1", action: "Delete file", remainingMs: 4200, totalMs: 8000)
        ), epoch: 5))
        #expect(try encode(.cuaConfirmReply(commandId: "c1", proceed: true)) ==
            ["type": "cuaConfirmReply", "commandId": "c1", "continue": true])
        #expect(try encode(.cuaConfirmReply(commandId: "c1", proceed: false)) ==
            ["type": "cuaConfirmReply", "commandId": "c1", "continue": false])
    }
}
