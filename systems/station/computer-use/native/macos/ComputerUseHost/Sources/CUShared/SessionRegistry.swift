import Darwin
import Foundation

/// Lock-protected user interruption flags readable synchronously from socket
/// queues and mid-batch polling loops without waiting on `@MainActor` drain.
final class UserInterruptState: @unchecked Sendable {
    private let lock = NSLock()
    private var _stoppedByUser = false
    private var _pausedByUser = false
    private var _heldByRemoteUser = false
    private var _pendingRemoteHoldRefresh = false
    private var _takeoverGeneration: UInt64 = 0

    /// Counts every pause and takeover, so work started before one can tell even after control came back.
    var takeoverGeneration: UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return _takeoverGeneration
    }

    var stoppedByUser: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stoppedByUser
    }

    var pausedByUser: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _pausedByUser
    }

    var heldByRemoteUser: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _heldByRemoteUser
    }

    var isPausedByUser: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _pausedByUser || _heldByRemoteUser
    }

    var isIdleExpirySuspended: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _pausedByUser || _heldByRemoteUser || _pendingRemoteHoldRefresh
    }

    func clearPendingRemoteHoldRefresh() {
        lock.lock()
        _pendingRemoteHoldRefresh = false
        lock.unlock()
    }

    var isInterruptedByUser: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _stoppedByUser || _pausedByUser || _heldByRemoteUser
    }

    /// Runs `body` only while no stop, pause or takeover has come since `generation`, holding the lock that each
    /// of them takes: one lands before `body` (and `body` does not run) or after it, never during it.
    func run(ifUninterruptedSince generation: UInt64, _ body: () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !_stoppedByUser, !_pausedByUser, !_heldByRemoteUser, _takeoverGeneration == generation else {
            return false
        }
        body()
        return true
    }

    func setStopped(_ value: Bool) {
        lock.lock()
        _stoppedByUser = value
        lock.unlock()
    }

    func setPaused(_ value: Bool) {
        lock.lock()
        _pausedByUser = value
        if value { _takeoverGeneration &+= 1 }
        lock.unlock()
    }

    func setRemoteHeld(_ value: Bool) {
        lock.lock()
        let wasHeld = _heldByRemoteUser
        _heldByRemoteUser = value
        if value {
            _pendingRemoteHoldRefresh = false
            _takeoverGeneration &+= 1
        } else if wasHeld {
            _pendingRemoteHoldRefresh = true
        }
        lock.unlock()
    }
}

/// Process-wide (or test-isolated) single-owner mutex coordinating background sessions and `live.control`.
public final class PhysicalScreenOwnerLock: @unchecked Sendable {
    public static let shared = PhysicalScreenOwnerLock()

    private enum Owner: Equatable { case none, liveControl(UUID), session(UUID) }
    private let lock = NSLock()
    private var owner: Owner = .none

    public init() {}

    public func acquireLiveControl(id: UUID = UUID()) -> UUID? { acquire(.liveControl(id)) ? id : nil }
    public func releaseLiveControl(id: UUID) { release(.liveControl(id)) }
    public func isLiveControlActive(id: UUID) -> Bool { lock.withLock { owner == .liveControl(id) } }
    public var hasActiveLiveControl: Bool { lock.withLock { if case .liveControl = owner { return true }; return false } }
    public func acquirePhysicalSession(id: UUID = UUID()) -> UUID? { acquire(.session(id)) ? id : nil }
    public func releasePhysicalSession(id: UUID) { release(.session(id)) }

    private func acquire(_ next: Owner) -> Bool {
        lock.withLock {
            guard owner == .none else { return false }
            owner = next
            return true
        }
    }

    private func release(_ cur: Owner) {
        lock.withLock {
            if owner == cur { owner = .none }
        }
    }
}

/// Single-instance registry holding the active background session runtime with
/// explicit `sessionId` ownership isolation so concurrent tasks cannot stomp
/// on or stop each other's session.
@MainActor
public final class SessionRegistry {
    public static let shared = SessionRegistry(physicalOwnerLock: .shared)

    public typealias Factory = @MainActor () -> ModeRuntime

