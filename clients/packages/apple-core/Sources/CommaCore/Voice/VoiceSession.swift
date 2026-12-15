import Foundation

/// Ordered, nonblocking playback of the agent's audio. Calls come from the session's queue, one at a time.
public protocol VoicePlaybackSink: AnyObject, Sendable {
    /// 24 kHz mono PCM16 little-endian. Throws when playback cannot take it.
    func play(_ pcm: Data) throws
    /// Calls `onPlayed`, from any thread, once all audio queued before this mark has been heard.
    /// Marks discarded by `clear()` may never be called back.
    func mark(_ onPlayed: @escaping @Sendable () -> Void) throws
    /// Discards queued audio now.
    func clear()
    /// Counters for `client.metrics`; nil when the sink keeps none.
    var playbackMetrics: VoicePlaybackMetrics? { get }
}

public extension VoicePlaybackSink {
    var playbackMetrics: VoicePlaybackMetrics? { nil }
}

/// When the session's timers fire: the uplink pacer and the hang-up grace. Tests drive a manual one.
public protocol VoiceScheduler: Sendable {
    /// Monotonic nanoseconds.
    var now: UInt64 { get }
    /// Runs `work` on `queue` once `now` reaches `deadline`.
    func schedule(at deadline: UInt64, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void)
}

public struct DispatchVoiceScheduler: VoiceScheduler {
    public init() {}
    public var now: UInt64 { DispatchTime.now().uptimeNanoseconds }
    public func schedule(at deadline: UInt64, on queue: DispatchQueue, _ work: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: DispatchTime(uptimeNanoseconds: deadline), execute: work)
    }
}

/// Counters for local diagnostics; they hold no audio, text or identifiers.
public struct VoiceSessionStats: Sendable, Equatable {
    public var sentFrames = 0
    /// Frames skipped while the socket was backed up.
    public var stalledFrames = 0
    /// Microphone frames dropped because the uplink queue was full.
    public var droppedMicrophoneFrames = 0
    public var receivedMarks = 0
    public var acknowledgedMarks = 0
    /// Times the connection dropped during the call and was reattached.
    public var resumes = 0
}

/// Owns one call's protocol: credentials, readiness, the socket, uplink pacing and playback receipts.
/// It has no microphone, speaker or UI. Only the hang-up request crosses the session queue under a lock.
public final class VoiceSession: @unchecked Sendable {
    /// The uplink queue holds 100 ms; the microphone may not run further ahead of the pacer.
    static let uplinkFrames = 5
    /// While the socket holds more than this, frames are skipped rather than queued: the server tolerates
    /// a stall but limits the catch-up burst.
    static let maxQueuedUplinkBytes = 48_000
    static let hangUpGrace: UInt64 = 2_000_000_000
    /// How long after a drop the server keeps the call for `session.resume`.
    static let resumeWindow: UInt64 = 15_000_000_000
    /// Waits before each resume attempt; the last repeats until the window closes.
    static let resumeBackoff: [UInt64] = [500_000_000, 1_500_000_000, 3_000_000_000]
    static let metricsInterval: UInt64 = 10_000_000_000
    /// Downlink audio this much later than the audio before it lasts is a new stretch of speech, in nanoseconds.
    static let talkSpurtGap: Double = 250_000_000

    public let queue: DispatchQueue
    /// Called on `queue` after every state change.
    public var onState: (@Sendable (VoiceCallState) -> Void)?
    /// Why a call ended or failed, as a fixed phrase with numbers only (codes, statuses, a known end reason):
    /// never text, identifiers, URLs or credentials. Called on `queue`, for local diagnostics.
    public var onDiagnostic: (@Sendable (String) -> Void)?
    /// Ephemeral transcript events, called on `queue`; never stored or logged.
    public var onTranscript: (@Sendable (_ role: String, _ text: String, _ final: Bool) -> Void)?
    /// What the Router is doing during the call (`call.state`), called on `queue`.
    public var onCallState: (@Sendable (VoiceActivityState) -> Void)?
    /// Delegated work updates (`delegation.updated`), called on `queue`.
    public var onDelegation: (@Sendable (VoiceDelegation) -> Void)?
    /// The mode the server holds (`call.mode`), called on `queue`.
    public var onCallMode: (@Sendable (VoiceCallMode, String?) -> Void)?
    /// Fired on `queue` when a dropped call reattaches (`session.started` with `resumed: true`) before replay frames.
    public var onResumed: (@Sendable () -> Void)?

