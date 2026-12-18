import AVFoundation
import Foundation
import Testing

@testable import QuickChatHost

@Test func clipsRespectBothAudioEdges() async throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 62 * 16_000))
    buffer.frameLength = buffer.frameCapacity
    let samples = try #require(buffer.floatChannelData?[0])
    samples.initialize(repeating: 0, count: Int(buffer.frameLength))
    let recording = Recording(format: format)
    recording.write(buffer)

    let encoded = await recording.m4a(from: 1, through: 61)
    let data = try #require(encoded)
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("QuickChat-test-\(UUID()).m4a")
    defer { try? FileManager.default.removeItem(at: url) }
    try data.write(to: url)
    let audio = try AVAudioFile(forReading: url)
    let duration = Double(audio.length) / audio.processingFormat.sampleRate
    // Allow one AAC frame of encoder padding, not an entire microphone buffer.
    #expect(abs(duration - 60) < 0.07)
}

@Test func adjacentClipsKeepEveryPCMFrameExactlyOnce() throws {
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let recording = Recording(format: format)
    var original: [Float] = []
    for block in 0..<3 {
        let buffer = try #require(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 1024))
        buffer.frameLength = 1024
        let samples = try #require(buffer.floatChannelData?[0])
        for index in 0..<1024 {
            let sample = Float(block * 1024 + index) / 4096
            samples[index] = sample
            original.append(sample)
        }
        recording.write(buffer)
    }
    let boundary = 0.0731234567
    let adjacent = recording.audio(from: 0, through: boundary) +
        recording.audio(from: boundary, through: recording.duration)
    let actual = adjacent.flatMap { buffer in
        Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }
    #expect(actual == original)
}

/// Voice processing's input on a Mac's microphone array: discrete channels, the voice on channel 0 alone.
@Test(arguments: [3, 4, 9] as [UInt32])
func voiceOnChannelZeroOfManyDiscreteChannelsIsHeard(channels: UInt32) throws {
    let layout = try #require(AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | channels))
    let natural = AVAudioFormat(standardFormatWithSampleRate: 48_000, channelLayout: layout)
    let format = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
    let buffer = try #require(AVAudioPCMBuffer(pcmFormat: natural, frameCapacity: 4_800))
    buffer.frameLength = 4_800
    let data = try #require(buffer.floatChannelData)
    for channel in 0..<Int(channels) { data[channel].initialize(repeating: 0, count: 4_800) }
    for frame in 0..<4_800 { data[0][frame] = 0.5 * sin(Float(frame) * 2 * .pi * 440 / 48_000) }
    let heard = HeardPCM()
    let tap = MicrophoneTap(
        converter: try #require(MicrophoneTap.converter(from: natural, to: format)), format: format, recording: nil,
        pauseDetector: PauseDetector(length: 0.6), heard: { _, pcm, _, _ in heard.append(pcm) }
    )
    tap.process(buffer)
    let peak = heard.pcm.withUnsafeBytes { $0.bindMemory(to: Int16.self).map { abs(Int($0)) }.max() ?? 0 }
    #expect(peak > 8_000)
}

private final class HeardPCM: @unchecked Sendable {
    private let lock = NSLock()
    private var data = Data()
    var pcm: Data { lock.withLock { data } }
    func append(_ pcm: Data) { lock.withLock { data.append(pcm) } }
}
