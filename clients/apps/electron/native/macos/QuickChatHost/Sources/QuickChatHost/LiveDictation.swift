import AVFoundation
import Foundation
import QuickChatCore

/// One ordered piece of dictation: a live segment or a fallback clip.
struct DictationPiece: Equatable, Sendable {
    let index: Int
    let text: String
    let isFinal: Bool
    /// Non-nil when produced by a fallback clip bound to a specific capture-time utterance slot.
    let slotId: Int?

    init(index: Int, text: String, isFinal: Bool, slotId: Int? = nil) {
        self.index = index
        self.text = text
        self.isFinal = isFinal
        self.slotId = slotId
    }
}

/// Where Quick Chat's words come from while it listens.
@MainActor
protocol TranscriptSource: AnyObject {
    /// The whole text so far, each time it changes.
    var onText: ((String) -> Void)? { get set }
    /// Ordered pieces of dictation (segment index, text, final) each time any piece changes.
    var onPieces: (([DictationPiece]) -> Void)? { get set }
    /// Fires when all segments/clips for a sealed utterance slot have finished (`utterance_done` or clip drain).
    var onUtteranceDone: ((Int) -> Void)? { get set }
    /// Whether this source signals explicit utterance completion via `onUtteranceDone`.
    var usesExplicitUtteranceCompletion: Bool { get }
    /// The voice's loudness, 0…1, with each audio buffer (about ten a second).
    var onLevel: ((CGFloat) -> Void)? { get set }
    /// Speech began, or the person paused after it (`SpeechPause`): once each.
    var onSpeech: ((SpeechEdge) -> Void)? { get set }
    /// Each buffer as 16 kHz mono s16le, with the speech edge it ends on. A source given it before `start` only hears
    /// for it, for Live Control's own socket: no dictation socket, ticket, clip or recording.
    var onPCM: ((Data, SpeechEdge?) -> Void)? { get set }
    var onFailure: ((SpeechFailure) -> Void)? { get set }
    /// The text as shown.
    var text: String { get }
    /// The text the words continue: a draft kept from an earlier Quick Chat, or edited words.
    var draft: String { get }
    /// The words go as text, so a send needs no whole-recording payload.
    var audio: Data? { get }
    /// Whether this source has fallen back to offline clip transcription.
    var isClipFallbackActive: Bool { get }
    /// Seals the current utterance (flushing PCM and sending `cut` if live) and returns its slot ID.
    func sealCurrentUtterance() -> Int?
    /// Marks an utterance slot (and any live piece indices it owned) as delivered/expired so fallback never re-clips it.
    func retireSlot(_ slotId: Int?, pieceIndices: [Int])
    func start()
    /// Cancel: stops listening; nothing is sent.
    func stop()
    /// Enter: stops listening and returns the words as shown.
    func finish() async -> String
    /// After `finish`: the settled words, once the last segments or clips
    /// have them. A send waits for transcription admission and retries
    /// failed background clips once. Nil if this source was cancelled.
    func serverWords(waitForSlot: Bool) async -> String?
}

extension TranscriptSource {
    var onPieces: (([DictationPiece]) -> Void)? { get { nil } set {} }
    var onUtteranceDone: ((Int) -> Void)? { get { nil } set {} }
    var onPCM: ((Data, SpeechEdge?) -> Void)? { get { nil } set {} }
    var usesExplicitUtteranceCompletion: Bool { false }
    var isClipFallbackActive: Bool { false }
    func sealCurrentUtterance() -> Int? { nil }
    func retireSlot(_ slotId: Int?, pieceIndices: [Int]) {}
}

enum SpeechFailure: Error {
    case microphoneDenied
    case unavailable
}

/// The server's live dictation (`DictationSocket`), as on Windows: the
/// microphone's PCM goes up as it is heard, and each segment's words come
/// back while it is spoken. By default (`fast: false`, Quick Chat), the server
/// runs a second transcription pass across all languages after a pause; with
/// `fast: true` (Quick CUA), it keeps the live engine's Mandarin/English final
/// words with no second pass.
///
/// Without live dictation (no ticket, a socket that fails) the microphone is
/// transcribed as clips (`ClipTranscriptions`), one per pause, at most
/// `ClipTranscriptions.clipLength` each, and the words show clip by clip.
/// Until live dictation answers, everything heard stays in the recording,
/// so falling back loses nothing. With `requireSpeechForClips` (Quick CUA,
/// which stays open in silence), audio with no speech begun in it is never a
/// clip: a transcriber may write words for silence.
@MainActor
final class LiveDictation: TranscriptSource {
    enum Live {
        case waiting, on, off
    }

    /// After Enter, the last segments' words are waited for this long.
    static let endLimit: Duration = .seconds(12)
    /// PCM goes up in frames of 40 ms, the server segmenter's frame.
    static let frameBytes = 1_280
    /// Until the socket opens, at most this much audio waits (about 8 s).
    static let backlogFrames = 200

    var onText: ((String) -> Void)?
    var onPieces: (([DictationPiece]) -> Void)?
    var onUtteranceDone: ((Int) -> Void)?
    var onLevel: ((CGFloat) -> Void)?
    var onSpeech: ((SpeechEdge) -> Void)?
    var onFailure: ((SpeechFailure) -> Void)?
    var onPCM: ((Data, SpeechEdge?) -> Void)?

