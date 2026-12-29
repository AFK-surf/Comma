import AppKit
import ApplicationServices
import AudioToolbox
import CoreAudio
import CUShared
import Darwin
import Foundation
import ImageIO
import IOKit
import IOKit.hidsystem
public enum LiveControlPrivacyPolicy {
    private static let ownNames: Set<String> = ["comma", "quickchathost", "commacomputerusedaemon", "proactivefilecardhost",
                                                "notchhost", "commamenubarhost", "comma quick chat", "comma computer use"]
    private static let vaultNames: Set<String> = ["1password", "bitwarden", "passwords", "keychain access", "system settings", "lastpass", "dashlane", "keepassxc"]
    private static let sensitiveIDs = Set(ProactivitySensor.builtInBlockedBundleIds.map { $0.lowercased() })
    private static let vaultRoots = ["com.1password", "com.bitwarden", "com.lastpass", "com.dashlane", "org.keepassxc"]
    private static func normalized(_ value: String?) -> String { value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "" }

    public static func isSensitiveVaultApp(bundleID: String?, appName: String? = nil) -> Bool {
        let id = normalized(bundleID)
        return sensitiveIDs.contains(id) || id.hasPrefix("com.agilebits.onepassword") || vaultNames.contains(normalized(appName))
            || id == "com.apple.securityagent" || id.contains(".com.1password.") || id.contains(".com.agilebits.onepassword")
            || vaultRoots.contains { id == $0 || id.hasPrefix($0 + ".") }
    }
    public static func shouldExclude(bundleID: String?, appName: String? = nil) -> Bool {
        let id = normalized(bundleID)
        return isSensitiveVaultApp(bundleID: id, appName: appName) || ownNames.contains(id) || ownNames.contains(normalized(appName))
            || id == "surf.comma" || id.hasPrefix(ProactivitySensor.ownBundleIdPrefix) || id == "com.comma" || id.hasPrefix("com.comma.")
    }
}

