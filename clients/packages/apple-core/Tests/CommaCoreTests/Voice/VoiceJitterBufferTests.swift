import Foundation
import Testing
@testable import CommaCore

@Suite("Call playback jitter buffer")
struct VoiceJitterBufferTests {
    /// `frames` of a constant 0.5 tone.
    private func tone(_ frames: Int) -> Data {
        var data = Data(count: frames * 2)
        data.withUnsafeMutableBytes { raw in for index in 0..<frames { raw.storeBytes(of: Int16(16_384).littleEndian, toByteOffset: index * 2, as: Int16.self) } }
        return data
    }

    private func render(_ buffer: VoiceJitterBuffer, _ frames: Int) -> (samples: [Float], result: VoiceJitterBuffer.Rendered) {
        var samples = [Float](repeating: 9, count: frames)
        let result = samples.withUnsafeMutableBufferPointer { buffer.render(into: $0.baseAddress!, frames: frames) }
        return (samples, result)
    }

    @Test func playbackWaitsForEightyMillisecondsThenFadesIn() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(960))
        // 40 ms buffered and only 20 ms waited: silence.
        #expect(render(buffer, 480).samples.allSatisfy { $0 == 0 })
        try buffer.write(tone(960))
        let (samples, result) = render(buffer, 480)
        #expect(result.firstAudio && result.speaking == true)
        // A 5 ms ramp from near silence, no step.
        #expect(samples[0] > 0 && samples[0] < 0.01)
        #expect(zip(samples.prefix(120), samples.dropFirst().prefix(120)).allSatisfy { $1 >= $0 })
        #expect(abs(samples[200] - 0.5) < 0.001)
    }

    @Test func aShortUtteranceStillPlaysAfterItWaitedTheTarget() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(240))
        for _ in 0..<5 { _ = render(buffer, 480) }
        #expect(buffer.pendingFrames < 240)
    }

    @Test func anUnderrunFadesOutAndRaisesTheTargetUpTo240Milliseconds() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(1920))
        _ = render(buffer, 1440)
        // Runs dry 480 frames into this block: the last audio ramps down instead of stopping on a full sample.
        let (samples, result) = render(buffer, 960)
        #expect(result.speaking == false)
        #expect(samples[479] < 0.01 && samples[300] > 0.49)
        #expect(samples[480...].allSatisfy { $0 == 0 })
        // The next audio arrives 20 ms later: the speech was cut, so the buffer grows.
        try buffer.write(tone(480))
        #expect(buffer.metrics == VoicePlaybackMetrics(underruns: 1, bufferMilliseconds: 120))
        // Each time the audio plays out and the next piece comes 230 ms later, still within the window.
        for _ in 0..<4 {
            _ = render(buffer, 6000)
            try buffer.write(tone(480))
        }
        #expect(buffer.target == VoiceJitterBuffer.maximumTarget)
    }

    @Test func aPauseBetweenUtterancesIsNotAnUnderrun() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(1920))
        _ = render(buffer, 2400)
        _ = render(buffer, 9600)
        try buffer.write(tone(1920))
        #expect(buffer.metrics.underruns == 0)
    }

    @Test func theTargetShrinksAfterTenStableSeconds() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(1920))
        _ = render(buffer, 2400)
        try buffer.write(tone(480))
        #expect(buffer.target == 2880)
        _ = render(buffer, VoiceJitterBuffer.stableFrames)
        #expect(buffer.target == VoiceJitterBuffer.minimumTarget)
    }

    @Test func clearFadesTheVoiceOutOverTenMilliseconds() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(4800))
        _ = render(buffer, 480)
        let marked = buffer.mark {}
        #expect(!marked)
        #expect(buffer.clear())
        let (samples, result) = render(buffer, 480)
        #expect(result.reached.isEmpty)
        #expect(abs(samples[0] - 0.5) < 0.01)
        #expect(zip(samples.prefix(240), samples.dropFirst().prefix(240)).allSatisfy { $1 <= $0 })
        #expect(samples[239] < 0.01)
        #expect(samples[240...].allSatisfy { $0 == 0 })
        #expect(buffer.pendingFrames == 0)
    }

    @Test func aSecondClearDuringTheFadeOutLetsItFinishWithoutAStep() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(4800))
        _ = render(buffer, 480)
        #expect(buffer.clear())
        let first = render(buffer, 100).samples
        // Audio arrives and is cut again before the first fade-out has finished playing.
        try buffer.write(tone(4800))
        buffer.clear()
        let rest = render(buffer, 380).samples
        let played = first + rest
        #expect(zip(played.dropLast(), played.dropFirst()).allSatisfy { $1 <= $0 })
        #expect(rest[0] > 0.1)
        #expect(played[239] < 0.01)
        #expect(played[240...].allSatisfy { $0 == 0 })
    }

    @Test func marksCompleteWhenTheirAudioHasBeenRendered() throws {
        let buffer = VoiceJitterBuffer()
        #expect(buffer.mark {})
        try buffer.write(tone(1920))
        #expect(!buffer.mark {})
        try buffer.write(tone(480))
        #expect(render(buffer, 1919).result.reached.isEmpty)
        #expect(render(buffer, 1).result.reached.count == 1)
    }

    @Test func aFullBufferRefusesMoreAudio() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(VoiceJitterBuffer.maxPendingFrames))
        #expect(throws: CommaError.self) { try buffer.write(tone(2)) }
    }

    @Test func audioThatEndsExactlyAtABlockEdgeStillFadesOut() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(1920))
        var played: [Float] = []
        for _ in 0..<4 { played += render(buffer, 480).samples }
        // The last 5 ms ramp down inside the last block: the stream never stops on a full sample.
        #expect(played[1919] < 0.01)
        #expect(zip(played[1800...].dropLast(), played[1801...]).allSatisfy { $1 <= $0 })
        #expect(abs(played[1799] - 0.5) < 0.001)
        let next = render(buffer, 480)
        #expect(next.samples.allSatisfy { $0 == 0 })
        #expect(buffer.pendingFrames == 0)
    }

    @Test func clearRampsWhatLittleIsLeftFromNearFull() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(1920))
        _ = render(buffer, 1800)
        // 120 frames are left, fewer than the 240-frame clear fade: the ramp starts near full, not at half.
        #expect(buffer.clear())
        let samples = render(buffer, 480).samples
        #expect(samples[0] > 0.49)
        #expect(zip(samples.prefix(120), samples.dropFirst().prefix(120)).allSatisfy { $1 <= $0 })
        #expect(samples[119] < 0.01)
        #expect(samples[120...].allSatisfy { $0 == 0 })
    }

    @Test func audioPlaysInOrderAcrossTheRingsEnd() throws {
        let buffer = VoiceJitterBuffer()
        let first = VoiceJitterBuffer.maxPendingFrames - 1_000
        try buffer.write(tone(first))
        _ = render(buffer, first - 500)
        // 2,000 numbered frames: they wrap past the end of the ring.
        var data = Data(count: 4_000)
        data.withUnsafeMutableBytes { raw in for index in 0..<2_000 { raw.storeBytes(of: Int16(index * 8).littleEndian, toByteOffset: index * 2, as: Int16.self) } }
        try buffer.write(data)
        let samples = render(buffer, 2_000).samples
        // After the 500 tone frames left, the numbers follow one by one, unfaded until the held-back end.
        #expect(abs(samples[499] - 0.5) < 0.001)
        for index in 0..<1_380 { #expect(samples[500 + index] == Float(index * 8) / 32_768) }
    }

    /// Renders `frames` into a buffer with a guard band after it: a render must never touch the guard.
    private func guardedRender(_ buffer: VoiceJitterBuffer, _ frames: Int) -> (samples: [Float], result: VoiceJitterBuffer.Rendered) {
        let guardFrames = 1_024
        let memory = UnsafeMutablePointer<Float>.allocate(capacity: frames + guardFrames)
        defer { memory.deallocate() }
        memory.initialize(repeating: 99, count: frames + guardFrames)
        let result = buffer.render(into: memory, frames: frames)
        let spilled = (frames..<(frames + guardFrames)).filter { memory[$0] != 99 }
        #expect(spilled.isEmpty, "render wrote \(spilled.count) samples past its block")
        return (Array(UnsafeBufferPointer(start: memory, count: frames)), result)
    }

    @Test(arguments: [600, 550, 512, 1_920])
    func theEndFadesWithinItsBlockOrAcrossTheNextWithoutWritingPastEither(queued: Int) throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(queued))
        // It waits out the 80 ms target first, in silent blocks.
        var played: [Float] = []
        var opened = false
        for _ in 0..<8 {
            let (samples, result) = guardedRender(buffer, 512)
            if opened || samples.contains(where: { $0 != 0 }) { opened = true; played += samples }
            if result.speaking == false { break }
        }
        let audio = Array(played.prefix(while: { $0 != 0 }))
        #expect(audio.count == queued)
        // Full until the last 5 ms, which fall steadily to near silence, whichever block they land in.
        let end = audio.suffix(VoiceJitterBuffer.fadeInFrames)
        #expect(zip(end.dropLast(), end.dropFirst()).allSatisfy { $1 < $0 })
        #expect(audio.last! < 0.01)
        #expect(buffer.pendingFrames == 0)
        // Closed as soon as the fade ended: the next block is silence and says nothing new.
        let next = guardedRender(buffer, 512)
        #expect(next.samples.allSatisfy { $0 == 0 })
        #expect(next.result.speaking == nil)
    }

    @Test func audioArrivingDuringTheFadeRisesFromWhereItWas() throws {
        let buffer = VoiceJitterBuffer()
        try buffer.write(tone(1920 + 60))
        _ = guardedRender(buffer, 1920)
        // 60 of the held-back frames have faded; more audio comes.
        try buffer.write(tone(1920))
        let samples = guardedRender(buffer, 600).samples
        let fadedTo = samples[0]
        #expect(fadedTo < 0.5 && fadedTo > 0.1)
        // No step up: it climbs back to full over the next 5 ms.
        #expect(zip(samples.prefix(200), samples.dropFirst().prefix(200)).allSatisfy { abs($1 - $0) < 0.01 })
        #expect(abs(samples[400] - 0.5) < 0.001)
    }
}