    let draft: String
    let audio: Data? = nil
    let fast: Bool
    private(set) var live = Live.waiting
    var isClipFallbackActive: Bool { live == .off }
    var usesExplicitUtteranceCompletion: Bool { requireSpeechForClips }
    /// What the words continue: the draft, or live dictation's words when it failed partway.
    private struct UtteranceSlot {
        let id: Int
        var range: Range<Double>
        var sealed = false
        var retired = false
    }

    private enum BacklogItem {
        case pcm(Data)
        case cut(Int)
    }

    private var base: String
    private var segments: [Int: DictationPiece] = [:]
    /// Live piece indices already delivered/expired by the controller.
    private var retiredLiveSegments: Set<Int> = []
    /// Per-utterance set of slots that received non-empty live words (isolated so late finals never taint silent slots).
    private var utterancesWithLiveWords: Set<Int> = []
    /// Joined non-empty live words per slot at disconnect time, used if any pre-disconnect clip fails.
    private var liveFallbackPrefix: [Int: String] = [:]
    /// All pre-disconnect fallback clip piece indices per slot (created during `fallBack()`).
    private var preDisconnectClipIndices: [Int: [Int]] = [:]
    /// Raw clip transcription outcomes (`nil` = failure) per slot and piece index, synthesized once the slot completes.
    private var clipResults: [Int: [Int: String?]] = [:]
    /// Capture-time utterance slots in chronological order.
    private var slots: [UtteranceSlot] = []
    /// Active fallback clip ranges bound to their capture-time slot IDs and chronological piece indices.
    private var clipBindings: [(range: Range<Double>, slotId: Int, pieceIndex: Int)] = []
    /// Number of in-flight fallback clips per slot ID; a slot's clip pieces become final only when sealed and 0 remain.
    private var pendingClipsForSlot: [Int: Int] = [:]
    private var currentUtterance = 0
    private var nextPieceIndex = 0
    private var clipWords: [(clip: Range<Double>, words: String?)] = []
    private var clips: ClipTranscriptions?
    private var connection: (any DictationConnection)?
    private var frame = Data()
    private var backlog: [BacklogItem] = []
    private var heardThrough = 0.0
    /// Upper bound of the most recently sealed utterance slot.
    private var lastSealedEnd = 0.0
    /// Where speech began (with run-up) for the currently open utterance, in seconds of audio.
    private var speechStart: Double?
    /// Audio kept before speech began, so its first sound is not cut.
    static let speechRunUp = 0.5
    private let requireSpeechForClips: Bool
    private var finished = false
    private var cancelled = false
    private var settled: [CheckedContinuation<Void, Never>] = []
    private var work: Task<Void, Never>?
    private var recording: Recording?
    private let microphone: MicrophoneQueue
    var audioEngine: AVAudioEngine { microphone.engine }
    let pauseDetector: PauseDetector
    private var configObserver: NSObjectProtocol?
    private let reconfigureMicrophone: (@MainActor () throws -> Void)?
    private let microphoneAllowed: @MainActor () async -> Bool
    private let ticket: @MainActor () async -> DictationTicket?
    private let connect: @MainActor (DictationTicket) -> (any DictationConnection)?
    private let transcribe: @MainActor (Data, Bool) async -> String?
    private let encodeAudio: ClipTranscriptions.Encode?
    private let listens: Bool

    func sealCurrentUtterance() -> Int? {
        guard requireSpeechForClips else { return nil }
        let id = currentUtterance
        currentUtterance += 1
        let hadLiveWords = utterancesWithLiveWords.remove(id) != nil
        if let idx = slots.firstIndex(where: { $0.id == id }) {
            slots[idx].range = slots[idx].range.lowerBound..<max(slots[idx].range.upperBound, heardThrough)
            slots[idx].sealed = true
        } else {
            let start = speechStart ?? (hadLiveWords ? lastSealedEnd : heardThrough)
            slots.append(UtteranceSlot(id: id, range: start..<max(start, heardThrough), sealed: true))
        }
        lastSealedEnd = max(lastSealedEnd, heardThrough)
        speechStart = nil
        switch live {
        case .waiting, .on:
            flushFrame()
            sendCut(id)
        case .off:
            guard let clips, let slot = slots.first(where: { $0.id == id }) else { break }
            if slot.range.upperBound > clips.through, slot.range.upperBound > slot.range.lowerBound {
                enqueueClip(clips, range: slot.range, slotId: id)
            } else if clips.through < heardThrough {
                clips.skip(through: heardThrough)
            }
            if (pendingClipsForSlot[id] ?? 0) == 0 {
                let shown = text
                let changed = syncClipSlot(id, isFinal: true)
                if changed { onPieces?(currentPieces) }
                if text != shown { onText?(text) }
                onUtteranceDone?(id)
            }
        }
        return id
    }

    func retireSlot(_ slotId: Int?, pieceIndices: [Int]) {
        retiredLiveSegments.formUnion(pieceIndices)
        guard let slotId else { return }
        utterancesWithLiveWords.remove(slotId)
        liveFallbackPrefix.removeValue(forKey: slotId)
        preDisconnectClipIndices.removeValue(forKey: slotId)
        clipResults.removeValue(forKey: slotId)
        if let idx = slots.firstIndex(where: { $0.id == slotId }) {
            slots[idx].retired = true
        }
    }

