import SwiftUI
import UIKit
import os

struct ChatMediaContext {
    let gallery: ChatMediaGallery
    let store: CommaStore
    let group: String
    let conversation: String

    func item(message: ChatItem, position: Int, attachment: ChatAttachment) -> ChatMediaItem? {
        ChatMediaItem(messageID: message.id, position: position, attachment: attachment, group: group, conversation: conversation)
    }
}

extension EnvironmentValues {
    @Entry var chatMedia: ChatMediaContext? = nil
}

/// Media presentation for one conversation and account. UIKit owns zoom and interactive dismissal.
@MainActor @Observable final class ChatMediaGallery {
    var returnMessageID: String?
    /// Bumped per `item.cacheKey` when a video cover is backfilled (e.g. from `ChatMediaPage` playback), so visible
    /// timeline tiles pick up the cached cover immediately without polling.
    private(set) var coverVersions: [String: Int] = [:]
    @ObservationIgnored var items: [ChatMediaItem] = []
    @ObservationIgnored var open: ((ChatMediaItem, UIImage?) -> Void)?
    @ObservationIgnored private var viewerPageHandlers: [String: (String) -> Void] = [:]
    @ObservationIgnored private var sources: [String: NSHashTable<UIImageView>] = [:]
    @ObservationIgnored private let thumbnails = NSCache<NSString, UIImage>()
    @ObservationIgnored private let fullImages = NSCache<NSString, UIImage>()
    @ObservationIgnored private let reads = ChatMediaReads()
    @ObservationIgnored private let videoReads = ChatMediaReads()
    @ObservationIgnored private var inFlightLoads: [LoadKey: SharedLoad] = [:]
    /// Videos proven unplayable on this device (e.g. VP9-in-MP4), cached to avoid repeated downloads on scroll/tap.
    @ObservationIgnored private var unsupportedVideos: Set<String> = []
    @ObservationIgnored private var unsupportedVideoOrder: [String] = []
    @ObservationIgnored private var boundary: Int?
    private static let maxUnsupportedEntries = 256
    private static let log = Logger(subsystem: "surf.comma.ios", category: "chat-media")

    private struct LoadKey: Hashable {
        let cacheKey: String
        let full: Bool
    }

    @MainActor private final class SharedLoad {
        var task: Task<Void, Never>?
        var waiters: [UUID: CheckedContinuation<UIImage, any Error>] = [:]
        var result: Result<UIImage, any Error>?
    }

    init() {
        thumbnails.totalCostLimit = 24 * 1024 * 1024
        fullImages.totalCostLimit = 48 * 1024 * 1024
    }

    func register(_ view: UIImageView, id: String) {
        let views = sources[id] ?? NSHashTable.weakObjects()
        views.add(view)
        sources[id] = views
    }

    func unregister(_ view: UIImageView, id: String) {
        sources[id]?.remove(view)
        if sources[id]?.allObjects.isEmpty == true { sources[id] = nil }
    }

    func registerViewerSync(messageID: String, handler: @escaping (String) -> Void) {
        viewerPageHandlers[messageID] = handler
    }

    func unregisterViewerSync(messageID: String) {
        viewerPageHandlers[messageID] = nil
    }

    func notifyViewerPageChanged(item: ChatMediaItem) {
        viewerPageHandlers[item.messageID]?(item.id)
    }

    func source(for id: String) -> UIImageView? {
        sources[id]?.allObjects.last { view in
            guard let window = view.window else { return false }
            var ancestor: UIView? = view
            while let current = ancestor {
                if current.isHidden || current.alpha < 0.01 { return false }
                ancestor = current.superview
            }
            return view.convert(view.bounds, to: window).intersects(window.bounds)
        }
    }

    func cached(_ item: ChatMediaItem, full: Bool) -> UIImage? {
        (full ? fullImages : thumbnails).object(forKey: item.cacheKey as NSString)
    }

    func inFlightWaiterCount(for item: ChatMediaItem, full: Bool = false) -> Int {
        inFlightLoads[LoadKey(cacheKey: item.cacheKey, full: full)]?.waiters.count ?? 0
    }

    func isUnsupportedVideo(_ item: ChatMediaItem) -> Bool {
        unsupportedVideos.contains(item.cacheKey)
    }

    func markUnsupportedVideo(_ item: ChatMediaItem) {
        let key = item.cacheKey
        guard !unsupportedVideos.contains(key) else { return }
        while unsupportedVideos.count >= Self.maxUnsupportedEntries, !unsupportedVideoOrder.isEmpty {
            let oldest = unsupportedVideoOrder.removeFirst()
            unsupportedVideos.remove(oldest)
        }
        unsupportedVideos.insert(key)
        unsupportedVideoOrder.append(key)
    }

