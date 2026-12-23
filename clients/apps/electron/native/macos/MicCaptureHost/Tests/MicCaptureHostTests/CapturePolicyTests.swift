import CoreAudio
import Testing
@testable import MicCaptureCore

private let builtInMic = AudioDeviceInfo(
    id: 80,
    name: "MacBook Pro Microphone",
    uid: "BuiltInMicrophoneDevice",
    transport: kAudioDeviceTransportTypeBuiltIn,
    inputChannels: 1
)

private let bluetoothMic = AudioDeviceInfo(
    id: 91,
    name: "Hyper Kabuto",
    uid: "AA-BB-CC-DD-EE-FF:input",
    transport: kAudioDeviceTransportTypeBluetooth,
    inputChannels: 1
)

private let bluetoothLEMic = AudioDeviceInfo(
    id: 92,
    name: "BLE Headset",
    uid: "11-22-33-44-55-66:input",
    transport: kAudioDeviceTransportTypeBluetoothLE,
    inputChannels: 1
)

private let usbMic = AudioDeviceInfo(
    id: 95,
    name: "USB Condenser",
    uid: "USB-MIC-001",
    transport: kAudioDeviceTransportTypeUSB,
    inputChannels: 2
)

private let virtualMic = AudioDeviceInfo(
    id: 99,
    name: "BlackHole 2ch",
    uid: "BlackHole2ch_UID",
    transport: kAudioDeviceTransportTypeVirtual,
    inputChannels: 2
)

@Suite("CapturePolicy")
struct CapturePolicyTests {
    @Test("uses direct input queue when Bluetooth headset is default output and input (HFP busy regression)")
    func bluetoothOutputAndInputBypassAVAudioEngine() {
        let backend = chooseCaptureBackend(
            input: bluetoothMic,
            defaultOutputTransport: kAudioDeviceTransportTypeBluetooth,
            requestedVoiceProcessing: true
        )
        #expect(backend == .directInputQueue)
    }

    @Test("uses direct input queue even for built-in mic when Bluetooth is default output")
    func builtInMicWithBluetoothOutputBypassesAVAudioEngine() {
        let backend = chooseCaptureBackend(
            input: builtInMic,
            defaultOutputTransport: kAudioDeviceTransportTypeBluetooth,
            requestedVoiceProcessing: true
        )
        #expect(backend == .directInputQueue)

        let leBackend = chooseCaptureBackend(
            input: builtInMic,
            defaultOutputTransport: kAudioDeviceTransportTypeBluetoothLE,
            requestedVoiceProcessing: true
        )
        #expect(leBackend == .directInputQueue)
    }

