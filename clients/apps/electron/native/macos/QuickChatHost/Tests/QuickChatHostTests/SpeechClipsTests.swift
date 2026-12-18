import AVFoundation
import Foundation
import Testing
import QuickChatCore
@testable import QuickChatHost

@MainActor
private final class TranscriptionProbe {
    private(set) var encoded: [Range<Double>] = []
    private(set) var requested: [Range<Double>] = []
    private(set) var waitingPolicies: [Bool] = []
    private var replies: [Range<Double>: CheckedContinuation<String?, Never>] = [:]
    private var started: [(Int, CheckedContinuation<Void, Never>)] = []
    private(set) var active = 0
    private(set) var mostActive = 0

    func encode(_ clip: Range<Double>) async -> Data? {
        encoded.append(clip)
        return Data("\(clip.lowerBound),\(clip.upperBound)".utf8)
    }

    func transcribe(_ data: Data, _ waitForSlot: Bool) async -> String? {
        let numbers = String(decoding: data, as: UTF8.self).split(separator: ",").map { Double($0)! }
        let clip = numbers[0]..<numbers[1]
        active += 1
        mostActive = max(mostActive, active)
        let answer = await withCheckedContinuation { continuation in
            requested.append(clip)
            waitingPolicies.append(waitForSlot)
            replies[clip] = continuation
            let ready = started.filter { requested.count >= $0.0 }
            started.removeAll { requested.count >= $0.0 }
            for (_, waiter) in ready { waiter.resume() }
        }
        active -= 1
        return answer
    }

    func waitForRequests(_ count: Int) async {
        if requested.count >= count { return }
        await withCheckedContinuation { started.append((count, $0)) }
    }

    func reply(_ clip: Range<Double>, _ text: String?) {
        replies.removeValue(forKey: clip)?.resume(returning: text)
    }
}

@MainActor
struct SpeechClipsTests {
    @Test(.timeLimit(.minutes(1))) func longSpeechKeepsEveryClipWhileTwoRequestsAreBusy() async {
        let probe = TranscriptionProbe()
        var answers: [Range<Double>] = []
        let queue = ClipTranscriptions(encode: probe.encode, transcribe: probe.transcribe) { clip, _ in
            answers.append(clip)
        }
        queue.append(through: 190)
        await probe.waitForRequests(2)
        #expect(probe.requested == [0..<60, 60..<120])
        probe.reply(60..<120, "second")
        await probe.waitForRequests(3)
        probe.reply(0..<60, "first")
        await probe.waitForRequests(4)
        probe.reply(120..<180, nil)
        probe.reply(180..<190, "tail")
        #expect(await queue.wait())
        #expect(probe.encoded == [0..<60, 60..<120, 120..<180, 180..<190])
        #expect(probe.mostActive == 2)
        #expect(answers.count == 4)
    }

    @Test(.timeLimit(.minutes(1))) func sendRetriesAnEarlierFailedBackgroundClipOnceWithAdmissionWaiting() async {
        let probe = TranscriptionProbe()
        let queue = ClipTranscriptions(encode: probe.encode, transcribe: probe.transcribe) { _, _ in }
        queue.append(through: 60)
        await probe.waitForRequests(1)
        probe.reply(0..<60, nil)
        #expect(await queue.wait())
        let sending = Task { await queue.finish(through: 70, waitForSlot: true) }
        await probe.waitForRequests(3)
        probe.reply(0..<60, "recovered")
        probe.reply(60..<70, "tail")
        #expect(await sending.value)
        #expect(probe.requested == [0..<60, 0..<60, 60..<70])
        #expect(probe.waitingPolicies == [false, true, true])
    }
}

/// Live dictation's socket, played by the test.
@MainActor
private final class ScriptedSocket: DictationConnection {
    let events: AsyncStream<DictationEvent>
    private let continuation: AsyncStream<DictationEvent>.Continuation
    private(set) var sent: [Data] = []
    private(set) var cuts: [Int] = []
    private(set) var ended = false
    private(set) var cancelled = false
    private var cancelWaiter: CheckedContinuation<Void, Never>?

    init() {
        (events, continuation) = AsyncStream.makeStream(of: DictationEvent.self)
    }

    func send(_ pcm: Data) { sent.append(pcm) }
    func cut(utterance: Int) { cuts.append(utterance) }
    func end() { ended = true }
    func cancel() {
        cancelled = true
        continuation.finish()
        cancelWaiter?.resume()
        cancelWaiter = nil
    }

    func waitForCancel() async {
        if cancelled { return }
        await withCheckedContinuation { cancelWaiter = $0 }
    }

    func say(_ event: DictationEvent) { continuation.yield(event) }
}

@MainActor
private final class Dictation {
    let socket = ScriptedSocket()
    let probe = TranscriptionProbe()
    private(set) var source: LiveDictation!
    private var texts: [String] = []
    private var textWaiter: CheckedContinuation<String, Never>?
    private var connected = false
    private var connectWaiter: CheckedContinuation<Void, Never>?

    init(
        draft: String = "",
        ticket: DictationTicket? = DictationTicket(url: "wss://comma.test/v1/comma/dictation", ticket: "t"),
        requireSpeechForClips: Bool = false,
        reconfigureMicrophone: (@MainActor () throws -> Void)? = nil
    ) {
        source = LiveDictation(
            draft: draft,
            ticket: { ticket },
            transcribe: probe.transcribe,
            connect: { [unowned self] _ in
                connected = true
                connectWaiter?.resume()
                connectWaiter = nil
                return socket
            },
            encodeAudio: probe.encode,
            listens: false,
            requireSpeechForClips: requireSpeechForClips,
            reconfigureMicrophone: reconfigureMicrophone
        )
        source.onText = { [unowned self] text in
            if let textWaiter {
                self.textWaiter = nil
                textWaiter.resume(returning: text)
            } else {
                texts.append(text)
            }
        }
        source.start()
    }

    func waitForSocket() async {
        if connected { return }
        await withCheckedContinuation { connectWaiter = $0 }
    }

