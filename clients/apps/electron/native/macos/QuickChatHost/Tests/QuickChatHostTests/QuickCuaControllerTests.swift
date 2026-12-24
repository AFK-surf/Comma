import AppKit
import Carbon.HIToolbox
import QuickChatCore
import Testing

@testable import QuickChatHost

/// What happened to the pointers, in order.
private final class PointerLog: @unchecked Sendable {
    var entries: [String] = []
}

/// Never ordered onto a screen, and watches no keys.
private final class OffscreenPanel: QuickCuaPanel {
    var orderedOut = 0
    var watchedModes: [Bool] = []
    override func orderFrontRegardless() {}
    override func orderOut(_ sender: Any?) { orderedOut += 1 }
    override func watch(skydive: Bool = false) { watchedModes.append(skydive) }
    override func unwatchEscape() {}
    var pointers = 0
    var log: PointerLog?
    /// Comma's pointer as last shown.
    var pointerLayer: CALayer?
    override var pointerPlace: (point: CGPoint, screen: CGRect) { (CGPoint(x: 700, y: 500), CGRect(x: 0, y: 0, width: 1440, height: 900)) }
    override func showPointer(_ layer: CALayer, over screen: CGRect) {
        pointers += 1
        pointerLayer = layer
        log?.entries.append("enter")
    }

    override func hidePointer() { log?.entries.append("away") }
}

/// Time that moves only when a test says.
@MainActor
private final class Clock {
    private(set) var now: TimeInterval = 0
    private var due: [(at: TimeInterval, id: Int, work: @MainActor () -> Void)] = []
    private var next = 0

    lazy var schedule: QuickCuaController.Schedule = { [unowned self] seconds, work in
        next += 1
        let id = next
        due.append((now + seconds, id, work))
        return { [weak self] in self?.due.removeAll { $0.id == id } }
    }

    func advance(to time: TimeInterval) {
        while let index = due.indices.filter({ due[$0].at <= time }).min(by: { due[$0].at < due[$1].at }) {
            let item = due.remove(at: index)
            now = item.at
            item.work()
        }
        now = time
    }

    /// Simulates a delayed main-queue timer firing at `time` even when scheduled earlier.
    func advanceDelayed(to time: TimeInterval) {
        now = time
        while let index = due.indices.filter({ due[$0].at <= time }).min(by: { due[$0].at < due[$1].at }) {
            let item = due.remove(at: index)
            item.work()
        }
    }
}

@MainActor
private final class Speech: TranscriptSource {
    var onText: ((String) -> Void)?
    var onPieces: (([DictationPiece]) -> Void)?
    var onLevel: ((CGFloat) -> Void)?
    var onSpeech: ((SpeechEdge) -> Void)?
    var onFailure: ((SpeechFailure) -> Void)?
    var onPCM: ((Data, SpeechEdge?) -> Void)?
    var liveAudio = false
    var text: String {
        pieces.keys.sorted().compactMap { key in
            let value = pieces[key]!.text.trimmingCharacters(in: .whitespacesAndNewlines)
            return value.isEmpty ? nil : value
        }.joined(separator: " ")
    }

    let draft = ""
    let audio: Data? = nil
    var isClipFallbackActive = false
    var stopped = false
    var sealCount = 0
    private var pieces: [Int: DictationPiece] = [:]
    private var activeIndex: Int?
    private var nextPieceIndex = 0
    private var currentUtterance = 0

    func start() {}
    func stop() { stopped = true }
    func finish() async -> String { text }
    func serverWords(waitForSlot: Bool) async -> String? { stopped ? nil : text }

    func sealCurrentUtterance() -> Int? {
        sealCount += 1
        let id = currentUtterance
        currentUtterance += 1
        return id
    }

    private func emitPieces() {
        let ordered = pieces.keys.sorted().map { pieces[$0]! }
        onPieces?(ordered)
        onText?(text)
    }

    @discardableResult
    func partial(_ index: Int, _ words: String, utterance: Int? = nil) -> Int {
        nextPieceIndex = max(nextPieceIndex, index + 1)
        activeIndex = index
        pieces[index] = DictationPiece(index: index, text: words, isFinal: false, slotId: utterance ?? currentUtterance)
        emitPieces()
        return index
    }

    func final(_ index: Int, _ words: String, utterance: Int? = nil) {
        nextPieceIndex = max(nextPieceIndex, index + 1)
        let slot = utterance ?? pieces[index]?.slotId ?? currentUtterance
        pieces[index] = DictationPiece(index: index, text: words, isFinal: true, slotId: slot)
        if activeIndex == index { activeIndex = nil }
        emitPieces()
    }

    /// The words as shown while they are spoken.
    @discardableResult
    func say(_ words: String) -> Int {
        onSpeech?(.began)
        let index = nextPieceIndex
        return partial(index, words)
    }

    /// New words shown, with no speech heard here.
    @discardableResult
    func write(_ words: String) -> Int {
        let index = activeIndex ?? nextPieceIndex
        return partial(index, words)
    }

    /// The server's settled words for the active piece (or a new piece if none was partial).
    func settle(_ words: String?) {
        let index = activeIndex ?? nextPieceIndex
        final(index, words ?? "")
    }
}

@MainActor
private final class Overlay {
    let panel = OffscreenPanel()
    let clock = Clock()
    let log = PointerLog()
    var reduced = false
    /// Daemon processes that ended, those whose end is watched (its word to give), and watches stopped.
    var dead: Set<Int32> = []
    var exits: [Int32: @MainActor () -> Void] = [:]
    var unwatched: [Int32] = []
    var activeApp: String?
    var daemonStops = 0
    var events: [HostEvent] = []
    var sources: [Speech] = []
    lazy var controller = QuickCuaController(
        emit: { [unowned self] in events.append($0) },
        makeSource: { [unowned self] _, liveAudio in
            let speech = Speech()
            speech.liveAudio = liveAudio
            sources.append(speech)
            return speech
        },
        panel: panel,
        schedule: clock.schedule,
        now: { [unowned self] in clock.now },
        reduceMotion: { [unowned self] in reduced },
        isProcessAlive: { [unowned self] in !dead.contains($0) },
        watchProcessExit: { [unowned self] pid, exited in
            exits[pid] = exited
            return { [weak self] in self?.unwatched.append(pid) }
        },
        notifyDaemonStop: { [unowned self] in daemonStops += 1 },
        frontmostApp: { [unowned self] in activeApp }
    )

    init() {
        panel.log = log
    }

    /// What happened to the pointers since the last look.
    func pointerEvents() -> [String] {
        defer { log.entries = [] }
        return log.entries
    }

    var dismissals: Int { events.count { if case .cuaDismiss = $0 { true } else { false } } }
    var stops: Int { events.count { if case .cuaStop = $0 { true } else { false } } }
    var said: [String] {
        events.compactMap { if case let .cuaSubmit(_, text, _, _) = $0 { text } else { nil } }
    }

    var listening: Speech { sources.last! }

    /// Live Control's audio sent to Main since the last look: begins, chunk sizes, ends and cancels, and the PCM.
    func audio() -> (marks: [String], pcm: Data) {
        defer { events = [] }
        var pcm = Data()
        let marks = events.compactMap { event -> String? in
            switch event {
            case let .cuaAudioBegin(_, id): return "begin \(id.count)"
            case let .cuaAudioChunk(_, chunk):
                pcm.append(Data(base64Encoded: chunk)!)
                return "\(Data(base64Encoded: chunk)!.count)"
            case let .cuaAudioEnd(_, id): return "end \(id.count)"
            case let .cuaAudioCancel(_, id): return "cancel \(id?.count ?? 0)"
            default: return "\(event)"
            }
        }
        return (marks, pcm)
    }

    /// An utterance said into a live-audio source: speech begins on a 640 B buffer and pauses on one of 100 B.
    @discardableResult
    func utter(_ source: Speech) -> String? {
        source.onPCM?(Data(repeating: 1, count: 640), .began)
        source.onPCM?(Data(repeating: 2, count: 100), .paused)
        return events.compactMap { if case let .cuaAudioEnd(_, id) = $0 { id } else { nil } }.last
    }

    /// Says `words` and pauses; their settled words are `words`, and Main takes them.
    func ask(_ words: String) async {
        let speech = listening
        speech.say(words)
        speech.onSpeech?(.paused)
        speech.settle(words)
        await drain()
        guard case let .cuaSubmit(request, _, _, _) = events.last else { return }
        _ = controller.result(requestId: request, ok: true, message: nil)
    }

    func running(_ count: Int, _ state: QuickCuaStep.State = .working, epoch: Int = 1) {
        controller.receive(
            QuickCuaStatus(steps: [QuickCuaStep(text: "Opening Calendar", state: state)], running: count), epoch: epoch
        )
    }