    @Test("uses direct input queue when AirPlay, virtual, aggregate, or no output device is active")
    func nonPhysicalOutputBypassesVoiceProcessing() {
        for transport in [
            kAudioDeviceTransportTypeAirPlay,
            kAudioDeviceTransportTypeAggregate,
            kAudioDeviceTransportTypeVirtual,
            kAudioDeviceTransportTypeUnknown,
        ] {
            #expect(
                chooseCaptureBackend(
                    input: builtInMic,
                    defaultOutputTransport: transport,
                    requestedVoiceProcessing: true
                ) == .directInputQueue
            )
        }
        #expect(
            chooseCaptureBackend(
                input: builtInMic,
                defaultOutputTransport: nil,
                requestedVoiceProcessing: true
            ) == .directInputQueue
        )
    }

    @Test("uses direct input queue when input is Bluetooth or virtual even with built-in speakers")
    func bluetoothOrVirtualInputBypassesVoiceProcessing() {
        #expect(
            chooseCaptureBackend(
                input: bluetoothMic,
                defaultOutputTransport: kAudioDeviceTransportTypeBuiltIn,
                requestedVoiceProcessing: true
            ) == .directInputQueue
        )
        #expect(
            chooseCaptureBackend(
                input: bluetoothLEMic,
                defaultOutputTransport: kAudioDeviceTransportTypeBuiltIn,
                requestedVoiceProcessing: true
            ) == .directInputQueue
        )
        #expect(
            chooseCaptureBackend(
                input: virtualMic,
                defaultOutputTransport: kAudioDeviceTransportTypeBuiltIn,
                requestedVoiceProcessing: true
            ) == .directInputQueue
        )
    }

    @Test("keeps voice processing enabled for built-in or USB mic with built-in speakers")
    func speakerOutputWithRealMicUsesVoiceProcessing() {
        #expect(
            chooseCaptureBackend(
                input: builtInMic,
                defaultOutputTransport: kAudioDeviceTransportTypeBuiltIn,
                requestedVoiceProcessing: true
            ) == .voiceProcessing
        )
        #expect(
            chooseCaptureBackend(
                input: usbMic,
                defaultOutputTransport: kAudioDeviceTransportTypeBuiltIn,
                requestedVoiceProcessing: true
            ) == .voiceProcessing
        )
    }

    @Test("honors --no-voice-processing regardless of output device")
    func explicitNoVoiceProcessingFlag() {
        let options = CaptureOptions.parse([
            "MicCaptureHost",
            "--sample-rate", "24000",
            "--device", "BuiltInMicrophoneDevice",
            "--no-voice-processing",
        ])
        #expect(options.targetSampleRate == 24_000)
        #expect(options.requestedDevice == "BuiltInMicrophoneDevice")
        #expect(options.voiceProcessing == false)
        #expect(
            chooseCaptureBackend(
                input: builtInMic,
                defaultOutputTransport: kAudioDeviceTransportTypeBuiltIn,
                requestedVoiceProcessing: options.voiceProcessing
            ) == .directInputQueue
        )
    }

    @Test("skips redundant CurrentDevice override when selected device is already system default")
    func avoidsRedundantCurrentDeviceOverride() {
        #expect(shouldSetCurrentDeviceOnEngine(selected: builtInMic, defaultInputID: 80) == false)
        #expect(shouldSetCurrentDeviceOnEngine(selected: usbMic, defaultInputID: 80) == true)
        #expect(shouldBindInputQueueDevice(requestedUID: "default", selected: bluetoothMic, defaultInputID: 91) == false)
        #expect(shouldBindInputQueueDevice(requestedUID: builtInMic.uid, selected: builtInMic, defaultInputID: 91) == true)
        #expect(shouldBindInputQueueDevice(requestedUID: builtInMic.uid, selected: builtInMic, defaultInputID: 80) == true)
    }

    @Test("selectInputDevice honors explicit UID including virtual devices")
    func selectsRequestedDevice() {
        let devices = [builtInMic, bluetoothMic, virtualMic]
        #expect(selectInputDevice(requestedUID: "default", devices: devices, defaultInputID: 91) == bluetoothMic)
        #expect(selectInputDevice(requestedUID: builtInMic.uid, devices: devices, defaultInputID: 91) == builtInMic)
        #expect(selectInputDevice(requestedUID: virtualMic.uid, devices: devices, defaultInputID: 91) == virtualMic)
        #expect(selectInputDevice(requestedUID: "missing-uid", devices: devices, defaultInputID: 91) == nil)
    }

    @Test("computeAudioQueueBufferBytes computes ~20ms Int16 mono buffers")
    func bufferSizing() {
        #expect(computeAudioQueueBufferBytes(sampleRate: 48_000) == 1920)
        #expect(computeAudioQueueBufferBytes(sampleRate: 16_000) == 640)
        #expect(computeAudioQueueBufferBytes(sampleRate: 8_000) == 512)
    }

    @Test("classifyAudioQueueStopped ignores async startup latency and maps post-running stops")
    func stopClassification() {
        #expect(classifyAudioQueueStopped(observedRunning: false, readyEmitted: false) == .ignore)
        #expect(classifyAudioQueueStopped(observedRunning: true, readyEmitted: false) == .exitFailure(code: 2))
        #expect(classifyAudioQueueStopped(observedRunning: true, readyEmitted: true) == .exitFailure(code: 5))
    }
}