    private var backgroundFactory: Factory?
    private var backgroundHelp: String?
    private let interruptState = UserInterruptState()
    private let physicalOwnerLock: PhysicalScreenOwnerLock
    private var activePhysicalLeaseToken: UUID?

    public private(set) var active: ModeRuntime?
    public var hasActiveOrActivatingSession: Bool { active != nil || activatingRuntime != nil }
    public private(set) var activeMode: ModeKind?
    public private(set) var activeSessionID: String?
    public private(set) var activeTitle: String?
    /// True after the user ended the session from the island, until the next
    /// `start` or `stop`: the owning agent's next action is told why it failed.
    public var stoppedByUser: Bool {
        get { interruptState.stoppedByUser }
        set { interruptState.setStopped(newValue) }
    }
    /// True after the user paused/took control locally from the macOS Notch or
    /// Virtual Desktop Viewer. Non-destructive: the session stays alive until
    /// the user resumes or stops it.
    public var pausedByUser: Bool {
        get { interruptState.pausedByUser }
        set { interruptState.setPaused(newValue) }
    }
    /// True while a remote user holds desktop Control in Comma's screen panel.
    /// Readable and writable from any thread so socket `user-hold` control
    /// frames can abort in-flight `@MainActor` action batches immediately.
    public nonisolated var heldByRemoteUser: Bool {
        interruptState.heldByRemoteUser
    }
    /// True whenever either local Notch pause or remote Comma Control is active.
    public nonisolated var isPausedByUser: Bool {
        interruptState.isPausedByUser
    }
    /// True whenever the user stopped, paused locally, or took remote Control.
    public nonisolated var isInterruptedByUser: Bool {
        interruptState.isInterruptedByUser
    }
    /// Bumped by every local pause and remote takeover.
    public nonisolated var takeoverGeneration: UInt64 {
        interruptState.takeoverGeneration
    }
    /// Runs `body` (one input event) only if the user has not stopped, paused or taken control since `generation`;
    /// none of them can land while it runs.
    public nonisolated func run(ifUninterruptedSince generation: UInt64, _ body: () -> Void) -> Bool {
        interruptState.run(ifUninterruptedSince: generation, body)
    }
    private var stoppedByUserSessionID: String?

    /// Synchronous activation reservation so concurrent `start` requests cannot
    /// race across `await runtime.activate(...)` and leak a second virtual desktop.
    private var activatingRuntime: ModeRuntime?
    private var activatingSessionID: String?
    private var activatingTitle: String?
    private var cancelActivating = false

    public func isCancelledDuringActivation(_ runtime: ModeRuntime) -> Bool {
        activatingRuntime === runtime && cancelActivating
    }

    /// Fail-open liveness lease: an abandoned session with no activity for
    /// `idleTimeout` seconds auto-releases so Computer Use never deadlocks.
    public var idleTimeout: TimeInterval {
        didSet {
            scheduleIdleTimer()
        }
    }
    private let monotonicNow: () -> TimeInterval
    private var lastActivityAt: TimeInterval?
    private var idleTimer: DispatchSourceTimer?
    private var inFlightDispatches: Int = 0
    private var sessionGeneration: UInt64 = 0
    private static let maxClosedScopedSessionIDs = 256
    private var closedScopedSessionIDSet: Set<String> = []
    private var closedScopedSessionIDOrder: [String] = []
    public nonisolated static let sessionAlreadyEndedMessage =
        "session already ended; start a new session"

    internal var hasActiveIdleTimerForTesting: Bool {
        idleTimer != nil
    }

    private var canExpireForIdle: Bool {
        active != nil && idleTimeout > 0 && inFlightDispatches == 0 && !interruptState.isIdleExpirySuspended
    }

    private static func isFencedDirectScreenSessionID(_ id: String?) -> Bool {
        guard let id, let markerRange = id.range(of: ":direct-screen:") else { return false }
        let suffix = id[markerRange.upperBound...]
        guard let lastColon = suffix.lastIndex(of: ":") else { return false }
        let sessionPart = suffix[..<lastColon]
        let uuidPart = suffix[suffix.index(after: lastColon)...]
        return !sessionPart.isEmpty && UUID(uuidString: String(uuidPart)) != nil
    }

