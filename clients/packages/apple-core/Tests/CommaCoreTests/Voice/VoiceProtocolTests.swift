import Foundation
import Testing
@testable import CommaCore

@Suite("comma.voice.v1 wire codec")
struct VoiceProtocolTests {
    @Test func startNamesTheFormatAndClient() throws {
        let json = try #require(JSONSerialization.jsonObject(with: Data(try VoiceProtocol.start(version: "1.0.2", displayName: "  Ada ").utf8)) as? [String: String])
        #expect(json == ["type": "session.start", "audio_format": "pcm16_24k", "client": "comma-ios/1.0.2", "display_name": "Ada"])
        #expect(throws: CommaError.self) { try VoiceProtocol.start(version: "") }
    }

    @Test func decodesServerMessagesAndIgnoresTheRest() {
        #expect(VoiceProtocol.decode(startedJSON) == .started(VoiceStarted(callID: "call-1", audioFormat: "pcm16_24k", maxDurationSeconds: 1800)))
        #expect(VoiceProtocol.decode(#"{"type":"output.mark","name":"m1","extra":1}"#) == .mark("m1"))
        #expect(VoiceProtocol.decode(#"{"type":"transcript","role":"agent","text":"Hi","final":true}"#) == .transcript(role: "agent", text: "Hi", final: true))
        #expect(VoiceProtocol.decode(#"{"type":"session.ended","reason":"completed","duration_s":null}"#) == .ended(reason: "completed", durationSeconds: nil))
        #expect(VoiceProtocol.decode(#"{"type":"error","code":4409,"message":"busy"}"#) == .error(code: 4409, message: "busy"))
        #expect(VoiceProtocol.decode(#"{"type":"future.thing"}"#) == nil)
        #expect(VoiceProtocol.decode(#"{"type":"output.mark"}"#) == nil)
        #expect(VoiceProtocol.decode(#"{"type":"error","code":true,"message":"x"}"#) == nil)
        #expect(VoiceProtocol.decode("not json") == nil)
        #expect(VoiceProtocol.decode(String(repeating: " ", count: VoiceProtocol.maxFrameBytes + 1)) == nil)
    }

    @Test func cancellationUsesTrimmedIDsAndTheirUTF8ByteLimits() throws {
        let id = String(repeating: "é", count: 128)
        let frame = try VoiceProtocol.taskCancelled(delegationID: " d\n", taskID: " \(id) ")
        let json = try JSONSerialization.jsonObject(with: Data(frame.utf8)) as? [String: String]
        #expect(json == ["type": "call.task_cancelled", "delegation_id": "d", "task_id": id])
        for invalid in [" \n", id + "x"] {
            #expect(throws: CommaError.self) { try VoiceProtocol.taskCancelled(delegationID: invalid, taskID: id) }
            #expect(throws: CommaError.self) { try VoiceProtocol.taskCancelled(delegationID: id, taskID: invalid) }
        }
    }

