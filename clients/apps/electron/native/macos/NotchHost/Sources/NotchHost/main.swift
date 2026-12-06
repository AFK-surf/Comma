import AppKit
import Foundation
import NotchKit
import SwiftUI

struct HostBridgeConfig: Decodable {
    var socketPath: String
    var token: String
}

struct HostCommand: Decodable {
    var id: String?
    var method: String
    var payload: CommaNotchScenePayload?
    var bridge: HostBridgeConfig?
}

struct HostEvent: Encodable {
    var type: String
    var id: String?
    var payload: EventPayload?
    var error: String?
}

struct EventPayload: Encodable {
    var running: Bool? = nil
    var hasActivity: Bool? = nil
    var method: String? = nil
    var action: String? = nil
    var value: String? = nil
}

@MainActor
final class NotchHost {
    // Without a physical notch the count side keeps half the title side,
    // never less than a three-digit count needs.
    private static let compactTrailingMinimumWidth: CGFloat = 24
    // AirDrop's compact title is a status sentence with nothing after it; a
    // longer one, such as a count of several files, widens its side.
    private static let airDropLeadingWidth: CGFloat = 196
    private static let airDropMaximumLeadingWidth: CGFloat = 320
    private static let airDropTrailingWidth: CGFloat = 16
    /// Long enough to look up from Settings and read the Notch, short enough
    /// to feel like a glance.
    private static let previewDuration: TimeInterval = 3.2
    /// Matches Computer Use's standalone auto-collapse delay after entrance.
    private static let computerUseAutoCollapseDelay: TimeInterval = 2.6

    private static let configuration = NotchConfiguration(
        screenSelectionPolicy: .builtInFirst,
        expandedPadding: .init(),
        maximumExpandedSize: CGSize(width: 600, height: 380),
        minimumExpandedSize: CGSize(width: 500, height: 160),
        materialStyle: .liquidGlass,
        liquidGlassHeight: 200,
        liquidGlassTransitionHeight: 86
    )

    private let controller = NotchController(configuration: NotchHost.configuration)
    private let previewFrameStore = NotchPreviewFrameStore()
    private var bridgeServer: NotchBridgeServer?
    private var bridgeConfig: HostBridgeConfig?
    private var bridgeGenerationBase: UInt64 = 0
    private var unifiedState = NotchUnifiedState()
    private var lastSentVisibility: NotchBridgeVisibilityMode = .hidden
    private var cuAutoExpanded = false
    private var cuAutoCollapseWorkItem: DispatchWorkItem?
    private var lastComputerUseSessionId: String?

    /// Settings > General > Notch width, written by Main's `configure` before
    /// any scene. The default matches `notchSideWidthRange.default`.
    private var compactSideWidth: CGFloat = 156
    /// A width the reader is trying in Settings, shown once over the Task
    /// scene. AirDrop still comes first.
    private var preview: (task: CommaNotchScenePayloadTask, sideWidth: CGFloat)?
    private var previewEnd: DispatchWorkItem?
    private var running = false
    private var notificationSequence = 0
    private var currentTitle = "Comma"
    private var currentSubtitle = "NotchKit is connected"
    private var currentDetail = "Electron can update, open, close, and pulse this SwiftUI notch surface through IPC."
    /// Main's AirDrop projection; while present it replaces the task/CU scene.
    private var currentAirDrop: CommaNotchAirDropPresentation?
    private var autoOpenedAirDropRequestID: String?
    private var listTitle = "Conversation activity"
    private var listSubtitle = "Open a conversation to inspect its latest state."
    private var openChatLabel = "Open chat"
    private var dismissTaskLabel = "Dismiss"

    private var hasActivity: Bool {
        unifiedState.effectiveHasActivity
    }