    /// Main's run with the Task `title`, its step `step`.
    func titled(_ title: String?, running count: Int = 1, step: String = "Opening Mail", epoch: Int = 1) {
        controller.receive(
            QuickCuaStatus(steps: [QuickCuaStep(text: step, state: .working)], running: count, taskTitle: title),
            epoch: epoch
        )
    }

    var pill: QuickCuaPill { controller.pill }

    /// Lets the controller's tasks run.
    func drain() async {
        for _ in 0..<20 { await Task.yield() }
    }
}

@MainActor
struct QuickCuaControllerTests {
    @Test func recoveryButtonsHitTheirOwnFramesAndDisappearOnReuse() throws {
        let data = Data(#"[{"id":"open_debug_settings","label":"Open Settings","primary":true},{"id":"switch_live_control","label":"Switch to Live Control"}]"#.utf8)
        let actions = try JSONDecoder().decode([QuickCuaAction].self, from: data)
        let palette = QuickCuaPalette.current(try #require(NSAppearance(named: .aqua)))
        let step = QuickCuaStep(text: "Connect ChatGPT", state: .failed)
        let bubble = QuickCuaBubble(step, actions: actions, palette: palette, scale: 2)
        let buttons = try #require(bubble.layer.sublayers?.suffix(2))
        for (button, action) in zip(buttons, actions) {
            let center = CGPoint(x: button.frame.midX, y: button.frame.midY)
            #expect(bubble.layer.bounds.contains(button.frame))
            #expect(bubble.action(at: center) == action.id)
        }
        bubble.show(step, palette: palette, scale: 2)
        #expect(bubble.action(at: CGPoint(x: 330, y: 23)) == nil)
    }


    @Test func copyFeedbackReplacesOnlyTheFailedTextUntilItsDeadline() throws {
        let clock = Clock()
        let step = QuickCuaStep(text: "Could not open file", state: .failed)
        let palette = QuickCuaPalette.current(try #require(NSAppearance(named: .aqua)))
        let bubble = QuickCuaBubble(step, palette: palette, scale: 2)
        let label = try #require(bubble.layer.sublayers?.compactMap { $0 as? CATextLayer }.first)
        bubble.showCopied("Copied", schedule: clock.schedule) {
            bubble.show(step, palette: palette, scale: 2)
        }
        clock.advance(to: 1.19)
        #expect((label.string as? NSAttributedString)?.string == "Copied")
        #expect(bubble.step.text == step.text)
        clock.advance(to: 1.2)
        #expect((label.string as? NSAttributedString)?.string == step.text)
    }

    // MARK: Comma's pointer

    @Test func summoningBringsCommasPointerToTheMiddleOnceAndClosingTakesItAway() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.controller.summon(epoch: 2)
        #expect(overlay.sources.count == 1)
        #expect(overlay.pointerEvents() == ["enter"])
        // The middle of the person's screen, whatever the person's own pointer is doing.
        #expect(overlay.panel.pointerLayer?.position == CGPoint(x: 720, y: 450))
        overlay.controller.close()
        overlay.controller.close()
        #expect(overlay.pointerEvents() == ["away"])
        #expect(overlay.dismissals == 1)
        #expect(overlay.sources[0].stopped)
    }

    @Test func pointerMotionStartsAtCommitAndOnlyTheRippleIsDelayed() throws {
        let pointer = QuickCuaPointer()
        let screen = CGRect(x: 0, y: 0, width: 1200, height: 800)
        pointer.enter(at: CGPoint(x: 600, y: 400), on: screen, reduced: false)
        let ripple = pointer.layer.sublayers?.compactMap { $0.animation(forKey: "ripple") }.first
        for key in ["fly", "lean", "fade"] {
            #expect(pointer.layer.animation(forKey: key)?.beginTime == 0)
        }
        pointer.leave(reduced: false)
        for key in ["fly", "lean", "fade"] {
            #expect(pointer.layer.animation(forKey: key)?.beginTime == 0)
        }

        let land = try #require(ripple as? CAAnimationGroup)
        #expect(land.beginTime == 0)
        #expect(land.duration == 0.56 * 0.82 + 0.5)
        #expect(land.timingFunction == nil)
        let burst = try #require(land.animations?.first as? CAAnimationGroup)
        #expect(burst.beginTime == 0.56 * 0.82)
        #expect(burst.duration == 0.5)
        #expect(burst.fillMode == .backwards)
        #expect(burst.animations?.count == 2)
        for animation in burst.animations ?? [] {
            #expect(animation.duration == 0.5)
            #expect(animation.fillMode == .backwards)
        }
        let dim = try #require(burst.animations?.last as? CAKeyframeAnimation)
        #expect(dim.values as? [Int] == [0, 1, 0])
        #expect(dim.keyTimes == [0, 0.15, 1])
    }

    @Test func closingByTheButtonOrEscLetsCommasPointerLeaveAlongItsArc() {
        for reduced in [false, true] {
            let overlay = Overlay()
            overlay.reduced = reduced
            let leaving = reduced ? QuickCuaPointer.fading : QuickCuaPointer.leaving
            overlay.controller.summon(epoch: 1)
            _ = overlay.pointerEvents()
            overlay.controller.escapePressed()
            overlay.clock.advance(to: leaving - 0.01)
            #expect(overlay.pointerEvents() == [])
            overlay.clock.advance(to: leaving)
            #expect(overlay.pointerEvents() == ["away"])
        }
    }

    @Test func somethingElseClosingWhileCommasPointerLeavesTakesItAtOnce() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.controller.escapePressed()
        _ = overlay.pointerEvents()
        overlay.clock.advance(to: 0.1)
        overlay.controller.close()
        #expect(overlay.pointerEvents() == ["away"])
        overlay.clock.advance(to: 2)
        #expect(overlay.pointerEvents() == [])
    }

    @Test func reopeningWhileCommasPointerLeavesBringsItBack() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.controller.escapePressed()
        overlay.clock.advance(to: 0.1)
        _ = overlay.pointerEvents()
        overlay.controller.summon(epoch: 2)
        #expect(overlay.pointerEvents() == ["enter"])
        overlay.clock.advance(to: 2)
        #expect(overlay.pointerEvents() == [])
    }

    @Test func aPointerWindowIsMadeOnlyToShowCommasPointer() {
        let panel = QuickCuaPanel()
        panel.hidePointer()
        #expect(panel.pointerWindow == nil)
    }

    @Test func commasPointerIsTenPercentOverTheOverlayCursorItWasDrawnAs() {
        #expect(QuickCuaPointer.size == 30.8)
    }

    // MARK: Speech