    private func isClosedScopedSessionID(_ id: String?) -> Bool {
        guard let id, Self.isFencedDirectScreenSessionID(id) else { return false }
        return closedScopedSessionIDSet.contains(id)
    }

    private func recordClosedScopedSessionID(_ id: String?) {
        guard let id, Self.isFencedDirectScreenSessionID(id) else { return }
        guard closedScopedSessionIDSet.insert(id).inserted else { return }
        closedScopedSessionIDOrder.append(id)
        if closedScopedSessionIDOrder.count > Self.maxClosedScopedSessionIDs {
            let evicted = closedScopedSessionIDOrder.removeFirst()
            closedScopedSessionIDSet.remove(evicted)
        }
    }

    public static let defaultIdleTimeout: TimeInterval = 15 * 60
    public static let maxTitleLength = 80
    public nonisolated static let stoppedByUserMessage =
        "the user stopped this Computer Use session from the notch; ask the user before starting it again"
    public nonisolated static let pausedByUserMessage =
        "user_took_control: the user paused this Computer Use session to take control; pause and wait for the user to return control, then call get_app_state to refresh before continuing"
    public nonisolated static let remoteHeldMessage =
        "user_took_control: the user took control of the screen in Comma; pause and wait for the user to return control, then call get_app_state to refresh before continuing"

    /// Thread-safe setter invoked directly from the socket queue on `user-hold`.
    public nonisolated func setRemoteUserHold(_ held: Bool) {
        interruptState.setRemoteHeld(held)
    }

    public nonisolated var currentPauseMessage: String {
        heldByRemoteUser ? Self.remoteHeldMessage : Self.pausedByUserMessage
    }

    init(
        now: (() -> Date)? = nil,
        idleTimeout: TimeInterval = SessionRegistry.defaultIdleTimeout,
        physicalOwnerLock: PhysicalScreenOwnerLock = PhysicalScreenOwnerLock()
    ) {
        if let now {
            self.monotonicNow = { now().timeIntervalSinceReferenceDate }
        } else {
            self.monotonicNow = { ProcessInfo.processInfo.systemUptime }
        }
        self.idleTimeout = idleTimeout
        self.physicalOwnerLock = physicalOwnerLock
    }

    // MARK: - Registration

    public nonisolated static func acquireLiveControl(id: UUID = UUID()) -> UUID? { PhysicalScreenOwnerLock.shared.acquireLiveControl(id: id) }
    public nonisolated static func releaseLiveControl(id: UUID) { PhysicalScreenOwnerLock.shared.releaseLiveControl(id: id) }
    public nonisolated static func isLiveControlActive(id: UUID) -> Bool { PhysicalScreenOwnerLock.shared.isLiveControlActive(id: id) }
    public nonisolated static var hasActiveLiveControl: Bool { PhysicalScreenOwnerLock.shared.hasActiveLiveControl }
    public nonisolated static func acquirePhysicalSession(id: UUID = UUID()) -> UUID? { PhysicalScreenOwnerLock.shared.acquirePhysicalSession(id: id) }
    public nonisolated static func releasePhysicalSession(id: UUID) { PhysicalScreenOwnerLock.shared.releasePhysicalSession(id: id) }
    public func ensurePhysicalScreenLeaseForActiveSession(for runtime: ModeRuntime? = nil) -> Bool {
        if let runtime, active !== runtime, activatingRuntime !== runtime { return false }
        if activePhysicalLeaseToken != nil { return true }
        guard let tok = physicalOwnerLock.acquirePhysicalSession() else { return false }; activePhysicalLeaseToken = tok; return true
    }
    private func releasePhysicalLease(token: UUID) { if activePhysicalLeaseToken == token { activePhysicalLeaseToken = nil }; physicalOwnerLock.releasePhysicalSession(id: token) }
    private func releasePhysicalLeaseIfNeeded() { if let tok = activePhysicalLeaseToken { releasePhysicalLease(token: tok) } }

