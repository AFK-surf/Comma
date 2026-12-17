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
    override func orderFrontRegardless() {}
    override func orderOut(_ sender: Any?) { orderedOut += 1 }
    override func watch() {}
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
    var events: [HostEvent] = []
    var sources: [Speech] = []
    lazy var controller = QuickCuaController(
        emit: { [unowned self] in events.append($0) },
        makeSource: { [unowned self] _ in
            let speech = Speech()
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
        speech.onSpeech?(.paused)
        let atPause = overlay.events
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
        #expect(quiet(0.24) == .prewarm)
        #expect(voice(0.6) == nil)
        #expect(quiet(0.20) == .prewarm)
        #expect(quiet(0.18) == nil)
        #expect(quiet(0.12) == nil)
        #expect(quiet(0.05) == .paused)

        for length in [0.4, 1.1] {
            #expect(voice(length) == .began)
            #expect(quiet(0.20) == .prewarm)
            #expect(quiet(0.16) == nil)
            #expect(quiet(0.02) == .paused)
        }
        #expect(voice(1.5) == .began)
        #expect(quiet(0.20) == .prewarm)
        #expect(quiet(0.18) == nil)
        #expect(quiet(0.17) == .paused)
        #expect(quiet(1) == nil)
    }

    @Test func prewarmEmitsCuaWarmWithoutSealingOrSplittingUtterance() async {
        #expect(QuickCuaController.prewarmLength == 0.20)
        #expect(QuickCuaController.pauseLength == 0.55)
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
        #expect(cuaDict.pauseDetector.prewarmLength == 0.20)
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

    @Test func theButtonClosesAtOnceWithNothingAsked() {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        overlay.controller.stopPressed()
        #expect(!overlay.controller.isOpen)
        #expect(overlay.stops == 0)
        overlay.clock.advance(to: overlay.clock.now + 1)
        #expect(overlay.dismissals == 1)
    }

    @Test func theButtonStopsTheRunAndListensAgainForWhatComesNext() async {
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
        // Main stops the run of this listening; the overlay stays, listening anew with nothing of those words.
        #expect(overlay.stops == 1)
        #expect(overlay.events.last == .cuaStop(epoch: 1, keepListening: true))
        #expect(overlay.dismissals == 0)
        #expect(overlay.controller.isOpen)
        #expect(overlay.sources.count == heard + 1)
        #expect(overlay.sources.dropLast().allSatisfy { $0.stopped })
        #expect(overlay.pill.text == "Listening…")
        #expect(overlay.pill.shimmers)
        settling.settle("And book")
        await overlay.drain()
        #expect(overlay.said == ["Reply to Lin"])
        // Main's run ends done: the overlay waits for what comes next instead of going.
        overlay.running(0, .done)
        overlay.clock.advance(to: overlay.clock.now + 60)
        #expect(overlay.controller.isOpen)
        await overlay.ask("Open Mail")
        #expect(overlay.said == ["Reply to Lin", "Open Mail"])
        // A run that ends by itself leaves it open too.
        overlay.running(0, .done)
        overlay.clock.advance(to: overlay.clock.now + 60)
        #expect(overlay.controller.isOpen)
        #expect(overlay.dismissals == 0)
    }

    @Test func statusesToldBeforeTheStopNeitherBringTheTitleBackNorKeepTheButtonFromClosing() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long)
        overlay.controller.stopPressed()
        // Main's progress from before it read the stop.
        overlay.titled(Self.long, step: "Writing")
        #expect(overlay.controller.model.stopping)
        #expect(overlay.pill.text == "Listening…")
        overlay.controller.stopPressed()
        #expect(!overlay.controller.isOpen)
        #expect(overlay.stops == 1)
        #expect(overlay.dismissals == 1)
    }

    @Test func aRequestRightAfterAStopNeverBringsTheLastTitleBack() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.titled(Self.long)
        overlay.controller.stopPressed()
        // The next words go before Main answered the stop.
        await overlay.ask("Open Mail")
        #expect(overlay.said == ["Write to Lin", "Open Mail"])
        #expect(overlay.controller.model.taskTitle == nil)
        #expect(overlay.pill.text == "Listening…")
    }

    @Test func listeningAnewAfterAStopTriesTheMicrophoneAgain() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Write to Lin")
        overlay.running(1)
        overlay.listening.onFailure?(.unavailable)
        #expect(overlay.pill.text == "Speech recognition is unavailable.")
        overlay.controller.stopPressed()
        #expect(overlay.pill.text == "Listening…")
        #expect(overlay.pill.shimmers)
    }

    @Test func listeningAgainAfterAStopTheButtonClosesButSilenceNever() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        await overlay.ask("Open Calendar")
        overlay.running(1)
        overlay.controller.stopPressed()
        // A second press before Main's status: nothing more to stop, so it closes.
        overlay.controller.stopPressed()
        #expect(!overlay.controller.isOpen)
        #expect(overlay.stops == 1)
        #expect(overlay.dismissals == 1)

        let quiet = Overlay()
        quiet.controller.summon(epoch: 1)
        await quiet.ask("Open Calendar")
        quiet.running(1)
        quiet.controller.stopPressed()
        quiet.running(0, .done)
        quiet.clock.advance(to: quiet.clock.now + 600)
        #expect(quiet.controller.isOpen)
        #expect(quiet.stops == 1)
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
        // Stopped in listening 1; before Main's answer, Main names listening 2 over the open overlay.
        overlay.controller.stopPressed()
        #expect(overlay.events.last == .cuaStop(epoch: 1, keepListening: true))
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
        #expect(overlay.stops == 1)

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
        #expect(overlay.pill.text == "Listening…")
        #expect(!overlay.pill.scrolls)
        #expect(overlay.pill.shimmers)
        overlay.running(0, .done)
        overlay.controller.stopPressed()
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
            makeSource: { _ in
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
        system.register = { _, _ in OSStatus(eventHotKeyExistsErr) }
        system.remove = { _ in removed += 1 }
        let key = EscapeKey(system: system) {}
        #expect(!key.register())
        #expect(removed == 1)
    }

    @Test func onlyItsOwnHotKeyIsEsc() {
        #expect(EscapeKey.matches(EventHotKeyID(signature: 0x5143_5541, id: 1)))
        #expect(!EscapeKey.matches(EventHotKeyID(signature: 0x5143_5541, id: 2)))
        #expect(!EscapeKey.matches(EventHotKeyID(signature: 0x4142_4344, id: 1)))
    }
}