    /// The words shown next.
    func shown() async -> String {
        if !texts.isEmpty { return texts.removeFirst() }
        return await withCheckedContinuation { textWaiter = $0 }
    }
}

/// `seconds` of 16 kHz s16le audio, heard as the microphone gives it.
private func pcm(_ seconds: Double) -> Data {
    Data(count: Int(seconds * 16_000) * 2)
}

@MainActor
struct LiveDictationTests {
    @Test(.timeLimit(.minutes(1))) func liveWordsShowAsSaidAndASendWaitsForTheLastSegmentsFinalWords() async {
        let dictation = Dictation(draft: "Draft:")
        // Heard before the socket opened: it goes up first, in 40 ms frames.
        dictation.source.hear(pcm(0.5), through: 0.5, paused: false)
        await dictation.waitForSocket()
        dictation.source.hear(pcm(0.5), through: 1, paused: false)
        dictation.socket.say(.partial(segment: 0, text: "明日の"))
        #expect(await dictation.shown() == "Draft: 明日の")
        dictation.socket.say(.final(segment: 0, text: "明日の会議を予約して。"))
        #expect(await dictation.shown() == "Draft: 明日の会議を予約して。")
        dictation.socket.say(.partial(segment: 1, text: "资料"))
        #expect(await dictation.shown() == "Draft: 明日の会議を予約して。资料")

        // Enter: the words as shown at once, then the settled ones.
        #expect(await dictation.source.finish() == "Draft: 明日の会議を予約して。资料")
        #expect(dictation.socket.ended)
        #expect(dictation.socket.sent.reduce(0) { $0 + $1.count } == pcm(1).count)
        #expect(dictation.socket.sent.dropLast().allSatisfy { $0.count == LiveDictation.frameBytes })
        let sending = Task { await dictation.source.serverWords(waitForSlot: true) }
        dictation.socket.say(.final(segment: 1, text: "資料は前日までに送ります。"))
        dictation.socket.say(.done)
        #expect(await sending.value == "Draft: 明日の会議を予約して。資料は前日までに送ります。")
        #expect(dictation.probe.requested.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aSegmentWithoutWordsIsNoNewText() async {
        let dictation = Dictation()
        await dictation.waitForSocket()
        // Noise loud enough for a segment: the server settles it without words.
        dictation.socket.say(.final(segment: 0, text: ""))
        dictation.socket.say(.partial(segment: 1, text: "Book the room"))
        #expect(await dictation.shown() == "Book the room")
    }