public struct LiveControlWindowInfo: Sendable, Equatable {
    public let windowID: Int, pid: pid_t, appName: String, bundleID: String, bounds: CGRect, windowLayer: Int
    var isExcluded: Bool { LiveControlPrivacyPolicy.shouldExclude(bundleID: bundleID, appName: appName) }
    public init(windowID: Int, pid: pid_t, appName: String, bundleID: String, bounds: CGRect, windowLayer: Int = 0) {
        self.windowID = windowID; self.pid = pid; self.appName = appName; self.bundleID = bundleID; self.bounds = bounds; self.windowLayer = windowLayer
    }
}
public struct LiveControlFrameRequest: Sendable, Equatable {
    public var crop: String, maxWidth: Int, quality: Double, zoomRect: CGRect?, minFrameSeq: UInt64?, minCaptureTsMs: Int64?, waitTimeoutMs: Int, axBaseSeq: UInt64?
    public var idleGraceMs: Int = 0
    public init(crop: String = "active_window", maxWidth: Int = 1280, quality: Double = 0.75, zoomRect: CGRect? = nil,
                minFrameSeq: UInt64? = nil, minCaptureTsMs: Int64? = nil, waitTimeoutMs: Int = 250, axBaseSeq: UInt64? = nil, idleGraceMs: Int = 0) {
        self.idleGraceMs = idleGraceMs
        self.crop = crop; self.maxWidth = min(2560, max(160, maxWidth)); self.quality = min(1.0, max(0.1, quality)); self.axBaseSeq = axBaseSeq
        self.zoomRect = zoomRect; self.minFrameSeq = minFrameSeq; self.minCaptureTsMs = minCaptureTsMs; self.waitTimeoutMs = min(1000, max(0, waitTimeoutMs))
    }
}
public struct LiveControlFrame: Sendable, Equatable {
    public let jpegData: Data, imageWidth: Int, imageHeight: Int, captureTsMs: Int64, frameSeq: UInt64, displayID: UInt32, cropOriginPt: CGPoint, cropSizePt: CGSize
    public var geomGen: Int, activeWindow: LiveControlWindowInfo?, cursorPt: CGPoint?, ax: LiveControlAXPayload?
    public init(jpegData: Data, imageWidth: Int, imageHeight: Int, captureTsMs: Int64, frameSeq: UInt64, displayID: UInt32 = 0,
                cropOriginPt: CGPoint, cropSizePt: CGSize, geomGen: Int = 1, activeWindow: LiveControlWindowInfo? = nil,
                cursorPt: CGPoint? = nil, ax: LiveControlAXPayload? = nil) {
        self.jpegData = jpegData; self.imageWidth = imageWidth; self.imageHeight = imageHeight; self.captureTsMs = captureTsMs; self.frameSeq = frameSeq
        self.displayID = displayID; self.cropOriginPt = cropOriginPt; self.cropSizePt = cropSizePt
        self.geomGen = geomGen; self.activeWindow = activeWindow; self.cursorPt = cursorPt; self.ax = ax
    }
}
public enum LiveControlFrameResult: Sendable, Equatable { case frame(LiveControlFrame); case rejected(reason: String) }
public struct LiveControlAXCandidate: Sendable, Equatable {
    public let role: String, label: String, frame: CGRect, interactive: Bool, windowID: Int?, ambiguous: Bool
    public init(role: String, label: String, frame: CGRect, interactive: Bool, windowID: Int? = nil, ambiguous: Bool = false) {
        self.role = role; self.label = label; self.frame = frame; self.interactive = interactive; self.windowID = windowID; self.ambiguous = ambiguous
    }
    public var center: CGPoint { CGPoint(x: frame.midX, y: frame.midY) }
}
public struct LiveControlSnappedAX: Sendable, Equatable {
    public let role: String, label: String, pt: CGPoint
    public init(role: String, label: String, pt: CGPoint) { self.role = role; self.label = label; self.pt = pt }
}
public enum LiveControlWaitCondition: String, Sendable, Equatable {
    case screenChanged = "screen_changed"
    case axContains = "ax_contains"
    case axAbsent = "ax_absent"
}
public enum LiveControlAction: Sendable, Equatable {
    case click(x: Double, y: Double, button: MouseButton, clicks: Int)
    case point(x: Double, y: Double)
    case drag(x: Double, y: Double, x2: Double, y2: Double)
    case scroll(x: Double, y: Double, dx: Int32, dy: Int32); case type(x: Double?, y: Double?, text: String, submit: Bool)
    case key(String, repeatCount: Int = 1); case openApp(String); case openURL(String); case system(action: String, value: Int?)
    case wait(ms: Int); case waitUntil(condition: LiveControlWaitCondition, text: String?, timeoutMs: Int)
    case batch([LiveControlAction]); case invalid(String)
    var isWindowScoped: Bool {
        switch self {
        case .click, .point, .drag, .scroll, .type, .key: true
        case let .batch(steps): steps.first?.isWindowScoped ?? false
        default: false
        }
    }
    public static let validSystemActions: Set<String> = [
        "volume_up", "volume_down", "mute", "unmute", "set_volume",
        "brightness_up", "brightness_down", "play_pause", "next_track", "previous_track",
    ]
    public static func isValidSystem(_ action: String, value: Int?) -> Bool {
        guard validSystemActions.contains(action) else { return false }
        return action == "set_volume" ? (value.map { (0...100).contains($0) } ?? false) : value == nil
    }
}
public struct LiveControlActionRequest: Sendable, Equatable {
    public let actionID: String, action: LiveControlAction, expectedFrameSeq: UInt64?, expectedGeomGen: Int?
    public let anchorWindowID: Int?, anchorWindowBounds: CGRect?, returnFrameAfterMs: Int?, axBaseSeq: UInt64?
    public init(actionID: String, action: LiveControlAction, expectedFrameSeq: UInt64? = nil, expectedGeomGen: Int? = nil,
                anchorWindowID: Int? = nil, anchorWindowBounds: CGRect? = nil, returnFrameAfterMs: Int? = nil, axBaseSeq: UInt64? = nil) {
        self.actionID = actionID; self.action = action; self.expectedFrameSeq = expectedFrameSeq; self.expectedGeomGen = expectedGeomGen
        self.anchorWindowID = anchorWindowID; self.anchorWindowBounds = anchorWindowBounds
        self.returnFrameAfterMs = returnFrameAfterMs; self.axBaseSeq = axBaseSeq
    }
}
public enum LiveControlOutcome: String, Sendable, Equatable { case posted, rejected, unknown }
public struct LiveControlActionReceipt: Sendable, Equatable {
    public let actionID: String, outcome: LiveControlOutcome, reason: String?, snappedAX: LiveControlSnappedAX?
    public let cursorPt: CGPoint?, postActionTsMs: Int64?, elapsedMs: Int64, nextFrame: LiveControlFrame?, effectChanged: Bool?
    public let completedSteps: Int?, totalSteps: Int?
    public init(
        actionID: String, outcome: LiveControlOutcome, reason: String?, snappedAX: LiveControlSnappedAX?,
        cursorPt: CGPoint?, postActionTsMs: Int64?, elapsedMs: Int64, nextFrame: LiveControlFrame?, effectChanged: Bool? = nil,
        completedSteps: Int? = nil, totalSteps: Int? = nil
    ) {
        self.actionID = actionID; self.outcome = outcome; self.reason = reason; self.snappedAX = snappedAX
        self.cursorPt = cursorPt; self.postActionTsMs = postActionTsMs; self.elapsedMs = elapsedMs
        self.nextFrame = nextFrame; self.effectChanged = effectChanged
        self.completedSteps = completedSteps; self.totalSteps = totalSteps
    }
}
public struct LiveControlRejectedError: Error, Sendable { public let reason: String; public init(_ reason: String) { self.reason = reason } }
public struct LiveControlPartialExecutionError: Error, Sendable { public let reason: String; public init(_ reason: String) { self.reason = reason } }
public protocol LiveControlFrameSource: Sendable {
    func captureFrame(cropRect: CGRect, maxWidth: Int, quality: Double, minFrameSeq: UInt64?, minCaptureTsMs: Int64?, timeoutMs: Int, idleGraceMs: Int) async throws -> LiveControlFrame
    func stopCapture()
    func warmUp(cropRect: CGRect, maxWidth: Int) async
    var latestFrameSeq: UInt64 { get }
    var captureClockMs: Int64? { get }
    func sampleObservedPatch(around screenPt: CGPoint, size: Int) -> [UInt8]?
    func compareObservedAndLatestPatch(observedPt: CGPoint, currentPt: CGPoint) -> Double?
    func invalidateObservedPatch()
}
public extension LiveControlFrameSource {
    func warmUp(cropRect: CGRect, maxWidth: Int) async {}
    var latestFrameSeq: UInt64 { 0 }
    var captureClockMs: Int64? { nil }
    func sampleObservedPatch(around screenPt: CGPoint, size: Int) -> [UInt8]? { nil }
    func compareObservedAndLatestPatch(observedPt: CGPoint, currentPt: CGPoint) -> Double? { nil }
    func invalidateObservedPatch() {}
}
public enum LiveControlWindowHit: Sendable, Equatable { case window(LiveControlWindowInfo), blockedVault, none }
public protocol LiveControlWindowResolver: Sendable {
    func activeWindow() -> LiveControlWindowInfo?; func window(id: Int) -> LiveControlWindowInfo?
    func displayBounds(containing rect: CGRect?) -> CGRect; func currentGeomGen() -> Int
    func displayID(containing rect: CGRect?) -> UInt32
    func windowAt(point: CGPoint) -> LiveControlWindowHit
    func visibleWindows() -> [LiveControlWindowInfo]
}
public extension LiveControlWindowResolver {
    func visibleWindows() -> [LiveControlWindowInfo] { activeWindow().map { [$0] } ?? [] }
    func windowAt(point: CGPoint) -> LiveControlWindowHit {
        guard let w = activeWindow(), w.bounds.contains(point) else { return .none }
        if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: w.bundleID, appName: w.appName) { return .blockedVault }
        return w.isExcluded ? .none : .window(w)
    }
    func displayID(containing rect: CGRect?) -> UInt32 { LiveControlMacAdapters.captureDisplay(containing: rect).id }
}
public protocol LiveControlAXSnapper: Sendable { func elementAt(point: CGPoint, timeoutMs: Int) -> LiveControlAXCandidate? }
public protocol LiveControlInputSink: Sendable {
    func click(window: LiveControlWindowInfo, point: CGPoint, button: MouseButton, clicks: Int, shouldContinue: @escaping () -> String?) throws
    func drag(window: LiveControlWindowInfo, from: CGPoint, to: CGPoint, shouldContinue: @escaping () -> String?) throws
    func scroll(window: LiveControlWindowInfo, point: CGPoint, dx: Int32, dy: Int32, shouldContinue: @escaping () -> String?) throws
    func typeText(window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool, shouldContinue: @escaping () -> String?) throws
    func typeText(
        window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool,
        shouldContinue: @escaping () -> String?, verifyFocus: (() -> String?)?
    ) throws
    func pressKey(window: LiveControlWindowInfo, combo: String, shouldContinue: @escaping () -> String?) throws
    func openApp(_ nameOrBundle: String) throws; func openURL(_ url: URL) throws
    func openApp(_ nameOrBundle: String, shouldContinue: @escaping () -> String?) throws
    func openURL(_ url: URL, shouldContinue: @escaping () -> String?) throws
    func performSystemAction(action: String, value: Int?, shouldContinue: @escaping () -> String?) throws
    func cleanupOnStop()
}
public extension LiveControlInputSink {
    func cleanupOnStop() {}
    func typeText(
        window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool,
        shouldContinue: @escaping () -> String?, verifyFocus: (() -> String?)?
    ) throws {
        try typeText(window: window, point: point, text: text, submit: submit, shouldContinue: shouldContinue)
    }
    func openApp(_ nameOrBundle: String, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        try openApp(nameOrBundle)
    }
    func openURL(_ url: URL, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        try openURL(url)
    }
    func performSystemAction(action: String, value: Int?, shouldContinue: @escaping () -> String?) throws {
        throw LiveControlRejectedError("unsupported_action")
    }
}
public protocol LiveControlCursorSink: Sendable {
    func glide(to point: CGPoint, kind: ActionOverlayKind, window: LiveControlWindowInfo?)
    func drag(from: CGPoint, to: CGPoint, window: LiveControlWindowInfo?)
    func currentPoint() -> CGPoint?
    func reset()
}
public extension LiveControlCursorSink {
    func glide(to point: CGPoint, window: LiveControlWindowInfo?) {
        glide(to: point, kind: .click(button: .left, clicks: 1), window: window)
    }
    func drag(from: CGPoint, to: CGPoint, window: LiveControlWindowInfo?) {
        glide(to: to, kind: .drag(button: .left), window: window)
    }
}
public protocol LiveControlClock: Sendable { func nowMs() -> Int64; func sleep(ms: Int) async }
public final class LiveControlExecutor: @unchecked Sendable {
    private struct ObservedFrame {
        let frameSeq: UInt64, geomGen: Int, resolverGeomGen: Int, displayID: UInt32
        let activeWindow: LiveControlWindowInfo?, cropRect: CGRect, visibleWindows: [LiveControlWindowInfo], ax: LiveControlAXPayload?, jpegData: Data
    }
    private struct GeomKey: Equatable {
        let resolverGen: Int, displayID: UInt32, x: Int, y: Int, w: Int, h: Int
        let winID: Int?, winPID: pid_t?, wx: Int, wy: Int, ww: Int, wh: Int
    }
    private static let idempotencyCapacity = 64, snapRadiusPt: CGFloat = 12, highResWidthPt: CGFloat = 1600, maxDrift: CGFloat = 0.25
    private static let maxPatchDriftMAD: Double = 36.0, minEffectMAD: Double = 6.0, patchSize = 16, ocrCooldownMs: Int64 = 5_000
    public static func patchMAD(_ a: [UInt8], _ b: [UInt8]) -> Double? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        var sum = 0
        for i in 0 ..< a.count { sum += abs(Int(a[i]) - Int(b[i])) }
        return Double(sum) / Double(a.count)
    }
    private static func didAXChange(before: LiveControlAXPayload?, after: LiveControlAXPayload?) -> Bool? {
        if after?.isOCRFallback == true { return nil }
        if before?.isOCRFallback == true {
            guard let after else { return nil }
            if (after.mode == .full || after.mode == .delta) && !after.upsert.isEmpty { return true }
            return nil
        }
        guard let after else { return nil }
        switch after.mode {
        case .unchanged: return false
        case .delta: return !after.upsert.isEmpty || !after.remove.isEmpty
        case .clear: return before.map { $0.mode != .clear } ?? true
        case .full:
            guard let before else { return nil }
            if before.mode == .full { return before.upsert != after.upsert }
            if before.mode == .clear { return !after.upsert.isEmpty }
            return nil
        }
    }
    private let frameSource: LiveControlFrameSource, windowResolver: LiveControlWindowResolver, axSnapper: LiveControlAXSnapper
    private let inputSink: LiveControlInputSink, cursorSink: LiveControlCursorSink, clock: LiveControlClock
    private let isScreenLocked: @Sendable () -> Bool
    private let isSecureInput: @Sendable () -> Bool, isLeaseValid: @Sendable () -> Bool, defaultCrop: String, defaultMaxWidth: Int, defaultQuality: Double
    private let axMode: LiveControlAXMode, axDiff: LiveControlAXDiff?, ocrRecognizer: LiveControlOCRRecognizing?
    private let stateLock = NSLock()
    private var _acting = false
    private var _userTakenOver = false, _stopped = false, ring: [String] = [], ringHead = 0, ringSet: Set<String> = []
    private var cancelledActionRing: [String] = [], cancelledActionHead = 0, cancelledActionSet: Set<String> = []
    private enum WarmUpState { case idle, warmed([LiveControlWindowInfo]), consumed }
    private var warmUpState: WarmUpState = .idle
    private var lastObserved: ObservedFrame?, lastGeomKey: GeomKey?, effectiveGeomGen = 0, observationGen: UInt64 = 0
    private var ocrTimeoutStreaks: [pid_t: Int] = [:], ocrCooldownUntilMs: [pid_t: Int64] = [:]
    public init(
        frameSource: LiveControlFrameSource, windowResolver: LiveControlWindowResolver, axSnapper: LiveControlAXSnapper,
        inputSink: LiveControlInputSink, cursorSink: LiveControlCursorSink, clock: LiveControlClock = LiveControlMonotonicClock(),
        isSecureInput: @escaping @Sendable () -> Bool = { false }, isLeaseValid: @escaping @Sendable () -> Bool = { true },
        isScreenLocked: @escaping @Sendable () -> Bool = LiveControlMacAdapters.defaultIsScreenLocked,
        defaultCrop: String = "active_window", defaultMaxWidth: Int = 1280, defaultQuality: Double = 0.75,
        axMode: LiveControlAXMode = .off, axDiff: LiveControlAXDiff? = nil, ocrRecognizer: LiveControlOCRRecognizing? = nil
    ) {
        self.frameSource = frameSource; self.windowResolver = windowResolver; self.axSnapper = axSnapper; self.inputSink = inputSink
        self.cursorSink = cursorSink; self.clock = clock; self.isSecureInput = isSecureInput; self.isLeaseValid = isLeaseValid
        self.isScreenLocked = isScreenLocked
        self.defaultCrop = defaultCrop; self.defaultMaxWidth = defaultMaxWidth; self.defaultQuality = defaultQuality
        self.axMode = axMode; self.axDiff = axDiff; self.ocrRecognizer = ocrRecognizer
    }
    public var isActing: Bool { stateLock.withLock { _acting } }
    public var isUserTakenOver: Bool { stateLock.withLock { _userTakenOver } }
    public func invalidateObservation() {
        stateLock.withLock { observationGen &+= 1; lastObserved = nil; if case .warmed = warmUpState { warmUpState = .consumed } }
        frameSource.invalidateObservedPatch()
    }
    public func handleLocalPointerInput(isScroll: Bool) {
        let takeover = stateLock.withLock { () -> Bool in
            if _acting && !isScroll {
                _userTakenOver = true; warmUpState = .consumed
                ocrTimeoutStreaks.removeAll(); ocrCooldownUntilMs.removeAll()
                cancelledActionRing.removeAll(); cancelledActionHead = 0; cancelledActionSet.removeAll()
                return true
            }
            observationGen &+= 1; lastObserved = nil; if case .warmed = warmUpState { warmUpState = .consumed }; return false
        }
        if takeover { axDiff?.reset(); ocrRecognizer?.clearCache(); frameSource.stopCapture(); cursorSink.reset(); inputSink.cleanupOnStop() }
        else { ocrRecognizer?.clearCache(); frameSource.invalidateObservedPatch() }
    }
    public func cancelAction(id: String) {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return }
        stateLock.withLock {
            if cancelledActionSet.contains(id) { return }
            if cancelledActionRing.count < Self.idempotencyCapacity {
                cancelledActionRing.append(id)
            } else {
                cancelledActionSet.remove(cancelledActionRing[cancelledActionHead])
                cancelledActionRing[cancelledActionHead] = id
                cancelledActionHead = (cancelledActionHead + 1) % Self.idempotencyCapacity
            }
            cancelledActionSet.insert(id)
        }
    }
    public func isActionCancelled(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        return stateLock.withLock { cancelledActionSet.contains(id) }
    }
    public func triggerUserTakeover() {
        stateLock.withLock {
            _userTakenOver = true; warmUpState = .consumed
            ocrTimeoutStreaks.removeAll(); ocrCooldownUntilMs.removeAll()
            cancelledActionRing.removeAll(); cancelledActionHead = 0; cancelledActionSet.removeAll()
        }
        axDiff?.reset(); ocrRecognizer?.clearCache(); frameSource.stopCapture(); cursorSink.reset(); inputSink.cleanupOnStop()
    }
    public func stop() {
        stateLock.withLock {
            _stopped = true; warmUpState = .consumed
            ocrTimeoutStreaks.removeAll(); ocrCooldownUntilMs.removeAll()
            cancelledActionRing.removeAll(); cancelledActionHead = 0; cancelledActionSet.removeAll()
        }
        axDiff?.reset(); ocrRecognizer?.clearCache(); frameSource.stopCapture(); cursorSink.reset(); inputSink.cleanupOnStop()
    }
    public static func computeCropRect(request: LiveControlFrameRequest, activeWindow: LiveControlWindowInfo?, displayBounds: CGRect) -> CGRect {
        if let z = request.zoomRect, z.width > 0, z.height > 0 { let c = displayBounds.isEmpty ? z : z.intersection(displayBounds); return c.isNull || c.isEmpty ? z : c }
        if request.crop == "active_window", let w = activeWindow, w.bounds.width > 0, w.bounds.height > 0, displayBounds.width > highResWidthPt {
            let c = w.bounds.intersection(displayBounds); return c.isNull || c.isEmpty ? w.bounds : c
        }
        return displayBounds
    }
    private func visibleWindows(including activeWin: LiveControlWindowInfo?) -> [LiveControlWindowInfo] {
        var visibleWindows = windowResolver.visibleWindows()
        if let activeWin, !activeWin.isExcluded, !visibleWindows.contains(where: { $0.windowID == activeWin.windowID }) { visibleWindows.append(activeWin) }
        return visibleWindows
    }
    public func warmUp() async {
        guard checkPreconditions() == nil else { return }
        let win = windowResolver.activeWindow(), display = windowResolver.displayBounds(containing: win?.bounds)
        let request = LiveControlFrameRequest(crop: defaultCrop, maxWidth: defaultMaxWidth, quality: defaultQuality)
        let initialWindows = visibleWindows(including: win)
        guard stateLock.withLock({
            guard !_stopped, !_userTakenOver, lastObserved == nil, case .idle = warmUpState else { return false }
            warmUpState = .warmed(initialWindows)
            return true
        }) else { return }
        if let win, !win.isExcluded { axDiff?.prewarm(pid: win.pid) }
        if axMode != .off { ocrRecognizer?.prewarm() }
        await frameSource.warmUp(cropRect: Self.computeCropRect(request: request, activeWindow: win, displayBounds: display), maxWidth: request.maxWidth)
        if visibleWindows(including: windowResolver.activeWindow()) != initialWindows {
            stateLock.withLock {
                if case .warmed = warmUpState { warmUpState = .consumed }
            }
        }
    }
    public func requestFrame(_ request: LiveControlFrameRequest) async -> LiveControlFrameResult {
        if let blocked = checkPreconditions() { axDiff?.reset(); return .rejected(reason: blocked) }
        func resolveWindows() -> (LiveControlWindowInfo?, CGRect, [LiveControlWindowInfo]) {
            let win = windowResolver.activeWindow(), display = windowResolver.displayBounds(containing: win?.bounds)
            return (win, Self.computeCropRect(request: request, activeWindow: win, displayBounds: display), self.visibleWindows(including: win))
        }
        var (activeWin, cropRect, visibleWindows) = resolveWindows()
        // Even a failed capture can start the stream. Only the first request can use the warmup window list.
        let (needsFreshFrame, startObsGen) = stateLock.withLock {
            let warmed: [LiveControlWindowInfo]?
            if case let .warmed(windows) = warmUpState { warmed = windows } else { warmed = nil }
            warmUpState = .consumed
            return ((lastObserved?.visibleWindows ?? warmed) != visibleWindows, observationGen)
        }
        var minCaptureTsMs = request.minCaptureTsMs
        if needsFreshFrame, let now = frameSource.captureClockMs {
            minCaptureTsMs = max(minCaptureTsMs ?? 0, now + 1)
        }
        func beginScan() -> LiveControlAXDiff.PendingScan? { axMode == .off ? nil : axDiff?.beginScan(window: activeWin, cropRect: cropRect) }
        var axScan = request.idleGraceMs > 0 ? nil : beginScan()
        func capture(minSeq: UInt64?, minTs: Int64?, timeout: Int, grace: Int) async throws -> LiveControlFrame {
            let frame = try await frameSource.captureFrame(cropRect: cropRect, maxWidth: request.maxWidth, quality: request.quality,
                minFrameSeq: minSeq, minCaptureTsMs: minTs, timeoutMs: timeout, idleGraceMs: grace)
            if let reason = checkPreconditions() { axDiff?.reset(); throw LiveControlRejectedError(reason) }
            return frame
        }
        do {
            var requestedCrop = cropRect
            var f = try await capture(minSeq: request.minFrameSeq, minTs: minCaptureTsMs, timeout: request.waitTimeoutMs, grace: request.idleGraceMs)
            if request.idleGraceMs > 0 {
                (activeWin, cropRect, visibleWindows) = resolveWindows()
                if cropRect != requestedCrop {
                    requestedCrop = cropRect
                    f = try await capture(minSeq: f.frameSeq + 1, minTs: max(minCaptureTsMs ?? 0, f.captureTsMs), timeout: max(80, request.waitTimeoutMs), grace: 0)
                    (activeWin, cropRect, visibleWindows) = resolveWindows()
                    guard cropRect == requestedCrop else { throw LiveControlRejectedError("capture_failed") }
                }
                axScan = beginScan()
            }
            let rGen = windowResolver.currentGeomGen(), o = f.cropOriginPt, sz = f.cropSizePt, wb = activeWin?.bounds ?? .zero
            let key = GeomKey(
                resolverGen: rGen, displayID: f.displayID, x: Int(o.x.rounded()), y: Int(o.y.rounded()), w: Int(sz.width.rounded()), h: Int(sz.height.rounded()),
                winID: activeWin?.windowID, winPID: activeWin?.pid, wx: Int(wb.minX.rounded()), wy: Int(wb.minY.rounded()), ww: Int(wb.width.rounded()), wh: Int(wb.height.rounded())
            )
            f.geomGen = stateLock.withLock {
                if effectiveGeomGen == 0 || lastGeomKey != key { effectiveGeomGen += 1; lastGeomKey = key }
                return effectiveGeomGen
            }
            f.ax = axScan?.collect(waitUpToMs: 35, mode: axMode, geomGen: f.geomGen, zoomRect: request.zoomRect, frameSeq: f.frameSeq, axBaseSeq: request.axBaseSeq)
            if axScan?.waitedForScan == true, let blocked = checkPreconditions() {
                axScan?.cancel(); axDiff?.reset(); frameSource.invalidateObservedPatch(); return .rejected(reason: blocked)
            }
            if let ocr = ocrRecognizer,
               axScan?.isCleanEmpty == true,
               f.ax != nil,
               axMode != .off,
               let win = activeWin,
               !win.isExcluded,
               !isSecureInput()
            {
                let now = clock.nowMs()
                let inCooldown = stateLock.withLock { (ocrCooldownUntilMs[win.pid] ?? 0) > now }
                let ocrResult: LiveControlOCRResult
                if inCooldown {
                    ocrResult = ocr.cachedNodes(
                        jpegData: f.jpegData,
                        windowID: win.windowID,
                        geomGen: f.geomGen,
                        cropOriginPt: f.cropOriginPt,
                        cropSizePt: f.cropSizePt,
                        nowMs: now
                    ) ?? .empty
                } else {
                    let deadline = now + LiveControlAppleVisionOCR.defaultBudgetMs
                    let result = await ocr.recognize(
                        jpegData: f.jpegData,
                        cropOriginPt: f.cropOriginPt,
                        cropSizePt: f.cropSizePt,
                        deadlineMs: deadline,
                        clock: clock,
                        isCancelled: { [weak self] in self?.checkPreconditions() != nil },
                        windowID: win.windowID,
                        geomGen: f.geomGen
                    )
                    if let blocked = checkPreconditions() {
                        axDiff?.reset(); frameSource.invalidateObservedPatch(); return .rejected(reason: blocked)
                    }
                    let finishedAt = clock.nowMs()
                    let timedOut = result.nodes.isEmpty && finishedAt >= deadline
                    stateLock.withLock {
                        if ocrTimeoutStreaks.count > 64 { ocrTimeoutStreaks.removeAll() }
                        if ocrCooldownUntilMs.count > 64 {
                            ocrCooldownUntilMs = ocrCooldownUntilMs.filter { $0.value > finishedAt }
                            if ocrCooldownUntilMs.count > 64 { ocrCooldownUntilMs.removeAll() }
                        }
                        if timedOut {
                            let streak = ocrTimeoutStreaks[win.pid, default: 0] + 1
                            if streak >= 2 {
                                ocrTimeoutStreaks[win.pid] = 0
                                ocrCooldownUntilMs[win.pid] = finishedAt + Self.ocrCooldownMs
                            } else {
                                ocrTimeoutStreaks[win.pid] = streak
                            }
                        } else {
                            ocrTimeoutStreaks[win.pid] = 0
                            ocrCooldownUntilMs.removeValue(forKey: win.pid)
                        }
                    }
                    ocrResult = result
                }
                if !ocrResult.nodes.isEmpty {
                    f.ax = LiveControlAppleVisionOCR.boundedFallbackPayload(from: ocrResult)
                } else {
                    f.ax = LiveControlAXPayload(
                        mode: .full,
                        baseSeq: nil,
                        upsert: [],
                        remove: [],
                        truncated: false,
                        isOCRFallback: false
                    )
                }
            }
            let observed = ObservedFrame(frameSeq: f.frameSeq, geomGen: f.geomGen, resolverGeomGen: rGen, displayID: f.displayID,
                                         activeWindow: activeWin, cropRect: CGRect(origin: o, size: sz), visibleWindows: visibleWindows, ax: f.ax, jpegData: f.jpegData)
            let commitState: (ok: Bool, matchedGen: Bool) = stateLock.withLock {
                guard !_stopped && !_userTakenOver else { return (false, false) }
                let matched = observationGen == startObsGen
                if matched { lastObserved = observed }
                return (true, matched)
            }
            guard commitState.ok else { frameSource.invalidateObservedPatch(); return .rejected(reason: "user_takeover") }
            if !commitState.matchedGen { frameSource.invalidateObservedPatch() }
            f.activeWindow = activeWin; f.cursorPt = cursorSink.currentPoint(); return .frame(f)
        } catch let rej as LiveControlRejectedError { axScan?.cancel(); frameSource.invalidateObservedPatch(); return .rejected(reason: rej.reason) }
        catch { axScan?.cancel(); frameSource.invalidateObservedPatch(); return .rejected(reason: "capture_failed") }
    }
    public func execute(act: LiveControlActionRequest) async -> LiveControlActionReceipt {
        let startTs = clock.nowMs()
        func finish(
            _ o: LiveControlOutcome, _ r: String? = nil, _ s: LiveControlSnappedAX? = nil, _ c: CGPoint? = nil,
            _ p: Int64? = nil, _ nf: LiveControlFrame? = nil, _ ec: Bool? = nil, includePostTs: Bool = true,
            completedSteps: Int? = nil, totalSteps: Int? = nil
        ) -> LiveControlActionReceipt {
            LiveControlActionReceipt(
                actionID: act.actionID, outcome: o, reason: r, snappedAX: s, cursorPt: c ?? cursorSink.currentPoint(),
                postActionTsMs: (o == .posted && includePostTs) ? (p ?? clock.nowMs()) : nil,
                elapsedMs: max(0, clock.nowMs() - startTs), nextFrame: nf, effectChanged: ec,
                completedSteps: completedSteps, totalSteps: totalSteps
            )
        }
        if let blocked = checkPreconditions() { axDiff?.reset(); return finish(.rejected, blocked) }
        guard recordActionID(act.actionID) else { return finish(.rejected, "duplicate_action_id") }
        if isActionCancelled(act.actionID) {
            let totalSteps: Int? = if case let .batch(steps) = act.action { steps.count } else { nil }
            return finish(.rejected, "cancelled", completedSteps: totalSteps != nil ? 0 : nil, totalSteps: totalSteps)
        }
        let (obs, obsGen) = stateLock.withLock { (lastObserved, observationGen) }
        if act.action.isWindowScoped, act.expectedFrameSeq == nil { return finish(.rejected, "stale_target") }
        if let expSeq = act.expectedFrameSeq, obs?.frameSeq != expSeq { return finish(.rejected, "stale_target") }
        if act.action.isWindowScoped, act.expectedGeomGen == nil { return finish(.rejected, "geom_changed") }
        if let expGen = act.expectedGeomGen, obs == nil || obs!.geomGen != expGen || windowResolver.currentGeomGen() != obs!.resolverGeomGen { return finish(.rejected, "geom_changed") }
        if act.action.isWindowScoped, let anchor = act.anchorWindowID, anchor != obs?.activeWindow?.windowID { return finish(.rejected, "stale_target") }
        func currentTarget(_ seen: LiveControlWindowInfo, anchorBounds: CGRect? = nil) throws -> (LiveControlWindowInfo, CGPoint) {
            guard let win = windowResolver.window(id: seen.windowID), win.pid == seen.pid, !win.isExcluded, !win.bounds.isEmpty else {
                throw LiveControlRejectedError("stale_target")
            }
            if let display = obs?.displayID, display != 0, windowResolver.displayID(containing: win.bounds) != display { throw LiveControlRejectedError("geom_changed") }
            let orig = anchorBounds ?? seen.bounds
            guard orig.width > 0, orig.height > 0, abs(win.bounds.width - orig.width) / orig.width <= Self.maxDrift,
                  abs(win.bounds.height - orig.height) / orig.height <= Self.maxDrift else { throw LiveControlRejectedError("stale_target") }
            return (win, CGPoint(x: win.bounds.minX - orig.minX, y: win.bounds.minY - orig.minY))
        }
        var batchPid: pid_t? = obs?.activeWindow?.pid
        func keyboardTarget(useLiveActive: Bool = false) throws -> LiveControlWindowInfo {
            if useLiveActive {
                guard let live = windowResolver.activeWindow() else { throw LiveControlRejectedError("stale_target") }
                if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: live.bundleID, appName: live.appName) {
                    throw LiveControlRejectedError("permission_denied")
                }
                guard !live.isExcluded, !live.bounds.isEmpty else { throw LiveControlRejectedError("stale_target") }
                guard let expectedPid = batchPid, live.pid == expectedPid else {
                    throw LiveControlRejectedError("stale_target")
                }
                return live
            }
            guard let anchor = obs?.activeWindow,
                  let live = windowResolver.activeWindow(),
                  live.windowID == anchor.windowID, live.pid == anchor.pid else {
                throw LiveControlRejectedError("stale_target")
            }
            let win = try currentTarget(anchor, anchorBounds: act.anchorWindowBounds).0
            batchPid = win.pid
            return win
        }
        let guardFn: () -> String? = { [weak self] in
            guard let self else { return "user_takeover" }
            if let blocked = self.checkPreconditions() { return blocked }
            if self.isActionCancelled(act.actionID) { return "cancelled" }
            return nil
        }; var snapped: LiveControlSnappedAX?
        func verify(_ point: CGPoint, in win: LiveControlWindowInfo) throws {
            guard win.bounds.insetBy(dx: -Self.snapRadiusPt, dy: -Self.snapRadiusPt).contains(point) else { throw LiveControlRejectedError("stale_target") }
        }
        func canTarget(_ hit: LiveControlWindowHit, in win: LiveControlWindowInfo) throws -> Bool {
            switch hit {
            case .blockedVault: throw LiveControlRejectedError("permission_denied")
            case let .window(hit): return hit.windowID == win.windowID && hit.pid == win.pid
            case .none: return true
            }
        }
        func targetAt(_ raw: CGPoint, snap: Bool = false, useLiveActive: Bool = false) throws -> (LiveControlWindowInfo, CGPoint, CGPoint) {
            guard raw.x.isFinite, raw.y.isFinite else { throw LiveControlRejectedError("unsupported_action") }
            if windowResolver.windowAt(point: raw) == .blockedVault { throw LiveControlRejectedError("permission_denied") }
            if useLiveActive {
                let win: LiveControlWindowInfo
                switch windowResolver.windowAt(point: raw) {
                case .blockedVault: throw LiveControlRejectedError("permission_denied")
                case let .window(w):
                    guard !w.isExcluded, !w.bounds.isEmpty else { throw LiveControlRejectedError("stale_target") }
                    win = w
                case .none:
                    guard let active = windowResolver.activeWindow() else { throw LiveControlRejectedError("stale_target") }
                    if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: active.bundleID, appName: active.appName) {
                        throw LiveControlRejectedError("permission_denied")
                    }
                    guard !active.isExcluded, !active.bounds.isEmpty else { throw LiveControlRejectedError("stale_target") }
                    win = active
                }
                guard let expectedPid = batchPid, win.pid == expectedPid else {
                    throw LiveControlRejectedError("stale_target")
                }
                try verify(raw, in: win)
                if snap, let candidate = resolveAXSnap(at: raw, windowID: win.windowID),
                   try (candidate.pt == raw || canTarget(windowResolver.windowAt(point: candidate.pt), in: win)) {
                    try verify(candidate.pt, in: win)
                    snapped = candidate
                    return (win, candidate.pt, .zero)
                }
                return (win, raw, .zero)
            }
            guard let obs, let seen = obs.visibleWindows.first(where: { $0.bounds.contains(raw) }) ?? obs.activeWindow else {
                throw LiveControlRejectedError("stale_target")
            }
            let win: LiveControlWindowInfo, delta: CGPoint
            if let anchor = obs.activeWindow, seen.windowID == anchor.windowID {
                (win, delta) = try currentTarget(anchor, anchorBounds: act.anchorWindowBounds)
            } else {
                guard !obs.cropRect.isEmpty, obs.cropRect.contains(raw) else { throw LiveControlRejectedError("stale_target") }
                (win, delta) = try currentTarget(seen)
            }
            let point = CGPoint(x: raw.x + delta.x, y: raw.y + delta.y)
            guard try canTarget(windowResolver.windowAt(point: point), in: win) else { throw LiveControlRejectedError("stale_target") }
            try verify(point, in: win)
            batchPid = win.pid
            if snap, let candidate = resolveAXSnap(at: point, windowID: win.windowID), try (candidate.pt == point || canTarget(windowResolver.windowAt(point: candidate.pt), in: win)) {
                try verify(candidate.pt, in: win)
                snapped = candidate
                return (win, candidate.pt, delta)
            }
            return (win, point, delta)
        }
        func checkPatchGuard(observedPt: CGPoint, currentPt: CGPoint) throws {
            guard snapped == nil,
                  let mad = frameSource.compareObservedAndLatestPatch(observedPt: observedPt, currentPt: currentPt),
                  mad > Self.maxPatchDriftMAD else { return }
            throw LiveControlRejectedError("stale_target")
        }
        var movedPt: CGPoint?
        var effectProbe: (prePatch: [UInt8], postPt: CGPoint, winID: Int)?
        var batchPartialReason: String?
        var batchCompletedSteps: Int?
        var batchTotalSteps: Int?
        var pendingScreenBaseline: (seq: UInt64, jpeg: Data, thumb: [UInt8]?)?
        func runSingleStep(_ stepAction: LiveControlAction, useLiveActive: Bool, allowEffectProbe: Bool, inBatch: Bool = false) async throws {
            switch stepAction {
            case let .click(x, y, button, clicks):
                let raw = CGPoint(x: x, y: y)
                let (win, checked, delta) = try targetAt(raw, snap: true, useLiveActive: useLiveActive)
                if !useLiveActive { try checkPatchGuard(observedPt: raw, currentPt: checked) }
                if allowEffectProbe, !useLiveActive, act.returnFrameAfterMs != nil,
                   let pre = frameSource.sampleObservedPatch(around: CGPoint(x: checked.x - delta.x, y: checked.y - delta.y), size: Self.patchSize) {
                    effectProbe = (pre, checked, win.windowID)
                }
                movedPt = checked
                cursorSink.glide(to: checked, kind: .click(button: button, clicks: clicks), window: win)
                try inputSink.click(window: win, point: checked, button: button, clicks: clicks, shouldContinue: guardFn)
            case let .drag(x, y, x2, y2):
                let raw = CGPoint(x: x, y: y)
                let (win, from, _) = try targetAt(raw, useLiveActive: useLiveActive)
                let to = CGPoint(x: x2 + from.x - x, y: y2 + from.y - y)
                if windowResolver.windowAt(point: to) == .blockedVault { throw LiveControlRejectedError("permission_denied") }
                if !useLiveActive { try checkPatchGuard(observedPt: raw, currentPt: from) }
                if allowEffectProbe, !useLiveActive, act.returnFrameAfterMs != nil, let pre = frameSource.sampleObservedPatch(around: raw, size: Self.patchSize) {
                    effectProbe = (pre, from, win.windowID)
                }
                movedPt = to
                cursorSink.drag(from: from, to: to, window: win)
                try inputSink.drag(window: win, from: from, to: to, shouldContinue: guardFn)
            case let .scroll(x, y, dx, dy):
                let raw = CGPoint(x: x, y: y)
                let (win, pt, _) = try targetAt(raw, useLiveActive: useLiveActive)
                if allowEffectProbe, !useLiveActive, act.returnFrameAfterMs != nil,
                   let pre = frameSource.sampleObservedPatch(around: raw, size: Self.patchSize) {
                    effectProbe = (pre, pt, win.windowID)
                }
                movedPt = pt
                let dir = abs(dy) >= abs(dx) ? (dy < 0 ? "up" : "down") : (dx < 0 ? "left" : "right")
                cursorSink.glide(to: pt, kind: .scroll(direction: dir), window: win)
                try inputSink.scroll(window: win, point: pt, dx: dx, dy: dy, shouldContinue: guardFn)
            case let .type(x, y, text, submit):
                let win: LiveControlWindowInfo
                var typePoint: CGPoint?
                var verifyFocus: (() -> String?)?
                if let x, let y {
                    let raw = CGPoint(x: x, y: y)
                    let (targetWin, pt, _) = try targetAt(raw, snap: true, useLiveActive: useLiveActive)
                    if !useLiveActive { try checkPatchGuard(observedPt: raw, currentPt: pt) }
                    win = targetWin; typePoint = pt; movedPt = pt
                    cursorSink.glide(to: pt, kind: .click(button: .left, clicks: 1), window: win)
                    if win.windowLayer == 0 {
                        let resolver = windowResolver, wasFrontmost = resolver.activeWindow()?.pid == win.pid
                        verifyFocus = {
                            if resolver.windowAt(point: pt) == .blockedVault { return "stale_target" }
                            guard let liveWin = resolver.window(id: win.windowID), liveWin.pid == win.pid, !liveWin.isExcluded else { return "stale_target" }
                            if wasFrontmost, let active = resolver.activeWindow(), active.pid != win.pid || active.isExcluded { return "stale_target" }
                            return nil
                        }
                    }
                } else {
                    win = try keyboardTarget(useLiveActive: useLiveActive)
                }
                try inputSink.typeText(window: win, point: typePoint, text: text, submit: submit, shouldContinue: guardFn, verifyFocus: verifyFocus)
            case let .key(combo, repeatCount):
                guard !combo.isEmpty, (1...20).contains(repeatCount) else { throw LiveControlRejectedError("unsupported_action") }
                let win = try keyboardTarget(useLiveActive: useLiveActive)
                var pressed = 0
                for _ in 0..<repeatCount {
                    if let blocked = guardFn() {
                        if pressed > 0 { throw LiveControlPartialExecutionError(blocked) }
                        throw LiveControlRejectedError(blocked)
                    }
                    do {
                        try inputSink.pressKey(window: win, combo: combo, shouldContinue: guardFn)
                        pressed += 1
                    } catch let rej as LiveControlRejectedError where pressed > 0 {
                        throw LiveControlPartialExecutionError(rej.reason)
                    }
                }
            case let .openApp(appName):
                let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { throw LiveControlRejectedError("unsupported_action") }
                let stripped = trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
                if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: trimmed, appName: stripped) { throw LiveControlRejectedError("permission_denied") }
                try inputSink.openApp(trimmed, shouldContinue: guardFn)
            case let .openURL(raw):
                guard let u = URL(string: raw), let s = u.scheme?.lowercased(), (s == "http" || s == "https"), u.host?.isEmpty == false else { throw LiveControlRejectedError("unsupported_action") }
                try inputSink.openURL(u, shouldContinue: guardFn)
            case let .system(action, value):
                guard LiveControlAction.isValidSystem(action, value: value) else { throw LiveControlRejectedError("unsupported_action") }
                try inputSink.performSystemAction(action: action, value: value, shouldContinue: guardFn)
            case let .wait(ms):
                await clock.sleep(ms: min(2000, max(0, ms)))
                if let blocked = guardFn() { throw LiveControlRejectedError(blocked) }
            case let .waitUntil(condition, text, timeoutMs):
                let base = pendingScreenBaseline
                pendingScreenBaseline = nil
                try await executeWaitUntil(
                    condition: condition, text: text, timeoutMs: timeoutMs,
                    screenBaseline: base, enforcePid: inBatch, expectedPid: batchPid, actionID: act.actionID
                )
            case .point, .batch:
                throw LiveControlRejectedError("unsupported_action")
            case let .invalid(reason):
                throw LiveControlRejectedError(reason)
            }
        }
        let isPoint: Bool = if case .point = act.action { true } else { false }
        do {
            if let reject = stateLock.withLock({ () -> String? in
                if _stopped || _userTakenOver { return "user_takeover" }
                if act.expectedFrameSeq != nil && observationGen != obsGen { return "stale_target" }
                if !isPoint { _acting = true }
                return nil
            }) { return finish(.rejected, reject) }
            defer { if !isPoint { stateLock.withLock { _acting = false } } }
            switch act.action {
            case let .point(x, y):
                let raw = CGPoint(x: x, y: y)
                let (win, checked, _) = try targetAt(raw, snap: true)
                try checkPatchGuard(observedPt: raw, currentPt: checked)
                if let reject = stateLock.withLock({ () -> String? in
                    if _stopped || _userTakenOver { return "user_takeover" }
                    if act.expectedFrameSeq != nil && observationGen != obsGen { return "stale_target" }
                    return nil
                }) { return finish(.rejected, reject) }
                cursorSink.glide(to: checked, kind: .hover, window: win)
                return finish(.posted, nil, snapped, checked, nil, nil, nil, includePostTs: false)
            case let .batch(steps):
                guard (1...6).contains(steps.count),
                      !steps.enumerated().contains(where: { idx, step in
                          switch step {
                          case .batch, .point: return true
                          case .openApp, .openURL: return idx < steps.count - 1
                          default: return false
                          }
                      }) else {
                    return finish(.rejected, "unsupported_action")
                }
                let fatalBatchReasons: Set<String> = ["user_takeover", "lease_lost", "screen_locked", "secure_input", "permission_denied"]
                var completed = 0
                for (idx, stepAction) in steps.enumerated() {
                    if let blocked = checkPreconditions() {
                        if completed > 0 {
                            ocrRecognizer?.clearCache()
                            return finish(.unknown, blocked, snapped, movedPt, nil, nil, nil, completedSteps: completed, totalSteps: steps.count)
                        }
                        return finish(.rejected, blocked, snapped, movedPt, nil, nil, nil, completedSteps: 0, totalSteps: steps.count)
                    }
                    if isActionCancelled(act.actionID) {
                        if completed > 0 {
                            batchPartialReason = "cancelled"
                            batchCompletedSteps = completed
                            batchTotalSteps = steps.count
                            effectProbe = nil
                            break
                        }
                        return finish(.rejected, "cancelled", snapped, movedPt, nil, nil, nil, completedSteps: 0, totalSteps: steps.count)
                    }
                    if idx + 1 < steps.count,
                       case .waitUntil(condition: .screenChanged, _, _) = steps[idx + 1] {
                        let win = windowResolver.activeWindow()
                        let display = windowResolver.displayBounds(containing: win?.bounds)
                        let expectedCropRect = Self.computeCropRect(
                            request: LiveControlFrameRequest(crop: defaultCrop, maxWidth: defaultMaxWidth, quality: defaultQuality),
                            activeWindow: win, displayBounds: display
                        )
                        if idx == 0, let obs, obs.cropRect == expectedCropRect {
                            pendingScreenBaseline = (obs.frameSeq, obs.jpegData, Self.thumbnail32(from: obs.jpegData))
                        } else {
                            if let snap = try? await frameSource.captureFrame(
                                cropRect: expectedCropRect, maxWidth: defaultMaxWidth, quality: defaultQuality,
                                minFrameSeq: nil, minCaptureTsMs: nil, timeoutMs: 40, idleGraceMs: 0
                            ) {
                                pendingScreenBaseline = (snap.frameSeq, snap.jpegData, Self.thumbnail32(from: snap.jpegData))
                            }
                        }
                    }
                    do {
                        try await runSingleStep(stepAction, useLiveActive: idx > 0, allowEffectProbe: idx == steps.count - 1, inBatch: true)
                        completed += 1
                    } catch {
                        let errReason: String
                        let isRejected: Bool
                        if let rej = error as? LiveControlRejectedError {
                            errReason = rej.reason; isRejected = true
                        } else if let part = error as? LiveControlPartialExecutionError {
                            errReason = part.reason; isRejected = false
                        } else {
                            errReason = "transport_error"; isRejected = false
                        }
                        if completed == 0 {
                            if !isRejected { ocrRecognizer?.clearCache() }
                            return finish(isRejected ? .rejected : .unknown, errReason, snapped, completedSteps: 0, totalSteps: steps.count)
                        }
                        if !isRejected || fatalBatchReasons.contains(errReason) {
                            ocrRecognizer?.clearCache()
                            return finish(.unknown, errReason, snapped, movedPt, nil, nil, nil, completedSteps: completed, totalSteps: steps.count)
                        }
                        batchPartialReason = errReason
                        batchCompletedSteps = completed
                        batchTotalSteps = steps.count
                        effectProbe = nil
                        break
                    }
                }
                if batchCompletedSteps == nil {
                    batchCompletedSteps = completed
                    batchTotalSteps = steps.count
                }
            default:
                try await runSingleStep(act.action, useLiveActive: false, allowEffectProbe: true)
            }
        } catch let rej as LiveControlRejectedError { return finish(.rejected, rej.reason, snapped) }
        catch let part as LiveControlPartialExecutionError { ocrRecognizer?.clearCache(); return finish(.unknown, part.reason, snapped) }
        catch { ocrRecognizer?.clearCache(); return finish(.unknown, "transport_error", snapped) }
        let postTs = frameSource.captureClockMs ?? clock.nowMs()
        ocrRecognizer?.clearCache()
        var piggyback: LiveControlFrame?
        if batchPartialReason != "cancelled", let afterMs = act.returnFrameAfterMs, checkPreconditions() == nil {
            let delay = min(300, max(0, afterMs))
            if case let .frame(frame) = await requestFrame(LiveControlFrameRequest(
                crop: defaultCrop, maxWidth: defaultMaxWidth, quality: defaultQuality,
                minFrameSeq: max(stateLock.withLock { lastObserved?.frameSeq ?? 0 }, frameSource.latestFrameSeq) + 1, minCaptureTsMs: postTs,
                waitTimeoutMs: max(220, delay + 140), axBaseSeq: act.axBaseSeq, idleGraceMs: delay
            )) { piggyback = frame }
        }
        var effectChanged: Bool?
        if let probe = effectProbe, let piggyback {
            let madChanged = frameSource.sampleObservedPatch(around: probe.postPt, size: Self.patchSize)
                .flatMap { Self.patchMAD(probe.prePatch, $0) }.map { $0 >= Self.minEffectMAD }
            let axChanged = Self.didAXChange(before: obs?.ax, after: piggyback.ax)
            if let madChanged { effectChanged = madChanged || (axChanged ?? false) }
            else if let axChanged { effectChanged = axChanged }
            else if piggyback.activeWindow?.windowID != probe.winID { effectChanged = true }
        }
        return finish(
            .posted, batchPartialReason, snapped, movedPt, postTs, piggyback, effectChanged,
            completedSteps: batchCompletedSteps, totalSteps: batchTotalSteps
        )
    }
    private static func thumbnail32(from jpegData: Data) -> [UInt8]? {
        guard let src = CGImageSourceCreateWithData(jpegData as CFData, nil),
              let img = CGImageSourceCreateImageAtIndex(src, 0, nil) else { return nil }
        return LiveControlAppleVisionOCR.computeThumbnail32x32(cgImage: img)
    }
    private func checkWaitBlocked(actionID: String?) -> String? {
        if let blocked = checkPreconditions() { return blocked }
        if let actionID, isActionCancelled(actionID) { return "cancelled" }
        return nil
    }
    private func executeWaitUntil(
        condition: LiveControlWaitCondition, text: String?, timeoutMs: Int,
        screenBaseline: (seq: UInt64, jpeg: Data, thumb: [UInt8]?)? = nil,
        enforcePid: Bool = false, expectedPid: pid_t? = nil, actionID: String? = nil
    ) async throws {
        if let blocked = checkWaitBlocked(actionID: actionID) { throw LiveControlRejectedError(blocked) }
        let clampedMs = min(2000, max(100, timeoutMs))
        switch condition {
        case .screenChanged:
            guard text == nil else { throw LiveControlRejectedError("unsupported_action") }
        case .axContains, .axAbsent:
            guard let t = text, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, t.utf8.count <= 128 else {
                throw LiveControlRejectedError("unsupported_action")
            }
        }
        func checkPidBinding() throws -> LiveControlWindowInfo? {
            let win = windowResolver.activeWindow()
            if enforcePid {
                guard let expectedPid, let win, !win.isExcluded, win.pid == expectedPid else {
                    throw LiveControlRejectedError("stale_target")
                }
            }
            return win
        }
        let deadline = clock.nowMs() + Int64(clampedMs)
        let pollStepMs = 40
        switch condition {
        case .screenChanged:
            let win = try checkPidBinding()
            let display = windowResolver.displayBounds(containing: win?.bounds)
            let cropRect = Self.computeCropRect(
                request: LiveControlFrameRequest(crop: defaultCrop, maxWidth: defaultMaxWidth, quality: defaultQuality),
                activeWindow: win, displayBounds: display
            )
            var startSeq: UInt64
            var startJPEG: Data?
            var startThumb: [UInt8]?
            if let base = screenBaseline {
                startSeq = base.seq
                startJPEG = base.jpeg
                startThumb = base.thumb
            } else {
                startSeq = frameSource.latestFrameSeq
                if let initial = try? await frameSource.captureFrame(
                    cropRect: cropRect, maxWidth: defaultMaxWidth, quality: defaultQuality,
                    minFrameSeq: nil, minCaptureTsMs: nil, timeoutMs: pollStepMs, idleGraceMs: 0
                ) {
                    startSeq = max(startSeq, initial.frameSeq)
                    startJPEG = initial.jpegData
                    startThumb = Self.thumbnail32(from: initial.jpegData)
                }
            }
            while true {
                if let blocked = checkWaitBlocked(actionID: actionID) { throw LiveControlRejectedError(blocked) }
                _ = try checkPidBinding()
                if let next = try? await frameSource.captureFrame(
                    cropRect: cropRect, maxWidth: defaultMaxWidth, quality: defaultQuality,
                    minFrameSeq: startSeq + 1, minCaptureTsMs: nil, timeoutMs: pollStepMs, idleGraceMs: 0
                ), next.frameSeq > startSeq {
                    if let blocked = checkWaitBlocked(actionID: actionID) { throw LiveControlRejectedError(blocked) }
                    _ = try checkPidBinding()
                    let changed: Bool
                    if let st = startThumb, let nt = Self.thumbnail32(from: next.jpegData) {
                        changed = !LiveControlAppleVisionOCR.thumbnailMatches(st, nt)
                    } else if let sj = startJPEG {
                        changed = next.jpegData != sj
                    } else {
                        changed = true
                    }
                    if changed { return }
                    startSeq = next.frameSeq
                }
                if let blocked = checkWaitBlocked(actionID: actionID) { throw LiveControlRejectedError(blocked) }
                let remaining = deadline - clock.nowMs()
                if remaining <= 0 { throw LiveControlRejectedError("wait_timeout") }
                await clock.sleep(ms: Int(min(Int64(pollStepMs), remaining)))
            }
        case .axContains, .axAbsent:
            guard let axDiff else { throw LiveControlRejectedError("wait_timeout") }
            let needle = text!.lowercased()
            while true {
                if let blocked = checkWaitBlocked(actionID: actionID) { throw LiveControlRejectedError(blocked) }
                let activeWin = try checkPidBinding()
                if let win = activeWin, !win.isExcluded,
                   let scan = await axDiff.scanLabelsAsync(
                       window: win, cropRect: win.bounds, deadlineMs: clock.nowMs() + LiveControlAXDiff.budgetMs,
                       isCancelled: { [weak self] in self?.checkWaitBlocked(actionID: actionID) != nil }
                   ) {
                    if let blocked = checkWaitBlocked(actionID: actionID) { throw LiveControlRejectedError(blocked) }
                    _ = try checkPidBinding()
                    let hasMatch = scan.labels.contains { $0.lowercased().contains(needle) }
                    if condition == .axContains && hasMatch {
                        return
                    }
                    if condition == .axAbsent && scan.complete && !hasMatch {
                        return
                    }
                }
                if let blocked = checkWaitBlocked(actionID: actionID) { throw LiveControlRejectedError(blocked) }
                let remaining = deadline - clock.nowMs()
                if remaining <= 0 { throw LiveControlRejectedError("wait_timeout") }
                await clock.sleep(ms: Int(min(Int64(pollStepMs), remaining)))
            }
        }
    }
    private func isStoppedOrTakenOver() -> Bool { stateLock.withLock { _userTakenOver || _stopped } }
    private func checkPreconditions() -> String? {
        if isStoppedOrTakenOver() { return "user_takeover" }
        if !isLeaseValid() { return "lease_lost" }
        if isScreenLocked() { return "screen_locked" }
        if isSecureInput() { return "secure_input" }
        return isStoppedOrTakenOver() ? "user_takeover" : nil
    }
    private func recordActionID(_ id: String) -> Bool {
        guard !id.isEmpty else { return true }
        return stateLock.withLock {
            if ringSet.contains(id) { return false }
            if ring.count < Self.idempotencyCapacity { ring.append(id) } else { ringSet.remove(ring[ringHead]); ring[ringHead] = id; ringHead = (ringHead + 1) % Self.idempotencyCapacity }
            ringSet.insert(id); return true
        }
    }
    private func resolveAXSnap(at pt: CGPoint, windowID: Int) -> LiveControlSnappedAX? {
        guard let c = axSnapper.elementAt(point: pt, timeoutMs: 30), c.interactive, !c.ambiguous, c.windowID == windowID else { return nil }
        let target = c.center; guard hypot(target.x - pt.x, target.y - pt.y) <= Self.snapRadiusPt else { return nil }
        return LiveControlSnappedAX(role: c.role, label: c.label, pt: target)
    }
}
public struct LiveControlMonotonicClock: LiveControlClock {
    private static let timebase: mach_timebase_info_data_t = { var i = mach_timebase_info_data_t(); mach_timebase_info(&i); return i }()
    public init() {}
    public func nowMs() -> Int64 { Int64(mach_continuous_time() * UInt64(Self.timebase.numer) / UInt64(Self.timebase.denom) / 1_000_000) }
    public func sleep(ms: Int) async { if ms > 0 { try? await Task.sleep(nanoseconds: UInt64(ms) * 1_000_000) } }
}
public struct LiveControlAppInstanceCandidate: Sendable, Equatable {
    public let pid: pid_t
    public let regular: Bool
    public let registered: Bool
    public let hasWindow: Bool
    public let hidden: Bool
    public let prohibited: Bool

