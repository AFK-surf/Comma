import AppKit

@MainActor
public final class NotchController {
    public static let automationIdentifier = NotchWindowMetadata.automationIdentifier

    public var hasActivity: Bool {
        runtimeModel.scene.hasActivity
    }

    public var isExpanded: Bool {
        runtimeModel.presentationState == .expanded
    }

    public var currentNotchHeight: CGFloat {
        runtimeModel.currentNotchHeight
    }

    public var hasRealNotch: Bool {
        runtimeModel.hasRealNotch
    }

    public var isPointerInExpandedFrame: Bool {
        runtimeModel.isPointerInExpandedFrame
    }

    /// Invoked whenever expanded presentation changes: `(isExpanded, userInitiated)`.
    public var onPresentationStateChanged: ((Bool, Bool) -> Void)? {
        get { runtimeModel.onPresentationStateChanged }
        set { runtimeModel.onPresentationStateChanged = newValue }
    }

    /// Invoked when the pointer hovers inside the expanded notch card.
    public var onPointerEnteredExpanded: (() -> Void)? {
        get { runtimeModel.onPointerEnteredExpanded }
        set { runtimeModel.onPointerEnteredExpanded = newValue }
    }

    /// Invoked when the selected display's physical notch presence or height changes
    /// (e.g. external monitor plug/unplug or clamshell transition).
    public var onScreenMetricsChanged: (() -> Void)?

    private var configuration: NotchConfiguration
    private let runtimeModel: NotchRuntimeModel
    private let windowManager = NotchWindowManager()
    private let interactionMonitor = NotchInteractionMonitor()
    private var excludedDisplayID: UInt32?

    private var screenObserver: NSObjectProtocol?
    private var activeSpaceObserver: NSObjectProtocol?
    private var didWakeObserver: NSObjectProtocol?
    private var screensDidWakeObserver: NSObjectProtocol?
    private var pendingSettledScreenRefreshes: [DispatchWorkItem] = []
    private var hasStarted = false

    private static let settledScreenRefreshDelays: [TimeInterval] = [0.12, 0.35, 0.9]

    public init(configuration: NotchConfiguration = .init()) {
        self.configuration = configuration
        runtimeModel = NotchRuntimeModel(configuration: configuration)
        runtimeModel.onLayoutInvalidated = { [weak windowManager, weak runtimeModel] in
            guard let windowManager, let runtimeModel else { return }
            Task { @MainActor in
                windowManager.syncWindow(with: runtimeModel)
            }
        }
    }

    @MainActor
    deinit {
        stop()
    }

    public func start() {
        guard !hasStarted else { return }
        hasStarted = true

        interactionMonitor.onMouseDown = { [weak self] point in
            guard let self else { return }
            self.runtimeModel.handleMouseDown(at: point)
            self.windowManager.updateMousePassthrough(at: point, with: self.runtimeModel)
        }
        interactionMonitor.onMouseMoved = { [weak self] point in
            guard let self else { return }
            self.runtimeModel.handleMouseMoved(at: point)
            self.windowManager.updateMousePassthrough(at: point, with: self.runtimeModel)
        }
        interactionMonitor.start()

        observeScreenChanges()
        refreshScreenAndSyncWindow()
    }

    public func stop() {
        guard hasStarted else { return }
        hasStarted = false

        if let screenObserver {
            NotificationCenter.default.removeObserver(screenObserver)
        }
        screenObserver = nil

        if let activeSpaceObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(activeSpaceObserver)
        }
        activeSpaceObserver = nil

