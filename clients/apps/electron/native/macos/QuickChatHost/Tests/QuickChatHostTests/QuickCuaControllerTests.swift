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
}

@MainActor
private final class Speech: TranscriptSource {
    var onText: ((String) -> Void)?
    var onLevel: ((CGFloat) -> Void)?
    var onSpeech: ((SpeechEdge) -> Void)?
    var onFailure: ((SpeechFailure) -> Void)?
    var text = ""
    let draft = ""
    let audio: Data? = nil
    var stopped = false
    private var answer: CheckedContinuation<String?, Never>?
    private var settled: String??

    func start() {}
    func stop() {
        stopped = true
        answer?.resume(returning: nil)
        answer = nil
    }

    func finish() async -> String { text }
    func serverWords(waitForSlot: Bool) async -> String? {
        if stopped { return nil }
        if let settled { return settled }
        return await withCheckedContinuation { answer = $0 }
    }

    /// The words as shown while they are spoken.
    func say(_ words: String) {
        onSpeech?(.began)
        write(words)
    }

    /// New words shown, with no speech heard here.
    func write(_ words: String) {
        text = words
        onText?(words)
    }

    /// The server's settled words, now or once asked.
    func settle(_ words: String?) {
        if let answer {
            self.answer = nil
            answer.resume(returning: words)
        } else {
            settled = .some(words)
        }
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

    @Test func aPauseSendsTheSettledWordsAndTheNextWordsAreHeardAtOnce() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 7)
        let first = overlay.listening
        first.say("Open Cal")
        first.onSpeech?(.paused)
        // The next words are heard at once, while the first settle.
        #expect(overlay.sources.count == 2)
        #expect(overlay.events.isEmpty)
        overlay.activeApp = "Safari"
        first.settle("Open Calendar")
        await overlay.drain()
        #expect(overlay.events.count == 1)
        guard case let .cuaSubmit(_, text, epoch, activeApp) = overlay.events[0] else { Issue.record(); return }
        #expect(text == "Open Calendar")
        #expect(epoch == 7)
        #expect(activeApp == "Safari")
    }

    @Test func segmentsGoInTheOrderSaidWhateverOrderTheySettleIn() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let a = overlay.listening
        a.onSpeech?(.began)
        a.onSpeech?(.paused)
        let b = overlay.listening
        b.onSpeech?(.began)
        b.onSpeech?(.paused)
        b.settle("and add lunch at noon")
        await overlay.drain()
        #expect(overlay.said.isEmpty)
        a.settle("Open Calendar")
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar", "and add lunch at noon"])
    }

    @Test func aSegmentWithNoWordsGoesNowhereAndTheNextWaitsForItsOwnPause() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let cough = overlay.listening
        cough.onSpeech?(.began)
        cough.onSpeech?(.paused)
        cough.settle("")
        await overlay.drain()
        overlay.listening.say("Open")
        await overlay.drain()
        #expect(overlay.events.isEmpty)
        await overlay.ask("Open Calendar")
        #expect(overlay.said == ["Open Calendar"])
    }

    @Test func liveWordsShownByThePauseGoAfterTheShortLimitAndTheirConnectionCloses() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.say("Open Calendar")
        speech.onSpeech?(.paused)
        await overlay.drain()
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit - 0.01)
        await overlay.drain()
        #expect(overlay.events.isEmpty)
        #expect(!speech.stopped)
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit)
        await overlay.drain()
        #expect(overlay.said == ["Open Calendar"])
        #expect(speech.stopped)
    }

    @Test func theLimitTakesTheLatestWordsShownAndNoneGoesWhenTheyCameToNothing() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let corrected = overlay.listening
        corrected.say("open cal")
        corrected.onSpeech?(.paused)
        overlay.clock.advance(to: 0.1)
        corrected.text = "open calendar settings"
        overlay.clock.advance(to: QuickCuaController.fastSettleLimit)
        await overlay.drain()
        #expect(overlay.said == ["open calendar settings"])
        let retracted = overlay.listening
        retracted.say("um")
        retracted.onSpeech?(.paused)
        retracted.text = ""
        overlay.clock.advance(to: 1)
        await overlay.drain()
        #expect(overlay.said == ["open calendar settings"])
    }

    @Test func speechWithNoLiveWordsYetWaitsTheLongerLimitForThem() async {
        let overlay = Overlay()
        overlay.controller.summon(epoch: 1)
        let speech = overlay.listening
        speech.onSpeech?(.began)
        speech.onSpeech?(.paused)
        overlay.clock.advance(to: 1)
        speech.text = "Open Mail"
        overlay.clock.advance(to: QuickCuaController.settleLimit - 0.01)
        await overlay.drain()
        #expect(overlay.events.isEmpty)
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
        #expect(overlay.sources.count == 2)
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

        // Speech at the limit ends at its pause, which hears the next words on a new source anyway.
        let spoken = Overlay()
        spoken.controller.summon(epoch: 1)
        spoken.clock.advance(to: QuickCuaController.idleRotateLimit - 5)
        spoken.listening.onSpeech?(.began)
        spoken.clock.advance(to: QuickCuaController.idleRotateLimit + 5)
        #expect(spoken.sources.count == 1)
        spoken.listening.onSpeech?(.paused)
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
        // Words shown with no pause heard end a segment after `textPause`: a new connection hears what comes next.
        shown.clock.advance(to: QuickCuaController.textPause)
        #expect(shown.sources.count == 2)
        // Closing ends the wait for a new one.
        shown.controller.close()
        shown.clock.advance(to: 1_000)
        #expect(shown.sources.count == 2)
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
        #expect(overlay.events.last == .cuaStop(epoch: 1))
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
        #expect(overlay.sources.count == 2)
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
        #expect(overlay.events.last == .cuaStop(epoch: 1))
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