    private let credentials: any VoiceCredentialSource
    private let transport: any VoiceTransport
    private let sink: any VoicePlaybackSink
    private let scheduler: any VoiceScheduler
    private let startMessage: String
    private let version: String
    private var current = VoiceCallState()
    // The owner can stop audio as soon as hangUp returns, before the queue processes the request.
    private let endingLock = NSLock()
    private var endingRequested = false
    private var ending: Bool { current.phase == .ending || endingLock.withLock { endingRequested } }
    private var socket: (any VoiceSocket)?
    private var preparing: Task<Void, Never>?
    private var opened = false
    private var muted = false
    private var retried = false
    private var disposed = false
    private var uplink: [Data] = []
    private var marks: [(id: Int, name: String)] = []
    private var nextMark = 0
    private var counters = VoiceSessionStats()
    private let silence = Data(count: VoiceProtocol.frameBytes)
    /// Where the call's socket connects; a resume reuses it without a new readiness check (the call itself makes the
    /// Group busy).
    private var endpoint: VoiceEndpoint?
    private var resumeToken: String?
    private var callID: String?
    /// Keep each frame until Salix ends its delegation. A successful send alone does not confirm receipt.
    private var pendingCancelled: [String: String] = [:]
    private var cancellationOrder: [String] = []
    /// The open socket is a resume: its first frame is `session.resume`.
    private var resuming = false
    /// When the current reconnect gives up, and which reconnect a timer belongs to.
    private var resumeDeadline: UInt64?
    private var resumeAttempt = 0
    private var resumeCycle = 0
    /// Downlink interarrival jitter (RFC 3550 style), in nanoseconds.
    private var jitter: Double = 0
    private var lastArrival: (time: UInt64, frames: Int)?
    /// Whether `jitter` holds a measurement, for `client.metrics`.
    private var jitterMeasured = false
    /// The `call.mode` asked for last. Said again whenever the server answers (`session.started`, a resume included) and,
    /// a bounded number of times, when the server reports another mode, so a frame lost with a dropped connection or a
    /// stale mode replayed on resume never stays in force.
    private var desiredMode: (mode: VoiceCallMode, deviceID: String?, frame: String)?
    private var modeCorrections = 0
    static let maxModeCorrections = 2

    public init(credentials: any VoiceCredentialSource, transport: any VoiceTransport = URLSessionVoiceTransport(),
                sink: any VoicePlaybackSink, version: String, displayName: String? = nil,
                queue: DispatchQueue = DispatchQueue(label: "surf.comma.voice.session", qos: .userInitiated),
                scheduler: any VoiceScheduler = DispatchVoiceScheduler()) throws {
        self.credentials = credentials; self.transport = transport; self.sink = sink; self.queue = queue
        self.scheduler = scheduler
        startMessage = try VoiceProtocol.start(version: version, displayName: displayName)
        self.version = version
    }

    /// For tests and diagnostics; never call from `queue`.
    public func snapshot() -> (state: VoiceCallState, stats: VoiceSessionStats) { queue.sync { (current, counters) } }

    /// Microphone permission must already be granted. A start during a call is ignored.
    public func start() {
        queue.async { [self] in
            guard !disposed else { return }
            let next = VoiceCallReducer.reduce(current, .begin(current.generation + 1))
            guard next != current else { return }
            cleanup()
            retried = false; muted = false
            counters = VoiceSessionStats()
            endpoint = nil; resumeToken = nil; resumeDeadline = nil; jitter = 0; lastArrival = nil; jitterMeasured = false
            desiredMode = nil; modeCorrections = 0
            publish(next)
            prepare(next.generation, invalidate: false)
        }
    }

