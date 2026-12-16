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
    public let windowID: Int, pid: pid_t, appName: String, bundleID: String, bounds: CGRect
    var isExcluded: Bool { LiveControlPrivacyPolicy.shouldExclude(bundleID: bundleID, appName: appName) }
    public init(windowID: Int, pid: pid_t, appName: String, bundleID: String, bounds: CGRect) {
        self.windowID = windowID; self.pid = pid; self.appName = appName; self.bundleID = bundleID; self.bounds = bounds
    }
}
public struct LiveControlFrameRequest: Sendable, Equatable {
    public var crop: String, maxWidth: Int, quality: Double, zoomRect: CGRect?, minFrameSeq: UInt64?, minCaptureTsMs: Int64?, waitTimeoutMs: Int
    public init(crop: String = "active_window", maxWidth: Int = 1280, quality: Double = 0.75, zoomRect: CGRect? = nil,
                minFrameSeq: UInt64? = nil, minCaptureTsMs: Int64? = nil, waitTimeoutMs: Int = 250) {
        self.crop = crop; self.maxWidth = min(2560, max(160, maxWidth)); self.quality = min(1.0, max(0.1, quality))
        self.zoomRect = zoomRect; self.minFrameSeq = minFrameSeq; self.minCaptureTsMs = minCaptureTsMs; self.waitTimeoutMs = min(1000, max(0, waitTimeoutMs))
    }
}
public struct LiveControlFrame: Sendable, Equatable {
    public let jpegData: Data, imageWidth: Int, imageHeight: Int, captureTsMs: Int64, frameSeq: UInt64, displayID: UInt32, cropOriginPt: CGPoint, cropSizePt: CGSize
    public var geomGen: Int, activeWindow: LiveControlWindowInfo?, cursorPt: CGPoint?
    public init(jpegData: Data, imageWidth: Int, imageHeight: Int, captureTsMs: Int64, frameSeq: UInt64, displayID: UInt32 = 0,
                cropOriginPt: CGPoint, cropSizePt: CGSize, geomGen: Int = 1, activeWindow: LiveControlWindowInfo? = nil, cursorPt: CGPoint? = nil) {
        self.jpegData = jpegData; self.imageWidth = imageWidth; self.imageHeight = imageHeight; self.captureTsMs = captureTsMs; self.frameSeq = frameSeq
        self.displayID = displayID; self.cropOriginPt = cropOriginPt; self.cropSizePt = cropSizePt; self.geomGen = geomGen; self.activeWindow = activeWindow; self.cursorPt = cursorPt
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
    case click(x: Double, y: Double, button: MouseButton, clicks: Int); case drag(x: Double, y: Double, x2: Double, y2: Double)
    case scroll(x: Double, y: Double, dx: Int32, dy: Int32); case type(x: Double?, y: Double?, text: String, submit: Bool)
    case key(String); case openApp(String); case openURL(String); case wait(ms: Int); case invalid(String)
    var isWindowScoped: Bool { switch self { case .click, .drag, .scroll, .type, .key: true; default: false } }
}
public struct LiveControlActionRequest: Sendable, Equatable {
    public let actionID: String, action: LiveControlAction, expectedFrameSeq: UInt64?, expectedGeomGen: Int?, anchorWindowID: Int?, anchorWindowBounds: CGRect?, returnFrameAfterMs: Int?
    public init(actionID: String, action: LiveControlAction, expectedFrameSeq: UInt64? = nil, expectedGeomGen: Int? = nil,
                anchorWindowID: Int? = nil, anchorWindowBounds: CGRect? = nil, returnFrameAfterMs: Int? = nil) {
        self.actionID = actionID; self.action = action; self.expectedFrameSeq = expectedFrameSeq; self.expectedGeomGen = expectedGeomGen
        self.anchorWindowID = anchorWindowID; self.anchorWindowBounds = anchorWindowBounds; self.returnFrameAfterMs = returnFrameAfterMs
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
    func captureFrame(cropRect: CGRect, maxWidth: Int, quality: Double, minFrameSeq: UInt64?, minCaptureTsMs: Int64?, timeoutMs: Int) async throws -> LiveControlFrame
    func stopCapture()
}
public protocol LiveControlWindowResolver: Sendable {
    func activeWindow() -> LiveControlWindowInfo?; func window(id: Int) -> LiveControlWindowInfo?
    func displayBounds(containing rect: CGRect?) -> CGRect; func currentGeomGen() -> Int
}
public protocol LiveControlAXSnapper: Sendable { func elementAt(point: CGPoint, timeoutMs: Int) -> LiveControlAXCandidate? }
public protocol LiveControlInputSink: Sendable {
    func click(window: LiveControlWindowInfo, point: CGPoint, button: MouseButton, clicks: Int, shouldContinue: @escaping () -> String?) throws
    func drag(window: LiveControlWindowInfo, from: CGPoint, to: CGPoint, shouldContinue: @escaping () -> String?) throws
    func scroll(window: LiveControlWindowInfo, point: CGPoint, dx: Int32, dy: Int32, shouldContinue: @escaping () -> String?) throws
    func typeText(window: LiveControlWindowInfo, point: CGPoint?, text: String, submit: Bool, shouldContinue: @escaping () -> String?) throws
    func pressKey(window: LiveControlWindowInfo, combo: String, shouldContinue: @escaping () -> String?) throws
    func openApp(_ nameOrBundle: String) throws; func openURL(_ url: URL) throws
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
    private struct ObservedFrame { let frameSeq: UInt64; let geomGen: Int; let resolverGeomGen: Int; let activeWindow: LiveControlWindowInfo? }
    private struct GeomKey: Equatable { let resolverGen: Int; let displayID: UInt32; let x: Int; let y: Int; let w: Int; let h: Int }
    private static let idempotencyCapacity = 64, snapRadiusPt: CGFloat = 12, highResWidthPt: CGFloat = 1600, maxDrift: CGFloat = 0.25
    private let frameSource: LiveControlFrameSource, windowResolver: LiveControlWindowResolver, axSnapper: LiveControlAXSnapper
    private let inputSink: LiveControlInputSink, cursorSink: LiveControlCursorSink, clock: LiveControlClock
    private let isScreenLocked: @Sendable () -> Bool
    private let isSecureInput: @Sendable () -> Bool, isLeaseValid: @Sendable () -> Bool, defaultCrop: String, defaultMaxWidth: Int, defaultQuality: Double
    private let stateLock = NSLock()
    private var _userTakenOver = false, _stopped = false, ring: [String] = [], ringHead = 0, ringSet: Set<String> = []
    private var lastObserved: ObservedFrame?, lastGeomKey: GeomKey?, effectiveGeomGen = 0
    public init(
        frameSource: LiveControlFrameSource, windowResolver: LiveControlWindowResolver, axSnapper: LiveControlAXSnapper,
        inputSink: LiveControlInputSink, cursorSink: LiveControlCursorSink, clock: LiveControlClock = LiveControlMonotonicClock(),
        isSecureInput: @escaping @Sendable () -> Bool = { false }, isLeaseValid: @escaping @Sendable () -> Bool = { true },
        isScreenLocked: @escaping @Sendable () -> Bool = LiveControlMacAdapters.defaultIsScreenLocked,
        defaultCrop: String = "active_window", defaultMaxWidth: Int = 1280, defaultQuality: Double = 0.75
    ) {
        self.frameSource = frameSource; self.windowResolver = windowResolver; self.axSnapper = axSnapper; self.inputSink = inputSink
        self.cursorSink = cursorSink; self.clock = clock; self.isSecureInput = isSecureInput; self.isLeaseValid = isLeaseValid
        self.isScreenLocked = isScreenLocked
        self.defaultCrop = defaultCrop; self.defaultMaxWidth = defaultMaxWidth; self.defaultQuality = defaultQuality
    }
    public var isUserTakenOver: Bool { stateLock.withLock { _userTakenOver } }
    public func triggerUserTakeover() { stateLock.withLock { _userTakenOver = true }; frameSource.stopCapture(); cursorSink.reset() }
    public func stop() { stateLock.withLock { _stopped = true }; frameSource.stopCapture(); cursorSink.reset() }
    public static func computeCropRect(request: LiveControlFrameRequest, activeWindow: LiveControlWindowInfo?, displayBounds: CGRect) -> CGRect {
        if let z = request.zoomRect, z.width > 0, z.height > 0 { let c = displayBounds.isEmpty ? z : z.intersection(displayBounds); return c.isNull || c.isEmpty ? z : c }
        if request.crop == "active_window", let w = activeWindow, w.bounds.width > 0, w.bounds.height > 0, displayBounds.width > highResWidthPt {
            let c = w.bounds.intersection(displayBounds); return c.isNull || c.isEmpty ? w.bounds : c
        }
        return displayBounds
    }
    public func requestFrame(_ request: LiveControlFrameRequest) async -> LiveControlFrameResult {
        if let blocked = checkPreconditions() { return .rejected(reason: blocked) }
        let activeWin = windowResolver.activeWindow(), display = windowResolver.displayBounds(containing: activeWin?.bounds)
        let cropRect = Self.computeCropRect(request: request, activeWindow: activeWin, displayBounds: display)
        do {
            var f = try await frameSource.captureFrame(cropRect: cropRect, maxWidth: request.maxWidth, quality: request.quality,
                minFrameSeq: request.minFrameSeq, minCaptureTsMs: request.minCaptureTsMs, timeoutMs: request.waitTimeoutMs)
            if let blocked = checkPreconditions() { return .rejected(reason: blocked) }
            let rGen = windowResolver.currentGeomGen(), o = f.cropOriginPt, sz = f.cropSizePt
            let key = GeomKey(resolverGen: rGen, displayID: f.displayID, x: Int(o.x.rounded()), y: Int(o.y.rounded()), w: Int(sz.width.rounded()), h: Int(sz.height.rounded()))
            f.geomGen = stateLock.withLock {
                if effectiveGeomGen == 0 || lastGeomKey != key { effectiveGeomGen += 1; lastGeomKey = key }
                lastObserved = ObservedFrame(frameSeq: f.frameSeq, geomGen: effectiveGeomGen, resolverGeomGen: rGen, activeWindow: activeWin)
                return effectiveGeomGen
            }
            f.activeWindow = activeWin; f.cursorPt = cursorSink.currentPoint(); return .frame(f)
        } catch let rej as LiveControlRejectedError { return .rejected(reason: rej.reason) } catch { return .rejected(reason: "capture_failed") }
    }
    public func execute(act: LiveControlActionRequest) async -> LiveControlActionReceipt {
        let startTs = clock.nowMs()
        func finish(_ o: LiveControlOutcome, _ r: String? = nil, _ s: LiveControlSnappedAX? = nil, _ c: CGPoint? = nil, _ p: Int64? = nil, _ nf: LiveControlFrame? = nil) -> LiveControlActionReceipt {
            LiveControlActionReceipt(
                actionID: act.actionID, outcome: o, reason: r, snappedAX: s, cursorPt: c ?? cursorSink.currentPoint(),
                postActionTsMs: o == .posted ? (p ?? clock.nowMs()) : nil, elapsedMs: max(0, clock.nowMs() - startTs), nextFrame: nf
            )
        }
        if let blocked = checkPreconditions() { return finish(.rejected, blocked) }
        guard recordActionID(act.actionID) else { return finish(.rejected, "duplicate_action_id") }
        let obs = stateLock.withLock { lastObserved }
        if act.action.isWindowScoped, act.expectedFrameSeq == nil { return finish(.rejected, "stale_target") }
        if let expSeq = act.expectedFrameSeq, obs?.frameSeq != expSeq { return finish(.rejected, "stale_target") }
        if act.action.isWindowScoped, act.expectedGeomGen == nil { return finish(.rejected, "geom_changed") }
        if let expGen = act.expectedGeomGen, obs == nil || obs!.geomGen != expGen || windowResolver.currentGeomGen() != obs!.resolverGeomGen { return finish(.rejected, "geom_changed") }
        var delta = CGPoint.zero; var targetWin: LiveControlWindowInfo?
        if let obsWin = obs?.activeWindow, (act.anchorWindowID == nil || act.anchorWindowID == obsWin.windowID),
           let w = windowResolver.window(id: obsWin.windowID), w.pid == obsWin.pid, w.bounds.width > 0, w.bounds.height > 0 {
            let orig = act.anchorWindowBounds ?? obsWin.bounds
            if orig.width > 0, orig.height > 0, abs(w.bounds.width - orig.width) / orig.width <= Self.maxDrift, abs(w.bounds.height - orig.height) / orig.height <= Self.maxDrift {
                delta = CGPoint(x: w.bounds.minX - orig.minX, y: w.bounds.minY - orig.minY); targetWin = w
            }
        }
        func verify(_ pt: CGPoint) throws -> (LiveControlWindowInfo, CGPoint) {
            guard let win = targetWin, win.bounds.insetBy(dx: -Self.snapRadiusPt, dy: -Self.snapRadiusPt).contains(pt) else { throw LiveControlRejectedError("stale_target") }
            return (win, pt)
        }
        let guardFn: () -> String? = { [weak self] in self?.checkPreconditions() }; var snapped: LiveControlSnappedAX?
        do {
            var movedPt: CGPoint?
            switch act.action {
            case let .click(x, y, button, clicks):
                let (pt, snap) = resolveAXSnap(at: CGPoint(x: x + delta.x, y: y + delta.y), windowID: targetWin?.windowID)
                snapped = snap; let (win, checked) = try verify(pt)
                movedPt = checked
                cursorSink.glide(to: checked, kind: .click(button: button, clicks: clicks), window: win)
                try inputSink.click(window: win, point: checked, button: button, clicks: clicks, shouldContinue: guardFn)
            case let .drag(x, y, x2, y2):
                let (win, from) = try verify(CGPoint(x: x + delta.x, y: y + delta.y)); let to = CGPoint(x: x2 + delta.x, y: y2 + delta.y)
                movedPt = to
                cursorSink.drag(from: from, to: to, window: win)
                try inputSink.drag(window: win, from: from, to: to, shouldContinue: guardFn)
            case let .scroll(x, y, dx, dy):
                let (win, pt) = try verify(CGPoint(x: x + delta.x, y: y + delta.y))
                movedPt = pt
                let dir = abs(dy) >= abs(dx) ? (dy < 0 ? "up" : "down") : (dx < 0 ? "left" : "right")
                cursorSink.glide(to: pt, kind: .scroll(direction: dir), window: win)
                try inputSink.scroll(window: win, point: pt, dx: dx, dy: dy, shouldContinue: guardFn)
            case let .type(x, y, text, submit):
                guard let win = targetWin else { return finish(.rejected, "stale_target") }
                var resolvedPt: CGPoint?
                if let x, let y {
                    let (pt, snap) = resolveAXSnap(at: CGPoint(x: x + delta.x, y: y + delta.y), windowID: win.windowID)
                    snapped = snap; _ = try verify(pt); resolvedPt = pt; movedPt = pt
                    cursorSink.glide(to: pt, kind: .click(button: .left, clicks: 1), window: win)
                }
                try inputSink.typeText(window: win, point: resolvedPt, text: text, submit: submit, shouldContinue: guardFn)
            case let .key(combo):
                guard let win = targetWin else { return finish(.rejected, "stale_target") }
                guard !combo.isEmpty else { return finish(.rejected, "unsupported_action") }
                try inputSink.pressKey(window: win, combo: combo, shouldContinue: guardFn)
            case let .openApp(appName):
                guard !appName.isEmpty else { return finish(.rejected, "unsupported_action") }; try inputSink.openApp(appName)
            case let .openURL(raw):
                guard let u = URL(string: raw), let s = u.scheme?.lowercased(), (s == "http" || s == "https"), u.host?.isEmpty == false else { return finish(.rejected, "unsupported_action") }
                try inputSink.openURL(u)
            case let .wait(ms): await clock.sleep(ms: min(2000, max(0, ms)))
            case let .invalid(reason): return finish(.rejected, reason)
            }
            let postTs = clock.nowMs(); var piggyback: LiveControlFrame?
            if let afterMs = act.returnFrameAfterMs, checkPreconditions() == nil {
                let d = min(300, max(0, afterMs)); if d > 0 { await clock.sleep(ms: d) }
                if checkPreconditions() == nil, case let .frame(f) = await requestFrame(LiveControlFrameRequest(
                    crop: defaultCrop, maxWidth: defaultMaxWidth, quality: defaultQuality,
                    minFrameSeq: (stateLock.withLock { lastObserved?.frameSeq ?? 0 }) + 1, minCaptureTsMs: postTs, waitTimeoutMs: 120
                )) { piggyback = f }
            }
            return finish(.posted, nil, snapped, movedPt, postTs, piggyback)
        } catch let rej as LiveControlRejectedError { return finish(.rejected, rej.reason, snapped) }
        catch let part as LiveControlPartialExecutionError { return finish(.unknown, part.reason, snapped) }
        catch { return finish(.unknown, "transport_error", snapped) }
    }
    private func checkPreconditions() -> String? {
        let (t, s) = stateLock.withLock { (_userTakenOver, _stopped) }
        if t || s { return "user_takeover" }
        if !isLeaseValid() { return "lease_lost" }
        if isScreenLocked() { return "screen_locked" }
        return isSecureInput() ? "secure_input" : nil
    }
    private func recordActionID(_ id: String) -> Bool {
        guard !id.isEmpty else { return true }
        return stateLock.withLock {
            if ringSet.contains(id) { return false }
            if ring.count < Self.idempotencyCapacity { ring.append(id) } else { ringSet.remove(ring[ringHead]); ring[ringHead] = id; ringHead = (ringHead + 1) % Self.idempotencyCapacity }
            ringSet.insert(id); return true
        }
    }
    private func resolveAXSnap(at pt: CGPoint, windowID: Int?) -> (CGPoint, LiveControlSnappedAX?) {
        guard let wid = windowID, let c = axSnapper.elementAt(point: pt, timeoutMs: 30), c.interactive, !c.ambiguous, let cwid = c.windowID, cwid == wid else { return (pt, nil) }
        let target = c.center; guard hypot(target.x - pt.x, target.y - pt.y) <= Self.snapRadiusPt else { return (pt, nil) }
        return (target, LiveControlSnappedAX(role: c.role, label: c.label, pt: target))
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
    private let geomLock = NSLock(); private var lastGeomFingerprint: Int?; private var geomGen = 1
    private let cursorOwnerID = UUID()
    private let cursorLock = NSLock(); private var cursorGeneration: UInt64 = 0; private var cursorStopped = false
    @MainActor internal var isVirtualDesktopCursorActive: (@MainActor () -> Bool)?
    public init() {}
    private final class CommitTracker { var posted = false }
    private func mouse(_ w: LiveControlWindowInfo, _ shouldContinue: @escaping () -> String?, _ tracker: CommitTracker) -> BackgroundMouseDispatcher {
        var d = BackgroundMouseDispatcher(targetPID: w.pid, windowNumber: w.windowID, windowLayer: 0, windowFrame: w.bounds, modifierFlags: [])
        d.skipPrimerWhenFrontmostFocused = true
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
        if let reason = shouldContinue() { throw LiveControlRejectedError(reason) }
        RemoteWindowInput(pid: window.pid, windowNumber: window.windowID, windowFrame: window.bounds, flags: []).postScroll(at: point, dx: -dx, dy: -dy)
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
    public func openApp(_ name: String) throws {
        let ws = NSWorkspace.shared; let l = name.lowercased()
        if let url = ws.urlForApplication(withBundleIdentifier: name) { ws.openApplication(at: url, configuration: .init()); return }
        if let app = ws.runningApplications.first(where: { $0.localizedName?.lowercased() == l || $0.bundleIdentifier?.lowercased() == l }) { app.activate(options: []); return }
        let p = "/Applications/\(name).app"; guard FileManager.default.fileExists(atPath: p) else { throw LiveControlRejectedError("stale_target") }
        ws.openApplication(at: URL(fileURLWithPath: p), configuration: .init())
    }
    public func openURL(_ url: URL) throws { guard NSWorkspace.shared.open(url) else { throw LiveControlRejectedError("unsupported_action") } }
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
        return windows.first { (skipOwn || $0.pid == frontmostPID) && !$0.isExcluded }
    }
    public func activeWindow() -> LiveControlWindowInfo? {
        guard let app = NSWorkspace.shared.frontmostApplication else { return nil }
        return Self.resolveActiveWindow(frontmostPID: app.processIdentifier, frontmostBundleID: app.bundleIdentifier, frontmostName: app.localizedName, windows: Self.listWindows())
    }
    public func window(id: Int) -> LiveControlWindowInfo? {
        // A vault may have come to the front since the last observed frame.
        let app = NSWorkspace.shared.frontmostApplication
        return Self.resolveWindow(id: id, frontmostBundleID: app?.bundleIdentifier, frontmostName: app?.localizedName, windows: Self.listWindows())
    }
    static func resolveWindow(id: Int, frontmostBundleID: String?, frontmostName: String?, windows: [LiveControlWindowInfo]) -> LiveControlWindowInfo? {
        guard !LiveControlPrivacyPolicy.isSensitiveVaultApp(bundleID: frontmostBundleID, appName: frontmostName) else { return nil }
        return windows.first { $0.windowID == id && !$0.isExcluded }
    }
    public func displayBounds(containing rect: CGRect?) -> CGRect { Self.captureDisplay(containing: rect).frame }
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
    public func currentGeomGen() -> Int {
        var h = Hasher(); var count: UInt32 = 0; var ids = [CGDirectDisplayID](repeating: 0, count: 16)
        if CGGetActiveDisplayList(16, &ids, &count) == .success {
            for d in ids.prefix(Int(count)) {
                let b = CGDisplayBounds(d); let m = CGDisplayCopyDisplayMode(d)
                h.combine(d); h.combine(Int(b.minX)); h.combine(Int(b.minY)); h.combine(Int(b.width)); h.combine(Int(b.height)); h.combine(m?.pixelWidth ?? 0); h.combine(m?.pixelHeight ?? 0)
            }
        }
        for w in Self.listWindows() { h.combine(w.windowID); h.combine(Int(w.bounds.minX)); h.combine(Int(w.bounds.minY)); h.combine(Int(w.bounds.width)); h.combine(Int(w.bounds.height)) }
        let fp = h.finalize(); return geomLock.withLock { if let prev = lastGeomFingerprint, prev != fp { geomGen += 1 }; lastGeomFingerprint = fp; return geomGen }
    }
    private static func listWindows() -> [LiveControlWindowInfo] {
        guard let raw = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else { return [] }
        let apps = Dictionary(uniqueKeysWithValues: NSWorkspace.shared.runningApplications.map { ($0.processIdentifier, $0) })
        return raw.compactMap { i in
            guard (i[kCGWindowLayer] as? NSNumber)?.intValue == 0, let wid = (i[kCGWindowNumber] as? NSNumber)?.intValue, let pid = (i[kCGWindowOwnerPID] as? NSNumber)?.int32Value,
                  let b = i[kCGWindowBounds], let rect = CGRect(dictionaryRepresentation: b as! CFDictionary), rect.width >= 40, rect.height >= 40 else { return nil }
            let app = apps[pid]
            let name = (i[kCGWindowOwnerName] as? String) ?? app?.localizedName ?? ""
            let window = LiveControlWindowInfo(windowID: wid, pid: pid, appName: name, bundleID: app?.bundleIdentifier ?? "", bounds: rect)
            return window.isExcluded ? nil : window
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
        ripple.confinementAppKitBounds = nil
        cursor.confinementAppKitBounds = nil
        ripple.hideCursorBadge()
        cursor.emitClickRipples = true
        if needsInitial {
            if cursor.visibleAXScreenPoint == nil {
                cursor.hidePanel()
                cursor.syncPose(toScreenPoint: initialCenter)
            }
            cursor.ownerToken = cursorOwnerID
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