    @Test func routerIdentityRequiresJSONBooleans() {
        let started = #"{"type":"session.started","call_id":"c","audio_format":"pcm16_24k","max_duration_s":60,"router_call":1,"resumed":1}"#
        #expect(VoiceProtocol.decode(started) == .started(VoiceStarted(callID: "c", audioFormat: "pcm16_24k", maxDurationSeconds: 60)))
        #expect(VoiceProtocol.decode(#"{"type":"call.identity","router_call":0}"#) == .identity(routerCall: nil, agentName: nil))
        #expect(VoiceProtocol.decode(#"{"type":"call.identity","router_call":false,"agent_name":"Dot"}"#)
                == .identity(routerCall: false, agentName: "Dot"))
    }

    @Test func endsMapToWhatTheCallerIsTold() {
        #expect(VoiceProtocol.endedResult("agent_hangup") == .ended)
        #expect(VoiceProtocol.endedResult("revoked") == .credentialsExpired)
        #expect(VoiceProtocol.endedResult("draining") == .unavailable)
        #expect(VoiceProtocol.endedResult("idle_timeout") == .interrupted)
        // A refusal is an error frame first, even when the server then closes with 1000.
        #expect(VoiceProtocol.errorResult(code: 1000, message: "busy") == .unavailable)
        #expect(VoiceProtocol.errorResult(code: 4503, message: "disabled") == .disabled)
        #expect(VoiceProtocol.closeResult(code: nil, reason: "busy") == .busy)
        #expect(VoiceProtocol.closeResult(code: 4401, reason: "") == .credentialsExpired)
        #expect(VoiceProtocol.diagnosticReason("secret text") == "unrecognized")
    }

    @Test func decodesTheResumeFieldsOfSessionStarted() {
        let started = #"{"type":"session.started","call_id":"vc_1","audio_format":"pcm16_24k","max_duration_s":1800,"resume_token":"tok","resumed":true}"#
        #expect(VoiceProtocol.decode(started) == .started(VoiceStarted(callID: "vc_1", audioFormat: "pcm16_24k", maxDurationSeconds: 1800,
                                                                          resumeToken: "tok", resumed: true)))
        let empty = #"{"type":"session.started","call_id":"vc_1","audio_format":"pcm16_24k","max_duration_s":1800,"resume_token":""}"#
        #expect(VoiceProtocol.decode(empty) == .started(VoiceStarted(callID: "vc_1", audioFormat: "pcm16_24k", maxDurationSeconds: 1800)))
    }

    @Test func resumeAndMetricsFramesCarryOnlyWhatTheServerNeeds() throws {
        let resume = try #require(JSONSerialization.jsonObject(with: Data(try VoiceProtocol.resume(token: "tok", version: "2.0").utf8)) as? [String: String])
        #expect(resume == ["type": "session.resume", "resume_token": "tok", "audio_format": "pcm16_24k", "client": "comma-ios/2.0"])
        #expect(throws: CommaError.self) { try VoiceProtocol.resume(token: "", version: "2.0") }
        let metrics = try #require(JSONSerialization.jsonObject(with: Data(VoiceProtocol.metrics(underruns: 2, bufferMilliseconds: 120, jitterMilliseconds: 18).utf8)) as? [String: AnyHashable])
        #expect(metrics == ["type": "client.metrics", "underruns": 2, "buffer_ms": 120, "jitter_ms": 18])
        #expect(VoiceProtocol.fatalClose(4404) && VoiceProtocol.fatalClose(4401) && !VoiceProtocol.fatalClose(1006) && !VoiceProtocol.fatalClose(nil))
    }

    @Test func decodesCallStateAndDelegationAndRedactsDescriptions() {
        #expect(VoiceProtocol.decode(#"{"type":"call.state","state":"working"}"#) == .callState(.working))
        #expect(VoiceProtocol.decode(#"{"type":"call.state","state":"unknown"}"#) == nil)

        let full = #"{"type":"delegation.updated","delegation_id":"del_1","status":"progress","summary":"Opening Keynote","task_id":"tsk_1","task_title":"Export Q4"}"#
        let decoded = VoiceProtocol.decode(full)
        let expected = VoiceDelegation(id: "del_1", status: .progress, summary: "Opening Keynote", taskID: "tsk_1", taskTitle: "Export Q4")
        #expect(decoded == .delegationUpdated(expected))
        #expect(expected.status.isActive)
        #expect(!VoiceDelegationStatus.done.isActive)

        // Empty optional strings normalize to nil; overly long text is truncated; missing id/status is ignored.
        let minimal = #"{"type":"delegation.updated","delegation_id":"del_2","status":"done","summary":"","task_id":"","task_title":""}"#
        #expect(VoiceProtocol.decode(minimal) == .delegationUpdated(VoiceDelegation(id: "del_2", status: .done)))
        let longTitle = String(repeating: "a", count: 300)
        #expect(VoiceProtocol.decode(#"{"type":"delegation.updated","delegation_id":"\#(longTitle)","status":"done"}"#) == nil)
        if case .delegationUpdated(let truncated)? = VoiceProtocol.decode(#"{"type":"delegation.updated","delegation_id":"del_3","status":"started","task_title":"\#(longTitle)"}"#) {
            #expect(truncated.taskTitle?.count == 256)
        } else {
            Issue.record("Expected truncated delegation")
        }
        #expect(VoiceProtocol.decode(#"{"type":"delegation.updated","delegation_id":"","status":"started"}"#) == nil)
        #expect(VoiceProtocol.decode(#"{"type":"delegation.updated","delegation_id":"del_4","status":"bogus"}"#) == nil)

        // Descriptions never leak user/task text or identifiers into logs.
        #expect(VoiceMessage.callState(.thinking).description == "callState(thinking)")
        let desc = VoiceMessage.delegationUpdated(expected).description
        #expect(desc == "delegationUpdated(progress)")
        #expect(!desc.contains("del_1") && !desc.contains("Opening Keynote") && !desc.contains("Export Q4"))
    }

    @Test func encodesModeAndCommandInTheServersAcceptedForm() throws {
        func json(_ text: String) throws -> [String: String] {
            try #require(JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: String])
        }
        #expect(try json(VoiceProtocol.mode(.cua, deviceID: "dev_mac.1")) == ["type": "call.mode", "mode": "cua", "device_id": "dev_mac.1"])
        #expect(try json(VoiceProtocol.mode(.voice)) == ["type": "call.mode", "mode": "voice"])
        #expect(throws: CommaError.self) { try VoiceProtocol.mode(.cua, deviceID: "dev mac") }
        #expect(throws: CommaError.self) { try VoiceProtocol.mode(.cua, deviceID: String(repeating: "a", count: 129)) }

        #expect(try json(VoiceProtocol.command("  open Safari \n", deviceID: "dev_1", clientRequestID: "qcc-1:a.b"))
                == ["type": "call.command", "text": "open Safari", "device_id": "dev_1", "client_request_id": "qcc-1:a.b"])
        #expect(try json(VoiceProtocol.command(String(repeating: "界", count: 1_365))).count == 2)
        #expect(throws: CommaError.self) { try VoiceProtocol.command(String(repeating: "界", count: 1_366)) }
        #expect(throws: CommaError.self) { try VoiceProtocol.command(" \n ") }
        // 4,096 bytes of text, but escaped control characters make a frame over the server's 16 KiB.
        #expect(throws: CommaError.self) { try VoiceProtocol.command(String(repeating: "\u{1}", count: 4_096)) }
        // The server drops a command with a request id it does not accept; it is refused before it is sent.
        #expect(throws: CommaError.self) { try VoiceProtocol.command("go", clientRequestID: "has space") }
        #expect(throws: CommaError.self) { try VoiceProtocol.command("go", clientRequestID: String(repeating: "a", count: 65)) }
    }

    @Test func decodesCallModeAndTheCommandADelegationCameFrom() {
        #expect(VoiceProtocol.decode(#"{"type":"call.mode","mode":"cua","device_id":"dev_1"}"#) == .callMode(.cua, deviceID: "dev_1"))
        #expect(VoiceProtocol.decode(#"{"type":"call.mode","mode":"voice","device_id":"dev_1"}"#) == .callMode(.voice, deviceID: nil))
        #expect(VoiceProtocol.decode(#"{"type":"call.mode","mode":"cua","device_id":"bad id"}"#) == .callMode(.cua, deviceID: nil))
        #expect(VoiceProtocol.decode(#"{"type":"call.mode","mode":"video"}"#) == nil)

        let taken = #"{"type":"delegation.updated","delegation_id":"d1","status":"started","client_request_id":"qcc-7"}"#
        #expect(VoiceProtocol.decode(taken) == .delegationUpdated(VoiceDelegation(id: "d1", status: .started, clientRequestID: "qcc-7")))
        let bogus = #"{"type":"delegation.updated","delegation_id":"d1","status":"started","client_request_id":"not valid"}"#
        #expect(VoiceProtocol.decode(bogus) == .delegationUpdated(VoiceDelegation(id: "d1", status: .started)))
        #expect(VoiceMessage.callMode(.cua, deviceID: "dev_1").description == "callMode(cua)")
    }

    @Test func omitsLocalDeviceIdAndIgnoresCallFileFrames() throws {
        let start = try #require(JSONSerialization.jsonObject(with: Data(try VoiceProtocol.start(version: "1.0.2").utf8)) as? [String: Any])
        #expect(start["local_device_id"] == nil)
        let resume = try #require(JSONSerialization.jsonObject(with: Data(try VoiceProtocol.resume(token: "tok", version: "1.0.2").utf8)) as? [String: Any])
        #expect(resume["local_device_id"] == nil)
        #expect(VoiceProtocol.decode(#"{"type":"call.file","id":"vf_1","device_id":"dev_mac","path":"/Users/lin/Desktop/Zip archive.zip","label":"Archive"}"#) == nil)
    }
}
