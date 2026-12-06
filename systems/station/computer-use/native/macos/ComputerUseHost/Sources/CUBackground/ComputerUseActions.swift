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
        return try ComputerUseCore.persistAndFormat(snapshot: snapshot, forceFull: true)
    }

    public static func recaptureMigratedSnapshot(
        matching metadata: ComputerUseSnapshotMetadata
    ) throws -> ComputerUseCommandOutput {
        let policy: ScreenshotCapturePolicy = metadata.screenshotPath != nil
            ? .always
            : .auto(prefer: false)
        let snapshot = try ComputerUseCore.recaptureMigratedSnapshot(
            metadata: metadata,
            screenshotPolicy: policy
        )
        return try ComputerUseCore.persistAndFormat(snapshot: snapshot, forceFull: true)
    }

    public static func listApps() -> ComputerUseCommandOutput {
        let lines = ComputerUseCore.listRunningApps().map { app in
            "\(app.name) — \(app.bundleID) [running\(app.isActive ? ", active" : "")]"
        }
        return ComputerUseCommandOutput(text: lines.joined(separator: "\n"))
    }

    public static func click(
        snapshotID: String,
        elementIndex: Int?,
        x: Double?,
        y: Double?,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
        let metadata: ComputerUseSnapshotMetadata
        let current: RuntimeAppSnapshot
        let usedCoordinates: Bool
        let fromCache: Bool

        if let elementIndex {
            let resolved = try ComputerUseCore.resolveActionElement(
                snapshotID: snapshotID,
                elementIndex: elementIndex
            )
            metadata = resolved.metadata
            current = resolved.snapshot
            fromCache = resolved.fromCache
            usedCoordinates = false
            try click(node: resolved.node, in: current)
        } else if let x, let y {
            let resolved = try ComputerUseCore.resolveLiveSnapshot(
                snapshotID: snapshotID,
                requireStableFrame: true
            )
            metadata = resolved.metadata
            current = resolved.snapshot
            fromCache = resolved.fromCache
            usedCoordinates = true
            let point = try screenshotPointToWindowLocal(
                screenshotSize: metadata.screenshotSize,
                windowFrame: current.windowFrame,
                x: x,
                y: y
            )
            try clickAtLocalPoint(point, in: current)
        } else {
            throw ComputerUseError.invalidArgument("click requires either --element-index or --x/--y")
        }

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: usedCoordinates),
            forceFull: options.full
        )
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
            guard resolved.node.isValueSettable else {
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
            forceFull: options.full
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
        guard node.isValueSettable else {
            throw ComputerUseError.elementNotSettable(elementIndex)
        }

        try performSetValue(value, on: node, in: current)

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: false),
            forceFull: options.full,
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
            forceFull: options.full
        )
    }

    public static func scroll(
        snapshotID: String,
        elementIndex: Int,
        direction: String,
        pages: Int,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
        let (metadata, current, node, fromCache) = try ComputerUseCore.resolveActionElement(
            snapshotID: snapshotID,
            elementIndex: elementIndex
        )
        try performScroll(node: node, direction: direction, pages: pages, in: current)

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: false),
            forceFull: options.full
        )
    }

    public static func performSecondaryAction(
        snapshotID: String,
        elementIndex: Int,
        action: String,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
        let (metadata, current, node, fromCache) = try ComputerUseCore.resolveActionElement(
            snapshotID: snapshotID,
            elementIndex: elementIndex
        )
        try performSecondary(node: node, action: action, in: current)

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: false),
            forceFull: options.full
        )
    }

    public static func drag(
        snapshotID: String,
        fromX: Double,
        fromY: Double,
        toX: Double,
        toY: Double,
        options: ComputerUseOutputOptions = .init()
    ) throws -> ComputerUseCommandOutput {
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
            toY: toY
        )

        return try settledOutput(
            afterActionOn: current,
            previousID: metadata.id,
            canDiffAgainstPrevious: fromCache,
            screenshotPolicy: screenshotPolicy(explicit: options.screenshot, preferScreenshot: true),
            forceFull: options.full
        )
    }

    /// Executes up to `ComputerUseCLI.maxBatchSteps` sequential background steps
    /// against `snapshotID` without intermediate AX tree walks, settling once at
    /// the end (or on mid-batch failure after at least one step mutated UI).
    public static func actions(
        snapshotID: String,
        steps: [ComputerUseBatchStep],
        options: ComputerUseOutputOptions = .init(),
        shouldAbort: (() -> Bool)? = nil
    ) throws -> ComputerUseCommandOutput {
        guard !steps.isEmpty else {
            throw ComputerUseError.invalidArgument("actions requires at least one step")
        }
        func abortError() -> ComputerUseError {
            if SessionRegistry.shared.isPausedByUser {
                return .pausedByUser(SessionRegistry.shared.currentPauseMessage)
            }
            return .stoppedByUser
        }

        if shouldAbort?() == true {
            throw abortError()
        }
        let anyCoordinates = steps.contains(where: \.usesCoordinates)
        let (metadata, initialCurrent, fromCache) = try ComputerUseCore.resolveLiveSnapshot(
            snapshotID: snapshotID,
            requireStableFrame: anyCoordinates
        )
        var current = initialCurrent

        func checkAbort() throws {
            if shouldAbort?() == true {
                throw abortError()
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
                switch step {
                case let .click(elementIndex, x, y):
                    if let elementIndex {
                        let node = try resolveBatchNode(elementIndex)
                        try click(node: node, in: current)
                    } else if let x, let y {
                        let point = try screenshotPointToWindowLocal(
                            screenshotSize: metadata.screenshotSize,
                            windowFrame: current.windowFrame,
                            x: x,
                            y: y
                        )
                        try clickAtLocalPoint(point, in: current)
                    } else {
                        throw ComputerUseError.invalidArgument("click requires element_index or x/y")
                    }
                    previousWasClick = true

                case let .typeText(text, elementIndex):
                    if previousWasClick && elementIndex == nil {
                        try pumpCheckingAbort(duration: 0.02)
                    }
                    let node: RuntimeAXNode
                    if let elementIndex {
                        let resolved = try resolveBatchNode(elementIndex)
                        guard resolved.isValueSettable else {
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
                    guard node.isValueSettable else {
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

                case let .scroll(elementIndex, direction, pages):
                    let node = try resolveBatchNode(elementIndex)
                    try performScroll(node: node, direction: direction, pages: pages, in: current)
                    previousWasClick = false

                case let .performSecondaryAction(elementIndex, action):
                    let node = try resolveBatchNode(elementIndex)
                    try performSecondary(node: node, action: action, in: current)
                    previousWasClick = false

                case let .drag(fromX, fromY, toX, toY):
                    try performDrag(
                        metadata: metadata,
                        snapshot: current,
                        fromX: fromX,
                        fromY: fromY,
                        toX: toX,
                        toY: toY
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
                if shouldAbort?() == true {
                    throw abortError()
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
                    forceFull: options.full,
                    shouldAbort: shouldAbort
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
            forceFull: options.full,
            shouldAbort: shouldAbort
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
        in current: RuntimeAppSnapshot
    ) throws {
        let action = try resolveScrollAction(node: node, direction: direction)
        let overlayPoint = overlayScreenPoint(for: node, in: current)
        let target = overlayTarget(for: current)
        let tracking = overlayTracking(for: node, in: current)

        for _ in 0 ..< max(1, pages) {
            try DaemonCursor.shared.runApproachThenAction(
                kind: .scroll(direction: direction),
                target: target,
                fallbackScreenPoint: overlayPoint,
                fallbackWindowFrame: current.windowFrame,
                tracking: tracking,
                nonBlocking: true
            ) {
                let result = AXUIElementPerformAction(node.element, action as CFString)
                guard result == .success else {
                    throw UIElementError.axError(result, action: action)
                }
            }
        }
    }

    private static func performSecondary(
        node: RuntimeAXNode,
        action: String,
        in current: RuntimeAppSnapshot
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
        toY: Double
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

        let dispatcher = BackgroundMouseDispatcher(
            targetPID: current.app.processIdentifier,
            windowNumber: current.windowID,
            windowLayer: current.windowLayer,
            windowFrame: current.windowFrame,
            modifierFlags: []
        )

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
            onDragUp: { _ in
                currentAnchor = toLocal
                try handle?.release(at: toLocal)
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

    private static func click(
        node: RuntimeAXNode,
        in snapshot: RuntimeAppSnapshot
    ) throws {
        let pressLikeAction = node.actions.first(where: { action in
            action == kAXPressAction as String || action == kAXConfirmAction as String
        })

        if let pressLikeAction,
           node.role != kAXTextFieldRole as String,
           node.role != kAXTextAreaRole as String
        {
            try DaemonCursor.shared.runApproachThenAction(
                kind: .accessibilityAction,
                target: overlayTarget(for: snapshot),
                fallbackScreenPoint: overlayScreenPoint(for: node, in: snapshot),
                fallbackWindowFrame: snapshot.windowFrame,
                tracking: overlayTracking(for: node, in: snapshot),
                nonBlocking: true
            ) {
                let result = AXUIElementPerformAction(node.element, pressLikeAction as CFString)
                guard result == .success else {
                    throw UIElementError.axError(result, action: pressLikeAction)
                }
            }
            return
        }

        guard let frame = node.frame else {
            throw ComputerUseError.elementFrameUnavailable(node.index)
        }

        let screenPoint = CGPoint(x: frame.midX, y: frame.midY)
        let localPoint = translatedWindowLocalPoint(
            screenPoint: screenPoint,
            windowFrame: snapshot.windowFrame
        )
        try clickAtLocalPoint(localPoint, in: snapshot)
    }

    private static func clickAtLocalPoint(
        _ localPoint: CGPoint,
        in snapshot: RuntimeAppSnapshot
    ) throws {
        let dispatcher = BackgroundMouseDispatcher(
            targetPID: snapshot.app.processIdentifier,
            windowNumber: snapshot.windowID,
            windowLayer: snapshot.windowLayer,
            windowFrame: snapshot.windowFrame,
            modifierFlags: []
        )
        let overlayPoint = overlayScreenPointForLocalPoint(
            windowLocalPoint: localPoint,
            windowFrame: snapshot.windowFrame
        )
        let target = overlayTarget(for: snapshot)
        let tracking = windowLocalPointOverlayTracking(
            target: target,
            fallbackWindowFrame: snapshot.windowFrame,
            currentWindowLocalPoint: { localPoint }
        )

        try DaemonCursor.shared.runApproachThenAction(
            kind: .click(button: .left),
            target: target,
            fallbackScreenPoint: overlayPoint,
            fallbackWindowFrame: snapshot.windowFrame,
            tracking: tracking,
            nonBlocking: true
        ) {
            try dispatcher.click(at: localPoint)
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
        let canonical = direction.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let matchingActions = node.actions.filter { action in
            let display = displayName(forAction: action).lowercased()
            return display.contains("scroll") && display.contains(canonical)
        }

        if let pageAction = matchingActions.first(where: { $0.localizedCaseInsensitiveContains("Page") }) {
            return pageAction
        }
        if let first = matchingActions.first {
            return first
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
        forceFull: Bool,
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
            forceFull: forceFull
        )
    }
}
