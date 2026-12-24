import AppKit
import QuartzCore
import QuickChatCore

/// Quick Control Computer: a listening capsule above the Dock and, right
/// above it, the Router's steps as bubbles. Its shortcut or menu-bar row
/// opens it listening, and Comma's own pointer flies in to the middle of the
/// screen; the person's pointer stays theirs and shows throughout. It never
/// takes the keyboard, and the words never show.
///
/// Each pause in speech closes what was said so far into a segment and the
/// next words are heard at once. A segment waits for its settled words at most
/// `fastSettleLimit` when live words were shown by the pause, else
/// `settleLimit`; segments go to Main in the order they were said, those with
/// no words not at all, for the listening (`epoch`) Main named last. The
/// newest step enters at the bottom and older ones rise and fade, at most
/// three; a click on a step opens its Task.
///
/// While the Router runs a Task, the capsule shows its title in place of
/// "Listening" (`QuickCuaPill`), the newest Main names. Stop and Esc both stop
/// the run, turn off the microphone, and close the overlay. When a run finishes
/// on its own, the overlay stays open until the person or Main closes it.
/// Each listening source is made anew once it is
/// `idleRotateLimit` old, before the server's socket limit: at once if nothing
/// is being said, else once the words are done.
/// While a computer-use daemon's own pointer shows on the person's screens
/// (`agentPointer`), Comma's steps aside, and fades back to the middle once it
/// is gone. When the overlay goes by the button or Esc, Comma's pointer leaves
/// along its arc; when something else closes it, at once. With Reduce Motion,
/// all of it fades, and turning Reduce Motion on or off takes effect at once.
///
/// With `liveAudio`, each utterance goes to Main as it is heard, for Live Control's own socket, which transcribes it
/// and runs its final words; the overlay waits for its words at most `transcriptLimit`.
@MainActor
final class QuickCuaController {
    static let pauseLength: Double = 0.45
    static let shortPauseLength: Double = 0.32
    static let shortSpeechLimit: Double = 1.1
    static let prewarmLength: Double = 0.15
    static let settleLimit: TimeInterval = 3.5
    /// With live words shown by the pause, wait up to this long for the server's final words before falling back to them.
    static let fastSettleLimit: TimeInterval = 2.0
    /// Words that stop changing for this long end a segment, should the microphone hear no pause.
    static let textPause: TimeInterval = 2.5
    /// A listening source this old is made anew, well before the server ends its connection.
    static let idleRotateLimit: TimeInterval = 120
    /// Live Control's words for an utterance that ended: past its own 15 s limit, none come.
    static let transcriptLimit: TimeInterval = 20
    /// Live Control's audio (16 kHz mono s16le) goes in 40 ms chunks, each utterance with the 320 ms heard before it.
    static let chunkBytes = 1_280
    static let prerollBytes = 10_240
    /// The capsule drawing in and Comma's pointer leaving.
    private static let closing: TimeInterval = max(QuickCuaPill.collapsing, QuickCuaPointer.leaving) + 0.04
    private static let gap: CGFloat = 8
    private static let margin: CGFloat = 20

    /// Calls `exited` on the main thread once process `pid` ends; the result stops watching.
    typealias ProcessExitWatch = (_ pid: Int32, _ exited: @escaping @MainActor () -> Void) -> () -> Void

    /// Runs `work` after some seconds; the result cancels it.
    typealias Schedule = @MainActor (_ seconds: TimeInterval, _ work: @escaping @MainActor () -> Void) -> () -> Void

    static let mainQueue: Schedule = { seconds, work in
        let item = DispatchWorkItem { MainActor.assumeIsolated { work() } }
        DispatchQueue.main.asyncAfter(deadline: .now() + seconds, execute: item)
        return { item.cancel() }
    }

    /// What was said up to a pause, until its words settle.
    private final class Segment {
        let id = UUID().uuidString.lowercased()
        let slotId: Int?
        let pausedAt: TimeInterval
        var keys: [Int]
        let activeApp: String?
        var words: String?
        var lastWarmedDraft: String?
        var closed = false
        var cancelLimit: (() -> Void)?

        init(slotId: Int?, pausedAt: TimeInterval, keys: [Int], activeApp: String?) {
            self.slotId = slotId
            self.pausedAt = pausedAt
            self.keys = keys
            self.activeApp = activeApp
        }
    }

    private static let expiredOwner = "__expired__"

    private let notifyDaemonStop: () -> Void
    private let emit: (HostEvent) -> Void
    /// `liveAudio`: a source for Live Control's own socket (`onPCM`).
    private let makeSource: (_ draft: String, _ liveAudio: Bool) -> TranscriptSource
    private let schedule: Schedule
    private let now: () -> TimeInterval
    private let reduceMotion: () -> Bool
    private let panel: QuickCuaPanel
    let pill = QuickCuaPill()
    private let pointer = QuickCuaPointer()
    private let stack = CALayer()
    private var bubbles: [QuickCuaBubble] = []
    private var confirmView: QuickCuaConfirmView?
    private var speechView: QuickCuaSpeechView?
    private var scrollLimit: CGFloat = 0
    private(set) var model = QuickCuaModel()
    private var strings = QuickCuaStrings.english
    private var failed = QuickChatStrings.english.sendFailed
    private var microphoneDenied = QuickChatStrings.english.microphoneDenied
    private var speechUnavailable = QuickChatStrings.english.speechUnavailable
    private var speechFailure: SpeechFailure?
    /// The listening Main named last: the overlay's run, requests and closing are its.
    private var epoch = 0
    /// Each opening's number: what a closing left to do is not done for a later opening.
    private var opening = 0
    private var source: TranscriptSource?
    /// The microphone goes to Main for Live Control (`summon`): the utterance under way, and audio not yet gone.
    private var liveAudio = false
    /// SkydiveHost owns the microphone itself: skip local capture and drive the pill's level from `cuaStatus.level`.
    private var controls: SkydiveControls?
    private var buttons: [NSButton] = []
    private var drafts = SkydiveDrafts()
    private var composer: NSTextField?
    private var composerPanel: NSView?
    private var sendButton: NSButton?
    private var skydive = false
    private var utterance: String?
    private var audio = Data()
    /// Utterances ended and waiting for Live Control's words, each with the cancel of its `transcriptLimit`.
    private var awaiting: [String: () -> Void] = [:]
    /// All pieces heard from the current listening source, in order.
    private var pieces: [DictationPiece] = []
    /// Piece index → owning segment ID (or `expiredOwner` tombstone).
    private var pieceOwner: [Int: String] = [:]
    /// Utterance slot IDs already delivered or expired on the current source; late pieces for them are dropped.
    private var retiredSlots: Set<Int> = []
    /// Utterance slot IDs explicitly completed via `onUtteranceDone`.
    private var completedSlots: Set<Int> = []
    /// Speech began and has not paused yet.
    private var speechBegan = false
    /// A prewarm came since speech began: until the pause, each newer open draft warms Main at once, once.
    private var prewarmedOpen = false
    private var openWarmedDraft: String?
    private var segments: [Segment] = []
    private var level: CGFloat = 0
    /// The listening source's age limit: it is made anew when this fires, at once if nothing is being said.
    private var idleRotate: (() -> Void)?
    /// The source reached its age limit while words were being said: it is made anew once they are done.
    private var rotateWhenQuiet = false
    /// The words shown stopped changing: a pause, unless more comes.
    private var textQuiet: (() -> Void)?
    /// Each time Comma's pointer comes or goes: a later one cancels what an earlier one left to do.
    private var handover = 0
    /// Comma's pointer is leaving.
    private var leaving = false
    /// Computer-use daemons whose own pointer shows on the person's screens, by process, each with the cancel of the
    /// watch on its process's end: Comma's standing one stays away while any of them, still alive, does.
    private var daemons: [Int32: () -> Void] = [:]
    private let isProcessAlive: (Int32) -> Bool
    private let watchProcessExit: ProcessExitWatch
    private let frontmostApp: @MainActor () -> String?
    private var appearance: NSKeyValueObservation?
    private var motionPreference: NSObjectProtocol?

