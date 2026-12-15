@preconcurrency import ActivityKit
@preconcurrency import AVFoundation
import CommaCore
import Foundation
import Observation
import os

/// The only owner of a voice call: its protocol session, audio and Live Activity. Views only show it.
/// Leaving the chat, minimizing the call page or backgrounding the app never ends the call
/// (`UIBackgroundModes: audio` keeps the process running while the microphone is open).
@MainActor @Observable
final class CallController {
    /// Why a call that never started, or ended, says what it says.
    enum Notice: Equatable { case microphone, output }

    /// Whether the signed-in Workspace can take in-app calls. The Call button shows only then, or during a call.
    private(set) var available = false
    private(set) var phase: VoiceCallPhase = .idle
    private(set) var result: VoiceCallResult?
    private(set) var muted = false
    private(set) var speaking = false
    /// The agent's voice level as it plays, 0 to 1; drives the ripples around the avatar.
    private(set) var agentLevel: Double = 0
    private(set) var output: CallOutput = .speaker
    /// A headset or Bluetooth device can take the call, so output is chosen with the system route picker.
    private(set) var externalOutputs = false
    private(set) var connectedAt: Date?
    private(set) var endedAt: Date?
    private(set) var notice: Notice?
    /// The user pressed End; shown as ending before the session reports it.
    private(set) var endingRequested = false
    /// Account and Workspace this call belongs to, so minimizing and switching Workspaces never misroutes actions.
    struct CallScope: Equatable { let accountID: String; let workspaceID: String; let groupID: String }
    /// An online computer whose station serves its live screen over the mesh.
    struct CallComputer: Identifiable, Equatable, Sendable {
        let id: String; let name: String; let stationID: String?; let online: Bool; let showsScreen: Bool
    }