    /// One 20 ms frame from the microphone. Dropped while muted, before the socket opens, or when the queue is full.
    public func offerAudio(_ pcm: Data) {
        queue.async { [self] in
            guard pcm.count == VoiceProtocol.frameBytes, !muted, opened, !resuming,
                  current.phase == .calling || current.phase == .connected else { return }
            guard uplink.count < Self.uplinkFrames else { counters.droppedMicrophoneFrames += 1; return }
            uplink.append(pcm)
        }
    }

    /// Muted calls send paced silence: the server ends a call that sends no audio.
    public func setMuted(_ value: Bool) {
        queue.async { [self] in
            muted = value
            if value { uplink.removeAll() }
        }
    }

    public func hangUp() {
        endingLock.withLock { endingRequested = true }
        queue.async { [self] in
            guard current.phase != .ending else { return }
            let generation = current.generation
            transition(.hangUp(generation))
            guard current.phase == .ending else { return }
            preparing?.cancel(); preparing = nil
            uplink.removeAll()
            guard opened, let socket else { finish(generation, .ended); return }
            if current.startedByServer { sendMetrics(socket) }
            guard socket.send(text: VoiceProtocol.end) else { finish(generation, .ended); return }
            scheduler.schedule(at: scheduler.now + Self.hangUpGrace, on: queue) { [self] in
                if isCurrent(generation, socket), current.phase == .ending { finish(generation, .ended, forceClose: true) }
            }
        }
    }

    /// Asks for `mode` for the rest of the call: sent now when the server can take it, and again each time it answers
    /// or reports a different mode (see `desiredMode`). Commands are never sent again.
    public func setMode(_ mode: VoiceCallMode, deviceID: String? = nil) {
        guard let frame = try? VoiceProtocol.mode(mode, deviceID: deviceID) else { return }
        queue.async { [self] in
            desiredMode = (mode, deviceID, frame)
            modeCorrections = 0
            sayDesiredMode()
        }
    }

    /// Sends typed words for the Router to act on (`call.command`). `sent` is called on `queue`: false when the call
    /// cannot take them now (not answered yet, reconnecting, ending) or they are not a valid command. Never queued.
    public func command(_ text: String, deviceID: String? = nil, clientRequestID: String,
                        sent: @escaping @Sendable (Bool) -> Void) {
        queue.async { [self] in
            guard current.routerCall == true,
                  let frame = try? VoiceProtocol.command(text, deviceID: deviceID, clientRequestID: clientRequestID),
                  let socket = controlSocket else { sent(false); return }
            sent(socket.send(text: frame))
        }
    }

    public func taskCancelled(delegationID: String, taskID: String) {
        let id = delegationID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let frame = try? VoiceProtocol.taskCancelled(delegationID: id, taskID: taskID) else { return }
        queue.async { [self] in
            guard answered else { return }
            if pendingCancelled.updateValue(frame, forKey: id) != nil { cancellationOrder.removeAll { $0 == id } }
            cancellationOrder.append(id)
            if cancellationOrder.count > 32 {
                pendingCancelled.removeValue(forKey: cancellationOrder.removeFirst())
            }
            _ = controlSocket?.send(text: frame)
        }
    }

    private var answered: Bool {
        current.startedByServer && (current.phase == .calling || current.phase == .connected)
    }

    /// The socket while the server has answered on it and the call is not reconnecting or ending.
    private var controlSocket: (any VoiceSocket)? {
        guard opened, !resuming, answered else { return nil }
        return socket
    }

    private func sayDesiredMode() {
        guard let frame = desiredMode?.frame, let socket = controlSocket else { return }
        _ = socket.send(text: frame)
    }