    /// `pauseLength` sets the silence threshold that ends a segment; `fast` skips Salix's second-pass transcription.
    init(
        draft: String,
        ticket: @escaping @MainActor () async -> DictationTicket?,
        transcribe: @escaping @MainActor (Data, Bool) async -> String?,
        connect: (@MainActor (DictationTicket) -> (any DictationConnection)?)? = nil,
        encodeAudio: ClipTranscriptions.Encode? = nil,
        listens: Bool = true,
        pauseLength: Double = SpeechPause.length,
        prewarmLength: Double? = nil,
        shortPauseLength: Double? = nil,
        shortSpeechLimit: Double = 1.1,
        fast: Bool = false,
        requireSpeechForClips: Bool = false,
        reconfigureMicrophone: (@MainActor () throws -> Void)? = nil,
        microphone: MicrophoneQueue = MicrophoneQueue(),
        microphoneAllowed: @escaping @MainActor () async -> Bool = { await LiveDictation.microphoneAllowed() }
    ) {
        pauseDetector = PauseDetector(length: pauseLength, prewarmLength: prewarmLength,
                                      shortLength: shortPauseLength, shortSpeechLimit: shortSpeechLimit)
        self.fast = fast
        self.requireSpeechForClips = requireSpeechForClips
        self.reconfigureMicrophone = reconfigureMicrophone
        self.microphoneAllowed = microphoneAllowed
        self.microphone = microphone
        self.draft = draft
        base = draft
        self.ticket = ticket
        self.connect = connect ?? { DictationSocket(ticket: $0, fast: fast, utterances: requireSpeechForClips) }
        self.transcribe = transcribe
        self.encodeAudio = encodeAudio
        self.listens = listens
    }

    isolated deinit {
        if let configObserver { NotificationCenter.default.removeObserver(configObserver) }
        microphone.stop()
    }

    /// The draft, then every segment's or clip's words so far, in order.
    var text: String {
        var spoken = ""
        for index in segments.keys.sorted() {
            spoken = SpeechText.joined(spoken, segments[index]!.text.trimmingCharacters(in: .whitespacesAndNewlines))
        }
        for clip in clipWords {
            if let words = clip.words { spoken = SpeechText.joined(spoken, words) }
        }
        return SpeechText.joined(base, spoken)
    }

    private var currentPieces: [DictationPiece] {
        segments.keys.sorted().map { segments[$0]! }
    }

    func start() {
        guard work == nil else { return }
        work = Task { [weak self] in await self?.run() }
    }

    func stop() {
        guard !cancelled else { return }
        cancelled = true
        finished = true
        stopMicrophone()
        work?.cancel()
        connection?.cancel()
        clips?.cancel()
        recording = nil
        resumeSettled()
    }

    func finish() async -> String {
        guard !finished else { return text }
        finished = true
        if requireSpeechForClips {
            for idx in slots.indices { slots[idx].sealed = true }
        }
        stopMicrophone()
        switch live {
        case .on:
            endLive()
        case .waiting where connection != nil:
            // The socket is up and has the audio, only no words yet: it is asked for its last ones, not dropped.
            endLive()
        case .waiting:
            fallBack()
        case .off:
            break
        }
        return text
    }

    /// Live dictation is asked for its last words, waited for at most `endLimit`.
    private func endLive() {
        flushFrame()
        connection?.end()
        Task { [weak self] in
            try? await Task.sleep(for: Self.endLimit)
            self?.resumeSettled()
        }
    }

    func serverWords(waitForSlot: Bool = false) async -> String? {
        _ = await finish()
        if live == .on || (live == .waiting && connection != nil), !cancelled {
            await withCheckedContinuation { settled.append($0) }
        }
        if live == .off, let clips, !cancelled {
            cutClip(clips, through: heardThrough, paused: true)
            guard await clips.finish(through: heardThrough, waitForSlot: waitForSlot) else { return nil }
        }
        return cancelled ? nil : text
    }

    /// Audio up to `end` becomes clips. Needing speech: the silence before it began is skipped, and with none begun
    /// all of it is.
    private func cutClip(_ clips: ClipTranscriptions, through end: Double, paused: Bool) {
        guard end > clips.through else { return }
        if requireSpeechForClips {
            guard let start = speechStart else { return clips.skip(through: end) }
            clips.skip(through: min(start, end))
        }
        clips.append(through: end)
        if paused { speechStart = nil }
    }

    /// The microphone starts off the main thread while the ticket is asked for: the first audio waits in the backlog.
    private func run() async {
        if listens {
            guard await microphoneAllowed() else { return fail(.microphoneDenied) }
            guard !finished else { return }
        } else if reconfigureMicrophone != nil {
            observeConfigurationChange()
        }
        let asking = Task { onPCM == nil ? await ticket() : nil }
        if listens {
            do {
                guard try await startMicrophone() else { return asking.cancel() }
            } catch {
                asking.cancel()
                if !finished { fail(.unavailable) }
                return
            }
        }
        let ticket = await asking.value
        guard !cancelled, live == .waiting, onPCM == nil else { return }
        guard let ticket, let connection = connect(ticket) else { return fallBack() }
        self.connection = connection
        for item in backlog {
            switch item {
            case let .pcm(data): connection.send(data)
            case let .cut(utterance): connection.cut(utterance: utterance)
            }
        }
        backlog = []
        if finished {
            flushFrame()
            connection.end()
        }
        for await event in connection.events {
            guard !cancelled else { return }
            receive(event)
        }
    }

