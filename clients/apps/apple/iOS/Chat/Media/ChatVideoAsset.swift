import AVFoundation
import CryptoKit
import ImageIO
import UniformTypeIdentifiers
import UIKit

/// Plays a chat video either directly from its signed object-storage URL (`files.link`, zero API proxy or JS bridge
/// copies) or, when no signed link exists (station-hosted Tasks, agent blobs, or fallback), through AVFoundation's
/// resource loader backed by bounded Core range reads with a small in-memory chunk cache.
@MainActor final class ChatVideoAsset: NSObject, @preconcurrency AVAssetResourceLoaderDelegate {
    let asset: AVURLAsset
    /// `true` when streaming directly from a signed object-storage URL rather than via `AVAssetResourceLoader`.
    let isDirectURL: Bool
    private let core: (any CoreAPI)?
    private let source: CoreJSON
    private let mediaType: String
    private let reads: ChatMediaReads
    private let isCurrent: @MainActor () -> Bool
    private var requests: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var closed = false
    private var coverGenerator: AVAssetImageGenerator?
    /// Bounded per-asset range cache (at most 2 MiB) so repeated offset-0/moov probes hit memory immediately.
    private var chunkCache: [(offset: Int64, data: Data)] = []
    private var cachedBytes = 0
    private var knownSize: Int64?
    static let chunkSize = 1_048_576
    static let probeChunkSize = 262_144
    private static let maxCachedBytes = 2 * 1_048_576

    /// Permanent container/codec errors that re-downloading cannot fix (for example VP9-in-MP4 on Apple AVFoundation).
    /// On a direct signed URL (`fromDirectURL: true`), only codec-level errors qualify so an HTTP 403/5xx error body
    /// (which AVFoundation can surface as `fileFormatNotRecognized` or `contentIsNotAuthorized`) still falls back once
    /// through Core range reads.
    static func isUnsupportedFormat(_ error: any Error, fromDirectURL: Bool = false) -> Bool {
        if let coreError = error as? CoreError { return coreError.code == "unsupported_video_format" }
        var chain: [NSError] = []
        var queue: [NSError] = [error as NSError]
        var index = 0
        while index < queue.count, chain.count < 8 {
            let ns = queue[index]
            index += 1
            chain.append(ns)
            if let underlying = ns.userInfo[NSUnderlyingErrorKey] as? NSError {
                queue.append(underlying)
            }
            if let multiple = ns.userInfo[NSMultipleUnderlyingErrorsKey] as? [NSError] {
                queue.append(contentsOf: multiple)
            }
        }
        // Any transport, HTTP-status, or Core resource-loader error is never a permanent codec failure.
        for ns in chain {
            if let coreError = ns as? CoreError {
                return coreError.code == "unsupported_video_format"
            }
            if ns.domain == "CoreError" || ns.domain.hasSuffix(".CoreError") { return false }
            if ns.domain == NSURLErrorDomain { return false }
            if ns.domain == NSOSStatusErrorDomain, (-12669 ... -12660).contains(ns.code) || ns.code == -12938 || ns.code == -12939 {
                return false
            }
            if ns.domain == AVFoundationErrorDomain,
               ns.code == AVError.contentIsNotAuthorized.rawValue || ns.code == AVError.serverIncorrectlyConfigured.rawValue {
                return false
            }
        }
        for ns in chain {
            if ns.domain == AVFoundationErrorDomain {
                switch ns.code {
                case AVError.decodeFailed.rawValue,
                     -11869: // AVError.Code.formatUnsupported ("Cannot Open" for unplayable codecs such as VP9 in MP4)
                    return true
                case AVError.fileFormatNotRecognized.rawValue,
                     AVError.fileFailedToParse.rawValue,
                     AVError.operationNotSupportedForAsset.rawValue:
                    if !fromDirectURL { return true }
                default:
                    break
                }
            } else if ns.domain == NSOSStatusErrorDomain {
                switch ns.code {
                case -12430, // kCMFormatDescriptionError / unsupported codec in container
                     -12911, // kVTVideoDecoderMalfunctionErr / unsupported codec profile
                     -12915, // kVTVideoDecoderUnsupportedDataFormatErr
                     -12847: // CoreMedia unsupported media format
                    return true
                default:
                    break
                }
            }
        }
        return false
    }

