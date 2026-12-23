// MicCaptureHost — a tiny Main-owned, single-shot helper that streams the chosen
// microphone as raw little-endian Int16 mono PCM on stdout.
// --list-devices emits bounded JSON without requesting microphone permission.
// --device <UID|default> selects exactly that input; it never changes the OS default.
// --no-voice-processing bypasses AVAudioEngine/VPIO and uses input-only AudioQueue directly.
//
// Protocol
//   argv:    --sample-rate <hz>      (default 48000)
//            --device <uid|default>  (default "default")
//            --no-voice-processing   (optional)
//   stdout:  raw Int16 LE mono frames at the requested rate, nothing else
//   stderr:  one JSON line per event: {"event":"starting"|"ready"|"warning"|"error",...}
//   stdin:   EOF (or SIGTERM) means stop; exit 0 after the engine/queue is torn down
//   exit 2:  fatal audio capture failure
//   exit 3:  microphone access denied by macOS
//   exit 4:  voice processing produced ~2s of silence after ready (Main respawns direct)
//   exit 5:  active AudioQueue stopped or failed enqueue after ready (Main may reopen)
//
// Voice processing is enabled on speaker output so the far end of a call coming
// out of speakers is echo-cancelled instead of recorded twice. Whenever voice
// processing is skipped (Bluetooth/AirPlay/virtual/aggregate output,
// Bluetooth/virtual input, or --no-voice-processing) or fails before ready,
// capture uses an input-only CoreAudio AudioQueue directly — never touching
// AVAudioEngine or the system output device. Mid-recording recovery and track
// alignment are owned exclusively by Electron Main across process boundaries.

import AppKit
@preconcurrency import AVFoundation
import AudioToolbox
import CoreAudio
import Darwin
import Foundation
import MicCaptureCore

private let exitAudioFailure: Int32 = 2
private let exitMicrophoneDenied: Int32 = 3
private let exitVoiceProcessingSilent: Int32 = 4
private let exitAudioQueueStopped: Int32 = 5

// MARK: - CoreAudio device queries (never create AVAudioEngine or aggregates)

private func audioProperty<T>(
    _ objectID: AudioObjectID,
    _ selector: AudioObjectPropertySelector,
    _ scope: AudioObjectPropertyScope,
    _ value: inout T
) -> Bool {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: scope,
        mElement: kAudioObjectPropertyElementMain
    )
    var size = UInt32(MemoryLayout<T>.size)
    return withUnsafeMutableBytes(of: &value) { raw in
        guard let base = raw.baseAddress else { return false }
        return AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, base) == noErr
    }
}

private func defaultInputDeviceID() -> AudioDeviceID? {
    var id = AudioDeviceID(kAudioObjectUnknown)
    guard audioProperty(
        AudioObjectID(kAudioObjectSystemObject),
        kAudioHardwarePropertyDefaultInputDevice,
        kAudioObjectPropertyScopeGlobal,
        &id
    ), id != kAudioObjectUnknown else {
        return nil
    }
    return id
}

private func defaultOutputDeviceID() -> AudioDeviceID? {
    var id = AudioDeviceID(kAudioObjectUnknown)
    guard audioProperty(
        AudioObjectID(kAudioObjectSystemObject),
        kAudioHardwarePropertyDefaultOutputDevice,
        kAudioObjectPropertyScopeGlobal,
        &id
    ), id != kAudioObjectUnknown else {
        return nil
    }
    return id
}

private func defaultOutputTransportType() -> UInt32? {
    guard let outputID = defaultOutputDeviceID() else { return nil }
    var transport: UInt32 = 0
    guard audioProperty(
        outputID,
        kAudioDevicePropertyTransportType,
        kAudioObjectPropertyScopeGlobal,
        &transport
    ) else {
        return nil
    }
    return transport
}