    func clearUnsupportedVideo(_ item: ChatMediaItem) {
        let key = item.cacheKey
        guard unsupportedVideos.remove(key) != nil else { return }
        unsupportedVideoOrder.removeAll { $0 == key }
    }

    /// Stores a video cover in memory and (optionally) the account-isolated disk cache, notifying timeline thumbnails to refresh.
    func storeVideoCover(_ image: UIImage, for item: ChatMediaItem, store: CommaStore, boundary current: Int,
                         persistToDisk: Bool = true) async {
        guard item.isVideo, store.isCurrent(current), let accountID = store.session?.user.id else { return }
        if boundary == nil { boundary = current }
        guard boundary == current else { return }
        let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
        thumbnails.setObject(image, forKey: item.cacheKey as NSString, cost: cost)
        coverVersions[item.cacheKey, default: 0] &+= 1
        if persistToDisk, let videoCovers = store.videoCovers {
            await videoCovers.store(image: image, accountID: accountID, cacheKey: item.cacheKey)
        }
    }

    func video(_ item: ChatMediaItem, store: CommaStore) throws -> ChatVideoAsset {
        if boundary == nil { boundary = store.boundaryToken }
        guard boundary == store.boundaryToken, store.session != nil else { throw CancellationError() }
        let current = store.boundaryToken
        return ChatVideoAsset(core: store.core, source: item.source, mediaType: item.mediaType, reads: videoReads) { [weak store] in
            store?.isCurrent(current) == true && store?.session != nil
        }
    }

    func prepareVideo(_ item: ChatMediaItem, store: CommaStore, preferDirect: Bool = true) async throws -> ChatVideoAsset {
        if boundary == nil { boundary = store.boundaryToken }
        guard boundary == store.boundaryToken, store.session != nil else { throw CancellationError() }
        let current = store.boundaryToken
        return try await ChatVideoAsset.prepare(core: store.core, source: item.source, mediaType: item.mediaType,
                                                reads: videoReads, preferDirect: preferDirect) { [weak store] in
            store?.isCurrent(current) == true && store?.session != nil
        }
    }