    @Test func speechBeganWarmsImmediatelyWithoutADraft() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 7)
        let speech = overlay.listening
        speech.onSpeech?(.began)
        #expect(overlay.events == [.cuaWarm(epoch: 7, draft: nil)])
        #expect(speech.sealCount == 0)
    }

    @Test func speechBeganAfterCloseDoesNotWarm() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 7)
        let speech = overlay.listening
        overlay.controller.close()
        let afterClose = overlay.events
        speech.onSpeech?(.began)
        #expect(overlay.events == afterClose)
    }

    @Test func aPauseSendsTheSettledWordsAndTheNextWordsAreHeardAtOnce() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 7)
        let speech = overlay.listening
        overlay.activeApp = "Safari"
        let first = speech.say("Open Cal")
        speech.onSpeech?(.paused)
        // The same persistent source keeps listening without recreating AVAudioEngine or DictationSocket.
        #expect(overlay.sources.count == 1)
        #expect(overlay.events == [.cuaWarm(epoch: 7), .cuaWarm(epoch: 7, draft: "Open Cal")])
        speech.final(first, "Open Calendar")
        await overlay.drain()
        #expect(overlay.events.count == 3)
        guard case let .cuaSubmit(_, text, epoch, activeApp) = overlay.events.last else { Issue.record(); return }
        #expect(text == "Open Calendar")
        #expect(epoch == 7)
        #expect(activeApp == "Safari")
    }

    @Test func aPauseWithFinalWordsSubmitsWithoutAnotherWarm() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 7)
        let speech = overlay.listening
        speech.onSpeech?(.began)
        speech.final(0, "Open Calendar")
        speech.onSpeech?(.paused)
        #expect(overlay.said == ["Open Calendar"])
        #expect(overlay.events.count == 2)
    }

    @Test func threeConsecutivePausesReuseSinglePersistentSource() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        for (index, phrase) in ["Open Safari", "Check Slack", "Close Mail"].enumerated() {
            speech.onSpeech?(.began)
            speech.partial(index, phrase)
            speech.onSpeech?(.paused)
            speech.final(index, phrase)
        }
        await overlay.drain()
        #expect(overlay.sources.count == 1)
        #expect(!speech.stopped)
        #expect(overlay.said == ["Open Safari", "Check Slack", "Close Mail"])
    }

    @Test func segmentsGoInTheOrderSaidWhateverOrderTheySettleIn() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.onSpeech?(.began)
        speech.partial(0, "Open Cal")
        speech.onSpeech?(.paused)
        // Second sentence begins before first sentence is final: first closes, pieces never mix.
        speech.onSpeech?(.began)
        speech.partial(1, "and add")
        let atPause = overlay.events
        speech.onSpeech?(.paused)
        #expect(overlay.events == atPause)
        speech.partial(1, "and add lunch", utterance: 1)
        #expect(overlay.events == atPause)
        speech.partial(0, "Open Calend", utterance: 0)
        #expect(overlay.events == atPause + [.cuaWarm(epoch: 1, draft: "Open Calend")])
        speech.final(1, "and add lunch at noon")
        await overlay.drain()
        #expect(overlay.said.isEmpty)
        speech.final(0, "Open Calendar")
        await overlay.drain()
        #expect(overlay.sources.count == 1)
        #expect(overlay.said == ["Open Calendar", "and add lunch at noon"])
    }

    @Test func latePieceArrivingAfterPauseBeforeNextBeganBelongsToThatSegment() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.onSpeech?(.began)
        speech.onSpeech?(.paused)
        // No piece existed at pause; partial then final arrive tagged with utterance 0.
        speech.partial(0, "Open", utterance: 0)
        speech.partial(0, "Open", utterance: 0)
        speech.partial(0, " Open ", utterance: 0)
        #expect(overlay.events == [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1), .cuaWarm(epoch: 1, draft: "Open")])
        speech.final(0, "Open Notes", utterance: 0)
        #expect(overlay.events.count == 4)
        await overlay.drain()
        #expect(overlay.sources.count == 1)
        #expect(overlay.said == ["Open Notes"])
    }

    @Test func aSegmentWithNoWordsGoesNowhereAndTheNextWaitsForItsOwnPause() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.onSpeech?(.began)
        speech.onSpeech?(.paused)
        speech.final(0, "", utterance: 0)
        await overlay.drain()
        speech.say("Open")
        await overlay.drain()
        #expect(overlay.events == [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1), .cuaWarm(epoch: 1)])
        speech.onSpeech?(.paused)
        speech.settle("Open Calendar")
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar"])
    }

    @Test func liveWordsShownByThePauseGoAfterTheShortLimitAndSourceStaysOpen() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.say("Open Calendar")
        speech.onSpeech?(.paused)
        await overlay.drain()
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit - 0.01)
        await overlay.drain()
        #expect(overlay.events == [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1, draft: "Open Calendar")])
        #expect(!speech.stopped)
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit)
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar"])
        #expect(!speech.stopped)
        #expect(overlay.sources.count == 1)
    }

    @Test func theLimitTakesTheLatestWordsShownAndNoneGoesWhenTheyCameToNothing() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        let first = speech.say("open cal")
        speech.onSpeech?(.paused)
        overlay.clock.advance(to: 0.1)
        speech.partial(first, "open calendar settings")
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit)
        await overlay.drain()
        #expect(overlay.said == ["open calendar settings"])
        let second = speech.say("um")
        speech.onSpeech?(.paused)
        speech.partial(second, "")
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit * 2)
        await overlay.drain()
        #expect(overlay.said == ["open calendar settings"])
    }

    @Test func productionDictationConfigAdaptsToVoicedTimeAcrossGaps() {
        let dictation = LiveDictation(
            draft: "", ticket: { nil }, transcribe: { _, _ in nil }, listens: false,
            pauseLength: QuickCuaController.pauseLength, prewarmLength: QuickCuaController.prewarmLength,
            shortPauseLength: QuickCuaController.shortPauseLength, shortSpeechLimit: QuickCuaController.shortSpeechLimit
        )
        let detector = dictation.pauseDetector
        func voice(_ seconds: Double) -> SpeechEdge? { detector.hear(decibels: -30, seconds: seconds) }
        func quiet(_ seconds: Double) -> SpeechEdge? { detector.hear(decibels: -60, seconds: seconds) }

        #expect(quiet(1) == nil)
        #expect(voice(0.6) == .began)
        #expect(quiet(0.20) == .prewarm)
        #expect(voice(0.6) == nil)
        #expect(quiet(0.15) == .prewarm)
        #expect(quiet(0.20) == nil)
        #expect(quiet(0.08) == nil)
        #expect(quiet(0.02) == .paused)

        for length in [0.4, 1.1] {
            #expect(voice(length) == .began)
            #expect(quiet(0.15) == .prewarm)
            #expect(quiet(0.15) == nil)
            #expect(quiet(0.02) == .paused)
        }
        #expect(voice(1.5) == .began)
        #expect(quiet(0.15) == .prewarm)
        #expect(quiet(0.25) == nil)
        #expect(quiet(0.05) == .paused)
        #expect(quiet(1) == nil)
    }

    @Test func prewarmEmitsCuaWarmWithoutSealingOrSplittingUtterance() async {
        #expect(QuickCuaController.prewarmLength == 0.15)
        #expect(QuickCuaController.shortPauseLength == 0.32)
        #expect(QuickCuaController.pauseLength == 0.45)
        let overlay = Overlay()
        overlay.controller.summon(epoch: 7)
        let speech = overlay.listening
        let first = speech.say("Open")
        speech.onSpeech?(.prewarm)
        #expect(overlay.events == [.cuaWarm(epoch: 7), .cuaWarm(epoch: 7, draft: "Open")])
        #expect(speech.sealCount == 0)
        #expect(overlay.said.isEmpty)
        // Resuming speech refines the same open utterance; a second prewarm still does not seal.
        speech.partial(first, "Open Calendar")
        speech.onSpeech?(.prewarm)
        #expect(overlay.events == [.cuaWarm(epoch: 7), .cuaWarm(epoch: 7, draft: "Open"), .cuaWarm(epoch: 7, draft: "Open Calendar")])
        #expect(speech.sealCount == 0)
        // The pause seals once and delivers the single utterance.
        speech.onSpeech?(.paused)
        #expect(speech.sealCount == 1)
        speech.final(first, "Open Calendar")
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar"])
        // Prewarm with no words yet still warms with nil draft without sealing; closed overlay ignores prewarm.
        let beforeNextUtterance = overlay.events.count
        speech.onSpeech?(.began)
        speech.onSpeech?(.prewarm)
        #expect(overlay.events.dropFirst(beforeNextUtterance) == [.cuaWarm(epoch: 7), .cuaWarm(epoch: 7)])
        #expect(speech.sealCount == 1)
        overlay.controller.close()
        let countAfterClose = overlay.events.count
        speech.onSpeech?(.prewarm)
        #expect(overlay.events.count == countAfterClose)
    }

    @Test func wordsBetweenPrewarmAndPauseWarmAtOnceAndThePauseSendsNoRepeat() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 3)
        let speech = overlay.listening
        let first = speech.say("Open")
        // Before any prewarm, newer open words wait for a prewarm or the pause.
        speech.partial(first, "Open Cal")
        #expect(overlay.events == [.cuaWarm(epoch: 3)])
        speech.onSpeech?(.prewarm)
        speech.partial(first, "Open Calendar")
        speech.partial(first, "Open Calendar")
        speech.partial(first, " Open Calendar ")
        let streamed: [HostEvent] = [
            .cuaWarm(epoch: 3), .cuaWarm(epoch: 3, draft: "Open Cal"), .cuaWarm(epoch: 3, draft: "Open Calendar"),
        ]
        #expect(overlay.events == streamed)
        // A prewarm or a pause with the draft Main already has sends nothing more.
        speech.onSpeech?(.prewarm)
        speech.onSpeech?(.paused)
        #expect(overlay.events == streamed)
        speech.final(first, "Open Calendar")
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar"])
        // The next utterance's open words wait for its own prewarm again.
        let before = overlay.events.count
        let second = speech.say("Mute")
        speech.partial(second, "Mute it")
        speech.onSpeech?(.prewarm)
        speech.onSpeech?(.paused)
        #expect(Array(overlay.events.dropFirst(before)) == [.cuaWarm(epoch: 3), .cuaWarm(epoch: 3, draft: "Mute it")])
        #expect(speech.sealCount == 2)
    }

    @Test func pauseDetectorPrewarmOptInLeavesQuickChatDefaultUnchanged() {
        let cuaDict = LiveDictation(
            draft: "", ticket: { nil }, transcribe: { _, _ in nil }, listens: false,
            pauseLength: QuickCuaController.pauseLength, prewarmLength: QuickCuaController.prewarmLength,
            shortPauseLength: QuickCuaController.shortPauseLength, shortSpeechLimit: QuickCuaController.shortSpeechLimit,
            fast: true, requireSpeechForClips: true
        )
        let quickChatDict = LiveDictation(
            draft: "", ticket: { nil }, transcribe: { _, _ in nil }, listens: false
        )
        #expect(cuaDict.fast)
        #expect(cuaDict.pauseDetector.prewarmLength == 0.15)
        #expect(!quickChatDict.fast)
        #expect(quickChatDict.pauseDetector.prewarmLength == nil)
        let ticket = DictationTicket(url: "wss://api.example.com/v1/comma/dictation", ticket: "tk-1")
        let cuaURL = DictationSocket.socketURL(
            ticket: ticket, fast: cuaDict.fast, utterances: cuaDict.usesExplicitUtteranceCompletion
        )?.absoluteString
        let qcURL = DictationSocket.socketURL(
            ticket: ticket, fast: quickChatDict.fast, utterances: quickChatDict.usesExplicitUtteranceCompletion
        )?.absoluteString
        #expect(cuaURL == "wss://api.example.com/v1/comma/dictation?ticket=tk-1&fast=1&utterances=1")
        #expect(qcURL == "wss://api.example.com/v1/comma/dictation?ticket=tk-1")
        let cua = cuaDict.pauseDetector
        let quickChat = quickChatDict.pauseDetector
        var cuaEdges: [SpeechEdge] = []
        var qcEdges: [SpeechEdge] = []
        for (db, secs) in [(-60.0, 1.0), (-30.0, 0.5), (-60.0, 0.30), (-30.0, 0.4), (-60.0, 1.0)] {
            for _ in 0..<Int((secs / 0.02).rounded()) {
                if let e = cua.hear(decibels: db, seconds: 0.02) { cuaEdges.append(e) }
                if let e = quickChat.hear(decibels: db, seconds: 0.02) { qcEdges.append(e) }
            }
        }
        #expect(cuaEdges == [.began, .prewarm, .prewarm, .paused])
        #expect(qcEdges == [.began, .paused])
    }

    @Test func outOfOrderPartialBThenFinalADeliversFifoWithOriginalActiveApp() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        overlay.activeApp = "Mail"
        speech.onSpeech?(.began)
        speech.onSpeech?(.paused)
        overlay.activeApp = "Finder"
        speech.onSpeech?(.began)
        // B's partial arrives BEFORE A's first piece: utterance IDs keep A@Mail and B@Finder strictly separated.
        speech.partial(1, "Open Finder", utterance: 1)
        speech.onSpeech?(.paused)
        speech.final(1, "Open Finder", utterance: 1)
        await overlay.drain()
        #expect(overlay.said.isEmpty)
        speech.final(0, "Open Notes", utterance: 0)
        await overlay.drain()
        let pairs = overlay.events.compactMap { event -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = event { (text, app) } else { nil }
        }
        #expect(pairs.count == 2)
        #expect(pairs[0].0 == "Open Notes" && pairs[0].1 == "Mail")
        #expect(pairs[1].0 == "Open Finder" && pairs[1].1 == "Finder")
    }

    @Test func quietUtteranceEmptyFinalNeverStealsNextUtterancesApp() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        overlay.activeApp = "Mail"
        speech.onSpeech?(.began)
        speech.onSpeech?(.paused)
        // Server cut responds with empty final for quiet utterance 0.
        speech.final(0, "", utterance: 0)
        overlay.activeApp = "Finder"
        speech.onSpeech?(.began)
        speech.partial(1, "Open Finder", utterance: 1)
        speech.onSpeech?(.paused)
        speech.final(1, "Open Finder", utterance: 1)
        await overlay.drain()
        let pairs = overlay.events.compactMap { event -> (String, String?)? in
            if case let .cuaSubmit(_, text, _, app) = event { (text, app) } else { nil }
        }
        #expect(pairs.count == 1)
        #expect(pairs[0].0 == "Open Finder" && pairs[0].1 == "Finder")
    }

    @Test func expiredEmptySegmentDropsLatePartialAndFinalWithoutResurrectingOrMergingIntoB() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        overlay.activeApp = "Mail"
        speech.onSpeech?(.began)
        speech.onSpeech?(.paused)
        overlay.clock.advance(to: QuickCuaController.settleLimit)
        #expect(overlay.said.isEmpty)
        // User switches to Finder; A's late partial + final arrive at 3.6 s and must be dropped completely.
        overlay.activeApp = "Finder"
        overlay.clock.advance(to: QuickCuaController.settleLimit + 0.1)
        speech.partial(0, "Open", utterance: 0)
        speech.final(0, "Open Mail", utterance: 0)
        overlay.clock.advance(to: 10.0)
        await overlay.drain()
        #expect(overlay.said.isEmpty)
        // Next utterance B in Finder still delivers cleanly without A's words.
        speech.onSpeech?(.began)
        speech.partial(1, "Open Finder", utterance: 1)
        speech.onSpeech?(.paused)
        speech.final(1, "Open Finder", utterance: 1)
        await overlay.drain()
        #expect(overlay.said == ["Open Finder"])
    }

    @Test func delayedFastSettleCallbackUsesMonotonicAbsoluteDeadline() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.say("Open")
        speech.onSpeech?(.paused)
        speech.isClipFallbackActive = true
        // Simulate main-queue stall: the 2.0 s timer fires late at 3.0 s.
        overlay.clock.advanceDelayed(to: 3.0)
        #expect(overlay.said.isEmpty)
        // Only 0.5 s remains until the absolute 3.5 s deadline from pause (not 4.5 s).
        overlay.clock.advance(to: 3.49)
        #expect(overlay.said.isEmpty)
        overlay.clock.advance(to: 3.50)
        await overlay.drain()
        #expect(overlay.said == ["Open"])
    }

    @Test func serverFinalArrivingAfter180msWithinFastSettleLimitWinsOverPartial() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.say("算了，打开")
        speech.onSpeech?(.paused)
        await overlay.drain()
        overlay.clock.advance(to: 0.5)
        await overlay.drain()
        #expect(overlay.events == [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1, draft: "算了，打开")])
        #expect(!speech.stopped)
        speech.settle("算了，打开 Spotify")
        await overlay.drain()
        #expect(overlay.said == ["算了，打开 Spotify"])
    }

    @Test func speechWithNoLiveWordsYetWaitsTheLongerLimitForThem() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.onSpeech?(.began)
        speech.onSpeech?(.paused)
        overlay.clock.advance(to: 1)
        speech.partial(0, "Open Mail", utterance: 0)
        overlay.clock.advance(to: QuickCuaController.settleLimit - 0.01)
        await overlay.drain()
        #expect(overlay.events == [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1), .cuaWarm(epoch: 1, draft: "Open Mail")])
        overlay.clock.advance(to: QuickCuaController.settleLimit)
        await overlay.drain()
        #expect(overlay.said == ["Open Mail"])
    }

    @Test func wordsWithNoPauseHeardEndASegmentOnceTheyStopChanging() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.write("Open")
        overlay.clock.advance(to: 1)
        speech.write("Open Calendar")
        overlay.clock.advance(to: 1 + QuickCuaController.textPause - 0.1)
        #expect(overlay.sources.count == 1)
        overlay.clock.advance(to: 1 + QuickCuaController.textPause)
        #expect(overlay.sources.count == 1)
        speech.settle("Open Calendar")
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar"])
    }

    @Test func itStaysOpenWithNothingSaidAndMakesItsConnectionAnewBeforeTheServerEndsIt() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let first = overlay.listening
        overlay.clock.advance(to: QuickCuaController.idleRotateLimit - 0.1)
        #expect(overlay.sources.count == 1)
        overlay.clock.advance(to: QuickCuaController.idleRotateLimit)
        #expect(first.stopped)
        #expect(overlay.sources.count == 2)
        overlay.clock.advance(to: 10 * QuickCuaController.idleRotateLimit)
        #expect(overlay.controller.isOpen)
        #expect(overlay.sources.count == 11)
        #expect(overlay.dismissals == 0)
    }

    @Test func theRunShowingNeverPutsTheNewConnectionOff() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.clock.advance(to: 90)
        overlay.running(1)
        overlay.running(0, .done)
        overlay.clock.advance(to: QuickCuaController.idleRotateLimit)
        #expect(overlay.sources.count == 2)
    }

    @Test func wordsBeingSaidAtTheAgeLimitAreHeardOutAndThenTheSourceIsNew() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let first = overlay.listening
        overlay.clock.advance(to: QuickCuaController.idleRotateLimit - 1.5)
        first.write("Open")
        // Words still showing at the limit: no new source yet.
        overlay.clock.advance(to: QuickCuaController.idleRotateLimit)
        #expect(overlay.sources.count == 1)
        // Taken back to nothing: made anew at once.
        first.write("")
        #expect(first.stopped)
        #expect(overlay.sources.count == 2)

        // Speech at the limit waits for the paused segment to settle before rotating.
        let spoken = Overlay()
        spoken.controller.summon(epoch: 1)
        spoken.clock.advance(to: QuickCuaController.idleRotateLimit - 5)
        let speech = spoken.listening
        speech.say("Open Mail")
        spoken.clock.advance(to: QuickCuaController.idleRotateLimit + 5)
        #expect(spoken.sources.count == 1)
        speech.onSpeech?(.paused)
        // Still settling: do not rotate yet.
        #expect(spoken.sources.count == 1)
        speech.settle("Open Mail")
        #expect(spoken.said == ["Open Mail"])
        #expect(speech.stopped)
        #expect(spoken.sources.count == 2)
    }

    @Test func speechOrWordsShownPutTheNewConnectionOff() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.clock.advance(to: 100)
        overlay.listening.onSpeech?(.began)
        overlay.clock.advance(to: 1_000)
        #expect(overlay.sources.count == 1)
        let shown = Overlay()
        shown.controller.summon(epoch: 1)
        shown.listening.write("Open")
        // Words shown with no pause heard end a segment after `textPause` on the same source.
        shown.clock.advance(to: QuickCuaController.textPause)
        #expect(shown.sources.count == 1)
        // Closing ends the wait for a new one.
        shown.controller.close()
        shown.clock.advance(to: 1_000)
        #expect(shown.sources.count == 1)
    }

    // MARK: Stopping

    @Test(arguments: [false, true], [false, true])
    func stopAndEscapeEndIdleSessions(afterDone: Bool, escape: Bool) async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        if afterDone {
            await overlay.ask("Open Mail")
            overlay.running(0, .done)
        }
        #expect(!overlay.controller.model.running)
        if escape { overlay.controller.escapePressed() } else { overlay.controller.stopPressed() }
        #expect(!overlay.controller.isOpen)
        #expect(overlay.events.suffix(2) == [.cuaStop(epoch: 1), .cuaDismiss(epoch: 1)])
        overlay.controller.escapePressed()
        overlay.clock.advance(to: overlay.clock.now + 1)
        #expect(overlay.daemonStops == 1)
        #expect(overlay.dismissals == 1)
    }

    @Test func theButtonStopsTheRunAndClosesWithoutRestartingTheMicrophone() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Reply to Lin")
        overlay.titled("Reply to Lin about Friday’s dinner and book a table for two")
        // Words still settling, and words being said.
        let settling = overlay.listening
        settling.say("And book")
        settling.onSpeech?(.paused)
        overlay.listening.say("a table")
        let heard = overlay.sources.count
        overlay.controller.stopPressed()
        #expect(overlay.events.suffix(2) == [.cuaStop(epoch: 1), .cuaDismiss(epoch: 1)])
        #expect(!overlay.controller.isOpen)
        #expect(overlay.sources.allSatisfy { $0.stopped })
        // Late words and progress from the stopped run cannot restart listening.
        let closed = overlay.events
        settling.settle("And book")
        settling.onSpeech?(.prewarm)
        settling.onSpeech?(.paused)
        overlay.titled(Self.long, step: "Writing")
        overlay.controller.stopPressed()
        await overlay.drain()
        overlay.clock.advance(to: overlay.clock.now + 60)
        #expect(overlay.events == closed)
        #expect(overlay.daemonStops == 1)
        #expect(overlay.pointerEvents().last == "away")
        #expect(overlay.sources.count == heard)
        #expect(!overlay.controller.isOpen)
    }

    // MARK: Live Control's audio

    @Test func liveAudioSendsThePrerollThenFortyMillisecondChunksAndEndsAtThePause() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, liveAudio: true)
        let source = overlay.listening
        #expect(source.liveAudio)
        // 640 ms of room noise, numbered by buffer: only the last 320 ms goes, ahead of the speech.
        for index in 0..<16 { source.onPCM?(Data(repeating: UInt8(index), count: 1_280), nil) }
        #expect(overlay.audio().marks.isEmpty)
        source.onPCM?(Data(repeating: 99, count: 640), .began)
        source.onPCM?(Data(repeating: 98, count: 640), nil)
        source.onPCM?(Data(repeating: 97, count: 100), .paused)
        let (marks, pcm) = overlay.audio()
        #expect(marks == ["begin 36"] + Array(repeating: "1280", count: 9) + ["100", "end 36"])
        let preroll = (8..<16).reduce(into: Data()) { $0.append(Data(repeating: UInt8($1), count: 1_280)) }
        #expect(pcm == preroll + Data(repeating: 99, count: 640) + Data(repeating: 98, count: 640)
            + Data(repeating: 97, count: 100))
        // Nothing is transcribed here: no ticket, warm or request of its own.
        #expect(overlay.controller.model.running)
        #expect(overlay.said.isEmpty)
    }

    @Test func liveAudioRunsOnlyFinalWordsAndAnErrorNeverRunsThePartial() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, liveAudio: true)
        let failed = overlay.utter(overlay.listening)!
        overlay.controller.transcript(epoch: 1, commandId: failed, isFinal: false)
        #expect(overlay.controller.model.finishing == [failed])
        overlay.controller.transcriptError(epoch: 1, commandId: failed, code: "asr_failed")
        #expect(overlay.controller.model.steps.map(\.text) == ["Speech recognition is unavailable."])
        #expect(!overlay.controller.result(requestId: failed, ok: true, message: nil))
        // Silence, or an utterance a later one took over, says nothing.
        let silent = overlay.utter(overlay.listening)!
        overlay.controller.transcriptError(epoch: 1, commandId: silent, code: "empty_transcript")
        #expect(overlay.controller.model.steps.count == 1)
        let asked = overlay.utter(overlay.listening)!
        overlay.controller.transcript(epoch: 1, commandId: asked, isFinal: true)
        #expect(overlay.controller.result(requestId: asked, ok: true, message: nil))
        #expect(overlay.controller.model.atMain)
        #expect(overlay.said.isEmpty)
    }

    @Test func liveAudioWithoutWordsForLongStopsWaitingForThem() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, liveAudio: true)
        let lost = overlay.utter(overlay.listening)!
        overlay.clock.advance(to: QuickCuaController.transcriptLimit - 1)
        #expect(overlay.controller.model.running)
        overlay.clock.advance(to: QuickCuaController.transcriptLimit)
        #expect(!overlay.controller.model.running)
        overlay.controller.transcript(epoch: 1, commandId: lost, isFinal: true)
        #expect(!overlay.controller.model.atMain)
    }

    @Test func stopCancelsTheUtteranceUnderWayAndNoLaterAudioGoes() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, liveAudio: true)
        let source = overlay.listening
        source.onPCM?(Data(repeating: 1, count: 1_280), .began)
        let id = overlay.events.compactMap { if case let .cuaAudioBegin(_, id) = $0 { id } else { nil } }.first
        overlay.events = []
        overlay.controller.stopPressed()
        #expect(overlay.events == [.cuaStop(epoch: 1), .cuaAudioCancel(epoch: 1, commandId: id), .cuaDismiss(epoch: 1)])
        #expect(source.stopped)
        source.onPCM?(Data(repeating: 1, count: 1_280), nil)
        source.onPCM?(Data(repeating: 1, count: 1_280), .paused)
        #expect(overlay.events.count == 3)
    }

    @Test func anErrorWhileStillSpeakingDropsTheRestAndOnlyThisListeningsWordsCount() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 2, liveAudio: true)
        let source = overlay.listening
        source.onPCM?(Data(repeating: 1, count: 1_280), .began)
        let id = overlay.events.compactMap { if case let .cuaAudioBegin(_, id) = $0 { id } else { nil } }.first!
        // An earlier listening's error is not this one's.
        overlay.controller.transcriptError(epoch: 1, commandId: id, code: "audio_limit")
        #expect(overlay.controller.model.steps.isEmpty)
        overlay.controller.transcriptError(epoch: 2, commandId: id, code: "audio_limit")
        #expect(overlay.controller.model.steps.map(\.text) == ["Speech recognition is unavailable."])
        overlay.events = []
        source.onPCM?(Data(repeating: 1, count: 1_280), nil)
        source.onPCM?(Data(repeating: 1, count: 100), .paused)
        #expect(overlay.events.isEmpty)
        #expect(!overlay.controller.model.running)
    }

    @Test(arguments: [false, true])
    func wordsAwaitedFromASourceThatGoesAreAwaitedNoMore(failure: Bool) {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, liveAudio: true)
        let lost = overlay.utter(overlay.listening)!
        #expect(overlay.controller.model.running)
        // The microphone fails, or the server has no audio and Main listens as before.
        if failure { overlay.listening.onFailure?(.unavailable) } else { overlay.controller.summon(epoch: 1) }
        #expect(!overlay.controller.model.running)
        overlay.clock.advance(to: QuickCuaController.transcriptLimit + 1)
        overlay.controller.transcript(epoch: 1, commandId: lost, isFinal: true)
        #expect(!overlay.controller.model.atMain)
    }

    @Test func mainTurningLiveAudioOffMidListeningListensAsBefore() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, liveAudio: true)
        let live = overlay.listening
        // The server has no audio: Main names the same listening without it.
        overlay.controller.summon(epoch: 1)
        #expect(live.stopped)
        #expect(!overlay.listening.liveAudio)
        overlay.events = []
        live.onPCM?(Data(repeating: 1, count: 1_280), .began)
        await overlay.ask("Open Mail")
        #expect(overlay.said == ["Open Mail"])
        #expect(!overlay.events.contains { if case .cuaAudioBegin = $0 { true } else { false } })
    }

    @Test func aFinishedRunLeavesTheOverlayListening() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Open Mail")
        overlay.running(0, .done)
        overlay.clock.advance(to: overlay.clock.now + 60)
        #expect(overlay.controller.isOpen)
        #expect(overlay.dismissals == 0)
    }

    @Test func aRequestRightAfterAStopNeverBringsTheLastTitleBack() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long)
        overlay.controller.stopPressed()
        overlay.controller.summon(epoch: 2)
        await overlay.ask("Open Mail")
        #expect(overlay.said == ["Write to Lin", "Open Mail"])
        #expect(overlay.controller.model.taskTitle == nil)
        #expect(overlay.pill.text == "Listening…")
    }

    @Test func onlyAnExplicitSummonRetriesTheMicrophoneAfterStop() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.running(1)
        overlay.listening.onFailure?(.unavailable)
        #expect(overlay.pill.text == "Speech recognition is unavailable.")
        let heard = overlay.sources.count
        overlay.controller.stopPressed()
        #expect(overlay.sources.count == heard)
        overlay.controller.summon(epoch: 2)
        #expect(overlay.sources.count == heard + 1)
        #expect(overlay.pill.text == "Listening…")
        #expect(overlay.pill.shimmers)
    }

    @Test func escapeStopsTheRunAndClosesAndWordsStillSettlingNeverGo() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Open Calendar")
        let late = overlay.listening
        late.say("and Mail")
        late.onSpeech?(.paused)
        overlay.controller.escapePressed()
        #expect(overlay.stops == 1)
        #expect(overlay.dismissals == 1)
        late.settle("and Mail")
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar"])
        overlay.controller.escapePressed()
        #expect(overlay.dismissals == 1)
    }

    @Test func aNewListeningOverTheOpenOverlayCarriesOnWithoutClosing() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let said = overlay.listening
        said.say("Open Calendar")
        said.onSpeech?(.paused)
        overlay.controller.summon(epoch: 2)
        #expect(overlay.dismissals == 0)
        #expect(overlay.sources.count == 1)
        // Words said before go for the listening Main named last.
        said.settle("Open Calendar")
        await overlay.drain()
        guard case let .cuaSubmit(_, _, epoch, _) = overlay.events.last else { Issue.record(); return }
        #expect(epoch == 2)
        overlay.running(1, epoch: 1)
        #expect(overlay.controller.model.status.running == 0)
        overlay.running(1, epoch: 2)
        #expect(overlay.controller.model.status.running == 1)
        // Esc stops the run of the listening Main named last, and closes it.
        overlay.controller.escapePressed()
        #expect(overlay.events.suffix(2) == [.cuaStop(epoch: 2), .cuaDismiss(epoch: 2)])
    }

    @Test func aStopOfAnEarlierListeningNeverHoldsUpTheNextOnesRun() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Open Calendar")
        overlay.running(1)
        overlay.controller.stopPressed()
        #expect(overlay.events.suffix(2) == [.cuaStop(epoch: 1), .cuaDismiss(epoch: 1)])
        overlay.controller.summon(epoch: 2)
        #expect(!overlay.controller.model.stopping)
        overlay.running(1, epoch: 2)
        #expect(overlay.controller.model.status.running == 1)
    }

    @Test func anEarlierListeningsRunNeverReachesTheNextOpening() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Open Calendar")
        // Esc before Main's status; then the status of that listening comes, with the overlay closed.
        overlay.controller.escapePressed()
        overlay.running(1, epoch: 1)
        overlay.controller.summon(epoch: 2)
        overlay.running(1, epoch: 1)
        #expect(!overlay.controller.model.running)
        // The button closes at once: nothing of this opening runs.
        overlay.controller.stopPressed()
        #expect(!overlay.controller.isOpen)
        #expect(overlay.events.suffix(2) == [.cuaStop(epoch: 2), .cuaDismiss(epoch: 2)])

        let quiet = Overlay()
        quiet.controller.summon(epoch: 1)
        await quiet.ask("Open Calendar")
        quiet.controller.escapePressed()
        quiet.running(1, epoch: 1)
        quiet.controller.summon(epoch: 2)
        quiet.clock.advance(to: 600)
        #expect(quiet.controller.isOpen)
        #expect(!quiet.controller.model.running)
    }

    // MARK: The Task's title

    private static let long = "Reply to Lin about Friday’s 订餐 order 🍣 and move the review to Monday"

    @Test func aTaskTitleTakesTheCapsuleAndScrollsOnlyWhenItIsLong() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let listening = overlay.pill.layer.bounds.width
        #expect(overlay.pill.text == "Listening…")
        #expect(overlay.pill.shimmers)
        await overlay.ask("Write to Lin")
        overlay.titled("Mail")
        // Short: it stands still, as wide as "Listening" at least, and the band sweeps across it.
        #expect(overlay.pill.text == "Mail")
        #expect(overlay.pill.layer.bounds.width == listening)
        #expect(!overlay.pill.scrolls)
        #expect(!overlay.pill.edgesFade)
        #expect(overlay.pill.shimmers)
        overlay.titled(Self.long)
        // Long: as wide as a title gets, scrolling with both edges fading, the band still sweeping.
        #expect(overlay.pill.text == Self.long)
        #expect(overlay.pill.layer.bounds.width == QuickCuaPill.titleWidth)
        #expect(overlay.pill.scrolls)
        #expect(overlay.pill.edgesFade)
        #expect(overlay.pill.shimmers)
        // It grows about its middle.
        #expect(overlay.pill.layer.frame.midX.rounded() == (overlay.panel.frame.width / 2).rounded())
    }

    @Test func theSameTitleWithEachStepScrollsOnWhereItIs() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long, step: "Opening Mail")
        let scroll = overlay.pill.marquee?.beginTime
        #expect(scroll != nil)
        overlay.titled(Self.long, step: "Writing the reply")
        overlay.titled(Self.long, running: 2, step: "Sending")
        #expect(overlay.pill.marquee?.beginTime == scroll)
        #expect(overlay.pill.text == Self.long)
    }

    @Test func theCapsuleListensAgainOnceNothingRunsAndAnEarlierListeningsTitleNeverShows() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 2)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long, epoch: 1)
        #expect(overlay.pill.text == "Listening…")
        overlay.titled(Self.long, epoch: 2)
        #expect(overlay.pill.scrolls)
        overlay.titled(Self.long, running: 0, epoch: 2)
        #expect(overlay.pill.text == "Listening…")
        #expect(!overlay.pill.scrolls)
        #expect(!overlay.pill.edgesFade)
        #expect(overlay.pill.shimmers)
    }

    @Test func withReduceMotionATitleNeitherScrollsNorShimmers() async {
        let overlay = Overlay()
        overlay.reduced = true
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long)
        #expect(overlay.pill.text == Self.long)
        #expect(overlay.pill.layer.bounds.width == QuickCuaPill.titleWidth)
        #expect(!overlay.pill.scrolls)
        #expect(!overlay.pill.edgesFade)
        #expect(!overlay.pill.shimmers)
    }

    @Test func stoppingOrClosingStopsTheScrollAndTheBand() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long)
        overlay.controller.stopPressed()
        #expect(overlay.stops == 1)
        #expect(!overlay.controller.isOpen)
        #expect(!overlay.pill.scrolls)
        #expect(!overlay.pill.shimmers)

        let closed = Overlay()
        closed.controller.summon(epoch: 1)
        await closed.ask("Write to Lin")
        closed.titled(Self.long)
        closed.controller.close()
        #expect(!closed.pill.scrolls)
        #expect(!closed.pill.shimmers)
        // Opened again: listening, nothing of the last title.
        closed.controller.summon(epoch: 2)
        #expect(closed.pill.text == "Listening…")
        #expect(!closed.pill.scrolls)
    }

    @Test func lightOrDarkRecolorsTheTitleAndItScrollsOn() async {
        let overlay = Overlay()
        overlay.panel.appearance = NSAppearance(named: .aqua)
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long)
        let scroll = overlay.pill.marquee?.beginTime
        let color = { overlay.pill.words?.attribute(.foregroundColor, at: 0, effectiveRange: nil) as? NSColor }
        #expect(color() == QuickCuaPalette.current(NSAppearance(named: .aqua)!).text)
        overlay.panel.appearance = NSAppearance(named: .darkAqua)
        #expect(color() == QuickCuaPalette.current(NSAppearance(named: .darkAqua)!).text)
        #expect(overlay.pill.marquee?.beginTime == scroll)
    }

    // MARK: The daemons' pointers

    @Test func whileADaemonsPointerShowsCommasStaysAwayAndComesBackToTheMiddle() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        #expect(overlay.pointerEvents() == ["enter"])
        overlay.controller.agentPointer(pid: 41, shows: true)
        #expect(overlay.pointerEvents() == ["away"])
        // The shortcut again brings nothing in while it shows.
        overlay.controller.summon(epoch: 2)
        #expect(overlay.pointerEvents() == [])
        // Gone: Comma's fades back to the middle of the screen.
        overlay.controller.agentPointer(pid: 41, shows: false)
        #expect(overlay.pointerEvents() == ["enter"])
        #expect(overlay.panel.pointerLayer?.position == CGPoint(x: 720, y: 450))
        // No process is 0 or below.
        overlay.controller.agentPointer(pid: 0, shows: true)
        overlay.controller.agentPointer(pid: -1, shows: true)
        #expect(overlay.pointerEvents() == [])
        overlay.controller.close()
        #expect(overlay.pointerEvents() == ["away"])
        // Closed: a daemon's pointer going brings Comma's back no more.
        overlay.controller.agentPointer(pid: 43, shows: true)
        overlay.controller.agentPointer(pid: 43, shows: false)
        #expect(overlay.pointerEvents() == [])
    }

    @Test func eachDaemonCountsUntilItLeavesOrItsProcessEnds() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        _ = overlay.pointerEvents()
        overlay.controller.agentPointer(pid: 41, shows: true)
        overlay.controller.agentPointer(pid: 42, shows: true)
        overlay.controller.agentPointer(pid: 41, shows: false)
        #expect(overlay.pointerEvents() == ["away"])
        // 42 ended without saying its pointer left: the next shortcut finds it gone.
        overlay.dead.insert(42)
        overlay.controller.summon(epoch: 2)
        #expect(overlay.pointerEvents() == ["enter"])
    }

    @Test func aDaemonThatEndsWithoutAWordGivesCommasPointerBackAtOnce() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.controller.agentPointer(pid: 41, shows: true)
        _ = overlay.pointerEvents()
        // The daemon crashes: no Idle, no shortcut, and Comma's pointer is back where the person's is.
        overlay.dead.insert(41)
        overlay.exits[41]?()
        #expect(overlay.pointerEvents() == ["enter"])
        #expect(overlay.unwatched == [41])
        // A daemon that says it left stops being watched.
        overlay.controller.agentPointer(pid: 42, shows: true)
        overlay.controller.agentPointer(pid: 42, shows: false)
        #expect(overlay.unwatched == [41, 42])
    }

    @Test func aDaemonsPointerWhileCommasLeavesTakesCommasAtOnce() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.controller.escapePressed()
        _ = overlay.pointerEvents()
        overlay.controller.agentPointer(pid: 41, shows: true)
        #expect(overlay.pointerEvents() == ["away"])
        // What the leaving left to do does nothing more.
        overlay.clock.advance(to: 2)
        #expect(overlay.pointerEvents() == [])
    }

    @Test func turningReduceMotionOnStopsTheScrollAtOnce() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long)
        #expect(overlay.pill.scrolls)
        overlay.reduced = true
        NSWorkspace.shared.notificationCenter.post(
            name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil
        )
        #expect(!overlay.pill.scrolls)
        #expect(!overlay.pill.shimmers)
    }

    // MARK: Staying

    @Test func aFinishedRunOrALongSilenceNeverClosesIt() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Open Calendar")
        overlay.running(1)
        overlay.clock.advance(to: 40)
        overlay.running(0, .done)
        #expect(overlay.controller.model.finished)
        overlay.clock.advance(to: 3_600)
        #expect(overlay.controller.isOpen)
        #expect(overlay.dismissals == 0)
        #expect(overlay.stops == 0)
    }

    @Test func reopeningWhileTheLastClosingFadesKeepsTheNewOverlay() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.controller.close()
        overlay.clock.advance(to: 0.1)
        overlay.controller.summon(epoch: 2)
        overlay.clock.advance(to: 1)
        #expect(overlay.panel.orderedOut == 0)
        #expect(overlay.controller.isOpen)
    }

    @Test func segmentReleasesAfterNormalCompletionWithoutRetainCycle() async throws {
        let clock = Clock()
        var events: [HostEvent] = []
        weak var leakedSource: Speech?
        var createdCount = 0
        let controller = QuickCuaController(
            emit: { events.append($0) },
            makeSource: { _, _ in
                let speech = Speech()
                createdCount += 1
                if createdCount == 1 { leakedSource = speech }
                return speech
            },
            panel: OffscreenPanel(),
            schedule: clock.schedule
        )
        controller.summon(epoch: 1)
        do {
            let first = try #require(leakedSource)
            first.say("Open Notes")
            first.onSpeech?(.paused)
            first.settle("Open Notes")
        }
        await Task.yield()
        await Task.yield()
        #expect(events.count == 3)
        #expect(events.prefix(2) == [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1, draft: "Open Notes")])
        // Closing drops the persistent source with no retain cycle.
        controller.close()
        #expect(leakedSource == nil)
    }

    @Test func frontmostAppIsFrozenAtPauseRatherThanAsyncDelivery() async {
        let overlay = Overlay()
        overlay.activeApp = "Slack"
        overlay.controller.summon(epoch: 1)
        let first = overlay.sources[0]
        first.say("Reply to Lin")
        first.onSpeech?(.paused)
        // User switches apps before async transcription settles.
        overlay.activeApp = "Safari"
        first.settle("Reply to Lin")
        await Task.yield()
        await Task.yield()
        guard case let .cuaSubmit(_, text, _, activeApp) = overlay.events.last else {
            Issue.record("Expected cuaSubmit")
            return
        }
        #expect(text == "Reply to Lin")
        #expect(activeApp == "Slack")
    }

    @Test func fastSettleLimitDoesNotTruncateOfflineClipFallback() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let first = overlay.sources[0]
        first.say("Open")
        first.onSpeech?(.paused)
        // Live socket drops into offline clip fallback before fastSettleLimit fires.
        first.isClipFallbackActive = true
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit + 0.3)
        #expect(overlay.events == [.cuaWarm(epoch: 1), .cuaWarm(epoch: 1, draft: "Open")])
        first.settle("Open Safari")
        await Task.yield()
        await Task.yield()
        guard case let .cuaSubmit(_, text, _, _) = overlay.events.last else {
            Issue.record("Expected cuaSubmit after clip fallback settles")
            return
        }
        #expect(text == "Open Safari")
    }

    @Test func microphoneDeniedShowsDeniedHintClearsSourceAndRetriesImmediately() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        #expect(overlay.sources.count == 1)
        overlay.sources[0].onFailure?(.microphoneDenied)
        #expect(overlay.pill.text == QuickChatStrings.english.microphoneDenied)
        // Re-summoning after granting permission immediately creates a new source without waiting 120s.
        overlay.controller.summon(epoch: 2)
        #expect(overlay.sources.count == 2)
        #expect(overlay.pill.text == QuickCuaStrings.english.listening)
    }

    @Test func skydiveOwnsThePointerEvenWhenADaemonExits() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, skydive: true)
        overlay.controller.agentPointer(pid: 41, shows: true)
        overlay.dead.insert(41)
        overlay.exits[41]?()
        #expect(overlay.panel.pointers == 0)
        overlay.controller.summon(epoch: 2)
        #expect(overlay.panel.pointers == 1)
        _ = overlay.pointerEvents()
        overlay.controller.summon(epoch: 3, skydive: true)
        #expect(overlay.pointerEvents() == ["away"])
    }

    @Test func escapePausesDraftRecoveryAcrossLevelUpdates() throws {
        let overlay = Overlay()
        let controller = overlay.controller
        controller.summon(epoch: 1, skydive: true)
        let content = try #require(overlay.panel.contentView)
        func field() -> NSTextField? { content.subviews.flatMap { $0.subviews }.compactMap { $0 as? NSTextField }.first }
        let pair = QuickCuaStatus(steps: [], running: 1, drafts: ["A", "B"], draftSession: 1, draftNonce: 2)
        controller.receive(pair, epoch: 1)
        #expect(field()?.stringValue == "A")
        _ = overlay.panel.localKey?(53)
        controller.receive(QuickCuaStatus(steps: [], running: 1, level: 0.4, draftSession: 1), epoch: 1)
        controller.receive(pair, epoch: 1)
        #expect(field() == nil)
        controller.receive(QuickCuaStatus(steps: [], running: 1, drafts: ["A", "B", "C"], draftSession: 1, draftNonce: 3), epoch: 1)
        #expect(field()?.stringValue == "B")
    }

    @Test func skydiveRestoresOnlyEmptyCurrentDraft() throws {
        let overlay = Overlay()
        let controller = overlay.controller
        controller.summon(epoch: 1, skydive: true)
        let content = try #require(overlay.panel.contentView)
        func field() -> NSTextField? { content.subviews.flatMap { $0.subviews }.compactMap { $0 as? NSTextField }.first }
        func restore(_ nonce: Int, draft: String = "retry") throws {
            let data = try JSONSerialization.data(withJSONObject: [
                "type": "cuaStatus", "epoch": 1, "steps": [], "running": 1, "draft": draft, "draftNonce": nonce,
            ])
            guard case let .cuaStatus(status, epoch) = try JSONDecoder().decode(HostCommand.self, from: data)
            else { Issue.record(); return }
            controller.receive(status, epoch: epoch)
        }
        try restore(1, draft: "")
        #expect(field() == nil)
        try restore(2)
        let editor = try #require(field())
        #expect(editor.stringValue == "retry")
        editor.stringValue = "new"
        try restore(3)
        #expect(editor.stringValue == "new")
        controller.summon(epoch: 2, skydive: true)
        try restore(4)
        #expect(field() == nil)
    }

    @Test func skydiveShowsOnlyMicAndComposerBesideStopUntilPaused() throws {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, skydive: true)
        for paused in [false, true, false] {
            let data = try JSONSerialization.data(withJSONObject: [
                "micOn": true, "paused": paused, "annotationsCount": 2,
            ])
            let controls = try JSONDecoder().decode(SkydiveControls.self, from: data)
            overlay.controller.receive(QuickCuaStatus(steps: [], running: 1, controls: controls), epoch: 1)
            let content = try #require(overlay.panel.contentView)
            let buttons = content.subviews.compactMap { $0 as? NSButton }
            let keys = buttons.compactMap { $0.identifier?.rawValue }
            #expect(keys == (paused ? ["mute", "type", "resume"] : ["mute", "type"]))
            let width = buttons.reduce(CGFloat.zero) { $0 + $1.frame.width + 4 }
            #expect(overlay.pill.controlsWidth == width)
        }
    }

    @Test func skydiveStacksTheReplyAndWrappedStepsAboveConfirmation() throws {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, skydive: true)
        let confirm = QuickCuaConfirm(id: "cmd", action: "Send", remainingMs: 500, totalMs: 1000)
        let reply = "First paragraph\nSecond paragraph"
        let step = QuickCuaStep(text: String(repeating: "Checking the calendar. ", count: 6), state: .past)
        let latest = QuickCuaStep(text: "Ready", state: .done)
        overlay.controller.receive(QuickCuaStatus(
            steps: [step, latest], running: 0, confirm: confirm, speech: reply, statusLabel: "Done"
        ), epoch: 1)
        #expect(overlay.pill.text == "Done")
        let stack = try #require(overlay.panel.contentView?.layer?.sublayers?.first)
        let cards = (stack.sublayers ?? []).sorted { $0.frame.minY < $1.frame.minY }
        try #require(cards.count == 4)
        #expect(cards[0].bounds.height == QuickCuaConfirmView.height)
        let label = try #require(cards[1].sublayers?.first as? CATextLayer)
        #expect((label.string as? NSAttributedString)?.string == reply)
        #expect(cards[3].bounds.height > cards[2].bounds.height)
        let icon = try #require(cards[3].sublayers?.first as? SymbolLayer)
        #expect(!cards[3].isGeometryFlipped)
        #expect(icon.frame.midY > cards[3].bounds.midY)
        for (lower, upper) in zip(cards, cards.dropFirst()) {
            #expect(lower.frame.maxY < upper.frame.minY)
        }
        #expect(cards[3].frame.maxY <= stack.bounds.maxY)
        #expect(stack.frame.maxY <= overlay.panel.frame.height)
        overlay.controller.receive(QuickCuaStatus(
            steps: [latest], running: 1, taskTitle: "Calendar", statusLabel: "Working"
        ), epoch: 1)
        #expect(overlay.pill.text == "Calendar")
        #expect(cards[1].superlayer == nil)
        #expect(overlay.panel.frame.height < stack.frame.minY + cards[3].frame.maxY)
    }

    @Test func focusedEscapeRespectsEngineAndExplicitStop() {
        for skydive in [true, false] {
            let overlay = Overlay()
            overlay.controller.summon(epoch: 1, liveAudio: false, skydive: skydive)
            overlay.panel.onEscape?()
            #expect(overlay.stops == (skydive ? 0 : 1))
            if skydive {
                overlay.controller.stopPressed()
                #expect(overlay.stops == 1)
            }
        }
    }

    @Test func skydiveEmergencyShortcutStillStops() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, skydive: true)
        overlay.panel.onEmergencyStop?()
        #expect(overlay.stops == 1)
    }

    @Test func skydiveModeSkipsLocalMicAndShowsConfirmCard() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1, liveAudio: false, skydive: true)
        #expect(overlay.sources.isEmpty)
        #expect(overlay.panel.watchedModes == [true])
        let confirm = QuickCuaConfirm(id: "cmd_9", action: "Send email", remainingMs: 3500, totalMs: 5000)
        overlay.controller.receive(QuickCuaStatus(
            steps: [QuickCuaStep(text: "Composing", state: .working)],
            running: 1,
            level: 0.6,
            confirm: confirm
        ), epoch: 1)
        #expect(overlay.controller.model.confirm == confirm)
        // Switching skydive mode while the overlay is open re-registers the hotkey mode.
        overlay.controller.summon(epoch: 2, liveAudio: false, skydive: false)
        #expect(overlay.panel.watchedModes == [true, false])
    }
}