    func start() {
        guard !running else { return }
        running = true
        controller.onPresentationStateChanged = { [weak self] isExpanded, userInitiated in
            guard let self else { return }
            if !isExpanded || userInitiated {
                self.cancelComputerUseAutoCollapse()
            }
            self.syncBridgeVisibility()
        }
        controller.onPointerEnteredExpanded = { [weak self] in
            self?.cancelComputerUseAutoCollapse()
        }
        controller.onScreenMetricsChanged = { [weak self] in
            guard let self, self.hasActivity else { return }
            self.refreshSceneAndController()
        }
        controller.start()
        emit(type: "ready", payload: .init(running: true, hasActivity: hasActivity, method: nil))
    }

    func handle(_ command: HostCommand) {
        do {
            switch command.method {
            case "start":
                start()
            case "bridge":
                configureBridge(command.bridge)
            case "configure":
                configure(command.payload)
            case "preview":
                showPreview(command.payload)
            case "stop":
                stopBridge()
                cancelComputerUseAutoCollapse()
                controller.stop()
                running = false
            case "show", "update":
                apply(command.payload, defaultActivity: true)
            case "hide":
                let hadAirDrop = currentAirDrop != nil
                currentAirDrop = nil
                unifiedState.applyElectronHide()
                refreshSceneAndController()
                if hadAirDrop {
                    controller.close(userInitiated: false)
                }
            case "open":
                cancelComputerUseAutoCollapse()
                controller.open(userInitiated: true)
            case "close":
                cancelComputerUseAutoCollapse()
                controller.close(userInitiated: true)
            case "toggle":
                cancelComputerUseAutoCollapse()
                controller.toggle()
            case "pulse":
                controller.pulse()
            case "status":
                break
            default:
                throw NSError(
                    domain: "NotchHost",
                    code: 1,
                    userInfo: [NSLocalizedDescriptionKey: "Unknown command: \(command.method)"]
                )
            }

            emit(
                type: "ack",
                id: command.id,
                payload: .init(running: running, hasActivity: hasActivity, method: command.method)
            )
        } catch {
            emit(type: "error", id: command.id, error: error.localizedDescription)
        }
    }

    private func configureBridge(_ config: HostBridgeConfig?) {
        guard let config, !config.socketPath.isEmpty, !config.token.isEmpty else {
            stopBridge()
            return
        }
        if bridgeConfig?.socketPath == config.socketPath,
           bridgeConfig?.token == config.token,
           bridgeServer != nil
        {
            return
        }
        stopBridge()
        bridgeConfig = config

        let server = NotchBridgeServer(
            socketPath: config.socketPath,
            expectedToken: config.token,
            initialGeneration: bridgeGenerationBase
        )
        server.onClientAuthenticated = { [weak previewFrameStore] generation in
            previewFrameStore?.setActiveGeneration(generation)
        }
        server.onStateUpdate = { [weak self, weak server] state, generation in
            guard let self, let server, self.bridgeServer === server else { return }
            self.bridgeGenerationBase = max(self.bridgeGenerationBase, generation)
            self.handleComputerUseState(state, generation: generation)
        }
        server.onFrameDecoded = { [weak self, weak server, weak previewFrameStore] image, generation in
            guard let self, let server else { return }
            // Generation fencing in previewFrameStore drops frames from older servers too.
            _ = self
            _ = server
            previewFrameStore?.deliver(image, generation: generation)
        }
        server.onClientDisconnected = { [weak self, weak server] generation in
            guard let self, let server, self.bridgeServer === server else { return }
            self.bridgeGenerationBase = max(self.bridgeGenerationBase, generation)
            self.handleComputerUseDisconnect(generation: generation)
        }
        do {
            try server.start()
            bridgeServer = server
        } catch {
            // Fail open: Tasks and AirDrop still work even if bridge bind fails.
            fputs("NotchHost bridge start failed: \(error.localizedDescription)\n", stderr)
            bridgeConfig = nil
        }
    }

