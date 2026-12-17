import AppKit
import ApplicationServices
import CUShared
import Darwin
import Foundation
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
public enum LiveControlAction: Sendable, Equatable {
    case click(x: Double, y: Double, button: MouseButton, clicks: Int)
    case drag(x: Double, y: Double, x2: Double, y2: Double)
    case scroll(x: Double, y: Double, dx: Int32, dy: Int32); case type(x: Double?, y: Double?, text: String, submit: Bool)
    case key(String); case openApp(String); case openURL(String); case wait(ms: Int); case invalid(String)
    var isWindowScoped: Bool { switch self { case .click, .drag, .scroll, .type, .key: true; default: false } }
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
    public let cursorPt: CGPoint?, postActionTsMs: Int64?, elapsedMs: Int64, nextFrame: LiveControlFrame?
}
public struct LiveControlRejectedError: Error, Sendable { public let reason: String; public init(_ reason: String) { self.reason = reason } }
public struct LiveControlPartialExecutionError: Error, Sendable { public let reason: String; public init(_ reason: String) { self.reason = reason } }
public protocol LiveControlFrameSource: Sendable {
    func captureFrame(cropRect: CGRect, maxWidth: Int, quality: Double, minFrameSeq: UInt64?, minCaptureTsMs: Int64?, timeoutMs: Int, idleGraceMs: Int) async throws -> LiveControlFrame
    func stopCapture()
    func warmUp(cropRect: CGRect, maxWidth: Int) async
    var latestFrameSeq: UInt64 { get }
    var captureClockMs: Int64? { get }
}
public extension LiveControlFrameSource {
    func warmUp(cropRect: CGRect, maxWidth: Int) async {}
    var latestFrameSeq: UInt64 { 0 }
    var captureClockMs: Int64? { nil }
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
    func pressKey(window: LiveControlWindowInfo, combo: String, shouldContinue: @escaping () -> String?) throws
    func openApp(_ nameOrBundle: String) throws; func openURL(_ url: URL) throws
    func openApp(_ nameOrBundle: String, shouldContinue: @escaping () -> String?) throws
    func openURL(_ url: URL, shouldContinue: @escaping () -> String?) throws
}
public extension LiveControlInputSink {
    func openApp(_ nameOrBundle: String, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        try openApp(nameOrBundle)
    }
    func openURL(_ url: URL, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        try openURL(url)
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
        let activeWindow: LiveControlWindowInfo?, cropRect: CGRect, visibleWindows: [LiveControlWindowInfo]
    }
    private struct GeomKey: Equatable {
        let resolverGen: Int, displayID: UInt32, x: Int, y: Int, w: Int, h: Int
        let winID: Int?, winPID: pid_t?, wx: Int, wy: Int, ww: Int, wh: Int
    }
    private static let idempotencyCapacity = 64, snapRadiusPt: CGFloat = 12, highResWidthPt: CGFloat = 1600, maxDrift: CGFloat = 0.25
    private let frameSource: LiveControlFrameSource, windowResolver: LiveControlWindowResolver, axSnapper: LiveControlAXSnapper
    private let inputSink: LiveControlInputSink, cursorSink: LiveControlCursorSink, clock: LiveControlClock
    private let isScreenLocked: @Sendable () -> Bool
    private let isSecureInput: @Sendable () -> Bool, isLeaseValid: @Sendable () -> Bool, defaultCrop: String, defaultMaxWidth: Int, defaultQuality: Double
    private let axMode: LiveControlAXMode, axDiff: LiveControlAXDiff?
    private let stateLock = NSLock()
    private var _acting = false
    private var _userTakenOver = false, _stopped = false, ring: [String] = [], ringHead = 0, ringSet: Set<String> = []
    private enum WarmUpState { case idle, warmed([LiveControlWindowInfo]), consumed }
    private var warmUpState: WarmUpState = .idle
    private var lastObserved: ObservedFrame?, lastGeomKey: GeomKey?, effectiveGeomGen = 0
    public init(
        frameSource: LiveControlFrameSource, windowResolver: LiveControlWindowResolver, axSnapper: LiveControlAXSnapper,
        inputSink: LiveControlInputSink, cursorSink: LiveControlCursorSink, clock: LiveControlClock = LiveControlMonotonicClock(),
        isSecureInput: @escaping @Sendable () -> Bool = { false }, isLeaseValid: @escaping @Sendable () -> Bool = { true },
        isScreenLocked: @escaping @Sendable () -> Bool = LiveControlMacAdapters.defaultIsScreenLocked,
        defaultCrop: String = "active_window", defaultMaxWidth: Int = 1280, defaultQuality: Double = 0.75,
        axMode: LiveControlAXMode = .off, axDiff: LiveControlAXDiff? = nil
    ) {
        self.frameSource = frameSource; self.windowResolver = windowResolver; self.axSnapper = axSnapper; self.inputSink = inputSink
        self.cursorSink = cursorSink; self.clock = clock; self.isSecureInput = isSecureInput; self.isLeaseValid = isLeaseValid
        self.isScreenLocked = isScreenLocked
        self.defaultCrop = defaultCrop; self.defaultMaxWidth = defaultMaxWidth; self.defaultQuality = defaultQuality
        self.axMode = axMode; self.axDiff = axDiff
    }
    public var isActing: Bool { stateLock.withLock { _acting } }
    public var isUserTakenOver: Bool { stateLock.withLock { _userTakenOver } }
    public func triggerUserTakeover() { stateLock.withLock { _userTakenOver = true; warmUpState = .consumed }; axDiff?.reset(); frameSource.stopCapture(); cursorSink.reset() }
    public func stop() { stateLock.withLock { _stopped = true; warmUpState = .consumed }; axDiff?.reset(); frameSource.stopCapture(); cursorSink.reset() }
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
        let needsFreshFrame = stateLock.withLock {
            let warmed: [LiveControlWindowInfo]?
            if case let .warmed(windows) = warmUpState { warmed = windows } else { warmed = nil }
            warmUpState = .consumed
            return (lastObserved?.visibleWindows ?? warmed) != visibleWindows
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
            if axScan?.waitedForScan == true, let blocked = checkPreconditions() { axScan?.cancel(); axDiff?.reset(); return .rejected(reason: blocked) }
            let observed = ObservedFrame(frameSeq: f.frameSeq, geomGen: f.geomGen, resolverGeomGen: rGen, displayID: f.displayID,
                                         activeWindow: activeWin, cropRect: CGRect(origin: o, size: sz), visibleWindows: visibleWindows)
            guard stateLock.withLock({
                guard !_stopped && !_userTakenOver else { return false }
                lastObserved = observed
                return true
            }) else { return .rejected(reason: "user_takeover") }
            f.activeWindow = activeWin; f.cursorPt = cursorSink.currentPoint(); return .frame(f)
        } catch let rej as LiveControlRejectedError { axScan?.cancel(); return .rejected(reason: rej.reason) }
        catch { axScan?.cancel(); return .rejected(reason: "capture_failed") }
    }
    public func execute(act: LiveControlActionRequest) async -> LiveControlActionReceipt {
        let startTs = clock.nowMs()
        func finish(_ o: LiveControlOutcome, _ r: String? = nil, _ s: LiveControlSnappedAX? = nil, _ c: CGPoint? = nil, _ p: Int64? = nil, _ nf: LiveControlFrame? = nil) -> LiveControlActionReceipt {
            LiveControlActionReceipt(
                actionID: act.actionID, outcome: o, reason: r, snappedAX: s, cursorPt: c ?? cursorSink.currentPoint(),
                postActionTsMs: o == .posted ? (p ?? clock.nowMs()) : nil, elapsedMs: max(0, clock.nowMs() - startTs), nextFrame: nf
            )
        }
        if let blocked = checkPreconditions() { axDiff?.reset(); return finish(.rejected, blocked) }
        guard recordActionID(act.actionID) else { return finish(.rejected, "duplicate_action_id") }
        let obs = stateLock.withLock { lastObserved }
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
        func keyboardTarget() throws -> LiveControlWindowInfo {
            guard let anchor = obs?.activeWindow else { throw LiveControlRejectedError("stale_target") }
            return try currentTarget(anchor, anchorBounds: act.anchorWindowBounds).0
        }
        let guardFn: () -> String? = { [weak self] in self?.checkPreconditions() }; var snapped: LiveControlSnappedAX?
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
        func targetAt(_ raw: CGPoint, snap: Bool = false) throws -> (LiveControlWindowInfo, CGPoint) {
            if windowResolver.windowAt(point: raw) == .blockedVault { throw LiveControlRejectedError("permission_denied") }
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
            if snap, let candidate = resolveAXSnap(at: point, windowID: win.windowID), try (candidate.pt == point || canTarget(windowResolver.windowAt(point: candidate.pt), in: win)) {
                try verify(candidate.pt, in: win)
                snapped = candidate
                return (win, candidate.pt)
            }
            return (win, point)
        }
        var movedPt: CGPoint?
        do {
            stateLock.withLock { _acting = true }
            defer { stateLock.withLock { _acting = false } }
            switch act.action {
            case let .click(x, y, button, clicks):
                let raw = CGPoint(x: x, y: y)
                let (win, checked) = try targetAt(raw, snap: true)
                movedPt = checked
                cursorSink.glide(to: checked, kind: .click(button: button, clicks: clicks), window: win)
                try inputSink.click(window: win, point: checked, button: button, clicks: clicks, shouldContinue: guardFn)
            case let .drag(x, y, x2, y2):
                let (win, from) = try targetAt(CGPoint(x: x, y: y))
                let to = CGPoint(x: x2 + from.x - x, y: y2 + from.y - y)
                if windowResolver.windowAt(point: to) == .blockedVault { return finish(.rejected, "permission_denied") }
                movedPt = to
                cursorSink.drag(from: from, to: to, window: win)
                try inputSink.drag(window: win, from: from, to: to, shouldContinue: guardFn)
            case let .scroll(x, y, dx, dy):
                let (win, pt) = try targetAt(CGPoint(x: x, y: y))
                movedPt = pt
                let dir = abs(dy) >= abs(dx) ? (dy < 0 ? "up" : "down") : (dx < 0 ? "left" : "right")
                cursorSink.glide(to: pt, kind: .scroll(direction: dir), window: win)
                try inputSink.scroll(window: win, point: pt, dx: dx, dy: dy, shouldContinue: guardFn)
            case let .type(x, y, text, submit):
                let win: LiveControlWindowInfo
                if let x, let y {
                    (win, movedPt) = try targetAt(CGPoint(x: x, y: y), snap: true)
                    if let movedPt { cursorSink.glide(to: movedPt, kind: .click(button: .left, clicks: 1), window: win) }
                } else {
                    win = try keyboardTarget()
                }
                try inputSink.typeText(window: win, point: movedPt, text: text, submit: submit, shouldContinue: guardFn)
            case let .key(combo):
                let win = try keyboardTarget()
                guard !combo.isEmpty else { return finish(.rejected, "unsupported_action") }
                try inputSink.pressKey(window: win, combo: combo, shouldContinue: guardFn)
            case let .openApp(appName):
                let trimmed = appName.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty else { return finish(.rejected, "unsupported_action") }
                let stripped = trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
                if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: trimmed, appName: stripped) { return finish(.rejected, "permission_denied") }
                try inputSink.openApp(trimmed, shouldContinue: guardFn)
            case let .openURL(raw):
                guard let u = URL(string: raw), let s = u.scheme?.lowercased(), (s == "http" || s == "https"), u.host?.isEmpty == false else { return finish(.rejected, "unsupported_action") }
                try inputSink.openURL(u, shouldContinue: guardFn)
            case let .wait(ms): await clock.sleep(ms: min(2000, max(0, ms)))
            case let .invalid(reason): return finish(.rejected, reason)
            }
        } catch let rej as LiveControlRejectedError { return finish(.rejected, rej.reason, snapped) }
        catch let part as LiveControlPartialExecutionError { return finish(.unknown, part.reason, snapped) }
        catch { return finish(.unknown, "transport_error", snapped) }
        let postTs = frameSource.captureClockMs ?? clock.nowMs()
        var piggyback: LiveControlFrame?
        if let afterMs = act.returnFrameAfterMs, checkPreconditions() == nil {
            let delay = min(300, max(0, afterMs))
            if case let .frame(frame) = await requestFrame(LiveControlFrameRequest(
                crop: defaultCrop, maxWidth: defaultMaxWidth, quality: defaultQuality,
                minFrameSeq: max(stateLock.withLock { lastObserved?.frameSeq ?? 0 }, frameSource.latestFrameSeq) + 1, minCaptureTsMs: postTs,
                waitTimeoutMs: max(220, delay + 140), axBaseSeq: act.axBaseSeq, idleGraceMs: delay
            )) { piggyback = frame }
        }
        return finish(.posted, nil, snapped, movedPt, postTs, piggyback)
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
public final class LiveControlMacAdapters: LiveControlInputSink, LiveControlWindowResolver, LiveControlAXSnapper, LiveControlCursorSink, @unchecked Sendable {
    private static let roles: Set<String> = [
        "AXButton", "AXLink", "AXTextField", "AXTextArea", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXComboBox", "AXMenuItem", "AXTab", "AXSlider", "AXDisclosureTriangle",
    ]
    internal struct DisplayGeometry: Equatable, Sendable {
        let id: CGDirectDisplayID, bounds: CGRect, pixelWidth: Int, pixelHeight: Int
    }
    private let geomLock = NSLock(); private var lastGeomFingerprint: Int?; private var geomGen = 1
    internal var displayProvider: @Sendable () -> [DisplayGeometry] = LiveControlMacAdapters.activeDisplays
    private let cursorOwnerID = UUID()
    private let cursorLock = NSLock(); private var cursorGeneration: UInt64 = 0; private var cursorStopped = false
    @MainActor internal var isVirtualDesktopCursorActive: (@MainActor () -> Bool)?
    public init() {}
    final class CommitTracker { var posted = false }
    func mouse(_ w: LiveControlWindowInfo, _ shouldContinue: @escaping () -> String?, _ tracker: CommitTracker) -> BackgroundMouseDispatcher {
        var d = BackgroundMouseDispatcher(targetPID: w.pid, windowNumber: w.windowID, windowLayer: w.windowLayer, windowFrame: w.bounds, modifierFlags: [])
        d.skipPrimerWhenFrontmostFocused = true
        if w.windowLayer > 0 { d.isFrontmostFocused = { true } }
        d.onPost = { tracker.posted = true }
        d.interruption = { guard let r = shouldContinue() else { return nil }; return tracker.posted ? (LiveControlPartialExecutionError(r) as Error) : LiveControlRejectedError(r) }
        return d
    }
    public func click(window: LiveControlWindowInfo, point: CGPoint, button: MouseButton, clicks: Int, shouldContinue: @escaping () -> String?) throws {
        try mouse(window, shouldContinue, CommitTracker()).click(at: translatedWindowLocalPoint(screenPoint: point, windowFrame: window.bounds), button: button, clicks: clicks)
    }
    public func drag(window: LiveControlWindowInfo, from: CGPoint, to: CGPoint, shouldContinue: @escaping () -> String?) throws {
        let lf = translatedWindowLocalPoint(screenPoint: from, windowFrame: window.bounds), lt = translatedWindowLocalPoint(screenPoint: to, windowFrame: window.bounds)
        var h = try mouse(window, shouldContinue, CommitTracker()).startDrag(at: lf, button: .left)
        do { for s in 1...6 { let t = CGFloat(s) / 6.0; try h.move(to: CGPoint(x: lf.x + (lt.x - lf.x) * t, y: lf.y + (lt.y - lf.y) * t)); usleep(8000) }; try h.release(at: lt) }
        catch let e as LiveControlPartialExecutionError { try? h.release(at: lf); throw e } catch { try? h.release(at: lt); throw error }
    }
    public func scroll(window: LiveControlWindowInfo, point: CGPoint, dx: Int32, dy: Int32, shouldContinue: @escaping () -> String?) throws {
        try mouse(window, shouldContinue, CommitTracker()).scroll(
            at: translatedWindowLocalPoint(screenPoint: point, windowFrame: window.bounds), dx: -dx, dy: -dy
        )
    }
    public func typeText(window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool, shouldContinue: @escaping () -> String?) throws {
        let tr = CommitTracker(); func abort(_ r: String) -> Error { tr.posted ? LiveControlPartialExecutionError(r) : LiveControlRejectedError(r) }
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        if let point { try mouse(window, shouldContinue, tr).click(at: translatedWindowLocalPoint(screenPoint: point, windowFrame: window.bounds), button: .left, clicks: 1) }
        let kb = BackgroundKeyboardDispatcher(targetPID: window.pid)
        for ch in text { if let r = shouldContinue() { throw abort(r) }; try kb.typeText(String(ch)); tr.posted = true }
        if submit {
            if let r = shouldContinue() { throw abort(r) }
            do { try kb.press(keyCombination: "return", shouldContinue: shouldContinue); tr.posted = true }
            catch let rej as LiveControlRejectedError where tr.posted { throw LiveControlPartialExecutionError(rej.reason) }
        }
    }
    public func pressKey(window: LiveControlWindowInfo, combo: String, shouldContinue: @escaping () -> String?) throws {
        try BackgroundKeyboardDispatcher(targetPID: window.pid).press(keyCombination: combo, shouldContinue: shouldContinue)
    }
    private static let appAliases = [
        "微信": "WeChat", "访达": "Finder", "备忘录": "Notes", "日历": "Calendar", "终端": "Terminal",
        "浏览器": "Google Chrome", "谷歌浏览器": "Google Chrome", "chrome": "Google Chrome", "飞书": "Lark", "钉钉": "DingTalk",
        "企业微信": "WeCom", "邮件": "Mail", "信息": "Messages", "短信": "Messages", "音乐": "Music", "照片": "Photos",
        "计算器": "Calculator", "预览": "Preview", "提醒事项": "Reminders", "地图": "Maps", "活动监视器": "Activity Monitor",
        "vscode": "Visual Studio Code", "vs code": "Visual Studio Code", "系统设置": "System Settings", "设置": "System Settings",
    ]
    public func openApp(_ name: String) throws { try openApp(name, shouldContinue: { nil }) }
    public func openApp(_ name: String, shouldContinue: @escaping () -> String?) throws {
        let ws = NSWorkspace.shared, trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let basename = trimmed.lowercased().hasSuffix(".app") ? String(trimmed.dropLast(4)) : trimmed
        let canonical = Self.appAliases[basename.lowercased()] ?? basename
        func checkVault(_ bundleID: String?, _ appName: String?) throws {
            if LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: bundleID, appName: appName) { throw LiveControlRejectedError("permission_denied") }
        }
        try checkVault(trimmed, canonical)
        func open(_ url: URL) throws {
            try checkVault(Bundle(url: url)?.bundleIdentifier, url.deletingPathExtension().lastPathComponent)
            if let reason = shouldContinue() { throw LiveControlRejectedError(reason) }
            ws.openApplication(at: url, configuration: .init())
        }
        if let url = ws.urlForApplication(withBundleIdentifier: trimmed) { try open(url); return }
        let key = canonical.lowercased()
        if let app = ws.runningApplications.first(where: { $0.localizedName?.lowercased() == key || $0.bundleIdentifier?.lowercased() == key }) {
            try checkVault(app.bundleIdentifier, app.localizedName)
            if let reason = shouldContinue() { throw LiveControlRejectedError(reason) }
            app.activate(options: []); return
        }
        let fm = FileManager.default
        for dir in ["/Applications", "/System/Applications", "/System/Applications/Utilities", fm.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path] {
            if let file = (try? fm.contentsOfDirectory(atPath: dir))?.first(where: { $0.lowercased() == key + ".app" }) {
                try open(URL(fileURLWithPath: dir).appendingPathComponent(file)); return
            }
        }
        if key == "finder" { try open(URL(fileURLWithPath: "/System/Library/CoreServices/Finder.app")); return }
        throw LiveControlRejectedError("stale_target")
    }
    public func openURL(_ url: URL) throws { try openURL(url, shouldContinue: { nil }) }
    public func openURL(_ url: URL, shouldContinue: @escaping () -> String?) throws {
        if let r = shouldContinue() { throw LiveControlRejectedError(r) }
        guard NSWorkspace.shared.open(url) else { throw LiveControlRejectedError("unsupported_action") }
    }
    public static func isSessionLocked(_ session: [String: Any]?) -> Bool {
        guard let session else { return true }
        return (session["CGSSessionScreenIsLocked"] as? NSNumber)?.boolValue == true
            || (session[kCGSessionOnConsoleKey as String] as? NSNumber)?.boolValue == false
            || (session[kCGSessionLoginDoneKey as String] as? NSNumber)?.boolValue == false
    }
    public static func defaultIsScreenLocked() -> Bool {
        ScreenAccess.isScreenLocked() || isSessionLocked(CGSessionCopyCurrentDictionary() as? [String: Any])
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