    /// The server's mode differs from the one asked for: say it again, at most `maxModeCorrections` times per request.
    private func reconcileMode(_ mode: VoiceCallMode, _ deviceID: String?) {
        guard let desired = desiredMode, mode != desired.mode || (mode == .cua && deviceID != desired.deviceID),
              modeCorrections < Self.maxModeCorrections else { return }
        modeCorrections += 1
        sayDesiredMode()
    }

    public func dismissFailure() { queue.async { [self] in transition(.dismissFailure(current.generation)) } }

    /// Immediate teardown when the owner goes away; use `hangUp()` for a normal end.
    public func close() {
        queue.async { [self] in
            transition(.finished(current.generation, .ended))
            disposed = true
            cleanup()
        }
    }

    // MARK: Connection

    private func prepare(_ generation: Int, invalidate: Bool) {
        let credentials = self.credentials, transport = self.transport
        preparing = Task { [weak self] in
            var stage = "credentials"
            do {
                if invalidate { await credentials.invalidate() }
                let endpoint = try await credentials.endpoint()
                stage = "readiness"
                try await transport.readiness(endpoint)
                try Task.checkCancellation()
                guard let session = self else { return }
                session.queue.async { session.connect(generation, endpoint) }
            } catch is CancellationError {
            } catch {
                let failure = error as? VoiceFailure
                let result = failure?.result ?? .interrupted
                let code = failure?.networkCode ?? (error as? URLError)?.code.rawValue
                let diagnostic = "prepare_failed stage=\(stage) result=\(result.rawValue) network=\(code.map(String.init) ?? "none")"
                self?.queue.async { [weak self] in
                    guard let self, self.isCurrent(generation) else { return }
                    self.failed(generation, result, diagnostic)
                }
            }
        }
    }

    private func connect(_ generation: Int, _ endpoint: VoiceEndpoint) {
        guard isCurrent(generation), current.phase == .preparing else { return }
        preparing = nil
        self.endpoint = endpoint
        transition(.ready(generation))
        open(generation, endpoint)
    }

    private func open(_ generation: Int, _ endpoint: VoiceEndpoint) {
        // Assigned before any event can arrive: events hop onto this queue behind this block.
        let holder = SocketHolder()
        let socket = transport.connect(endpoint) { [weak self] event in
            self?.queue.async { [weak self] in
                guard let self, let socket = holder.socket else { return }
                self.handle(event, generation, socket)
            }
        }
        holder.socket = socket
        self.socket = socket
    }

    private func handle(_ event: VoiceSocketEvent, _ generation: Int, _ socket: any VoiceSocket) {
        guard isCurrent(generation, socket) else { return }
        switch event {
        case .opened(let subprotocol):
            guard subprotocol == VoiceProtocol.subprotocol else { failed(generation, .interrupted, "subprotocol_rejected"); return }
            // The first frame; no audio can precede it.
            let first: String
            if resuming {
                // A resume that cannot be said must not start a second call on the server.
                guard let token = resumeToken, let message = try? VoiceProtocol.resume(token: token, version: version) else {
                    failed(generation, .interrupted, "resume_encode_failed"); return
                }
                first = message
            } else {
                first = startMessage
            }
            guard socket.send(text: first) else {
                if resuming { lost(generation, "resume_send_failed") } else { failed(generation, .interrupted, "start_send_failed") }
                return
            }
            opened = true
            let now = scheduler.now
            pace(generation, socket, due: now + VoiceProtocol.frameNanoseconds)
            reportMetrics(generation, socket, due: now + Self.metricsInterval)
        case .binary(let data):
            guard !ending else { return }
            guard VoiceProtocol.validAudio(data.count) else { failed(generation, .interrupted, "invalid_downlink bytes=\(data.count)"); return }
            guard !data.isEmpty else { return }
            measureArrival(frames: data.count / 2)
            do { try sink.play(data) } catch {
                // Audio can stop between the check and the call into the sink.
                if !ending { failed(generation, .interrupted, "playback_rejected") }
                return
            }
            transition(.audio(generation))
        case .text(let text):
            receive(text, generation, socket)
        case .closed(let code, let reason):
            let cause = "socket_closed code=\(code.map(String.init) ?? "none") reason=\(VoiceProtocol.diagnosticReason(reason))"
            if canResume(code: code, reason: reason) { lost(generation, cause); return }
            failed(generation, VoiceProtocol.closeResult(code: code, reason: reason), cause)
        case .failed(let status, let error, let stage):
            let cause = "\(stage?.rawValue ?? "socket")_failed status=\(status.map(String.init) ?? "none") error=\(error.map(String.init) ?? "none")"
            if status == nil || status == 101 || (resuming && status == 503), canResume(code: nil, reason: "") {
                lost(generation, cause)
                return
            }
            failed(generation, status.map { VoiceProtocol.result(code: $0) } ?? .interrupted, cause)
        }
    }