    private func stopBridge() {
        if let existing = bridgeServer {
            bridgeGenerationBase = max(bridgeGenerationBase, existing.currentGeneration)
            existing.stop()
        }
        bridgeServer = nil
        bridgeConfig = nil
        lastSentVisibility = .hidden
        lastComputerUseSessionId = nil
        previewFrameStore.clear()
        if unifiedState.computerUse != nil {
            unifiedState.computerUse = nil
            cancelComputerUseAutoCollapse()
            refreshSceneAndController()
        }
    }

    private func handleComputerUseState(_ state: NotchBridgeComputerUseState, generation: UInt64) {
        let wasActive = unifiedState.computerUse?.active == true
        let previousSessionId = lastComputerUseSessionId
        previewFrameStore.setActiveGeneration(generation)
        guard unifiedState.applyComputerUseState(state, generation: generation) else { return }

        if state.active {
            let isNewSession = !wasActive || previousSessionId != state.sessionId
            lastComputerUseSessionId = state.sessionId
            if isNewSession {
                notificationSequence += 1
            }
            refreshSceneAndController()

            if isNewSession,
               state.playEntrance,
               currentAirDrop == nil,
               preview == nil,
               !controller.isExpanded
            {
                controller.open(userInitiated: false)
                scheduleComputerUseAutoCollapse()
            }
        } else {
            lastComputerUseSessionId = nil
            previewFrameStore.clear(forGeneration: generation)
            cancelComputerUseAutoCollapse()
            refreshSceneAndController()
        }
    }

    private func handleComputerUseDisconnect(generation: UInt64) {
        guard unifiedState.applyComputerUseDisconnect(generation: generation) else { return }
        lastComputerUseSessionId = nil
        previewFrameStore.clear(forGeneration: generation)
        cancelComputerUseAutoCollapse()
        refreshSceneAndController()
    }