    @Test(.timeLimit(.minutes(1))) func withoutLiveDictationEveryPauseIsAClipFromTheStart() async {
        let dictation = Dictation(ticket: nil)
        // Before the ticket was refused: kept in the recording.
        dictation.source.hear(pcm(1), through: 3, paused: true)
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0..<3])
        dictation.source.hear(pcm(1), through: 70, paused: false)
        await dictation.probe.waitForRequests(2)
        dictation.probe.reply(0..<3, "first")
        #expect(await dictation.shown() == "first")
        _ = await dictation.source.finish()
        let sending = Task { await dictation.source.serverWords(waitForSlot: true) }
        await dictation.probe.waitForRequests(3)
        dictation.probe.reply(3..<63, "second")
        dictation.probe.reply(63..<70, "tail")
        #expect(await sending.value == "first second tail")
        #expect(dictation.probe.waitingPolicies == [false, false, true])
    }

    @Test(.timeLimit(.minutes(1))) func needingSpeechSilenceIsNeverAClipAndSpeechStillIs() async {
        let dictation = Dictation(ticket: nil, requireSpeechForClips: true)
        // A minute and more of silence, with pauses the room's noise made: nothing to transcribe.
        dictation.source.hear(pcm(1), through: 30, paused: true)
        dictation.source.hear(pcm(1), through: 70, paused: true)
        for _ in 0..<20 { await Task.yield() }
        #expect(dictation.probe.requested.isEmpty)
        // Speech, then its pause: only it is a clip.
        dictation.source.hear(pcm(1), through: 71, paused: false, began: true)
        dictation.source.hear(pcm(1), through: 73, paused: true)
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [70..<73])
        dictation.probe.reply(70..<73, "Open Mail")
        #expect(await dictation.shown() == "Open Mail")
        // More silence, then Enter: still nothing more to transcribe.
        dictation.source.hear(pcm(1), through: 140, paused: true)
        #expect(await dictation.source.serverWords(waitForSlot: true) == "Open Mail")
        #expect(dictation.probe.requested == [70..<73])
    }

    @Test(.timeLimit(.minutes(1))) func needingSpeechASocketLostBeforeItsFirstWordsClipsOnlyFromTheSpeech() async {
        let dictation = Dictation(requireSpeechForClips: true)
        await dictation.waitForSocket()
        // 70 s of silence on a socket that gives no words, then speech, then the socket is lost.
        dictation.source.hear(pcm(1), through: 70, paused: false)
        dictation.source.hear(pcm(1), through: 71, paused: false, began: true)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        // Only the speech, with its short run-up: never the silence before it.
        #expect(dictation.probe.requested == [69.5..<71])
    }

    @Test(.timeLimit(.minutes(1))) func enterBeforeTheFirstWordsAsksTheOpenSocketForThem() async {
        let dictation = Dictation()
        await dictation.waitForSocket()
        dictation.source.hear(pcm(0.5), through: 0.5, paused: false)
        // Enter with the socket up but no words yet: it is asked for its last words, not dropped for clips.
        _ = await dictation.source.finish()
        #expect(dictation.socket.ended)
        #expect(!dictation.socket.cancelled)
        let sending = Task { await dictation.source.serverWords(waitForSlot: true) }
        dictation.socket.say(.final(segment: 0, text: "Open Calendar"))
        dictation.socket.say(.done)
        #expect(await sending.value == "Open Calendar")
        #expect(dictation.probe.requested.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func aSocketThatFailsKeepsItsWordsAndClipsTheRest() async {
        let dictation = Dictation()
        await dictation.waitForSocket()
        dictation.source.hear(pcm(1), through: 4, paused: false)
        dictation.socket.say(.final(segment: 0, text: "Draft a reply."))
        #expect(await dictation.shown() == "Draft a reply.")
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        // From where the socket failed; what it settled stays.
        dictation.source.hear(pcm(1), through: 9, paused: true)
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [4..<9])
        dictation.probe.reply(4..<9, "Then send it.")
        #expect(await dictation.shown() == "Draft a reply. Then send it.")
        #expect(await dictation.source.serverWords(waitForSlot: true) == "Draft a reply. Then send it.")
    }

    @Test(.timeLimit(.minutes(1))) func cancelEndsTheWaitForWords() async {
        let dictation = Dictation()
        await dictation.waitForSocket()
        dictation.socket.say(.partial(segment: 0, text: "half"))
        #expect(await dictation.shown() == "half")
        _ = await dictation.source.finish()
        let sending = Task { await dictation.source.serverWords(waitForSlot: true) }
        dictation.source.stop()
        #expect(await sending.value == nil)
        #expect(dictation.socket.cancelled)
    }

    @Test(.timeLimit(.minutes(1))) func partialWithoutFinalReTranscribesFromSpeechStartAndReplacesPartial() async {
        let dictation = Dictation(requireSpeechForClips: true)
        await dictation.waitForSocket()
        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.socket.say(.partial(segment: 0, text: "Open", utterance: 0))
        #expect(await dictation.shown() == "Open")
        dictation.source.hear(pcm(1), through: 3.5, paused: true)
        // Socket drops before any .final arrives: fallback must re-transcribe from speechStart (0.5..<3.5) and replace "Open".
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0.5..<3.5])
        dictation.probe.reply(0.5..<3.5, "Open Safari")
        #expect(await dictation.source.serverWords(waitForSlot: true) == "Open Safari")
    }

    @Test(.timeLimit(.minutes(1))) func lateFinalBeforeDisconnectStillReTranscribesWholeQccSegment() async {
        let dictation = Dictation(requireSpeechForClips: true)
        await dictation.waitForSocket()
        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.socket.say(.partial(segment: 1, text: "打开日历", utterance: 0))
        #expect(await dictation.shown() == "打开日历")
        dictation.source.hear(pcm(2), through: 4, paused: true)
        // Late final(0) arrives after 4s of audio, then socket disconnects immediately.
        dictation.socket.say(.final(segment: 0, text: "打开", utterance: 0))
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0.5..<4.0])
        dictation.probe.reply(0.5..<4.0, "打开日历")
        #expect(await dictation.source.serverWords(waitForSlot: true) == "打开日历")
    }

    @Test(.timeLimit(.minutes(1))) func partialWithoutLocalBeganStillReTranscribesOnDisconnect() async {
        let dictation = Dictation(requireSpeechForClips: true)
        await dictation.waitForSocket()
        dictation.source.hear(pcm(2), through: 2.5, paused: false)
        dictation.socket.say(.partial(segment: 0, text: "打开", utterance: 0))
        #expect(await dictation.shown() == "打开")
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0..<2.5])
        dictation.probe.reply(0..<2.5, "打开微信")
        #expect(await dictation.source.serverWords(waitForSlot: true) == "打开微信")
    }

    @Test(.timeLimit(.minutes(1))) func pureSilenceWithoutBeganOrPartialNeverTranscribesOnDisconnect() async {
        let dictation = Dictation(requireSpeechForClips: true)
        await dictation.waitForSocket()
        dictation.source.hear(pcm(2), through: 3, paused: true)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        #expect(await dictation.source.serverWords(waitForSlot: true) == "")
        #expect(dictation.probe.requested.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func defaultQuickChatKeepsPartialWhenLateFinalArrivesBeforeDisconnect() async {
        let dictation = Dictation()
        await dictation.waitForSocket()
        dictation.source.hear(pcm(1), through: 2, paused: false)
        dictation.socket.say(.partial(segment: 1, text: "不要发送"))
        #expect(await dictation.shown() == "不要发送")
        dictation.source.hear(pcm(2), through: 4, paused: true)
        dictation.socket.say(.final(segment: 0, text: "写好邮件"))
        #expect(await dictation.shown() == "写好邮件不要发送")
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        let words = await dictation.source.serverWords(waitForSlot: true)
        #expect(words?.contains("不要发送") == true)
        #expect(words?.contains("写好邮件") == true)
    }

    @Test(.timeLimit(.minutes(1))) func continuousQccFallbackOnlyClipsUnfinalizedSecondSentenceAndNeverDuplicatesFirst() async {
        let dictation = Dictation(requireSpeechForClips: true)
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel()
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        // Sentence 1: spoken, paused, finalized and delivered.
        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.partial(segment: 0, text: "Open", utterance: 0))
        dictation.source.hear(pcm(1.5), through: 3.5, paused: true)
        dictation.source.onSpeech?(.paused)
        dictation.socket.say(.final(segment: 0, text: "Open Safari", utterance: 0))
        dictation.socket.say(.utteranceDone(utterance: 0))
        for _ in 0..<20 { await Task.yield() }
        let afterFirst = events.compactMap { if case let .cuaSubmit(_, text, _, _) = $0 { text } else { nil } }
        #expect(afterFirst == ["Open Safari"])
        #expect(dictation.socket.cuts == [0])

        // Sentence 2: spoken, partial arrives, paused, then socket drops before final.
        dictation.source.hear(pcm(1), through: 4.5, paused: false)
        dictation.source.hear(pcm(1), through: 5.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.partial(segment: 1, text: "Open", utterance: 1))
        dictation.source.hear(pcm(1.5), through: 7, paused: true)
        dictation.source.onSpeech?(.paused)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)

        // Only Sentence 2's audio (4.0..<7.0) is clipped; Sentence 1 (0.5..<3.5) is never re-transcribed.
        #expect(dictation.probe.requested == [4.0..<7.0])
        dictation.probe.reply(4.0..<7.0, "Open Mail")
        for _ in 0..<20 { await Task.yield() }
        let submitted = events.compactMap { if case let .cuaSubmit(_, text, _, _) = $0 { text } else { nil } }
        #expect(submitted == ["Open Safari", "Open Mail"])
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func audioEngineConfigurationChangeReconfiguresWithoutDroppingSocketAndCleansUpOnStop() async {
        @MainActor final class ConfigState {
            var reconfigurations = 0
            var shouldFail = false
        }
        let state = ConfigState()
        let dictation = Dictation(
            requireSpeechForClips: true,
            reconfigureMicrophone: {
                state.reconfigurations += 1
                if state.shouldFail { throw SpeechFailure.unavailable }
            }
        )
        var failures: [SpeechFailure] = []
        dictation.source.onFailure = { failures.append($0) }
        await dictation.waitForSocket()

        // Route change succeeds: tap/engine reconfigured, socket stays open, words continue.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: dictation.source.audioEngine)
        #expect(state.reconfigurations == 1)
        #expect(failures.isEmpty)
        #expect(!dictation.socket.cancelled)
        dictation.socket.say(.final(segment: 0, text: "Still listening", utterance: 0))
        #expect(await dictation.shown() == "Still listening")

        // Route change fails: reports unavailable and stops socket.
        state.shouldFail = true
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: dictation.source.audioEngine)
        #expect(state.reconfigurations == 2)
        #expect(failures == [.unavailable])
        #expect(dictation.socket.cancelled)

        // After stop, observer is removed and further notifications are ignored.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: dictation.source.audioEngine)
        #expect(state.reconfigurations == 2)
    }

    @Test(.timeLimit(.minutes(1))) func finalBeforePauseThenNextBeganThenUnavailableNeverResendsFirst() async {
        @MainActor final class AppBox { var app: String? = "Mail" }
        let dictation = Dictation(requireSpeechForClips: true)
        let box = AppBox()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            frontmostApp: { box.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        // A: final arrives before pause; server replies utterance_done after cut(0).
        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.final(segment: 0, text: "Open Notes", utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        dictation.source.hear(pcm(1.5), through: 3.5, paused: true)
        dictation.source.onSpeech?(.paused)
        dictation.socket.say(.utteranceDone(utterance: 0))
        for _ in 0..<10 { await Task.yield() }

        // B begins in Finder, then socket disconnects before pause.
        box.app = "Finder"
        dictation.source.hear(pcm(1), through: 4.5, paused: false)
        dictation.source.hear(pcm(1), through: 5.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.source.hear(pcm(1), through: 6.5, paused: false)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)

        // Only B (4.0..<6.5) is clipped; A (0.5..<3.5) is already retired.
        #expect(dictation.probe.requested == [4.0..<6.5])
        dictation.source.hear(pcm(0.5), through: 7.0, paused: true)
        dictation.source.onSpeech?(.paused)
        await dictation.probe.waitForRequests(2)
        dictation.probe.reply(4.0..<6.5, "Open")
        dictation.probe.reply(6.5..<7.0, "Finder")
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 2)
        #expect(pairs[0].0 == "Open Notes" && pairs[0].1 == "Mail")
        #expect(pairs[1].0 == "Open Finder" && pairs[1].1 == "Finder")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func partialAThenPauseBThenFinalAThenUnavailableNeverDropsB() async {
        @MainActor final class AppBox { var app: String? = "Mail" }
        let dictation = Dictation(requireSpeechForClips: true)
        let box = AppBox()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            frontmostApp: { box.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.partial(segment: 0, text: "Open", utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        dictation.source.hear(pcm(1.5), through: 3.5, paused: true)
        dictation.source.onSpeech?(.paused)

        box.app = "Finder"
        dictation.source.hear(pcm(1), through: 4.5, paused: false)
        dictation.source.hear(pcm(1), through: 5.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.source.hear(pcm(1.5), through: 7.0, paused: true)
        dictation.source.onSpeech?(.paused)

        // A's final and utterance_done arrive after B paused, then socket disconnects.
        dictation.socket.say(.final(segment: 0, text: "Open Notes", utterance: 0))
        dictation.socket.say(.utteranceDone(utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)

        #expect(dictation.probe.requested == [4.0..<7.0])
        dictation.probe.reply(4.0..<7.0, "Open Finder")
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 2)
        #expect(pairs[0].0 == "Open Notes" && pairs[0].1 == "Mail")
        #expect(pairs[1].0 == "Open Finder" && pairs[1].1 == "Finder")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func fastSettleTimeoutSendsAThenUnavailableNeverReclipsAOrDropsB() async {
        @MainActor final class Harness {
            var app: String? = "Mail"
            var now: TimeInterval = 0
            var due: [(at: TimeInterval, id: Int, work: @MainActor () -> Void)] = []
            var nextId = 0
        }
        let dictation = Dictation(requireSpeechForClips: true)
        let harness = Harness()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            schedule: { seconds, work in
                harness.nextId += 1
                let id = harness.nextId
                harness.due.append((harness.now + seconds, id, work))
                return { harness.due.removeAll { $0.id == id } }
            },
            now: { harness.now },
            frontmostApp: { harness.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.partial(segment: 0, text: "Open Notes", utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        dictation.source.hear(pcm(1.5), through: 3.5, paused: true)
        dictation.source.onSpeech?(.paused)

        // Fire 2.0 s fastSettleLimit for A.
        harness.now = QuickCuaController.fastSettleLimit
        while let idx = harness.due.indices.filter({ harness.due[$0].at <= harness.now }).min(by: { harness.due[$0].at < harness.due[$1].at }) {
            let item = harness.due.remove(at: idx)
            item.work()
        }

        // B is spoken in Finder, then socket disconnects.
        harness.app = "Finder"
        dictation.source.hear(pcm(1), through: 4.5, paused: false)
        dictation.source.hear(pcm(1), through: 5.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.partial(segment: 1, text: "Open", utterance: 1))
        for _ in 0..<10 { await Task.yield() }
        dictation.source.hear(pcm(1.5), through: 7.0, paused: true)
        dictation.source.onSpeech?(.paused)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)

        // A was retired on 2.0 s timeout, so only B is clipped.
        #expect(dictation.probe.requested == [4.0..<7.0])
        dictation.probe.reply(4.0..<7.0, "Open Finder")
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 2)
        #expect(pairs[0].0 == "Open Notes" && pairs[0].1 == "Mail")
        #expect(pairs[1].0 == "Open Finder" && pairs[1].1 == "Finder")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func offlineClipOutOfOrderCompletionStillDeliversFifoWithOriginalActiveApp() async {
        @MainActor final class AppBox { var app: String? = "Mail" }
        let dictation = Dictation(ticket: nil, requireSpeechForClips: true)
        let box = AppBox()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            frontmostApp: { box.app }
        )
        controller.summon(epoch: 1)
        for _ in 0..<10 { await Task.yield() }

        // A in Mail.
        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.source.hear(pcm(1.5), through: 3.5, paused: true)
        dictation.source.onSpeech?(.paused)

        // B in Finder.
        box.app = "Finder"
        dictation.source.hear(pcm(1), through: 4.5, paused: false)
        dictation.source.hear(pcm(1), through: 5.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.source.hear(pcm(1.5), through: 7.0, paused: true)
        dictation.source.onSpeech?(.paused)

        await dictation.probe.waitForRequests(2)
        #expect(dictation.probe.requested == [0.5..<3.5, 4.0..<7.0])

        // B completes BEFORE A: must wait in FIFO and bind strictly to Finder, while A binds to Mail.
        dictation.probe.reply(4.0..<7.0, "Open Finder")
        for _ in 0..<10 { await Task.yield() }
        // Each speech start warms, and so does A's pause; B's pause does not while A, before it, still settles.
        #expect(events == Array(repeating: HostEvent.cuaWarm(epoch: 1), count: 3))
        dictation.probe.reply(0.5..<3.5, "Open Mail")
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 2)
        #expect(pairs[0].0 == "Open Mail" && pairs[0].1 == "Mail")
        #expect(pairs[1].0 == "Open Finder" && pairs[1].1 == "Finder")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func audioRouteChangePreservesSpeechPauseStateThroughRealMicrophoneTap() async throws {
        @MainActor final class TapBox {
            var tap: MicrophoneTap!
            var dictation: Dictation!
        }
        let box = TapBox()
        let outFormat = try #require(AVAudioFormat(standardFormatWithSampleRate: 16_000, channels: 1))
        let inFormat1 = try #require(AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1))
        let inFormat2 = try #require(AVAudioFormat(standardFormatWithSampleRate: 24_000, channels: 1))
        let recording = Recording(format: outFormat)
        var events: [HostEvent] = []
        let makeTap: @MainActor (AVAudioFormat) throws -> MicrophoneTap = { inFormat in
            let converter = try #require(AVAudioConverter(from: inFormat, to: outFormat))
            let source = box.dictation.source!
            return MicrophoneTap(
                converter: converter,
                format: outFormat,
                recording: recording,
                pauseDetector: source.pauseDetector,
                initialFrames: recording.frameCount,
                heard: { _, pcm, time, edge in
                    Task { @MainActor in
                        source.hear(pcm, through: time, paused: edge == .paused, began: edge == .began)
                        if let edge { source.onSpeech?(edge) }
                    }
                }
            )
        }
        box.dictation = Dictation(
            requireSpeechForClips: true,
            reconfigureMicrophone: { box.tap = try makeTap(inFormat2) }
        )
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in box.dictation.source },
            panel: QuickCuaPanel()
        )
        controller.summon(epoch: 1)
        await box.dictation.waitForSocket()
        box.tap = try makeTap(inFormat1)

        func makeBuffer(format: AVAudioFormat, seconds: Double, amplitude: Float) throws -> AVAudioPCMBuffer {
            let frames = AVAudioFrameCount((format.sampleRate * seconds).rounded())
            let buf = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames)!
            buf.frameLength = frames
            let ch = try #require(buf.floatChannelData?[0])
            for i in 0..<Int(frames) { ch[i] = amplitude }
            return buf
        }

        // Baseline quiet then loud speech on tap #1 (48 kHz) → triggers .began.
        box.tap.process(try makeBuffer(format: inFormat1, seconds: 0.2, amplitude: 0.001))
        box.tap.process(try makeBuffer(format: inFormat1, seconds: 0.3, amplitude: 0.1))
        box.dictation.socket.say(.final(segment: 0, text: "Open Safari", utterance: 0))
        for _ in 0..<10 { await Task.yield() }

        // Route change swaps to tap #2 (24 kHz) while keeping LiveDictation's PauseDetector state.
        NotificationCenter.default.post(name: .AVAudioEngineConfigurationChange, object: box.dictation.source.audioEngine)

        // 0.90 s of quiet on tap #2 must trigger .paused and submit "Open Safari" once utterance_done arrives.
        for _ in 0..<9 {
            box.tap.process(try makeBuffer(format: inFormat2, seconds: 0.1, amplitude: 0.001))
        }
        for _ in 0..<10 { await Task.yield() }
        box.dictation.socket.say(.utteranceDone(utterance: 0))
        for _ in 0..<20 { await Task.yield() }
        let submitted = events.compactMap { if case let .cuaSubmit(_, text, _, _) = $0 { text } else { nil } }
        #expect(submitted == ["Open Safari"])
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func midSpeechDisconnectPrefixClipWaitsForPauseAndTailClip() async {
        @MainActor final class AppBox { var app: String? = "Mail" }
        let dictation = Dictation(requireSpeechForClips: true)
        let box = AppBox()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            frontmostApp: { box.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        // Speech starts, socket drops mid-speech at 1.5 s; prefix clip replies BEFORE pause.
        dictation.source.hear(pcm(0.5), through: 0.5, paused: false)
        dictation.source.hear(pcm(1.0), through: 1.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0.0..<1.5])
        dictation.probe.reply(0.0..<1.5, "Open")
        for _ in 0..<10 { await Task.yield() }
        // Prefix clip must NOT finalize or submit before pause.
        #expect(events == [.cuaWarm(epoch: 1)])

        // User finishes speaking and pauses at 3.0 s; tail clip completes -> full sentence submits.
        dictation.source.hear(pcm(1.5), through: 3.0, paused: true)
        dictation.source.onSpeech?(.paused)
        await dictation.probe.waitForRequests(2)
        #expect(dictation.probe.requested == [0.0..<1.5, 1.5..<3.0])
        dictation.probe.reply(1.5..<3.0, "Calendar")
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 1)
        #expect(pairs[0].0 == "Open Calendar" && pairs[0].1 == "Mail")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func nilClipFallbackPreservesLivePartialWords() async {
        @MainActor final class AppBox { var app: String? = "Mail" }
        let dictation = Dictation(requireSpeechForClips: true)
        let box = AppBox()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            frontmostApp: { box.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.partial(segment: 0, text: "Open Mail", utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        dictation.source.hear(pcm(1.5), through: 3.5, paused: true)
        dictation.source.onSpeech?(.paused)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        // Clip transcription fails (returns nil): preserved live partial "Open Mail" is submitted.
        dictation.probe.reply(0.5..<3.5, nil)
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 1)
        #expect(pairs[0].0 == "Open Mail" && pairs[0].1 == "Mail")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func livePartialWithoutLocalBeganSubmitsAfterFallbackViaTextPause() async {
        @MainActor final class Harness {
            var now: TimeInterval = 0
            var due: [(at: TimeInterval, id: Int, work: @MainActor () -> Void)] = []
            var nextId = 0
        }
        let dictation = Dictation(requireSpeechForClips: true)
        let harness = Harness()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            schedule: { seconds, work in
                harness.nextId += 1
                let id = harness.nextId
                harness.due.append((harness.now + seconds, id, work))
                return { harness.due.removeAll { $0.id == id } }
            },
            now: { harness.now }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        // No local .began: only live partial, then socket disconnects and clip succeeds.
        dictation.source.hear(pcm(2.5), through: 2.5, paused: false)
        dictation.socket.say(.partial(segment: 0, text: "Open", utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0.0..<2.5])
        dictation.probe.reply(0.0..<2.5, "Open Mail")
        for _ in 0..<10 { await Task.yield() }

        // 2.5 s textPause seals the open slot and submits "Open Mail".
        harness.now = QuickCuaController.textPause
        while let idx = harness.due.indices.filter({ harness.due[$0].at <= harness.now }).min(by: { harness.due[$0].at < harness.due[$1].at }) {
            let item = harness.due.remove(at: idx)
            item.work()
        }
        for _ in 0..<20 { await Task.yield() }
        let submitted = events.compactMap { if case let .cuaSubmit(_, text, _, _) = $0 { text } else { nil } }
        #expect(submitted == ["Open Mail"])
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func multiSegmentUtteranceWaitsForUtteranceDoneBeforeSubmitting() async {
        @MainActor final class AppBox { var app: String? = "Mail" }
        let dictation = Dictation(requireSpeechForClips: true)
        let box = AppBox()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            frontmostApp: { box.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.source.hear(pcm(2), through: 4, paused: true)
        dictation.source.onSpeech?(.paused)

        // First final arrives for utterance 0: must NOT submit yet before utterance_done(0).
        dictation.socket.say(.final(segment: 0, text: "Open", utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        let firstDraft: [HostEvent] = [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1), .cuaWarm(epoch: 1, draft: "Open")]
        #expect(events == firstDraft)

        // Second final arrives 0.1 s later for the same utterance 0, followed by utterance_done(0).
        dictation.socket.say(.final(segment: 1, text: "Calendar", utterance: 0))
        for _ in 0..<10 { await Task.yield() }
        #expect(events == firstDraft + [.cuaWarm(epoch: 1, draft: "Open Calendar")])
        dictation.socket.say(.utteranceDone(utterance: 0))
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 1)
        #expect(pairs[0].0 == "Open Calendar" && pairs[0].1 == "Mail")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func lateFinalForRetiredUtteranceNeverTriggersClipOnSubsequentSilence() async {
        let dictation = Dictation(requireSpeechForClips: true)
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel()
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        // Utterance 0 completes and retires.
        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.source.hear(pcm(1), through: 3, paused: true)
        dictation.source.onSpeech?(.paused)
        dictation.socket.say(.final(segment: 0, text: "Open Mail", utterance: 0))
        dictation.socket.say(.utteranceDone(utterance: 0))
        for _ in 0..<20 { await Task.yield() }

        // Late frame for already-retired utterance 0 arrives during 2 s of pure silence, then socket drops.
        dictation.socket.say(.final(segment: 1, text: "late", utterance: 0))
        dictation.source.hear(pcm(2), through: 5, paused: false)
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        for _ in 0..<20 { await Task.yield() }

        // Pure silence for utterance 1 must NEVER be clipped or transcribed.
        #expect(dictation.probe.requested.isEmpty)
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func prefixNilAndTailSuccessSubmitFullSentenceInBothCompletionOrders() async {
        for tailFirst in [false, true] {
            @MainActor final class AppBox { var app: String? = "Mail" }
            let dictation = Dictation(requireSpeechForClips: true)
            let box = AppBox()
            var events: [HostEvent] = []
            let controller = QuickCuaController(
                emit: { events.append($0) },
                makeSource: { _, _ in dictation.source },
                panel: QuickCuaPanel(),
                frontmostApp: { box.app }
            )
            controller.summon(epoch: 1)
            await dictation.waitForSocket()

            dictation.source.hear(pcm(0.5), through: 0.5, paused: false)
            dictation.source.hear(pcm(1.0), through: 1.5, paused: false, began: true)
            dictation.source.onSpeech?(.began)
            dictation.socket.say(.partial(segment: 0, text: "Open", utterance: 0))
            for _ in 0..<10 { await Task.yield() }

            // Mid-speech disconnect at 1.5 s cuts prefix clip 0.0..<1.5; pause at 3.0 s cuts tail clip 1.5..<3.0.
            dictation.socket.say(.unavailable)
            await dictation.socket.waitForCancel()
            await dictation.probe.waitForRequests(1)
            dictation.source.hear(pcm(1.5), through: 3.0, paused: true)
            dictation.source.onSpeech?(.paused)
            await dictation.probe.waitForRequests(2)
            #expect(dictation.probe.requested == [0.0..<1.5, 1.5..<3.0])

            if tailFirst {
                dictation.probe.reply(1.5..<3.0, "Calendar")
                for _ in 0..<10 { await Task.yield() }
                dictation.probe.reply(0.0..<1.5, nil)
            } else {
                dictation.probe.reply(0.0..<1.5, nil)
                for _ in 0..<10 { await Task.yield() }
                dictation.probe.reply(1.5..<3.0, "Calendar")
            }
            for _ in 0..<20 { await Task.yield() }
            let pairs = events.compactMap { e -> (String, String?)? in
                if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
            }
            #expect(pairs.count == 1)
            #expect(pairs[0].0 == "Open Calendar" && pairs[0].1 == "Mail")
            controller.close()
        }
    }

    @Test(.timeLimit(.minutes(1))) func legacyServerWithoutUtteranceFieldFallsBackToClips() async {
        let dictation = Dictation(requireSpeechForClips: true)
        await dictation.waitForSocket()
        dictation.source.hear(pcm(1), through: 1, paused: false)
        dictation.source.hear(pcm(1), through: 2, paused: false, began: true)
        // Legacy server omits "utterance" field: continuous QCC immediately falls back to clips.
        dictation.socket.say(.partial(segment: 0, text: "Open"))
        await dictation.socket.waitForCancel()
        #expect(dictation.source.isClipFallbackActive)
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0.5..<2.0])
    }

    @Test(.timeLimit(.minutes(1))) func longUtteranceOver60sDisconnectUsesLiveFallbackAsWholeGroupWithoutDuplication() async {
        @MainActor final class AppBox { var app: String? = "Mail" }
        let dictation = Dictation(requireSpeechForClips: true)
        let box = AppBox()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            frontmostApp: { box.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        // 65.8 s single utterance paused before disconnect: live words cover the whole utterance.
        dictation.source.hear(pcm(0.5), through: 0.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.final(segment: 0, text: "Open the", utterance: 0))
        dictation.socket.say(.partial(segment: 1, text: "Calendar", utterance: 0))
        dictation.source.hear(pcm(1.0), through: 65.8, paused: true)
        dictation.source.onSpeech?(.paused)
        for _ in 0..<10 { await Task.yield() }

        // Disconnect splits the 65.8 s pre-disconnect audio into two clips: 0..<60 and 60..<65.8.
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(2)
        #expect(dictation.probe.requested == [0.0..<60.0, 60.0..<65.8])

        // First clip fails (nil), second clip returns "Calendar": whole pre-disconnect group falls back
        // to liveFallbackPrefix ("Open the Calendar") with zero duplicate "Calendar".
        dictation.probe.reply(0.0..<60.0, nil)
        dictation.probe.reply(60.0..<65.8, "Calendar")
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 1)
        #expect(pairs[0].0 == "Open the Calendar" && pairs[0].1 == "Mail")
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func legacyServerWithoutUtteranceOrLocalBeganClipsFirstUtteranceViaTextPause() async {
        @MainActor final class Harness {
            var now: TimeInterval = 0
            var due: [(at: TimeInterval, id: Int, work: @MainActor () -> Void)] = []
            var nextId = 0
        }
        let dictation = Dictation(requireSpeechForClips: true)
        let harness = Harness()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            schedule: { seconds, work in
                harness.nextId += 1
                let id = harness.nextId
                harness.due.append((harness.now + seconds, id, work))
                return { harness.due.removeAll { $0.id == id } }
            },
            now: { harness.now }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        // No local .began; legacy server sends a non-empty final without "utterance".
        dictation.source.hear(pcm(2.0), through: 2.0, paused: false)
        dictation.socket.say(.final(segment: 0, text: "legacy words"))
        await dictation.socket.waitForCancel()
        #expect(dictation.source.isClipFallbackActive)
        await dictation.probe.waitForRequests(1)
        #expect(dictation.probe.requested == [0.0..<2.0])

        // Clip returns the authoritative words (never adopting the legacy server's text), and 2.5 s textPause submits it.
        dictation.probe.reply(0.0..<2.0, "Open Mail")
        for _ in 0..<10 { await Task.yield() }
        harness.now = QuickCuaController.textPause
        while let idx = harness.due.indices.filter({ harness.due[$0].at <= harness.now }).min(by: { harness.due[$0].at < harness.due[$1].at }) {
            let item = harness.due.remove(at: idx)
            item.work()
        }
        for _ in 0..<20 { await Task.yield() }
        let submitted = events.compactMap { if case let .cuaSubmit(_, text, _, _) = $0 { text } else { nil } }
        #expect(submitted == ["Open Mail"])
        controller.close()
    }

    @Test(.timeLimit(.minutes(1))) func prefixClipNilBeforeDeadlinePreservesLivePrefixWhenTailClipTimesOut() async {
        @MainActor final class Harness {
            var app: String? = "Mail"
            var now: TimeInterval = 0
            var due: [(at: TimeInterval, id: Int, work: @MainActor () -> Void)] = []
            var nextId = 0
        }
        let dictation = Dictation(requireSpeechForClips: true)
        let harness = Harness()
        var events: [HostEvent] = []
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in dictation.source },
            panel: QuickCuaPanel(),
            schedule: { seconds, work in
                harness.nextId += 1
                let id = harness.nextId
                harness.due.append((harness.now + seconds, id, work))
                return { harness.due.removeAll { $0.id == id } }
            },
            now: { harness.now },
            frontmostApp: { harness.app }
        )
        controller.summon(epoch: 1)
        await dictation.waitForSocket()

        dictation.source.hear(pcm(0.5), through: 0.5, paused: false)
        dictation.source.hear(pcm(1.0), through: 1.5, paused: false, began: true)
        dictation.source.onSpeech?(.began)
        dictation.socket.say(.partial(segment: 0, text: "Open", utterance: 0))
        for _ in 0..<10 { await Task.yield() }

        // Mid-speech disconnect at 1.5 s cuts prefix clip 0.0..<1.5; pause at 3.0 s cuts tail clip 1.5..<3.0.
        dictation.socket.say(.unavailable)
        await dictation.socket.waitForCancel()
        await dictation.probe.waitForRequests(1)
        dictation.source.hear(pcm(1.5), through: 3.0, paused: true)
        dictation.source.onSpeech?(.paused)
        await dictation.probe.waitForRequests(2)

        // Prefix clip returns nil while tail clip hangs past the 3.5 s settle deadline.
        dictation.probe.reply(0.0..<1.5, nil)
        for _ in 0..<10 { await Task.yield() }
        harness.now = QuickCuaController.settleLimit
        while let idx = harness.due.indices.filter({ harness.due[$0].at <= harness.now }).min(by: { harness.due[$0].at < harness.due[$1].at }) {
            let item = harness.due.remove(at: idx)
            item.work()
        }
        for _ in 0..<20 { await Task.yield() }
        let pairs = events.compactMap { e -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = e { (text, app) } else { nil }
        }
        #expect(pairs.count == 1)
        #expect(pairs[0].0 == "Open" && pairs[0].1 == "Mail")

        // Late tail clip arriving after the 3.5 s deadline must not submit again.
        dictation.probe.reply(1.5..<3.0, "Calendar")
        for _ in 0..<20 { await Task.yield() }
        let afterLate = events.compactMap { if case let .cuaSubmit(_, text, _, _) = $0 { text } else { nil } }
        #expect(afterLate == ["Open"])
        controller.close()
    }
}