    public func registerBackground(factory: @escaping Factory, help: String? = nil) {
        backgroundFactory = factory
        if let help { backgroundHelp = help }
    }

    public func helpText(for mode: ModeKind = .background) -> String? {
        switch mode {
        case .background: backgroundHelp
        }
    }

    public func permissionsStatusJSON() -> String {
        let report = PermissionStatusProbe.report()
        do {
            let data = try JSONEncoder().encode(report)
            return String(data: data, encoding: .utf8) ?? "{}"
        } catch {
            return "{}"
        }
    }

    public func openPermissionFlow() -> String {
        guard let bridge = DaemonPermissionBridge.shared else {
            return "permission bridge unavailable"
        }
        return bridge.showAuthorizationUI()
    }

    // MARK: - Dispatch

    public func handle(action args: [String], sessionId: String? = nil) async -> DaemonResponse {
        if let first = args.first {
            switch first {
            case "list-applications":
                return .success(WorkspaceIntrospection.listApplicationsText())
            case "list-windows":
                return .success(WorkspaceIntrospection.listWindowsText())
            default:
                break
            }
        }
        expireActiveIfIdle()
        let callerID = Self.normalized(sessionId)
        if isClosedScopedSessionID(callerID) {
            return .failure(Self.sessionAlreadyEndedMessage)
        }
        if let active {
            guard callerID == activeSessionID else {
                return .failure(foreignSessionError(verb: "perform actions on"))
            }
            if isPausedByUser {
                return .failure(currentPauseMessage)
            }
            let generation = sessionGeneration
            lastActivityAt = monotonicNow()
            inFlightDispatches += 1
            cancelIdleTimer()
            defer {
                if sessionGeneration == generation {
                    inFlightDispatches = max(0, inFlightDispatches - 1)
                    if self.active != nil {
                        lastActivityAt = monotonicNow()
                        scheduleIdleTimer()
                    }
                }
            }
            return await active.dispatch(args: args)
        }
        if activatingRuntime != nil {
            if callerID != activatingSessionID {
                return .failure(foreignSessionError(verb: "perform actions on"))
            }
            return .failure("session is still starting; retry once start completes")
        }
        if stoppedByUser, callerID == stoppedByUserSessionID {
            return .failure(Self.stoppedByUserMessage)
        }
        return .failure("no active session; run `start` first")
    }

    public func handle(session control: SessionControl) async -> DaemonResponse {
        switch control.op {
        case .start:
            await startSession(control: control)
        case .stop:
            await stopSession(sessionId: control.sessionId)
        }
    }

    public func recordThinking(_ text: String?, sessionId: String? = nil) {
        expireActiveIfIdle()
        let callerID = Self.normalized(sessionId)
        if isClosedScopedSessionID(callerID) { return }
        guard let active, !isPausedByUser else { return }
        guard callerID == activeSessionID else { return }
        guard let text, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        lastActivityAt = monotonicNow()
        scheduleIdleTimer()
        active.recordThinking(text)
    }