    private func scheduleComputerUseAutoCollapse() {
        cancelComputerUseAutoCollapse()
        cuAutoExpanded = true
        let work = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.cuAutoCollapseWorkItem = nil
            guard self.cuAutoExpanded else { return }
            self.cuAutoExpanded = false
            guard self.controller.isExpanded,
                  !self.controller.isPointerInExpandedFrame,
                  self.currentAirDrop == nil,
                  self.preview == nil
            else { return }
            self.controller.close(userInitiated: false)
        }
        cuAutoCollapseWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.computerUseAutoCollapseDelay, execute: work)
    }

    private func cancelComputerUseAutoCollapse() {
        cuAutoExpanded = false
        cuAutoCollapseWorkItem?.cancel()
        cuAutoCollapseWorkItem = nil
    }

    private func syncBridgeVisibility() {
        let mode = unifiedState.desiredBridgeVisibility(isExpanded: controller.isExpanded)
        guard mode != lastSentVisibility else { return }
        lastSentVisibility = mode
        bridgeServer?.sendVisibility(mode)
    }

    private func refreshSceneAndController() {
        controller.setExcludedDisplayID(unifiedState.excludedDisplayID)
        controller.update(scene: makeScene())
        syncBridgeVisibility()
    }

    private func sendComputerUseAction(_ action: NotchBridgeActionKind) {
        guard let session = unifiedState.computerUse, session.active else { return }
        if action == .checkComputer {
            cancelComputerUseAutoCollapse()
            controller.close(userInitiated: false)
        } else if action == .stop {
            cancelComputerUseAutoCollapse()
            var stopping = session
            stopping.isStopping = true
            unifiedState.computerUse = stopping
            refreshSceneAndController()
        }
        bridgeServer?.sendAction(action, sessionId: session.sessionId)
    }

    private func configure(_ payload: CommaNotchScenePayload?) {
        guard let width = payload?.compactSideWidth else { return }
        let sideWidth = CGFloat(width)
        guard sideWidth != compactSideWidth else { return }
        compactSideWidth = sideWidth

        // Only Task and merged Computer Use scenes take the reader's width;
        // AirDrop sizes to its own sentence.
        guard currentAirDrop == nil,
              !unifiedState.tasks.isEmpty || unifiedState.computerUse?.active == true
        else { return }
        withAnimation(Self.configuration.animation) {
            refreshSceneAndController()
        }
    }

    private func showPreview(_ payload: CommaNotchScenePayload?) {
        guard let title = payload?.title, let width = payload?.compactSideWidth else { return }
        previewEnd?.cancel()
        cancelComputerUseAutoCollapse()
        preview = (
            task: CommaNotchScenePayloadTask(
                conversationId: "preview",
                groupId: "preview",
                id: "preview",
                status: .inProgress,
                subtitle: "",
                title: title,
                updatedAt: 0,
                workspaceId: "preview"
            ),
            sideWidth: CGFloat(width)
        )
        unifiedState.hasPreview = true
        // Arrives the way new activity does, so it reads as the real thing.
        // An open Notch folds back first: the preview is its compact width.
        // AirDrop is drawn ahead of any preview, so an open offer stays open.
        notificationSequence += 1
        if currentAirDrop == nil {
            controller.close(userInitiated: false)
        }
        refreshSceneAndController()

        let end = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.preview = nil
            self.previewEnd = nil
            self.unifiedState.hasPreview = false
            self.refreshSceneAndController()
        }
        previewEnd = end
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.previewDuration, execute: end)
    }

    private func apply(_ payload: CommaNotchScenePayload?, defaultActivity: Bool) {
        if let title = payload?.title {
            currentTitle = title
        }
        if let subtitle = payload?.subtitle {
            currentSubtitle = subtitle
        }
        if let detail = payload?.detail {
            currentDetail = detail
        }
        if let value = payload?.listTitle { listTitle = value }
        if let value = payload?.listSubtitle { listSubtitle = value }
        if let value = payload?.openChatLabel { openChatLabel = value }
        if let value = payload?.dismissTaskLabel { dismissTaskLabel = value }

        if let tasks = payload?.tasks {
            unifiedState.tasks = tasks.sorted { left, right in
                if left.updatedAt == right.updatedAt {
                    return left.id > right.id
                }
                return left.updatedAt > right.updatedAt
            }
            unifiedState.hasElectronActivity = !unifiedState.tasks.isEmpty
        } else if payload?.airDrop == nil {
            unifiedState.hasElectronActivity = payload?.hasActivity ?? defaultActivity
        }
        // A notification bounces the compact shell and shows the newest Task
        // in the compact title at once.
        if payload?.notify == true {
            notificationSequence += 1
        }

        let previousAirDrop = currentAirDrop?.transfer
        if let airDrop = payload?.airDrop {
            currentAirDrop = airDrop.transfer.map(CommaNotchAirDropPresentation.init)
            unifiedState.hasAirDrop = currentAirDrop != nil
        }

        refreshSceneAndController()

        // A new offer opens itself so its decision is one click away. Once it
        // is answered, expires, or the transfer ends, the Notch folds back.
        let airDrop = currentAirDrop?.transfer
        if let airDrop, airDrop.phase == .offer,
           airDrop.requestId != autoOpenedAirDropRequestID
        {
            autoOpenedAirDropRequestID = airDrop.requestId
            cancelComputerUseAutoCollapse()
            controller.open(userInitiated: false)
        } else if let previousAirDrop,
                  previousAirDrop.phase == .offer || airDrop == nil,
                  airDrop?.requestId != previousAirDrop.requestId
                      || airDrop?.phase != previousAirDrop.phase
        {
            controller.close(userInitiated: false)
        }
    }

    private func makeScene() -> NotchScene {
        let visibleInFullScreen = unifiedState.visibleInFullScreen

        if let airDrop = currentAirDrop {
            let leadingWidth = CommaNotchAirDropLeadingSlotView.width(
                for: airDrop.transfer.title,
                minimum: Self.airDropLeadingWidth,
                maximum: Self.airDropMaximumLeadingWidth
            )
            return NotchScene(
                hasActivity: true,
                visibleInFullScreen: visibleInFullScreen,
                notificationToken: airDrop.notificationToken,
                compactSideWidth: leadingWidth,
                compactLeadingWidth: leadingWidth,
                compactTrailingWidth: Self.airDropTrailingWidth,
                collapsesVirtualCompactNotchWidth: true,
                compactLeadingSlot: NotchScene.erased {
                    CommaNotchAirDropLeadingSlotView(
                        presentation: airDrop,
                        availableWidth: leadingWidth
                    )
                },
                compactTrailingSlot: NotchScene.erased { Color.clear },
                expandedLeadingSlot: NotchScene.erased { Color.clear },
                expandedTrailingSlot: NotchScene.erased { Color.clear },
                expandedContent: NotchScene.erased {
                    CommaNotchAirDropExpandedView(
                        presentation: airDrop,
                        onDecide: { [weak self] accept in
                            guard let self else { return }
                            self.controller.close(userInitiated: true)
                            self.emit(
                                type: "action",
                                payload: .init(
                                    action: accept ? "airdrop:accept" : "airdrop:decline",
                                    value: airDrop.transfer.requestId
                                )
                            )
                        }
                    )
                },
                expandedSizing: .fixed(CommaNotchAirDropExpandedView.expandedSurfaceSize())
            )
        }

        if let preview {
            return taskScene(
                tasks: [preview.task],
                sideWidth: preview.sideWidth,
                visibleInFullScreen: visibleInFullScreen
            )
        }

        if let computerUse = unifiedState.computerUse, computerUse.active {
            return computerUseScene(
                session: computerUse,
                tasks: unifiedState.tasks,
                sideWidth: compactSideWidth
            )
        }

        if !unifiedState.tasks.isEmpty {
            return taskScene(
                tasks: unifiedState.tasks,
                sideWidth: compactSideWidth,
                visibleInFullScreen: false
            )
        }

        return NotchScene(
            hasActivity: unifiedState.hasElectronActivity,
            notificationToken: notificationSequence,
            compactSideWidth: 78,
            compactLeadingSlot: NotchScene.erased {
                Text(currentTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .frame(maxWidth: 78, alignment: .trailing)
            },
            compactTrailingSlot: NotchScene.erased {
                Text(currentSubtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.78))
                    .lineLimit(1)
                    .frame(maxWidth: 78, alignment: .leading)
            },
            expandedLeadingSlot: NotchScene.erased {
                Text(currentTitle)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(.white)
            },
            expandedTrailingSlot: NotchScene.erased {
                Text("Electron IPC")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.7))
            },
            expandedContent: NotchScene.erased {
                VStack(alignment: .leading, spacing: 8) {
                    Text(currentSubtitle)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(.white)
                    Text(currentDetail)
                        .font(.system(size: 13, weight: .regular))
                        .foregroundStyle(.white.opacity(0.72))
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Label("SwiftUI", systemImage: "sparkles")
                        Label("JSONL bridge", systemImage: "arrow.left.arrow.right")
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.white.opacity(0.65))

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Control Electron from the notch")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.white.opacity(0.82))

                        HStack(spacing: 8) {
                            notchButton("Set text") {
                                self.emit(
                                    type: "action",
                                    payload: .init(
                                        action: "renderer:setBanner",
                                        value: "Updated by a SwiftUI button inside NotchKit"
                                    )
                                )
                            }
                            notchButton("Accent") {
                                self.emit(type: "action", payload: .init(action: "renderer:toggleAccent"))
                            }
                            notchButton("Minimize") {
                                self.emit(type: "action", payload: .init(action: "window:minimize"))
                            }
                            notchButton("Maximize") {
                                self.emit(type: "action", payload: .init(action: "window:toggleMaximize"))
                            }
                            notchButton("Focus") {
                                self.emit(type: "action", payload: .init(action: "window:focus"))
                            }
                        }
                    }
                    .padding(.top, 4)
                }
                .frame(width: 456, alignment: .leading)
                .padding(.top, 6)
            },
            expandedSizing: .fixed(CGSize(width: 520, height: 250))
        )
    }

    private func computerUseScene(
        session: NotchBridgeComputerUseState,
        tasks: [CommaNotchScenePayloadTask],
        sideWidth: CGFloat
    ) -> NotchScene {
        let notchHeight = controller.currentNotchHeight
        let leadingWidth = sideWidth
        let trailingMinimum: CGFloat = tasks.isEmpty ? Self.compactTrailingMinimumWidth : 44
        let trailingWidth = max(trailingMinimum, (sideWidth / 2).rounded())
        let renderedTrailingWidth = controller.hasRealNotch ? leadingWidth : trailingWidth
        let previewStore = previewFrameStore
        let expandedSize: CGSize = tasks.isEmpty
            ? NotchUnifiedMetrics.computerUseOnlyExpandedSize(notchHeight: notchHeight)
            : NotchUnifiedMetrics.unifiedExpandedSize(taskCount: tasks.count, notchHeight: notchHeight)

        return NotchScene(
            hasActivity: true,
            visibleInFullScreen: true,
            notificationToken: notificationSequence > 0 ? notificationSequence : nil,
            compactSideWidth: leadingWidth,
            compactLeadingWidth: leadingWidth,
            compactTrailingWidth: trailingWidth,
            collapsesVirtualCompactNotchWidth: true,
            compactLeadingSlot: NotchScene.erased {
                CommaNotchComputerUseCompactLeadingView(
                    session: session,
                    previewStore: previewStore,
                    availableWidth: leadingWidth
                )
            },
            compactTrailingSlot: NotchScene.erased {
                CommaNotchComputerUseCompactTrailingView(
                    session: session,
                    taskCount: tasks.count,
                    availableWidth: renderedTrailingWidth
                )
            },
            expandedLeadingSlot: NotchScene.erased { Color.clear },
            expandedTrailingSlot: NotchScene.erased { Color.clear },
            expandedContent: NotchScene.erased {
                if tasks.isEmpty {
                    CommaNotchComputerUseOnlyExpandedView(
                        session: session,
                        previewStore: previewStore,
                        onCheckComputer: { [weak self] in
                            self?.sendComputerUseAction(.checkComputer)
                        },
                        onPause: { [weak self] in
                            self?.sendComputerUseAction(.pause)
                        },
                        onResume: { [weak self] in
                            self?.sendComputerUseAction(.resume)
                        },
                        onStop: { [weak self] in
                            self?.sendComputerUseAction(.stop)
                        }
                    )
                } else {
                    CommaNotchUnifiedExpandedView(
                        session: session,
                        previewStore: previewStore,
                        tasks: tasks,
                        tasksSectionTitle: listTitle,
                        openChatLabel: openChatLabel,
                        dismissTaskLabel: dismissTaskLabel,
                        notchHeight: notchHeight,
                        onCheckComputer: { [weak self] in
                            self?.sendComputerUseAction(.checkComputer)
                        },
                        onPause: { [weak self] in
                            self?.sendComputerUseAction(.pause)
                        },
                        onResume: { [weak self] in
                            self?.sendComputerUseAction(.resume)
                        },
                        onStop: { [weak self] in
                            self?.sendComputerUseAction(.stop)
                        },
                        onOpenTask: { [weak self] taskID in
                            guard let self else { return }
                            self.cancelComputerUseAutoCollapse()
                            self.controller.close(userInitiated: true)
                            self.emit(
                                type: "action",
                                payload: .init(action: "task:open", value: taskID)
                            )
                        },
                        onDismissTask: { [weak self] taskID in
                            self?.emit(
                                type: "action",
                                payload: .init(action: "task:dismiss", value: taskID)
                            )
                        }
                    )
                }
            },
            expandedSizing: .fixed(expandedSize)
        )
    }

    private func taskScene(
        tasks: [CommaNotchScenePayloadTask],
        sideWidth: CGFloat,
        visibleInFullScreen: Bool
    ) -> NotchScene {
        let leadingWidth = sideWidth
        let trailingWidth = max(Self.compactTrailingMinimumWidth, (sideWidth / 2).rounded())
        return NotchScene(
            hasActivity: true,
            visibleInFullScreen: visibleInFullScreen,
            notificationToken: notificationSequence > 0 ? notificationSequence : nil,
            compactSideWidth: leadingWidth,
            compactLeadingWidth: leadingWidth,
            compactTrailingWidth: trailingWidth,
            collapsesVirtualCompactNotchWidth: true,
            compactLeadingSlot: NotchScene.erased {
                CommaNotchActivityLeadingSlotView(
                    tasks: tasks,
                    notificationSequence: notificationSequence,
                    availableWidth: leadingWidth
                )
            },
            compactTrailingSlot: NotchScene.erased {
                CommaNotchActivityTrailingSlotView(
                    count: tasks.count,
                    availableWidth: trailingWidth
                )
            },
            expandedLeadingSlot: NotchScene.erased { Color.clear },
            expandedTrailingSlot: NotchScene.erased { Color.clear },
            expandedContent: NotchScene.erased {
                CommaNotchTasksView(
                    tasks: tasks,
                    listTitle: listTitle,
                    listSubtitle: listSubtitle,
                    openChatLabel: openChatLabel,
                    dismissTaskLabel: dismissTaskLabel,
                    onOpen: { [weak self] taskID in
                        guard let self else { return }
                        self.controller.close(userInitiated: true)
                        self.emit(
                            type: "action",
                            payload: .init(action: "task:open", value: taskID)
                        )
                    },
                    // Main keeps the list: it answers with the list without
                    // this row, which leaves with the other rows' animation.
                    onDismiss: { [weak self] taskID in
                        self?.emit(
                            type: "action",
                            payload: .init(action: "task:dismiss", value: taskID)
                        )
                    }
                )
            },
            expandedSizing: .fixed(
                CommaNotchTasksView.expandedSurfaceSize(
                    taskCount: tasks.count,
                    notchHeight: controller.currentNotchHeight
                )
            )
        )
    }

    private func notchButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .lineLimit(1)
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .frame(height: 26)
                .background(.white.opacity(0.16), in: RoundedRectangle(cornerRadius: 6))
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .stroke(.white.opacity(0.18), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }

    func shutdown() {
        stopBridge()
        cancelComputerUseAutoCollapse()
        controller.stop()
        running = false
    }

    private func emit(type: String, id: String? = nil, payload: EventPayload? = nil, error: String? = nil) {
        let event = HostEvent(type: type, id: id, payload: payload, error: error)
        guard let data = try? JSONEncoder().encode(event),
              let line = String(data: data, encoding: .utf8)
        else { return }
        print(line)
        fflush(stdout)
    }
}

let host = NotchHost()

NSApplication.shared.setActivationPolicy(.accessory)
host.start()

DispatchQueue.global(qos: .userInitiated).async {
    while let line = readLine() {
        guard let data = line.data(using: .utf8) else { continue }

        do {
            let command = try JSONDecoder().decode(HostCommand.self, from: data)
            DispatchQueue.main.async {
                host.handle(command)
            }
        } catch {
            let message = HostEvent(type: "error", id: nil, payload: nil, error: error.localizedDescription)
            if let data = try? JSONEncoder().encode(message),
               let line = String(data: data, encoding: .utf8) {
                print(line)
                fflush(stdout)
            }
        }
    }

    DispatchQueue.main.async {
        host.shutdown()
        NSApplication.shared.terminate(nil)
    }
}

NSApplication.shared.run()