    /// What the socket said.
    func receive(_ event: DictationEvent) {
        guard !cancelled, live != .off else { return }
        switch event {
        case let .partial(segment, words, utterance), let .final(segment, words, utterance):
            let trimmed = words.trimmingCharacters(in: .whitespacesAndNewlines)
            if requireSpeechForClips, utterance == nil {
                // Connected to a legacy server that does not support `utterances=1`: fall back to clip slots.
                if !trimmed.isEmpty, currentUtterance == 0, slots.isEmpty {
                    utterancesWithLiveWords.insert(0)
                }
                fallBack()
                return
            }
            let isFinal = if case .final = event { true } else { false }
            live = .on
            if requireSpeechForClips, let utterance, !trimmed.isEmpty {
                utterancesWithLiveWords.insert(utterance)
            }
            nextPieceIndex = max(nextPieceIndex, segment + 1)
            let shown = text
            segments[segment] = DictationPiece(index: segment, text: words, isFinal: isFinal, slotId: utterance)
            onPieces?(currentPieces)
            if text != shown { onText?(text) }
        case let .utteranceDone(utterance):
            live = .on
            onUtteranceDone?(utterance)
        case .done:
            resumeSettled()
        case .unavailable:
            fallBack()
        }
    }

    private func enqueueClip(_ clips: ClipTranscriptions, range: Range<Double>, slotId: Int, isPreDisconnect: Bool = false) {
        guard range.upperBound > range.lowerBound, range.upperBound > clips.through else { return }
        var cursor = max(clips.through, range.lowerBound)
        if cursor > clips.through { clips.skip(through: cursor) }
        while cursor < range.upperBound {
            let next = min(range.upperBound, cursor + ClipTranscriptions.clipLength)
            let index = nextPieceIndex
            nextPieceIndex += 1
            if isPreDisconnect {
                preDisconnectClipIndices[slotId, default: []].append(index)
            }
            clipBindings.append((cursor..<next, slotId, index))
            pendingClipsForSlot[slotId, default: 0] += 1
            cursor = next
        }
        clips.append(through: range.upperBound)
    }

    /// Idempotently synthesizes pieces for a clip slot (both in-flight for deadline fallback and on final completion):
    /// - Pre-disconnect group: if any clip fails (`nil`) or is incomplete at finalization, falls back as one whole group to `liveFallbackPrefix`; otherwise joins succeeded clips.
    /// - Post-disconnect group: joins succeeded clip results in chronological `pieceIndex` order.
    @discardableResult
    private func syncClipSlot(_ slotId: Int, isFinal: Bool) -> Bool {
        let results = isFinal ? (clipResults.removeValue(forKey: slotId) ?? [:]) : (clipResults[slotId] ?? [:])
        let preIndices = (isFinal ? (preDisconnectClipIndices.removeValue(forKey: slotId) ?? []) : (preDisconnectClipIndices[slotId] ?? [])).sorted()
        let fallback = isFinal ? liveFallbackPrefix.removeValue(forKey: slotId) : liveFallbackPrefix[slotId]
        let slotPieceKeys = Set(segments.values.compactMap { $0.slotId == slotId ? $0.index : nil })
            .union(results.keys)
            .sorted()
        guard !slotPieceKeys.isEmpty else { return false }

        let preSet = Set(preIndices)
        var preText = ""
        if !preIndices.isEmpty {
            let anyPreFailed = preIndices.contains { results[$0] == .some(nil) }
            let allPreSucceeded = preIndices.allSatisfy { (results[$0] ?? nil) != nil }
            if let fallback, anyPreFailed || (isFinal && !allPreSucceeded) {
                preText = fallback
            } else {
                for key in preIndices {
                    if let w = (results[key] ?? nil)?.trimmingCharacters(in: .whitespacesAndNewlines), !w.isEmpty {
                        preText = SpeechText.joined(preText, w)
                    }
                }
            }
        }
        var postText = ""
        for key in results.keys.filter({ !preSet.contains($0) }).sorted() {
            if let w = (results[key] ?? nil)?.trimmingCharacters(in: .whitespacesAndNewlines), !w.isEmpty {
                postText = SpeechText.joined(postText, w)
            }
        }
        let combined = SpeechText.joined(preText, postText)
        let firstKey = slotPieceKeys[0]
        segments[firstKey] = DictationPiece(index: firstKey, text: combined, isFinal: isFinal, slotId: slotId)
        for key in slotPieceKeys.dropFirst() {
            segments[key] = DictationPiece(index: key, text: "", isFinal: isFinal, slotId: slotId)
        }
        return true
    }

    private func binding(for clip: Range<Double>) -> (slotId: Int, pieceIndex: Int)? {
        clipBindings.first { clip.lowerBound >= $0.range.lowerBound - 1e-6 && clip.upperBound <= $0.range.upperBound + 1e-6 }
            .map { ($0.slotId, $0.pieceIndex) }
    }