    private(set) var workState: VoiceActivityState?
    private(set) var delegations: [VoiceDelegation] = []
    private(set) var stopErrors: [String: String] = [:]
    private(set) var stoppedTaskIDs: Set<String> = []
    private(set) var stoppedDelegationIDs: Set<String> = []
    private(set) var dismissedDelegationIDs: Set<String> = []
    private var stopTokens: [String: (token: UUID, commands: Set<String>)] = [:]
    private(set) var routerCall: Bool?
    private(set) var availableComputers: [CallComputer] = []
    private(set) var selectedComputerID: String? {
        didSet {
            // A request belongs to the computer it was typed for.
            if let command = quickCommand, command.deviceID != selectedComputerID { clearQuickCommand() }
            syncCallMode()
        }
    }
    /// The computer whose screen was open when it went offline. The stage says so and waits for the user to choose:
    /// it never opens another computer's screen on its own.
    private(set) var lostComputer: CallComputer?
    /// A side of the screen the full page's work card can be tucked against.
    enum CallEdge: Equatable, Sendable { case leading, trailing }
    /// Where the work card is tucked away as a handle; nil shows the card.
    private(set) var workCardEdge: CallEdge?
    /// The strip a stashed work card leaves on the screen, in window coordinates, so the page's edge swipe leaves it
    /// to the card's own drag. Nil while the card is not stashed.
    @ObservationIgnored var workCardStrip: CGRect?
    private(set) var cuaScreenActive = false { didSet { syncCallMode() } }
    private(set) var screenModel: PhoneMeshScreenModel?
    private(set) var screenVia: String?
    #if DEBUG
    private(set) var previewScreenActive = false
    private(set) var previewScreenControl = false
    /// The offline fixture's End waits for the server's goodbye, as a live session does.
    @ObservationIgnored var previewAwaitsGoodbye = false
    #endif
    /// Bounded wait for `taskSummaries` resolution before failing a stop attempt; tests inject a deterministic waiter.
    @ObservationIgnored var waitForSummaryTimeout: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(8)) }
    /// How long a closed screen keeps streaming, so the stage shows its last picture while it folds back into the
    /// Computer button; tests inject a deterministic waiter.
    @ObservationIgnored var screenLinger: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(360)) }
    /// Settings › Advanced › Debug › Quick Control Computer. Off (the default), the call has no computer screen, no typed
    /// commands and no Quick Control Computer entry; turning it off during a call closes the screen and keeps the call.
    private(set) var quickControlEnabled: Bool
    /// How the call asks the Router to take it (`call.mode`): `cua` while the computer screen is open, or opening for
    /// Quick Control Computer, on that computer; `voice` otherwise.
    private(set) var requestedMode: VoiceCallMode = .voice
    /// The latest typed request for one computer until Salix takes it (names it on a delegation). One that could not be
    /// sent, or was not taken in time, keeps its words; a timed-out one may still run, so it says to check the Tasks.
    /// The work it starts shows as any delegated work, with its Stop.
    struct QuickCommand: Equatable {
        enum State: Equatable { case sending, sendFailed, timedOut }
        let id: String; let text: String; let deviceID: String; var state: State
    }
    private(set) var quickCommand: QuickCommand?
    /// How long a sent request waits to be taken; tests inject a deterministic waiter.
    @ObservationIgnored var quickCommandTimeout: @Sendable () async -> Void = { try? await Task.sleep(for: .seconds(15)) }
    /// Which of the call's surfaces holds the open screen's one picture: the bubble once the page has shrunk past 60 %
    /// (`CallSurfaceController` says), the page otherwise.
    var screenInBubble = false
    /// The full page; false shows the floating bubble. The call is the same either way.
    var expanded = false { didSet { if expanded != oldValue { syncCUAScreenLifecycle() } } }

    var activeComputer: CallComputer? {
        guard let id = selectedComputerID else { return lostComputer == nil ? availableComputers.first : nil }
        return availableComputers.first { $0.id == id }
    }
    var isCUAControlling: Bool {
        if let screenModel { return screenModel.control }
        #if DEBUG
        return previewScreenControl
        #else
        return false
        #endif
    }

    func isStopping(_ taskID: String) -> Bool { stopTokens[taskID] != nil }
    /// The call's work as it shows: running delegations first, then finished ones not dismissed that left a Task or a
    /// summary, newest first in each group. Ordinary questions and answers leave nothing.
    var visibleDelegations: [VoiceDelegation] {
        let finished = delegations.filter { !$0.status.isActive && !dismissedDelegationIDs.contains($0.id) && ($0.taskID != nil || $0.summary != nil) }
        return delegations.filter(\.status.isActive).reversed() + finished.reversed()
    }
    /// The delegation the call leads with.
    var activeDelegation: VoiceDelegation? { visibleDelegations.first }
    var hasActiveWork: Bool { workState == .thinking || workState == .working || delegations.contains(where: \.status.isActive) }
    /// The full page shows a work card.
    var hasVisibleWork: Bool { hasActiveWork || activeDelegation != nil }
    /// Once the call has had work to show, its card stays for the rest of the call.
    private(set) var showsWorkCard = false
    /// The call's latest delegation, kept after the list lets it go, so a card that stays still says something.
    var lastDelegation: VoiceDelegation? { delegations.last ?? keptDelegation }
    private var keptDelegation: VoiceDelegation?
    /// Stopping a shown task failed.
    var hasStopError: Bool { visibleDelegations.contains { $0.taskID.map { stopErrors[$0] != nil } ?? false } }
    static let maxFinishedDelegations = 8

    /// A call holds, or is acquiring, the microphone and a connection.
    var busy: Bool { phase.isLive || starting }
    /// A call is on screen: in progress, or finished and still showing its result.
    private(set) var shown = false

    /// A finished call's last words stay up this long, then the call UI and Live Activity leave together.
    static let endedDwell: TimeInterval = 1.5
    static let failedDwell: TimeInterval = 4

    @ObservationIgnored private let store: CommaStore
    @ObservationIgnored private let credentials: CoreVoiceCredentials
    @ObservationIgnored private let preferences: UserDefaults
    @ObservationIgnored private var call: (id: Int, session: VoiceSession, audio: CallAudio)?
    @ObservationIgnored private var callID = 0
    @ObservationIgnored private var starting = false
    @ObservationIgnored private var activity: Activity<CallActivityAttributes>?
    @ObservationIgnored private var hide: Task<Void, Never>?
    @ObservationIgnored private var availabilityKey: String?
    /// Observed: what the call shows of its account follows it, from one call to the next.
    private var callScope: CallScope? { didSet { credentialScope.scope = callScope } }
    /// The call's account and Workspace for its voice key, so a key is never made for another one while it connects.
    @ObservationIgnored private let credentialScope: CallScopeBox
    /// Asks for the microphone; tests inject the answer.
    @ObservationIgnored var microphoneGranted: @MainActor () async -> Bool = { await CallController.microphonePermission() }
    @ObservationIgnored private var stopSummaryTasks: [UUID: Task<TaskSummary?, Never>] = [:]
    @ObservationIgnored private var devicesTask: Task<Void, Never>?
    @ObservationIgnored private var stationsTask: Task<Void, Never>?
    @ObservationIgnored private var stationVias: [String: String] = [:]
    @ObservationIgnored private var appInBackground = false
    @ObservationIgnored private var screenLingerTask: Task<Void, Never>?
    /// Quick Control Computer was asked for and opens the screen once a computer is known.
    private(set) var pendingQuickControl = false
    /// The call's list of computers has arrived at least once.
    @ObservationIgnored private var computersKnown = false
    @ObservationIgnored private var quickControlStart: (scope: String, token: UUID, task: Task<QuickControlStart, Never>)?
    /// Removed when the call goes; `deinit` is not on the main actor.
    @ObservationIgnored nonisolated(unsafe) private var defaultsObserver: NSObjectProtocol?
    /// The `call.mode` last given to this call's session; nil until the call asks for anything but voice.
    @ObservationIgnored private var sentMode: ModeRequest?
    @ObservationIgnored private var quickCommandTimer: Task<Void, Never>?
    private struct ModeRequest: Equatable { let mode: VoiceCallMode; let deviceID: String? }

    init(store: CommaStore, preferences: UserDefaults = .standard) {
        self.store = store
        self.preferences = preferences
        quickControlEnabled = preferences.bool(forKey: DebugFeatureFlags.quickControlComputerKey)
        let bound = CallScopeBox()
        credentialScope = bound
        credentials = CoreVoiceCredentials(core: store.core,
                                           store: KeychainVoiceKeyStore(account: store.configuration.baseURL.absoluteString)) { [weak store] in
            await MainActor.run {
                guard let store, let session = store.session, let workspace = store.workspace else { return nil }
                if let scope = bound.scope, scope.accountID != session.user.id || scope.workspaceID != workspace.id { return nil }
                return VoiceAccess(accountID: session.user.id, sessionID: session.id, workspaceID: workspace.id)
            }
        }
        EndCallIntent.hangUp = { [weak self] in self?.hangUp() }
        ToggleCallMuteIntent.toggleMute = { [weak self] in
            guard let self, self.busy, !self.endingRequested else { return }
            await self.setMuted(!self.muted)
        }
        // Any writer of the setting (Settings › Debug, a test) reaches the call.
        defaultsObserver = NotificationCenter.default.addObserver(forName: UserDefaults.didChangeNotification, object: preferences,
                                                                  queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.refreshQuickControlSetting() }
        }
        // A Live Activity outlives a process that was killed mid-call; no call survives that.
        for leftover in Activity<CallActivityAttributes>.activities {
            Task { await leftover.end(nil, dismissalPolicy: .immediate) }
        }
        followScope()
    }

    /// Another account signing in leaves the computer at once: the screen closes, page or bubble, a closing one's
    /// stream stops too, and the call goes back to voice.
    private func followScope() {
        withObservationTracking { _ = scopeIsCurrent } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if !self.scopeIsCurrent {
                    self.pendingQuickControl = false
                    self.clearQuickCommand()
                    self.cuaScreenActive = false
                    self.stopScreenModel()
                } else if self.cuaScreenActive {
                    self.syncCUAScreenLifecycle()
                }
                self.followScope()
            }
        }
    }

    deinit {
        if let defaultsObserver { NotificationCenter.default.removeObserver(defaultsObserver) }
    }

    #if DEBUG
    /// A connected call for the offline UI fixture; no microphone, network or Live Activity.
    func previewFloatingCall() {
        phase = .connected
        connectedAt = Date().addingTimeInterval(-6)
        shown = true
        expanded = false
    }

    func previewActiveWorkCall(workState: VoiceActivityState? = nil, delegations: [VoiceDelegation] = [],
                               expanded: Bool = true, stopErrors: [String: String] = [:], scope: CallScope? = nil,
                               session: VoiceSession? = nil) {
        callID += 1; phase = .connected; connectedAt = Date().addingTimeInterval(-6); shown = true; self.expanded = expanded
        routerCall = true
        call = session.map { (id: callID, session: $0, audio: CallAudio()) }
        self.workState = workState; self.delegations = delegations; stopTokens = [:]; self.stopErrors = stopErrors
        stoppedTaskIDs = []; stoppedDelegationIDs = []; dismissedDelegationIDs = []
        previewScreenActive = false; previewScreenControl = false; cuaScreenActive = false; lostComputer = nil; stopScreenModel()
        workCardEdge = nil; showsWorkCard = false; keptDelegation = nil
        settleWorkCard()
        callScope = scope ?? store.workspace.flatMap { ws in store.session.map { CallScope(accountID: $0.user.id, workspaceID: ws.id, groupID: ws.groupID) } }
    }

    func previewSplitScreenCall(computers: [CallComputer], active: Bool, via: String? = "direct",
                                workState: VoiceActivityState? = nil, delegations: [VoiceDelegation] = [],
                                control: Bool = false, scope: CallScope? = nil, routerCall: Bool? = true) {
        previewActiveWorkCall(workState: workState, delegations: delegations, expanded: true, scope: scope)
        self.routerCall = routerCall
        availableComputers = computers
        selectedComputerID = computers.first?.id
        stationVias = Dictionary(computers.compactMap { c in c.stationID.flatMap { id in via.map { (id, $0) } } }) { a, _ in a }
        screenVia = via
        cuaScreenActive = active
        previewScreenActive = active
        previewScreenControl = control
    }
    #endif

    // MARK: Commands

    /// From a visible screen: asks for the microphone if needed. A tap during a call opens it instead.
    func start() async {
        guard !busy else { expanded = true; return }
        guard let session = store.session, let workspace = store.workspace else { return }
        starting = true
        defer { starting = false }
        hide?.cancel()
        reset()
        callScope = CallScope(accountID: session.user.id, workspaceID: workspace.id, groupID: workspace.groupID)
        expanded = true
        shown = true
        phase = .preparing
        let granted = await microphoneGranted()
        // Only this preparation is ours to settle; anything that replaced it meanwhile stays as it is.
        guard phase == .preparing, call == nil else { return }
        // Asked for by a request since cancelled, or for an account or Workspace no longer shown: not placed, and the
        // page it opened goes.
        guard !Task.isCancelled, store.session?.id == session.id, store.session?.user.id == session.user.id,
              store.workspace?.id == workspace.id else {
            phase = .idle; shown = false; expanded = false
            clearWorkState()
            return
        }
        guard granted else {
            finish(id: callID, result: .interrupted, notice: .microphone)
            return
        }
        callID += 1
        let id = callID
        let audio = CallAudio()
        let voice: VoiceSession
        do {
            voice = try VoiceSession(credentials: credentials.source(), sink: audio,
                                     version: Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0")
            try audio.start()
        } catch {
            Self.log.error("Call could not start audio: code=\((error as NSError).code, privacy: .public)")
            audio.stop()
            finish(id: id, result: .interrupted)
            return
        }
        voice.onDiagnostic = { cause in Self.log.info("Voice session: \(cause, privacy: .public)") }
        voice.onState = { [weak self] state in Task { @MainActor in self?.apply(state, id: id) } }
        voice.onCallState = { [weak self] state in Task { @MainActor in if self?.call?.id == id { self?.workState = state; self?.settleWorkCard() } } }
        voice.onDelegation = { [weak self] delegation in Task { @MainActor in if self?.call?.id == id { self?.applyDelegation(delegation) } } }
        voice.onResumed = { [weak self] in Task { @MainActor in if self?.call?.id == id { self?.handleResumed() } } }
        audio.onFrame = { [weak voice] frame in voice?.offerAudio(frame) }
        audio.onSpeaking = { [weak self] value in Task { @MainActor in if self?.call?.id == id { self?.speaking = value } } }
        audio.onLevel = { [weak self] value in
            Task { @MainActor in
                // Small changes are not worth a redraw.
                guard let self, self.call?.id == id, abs(value - self.agentLevel) > 0.02 || (value == 0) != (self.agentLevel == 0) else { return }
                self.agentLevel = value
            }
        }
        audio.onOutput = { [weak self] value in Task { @MainActor in self?.routeChanged(value, id: id) } }
        audio.onFailure = { [weak self] cause in
            Self.log.info("Call audio: \(cause, privacy: .public)")
            Task { @MainActor in self?.interrupt(id: id) }
        }
        call = (id, voice, audio)
        #if DEBUG
        // Playback receipts against what was played, every two seconds, while the call lasts.
        Task { [weak self, weak voice, weak audio] in
            while let voice, let audio, self?.call?.id == id {
                let stats = await Task.detached { voice.snapshot().stats }.value
                Self.log.info("Call progress: \(audio.progress, privacy: .public) sent=\(stats.sentFrames, privacy: .public) stalled=\(stats.stalledFrames, privacy: .public) mic_dropped=\(stats.droppedMicrophoneFrames, privacy: .public) marks_in=\(stats.receivedMarks, privacy: .public) marks_ack=\(stats.acknowledgedMarks, privacy: .public)")
                try? await Task.sleep(nanoseconds: 2_000_000_000)
            }
        }
        #endif
        routeChanged(audio.output, id: id)
        startMeshPrewarm(workspaceID: workspace.id, generation: id)
        startActivity(accountID: session.user.id, workspaceID: workspace.id)
        voice.onCallMode = { mode, _ in Self.log.info("Call mode: \(mode.rawValue, privacy: .public)") }
        voice.start()
    }

    /// Quick Control Computer: a call in `cua` mode with the computer's screen open, from the Call button's menu or the
    /// app shortcut. During a call of the same account and Workspace it opens that call's screen; it never changes a
    /// call of another one, nor one that is ending.
    enum QuickControlStart: Equatable { case started, disabled, signedOut, unavailable, noComputer }

    @discardableResult
    func startQuickControl() async -> QuickControlStart {
        guard let accountID = store.session?.user.id, let workspaceID = store.workspace?.id else { return .signedOut }
        // A second request for the same account and Workspace while one is under way (a double tap, the shortcut) gets
        // its answer; one for another replaces it.
        let scope = accountID + "\n" + workspaceID
        if let running = quickControlStart, running.scope == scope { return await running.task.value }
        cancelQuickControlStart()
        let token = UUID()
        let task = Task { await self.runQuickControlStart(accountID: accountID, workspaceID: workspaceID, token: token) }
        quickControlStart = (scope, token, task)
        let result = await task.value
        if quickControlStart?.token == token { quickControlStart = nil }
        return result
    }

    private func cancelQuickControlStart() {
        quickControlStart?.task.cancel()
        quickControlStart = nil
    }

    private func runQuickControlStart(accountID: String, workspaceID: String, token: UUID) async -> QuickControlStart {
        /// This request is still the one in force, for the account and Workspace shown now.
        func current() -> Bool {
            !Task.isCancelled && quickControlStart?.token == token
                && store.session?.user.id == accountID && store.workspace?.id == workspaceID
        }
        guard quickControlEnabled else { return .disabled }
        if !busy {
            // Read for this account and Workspace, not taken from another's answer.
            await refreshAvailability()
            guard quickControlEnabled else { return .disabled }
            guard current(), available, !busy else { return .unavailable }
            await start()
        }
        // The one gate where both ways meet: nothing below runs for a request that was replaced, cancelled or outlived its
        // account or Workspace, nor on a call that is ending or is another Workspace's.
        guard quickControlEnabled else { return .disabled }
        guard current(), busy, !endingRequested, phase != .ending, callScopeIsCurrent else { return .unavailable }
        expanded = true
        if activeComputer != nil { activateCUAScreen(); return cuaScreenActive ? .started : .unavailable }
        // Online computers come with the call's first list of devices; none in it ends the wait.
        guard !computersKnown else { return .noComputer }
        pendingQuickControl = true
        return .started
    }

    /// The call's first list of devices arrived: Quick Control Computer opens the screen of its first computer, or stops
    /// waiting when there is none.
    private func settlePendingQuickControl() {
        guard pendingQuickControl else { return }
        pendingQuickControl = false
        if activeComputer != nil, callScopeIsCurrent { activateCUAScreen() }
    }

    /// The account and Workspace shown now are the call's own: what the call does for the computer may go on.
    var callScopeIsCurrent: Bool {
        callScope.map { store.session?.user.id == $0.accountID && store.workspace?.id == $0.workspaceID } ?? false
    }

    /// Reads the setting again; turned off, the screen closes, typed requests go and the call goes back to voice.
    func refreshQuickControlSetting() {
        let enabled = preferences.bool(forKey: DebugFeatureFlags.quickControlComputerKey)
        guard enabled != quickControlEnabled else { return }
        quickControlEnabled = enabled
        guard !enabled else { return }
        cancelQuickControlStart()
        pendingQuickControl = false
        clearQuickCommand()
        deactivateCUAScreen()
    }

    /// Asks the session for the mode the screen calls for, once per change: `cua` only with the screen open on a named
    /// computer. A call starts in voice, so nothing is sent until something else is asked for.
    private func syncCallMode() {
        let device = cuaScreenActive ? selectedComputerID ?? lostComputer?.id : nil
        let request = device.map { ModeRequest(mode: .cua, deviceID: $0) } ?? ModeRequest(mode: .voice, deviceID: nil)
        requestedMode = request.mode
        guard let call, !endingRequested, request != (sentMode ?? ModeRequest(mode: .voice, deviceID: nil)) else { return }
        sentMode = request
        call.session.setMode(request.mode, deviceID: request.deviceID)
    }

    var canSendQuickCommand: Bool {
        quickControlEnabled && cuaScreenActive && phase == .connected && !endingRequested
            && callScopeIsCurrent && lostComputer == nil && selectedComputerID != nil && routerCall == true
            && quickCommand?.state != .sending
    }

    /// Whether `text` can go to the open computer as a typed request: not empty, and a frame the server takes with this
    /// computer's id and a request id as long as a real one.
    func fitsQuickCommand(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty, let device = selectedComputerID else { return false }
        return (try? VoiceProtocol.command(words, deviceID: device, clientRequestID: Self.requestIDShape)) != nil
    }

    /// As long as `qcc-` and a UUID.
    private static let requestIDShape = "qcc-" + String(repeating: "0", count: 36)

    /// Typed words for the open computer (`call.command`), sent at once on a connected call. False when they cannot go
    /// now, so the words stay where they are.
    @discardableResult
    func sendQuickCommand(_ text: String) -> Bool {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        let id = "qcc-" + UUID().uuidString.lowercased(), generation = callID
        guard canSendQuickCommand, let device = selectedComputerID,
              (try? VoiceProtocol.command(words, deviceID: device, clientRequestID: id)) != nil else { return false }
        quickCommand = QuickCommand(id: id, text: words, deviceID: device, state: .sending)
        quickCommandTimer?.cancel()
        let wait = quickCommandTimeout
        quickCommandTimer = Task { [weak self] in
            await wait()
            guard !Task.isCancelled else { return }
            self?.quickCommandFailed(id, generation: generation, .timedOut)
        }
        guard let call else {
            #if DEBUG
            if previewScreenActive { return true }
            #endif
            quickCommandFailed(id, generation: generation, .sendFailed)
            return true
        }
        call.session.command(words, deviceID: device, clientRequestID: id) { [weak self] sent in
            guard !sent else { return }
            Task { @MainActor in self?.quickCommandFailed(id, generation: generation, .sendFailed) }
        }
        return true
    }

    func clearQuickCommand() {
        quickCommandTimer?.cancel(); quickCommandTimer = nil
        quickCommand = nil
    }

    private func quickCommandFailed(_ id: String, generation: Int, _ state: QuickCommand.State) {
        guard callID == generation, quickCommand?.id == id, quickCommand?.state == .sending else { return }
        quickCommandTimer?.cancel(); quickCommandTimer = nil
        quickCommand?.state = state
    }

    func hangUp() {
        guard busy else { return }
        endingRequested = true
        // The screen goes with the press, not with the server's goodbye.
        cuaScreenActive = false
        stopScreenModel()
        #if DEBUG
        if call == nil, previewAwaitsGoodbye { updateActivity(); return }
        #endif
        if let call { call.session.hangUp() } else { finish(id: callID, result: .ended) }
        updateActivity()
    }

    func setMuted(_ value: Bool) async {
        guard let call else { return }
        muted = value
        call.session.setMuted(value)
        if let activity { await activity.update(activityContent) }
    }

    func setSpeaker(_ on: Bool) {
        guard let call else { return }
        if !call.audio.setSpeaker(on) { notice = .output }
    }

    /// Subscribes to online screen-capable computers and prewarms direct Mesh links as soon as a call starts.
    func startMeshPrewarm(workspaceID: String, generation: Int) {
        devicesTask?.cancel(); stationsTask?.cancel()
        let core = store.core
        devicesTask = Task { [weak self] in
            for await update in core.subscribe(["topic": "devices", "prefer": workspaceID], read: { CoreJSON(value: $0) }) {
                guard let self, self.callID == generation else { return }
                guard case .value(let json) = update else { self.pendingQuickControl = false; continue }
                guard let dict = json.value as? NSDictionary, dict.string("workspace").map({ $0 == workspaceID }) ?? true else { continue }
                let found = dict.objects("devices").compactMap(CommaDeviceRow.init).filter(\.showsScreen).map {
                    CallComputer(id: $0.id, name: $0.name, stationID: $0.stationId, online: $0.online, showsScreen: $0.showsScreen)
                }
                // A list still loading, or not yet this Workspace's, says nothing about which computers are online.
                let settled = !dict.bool("loading") && (dict.string("workspace") == workspaceID || dict.bool("failed"))
                self.applyComputers(found, settled: settled)
            }
            // The list ended: nothing more will open the screen on its own.
            if let self, self.callID == generation { self.pendingQuickControl = false }
        }
        stationsTask = Task { [weak self] in
            for await update in core.subscribe(["topic": "stations", "workspace": workspaceID], read: { value -> [String: String] in
                var vias: [String: String] = [:]
                for row in (value as? NSDictionary)?.objects("ownComputers") ?? [] {
                    if let id = row.string("id"), let via = row.object("link")?.string("via") { vias[id] = via }
                }
                return vias
            }) {
                guard let self, self.callID == generation, case .value(let vias) = update else { continue }
                self.stationVias = vias
                self.refreshScreenVia()
            }
        }
    }

    /// A new list of online computers. A computer whose screen is open and that goes offline stops its screen and stays
    /// chosen as lost until it comes back or the user picks another; a closed screen just follows the list.
    private func applyComputers(_ found: [CallComputer], settled: Bool = true) {
        let previous = availableComputers
        availableComputers = found
        if let lost = lostComputer, found.contains(where: { $0.id == lost.id }) {
            lostComputer = nil
            selectedComputerID = lost.id
        } else if let selected = selectedComputerID, !found.contains(where: { $0.id == selected }) {
            if cuaScreenActive {
                stopScreenModel()
                lostComputer = previous.first { $0.id == selected }
                    ?? CallComputer(id: selected, name: "", stationID: nil, online: false, showsScreen: true)
                selectedComputerID = nil
            } else {
                selectedComputerID = found.first?.id
            }
        } else if selectedComputerID == nil, lostComputer == nil {
            selectedComputerID = found.first?.id
        }
        refreshScreenVia()
        if cuaScreenActive { syncCUAScreenLifecycle() }
        if settled {
            computersKnown = true
            settlePendingQuickControl()
        }
    }

    func activateCUAScreen(deviceID: String? = nil) {
        guard quickControlEnabled, scopeIsCurrent, !endingRequested, phase != .ending else { return }
        // The stage carries the work while it is open; the page comes back with its card in place.
        workCardEdge = nil; workCardStrip = nil
        let target = deviceID.flatMap { id in availableComputers.first { $0.id == id } } ?? activeComputer
        guard let target, resolvedScope != nil else { return }
        lostComputer = nil
        if selectedComputerID != target.id { stopScreenModel(); selectedComputerID = target.id }
        refreshScreenVia()
        cuaScreenActive = true
        syncCUAScreenLifecycle()
    }

    func toggleCUAScreen() { if cuaScreenActive { deactivateCUAScreen() } else { activateCUAScreen() } }

    /// The stage folds back into the Computer button; its stream stops once the fold has hidden it, unless the
    /// screen opens again first. Minimized, nothing folds, so it stops at once, as backgrounding and ending the call do.
    func deactivateCUAScreen() {
        guard cuaScreenActive else { return }
        clearQuickCommand()
        cuaScreenActive = false
        if lostComputer != nil { lostComputer = nil; selectedComputerID = availableComputers.first?.id; refreshScreenVia() }
        guard screenModel != nil else { return }
        guard expanded else { stopScreenModel(); return }
        let linger = screenLinger
        screenLingerTask?.cancel()
        screenLingerTask = Task { [weak self] in
            await linger()
            guard !Task.isCancelled, let self, !self.cuaScreenActive else { return }
            self.stopScreenModel()
        }
    }

    func selectCUAComputer(_ deviceID: String) {
        guard availableComputers.contains(where: { $0.id == deviceID }), selectedComputerID != deviceID else { return }
        lostComputer = nil
        selectedComputerID = deviceID
        refreshScreenVia()
        stopScreenModel()
        if cuaScreenActive { syncCUAScreenLifecycle() }
    }

    func toggleCUAControl() {
        guard !endingRequested, phase != .ending else { return }
        if let screenModel { screenModel.setControl(!screenModel.control); return }
        #if DEBUG
        if previewScreenActive { previewScreenControl.toggle() }
        #endif
    }

    func retryCUAScreen() {
        guard cuaScreenActive else { return }
        stopScreenModel()
        syncCUAScreenLifecycle()
    }

    func setAppActive(_ active: Bool) {
        let next = !active
        guard next != appInBackground else { return }
        appInBackground = next
        syncCUAScreenLifecycle()
    }

    private func refreshScreenVia() {
        screenVia = activeComputer?.stationID.flatMap { stationVias[$0] }
    }

    /// The open screen streams while the app is active and the call's account is signed in, on the page or in the bubble.
    private func syncCUAScreenLifecycle() {
        guard cuaScreenActive, quickControlEnabled, scopeIsCurrent, !appInBackground, phase.isLive, phase != .ending, !endingRequested else {
            stopScreenModel(); return
        }
        #if DEBUG
        if previewScreenActive { return }
        #endif
        screenLingerTask?.cancel(); screenLingerTask = nil
        guard let scope = resolvedScope, let computer = activeComputer else { return }
        if let screenModel {
            if screenModel.device == computer.id { return }
            stopScreenModel()
        }
        let model = PhoneMeshScreenModel(core: store.core, workspace: scope.workspaceID, device: computer.id,
                                         target: "display", instance: nil, control: false)
        screenModel = model
        model.start()
    }

    private func stopScreenModel() {
        screenLingerTask?.cancel(); screenLingerTask = nil
        screenModel?.stop()
        screenModel = nil
    }

    func dismissWorkCard() {
        if let id = activeDelegation?.id { dismissDelegation(id) }
    }

    /// Hides a finished delegation; a running one stays.
    func dismissDelegation(_ id: String) {
        guard let d = delegations.first(where: { $0.id == id }), !d.status.isActive else { return }
        dismissedDelegationIDs.insert(d.id)
        if let taskID = d.taskID { stopErrors.removeValue(forKey: taskID) }
        settleWorkCard()
    }

    /// Tucks the full page's work card against `edge`, out of the way of the call, while there is work to show.
    func tuckWorkCard(to edge: CallEdge) {
        guard showsWorkCard, !cuaScreenActive else { return }
        workCardEdge = edge
    }

    func untuckWorkCard() { workCardEdge = nil; workCardStrip = nil }

    /// The first work to show brings the card, which then stays where the user put it.
    private func settleWorkCard() { if hasVisibleWork { showsWorkCard = true } }

    func openChat() async {
        let generation = callID
        guard await ensureCallWorkspace(), callID == generation else { return }
        expanded = false; store.miniAppPresentation = nil; store.revealRouter(); await store.openRouter()
    }

    /// A delegated Task's conversation in the call's Workspace, open over the call without leaving it; the app's own
    /// pane when it shows the same Task. Give it back with `returnTaskPane`.
    func taskPane(_ taskID: String) -> ConversationPane? {
        guard let scope = resolvedScope, scopeIsCurrent else { return nil }
        let own = store.workspaces.first { $0.id == scope.workspaceID } ?? store.workspace.flatMap { $0.id == scope.workspaceID ? $0 : nil }
        let group = store.taskSummary(id: taskID).flatMap { $0.groupID.isEmpty ? nil : $0.groupID } ?? scope.groupID
        let workspace = Workspace(id: scope.workspaceID, groupID: group, name: own?.name ?? "", status: own?.status)
        return store.borrowCallTask(id: taskID, workspace: workspace)
    }

    func returnTaskPane(_ pane: ConversationPane) { store.returnCallTask(pane) }

    /// The account signed in is the call's: what the call shows of its Workspace may stay on screen.
    var scopeIsCurrent: Bool { resolvedScope.map { store.session?.user.id == $0.accountID } ?? false }
    /// The tasks list may open: there is delegated work, of the account signed in now.
    var canShowTasks: Bool { scopeIsCurrent && !visibleDelegations.isEmpty }

    /// The store the call's own views read from.
    var commaStore: CommaStore { store }

    func openDelegationTask(_ taskID: String) async {
        let generation = callID
        guard await ensureCallWorkspace(), callID == generation else { return }
        expanded = false; store.miniAppPresentation = nil; await store.openTask(id: taskID)
    }

    /// Stops a running delegated Task (`tasks.setStatus(cancelled)` for Salix tasks, `tasks.cancel` for station tasks).
    func stopDelegationTask(_ taskID: String) async {
        guard stopTokens[taskID] == nil, let scope = resolvedScope, store.session?.user.id == scope.accountID else { return }
        let generation = callID, token = UUID()
        // Captured now: a reconnect clears `delegations` before the answer comes, and the stop must still stick.
        let targets = delegations.filter { $0.taskID == taskID }
        let delegationIDs = targets.map(\.id)
        let commands = targets.filter { $0.status.isActive && $0.clientRequestID != nil }
        stopTokens[taskID] = (token, Set(commands.map(\.id)))
        stopErrors.removeValue(forKey: taskID)
        defer { if isCurrentStop(taskID, generation: generation, token: token) { stopTokens.removeValue(forKey: taskID) } }
        guard let summary = await fetchTaskSummary(id: taskID, scope: scope, generation: generation, token: token, skipCache: false) else {
            if isCurrentStop(taskID, generation: generation, token: token) { stopErrors[taskID] = String(localized: "Couldn’t stop this task.") }
            return
        }
        guard isCurrentStop(taskID, generation: generation, token: token) else { return }
        if Self.isTerminalTaskStatus(summary) { applyTerminalTaskStatus(summary, taskID: taskID, delegationIDs: delegationIDs); return }
        if summary.host != nil {
            do {
                _ = try await store.core.call("tasks.cancel", ["group": summary.groupID, "conversation": taskID])
                if isCurrentStop(taskID, generation: generation, token: token) { markDelegationStopped(taskID, delegationIDs: delegationIDs) }
            } catch { if isCurrentStop(taskID, generation: generation, token: token) { stopErrors[taskID] = error.localizedDescription } }
            return
        }
        await cancelSalixTask(summary, taskID: taskID, delegationIDs: delegationIDs, scope: scope,
                              generation: generation, token: token, retryOnConflict: true)
    }

    private func cancelSalixTask(_ summary: TaskSummary, taskID: String, delegationIDs: [String], scope: CallScope,
                                 generation: Int, token: UUID, retryOnConflict: Bool) async {
        guard summary.canSetStatus, let version = summary.archiveVersion else {
            stopErrors[taskID] = String(localized: "Couldn’t stop this task."); return
        }
        do {
            let answer = try await store.core.call("tasks.setStatus", [
                "group": summary.groupID, "conversation": taskID, "status": "cancelled", "version": version
            ])
            guard isCurrentStop(taskID, generation: generation, token: token) else { return }
            if (answer.value as? NSNumber)?.boolValue == true { markDelegationStopped(taskID, delegationIDs: delegationIDs) }
            else { stopErrors[taskID] = String(localized: "Stopping is already in progress. Try again.") }
        } catch {
            guard isCurrentStop(taskID, generation: generation, token: token) else { return }
            if retryOnConflict, let e = error as? CoreError, e.status == 409 || e.code == "conflict" {
                _ = try? await store.core.call("tasks.refresh", ["workspace": scope.workspaceID])
                guard isCurrentStop(taskID, generation: generation, token: token) else { return }
                if let fresh = await fetchTaskSummary(id: taskID, scope: scope, generation: generation, token: token,
                                                      skipCache: true, afterVersion: version),
                   isCurrentStop(taskID, generation: generation, token: token) {
                    if Self.isTerminalTaskStatus(fresh) { applyTerminalTaskStatus(fresh, taskID: taskID, delegationIDs: delegationIDs) }
                    else { await cancelSalixTask(fresh, taskID: taskID, delegationIDs: delegationIDs, scope: scope,
                                                 generation: generation, token: token, retryOnConflict: false) }
                    return
                }
            }
            if isCurrentStop(taskID, generation: generation, token: token) { stopErrors[taskID] = error.localizedDescription }
        }
    }

    private func fetchTaskSummary(id taskID: String, scope: CallScope, generation: Int, token: UUID,
                                  skipCache: Bool, afterVersion: Int? = nil) async -> TaskSummary? {
        if !skipCache, let cached = store.taskSummary(id: taskID),
           cached.groupID == scope.groupID || cached.workspaceID == scope.workspaceID,
           cached.archiveVersion != nil || cached.host != nil { return cached }
        let subTask = Task<TaskSummary?, Never> { [weak self] in
            guard let self else { return nil }
            let updates = self.store.core.subscribe(["topic": "taskSummaries", "group": scope.groupID, "ids": taskID]) { value -> (TaskSummary?, Bool) in
                let dict = value as? NSDictionary
                return (dict?.objects("summaries").compactMap(TaskSummary.init(summary:)).first { $0.id == taskID }, dict?.bool("pending") ?? false)
            }
            for await update in updates {
                if Task.isCancelled || !self.isCurrentStop(taskID, generation: generation, token: token) { return nil }
                switch update {
                case .failed: return nil
                case .value(let (summary, pending)):
                    if let summary {
                        if let afterVersion, summary.archiveVersion == afterVersion, !Self.isTerminalTaskStatus(summary) { continue }
                        return summary
                    }
                    if !pending { return nil }
                }
            }
            return nil
        }
        let timeoutTask = Task { [wait = waitForSummaryTimeout] in
            await wait()
            subTask.cancel()
        }
        stopSummaryTasks[token] = subTask
        defer { timeoutTask.cancel(); stopSummaryTasks.removeValue(forKey: token); subTask.cancel() }
        return await subTask.value
    }

    private var resolvedScope: CallScope? {
        callScope ?? store.workspace.flatMap { ws in store.session.map { CallScope(accountID: $0.user.id, workspaceID: ws.id, groupID: ws.groupID) } }
    }

    private func ensureCallWorkspace() async -> Bool {
        guard let scope = resolvedScope else { return true }
        guard store.session?.user.id == scope.accountID else { return false }
        if store.workspace?.id != scope.workspaceID {
            let target = store.workspaces.first { $0.id == scope.workspaceID } ?? Workspace(id: scope.workspaceID, groupID: scope.groupID, name: "")
            await store.chooseWorkspace(target)
        }
        return store.session?.user.id == scope.accountID && store.workspace?.id == scope.workspaceID
    }

    private func isCurrentStop(_ taskID: String, generation: Int, token: UUID) -> Bool { callID == generation && stopTokens[taskID]?.token == token }
    private static func isTerminalTaskStatus(_ summary: TaskSummary) -> Bool {
        summary.isArchived || ["completed", "cancelled", "failed", "archived"].contains(summary.status)
    }

    private func applyTerminalTaskStatus(_ summary: TaskSummary, taskID: String, delegationIDs: [String]) {
        if summary.status == "completed" || summary.status == "failed" {
            let next: VoiceDelegationStatus = summary.status == "failed" ? .failed : .done
            stopErrors.removeValue(forKey: taskID)
            for i in delegations.indices where delegations[i].taskID == taskID && delegations[i].status.isActive {
                delegations[i].status = next
            }
            if let kept = keptDelegation, kept.taskID == taskID, kept.status.isActive { keptDelegation?.status = next }
            if !delegations.contains(where: \.status.isActive), workState == .working { workState = .listening }
        } else {
            markDelegationStopped(taskID, delegationIDs: delegationIDs, confirmed: false)
        }
    }

    private func markDelegationStopped(_ taskID: String, delegationIDs: [String], confirmed: Bool = true) {
        if confirmed, let call, call.id == callID, let stop = stopTokens[taskID] {
            for id in stop.commands {
                call.session.taskCancelled(delegationID: id, taskID: taskID)
            }
        }
        stoppedTaskIDs.insert(taskID); stopErrors.removeValue(forKey: taskID)
        stoppedDelegationIDs.formUnion(delegationIDs)
        for index in delegations.indices where delegations[index].taskID == taskID {
            stoppedDelegationIDs.insert(delegations[index].id)
            if delegations[index].status.isActive {
                delegations[index].status = .done; delegations[index].summary = String(localized: "Stopped")
            }
        }
        // A reconnect may have cleared the list while the stop was in flight; the card's kept task stops too.
        if let kept = keptDelegation, kept.taskID == taskID || delegationIDs.contains(kept.id), kept.status.isActive {
            keptDelegation?.status = .done; keptDelegation?.summary = String(localized: "Stopped")
        }
        if !delegations.contains(where: \.status.isActive), workState == .working { workState = .listening }
    }

    static func mergeDelegation(_ next: VoiceDelegation, into list: [VoiceDelegation]) -> [VoiceDelegation] {
        var updated = list
        if let index = updated.firstIndex(where: { $0.id == next.id }) {
            let current = updated[index]
            let merged = VoiceDelegation(id: next.id, status: next.status, summary: next.summary ?? current.summary,
                                         taskID: next.taskID ?? current.taskID, taskTitle: next.taskTitle ?? current.taskTitle,
                                         clientRequestID: next.clientRequestID ?? current.clientRequestID)
            guard merged != current else { return list }
            updated[index] = merged
        } else { updated.append(next) }
        var finished = updated.filter { !$0.status.isActive }.count
        guard finished > maxFinishedDelegations else { return updated }
        return updated.filter { if $0.status.isActive { return true }; defer { finished -= 1 }; return finished <= maxFinishedDelegations }
    }

    func applyDelegation(_ delegation: VoiceDelegation) {
        // Salix took the typed request: its work shows from here on.
        if let id = delegation.clientRequestID, quickCommand?.id == id { clearQuickCommand() }
        if delegation.status.isActive && stoppedDelegationIDs.contains(delegation.id) { return }
        delegations = Self.mergeDelegation(delegation, into: delegations)
        if delegation.status.isActive {
            dismissedDelegationIDs.remove(delegation.id)
            if let taskID = delegation.taskID { stoppedTaskIDs.remove(taskID) }
        } else {
            // A terminal update can omit the task ID, even while a stop spans a reconnect.
            for id in stopTokens.keys where stopTokens[id]?.commands.contains(delegation.id) == true {
                stopTokens[id]?.commands.remove(delegation.id)
            }
            if let taskID = delegation.taskID {
                stopErrors.removeValue(forKey: taskID)
                if stopTokens[taskID]?.commands.isEmpty == true { stopTokens.removeValue(forKey: taskID) }
            }
        }
        settleWorkCard()
    }

    func handleResumed() { keptDelegation = lastDelegation; workState = nil; delegations = []; settleWorkCard() }

    /// The finished call's result has been read; the call UI goes now instead of after its dwell.
    func dismiss() {
        guard !busy else { return }
        hide?.cancel()
        shown = false
        expanded = false
    }

    // MARK: Account

    /// Before sign-out, while the session can still delete this device's voice key.
    func signOut() async {
        cancelQuickControlStart()
        endNow()
        await credentials.retire()
        available = false
        availabilityKey = nil
    }

    /// The session ended elsewhere: no call continues, and its key can no longer be deleted from here.
    func sessionEnded() {
        cancelQuickControlStart()
        endNow()
        available = false
        availabilityKey = nil
        Task { await credentials.forget() }
    }

    /// Reads, once per account and Workspace in this process, whether calls are possible. The last answer for
    /// the same account and Workspace shows at once, so the Call button does not appear seconds after launch.
    func refreshAvailability() async {
        guard let session = store.session, let workspace = store.workspace else { available = false; return }
        let key = session.user.id + ":" + workspace.id
        if preferences.string(forKey: Self.availabilityKeyName) == key {
            available = preferences.bool(forKey: Self.availabilityValueName)
        } else {
            available = false
        }
        guard availabilityKey != key else { return }
        let answer = await store.voiceCallsAvailable(workspace: workspace)
        guard store.session?.id == session.id, store.workspace?.id == workspace.id else { return }
        guard let callsAvailable = answer else {
            if availabilityKey != key { available = false }
            return
        }
        availabilityKey = key
        available = callsAvailable
        preferences.set(key, forKey: Self.availabilityKeyName)
        preferences.set(callsAvailable, forKey: Self.availabilityValueName)
    }

    private static let availabilityKeyName = "comma.voice.availability.key"
    private static let availabilityValueName = "comma.voice.availability.ready"

    // MARK: Call state

    private func apply(_ state: VoiceCallState, id: Int) {
        guard call?.id == id else { return }
        Self.log.info("Call phase: \(state.phase.rawValue, privacy: .public) started=\(state.startedByServer, privacy: .public) audio=\(state.receivedAudio, privacy: .public)")
        if state.phase == .connected, connectedAt == nil { connectedAt = Date() }
        if state.phase == .ended || state.phase == .failed {
            finish(id: id, result: state.result ?? .ended)
            return
        }
        routerCall = state.routerCall
        let changed = phase != state.phase
        phase = state.phase
        if changed { updateActivity() }
    }

    private func routeChanged(_ value: CallOutput, id: Int) {
        guard call?.id == id else { return }
        output = value
        externalOutputs = CallAudio.hasExternalRoute
    }

    private func interrupt(id: Int) {
        guard call?.id == id else { return }
        // Give session.end its normal grace period while releasing the microphone immediately.
        finish(id: id, result: .interrupted, hangUp: true)
    }

    /// Releases the microphone and connection first, then shows the result until its dwell ends.
    private func finish(id: Int, result: VoiceCallResult, notice: Notice? = nil, hangUp: Bool = false) {
        guard id == callID, phase != .ended, phase != .failed else { return }
        Self.log.info("Call finished: result=\(result.rawValue, privacy: .public) phase=\(self.phase.rawValue, privacy: .public)")
        if let call, call.id == id {
            if hangUp { call.session.hangUp() } else { call.session.close() }
            call.audio.stop()
            self.call = nil
        }
        phase = result == .ended ? .ended : .failed
        self.result = result
        if let notice { self.notice = notice }
        endedAt = Date()
        speaking = false
        agentLevel = 0
        endingRequested = false
        clearWorkState()
        let dwell = phase == .failed ? Self.failedDwell : Self.endedDwell
        endActivity(dwell: dwell)
        hide?.cancel()
        hide = Task { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(dwell * 1_000_000_000))
            guard !Task.isCancelled, let self, !self.busy else { return }
            self.shown = false
            self.expanded = false
        }
    }

    /// Sign-out or a lost session: no protocol goodbye and no dwell.
    private func endNow() {
        hide?.cancel()
        if let call {
            call.session.close()
            call.audio.stop()
            self.call = nil
        }
        let wasLive = phase.isLive
        if wasLive { phase = .ended; result = .ended }
        callID += 1
        clearWorkState()
        endActivity(dwell: 0)
        shown = false
        expanded = false
    }

    private func reset() {
        phase = .idle; result = nil; muted = false; speaking = false; agentLevel = 0; connectedAt = nil; endedAt = nil
        notice = nil; endingRequested = false
        clearWorkState()
    }

    private func clearWorkState() {
        devicesTask?.cancel(); devicesTask = nil
        stationsTask?.cancel(); stationsTask = nil
        stopScreenModel()
        for task in stopSummaryTasks.values { task.cancel() }
        stopSummaryTasks.removeAll()
        routerCall = nil
        workState = nil; delegations = []; stopTokens = [:]; stopErrors = [:]
        stoppedTaskIDs = []; stoppedDelegationIDs = []; dismissedDelegationIDs = []; callScope = nil
        availableComputers = []; selectedComputerID = nil; lostComputer = nil; cuaScreenActive = false; screenVia = nil; stationVias = [:]
        workCardEdge = nil; workCardStrip = nil
        showsWorkCard = false; keptDelegation = nil
        pendingQuickControl = false; computersKnown = false; sentMode = nil; clearQuickCommand()
        #if DEBUG
        previewScreenActive = false; previewScreenControl = false
        #endif
    }

    private static func microphonePermission() async -> Bool {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: true
        case .undetermined: await AVAudioApplication.requestRecordPermission()
        default: false
        }
    }

    // MARK: Live Activity

    private var activityState: CallActivityAttributes.ContentState {
        let shownPhase: CallActivityAttributes.Phase = switch phase {
        case .connected: endingRequested ? .ending : .connected
        case .ending: .ending
        case .ended: .ended
        case .failed: .failed
        default: endingRequested ? .ending : .calling
        }
        return .init(phase: shownPhase, connectedAt: connectedAt, endedAt: endedAt, muted: muted)
    }

    /// Above the Task activity, which keeps the default score: the Dynamic Island and the top of the Lock Screen
    /// show the most relevant activity, and a live call matters more than the Task list.
    private static let activityRelevance = 100.0
    nonisolated private static let log = Logger(subsystem: "surf.comma.ios", category: "voice-call")

    private var activityContent: ActivityContent<CallActivityAttributes.ContentState> {
        ActivityContent(state: activityState, staleDate: nil, relevanceScore: Self.activityRelevance)
    }

    private func startActivity(accountID: String, workspaceID: String) {
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            Self.log.info("Live Activities are disabled; the call has none")
            return
        }
        do {
            activity = try Activity.request(attributes: CallActivityAttributes(accountID: accountID, workspaceID: workspaceID),
                                            content: activityContent, pushType: nil)
        } catch {
            Self.log.error("Call Live Activity request failed: \(String(describing: error), privacy: .public)")
        }
    }

    private func updateActivity() {
        guard let activity else { return }
        let content = activityContent
        Task { await activity.update(content) }
    }

    private func endActivity(dwell: TimeInterval) {
        guard let activity else { return }
        self.activity = nil
        let content = activityContent
        let policy: ActivityUIDismissalPolicy = dwell > 0 ? .after(Date().addingTimeInterval(dwell)) : .immediate
        Task { await activity.end(content, dismissalPolicy: policy) }
    }
}

/// The call's scope, readable by its voice key's source.
@MainActor private final class CallScopeBox {
    var scope: CallController.CallScope?
}