        if let didWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(didWakeObserver)
        }
        didWakeObserver = nil

        if let screensDidWakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(screensDidWakeObserver)
        }
        screensDidWakeObserver = nil

        cancelSettledScreenRefreshes()

        interactionMonitor.onMouseDown = nil
        interactionMonitor.onMouseMoved = nil
        interactionMonitor.stop()
        windowManager.close()
    }

    public func update(scene: NotchScene) {
        runtimeModel.updateScene(scene)
        if hasStarted {
            refreshScreenAndSyncWindow()
        }
    }

    public func update(configuration: NotchConfiguration) {
        self.configuration = configuration
        runtimeModel.configuration = configuration

        guard hasStarted else { return }

        refreshScreenAndSyncWindow()
    }

    public func setExcludedDisplayID(_ displayID: UInt32?) {
        guard excludedDisplayID != displayID else { return }
        excludedDisplayID = displayID
        if hasStarted {
            refreshScreenAndSyncWindow()
        }
    }

    public func open(userInitiated: Bool = true) {
        runtimeModel.open(userInitiated: userInitiated)
        windowManager.syncWindow(with: runtimeModel)
    }

    public func close(userInitiated: Bool = false) {
        runtimeModel.close(userInitiated: userInitiated)
        windowManager.syncWindow(with: runtimeModel)
    }

    public func toggle() {
        runtimeModel.toggle()
        windowManager.syncWindow(with: runtimeModel)
    }

    /// Request a one-shot "absorb" scale pulse of the notch shell. The pulse is a
    /// view-level animation, so no window geometry sync is needed.
    public func pulse() {
        runtimeModel.pulse()
    }

    private func observeScreenChanges() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshScreenAfterGeometryChange()
            }
        }

        let workspaceNotificationCenter = NSWorkspace.shared.notificationCenter

        activeSpaceObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.activeSpaceDidChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshScreenAfterGeometryChange()
            }
        }

        didWakeObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshScreenAfterGeometryChange()
            }
        }

        screensDidWakeObserver = workspaceNotificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            Task { @MainActor in
                self.refreshScreenAfterGeometryChange()
            }
        }
    }

    private func refreshScreenAfterGeometryChange() {
        refreshScreenAndSyncWindow()
        scheduleSettledScreenRefreshes()
    }

    private func refreshScreenAndSyncWindow() {
        guard hasStarted else { return }
        refreshScreen()
        windowManager.syncWindow(with: runtimeModel)
    }

    private func scheduleSettledScreenRefreshes() {
        cancelSettledScreenRefreshes()

        pendingSettledScreenRefreshes = Self.settledScreenRefreshDelays.map { delay in
            let workItem = DispatchWorkItem { [weak self] in
                Task { @MainActor in
                    guard let self else { return }
                    self.refreshScreenAndSyncWindow()
                }
            }

            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
            return workItem
        }
    }

    private func cancelSettledScreenRefreshes() {
        pendingSettledScreenRefreshes.forEach { $0.cancel() }
        pendingSettledScreenRefreshes.removeAll()
    }

    private func refreshScreen() {
        guard let screen = preferredScreen() else { return }
        let previousHasRealNotch = runtimeModel.hasRealNotch
        let previousNotchHeight = runtimeModel.currentNotchHeight
        runtimeModel.updateScreen(
            screen,
            fallbackSize: configuration.fallbackNotchSize,
            isFullScreen: screen.notchKitHasFullScreenWindow
        )
        if runtimeModel.hasRealNotch != previousHasRealNotch
            || abs(runtimeModel.currentNotchHeight - previousNotchHeight) > 0.5
        {
            onScreenMetricsChanged?()
        }
    }

    private func preferredScreen() -> NSScreen? {
        let physical = NSScreen.screens.filter { screen in
            guard let excludedDisplayID else { return true }
            return screen.notchDisplayID != excludedDisplayID
        }
        let candidates = physical.isEmpty ? NSScreen.screens : physical
        let main = NSScreen.main.flatMap { currentMain in
            candidates.contains(where: { $0 === currentMain }) ? currentMain : nil
        }

        switch configuration.screenSelectionPolicy {
        case .builtInFirst:
            if let builtIn = candidates.first(where: { $0.isBuiltInNotchDisplay && $0.notchKitSize != .zero }) {
                return builtIn
            }
            return main ?? candidates.first
        case .screenUnderPointer:
            if let underPointer = NSScreen.screenUnderPointer,
               candidates.contains(where: { $0 === underPointer })
            {
                return underPointer
            }
            return main ?? candidates.first
        case .mainScreen:
            return main ?? candidates.first
        }
    }
}
