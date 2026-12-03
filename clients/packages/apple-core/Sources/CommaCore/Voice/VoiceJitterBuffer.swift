import Foundation
import os

/// The agent's audio between the socket and the speaker: an adaptive jitter buffer that the audio device pulls from.
///
/// Audio waits until `target` frames are buffered (80 ms at first), or until the oldest frame has waited that long,
/// before it plays: a stream that arrives in uneven pieces then plays without gaps. When playback runs dry and audio
/// arrives again within `underrunWindow`, the speech was cut, not paused: the target grows by 40 ms, up to 240 ms, and
/// shrinks by 40 ms again after 10 s without one. Playback fades in over 5 ms whenever it starts and `clear()` fades the
/// playing audio out over 10 ms. The last 5 ms buffered are held back while more may arrive: when a render block finds
/// nothing beyond them, they play as a fade to silence, so running dry never ends on a full sample, even at a block's
/// edge.
///
/// Marks complete when every frame written before them has been rendered. Frames are 24 kHz mono.
/// `write`, `mark` and `clear` may run on any thread; `render` runs on the audio device's thread and never blocks
/// on anything but a short unfair lock.
public final class VoiceJitterBuffer: @unchecked Sendable {
    public static let sampleRate = 24_000
    public static let minimumTarget = 1_920
    public static let targetStep = 960
    public static let maximumTarget = 5_760
    public static let fadeInFrames = 120
    public static let clearFadeFrames = 240
    /// Audio that resumes this soon after playback ran dry was starved, not paused.
    public static let underrunWindow = 7_200
    /// How long playback must run without an underrun before the target shrinks a step.
    public static let stableFrames = 240_000
    /// Only caps memory: the server writes at most ~1.2 s ahead and tolerates playback 8 s behind.
    public static let maxPendingFrames = 240_000

    /// What a `render` call changed, for the owner to report off the audio thread.
    public struct Rendered {
        /// Marks this render reached, in order.
        public var reached: [@Sendable () -> Void] = []
        /// The first of the agent's audio was rendered.
        public var firstAudio = false
        /// Whether agent audio plays now, when that changed.
        public var speaking: Bool?
        /// The mean square of the rendered samples.
        public var meanSquare: Float = 0
    }

    private let lock: UnsafeMutablePointer<os_unfair_lock>
    private var ring: [Float]
    private var readIndex = 0
    private var count = 0
    /// Frames written and rendered since the last clear; marks count in these.
    private var written = 0
    private var rendered = 0
    private var marks: [(frame: Int, callback: @Sendable () -> Void)] = []
    private var open = false
    private var fadeIn = 0
    /// While the held-back frames play out as a fade: how many there were when it began; 0 otherwise.
    private var fadeOut = 0
    private var waited = 0
    private var tail: [Float] = []
    private var tailIndex = 0
    /// Every frame the device pulled, silent or not: the buffer's clock.
    private var clock = 0
    private var dryAt: Int?
    private var sinceUnderrun = 0
    private var speaking = false
    private var heard = false
    private var underrunCount = 0
    private(set) public var target = VoiceJitterBuffer.minimumTarget

    public init() {
        lock = .allocate(capacity: 1)
        lock.initialize(to: os_unfair_lock())
        ring = [Float](repeating: 0, count: Self.maxPendingFrames)
        tail.reserveCapacity(Self.clearFadeFrames)
        marks.reserveCapacity(64)
    }

    deinit {
        lock.deinitialize(count: 1)
        lock.deallocate()
    }

    private func locked<T>(_ body: () throws -> T) rethrows -> T {
        os_unfair_lock_lock(lock)
        defer { os_unfair_lock_unlock(lock) }
        return try body()
    }

    public var metrics: VoicePlaybackMetrics {
        locked { VoicePlaybackMetrics(underruns: underrunCount, bufferMilliseconds: target * 1000 / Self.sampleRate) }
    }

    /// Frames waiting to play.
    public var pendingFrames: Int { locked { count } }

    /// 24 kHz mono PCM16 little-endian. Throws when the buffer is full.
    public func write(_ pcm: Data) throws {
        let frames = pcm.count / 2
        guard frames > 0 else { return }
        try locked {
            guard count + frames <= Self.maxPendingFrames else { throw CommaError.invalidInput("Call playback is too far behind.") }
            if fadeOut > 0 {
                // Audio arrived while the end faded out: it rises again from the level reached instead of jumping.
                let level = Float(count) / Float(fadeOut + 1) * fadeGain(0)
                fadeIn = max(fadeIn, Int(((1 - level) * Float(Self.fadeInFrames + 1)).rounded()))
                fadeOut = 0
            }
            if let dry = dryAt {
                dryAt = nil
                if clock - dry < Self.underrunWindow {
                    underrunCount += 1
                    sinceUnderrun = 0
                    target = min(target + Self.targetStep, Self.maximumTarget)
                }
            }
            let capacity = ring.count
            var index = (readIndex + count) % capacity
            pcm.withUnsafeBytes { raw in
                ring.withUnsafeMutableBufferPointer { samples in
                    for offset in 0..<frames {
                        samples[index] = Float(Int16(littleEndian: raw.loadUnaligned(fromByteOffset: offset * 2, as: Int16.self))) / 32_768
                        index += 1
                        if index == capacity { index = 0 }
                    }
                }
            }
            count += frames
            written += frames
        }
    }