private func deviceStringProperty(_ id: AudioDeviceID, _ selector: AudioObjectPropertySelector) -> String {
    var address = AudioObjectPropertyAddress(
        mSelector: selector,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var value: Unmanaged<CFString>?
    var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr,
          let string = value?.takeRetainedValue()
    else {
        return ""
    }
    return string as String
}

private func deviceName(_ id: AudioDeviceID) -> String {
    let name = deviceStringProperty(id, kAudioObjectPropertyName)
    return name.isEmpty ? "Microphone" : name
}

private func deviceUID(_ id: AudioDeviceID) -> String {
    deviceStringProperty(id, kAudioDevicePropertyDeviceUID)
}

private func deviceNominalSampleRate(_ id: AudioDeviceID) -> Double {
    var rate: Float64 = 0
    guard audioProperty(
        id,
        kAudioDevicePropertyNominalSampleRate,
        kAudioObjectPropertyScopeInput,
        &rate
    ) else {
        return 0
    }
    return rate
}

private func inputChannelCount(_ id: AudioDeviceID) -> UInt32 {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioDevicePropertyStreamConfiguration,
        mScope: kAudioDevicePropertyScopeInput,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else {
        return 0
    }
    let raw = UnsafeMutableRawPointer.allocate(
        byteCount: Int(size),
        alignment: MemoryLayout<AudioBufferList>.alignment
    )
    defer { raw.deallocate() }
    guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
    let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
    return list.reduce(0) { $0 + $1.mNumberChannels }
}

private func listInputDevices() -> [AudioDeviceInfo] {
    var address = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )
    var size: UInt32 = 0
    guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr,
          size > 0
    else {
        return []
    }
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &ids) == noErr else {
        return []
    }
    return ids.compactMap { id in
        let channels = inputChannelCount(id)
        guard channels > 0 else { return nil }
        var transport: UInt32 = 0
        _ = audioProperty(id, kAudioDevicePropertyTransportType, kAudioObjectPropertyScopeGlobal, &transport)
        return AudioDeviceInfo(
            id: id,
            name: deviceName(id),
            uid: deviceUID(id),
            transport: transport,
            inputChannels: channels
        )
    }
}

final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private let handle = FileHandle.standardError

    func emit(_ event: String, _ fields: [String: Any] = [:]) {
        var payload: [String: Any] = ["event": event]
        for (key, value) in fields { payload[key] = value }
        guard let data = try? JSONSerialization.data(withJSONObject: payload),
              let line = String(data: data, encoding: .utf8)
        else { return }
        lock.lock()
        defer { lock.unlock() }
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }
}

// MARK: - MicHost (single-shot, crash-only)

final class MicHost: @unchecked Sendable {
    private static let audioQueueBufferCount = 4

    private static let audioQueueInputCallback: AudioQueueInputCallback = {
        userData, queue, buffer, _, _, _ in
        guard let userData else { return }
        let host = Unmanaged<MicHost>.fromOpaque(userData).takeUnretainedValue()
        host.handleQueueBuffer(queue: queue, buffer: buffer)
    }

    private static let audioQueueRunningListener: AudioQueuePropertyListenerProc = {
        userData, _, propertyID in
        guard propertyID == kAudioQueueProperty_IsRunning, let userData else { return }
        let host = Unmanaged<MicHost>.fromOpaque(userData).takeUnretainedValue()
        // Inspect the active queue exclusively on DispatchQueue.main so property
        // queries never race AudioQueueDispose on a background listener thread.
        DispatchQueue.main.async {
            host.handleQueueRunningChangedOnMain()
        }
    }

    private let stateLock = NSLock()
    private let writeQueue = DispatchQueue(label: "comma.mic.write")
    private let stdout = FileHandle.standardOutput
    private let log: EventLog
    private let options: CaptureOptions

