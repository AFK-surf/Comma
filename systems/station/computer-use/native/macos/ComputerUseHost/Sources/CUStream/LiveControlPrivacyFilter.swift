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
        return Set(rows.compactMap { row in
            guard let pid = (row[kCGWindowOwnerPID] as? NSNumber)?.int32Value else { return nil }
            return pids.contains(pid) || shouldExclude(bundleID: nil, appName: row[kCGWindowOwnerName] as? String) ? pid : nil
        })
    }
    static func requireCoverage(of visible: Set<pid_t>, by excluded: Set<pid_t>) throws {
        guard visible.isSubset(of: excluded) else { throw LiveControlRejectedError("capture_failed") }
    }
    static func excludedPIDs() -> Set<pid_t> {
        Set(NSWorkspace.shared.runningApplications.compactMap {
            shouldExclude(bundleID: $0.bundleIdentifier, appName: $0.localizedName) ? $0.processIdentifier : nil
        })
    }
}
public final class LiveControlSCKFrameSource: NSObject, LiveControlFrameSource, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    internal struct FrameSnapshot: @unchecked Sendable { let buffer: CVPixelBuffer; let tsMs: Int64; let seq: UInt64; let cfgGen: UInt64 }
    internal enum WaitOutcome: @unchecked Sendable { case complete(FrameSnapshot); case idleAt(Int64) }
    private let queue = DispatchQueue(label: "CommaComputerUse.LiveControlCapture", qos: .userInteractive)
    private let lock = NSLock(); private let ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private let captureStill: @Sendable (SCContentFilter?, SCStreamConfiguration?) async throws -> (CVPixelBuffer, Int64)
    internal var onWaiterRegistered: (() -> Void)?
    private var stream: SCStream?; private var streamID: ObjectIdentifier?
    private var activeFilter: SCContentFilter?; private var activeCfg: SCStreamConfiguration?
    private var currentGeometry: CaptureGeometry?
    private var currentExcludedPIDs: Set<pid_t> = [], lastCheckedExcludedPIDs: Set<pid_t> = []
    private var filterValidFromMs: Int64 = 0
    private var configGen: UInt64 = 0; private var nextSeq: UInt64 = 0; private var latest: FrameSnapshot?; private var stopped = false
    private var waiter: (minSeq: UInt64?, minTsMs: Int64?, cfgGen: UInt64, idleTsMs: Int64?, sem: DispatchSemaphore)?
    public init(captureStill: @escaping @Sendable (SCContentFilter?, SCStreamConfiguration?) async throws -> (CVPixelBuffer, Int64) = {
        guard let f = $0, let c = $1 else { throw LiveControlRejectedError("capture_failed") }
        let sb = try await SCScreenshotManager.captureSampleBuffer(contentFilter: f, configuration: c)
        guard let buf = sb.imageBuffer, let ts = LiveControlSCKFrameSource.sampleTsMs(sb) else { throw LiveControlRejectedError("capture_failed") }
        return (buf, ts)
    }) { self.captureStill = captureStill; super.init() }
    public func captureFrame(cropRect: CGRect, maxWidth: Int, quality: Double, minFrameSeq: UInt64?, minCaptureTsMs: Int64?, timeoutMs: Int) async throws -> LiveControlFrame {
        let (geometry, expectedGen) = try await ensureStream(cropRect: cropRect, maxWidth: maxWidth)
        let minTs = max(minCaptureTsMs ?? 0, lock.withLock { filterValidFromMs })
        let outcome = try waitForFrame(minSeq: minFrameSeq, minTsMs: minTs, expectedGen: expectedGen, deadline: .now() + .milliseconds(max(10, timeoutMs)))
        let frame = try await encodeOutcome(outcome, geometry: geometry, quality: quality, expectedGen: expectedGen, minSeq: minFrameSeq, minTsMs: minTs)
        let visible = try LiveControlPrivacyFilter.onScreenExcludedPIDs()
        try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            try LiveControlPrivacyFilter.requireCoverage(of: visible, by: currentExcludedPIDs)
            guard currentGeometry == geometry, configGen == expectedGen, frame.captureTsMs >= filterValidFromMs else { throw LiveControlRejectedError("capture_failed") }
        }
        return frame
    }
    internal func encodeOutcome(
        _ outcome: WaitOutcome, geometry: CaptureGeometry, quality: Double, expectedGen: UInt64 = 0, minSeq: UInt64? = nil, minTsMs: Int64? = nil
    ) async throws -> LiveControlFrame {
        let qKey = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        let s: FrameSnapshot
        switch outcome {
        case let .complete(c): s = c
        case .idleAt:
            let (f, c) = lock.withLock { (activeFilter, activeCfg) }
            guard let (stillBuf, stillTs) = try? await captureStill(f, c) else { throw LiveControlRejectedError("capture_failed") }
            guard let committed: FrameSnapshot = lock.withLock({
                guard !stopped, configGen == expectedGen else { return nil }
                if latest == nil || latest!.cfgGen != expectedGen || stillTs > latest!.tsMs {
                    nextSeq &+= 1; latest = FrameSnapshot(buffer: stillBuf, tsMs: stillTs, seq: nextSeq, cfgGen: expectedGen)
                }
                return readySnapshot(minSeq: minSeq, minTsMs: minTsMs, expectedGen: expectedGen)
            }) else { throw LiveControlRejectedError("capture_failed") }
            s = committed
        }
        let ci = CIImage(cvPixelBuffer: s.buffer), w = CVPixelBufferGetWidth(s.buffer), h = CVPixelBufferGetHeight(s.buffer)
        guard let srgb = CGColorSpace(name: CGColorSpace.sRGB),
              let jpeg = ciContext.jpegRepresentation(of: ci, colorSpace: srgb, options: [qKey: quality]) else { throw LiveControlRejectedError("capture_failed") }
        return LiveControlFrame(jpegData: jpeg, imageWidth: w, imageHeight: h, captureTsMs: s.tsMs, frameSeq: s.seq,
                                displayID: geometry.displayID, cropOriginPt: geometry.effectiveRect.origin, cropSizePt: geometry.effectiveRect.size)
    }
    public static func sampleTsMs(_ sb: CMSampleBuffer) -> Int64? {
        let pts = sb.presentationTimeStamp, secs = CMTimeGetSeconds(pts)
        return (pts.isValid && secs.isFinite && secs > 0) ? HostClock.stamp(uptime: Int64(secs * 1_000_000)) / 1000 : nil
    }
    public func stopCapture() { invalidate(nil) }
    public func stream(_ sender: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, let tsMs = Self.sampleTsMs(sampleBuffer) else { return }
        let att = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]]
        let status = (att?.first?[.status] as? Int).flatMap(SCFrameStatus.init(rawValue:))
        recordSample(status: status, buffer: sampleBuffer.imageBuffer, tsMs: tsMs, senderID: ObjectIdentifier(sender))
    }
    internal func recordSample(status: SCFrameStatus?, buffer: CVPixelBuffer?, tsMs: Int64, senderID: ObjectIdentifier? = nil) {
        let toWake: DispatchSemaphore? = lock.withLock {
            guard !stopped else { return nil }
            if let senderID, senderID != streamID { return nil }
            if status == nil || status == .complete {
                guard let buffer else { return nil }
                nextSeq &+= 1; let s = FrameSnapshot(buffer: buffer, tsMs: tsMs, seq: nextSeq, cfgGen: configGen); latest = s
                if let w = waiter, s.cfgGen == w.cfgGen, (w.minSeq == nil || s.seq >= w.minSeq!), (w.minTsMs == nil || s.tsMs >= w.minTsMs!) { waiter = nil; return w.sem }
            } else if status == .idle, var w = waiter, configGen == w.cfgGen, (w.minTsMs == nil || tsMs >= w.minTsMs!) {
                w.idleTsMs = tsMs; waiter = w; return w.sem
            }
            return nil
        }
        toWake?.signal()
    }
    struct CaptureGeometry: Equatable {
        let displayID: CGDirectDisplayID, displayFrame: CGRect, effectiveRect: CGRect, maxWidth: Int
        var sourceRect: CGRect { effectiveRect.offsetBy(dx: -displayFrame.minX, dy: -displayFrame.minY) }
        private var scale: CGFloat { min(2, CGFloat(maxWidth) / max(1, effectiveRect.width)) }
        var pixelWidth: Int { max(2, Int((effectiveRect.width * scale).rounded()) & ~1) }
        var pixelHeight: Int { max(2, Int((effectiveRect.height * scale).rounded()) & ~1) }

        init(displayID: CGDirectDisplayID, displayFrame: CGRect, cropRect: CGRect, maxWidth: Int) {
            (self.displayID, self.displayFrame, self.maxWidth) = (displayID, displayFrame, maxWidth)
            let clipped = cropRect.intersection(displayFrame)
            effectiveRect = !cropRect.isEmpty && !clipped.isNull && clipped.width >= 2 && clipped.height >= 2 ? clipped : displayFrame
        }
    }
    enum StreamAction: Equatable { case reuse, updateFilter, rebuild }
    static func planStreamTransition(current: CaptureGeometry?, next: CaptureGeometry, currentPIDs: Set<pid_t>, checkedPIDs: Set<pid_t>,
                                     excludedPIDs: Set<pid_t>, onScreenExcludedPIDs: Set<pid_t>) -> StreamAction {
        guard current == next else { return .rebuild }
        return checkedPIDs == excludedPIDs && onScreenExcludedPIDs.isSubset(of: currentPIDs) ? .reuse : .updateFilter
    }
    public func stream(_ sender: SCStream, didStopWithError error: Error) { invalidate(sender) }
    private func invalidate(_ sender: SCStream?) {
        let active = lock.withLock { () -> SCStream? in
            if let sender, stream !== sender { return nil }
            if sender == nil { stopped = true }
            let old = stream
            stream = nil; streamID = nil; latest = nil; activeFilter = nil; activeCfg = nil; currentGeometry = nil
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
                latest = nil; configGen &+= 1; filterValidFromMs = HostClock.now() / 1000 + 1
            }
            activeFilter = filter
            (currentExcludedPIDs, lastCheckedExcludedPIDs) = (actual, checked)
            return configGen
        }
    }
    private func ensureStream(cropRect: CGRect, maxWidth: Int) async throws -> (CaptureGeometry, UInt64) {
        let target = LiveControlMacAdapters.captureDisplay(containing: cropRect)
        let geometry = CaptureGeometry(displayID: target.id, displayFrame: target.frame, cropRect: cropRect, maxWidth: maxWidth)
        let pids = LiveControlPrivacyFilter.excludedPIDs()
        let visible = try LiveControlPrivacyFilter.onScreenExcludedPIDs(pids)
        let (action, running, generation) = try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            let plan = Self.planStreamTransition(current: currentGeometry, next: geometry, currentPIDs: currentExcludedPIDs, checkedPIDs: lastCheckedExcludedPIDs,
                                                 excludedPIDs: pids, onScreenExcludedPIDs: visible)
            return (plan, stream, configGen)
        }
        if action == .reuse { return (geometry, generation) }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: false)
        if lock.withLock({ stopped }) { throw LiveControlRejectedError("user_takeover") }
        guard let display = content.displays.first(where: { $0.displayID == target.id && $0.frame == target.frame }) else { throw LiveControlRejectedError("capture_failed") }
        let (filter, actual) = LiveControlPrivacyFilter.makeContentFilter(display: display, applications: content.applications, excludedPIDs: pids.union(visible))
        try LiveControlPrivacyFilter.requireCoverage(of: visible.union(LiveControlPrivacyFilter.onScreenExcludedPIDs()), by: actual)
        if action == .updateFilter, let running, (try? await running.updateContentFilter(filter)) != nil {
            return (geometry, try await applyInPlaceFilterUpdate(filter, to: running, actual: actual, checked: pids))
        }
        let cfg = SCStreamConfiguration()
        cfg.sourceRect = geometry.sourceRect
        cfg.showsCursor = false
        (cfg.width, cfg.height) = (geometry.pixelWidth, geometry.pixelHeight)
        cfg.pixelFormat = kCVPixelFormatType_32BGRA; cfg.colorSpaceName = CGColorSpace.sRGB; cfg.minimumFrameInterval = CMTime(value: 1, timescale: 30); cfg.queueDepth = 3
        let next = SCStream(filter: filter, configuration: cfg, delegate: self); try next.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        let (existing, nextGen): (SCStream?, UInt64) = try lock.withLock {
            guard !stopped else { throw LiveControlRejectedError("user_takeover") }
            let old = stream; configGen &+= 1; latest = nil; stream = next; streamID = ObjectIdentifier(next); activeFilter = filter; activeCfg = cfg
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
    private func readySnapshot(minSeq: UInt64?, minTsMs: Int64?, expectedGen: UInt64) -> FrameSnapshot? {
        guard !stopped, let s = latest, s.cfgGen == expectedGen, (minSeq == nil || s.seq >= minSeq!), (minTsMs == nil || s.tsMs >= minTsMs!) else { return nil }; return s
    }
    internal func waitForFrame(minSeq: UInt64?, minTsMs: Int64?, expectedGen: UInt64, deadline: DispatchTime) throws -> WaitOutcome {
        let initial: (ready: WaitOutcome?, sem: DispatchSemaphore?) = try lock.withLock {
            guard !stopped, expectedGen == configGen else { throw LiveControlRejectedError(stopped ? "user_takeover" : "capture_failed") }
            if let r = readySnapshot(minSeq: minSeq, minTsMs: minTsMs, expectedGen: expectedGen) { return (.complete(r), nil) }
            let s = DispatchSemaphore(value: 0); waiter = (minSeq, minTsMs, expectedGen, nil, s); return (nil, s)
        }
        if let ready = initial.ready { return ready }
        onWaiterRegistered?(); _ = initial.sem?.wait(timeout: deadline)
        guard let ready = lock.withLock({ () -> WaitOutcome? in
            let idleTs = waiter?.idleTsMs; waiter = nil
            return readySnapshot(minSeq: minSeq, minTsMs: minTsMs, expectedGen: expectedGen).map(WaitOutcome.complete) ?? ((!stopped && idleTs != nil) ? .idleAt(idleTs!) : nil)
        }) else { throw LiveControlRejectedError("capture_failed") }
        return ready
    }
}
