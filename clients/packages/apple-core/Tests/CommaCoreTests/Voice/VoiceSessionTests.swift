import Foundation
import Testing
@testable import CommaCore

@Suite("Voice call session")
struct VoiceSessionTests {
    private func call(_ transport: FakeVoiceTransport = FakeVoiceTransport(), speaker: FakeSpeaker = FakeSpeaker(),
                      credentials: FakeVoiceCredentials = FakeVoiceCredentials(),
                      scheduler: ManualVoiceScheduler = ManualVoiceScheduler()) throws -> VoiceSession {
        try VoiceSession(credentials: credentials, transport: transport, sink: speaker, version: "1.0", scheduler: scheduler)
    }

    /// Starts a call and returns its open socket.
    private func open(_ session: VoiceSession, _ transport: FakeVoiceTransport, index: Int = 0) async throws -> FakeVoiceSocket {
        session.start()
        let socket = await transport.socket(index)
        socket.open()
        drain(session)
        #expect(!socket.texts.isEmpty)
        return socket
    }

    @Test func readinessFailureRetainsNetworkCodeForDeviceDiagnostics() async throws {
        let transport = FakeVoiceTransport(readiness: [VoiceFailure(.interrupted, networkCode: -1009)])
        let session = try call(transport)
        let (diagnostics, continuation) = AsyncStream<String>.makeStream()
        session.onDiagnostic = { continuation.yield($0) }
        let states = VoiceStates(session)
        session.start()
        let state = await states.next { $0.phase == .failed }
        #expect(state?.result == .interrupted)
        var iterator = diagnostics.makeAsyncIterator()
        #expect(await iterator.next() == "prepare_failed stage=readiness result=interrupted network=-1009")
        #expect(transport.sockets.isEmpty)
        session.close()
        continuation.finish()
    }

    @Test func startFrameComesFirstThenPacedAudioAndSilenceWhileMuted() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await open(session, transport)
        #expect(textTypes(socket) == ["session.start"])
        #expect(session.snapshot().state.phase == .calling)
        #expect(socket.audio.isEmpty)

        var voice = Data(count: VoiceProtocol.frameBytes)
        voice[0] = 7
        session.offerAudio(voice)
        session.offerAudio(Data(count: 10)) // Not a 20 ms frame.
        clock.advance(frames: 2)
        #expect(socket.audio == [voice, Data(count: VoiceProtocol.frameBytes)])

        session.setMuted(true)
        session.offerAudio(voice)
        clock.advance(frames: 3)
        #expect(socket.audio.count == 5)
        #expect(socket.audio.dropFirst(2).allSatisfy { $0 == Data(count: VoiceProtocol.frameBytes) })