    /// Direct signed-URL initializer: AVFoundation handles HTTP/2 byte ranges natively with no JS bridge traffic.
    init(directURL: URL, source: CoreJSON, mediaType: String, reads: ChatMediaReads,
         isCurrent: @escaping @MainActor () -> Bool) {
        self.core = nil
        self.source = source
        self.mediaType = mediaType
        self.reads = reads
        self.isCurrent = isCurrent
        self.isDirectURL = true
        self.asset = AVURLAsset(url: directURL, options: [AVURLAssetOverrideMIMETypeKey: mediaType])
        super.init()
    }

    /// Resource-loader initializer: reads bounded byte ranges through Core (`files.readRange`).
    init(core: any CoreAPI, source: CoreJSON, mediaType: String, reads: ChatMediaReads,
         isCurrent: @escaping @MainActor () -> Bool) {
        self.core = core
        self.source = source
        self.mediaType = mediaType
        self.reads = reads
        self.isCurrent = isCurrent
        self.isDirectURL = false
        let ext = UTType(mimeType: mediaType)?.preferredFilenameExtension ?? "mp4"
        self.asset = AVURLAsset(url: URL(string: "comma-media://video/\(UUID().uuidString).\(ext)")!)
        super.init()
        asset.resourceLoader.setDelegate(self, queue: .main)
    }

    /// Prefers direct object-storage streaming via cached `files.link` when available; falls back seamlessly to
    /// `AVAssetResourceLoader` for station-hosted tasks, agent blobs, or hosts without signed media URLs.
    static func prepare(core: any CoreAPI, source: CoreJSON, mediaType: String, reads: ChatMediaReads,
                        preferDirect: Bool = true,
                        isCurrent: @escaping @MainActor () -> Bool) async throws -> ChatVideoAsset {
        guard isCurrent() else { throw CancellationError() }
        if preferDirect, let url = await signedURL(core: core, source: source) {
            guard isCurrent() else { throw CancellationError() }
            return ChatVideoAsset(directURL: url, source: source, mediaType: mediaType, reads: reads, isCurrent: isCurrent)
        }
        guard isCurrent() else { throw CancellationError() }
        return ChatVideoAsset(core: core, source: source, mediaType: mediaType, reads: reads, isCurrent: isCurrent)
    }

    private static func signedURL(core: any CoreAPI, source: CoreJSON) async -> URL? {
        guard let params = source.value as? [String: Any],
              let answer = try? await core.object("files.link", params),
              let raw = answer["url"] as? String,
              let url = URL(string: raw),
              let scheme = url.scheme?.lowercased(),
              (scheme == "https" || scheme == "http"),
              url.host != nil else {
            return nil
        }
        return url
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader,
                        shouldWaitForLoadingOfRequestedResource request: AVAssetResourceLoadingRequest) -> Bool {
        guard !closed, isCurrent() else {
            request.finishLoading(with: CancellationError())
            return true
        }
        let key = ObjectIdentifier(request)
        requests[key] = Task { [weak self] in
            guard let self else { return }
            do {
                try await serve(request)
                if !request.isCancelled { request.finishLoading() }
            } catch {
                if !request.isCancelled { request.finishLoading(with: error) }
            }
            requests[key] = nil
        }
        return true
    }

    func resourceLoader(_ resourceLoader: AVAssetResourceLoader, didCancel request: AVAssetResourceLoadingRequest) {
        requests.removeValue(forKey: ObjectIdentifier(request))?.cancel()
    }

    func close() {
        closed = true
        coverGenerator?.cancelAllCGImageGeneration()
        requests.values.forEach { $0.cancel() }
        requests.removeAll()
        chunkCache.removeAll()
        cachedBytes = 0
        asset.cancelLoading()
    }

    func cancelCover() {
        coverGenerator?.cancelAllCGImageGeneration()
        coverGenerator = nil
    }