/// A microphone that turns on only once released, logging each on and off from the audio queue.
private final class GatedMicrophone: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [String] = []
    private let gate = DispatchSemaphore(value: 0)
    private let entered = DispatchSemaphore(value: 0)
    private let stopped = DispatchSemaphore(value: 0)
    private(set) var queue: MicrophoneQueue!

    init() {
        queue = MicrophoneQueue(device: (
            start: { [self] _ in
                entered.signal()
                gate.wait()
                lock.withLock { entries.append("on") }
            },
            stop: { [self] in
                lock.withLock { entries.append("off") }
                stopped.signal()
            }
        ))
    }

    var log: [String] { lock.withLock { entries } }
    func release() { gate.signal() }
    func starting() async { await Self.wait(entered) }
    func turnedOff() async { await Self.wait(stopped) }

    private static func wait(_ semaphore: DispatchSemaphore) async {
        await withCheckedContinuation { done in
            DispatchQueue.global().async {
                semaphore.wait()
                done.resume()
            }
        }
    }
}

@MainActor
struct MicrophoneQueueTests {
    @Test(.timeLimit(.minutes(1))) func aStopWhileTheMicrophoneStartsTurnsItOffAndTheStartReportsNothing() async throws {
        let microphone = GatedMicrophone()
        let starting = Task { try await microphone.queue.start { _ in nil } }
        await microphone.starting()
        microphone.queue.stop()
        microphone.release()
        #expect(try await starting.value == false)
        await microphone.turnedOff()
        #expect(microphone.log == ["on", "off"])
        // A route change after the stop leaves the microphone off.
        #expect(try await microphone.queue.start({ _ in nil }, again: true) == false)
        #expect(microphone.log == ["on", "off"])
    }