    /// Each visible tile or adjacent page has one deadline. There is no retry timer or per-item polling.
    func image(_ item: ChatMediaItem, full: Bool, store: CommaStore, timeout: Duration = .seconds(30)) async throws -> UIImage {
        do {
            return try await withThrowingTaskGroup(of: UIImage.self) { group in
                group.addTask { try await self.sharedReadImage(item, full: full, store: store) }
                group.addTask {
                    try await Task.sleep(for: timeout)
                    throw CoreError(code: "preview_timeout", message: String(localized: "The preview took too long to load."))
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        } catch {
            if !Task.isCancelled, !(error is CancellationError) {
                let code = (error as? CoreError)?.code ?? (error as NSError).domain
                let status = (error as? CoreError)?.status ?? (error as NSError).code
                Self.log.error("Media preview failed: video=\(item.isVideo), code=\(code, privacy: .public), status=\(status)")
            }
            throw error
        }
    }

    /// Coalesces concurrent loads for the same `(cacheKey, full)` into a single extraction while preserving
    /// independent per-caller cancellation (the shared task cancels only when its last waiter leaves).
    private func sharedReadImage(_ item: ChatMediaItem, full: Bool, store: CommaStore) async throws -> UIImage {
        try Task.checkCancellation()
        if boundary == nil { boundary = store.boundaryToken }
        guard boundary == store.boundaryToken, store.session != nil else { throw CancellationError() }
        if let image = cached(item, full: full) { return image }
        if item.isVideo, unsupportedVideos.contains(item.cacheKey) {
            throw CoreError(code: "unsupported_video_format",
                            message: String(localized: "This video format isn’t supported on this device."))
        }
        let key = LoadKey(cacheKey: item.cacheKey, full: full)
        let entry: SharedLoad
        if let existing = inFlightLoads[key], existing.result == nil {
            entry = existing
        } else {
            let created = SharedLoad()
            inFlightLoads[key] = created
            created.task = Task { @MainActor [weak self, created] in
                let result: Result<UIImage, any Error>
                if let self {
                    do {
                        result = .success(try await self.readImage(item, full: full, store: store))
                    } catch {
                        result = .failure(error)
                    }
                    if self.inFlightLoads[key] === created {
                        self.inFlightLoads.removeValue(forKey: key)
                    }
                } else {
                    result = .failure(CancellationError())
                }
                created.result = result
                let pending = Array(created.waiters.values)
                created.waiters.removeAll()
                for continuation in pending {
                    continuation.resume(with: result)
                }
            }
            entry = created
        }
        let waiterID = UUID()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    if entry.waiters.isEmpty, entry.result == nil {
                        entry.result = .failure(CancellationError())
                        entry.task?.cancel()
                        if self.inFlightLoads[key] === entry {
                            self.inFlightLoads.removeValue(forKey: key)
                        }
                    }
                    return
                }
                if let result = entry.result {
                    continuation.resume(with: result)
                    return
                }
                entry.waiters[waiterID] = continuation
            }
        } onCancel: {
            Task { @MainActor [weak self, entry] in
                guard let continuation = entry.waiters.removeValue(forKey: waiterID) else { return }
                continuation.resume(throwing: CancellationError())
                if entry.waiters.isEmpty, entry.result == nil {
                    entry.result = .failure(CancellationError())
                    entry.task?.cancel()
                    if self?.inFlightLoads[key] === entry {
                        self?.inFlightLoads.removeValue(forKey: key)
                    }
                }
            }
        }
    }

    private func readImage(_ item: ChatMediaItem, full: Bool, store: CommaStore) async throws -> UIImage {
        if boundary == nil { boundary = store.boundaryToken }
        guard boundary == store.boundaryToken, let accountID = store.session?.user.id else { throw CancellationError() }
        if let image = cached(item, full: full) { return image }
        if item.isVideo, unsupportedVideos.contains(item.cacheKey) {
            throw CoreError(code: "unsupported_video_format",
                            message: String(localized: "This video format isn’t supported on this device."))
        }
        let currentBoundary = store.boundaryToken
        if item.isVideo, !full, let videoCovers = store.videoCovers,
           let diskCover = await videoCovers.load(accountID: accountID, cacheKey: item.cacheKey) {
            try Task.checkCancellation()
            guard store.isCurrent(currentBoundary), store.session?.user.id == accountID else { throw CancellationError() }
            let cost = diskCover.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            thumbnails.setObject(diskCover, forKey: item.cacheKey as NSString, cost: cost)
            return diskCover
        }
        try await reads.acquire()
        let image: UIImage
        do {
            try Task.checkCancellation()
            guard store.isCurrent(currentBoundary), store.session?.user.id == accountID else { throw CancellationError() }
            if let existing = cached(item, full: full) { await reads.release(); return existing }
            let source = item.source.value as? [String: Any] ?? [:]
            let maxPixel = full ? 2_048 : 640
            if item.isVideo {
                let direct = try await prepareVideo(item, store: store, preferDirect: true)
                do {
                    defer { direct.close() }
                    image = try await direct.cover(maxPixel: maxPixel)
                } catch {
                    if ChatVideoAsset.isUnsupportedFormat(error, fromDirectURL: direct.isDirectURL) {
                        markUnsupportedVideo(item)
                        throw CoreError(code: "unsupported_video_format",
                                        message: String(localized: "This video format isn’t supported on this device."))
                    }
                    // If a direct signed URL failed for a transport/expiry reason, fall back once via Core range reads.
                    guard direct.isDirectURL, !Task.isCancelled, !(error is CancellationError) else { throw error }
                    let fallback = try video(item, store: store)
                    defer { fallback.close() }
                    do {
                        image = try await fallback.cover(maxPixel: maxPixel)
                    } catch {
                        if ChatVideoAsset.isUnsupportedFormat(error, fromDirectURL: false) {
                            markUnsupportedVideo(item)
                            throw CoreError(code: "unsupported_video_format",
                                            message: String(localized: "This video format isn’t supported on this device."))
                        }
                        throw error
                    }
                }
            } else {
                let answer = try await store.core.object("files.read", source)
                guard let data = CoreBytes.read(answer["bytes"]) else {
                    throw CoreError(code: "invalid_image", message: String(localized: "That photo couldn’t be read."))
                }
                image = try await ChatImageDecode.image(data: data, maxPixel: maxPixel)
            }
            try Task.checkCancellation()
            guard store.isCurrent(currentBoundary), store.session?.user.id == accountID else { throw CancellationError() }
            let cost = image.cgImage.map { $0.bytesPerRow * $0.height } ?? 0
            (full ? fullImages : thumbnails).setObject(image, forKey: item.cacheKey as NSString, cost: cost)
            await reads.release()
        } catch {
            await reads.release()
            throw error
        }
        if item.isVideo, !full, let videoCovers = store.videoCovers,
           store.isCurrent(currentBoundary), store.session?.user.id == accountID {
            await videoCovers.store(image: image, accountID: accountID, cacheKey: item.cacheKey)
        }
        return image
    }
}

/// The design system's image attachment tile, with its source view retained weakly for the return transition.
struct ChatMediaThumbnail: View {
    let item: ChatMediaItem
    let context: ChatMediaContext
    let openFile: () -> Void
    @State private var image: UIImage?
    @State private var visible = false
    @State private var failed = false
    @State private var attempt = 0