    private var engine: AVAudioEngine?
    private var audioQueue: AudioQueueRef?
    private var pendingAudioQueue: AudioQueueRef?
    private var converter: AVAudioConverter?
    private var targetFormat: AVAudioFormat?
    private var sourceSampleRate: Double = 0
    private var voiceProcessingActive = false
    private var silentFrames = 0
    private var triggeredSilenceExit = false
    private var observedQueueRunning = false
    private var readyEmitted = false
    private var isTransitioning = false
    private var stopped = false
    private var writesClosed = false
    private var pendingReadyInfo: (device: String, sourceSampleRate: Double, sourceChannels: Int)?

    init(options: CaptureOptions, log: EventLog) {
        self.options = options
        self.log = log
    }

    func start() {
        let devices = listInputDevices()
        let defaultIn = defaultInputDeviceID()
        guard let device = selectInputDevice(
            requestedUID: options.requestedDevice,
            devices: devices,
            defaultInputID: defaultIn
        ) else {
            failAndExit(exitAudioFailure, message: "selected microphone is unavailable")
        }

        let outputTransport = defaultOutputTransportType()
        let backend = chooseCaptureBackend(
            input: device,
            defaultOutputTransport: outputTransport,
            requestedVoiceProcessing: options.voiceProcessing
        )

        switch backend {
        case .voiceProcessing:
            startVoiceProcessing(device: device, defaultInputID: defaultIn)
        case .directInputQueue:
            startDirectInputQueue(device: device, defaultInputID: defaultIn)
        }
    }

    // MARK: - VoiceProcessingIO path (speakers without Bluetooth/AirPlay/virtual)

    private func startVoiceProcessing(
        device: AudioDeviceInfo,
        defaultInputID: AudioDeviceID?
    ) {
        let canBegin: Bool = stateLock.withLock {
            if stopped { return false }
            isTransitioning = true
            return true
        }
        if !canBegin { return }

        let engine = AVAudioEngine()
        let input = engine.inputNode
        guard let unit = input.audioUnit else {
            stateLock.withLock { isTransitioning = false }
            log.emit("warning", ["message": "voice processing input unit unavailable; falling back to direct input"])
            startDirectInputQueue(device: device, defaultInputID: defaultInputID)
            return
        }

        if shouldSetCurrentDeviceOnEngine(selected: device, defaultInputID: defaultInputID) {
            var deviceID = device.id
            let status = AudioUnitSetProperty(
                unit,
                kAudioOutputUnitProperty_CurrentDevice,
                kAudioUnitScope_Global,
                0,
                &deviceID,
                UInt32(MemoryLayout<AudioDeviceID>.size)
            )
            if status != noErr {
                engine.stop()
                stateLock.withLock { isTransitioning = false }
                log.emit("warning", ["message": "could not bind input device on voice processing unit (\(status)); falling back to direct input"])
                startDirectInputQueue(device: device, defaultInputID: defaultInputID)
                return
            }
        }

        do {
            try input.setVoiceProcessingEnabled(true)
            input.voiceProcessingOtherAudioDuckingConfiguration = .init(
                enableAdvancedDucking: false,
                duckingLevel: .min
            )
        } catch {
            engine.stop()
            stateLock.withLock { isTransitioning = false }
            log.emit("warning", ["message": "voice processing unavailable (\(error.localizedDescription)); falling back to direct input"])
            startDirectInputQueue(device: device, defaultInputID: defaultInputID)
            return
        }

        let sourceFormat = input.outputFormat(forBus: 0)
        // The voice-processing IO unit only produces input while the graph
        // renders, so route the input through a muted mixer to the output.
        engine.connect(input, to: engine.mainMixerNode, format: nil)
        engine.mainMixerNode.outputVolume = 0

        guard sourceFormat.sampleRate > 0, sourceFormat.channelCount > 0 else {
            engine.stop()
            stateLock.withLock { isTransitioning = false }
            log.emit("warning", ["message": "voice processing yielded invalid input format; falling back to direct input"])
            startDirectInputQueue(device: device, defaultInputID: defaultInputID)
            return
        }

        guard let monoSource = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sourceFormat.sampleRate,
            channels: 1,
            interleaved: false
        ), let target = AVAudioFormat(
            commonFormat: .pcmFormatInt16,
            sampleRate: options.targetSampleRate,
            channels: 1,
            interleaved: true
        ), let converter = AVAudioConverter(from: monoSource, to: target) else {
            engine.stop()
            stateLock.withLock { isTransitioning = false }
            log.emit("warning", ["message": "cannot build voice processing converter; falling back to direct input"])
            startDirectInputQueue(device: device, defaultInputID: defaultInputID)
            return
        }

