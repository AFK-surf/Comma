@preconcurrency import AVFoundation
import CommaCore
import Foundation
import os

/// Where the call is heard.
enum CallOutput: Equatable, Sendable {
    case phone, speaker, headphones, bluetooth, other

    init(_ port: AVAudioSession.Port?) {
        switch port {
        case .builtInReceiver?: self = .phone
        case .builtInSpeaker?: self = .speaker
        case .headphones?, .usbAudio?, .lineOut?: self = .headphones
        case .bluetoothHFP?, .bluetoothA2DP?, .bluetoothLE?: self = .bluetooth
        default: self = .other
        }
    }
}

/// The call's audio session, microphone and speaker: one voice-processing `AVAudioEngine`, so the
/// agent's voice is cancelled from the microphone. The call protocol lives in `VoiceSession`.
///
/// Microphone frames go to `onFrame` as 20 ms of 24 kHz mono PCM16. The agent's audio goes into a
/// `VoiceJitterBuffer` that one source node pulls from continuously: playback starts once enough audio is
/// buffered, never stops between packets, and fades at every edge. A mark completes once the frames before it
/// have been rendered.
final class CallAudio: VoicePlaybackSink, @unchecked Sendable {
    private static let ringbackGap: TimeInterval = 3
    /// About 23 level reports a second.
    private static let levelFrames = 1024

    var onFrame: (@Sendable (Data) -> Void)?
    /// The agent's first audio reached the speaker.
    var onPlaybackStarted: (@Sendable () -> Void)?
    /// Whether the agent's audio is playing now.
    var onSpeaking: (@Sendable (Bool) -> Void)?
    /// How loud the agent's voice is as it plays, 0 (silence) to 1, about 23 times a second while the call runs.
    var onLevel: (@Sendable (Double) -> Void)?
    var onOutput: (@Sendable (CallOutput) -> Void)?
    /// The call cannot continue: another call or Siri took the audio, or the audio system failed.
    /// With a fixed diagnostic phrase naming the cause.
    var onFailure: (@Sendable (String) -> Void)?