    var body: some View {
        Group {
            Button {
                if item.isVideo || image != nil { context.gallery.open?(item, image) }
                // A tap on a loading tile leaves its read running.
                else if failed { if item.attachment.index != nil { openFile() } else { attempt += 1 } }
            } label: {
                ZStack {
                    CommaTheme.imagePlaceholder
                    ChatMediaSourceView(image: image, id: item.id, gallery: context.gallery)
                    if image == nil, failed {
                        VStack(spacing: CommaTheme.imageSpacing) {
                            CentralIcon(item.isVideo ? "central-play" : "central-file-bend", size: CommaTheme.mediaPlayIcon)
                            Text(item.attachment.name)
                                .font(.caption2)
                                .lineLimit(2)
                                .truncationMode(.tail)
                                .multilineTextAlignment(.center)
                        }
                        .foregroundStyle(CommaTheme.textSecondary)
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                        .padding(CommaTheme.imageSpacing)
                        .background(CommaTheme.bgSecondary)
                        .overlay(RoundedRectangle(cornerRadius: CommaTheme.imageRadius, style: .continuous)
                            .strokeBorder(CommaTheme.borderPrimary))
                    } else if item.isVideo {
                        CentralIcon("central-play", size: CommaTheme.mediaPlayIcon)
                            .foregroundStyle(CommaTheme.imageViewerForeground)
                            .frame(width: CommaTheme.imageViewerControl, height: CommaTheme.imageViewerControl)
                            .background(.ultraThinMaterial, in: Circle())
                            .environment(\.colorScheme, .dark)
                    } else if image == nil { ProgressView() }
                }
                .frame(width: CommaTheme.imageTileSide, height: CommaTheme.imageTileSide)
                .clipShape(RoundedRectangle(cornerRadius: CommaTheme.imageRadius, style: .continuous))
            }
            // The transition itself owns the source's scale; press scaling would change its starting frame.
            .buttonStyle(.plain)
            .accessibilityLabel(Text(item.attachment.name))
            .accessibilityHint(item.isVideo ? Text("Play video") : (failed ? (item.attachment.index != nil ? Text("Open file") : Text("Retry")) : Text("Open image")))
            .accessibilityIdentifier("chat-image-" + item.id)
            .accessibilityValue(image == nil ? (failed ? Text("Image unavailable") : Text("Loading image")) : Text("Image loaded"))
            .onScrollVisibilityChange(threshold: 0.01) { visible = $0 }
            .onChange(of: context.gallery.coverVersions[item.cacheKey]) { _, _ in
                guard visible, let cached = context.gallery.cached(item, full: false) else { return }
                image = cached
                failed = false
            }
            .task(id: "\(visible):\(attempt)") {
                guard visible else { image = nil; return }
                failed = false
                do { image = try await context.gallery.image(item, full: false, store: context.store) }
                catch is CancellationError {} catch { if !Task.isCancelled, image == nil { failed = true } }
            }
            .contextMenu {
                if image == nil {
                    Button("Retry") {
                        if item.isVideo { context.gallery.clearUnsupportedVideo(item) }
                        attempt += 1
                    }
                }
                if item.attachment.index != nil { Button("Open file", action: openFile) }
            }
        }
    }
}

struct ChatMediaSourceView: UIViewRepresentable {
    let image: UIImage?
    let id: String
    let gallery: ChatMediaGallery
    var cornerRadius: CGFloat = CommaTheme.imageRadius
    var registerSource: Bool = true

    func makeUIView(context: Context) -> UIImageView {
        let view = UIImageView()
        view.contentMode = .scaleAspectFill
        view.clipsToBounds = true
        view.layer.cornerRadius = cornerRadius
        view.layer.cornerCurve = .continuous
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .vertical)
        if registerSource {
            gallery.register(view, id: id)
            context.coordinator.registered = true
        }
        return view
    }

    func updateUIView(_ view: UIImageView, context: Context) {
        view.image = image
        view.layer.cornerRadius = cornerRadius
        if context.coordinator.id != id {
            if context.coordinator.registered {
                gallery.unregister(view, id: context.coordinator.id)
                context.coordinator.registered = false
            }
            context.coordinator.id = id
        }
        if registerSource && !context.coordinator.registered {
            gallery.register(view, id: id)
            context.coordinator.registered = true
        } else if !registerSource && context.coordinator.registered {
            gallery.unregister(view, id: id)
            context.coordinator.registered = false
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UIImageView, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? CommaTheme.imageTileSide, height: proposal.height ?? CommaTheme.imageTileSide)
    }
    func makeCoordinator() -> Coordinator { Coordinator(gallery: gallery, id: id) }
    static func dismantleUIView(_ view: UIImageView, coordinator: Coordinator) {
        if coordinator.registered {
            coordinator.gallery.unregister(view, id: coordinator.id)
            coordinator.registered = false
        }
    }
    final class Coordinator {
        let gallery: ChatMediaGallery
        var id: String
        var registered = false
        init(gallery: ChatMediaGallery, id: String) { self.gallery = gallery; self.id = id }
    }
}
