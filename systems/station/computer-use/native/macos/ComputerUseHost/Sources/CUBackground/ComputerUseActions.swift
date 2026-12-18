import ApplicationServices
import CUShared
import Foundation

@MainActor
public enum ComputerUseAction {
    public static func getAppState(
        appIdentifier: String,
        windowTitle: String?,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
        let policy = screenshotPolicy(explicit: options.screenshot, preferScreenshot: true)
        let snapshot = try ComputerUseCore.captureSnapshot(
            appIdentifier: appIdentifier,
            selection: WindowSelection(titleSubstring: windowTitle),
            screenshotPolicy: policy
        )
        return try ComputerUseCore.persistAndFormat(
            snapshot: snapshot,
            forceFull: options.full,
            includeHelp: options.includeHelp
        )
    }

    public static func recaptureMigratedSnapshot(
        matching metadata: ComputerUseSnapshotMetadata,
        forceFull: Bool = false,
        includeHelp: Bool = true
    ) throws -> ComputerUseCommandOutput {
        let policy: ScreenshotCapturePolicy = metadata.screenshotPath != nil
            ? .always
            : .auto(prefer: false)
        let snapshot = try ComputerUseCore.recaptureMigratedSnapshot(
            metadata: metadata,
            screenshotPolicy: policy
        )
        return try ComputerUseCore.persistAndFormat(
            snapshot: snapshot,
            forceFull: forceFull,
            includeHelp: includeHelp
        )
    }

    public static func listApps() -> ComputerUseCommandOutput {
        let lines = ComputerUseCore.listRunningApps().map { app in
            "\(app.name) — \(app.bundleID) [running\(app.isActive ? ", active" : "")]"
        }
        return ComputerUseCommandOutput(text: lines.joined(separator: "\n"))
    }

    public static func click(
        snapshotID: String, elementIndex: Int?, x: Double?, y: Double?,
        button: MouseButton = .left, clicks: Int = 1, modifiers: [String] = [],
        options: ComputerUseOutputOptions = .init(),
        interruption: Interruption? = nil
    ) throws -> ComputerUseCommandOutput {
        let interrupted = interruption ?? interruptionCheck()
        return try runTargetAction(op: "click", snapshotID: snapshotID, elementIndex: elementIndex, x: x, y: y, options: options,
            onNode: { try click(node: $0, in: $1, button: button, clicks: clicks, modifiers: modifiers, interrupted: interrupted) },
            onLocalPoint: { try clickAtLocalPoint($0, in: $1, button: button, clicks: clicks, modifiers: modifiers, interrupted: interrupted) })
    }

    public static func hover(
        snapshotID: String, elementIndex: Int?, x: Double?, y: Double?,
        options: ComputerUseOutputOptions = .init(),
        interruption: Interruption? = nil
    ) throws -> ComputerUseCommandOutput {
        let interrupted = interruption ?? interruptionCheck()
        return try runTargetAction(op: "hover", snapshotID: snapshotID, elementIndex: elementIndex, x: x, y: y, options: options,
            onNode: { try hoverAtLocalPoint(try nodeCenterLocalPoint($0, in: $1), in: $1, interrupted: interrupted) },
            onLocalPoint: { try hoverAtLocalPoint($0, in: $1, interrupted: interrupted) })
    }