    private func receive(_ text: String, _ generation: Int, _ socket: any VoiceSocket) {
        switch VoiceProtocol.decode(text) {
        case .started(let info)?:
            guard info.audioFormat == VoiceProtocol.audioFormat else { failed(generation, .interrupted, "audio_format_rejected"); return }
            // Never replay a cancellation or mode to a different call.
            if resuming {
                guard info.resumed, info.callID == callID, let deadline = resumeDeadline, scheduler.now < deadline else {
                    failed(generation, .interrupted, "resume_rejected")
                    return
                }
                resuming = false
                resumeDeadline = nil
                resumeCycle += 1
                counters.resumes += 1
                onDiagnostic?("resumed attempt=\(resumeAttempt)")
                if answered {
                    for frame in cancellationOrder.compactMap({ pendingCancelled[$0] }) {
                        _ = socket.send(text: frame)
                    }
                    onResumed?()
                }
            } else {
                guard !info.resumed, !info.callID.isEmpty, !current.startedByServer else {
                    failed(generation, .interrupted, "unexpected_start")
                    return
                }
                callID = info.callID
            }
            if let token = info.resumeToken { resumeToken = token }
            var next = VoiceCallReducer.reduce(current, .started(generation, maxDurationSeconds: info.maxDurationSeconds))
            next.routerCall = info.routerCall ?? current.routerCall
            publish(next)
            sayDesiredMode()
        case .identity(let routerCall, _)?:
            guard answered, !resuming, let routerCall else { return }
            var next = current
            next.routerCall = routerCall
            publish(next)
        case .mark(let name)?:
            guard !ending else { return }
            guard marks.count < 1024 else { failed(generation, .interrupted, "mark_overflow"); return }
            nextMark += 1
            let id = nextMark
            marks.append((id, name))
            counters.receivedMarks += 1
            do {
                try sink.mark { [weak self] in
                    self?.queue.async { [weak self] in
                        guard let self, self.isCurrent(generation, socket), !self.ending,
                              self.marks.contains(where: { $0.id == id }) else { return }
                        self.acknowledge(socket, through: id)
                    }
                }
            } catch {
                if !ending { failed(generation, .interrupted, "mark_rejected") }
            }
        case .clear?:
            guard !ending else { return }
            sink.clear()
            lastArrival = nil
            acknowledge(socket, through: nil)
        case .transcript(let role, let text, let final)?:
            onTranscript?(role, text, final)
        case .callState(let state)?:
            onCallState?(state)
        case .delegationUpdated(let delegation)?:
            if !delegation.status.isActive, pendingCancelled.removeValue(forKey: delegation.id) != nil {
                cancellationOrder.removeAll { $0 == delegation.id }
            }
            onDelegation?(delegation)
        case .callMode(let mode, let deviceID)?:
            onCallMode?(mode, deviceID)
            reconcileMode(mode, deviceID)
        case .ended(let reason, _)?:
            let result = VoiceProtocol.endedResult(reason)
            onDiagnostic?("session_ended reason=\(VoiceProtocol.diagnosticReason(reason))")
            if result == .ended { finish(generation, .ended) } else { failed(generation, result, "session_ended") }
        case .error(let code, let message)?:
            // A stalled connection's close follows at once; its reason decides whether to resume.
            if VoiceProtocol.mayPrecedeResumableClose(code), canResume(code: nil, reason: "") {
                onDiagnostic?("server_error code=\(code)")
                return
            }
            failed(generation, VoiceProtocol.errorResult(code: code, message: message), "server_error code=\(code)")
        case nil:
            break
        }
    }