    public init(
        pid: pid_t,
        regular: Bool,
        registered: Bool,
        hasWindow: Bool,
        hidden: Bool = false,
        prohibited: Bool = false
    ) {
        self.pid = pid
        self.regular = regular
        self.registered = registered
        self.hasWindow = hasWindow
        self.hidden = hidden
        self.prohibited = prohibited
    }
}

private final class UncheckedAXElementBox: @unchecked Sendable {
    let element: AXUIElement
    init(_ element: AXUIElement) { self.element = element }
}

public final class LiveControlMacAdapters: LiveControlInputSink, LiveControlWindowResolver, LiveControlAXSnapper, LiveControlCursorSink, @unchecked Sendable {
    private static let roles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuItem", "AXTab", "AXSlider", "AXDisclosureTriangle",
    ]
    internal struct ElectronAXReadbackOps: Sendable {
        var prepareAndReadBefore: @Sendable (pid_t) -> (before: String, readAfter: @Sendable () -> String?)?
        var timeoutMs: Int = 350
        var pollIntervalUs: useconds_t = 20_000
        var focusSettleUs: useconds_t = 15_000
        var sleepUs: @Sendable (useconds_t) -> Void = { usleep($0) }
        var nowMs: @Sendable () -> Int64 = { LiveControlMonotonicClock().nowMs() }
    }
    internal struct DisplayGeometry: Equatable, Sendable {
        let id: CGDirectDisplayID, bounds: CGRect, pixelWidth: Int, pixelHeight: Int
    }
    internal struct CoreAudioOps: Sendable {
        var defaultOutputDevice: @Sendable () -> AudioDeviceID?
        var isSettable: @Sendable (AudioDeviceID, AudioObjectPropertySelector, AudioObjectPropertyElement) -> Bool
        var getFloat: @Sendable (AudioDeviceID, AudioObjectPropertySelector, AudioObjectPropertyElement) -> Float?
        var setFloat: @Sendable (AudioDeviceID, AudioObjectPropertySelector, AudioObjectPropertyElement, Float) -> Bool
        var getUInt32: @Sendable (AudioDeviceID, AudioObjectPropertySelector, AudioObjectPropertyElement) -> UInt32?
        var setUInt32: @Sendable (AudioDeviceID, AudioObjectPropertySelector, AudioObjectPropertyElement, UInt32) -> Bool
    }
    private let geomLock = NSLock(); private var lastGeomFingerprint: Int?; private var geomGen = 1
    internal var displayProvider: @Sendable () -> [DisplayGeometry] = LiveControlMacAdapters.activeDisplays
    internal var coreAudio: CoreAudioOps = LiveControlMacAdapters.liveCoreAudioOps
    internal var systemEventPoster: @Sendable (CGEvent) -> Void = { $0.post(tap: .cghidEventTap) }
    internal var mouseEventSink: ((CGEvent) -> Void)?
    internal var keyboardEventSink: ((CGEvent) -> Void)?
    internal var isElectronDetector: @Sendable (pid_t) -> Bool = ElectronTargetDetector.isElectron
    internal var isWindowFrontmost: ((LiveControlWindowInfo) -> Bool)?
    internal var canPostSkyLightEvents: @Sendable () -> Bool = { BackgroundSkyLight.canPostEvents }
    internal var captureMenusForPID: (@Sendable (pid_t) -> [AXUIElement]?)?
    internal var foregroundHIDDriver = ForegroundHIDInputDriver()
    internal let menuGuard = LiveControlMenuGuard()
    internal var axActionHandler: LiveControlAXActionHandling?
    internal var makeKeyWindow: ((pid_t, CGWindowID) -> Bool)?
    internal var deactivateWindow: ((pid_t, CGWindowID) -> Bool)?
    internal var enableManualAccessibility: ((pid_t) -> Void)?
    internal var electronAXReadback: ElectronAXReadbackOps = LiveControlMacAdapters.liveElectronAXReadbackOps
    private let cursorOwnerID = UUID()
    private let cursorLock = NSLock(); private var cursorGeneration: UInt64 = 0; private var cursorStopped = false
    @MainActor internal var isVirtualDesktopCursorActive: (@MainActor () -> Bool)?
    public init() {
        self.axActionHandler = LiveControlAXActions(menuGuard: menuGuard)
    }
    public func cleanupOnStop() {
        menuGuard.closeAllOpenMenusAsync()
    }
    private func isTargetWindowFrontmost(_ window: LiveControlWindowInfo) -> Bool {
        if let isWindowFrontmost {
            return isWindowFrontmost(window)
        }
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == window.pid
    }
    private func activateManualAccessibility(pid: pid_t) {
        if let enableManualAccessibility {
            enableManualAccessibility(pid)
            return
        }
        let appEl = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appEl, 0.1)
        _ = AXUIElementSetAttributeValue(appEl, "AXManualAccessibility" as CFString, kCFBooleanTrue)
    }
    private static let liveElectronAXReadbackOps = ElectronAXReadbackOps(
        prepareAndReadBefore: { pid in
            guard AXIsProcessTrusted() else { return nil }
            let appEl = AXUIElementCreateApplication(pid)
            AXUIElementSetMessagingTimeout(appEl, 0.1)
            var focusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(appEl, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                  let focusedRef,
                  CFGetTypeID(focusedRef) == AXUIElementGetTypeID()
            else {
                return nil
            }
            let element = focusedRef as! AXUIElement
            AXUIElementSetMessagingTimeout(element, 0.1)
            var subroleRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(element, kAXSubroleAttribute as CFString, &subroleRef) == .success,
               (subroleRef as? String) == "AXSecureTextField"
            {
                return nil
            }
            var valueRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(element, kAXValueAttribute as CFString, &valueRef) == .success,
                  let before = valueRef as? String
            else {
                return nil
            }
            _ = AXUIElementSetAttributeValue(element, kAXFocusedAttribute as CFString, kCFBooleanTrue)
            let box = UncheckedAXElementBox(element)
            return (before: before, readAfter: {
                var ref: CFTypeRef?
                guard AXUIElementCopyAttributeValue(box.element, kAXValueAttribute as CFString, &ref) == .success else {
                    return nil
                }
                return ref as? String
            })
        }
    )
    final class CommitTracker { var posted = false }
    func mouse(_ w: LiveControlWindowInfo, _ shouldContinue: @escaping () -> String?, _ tracker: CommitTracker) -> BackgroundMouseDispatcher {
        var d = BackgroundMouseDispatcher(targetPID: w.pid, windowNumber: w.windowID, windowLayer: w.windowLayer, windowFrame: w.bounds, modifierFlags: [])
        d.skipPrimerWhenFrontmostFocused = true
        if w.windowLayer > 0 { d.isFrontmostFocused = { true } }
        if let mouseEventSink { d.eventSink = mouseEventSink; d.isFrontmostFocused = { true } }
        d.onPost = { tracker.posted = true }
        d.interruption = { guard let r = shouldContinue() else { return nil }; return tracker.posted ? (LiveControlPartialExecutionError(r) as Error) : LiveControlRejectedError(r) }
        return d
    }
    public func click(window: LiveControlWindowInfo, point: CGPoint, button: MouseButton, clicks: Int, shouldContinue: @escaping () -> String?) throws {
        let trackRightClickMenus = button == .right && (captureMenusForPID != nil || (mouseEventSink == nil && AXIsProcessTrusted()))
        let captureMenus: (pid_t) -> [AXUIElement]? = captureMenusForPID ?? { LiveControlMenuGuard.captureMenus(pid: $0) }
        let menusBefore: [AXUIElement]? = trackRightClickMenus ? captureMenus(window.pid) : nil
        func recordNewRightClickMenus() {
            guard trackRightClickMenus else { return }
            let menusAfter = captureMenus(window.pid)
            for menu in LiveControlMenuGuard.newlyOpenedMenus(before: menusBefore, after: menusAfter) {
                menuGuard.recordDirectMenu(menu, pid: window.pid)
            }
        }
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: window.bundleID, appName: window.appName) {
            try foregroundHIDDriver.click(window: window, point: point, button: button, clicks: clicks, shouldContinue: shouldContinue)
            recordNewRightClickMenus()
            return
        }
        if mouseEventSink == nil {
            let frontmost = isTargetWindowFrontmost(window)
            let isElectron = isElectronDetector(window.pid)
            if (!frontmost && !isElectron) || !canPostSkyLightEvents() {
                if let r = shouldContinue() { throw LiveControlRejectedError(r) }
                if let outcome = axActionHandler?.performClick(at: point, window: window, button: button, clicks: clicks, shouldContinue: shouldContinue) {
                    switch outcome {
                    case .performed:
                        return
                    case let .aborted(reason):
                        throw LiveControlRejectedError(reason)
                    case .uncertain:
                        throw LiveControlPartialExecutionError("ax_action_uncertain")
                    case .unsupported:
                        break
                    }
                }
            }
        }
        try mouse(window, shouldContinue, CommitTracker()).click(at: translatedWindowLocalPoint(screenPoint: point, windowFrame: window.bounds), button: button, clicks: clicks)
        recordNewRightClickMenus()
    }
    public func drag(window: LiveControlWindowInfo, from: CGPoint, to: CGPoint, shouldContinue: @escaping () -> String?) throws {
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: window.bundleID, appName: window.appName) {
            try foregroundHIDDriver.drag(window: window, from: from, to: to, shouldContinue: shouldContinue)
            return
        }
        let lf = translatedWindowLocalPoint(screenPoint: from, windowFrame: window.bounds), lt = translatedWindowLocalPoint(screenPoint: to, windowFrame: window.bounds)
        var h = try mouse(window, shouldContinue, CommitTracker()).startDrag(at: lf, button: .left)
        do { for s in 1...6 { let t = CGFloat(s) / 6.0; try h.move(to: CGPoint(x: lf.x + (lt.x - lf.x) * t, y: lf.y + (lt.y - lf.y) * t)); usleep(8000) }; try h.release(at: lt) }
        catch let e as LiveControlPartialExecutionError { try? h.release(at: lf); throw e } catch { try? h.release(at: lt); throw error }
    }
    public func scroll(window: LiveControlWindowInfo, point: CGPoint, dx: Int32, dy: Int32, shouldContinue: @escaping () -> String?) throws {
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: window.bundleID, appName: window.appName) {
            try foregroundHIDDriver.scroll(window: window, point: point, dx: dx, dy: dy, shouldContinue: shouldContinue)
            return
        }
        if mouseEventSink == nil, !canPostSkyLightEvents() {
            if let r = shouldContinue() { throw LiveControlRejectedError(r) }
            if let outcome = axActionHandler?.performScroll(at: point, window: window, dx: dx, dy: dy, shouldContinue: shouldContinue) {
                switch outcome {
                case .performed:
                    return
                case let .aborted(reason):
                    throw LiveControlRejectedError(reason)
                case .uncertain:
                    throw LiveControlPartialExecutionError("ax_action_uncertain")
                case .unsupported:
                    break
                }
            }
        }
        try mouse(window, shouldContinue, CommitTracker()).scroll(
            at: translatedWindowLocalPoint(screenPoint: point, windowFrame: window.bounds), dx: -dx, dy: -dy
        )
    }
    public func typeText(window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool, shouldContinue: @escaping () -> String?) throws {
        try typeText(window: window, point: point, text: text, submit: submit, shouldContinue: shouldContinue, verifyFocus: nil)
    }
    public func typeText(
        window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool,
        shouldContinue: @escaping () -> String?, verifyFocus: (() -> String?)?
    ) throws {
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: window.bundleID, appName: window.appName) {
            try foregroundHIDDriver.typeText(
                window: window, point: point, text: text, submit: submit,
                shouldContinue: shouldContinue, verifyFocus: verifyFocus
            )
            return
        }
        let tr = CommitTracker(); func abort(_ r: String) -> Error { tr.posted ? LiveControlPartialExecutionError(r) : LiveControlRejectedError(r) }
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        if let point {
            try mouse(window, shouldContinue, tr).click(at: translatedWindowLocalPoint(screenPoint: point, windowFrame: window.bounds), button: .left, clicks: 1)
            if let r = verifyFocus?() { throw LiveControlPartialExecutionError(r) }
        }
        let isElectron = isElectronDetector(window.pid)
        let frontmost = isTargetWindowFrontmost(window)
        let needsElectronBgActivation = isElectron && !frontmost && window.windowID != 0
        var shouldDeactivate = false
        var axReadback: (before: String, readAfter: @Sendable () -> String?)?

        if needsElectronBgActivation {
            activateManualAccessibility(pid: window.pid)
            let winID = CGWindowID(window.windowID)
            if let makeKeyWindow {
                shouldDeactivate = makeKeyWindow(window.pid, winID)
            } else {
                shouldDeactivate = BackgroundSkyLight.activateAndMakeKey(targetPID: window.pid, windowID: winID).activated
            }
            if !text.isEmpty {
                axReadback = electronAXReadback.prepareAndReadBefore(window.pid)
                if axReadback != nil, electronAXReadback.focusSettleUs > 0 {
                    electronAXReadback.sleepUs(electronAXReadback.focusSettleUs)
                }
            }
        }
        defer {
            if shouldDeactivate, !isTargetWindowFrontmost(window) {
                let deactivate = deactivateWindow ?? { BackgroundSkyLight.postActivation(targetPID: $0, windowID: $1, active: false) }
                _ = deactivate(window.pid, CGWindowID(window.windowID))
            }
        }

        let kb = BackgroundKeyboardDispatcher(
            targetPID: window.pid,
            useSkyLightAuth: isElectron,
            eventSink: keyboardEventSink
        )
        for ch in text { if let r = shouldContinue() { throw abort(r) }; try kb.typeText(String(ch)); tr.posted = true }

        if let axReadback, !text.isEmpty {
            let deadlineMs = electronAXReadback.nowMs() + Int64(max(0, electronAXReadback.timeoutMs))
            var finalOutcome: BackgroundPartialLanding.Outcome?
            while true {
                guard let after = axReadback.readAfter() else {
                    finalOutcome = nil
                    break
                }
                let outcome = BackgroundPartialLanding.evaluate(
                    before: axReadback.before,
                    after: after,
                    wanted: text
                )
                finalOutcome = outcome
                if outcome == .complete { break }
                if let r = shouldContinue() { throw abort(r) }
                if electronAXReadback.nowMs() >= deadlineMs { break }
                electronAXReadback.sleepUs(electronAXReadback.pollIntervalUs)
            }
            if let finalOutcome {
                switch finalOutcome {
                case .corrupted, .sendSuffix:
                    throw LiveControlPartialExecutionError("partial_text_landing")
                case .complete, .unchanged:
                    break
                }
            }
        }

        if submit {
            if let r = shouldContinue() { throw abort(r) }
            do { try kb.press(keyCombination: "return", shouldContinue: shouldContinue); tr.posted = true }
            catch let rej as LiveControlRejectedError where tr.posted { throw LiveControlPartialExecutionError(rej.reason) }
        }
    }
    public func pressKey(window: LiveControlWindowInfo, combo: String, shouldContinue: @escaping () -> String?) throws {
        if ForegroundHIDGuardPolicy.requiresForegroundHIDInput(bundleID: window.bundleID, appName: window.appName) {
            try foregroundHIDDriver.pressKey(window: window, combo: combo, shouldContinue: shouldContinue)
            return
        }
        let isElectron = isElectronDetector(window.pid)
        let frontmost = isTargetWindowFrontmost(window)
        let needsElectronBgActivation = isElectron && !frontmost && window.windowID != 0
        var shouldDeactivate = false
        if needsElectronBgActivation {
            activateManualAccessibility(pid: window.pid)
            let winID = CGWindowID(window.windowID)
            if let makeKeyWindow {
                shouldDeactivate = makeKeyWindow(window.pid, winID)
            } else {
                shouldDeactivate = BackgroundSkyLight.activateAndMakeKey(targetPID: window.pid, windowID: winID).activated
            }
        }
        defer {
            if shouldDeactivate, !isTargetWindowFrontmost(window) {
                let deactivate = deactivateWindow ?? { BackgroundSkyLight.postActivation(targetPID: $0, windowID: $1, active: false) }
                _ = deactivate(window.pid, CGWindowID(window.windowID))
            }
        }
        let kb = BackgroundKeyboardDispatcher(
            targetPID: window.pid,
            useSkyLightAuth: isElectron,
            eventSink: keyboardEventSink
        )
        try kb.press(keyCombination: combo, shouldContinue: shouldContinue)
    }
    private static let appAliases = [
        "微信": "WeChat", "访达": "Finder", "备忘录": "Notes", "日历": "Calendar", "终端": "Terminal",
        "浏览器": "Google Chrome", "谷歌浏览器": "Google Chrome", "chrome": "Google Chrome", "飞书": "Lark", "钉钉": "DingTalk",
        "企业微信": "WeCom", "邮件": "Mail", "信息": "Messages", "短信": "Messages", "音乐": "Music", "照片": "Photos",
        "计算器": "Calculator", "预览": "Preview", "提醒事项": "Reminders", "地图": "Maps", "活动监视器": "Activity Monitor",
        "vscode": "Visual Studio Code", "vs code": "Visual Studio Code", "系统设置": "System Settings", "设置": "System Settings",
    ]
    static func normalizeAppKey(_ value: String) -> String {
        let lower = value.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let stem = lower.hasSuffix(".app") ? String(lower.dropLast(4)) : lower
        return String(stem.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) && $0 != "." && $0 != "-" && $0 != "_" })
    }
    static func matchAppCandidate<T>(_ query: String, in candidates: [T], names: (T) -> [String?]) -> T? {
        let exact = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), norm = normalizeAppKey(query)
        guard !exact.isEmpty else { return nil }
        if let hit = candidates.first(where: { names($0).contains { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == exact } }) { return hit }
        return norm.isEmpty ? nil : candidates.first { names($0).contains { $0.map(normalizeAppKey) == norm } }
    }
    static func findAppBundleURL(matching query: String, in roots: [URL], fileManager fm: FileManager = .default) -> URL? {
        func ls(_ dir: URL, _ keys: [URLResourceKey]) -> [URL] {
            ((try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: keys, options: [.skipsHiddenFiles])) ?? []).sorted { $0.lastPathComponent < $1.lastPathComponent }
        }
        let bundles = roots.flatMap { ls($0, [.isDirectoryKey]).flatMap { entry -> [URL] in
            if entry.pathExtension.lowercased() == "app" { return [entry] }
            guard (try? entry.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else { return [] }
            return ls(entry, []).filter { $0.pathExtension.lowercased() == "app" }
        } }
        return matchAppCandidate(query, in: bundles) { [$0.deletingPathExtension().lastPathComponent] }
    }
    public static func selectBestRunningAppIndex(_ candidates: [LiveControlAppInstanceCandidate]) -> Int? {
        guard !candidates.isEmpty else { return nil }
        let nonProhibited = candidates.indices.filter { !candidates[$0].prohibited }
        let pool = nonProhibited.isEmpty ? Array(candidates.indices) : nonProhibited
        var bestIndex: Int?
        var bestScore = -1
        for index in pool {
            let c = candidates[index]
            let score = (c.regular ? 8 : 0) + (c.registered ? 4 : 0) + (c.hasWindow ? 2 : 0) + (c.hidden ? 0 : 1)
            if score > bestScore {
                bestScore = score
                bestIndex = index
            }
        }
        return bestIndex
    }
    private static func sameBundleURL(_ lhs: URL?, _ rhs: URL?) -> Bool {
        guard let lhs, let rhs else { return false }
        return lhs.standardizedFileURL.resolvingSymlinksInPath().path == rhs.standardizedFileURL.resolvingSymlinksInPath().path
    }
    private static func matchExactOrNormalizedRunningApplications(_ query: String, in apps: [NSRunningApplication]) -> [NSRunningApplication] {
        let exact = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let norm = normalizeAppKey(query)
        guard !exact.isEmpty else { return [] }
        let eligible = apps.filter { $0.activationPolicy != .prohibited }
        func appNames(_ app: NSRunningApplication) -> [String?] {
            [app.localizedName, app.bundleIdentifier, app.bundleURL?.deletingPathExtension().lastPathComponent]
        }
        let exactMatches = eligible.filter { app in
            appNames(app).contains { $0?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == exact }
        }
        if !exactMatches.isEmpty { return exactMatches }
        guard !norm.isEmpty else { return [] }
        return eligible.filter { app in
            appNames(app).contains { $0.map(normalizeAppKey) == norm }
        }
    }
    /// Pure helper for single-bundle partial matching (e.g. `"剪映"` -> `"剪映专业版"`).
    /// Matches ONLY display/bundle names (never `bundleIdentifier`), skips `.prohibited` processes,
    /// and requires all matches to share a single bundle ID with at least one `.regular` process.
    internal static func matchPartialAppIndices<T>(
        _ query: String,
        in apps: [T],
        displayNames: (T) -> [String?],
        bundleID: (T) -> String?,
        isRegular: (T) -> Bool,
        isProhibited: (T) -> Bool
    ) -> [Int] {
        let needle = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard needle.count >= 2 else { return [] }
        let matched = apps.indices.filter { idx in
            let app = apps[idx]
            guard !isProhibited(app) else { return false }
            return displayNames(app).contains { name in
                guard let name, !name.isEmpty else { return false }
                return name.lowercased().contains(needle)
            }
        }
        guard !matched.isEmpty else { return [] }
        let bundleIDs = Set(matched.map { bundleID(apps[$0]) ?? "" })
        guard bundleIDs.count == 1, matched.contains(where: { isRegular(apps[$0]) }) else {
            return []
        }
        return matched
    }
    public func openApp(_ name: String) throws { try openApp(name, shouldContinue: { nil }) }
    public func openApp(_ name: String, shouldContinue: @escaping () -> String?) throws {
        let ws = NSWorkspace.shared, trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let basename = trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
        let canonical = Self.appAliases[basename.lowercased()] ?? Self.appAliases[Self.normalizeAppKey(basename)] ?? basename
        func checkVault(_ bundleID: String?, _ appName: String?) throws {
            if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: bundleID, appName: appName) { throw LiveControlRejectedError("permission_denied") }
        }
        try checkVault(trimmed, canonical)
        func open(_ url: URL) throws {
            try checkVault(Bundle(url: url)?.bundleIdentifier, url.deletingPathExtension().lastPathComponent)
            if let reason = shouldContinue() { throw LiveControlRejectedError(reason) }
            ws.openApplication(at: url, configuration: .init())
        }
        func activateBestRunning(_ matchedRunning: [NSRunningApplication]) throws -> Bool {
            guard !matchedRunning.isEmpty else { return false }
            let windowPIDs = Set(
                (Self.listWindows() ?? [])
                    .filter { $0.info.windowLayer == 0 && $0.alpha > 0 && $0.info.bounds.width >= 40 && $0.info.bounds.height >= 40 }
                    .map(\.info.pid)
            )
            let candidates = matchedRunning.map { app in
                LiveControlAppInstanceCandidate(
                    pid: app.processIdentifier,
                    regular: app.activationPolicy == .regular,
                    registered: app.bundleIdentifier.map { Self.sameBundleURL(app.bundleURL, ws.urlForApplication(withBundleIdentifier: $0)) } ?? false,
                    hasWindow: windowPIDs.contains(app.processIdentifier),
                    hidden: app.isHidden,
                    prohibited: app.activationPolicy == .prohibited
                )
            }
            guard let bestIdx = Self.selectBestRunningAppIndex(candidates) else { return false }
            let app = matchedRunning[bestIdx]
            try checkVault(app.bundleIdentifier, app.localizedName)
            try checkVault(app.bundleIdentifier, app.bundleURL?.deletingPathExtension().lastPathComponent)
            if let reason = shouldContinue() { throw LiveControlRejectedError(reason) }
            app.activate(options: [])
            return true
        }
        if let url = ws.urlForApplication(withBundleIdentifier: trimmed) { try open(url); return }
        let running = ws.runningApplications
        if try activateBestRunning(Self.matchExactOrNormalizedRunningApplications(canonical, in: running)) { return }
        let fm = FileManager.default
        let roots = ["/Applications", "/System/Applications", "/System/Applications/Utilities"].map(URL.init(fileURLWithPath:))
            + [fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications")]
        if let url = Self.findAppBundleURL(matching: canonical, in: roots, fileManager: fm) { try open(url); return }
        if canonical.lowercased() == "finder" { try open(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")); return }
        let partialIndices = Self.matchPartialAppIndices(
            canonical,
            in: running,
            displayNames: { [$0.localizedName, $0.bundleURL?.deletingPathExtension().lastPathComponent] },
            bundleID: { $0.bundleIdentifier },
            isRegular: { $0.activationPolicy == .regular },
            isProhibited: { $0.activationPolicy == .prohibited }
        )
        if try activateBestRunning(partialIndices.map { running[$0] }) { return }
        throw LiveControlRejectedError("unsupported_action")
    }
    public func openURL(_ url: URL) throws { try openURL(url, shouldContinue: { nil }) }
    public func openURL(_ url: URL, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        guard NSWorkspace.shared.open(url) else { throw LiveControlRejectedError("unsupported_action") }
    }
    private static let hidSystemKeys: [String: Int32] = [
        "brightness_up": NX_KEYTYPE_BRIGHTNESS_UP, "brightness_down": NX_KEYTYPE_BRIGHTNESS_DOWN,
        "play_pause": NX_KEYTYPE_PLAY, "next_track": NX_KEYTYPE_NEXT, "previous_track": NX_KEYTYPE_PREVIOUS,
    ]
    private static func outputAddress(_ sel: AudioObjectPropertySelector, _ el: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: sel, mScope: kAudioDevicePropertyScopeOutput, mElement: el)
    }
    internal static let liveCoreAudioOps = CoreAudioOps(
        defaultOutputDevice: {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            var dev = AudioDeviceID(kAudioObjectUnknown), size = UInt32(MemoryLayout<AudioDeviceID>.size)
            guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &dev) == noErr, dev != kAudioObjectUnknown else { return nil }
            return dev
        },
        isSettable: { dev, sel, el in
            var addr = outputAddress(sel, el), settable: DarwinBoolean = false
            return AudioObjectHasProperty(dev, &addr) && AudioObjectIsPropertySettable(dev, &addr, &settable) == noErr && settable.boolValue
        },
        getFloat: { dev, sel, el in
            var addr = outputAddress(sel, el), val: Float32 = 0, size = UInt32(MemoryLayout<Float32>.size)
            return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &val) == noErr ? Float(val) : nil
        },
        setFloat: { dev, sel, el, val in
            var addr = outputAddress(sel, el), v = Float32(val)
            return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<Float32>.size), &v) == noErr
        },
        getUInt32: { dev, sel, el in
            var addr = outputAddress(sel, el), val: UInt32 = 0, size = UInt32(MemoryLayout<UInt32>.size)
            return AudioObjectGetPropertyData(dev, &addr, 0, nil, &size, &val) == noErr ? val : nil
        },
        setUInt32: { dev, sel, el, val in
            var addr = outputAddress(sel, el), v = val
            return AudioObjectSetPropertyData(dev, &addr, 0, nil, UInt32(MemoryLayout<UInt32>.size), &v) == noErr
        }
    )
    internal static func makeSystemDefinedEvent(keyType: Int32, isDown: Bool) -> CGEvent? {
        let build: @Sendable () -> CGEvent? = {
            let flag = Int(isDown ? NX_KEYDOWN : NX_KEYUP)
            return NSEvent.otherEvent(
                with: .systemDefined, location: .zero, modifierFlags: NSEvent.ModifierFlags(rawValue: UInt(flag << 8)),
                timestamp: 0, windowNumber: 0, context: nil, subtype: Int16(NX_SUBTYPE_AUX_CONTROL_BUTTONS),
                data1: (Int(keyType) << 16) | (flag << 8), data2: -1
            )?.cgEvent
        }
        return Thread.isMainThread ? build() : DispatchQueue.main.sync(execute: build)
    }
    public func performSystemAction(action: String, value: Int?, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        guard LiveControlAction.isValidSystem(action, value: value) else { throw LiveControlRejectedError("unsupported_action") }
        if let keyType = Self.hidSystemKeys[action] {
            guard let down = Self.makeSystemDefinedEvent(keyType: keyType, isDown: true),
                  let up = Self.makeSystemDefinedEvent(keyType: keyType, isDown: false) else {
                throw LiveControlRejectedError("unsupported_action")
            }
            if let r = shouldContinue() { throw LiveControlRejectedError(r) }
            systemEventPoster(down)
            defer { systemEventPoster(up) }
            if let r = shouldContinue() { throw LiveControlPartialExecutionError(r) }
            return
        }
        guard let dev = coreAudio.defaultOutputDevice() else { throw LiveControlRejectedError("unsupported_action") }
        let main = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        let virtualVol = kAudioHardwareServiceDeviceProperty_VirtualMainVolume
        let scalarVol = kAudioDevicePropertyVolumeScalar, muteProp = kAudioDevicePropertyMute
        func volTargets() -> [(AudioObjectPropertySelector, AudioObjectPropertyElement)] {
            if coreAudio.isSettable(dev, virtualVol, main) { return [(virtualVol, main)] }
            if coreAudio.isSettable(dev, scalarVol, 0) { return [(scalarVol, 0)] }
            return [UInt32(1), UInt32(2)].filter { coreAudio.isSettable(dev, scalarVol, $0) }.map { (scalarVol, $0) }
        }
        func muteTargets() -> [AudioObjectPropertyElement] {
            if coreAudio.isSettable(dev, muteProp, main) { return [main] }
            return [UInt32(1), UInt32(2)].filter { coreAudio.isSettable(dev, muteProp, $0) }
        }
        func readVolume() -> Float? {
            let vals = volTargets().compactMap { coreAudio.getFloat(dev, $0.0, $0.1) }
            return vals.isEmpty ? nil : vals.reduce(0, +) / Float(vals.count)
        }
        func writeAll<T>(_ items: [T], alreadyMutated: Bool = false, _ write: (T) -> Bool) throws {
            guard !items.isEmpty else { if !alreadyMutated { throw LiveControlRejectedError("unsupported_action") }; return }
            var wrote = alreadyMutated
            for item in items {
                guard write(item) else {
                    throw wrote ? (LiveControlPartialExecutionError("audio_partial_write") as Error) : LiveControlRejectedError("unsupported_action")
                }
                wrote = true
            }
        }
        func writeVolume(_ level: Float) throws {
            let clamped = min(1.0, max(0.0, level))
            try writeAll(volTargets()) { coreAudio.setFloat(dev, $0.0, $0.1, clamped) }
        }
        func writeMute(_ muted: Bool, alreadyMutated: Bool = false) throws {
            let flag: UInt32 = muted ? 1 : 0
            try writeAll(muteTargets(), alreadyMutated: alreadyMutated) { coreAudio.setUInt32(dev, muteProp, $0, flag) }
        }
        func unmuteIfMuted() throws {
            if muteTargets().contains(where: { (coreAudio.getUInt32(dev, muteProp, $0) ?? 0) != 0 }) {
                try writeMute(false, alreadyMutated: true)
            }
        }
        switch action {
        case "volume_up":
            guard let cur = readVolume() else { throw LiveControlRejectedError("unsupported_action") }
            try writeVolume(cur + 0.125); try unmuteIfMuted()
        case "volume_down":
            guard let cur = readVolume() else { throw LiveControlRejectedError("unsupported_action") }
            try writeVolume(cur - 0.125)
        case "set_volume":
            guard let v = value else { throw LiveControlRejectedError("unsupported_action") }
            try writeVolume(Float(v) / 100.0)
            if v > 0 { try unmuteIfMuted() }
        case "mute": try writeMute(true)
        case "unmute": try writeMute(false)
        default: throw LiveControlRejectedError("unsupported_action")
        }
    }
    private static func boolFlag(_ value: Any?) -> Bool? {
        if let b = value as? Bool { return b }
        if let n = value as? NSNumber { return n.boolValue }
        return nil
    }
    private static func intFlag(_ value: Any?) -> Int? {
        if let i = value as? Int { return i }
        if let n = value as? NSNumber { return n.intValue }
        return nil
    }
    public static func isSessionLocked(_ session: [String: Any]?) -> Bool {
        isSessionLocked(session, consoleLocked: nil, consoleUsers: nil, uid: 0)
    }
    public static func isSessionLocked(
        _ session: [String: Any]?,
        consoleLocked: Bool?,
        consoleUsers: [[String: Any]]?,
        uid: UInt32
    ) -> Bool {
        guard let session else { return true }
        if boolFlag(session["CGSSessionScreenIsLocked"]) == true
            || boolFlag(session[kCGSessionOnConsoleKey as String]) == false
            || boolFlag(session[kCGSessionLoginDoneKey as String]) == false
        {
            return true
        }
        if let mine = consoleUsers?.first(where: { intFlag($0["kCGSSessionUserIDKey"]) == Int(uid) }) {
            if boolFlag(mine["kCGSSessionOnConsoleKey"]) == false
                || boolFlag(mine["CGSSessionScreenIsLocked"]) == true
            {
                return true
            }
        }
        if consoleLocked == true {
            return true
        }
        return false
    }
    internal static func readIOKitConsoleLockState() -> (consoleLocked: Bool?, consoleUsers: [[String: Any]]?) {
        let root = IORegistryGetRootEntry(kIOMainPortDefault)
        guard root != 0 else { return (nil, nil) }
        defer { IOObjectRelease(root) }
        let lockedVal = IORegistryEntryCreateCFProperty(root, "IOConsoleLocked" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        let usersVal = IORegistryEntryCreateCFProperty(root, "IOConsoleUsers" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue()
        return (boolFlag(lockedVal), usersVal as? [[String: Any]])
    }
    /// Checks only explicit screen-lock flags (never treats a headless `nil` session as locked),
    /// matching `ScreenAccess.isScreenLocked` / `ComputerUseCore.requireUnlocked` semantics.
    public static func isScreenLockFlagSet(
        _ session: [String: Any]?,
        consoleLocked: Bool?,
        consoleUsers: [[String: Any]]?,
        uid: UInt32
    ) -> Bool {
        if let session, boolFlag(session["CGSSessionScreenIsLocked"]) == true {
            return true
        }
        if consoleLocked == true {
            return true
        }
        if let mine = consoleUsers?.first(where: { intFlag($0["kCGSSessionUserIDKey"]) == Int(uid) }),
           boolFlag(mine["CGSSessionScreenIsLocked"]) == true
        {
            return true
        }
        return false
    }
    public static func liveScreenLockFlagSet() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let (consoleLocked, consoleUsers) = readIOKitConsoleLockState()
        return isScreenLockFlagSet(session, consoleLocked: consoleLocked, consoleUsers: consoleUsers, uid: getuid())
    }
    public static func liveSessionLocked() -> Bool {
        let session = CGSessionCopyCurrentDictionary() as? [String: Any]
        let (consoleLocked, consoleUsers) = readIOKitConsoleLockState()
        return isSessionLocked(session, consoleLocked: consoleLocked, consoleUsers: consoleUsers, uid: getuid())
    }
    public static func defaultIsScreenLocked() -> Bool {
        ScreenAccess.isScreenLocked() || liveSessionLocked()
    }

    static func resolveActiveWindow(frontmostPID: pid_t, frontmostBundleID: String?, frontmostName: String?, windows: [LiveControlWindowInfo]) -> LiveControlWindowInfo? {
        guard !LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: frontmostBundleID, appName: frontmostName) else { return nil }
        let skipOwn = LiveControlPrivacyPolicy.shouldExclude(bundleID: frontmostBundleID, appName: frontmostName)
        return windows.first { $0.windowLayer == 0 && (skipOwn || $0.pid == frontmostPID) && !$0.isExcluded }
    }
    public func activeWindow() -> LiveControlWindowInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return Self.resolveActiveWindow(frontmostPID: app.processIdentifier, frontmostBundleID: app.bundleIdentifier, frontmostName: app.localizedName, windows: visibleWindows())
    }
    public func window(id: Int) -> LiveControlWindowInfo? {
        // A vault may have come to the front since the last observed frame.
        let app = NSWorkspace.shared.frontmostApplication
        return Self.resolveWindow(id: id, frontmostBundleID: app?.bundleIdentifier, frontmostName: app?.localizedName, windows: visibleWindows())
    }
    static func resolveWindow(id: Int, frontmostBundleID: String?, frontmostName: String?, windows: [LiveControlWindowInfo]) -> LiveControlWindowInfo? {
        guard !LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: frontmostBundleID, appName: frontmostName) else { return nil }
        return windows.first { $0.windowID == id && !$0.isExcluded }
    }
    typealias WindowRow = (info: LiveControlWindowInfo, alpha: Double, isInteractiveOverlay: Bool)
    private static func isTargetable(_ row: WindowRow) -> Bool {
        let layer = row.info.windowLayer, minSize: CGFloat = layer == 0 ? 40 : 12
        return row.alpha > 0 && (layer == 0 || ((1...101).contains(layer) && row.isInteractiveOverlay))
            && row.info.bounds.width >= minSize && row.info.bounds.height >= minSize && !row.info.isExcluded
    }
    public func visibleWindows() -> [LiveControlWindowInfo] {
        Self.listWindows()?.filter(Self.isTargetable).map(\.info) ?? []
    }
    public func windowAt(point: CGPoint) -> LiveControlWindowHit {
        let app = NSWorkspace.shared.frontmostApplication
        return Self.resolveWindowAt(point: point, frontmostBundleID: app?.bundleIdentifier, frontmostName: app?.localizedName, windows: Self.listWindows())
    }
    static func resolveWindowAt(point: CGPoint, frontmostBundleID: String?, frontmostName: String?, windows: @autoclosure () -> [WindowRow]?) -> LiveControlWindowHit {
        guard !LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: frontmostBundleID, appName: frontmostName), let windows = windows() else { return .blockedVault }
        let atPoint = windows.lazy.filter { $0.alpha > 0 && $0.info.windowLayer >= 0 && $0.info.bounds.contains(point) }
        if atPoint.contains(where: { LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: $0.info.bundleID, appName: $0.info.appName) }) { return .blockedVault }
        return atPoint.first(where: Self.isTargetable).map { .window($0.info) } ?? .none
    }
    public func displayBounds(containing rect: CGRect?) -> CGRect { Self.captureDisplay(containing: rect).frame }
    public func displayID(containing rect: CGRect?) -> UInt32 {
        if let rect, !rect.isEmpty {
            let ds = displayProvider()
            let area: (CGRect) -> CGFloat = { let i = $0.intersection(rect); return (i.isNull || i.isEmpty) ? 0 : i.width * i.height }
            if let best = ds.max(by: { area($0.bounds) < area($1.bounds) }), area(best.bounds) > 0 { return best.id }
            if let first = ds.first { return first.id }
        }
        return Self.captureDisplay(containing: rect).id
    }
    package static func captureDisplay(containing rect: CGRect?) -> (id: CGDirectDisplayID, frame: CGRect) {
        let main = CGMainDisplayID()
        var count: UInt32 = 0, ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard let rect, !rect.isEmpty, CGGetActiveDisplayList(16, &ids, &count) == .success else { return (main, CGDisplayBounds(main)) }
        let displays = ids.prefix(Int(count)).map { ($0, CGDisplayBounds($0)) }
        return displays.max {
            let a = $0.1.intersection(rect), b = $1.1.intersection(rect)
            return a.width * a.height < b.width * b.height
        } ?? (main, CGDisplayBounds(main))
    }
    internal static func activeDisplays() -> [DisplayGeometry] {
        var count: UInt32 = 0; var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        guard CGGetActiveDisplayList(16, &ids, &count) == .success else { return [] }
        return ids.prefix(Int(count)).sorted().map { d in
            let m = CGDisplayCopyDisplayMode(d)
            return DisplayGeometry(id: d, bounds: CGDisplayBounds(d), pixelWidth: m?.pixelWidth ?? 0, pixelHeight: m?.pixelHeight ?? 0)
        }
    }
    internal func currentGeomGen(displays: [DisplayGeometry]) -> Int {
        var h = Hasher()
        for d in displays.sorted(by: { $0.id < $1.id }) {
            h.combine(d.id); h.combine(Int(d.bounds.minX)); h.combine(Int(d.bounds.minY))
            h.combine(Int(d.bounds.width)); h.combine(Int(d.bounds.height)); h.combine(d.pixelWidth); h.combine(d.pixelHeight)
        }
        let fp = h.finalize()
        return geomLock.withLock { if let prev = lastGeomFingerprint, prev != fp { geomGen += 1 }; lastGeomFingerprint = fp; return geomGen }
    }
    public func currentGeomGen() -> Int { currentGeomGen(displays: displayProvider()) }
    private static func listWindows() -> [WindowRow]? {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else { return nil }
        let apps = Dictionary(uniqueKeysWithValues: NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) })
        return raw.compactMap { i in
            guard let layer = (i[kCGWindowLayer] as? NSNumber)?.intValue, let wid = (i[kCGWindowNumber] as? NSNumber)?.intValue,
                  let pid = (i[kCGWindowOwnerPID] as? NSNumber)?.int32Value, let b = i[kCGWindowBounds],
                  let rect = CGRect(dictionaryRepresentation: b as! CFDictionary) else { return nil }
            let app = apps[pid]
            let name = (i[kCGWindowOwnerName] as? String) ?? app?.localizedName ?? ""
            let window = LiveControlWindowInfo(windowID: wid, pid: pid, appName: name, bundleID: app?.bundleIdentifier ?? "", bounds: rect, windowLayer: layer)
            let alpha = (i[kCGWindowAlpha] as? NSNumber)?.doubleValue ?? 1
            return (window, alpha, app?.activationPolicy == .regular)
        }
    }
    private static func axRectRole(_ el: AXUIElement) -> (String, CGRect)? {
        var r: CFTypeRef?, p: CFTypeRef?, s: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &r) == .success, let role = r as? String,
              AXUIElementCopyAttributeValue(el, kAXPositionAttribute as CFString, &p) == .success, AXUIElementCopyAttributeValue(el, kAXSizeAttribute as CFString, &s) == .success else { return nil }
        var o = CGPoint.zero, sz = CGSize.zero; guard AXValueGetValue(p as! AXValue, .cgPoint, &o), AXValueGetValue(s as! AXValue, .cgSize, &sz), sz.width > 0, sz.height > 0 else { return nil }
        return (role, CGRect(origin: o, size: sz))
    }
    internal static func isAmbiguousSibling<T>(_ siblings: [T], point: CGPoint, maxSiblings: Int = 64, read: (T) -> (role: String, frame: CGRect)?) -> Bool {
        siblings.count > maxSiblings || siblings.contains {
            guard let (kr, kf) = read($0) else { return true }
            return roles.contains(kr) && hypot(max(kf.minX - point.x, 0, point.x - kf.maxX), max(kf.minY - point.y, 0, point.y - kf.maxY)) <= 12
        }
    }
    public func elementAt(point: CGPoint, timeoutMs: Int) -> LiveControlAXCandidate? {
        let sys = AXUIElementCreateSystemWide(); AXUIElementSetMessagingTimeout(sys, Float(max(5, timeoutMs)) / 1000.0)
        var el: AXUIElement?; guard AXUIElementCopyElementAtPosition(sys, Float(point.x), Float(point.y), &el) == .success, let el else { return nil }
        AXUIElementSetMessagingTimeout(el, Float(max(5, timeoutMs)) / 1000.0); guard let (role, frame) = Self.axRectRole(el) else { return nil }
        let interactive = Self.roles.contains(role); var titleRef: CFTypeRef?, winRef: CFTypeRef?; _ = AXUIElementCopyAttributeValue(el, kAXTitleAttribute as CFString, &titleRef)
        var wid = RemoteWindowInput.windowID(of: el).map(Int.init)
        if wid == nil, AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &winRef) == .success, let w = winRef { wid = RemoteWindowInput.windowID(of: w as! AXUIElement).map(Int.init) }
        var ambiguous = true
        if interactive {
            var pRef: CFTypeRef?, kRef: CFTypeRef?
            if AXUIElementCopyAttributeValue(el, kAXParentAttribute as CFString, &pRef) == .success, let p = pRef,
               AXUIElementCopyAttributeValue(p as! AXUIElement, kAXChildrenAttribute as CFString, &kRef) == .success, let kids = kRef as? [AXUIElement] {
                ambiguous = Self.isAmbiguousSibling(kids.filter { !CFEqual($0, el) }, point: point, read: Self.axRectRole)
            }
        }
        return LiveControlAXCandidate(role: role, label: (titleRef as? String) ?? "", frame: frame, interactive: interactive, windowID: wid, ambiguous: ambiguous)
    }
    private static func resolveDisplayAndCenter(for point: CGPoint, window: LiveControlWindowInfo?) -> (CGDirectDisplayID, CGPoint) {
        let probe = window.map { CGPoint(x: $0.bounds.midX, y: $0.bounds.midY) } ?? point
        var displayID = CGMainDisplayID(), hit: CGDirectDisplayID = 0, count: UInt32 = 0
        if CGGetDisplaysWithPoint(probe, 1, &hit, &count) == .success, count > 0 { displayID = hit }
        else if CGGetDisplaysWithPoint(point, 1, &hit, &count) == .success, count > 0 { displayID = hit }
        let targetAppKit = appKitScreenPoint(from: Point<AXScreenSpace>(point)).cgPoint
        let mouseScreen = NSScreen.screens.first(where: { $0.frame.contains(NSEvent.mouseLocation) })?.frame
        let screenAppKit = mouseScreen ?? VirtualDesktopClickRipple.appKitRect(fromScreenRect: CGDisplayBounds(displayID))
        return (displayID, DaemonCursor.firstLanding(windowCenter: targetAppKit, screen: screenAppKit, confinementAppKitBounds: nil))
    }
    @MainActor
    private func prepareCursor(initialCenter: CGPoint) -> Bool {
        let cursor = DaemonCursor.shared
        let vdActive = isVirtualDesktopCursorActive?()
            ?? (cursor.confinementAppKitBounds != nil && SessionRegistry.shared.hasActiveOrActivatingSession)
        if vdActive { return false }
        let ripple = VirtualDesktopClickRipple.shared
        let needsInitial = cursor.ownerToken != cursorOwnerID || cursor.visibleAXScreenPoint == nil
        cursor.onPoseApplied = nil
        cursor.ownerToken = cursorOwnerID
        ripple.confinementAppKitBounds = nil
        cursor.confinementAppKitBounds = nil
        ripple.hideCursorBadge()
        cursor.emitClickRipples = true
        if needsInitial {
            if cursor.visibleAXScreenPoint == nil {
                cursor.hidePanel()
                cursor.syncPose(toScreenPoint: initialCenter)
            }
            cursor.setSuspended(false)
            if cursor.visibleAXScreenPoint == nil { cursor.showPanel() }
        } else if cursor.suspended {
            cursor.setSuspended(false)
        }
        return true
    }
    @MainActor
    internal static func releaseCursor(ownerID: UUID) {
        guard DaemonCursor.shared.ownerToken == ownerID else { return }
        DaemonCursor.shared.tearDown()
    }
    internal func currentCursorGenerationForTesting() -> UInt64 { cursorLock.withLock { cursorGeneration } }
    @MainActor
    internal func applyCursorGlide(
        to point: CGPoint, kind: ActionOverlayKind, window: LiveControlWindowInfo?, generation: UInt64
    ) {
        guard cursorLock.withLock({ !cursorStopped && cursorGeneration == generation }) else { return }
        let (displayID, initialCenter) = Self.resolveDisplayAndCenter(for: point, window: window)
        guard prepareCursor(initialCenter: initialCenter) else { return }
        let p = appKitScreenPoint(from: Point<AXScreenSpace>(point)).cgPoint
        let frame = window?.bounds ?? CGRect(origin: point, size: CGSize(width: 1, height: 1))
        let anchor: CursorAnchor = .display(screenID: displayID)
        try? DaemonCursor.shared.runApproachThenAction(
            kind: kind, target: anchor, fallbackScreenPoint: p, fallbackWindowFrame: frame,
            tracking: ActionOverlayTracking { ActionOverlayPlacement(screenPoint: p, target: anchor, windowFrame: frame) },
            nonBlocking: true, perform: {}
        )
    }
    @discardableResult
    internal func scheduleCursor(to point: CGPoint, kind: ActionOverlayKind, window: LiveControlWindowInfo?) -> Task<Void, Never>? {
        guard let gen: UInt64 = cursorLock.withLock({
            guard !cursorStopped else { return nil }
            cursorGeneration &+= 1
            return cursorGeneration
        }) else { return nil }
        return Task { @MainActor [weak self] in self?.applyCursorGlide(to: point, kind: kind, window: window, generation: gen) }
    }
    public func glide(to point: CGPoint, kind: ActionOverlayKind, window: LiveControlWindowInfo?) {
        _ = scheduleCursor(to: point, kind: kind, window: window)
    }
    public func drag(from: CGPoint, to: CGPoint, window: LiveControlWindowInfo?) {
        _ = scheduleCursor(to: to, kind: .drag(button: .left), window: window)
    }
    public func currentPoint() -> CGPoint? { CGEvent(source: nil)?.location }
    @discardableResult
    internal func resetTask() -> Task<Void, Never> {
        cursorLock.withLock { cursorStopped = true; cursorGeneration &+= 1 }
        let ownerID = cursorOwnerID
        return Task { @MainActor in LiveControlMacAdapters.releaseCursor(ownerID: ownerID) }
    }
    public func reset() { _ = resetTask() }
}