    private static func runTargetAction(
        op: String,
        snapshotID: String,
        elementIndex: Int?,
        x: Double?,
        y: Double?,
        options: ComputerUseOutputOptions,
        fastSinglePassWhenChanged: Bool = false,
        onNode: (RuntimeAXNode, RuntimeAppSnapshot) throws -> Void,
        onLocalPoint: (CGPoint, RuntimeAppSnapshot) throws -> Void
    ) throws -> ComputerUseCommandOutput {
        let metadata: ComputerUseSnapshotMetadata
        let current: RuntimeAppSnapshot
        let usedCoordinates: Bool
        let fromCache: Bool
        if let elementIndex {
            let resolved = try ComputerUseCore.resolveActionElement(snapshotID: snapshotID, elementIndex: elementIndex)
            (metadata, current, fromCache, usedCoordinates) = (resolved.metadata, resolved.snapshot, resolved.fromCache, false)
            try onNode(resolved.node, current)
        } else if let x, let y {
            let resolved = try ComputerUseCore.resolveLiveSnapshot(snapshotID: snapshotID, requireStableFrame: true)
            (metadata, current, fromCache, usedCoordinates) = (resolved.metadata, resolved.snapshot, resolved.fromCache, true)
            let point = try screenshotPointToWindowLocal(screenshotSize: metadata.screenshotSize, windowFrame: current.windowFrame, x: x, y: y)
            try onLocalPoint(point, current)
        } else {
            throw ComputerUseError.invalidArgument("\(op) requires either --element-index or --x/--y")
        }
        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: usedCoordinates),
            options: options,
            fastSinglePassWhenChanged: fastSinglePassWhenChanged
        )
    }

    private static func isNodeValueSettable(_ node: RuntimeAXNode) -> Bool {
        node.isValueSettable || cuIsAttributeSettable(node.element, name: kAXValueAttribute as String)
    }

    public static func typeText(
        snapshotID: String,
        text: String,
        elementIndex: Int?,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
        let metadata: ComputerUseSnapshotMetadata
        let current: RuntimeAppSnapshot
        let node: RuntimeAXNode
        let fromCache: Bool

        if let elementIndex {
            let resolved = try ComputerUseCore.resolveActionElement(
                snapshotID: snapshotID,
                elementIndex: elementIndex
            )
            metadata = resolved.metadata
            current = resolved.snapshot
            fromCache = resolved.fromCache
            guard isNodeValueSettable(resolved.node) else {
                throw ComputerUseError.elementNotSettable(elementIndex)
            }
            node = resolved.node
        } else {
            let resolved = try ComputerUseCore.resolveLiveSnapshot(snapshotID: snapshotID)
            metadata = resolved.metadata
            current = resolved.snapshot
            fromCache = resolved.fromCache
            node = try liveFocusedEditableNode(in: current, metadata: metadata)
        }

        try performTypeText(text, on: node, in: current)

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: false),
            options: options
        )
    }

    public static func setValue(
        snapshotID: String,
        elementIndex: Int,
        value: String,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
        let (metadata, current, node, fromCache) = try ComputerUseCore.resolveActionElement(
            snapshotID: snapshotID,
            elementIndex: elementIndex
        )
        guard isNodeValueSettable(node) else {
            throw ComputerUseError.elementNotSettable(elementIndex)
        }

        try performSetValue(value, on: node, in: current)

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: false),
            options: options,
            fastSinglePassWhenChanged: true
        )
    }

    public static func pressKey(
        snapshotID: String,
        key: String,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
        let (metadata, current, fromCache) = try ComputerUseCore.resolveLiveSnapshot(snapshotID: snapshotID)
        let dispatcher = BackgroundKeyboardDispatcher(targetPID: current.app.processIdentifier)
        try dispatcher.press(keyCombination: key)

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: false),
            options: options
        )
    }

    /// Presses a chord for the whole system, with no snapshot: the user's front app gets it unless a global
    /// shortcut takes it. Each press is checked against the takeover generation taken when the command came in.
    static func pressGlobalKey(
        _ key: String,
        takeoverGeneration: UInt64,
        interruption: @escaping Interruption,
        post: @escaping (CGEvent) -> Void = GlobalKeyDispatcher.postToHID,
        characterWithCommand: @escaping (CGKeyCode) -> String? = GlobalKeyDispatcher.currentLayoutCharacterWithCommand
    ) throws -> ComputerUseCommandOutput {
        let dispatcher = GlobalKeyDispatcher(
            pressUnlessInterrupted: { event in
                let posted = SessionRegistry.shared.run(ifUninterruptedSince: takeoverGeneration) { post(event) }
                return posted ? nil : interruption() ?? .pausedByUser(SessionRegistry.pausedByUserMessage)
            },
            release: post,
            characterWithCommand: characterWithCommand
        )
        try dispatcher.press(keyCombination: key)
        return ComputerUseCommandOutput(text: "Pressed \(key) for the whole system.")
    }

    /// Converts screenshot pixel coordinates from a snapshot into global physical-screen AX coordinates.
    public nonisolated static func resolveScreenshotScreenPoint(
        screenshotSize: CGSize,
        windowFrame: CGRect,
        x: Double,
        y: Double
    ) -> CGPoint {
        let local = windowLocalPoint(
            fromScreenshotPixel: Point<ScreenshotPixelSpace>(CGPoint(x: x, y: y)),
            screenshotSize: screenshotSize,
            windowFrame: windowFrame
        )
        return axScreenPoint(fromWindowLocal: local, windowFrame: windowFrame).cgPoint
    }

    /// Converts a screenshot pixel rectangle from a snapshot into a global physical-screen AX rectangle.
    public nonisolated static func resolveScreenshotScreenRect(
        screenshotSize: CGSize,
        windowFrame: CGRect,
        x: Double,
        y: Double,
        w: Double,
        h: Double
    ) -> CGRect {
        let topLeft = resolveScreenshotScreenPoint(
            screenshotSize: screenshotSize,
            windowFrame: windowFrame,
            x: x,
            y: y
        )
        let bottomRight = resolveScreenshotScreenPoint(
            screenshotSize: screenshotSize,
            windowFrame: windowFrame,
            x: x + w,
            y: y + h
        )
        return CGRect(
            x: min(topLeft.x, bottomRight.x),
            y: min(topLeft.y, bottomRight.y),
            width: max(1, abs(bottomRight.x - topLeft.x)),
            height: max(1, abs(bottomRight.y - topLeft.y))
        )
    }

    /// Formats a `PointToAskBridgeResponse` into concise structured text for the agent.
    public nonisolated static func formatPointToAskOutput(
        op: PointToAskOp,
        response: PointToAskBridgeResponse
    ) -> String {
        var lines: [String] = ["Point to Ask (\(op.rawValue))"]
        if let state = response.state {
            lines.append("  Active: \(state.active ? "yes" : "no")")
            if let mode = state.mode, !mode.isEmpty {
                lines.append("  Mode: \(mode)")
            }
            if let found = state.found {
                lines.append("  Found: \(found ? "yes" : "no")")
            }
            if let appName = state.appName, !appName.isEmpty {
                let bundleSuffix = (state.bundleId?.isEmpty == false) ? " (\(state.bundleId!))" : ""
                lines.append("  App: \(appName)\(bundleSuffix)")
            }
            if let summary = state.summary, !summary.isEmpty {
                lines.append("  Summary: \(summary)")
            }
            if let bounds = state.bounds {
                lines.append(
                    String(
                        format: "  Bounds: x=%.1f, y=%.1f, w=%.1f, h=%.1f",
                        bounds.x,
                        bounds.y,
                        bounds.w,
                        bounds.h
                    )
                )
            }
            if state.protectedTarget == true {
                lines.append("  Protected: yes")
            }
            if let editable = state.editableTarget {
                lines.append("  Editable: \(editable.mode)")
            }
            if let status = state.status, !status.isEmpty {
                lines.append("  Status: \(status)")
            }
            if let count = state.messagesCount {
                lines.append("  Messages: \(count)")
            }
            if let notice = state.regionNotice, !notice.isEmpty {
                lines.append("  RegionNotice: \(notice)")
            }
        }
        return lines.joined(separator: "\n")
    }

    public typealias PointToAskSend = @Sendable (
        _ op: String,
        _ x: Double?,
        _ y: Double?,
        _ w: Double?,
        _ h: Double?,
        _ text: String?,
        _ expectedWindowId: Int?
    ) async throws -> PointToAskBridgeResponse

    /// Drives Comma Electron's real Point to Ask overlay via the authenticated local Unix socket bridge.
    /// Resolves optional `snapshotID` + `elementIndex` or screenshot `x`/`y` into global physical-screen AX coordinates.
    public static func pointToAsk(
        op: PointToAskOp,
        snapshotID: String? = nil,
        elementIndex: Int? = nil,
        x: Double? = nil,
        y: Double? = nil,
        w: Double? = nil,
        h: Double? = nil,
        text: String? = nil,
        interruption: Interruption? = nil,
        moveCursor: ((CGPoint) -> Void)? = { axPoint in
            if !SessionRegistry.shared.isPausedByUser {
                let appKitPoint = appKitScreenPoint(from: Point<AXScreenSpace>(axPoint)).cgPoint
                DaemonCursor.shared.syncPose(toScreenPoint: appKitPoint)
            }
        },
        send: PointToAskSend? = nil
    ) async throws -> ComputerUseCommandOutput {
        let interrupted = interruption ?? interruptionCheck()
        if let error = interrupted() {
            throw error
        }

        var screenX = x
        var screenY = y
        var screenW = w
        var screenH = h
        var expectedWindowId: Int?

        switch op {
        case .hover, .select:
            if let elementIndex {
                guard let snapshotID, !snapshotID.isEmpty else {
                    throw ComputerUseError.invalidArgument("point_to_ask requires snapshot_id when element_index is provided")
                }
                let resolved = try ComputerUseCore.resolveActionElement(
                    snapshotID: snapshotID,
                    elementIndex: elementIndex
                )
                guard let frame = resolved.node.frame else {
                    throw ComputerUseError.elementFrameUnavailable(elementIndex)
                }
                expectedWindowId = resolved.snapshot.windowID
                screenX = Double(frame.midX)
                screenY = Double(frame.midY)
            } else if let x, let y, let snapshotID, !snapshotID.isEmpty {
                let resolved = try ComputerUseCore.resolveLiveSnapshot(
                    snapshotID: snapshotID,
                    requireStableFrame: true
                )
                guard let screenshotSize = resolved.metadata.screenshotSize?.cgSize else {
                    throw ComputerUseError.coordinateActionRequiresScreenshot
                }
                expectedWindowId = resolved.snapshot.windowID
                let pt = resolveScreenshotScreenPoint(
                    screenshotSize: screenshotSize,
                    windowFrame: resolved.snapshot.windowFrame,
                    x: x,
                    y: y
                )
                screenX = Double(pt.x)
                screenY = Double(pt.y)
            } else if let snapshotID, !snapshotID.isEmpty {
                let resolved = try ComputerUseCore.resolveLiveSnapshot(snapshotID: snapshotID)
                expectedWindowId = resolved.snapshot.windowID
            }
        case .selectRegion:
            guard let x, let y, let w, let h, w > 0, h > 0 else {
                throw ComputerUseError.invalidArgument("point_to_ask select_region requires finite x, y and positive w, h")
            }
            if let snapshotID, !snapshotID.isEmpty {
                let resolved = try ComputerUseCore.resolveLiveSnapshot(
                    snapshotID: snapshotID,
                    requireStableFrame: true
                )
                guard let screenshotSize = resolved.metadata.screenshotSize?.cgSize else {
                    throw ComputerUseError.coordinateActionRequiresScreenshot
                }
                expectedWindowId = resolved.snapshot.windowID
                let rect = resolveScreenshotScreenRect(
                    screenshotSize: screenshotSize,
                    windowFrame: resolved.snapshot.windowFrame,
                    x: x,
                    y: y,
                    w: w,
                    h: h
                )
                screenX = Double(rect.minX)
                screenY = Double(rect.minY)
                screenW = Double(rect.width)
                screenH = Double(rect.height)
            }
        case .open, .submit, .state, .cancel:
            break
        }

        if let error = interrupted() {
            throw error
        }

        if (op == .hover || op == .select), let screenX, let screenY {
            moveCursor?(CGPoint(x: screenX, y: screenY))
        }

        let bridgeSend: PointToAskSend = send ?? { op, x, y, w, h, text, expectedWindowId in
            try await PointToAskBridgeClient().sendAsync(
                op: op,
                x: x,
                y: y,
                w: w,
                h: h,
                text: text,
                expectedWindowId: expectedWindowId
            )
        }
        let response: PointToAskBridgeResponse
        do {
            response = try await bridgeSend(
                op.rawValue,
                screenX,
                screenY,
                screenW,
                screenH,
                text,
                expectedWindowId
            )
        } catch {
            if let interruptionError = interrupted() {
                throw interruptionError
            }
            throw error
        }
        // Re-check takeover generation after async socket wait so even a pause->resume
        // cycle during the bridge call is detected and rejected cleanly.
        if let error = interrupted() {
            throw error
        }
        guard response.ok else {
            let code = response.error?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "point_to_ask_failed"
            let detail = response.message?.trimmingCharacters(in: .whitespacesAndNewlines)
            let message = (detail?.isEmpty == false) ? "\(code): \(detail!)" : code
            throw ComputerUseError.invalidArgument(message)
        }
        return ComputerUseCommandOutput(text: formatPointToAskOutput(op: op, response: response))
    }

    public static func scroll(
        snapshotID: String, elementIndex: Int?, x: Double? = nil, y: Double? = nil,
        direction: String, pages: Int, options: ComputerUseOutputOptions = .init(),
        interruption: Interruption? = nil
    ) throws -> ComputerUseCommandOutput {
        let interrupted = interruption ?? interruptionCheck()
        return try runTargetAction(op: "scroll", snapshotID: snapshotID, elementIndex: elementIndex, x: x, y: y, options: options,
            onNode: { try performScroll(node: $0, direction: direction, pages: pages, in: $1, interrupted: interrupted) },
            onLocalPoint: { try performScrollAtLocalPoint($0, direction: direction, pages: pages, in: $1, interrupted: interrupted) })
    }

    public static func performSecondaryAction(
        snapshotID: String,
        elementIndex: Int,
        action: String,
        options: ComputerUseOutputOptions = .init(),
        interruption: Interruption? = nil
    ) throws -> ComputerUseCommandOutput {
        let interrupted = interruption ?? interruptionCheck()
        let (metadata, current, node, fromCache) = try ComputerUseCore.resolveActionElement(
            snapshotID: snapshotID,
            elementIndex: elementIndex
        )
        try performSecondary(node: node, action: action, in: current, interrupted: interrupted)

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: false),
            options: options
        )
    }

    public static func drag(
        snapshotID: String,
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        options: ComputerUseOutputOptions = .init(),
        interruption: Interruption? = nil
    ) throws -> ComputerUseCommandOutput {
        let interrupted = interruption ?? interruptionCheck()
        let (metadata, current, fromCache) = try ComputerUseCore.resolveLiveSnapshot(
            snapshotID: snapshotID,
            requireStableFrame: true
        )
        try performDrag(
            metadata: metadata,
            snapshot: current,
            fromX: fromX,
            fromY: fromY,
            toX: toX,
            toY: toY,
            interrupted: interrupted
        )

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: true),
            options: options
        )
    }

    /// Executes up to `ComputerUseCLI.maxBatchSteps` sequential background steps
    /// against `snapshotID` without intermediate AX tree walks, settling once at
    /// the end (or on mid-batch failure after at least one step mutated UI).
    public static func actions(
        snapshotID: String,
        steps: [ComputerUseBatchStep],
        options: ComputerUseOutputOptions = .init(),
        shouldAbort: (() -> Bool)? = nil,
        interruption: Interruption? = nil
    ) throws -> ComputerUseCommandOutput {
        guard !steps.isEmpty else {
            throw ComputerUseError.invalidArgument("actions requires at least one step")
        }
        // One check for the whole batch, taken before anything is read: a takeover that comes and goes between steps
        // still ends it.
        let interrupted = interruption ?? interruptionCheck()
        func abortError() -> ComputerUseError? {
            if let error = interrupted() { return error }
            guard shouldAbort?() == true else { return nil }
            if SessionRegistry.shared.isPausedByUser {
                return .pausedByUser(SessionRegistry.shared.currentPauseMessage)
            }
            return .stoppedByUser
        }
        let isAborted = { abortError() != nil }

        if let error = abortError() {
            throw error
        }
        let anyCoordinates = steps.contains(where: \.usesCoordinates)
        let (metadata, initialCurrent, fromCache) = try ComputerUseCore.resolveLiveSnapshot(
            snapshotID: snapshotID,
            requireStableFrame: anyCoordinates
        )
        var current = initialCurrent

        func checkAbort() throws {
            if let error = abortError() {
                throw error
            }
        }

        func pumpCheckingAbort(duration: TimeInterval) throws {
            let chunk: TimeInterval = 0.05
            var remaining = duration
            while remaining > 0 {
                try checkAbort()
                let step = min(chunk, remaining)
                ActionOverlayRuntime.pump(for: step)
                remaining -= step
            }
            try checkAbort()
        }

        func resolveBatchNode(_ elementIndex: Int) throws -> RuntimeAXNode {
            if let liveWindowFrame = cuFrame(current.windowElement) {
                current = current.withWindowFrame(liveWindowFrame)
            }
            if var node = try? current.node(index: elementIndex),
               let liveRole = cuAttribute(node.element, name: kAXRoleAttribute as String) as String?,
               liveRole == node.role
            {
                if let liveFrame = cuFrame(node.element) {
                    node.frame = liveFrame
                }
                return node
            }
            let fresh = try ComputerUseCore.validateSnapshot(metadata)
            current = fresh
            return try ComputerUseCore.resolveCachedElement(
                cachedIndex: elementIndex,
                metadata: metadata,
                fresh: fresh
            )
        }

        var completed = 0
        var previousWasClick = false
        for (idx, step) in steps.enumerated() {
            do {
                try checkAbort()
                try ScreenAccess.requireUnlocked()
                switch step {
                case let .click(elementIndex, x, y, button, clicks, modifiers):
                    if let elementIndex {
                        try click(node: try resolveBatchNode(elementIndex), in: current, button: button, clicks: clicks, modifiers: modifiers, interrupted: interrupted)
                    } else if let x, let y {
                        let point = try screenshotPointToWindowLocal(screenshotSize: metadata.screenshotSize, windowFrame: current.windowFrame, x: x, y: y)
                        try clickAtLocalPoint(point, in: current, button: button, clicks: clicks, modifiers: modifiers, interrupted: interrupted)
                    } else {
                        throw ComputerUseError.invalidArgument("click requires element_index or x/y")
                    }
                    previousWasClick = true

                case let .hover(elementIndex, x, y):
                    let point: CGPoint = if let elementIndex {
                        try nodeCenterLocalPoint(try resolveBatchNode(elementIndex), in: current)
                    } else if let x, let y {
                        try screenshotPointToWindowLocal(screenshotSize: metadata.screenshotSize, windowFrame: current.windowFrame, x: x, y: y)
                    } else {
                        throw ComputerUseError.invalidArgument("hover requires element_index or x/y")
                    }
                    try hoverAtLocalPoint(point, in: current, interrupted: interrupted)
                    previousWasClick = false

                case let .typeText(text, elementIndex):
                    if previousWasClick && elementIndex == nil {
                        try pumpCheckingAbort(duration: 0.02)
                    }
                    let node: RuntimeAXNode
                    if let elementIndex {
                        let resolved = try resolveBatchNode(elementIndex)
                        guard isNodeValueSettable(resolved) else {
                            throw ComputerUseError.elementNotSettable(elementIndex)
                        }
                        node = resolved
                    } else {
                        node = try liveFocusedEditableNode(in: current, metadata: metadata)
                    }
                    try performTypeText(text, on: node, in: current)
                    previousWasClick = false

                case let .setValue(elementIndex, value):
                    let node = try resolveBatchNode(elementIndex)
                    guard isNodeValueSettable(node) else {
                        throw ComputerUseError.elementNotSettable(elementIndex)
                    }
                    try performSetValue(value, on: node, in: current)
                    previousWasClick = false

                case let .pressKey(key):
                    if previousWasClick {
                        try pumpCheckingAbort(duration: 0.02)
                    }
                    let dispatcher = BackgroundKeyboardDispatcher(targetPID: current.app.processIdentifier)
                    try dispatcher.press(keyCombination: key)
                    previousWasClick = false

                case let .scroll(elementIndex, x, y, direction, pages):
                    if let elementIndex {
                        try performScroll(node: try resolveBatchNode(elementIndex), direction: direction, pages: pages, in: current, interrupted: interrupted)
                    } else if let x, let y {
                        let point = try screenshotPointToWindowLocal(screenshotSize: metadata.screenshotSize, windowFrame: current.windowFrame, x: x, y: y)
                        try performScrollAtLocalPoint(point, direction: direction, pages: pages, in: current, interrupted: interrupted)
                    } else {
                        throw ComputerUseError.invalidArgument("scroll requires element_index or x/y")
                    }
                    previousWasClick = false

                case let .performSecondaryAction(elementIndex, action):
                    let node = try resolveBatchNode(elementIndex)
                    try performSecondary(node: node, action: action, in: current, interrupted: interrupted)
                    previousWasClick = false

                case let .drag(fromX, fromY, toX, toY):
                    try performDrag(
                        metadata: metadata,
                        snapshot: current,
                        fromX: fromX,
                        fromY: fromY,
                        toX: toX,
                        toY: toY,
                        interrupted: interrupted
                    )
                    previousWasClick = false

                case let .wait(milliseconds):
                    if milliseconds > 0 {
                        try pumpCheckingAbort(duration: Double(milliseconds) / 1000.0)
                    }
                    previousWasClick = false
                }
                completed += 1
            } catch {
                if case ComputerUseError.stoppedByUser = error {
                    throw error
                }
                if case ComputerUseError.pausedByUser = error {
                    throw error
                }
                if let error = abortError() {
                    throw error
                }
                // If step 1 failed before any UI mutation, surface the error directly.
                if completed == 0 {
                    throw error
                }
                let settled = try settledOutput(
                    afterActionOn: current,
                    previousID: metadata.id,
                    canDiffAgainstPrevious: fromCache,
                    screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: anyCoordinates),
                    options: options,
                    shouldAbort: isAborted
                )
                return ComputerUseCommandOutput(
                    text: "Batch stopped at step \(idx + 1)/\(steps.count) (\(step.opName)): \(error)\nCompleted \(completed)/\(steps.count) steps.\n\(settled.text)",
                    metadata: settled.metadata
                )
            }
        }

        try checkAbort()
        let settled = try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: anyCoordinates),
            options: options,
            shouldAbort: isAborted
        )
        return ComputerUseCommandOutput(
            text: "Completed \(completed)/\(steps.count) steps.\n\(settled.text)",
            metadata: settled.metadata
        )
    }

    private static func performTypeText(
        _ text: String,
        on node: RuntimeAXNode,
        in current: RuntimeAppSnapshot
    ) throws {
        let performType: () throws -> Void = {
            if cuIsAttributeSettable(node.element, name: kAXFocusedAttribute as String) {
                _ = AXUIElementSetAttributeValue(
                    node.element,
                    kAXFocusedAttribute as CFString,
                    kCFBooleanTrue
                )
            }

            let keyboard = BackgroundKeyboardDispatcher(targetPID: current.app.processIdentifier)
            try keyboard.typeText(text)
        }

        if node.frame != nil {
            try DaemonCursor.shared.runApproachThenAction(
                kind: .focusElement,
                target: overlayTarget(for: current),
                fallbackScreenPoint: overlayScreenPoint(for: node, in: current),
                fallbackWindowFrame: current.windowFrame,
                tracking: overlayTracking(for: node, in: current),
                nonBlocking: true,
                perform: performType
            )
        } else {
            try performType()
        }
    }

    private static func performSetValue(
        _ value: String,
        on node: RuntimeAXNode,
        in current: RuntimeAppSnapshot
    ) throws {
        let performSet: () throws -> Void = {
            let result = AXUIElementSetAttributeValue(
                node.element,
                kAXValueAttribute as CFString,
                value as CFString
            )
            guard result == .success else {
                throw UIElementError.axError(result, action: "setValue")
            }
        }

        if node.frame != nil {
            try DaemonCursor.shared.runApproachThenAction(
                kind: .focusElement,
                target: overlayTarget(for: current),
                fallbackScreenPoint: overlayScreenPoint(for: node, in: current),
                fallbackWindowFrame: current.windowFrame,
                tracking: overlayTracking(for: node, in: current),
                nonBlocking: true,
                perform: performSet
            )
        } else {
            try performSet()
        }
    }

    private static func performScroll(
        node: RuntimeAXNode,
        direction: String,
        pages: Int,
        in current: RuntimeAppSnapshot,
        interrupted: @escaping Interruption
    ) throws {
        guard (1 ... ComputerUseCLI.maxScrollPages).contains(pages) else {
            throw ComputerUseError.invalidArgument("pages must be an integer from 1 to \(ComputerUseCLI.maxScrollPages)")
        }
        let action = try resolveScrollAction(node: node, direction: direction)
        // One approach for all pages; each page waits on the main queue and stops at a takeover.
        try DaemonCursor.shared.runApproachThenAction(
            kind: .scroll(direction: direction),
            target: overlayTarget(for: current),
            fallbackScreenPoint: overlayScreenPoint(for: node, in: current),
            fallbackWindowFrame: current.windowFrame,
            tracking: overlayTracking(for: node, in: current),
            nonBlocking: true
        ) {
            for page in 0 ..< pages {
                if page > 0 { ActionOverlayRuntime.pump(for: 0.015) }
                if let error = interrupted() { throw error }
                let result = AXUIElementPerformAction(node.element, action as CFString)
                guard result == .success else {
                    throw UIElementError.axError(result, action: action)
                }
            }
        }
    }

    private static func performScrollAtLocalPoint(
        _ localPoint: CGPoint, direction: String, pages: Int, in snapshot: RuntimeAppSnapshot, interrupted: @escaping Interruption
    ) throws {
        try dispatchLocalMouse(kind: .scroll(direction: direction), localPoint: localPoint, in: snapshot, interrupted: interrupted) { dispatcher in
            try dispatcher.scroll(at: localPoint, direction: direction, pages: pages)
        }
    }

    private static func performSecondary(
        node: RuntimeAXNode,
        action: String,
        in current: RuntimeAppSnapshot,
        interrupted: @escaping Interruption
    ) throws {
        let rawAction = try resolveSecondaryAction(node: node, requestedAction: action)

        try DaemonCursor.shared.runApproachThenAction(
            kind: .secondaryAction,
            target: overlayTarget(for: current),
            fallbackScreenPoint: overlayScreenPoint(for: node, in: current),
            fallbackWindowFrame: current.windowFrame,
            tracking: overlayTracking(for: node, in: current),
            nonBlocking: true
        ) {
            if let error = interrupted() { throw error }
            let result = AXUIElementPerformAction(node.element, rawAction as CFString)
            guard result == .success else {
                throw UIElementError.axError(result, action: rawAction)
            }
        }
    }

    private static func performDrag(
        metadata: ComputerUseSnapshotMetadata,
        snapshot current: RuntimeAppSnapshot,
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        interrupted: @escaping Interruption
    ) throws {
        let fromLocal = try screenshotPointToWindowLocal(
            screenshotSize: metadata.screenshotSize,
            windowFrame: current.windowFrame,
            x: fromX,
            y: fromY
        )
        let toLocal = try screenshotPointToWindowLocal(
            screenshotSize: metadata.screenshotSize,
            windowFrame: current.windowFrame,
            x: toX,
            y: toY
        )

        let dispatcher = try mouseDispatcher(for: current, interrupted: interrupted)

        let startScreen = overlayScreenPointForLocalPoint(
            windowLocalPoint: fromLocal,
            windowFrame: current.windowFrame
        )
        let endScreen = overlayScreenPointForLocalPoint(
            windowLocalPoint: toLocal,
            windowFrame: current.windowFrame
        )
        var currentAnchor = fromLocal
        let target = overlayTarget(for: current)
        let tracking = windowLocalPointOverlayTracking(
            target: target,
            fallbackWindowFrame: current.windowFrame,
            currentWindowLocalPoint: { currentAnchor }
        )

        var handle: DragHandle?
        try DaemonCursor.shared.runApproachThenDrag(
            button: .left,
            target: target,
            startScreenPoint: startScreen,
            endScreenPoint: endScreen,
            fallbackWindowFrame: current.windowFrame,
            approachTracking: tracking,
            nonBlockingApproach: true,
            onDragDown: {
                currentAnchor = fromLocal
                handle = try dispatcher.startDrag(at: fromLocal, button: .left)
            },
            onDragMove: { screenPoint, _ in
                let local = translatedWindowLocalPoint(
                    fromAppKitScreenPoint: screenPoint,
                    windowFrame: current.windowFrame
                )
                currentAnchor = local
                try handle?.move(to: local)
            },
            onDragUp: { screenPoint in
                let local = dragReleaseLocalPoint(
                    releasedAt: screenPoint,
                    end: endScreen,
                    endLocal: toLocal,
                    windowFrame: current.windowFrame
                )
                currentAnchor = local
                try handle?.release(at: local)
            }
        )
    }

    private static func liveFocusedEditableNode(
        in current: RuntimeAppSnapshot,
        metadata: ComputerUseSnapshotMetadata
    ) throws -> RuntimeAXNode {
        if let focusedElement = cuAttribute(
            current.appElement,
            name: kAXFocusedUIElementAttribute as String
        ) as AXUIElement? {
            if var matched = current.nodes.first(where: { CFEqual($0.element, focusedElement) }) {
                if let liveFrame = cuFrame(matched.element) {
                    matched.frame = liveFrame
                }
                guard matched.isValueSettable || cuIsAttributeSettable(matched.element, name: kAXValueAttribute as String) else {
                    throw ComputerUseError.elementNotSettable(matched.index)
                }
                return matched
            }
            if cuIsAttributeSettable(focusedElement, name: kAXValueAttribute as String) {
                return RuntimeAXNode(
                    index: -1,
                    depth: 0,
                    element: focusedElement,
                    role: cuAttribute(focusedElement, name: kAXRoleAttribute as String) as String? ?? "AXUnknown",
                    subrole: "",
                    title: "",
                    value: nil,
                    help: "",
                    identifier: "",
                    url: nil,
                    enabled: true,
                    selected: nil,
                    expanded: nil,
                    focused: true,
                    frame: cuFrame(focusedElement),
                    actions: [],
                    isValueSettable: true,
                    valueTypeDescription: nil
                )
            }
        }
        let fresh = try ComputerUseCore.validateSnapshot(metadata)
        return try editableNode(in: fresh, metadata: metadata, explicitIndex: nil)
    }

    private static func screenshotPolicy(
        explicit: Bool?,
        preferScreenshot: Bool
    ) -> ScreenshotCapturePolicy {
        if let explicit {
            return explicit ? .always : .never
        }
        return .auto(prefer: preferScreenshot)
    }

    static func shouldUseAXPress(
        node: RuntimeAXNode,
        button: MouseButton,
        clicks: Int,
        modifiers: [String]
    ) -> Bool {
        guard button == .left, clicks == 1, modifiers.isEmpty else { return false }
        guard node.role != kAXTextFieldRole as String, node.role != kAXTextAreaRole as String else { return false }
        return node.actions.contains(where: { $0 == kAXPressAction as String || $0 == kAXConfirmAction as String })
    }

    private static func nodeCenterLocalPoint(_ node: RuntimeAXNode, in snapshot: RuntimeAppSnapshot) throws -> CGPoint {
        guard let frame = node.frame else { throw ComputerUseError.elementFrameUnavailable(node.index) }
        return translatedWindowLocalPoint(screenPoint: CGPoint(x: frame.midX, y: frame.midY), windowFrame: snapshot.windowFrame)
    }

    private static func click(
        node: RuntimeAXNode,
        in snapshot: RuntimeAppSnapshot,
        button: MouseButton = .left,
        clicks: Int = 1,
        modifiers: [String] = [],
        interrupted: @escaping Interruption
    ) throws {
        if shouldUseAXPress(node: node, button: button, clicks: clicks, modifiers: modifiers),
           let pressLikeAction = node.actions.first(where: { $0 == kAXPressAction as String || $0 == kAXConfirmAction as String })
        {
            try DaemonCursor.shared.runApproachThenAction(
                kind: .accessibilityAction,
                target: overlayTarget(for: snapshot),
                fallbackScreenPoint: overlayScreenPoint(for: node, in: snapshot),
                fallbackWindowFrame: snapshot.windowFrame,
                tracking: overlayTracking(for: node, in: snapshot),
                nonBlocking: true
            ) {
                if let error = interrupted() { throw error }
                let result = AXUIElementPerformAction(node.element, pressLikeAction as CFString)
                guard result == .success else {
                    throw UIElementError.axError(result, action: pressLikeAction)
                }
            }
            return
        }

        let localPoint = try nodeCenterLocalPoint(node, in: snapshot)
        try clickAtLocalPoint(localPoint, in: snapshot, button: button, clicks: clicks, modifiers: modifiers, interrupted: interrupted)
    }

    /// Where a drag lets go, in window-local points: the requested end, or where the cursor got to when it stopped
    /// part way (a takeover), never a jump to the end.
    nonisolated static func dragReleaseLocalPoint(releasedAt screenPoint: CGPoint, end endScreen: CGPoint, endLocal: CGPoint, windowFrame: CGRect) -> CGPoint {
        screenPoint == endScreen
            ? endLocal
            : translatedWindowLocalPoint(fromAppKitScreenPoint: screenPoint, windowFrame: windowFrame)
    }

    /// Says why input must stop, or nil to go on.
    public typealias Interruption = () -> ComputerUseError?

    /// The check for input, taken once where a command comes in and handed down to every step of it: it stops the
    /// command once the user stops, pauses, or takes control, and also when a pause or takeover came and went since
    /// the command came in.
    public static func interruptionCheck(since generation: UInt64 = SessionRegistry.shared.takeoverGeneration) -> Interruption {
        let registry = SessionRegistry.shared
        return {
            if registry.stoppedByUser { return .stoppedByUser }
            if registry.isPausedByUser { return .pausedByUser(registry.currentPauseMessage) }
            if registry.takeoverGeneration != generation { return .pausedByUser(SessionRegistry.pausedByUserMessage) }
            return nil
        }
    }

    private static func mouseDispatcher(
        for snapshot: RuntimeAppSnapshot, modifiers: [String] = [], interrupted: @escaping Interruption
    ) throws -> BackgroundMouseDispatcher {
        var dispatcher = BackgroundMouseDispatcher(
            targetPID: snapshot.app.processIdentifier,
            windowNumber: snapshot.windowID,
            windowLayer: snapshot.windowLayer,
            windowFrame: snapshot.windowFrame,
            modifierFlags: try BackgroundMouseDispatcher.parseModifierFlags(modifiers)
        )
        dispatcher.skipPrimerWhenFrontmostFocused = true
        dispatcher.interruption = { interrupted() }
        return dispatcher
    }

    private static func dispatchLocalMouse(
        kind: ActionOverlayKind,
        localPoint: CGPoint,
        in snapshot: RuntimeAppSnapshot,
        modifiers: [String] = [],
        interrupted: @escaping Interruption,
        perform: (BackgroundMouseDispatcher) throws -> Void
    ) throws {
        let dispatcher = try mouseDispatcher(for: snapshot, modifiers: modifiers, interrupted: interrupted)
        let target = overlayTarget(for: snapshot)
        try DaemonCursor.shared.runApproachThenAction(
            kind: kind,
            target: target,
            fallbackScreenPoint: overlayScreenPointForLocalPoint(windowLocalPoint: localPoint, windowFrame: snapshot.windowFrame),
            fallbackWindowFrame: snapshot.windowFrame,
            tracking: windowLocalPointOverlayTracking(target: target, fallbackWindowFrame: snapshot.windowFrame, currentWindowLocalPoint: { localPoint }),
            nonBlocking: true
        ) {
            try perform(dispatcher)
        }
    }

    private static func clickAtLocalPoint(
        _ localPoint: CGPoint,
        in snapshot: RuntimeAppSnapshot,
        button: MouseButton = .left,
        clicks: Int = 1,
        modifiers: [String] = [],
        interrupted: @escaping Interruption
    ) throws {
        try dispatchLocalMouse(
            kind: .click(button: button, clicks: clicks), localPoint: localPoint, in: snapshot, modifiers: modifiers, interrupted: interrupted
        ) {
            try $0.click(at: localPoint, button: button, clicks: clicks)
        }
    }

    private static func hoverAtLocalPoint(_ localPoint: CGPoint, in snapshot: RuntimeAppSnapshot, interrupted: @escaping Interruption) throws {
        try dispatchLocalMouse(kind: .hover, localPoint: localPoint, in: snapshot, interrupted: interrupted) {
            try $0.hover(at: localPoint)
        }
    }

    private static func editableNode(
        in snapshot: RuntimeAppSnapshot,
        metadata: ComputerUseSnapshotMetadata,
        explicitIndex: Int?
    ) throws -> RuntimeAXNode {
        if let explicitIndex {
            let node = try ComputerUseCore.resolveCachedElement(
                cachedIndex: explicitIndex,
                metadata: metadata,
                fresh: snapshot
            )
            guard node.isValueSettable else {
                throw ComputerUseError.elementNotSettable(explicitIndex)
            }
            return node
        }

        guard let focusedIndex = snapshot.focusedElementIndex else {
            throw ComputerUseError.focusedElementUnavailable
        }
        let focused = try snapshot.node(index: focusedIndex)
        guard focused.isValueSettable else {
            throw ComputerUseError.elementNotSettable(focusedIndex)
        }
        return focused
    }

    private static func screenshotPointToWindowLocal(
        screenshotSize: CGSizeCodable?,
        windowFrame: CGRect,
        x: Double,
        y: Double
    ) throws -> CGPoint {
        guard let screenshotSize = screenshotSize?.cgSize else {
            throw ComputerUseError.coordinateActionRequiresScreenshot
        }

        return windowLocalPoint(
            fromScreenshotPixel: CGPoint(x: x, y: y),
            screenshotSize: screenshotSize,
            windowFrame: windowFrame
        )
    }

    private static func resolveScrollAction(
        node: RuntimeAXNode,
        direction: String
    ) throws -> String {
        // Only the element's own page or line scroll for exactly this direction: no partial name matches.
        guard ComputerUseCLI.scrollDirections.contains(direction) else {
            throw ComputerUseError.invalidArgument("direction must be up, down, left, or right")
        }
        let name = direction.prefix(1).uppercased() + direction.dropFirst()
        for candidate in ["AXScroll\(name)ByPage", "AXScroll\(name)ByLine"] where node.actions.contains(candidate) {
            return candidate
        }
        throw ComputerUseError.elementNotScrollable(node.index)
    }

    private static func resolveSecondaryAction(
        node: RuntimeAXNode,
        requestedAction: String
    ) throws -> String {
        if let raw = node.actions.first(where: {
            $0.caseInsensitiveCompare(requestedAction) == .orderedSame
        }) {
            return raw
        }

        if let display = node.actions.first(where: {
            displayName(forAction: $0).caseInsensitiveCompare(requestedAction) == .orderedSame
        }) {
            return display
        }

        throw ComputerUseError.secondaryActionNotFound(
            elementIndex: node.index,
            action: requestedAction
        )
    }

    private static func overlayTarget(for snapshot: RuntimeAppSnapshot) -> ActionOverlayTarget {
        ActionOverlayTarget(
            windowNumber: snapshot.windowID,
            windowLayer: snapshot.windowLayer
        )
    }

    private static func overlayScreenPoint(
        for node: RuntimeAXNode,
        in snapshot: RuntimeAppSnapshot
    ) -> CGPoint {
        if let frame = node.frame {
            return overlayScreenPointForAXFrame(frame)
        }

        return overlayScreenPointForAXFrame(snapshot.windowFrame)
    }

    private static func overlayTracking(
        for node: RuntimeAXNode,
        in snapshot: RuntimeAppSnapshot
    ) -> ActionOverlayTracking {
        let fallbackFrame = node.frame ?? snapshot.windowFrame
        let overlayTarget = overlayTarget(for: snapshot)

        return axFrameOverlayTracking(
            target: overlayTarget,
            fallbackWindowFrame: snapshot.windowFrame,
            fallbackFrame: fallbackFrame
        ) {
            actionOverlayAXFrame(of: node.element) ?? actionOverlayAXFrame(of: snapshot.windowElement)
        }
    }

    private static func settledOutput(
        afterActionOn snapshot: RuntimeAppSnapshot,
        previousID: String,
        canDiffAgainstPrevious: Bool,
        screenshotPolicy: ScreenshotCapturePolicy,
        options: ComputerUseOutputOptions,
        fastSinglePassWhenChanged: Bool = false,
        shouldAbort: (() -> Bool)? = nil
    ) throws -> ComputerUseCommandOutput {
        let updated = try ComputerUseCore.captureSettledSnapshot(
            afterActionOn: snapshot,
            screenshotPolicy: screenshotPolicy,
            fastSinglePassWhenChanged: fastSinglePassWhenChanged,
            shouldAbort: shouldAbort
        )
        return try ComputerUseCore.persistAndFormat(
            snapshot: updated,
            diffAgainst: canDiffAgainstPrevious ? snapshot : nil,
            previousID: previousID,
            forceFull: options.full,
            includeHelp: options.includeHelp
        )
    }
}
