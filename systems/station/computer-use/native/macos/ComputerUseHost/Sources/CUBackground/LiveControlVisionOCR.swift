import CoreGraphics
import Foundation
import ImageIO
import Vision

public struct LiveControlOCRResult: Sendable, Equatable {
    public let nodes: [LiveControlAXNode]
    public let truncated: Bool

    public init(nodes: [LiveControlAXNode], truncated: Bool = false) {
        self.nodes = nodes
        self.truncated = truncated
    }

    public static let empty = LiveControlOCRResult(nodes: [], truncated: false)
}

public protocol LiveControlOCRRecognizing: Sendable {
    func recognize(
        jpegData: Data,
        cropOriginPt: CGPoint,
        cropSizePt: CGSize,
        deadlineMs: Int64,
        clock: LiveControlClock,
        isCancelled: @escaping @Sendable () -> Bool,
        windowID: Int,
        geomGen: Int
    ) async -> LiveControlOCRResult
    func cachedNodes(
        jpegData: Data,
        windowID: Int,
        geomGen: Int,
        cropOriginPt: CGPoint,
        cropSizePt: CGSize,
        nowMs: Int64
    ) -> LiveControlOCRResult?
    func clearCache()
    func prewarm()
}

/// On-device Apple Vision text recognition fallback for clean-empty AX windows.
/// Stateless relative to LiveControlAXDiff; uses 32x32 grayscale content fingerprints + 3s TTL for cache reuse.
public final class LiveControlAppleVisionOCR: LiveControlOCRRecognizing, @unchecked Sendable {
    public static let defaultBudgetMs: Int64 = 450
    public static let minConfidence: Float = 0.25
    public static let maxCacheThumbnailMAD: Double = 4.0
    public static let cellDiffThreshold: Int = 32
    public static let maxChangedCells: Int = 2
    public static let maxCacheAgeMs: Int64 = 3_000
    public static let minimumTextHeight: Float = 0.012
    public static let recognitionLanguages: [String] = ["zh-Hans", "zh-Hant", "en-US"]
    private static let thumbDim = 32

    private struct WindowCropKey: Equatable {
        let windowID: Int
        let geomGen: Int
        let originX: Int
        let originY: Int
        let width: Int
        let height: Int

        init(windowID: Int, geomGen: Int, cropOriginPt: CGPoint, cropSizePt: CGSize) {
            self.windowID = windowID
            self.geomGen = geomGen
            self.originX = cropOriginPt.x.isFinite ? Int(cropOriginPt.x.rounded()) : 0
            self.originY = cropOriginPt.y.isFinite ? Int(cropOriginPt.y.rounded()) : 0
            self.width = cropSizePt.width.isFinite ? Int(cropSizePt.width.rounded()) : 0
            self.height = cropSizePt.height.isFinite ? Int(cropSizePt.height.rounded()) : 0
        }
    }

    private struct CacheEntry {
        let key: WindowCropKey
        let jpegData: Data
        let thumb32: [UInt8]
        let result: LiveControlOCRResult
        let storedAtMs: Int64
    }

    private final class Waiter: @unchecked Sendable {
        let id: UInt64
        var resolved = false
        var continuation: CheckedContinuation<LiveControlOCRResult, Never>?
        var timeoutTask: Task<Void, Never>?
        init(id: UInt64, continuation: CheckedContinuation<LiveControlOCRResult, Never>) {
            self.id = id
            self.continuation = continuation
        }

        func takeLocked() -> (continuation: CheckedContinuation<LiveControlOCRResult, Never>?, timeoutTask: Task<Void, Never>?) {
            guard !resolved else { return (nil, nil) }
            resolved = true
            let c = continuation
            let t = timeoutTask
            continuation = nil
            timeoutTask = nil
            return (c, t)
        }
    }

    private final class InFlight: @unchecked Sendable {
        let jpegData: Data
        let thumb32: [UInt8]?
        let cropKey: WindowCropKey
        let request: VNRecognizeTextRequest
        let cacheGen: UInt64
        var waiters: [Waiter] = []
        var superseded = false

        init(jpegData: Data, thumb32: [UInt8]?, cropKey: WindowCropKey, request: VNRecognizeTextRequest, cacheGen: UInt64) {
            self.jpegData = jpegData
            self.thumb32 = thumb32
            self.cropKey = cropKey
            self.request = request
            self.cacheGen = cacheGen
        }
    }

    private let ocrQueue = DispatchQueue(label: "CommaComputerUse.LiveControlOCR", qos: .userInitiated)
    private let lock = NSLock()
    private var cache: CacheEntry?
    private var cacheGen: UInt64 = 0
    private var inFlight: InFlight?
    private var nextWaiterID: UInt64 = 1
    private var prewarmed = false

    public init() {}