        session.setMuted(false)
        session.offerAudio(voice)
        clock.advance(frames: 1)
        #expect(socket.audio.last == voice)
        #expect(session.snapshot().stats.sentFrames == 6)
    }

    @Test func connectsOnlyOnceTheServerStartedAndItsAudioArrived() async throws {
        let transport = FakeVoiceTransport(), speaker = FakeSpeaker()
        let session = try call(transport, speaker: speaker)
        let socket = try await open(session, transport)
        socket.server(startedJSON)
        #expect(session.snapshot().state.startedByServer)
        #expect(session.snapshot().state.phase == .calling)
        socket.emit(.binary(Data(count: 480)))
        #expect(session.snapshot().state.phase == .connected)
        #expect(speaker.played == [Data(count: 480)])
        #expect(session.snapshot().state.maxDurationSeconds == 1800)
    }

    @Test func marksAreAcknowledgedOnlyOncePlayedAndClearAcknowledgesTheRest() async throws {
        let transport = FakeVoiceTransport(), speaker = FakeSpeaker()
        let session = try call(transport, speaker: speaker)
        let socket = try await open(session, transport)
        socket.emit(.binary(Data(count: 960)))
        socket.server(#"{"type":"output.mark","name":"a"}"#)
        drain(session)
        #expect(speaker.markCount == 1)
        #expect(!textTypes(socket).contains("output.played"))
        speaker.playOut()
        drain(session)
        #expect(socket.texts.contains(#"{"name":"a","type":"output.played"}"#))

        socket.server(#"{"type":"output.mark","name":"b"}"#)
        socket.server(#"{"type":"output.mark","name":"c"}"#)
        socket.server(#"{"type":"output.clear"}"#)
        drain(session)
        #expect(textTypes(socket).filter { $0 == "output.played" }.count == 3)
        #expect(speaker.clearCount >= 1)
        // A late playback callback for a cleared mark sends nothing more.
        speaker.playOut()
        drain(session)
        #expect(textTypes(socket).filter { $0 == "output.played" }.count == 3)
    }

    @Test func anExpiredKeyIsReplacedOnceThenTheCallFails() async throws {
        let transport = FakeVoiceTransport(), credentials = FakeVoiceCredentials()
        let session = try call(transport, credentials: credentials)
        let states = VoiceStates(session)
        _ = try await open(session, transport)
        transport.sockets[0].emit(.failed(status: 401))
        let retry = await transport.socket(1)
        drain(session)
        #expect(credentials.counts == (endpoint: 2, invalidate: 1))
        #expect(transport.sockets[0].cancelled)
        #expect(session.snapshot().state.phase == .calling)

        retry.emit(.closed(code: nil, reason: "revoked"))
        let failed = await states.next { $0.phase == .failed }
        #expect(failed?.result == .credentialsExpired)
        #expect(credentials.counts == (endpoint: 2, invalidate: 2))
        #expect(transport.sockets.count == 2)
    }

    /// A key revoked once the call is under way ends the call; it is not redialed with a fresh key.
    @Test func aKeyRevokedDuringTheCallEndsItWithoutRedialing() async throws {
        let transport = FakeVoiceTransport(), credentials = FakeVoiceCredentials()
        let session = try call(transport, credentials: credentials)
        let states = VoiceStates(session)
        let socket = try await open(session, transport)
        socket.server(startedJSON)
        _ = await states.next { $0.startedByServer }
        socket.emit(.closed(code: 4401, reason: "revoked"))
        // A redial would publish a fresh preparing state first.
        let next = await states.next { $0.phase == .failed || $0.phase == .preparing }
        #expect(next?.phase == .failed)
        #expect(next?.result == .credentialsExpired)
        #expect(credentials.counts == (endpoint: 1, invalidate: 1))
        #expect(transport.sockets.count == 1)
    }

    @Test func serverRefusalsAndEndsBecomeTheCallResult() async throws {
        let busyTransport = FakeVoiceTransport(readiness: [VoiceFailure(.busy)])
        let refused = try call(busyTransport)
        let refusals = VoiceStates(refused)
        refused.start()
        let failed = await refusals.next { $0.phase == .failed }
        #expect(failed?.result == .busy)
        #expect(busyTransport.sockets.isEmpty)

        let transport = FakeVoiceTransport()
        let session = try call(transport)
        let socket = try await open(session, transport)
        socket.server(#"{"type":"error","code":4409,"message":"busy"}"#)
        #expect(session.snapshot().state.result == .busy)
        #expect(socket.cancelled)

        let ended = try call(transport)
        let second = try await open(ended, transport, index: 1)
        second.server(#"{"type":"session.ended","reason":"agent_hangup","duration_s":12.5}"#)
        #expect(ended.snapshot().state.phase == .ended)
        #expect(second.closed && !second.cancelled)
    }

    @Test func hangUpAsksTheServerToEndThenClosesWhenItDoesNot() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await open(session, transport)
        clock.advance(frames: 1)
        session.hangUp()
        drain(session)
        #expect(textTypes(socket).last == "session.end")
        #expect(session.snapshot().state.phase == .ending)
        let sent = socket.audio.count

        clock.advance(by: VoiceSession.hangUpGrace - 1)
        #expect(session.snapshot().state.phase == .ending)
        #expect(!socket.cancelled)
        clock.advance(by: 1)
        #expect(session.snapshot().state.phase == .ended)
        #expect(socket.cancelled)
        #expect(socket.audio.count == sent)
    }

    @Test func malformedDownlinkAudioInterruptsTheCall() async throws {
        let transport = FakeVoiceTransport()
        let session = try call(transport)
        let socket = try await open(session, transport)
        socket.emit(.binary(Data(count: 3)))
        #expect(session.snapshot().state.result == .interrupted)
    }

    @Test func uplinkSkipsFramesWhileTheSocketIsBackedUp() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await open(session, transport)
        socket.backlog = VoiceSession.maxQueuedUplinkBytes + 1
        clock.advance(frames: 3)
        #expect(session.snapshot().stats.stalledFrames == 3)
        #expect(socket.audio.isEmpty)

        socket.backlog = 0
        clock.advance(frames: 1)
        #expect(socket.audio.count == 1)
    }

    // MARK: Reconnect

    /// Opens a call and connects it with a resumable `session.started` and the first audio.
    private func connected(_ session: VoiceSession, _ transport: FakeVoiceTransport) async throws -> FakeVoiceSocket {
        let socket = try await open(session, transport)
        socket.server(resumableStartedJSON)
        socket.emit(.binary(Data(count: 960)))
        drain(session)
        #expect(session.snapshot().state.phase == .connected)
        return socket
    }

    @Test func aDroppedConnectionResumesTheSameCall() async throws {
        let transport = FakeVoiceTransport(), speaker = FakeSpeaker(), clock = ManualVoiceScheduler()
        let session = try call(transport, speaker: speaker, scheduler: clock)
        let socket = try await connected(session, transport)
        let clears = speaker.clearCount
        socket.emit(.failed(status: nil, code: -1005))
        drain(session)
        // The call stays connected for its owner while the session reattaches it.
        #expect(session.snapshot().state.phase == .connected)
        #expect(socket.cancelled)
        #expect(speaker.clearCount == clears + 1)
        // Nothing redials before the first backoff.
        clock.advance(by: VoiceSession.resumeBackoff[0] - 1)
        #expect(transport.sockets.count == 1)
        clock.advance(by: 1)
        let second = await transport.socket(1)
        second.open()
        drain(session)
        #expect(textTypes(second) == ["session.resume"])
        #expect(texts(second, type: "session.resume").first?["resume_token"] as? String == "tok-1")
        second.server(resumedJSON)
        drain(session)
        #expect(session.snapshot().state.phase == .connected)
        #expect(session.snapshot().stats.resumes == 1)
        // Uplink audio flows on the new socket.
        clock.advance(frames: 1)
        #expect(second.audio.count == 1)
    }

    @Test func anExpiredResumeEndsTheCall() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let states = VoiceStates(session)
        let socket = try await connected(session, transport)
        socket.emit(.closed(code: nil, reason: ""))
        drain(session)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = await transport.socket(1)
        second.open()
        second.server(#"{"type":"error","code":4404,"message":"voice session expired"}"#)
        let failed = await states.next { $0.phase == .failed }
        #expect(failed?.result == .interrupted)
        #expect(transport.sockets.count == 2)
    }

    @Test func aServerCloseForAStalledConnectionResumesTheCall() async throws {
        for (code, reason) in [(4410, "slow_reader"), (4408, "pong_timeout")] {
            let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
            let session = try call(transport, scheduler: clock)
            let socket = try await connected(session, transport)
            // The server says why before it closes; the call waits for a resume on its side.
            socket.server(#"{"type":"error","code":\#(code),"message":"stalled"}"#)
            drain(session)
            #expect(session.snapshot().state.phase == .connected, "\(code)")
            socket.emit(.closed(code: code, reason: reason))
            drain(session)
            try #require(session.snapshot().state.phase == .connected, "\(code)")
            #expect(socket.cancelled, "\(code)")
            clock.advance(by: VoiceSession.resumeBackoff[0])
            let second = await transport.socket(1)
            second.open()
            drain(session)
            #expect(textTypes(second) == ["session.resume"], "\(code)")
            second.server(resumedJSON)
            drain(session)
            #expect(session.snapshot().stats.resumes == 1, "\(code)")
            session.close()
        }
    }

    @Test func aTimeoutThatEndsTheCallIsNotResumed() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        socket.server(#"{"type":"error","code":4408,"message":"no caller audio for 60 s"}"#)
        socket.emit(.closed(code: 4408, reason: "idle_timeout"))
        drain(session)
        #expect(session.snapshot().state.phase == .failed)
        #expect(session.snapshot().state.result == .interrupted)
        clock.advance(by: VoiceSession.resumeWindow)
        #expect(transport.sockets.count == 1)
    }

    @Test func resumeAttemptsStopWhenTheWindowCloses() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        socket.emit(.closed(code: 1006, reason: ""))
        drain(session)
        var attempts = 0
        while session.snapshot().state.phase == .connected, attempts < 20 {
            clock.advance(by: 500_000_000)
            if transport.sockets.count > attempts + 1 {
                attempts += 1
                transport.sockets[attempts].emit(.failed(status: nil))
                drain(session)
            }
        }
        #expect(session.snapshot().state.phase == .failed)
        #expect(session.snapshot().state.result == .interrupted)
        // After 0.5 s, 1.5 s, then every 3 s: attempts at 0.5, 2, 5, 8, 11 and 14 s fit in the 15 s window.
        #expect(attempts == 6)
    }

    @Test func serverEndsAndUnresumableCallsAreNotRedialed() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let ended = try call(transport, scheduler: clock)
        let socket = try await connected(ended, transport)
        socket.emit(.closed(code: nil, reason: "idle_timeout"))
        #expect(ended.snapshot().state.phase == .failed)

        // Without a resume token (an older server), a drop ends the call as before.
        let old = try call(transport, scheduler: clock)
        let second = try await open(old, transport, index: 1)
        second.server(startedJSON)
        second.emit(.binary(Data(count: 960)))
        second.emit(.failed(status: nil))
        #expect(old.snapshot().state.phase == .failed)
        clock.advance(by: VoiceSession.resumeWindow)
        #expect(transport.sockets.count == 2)
    }

    @Test func hangingUpWhileReconnectingEndsTheCall() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        socket.emit(.failed(status: nil))
        drain(session)
        session.hangUp()
        drain(session)
        #expect(session.snapshot().state.phase == .ended)
        clock.advance(by: VoiceSession.resumeWindow)
        #expect(transport.sockets.count == 1)
    }

    @Test func playbackMetricsAreReportedWhileConnected() async throws {
        let transport = FakeVoiceTransport(), speaker = FakeSpeaker(), clock = ManualVoiceScheduler()
        speaker.metrics = VoicePlaybackMetrics(underruns: 1, bufferMilliseconds: 120)
        let session = try call(transport, speaker: speaker, scheduler: clock)
        let socket = try await connected(session, transport)
        clock.advance(by: VoiceSession.metricsInterval - VoiceProtocol.frameNanoseconds)
        #expect(texts(socket, type: "client.metrics").isEmpty)
        clock.advance(by: VoiceProtocol.frameNanoseconds)
        let sent = try #require(texts(socket, type: "client.metrics").first)
        #expect(sent["underruns"] as? Int == 1)
        #expect(sent["buffer_ms"] as? Int == 120)
        #expect(Set(sent.keys).isSubset(of: ["type", "underruns", "buffer_ms", "jitter_ms", "rtt_ms"]))
        session.hangUp()
        drain(session)
        #expect(textTypes(socket).suffix(2) == ["client.metrics", "session.end"])
    }

    @Test func aPauseInTheAgentsSpeechIsNotReportedAsJitter() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        // 20 ms of audio every 20 ms: no jitter.
        for _ in 0..<5 {
            clock.advance(frames: 1)
            socket.emit(.binary(Data(count: 960)))
            drain(session)
        }
        // Five seconds of silence, then the next sentence.
        clock.advance(by: 5_000_000_000)
        socket.emit(.binary(Data(count: 960)))
        drain(session)
        session.hangUp()
        drain(session)
        let sent = try #require(texts(socket, type: "client.metrics").last)
        #expect(sent["jitter_ms"] as? Int == 0, "\(sent)")
    }

    @Test func refusedBusyOrUnavailableClosesAreNotResumed() async throws {
        for (code, reason) in [(4401, "unauthorized"), (4409, "busy"), (4503, "draining")] {
            let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
            let session = try call(transport, scheduler: clock)
            let socket = try await connected(session, transport)
            socket.emit(.closed(code: code, reason: reason))
            drain(session)
            #expect(session.snapshot().state.phase != .connected, "\(code)")
            clock.advance(by: VoiceSession.resumeWindow)
            #expect(transport.sockets.count == 1, "\(code)")
            session.close()
        }
    }

    @Test func aMutedCallerStaysMutedThroughAReconnect() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        session.setMuted(true)
        socket.emit(.failed(status: nil))
        drain(session)
        var voice = Data(count: VoiceProtocol.frameBytes)
        voice[0] = 7
        session.offerAudio(voice)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = await transport.socket(1)
        second.open()
        drain(session)
        second.server(resumedJSON)
        drain(session)
        #expect(session.snapshot().stats.resumes == 1)
        session.offerAudio(voice)
        clock.advance(frames: 3)
        #expect(!second.audio.isEmpty)
        #expect(second.audio.allSatisfy { $0 == Data(count: VoiceProtocol.frameBytes) })
    }

    @Test func aResumeThatCannotBeEncodedNeverStartsASecondCall() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let states = VoiceStates(session)
        let socket = try await open(session, transport)
        // A token longer than the protocol allows.
        let token = String(repeating: "t", count: 2_000)
        socket.server(#"{"type":"session.started","call_id":"call-1","audio_format":"pcm16_24k","max_duration_s":1800,"resume_token":"\#(token)"}"#)
        socket.emit(.binary(Data(count: 960)))
        drain(session)
        socket.emit(.failed(status: nil))
        drain(session)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = await transport.socket(1)
        second.open()
        let failed = await states.next { $0.phase == .failed }
        #expect(failed?.result == .interrupted)
        #expect(second.texts.isEmpty)
    }
}