@MainActor
struct EscapeKeyTests {
    @Test func aFailedRegistrationUndoesTheHandler() {
        var removed = 0
        var system = EscapeKey.System.carbon
        system.install = { _, _, out in
            out = OpaquePointer(bitPattern: 1)
            return noErr
        }
        system.register = { _, _, _, _ in OSStatus(eventHotKeyExistsErr) }
        system.remove = { _ in removed += 1 }
        let key = EscapeKey(system: system) {}
        #expect(!key.register())
        #expect(removed == 1)
    }

    @Test func skydiveModeRegistersCtrlOptionEndInsteadOfBareEscape() {
        var registered: [(keyCode: UInt32, modifiers: UInt32)] = []
        var unregistered = 0
        var system = EscapeKey.System.carbon
        system.install = { _, _, out in
            out = OpaquePointer(bitPattern: 1)
            return noErr
        }
        system.register = { keyCode, modifiers, _, out in
            registered.append((keyCode, modifiers))
            out = OpaquePointer(bitPattern: 2)
            return noErr
        }
        system.unregister = { _ in unregistered += 1 }
        system.remove = { _ in }

        let key = EscapeKey(system: system) {}
        #expect(key.register(skydive: true))
        #expect(registered.count == 1)
        #expect(registered[0].keyCode == UInt32(kVK_End))
        #expect(registered[0].modifiers == UInt32(controlKey | optionKey))

        // Switching to non-Skydive mode unregisters Ctrl+Option+End and registers bare Escape.
        #expect(key.register(skydive: false))
        #expect(unregistered == 1)
        #expect(registered.count == 2)
        #expect(registered[1].keyCode == UInt32(kVK_Escape))
        #expect(registered[1].modifiers == 0)
        key.unregister()
    }

    @Test func onlyItsOwnHotKeyIsEsc() {
        #expect(EscapeKey.matches(EventHotKeyID(signature: 0x5143_5541, id: 1)))
        #expect(!EscapeKey.matches(EventHotKeyID(signature: 0x5143_5541, id: 2)))
        #expect(!EscapeKey.matches(EventHotKeyID(signature: 0x4142_4344, id: 1)))
    }
}