    /// Returns true when everything written has already played: the caller completes the mark itself.
    public func mark(_ onPlayed: @escaping @Sendable () -> Void) -> Bool {
        locked {
            if rendered >= written { return true }
            marks.append((written, onPlayed))
            return false
        }
    }

    /// Drops queued audio and marks. What plays now fades out over 10 ms. Returns whether audio was playing.
    @discardableResult
    public func clear() -> Bool {
        locked {
            let wasSpeaking = speaking
            if tailIndex < tail.count {
                // An earlier clear's fade-out still plays first: it goes on, and what follows it is dropped.
            } else if open {
                tail.removeAll(keepingCapacity: true)
                tailIndex = 0
                // From the level now playing, a linear ramp over what there is down to just over silence.
                let level: Float = fadeOut > 0 ? Float(count) / Float(fadeOut + 1) : 1
                let frames = min(count, Self.clearFadeFrames)
                for offset in 0..<frames {
                    let gain = level * Float(frames - offset) / Float(frames + 1)
                    tail.append(ring[(readIndex + offset) % ring.count] * gain * fadeGain(offset))
                }
            } else {
                tail.removeAll(keepingCapacity: true)
                tailIndex = 0
            }
            readIndex = 0
            count = 0
            written = 0
            rendered = 0
            marks.removeAll(keepingCapacity: true)
            open = false
            fadeIn = 0
            fadeOut = 0
            waited = 0
            dryAt = nil
            speaking = false
            return wasSpeaking
        }
    }

    /// The fade-in gain of the sample `offset` frames ahead.
    private func fadeGain(_ offset: Int) -> Float {
        guard fadeIn > offset else { return 1 }
        return 1 - Float(fadeIn - offset) / Float(Self.fadeInFrames + 1)
    }

    /// The next buffered sample, with the fade-in applied; the caller holds the lock and checked `count`.
    private func next() -> Float {
        var sample = ring[readIndex]
        if fadeIn > 0 {
            sample *= 1 - Float(fadeIn) / Float(Self.fadeInFrames + 1)
            fadeIn -= 1
        }
        readIndex += 1
        if readIndex == ring.count { readIndex = 0 }
        count -= 1
        rendered += 1
        return sample
    }

    /// Fills `frames` samples of `output`; silence wherever no audio is due.
    public func render(into output: UnsafeMutablePointer<Float>, frames: Int) -> Rendered {
        var result = Rendered()
        locked {
            var index = 0
            while index < frames && tailIndex < tail.count {
                output[index] = tail[tailIndex]
                index += 1; tailIndex += 1
            }
            if !open && count > 0 {
                waited += frames - index
                if count >= target || waited >= target {
                    open = true
                    fadeIn = Self.fadeInFrames
                    waited = 0
                }
            }
            let start = index
            if open {
                // Plays on; a block that reaches the held-back frames fades them out, across blocks if it must.
                while index < frames && count > 0 {
                    var gain: Float = 1
                    if count <= Self.fadeInFrames {
                        if fadeOut == 0 { fadeOut = count }
                        gain = Float(count) / Float(fadeOut + 1)
                    }
                    output[index] = next() * gain
                    index += 1
                }
                let played = index - start
                if played > 0 {
                    if !heard { heard = true; result.firstAudio = true }
                    if !speaking { speaking = true; result.speaking = true }
                }
                if count == 0 {
                    // Ran dry, already faded to silence.
                    open = false
                    fadeOut = 0
                    dryAt = clock + index
                    if speaking { speaking = false; result.speaking = false }
                }
            }
            if index < frames { (output + index).update(repeating: 0, count: frames - index) }
            var sum: Float = 0
            for offset in 0..<frames { sum += output[offset] * output[offset] }
            result.meanSquare = frames > 0 ? sum / Float(frames) : 0
            clock += frames
            sinceUnderrun += frames
            if sinceUnderrun >= Self.stableFrames {
                sinceUnderrun = 0
                target = max(target - Self.targetStep, Self.minimumTarget)
            }
            while let first = marks.first, first.frame <= rendered {
                result.reached.append(first.callback)
                marks.removeFirst()
            }
        }
        return result
    }
}