        let installed: Bool = stateLock.withLock {
            if stopped {
                isTransitioning = false
                return false
            }
            self.converter = converter
            self.targetFormat = target
            self.sourceSampleRate = sourceFormat.sampleRate
            self.voiceProcessingActive = true
            self.silentFrames = 0
            return true
        }
        if !installed {
            engine.stop()
            return
        }

        input.installTap(onBus: 0, bufferSize: 2048, format: sourceFormat) { [self] buffer, _ in
            self.handleEngineBuffer(buffer)
        }

        do {
            try engine.start()
        } catch {
            input.removeTap(onBus: 0)
            engine.stop()
            stateLock.withLock {
                self.converter = nil
                self.targetFormat = nil
                self.voiceProcessingActive = false
                self.isTransitioning = false
            }
            log.emit("warning", ["message": "voice processing engine failed (\(error.localizedDescription)); falling back to direct input"])
            startDirectInputQueue(device: device, defaultInputID: defaultInputID)
            return
        }

        let published: Bool = stateLock.withLock {
            isTransitioning = false
            if stopped { return false }
            self.engine = engine
            return true
        }
        if !published {
            input.removeTap(onBus: 0)
            engine.stop()
            return
        }

        emitReadyOnce(
            device: device.name,
            voiceProcessing: true,
            backend: "av_audio_engine",
            sourceSampleRate: sourceFormat.sampleRate,
            sourceChannels: Int(sourceFormat.channelCount)
        )
    }

    // MARK: - Direct input-only AudioQueue path

    private func startDirectInputQueue(
        device: AudioDeviceInfo,
        defaultInputID: AudioDeviceID?
    ) {
        let canBegin: Bool = stateLock.withLock {
            if stopped { return false }
            isTransitioning = true
            observedQueueRunning = false
            return true
        }
        if !canBegin { return }

        log.emit("starting", [
            "backend": "audio_queue",
            "voiceProcessing": false,
        ])

        var format = AudioStreamBasicDescription(
            mSampleRate: options.targetSampleRate,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kLinearPCMFormatFlagIsSignedInteger | kLinearPCMFormatFlagIsPacked,
            mBytesPerPacket: UInt32(MemoryLayout<Int16>.size),
            mFramesPerPacket: 1,
            mBytesPerFrame: UInt32(MemoryLayout<Int16>.size),
            mChannelsPerFrame: 1,
            mBitsPerChannel: 16,
            mReserved: 0
        )

        var createdQueue: AudioQueueRef?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let createStatus = AudioQueueNewInput(
            &format,
            Self.audioQueueInputCallback,
            selfPtr,
            nil,
            nil,
            0,
            &createdQueue
        )
        guard createStatus == noErr, let queue = createdQueue else {
            stateLock.withLock { isTransitioning = false }
            failAndExit(exitAudioFailure, message: "could not create input audio queue: \(createStatus)")
        }

        if shouldBindInputQueueDevice(
            requestedUID: options.requestedDevice,
            selected: device,
            defaultInputID: defaultInputID
        ) {
            guard !device.uid.isEmpty else {
                AudioQueueDispose(queue, true)
                stateLock.withLock { isTransitioning = false }
                failAndExit(exitAudioFailure, message: "selected input device has no UID: \(device.name)")
            }
            var uidCF: CFString = device.uid as CFString
            let bindStatus = withUnsafePointer(to: &uidCF) { ptr in
                AudioQueueSetProperty(
                    queue,
                    kAudioQueueProperty_CurrentDevice,
                    ptr,
                    UInt32(MemoryLayout<CFString>.size)
                )
            }
            if bindStatus != noErr {
                AudioQueueDispose(queue, true)
                stateLock.withLock { isTransitioning = false }
                failAndExit(exitAudioFailure, message: "could not select input device \(device.name): \(bindStatus)")
            }
        }

        let bufferBytes = computeAudioQueueBufferBytes(sampleRate: options.targetSampleRate)
        for _ in 0..<Self.audioQueueBufferCount {
            var buffer: AudioQueueBufferRef?
            var status = AudioQueueAllocateBuffer(queue, bufferBytes, &buffer)
            if status == noErr, let buffer {
                status = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
            }
            if status != noErr {
                AudioQueueDispose(queue, true)
                stateLock.withLock { isTransitioning = false }
                failAndExit(exitAudioFailure, message: "could not allocate input buffers for \(device.name): \(status)")
            }
        }

        let hwRate = deviceNominalSampleRate(device.id)
        let readyInfo = (
            device: device.name,
            sourceSampleRate: hwRate > 0 ? hwRate : options.targetSampleRate,
            sourceChannels: Int(device.inputChannels)
        )

        let canStart: Bool = stateLock.withLock {
            if stopped {
                isTransitioning = false
                return false
            }
            self.pendingAudioQueue = queue
            self.pendingReadyInfo = readyInfo
            return true
        }
        guard canStart else {
            AudioQueueDispose(queue, true)
            return
        }

        let listenStatus = AudioQueueAddPropertyListener(
            queue,
            kAudioQueueProperty_IsRunning,
            Self.audioQueueRunningListener,
            selfPtr
        )
        if listenStatus != noErr {
            stateLock.withLock {
                if self.pendingAudioQueue == queue { self.pendingAudioQueue = nil }
                self.isTransitioning = false
            }
            AudioQueueDispose(queue, true)
            failAndExit(exitAudioFailure, message: "could not observe input queue state for \(device.name): \(listenStatus)")
        }

        let startStatus = AudioQueueStart(queue, nil)
        if startStatus != noErr {
            stateLock.withLock {
                if self.pendingAudioQueue == queue { self.pendingAudioQueue = nil }
                self.isTransitioning = false
            }
            AudioQueueRemovePropertyListener(queue, kAudioQueueProperty_IsRunning, Self.audioQueueRunningListener, selfPtr)
            AudioQueueStop(queue, true)
            AudioQueueDispose(queue, true)
            failAndExit(exitAudioFailure, message: "input audio queue start failed for \(device.name): \(startStatus)")
        }

        // Check IsRunning while isTransitioning is still true so stopAndExit
        // cannot dispose `queue` concurrently. `ready` is deferred until the
        // first non-empty PCM buffer arrives so a stalled queue never cancels
        // Main's ready timeout.
        var runningNow: UInt32 = 0
        var runningSize = UInt32(MemoryLayout<UInt32>.size)
        let alreadyRunning =
            AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &runningNow, &runningSize) == noErr
            && runningNow != 0

        let published: Bool = stateLock.withLock {
            self.pendingAudioQueue = nil
            if stopped { return false }
            self.audioQueue = queue
            self.voiceProcessingActive = false
            if alreadyRunning {
                self.observedQueueRunning = true
            }
            self.isTransitioning = false
            return true
        }
        if !published {
            AudioQueueRemovePropertyListener(queue, kAudioQueueProperty_IsRunning, Self.audioQueueRunningListener, selfPtr)
            AudioQueueStop(queue, true)
            AudioQueueDispose(queue, true)
            stateLock.withLock { isTransitioning = false }
            return
        }
    }

    private func handleQueueBuffer(queue: AudioQueueRef, buffer: AudioQueueBufferRef) {
        let byteCount = Int(buffer.pointee.mAudioDataByteSize)

        let decision: (
            shouldForward: Bool,
            readyInfo: (device: String, sourceSampleRate: Double, sourceChannels: Int)?
        )? = stateLock.withLock {
            if stopped { return nil }
            guard audioQueue == queue || pendingAudioQueue == queue else { return nil }
            if byteCount > 0 {
                observedQueueRunning = true
            }
            let readyInfo = (byteCount > 0 && !readyEmitted) ? pendingReadyInfo : nil
            return (byteCount > 0, readyInfo)
        }
        guard let decision else { return }

        if let info = decision.readyInfo {
            emitReadyOnce(
                device: info.device,
                voiceProcessing: false,
                backend: "audio_queue",
                sourceSampleRate: info.sourceSampleRate,
                sourceChannels: info.sourceChannels
            )
        }

        if decision.shouldForward {
            let data = Data(bytes: buffer.pointee.mAudioData, count: byteCount)
            enqueueStdoutWrite(data)
        }

        let stillActive: Bool = stateLock.withLock {
            !stopped && (audioQueue == queue || pendingAudioQueue == queue)
        }
        if stillActive {
            let enqueueStatus = AudioQueueEnqueueBuffer(queue, buffer, 0, nil)
            if enqueueStatus != noErr {
                let code: Int32? = stateLock.withLock {
                    guard !stopped, audioQueue == queue || pendingAudioQueue == queue else {
                        return nil
                    }
                    return readyEmitted ? exitAudioQueueStopped : exitAudioFailure
                }
                if let code {
                    DispatchQueue.main.async { [self] in
                        self.failAndExit(code, message: "audio_queue_enqueue_failed: \(enqueueStatus)")
                    }
                }
            }
        }
    }

    private func handleQueueRunningChangedOnMain() {
        let queue: AudioQueueRef? = stateLock.withLock {
            guard !stopped, let active = audioQueue else { return nil }
            isTransitioning = true
            return active
        }
        guard let queue else { return }

        var running: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let ok = AudioQueueGetProperty(queue, kAudioQueueProperty_IsRunning, &running, &size) == noErr

        let action: QueueStopAction = stateLock.withLock {
            isTransitioning = false
            guard !stopped, audioQueue == queue, ok else { return .ignore }
            if running != 0 {
                observedQueueRunning = true
                return .ignore
            }
            return classifyAudioQueueStopped(
                observedRunning: observedQueueRunning,
                readyEmitted: readyEmitted
            )
        }

        if case let .exitFailure(code) = action {
            failAndExit(code, message: "audio_queue_stopped")
        }
    }

    // MARK: - AVAudioEngine buffer processing

    private func handleEngineBuffer(_ buffer: AVAudioPCMBuffer) {
        let snapshot: (AVAudioConverter, AVAudioFormat, Double)? = stateLock.withLock {
            guard !stopped, !triggeredSilenceExit, let converter, let targetFormat else { return nil }
            return (converter, targetFormat, sourceSampleRate)
        }
        guard let (converter, targetFormat, sourceRate) = snapshot else { return }

        guard let monoFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: buffer.format.sampleRate,
            channels: 1,
            interleaved: false
        ), let mono = AVAudioPCMBuffer(pcmFormat: monoFormat, frameCapacity: buffer.frameLength),
        let source = buffer.floatChannelData, let dest = mono.floatChannelData else { return }

        let frames = Int(buffer.frameLength)
        mono.frameLength = buffer.frameLength
        let channels = Int(buffer.format.channelCount)
        if channels <= 2 {
            // Average a stereo mic; a mono mic passes through.
            for i in 0..<frames {
                var sum: Float = 0
                for c in 0..<channels { sum += source[c][i] }
                dest[0][i] = sum / Float(channels)
            }
        } else {
            // Many-channel formats (voice-processing IO) carry speech on channel 0.
            for i in 0..<frames { dest[0][i] = source[0][i] }
        }
        var peak: Float = 0
        for i in 0..<frames { peak = max(peak, abs(dest[0][i])) }
        if trackSilence(peak: peak, frames: frames, sourceRate: sourceRate) {
            return
        }

        let ratio = targetFormat.sampleRate / max(sourceRate, 1)
        let capacity = AVAudioFrameCount(Double(frames) * ratio) + 32
        guard let output = AVAudioPCMBuffer(pcmFormat: targetFormat, frameCapacity: capacity) else { return }
        var consumed = false
        var conversionError: NSError?
        let status = converter.convert(to: output, error: &conversionError) { _, outStatus in
            if consumed {
                outStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            outStatus.pointee = .haveData
            return mono
        }
        if status == .error || conversionError != nil { return }
        let outFrames = Int(output.frameLength)
        guard outFrames > 0, let channel = output.int16ChannelData?[0] else { return }
        let data = Data(bytes: channel, count: outFrames * MemoryLayout<Int16>.size)
        enqueueStdoutWrite(data)
    }

    /// Voice processing sometimes yields pure silence; after ~2 s of it,
    /// exit with code 4 so Main cleanly respawns with `--no-voice-processing`
    /// and aligns tracks across the process boundary.
    private func trackSilence(peak: Float, frames: Int, sourceRate: Double) -> Bool {
        let shouldExit: Bool = stateLock.withLock {
            guard !stopped, voiceProcessingActive, !triggeredSilenceExit else { return false }
            if peak > 0 {
                silentFrames = 0
                return false
            }
            silentFrames += frames
            if Double(silentFrames) >= sourceRate * 2 {
                triggeredSilenceExit = true
                return true
            }
            return false
        }
        guard shouldExit else { return false }
        DispatchQueue.main.async { [self] in
            self.failAndExit(exitVoiceProcessingSilent, message: "voice_processing_silent")
        }
        return true
    }

    // MARK: - Helpers & teardown

    private func emitReadyOnce(
        device: String,
        voiceProcessing: Bool,
        backend: String,
        sourceSampleRate: Double,
        sourceChannels: Int
    ) {
        let shouldEmit: Bool = stateLock.withLock {
            if readyEmitted || stopped { return false }
            readyEmitted = true
            return true
        }
        guard shouldEmit else { return }
        log.emit("ready", [
            "device": device,
            "voiceProcessing": voiceProcessing,
            "backend": backend,
            "sampleRate": options.targetSampleRate,
            "sourceSampleRate": sourceSampleRate,
            "sourceChannels": sourceChannels,
        ])
    }

    private func enqueueStdoutWrite(_ data: Data) {
        writeQueue.async { [self] in
            if self.writesClosed { return }
            try? self.stdout.write(contentsOf: data)
        }
    }

    private func failAndExit(_ code: Int32, message: String) -> Never {
        stopAndExit(code, errorMessage: message)
    }

    func stopAndExit(_ code: Int32, errorMessage: String? = nil) -> Never {
        enum StopAction {
            case alreadyStopping
            case exitImmediately
            case teardown(AVAudioEngine?, AudioQueueRef?)
        }

        let action: StopAction = stateLock.withLock {
            if stopped { return .alreadyStopping }
            stopped = true
            if isTransitioning {
                return .exitImmediately
            }
            let eng = engine
            let q = audioQueue
            engine = nil
            audioQueue = nil
            pendingAudioQueue = nil
            converter = nil
            targetFormat = nil
            voiceProcessingActive = false
            return .teardown(eng, q)
        }

        switch action {
        case .alreadyStopping:
            while true { sleep(1) }
        case .exitImmediately:
            if let errorMessage {
                log.emit("error", ["message": errorMessage])
            }
            _exit(code)
        case let .teardown(eng, q):
            if let eng {
                eng.inputNode.removeTap(onBus: 0)
                eng.stop()
            }
            if let q {
                let selfPtr = Unmanaged.passUnretained(self).toOpaque()
                AudioQueueRemovePropertyListener(q, kAudioQueueProperty_IsRunning, Self.audioQueueRunningListener, selfPtr)
                AudioQueueStop(q, true)
                AudioQueueDispose(q, true)
            }
            // Drain all already-queued PCM writes before emitting the terminal
            // error event and closing the pipes on exit.
            writeQueue.sync {
                writesClosed = true
            }
            if let errorMessage {
                log.emit("error", ["message": errorMessage])
            }
            exit(code)
        }
    }
}