    /// Live dictation is not there, or stopped answering:
    /// - For continuous Quick CUA (`requireSpeechForClips`), keeps retired live segments and clips only
    ///   unretired capture-time utterance slots (plus any in-progress speech), binding each clip to its slot.
    /// - For Quick Chat (`requireSpeechForClips == false`), keeps all live words received so far and clips from here on.
    private func fallBack() {
        let wasOn = live == .on
        live = .off
        connection?.cancel()
        connection = nil
        backlog = []
        if requireSpeechForClips {
            // Preserve ordered live words per unretired slot so prefix clip failure never loses them.
            var grouped: [Int: [DictationPiece]] = [:]
            for piece in segments.values where !retiredLiveSegments.contains(piece.index) {
                if let slot = piece.slotId { grouped[slot, default: []].append(piece) }
            }
            for (slot, list) in grouped {
                let joined = list.sorted { $0.index < $1.index }.reduce("") { acc, p in
                    let trimmed = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
                    return trimmed.isEmpty ? acc : SpeechText.joined(acc, trimmed)
                }
                if !joined.isEmpty { liveFallbackPrefix[slot] = joined }
            }
            if let start = speechStart, heardThrough > start {
                upsertOpenSlot(range: start..<heardThrough)
            } else if utterancesWithLiveWords.contains(currentUtterance), lastSealedEnd < heardThrough {
                speechStart = lastSealedEnd
                upsertOpenSlot(range: lastSealedEnd..<heardThrough)
            }
        }
        let unretiredSlots = slots.filter { !$0.retired && $0.range.upperBound > $0.range.lowerBound }
        let emptySealedSlots = slots.filter { !$0.retired && $0.sealed && $0.range.upperBound <= $0.range.lowerBound }
        let fallbackFrom: Double
        if requireSpeechForClips {
            segments = segments.filter { retiredLiveSegments.contains($0.key) }
            fallbackFrom = unretiredSlots.first?.range.lowerBound ?? heardThrough
        } else {
            if wasOn {
                base = text
                segments = [:]
            }
            fallbackFrom = wasOn ? heardThrough : 0
        }
        let clips = ClipTranscriptions(
            from: fallbackFrom,
            encode: { [weak self] clip in
                guard let self, !cancelled else { return nil }
                if let encodeAudio { return await encodeAudio(clip) }
                return await recording?.m4a(from: clip.lowerBound, through: clip.upperBound)
            },
            transcribe: transcribe,
            completed: { [weak self] clip, words in
                guard let self, !cancelled else { return }
                guard requireSpeechForClips else {
                    clipWords.append((clip, words))
                    clipWords.sort { $0.clip.lowerBound < $1.clip.lowerBound }
                    onText?(text)
                    return
                }
                let shown = text
                let bound = binding(for: clip)
                let slot = bound?.slotId
                let index = bound?.pieceIndex ?? {
                    let next = nextPieceIndex
                    nextPieceIndex += 1
                    return next
                }()
                let allDone: Bool
                if let slot {
                    clipResults[slot, default: [:]][index] = words
                    let left = max(0, (pendingClipsForSlot[slot] ?? 1) - 1)
                    pendingClipsForSlot[slot] = left
                    let isSealed = slots.first(where: { $0.id == slot })?.sealed ?? true
                    allDone = (isSealed || finished) && left == 0
                } else {
                    allDone = true
                }
                if let slot {
                    syncClipSlot(slot, isFinal: allDone)
                } else {
                    segments[index] = DictationPiece(index: index, text: words ?? "", isFinal: allDone, slotId: nil)
                }
                onPieces?(currentPieces)
                if text != shown { onText?(text) }
                if allDone, let slot { onUtteranceDone?(slot) }
            }
        )
        self.clips = clips
        if requireSpeechForClips {
            for slot in unretiredSlots {
                enqueueClip(clips, range: slot.range, slotId: slot.id, isPreDisconnect: true)
            }
            for slot in emptySealedSlots {
                onUtteranceDone?(slot.id)
            }
        } else if !wasOn || finished {
            cutClip(clips, through: heardThrough, paused: finished)
        }
        resumeSettled()
    }

    private func upsertOpenSlot(range: Range<Double>) {
        if let idx = slots.firstIndex(where: { $0.id == currentUtterance }) {
            slots[idx].range = slots[idx].range.lowerBound..<max(slots[idx].range.upperBound, range.upperBound)
        } else {
            slots.append(UtteranceSlot(id: currentUtterance, range: range, sealed: finished))
        }
    }

    /// Each microphone buffer as 16 kHz mono s16le, heard through `seconds`:
    /// it goes up to live dictation, or closes a clip at a pause or the length limit.
    func hear(_ pcm: Data, through seconds: Double, paused: Bool, began: Bool = false) {
        guard !finished else { return }
        if let onPCM { return onPCM(pcm, began ? .began : paused ? .paused : nil) }
        if began, speechStart == nil {
            speechStart = max(lastSealedEnd, heardThrough - Self.speechRunUp)
        }
        heardThrough = max(heardThrough, seconds)
        // Standalone tests without a controller (`onSpeech == nil`) still seal on `paused`.
        if requireSpeechForClips, paused, onSpeech == nil {
            _ = sealCurrentUtterance()
            return
        }
        switch live {
        case .waiting, .on:
            frame.append(pcm)
            while frame.count >= Self.frameBytes {
                send(frame.prefix(Self.frameBytes))
                frame.removeFirst(Self.frameBytes)
            }
        case .off:
            guard let clips else { return }
            if requireSpeechForClips {
                if !paused, let start = speechStart, heardThrough - max(clips.through, start) >= ClipTranscriptions.clipLength {
                    upsertOpenSlot(range: start..<heardThrough)
                    let clipStart = max(clips.through, start)
                    enqueueClip(clips, range: clipStart..<(clipStart + ClipTranscriptions.clipLength), slotId: currentUtterance)
                }
            } else {
                while heardThrough - clips.through >= ClipTranscriptions.clipLength {
                    cutClip(clips, through: clips.through + ClipTranscriptions.clipLength, paused: false)
                }
                if paused { cutClip(clips, through: heardThrough, paused: true) }
            }
        }
    }