    func cover(maxPixel: Int, closeOnCancel: Bool = true) async throws -> UIImage {
        guard !closed, isCurrent() else { throw CancellationError() }
        let generator = AVAssetImageGenerator(asset: asset)
        coverGenerator = generator
        defer { if coverGenerator === generator { coverGenerator = nil } }
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: maxPixel, height: maxPixel)
        return try await withTaskCancellationHandler {
            // Keep the generator and cancellation on Main; AVFoundation decodes on its own queue.
            let image: UIImage = try await withCheckedThrowingContinuation { continuation in
                generator.generateCGImagesAsynchronously(forTimes: [NSValue(time: .zero)]) { _, frame, _, result, error in
                    if result == .succeeded, let frame { continuation.resume(returning: UIImage(cgImage: frame)) }
                    else { continuation.resume(throwing: error ?? CoreError(code: "invalid_video", message: String(localized: "Could not load this video."))) }
                }
            }
            try Task.checkCancellation()
            return image
        } onCancel: {
            Task { @MainActor [weak self] in
                if closeOnCancel { self?.close() }
                else { self?.cancelCover() }
            }
        }
    }

    private func cachedSpan(at offset: Int64, length: Int) -> Span? {
        guard let total = knownSize else { return nil }
        for entry in chunkCache {
            let entryEnd = entry.offset + Int64(entry.data.count)
            if offset >= entry.offset && offset < entryEnd {
                let start = Int(offset - entry.offset)
                let count = min(length, entry.data.count - start)
                return Span(data: entry.data.subdata(in: start..<(start + count)), size: total)
            }
        }
        return nil
    }

    private func storeCachedChunk(offset: Int64, data: Data, total: Int64) {
        knownSize = total
        guard !data.isEmpty, data.count <= Self.maxCachedBytes else { return }
        if let existing = chunkCache.firstIndex(where: { $0.offset == offset && $0.data.count >= data.count }) {
            let entry = chunkCache.remove(at: existing)
            chunkCache.append(entry)
            return
        }
        chunkCache.append((offset: offset, data: data))
        cachedBytes += data.count
        while cachedBytes > Self.maxCachedBytes, !chunkCache.isEmpty {
            cachedBytes -= chunkCache.removeFirst().data.count
        }
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) async throws {
        guard let core else { throw CancellationError() }
        let data = request.dataRequest
        var offset = max(data?.requestedOffset ?? 0, data?.currentOffset ?? 0)
        let end = (data?.requestedOffset ?? 0) + Int64(data?.requestedLength ?? 1)
        var chunkIndex = 0
        repeat {
            try Task.checkCancellation()
            guard !closed, isCurrent() else { throw CancellationError() }
            let targetChunk = (offset == 0 && chunkIndex == 0) ? Self.probeChunkSize : Self.chunkSize
            let remaining = data?.requestsAllDataToEndOfResource == true ? Int64(targetChunk) : max(1, end - offset)
            let length = Int(min(Int64(targetChunk), remaining))
            let span: Span
            if let hit = cachedSpan(at: offset, length: length) {
                span = hit
            } else {
                try await reads.acquire()
                do {
                    guard !closed, isCurrent() else { throw CancellationError() }
                    span = try await Self.read(core: core, source: source, offset: offset, length: length)
                    await reads.release()
                } catch { await reads.release(); throw error }
                storeCachedChunk(offset: offset, data: span.data, total: span.size)
            }
            chunkIndex += 1
            try Task.checkCancellation()
            guard !closed, isCurrent(), !request.isCancelled else { throw CancellationError() }
            if let info = request.contentInformationRequest {
                info.contentType = UTType(mimeType: mediaType)?.identifier ?? UTType.movie.identifier
                info.contentLength = span.size
                info.isByteRangeAccessSupported = true
            }
            guard let data else { return }
            if span.data.isEmpty {
                if offset >= span.size { return }
                throw CoreError(code: "incomplete_video", message: String(localized: "Could not load this video."))
            }
            data.respond(with: span.data)
            offset += Int64(span.data.count)
            if offset >= span.size || (!data.requestsAllDataToEndOfResource && offset >= end) { return }
            // Yield between unbounded read-to-end chunks so AVFoundation cancellation stops prefetch promptly.
            if data.requestsAllDataToEndOfResource { await Task.yield() }
        } while !request.isCancelled
    }

    private struct Span: Sendable { let data: Data; let size: Int64 }

    @concurrent nonisolated private static func read(core: any CoreAPI, source: CoreJSON, offset: Int64, length: Int) async throws -> Span {
        let answer = try await core.object("files.readRange", ["source": source.value ?? [:], "offset": offset, "length": length])
        guard let bytes = CoreBytes.read(answer["bytes"]), let size = answer["size"] as? NSNumber else {
            throw CoreError(code: "invalid_video", message: String(localized: "Could not load this video."))
        }
        return Span(data: bytes, size: size.int64Value)
    }
}

