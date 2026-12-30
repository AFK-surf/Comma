import AppKit
import CoreGraphics
import CUBackground
import CUShared
import CUStream
import Darwin
import Foundation
final class LiveControlTakeoverHub: @unchecked Sendable {
    static let shared = LiveControlTakeoverHub()
    private let lock = NSLock(); private var active: [UUID: () -> Void] = [:]; private var held = false
    var isHeld: Bool { lock.withLock { held } }
    func register(_ onTakeover: @escaping () -> Void) -> UUID { let id = UUID(); lock.withLock { active[id] = onTakeover }; return id }
    func unregister(_ id: UUID) { lock.withLock { _ = active.removeValue(forKey: id) } }
    func notifyUserHold(_ value: Bool) { for h in lock.withLock({ () -> [() -> Void] in held = value; return value ? Array(active.values) : [] }) { h() } }
    func notifyLocalTakeover() { for h in lock.withLock({ Array(active.values) }) { h() } }
}
final class MonitorHandle: @unchecked Sendable {
    private let lock = NSLock(), remove: @Sendable (Any) -> Void; private var closed = false, token: Any?
    init(remove: @escaping @Sendable (Any) -> Void = { m in
        if Thread.isMainThread { MainActor.assumeIsolated { NSEvent.removeMonitor(m) } } else { Task { @MainActor in NSEvent.removeMonitor(m) } }
    }) { self.remove = remove }
    @discardableResult func attach(_ m: Any) -> Bool { let drop = lock.withLock { if closed { return true }; token = m; return false }; if drop { remove(m) }; return !drop }
    func close() { if let m = lock.withLock({ () -> Any? in closed = true; defer { token = nil }; return token }) { remove(m) } }
}
@available(macOS 14.0, *)
final class LiveControlConnection: @unchecked Sendable {
    private final class WorkItem: @unchecked Sendable { let payload: [String: Any]; init(_ p: [String: Any]) { payload = p } }
    private let socket: Int32, writeLock = NSLock(), workLock = NSLock()
    internal var stopDrainTimeoutMs = 250, onLeaseReleased: (@Sendable () -> Void)?
    private var writeClosed = false, workCancelled = false, workQueue: [WorkItem] = [], activeTask: Task<Void, Never>?, idleWaiters: [DispatchSemaphore] = []
    private var leaseRelease: (@Sendable () -> Void)?
    init(socket: Int32) { self.socket = socket }
    static func handleLocalStopNotification(executor: LiveControlExecutor?) {
        executor?.triggerUserTakeover()
    }
    static func handleLocalInput(isEscapeKey: Bool, isScroll: Bool = false, executor: LiveControlExecutor?) {
        if isEscapeKey { LiveControlTakeoverHub.shared.notifyLocalTakeover() }
        else { executor?.handleLocalPointerInput(isScroll: isScroll) }
    }
    static func handleGlobalEvent(
        type: NSEvent.EventType,
        keyCode: UInt16,
        eventUserData: Int64,
        foregroundSessionActive: Bool,
        executor: LiveControlExecutor?
    ) {
        if eventUserData == ForegroundHIDInputDriver.syntheticEventUserDataTag {
            return
        }
        if type == .keyDown {
            if keyCode == 53 || foregroundSessionActive {
                handleLocalInput(isEscapeKey: true, isScroll: false, executor: executor)
            }
            return
        }
        handleLocalInput(isEscapeKey: false, isScroll: type == .scrollWheel, executor: executor)
    }
    func run(
        options: [String: Any], sessionId: String? = nil, initialPending: Data = Data(), executor overrideExecutor: LiveControlExecutor? = nil,
        skipPermissionCheck: Bool = false, watchdogArm: ((@escaping @Sendable () -> Void) -> (() -> Void))? = nil, restart: () -> Void = {},
        localStopCenter: NotificationCenter? = nil, workspaceCenter: NotificationCenter? = nil,
        deviceContextProvider: @Sendable () -> LiveControlDeviceContext? = { LiveControlDeviceContextCache.shared.snapshot() }
    ) {
        var noSigPipe: Int32 = 1; setsockopt(socket, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        guard let leaseToken = SessionRegistry.acquireLiveControl() else { sendJSON(Self.errorEnvelope(id: nil, code: "lease_lost", message: "Physical screen lease already held")); return }
        let onReleased = onLeaseReleased
        let releaseLease: @Sendable () -> Void = { SessionRegistry.releaseLiveControl(id: leaseToken); onReleased?() }
        workLock.withLock { leaseRelease = releaseLease }
        defer { if cancelWork() { releaseLease() } }
        if !skipPermissionCheck {
            if LiveControlMacAdapters.defaultIsScreenLocked() { sendJSON(Self.errorEnvelope(id: nil, code: "screen_locked", message: ComputerUseError.screenLocked.description)); return }
            if !CGPreflightScreenCaptureAccess() {
                let g = PermissionStatusProbe.fresh(.screenRecording) ?? false; if g { restart() }
                sendJSON(Self.errorEnvelope(id: nil, code: "permission_denied", message: g ? "restarting to take Screen Recording" : "Screen Recording is not granted")); return
            }
        }
        let defaultCrop = (options["crop"] as? String) ?? "active_window", defaultMaxWidth = (options["max_width"] as? NSNumber)?.intValue ?? 1280
        let defaultQuality = (options["quality"] as? NSNumber)?.doubleValue ?? 0.75
        let watchdogMs = min(30_000, max(1000, (options["watchdog_ms"] as? NSNumber)?.intValue ?? 5000))
        let axMode = LiveControlAXMode.parse(options["ax_mode"] as? String)
        let adapters = LiveControlMacAdapters(), executor = overrideExecutor ?? LiveControlExecutor(
            frameSource: LiveControlSCKFrameSource(), windowResolver: adapters, axSnapper: adapters, inputSink: adapters, cursorSink: adapters,
            isSecureInput: { LiveControlPrivacyFilter.isSecureInputActive() },
            isLeaseValid: { SessionRegistry.isLiveControlActive(id: leaseToken) },
            defaultCrop: defaultCrop, defaultMaxWidth: defaultMaxWidth, defaultQuality: defaultQuality,
            axMode: axMode, axDiff: axMode == .off ? nil : LiveControlAXDiff(provider: LiveControlMacAXProvider()),
            ocrRecognizer: axMode == .off ? nil : LiveControlAppleVisionOCR()
        )
        let center: NotificationCenter? = localStopCenter ?? (skipPermissionCheck ? nil : DistributedNotificationCenter.default())
        let stopObserver = center?.addObserver(forName: Notification.Name("com.comma.cua.daemonStopRequested"), object: nil, queue: nil) {
            [weak executor] _ in Self.handleLocalStopNotification(executor: executor)
        }
        let wsCenter: NotificationCenter? = workspaceCenter ?? (skipPermissionCheck ? nil : NSWorkspace.shared.notificationCenter)
        let appObserver = wsCenter?.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil) {
            [weak executor] _ in executor?.invalidateObservation()
        }
        defer {
            if let stopObserver { center?.removeObserver(stopObserver) }
            if let appObserver { wsCenter?.removeObserver(appObserver) }
        }
        let takeoverID = LiveControlTakeoverHub.shared.register { [weak executor] in executor?.triggerUserTakeover() }; let monitorHandle = MonitorHandle()
        defer { LiveControlTakeoverHub.shared.unregister(takeoverID); monitorHandle.close() }
        if !skipPermissionCheck {
            let sem = DispatchSemaphore(value: 0); var installed = false
            Task { @MainActor [weak executor] in
                if let m = NSEvent.addGlobalMonitorForEvents(matching: [.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel], handler: {
                    [weak executor] event in
                    Self.handleGlobalEvent(
                        type: event.type,
                        keyCode: event.type == .keyDown ? event.keyCode : 0,
                        eventUserData: event.cgEvent?.getIntegerValueField(.eventSourceUserData) ?? 0,
                        foregroundSessionActive: ForegroundHIDInputDriver.hasActiveForegroundSession,
                        executor: executor
                    )
                }) { installed = monitorHandle.attach(m) }; sem.signal()
            }
            if sem.wait(timeout: .now() + 2.0) != .success || !installed { sendJSON(Self.errorEnvelope(id: nil, code: "permission_denied", message: "Global event monitor unavailable")); return }
        }
        let sock = socket
        let onTimeout: @Sendable () -> Void = { [weak self, weak executor] in
            let idle = self?.cancelWork() ?? true
            executor?.stop()
            if idle { releaseLease() }
            shutdown(sock, SHUT_RDWR); self?.markClosed()
        }
        var cancelWatchdog: (() -> Void)?, defaultTimer: DispatchSourceTimer?
        func armWatchdog() {
            if let custom = watchdogArm { cancelWatchdog?(); cancelWatchdog = custom(onTimeout); return }
            let t = defaultTimer ?? { let s = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated)); s.setEventHandler(handler: onTimeout); defaultTimer = s; s.resume(); return s }()
            t.schedule(deadline: .now() + .milliseconds(watchdogMs))
        }
        armWatchdog(); defer { markClosed(); cancelWatchdog?(); defaultTimer?.cancel(); executor.stop(); _ = cancelWork() }
        if LiveControlTakeoverHub.shared.isHeld { executor.triggerUserTakeover() }
        var ack: [String: Any] = ["ok": true, "type": "ack", "session_id": sessionId ?? "", "watchdog_ms": watchdogMs, "ax_mode": axMode.rawValue]
        if let ctx = deviceContextProvider() { ack["device_context"] = ctx.jsonObject() }
        sendJSON(ack)
        if overrideExecutor == nil { Task.detached(priority: .userInitiated) { await executor.warmUp() } }
        var buffer = [UInt8](repeating: 0, count: 65536); var pending = initialPending
        func drainPending() -> Bool {
            while let nl = pending.firstIndex(of: 10) {
                let line = pending[..<nl]; pending.removeSubrange(...nl)
                guard !line.isEmpty, let obj = (try? JSONSerialization.jsonObject(with: Data(line))) as? [String: Any] else {
                    sendJSON(Self.errorEnvelope(id: nil, code: "unsupported_action", message: "Invalid JSON message")); continue
                }
                armWatchdog()
                let id = obj["id"]; let op = (obj["op"] as? String ?? "").lowercased()
                switch op {
                case "heartbeat": sendJSON(Self.withID(id, ["ok": true, "type": "ack"]))
                case "cancel_act":
                    if let actionID = obj["action_id"] as? String, !actionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        executor.cancelAction(id: actionID)
                        sendJSON(Self.withID(id, ["ok": true, "type": "ack"]))
                    } else {
                        sendJSON(Self.errorEnvelope(id: id, code: "unsupported_action", message: "Missing action_id"))
                    }
                case "stop":
                    // Mark work cancelled before executor.stop() unblocks in-flight actions so drainWork
                    // cannot race ahead and emit an act_receipt before the stop ack.
                    _ = cancelWork()
                    executor.stop()
                    if cancelWork(waitMs: stopDrainTimeoutMs) {
                        releaseLease()
                        sendJSON(Self.withID(id, ["ok": true, "type": "ack"]), markClosed: true)
                    } else {
                        sendJSON(Self.errorEnvelope(id: id, code: "transport_error", message: "in-flight action did not stop"), markClosed: true)
                    }
                    return true
                case "frame_req", "act":
                    if !enqueueWork(obj, executor: executor, defaultCrop: defaultCrop, defaultMaxWidth: defaultMaxWidth, defaultQuality: defaultQuality) {
                        sendJSON(Self.errorEnvelope(id: id, code: "transport_error", message: "Work queue full"))
                    }
                default: sendJSON(Self.errorEnvelope(id: id, code: "unsupported_action", message: "Unsupported op: \(op)"))
                }
            }
            return false
        }
        if drainPending() { return }
        while true { let n = read(socket, &buffer, buffer.count); if n <= 0 { break }; pending.append(contentsOf: buffer[0..<n]); if drainPending() { return } }
    }
    static func handleMessage(
        _ obj: [String: Any], executor: LiveControlExecutor, defaultCrop: String = "active_window", defaultMaxWidth: Int = 1280, defaultQuality: Double = 0.75
    ) async -> (reply: [String: Any], shouldStop: Bool) {
        let id = obj["id"]; let op = (obj["op"] as? String ?? "").lowercased()
        switch op {
        case "heartbeat": return (withID(id, ["ok": true, "type": "ack"]), false)
        case "cancel_act":
            guard let actionID = obj["action_id"] as? String, !actionID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return (errorEnvelope(id: id, code: "unsupported_action", message: "Missing action_id"), false)
            }
            executor.cancelAction(id: actionID)
            return (withID(id, ["ok": true, "type": "ack"]), false)
        case "stop": executor.stop(); return (withID(id, ["ok": true, "type": "ack"]), true)
        case "frame_req":
            let req = LiveControlFrameRequest(
                crop: (obj["crop"] as? String) ?? defaultCrop, maxWidth: num(obj, "max_width")?.intValue ?? defaultMaxWidth,
                quality: num(obj, "quality")?.doubleValue ?? defaultQuality, zoomRect: parseRect(obj["zoom_rect"]),
                minFrameSeq: num(obj, "min_frame_seq")?.uint64Value, minCaptureTsMs: num(obj, "min_capture_ts_ms")?.int64Value,
                waitTimeoutMs: num(obj, "wait_timeout_ms")?.intValue ?? 250, axBaseSeq: uint64(obj, "ax_base_seq")
            )
            switch await executor.requestFrame(req) {
            case let .rejected(reason): return (errorEnvelope(id: id, code: reason, message: reason), false)
            case let .frame(f): var out = frameFields(f); out["ok"] = true; out["type"] = "frame"; return (withID(id, out), false)
            }
        case "act":
            let actReq = LiveControlActionRequest(
                actionID: (obj["action_id"] as? String) ?? (id as? String) ?? "", action: parseAction((obj["action"] as? [String: Any]) ?? obj),
                expectedFrameSeq: num(obj, "expected_frame_seq")?.uint64Value, expectedGeomGen: num(obj, "expected_geom_gen")?.intValue,
                anchorWindowID: num(obj, "anchor_window_id")?.intValue, anchorWindowBounds: parseRect(obj["anchor_window_bounds"]),
                returnFrameAfterMs: num(obj, "return_frame_after_ms")?.intValue, axBaseSeq: uint64(obj, "ax_base_seq")
            )
            let r = await executor.execute(act: actReq)
            let snapVal: Any = r.snappedAX.map { ["role": $0.role, "pt": ["x": $0.pt.x, "y": $0.pt.y]] as [String: Any] } ?? NSNull()
            var payload: [String: Any] = [
                "ok": true, "type": "act_receipt", "action_id": r.actionID, "outcome": r.outcome.rawValue, "reason": r.reason ?? NSNull(),
                "snapped_ax": snapVal, "cursor_pt": r.cursorPt.map { ["x": $0.x, "y": $0.y] as [String: Any] } ?? NSNull(),
                "post_action_ts_ms": r.postActionTsMs ?? NSNull(), "elapsed_ms": r.elapsedMs,
            ]
            if let effectChanged = r.effectChanged { payload["effect_changed"] = effectChanged }
            if let completedSteps = r.completedSteps { payload["completed_steps"] = completedSteps }
            if let totalSteps = r.totalSteps { payload["total_steps"] = totalSteps }
            if actReq.returnFrameAfterMs != nil { payload["next_frame"] = r.nextFrame.map(frameFields) ?? NSNull() }
            return (withID(id, payload), false)
        default: return (errorEnvelope(id: id, code: "unsupported_action", message: "Unsupported op: \(op)"), false)
        }
    }
    private static func num(_ d: [String: Any], _ k: String) -> NSNumber? { d[k] as? NSNumber }
    private static func finiteDouble(_ d: [String: Any], _ k: String) -> Double? {
        guard let n = d[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.doubleValue.isFinite else { return nil }
        return n.doubleValue
    }
    private static func uint64(_ d: [String: Any], _ k: String) -> UInt64? {
        guard let n = d[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.int64Value >= 0, n.doubleValue.rounded() == n.doubleValue else { return nil }
        return UInt64(n.int64Value)
    }
    private static func strictInt(_ d: [String: Any], _ k: String) -> Int? {
        guard let n = d[k] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
              n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue,
              n.doubleValue >= Double(Int.min), n.doubleValue <= Double(Int.max) else { return nil }
        return Int(n.doubleValue)
    }
    internal static func parseAction(_ a: [String: Any], allowBatch: Bool = true) -> LiveControlAction {
        let kind = (a["type"] as? String ?? "").lowercased(), x = num(a, "x")?.doubleValue, y = num(a, "y")?.doubleValue, bad = LiveControlAction.invalid("unsupported_action")
        switch kind {
        case "click", "double_click", "right_click":
            guard let x, let y else { return bad }
            return .click(x: x, y: y, button: kind == "right_click" ? .right : .left, clicks: kind == "double_click" ? 2 : 1)
        case "point":
            guard allowBatch, let px = finiteDouble(a, "x"), let py = finiteDouble(a, "y") else { return bad }
            return .point(x: px, y: py)
        case "drag": guard let x, let y, let x2 = num(a, "x2")?.doubleValue, let y2 = num(a, "y2")?.doubleValue else { return bad }; return .drag(x: x, y: y, x2: x2, y2: y2)
        case "scroll": guard let x, let y, let dx = num(a, "dx")?.intValue, let dy = num(a, "dy")?.intValue else { return bad }; return .scroll(x: x, y: y, dx: Int32(dx), dy: Int32(dy))
        case "type": guard (x == nil) == (y == nil), let t = a["text"] as? String else { return bad }; return .type(x: x, y: y, text: t, submit: (a["submit"] as? Bool) ?? false)
        case "key":
            guard let combo = a["key"] as? String, !combo.isEmpty else { return bad }
            if a["repeat"] != nil {
                guard let rep = strictInt(a, "repeat"), (1...20).contains(rep) else { return bad }
                return .key(combo, repeatCount: rep)
            }
            return .key(combo, repeatCount: 1)
        case "open_app": return .openApp((a["name"] as? String) ?? "")
        case "open_url": return .openURL((a["url"] as? String) ?? "")
        case "wait":
            let hasMs = a["ms"] != nil, hasUntil = a["until"] != nil
            if hasMs && !hasUntil {
                guard a["timeout_ms"] == nil, a["text"] == nil, let ms = strictInt(a, "ms") else { return bad }
                return .wait(ms: min(2000, max(0, ms)))
            }
            if hasUntil && !hasMs {
                guard let untilStr = a["until"] as? String, let cond = LiveControlWaitCondition(rawValue: untilStr) else { return bad }
                let timeoutMs: Int
                if a["timeout_ms"] != nil {
                    guard let t = strictInt(a, "timeout_ms") else { return bad }
                    timeoutMs = min(2000, max(100, t))
                } else {
                    timeoutMs = 1500
                }
                switch cond {
                case .screenChanged:
                    guard a["text"] == nil else { return bad }
                    return .waitUntil(condition: cond, text: nil, timeoutMs: timeoutMs)
                case .axContains, .axAbsent:
                    guard let txt = a["text"] as? String, !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, txt.utf8.count <= 128 else { return bad }
                    return .waitUntil(condition: cond, text: txt, timeoutMs: timeoutMs)
                }
            }
            return bad
        case "batch":
            guard allowBatch, let rawSteps = a["steps"] as? [[String: Any]], (1...6).contains(rawSteps.count) else { return bad }
            var parsed: [LiveControlAction] = []
            parsed.reserveCapacity(rawSteps.count)
            for (idx, step) in rawSteps.enumerated() {
                let s = parseAction(step, allowBatch: false)
                switch s {
                case .invalid, .batch, .point: return bad
                case .openApp where idx < rawSteps.count - 1, .openURL where idx < rawSteps.count - 1: return bad
                default: parsed.append(s)
                }
            }
            return .batch(parsed)
        case "system":
            guard let act = a["action"] as? String, LiveControlAction.validSystemActions.contains(act) else { return bad }
            if act == "set_volume" {
                guard let n = a["value"] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                      n.doubleValue.isFinite, n.doubleValue.rounded() == n.doubleValue,
                      n.doubleValue >= 0, n.doubleValue <= 100 else { return bad }
                return .system(action: act, value: Int(n.doubleValue))
            }
            guard a["value"] == nil else { return bad }
            return .system(action: act, value: nil)
        default: return bad
        }
    }
    private static func frameFields(_ f: LiveControlFrame) -> [String: Any] {
        let aw: Any = f.activeWindow.map { w -> [String: Any] in
            ["window_id": w.windowID, "pid": w.pid, "app_name": w.appName, "bundle_id": w.bundleID,
             "bounds_pt": ["x": w.bounds.minX, "y": w.bounds.minY, "width": w.bounds.width, "height": w.bounds.height]]
        } ?? NSNull()
        var out: [String: Any] = [
            "frame_seq": f.frameSeq, "capture_ts_ms": f.captureTsMs, "display_id": f.displayID, "geom_gen": f.geomGen,
            "crop_origin_pt": ["x": f.cropOriginPt.x, "y": f.cropOriginPt.y], "crop_size_pt": ["width": f.cropSizePt.width, "height": f.cropSizePt.height],
            "image_width": f.imageWidth, "image_height": f.imageHeight, "active_window": aw, "secure_input": false, "jpeg_base64": f.jpegData.base64EncodedString(),
        ]
        if let ax = f.ax { out["ax"] = ax.jsonObject() }
        return out
    }
    private static func withID(_ id: Any?, _ dict: [String: Any]) -> [String: Any] { var o = dict; if let id { o["id"] = id }; return o }
    private static func errorEnvelope(id: Any?, code: String, message: String) -> [String: Any] { withID(id, ["ok": false, "type": "error", "code": code, "message": message]) }
    private func markClosed() { writeLock.withLock { writeClosed = true } }
    private func sendJSON(_ object: [String: Any], markClosed closeAfter: Bool = false) {
        guard var d = try? JSONSerialization.data(withJSONObject: object) else { return }; d.append(10)
        writeLock.withLock {
            guard !writeClosed else { return }
            if closeAfter { writeClosed = true }
            d.withUnsafeBytes { r in
                guard let b = r.baseAddress else { return }; var s = 0
                while s < d.count { let n = Darwin.write(socket, b.advanced(by: s), d.count - s); if n <= 0 { break }; s += n }
            }
        }
    }
    private static func parseRect(_ raw: Any?) -> CGRect? {
        guard let d = raw as? [String: Any], let x = num(d, "x")?.doubleValue, let y = num(d, "y")?.doubleValue,
              let w = num(d, "width")?.doubleValue, let h = num(d, "height")?.doubleValue else { return nil }
        return CGRect(x: x, y: y, width: w, height: h)
    }
    private func enqueueWork(_ obj: [String: Any], executor: LiveControlExecutor, defaultCrop: String, defaultMaxWidth: Int, defaultQuality: Double) -> Bool {
        let item = WorkItem(obj)
        return workLock.withLock {
            guard !workCancelled, workQueue.count < 64 else { return false }
            workQueue.append(item)
            if activeTask == nil {
                activeTask = Task.detached(priority: .userInitiated) {
                    await self.drainWork(executor: executor, defaultCrop: defaultCrop, defaultMaxWidth: defaultMaxWidth, defaultQuality: defaultQuality)
                }
            }
            return true
        }
    }
    private func drainWork(executor: LiveControlExecutor, defaultCrop: String, defaultMaxWidth: Int, defaultQuality: Double) async {
        while true {
            let (next, release): (WorkItem?, (@Sendable () -> Void)?) = workLock.withLock {
                if workCancelled || workQueue.isEmpty {
                    activeTask = nil; let waiters = idleWaiters; idleWaiters.removeAll(); for s in waiters { s.signal() }
                    return (nil, workCancelled ? leaseRelease : nil)
                }
                return (workQueue.removeFirst(), nil)
            }
            guard let item = next else { release?(); return }
            let result = await Self.handleMessage(item.payload, executor: executor, defaultCrop: defaultCrop, defaultMaxWidth: defaultMaxWidth, defaultQuality: defaultQuality)
            let cancelled = workLock.withLock { workCancelled }
            if !Task.isCancelled && !cancelled { sendJSON(result.reply) }
        }
    }
    @discardableResult
    private func cancelWork(waitMs: Int = 0) -> Bool {
        let (idle, sem): (Bool, DispatchSemaphore?) = workLock.withLock {
            workCancelled = true; workQueue.removeAll(); activeTask?.cancel()
            guard activeTask != nil else { return (true, nil) }
            guard waitMs > 0 else { return (false, nil) }
            let s = DispatchSemaphore(value: 0); idleWaiters.append(s); return (false, s)
        }
        guard !idle, let sem else { return idle }
        return sem.wait(timeout: .now() + .milliseconds(waitMs)) == .success
    }
}
