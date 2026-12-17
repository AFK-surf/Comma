/// When the person pauses: the microphone has stayed near the room's noise
/// floor long enough after speech. Neither transcriber finalizes there on
/// its own soon enough: the exact one waits for about 12 s of audio, the
/// live one for 2 to 3 s of quiet. Cutting there splits no word.
///
/// The floor follows the quietest sound and rises slowly, so a fan or a
/// room's hum becomes the floor, and the gaps between syllables keep it
/// down while the person talks.
public struct SpeechPause: Sendable {
    /// Shorter than the quiet after a sentence, longer than most within one.
    public static let length = 0.6
    /// Speech is this much louder than the floor, in dB.
    static let speech = 12.0
    /// How fast the floor rises toward louder sound, in dB a second.
    static let floorRise = 2.0

    /// The quiet after speech that is a pause, in seconds.
    public let length: Double
    /// Optional shorter quiet threshold that fires a revocable prewarm edge once per speech run.
    public let prewarmLength: Double?
    public let shortLength: Double?
    public let shortSpeechLimit: Double
    private var speechRun = 0.0
    private var floor: Double?
    private var spoke = false
    private var quiet = 0.0
    private var prewarmed = false

    public init(length: Double = SpeechPause.length, prewarmLength: Double? = nil,
                shortLength: Double? = nil, shortSpeechLimit: Double = 1.1) {
        self.length = length
        self.prewarmLength = prewarmLength
        self.shortLength = shortLength
        self.shortSpeechLimit = shortSpeechLimit
    }

    /// Speech was heard since the last pause.
    public var speaking: Bool { spoke }

    /// One buffer of `seconds` of audio, `decibels` loud (RMS, dBFS). Emits `.began` on speech onset,
    /// `.prewarm` once at `prewarmLength` of quiet (revocable if speech resumes), and `.paused` at the silence threshold for this utterance.
    public mutating func hearEdge(decibels: Double, seconds: Double) -> SpeechPauseEdge? {
        let floor = min(decibels, (self.floor ?? decibels) + Self.floorRise * seconds)
        self.floor = floor
        if decibels > floor + Self.speech {
            let wasSpeaking = spoke
            speechRun += max(0, seconds)
            spoke = true
            quiet = 0
            prewarmed = false
            return wasSpeaking ? nil : .began
        }
        quiet += seconds
        guard spoke else { return nil }
        // Summing 20 ms buffers can round an exact threshold to either side.
        let tolerance = shortLength == nil ? 0.0 : 1e-12
        let effectiveLength = if let shortLength, shortLength > 0, shortSpeechLimit >= 0,
                                 speechRun <= shortSpeechLimit + tolerance {
            min(length, shortLength)
        } else { length }
        if quiet + tolerance >= effectiveLength {
            spoke = false
            prewarmed = false
            speechRun = 0
            return .paused
        }
        if !prewarmed, let pw = prewarmLength, pw > 0, pw < effectiveLength, quiet + tolerance >= pw {
            prewarmed = true
            return .prewarm
        }
        return nil
    }

    /// One buffer of `seconds` of audio, `decibels` loud (RMS, dBFS). True for
    /// the buffer that completes a pause; once for each pause.
    public mutating func hear(decibels: Double, seconds: Double) -> Bool {
        hearEdge(decibels: decibels, seconds: seconds) == .paused
    }
}

/// Where speech starts, prewarms, and pauses (`SpeechPause`).
public enum SpeechPauseEdge: Sendable, Equatable {
    case began
    case prewarm
    case paused
}

public typealias SpeechEdge = SpeechPauseEdge