/// Persistent, account-isolated, bounded LRU JPEG cache for extracted video covers.
/// Mirrors Android's `VideoCovers` disk cache so cold starts and `NSCache` evictions never re-stream videos just to
/// draw a thumbnail, while `retainAccounts(_:)` purges signed-out accounts' thumbnails immediately.
actor VideoCoverCache {
    static let defaultMaxBytes: Int64 = 32 * 1024 * 1024
    static let defaultMaxFiles = 256
    private static let maxDecodePixel = 640

    let root: URL
    private let maxBytes: Int64
    private let maxFiles: Int
    private var allowedAccounts: Set<String>?
    private var retainGeneration = 0

    init(root: URL, maxBytes: Int64 = defaultMaxBytes, maxFiles: Int = defaultMaxFiles) {
        self.root = root
        self.maxBytes = maxBytes
        self.maxFiles = maxFiles
    }

    static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    nonisolated func accountDirectory(for accountID: String) -> URL {
        root.appendingPathComponent(Self.digest(accountID), isDirectory: true)
    }

    nonisolated func fileURL(accountID: String, cacheKey: String) -> URL {
        accountDirectory(for: accountID).appendingPathComponent(Self.digest(cacheKey) + ".jpg", isDirectory: false)
    }

    func load(accountID: String, cacheKey: String) -> UIImage? {
        guard !accountID.isEmpty, !cacheKey.isEmpty else { return nil }
        if let allowedAccounts, !allowedAccounts.contains(accountID) { return nil }
        let url = fileURL(accountID: accountID, cacheKey: cacheKey)
        let fm = FileManager.default
        guard fm.fileExists(atPath: url.path) else { return nil }
        guard let data = try? Data(contentsOf: url, options: .mappedIfSafe), !data.isEmpty,
              let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              let cgImage = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceThumbnailMaxPixelSize: Self.maxDecodePixel,
              ] as CFDictionary) else {
            try? fm.removeItem(at: url)
            return nil
        }
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
        return UIImage(cgImage: cgImage)
    }

    func store(image: UIImage, accountID: String, cacheKey: String) {
        guard !accountID.isEmpty, !cacheKey.isEmpty else { return }
        if let allowedAccounts, !allowedAccounts.contains(accountID) { return }
        guard let data = image.jpegData(compressionQuality: 0.82), !data.isEmpty else { return }
        let fm = FileManager.default
        let dir = accountDirectory(for: accountID)
        do {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true)
            let url = fileURL(accountID: accountID, cacheKey: cacheKey)
            try data.write(to: url, options: .atomic)
            prune(directory: dir)
        } catch {
            // Disk cache is best-effort; never fail preview rendering on storage errors.
        }
    }

    /// Keeps only the given signed-in / kept account directories, establishes an in-actor allowlist fence so
    /// delayed writes for signed-out accounts cannot resurrect directories, and ignores older out-of-order generations.
    func retainAccounts(_ accountIDs: Set<String>, generation: Int = 0) {
        guard generation >= retainGeneration else { return }
        retainGeneration = generation
        let validIDs = Set(accountIDs.filter { !$0.isEmpty })
        allowedAccounts = validIDs
        let fm = FileManager.default
        guard let children = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return }
        let kept = Set(validIDs.map(Self.digest))
        for child in children where !kept.contains(child.lastPathComponent) {
            try? fm.removeItem(at: child)
        }
    }

    private func prune(directory: URL) {
        let fm = FileManager.default
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey, .contentModificationDateKey]
        guard let urls = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles]) else {
            return
        }
        struct Entry { let url: URL; let size: Int64; let modified: Date }
        var entries: [Entry] = []
        var totalBytes: Int64 = 0
        for url in urls where url.pathExtension == "jpg" {
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { continue }
            let size = Int64(values.fileSize ?? 0)
            totalBytes += size
            entries.append(Entry(url: url, size: size, modified: values.contentModificationDate ?? .distantPast))
        }
        guard entries.count > maxFiles || totalBytes > maxBytes else { return }
        entries.sort { $0.modified < $1.modified }
        var count = entries.count
        for entry in entries {
            guard count > maxFiles || totalBytes > maxBytes else { break }
            try? fm.removeItem(at: entry.url)
            count -= 1
            totalBytes -= entry.size
        }
    }
}