    /// Acknowledges marks in order, up to and including `through`, or all of them.
    private func acknowledge(_ socket: any VoiceSocket, through id: Int?) {
        while !marks.isEmpty {
            let mark = marks.removeFirst()
            guard socket.send(text: VoiceProtocol.played(mark.name)) else {
                if canResume(code: nil, reason: "") { lost(current.generation, "played_send_failed") }
                else { failed(current.generation, .interrupted, "played_send_failed") }
                return
            }
            counters.acknowledgedMarks += 1
            if mark.id == id { return }
        }
    }

    /// Absolute deadlines: a relative delay per frame runs slower than the microphone, which then
    /// overflows the queue. After a long stall the schedule restarts instead of bursting to catch up.
    private func pace(_ generation: Int, _ socket: any VoiceSocket, due: UInt64) {
        scheduler.schedule(at: due, on: queue) { [weak self] in
            guard let self, self.isCurrent(generation, socket), self.current.phase != .ending else { return }
            let frame = self.muted || self.uplink.isEmpty ? self.silence : self.uplink.removeFirst()
            if socket.isAudioBackpressured || self.resuming { self.counters.stalledFrames += self.resuming ? 0 : 1 }
            else if socket.send(audio: frame) { self.counters.sentFrames += 1 }
            else {
                if self.canResume(code: nil, reason: "") { self.lost(generation, "uplink_send_failed") }
                else { self.failed(generation, .interrupted, "uplink_send_failed") }
                return
            }
            let step = VoiceProtocol.frameNanoseconds
            var next = due + step
            let now = self.scheduler.now
            if now > next + step * UInt64(Self.uplinkFrames) { next = now + step }
            self.pace(generation, socket, due: next)
        }
    }

    // MARK: Metrics

    /// The jitter of the downlink's arrival against the audio it carries: a steady stream arrives as fast as it plays.
    /// Only within one stretch of speech: a gap longer than the audio plus `talkSpurtGap` is a pause, not jitter.
    private func measureArrival(frames: Int) {
        let now = scheduler.now
        if let last = lastArrival {
            let expected = Double(last.frames) / VoiceProtocol.sampleRate * 1e9
            let elapsed = Double(now &- last.time)
            if elapsed <= expected + Self.talkSpurtGap {
                jitter += (abs(elapsed - expected) - jitter) / 16
                jitterMeasured = true
            }
        }
        lastArrival = (now, frames)
    }

    private func sendMetrics(_ socket: any VoiceSocket) {
        let playback = sink.playbackMetrics
        _ = socket.send(text: VoiceProtocol.metrics(underruns: playback?.underruns ?? 0,
                                                    bufferMilliseconds: playback?.bufferMilliseconds ?? 0,
                                                    jitterMilliseconds: jitterMeasured ? Int((jitter / 1e6).rounded()) : nil))
    }

    /// Every `metricsInterval` while the call is connected on this socket. Bound: one message per call per interval.
    private func reportMetrics(_ generation: Int, _ socket: any VoiceSocket, due: UInt64) {
        scheduler.schedule(at: due, on: queue) { [weak self] in
            guard let self, self.isCurrent(generation, socket), self.current.phase != .ending else { return }
            if self.current.phase == .connected, !self.resuming { self.sendMetrics(socket) }
            self.reportMetrics(generation, socket, due: due + Self.metricsInterval)
        }
    }

    // MARK: Reconnect

    /// The server can resume an answered call even before its first audio arrives.
    private func canResume(code: Int?, reason: String) -> Bool {
        guard answered, resumeToken != nil, endpoint != nil,
              !VoiceProtocol.fatalClose(code), !VoiceProtocol.isEndReason(reason) else { return false }
        if let deadline = resumeDeadline, scheduler.now >= deadline { return false }
        return true
    }