    public func sessionStatusJSON(for callerSessionID: String? = nil) -> String {
        expireActiveIfIdle()
        let callerID = Self.normalized(callerSessionID)
        let isBusy = active != nil || activatingRuntime != nil
        let ownerID = active != nil ? activeSessionID : activatingSessionID
        let ownedByCaller = isBusy ? (callerID == ownerID) : nil
        let visibleTitle = (ownedByCaller == true) ? (activeTitle ?? activatingTitle) : nil
        let payload = SessionStatusPayload(
            daemon: "running",
            mode: activeMode?.rawValue,
            pid: Int(getpid()),
            busy: isBusy,
            title: visibleTitle,
            ownedByCaller: ownedByCaller,
            pausedByUser: isBusy ? pausedByUser : nil,
            heldByRemoteUser: heldByRemoteUser ? true : nil
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        if let data = try? encoder.encode(payload),
           let json = String(data: data, encoding: .utf8)
        {
            return json
        }
        let modeText = activeMode.map { "\"\($0.rawValue)\"" } ?? "null"
        return "{\"daemon\":\"running\",\"mode\":\(modeText),\"pid\":\(getpid())}"
    }

    // MARK: - Lifecycle

    private func startSession(control: SessionControl) async -> DaemonResponse {
        expireActiveIfIdle()
        let callerID = Self.normalized(control.sessionId)
        if isClosedScopedSessionID(callerID) {
            return .failure(Self.sessionAlreadyEndedMessage)
        }
        if let currentMode = activeMode {
            if callerID == activeSessionID {
                return .failure("session already active in mode=\(currentMode.rawValue); call `stop` first")
            }
            if let activeTitle {
                return .failure(
                    "Computer Use is busy with another task (“\(activeTitle)”); wait for it to finish before starting a new session"
                )
            }
            return .failure(
                "Computer Use is busy with another session; wait for it to finish before starting a new session"
            )
        }
        if activatingRuntime != nil {
            if callerID == activatingSessionID {
                return .failure("session is already starting; wait for `start` to finish")
            }
            if let activatingTitle {
                return .failure(
                    "Computer Use is busy with another task (“\(activatingTitle)”); wait for it to finish before starting a new session"
                )
            }
            return .failure(
                "Computer Use is busy with another session; wait for it to finish before starting a new session"
            )
        }
        let mode = control.mode ?? .background
        guard let tok = physicalOwnerLock.acquirePhysicalSession() else { return .failure("Computer Use is busy with an active live.control session") }
        let ownPhysicalToken: UUID? = tok
        activePhysicalLeaseToken = tok
        guard let factory = backgroundFactory else {
            if let tok = ownPhysicalToken { releasePhysicalLease(token: tok) }
            return .failure("mode \(mode.rawValue) has no runtime registered")
        }

        let title = Self.normalizedTitle(control.background?.title)
        let runtime = factory()
        stoppedByUser = false
        stoppedByUserSessionID = nil
        pausedByUser = false
        activatingRuntime = runtime
        activatingSessionID = callerID
        activatingTitle = title
        cancelActivating = false

        do {
            try await runtime.activate(payload: control)
        } catch {
            let wasOwned = activatingRuntime === runtime
            if wasOwned {
                activatingRuntime = nil
                activatingSessionID = nil
                activatingTitle = nil
                cancelActivating = false
            }
            runtime.deactivate()
            if let tok = ownPhysicalToken { releasePhysicalLease(token: tok) } else if wasOwned { releasePhysicalLeaseIfNeeded() }
            return .failure("activate failed: \(error)")
        }

        let wasOwned = activatingRuntime === runtime
        let cancelled = cancelActivating || !wasOwned
        if wasOwned {
            activatingRuntime = nil
            activatingSessionID = nil
            activatingTitle = nil
            cancelActivating = false
        }
        if cancelled || isClosedScopedSessionID(callerID) {
            runtime.deactivate()
            if let tok = ownPhysicalToken { releasePhysicalLease(token: tok) } else if wasOwned { releasePhysicalLeaseIfNeeded() }
            return .failure(
                isClosedScopedSessionID(callerID)
                    ? Self.sessionAlreadyEndedMessage
                    : "session stopped during activation"
            )
        }

        active = runtime
        activeMode = mode
        activeSessionID = callerID
        activeTitle = title
        inFlightDispatches = 0
        sessionGeneration &+= 1
        interruptState.clearPendingRemoteHoldRefresh()
        lastActivityAt = monotonicNow()
        scheduleIdleTimer()
        return .success("session started (mode=\(mode.rawValue))")
    }

    private func stopSession(sessionId: String?) async -> DaemonResponse {
        expireActiveIfIdle()
        let callerID = Self.normalized(sessionId)
        recordClosedScopedSessionID(callerID)
        if let active {
            guard callerID == activeSessionID else {
                return .failure(foreignSessionError(verb: "stop"))
            }
            cancelIdleTimer()
            inFlightDispatches = 0
            sessionGeneration &+= 1
            interruptState.clearPendingRemoteHoldRefresh()
            active.deactivate()
            self.active = nil
            activeMode = nil
            activeSessionID = nil
            activeTitle = nil
            lastActivityAt = nil
            stoppedByUser = false
            stoppedByUserSessionID = nil
            pausedByUser = false
            releasePhysicalLeaseIfNeeded()
            return .success("session stopped")
        }
        if activatingRuntime != nil {
            guard callerID == activatingSessionID else {
                return .failure(foreignSessionError(verb: "stop"))
            }
            cancelActivating = true
            return .success("session stopped")
        }
        if stoppedByUser, callerID == stoppedByUserSessionID {
            stoppedByUser = false
            stoppedByUserSessionID = nil
            return .success("session already stopped by the user")
        }
        return .success("no active session")
    }

    /// Non-destructive local pause from the Notch or Virtual Desktop Viewer:
    /// keeps the session alive while blocking agent actions until `resumeByUser`.
    @discardableResult
    public func pauseByUser(_ runtime: ModeRuntime) -> Bool {
        if let active, active === runtime {
            pausedByUser = true
            cancelIdleTimer()
            return true
        }
        if let activating = activatingRuntime, activating === runtime {
            pausedByUser = true
            cancelIdleTimer()
            return true
        }
        return false
    }

    /// Releases a local Notch/Viewer pause and refreshes the idle lease clock.
    @discardableResult
    public func resumeByUser(_ runtime: ModeRuntime) -> Bool {
        if let active, active === runtime {
            pausedByUser = false
            lastActivityAt = monotonicNow()
            if !heldByRemoteUser {
                interruptState.clearPendingRemoteHoldRefresh()
            }
            scheduleIdleTimer()
            return true
        }
        if let activating = activatingRuntime, activating === runtime {
            pausedByUser = false
            return true
        }
        return false
    }

    /// Synchronizes the idle timer whenever local pause or remote hold changes:
    /// cancels the timer while the user holds control so the session never expires
    /// underneath them, and re-arms from now when control returns.
    public func syncIdleTimerForHoldState() {
        guard active != nil else {
            interruptState.clearPendingRemoteHoldRefresh()
            cancelIdleTimer()
            return
        }
        if isPausedByUser {
            cancelIdleTimer()
        } else {
            lastActivityAt = monotonicNow()
            interruptState.clearPendingRemoteHoldRefresh()
            scheduleIdleTimer()
        }
    }

    /// Refreshes the idle lease clock after a remote hold ends.
    public func touchActiveSessionActivity() {
        if active != nil {
            lastActivityAt = monotonicNow()
            interruptState.clearPendingRemoteHoldRefresh()
            scheduleIdleTimer()
        } else {
            interruptState.clearPendingRemoteHoldRefresh()
        }
    }

    /// The user pressed "Stop" in `runtime`'s island. Ends the session only if
    /// `runtime` is the active (or activating) one, the same way a client `stop`
    /// does, and remembers why. Returns false when `runtime` is not current.
    @discardableResult
    public func stopByUser(_ runtime: ModeRuntime) -> Bool {
        if let active, active === runtime {
            let ownerID = activeSessionID
            cancelIdleTimer()
            inFlightDispatches = 0
            sessionGeneration &+= 1
            interruptState.clearPendingRemoteHoldRefresh()
            active.deactivate()
            self.active = nil
            activeMode = nil
            activeSessionID = nil
            activeTitle = nil
            lastActivityAt = nil
            pausedByUser = false
            stoppedByUser = true
            stoppedByUserSessionID = ownerID
            releasePhysicalLeaseIfNeeded()
            return true
        }
        if let activating = activatingRuntime, activating === runtime {
            let ownerID = activatingSessionID
            cancelActivating = true
            activatingRuntime = nil
            activatingSessionID = nil
            activatingTitle = nil
            activating.deactivate()
            pausedByUser = false
            stoppedByUser = true
            stoppedByUserSessionID = ownerID
            releasePhysicalLeaseIfNeeded()
            return true
        }
        return false
    }

    public func deactivateIfActive() {
        if let activating = activatingRuntime {
            cancelActivating = true
            activatingRuntime = nil
            activatingSessionID = nil
            activatingTitle = nil
            activating.deactivate()
        }
        guard let active else {
            cancelIdleTimer()
            inFlightDispatches = 0
            interruptState.clearPendingRemoteHoldRefresh()
            releasePhysicalLeaseIfNeeded()
            return
        }
        cancelIdleTimer()
        inFlightDispatches = 0
        sessionGeneration &+= 1
        interruptState.clearPendingRemoteHoldRefresh()
        active.deactivate()
        self.active = nil
        activeMode = nil
        activeSessionID = nil
        activeTitle = nil
        lastActivityAt = nil
        pausedByUser = false
        stoppedByUser = false
        stoppedByUserSessionID = nil
        releasePhysicalLeaseIfNeeded()
    }

    // MARK: - Helpers

    private func scheduleIdleTimer() {
        cancelIdleTimer()
        guard canExpireForIdle, let lastActivityAt else { return }
        let generation = sessionGeneration
        let elapsed = max(0, monotonicNow() - lastActivityAt)
        let remaining = max(idleTimeout - elapsed, 0.005)
        let timer = DispatchSource.makeTimerSource(queue: .main)
        timer.schedule(deadline: .now() + remaining, leeway: .milliseconds(50))
        timer.setEventHandler { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.sessionGeneration == generation else { return }
                self.expireActiveIfIdle()
                if self.sessionGeneration == generation, self.canExpireForIdle {
                    self.scheduleIdleTimer()
                }
            }
        }
        idleTimer = timer
        timer.resume()
    }

