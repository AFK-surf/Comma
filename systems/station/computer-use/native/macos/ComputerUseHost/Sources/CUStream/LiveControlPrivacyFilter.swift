import AppKit
import ApplicationServices
import Carbon.HIToolbox
import CoreImage
import CoreMedia
import CoreVideo
import CUBackground
import CUShared
import Foundation
@preconcurrency import ScreenCaptureKit
public enum LiveControlPrivacyFilter {
    public static func shouldExclude(bundleID: String?, appName: String? = nil) -> Bool {
        LiveControlPrivacyPolicy.shouldExclude(bundleID: bundleID, appName: appName)
    }
    public static func makeContentFilter(display: SCDisplay, windows: [SCWindow]) -> SCContentFilter {
        SCContentFilter(display: display, excludingWindows: windows.filter { shouldExclude(bundleID: $0.owningApplication?.bundleIdentifier, appName: $0.owningApplication?.applicationName) })
    }
    public static func makeContentFilter(display: SCDisplay, applications: [SCRunningApplication]) -> SCContentFilter {
        makeContentFilter(display: display, applications: applications, excludedPIDs: []).filter
    }
    static func makeContentFilter(display: SCDisplay, applications: [SCRunningApplication], excludedPIDs: Set<pid_t>) -> (filter: SCContentFilter, excludedPIDs: Set<pid_t>) {
        let excluded = applications.filter { excludedPIDs.contains($0.processID) || shouldExclude(bundleID: $0.bundleIdentifier, appName: $0.applicationName) }
        return (SCContentFilter(display: display, excludingApplications: excluded, exceptingWindows: []), Set(excluded.map(\.processID)))
    }
    public static func isSecureInputActive(
        isSecureEventInputEnabled: () -> Bool = { IsSecureEventInputEnabled() },
        focusedElementRoles: () -> (role: String?, subrole: String?) = defaultFocusedElementRoles
    ) -> Bool {
        if isSecureEventInputEnabled() { return true }
        let (r, s) = focusedElementRoles(); return r == "AXSecureTextField" || s == "AXSecureTextField"
    }
    public static func defaultFocusedElementRoles() -> (role: String?, subrole: String?) {
        let sys = AXUIElementCreateSystemWide(); AXUIElementSetMessagingTimeout(sys, 0.03); var focusedRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(sys, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success, let f = focusedRef else { return (nil, nil) }
        let el = f as! AXUIElement; AXUIElementSetMessagingTimeout(el, 0.03); var r: CFTypeRef?, s: CFTypeRef?
        _ = AXUIElementCopyAttributeValue(el, kAXRoleAttribute as CFString, &r); _ = AXUIElementCopyAttributeValue(el, kAXSubroleAttribute as CFString, &s)
        return (r as? String, s as? String)
    }
    static func onScreenExcludedPIDs(_ pids: Set<pid_t> = excludedPIDs()) throws -> Set<pid_t> {
        guard let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[CFString: Any]] else { throw LiveControlRejectedError("capture_failed") }
        return onScreenExcludedPIDs(pids, rows: rows)
    }
    static func onScreenExcludedPIDs(_ pids: Set<pid_t>, rows: [[CFString: Any]]) -> Set<pid_t> {
        let daemon = getpid()
        return Set(rows.compactMap { row in
            guard let pid = (row[kCGWindowOwnerPID] as? NSNumber)?.int32Value else { return nil }
            if pid == daemon, let sharing = row[kCGWindowSharingState] as? NSNumber,
               CFGetTypeID(sharing) != CFBooleanGetTypeID(), sharing.int64Value == Int64(CGWindowSharingType.none.rawValue) { return nil }
            return pids.contains(pid) || shouldExclude(bundleID: nil, appName: row[kCGWindowOwnerName] as? String) ? pid : nil
        })
    }
    static func requireCoverage(of visible: Set<pid_t>, by excluded: Set<pid_t>) throws {
        guard visible.isSubset(of: excluded) else { throw LiveControlRejectedError("capture_failed") }
    }
    static func excludedPIDs() -> Set<pid_t> {
        Set(NSWorkspace.shared.runningApplications.compactMap {
            shouldExclude(bundleID: $0.bundleIdentifier, appName: $0.localizedName) ? $0.processIdentifier : nil
        }).union([getpid()])
    }
}
public final class LiveControlSCKFrameSource: NSObject, LiveControlFrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    internal struct FrameSnapshot: @unchecked Sendable { let buffer: CVPixelBuffer; let tsMs: Int64; let seq: UInt64; let cfgGen: UInt64; let complete: Bool }
    private struct ObservedBuffer: @unchecked Sendable { let buffer: CVPixelBuffer; let rect: CGRect; let seq: UInt64; let cfgGen: UInt64 }
    internal enum WaitOutcome: @unchecked Sendable { case complete(FrameSnapshot); case idleAt(Int64) }
    private static let sharedCIContext = CIContext(options: [.useSoftwareRenderer: false])
    private let queue = DispatchQueue(label: "CommaComputerUse.LiveControlCapture", qos: .userInteractive)
    private let lock = NSLock()
    private let captureStill: @Sendable (SCContentFilter?, SCStreamConfiguration?) async throws -> (CVPixelBuffer, Int64)
    internal var onWaiterRegistered: (() -> Void)?
    internal var nowMs: @Sendable () -> Int64 = { HostClock.now() / 1000 }
    private var warming: Task<Void, Never>?, captureStarted = false, stream: SCStream?, streamID: ObjectIdentifier?
    private var activeFilter: SCContentFilter?; private(set) var activeCfg: SCStreamConfiguration?
    private(set) var currentGeometry: CaptureGeometry?
    private var currentExcludedPIDs: Set<pid_t> = [], lastCheckedExcludedPIDs: Set<pid_t> = []
    private(set) var filterValidFromMs: Int64 = 0
    private var configGen: UInt64 = 0; private var nextSeq: UInt64 = 0; private var latest: FrameSnapshot?; private var observed: ObservedBuffer?; private var stopped = false
    private var waiter: (minSeq: UInt64?, minTsMs: Int64?, cfgGen: UInt64, minIdleTsMs: Int64?, idleTsMs: Int64?, sem: DispatchSemaphore)?
    public init(captureStill: @escaping @Sendable (SCContentFilter?, SCStreamConfiguration?) async throws -> (CVPixelBuffer, Int64) = {
        guard let f = $0, let c = $1 else { throw LiveControlRejectedError("capture_failed") }
        let sb = try await SCScreenshotManager.captureSampleBuffer(contentFilter: f, configuration: c)
        guard let buf = sb.imageBuffer, let ts = LiveControlSCKFrameSource.sampleTsMs(sb) else { throw LiveControlRejectedError("capture_failed") }
        return (buf, ts)
    }) { self.captureStill = captureStill; super.init() }
    public var latestFrameSeq: UInt64 { lock.withLock { latest?.seq ?? 0 } }
    public var captureClockMs: Int64? { nowMs() }
    public func warmUp(cropRect: CGRect, maxWidth: Int) async {
        let task = lock.withLock { () -> Task<Void, Never>? in
            guard !stopped, !captureStarted else { return nil }
            if let warming { return warming }
            let task = Task { _ = try? await self.ensureStream(cropRect: cropRect, maxWidth: maxWidth) }
            warming = task
            return task
        }
        await task?.value
    }
    static func streamWaitBudget(_ budgetMs: Int, idleGraceMs: Int) -> Int {
        if budgetMs < 60 { return budgetMs }
        let remaining = max(0, budgetMs - 110)
        if idleGraceMs <= 0 { return min(25, max(15, remaining)) }
        return max(min(55, max(20, remaining)), min(remaining, idleGraceMs))
    }
    public func captureFrame(cropRect: CGRect, maxWidth: Int, quality: Double, minFrameSeq: UInt64?, minCaptureTsMs: Int64?, timeoutMs: Int, idleGraceMs: Int = 0) async throws -> LiveControlFrame {
        // Let the first request reuse startup, then recheck its geometry and privacy.
        let startup = lock.withLock { captureStarted = true; return warming }
        await startup?.value
        if startup != nil { lock.withLock { warming = nil } }
        let (geometry, expectedGen) = try await ensureStream(cropRect: cropRect, maxWidth: maxWidth)
        let minTs = max(minCaptureTsMs ?? 0, lock.withLock { filterValidFromMs })
        let budgetMs = max(10, timeoutMs), allowStill = timeoutMs >= 60, totalDeadlineMs = nowMs() + Int64(budgetMs)
        let grace = min(300, max(0, idleGraceMs))
        let minIdleTs = grace > 0 ? max(minTs, nowMs() + Int64(grace)) : nil
        let streamWaitMs = Self.streamWaitBudget(budgetMs, idleGraceMs: grace)
        let outcome = try waitForFrame(minSeq: minFrameSeq, minTsMs: minTs, minIdleTsMs: minIdleTs, expectedGen: expectedGen,
                                       deadline: .now() + .milliseconds(streamWaitMs), allowStillOnTimeout: allowStill)
        let (frame, snap) = try await encodeOutcomeWithSnapshot(
            outcome, geometry: geometry, quality: quality, expectedGen: expectedGen,
            minSeq: minFrameSeq, minTsMs: minTs, deadlineMs: totalDeadlineMs, requireComplete: grace > 0
        )
        let visible = try LiveControlPrivacyFilter.onScreenExcludedPIDs()
        try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            try LiveControlPrivacyFilter.requireCoverage(of: visible, by: currentExcludedPIDs)
            guard currentGeometry == geometry, configGen == expectedGen, frame.captureTsMs >= filterValidFromMs else { throw LiveControlRejectedError("capture_failed") }
            observed = ObservedBuffer(buffer: snap.buffer, rect: geometry.effectiveRect, seq: snap.seq, cfgGen: expectedGen)
        }
        return frame
    }
    internal func encodeOutcome(
        _ outcome: WaitOutcome, geometry: CaptureGeometry, quality: Double, expectedGen: UInt64 = 0,
        minSeq: UInt64? = nil, minTsMs: Int64? = nil, deadlineMs: Int64? = nil, requireComplete: Bool = false
    ) async throws -> LiveControlFrame {
        try await encodeOutcomeWithSnapshot(
            outcome, geometry: geometry, quality: quality, expectedGen: expectedGen,
            minSeq: minSeq, minTsMs: minTsMs, deadlineMs: deadlineMs, requireComplete: requireComplete
        ).frame
    }
    private func encodeOutcomeWithSnapshot(
        _ outcome: WaitOutcome, geometry: CaptureGeometry, quality: Double, expectedGen: UInt64 = 0,
        minSeq: UInt64? = nil, minTsMs: Int64? = nil, deadlineMs: Int64? = nil, requireComplete: Bool = false
    ) async throws -> (frame: LiveControlFrame, snapshot: FrameSnapshot) {
        let qKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let s: FrameSnapshot
        switch outcome {
        case let .complete(c): s = c
        case .idleAt:
            let (f, c): (SCContentFilter?, SCStreamConfiguration?) = try lock.withLock {
                guard !stopped else { throw LiveControlRejectedError("user_takeover") }
                guard configGen == expectedGen else { throw LiveControlRejectedError("capture_failed") }
                return (activeFilter, activeCfg)
            }
            if let deadlineMs, nowMs() >= deadlineMs { throw LiveControlRejectedError("capture_failed") }
            let stillBuf: CVPixelBuffer, stillTs: Int64
            do { (stillBuf, stillTs) = try await captureStill(f, c) }
            catch { throw LiveControlRejectedError(lock.withLock { stopped } ? "user_takeover" : "capture_failed") }
            s = try lock.withLock {
                guard !stopped else { throw LiveControlRejectedError("user_takeover") }
                if let deadlineMs, nowMs() > deadlineMs { throw LiveControlRejectedError("capture_failed") }
                guard configGen == expectedGen else { throw LiveControlRejectedError("capture_failed") }
                let needSeq = latest.map { $0.seq < (minSeq ?? 0) && stillTs >= (minTsMs ?? 0) } ?? false
                if latest == nil || latest!.cfgGen != expectedGen || stillTs > latest!.tsMs
                    || (stillTs == latest!.tsMs && ((requireComplete && !latest!.complete) || needSeq)) {
                    nextSeq &+= 1; latest = FrameSnapshot(buffer: stillBuf, tsMs: stillTs, seq: nextSeq, cfgGen: expectedGen, complete: true)
                }
                guard let snap = readySnapshot(minSeq: minSeq, minTsMs: minTsMs, expectedGen: expectedGen, requireComplete: requireComplete) else { throw LiveControlRejectedError("capture_failed") }
                return snap
            }
        }
        let ci = CIImage(cvPixelBuffer: s.buffer), w = CVPixelBufferGetWidth(s.buffer), h = CVPixelBufferGetHeight(s.buffer)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = Self.sharedCIContext.jpegRepresentation(of: ci, colorSpace: srgb, options: [qKey: quality]) else { throw LiveControlRejectedError("capture_failed") }
        let frame = LiveControlFrame(jpegData: jpeg, imageWidth: w, imageHeight: h, captureTsMs: s.tsMs, frameSeq: s.seq,
                                     displayID: geometry.displayID, cropOriginPt: geometry.effectiveRect.origin, cropSizePt: geometry.effectiveRect.size)
        return (frame, s)
    }
    static func sampleGrayscalePatch(in buffer: CVPixelBuffer, around screenPt: CGPoint, geometry: CaptureGeometry, size: Int = 16) -> [UInt8]? {
        sampleGrayscalePatch(in: buffer, around: screenPt, rect: geometry.effectiveRect, size: size)
    }
    static func sampleGrayscalePatch(in buffer: CVPixelBuffer, around screenPt: CGPoint, rect: CGRect, size: Int = 16) -> [UInt8]? {
        guard size > 0, rect.width > 0, rect.height > 0, screenPt.x.isFinite, screenPt.y.isFinite, rect.contains(screenPt),
              CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return nil }
        let w = CVPixelBufferGetWidth(buffer), h = CVPixelBufferGetHeight(buffer)
        guard w > 0, h > 0, CVPixelBufferLockBaseAddress(buffer, .readOnly) == kCVReturnSuccess else { return nil }
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let base = CVPixelBufferGetBaseAddress(buffer) else { return nil }
        let bpr = CVPixelBufferGetBytesPerRow(buffer)
        guard bpr >= w * 4 else { return nil }
        let ptr = base.assumingMemoryBound(to: UInt8.self)
        let cx = min(w - 1, max(0, Int(((screenPt.x - rect.minX) / rect.width * CGFloat(w)).rounded())))
        let cy = min(h - 1, max(0, Int(((screenPt.y - rect.minY) / rect.height * CGFloat(h)).rounded())))
        let half = size / 2
        var patch = [UInt8](repeating: 0, count: size * size)
        var idx = 0
        for row in 0 ..< size {
            let py = min(h - 1, max(0, cy - half + row)), rowOff = py * bpr
            for col in 0 ..< size {
                let px = min(w - 1, max(0, cx - half + col)), off = rowOff + px * 4
                let b = Int(ptr[off]), g = Int(ptr[off + 1]), r = Int(ptr[off + 2])
                patch[idx] = UInt8((77 * r + 150 * g + 29 * b) >> 8)
                idx += 1
            }
        }
        return patch
    }
    public func sampleObservedPatch(around screenPt: CGPoint, size: Int) -> [UInt8]? {
        guard let snap = lock.withLock({ stopped ? nil : observed }) else { return nil }
        return Self.sampleGrayscalePatch(in: snap.buffer, around: screenPt, rect: snap.rect, size: size)
    }
    public func compareObservedAndLatestPatch(observedPt: CGPoint, currentPt: CGPoint) -> Double? {
        let state: (ObservedBuffer, FrameSnapshot, CaptureGeometry)? = lock.withLock {
            guard !stopped, let obs = observed, let cur = latest, let geom = currentGeometry, cur.cfgGen == obs.cfgGen else { return nil }
            return (obs, cur, geom)
        }
        guard let (obs, cur, geom) = state else { return nil }
        if cur.seq == obs.seq { return observedPt == currentPt ? 0.0 : nil }
        guard let p1 = Self.sampleGrayscalePatch(in: obs.buffer, around: observedPt, rect: obs.rect),
              let p2 = Self.sampleGrayscalePatch(in: cur.buffer, around: currentPt, rect: geom.effectiveRect) else { return nil }
        return LiveControlExecutor.patchMAD(p1, p2)
    }
    public func invalidateObservedPatch() { lock.withLock { observed = nil } }
    internal func seedObservedForTesting(buffer: CVPixelBuffer, geometry: CaptureGeometry, seq: UInt64, cfgGen: UInt64 = 0) {
        lock.withLock {
            currentGeometry = geometry; configGen = cfgGen
            observed = ObservedBuffer(buffer: buffer, rect: geometry.effectiveRect, seq: seq, cfgGen: cfgGen)
        }
    }
    private static func frameInfo(_ sb: CMSampleBuffer) -> [SCStreamFrameInfo: Any]? {
        (CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]])?.first
    }
    private static func displayTimeTicks(_ info: [SCStreamFrameInfo: Any]?) -> UInt64? {
        guard let n = info?[.displayTime] as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(), n.int64Value > 0 else { return nil }
        return n.uint64Value
    }
    public static func sampleTsMs(_ sb: CMSampleBuffer) -> Int64? {
        sampleTsMs(sb, displayTime: displayTimeTicks(frameInfo(sb)), nowMs: HostClock.now() / 1000)
    }
    static func sampleTsMs(_ sb: CMSampleBuffer, displayTime: UInt64?, nowMs: Int64, slept: Int64 = HostClock.slept()) -> Int64? {
        if let ticks = displayTime, ticks > 0 {
            let (scaled, overflow) = ticks.multipliedReportingOverflow(by: UInt64(HostClock.timebase.numer))
            if !overflow {
                let ts = HostClock.stamp(uptime: Int64(scaled / UInt64(HostClock.timebase.denom) / 1000), slept: slept) / 1000
                if ts <= nowMs + 32 { return min(ts, nowMs) }
            }
        }
        let pts = sb.presentationTimeStamp, secs = CMTimeGetSeconds(pts)
        return (pts.isValid && secs.isFinite && secs > 0) ? min(nowMs, HostClock.stamp(uptime: Int64(secs * 1_000_000), slept: slept) / 1000) : nil
    }
    public func stopCapture() { invalidate(nil) }
    public func stream(_ sender: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid else { return }
        let info = Self.frameInfo(sampleBuffer)
        guard let tsMs = Self.sampleTsMs(sampleBuffer, displayTime: Self.displayTimeTicks(info), nowMs: nowMs()) else { return }
        let status = (info?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        recordSample(status: status, buffer: sampleBuffer.imageBuffer, tsMs: tsMs, senderID: ObjectIdentifier(sender))
    }
    internal func recordSample(status: SCFrameStatus?, buffer: CVPixelBuffer?, tsMs: Int64, senderID: ObjectIdentifier? = nil) {
        let toWake: DispatchSemaphore? = lock.withLock {
            guard !stopped else { return nil }
            if let senderID, senderID != streamID { return nil }
            if status == nil || status == .complete {
                guard let buffer else { return nil }
                nextSeq &+= 1
                latest = FrameSnapshot(buffer: buffer, tsMs: tsMs, seq: nextSeq, cfgGen: configGen, complete: status == .complete)
                if let w = waiter, readySnapshot(minSeq: w.minSeq, minTsMs: w.minTsMs, expectedGen: w.cfgGen, requireComplete: w.minIdleTsMs != nil) != nil {
                    waiter = nil; return w.sem
                }
            } else if status == .idle, var w = waiter, configGen == w.cfgGen, tsMs >= (w.minIdleTsMs ?? w.minTsMs ?? .min) {
                w.idleTsMs = tsMs; waiter = w; return w.sem
            }
            return nil
        }
        toWake?.signal()
    }
    struct CaptureGeometry: Equatable {
        let displayID: CGDirectDisplayID, displayFrame: CGRect, effectiveRect: CGRect, maxWidth: Int, displayBackingScale: CGFloat
        var sourceRect: CGRect { effectiveRect.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY) }
        private var scale: CGFloat { min(displayBackingScale, CGFloat(maxWidth) / max(1, effectiveRect.width)) }
        var pixelWidth: Int { max(2, Int((effectiveRect.width * scale).rounded()) & ~1) }
        var pixelHeight: Int { max(2, Int((effectiveRect.height * scale).rounded()) & ~1) }

        init(displayID: CGDirectDisplayID, displayFrame: CGRect, cropRect: CGRect, maxWidth: Int, displayBackingScale: CGFloat = 2) {
            self.displayBackingScale = displayBackingScale
            (self.displayID, self.displayFrame, self.maxWidth) = (displayID, displayFrame, maxWidth)
            let clipped = cropRect.intersection(displayFrame)
            effectiveRect = !cropRect.isEmpty && !clipped.isNull && clipped.width >= 2 && clipped.height >= 2 ? clipped : displayFrame
        }
    }
    enum StreamAction: Equatable { case reuse, updateFilter, updateConfig, rebuild }
    static func planStreamTransition(current: CaptureGeometry?, next: CaptureGeometry, currentPIDs: Set<pid_t>, checkedPIDs: Set<pid_t>,
                                     excludedPIDs: Set<pid_t>, onScreenExcludedPIDs: Set<pid_t>) -> StreamAction {
        guard let current, current.displayID == next.displayID, current.displayFrame == next.displayFrame else { return .rebuild }
        let privacyOK = checkedPIDs == excludedPIDs && onScreenExcludedPIDs.isSubset(of: currentPIDs)
        if current == next { return privacyOK ? .reuse : .updateFilter }
        return privacyOK ? .updateConfig : .rebuild
    }
    public func stream(_ sender: SCStream, didStopWithError error: Error) { invalidate(sender) }
    private func invalidate(_ sender: SCStream?) {
        let active = lock.withLock { () -> SCStream? in
            if let sender, stream !== sender { return nil }
            if sender == nil { stopped = true; warming?.cancel(); warming = nil }
            let old = stream
            stream = nil; streamID = nil; latest = nil; observed = nil; activeFilter = nil; activeCfg = nil; currentGeometry = nil
            configGen &+= 1
            waiter?.sem.signal(); waiter = nil
            return old
        }
        if sender == nil, let active { Task.detached(priority: .utility) { try? await active.stopCapture() } }
    }
    func applyInPlaceFilterUpdate(_ filter: SCContentFilter?, to running: SCStream?, actual: Set<pid_t>, checked: Set<pid_t>) async throws -> UInt64 {
        // Drain callbacks from the old filter before publishing the new generation.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
        return try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            guard stream === running else { throw LiveControlRejectedError("capture_failed") }
            if !actual.isSubset(of: currentExcludedPIDs) {
                latest = nil; observed = nil; configGen &+= 1; filterValidFromMs = HostClock.now() / 1000 + 1
            }
            activeFilter = filter
            (currentExcludedPIDs, lastCheckedExcludedPIDs) = (actual, checked)
            return configGen
        }
    }
    static func makeStreamConfiguration(for geometry: CaptureGeometry) -> SCStreamConfiguration {
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = geometry.sourceRect; cfg.showsCursor = false
        cfg.scalesToFit = true; cfg.preservesAspectRatio = false
        (cfg.width, cfg.height) = (geometry.pixelWidth, geometry.pixelHeight)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.colorSpaceName = CGColorSpace.sRGB
        cfg.minimumFrameInterval = CMTime(value: 1, timescale: 60); cfg.queueDepth = 5
        return cfg
    }
    func applyInPlaceConfigUpdate(_ cfg: SCStreamConfiguration?, to running: SCStream?, geometry: CaptureGeometry) async throws -> UInt64 {
        // Drain callbacks from the old configuration before publishing the new generation.
        await withCheckedContinuation { (c: CheckedContinuation<Void, Never>) in queue.async { c.resume() } }
        return try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            guard stream === running else { throw LiveControlRejectedError("capture_failed") }
            latest = nil; observed = nil; configGen &+= 1; filterValidFromMs = HostClock.now() / 1000 + 1
            activeCfg = cfg; currentGeometry = geometry
            return configGen
        }
    }
    private func ensureStream(cropRect: CGRect, maxWidth: Int) async throws -> (CaptureGeometry, UInt64) {
        let target = LiveControlMacAdapters.captureDisplay(containing: cropRect)
        let scale = CGDisplayCopyDisplayMode(target.id).map { min(2, max(1, CGFloat($0.pixelWidth) / max(1, target.frame.width))) } ?? 2
        let geometry = CaptureGeometry(displayID: target.id, displayFrame: target.frame, cropRect: cropRect, maxWidth: maxWidth, displayBackingScale: scale)
        let pids = LiveControlPrivacyFilter.excludedPIDs()
        let visible = try LiveControlPrivacyFilter.onScreenExcludedPIDs(pids)
        let (action, running, generation) = try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            let plan = Self.planStreamTransition(current: currentGeometry, next: geometry, currentPIDs: currentExcludedPIDs, checkedPIDs: lastCheckedExcludedPIDs,
                                                 excludedPIDs: pids, onScreenExcludedPIDs: visible)
            return (plan, stream, configGen)
        }
        if action == .reuse { return (geometry, generation) }
        let cfg = Self.makeStreamConfiguration(for: geometry)
        if action == .updateConfig, let running, (try? await running.updateConfiguration(cfg)) != nil {
            return (geometry, try await applyInPlaceConfigUpdate(cfg, to: running, geometry: geometry))
        }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        if lock.withLock({ stopped }) { throw LiveControlRejectedError("user_takeover") }
        guard let display = content.displays.first(where: { $0.displayID == target.id && $0.frame == target.frame }) else { throw LiveControlRejectedError("capture_failed") }
        let (filter, actual) = LiveControlPrivacyFilter.makeContentFilter(display: display, applications: content.applications, excludedPIDs: pids.union(visible))
        try LiveControlPrivacyFilter.requireCoverage(of: visible.union(LiveControlPrivacyFilter.onScreenExcludedPIDs()), by: actual)
        if action == .updateFilter, let running, (try? await running.updateContentFilter(filter)) != nil {
            return (geometry, try await applyInPlaceFilterUpdate(filter, to: running, actual: actual, checked: pids))
        }
        let next = SCStream(filter: filter, configuration: cfg, delegate: self); try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let (existing, nextGen): (SCStream?, UInt64) = try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            let old = stream; configGen &+= 1; latest = nil; observed = nil; stream = next; streamID = ObjectIdentifier(next); activeFilter = filter; activeCfg = cfg
            currentGeometry = nil
            (currentExcludedPIDs, lastCheckedExcludedPIDs) = (actual, pids)
            filterValidFromMs = 0
            return (old, configGen)
        }
        if let existing { Task.detached(priority: .utility) { try? await existing.stopCapture() } }
        do {
            try await next.startCapture()
            try lock.withLock {
                guard !stopped else { throw LiveControlRejectedError("user_takeover") }
                guard stream === next else { throw LiveControlRejectedError("capture_failed") }
                currentGeometry = geometry
            }
        } catch {
            invalidate(next)
            Task.detached(priority: .utility) { try? await next.stopCapture() }
            throw LiveControlRejectedError(lock.withLock { stopped } ? "user_takeover" : "capture_failed")
        }
        return (geometry, nextGen)
    }
    private func readySnapshot(minSeq: UInt64?, minTsMs: Int64?, expectedGen: UInt64, requireComplete: Bool) -> FrameSnapshot? {
        guard !stopped, let s = latest, s.cfgGen == expectedGen, !requireComplete || s.complete,
              (minSeq == nil || s.seq >= minSeq!), (minTsMs == nil || s.tsMs >= minTsMs!) else { return nil }; return s
    }
    internal func waitForFrame(
        minSeq: UInt64?, minTsMs: Int64?, minIdleTsMs: Int64? = nil, expectedGen: UInt64, deadline: DispatchTime, allowStillOnTimeout: Bool = true
    ) throws -> WaitOutcome {
        let initial: (ready: WaitOutcome?, sem: DispatchSemaphore?) = try lock.withLock {
            guard !stopped, expectedGen == configGen else { throw LiveControlRejectedError(stopped ? "user_takeover" : "capture_failed") }
            if let r = readySnapshot(minSeq: minSeq, minTsMs: minTsMs, expectedGen: expectedGen, requireComplete: minIdleTsMs != nil) { return (.complete(r), nil) }
            let s = DispatchSemaphore(value: 0); waiter = (minSeq, minTsMs, expectedGen, minIdleTsMs, nil, s); return (nil, s)
        }
        if let ready = initial.ready { return ready }
        onWaiterRegistered?(); _ = initial.sem?.wait(timeout: deadline)
        return try lock.withLock {
            let idleTs = waiter?.idleTsMs; waiter = nil
            if let r = readySnapshot(minSeq: minSeq, minTsMs: minTsMs, expectedGen: expectedGen, requireComplete: minIdleTsMs != nil) { return .complete(r) }
            guard !stopped, expectedGen == configGen else { throw LiveControlRejectedError(stopped ? "user_takeover" : "capture_failed") }
            if let idleTs { return .idleAt(idleTs) }
            guard allowStillOnTimeout, activeFilter != nil, activeCfg != nil else { throw LiveControlRejectedError("capture_failed") }
            return .idleAt(nowMs())
        }
    }
}