    /// Drops the dead socket and the audio queued for it, then tries `session.resume` with backoff until the window closes.
    private func lost(_ generation: Int, _ cause: String) {
        onDiagnostic?("connection_lost \(cause)")
        if let old = socket { socket = nil; old.cancel() }
        opened = false
        uplink.removeAll()
        marks.removeAll()
        // The server clears its own pacing on resume; stale agent audio would play out of turn.
        sink.clear()
        lastArrival = nil
        if answered, resumeDeadline == nil {
            resumeCycle += 1
            resumeAttempt = 0
            let deadline = scheduler.now + Self.resumeWindow
            resumeDeadline = deadline
            let cycle = resumeCycle
            scheduler.schedule(at: deadline, on: queue) { [weak self] in
                guard let self, self.isCurrent(generation), self.resumeCycle == cycle, self.answered else { return }
                self.failed(generation, .interrupted, "resume_timeout")
            }
        }
        guard answered, let deadline = resumeDeadline else { return }
        let delay = Self.resumeBackoff[min(resumeAttempt, Self.resumeBackoff.count - 1)]
        let due = scheduler.now + delay
        guard due < deadline else { failed(generation, .interrupted, "resume_timeout"); return }
        resumeAttempt += 1
        let cycle = resumeCycle, attempt = resumeAttempt
        scheduler.schedule(at: due, on: queue) { [weak self] in
            guard let self, self.isCurrent(generation), self.resumeCycle == cycle, self.resumeAttempt == attempt,
                  self.answered, self.scheduler.now < deadline, self.socket == nil, let endpoint = self.endpoint else { return }
            self.resuming = true
            self.open(generation, endpoint)
        }
    }

    // MARK: Ending

    private func failed(_ generation: Int, _ result: VoiceCallResult, _ cause: String) {
        onDiagnostic?(cause)
        guard result == .credentialsExpired else { finish(generation, result); return }
        // Only while connecting: a key revoked during a call ends it rather than redialing with a new one.
        let canRetry = !retried && current.phase != .ending && !current.startedByServer
        cleanup()
        if canRetry {
            // One fresh key, once: a key revoked or expired since it was saved.
            retried = true
            let next = generation + 1
            transition(.retryCredentials(next))
            prepare(next, invalidate: true)
        } else {
            let credentials = self.credentials
            preparing = Task { [weak self] in
                await credentials.invalidate()
                self?.queue.async { [weak self] in
                    guard let self, self.isCurrent(generation) else { return }
                    self.finish(generation, result)
                }
            }
        }
    }

    private func finish(_ generation: Int, _ result: VoiceCallResult, forceClose: Bool = false) {
        transition(.finished(generation, result))
        let old = socket
        socket = nil
        cleanup()
        if let old {
            if !forceClose && result == .ended { old.close() } else { old.cancel() }
        }
    }

    private func cleanup() {
        endingLock.withLock { endingRequested = false }
        if let old = socket { socket = nil; old.cancel() }
        opened = false
        resuming = false
        callID = nil
        pendingCancelled.removeAll()
        cancellationOrder.removeAll()
        resumeDeadline = nil
        resumeCycle += 1
        preparing?.cancel(); preparing = nil
        uplink.removeAll()
        marks.removeAll()
        sink.clear()
    }

    private func isCurrent(_ generation: Int, _ socket: (any VoiceSocket)? = nil) -> Bool {
        !disposed && current.generation == generation && current.phase.isLive && (socket == nil || self.socket === socket)
    }

    private func transition(_ signal: VoiceCallSignal) { publish(VoiceCallReducer.reduce(current, signal)) }

    private func publish(_ next: VoiceCallState) {
        guard next != current else { return }
        current = next
        onState?(next)
    }
}

/// Lets the event closure reach the socket that `connect` returns.
private final class SocketHolder: @unchecked Sendable {
    var socket: (any VoiceSocket)?
}
