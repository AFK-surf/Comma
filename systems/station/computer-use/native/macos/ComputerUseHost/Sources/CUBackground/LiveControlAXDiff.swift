import AppKit
import ApplicationServices
import Foundation
public enum LiveControlAXMode: String, Sendable, Equatable { case off, snapshot, delta; public static func parse(_ r: String?) -> Self { r.flatMap { Self(rawValue: $0.lowercased()) } ?? .off } }
public enum LiveControlAXPayloadMode: String, Sendable, Equatable { case full, delta, unchanged, clear }
public struct LiveControlAXRect: Sendable, Equatable {
    public let x: Int, y: Int, width: Int, height: Int; public func jsonObject() -> [String: Any] { ["x": x, "y": y, "width": width, "height": height] }
}
public enum LiveControlAXElementKey: Hashable, @unchecked Sendable {
    case element(AXUIElement), token(String)
    public static func == (l: Self, r: Self) -> Bool { switch (l, r) { case let (.element(a), .element(b)): CFEqual(a, b); case let (.token(a), .token(b)): a == b; default: false } }
    public func hash(into h: inout Hasher) { switch self { case let .element(e): h.combine(0); h.combine(CFHash(e)); case let .token(s): h.combine(1); h.combine(s) } }
}
public struct LiveControlAXNode: Sendable, Equatable {
    public let id: Int, role: String, rectPt: LiveControlAXRect, enabled: Bool, focused: Bool; public var label: String?
    public func jsonObject() -> [String: Any] {
        var o: [String: Any] = ["id": id, "role": role, "rect_pt": rectPt.jsonObject(), "enabled": enabled, "focused": focused]; if let label, !label.isEmpty { o["label"] = label }; return o
    }
}
public struct LiveControlAXPayload: Sendable, Equatable {
    public var v: Int = 1
    public let mode: LiveControlAXPayloadMode, baseSeq: UInt64?, upsert: [LiveControlAXNode], remove: [Int], truncated: Bool
    public let isOCRFallback: Bool
    public init(v: Int = 1, mode: LiveControlAXPayloadMode, baseSeq: UInt64?, upsert: [LiveControlAXNode], remove: [Int], truncated: Bool, isOCRFallback: Bool = false) {
        self.v = v; self.mode = mode; self.baseSeq = baseSeq; self.upsert = upsert; self.remove = remove; self.truncated = truncated; self.isOCRFallback = isOCRFallback
    }
    public func jsonObject() -> [String: Any] {
        ["v": v, "mode": mode.rawValue, "base_seq": baseSeq.map { NSNumber(value: $0) } ?? NSNull(), "upsert": upsert.map { $0.jsonObject() }, "remove": remove, "truncated": truncated]
    }
    public func encodedUTF8Size() -> Int { (try? JSONSerialization.data(withJSONObject: jsonObject()).count) ?? Int.max }
}
public struct LiveControlAXRawElement: Sendable, Equatable {
    public let key: LiveControlAXElementKey, role: String; public var subrole: String?; public let frame: CGRect; public var enabled = true, focused = false, label: String?
}
public enum LiveControlAXScanResult: Sendable, Equatable { case elements([LiveControlAXRawElement], truncated: Bool), timedOut, unavailable }
public struct LiveControlAXLabelScan: Sendable, Equatable {
    public let labels: [String]
    public let complete: Bool
    public init(labels: [String], complete: Bool) {
        self.labels = labels
        self.complete = complete
    }
}
public protocol LiveControlAXProvider: Sendable {
    func scanWindow(_ window: LiveControlWindowInfo, cropRect: CGRect, deadlineMs: Int64, clock: LiveControlClock, isCancelled: @escaping @Sendable () -> Bool) -> LiveControlAXScanResult
    func scanWaitLabels(_ window: LiveControlWindowInfo, cropRect: CGRect, deadlineMs: Int64, clock: LiveControlClock, isCancelled: @escaping @Sendable () -> Bool) -> LiveControlAXScanResult
}
public extension LiveControlAXProvider {
    func scanWaitLabels(_ window: LiveControlWindowInfo, cropRect: CGRect, deadlineMs: Int64, clock: LiveControlClock, isCancelled: @escaping @Sendable () -> Bool) -> LiveControlAXScanResult {
        scanWindow(window, cropRect: cropRect, deadlineMs: deadlineMs, clock: clock, isCancelled: isCancelled)
    }
}
public struct LiveControlAppEntry: Sendable, Equatable { public let name: String?, bundleID: String?, isRegular: Bool }
public struct LiveControlDeviceContext: Sendable, Equatable {
    public let frontmostApp: String?, runningApps: [String], displayCount: Int
    public func jsonObject() -> [String: Any] { ["frontmost_app": frontmostApp ?? NSNull(), "running_apps": runningApps, "display_count": displayCount] }
    public static func build(frontmost: LiveControlAppEntry?, running: [LiveControlAppEntry], displayCount: Int) -> Self? {
        guard displayCount > 0 else { return nil }
        let safe: (LiveControlAppEntry) -> String? = { a in
            guard !LiveControlPrivacyPolicy.shouldExclude(bundleID: a.bundleID, appName: a.name), let r = a.name else { return nil }
            let c = LiveControlAXDiff.truncateUTF8(r, maxBytes: 48); return c.isEmpty ? nil : c
        }
        var seen = Set<String>(); let apps = running.filter(\.isRegular).compactMap(safe).filter { seen.insert($0).inserted }.sorted()
        return Self(frontmostApp: frontmost.flatMap(safe), runningApps: Array(apps.prefix(25)), displayCount: displayCount)
    }
    public static func liveSnapshot() -> Self? {
        var n: UInt32 = 0; guard CGGetActiveDisplayList(0, nil, &n) == .success, n > 0 else { return nil }
        let ws = NSWorkspace.shared, map: (NSRunningApplication) -> LiveControlAppEntry = { .init(name: $0.localizedName, bundleID: $0.bundleIdentifier, isRegular: $0.activationPolicy == .regular) }
        return build(frontmost: ws.frontmostApplication.map(map), running: ws.runningApplications.filter { $0.activationPolicy == .regular }.map(map), displayCount: Int(n))
    }
}
public final class LiveControlDeviceContextCache: @unchecked Sendable {
    public static let shared = LiveControlDeviceContextCache(), ttlMs: Int64 = 5_000
    private static let queue = DispatchQueue(label: "CommaComputerUse.LiveControlDeviceCtx", qos: .utility)
    private let lock = NSLock(), clock: LiveControlClock, schedule: @Sendable (@escaping @Sendable () -> Void) -> Void, fetch: @Sendable () -> LiveControlDeviceContext?
    private var cached: LiveControlDeviceContext?, refreshedAtMs: Int64 = 0, refreshing = false
    public init(clock: LiveControlClock = LiveControlMonotonicClock(), schedule: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil,
                fetch: @escaping @Sendable () -> LiveControlDeviceContext? = { LiveControlDeviceContext.liveSnapshot() }) {
        (self.clock, self.fetch) = (clock, fetch); self.schedule = schedule ?? { Self.queue.async(execute: $0) }
    }
    public func warmUp() { _ = snapshot() }
    public func snapshot() -> LiveControlDeviceContext? {
        let now = clock.nowMs()
        let (snap, kick): (LiveControlDeviceContext?, Bool) = lock.withLock {
            if let c = cached, now - refreshedAtMs < Self.ttlMs { return (.init(frontmostApp: nil, runningApps: c.runningApps, displayCount: c.displayCount), false) }
            if refreshing { return (nil, false) }; refreshing = true; return (nil, true)
        }
        if kick {
            let f = fetch, c = clock; schedule { [weak self] in let n = f(); self?.lock.withLock { self?.cached = n; self?.refreshedAtMs = c.nowMs(); self?.refreshing = false } }
        }
        return snap
    }
}
public final class LiveControlAXDiff: @unchecked Sendable {
    public static let maxDepth = 12, maxVisited = 320, maxChildrenPerParent = 24, maxOutputNodes = 50, maxLabelBytes = 48, maxJSONBytes = 3_000, budgetMs: Int64 = 45, cooldownMs: Int64 = 5_000
    private static let axQueue = DispatchQueue(label: "CommaComputerUse.LiveControlAX", qos: .userInitiated), noLabelRoles: Set<String> = ["text_field", "search_field"]
    internal static let waitExcludedRawRoles: Set<String> = [
        "AXSecureTextField", "AXTextField", "AXTextArea", "AXSearchField", "AXComboBox", "AXWebArea",
        "text_field", "text_area", "search_field", "combo_box", "web_area",
    ]
    private static let roleMap: [String: String] = [
        "AXButton": "button", "button": "button", "AXTextField": "text_field", "AXTextArea": "text_field", "text_field": "text_field",
        "AXSearchField": "search_field", "search_field": "search_field", "AXLink": "link", "link": "link", "AXTab": "tab", "tab": "tab",
        "AXMenuItem": "menu_item", "AXMenuBarItem": "menu_item", "menu_item": "menu_item", "AXCheckBox": "checkbox", "checkbox": "checkbox",
        "AXRadioButton": "radio", "radio": "radio", "AXPopUpButton": "popup", "AXComboBox": "popup", "popup": "popup", "AXRow": "row", "row": "row", "AXCell": "cell", "cell": "cell",
    ]
    private typealias KeyedNode = (LiveControlAXElementKey, LiveControlAXNode)
    private struct Baseline { let winID: Int, pid: pid_t, geomGen: Int, zoom: CGRect?, seq: UInt64, entries: [LiveControlAXElementKey: LiveControlAXNode] }
    public final class PendingScan: @unchecked Sendable {
        enum Outcome { case clear, empty, scan(LiveControlAXScanResult) }
        private let lock = NSLock(), diff: LiveControlAXDiff, window: LiveControlWindowInfo?, cropRect: CGRect, gen: UInt64; private var cancelled = false, waited = false, cleanEmpty = false, outcome: Outcome?
        private let ready = DispatchSemaphore(value: 0), deadlineMs: Int64
        fileprivate init(diff: LiveControlAXDiff, window: LiveControlWindowInfo?, cropRect: CGRect, gen: UInt64, deadlineMs: Int64 = 0, immediate: Outcome? = nil) {
            (self.diff, self.window, self.cropRect, self.gen, self.outcome) = (diff, window, cropRect, gen, immediate)
            self.deadlineMs = deadlineMs
        }
        var waitedForScan: Bool { lock.withLock { waited } }
        public var isCleanEmpty: Bool { lock.withLock { cleanEmpty } }
        fileprivate func isCancelled() -> Bool { lock.withLock { cancelled } }
        fileprivate func complete(_ v: Outcome) {
            lock.withLock { if !cancelled { outcome = v } }; ready.signal()
        }
        public func cancel() { lock.withLock { cancelled = true }; ready.signal() }
        public func collectNow(mode: LiveControlAXMode, geomGen: Int, zoomRect: CGRect?, frameSeq: UInt64, axBaseSeq: UInt64?) -> LiveControlAXPayload? {
            collect(waitUpToMs: 0, mode: mode, geomGen: geomGen, zoomRect: zoomRect, frameSeq: frameSeq, axBaseSeq: axBaseSeq)
        }
        public func collect(waitUpToMs: Int, mode: LiveControlAXMode, geomGen: Int, zoomRect: CGRect?, frameSeq: UInt64, axBaseSeq: UInt64?) -> LiveControlAXPayload? {
            if waitUpToMs > 0, lock.withLock({ outcome == nil && !cancelled }) {
                let waitMs = min(waitUpToMs, Int(deadlineMs - diff.clock.nowMs()))
                if waitMs > 0, lock.withLock({ waited = outcome == nil && !cancelled; return waited }) { _ = ready.wait(timeout: .now() + .milliseconds(waitMs)) }
            }
            let result = lock.withLock { () -> Outcome? in
                guard !cancelled else { return nil }
                if outcome == nil { cancelled = true }
                return outcome
            }
            let (payload, isClean) = diff.finalize(outcome: result, gen: gen, mode: mode, window: window, cropRect: cropRect, geomGen: geomGen, zoomRect: zoomRect, frameSeq: frameSeq, axBaseSeq: axBaseSeq)
            lock.withLock { cleanEmpty = isClean }
            return payload
        }
    }
    private let provider: LiveControlAXProvider, clock: LiveControlClock, schedule: @Sendable (@escaping @Sendable () -> Void) -> Void, lock = NSLock()
    private var baseline: Baseline?, nextID = 1, generation: UInt64 = 0, pidTimeouts: [pid_t: Int] = [:], pidCooldownUntil: [pid_t: Int64] = [:]
    private weak var activeScan: PendingScan?
    public init(provider: LiveControlAXProvider, clock: LiveControlClock = LiveControlMonotonicClock(), schedule: (@Sendable (@escaping @Sendable () -> Void) -> Void)? = nil) {
        (self.provider, self.clock) = (provider, clock); self.schedule = schedule ?? { Self.axQueue.async(execute: $0) }
    }
    @discardableResult public func reset() -> UInt64 {
        lock.withLock { activeScan?.cancel(); generation &+= 1; baseline = nil; nextID = 1; return generation }
    }
    public func prewarm(pid: pid_t) { (provider as? LiveControlMacAXProvider)?.prewarmActivation(pid: pid) }
    public func scanLabels(
        window: LiveControlWindowInfo,
        cropRect: CGRect,
        deadlineMs: Int64,
        isCancelled: @escaping @Sendable () -> Bool
    ) -> LiveControlAXLabelScan? {
        guard !LiveControlPrivacyPolicy.shouldExclude(bundleID: window.bundleID, appName: window.appName) else {
            return nil
        }
        let scan = provider.scanWaitLabels(window, cropRect: cropRect, deadlineMs: deadlineMs, clock: clock, isCancelled: isCancelled)
        guard case let .elements(raw, truncated) = scan else { return nil }
        var labels: [String] = []
        for item in raw {
            if item.role == "AXSecureTextField" || item.subrole == "AXSecureTextField" { continue }
            if Self.waitExcludedRawRoles.contains(item.role) { continue }
            if item.role != "AXStaticText" {
                guard let role = Self.normalizeRole(item.role, subrole: item.subrole) else { continue }
                guard !Self.noLabelRoles.contains(role) else { continue }
            }
            if let lbl = item.label?.trimmingCharacters(in: .whitespacesAndNewlines), !lbl.isEmpty {
                labels.append(lbl)
            }
        }
        let complete = !truncated && clock.nowMs() < deadlineMs
        return LiveControlAXLabelScan(labels: labels, complete: complete)
    }
    public func scanLabelsAsync(
        window: LiveControlWindowInfo,
        cropRect: CGRect,
        deadlineMs: Int64,
        isCancelled: @escaping @Sendable () -> Bool
    ) async -> LiveControlAXLabelScan? {
        await withCheckedContinuation { continuation in
            schedule { [weak self] in
                let scan = self?.scanLabels(
                    window: window, cropRect: cropRect, deadlineMs: deadlineMs, isCancelled: isCancelled
                )
                continuation.resume(returning: scan)
            }
        }
    }
    public static func normalizeRole(_ role: String, subrole: String? = nil) -> String? {
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return nil }
        return subrole == "AXSearchField" ? "search_field" : (role == "AXRadioButton" && subrole == "AXTabButton") ? "tab" : roleMap[role]
    }
    public static func truncateUTF8(_ raw: String, maxBytes: Int = maxLabelBytes) -> String {
        let c = raw.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ").trimmingCharacters(in: .whitespacesAndNewlines)
        if c.utf8.count <= maxBytes { return c }; var out = "", b = 0; for ch in c { let n = ch.utf8.count; if b + n > maxBytes { break }; out.append(ch); b += n }; return out
    }
    public func beginScan(window: LiveControlWindowInfo?, cropRect: CGRect) -> PendingScan {
        guard let window, !LiveControlPrivacyPolicy.shouldExclude(bundleID: window.bundleID, appName: window.appName) else {
            return PendingScan(diff: self, window: window, cropRect: cropRect, gen: reset(), immediate: .clear)
        }
        let clock = self.clock, deadline = clock.nowMs() + Self.budgetMs, provider = self.provider
        let (pending, gen): (PendingScan?, UInt64) = lock.withLock {
            guard (pidCooldownUntil[window.pid] ?? 0) <= deadline - Self.budgetMs, activeScan == nil else { return (nil, generation) }
            let scan = PendingScan(diff: self, window: window, cropRect: cropRect, gen: generation, deadlineMs: deadline)
            activeScan = scan
            return (scan, generation)
        }
        guard let handle = pending else { return PendingScan(diff: self, window: window, cropRect: cropRect, gen: gen, immediate: .empty) }
        schedule { [weak self] in
            guard let self else { return }
            let s = handle.isCancelled() ? LiveControlAXScanResult.unavailable : provider.scanWindow(window, cropRect: cropRect, deadlineMs: deadline, clock: clock) { handle.isCancelled() }
            let raw: LiveControlAXScanResult
            if case let .elements(elements, _) = s, !handle.isCancelled(), clock.nowMs() > deadline {
                raw = elements.isEmpty ? .timedOut : .elements(elements, truncated: true)
            } else {
                raw = s
            }
            self.recordScanResult(raw, pid: window.pid, cancelled: handle.isCancelled()); handle.complete(.scan(raw))
        }
        return handle
    }
    private func recordScanResult(_ result: LiveControlAXScanResult, pid: pid_t, cancelled: Bool) {
        lock.withLock {
            activeScan = nil; if cancelled { return }; let now = clock.nowMs()
            if pidTimeouts.count > 64 { pidTimeouts.removeAll() }
            if pidCooldownUntil.count > 64 { pidCooldownUntil = pidCooldownUntil.filter { $0.value > now }; if pidCooldownUntil.count > 64 { pidCooldownUntil.removeAll() } }
            guard case .timedOut = result else { pidTimeouts[pid] = 0; return }
            let c = pidTimeouts[pid, default: 0] + 1
            if c >= 2 { pidTimeouts[pid] = 0; pidCooldownUntil[pid] = now + Self.cooldownMs } else { pidTimeouts[pid] = c }
        }
    }
    private func finalize(outcome: PendingScan.Outcome?, gen: UInt64, mode: LiveControlAXMode, window: LiveControlWindowInfo?, cropRect: CGRect,
                          geomGen: Int, zoomRect: CGRect?, frameSeq: UInt64, axBaseSeq: UInt64?) -> (LiveControlAXPayload?, Bool) {
        guard mode != .off else { return (nil, false) }
        if case .clear = outcome {
            return lock.withLock { guard generation == gen else { return (nil, false) }; baseline = nil; nextID = 1; return (.init(mode: .clear, baseSeq: nil, upsert: [], remove: [], truncated: false), false) }
        }
        guard case let .scan(.elements(raw, scanTruncated)) = outcome, let window, !window.isExcluded else {
            lock.withLock {
                if generation == gen, let b = baseline, (window.map { b.winID != $0.windowID || b.pid != $0.pid } ?? true) || b.geomGen != geomGen || b.zoom != zoomRect { baseline = nil; nextID = 1 }
            }
            return (nil, false)
        }
        var seen = Set<LiveControlAXElementKey>(), truncated = scanTruncated
        var cands: [(key: LiveControlAXElementKey, role: String, rect: LiveControlAXRect, en: Bool, foc: Bool, lbl: String?)] = []
        for item in raw {
            guard let role = Self.normalizeRole(item.role, subrole: item.subrole), item.frame.width > 0, item.frame.height > 0 else { continue }
            let i = cropRect.isEmpty ? item.frame : item.frame.intersection(cropRect); guard !i.isNull, !i.isEmpty else { continue }
            let rect = LiveControlAXRect(x: Int(i.minX.rounded()), y: Int(i.minY.rounded()), width: Int(i.width.rounded()), height: Int(i.height.rounded()))
            guard rect.width > 0, rect.height > 0, seen.insert(item.key).inserted else { continue }
            if cands.count >= Self.maxOutputNodes { truncated = true; break }
            let lbl: String? = Self.noLabelRoles.contains(role) ? nil : item.label.map { Self.truncateUTF8($0) }.flatMap { $0.isEmpty ? nil : $0 }
            cands.append((item.key, role, rect, item.enabled, item.focused, lbl))
        }
        let isCleanEmpty = !truncated && cands.isEmpty
        return lock.withLock {
            guard generation == gen else { return (nil, false) }
            let same = baseline.map { $0.winID == window.windowID && $0.pid == window.pid && $0.geomGen == geomGen && $0.zoom == zoomRect } ?? false
            if !same { baseline = nil; nextID = 1 }
            func store(_ e: [LiveControlAXElementKey: LiveControlAXNode], next: Int) {
                nextID = next; baseline = Baseline(winID: window.windowID, pid: window.pid, geomGen: geomGen, zoom: zoomRect, seq: frameSeq, entries: e)
            }
            if mode == .delta, same, let axBaseSeq, let prev = baseline, axBaseSeq == prev.seq {
                var cur: [KeyedNode] = [], keys = Set<LiveControlAXElementKey>(), delta: [KeyedNode] = [], nid = nextID
                for c in cands {
                    let id = prev.entries[c.key]?.id ?? { defer { nid += 1 }; return nid }()
                    let node = LiveControlAXNode(id: id, role: c.role, rectPt: c.rect, enabled: c.en, focused: c.foc, label: c.lbl)
                    cur.append((c.key, node)); keys.insert(c.key); if prev.entries[c.key] != node { delta.append((c.key, node)) }
                }
                let removed = prev.entries.compactMap { keys.contains($0.key) ? nil : $0.value.id }.sorted()
                if delta.isEmpty && removed.isEmpty { store(prev.entries, next: nextID); return (.init(mode: .unchanged, baseSeq: axBaseSeq, upsert: [], remove: [], truncated: truncated), isCleanEmpty) }
                let fullFit = Self.fitPayload(mode: .full, baseSeq: nil, items: cur, remove: [], truncated: truncated)
                let deltaFit = Self.fitPayload(mode: .delta, baseSeq: axBaseSeq, items: delta, remove: removed, truncated: truncated)
                if deltaFit.kept.count == delta.count && deltaFit.bytes < fullFit.bytes {
                    var next = prev.entries.filter { keys.contains($0.key) }; for (k, n) in deltaFit.kept { next[k] = n; nid = max(nid, n.id + 1) }
                    store(next, next: nid); return (deltaFit.payload, isCleanEmpty)
                }
                store(Dictionary(uniqueKeysWithValues: fullFit.kept), next: max(nid, (fullFit.kept.map(\.1.id).max() ?? 0) + 1)); return (fullFit.payload, isCleanEmpty)
            }
            nextID = 1
            let fresh: [KeyedNode] = cands.map { defer { nextID += 1 }; return ($0.key, LiveControlAXNode(id: nextID, role: $0.role, rectPt: $0.rect, enabled: $0.en, focused: $0.foc, label: $0.lbl)) }
            let fit = Self.fitPayload(mode: .full, baseSeq: nil, items: fresh, remove: [], truncated: truncated)
            store(Dictionary(uniqueKeysWithValues: fit.kept), next: (fit.kept.map(\.1.id).max() ?? 0) + 1); return (fit.payload, isCleanEmpty)
        }
    }
    private static func fitPayload(mode: LiveControlAXPayloadMode, baseSeq: UInt64?, items: [KeyedNode], remove: [Int], truncated: Bool)
        -> (payload: LiveControlAXPayload, kept: [KeyedNode], bytes: Int) {
        var kept = items, p = LiveControlAXPayload(mode: mode, baseSeq: baseSeq, upsert: kept.map(\.1), remove: remove, truncated: truncated), sz = p.encodedUTF8Size()
        while sz > maxJSONBytes && !kept.isEmpty {
            kept.removeLast(); p = LiveControlAXPayload(mode: mode, baseSeq: baseSeq, upsert: kept.map(\.1), remove: remove, truncated: true); sz = p.encodedUTF8Size()
        }
        return (p, kept, sz)
    }
}
public final class LiveControlMacAXProvider: LiveControlAXProvider, @unchecked Sendable {
    internal enum Abort: Error { case timedOut, cancelled }
    private static let decorationRoles: Set<String> = ["AXGrowArea", "AXScrollBar", "AXImage", "AXStaticText"]
    private static let waitDecorationRoles: Set<String> = ["AXGrowArea", "AXScrollBar", "AXImage"]
    private static let activationQueue = DispatchQueue(label: "CommaComputerUse.LiveControlAXActivate", qos: .utility)
    private let lock = NSLock(); private var activatedPIDs = Set<pid_t>(); public init() {}
    internal static func walkBoundedBFS<Node>(
        root: Node, maxDepth: Int = LiveControlAXDiff.maxDepth, maxVisited: Int = LiveControlAXDiff.maxVisited,
        maxChildren: Int = LiveControlAXDiff.maxChildrenPerParent, maxOutput: Int = LiveControlAXDiff.maxOutputNodes,
        inspect: (Node) throws -> (element: LiveControlAXRawElement?, skipSubtree: Bool), children: (Node) throws -> [Node]
    ) -> LiveControlAXScanResult {
        walkBoundedBFS(roots: [root], keyOf: { _ in nil as Int? }, maxDepth: maxDepth, maxVisited: maxVisited,
                       maxChildren: maxChildren, maxOutput: maxOutput, inspect: inspect, children: children)
    }
    internal static func walkBoundedBFS<Node, Key: Hashable>(
        roots: [Node], keyOf: (Node) -> Key?, maxDepth: Int = LiveControlAXDiff.maxDepth, maxVisited: Int = LiveControlAXDiff.maxVisited,
        maxChildren: Int = LiveControlAXDiff.maxChildrenPerParent, maxOutput: Int = LiveControlAXDiff.maxOutputNodes,
        inspect: (Node) throws -> (element: LiveControlAXRawElement?, skipSubtree: Bool), children: (Node) throws -> [Node]
    ) -> LiveControlAXScanResult {
        var seen = Set<Key>(), q: [(Node, Int)] = [], idx = 0, out: [LiveControlAXRawElement] = [], trunc = false
        func enqueue(_ node: Node, _ depth: Int) {
            let key = keyOf(node)
            if let key, seen.contains(key) { return }
            guard q.count < maxVisited else { trunc = true; return }
            if let key { seen.insert(key) }
            q.append((node, depth))
        }
        for root in roots { enqueue(root, 0) }
        do {
            while idx < q.count {
                let (node, depth) = q[idx]; idx += 1; let info = try inspect(node); if info.skipSubtree { continue }
                if let el = info.element { if out.count >= maxOutput { trunc = true; break }; out.append(el) }
                guard depth < maxDepth else { trunc = true; continue }
                let kids = try children(node); if kids.count > maxChildren { trunc = true }
                for k in kids.prefix(maxChildren) { enqueue(k, depth + 1) }
            }
            return .elements(out, truncated: trunc)
        } catch Abort.timedOut {
            return out.isEmpty ? .timedOut : .elements(out, truncated: true)
        } catch { return .unavailable }
    }
    // The AX queue reads this immutable list for every node. Fetch children separately with a limit.
    nonisolated(unsafe) private static let nodeAttributes: CFArray = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXFocusedAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
    ] as CFArray
    nonisolated(unsafe) private static let waitNodeAttributes: CFArray = [
        kAXRoleAttribute, kAXSubroleAttribute, kAXPositionAttribute, kAXSizeAttribute,
        kAXEnabledAttribute, kAXFocusedAttribute, kAXTitleAttribute, kAXDescriptionAttribute,
        kAXValueAttribute,
    ] as CFArray

    static func inspectWaitLabel(_ el: AXUIElement, attributes: [AnyObject], cropRect: CGRect) -> (element: LiveControlAXRawElement?, skipSubtree: Bool) {
        guard attributes.count == CFArrayGetCount(waitNodeAttributes) else { return (nil, false) }
        func value(_ index: Int) -> AnyObject? {
            let v = attributes[index]
            return ComputerUseCore.isAXErrorPlaceholder(v) ? nil : v
        }
        let role = value(0) as? String, subrole = value(1) as? String
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return (nil, true) }
        guard let role else { return (nil, false) }
        if LiveControlAXDiff.waitExcludedRawRoles.contains(role) { return (nil, false) }
        if role == "AXStaticText" {
            guard let p = value(2), let s = value(3), CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
                  let origin = cuCGPoint(from: p as! AXValue), let size = cuCGSize(from: s as! AXValue),
                  size.width > 0, size.height > 0 else { return (nil, false) }
            let rect = CGRect(origin: origin, size: size)
            if !cropRect.isEmpty && rect.intersection(cropRect).isEmpty { return (nil, false) }
            let enabled = (value(4) as? NSNumber)?.boolValue ?? true
            let focused = (value(5) as? NSNumber)?.boolValue ?? false
            let val = (value(8) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let title = (value(6) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let desc = (value(7) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let label = (val?.isEmpty == false ? val : nil) ?? (title?.isEmpty == false ? title : nil) ?? (desc?.isEmpty == false ? desc : nil)
            return (.init(key: .element(el), role: "AXStaticText", subrole: subrole, frame: rect, enabled: enabled, focused: focused, label: label), false)
        }
        let inspected = inspect(el, attributes: Array(attributes.prefix(8)), cropRect: cropRect)
        if inspected.element == nil { return (nil, waitDecorationRoles.contains(role)) }
        return inspected
    }

    static func inspect(_ el: AXUIElement, attributes: [AnyObject], cropRect: CGRect) -> (element: LiveControlAXRawElement?, skipSubtree: Bool) {
        guard attributes.count == CFArrayGetCount(nodeAttributes) else { return (nil, false) }
        func value(_ index: Int) -> AnyObject? {
            let v = attributes[index]
            return ComputerUseCore.isAXErrorPlaceholder(v) ? nil : v
        }
        let role = value(0) as? String, subrole = value(1) as? String
        if role == "AXSecureTextField" || subrole == "AXSecureTextField" { return (nil, true) }
        guard let role else { return (nil, false) }
        guard let norm = LiveControlAXDiff.normalizeRole(role, subrole: subrole) else { return (nil, decorationRoles.contains(role)) }
        guard let p = value(2), let s = value(3), CFGetTypeID(p) == AXValueGetTypeID(), CFGetTypeID(s) == AXValueGetTypeID(),
              let origin = cuCGPoint(from: p as! AXValue), let size = cuCGSize(from: s as! AXValue),
              size.width > 0, size.height > 0 else { return (nil, false) }
        let rect = CGRect(origin: origin, size: size)
        if !cropRect.isEmpty && rect.intersection(cropRect).isEmpty { return (nil, false) }
        let enabled = (value(4) as? NSNumber)?.boolValue ?? true
        let focused = (value(5) as? NSNumber)?.boolValue ?? false
        var label: String?
        if norm != "text_field" && norm != "search_field" {
            let title = (value(6) as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            label = title?.isEmpty == false ? title : value(7) as? String
        }
        return (.init(key: .element(el), role: norm, subrole: subrole, frame: rect, enabled: enabled, focused: focused, label: label), false)
    }

    nonisolated(unsafe) private static let webAreaStepAttributes = [kAXRoleAttribute, kAXParentAttribute, kAXWindowAttribute] as CFArray

    static func scanRoots<Node>(
        rootWin: Node, deadlineMs: Int64, clock: LiveControlClock,
        hitTest: (Int64) throws -> Node?, step: (Node, Int64) throws -> (isWebArea: Bool, parent: Node?)
    ) -> [Node] {
        func webAreaAtCenter() throws -> Node? {
            let probeDeadline = min(deadlineMs, clock.nowMs() + 8)
            var hit = try hitTest(probeDeadline)
            for _ in 0..<8 {
                guard let node = hit, clock.nowMs() < probeDeadline else { break }
                let result = try step(node, probeDeadline)
                if result.isWebArea { return clock.nowMs() < probeDeadline ? node : nil }
                hit = result.parent
            }
            return nil
        }
        return (try? webAreaAtCenter()).map { [$0, rootWin] } ?? [rootWin]
    }

    public func scanWindow(_ window: LiveControlWindowInfo, cropRect: CGRect, deadlineMs: Int64, clock: LiveControlClock, isCancelled: @escaping @Sendable () -> Bool) -> LiveControlAXScanResult {
        performScan(window, cropRect: cropRect, deadlineMs: deadlineMs, clock: clock, isCancelled: isCancelled, includeStaticText: false)
    }

    public func scanWaitLabels(_ window: LiveControlWindowInfo, cropRect: CGRect, deadlineMs: Int64, clock: LiveControlClock, isCancelled: @escaping @Sendable () -> Bool) -> LiveControlAXScanResult {
        performScan(window, cropRect: cropRect, deadlineMs: deadlineMs, clock: clock, isCancelled: isCancelled, includeStaticText: true)
    }

    private func performScan(_ window: LiveControlWindowInfo, cropRect: CGRect, deadlineMs: Int64, clock: LiveControlClock, isCancelled: @escaping @Sendable () -> Bool, includeStaticText: Bool) -> LiveControlAXScanResult {
        let appEl = AXUIElementCreateApplication(window.pid); triggerChromiumActivationAsync(pid: window.pid)
        func checkBudget(until deadline: Int64 = deadlineMs) throws -> (Int64, Float) {
            if isCancelled() { throw Abort.cancelled }
            let start = clock.nowMs(), remaining = deadline - start
            guard remaining > 0 else { throw Abort.timedOut }
            return (start, Float(min(12, remaining)) / 1000)
        }
        func runTimed<T>(_ el: AXUIElement, until deadline: Int64 = deadlineMs, _ call: () -> (AXError, T?)) throws -> T? {
            let (start, seconds) = try checkBudget(until: deadline)
            guard AXUIElementSetMessagingTimeout(el, seconds) == .success else { return nil }
            let (error, value) = call()
            if error == .cannotComplete && (clock.nowMs() >= deadline || clock.nowMs() - start >= 11) { throw Abort.timedOut }
            return error == .success ? value : nil
        }
        func attr(_ el: AXUIElement, _ k: CFString) throws -> CFTypeRef? { try runTimed(el) { var r: CFTypeRef?; return (AXUIElementCopyAttributeValue(el, k, &r), r) } }
        func attrValues(_ el: AXUIElement, _ k: CFString, maxCount: Int) throws -> [AXUIElement] {
            (try runTimed(el) { var r: CFArray?; return (AXUIElementCopyAttributeValues(el, k, 0, CFIndex(maxCount), &r), r as? [AXUIElement]) }) ?? []
        }
        do {
            let target = CGWindowID(window.windowID), fw = try attr(appEl, kAXFocusedWindowAttribute as CFString).map { $0 as! AXUIElement }; var rootWin: AXUIElement?
            if let fw { _ = try checkBudget(); if RemoteWindowInput.windowID(of: fw) == target { rootWin = fw } }
            if rootWin == nil {
                for w in try attrValues(appEl, kAXWindowsAttribute as CFString, maxCount: 12) { _ = try checkBudget(); if RemoteWindowInput.windowID(of: w) == target { rootWin = w; break } }
            }
            guard let rootWin else { return .unavailable }
            let roots = Self.scanRoots(rootWin: rootWin, deadlineMs: deadlineMs, clock: clock, hitTest: { deadline in
                let intersection = cropRect.intersection(window.bounds), probe = intersection.isEmpty ? window.bounds : intersection
                return try runTimed(appEl, until: deadline) {
                    var el: AXUIElement?
                    return (AXUIElementCopyElementAtPosition(appEl, Float(probe.midX), Float(probe.midY), &el), el)
                }
            }, step: { el, deadline in
                var pid: pid_t = 0
                guard !CFEqual(el, rootWin), AXUIElementGetPid(el, &pid) == .success, pid == window.pid else { return (false, nil) }
                let values: [AnyObject]? = try runTimed(el, until: deadline) {
                    var raw: CFArray?
                    let error = AXUIElementCopyMultipleAttributeValues(el, Self.webAreaStepAttributes, [], &raw)
                    return (error, raw as? [AnyObject])
                }
                guard let values, values.count == 3 else { return (false, nil) }
                if values[0] as? String == "AXWebArea" { return (CFEqual(values[2], rootWin), nil) }
                guard CFGetTypeID(values[1]) == AXUIElementGetTypeID() else { return (false, nil) }
                return (false, (values[1] as! AXUIElement))
            })
            let attrs = includeStaticText ? Self.waitNodeAttributes : Self.nodeAttributes
            return Self.walkBoundedBFS(roots: roots, keyOf: LiveControlAXElementKey.element, inspect: { el in
                let values: [AnyObject]? = try runTimed(el) {
                    var rawValues: CFArray?
                    let error = AXUIElementCopyMultipleAttributeValues(el, attrs, [], &rawValues)
                    return (error, rawValues as? [AnyObject])
                }
                guard let values else { return (nil, false) }
                return includeStaticText
                    ? Self.inspectWaitLabel(el, attributes: values, cropRect: cropRect)
                    : Self.inspect(el, attributes: values, cropRect: cropRect)
            }, children: { el in try attrValues(el, kAXChildrenAttribute as CFString, maxCount: LiveControlAXDiff.maxChildrenPerParent + 1) })
        } catch Abort.timedOut { return .timedOut } catch { return .unavailable }
    }
    public func prewarmActivation(pid: pid_t) { triggerChromiumActivationAsync(pid: pid) }
    private func triggerChromiumActivationAsync(pid: pid_t) {
        guard lock.withLock({ !activatedPIDs.contains(pid) && { if activatedPIDs.count >= 64 { activatedPIDs.removeAll() }; return activatedPIDs.insert(pid).inserted }() }) else { return }
        Self.activationQueue.async {
            let f = AXUIElementCreateApplication(pid); AXUIElementSetMessagingTimeout(f, 0.05); _ = AXUIElementSetAttributeValue(f, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        }
    }
}