let log = EventLog()
let arguments = CommandLine.arguments
// Main supplies both private file paths. This mode never starts microphone capture.
if arguments.contains("--encode-recording") {
    guard arguments.count == 4, arguments[1] == "--encode-recording" else { exit(exitAudioFailure) }
    do {
        try autoreleasepool {
            try encodeRecording(
                input: URL(fileURLWithPath: arguments[2]),
                output: URL(fileURLWithPath: arguments[3])
            )
        }
        exit(0)
    } catch {
        log.emit("error", ["message": "Recording compression failed: \(error.localizedDescription)"])
        exit(exitAudioFailure)
    }
}
if let index = arguments.firstIndex(of: "--app-icon"), index + 1 < arguments.count {
    guard let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: arguments[index + 1]) else {
        exit(exitAudioFailure)
    }
    let image = NSWorkspace.shared.icon(forFile: url.path)
    guard let bitmap = NSBitmapImageRep(
        bitmapDataPlanes: nil, pixelsWide: 64, pixelsHigh: 64,
        bitsPerSample: 8, samplesPerPixel: 4, hasAlpha: true, isPlanar: false,
        colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0
    ), let context = NSGraphicsContext(bitmapImageRep: bitmap) else { exit(exitAudioFailure) }
    NSGraphicsContext.saveGraphicsState()
    NSGraphicsContext.current = context
    image.draw(in: NSRect(x: 0, y: 0, width: 64, height: 64))
    NSGraphicsContext.restoreGraphicsState()
    guard let data = bitmap.representation(using: .png, properties: [:]) else { exit(exitAudioFailure) }
    try? FileHandle.standardOutput.write(contentsOf: data)
    exit(0)
}
if arguments.contains("--list-devices") {
    let defaultID = defaultInputDeviceID() ?? 0
    let devices = listInputDevices().filter { !$0.uid.isEmpty }.prefix(128).map { device -> [String: Any] in
        ["id": device.uid, "label": device.name, "isDefault": device.id == defaultID]
    }
    if let data = try? JSONSerialization.data(withJSONObject: ["devices": devices]) {
        try? FileHandle.standardOutput.write(contentsOf: data)
        exit(0)
    }
    exit(exitAudioFailure)
}

let options = CaptureOptions.parse(arguments)
let host = MicHost(options: options, log: log)

// Stop on stdin EOF: Main closes our stdin to end the capture.
FileHandle.standardInput.readabilityHandler = { handle in
    if handle.availableData.isEmpty {
        host.stopAndExit(0)
    }
}
signal(SIGTERM, SIG_IGN)
signal(SIGPIPE, SIG_IGN)
let termSource = DispatchSource.makeSignalSource(
    signal: SIGTERM,
    queue: DispatchQueue.global(qos: .userInitiated)
)
termSource.setEventHandler { host.stopAndExit(0) }
termSource.resume()

switch AVCaptureDevice.authorizationStatus(for: .audio) {
case .authorized:
    host.start()
case .notDetermined:
    AVCaptureDevice.requestAccess(for: .audio) { granted in
        DispatchQueue.main.async {
            if granted {
                host.start()
            } else {
                log.emit("error", ["message": "microphone_denied"])
                exit(exitMicrophoneDenied)
            }
        }
    }
default:
    log.emit("error", ["message": "microphone_denied"])
    exit(exitMicrophoneDenied)
}

dispatchMain()