    private let engine = AVAudioEngine()
    private let buffer = VoiceJitterBuffer()
    private lazy var player: AVAudioSourceNode = AVAudioSourceNode(format: playbackFormat) { [weak self] silence, _, frames, list in
        self?.render(silence, frames, list) ?? noErr
    }
    private let ringer = AVAudioPlayerNode()
    /// Owner callbacks leave the audio thread through this queue.
    private let events = DispatchQueue(label: "surf.comma.call.playback", qos: .userInitiated)
    private let playbackFormat = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: VoiceProtocol.sampleRate,
                                               channels: 1, interleaved: false)!
    private let uplinkFormat = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: VoiceProtocol.sampleRate,
                                             channels: 1, interleaved: true)!
    private let lock = NSLock()
    private var running = false
    private var reportedPlayback = false
    private var ringing = false
    /// Touched only on the render thread.
    private var levelSum: Float = 0
    private var levelFramesSoFar = 0
    /// The looping ringback buffer; an engine restart drops what the ringer had scheduled, so it is queued again.
    private var tone: AVAudioPCMBuffer?
    /// Touched only from the input tap's thread. Rebuilt whenever the tap's format changes, as it does when a
    /// Bluetooth headset takes the call.
    private var converter: AVAudioConverter?
    private var pending = Data()
    private var observers: [NSObjectProtocol] = []

    /// Playback accounting for local diagnostics; counts only.
    var progress: String {
        let metrics = buffer.metrics
        return "pending_frames=\(buffer.pendingFrames) target_ms=\(metrics.bufferMilliseconds) underruns=\(metrics.underruns) "
            + "engine=\(engine.isRunning)"
    }

    var playbackMetrics: VoicePlaybackMetrics? { buffer.metrics }

    // MARK: Lifetime

    /// Call after microphone permission is granted. Throws if the audio system refuses the call.
    @MainActor func start() throws {
        let session = AVAudioSession.sharedInstance()
        #if os(watchOS)
        try session.setCategory(.playAndRecord, mode: .voiceChat)
        #else
        let bluetooth: AVAudioSession.CategoryOptions = if #available(iOS 26, *) { .allowBluetoothHFP } else { .allowBluetooth }
        try session.setCategory(.playAndRecord, mode: .voiceChat, options: [bluetooth])
        try? session.setPreferredIOBufferDuration(0.02)
        #endif
        try session.setActive(true)
        // The earpiece is the voice-chat default; like Android, start out loud unless a headset is in. Routed before
        // the engine starts: a route change on a running engine stops it, and with it the ringback.
        #if !os(watchOS)
        if session.currentRoute.outputs.first?.portType == .builtInReceiver { try? session.overrideOutputAudioPort(.speaker) }
        #endif
        do {
            try engine.inputNode.setVoiceProcessingEnabled(true)
            engine.attach(player)
            engine.attach(ringer)
            engine.connect(player, to: engine.mainMixerNode, format: playbackFormat)
            let tone = Self.ringbackBuffer()
            self.tone = tone
            engine.connect(ringer, to: engine.mainMixerNode, format: tone?.format ?? playbackFormat)
            try installInputTap()
            // Observed before the engine starts, so a configuration change during startup is not missed.
            observe(session)
            lock.withLock { running = true }
            engine.prepare()
            try engine.start()
            if let tone { startRinging(tone) }
            reportOutput()
        } catch {
            stop()
            throw error
        }
    }

    @MainActor func stop() {
        lock.withLock { running = false; ringing = false }
        buffer.clear()
        observers.forEach(NotificationCenter.default.removeObserver)
        observers.removeAll()
        engine.inputNode.removeTap(onBus: 0)
        ringer.stop()
        engine.stop()
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    // MARK: Output

    var output: CallOutput { CallOutput(AVAudioSession.sharedInstance().currentRoute.outputs.first?.portType) }

    /// A headset or Bluetooth device is connected, so there is more to choose than earpiece or speaker.
    static var hasExternalRoute: Bool {
        let session = AVAudioSession.sharedInstance()
        let external: Set<AVAudioSession.Port> = [.bluetoothHFP, .bluetoothA2DP, .bluetoothLE, .headsetMic, .headphones, .usbAudio, .carAudio]
        return session.currentRoute.outputs.contains { external.contains($0.portType) }
            || (session.availableInputs ?? []).contains { external.contains($0.portType) }
    }

    /// Between the phone's earpiece and its speaker. Headsets and Bluetooth are chosen with the system route picker.
    #if !os(watchOS)
    func setSpeaker(_ on: Bool) -> Bool {
        let ok = (try? AVAudioSession.sharedInstance().overrideOutputAudioPort(on ? .speaker : .none)) != nil
        reportOutput()
        return ok
    }

    #endif

    private func reportOutput() { onOutput?(output) }

    // MARK: Microphone

    /// In the input's current format: a tap whose format no longer matches the hardware stops the engine from starting.
    private func installInputTap() throws {
        let input = engine.inputNode.outputFormat(forBus: 0)
        guard input.sampleRate > 0, input.channelCount > 0 else { throw CommaError.invalidInput("Call input is unavailable.") }
        engine.inputNode.installTap(onBus: 0, bufferSize: 1024, format: input) { [weak self] buffer, _ in
            self?.capture(buffer)
        }
    }

    private func capture(_ buffer: AVAudioPCMBuffer) {
        guard lock.withLock({ running }) else { return }
        if converter?.inputFormat != buffer.format {
            converter = AVAudioConverter(from: buffer.format, to: uplinkFormat)
            converter?.downmix = true
        }
        guard let converter else { return }
        let ratio = uplinkFormat.sampleRate / buffer.format.sampleRate
        let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: uplinkFormat, frameCapacity: capacity) else { return }
        nonisolated(unsafe) var consumed = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, outStatus in
            if consumed { outStatus.pointee = .noDataNow; return nil }
            consumed = true
            outStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, let samples = output.int16ChannelData else { return }
        pending.append(Data(bytes: samples[0], count: Int(output.frameLength) * 2))
        while pending.count >= VoiceProtocol.frameBytes {
            onFrame?(Data(pending.prefix(VoiceProtocol.frameBytes)))
            pending.removeFirst(VoiceProtocol.frameBytes)
        }
    }

    // MARK: Levels

    /// Loudness in decibels, mapped from -50 dB (0) to -10 dB (1).
    static func level(meanSquare: Float) -> Double {
        let decibels = 10 * log10(max(meanSquare, 1e-12))
        return Double(min(max((decibels + 50) / 40, 0), 1))
    }

    // MARK: Render

    /// Runs on the audio device's thread: pulls from the jitter buffer and hands what changed to `events`.
    private func render(_ silence: UnsafeMutablePointer<ObjCBool>, _ frames: AVAudioFrameCount,
                        _ list: UnsafeMutablePointer<AudioBufferList>) -> OSStatus {
        let buffers = UnsafeMutableAudioBufferListPointer(list)
        guard let first = buffers.first, let data = first.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
        let count = Int(frames)
        let rendered = buffer.render(into: data, frames: count)
        for extra in buffers.dropFirst() {
            extra.mData?.copyMemory(from: data, byteCount: Int(extra.mDataByteSize))
        }
        if rendered.meanSquare == 0 && rendered.speaking == nil && rendered.reached.isEmpty && !rendered.firstAudio {
            silence.pointee = true
        }
        levelSum += rendered.meanSquare * Float(count)
        levelFramesSoFar += count
        let level: Double? = levelFramesSoFar >= Self.levelFrames ? Self.level(meanSquare: levelSum / Float(levelFramesSoFar)) : nil
        if level != nil { levelSum = 0; levelFramesSoFar = 0 }
        let reached = rendered.reached, firstAudio = rendered.firstAudio, speaking = rendered.speaking
        guard level != nil || !reached.isEmpty || firstAudio || speaking != nil else { return noErr }
        events.async { [weak self] in
            reached.forEach { $0() }
            guard let self else { return }
            if firstAudio { self.firstPlayback() }
            if let speaking { self.onSpeaking?(speaking) }
            if let level { self.onLevel?(level) }
        }
        return noErr
    }

    private func firstPlayback() {
        let first = lock.withLock { () -> Bool in defer { reportedPlayback = true }; return !reportedPlayback }
        guard first else { return }
        Task { @MainActor [weak self] in self?.stopRinging() }
        onPlaybackStarted?()
    }

    // MARK: VoicePlaybackSink

    func play(_ pcm: Data) throws {
        guard lock.withLock({ running }) else { throw CommaError.invalidInput("Call audio stopped.") }
        try buffer.write(pcm)
    }

    func mark(_ onPlayed: @escaping @Sendable () -> Void) throws {
        guard lock.withLock({ running }) else { throw CommaError.invalidInput("Call audio stopped.") }
        if buffer.mark(onPlayed) { events.async(execute: onPlayed) }
    }

    /// Barge-in: the voice fades out over 10 ms rather than stopping mid-sample.
    func clear() {
        if buffer.clear() { events.async { [weak self] in self?.onSpeaking?(false) } }
    }

    // MARK: Ringback

    /// The ringback tone, then three seconds of silence, as one looping buffer.
    private static func ringbackBuffer() -> AVAudioPCMBuffer? {
        guard let url = Bundle.main.url(forResource: "ringback", withExtension: "wav"),
              let file = try? AVAudioFile(forReading: url) else { return nil }
        let format = file.processingFormat
        let toneFrames = AVAudioFrameCount(file.length)
        let total = toneFrames + AVAudioFrameCount(format.sampleRate * ringbackGap)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: total) else { return nil }
        do { try file.read(into: buffer, frameCount: toneFrames) } catch { return nil }
        let channels = Int(format.channelCount)
        if let data = buffer.floatChannelData {
            for channel in 0..<channels { (data[channel] + Int(toneFrames)).update(repeating: 0, count: Int(total - toneFrames)) }
        }
        buffer.frameLength = total
        return buffer
    }

    private func startRinging(_ tone: AVAudioPCMBuffer) {
        let start = lock.withLock { () -> Bool in
            guard !reportedPlayback, !ringing else { return false }
            ringing = true
            return true
        }
        guard start else { return }
        ringer.scheduleBuffer(tone, at: nil, options: .loops)
        ringer.play()
    }

    /// The tone stops once the agent is heard, never on a timer.
    @MainActor private func stopRinging() {
        let stop = lock.withLock { () -> Bool in defer { ringing = false }; return ringing }
        if stop { ringer.stop() }
    }

    // MARK: System events

    private func observe(_ session: AVAudioSession) {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: AVAudioSession.interruptionNotification, object: session, queue: nil) { [weak self] note in
            guard let raw = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt,
                  AVAudioSession.InterruptionType(rawValue: raw) == .began else { return }
            // A phone call, FaceTime or Siri took the microphone; Comma's call cannot hold on.
            let reason = (note.userInfo?[AVAudioSessionInterruptionReasonKey] as? UInt).map(String.init) ?? "none"
            self?.onFailure?("audio_interruption reason=\(reason)")
        })
        observers.append(center.addObserver(forName: AVAudioSession.mediaServicesWereResetNotification, object: session, queue: nil) { [weak self] _ in
            self?.onFailure?("media_services_reset")
        })
        observers.append(center.addObserver(forName: AVAudioSession.routeChangeNotification, object: session, queue: nil) { [weak self] _ in
            self?.reportOutput()
        })
        observers.append(center.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil) { [weak self] _ in
            Task { @MainActor [weak self] in self?.restartAfterConfigurationChange() }
        })
    }

    private static let log = Logger(subsystem: "surf.comma.ios", category: "voice-call")

    /// A route change can stop the engine; resume it. The jitter buffer keeps its audio and marks, and the source
    /// node pulls from it again once the engine runs.
    @MainActor private func restartAfterConfigurationChange() {
        guard lock.withLock({ running }), !engine.isRunning else { return }
        Self.log.info("Call audio: engine configuration changed; restarting")
        do {
            // The new route may record at another sample rate.
            engine.inputNode.removeTap(onBus: 0)
            try installInputTap()
            try engine.start()
            if lock.withLock({ ringing }), let tone {
                ringer.stop()
                ringer.scheduleBuffer(tone, at: nil, options: .loops)
                ringer.play()
            }
        } catch { onFailure?("engine_restart_failed code=\((error as NSError).code)") }
    }
}
