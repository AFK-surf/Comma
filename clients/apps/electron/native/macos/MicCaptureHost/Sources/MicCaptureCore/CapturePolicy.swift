import CoreAudio
import Foundation

public struct AudioDeviceInfo: Equatable, Sendable {
    public let id: AudioDeviceID
    public let name: String
    public let uid: String
    public let transport: UInt32
    public let inputChannels: UInt32

    public init(
        id: AudioDeviceID,
        name: String,
        uid: String,
        transport: UInt32,
        inputChannels: UInt32
    ) {
        self.id = id
        self.name = name
        self.uid = uid
        self.transport = transport
        self.inputChannels = inputChannels
    }

    public var isVirtualOrAggregate: Bool {
        Self.isVirtualOrAggregateTransport(transport)
    }

    public var isBuiltIn: Bool {
        transport == kAudioDeviceTransportTypeBuiltIn
    }

    public var isBluetooth: Bool {
        Self.isBluetoothTransport(transport)
    }

    public static func isBluetoothTransport(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeBluetooth
            || transport == kAudioDeviceTransportTypeBluetoothLE
    }

    public static func isVirtualOrAggregateTransport(_ transport: UInt32) -> Bool {
        transport == kAudioDeviceTransportTypeAggregate
            || transport == kAudioDeviceTransportTypeVirtual
            || transport == kAudioDeviceTransportTypeUnknown
    }

    public static func outputAvoidsVoiceProcessing(_ transport: UInt32) -> Bool {
        isBluetoothTransport(transport)
            || transport == kAudioDeviceTransportTypeAirPlay
            || isVirtualOrAggregateTransport(transport)
    }
}

public enum CaptureBackend: Equatable, Sendable {
    /// AVAudioEngine with VoiceProcessingIO (hardware echo cancellation for speakers).
    case voiceProcessing
    /// Input-only CoreAudio AudioQueue bound directly to the input device.
    /// Never instantiates AVAudioEngine or CADefaultDeviceAggregate and never
    /// touches the system default output device.
    case directInputQueue
}

public struct CaptureOptions: Equatable, Sendable {
    public let targetSampleRate: Double
    public let requestedDevice: String
    public let voiceProcessing: Bool

    public init(
        targetSampleRate: Double = 48_000,
        requestedDevice: String = "default",
        voiceProcessing: Bool = true
    ) {
        self.targetSampleRate = targetSampleRate
        self.requestedDevice = requestedDevice
        self.voiceProcessing = voiceProcessing
    }

    public static func parse(_ arguments: [String]) -> CaptureOptions {
        var sampleRate: Double = 48_000
        if let index = arguments.firstIndex(of: "--sample-rate"),
           index + 1 < arguments.count,
           let value = Double(arguments[index + 1]),
           value >= 8_000,
           value <= 192_000
        {
            sampleRate = value
        }
        let deviceIndex = arguments.firstIndex(of: "--device")
        let requestedDevice = deviceIndex.flatMap {
            $0 + 1 < arguments.count ? arguments[$0 + 1] : nil
        } ?? "default"
        let voiceProcessing = !arguments.contains("--no-voice-processing")
        return CaptureOptions(
            targetSampleRate: sampleRate,
            requestedDevice: requestedDevice,
            voiceProcessing: voiceProcessing
        )
    }
}

/// Honor the explicit input, including virtual devices. "default" means macOS default input.
public func selectInputDevice(
    requestedUID: String,
    devices: [AudioDeviceInfo],
    defaultInputID: AudioDeviceID?
) -> AudioDeviceInfo? {
    if requestedUID != "default" {
        return devices.first { $0.uid == requestedUID }
    }
    guard let defaultInputID else { return nil }
    return devices.first { $0.id == defaultInputID }
}

/// Choose between AVAudioEngine VPIO and direct input-only AudioQueue.
///
/// On macOS, touching `AVAudioEngine.inputNode` or enabling VoiceProcessingIO creates
/// a system default aggregate device (`CADefaultDeviceAggregate` / `VPAUAggregateAudioDevice`)
/// combining the default output and input. When Bluetooth is the default output or selected
/// input (especially while another app holds HFP), creating/tearing down that aggregate stalls
/// in `SetBluetoothAudioFormatAndWait` (3s each way) and fails VPIO initialization (`-10875`),
/// even when the user explicitly selects the MacBook's built-in microphone.
///
/// Bluetooth headsets/headphones, AirPlay, and virtual/aggregate outputs also have no reliable
/// local speaker-to-mic acoustic echo loop for VPIO to cancel, so bypassing AVAudioEngine
/// avoids the stall, the `-10875` failure, and A2DP-to-HFP degradation.
public func chooseCaptureBackend(
    input: AudioDeviceInfo,
    defaultOutputTransport: UInt32?,
    requestedVoiceProcessing: Bool
) -> CaptureBackend {
    guard requestedVoiceProcessing else { return .directInputQueue }
    if input.isBluetooth || input.isVirtualOrAggregate {
        return .directInputQueue
    }
    guard let outputTransport = defaultOutputTransport else {
        return .directInputQueue
    }
    if AudioDeviceInfo.outputAvoidsVoiceProcessing(outputTransport) {
        return .directInputQueue
    }
    return .voiceProcessing
}

/// Only override `kAudioOutputUnitProperty_CurrentDevice` on AVAudioEngine when the chosen
/// input differs from the system default input. Re-setting the default input forces macOS to
/// tear down and recreate `CADefaultDeviceAggregate` right before VPIO builds its own aggregate.
public func shouldSetCurrentDeviceOnEngine(
    selected: AudioDeviceInfo,
    defaultInputID: AudioDeviceID?
) -> Bool {
    guard let defaultInputID else { return true }
    return selected.id != defaultInputID
}

/// Only bind `kAudioQueueProperty_CurrentDevice` when an explicit device was requested or when
/// the resolved device differs from the system default input.
public func shouldBindInputQueueDevice(
    requestedUID: String,
    selected: AudioDeviceInfo,
    defaultInputID: AudioDeviceID?
) -> Bool {
    if requestedUID != "default" { return true }
    guard let defaultInputID else { return true }
    return selected.id != defaultInputID
}

/// 20 ms Int16 mono buffer size for AudioQueue input.
public func computeAudioQueueBufferBytes(sampleRate: Double, channels: Int = 1) -> UInt32 {
    let clampedRate = max(8_000, min(192_000, sampleRate))
    let frames = max(256, Int((clampedRate / 50.0).rounded()))
    return UInt32(frames * max(1, channels) * MemoryLayout<Int16>.size)
}

public enum QueueStopAction: Equatable, Sendable {
    case ignore
    case exitFailure(code: Int32)
}

/// Decides how a single-shot direct AudioQueue helper reacts to a verified
/// `kAudioQueueProperty_IsRunning == 0` reading. Per Apple's AudioQueue
/// contract, `IsRunning == 0` before the queue has ever started is async
/// startup latency (covered by Main's ready timeout), not a stop.
public func classifyAudioQueueStopped(
    observedRunning: Bool,
    readyEmitted: Bool
) -> QueueStopAction {
    guard observedRunning else { return .ignore }
    return .exitFailure(code: readyEmitted ? 5 : 2)
}