    @Test(.timeLimit(.minutes(1))) func theTicketIsAskedWhileTheMicrophoneStartsAndACancelLeavesBothUnused() async {
        @MainActor final class Asked {
            var tickets = 0
            var connects = 0
        }
        let microphone = GatedMicrophone()
        let asked = Asked()
        let source = LiveDictation(
            draft: "",
            ticket: {
                asked.tickets += 1
                return DictationTicket(url: "wss://comma.test/v1/comma/dictation", ticket: "t")
            },
            transcribe: { _, _ in nil },
            connect: { _ in
                asked.connects += 1
                return nil
            },
            microphone: microphone.queue,
            microphoneAllowed: { true }
        )
        var failures: [SpeechFailure] = []
        source.onFailure = { failures.append($0) }
        source.start()
        await microphone.starting()
        for _ in 0..<20 { await Task.yield() }
        #expect(asked.tickets == 1)
        source.stop()
        microphone.release()
        await microphone.turnedOff()
        for _ in 0..<20 { await Task.yield() }
        #expect(microphone.log == ["on", "off"])
        #expect(asked.connects == 0)
        #expect(failures.isEmpty)
    }

    @Test(.timeLimit(.minutes(1))) func liveControlAudioAsksNoTicketAndNothingIsHeardOnceStopped() async {
        @MainActor final class Heard {
            var tickets = 0
            var pcm: [(Int, SpeechEdge?)] = []
        }
        let microphone = GatedMicrophone()
        let heard = Heard()
        let source = LiveDictation(
            draft: "",
            ticket: {
                heard.tickets += 1
                return nil
            },
            transcribe: { _, _ in "words for silence" },
            requireSpeechForClips: true,
            microphone: microphone.queue,
            microphoneAllowed: { true }
        )
        source.onPCM = { heard.pcm.append(($0.count, $1)) }
        source.start()
        await microphone.starting()
        microphone.release()
        for _ in 0..<20 { await Task.yield() }
        source.hear(Data(count: 640), through: 0.02, paused: false, began: true)
        source.hear(Data(count: 320), through: 0.03, paused: false)
        source.hear(Data(count: 320), through: 0.04, paused: true)
        #expect(heard.pcm.map(\.0) == [640, 320, 320])
        #expect(heard.pcm.map(\.1) == [.began, nil, .paused])
        // Neither live dictation nor its clips: no ticket, no fallback.
        #expect(heard.tickets == 0)
        #expect(!source.isClipFallbackActive)
        source.stop()
        source.hear(Data(count: 640), through: 0.06, paused: false, began: true)
        #expect(heard.pcm.count == 3)
        await microphone.turnedOff()
        #expect(microphone.log == ["on", "off"])
    }
}