    private func flushFrame() {
        guard !frame.isEmpty else { return }
        send(frame)
        frame = Data()
    }

    private func send(_ pcm: Data) {
        if let connection {
            connection.send(Data(pcm))
        } else if backlog.count < Self.backlogFrames {
            backlog.append(.pcm(Data(pcm)))
        }
    }

    private func sendCut(_ utterance: Int) {
        if let connection {
            connection.cut(utterance: utterance)
        } else {
            backlog.append(.cut(utterance))
        }
    }

    private func resumeSettled() {
        let waiting = settled
        settled = []
        for waiter in waiting { waiter.resume() }
    }

    /// False when this source stopped or finished before the microphone was on (it is then off again).
    private func startMicrophone() async throws -> Bool {
        guard try await microphone.start(tapMaker()), !finished else { return false }
        observeConfigurationChange()
        return true
    }

    /// Makes, on the audio queue, the tap for the input's own format; audio goes on into the same recording.
    private func tapMaker() -> MicrophoneQueue.TapMaker {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1) else { return { _ in nil } }
        let recording = onPCM == nil ? self.recording ?? Recording(format: format) : nil
        self.recording = recording
        let pauseDetector = pauseDetector
        let heard: @Sendable (CGFloat, Data, Double, SpeechEdge?) -> Void = { [weak self] level, pcm, time, edge in
            Task { @MainActor in
                self?.onLevel?(level)
                self?.hear(pcm, through: time, paused: edge == .paused, began: edge == .began)
                if let edge { self?.onSpeech?(edge) }
            }
        }
        return { natural in
            guard let converter = MicrophoneTap.converter(from: natural, to: format) else { return nil }
            return MicrophoneTap(converter: converter, format: format, recording: recording,
                                 pauseDetector: pauseDetector, initialFrames: recording?.frameCount ?? 0, heard: heard)
        }
    }

    private func observeConfigurationChange() {
        guard configObserver == nil else { return }
        // Any engine's, as the microphone's engine is made anew when voice processing will not start.
        configObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: nil, queue: .main
        ) { [weak self, microphone] note in
            guard note.object as AnyObject? === microphone.engine else { return }
            MainActor.assumeIsolated { self?.handleConfigurationChange() }
        }
    }

    /// A route change: the tap is made anew for the new format on the audio queue, the socket kept.
    private func handleConfigurationChange() {
        guard !finished, !cancelled else { return }
        guard reconfigureMicrophone == nil else {
            do { try reconfigureMicrophone?() } catch { fail(.unavailable) }
            return
        }
        let makeTap = tapMaker()
        Task { [weak self, microphone] in
            do { _ = try await microphone.start(makeTap, again: true) } catch {
                if let self, !finished, !cancelled { fail(.unavailable) }
            }
        }
    }

    private func stopMicrophone() {
        if let configObserver {
            NotificationCenter.default.removeObserver(configObserver)
            self.configObserver = nil
        }
        microphone.stop()
    }

    private func fail(_ failure: SpeechFailure) {
        stop()
        onFailure?(failure)
    }

    static func microphoneAllowed() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: true
        case .notDetermined: await AVCaptureDevice.requestAccess(for: .audio)
        default: false
        }
    }
}

/// Thread-safe `SpeechPause` holder shared across `AVAudioEngineConfigurationChange` tap reinstalls.
final class PauseDetector: @unchecked Sendable {
    private let lock = NSLock()
    private var pauses: SpeechPause

    init(length: Double, prewarmLength: Double? = nil, shortLength: Double? = nil, shortSpeechLimit: Double = 1.1) {
        pauses = SpeechPause(length: length, prewarmLength: prewarmLength,
                             shortLength: shortLength, shortSpeechLimit: shortSpeechLimit)
    }

    var prewarmLength: Double? { lock.withLock { pauses.prewarmLength } }

    func hear(decibels: Double, seconds: Double) -> SpeechEdge? {
        lock.withLock {
            pauses.hearEdge(decibels: decibels, seconds: seconds)
        }
    }
}

/// Runs on the audio thread: measures each buffer's loudness, converts it to
/// 16 kHz mono and finds the person's pauses in it. It is not on the main
/// actor: AVAudioEngine calls a tap on its own queue, and a tap block formed
/// on the main actor would trap there in Swift 6's isolation check.
final class MicrophoneTap: @unchecked Sendable {
    private let converter: AVAudioConverter
    private let format: AVAudioFormat
    private let recording: Recording?
    /// Loudness, the buffer as s16le, the seconds heard so far, and whether speech began or paused there.
    private let heard: @Sendable (CGFloat, Data, Double, SpeechEdge?) -> Void
    private let pauseDetector: PauseDetector
    private var frames: Int64 = 0