    deinit {
        let (requestToCancel, drained): (VNRecognizeTextRequest?, [(CheckedContinuation<LiveControlOCRResult, Never>?, Task<Void, Never>?)]) = lock.withLock {
            guard let cur = inFlight else { return (nil, []) }
            cur.superseded = true
            inFlight = nil
            return (cur.request, Self.drainWaitersLocked(from: cur))
        }
        requestToCancel?.cancel()
        Self.resumeDrained(drained, returning: .empty)
    }

    private static func drainWaitersLocked(
        from flight: InFlight
    ) -> [(CheckedContinuation<LiveControlOCRResult, Never>?, Task<Void, Never>?)] {
        let ws = flight.waiters
        flight.waiters.removeAll()
        return ws.map { $0.takeLocked() }
    }

    private static func resumeDrained(
        _ drained: [(CheckedContinuation<LiveControlOCRResult, Never>?, Task<Void, Never>?)],
        returning result: LiveControlOCRResult
    ) {
        for (continuation, timeoutTask) in drained {
            timeoutTask?.cancel()
            continuation?.resume(returning: result)
        }
    }

    public static func computeThumbnail32x32(cgImage: CGImage) -> [UInt8]? {
        let dim = thumbDim
        var pixels = [UInt8](repeating: 0, count: dim * dim)
        let colorSpace = CGColorSpaceCreateDeviceGray()
        let ok: Bool = pixels.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress,
                  let ctx = CGContext(
                      data: base,
                      width: dim,
                      height: dim,
                      bitsPerComponent: 8,
                      bytesPerRow: dim,
                      space: colorSpace,
                      bitmapInfo: CGImageAlphaInfo.none.rawValue
                  )
            else { return false }
            ctx.interpolationQuality = .low
            ctx.draw(cgImage, in: CGRect(x: 0, y: 0, width: dim, height: dim))
            return true
        }
        return ok ? pixels : nil
    }

    public static func thumbnailMAD(_ a: [UInt8], _ b: [UInt8]) -> Double? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        var sum = 0
        for i in 0 ..< a.count {
            sum += abs(Int(a[i]) - Int(b[i]))
        }
        return Double(sum) / Double(a.count)
    }

    public static func thumbnailChangedCells(_ a: [UInt8], _ b: [UInt8], threshold: Int = cellDiffThreshold) -> Int? {
        guard !a.isEmpty, a.count == b.count else { return nil }
        var changed = 0
        for i in 0 ..< a.count {
            if abs(Int(a[i]) - Int(b[i])) > threshold {
                changed += 1
            }
        }
        return changed
    }

    public static func thumbnailMatches(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard let mad = thumbnailMAD(a, b), mad < maxCacheThumbnailMAD,
              let changed = thumbnailChangedCells(a, b, threshold: cellDiffThreshold), changed <= maxChangedCells
        else { return false }
        return true
    }

    public static func boundedFallbackPayload(from result: LiveControlOCRResult) -> LiveControlAXPayload {
        let nodes = result.nodes
        var payload = LiveControlAXPayload(
            mode: .full,
            baseSeq: nil,
            upsert: nodes,
            remove: [],
            truncated: result.truncated,
            isOCRFallback: true
        )
        if payload.encodedUTF8Size() <= LiveControlAXDiff.maxJSONBytes {
            return payload
        }
        var lo = 0
        var hi = nodes.count
        var best = LiveControlAXPayload(
            mode: .full,
            baseSeq: nil,
            upsert: [],
            remove: [],
            truncated: true,
            isOCRFallback: true
        )
        while lo <= hi {
            let mid = lo + (hi - lo) / 2
            let candidate = LiveControlAXPayload(
                mode: .full,
                baseSeq: nil,
                upsert: Array(nodes.prefix(mid)),
                remove: [],
                truncated: true,
                isOCRFallback: true
            )
            if candidate.encodedUTF8Size() <= LiveControlAXDiff.maxJSONBytes {
                best = candidate
                lo = mid + 1
            } else {
                hi = mid - 1
            }
        }
        payload = best
        return payload
    }

    private static func matchesInFlight(
        _ cur: InFlight,
        cropKey: WindowCropKey,
        jpegData: Data,
        thumb32: [UInt8]?,
        cacheGen: UInt64
    ) -> Bool {
        guard cur.cacheGen == cacheGen, cur.cropKey == cropKey else { return false }
        if cur.jpegData == jpegData { return true }
        if let a = cur.thumb32, let b = thumb32 {
            return thumbnailMatches(a, b)
        }
        return false
    }

    private static func decodeCGImage(from data: Data) -> CGImage? {
        guard !data.isEmpty,
              let src = CGImageSourceCreateWithData(data as CFData, nil)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(src, 0, nil)
    }

    private static func makeTextRequest() -> VNRecognizeTextRequest {
        let req = VNRecognizeTextRequest()
        req.recognitionLevel = .accurate
        req.recognitionLanguages = recognitionLanguages
        req.usesLanguageCorrection = true
        req.minimumTextHeight = minimumTextHeight
        return req
    }

    private static func convertObservations(
        _ observations: [VNRecognizedTextObservation],
        cropOriginPt: CGPoint,
        cropSizePt: CGSize
    ) -> LiveControlOCRResult {
        guard cropOriginPt.x.isFinite, cropOriginPt.y.isFinite,
              cropSizePt.width.isFinite, cropSizePt.height.isFinite,
              cropSizePt.width > 0, cropSizePt.height > 0
        else { return .empty }
        var nodes: [LiveControlAXNode] = []
        nodes.reserveCapacity(min(observations.count, LiveControlAXDiff.maxOutputNodes))
        var nextID = 1
        var truncated = false
        for obs in observations {
            guard let best = obs.topCandidates(1).first, best.confidence >= minConfidence else { continue }
            let label = LiveControlAXDiff.truncateUTF8(best.string, maxBytes: LiveControlAXDiff.maxLabelBytes)
            guard !label.isEmpty else { continue }
            let box = obs.boundingBox
            let x = cropOriginPt.x + box.minX * cropSizePt.width
            let y = cropOriginPt.y + (1.0 - box.maxY) * cropSizePt.height
            let w = box.width * cropSizePt.width
            let h = box.height * cropSizePt.height
            guard x.isFinite, y.isFinite, w.isFinite, h.isFinite, w > 0, h > 0 else { continue }
            let rect = LiveControlAXRect(
                x: Int(x.rounded()),
                y: Int(y.rounded()),
                width: Int(w.rounded()),
                height: Int(h.rounded())
            )
            guard rect.width > 0, rect.height > 0 else { continue }
            if nodes.count >= LiveControlAXDiff.maxOutputNodes {
                truncated = true
                break
            }
            nodes.append(LiveControlAXNode(
                id: nextID,
                role: "text",
                rectPt: rect,
                enabled: true,
                focused: false,
                label: label
            ))
            nextID += 1
        }
        return LiveControlOCRResult(nodes: nodes, truncated: truncated)
    }

    private func lookupCache(
        jpegData: Data,
        windowID: Int,
        key: WindowCropKey,
        nowMs: Int64
    ) -> (hit: LiveControlOCRResult?, decodedImage: CGImage?, thumb32: [UInt8]?) {
        guard windowID != 0, !jpegData.isEmpty else { return (nil, nil, nil) }
        let entry: CacheEntry? = lock.withLock {
            guard let c = cache, c.key == key,
                  nowMs >= c.storedAtMs, nowMs - c.storedAtMs <= Self.maxCacheAgeMs
            else { return nil }
            return c
        }
        guard let entry else { return (nil, nil, nil) }
        if entry.jpegData == jpegData {
            return (entry.result, nil, entry.thumb32)
        }
        guard let img = Self.decodeCGImage(from: jpegData),
              let thumb = Self.computeThumbnail32x32(cgImage: img)
        else { return (nil, nil, nil) }
        if Self.thumbnailMatches(entry.thumb32, thumb) {
            return (entry.result, img, thumb)
        }
        return (nil, img, thumb)
    }

    public func cachedNodes(
        jpegData: Data,
        windowID: Int,
        geomGen: Int,
        cropOriginPt: CGPoint,
        cropSizePt: CGSize,
        nowMs: Int64
    ) -> LiveControlOCRResult? {
        let key = WindowCropKey(windowID: windowID, geomGen: geomGen, cropOriginPt: cropOriginPt, cropSizePt: cropSizePt)
        return lookupCache(jpegData: jpegData, windowID: windowID, key: key, nowMs: nowMs).hit
    }

    public func clearCache() {
        let staleRequest: VNRecognizeTextRequest? = lock.withLock {
            cache = nil
            cacheGen &+= 1
            if let cur = inFlight, cur.waiters.isEmpty {
                cur.superseded = true
                inFlight = nil
                return cur.request
            }
            return nil
        }
        staleRequest?.cancel()
    }

    public func prewarm() {
        let shouldRun = lock.withLock { () -> Bool in
            guard !prewarmed else { return false }
            prewarmed = true
            return true
        }
        guard shouldRun else { return }
        ocrQueue.async {
            let colorSpace = CGColorSpaceCreateDeviceGray()
            guard let ctx = CGContext(
                data: nil,
                width: 32,
                height: 32,
                bitsPerComponent: 8,
                bytesPerRow: 32,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.none.rawValue
            ), let img = ctx.makeImage() else { return }
            let req = Self.makeTextRequest()
            let handler = VNImageRequestHandler(cgImage: img, options: [:])
            try? handler.perform([req])
        }
    }

    public func recognize(
        jpegData: Data,
        cropOriginPt: CGPoint,
        cropSizePt: CGSize,
        deadlineMs: Int64,
        clock: LiveControlClock,
        isCancelled: @escaping @Sendable () -> Bool,
        windowID: Int,
        geomGen: Int
    ) async -> LiveControlOCRResult {
        guard !isCancelled(), !jpegData.isEmpty else { return .empty }
        let nowMs = clock.nowMs()
        let remaining = deadlineMs - nowMs
        guard remaining > 0 else { return .empty }

        let key = WindowCropKey(windowID: windowID, geomGen: geomGen, cropOriginPt: cropOriginPt, cropSizePt: cropSizePt)
        let cached = lookupCache(jpegData: jpegData, windowID: windowID, key: key, nowMs: nowMs)
        if let hit = cached.hit { return hit }

        guard let cgImage = cached.decodedImage ?? Self.decodeCGImage(from: jpegData) else { return .empty }
        let thumb32 = cached.thumb32 ?? Self.computeThumbnail32x32(cgImage: cgImage)

        return await withCheckedContinuation { continuation in
            let waiterID: UInt64
            let targetFlight: InFlight
            var supersededRequest: VNRecognizeTextRequest?
            var supersededDrained: [(CheckedContinuation<LiveControlOCRResult, Never>?, Task<Void, Never>?)] = []
            var shouldDispatch = false

            lock.lock()
            waiterID = nextWaiterID
            nextWaiterID &+= 1
            let waiter = Waiter(id: waiterID, continuation: continuation)

            if let cur = inFlight, Self.matchesInFlight(cur, cropKey: key, jpegData: jpegData, thumb32: thumb32, cacheGen: cacheGen) {
                cur.waiters.append(waiter)
                targetFlight = cur
            } else {
                if let old = inFlight {
                    old.superseded = true
                    supersededRequest = old.request
                    supersededDrained = Self.drainWaitersLocked(from: old)
                }
                let req = Self.makeTextRequest()
                let flight = InFlight(jpegData: jpegData, thumb32: thumb32, cropKey: key, request: req, cacheGen: cacheGen)
                flight.waiters.append(waiter)
                inFlight = flight
                targetFlight = flight
                shouldDispatch = true
            }
            lock.unlock()

            supersededRequest?.cancel()
            Self.resumeDrained(supersededDrained, returning: .empty)

            let waitMs = Int(max(1, min(Int64(Int.max), deadlineMs - clock.nowMs())))
            let timeoutTask = Task { [weak self, weak targetFlight] in
                await clock.sleep(ms: waitMs)
                guard !Task.isCancelled, let self, let flight = targetFlight else { return }
                let cont: CheckedContinuation<LiveControlOCRResult, Never>? = self.lock.withLock {
                    guard let idx = flight.waiters.firstIndex(where: { $0.id == waiterID }) else { return nil }
                    let w = flight.waiters.remove(at: idx)
                    return w.takeLocked().continuation
                }
                // Intentionally do NOT call flight.request.cancel() on deadline timeout:
                // let Vision finish in background and populate the fingerprint cache.
                cont?.resume(returning: .empty)
            }
            let cancelTimeoutNow = lock.withLock { () -> Bool in
                if waiter.resolved { return true }
                waiter.timeoutTask = timeoutTask
                return false
            }
            if cancelTimeoutNow { timeoutTask.cancel() }

            if shouldDispatch {
                let flight = targetFlight
                ocrQueue.async { [weak self] in
                    guard let self else { return }
                    let isSuperseded = self.lock.withLock { flight.superseded }
                    var result = LiveControlOCRResult.empty
                    var succeeded = false
                    if !isSuperseded {
                        let handler = VNImageRequestHandler(cgImage: cgImage, options: [:])
                        do {
                            try handler.perform([flight.request])
                            result = Self.convertObservations(
                                flight.request.results ?? [],
                                cropOriginPt: cropOriginPt,
                                cropSizePt: cropSizePt
                            )
                            succeeded = true
                        } catch {
                            result = .empty
                        }
                    }

                    let storedAt = clock.nowMs()
                    let drained = self.lock.withLock { () -> [(CheckedContinuation<LiveControlOCRResult, Never>?, Task<Void, Never>?)] in
                        if self.inFlight === flight { self.inFlight = nil }
                        if succeeded, !flight.superseded, windowID != 0, self.cacheGen == flight.cacheGen, let thumb32 {
                            self.cache = CacheEntry(key: key, jpegData: jpegData, thumb32: thumb32, result: result, storedAtMs: storedAt)
                        }
                        return Self.drainWaitersLocked(from: flight)
                    }
                    let cancelledNow = isCancelled()
                    let delivered = (succeeded && !cancelledNow) ? result : .empty
                    Self.resumeDrained(drained, returning: delivered)
                }
            }
        }
    }
}
