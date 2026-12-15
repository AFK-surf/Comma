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

    @Test(arguments: [VoiceSocketEvent.binary(Data(count: 960)), .text(#"{"type":"output.mark","name":"late"}"#)])
    func interruptedPlaybackPreservesHangUpGrace(_ event: VoiceSocketEvent) async throws {
        let transport = FakeVoiceTransport(), speaker = FakeSpeaker(), clock = ManualVoiceScheduler()
        let session = try call(transport, speaker: speaker, scheduler: clock)
        let socket = try await connected(session, transport)
        let clears = speaker.clearCount
        // Hold the queue so the first frame runs after the owner stops audio but before the queued hang-up.
        session.queue.sync {
            socket.emit(event)
            socket.server(#"{"type":"output.clear"}"#)
            session.hangUp()
            speaker.stop()
        }
        drain(session)
        #expect(textTypes(socket).last == "session.end")
        #expect(session.snapshot().state.phase == .ending)

        socket.emit(event)
        socket.server(#"{"type":"output.clear"}"#)
        drain(session)
        clock.advance(by: VoiceSession.hangUpGrace - 1)
        #expect(speaker.clearCount == clears)
        #expect(session.snapshot().stats.receivedMarks == 0)
        #expect(!socket.cancelled)
        socket.server(#"{"type":"session.ended","reason":"caller_hangup"}"#)
        #expect(session.snapshot().state.phase == .ended)
        #expect(socket.closed && !socket.cancelled)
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

    @Test func droppedBeforeFirstAudioRetries503And101InOneWindow() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let first = try await open(session, transport)
        first.server(resumableStartedJSON)
        first.emit(.failed(status: 101))
        drain(session)
        for (attempt, delay) in VoiceSession.resumeBackoff.enumerated() {
            clock.advance(by: delay)
            try #require(transport.sockets.count == attempt + 2)
            let next = transport.sockets[attempt + 1]
            if attempt == 0 {
                next.emit(.failed(status: 503))
            } else {
                next.open()
                if attempt == 1 { next.emit(.failed(status: 101)) }
            }
            drain(session)
            #expect(session.snapshot().state.phase == .calling)
        }
        let last = try #require(transport.sockets.last)
        #expect(textTypes(last) == ["session.resume"])
        clock.advance(by: VoiceSession.resumeWindow - VoiceSession.resumeBackoff.reduce(0, +))
        #expect(session.snapshot().state.phase == .failed)
        #expect(last.cancelled)
    }

    @Test func anotherCallCannotReceiveTheOriginalCallsPendingWork() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        session.taskCancelled(delegationID: "d", taskID: "t")
        socket.emit(.failed(status: nil))
        drain(session)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = try #require(transport.sockets.dropFirst().first)
        second.open()
        second.server(resumedJSON.replacingOccurrences(of: "call-1", with: "call-2"))
        #expect(session.snapshot().state.phase == .failed)
        #expect(textTypes(second) == ["session.resume"])
    }

    @Test func resumeReplaysOnlyUnconfirmedStopsBeforeNewCommands() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await open(session, transport)
        socket.server(#"{"type":"session.started","call_id":"call-1","audio_format":"pcm16_24k","max_duration_s":60,"router_call":true,"resume_token":"tok"}"#)
        #expect(session.snapshot().state.routerCall == true)
        for id in ["a", "b", "c"] { session.taskCancelled(delegationID: id, taskID: "t") }
        socket.server(#"{"type":"delegation.updated","delegation_id":"a","status":"done"}"#)
        socket.server(#"{"type":"delegation.updated","delegation_id":"b","status":"failed"}"#)
        socket.server(#"{"type":"delegation.updated","delegation_id":"c","status":"progress"}"#)
        socket.emit(.failed(status: nil))
        session.taskCancelled(delegationID: "d", taskID: "t")
        drain(session)
        #expect(texts(socket, type: "call.task_cancelled").count == 3)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = try #require(transport.sockets.dropFirst().first)
        second.open()
        second.server(resumedJSON)
        second.emit(.binary(Data(count: 960)))
        session.command("go", clientRequestID: "q") { _ in }
        drain(session)
        #expect(session.snapshot().state.phase == .connected)
        #expect(textTypes(second) == ["session.resume", "call.task_cancelled", "call.task_cancelled", "call.command"])
        #expect(texts(second, type: "call.task_cancelled").compactMap { $0["delegation_id"] as? String } == ["c", "d"])
        session.close()
    }

    @Test func cancellationReplayIsBoundedAndEndsWithTheCall() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let first = try await connected(session, transport)
        for i in 0...32 { session.taskCancelled(delegationID: "d\(i)", taskID: "t") }
        first.emit(.failed(status: nil))
        drain(session)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = try #require(transport.sockets.dropFirst().first)
        second.open()
        second.server(resumedJSON)
        drain(session)
        let ids = texts(second, type: "call.task_cancelled").compactMap { $0["delegation_id"] as? String }
        #expect(ids == (1...32).map { "d\($0)" })
        second.server(#"{"type":"session.ended","reason":"agent_hangup"}"#)
        drain(session)

        let fresh = try await open(session, transport, index: 2)
        fresh.server(resumableStartedJSON)
        fresh.emit(.failed(status: nil))
        drain(session)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let fourth = try #require(transport.sockets.dropFirst(3).first)
        fourth.open()
        fourth.server(resumedJSON)
        drain(session)
        #expect(session.snapshot().stats.resumes == 1)
        #expect(textTypes(fourth) == ["session.resume"])
        session.close()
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
        for (code, reason) in [(4400, ""), (4401, "unauthorized"), (4409, "busy"), (4503, "draining")] {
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

    @Test func forwardsCallStateAndDelegationUpdatesOnTheSessionQueue() async throws {
        final class Collector<T: Sendable>: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [T] = []
            func append(_ item: T) { lock.withLock { items.append(item) } }
            var values: [T] { lock.withLock { items } }
        }
        let transport = FakeVoiceTransport()
        let session = try call(transport)
        let receivedStates = Collector<VoiceActivityState>()
        let receivedDelegations = Collector<VoiceDelegation>()
        session.onCallState = { receivedStates.append($0) }
        session.onDelegation = { receivedDelegations.append($0) }

        let socket = try await open(session, transport)
        socket.server(startedJSON)
        socket.emit(.binary(Data(count: 480)))
        socket.server(#"{"type":"call.state","state":"thinking"}"#)
        socket.server(#"{"type":"call.state","state":"working"}"#)
        socket.server(#"{"type":"delegation.updated","delegation_id":"d1","status":"started","summary":"Searching files"}"#)
        socket.server(#"{"type":"delegation.updated","delegation_id":"d1","status":"done","task_id":"t1","task_title":"Send Q4"}"#)
        drain(session)

        #expect(receivedStates.values == [.thinking, .working])
        #expect(receivedDelegations.values == [
            VoiceDelegation(id: "d1", status: .started, summary: "Searching files"),
            VoiceDelegation(id: "d1", status: .done, taskID: "t1", taskTitle: "Send Q4"),
        ])
        session.close()
    }

    @Test func notifiesOnResumedOnlyWhenReattachingAnExistingCall() async throws {
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var n = 0
            func inc() { lock.withLock { n += 1 } }
            var value: Int { lock.withLock { n } }
        }
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let resumes = Counter()
        session.onResumed = { resumes.inc() }

        let socket = try await connected(session, transport)
        #expect(resumes.value == 0)

        socket.emit(.failed(status: nil))
        drain(session)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = await transport.socket(1)
        second.open()
        drain(session)
        second.server(resumedJSON)
        drain(session)
        #expect(resumes.value == 1)
        session.close()
    }

    @Test func modeWaitsForTheServerAndCommandsGoOnlyOnAnAnsweredCall() async throws {
        final class Box: @unchecked Sendable {
            private let lock = NSLock()
            private var items: [String] = []
            func append(_ item: String) { lock.withLock { items.append(item) } }
            var values: [String] { lock.withLock { items } }
        }
        let transport = FakeVoiceTransport()
        let session = try call(transport)
        let results = Box(), modes = Box()
        session.onCallMode = { mode, device in modes.append("\(mode.rawValue):\(device ?? "-")") }
        let socket = try await open(session, transport)
        // Before `session.started`: the mode waits and a command is refused.
        session.setMode(.cua, deviceID: "dev_1")
        session.command("open Safari", deviceID: "dev_1", clientRequestID: "q1") { results.append("q1:\($0)") }
        drain(session)
        #expect(textTypes(socket) == ["session.start"])

        socket.server(startedJSON)
        session.command("wait", clientRequestID: "unknown") { results.append("unknown:\($0)") }
        socket.server(#"{"type":"call.identity","router_call":false}"#)
        #expect(session.snapshot().state.routerCall == false)
        session.command("go", clientRequestID: "voice") { results.append("voice:\($0)") }
        socket.server(#"{"type":"call.identity","router_call":true}"#)
        socket.server(#"{"type":"call.mode","mode":"cua","device_id":"dev_1"}"#)
        session.command("open Safari", deviceID: "dev_1", clientRequestID: "q2") { results.append("q2:\($0)") }
        session.command("go", clientRequestID: "bad id") { results.append("q3:\($0)") }
        drain(session)
        #expect(textTypes(socket) == ["session.start", "call.mode", "call.command"])
        #expect(texts(socket, type: "call.mode").first?["device_id"] as? String == "dev_1")
        #expect(texts(socket, type: "call.command").first?["client_request_id"] as? String == "q2")
        #expect(results.values == ["q1:false", "unknown:false", "voice:false", "q2:true", "q3:false"])
        #expect(modes.values == ["cua:dev_1"])
        session.close()
    }

    @Test func aModeAskedForWhileReconnectingArrivesOnTheResumedSocket() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        socket.emit(.failed(status: nil))
        drain(session)
        session.setMode(.voice)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = await transport.socket(1)
        second.open()
        drain(session)
        #expect(textTypes(second) == ["session.resume"])
        second.server(resumedJSON)
        drain(session)
        #expect(textTypes(second) == ["session.resume", "call.mode"])
        #expect(texts(second, type: "call.mode").first?["mode"] as? String == "voice")
        session.close()
    }

    @Test func aStaleModeReplayedOnResumeIsCorrectedBoundedAndCommandsAreNotResent() async throws {
        let transport = FakeVoiceTransport(), clock = ManualVoiceScheduler()
        let session = try call(transport, scheduler: clock)
        let socket = try await connected(session, transport)
        socket.server(#"{"type":"call.identity","router_call":true}"#)
        session.setMode(.cua, deviceID: "dev_1")
        session.command("open Safari", deviceID: "dev_1", clientRequestID: "q1") { _ in }
        session.setMode(.voice)
        drain(session)
        #expect(textTypes(socket).filter { $0 != "client.metrics" } == ["session.start", "call.mode", "call.command", "call.mode"])

        socket.emit(.failed(status: nil))
        drain(session)
        clock.advance(by: VoiceSession.resumeBackoff[0])
        let second = await transport.socket(1)
        second.open()
        drain(session)
        second.server(resumedJSON)
        drain(session)
        // The mode asked for last is said again as soon as the call reattaches.
        #expect(textTypes(second) == ["session.resume", "call.mode"])
        // The server replays the mode it last held; each disagreement is corrected, a bounded number of times.
        for _ in 0..<4 { second.server(#"{"type":"call.mode","mode":"cua","device_id":"dev_1"}"#) }
        drain(session)
        let modes = texts(second, type: "call.mode")
        #expect(modes.count == 1 + VoiceSession.maxModeCorrections)
        #expect(modes.allSatisfy { $0["mode"] as? String == "voice" && $0["device_id"] == nil })
        #expect(texts(second, type: "call.command").isEmpty)
        // Agreement needs nothing more.
        second.server(#"{"type":"call.mode","mode":"voice"}"#)
        drain(session)
        #expect(texts(second, type: "call.mode").count == modes.count)
        session.close()
    }
}