    init(
        converter: AVAudioConverter,
        format: AVAudioFormat,
        recording: Recording?,
        pauseDetector: PauseDetector,
        initialFrames: Int64 = 0,
        heard: @escaping @Sendable (CGFloat, Data, Double, SpeechEdge?) -> Void
    ) {
        self.pauseDetector = pauseDetector
        self.converter = converter
        self.format = format
        self.recording = recording
        self.frames = initialFrames
        self.heard = heard
    }

    /// To 16 kHz mono. Voice processing's input of three or more discrete channels has the voice on channel 0 alone,
    /// which the default mix would make silent.
    static func converter(from natural: AVAudioFormat, to format: AVAudioFormat) -> AVAudioConverter? {
        let converter = AVAudioConverter(from: natural, to: format)
        if natural.channelCount > 2 { converter?.channelMap = [0] }
        return converter
    }

    func install(on node: AVAudioInputNode, format natural: AVAudioFormat) {
        node.installTap(onBus: 0, bufferSize: 512, format: natural) { buffer, _ in
            self.process(buffer)
        }
    }

    func process(_ buffer: AVAudioPCMBuffer) {
        let decibels = Self.decibels(buffer)
        // -50…-10 dBFS shows as 0…1.
        let level = CGFloat(max(0, min(1, (decibels + 50) / 40)))
        let ratio = format.sampleRate / buffer.format.sampleRate
        guard let converted = AVAudioPCMBuffer(
            pcmFormat: format,
            frameCapacity: AVAudioFrameCount(Double(buffer.frameLength) * ratio) + 32
        ) else { return }
        var consumed = false
        var error: NSError?
        let status = converter.convert(to: converted, error: &error) { _, inputStatus in
            if consumed {
                inputStatus.pointee = .noDataNow
                return nil
            }
            consumed = true
            inputStatus.pointee = .haveData
            return buffer
        }
        guard status != .error, converted.frameLength > 0, let samples = converted.floatChannelData?[0] else { return }
        recording?.write(converted)
        frames += Int64(converted.frameLength)
        var pcm = Data(count: Int(converted.frameLength) * 2)
        pcm.withUnsafeMutableBytes { bytes in
            let output = bytes.bindMemory(to: Int16.self)
            for index in 0..<Int(converted.frameLength) {
                output[index] = Int16(max(-1, min(1, samples[index])) * Float(Int16.max)).littleEndian
            }
        }
        let edge = pauseDetector.hear(decibels: decibels, seconds: Double(buffer.frameLength) / buffer.format.sampleRate)
        heard(level, pcm, Double(frames) / format.sampleRate, edge)
    }

    /// RMS of the first channel, in dBFS.
    private static func decibels(_ buffer: AVAudioPCMBuffer) -> Double {
        guard let samples = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return -140 }
        var sum: Float = 0
        for index in 0..<Int(buffer.frameLength) { sum += samples[index] * samples[index] }
        let rms = (sum / Float(buffer.frameLength)).squareRoot()
        return Double(20 * log10(max(rms, 1e-7)))
    }
}

/// The microphone's `AVAudioEngine`, started, reconfigured and stopped only on one serial `.userInteractive` queue, as
/// CoreAudio can take 100s of ms to wake an input. A start still queued at `stop` does nothing; one under way is undone.
final class MicrophoneQueue: @unchecked Sendable {
    typealias TapMaker = @Sendable (AVAudioFormat) -> MicrophoneTap?
    typealias Device = (start: @Sendable (TapMaker) throws -> Void, stop: @Sendable () -> Void)

    private let queue = DispatchQueue(label: "surf.comma.QuickChatHost.microphone", qos: .userInteractive)
    private let lock = NSLock()
    private var made: AVAudioEngine?
    private var tapInstalled = false
    private var starts = 0
    private var current: Int?
    private let device: Device?
    /// Off for good once the voice-processing graph would not start: the bare input is used.
    private var voiceProcessing: Bool

    /// `voiceProcessing`: the input's hardware AGC, noise suppression and echo cancellation; the bare input where it fails.
    init(device: Device? = nil, voiceProcessing: Bool = false) {
        self.device = device
        self.voiceProcessing = voiceProcessing
    }

    var engine: AVAudioEngine {
        lock.withLock {
            if made == nil { made = AVAudioEngine() }
            return made!
        }
    }

    /// True once the microphone is on; false when stopped first. `again`: the tap made anew for the current start,
    /// after a route change.
    func start(_ makeTap: @escaping TapMaker, again: Bool = false) async throws -> Bool {
        let current: Int? = lock.withLock {
            if !again {
                starts += 1
                current = starts
            }
            return current
        }
        guard let start = current else { return false }
        return try await withCheckedThrowingContinuation { (done: CheckedContinuation<Bool, Error>) in
            queue.async { [self] in
                guard isCurrent(start) else { return done.resume(returning: false) }
                do {
                    try turnOn(makeTap)
                    done.resume(returning: isCurrent(start))
                } catch {
                    turnOff()
                    done.resume(throwing: error)
                }
            }
        }
    }

    func stop() {
        lock.withLock { current = nil }
        queue.async { [self] in turnOff() }
    }