    init(
        emit: @escaping (HostEvent) -> Void,
        makeSource: @escaping (_ draft: String, _ liveAudio: Bool) -> TranscriptSource,
        panel: QuickCuaPanel = QuickCuaPanel(),
        schedule: @escaping Schedule = QuickCuaController.mainQueue,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
        reduceMotion: @escaping () -> Bool = { NSWorkspace.shared.accessibilityDisplayShouldReduceMotion },
        isProcessAlive: @escaping (Int32) -> Bool = QuickCuaController.processAlive,
        watchProcessExit: @escaping ProcessExitWatch = QuickCuaController.watchExit,
        notifyDaemonStop: @escaping () -> Void = {
            DistributedNotificationCenter.default().postNotificationName(
                Notification.Name("com.comma.cua.daemonStopRequested"), object: nil, userInfo: nil, deliverImmediately: true
            )
        },
        frontmostApp: @escaping @MainActor () -> String? = QuickCuaController.currentFrontmostApp
    ) {
        self.notifyDaemonStop = notifyDaemonStop
        self.emit = emit
        self.makeSource = makeSource
        self.panel = panel
        self.schedule = schedule
        self.now = now
        self.reduceMotion = reduceMotion
        self.isProcessAlive = isProcessAlive
        self.watchProcessExit = watchProcessExit
        self.frontmostApp = frontmostApp
        let content = panel.contentView!.layer!
        for child in [stack, pill.layer] { content.addSublayer(child) }
        panel.onClick = { [weak self] point in self?.click(at: point) }
        panel.onScroll = { [weak self] delta in self?.scroll(by: delta) }
        panel.onEscape = { [weak self] in
            guard let self else { return }
            if skydive { _ = handleKey(53) } else { escapePressed() }
        }
        // Carbon registers Control-Option-End in Skydive and bare Escape in Live Control.
        panel.onEmergencyStop = { [weak self] in self?.stopPressed() }
        panel.localKey = { [weak self] key in self?.handleKey(key) ?? false }
        // Light or dark: the capsule and the steps take the new colors, the title scrolling on.
        appearance = panel.observe(\.effectiveAppearance) { [weak self] _, _ in
            MainActor.assumeIsolated { self?.restyle() }
        }
        // Reduce Motion turned on or off: the title stops or starts scrolling at once.
        motionPreference = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.restyle() }
        }
    }

    /// The frontmost non-Comma application's name, trimmed and bounded to 128 UTF-8 bytes, or nil.
    static func currentFrontmostApp() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        if app.bundleIdentifier?.hasPrefix("surf.comma.") == true { return nil }
        guard let raw = app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return truncateUTF8(raw, maxBytes: 128)
    }

    private static func truncateUTF8(_ text: String, maxBytes: Int) -> String {
        if text.utf8.count <= maxBytes { return text }
        var out = ""
        var used = 0
        for ch in text {
            let n = ch.utf8.count
            if used + n > maxBytes { break }
            out.append(ch)
            used += n
        }
        return out
    }

    /// Whether process `pid` still runs; never asks about 0 or a negative number, which name groups of processes.
    nonisolated static func processAlive(_ pid: Int32) -> Bool {
        guard pid > 0 else { return false }
        return kill(pid, 0) == 0 || errno == EPERM
    }

    /// The kernel's word that process `pid` ended (a dispatch process source), on the main queue.
    nonisolated static func watchExit(_ pid: Int32, _ exited: @escaping @MainActor () -> Void) -> () -> Void {
        guard pid > 0 else { return {} }
        let source = DispatchSource.makeProcessSource(identifier: pid, eventMask: .exit, queue: .main)
        source.setEventHandler { MainActor.assumeIsolated { exited() } }
        source.resume()
        return { source.cancel() }
    }

    /// A computer-use daemon posts these (distributed, at once, with its `pid`) as its own pointer comes onto the
    /// person's screens, before it is drawn, and once it has left them; asked (`agentPointerQuery`), one on screen says
    /// so again (`DaemonCursor` in `ComputerUseHost`, which names them the same).
    static let agentPointerShown = Notification.Name("com.comma.cua.daemonCursorActive")
    static let agentPointerHidden = Notification.Name("com.comma.cua.daemonCursorIdle")
    static let agentPointerQuery = Notification.Name("com.comma.cua.daemonCursorQuery")

    isolated deinit {
        appearance?.invalidate()
        if let motionPreference { NSWorkspace.shared.notificationCenter.removeObserver(motionPreference) }
        for stopWatching in daemons.values { stopWatching() }
        panel.unwatch()
        panel.orderOut(nil)
        panel.hidePointer()
    }

    func configure(_ strings: QuickChatStrings) {
        self.strings = strings.cua ?? .english
        failed = strings.sendFailed
        microphoneDenied = strings.microphoneDenied
        speechUnavailable = strings.speechUnavailable
        panel.contentView?.setAccessibilityLabel(self.strings.label)
        if isOpen { layOutPill() }
    }

    var isOpen: Bool { model.phase != .idle }

    // MARK: Main

    /// The shortcut or the menu-bar row: it opens, or goes on, listening, and Comma's pointer comes to the middle of
    /// the screen. Each time Main names a new listening (`epoch`): an open overlay goes on as that one, without
    /// closing, and so do words still settling.
    func summon(epoch: Int, liveAudio: Bool = false, skydive: Bool = false) {
        if epoch != self.epoch {
            if composer != nil { setComposer(false) }
            drafts = SkydiveDrafts()
            model.relisten()
        }
        self.epoch = epoch
        let wasIdle = model.phase == .idle
        let modeChanged = skydive != self.skydive
        if source != nil, liveAudio != self.liveAudio || modeChanged {
            dropSegments()
            stopListening()
            if !modeChanged { showRun() }
        }
        self.liveAudio = liveAudio
        if modeChanged || wasIdle { clearControls() }
        self.skydive = skydive
        if wasIdle {
            model.compose()
            present()
        } else if modeChanged {
            model.receive(.none)
            var frame = panel.frame
            frame.origin.x = frame.midX - panelWidth / 2
            frame.size.width = panelWidth
            panel.setFrame(frame, display: false)
            stack.frame.size.width = panelWidth
            showRun()
            panel.watch(skydive: skydive)
        }
        if skydive { pointerAway(.now) } else { bringPointer() }
        if !skydive, source == nil { listen() }
    }

    /// Live Control's words for utterance `commandId` of listening `epoch`: final ones run there as its request.
    func transcript(epoch: Int, commandId: String, isFinal: Bool) {
        guard isFinal, model.phase != .idle, epoch == self.epoch, model.take(commandId) else { return }
        awaiting.removeValue(forKey: commandId)?()
        model.send(commandId)
        showRun()
    }

    /// Live Control took no request from utterance `commandId`, ended or still being said (whose rest then goes
    /// nowhere): nothing of it runs, and only a failure (not silence or a later utterance) shows.
    func transcriptError(epoch: Int, commandId: String, code: String) {
        guard model.phase != .idle, epoch == self.epoch else { return }
        let saying = utterance == commandId
        if saying { (utterance, audio) = (nil, Data()) }
        guard model.take(commandId) || saying else { return }
        awaiting.removeValue(forKey: commandId)?()
        if code != "empty_transcript", code != "superseded" { model.fail(message: speechUnavailable) }
        showRun()
    }

    /// Main's run, for the listening `epoch`: one for an earlier listening, or with the overlay closed, is not this one's.
    func receive(_ status: QuickCuaStatus, epoch: Int) {
        guard model.phase != .idle, epoch == self.epoch else { return }
        model.receive(status)
        if skydive {
            if drafts.receive(status), composer != nil { setComposer(false) }
            restoreDraft()
            if controls != status.controls {
                controls = status.controls
                installButtons()
            }
            panel.wantsKeys = composer != nil || status.confirm != nil
        }
        if skydive, let remoteLevel = status.level {
            pill.setLevel(CGFloat(remoteLevel))
        }
        showRun()
    }

    /// Main's answer for one of its requests; false when the request is not Quick CUA's.
    func result(requestId: String, ok: Bool, message: String?) -> Bool {
        guard model.answer(requestId, ok: ok, message: message ?? failed) else { return false }
        showRun()
        return true
    }

    /// Quick Chat opening, or Main turning it off or moving the focus: the overlay goes, a run going on, and Comma's
    /// pointer at once.
    func close() {
        guard model.phase != .idle else {
            // Closed already, Comma's pointer still leaving: it goes at once.
            if leaving { pointerAway(.now) }
            return
        }
        close(handing: .now)
    }

    /// The overlay goes, a run going on unless stopped; Comma's pointer leaves by `handing`.
    private func close(handing: Handing) {
        guard model.phase != .idle else { return }
        dropSegments()
        stopListening()
        clearControls()
        panel.unwatchEscape()
        pointerAway(handing)
        if model.close() { emit(.cuaDismiss(epoch: epoch)) }
        speechFailure = nil
        pill.shimmer(false, reduced: true)
        pill.collapse(reduced: reduceMotion())
        // The steps fade as the capsule draws in.
        let fade = CABasicAnimation(keyPath: "opacity")
        fade.fromValue = 1
        fade.toValue = 0
        fade.duration = 0.18
        stack.add(fade, forKey: "fade")
        stack.opacity = 0
        let closed = opening
        _ = schedule(Self.closing) { [weak self] in
            guard let self, opening == closed else { return }
            panel.orderOut(nil)
            removeBubbles()
        }
    }

    // MARK: The person

    func stopPressed() {
        escapePressed()
    }

    /// Esc: closes at once, stopping the run.
    func escapePressed() {
        guard model.phase != .idle else { return }
        _ = model.stop(stopped: strings.stopped)
        // A warm session can still own the daemon cursor between commands.
        emit(.cuaStop(epoch: epoch))
        notifyDaemonStop()
        close(handing: .leaving)
    }

    /// Daemon `pid`'s own pointer came onto the person's screens (`shows`), or left them. While any daemon's shows,
    /// Comma's standing pointer stays away: one Comma pointer, the daemon's, beside the person's own. Once none shows,
    /// Comma's fades back to the middle of the screen, should the overlay still be open.
    func agentPointer(pid: Int32, shows: Bool) {
        guard pid > 0 else { return }
        if !shows {
            daemons.removeValue(forKey: pid)?()
        } else if daemons[pid] == nil, isProcessAlive(pid) {
            // Ended without saying its pointer left (a crash): it counts no more from that moment.
            daemons[pid] = watchProcessExit(pid) { [weak self] in self?.agentPointer(pid: pid, shows: false) }
        }
        followAgentPointer()
    }

    /// Comma's standing pointer as the daemons' say, while the overlay is open.
    private func followAgentPointer() {
        if skydive { return pointerAway(.now) }
        if leaving, agentPointerShows { return pointerAway(.now) }
        guard isOpen, !leaving else { return }
        if agentPointerShows, pointer.visible {
            pointer.remove()
            panel.hidePointer()
        } else if !agentPointerShows, !pointer.visible {
            showPointer(reduced: true)
        }
    }

    /// A daemon's pointer shows: one whose process ended without a word counts no more, should its watch be late.
    private var agentPointerShows: Bool {
        for (pid, stopWatching) in daemons where !isProcessAlive(pid) {
            stopWatching()
            daemons.removeValue(forKey: pid)
        }
        return !daemons.isEmpty
    }

    // MARK: Showing

    private var panelWidth: CGFloat {
        (skydive ? QuickCuaSpeechView.maximumWidth : QuickCuaBubble.maximumWidth) + 2 * Self.margin
    }

    private func present() {
        // A closing still fading out leaves this opening alone.
        opening += 1
        removeBubbles()
        let screen = NSScreen.screens.first { NSMouseInRect(NSEvent.mouseLocation, $0.frame, false) }
            ?? NSScreen.main
        let area = screen?.frame ?? CGRect(x: 0, y: 0, width: 1440, height: 900)
        let dock = max((screen?.visibleFrame.minY ?? area.minY) - area.minY, 0)
        let width = panelWidth
        let stackBottom = Self.margin + QuickCuaPill.height + 10
        let height = stackBottom + Self.margin
        panel.setFrame(CGRect(x: area.midX - width / 2, y: area.minY + dock + 4, width: width, height: height),
                       display: false)
        stack.frame = CGRect(x: 0, y: stackBottom, width: width, height: Self.margin)
        layOutPill()
        stack.removeAnimation(forKey: "fade")
        stack.opacity = 1
        panel.orderFrontRegardless()
        pill.unfurl(reduced: reduceMotion())
        panel.watch(skydive: skydive)
    }

    /// The capsule: the run's Task title while one runs, otherwise "Listening" (or why it cannot listen), as wide as
    /// "Listening" at least and, for a title, `QuickCuaPill.titleWidth` at most; centered, so it grows about its
    /// middle. The same again changes nothing, so a title that comes with each step keeps scrolling where it is.
    private func layOutPill(animated: Bool = false) {
        let failureText: String? = switch speechFailure {
        case .microphoneDenied: microphoneDenied
        case .unavailable: speechUnavailable
        case nil: nil
        }
        let listening = failureText ?? strings.listening
        let title = controls?.paused == true ? (strings.controls?["paused"] ?? "Paused") : (failureText == nil ? (model.taskTitle ?? model.statusLabel) : nil)
        let rest = QuickCuaPill.width(for: listening)
        let baseWidth = title.map { max(rest, min(QuickCuaPill.width(for: $0), QuickCuaPill.titleWidth)) } ?? rest
        let width = min(panel.frame.width - 2 * Self.margin, baseWidth + pill.controlsWidth)
        let reduced = reduceMotion()
        let origin = CGPoint(x: ((panel.frame.width - width) / 2).rounded(), y: Self.margin)
        pill.show(title ?? listening, width: width, at: origin,
                  palette: QuickCuaPalette.current(panel.effectiveAppearance), scale: panel.backingScaleFactor,
                  reduced: reduced, animated: animated)
        if let well = composerPanel {
            well.frame = CGRect(x: origin.x, y: Self.margin + QuickCuaPill.height + 10, width: width, height: 42)
            if let layer = well.layer { QuickCuaPalette.current(panel.effectiveAppearance).dress(layer, height: 42) }
            composer?.frame = CGRect(x: 14, y: 11, width: width - 56, height: 20)
            sendButton?.frame = CGRect(x: width - 35, y: 7, width: 28, height: 28)
            updateSend()
        }
        var x = origin.x + width - 35 - pill.controlsWidth
        for b in buttons {
            b.setFrameOrigin(CGPoint(x: x, y: Self.margin + 7))
            x += b.frame.width + 4
        }
        pill.shimmer(isOpen && failureText == nil, reduced: reduced)
    }

    /// The colors of light or dark, on what shows.
    private func restyle() {
        guard isOpen else { return }
        if controls != nil { installButtons() }
        layOutPill()
        showRun()
    }

    /// Without the stack's own cross-fade, which would show its old picture.
    private func removeBubbles() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for bubble in bubbles { bubble.layer.removeFromSuperlayer() }
        confirmView?.layer.removeFromSuperlayer()
        speechView?.layer.removeFromSuperlayer()
        stack.bounds.origin.y = 0
        scrollLimit = 0
        CATransaction.commit()
        bubbles = []
        confirmView = nil
        speechView = nil
    }

    /// Comma's pointer flies in to the middle of the screen; one still leaving comes back. While a daemon's pointer
    /// shows, Comma's stays away until it goes, and one still leaving goes now.
    private func bringPointer() {
        handover += 1
        guard !pointer.visible || leaving else { return }
        let left = leaving
        leaving = false
        guard !agentPointerShows else {
            if left {
                pointer.remove()
                panel.hidePointer()
            }
            return
        }
        showPointer(reduced: reduceMotion())
    }

    /// Comma's pointer flies in (`reduced`: fades in) to the middle of the screen the person's pointer is on.
    private func showPointer(reduced: Bool) {
        let screen = panel.pointerPlace.screen
        panel.showPointer(pointer.layer, over: screen)
        let middle = CGPoint(x: (screen.width / 2).rounded(), y: (screen.height / 2).rounded())
        pointer.enter(at: middle, on: CGRect(origin: .zero, size: screen.size), reduced: reduced)
    }

    enum Handing {
        /// Comma's pointer goes at once: something else closed the overlay.
        case now
        /// Comma's pointer leaves along its arc.
        case leaving
    }

    /// Comma's pointer goes.
    private func pointerAway(_ handing: Handing) {
        if handing == .leaving, leaving { return }
        handover += 1
        guard handing == .leaving, pointer.visible else {
            leaving = false
            pointer.remove()
            panel.hidePointer()
            return
        }
        leaving = true
        let took = pointer.leave(reduced: reduceMotion())
        let handed = handover
        _ = schedule(took) { [weak self] in
            guard let self, handover == handed, leaving else { return }
            leaving = false
            panel.hidePointer()
        }
    }

    // MARK: Listening

    private func piece(_ index: Int) -> DictationPiece? { pieces.first { $0.index == index } }

    private func words(of keys: [Int]) -> String {
        let keySet = Set(keys)
        let joined = pieces.reduce(into: "") { out, p in
            guard keySet.contains(p.index) else { return }
            let trimmed = p.text.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { out = SpeechText.joined(out, trimmed) }
        }
        return joined.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var openWords: String { words(of: pieces.compactMap { pieceOwner[$0.index] == nil ? $0.index : nil }) }
    private var canRotate: Bool { !liveAudio && source != nil && !speechBegan && segments.isEmpty && openWords.isEmpty }

    private func listen() {
        // A new microphone: what failed before may work now.
        if speechFailure != nil {
            speechFailure = nil
            layOutPill(animated: true)
        }
        pieces = []
        pieceOwner = [:]
        retiredSlots = []
        completedSlots = []
        let source = makeSource("", liveAudio)
        // The source keeps these: they hold neither it nor the controller.
        if liveAudio {
            source.onPCM = { [weak self, weak source] pcm, edge in
                guard let self, let source, self.source === source else { return }
                heard(pcm, edge: edge)
            }
        }
        source.onPieces = { [weak self, weak source] pieces in
            guard let self, let source, self.source === source else { return }
            self.dictated(pieces)
        }
        source.onUtteranceDone = { [weak self, weak source] slotId in
            guard let self, let source, self.source === source else { return }
            self.completedSlots.insert(slotId)
            self.settle()
        }
        source.onSpeech = { [weak self, weak source] edge in
            guard let self, let source, self.source === source, !liveAudio else { return }
            switch edge {
            case .began:
                speechBegan = true
                prewarmedOpen = false
                openWarmedDraft = nil
                textQuiet?()
                textQuiet = nil
                segments.last?.closed = true
                settle()
                if model.phase != .idle {
                    emit(.cuaWarm(epoch: epoch, draft: nil))
                }
            case .prewarm:
                prewarm()
            case .paused:
                paused()
            }
        }
        source.onLevel = { [weak self, weak source] loudness in
            guard let self, let source, self.source === source else { return }
            level += (loudness - level) * (loudness > level ? 0.5 : 0.12)
            pill.setLevel(level)
        }
        source.onFailure = { [weak self, weak source] failure in
            guard let self, let source, self.source === source else { return }
            let waited = !awaiting.isEmpty
            self.dropSegments()
            self.stopListening()
            self.speechFailure = failure
            self.layOutPill()
            if waited { showRun() }
        }
        self.source = source
        source.start()
        // Its age counts from now, whatever the run shows meanwhile.
        rotateWhenQuiet = false
        idleRotate?()
        idleRotate = schedule(Self.idleRotateLimit) { [weak self] in
            guard let self else { return }
            idleRotate = nil
            if canRotate { rotate() } else { rotateWhenQuiet = true }
        }
    }

    /// The source is made anew once quiet and nothing settles: nothing is lost.
    private func maybeRotate() {
        guard rotateWhenQuiet, canRotate else { return }
        rotate()
    }

    private func rotate() { stopListening(); listen() }

    private func stopListening() {
        idleRotate?()
        idleRotate = nil
        rotateWhenQuiet = false
        source?.stop()
        source = nil
        if let open = utterance { emit(.cuaAudioCancel(epoch: epoch, commandId: open)) }
        utterance = nil
        audio = Data()
        for (id, cancel) in awaiting {
            cancel()
            _ = model.take(id)
        }
        awaiting = [:]
        pieces = []
        pieceOwner = [:]
        retiredSlots = []
        completedSlots = []
        speechBegan = false
        prewarmedOpen = false
        openWarmedDraft = nil
        textQuiet?()
        textQuiet = nil
        level = 0
        pill.setLevel(0)
    }

    /// Live Control's audio: each utterance goes to Main as it is heard, from just before its speech began to its pause,
    /// then waits for its words.
    private func heard(_ pcm: Data, edge: SpeechEdge?) {
        guard model.phase != .idle else { return }
        if edge == .began, utterance == nil {
            utterance = UUID().uuidString.lowercased()
            emit(.cuaAudioBegin(epoch: epoch, commandId: utterance!))
        }
        audio.append(pcm)
        guard let id = utterance else { return audio = Data(audio.suffix(Self.prerollBytes)) }
        while audio.count >= Self.chunkBytes || (edge == .paused && !audio.isEmpty) {
            emit(.cuaAudioChunk(epoch: epoch, pcm: audio.prefix(Self.chunkBytes).base64EncodedString()))
            audio = Data(audio.dropFirst(Self.chunkBytes))
        }
        guard edge == .paused else { return }
        utterance = nil
        model.finish(id)
        emit(.cuaAudioEnd(epoch: epoch, commandId: id))
        awaiting[id] = schedule(Self.transcriptLimit) { [weak self] in
            self?.awaiting[id] = nil
            if self?.model.take(id) == true { self?.showRun() }
        }
    }

    /// Pieces heard from the persistent source. Pieces carrying `slotId` route strictly to their matching
    /// segment (or are tombstoned if that slot already retired); legacy sources without `slotId` attach to an
    /// open trailing segment while quiet.
    private func dictated(_ newPieces: [DictationPiece]) {
        guard source != nil, newPieces != pieces else { return }
        let before = openWords
        for p in newPieces where pieceOwner[p.index] == nil {
            if let slotId = p.slotId {
                if retiredSlots.contains(slotId) {
                    pieceOwner[p.index] = Self.expiredOwner
                } else if let seg = segments.first(where: { $0.slotId == slotId && $0.words == nil }) {
                    // Drop any unfinalized live keys that were cleared during clip fallback.
                    seg.keys.removeAll { key in !newPieces.contains(where: { $0.index == key }) }
                    seg.keys.append(p.index)
                    pieceOwner[p.index] = seg.id
                }
                continue
            }
            if let last = segments.last, !speechBegan, !last.closed, last.words == nil, piece(p.index) == nil {
                last.keys.append(p.index)
                pieceOwner[p.index] = last.id
            }
        }
        pieces = newPieces
        let nowWords = openWords
        if nowWords != before {
            textQuiet?()
            textQuiet = nil
            // Only with no speech heard here: speech heard ends at its own pause, however slow its words come.
            if !speechBegan, !nowWords.isEmpty {
                textQuiet = schedule(Self.textPause) { [weak self] in
                    self?.textQuiet = nil
                    self?.paused()
                }
            }
        }
        settle()
        if let head = segments.first(where: { $0.words == nil }) {
            let draft = words(of: head.keys)
            if !draft.isEmpty && draft != head.lastWarmedDraft {
                head.lastWarmedDraft = draft
                emit(.cuaWarm(epoch: epoch, draft: draft))
            }
        } else if prewarmedOpen, !nowWords.isEmpty, nowWords != openWarmedDraft {
            // Between a prewarm and the pause, newer words warm Main at once, not only at the pause.
            openWarmedDraft = nowWords
            emit(.cuaWarm(epoch: epoch, draft: nowWords))
        }
        maybeRotate()
    }

    /// Short-silence prewarm: warms Main with the current unowned draft (once) without sealing or splitting the utterance.
    private func prewarm() {
        guard model.phase != .idle, source != nil else { return }
        let liveDraft = openWords
        let draft = liveDraft.isEmpty ? nil : liveDraft
        if prewarmedOpen, draft != nil, draft == openWarmedDraft { return }
        prewarmedOpen = true
        openWarmedDraft = draft
        emit(.cuaWarm(epoch: epoch, draft: draft))
    }

    /// A pause: seals the current utterance on the source and binds its unowned pieces to a FIFO segment.
    private func paused() {
        speechBegan = false
        let warmed: String?? = prewarmedOpen ? .some(openWarmedDraft) : .none
        prewarmedOpen = false
        openWarmedDraft = nil
        textQuiet?()
        textQuiet = nil
        guard let source else { return }
        let slotId = source.sealCurrentUtterance()
        let segment = Segment(slotId: slotId, pausedAt: now(), keys: [], activeApp: frontmostApp())
        for p in pieces where pieceOwner[p.index] == nil {
            if let slotId, let pSlot = p.slotId, pSlot != slotId { continue }
            segment.keys.append(p.index)
            pieceOwner[p.index] = segment.id
        }
        segments.append(segment)
        model.finish(segment.id)
        settle()
        if segment.words == nil {
            let liveDraft = words(of: segment.keys)
            if segments.first(where: { $0.words == nil }) === segment {
                let draft = liveDraft.isEmpty ? nil : liveDraft
                segment.lastWarmedDraft = draft
                if draft != warmed { emit(.cuaWarm(epoch: epoch, draft: draft)) }
            }
            let fast = !liveDraft.isEmpty && !source.isClipFallbackActive
            let limit = fast ? Self.fastSettleLimit : Self.settleLimit
            segment.cancelLimit = schedule(limit) { [weak self, weak segment] in
                guard let self, let segment, segment.words == nil else { return }
                if fast, self.source?.isClipFallbackActive == true {
                    let remaining = max(0, (segment.pausedAt + Self.settleLimit) - self.now())
                    if remaining > 0 {
                        segment.cancelLimit = self.schedule(remaining) { [weak self, weak segment] in
                            guard let self, let segment else { return }
                            self.complete(segment, self.words(of: segment.keys))
                        }
                        return
                    }
                }
                self.complete(segment, self.words(of: segment.keys))
            }
        }
        maybeRotate()
    }

    /// Segments settle on explicit `onUtteranceDone` when supported (never guessing early on multi-segment
    /// utterances), or when all owned pieces are final for legacy sources; then they deliver in FIFO order.
    private func settle() {
        let explicit = source?.usesExplicitUtteranceCompletion == true
        var any = false
        for segment in segments where segment.words == nil {
            let ready: Bool
            if explicit, let slotId = segment.slotId {
                ready = completedSlots.contains(slotId)
            } else {
                ready = !segment.keys.isEmpty && segment.keys.allSatisfy { piece($0)?.isFinal == true }
            }
            guard ready else { continue }
            segment.cancelLimit?()
            segment.cancelLimit = nil
            segment.words = words(of: segment.keys)
            if let slotId = segment.slotId { retiredSlots.insert(slotId) }
            source?.retireSlot(segment.slotId, pieceIndices: segment.keys)
            any = true
        }
        if any { deliver() }
    }

    private func complete(_ segment: Segment, _ words: String) {
        guard segment.words == nil else { return }
        segment.cancelLimit?()
        segment.cancelLimit = nil
        segment.words = words.trimmingCharacters(in: .whitespacesAndNewlines)
        if let slotId = segment.slotId { retiredSlots.insert(slotId) }
        source?.retireSlot(segment.slotId, pieceIndices: segment.keys)
        deliver()
    }

    /// Settled segments go in the order they were said, until one still settles.
    private func deliver() {
        while let first = segments.first, let words = first.words {
            segments.removeFirst()
            guard model.take(first.id), !words.isEmpty else { continue }
            model.send(first.id)
            emit(.cuaSubmit(requestId: first.id, text: words, epoch: epoch, activeApp: first.activeApp))
        }
        showRun()
        maybeRotate()
    }

    /// Segments still settling never go, nor their limits fire.
    private func dropSegments() {
        for segment in segments {
            segment.cancelLimit?()
            segment.cancelLimit = nil
        }
        segments = []
    }

    private func clearControls() {
        stack.frame.origin.y = Self.margin + QuickCuaPill.height + 10
        controls = nil
        for b in buttons { b.removeFromSuperview() }
        buttons = []
        pill.controlsWidth = 0
        if let composer { NotificationCenter.default.removeObserver(self, name: NSControl.textDidChangeNotification, object: composer) }
        drafts = SkydiveDrafts()
        composerPanel?.removeFromSuperview()
        composerPanel = nil
        sendButton = nil
        composer = nil
        panel.wantsKeys = false
    }

    private func installButtons() {
        for b in buttons { b.removeFromSuperview() }
        buttons = []
        pill.controlsWidth = 0
        guard let controls else { return }
        let palette = QuickCuaPalette.current(panel.effectiveAppearance)
        func add(_ key: String, _ fallback: String, _ symbol: String?) {
            let name = strings.controls?[key] ?? fallback
            let b = NSButton(title: "", target: self, action: #selector(controlPressed(_:)))
            b.identifier = .init(key)
            b.isBordered = false
            b.toolTip = name
            b.setAccessibilityLabel(name)
            b.wantsLayer = true
            b.layer?.cornerRadius = 14
            b.layer?.backgroundColor = palette.border.cgColor
            b.contentTintColor = palette.text
            var width: CGFloat = 28
            if let symbol {
                b.image = NSImage(systemSymbolName: symbol, accessibilityDescription: name)
                b.imagePosition = .imageOnly
            } else {
                b.attributedTitle = NSAttributedString(string: name, attributes: [
                    .font: NSFont.systemFont(ofSize: 13, weight: .medium), .foregroundColor: palette.buttonGlyph,
                ])
                b.layer?.backgroundColor = palette.button.cgColor
                width = ceil(b.attributedTitle.size().width) + 24
            }
            b.frame.size = CGSize(width: width, height: 28)
            panel.contentView?.addSubview(b)
            buttons.append(b)
            pill.controlsWidth += width + 4
        }
        if controls.micOn { add("mute", "Mute", "mic") } else { add("unmute", "Unmute", "mic.slash") }
        add("type", "Type a follow-up", "keyboard")
        if controls.paused { add("resume", "Resume", nil) }
    }

    @objc private func controlPressed(_ button: NSButton) {
        guard skydive, isOpen, let key = button.identifier?.rawValue else { return }
        switch key {
        case "type":
            drafts.paused = composer != nil
            setComposer(composer == nil)
            restoreDraft()
        case "mute", "unmute": emit(.cuaControl(epoch: epoch, action: "set_mic", value: key == "mute" ? "0" : "1"))
        case "resume": emit(.cuaControl(epoch: epoch, action: key, value: ""))
        default: break
        }
    }

    private func setComposer(_ open: Bool) {
        let bottom = Self.margin + QuickCuaPill.height + 10
        if let composer { NotificationCenter.default.removeObserver(self, name: NSControl.textDidChangeNotification, object: composer) }
        composerPanel?.removeFromSuperview()
        composerPanel = nil
        sendButton = nil
        composer = nil
        panel.wantsKeys = open || model.confirm != nil
        stack.frame.origin.y = bottom + (open ? 52 : 0)
        if open {
            let well = NSView()
            well.wantsLayer = true
            well.layer?.masksToBounds = false
            panel.contentView?.addSubview(well)
            composerPanel = well
            let field = NSTextField()
            field.isBordered = false
            field.drawsBackground = false
            field.focusRingType = .none
            field.usesSingleLineMode = true
            field.placeholderString = strings.controls?["type"] ?? "Type a follow-up"
            well.addSubview(field)
            composer = field
            let send = NSButton(title: "", target: self, action: #selector(sendFollowUp))
            send.image = NSImage(systemSymbolName: "arrow.up", accessibilityDescription: strings.controls?["send"] ?? "Send")
            send.imagePosition = .imageOnly
            send.isBordered = false
            send.wantsLayer = true
            send.layer?.cornerRadius = 14
            well.addSubview(send)
            sendButton = send
            NotificationCenter.default.addObserver(self, selector: #selector(textChanged(_:)), name: NSControl.textDidChangeNotification, object: field)
            panel.makeKey()
            panel.makeFirstResponder(field)
        } else {
            panel.makeFirstResponder(nil)
            panel.resignKey()
        }
        showRun()
    }

    @objc private func textChanged(_ notification: Notification) {
        restoreDraft()
        updateSend()
    }

    private func restoreDraft() {
        let editor = composer?.currentEditor() as? NSTextView
        guard let text = drafts.next(empty: (editor?.string ?? composer?.stringValue ?? "").isEmpty,
                                     composing: editor?.hasMarkedText() ?? false) else { return }
        if composer == nil { setComposer(true) }
        composer?.stringValue = text
        updateSend()
    }

    private func updateSend() {
        guard let sendButton, let text = composer?.stringValue else { return }
        let colors = QuickCuaPalette.current(panel.effectiveAppearance)
        sendButton.isEnabled = !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && text.utf8.count <= 8192
        sendButton.layer?.backgroundColor = (sendButton.isEnabled ? colors.button : colors.border).cgColor
        sendButton.contentTintColor = sendButton.isEnabled ? colors.buttonGlyph : colors.secondary
    }

    @objc private func sendFollowUp() { _ = handleKey(36) }

    private func handleKey(_ key: UInt16) -> Bool {
        guard skydive, isOpen else { return false }
        if let composer {
            if (composer.currentEditor() as? NSTextView)?.hasMarkedText() == true { return false }
            if key == 53 {
                drafts.paused = true
                setComposer(false)
                return true
            }
            guard key == 36 || key == 76 else { return false }
            let text = composer.stringValue
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, text.utf8.count <= 8192 {
                emit(.cuaControl(epoch: epoch, action: "send_text", value: text))
                setComposer(false)
                restoreDraft()
            }
            return true
        }
        guard let card = confirmView, [36, 76, 48, 53].contains(key) else { return false }
        emit(.cuaConfirmReply(commandId: card.confirm.id, proceed: key != 53))
        return true
    }

    private func click(at point: CGPoint) {
        if pill.buttonTarget.contains(point) { return stopPressed() }
        let inStack = stack.convert(point, from: panel.contentView?.layer)
        guard stack.bounds.contains(inStack) else { return }
        if let confirmView, confirmView.layer.frame.contains(inStack) {
            let local = confirmView.layer.convert(inStack, from: stack)
            if confirmView.continueFrame.contains(local) {
                emit(.cuaConfirmReply(commandId: confirmView.confirm.id, proceed: true))
                return
            }
            if confirmView.cancelFrame.contains(local) {
                emit(.cuaConfirmReply(commandId: confirmView.confirm.id, proceed: false))
                return
            }
            return
        }
        guard let bubble = bubbles.first(where: { $0.layer.frame.contains(inStack) }) else { return }
        if !model.actions.isEmpty, bubble === bubbles.last {
            let point = bubble.layer.convert(inStack, from: stack)
            if let id = bubble.action(at: point) { emit(.cuaAction(epoch: epoch, action: id)) }
            return
        }
        if skydive, bubble.step.state == .failed {
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setString(bubble.step.copyText ?? bubble.step.text, forType: .string)
            bubble.showCopied(strings.controls?["copied"] ?? "Copied", schedule: schedule) { [weak self] in
                self?.showRun()
            }
            return
        }
        if let task = bubble.step.taskId { emit(.cuaOpenTask(taskId: task)) }
    }

    // MARK: The run

    /// Grow up from the Dock. If a reply exceeds the screen, scroll the stack and keep Stop in place.
    private func fitStack(height: CGFloat) {
        let bottom = stack.frame.minY
        let available = (panel.screen?.visibleFrame.maxY ?? CGFloat.greatestFiniteMagnitude) - panel.frame.minY - bottom
        let visible = min(height + Self.margin, max(Self.margin, available))
        scrollLimit = max(0, height + Self.margin - visible)
        stack.masksToBounds = scrollLimit > 0
        stack.bounds.origin.y = min(stack.bounds.minY, scrollLimit)
        if panel.frame.height != bottom + visible {
            var frame = panel.frame
            frame.size.height = bottom + visible
            panel.setFrame(frame, display: false)
            stack.frame = CGRect(x: 0, y: bottom, width: frame.width, height: visible)
        }
    }

    private func scroll(by delta: CGFloat) {
        if let card = confirmView, card.scroll(at: card.layer.convert(panel.mouseLocationOutsideOfEventStream, from: panel.contentView?.layer), by: delta) { return }
        guard scrollLimit > 0 else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        stack.bounds.origin.y = min(scrollLimit, max(0, stack.bounds.minY + delta))
        CATransaction.commit()
    }

    /// The steps as bubbles: the newest enters at the bottom, older ones rise, and one past the third fades.
    private func showRun() {
        guard model.phase != .idle else { return }
        layOutPill(animated: true)
        var steps = model.steps
        if steps.isEmpty, model.atMain { steps = [QuickCuaStep(text: strings.working, state: .working)] }
        let palette = QuickCuaPalette.current(panel.effectiveAppearance)
        let scale = panel.backingScaleFactor
        // Bubbles of the same words stay, their state shown anew; "Working…" becomes the first step; the rest are new.
        var pool = bubbles
        var next: [QuickCuaBubble] = []
        var entering: [QuickCuaBubble] = []
        for (i, step) in steps.enumerated() {
            let actions = i == steps.count - 1 ? model.actions : []
            let index = pool.firstIndex { $0.step.text == step.text }
                ?? pool.firstIndex { $0.step.text == strings.working && $0.step.state == .working }
            if let index {
                let reused = pool.remove(at: index)
                reused.show(step, actions: actions, palette: palette, scale: scale)
                next.append(reused)
            } else {
                let bubble = QuickCuaBubble(step, actions: actions, palette: palette, scale: scale)
                // Without the stack's own cross-fade, which would show its old picture over the moving bubbles.
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                stack.addSublayer(bubble.layer)
                CATransaction.commit()
                entering.append(bubble)
                next.append(bubble)
            }
        }
        for gone in pool {
            CATransaction.begin()
            CATransaction.setCompletionBlock {
                CATransaction.begin()
                CATransaction.setDisableActions(true)
                gone.layer.removeFromSuperlayer()
                CATransaction.commit()
            }
            // It rises a whole place with the others, so the next one never runs into it.
            CATransaction.setAnimationDuration(0.24)
            CATransaction.setAnimationTimingFunction(CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1))
            gone.layer.opacity = 0
            gone.layer.position.y += gone.height + Self.gap
            CATransaction.commit()
        }
        bubbles = next
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        var baseY: CGFloat = 0
        if let confirm = model.confirm {
            let card: QuickCuaConfirmView
            if let existing = confirmView {
                if existing.confirm.id != confirm.id { stack.bounds.origin.y = 0 }
                existing.show(confirm, strings: strings, palette: palette, scale: scale)
                card = existing
            } else {
                card = QuickCuaConfirmView(confirm, strings: strings, palette: palette, scale: scale)
                stack.addSublayer(card.layer)
                confirmView = card
                stack.bounds.origin.y = 0
            }
            card.layer.position = CGPoint(x: stack.bounds.midX, y: card.layer.bounds.height / 2)
            baseY = card.layer.bounds.height + Self.gap
        } else {
            confirmView?.layer.removeFromSuperlayer()
            confirmView = nil
        }
        if let speech = model.speech {
            let card = speechView ?? QuickCuaSpeechView()
            if speechView == nil {
                stack.addSublayer(card.layer)
                speechView = card
            }
            card.show(speech, palette: palette, scale: scale)
            card.layer.position = CGPoint(x: stack.bounds.midX, y: baseY + card.height / 2)
            baseY += card.height + Self.gap
        } else {
            speechView?.layer.removeFromSuperlayer()
            speechView = nil
        }
        let contentHeight = bubbles.reduce(baseY) { $0 + $1.height + Self.gap }
        fitStack(height: max(0, contentHeight - Self.gap))
        CATransaction.commit()
        let now = stack.convertTime(CACurrentMediaTime(), from: nil)
        let ease = CAMediaTimingFunction(controlPoints: 0.23, 1, 0.32, 1)
        CATransaction.begin()
        CATransaction.setAnimationDuration(0.28)
        CATransaction.setAnimationTimingFunction(ease)
        for (index, bubble) in bubbles.reversed().enumerated() {
            let y = baseY + bubble.height / 2
            baseY += bubble.height + Self.gap
            let target = CGPoint(x: stack.bounds.midX, y: y)
            // Older steps recede.
            let opacity: Float = index == 0 ? 1 : index == 1 ? 0.9 : 0.7
            guard entering.contains(where: { $0 === bubble }) else {
                bubble.layer.position = target
                bubble.layer.opacity = opacity
                continue
            }
            // A new step rises from below its place once the older ones have made room.
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            bubble.layer.position = target
            bubble.layer.opacity = opacity
            CATransaction.commit()
            let rise = CABasicAnimation(keyPath: "position.y")
            rise.fromValue = target.y - 14
            let fade = CABasicAnimation(keyPath: "opacity")
            fade.fromValue = 0
            let group = CAAnimationGroup()
            group.animations = [rise, fade]
            group.duration = 0.3
            group.timingFunction = ease
            group.beginTime = now + 0.08
            group.fillMode = .backwards
            bubble.layer.add(group, forKey: "enter")
        }
        CATransaction.commit()
    }
}