    private func cancelIdleTimer() {
        if let timer = idleTimer {
            idleTimer = nil
            timer.cancel()
        }
    }

    private func expireActiveIfIdle() {
        guard canExpireForIdle, let active, let lastActivityAt else { return }
        guard monotonicNow() - lastActivityAt >= idleTimeout else { return }
        cancelIdleTimer()
        inFlightDispatches = 0
        sessionGeneration &+= 1
        interruptState.clearPendingRemoteHoldRefresh()
        active.deactivate()
        self.active = nil
        activeMode = nil
        activeSessionID = nil
        activeTitle = nil
        self.lastActivityAt = nil
        pausedByUser = false
        stoppedByUser = false
        stoppedByUserSessionID = nil
        releasePhysicalLeaseIfNeeded()
    }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }

    private static func normalizedTitle(_ value: String?) -> String? {
        guard let raw = normalized(value) else { return nil }
        let singleLine = raw.split(whereSeparator: { $0.isWhitespace || $0.isNewline }).joined(separator: " ")
        guard !singleLine.isEmpty else { return nil }
        if singleLine.count > maxTitleLength {
            return String(singleLine.prefix(maxTitleLength - 1)) + "…"
        }
        return singleLine
    }

    private func foreignSessionError(verb: String) -> String {
        if let title = activeTitle ?? activatingTitle {
            return "Computer Use is currently used by another task (“\(title)”); cannot \(verb) its session"
        }
        return "Computer Use is currently used by another session; cannot \(verb) its session"
    }
}

private struct SessionStatusPayload: Encodable {
    let daemon: String
    let mode: String?
    let pid: Int
    let busy: Bool
    let title: String?
    let ownedByCaller: Bool?
    let pausedByUser: Bool?
    let heldByRemoteUser: Bool?

    enum CodingKeys: String, CodingKey {
        case daemon
        case mode
        case pid
        case busy
        case title
        case ownedByCaller = "owned_by_caller"
        case pausedByUser = "paused_by_user"
        case heldByRemoteUser = "held_by_remote_user"
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(daemon, forKey: .daemon)
        try container.encode(mode, forKey: .mode) // Explicit null when idle for backwards compatibility.
        try container.encode(pid, forKey: .pid)
        try container.encode(busy, forKey: .busy)
        try container.encodeIfPresent(title, forKey: .title)
        try container.encodeIfPresent(ownedByCaller, forKey: .ownedByCaller)
        try container.encodeIfPresent(pausedByUser, forKey: .pausedByUser)
        try container.encodeIfPresent(heldByRemoteUser, forKey: .heldByRemoteUser)
    }
}