    private func isCurrent(_ start: Int) -> Bool { lock.withLock { current == start } }

    /// Taps the input in its own format (again after a route change) and starts the engine. A voice-processing graph
    /// that will not start gives way, once, to a new engine with the bare input.
    private func turnOn(_ makeTap: TapMaker) throws {
        if let device { return try device.start(makeTap) }
        do { try tapAndStart(makeTap) } catch where voiceProcessing {
            turnOff()
            voiceProcessing = false
            lock.withLock { made = AVAudioEngine() }
            try tapAndStart(makeTap)
        }
    }

    private func tapAndStart(_ makeTap: TapMaker) throws {
        let engine = engine
        let node = engine.inputNode
        if voiceProcessing, !node.isVoiceProcessingEnabled, (try? node.setVoiceProcessingEnabled(true)) != nil {
            node.voiceProcessingOtherAudioDuckingConfiguration = .init(enableAdvancedDucking: false, duckingLevel: .min)
        }
        if node.isVoiceProcessingEnabled {
            // Voice processing gives input only while the graph renders: through a muted mixer, anew on a route change.
            engine.disconnectNodeOutput(node)
            engine.connect(node, to: engine.mainMixerNode, format: nil)
            engine.mainMixerNode.outputVolume = 0
        }
        // After voice processing came on: its format is the one the converter takes.
        let natural = node.outputFormat(forBus: 0)
        guard natural.sampleRate > 0, natural.channelCount > 0, let tap = makeTap(natural) else {
            throw SpeechFailure.unavailable
        }
        if tapInstalled { node.removeTap(onBus: 0) }
        tap.install(on: node, format: natural)
        tapInstalled = true
        engine.prepare()
        try engine.start()
    }

    private func turnOff() {
        if let device { return device.stop() }
        guard let engine = lock.withLock({ made }) else { return }
        if tapInstalled {
            engine.inputNode.removeTap(onBus: 0)
            tapInstalled = false
        }
        if engine.isRunning { engine.stop() }
    }
}

/// The audio heard, kept in memory while Quick Chat listens
/// (32 KB a second at 16 kHz). The audio thread adds each buffer; `m4a`
/// encodes it as AAC in M4A, off the main thread, in a file gone once read.
final class Recording: @unchecked Sendable {
    private let format: AVAudioFormat
    private let lock = NSLock()
    private var buffers: [AVAudioPCMBuffer] = []
    private var frames: Int64 = 0

    var duration: Double { lock.withLock { Double(frames) / format.sampleRate } }
    var frameCount: Int64 { lock.withLock { frames } }

    init(format: AVAudioFormat) {
        self.format = format
    }

    func write(_ buffer: AVAudioPCMBuffer) {
        lock.withLock {
            buffers.append(buffer)
            frames += Int64(buffer.frameLength)
        }
    }

    /// The audio from `start` seconds before `end`, or all of it; nil when
    /// there is none. Clip buffers at both edges to preserve the time bound.
    func m4a(from start: Double = 0, through end: Double = .infinity) async -> Data? {
        await Task.detached { self.encode(from: start, through: end) }.value
    }

    private func encode(from start: Double, through end: Double) -> Data? {
        let buffers = audio(from: start, through: end)
        guard !buffers.isEmpty else { return nil }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("QuickChat-\(UUID().uuidString).m4a")
        defer { try? FileManager.default.removeItem(at: url) }
        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: format.sampleRate,
            AVNumberOfChannelsKey: format.channelCount,
            AVEncoderBitRateKey: 32_000,
        ]
        guard let file = try? AVAudioFile(
            forWriting: url, settings: settings, commonFormat: format.commonFormat, interleaved: format.isInterleaved
        ) else { return nil }
        for buffer in buffers {
            guard (try? file.write(from: buffer)) != nil else { return nil }
        }
        file.close()
        return try? Data(contentsOf: url)
    }

    /// The PCM frames that the encoder consumes. Quantize a shared boundary
    /// once in both adjacent clips so floating-point times cannot lose a frame.
    func audio(from start: Double, through end: Double) -> [AVAudioPCMBuffer] {
        let buffers = lock.withLock { self.buffers }
        let first = (start * format.sampleRate).rounded()
        let last = (end * format.sampleRate).rounded()
        var frames = 0.0
        var result: [AVAudioPCMBuffer] = []
        for buffer in buffers {
            let next = frames + Double(buffer.frameLength)
            defer { frames = next }
            guard next > first, frames < last else { continue }
            let offset = Int(max(0, first - frames))
            let count = Int(min(Double(buffer.frameLength), last - frames)) - offset
            guard count > 0 else { continue }
            if offset == 0, count == Int(buffer.frameLength) {
                result.append(buffer)
            } else {
                guard let clipped = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)) else { return [] }
                clipped.frameLength = AVAudioFrameCount(count)
                let bytesPerFrame = Int(format.streamDescription.pointee.mBytesPerFrame)
                let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
                let destination = UnsafeMutableAudioBufferListPointer(clipped.mutableAudioBufferList)
                for (source, destination) in zip(source, destination) {
                    guard let input = source.mData, let output = destination.mData else { return [] }
                    memcpy(output, input.advanced(by: offset * bytesPerFrame), count * bytesPerFrame)
                }
                result.append(clipped)
            }
        }
        return result
    }
}
