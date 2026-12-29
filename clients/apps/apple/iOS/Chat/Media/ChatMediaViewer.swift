import SwiftUI
import UIKit
import AVKit

/// A UIKit presentation anchor keeps the viewer above the composer, Task dock and Router chrome.
struct ChatMediaPresentation: UIViewControllerRepresentable {
    let gallery: ChatMediaGallery
    let store: CommaStore

    func makeUIViewController(context: Context) -> ChatMediaPresenter { ChatMediaPresenter(gallery: gallery, store: store) }
    func updateUIViewController(_ controller: ChatMediaPresenter, context: Context) {}
    static func dismantleUIViewController(_ controller: ChatMediaPresenter, coordinator: Void) { controller.close() }
}

final class ChatMediaPresenter: UIViewController {
    let gallery: ChatMediaGallery
    let store: CommaStore
    private let boundary: Int
    private weak var viewer: ChatMediaViewer?

    init(gallery: ChatMediaGallery, store: CommaStore) {
        self.gallery = gallery; self.store = store; boundary = store.boundaryToken
        super.init(nibName: nil, bundle: nil)
        gallery.open = { [weak self] item, image in self?.open(item, image: image) }
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = UIView()
        view.isUserInteractionEnabled = false
    }

    private func open(_ item: ChatMediaItem, image: UIImage?) {
        guard view.window != nil, viewer?.navigationController?.presentingViewController == nil, store.isCurrent(boundary),
              let index = gallery.items.firstIndex(where: { $0.id == item.id }) else { return }
        let viewer = ChatMediaViewer(items: gallery.items, index: index, initialImage: image, gallery: gallery, store: store)
        self.viewer = viewer
        // A page change back to an earlier session's last message must still reveal its tile.
        gallery.returnMessageID = item.messageID
        gallery.notifyViewerPageChanged(item: item)
        let navigation = UINavigationController(rootViewController: viewer)
        let appearance = UINavigationBarAppearance()
        appearance.configureWithTransparentBackground()
        navigation.navigationBar.standardAppearance = appearance
        navigation.navigationBar.scrollEdgeAppearance = appearance
        navigation.navigationBar.compactAppearance = appearance
        navigation.navigationBar.tintColor = UIColor(CommaTheme.imageViewerForeground)
        navigation.overrideUserInterfaceStyle = .dark
        navigation.view.accessibilityViewIsModal = true
        // Keep the transcript mounted so a page change can reveal the current image's return tile.
        navigation.modalPresentationStyle = .overFullScreen
        if UIAccessibility.isReduceMotionEnabled {
            navigation.modalTransitionStyle = .crossDissolve
        } else {
            let options = UIViewController.Transition.ZoomOptions()
            options.alignmentRectProvider = { [weak viewer, weak navigation] _ in
                guard let viewer, let navigation else { return .null }
                return navigation.view.convert(viewer.imageFrame, from: viewer.view)
            }
            options.interactiveDismissShouldBegin = { [weak viewer] interaction in
                guard let viewer, viewer.currentPage?.scroll.zoomScale == 1, !viewer.paging else { return false }
                // Leave horizontal motion to the pager and zoomed-in motion to the image's scroll view.
                return interaction.velocity.dy > abs(interaction.velocity.dx)
            }
            navigation.preferredTransition = .zoom(options: options) { [weak viewer, weak gallery] _ in
                guard let viewer else { return nil }
                return gallery?.source(for: viewer.currentItem.id)
            }
        }
        present(navigation, animated: true)
    }

    func close() {
        gallery.open = nil
        if let viewer {
            viewer.cancelLoads()
            (viewer.navigationController ?? viewer).dismiss(animated: false)
        }
    }
}

/// The system zoom transition owns the interruptible, finger-tracked shrink and its velocity-aware finish/cancel.
/// UIPageViewController creates only the current page and its neighbours.
final class ChatMediaViewer: UIViewController, UIPageViewControllerDataSource, UIPageViewControllerDelegate, UIGestureRecognizerDelegate {
    let items: [ChatMediaItem]
    private(set) var index: Int
    let gallery: ChatMediaGallery
    let store: CommaStore
    private let initialImage: UIImage?
    private let pager = UIPageViewController(transitionStyle: .scroll, navigationOrientation: .horizontal)
    private let count = UILabel()
    private let footerCount = UILabel()
    private(set) var paging = false
    private var backgroundObserver: NSObjectProtocol?

    var currentItem: ChatMediaItem { items[index] }
    var currentPage: ChatMediaPage? { pager.viewControllers?.first as? ChatMediaPage }
    var imageFrame: CGRect {
        guard let image = currentPage?.imageView, !image.bounds.isEmpty else { return .null }
        return image.convert(image.bounds, to: view)
    }

    init(items: [ChatMediaItem], index: Int, initialImage: UIImage?, gallery: ChatMediaGallery, store: CommaStore) {
        self.items = items; self.index = index; self.initialImage = initialImage; self.gallery = gallery; self.store = store
        super.init(nibName: nil, bundle: nil)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = UIColor(CommaTheme.imageViewerBackground)
        view.accessibilityIdentifier = "chatImageViewer"
        pager.dataSource = self; pager.delegate = self
        addChild(pager)
        view.addSubview(pager.view)
        pager.didMove(toParent: self)
        pager.setViewControllers([page(at: index, initial: initialImage)], direction: .forward, animated: false)
        // A native image item keeps the system's Glass background and can move into Duo's vertical bar.
        let closeButton = UIBarButtonItem(systemItem: .close, primaryAction: UIAction { [weak self] _ in self?.closeViewer() })
        closeButton.accessibilityLabel = String(localized: "Close")
        closeButton.accessibilityIdentifier = "closeChatImageViewer"
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) { closeButton.axisBehavior = .verticalPreferred }
        #endif
        navigationItem.leftBarButtonItem = closeButton
        if #available(iOS 27.0, *) { navigationItem.navigationBarMinimization.minimizationBehavior = .never }
        for label in [count, footerCount] {
            label.font = .preferredFont(forTextStyle: .footnote)
            label.adjustsFontForContentSizeCategory = true
            label.textColor = UIColor(CommaTheme.imageViewerForeground)
            label.textAlignment = .center
            label.accessibilityIdentifier = "chatImagePosition"
        }
        footerCount.isHidden = true
        view.addSubview(footerCount)
        navigationItem.titleView = count
        pager.view.translatesAutoresizingMaskIntoConstraints = false
        let safe = view.safeAreaLayoutGuide
        NSLayoutConstraint.activate([
            pager.view.leadingAnchor.constraint(equalTo: safe.leadingAnchor),
            pager.view.trailingAnchor.constraint(equalTo: safe.trailingAnchor),
            pager.view.topAnchor.constraint(equalTo: view.topAnchor),
            pager.view.bottomAnchor.constraint(equalTo: view.bottomAnchor),
        ])
        updatePosition()
        // Reduce Motion uses a crossfade for presentation. Keep the same explicit downward close gesture.
        if UIAccessibility.isReduceMotionEnabled {
            let down = UISwipeGestureRecognizer(target: self, action: #selector(reducedMotionSwipe))
            down.direction = .down
            down.delegate = self
            view.addGestureRecognizer(down)
        }
    }

    override func accessibilityPerformEscape() -> Bool { closeViewer(); return true }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if backgroundObserver == nil {
            backgroundObserver = NotificationCenter.default.addObserver(forName: UIApplication.didEnterBackgroundNotification,
                                                                         object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.currentPage?.pauseVideo() }
            }
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if let backgroundObserver { NotificationCenter.default.removeObserver(backgroundObserver) }
        backgroundObserver = nil
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *), traitCollection.verticalBarEdge != .unspecified {
            // A title would retain an empty horizontal header above Duo's image content.
            if navigationItem.titleView != nil { navigationItem.titleView = nil }
            footerCount.isHidden = items.count == 1
            let size = footerCount.intrinsicContentSize
            let room = view.safeAreaLayoutGuide.layoutFrame
            footerCount.frame = CGRect(x: room.midX - size.width / 2, y: room.maxY - CommaTheme.imageViewerControl,
                                 width: size.width, height: CommaTheme.imageViewerControl)
            return
        }
        #endif
        footerCount.isHidden = true
        if navigationItem.titleView !== count { navigationItem.titleView = count }
    }

    @objc func closeViewer() { (navigationController ?? self).dismiss(animated: true) }

    func goToPage(index target: Int, animated: Bool) {
        guard target >= 0, target < items.count, target != index else { return }
        let direction: UIPageViewController.NavigationDirection = target > index ? .forward : .reverse
        let nextPage = page(at: target)
        paging = true
        pager.setViewControllers([nextPage], direction: direction, animated: animated) { [weak self] completed in
            guard let self else { return }
            self.paging = false
            guard completed else { return }
            self.index = target
            self.updatePosition()
            self.gallery.returnMessageID = self.currentItem.messageID
            self.gallery.notifyViewerPageChanged(item: self.currentItem)
        }
    }

    @objc private func reducedMotionSwipe() {
        if currentPage?.scroll.zoomScale == 1, !paging { closeViewer() }
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer,
                           shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
        // The page's scroll recognizer must not consume the reduced-motion downward swipe.
        gestureRecognizer is UISwipeGestureRecognizer
    }

    func cancelLoads() { pager.children.compactMap { $0 as? ChatMediaPage }.forEach { $0.cancelLoad() } }

    private func page(at index: Int, initial: UIImage? = nil) -> ChatMediaPage {
        ChatMediaPage(item: items[index], index: index, initial: initial, gallery: gallery, store: store)
    }

    func pageViewController(_ pageViewController: UIPageViewController, viewControllerBefore controller: UIViewController) -> UIViewController? {
        guard let page = controller as? ChatMediaPage, page.index > 0 else { return nil }
        return self.page(at: page.index - 1)
    }
    func pageViewController(_ pageViewController: UIPageViewController, viewControllerAfter controller: UIViewController) -> UIViewController? {
        guard let page = controller as? ChatMediaPage, page.index + 1 < items.count else { return nil }
        return self.page(at: page.index + 1)
    }
    func pageViewController(_ pageViewController: UIPageViewController, willTransitionTo pendingViewControllers: [UIViewController]) {
        paging = true
    }
    func pageViewController(_ pageViewController: UIPageViewController, didFinishAnimating finished: Bool,
                            previousViewControllers: [UIViewController], transitionCompleted completed: Bool) {
        paging = false
        guard completed, let page = currentPage else { return }
        index = page.index
        updatePosition()
        gallery.returnMessageID = currentItem.messageID
        gallery.notifyViewerPageChanged(item: currentItem)
    }

    private func updatePosition() {
        for label in [count, footerCount] {
            label.text = "\(index + 1) / \(items.count)"
            label.accessibilityLabel = label.text
            label.sizeToFit()
        }
        count.isHidden = items.count == 1
    }
}

final class ChatMediaPage: UIViewController, UIScrollViewDelegate, @preconcurrency AVPlayerViewControllerDelegate {
    let item: ChatMediaItem
    let index: Int
    let scroll = UIScrollView()
    let imageView = UIImageView()
    private let gallery: ChatMediaGallery
    private let store: CommaStore
    private var load: Task<Void, Never>?
    private var videoPrepare: Task<Void, Never>?
    private var coverBackfill: Task<Void, Never>?
    private var downloadTask: Task<Void, Never>?
    private let failureStack = UIStackView()
    private let failureLabel = UILabel()
    private let openFileButton = UIButton(type: .system)
    private let retry = UIButton(type: .system)
    private let progress = UIActivityIndicatorView(style: .medium)
    private var laidOutSize = CGSize.zero
    private var loadID = UUID()
    private var video: ChatVideoAsset?
    private var videoController: AVPlayerViewController?
    private var readyObservation: NSKeyValueObservation?
    private var failureObservation: NSKeyValueObservation?
    private var shouldResumePlayback = true
    private var systemFullscreen = false
    private var fellBackFromDirect = false

    init(item: ChatMediaItem, index: Int, initial: UIImage?, gallery: ChatMediaGallery, store: CommaStore) {
        self.item = item; self.index = index; self.gallery = gallery; self.store = store
        super.init(nibName: nil, bundle: nil)
        imageView.image = initial ?? gallery.cached(item, full: true) ?? gallery.cached(item, full: false)
    }
    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        scroll.delegate = self
        scroll.minimumZoomScale = 1; scroll.maximumZoomScale = item.isVideo ? 1 : 4
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.showsHorizontalScrollIndicator = false; scroll.showsVerticalScrollIndicator = false
        imageView.contentMode = .scaleAspectFit
        imageView.isAccessibilityElement = true
        imageView.accessibilityLabel = item.attachment.name
        imageView.accessibilityIdentifier = "chatPreviewImage-" + item.id
        view.addSubview(scroll); scroll.addSubview(imageView)
        failureStack.axis = .vertical
        failureStack.alignment = .center
        failureStack.spacing = 12
        failureStack.isHidden = true
        failureLabel.font = .preferredFont(forTextStyle: .callout)
        failureLabel.textColor = UIColor(CommaTheme.imageViewerForeground).withAlphaComponent(0.85)
        failureLabel.textAlignment = .center
        failureLabel.numberOfLines = 0
        failureLabel.isHidden = true
        var openConfig = UIButton.Configuration.tinted()
        openConfig.title = String(localized: "Save or share…")
        openConfig.baseForegroundColor = UIColor(CommaTheme.imageViewerForeground)
        openConfig.baseBackgroundColor = UIColor(CommaTheme.imageViewerForeground).withAlphaComponent(0.22)
        openConfig.cornerStyle = .capsule
        openConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 20, bottom: 10, trailing: 20)
        openFileButton.configuration = openConfig
        openFileButton.addTarget(self, action: #selector(saveOrOpenVideo), for: .touchUpInside)
        openFileButton.accessibilityIdentifier = "chatMediaOpenFile"
        openFileButton.isHidden = true
        retry.setTitle(String(localized: "Retry"), for: .normal)
        retry.tintColor = UIColor(CommaTheme.imageViewerForeground)
        retry.addTarget(self, action: #selector(retryContent), for: .touchUpInside)
        retry.accessibilityIdentifier = "chatMediaRetry"
        failureStack.addArrangedSubview(failureLabel)
        failureStack.addArrangedSubview(openFileButton)
        failureStack.addArrangedSubview(retry)
        view.addSubview(failureStack); view.addSubview(progress)
        progress.color = UIColor(CommaTheme.imageViewerForeground)
        if !item.isVideo {
            let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
            doubleTap.numberOfTapsRequired = 2
            scroll.addGestureRecognizer(doubleTap)
            readImage()
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if laidOutSize != view.bounds.size {
            laidOutSize = view.bounds.size
            scroll.zoomScale = 1
            scroll.frame = view.bounds
            layoutImage()
        }
        let maxFailureWidth = min(max(view.bounds.width - 48, 120), 320)
        failureLabel.preferredMaxLayoutWidth = maxFailureWidth
        let fit = failureStack.systemLayoutSizeFitting(
            CGSize(width: maxFailureWidth, height: UIView.layoutFittingCompressedSize.height),
            withHorizontalFittingPriority: .fittingSizeLevel,
            verticalFittingPriority: .fittingSizeLevel
        )
        failureStack.frame = CGRect(
            x: (view.bounds.width - fit.width) / 2,
            y: (view.bounds.height - fit.height) / 2,
            width: fit.width,
            height: fit.height
        )
        progress.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        if !systemFullscreen { videoController?.view.frame = view.bounds }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if !systemFullscreen { pauseVideo() }
    }
    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if !systemFullscreen { cancelLoad() }
    }
    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        if item.isVideo {
            startVideo()
            if shouldResumePlayback { videoController?.player?.play() }
        }
    }
    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        if !item.isVideo, load == nil, gallery.cached(item, full: true) == nil { readImage() }
    }

    @objc private func retryContent() {
        if item.isVideo {
            gallery.clearUnsupportedVideo(item)
            fellBackFromDirect = false
            stopVideo()
            shouldResumePlayback = true
            startVideo()
        } else {
            readImage()
        }
    }

    private func hideFailure() {
        failureStack.isHidden = true
        failureLabel.isHidden = true
        openFileButton.isHidden = true
    }

    private func showFailure(message: String? = nil, showOpenFile: Bool = false) {
        failureLabel.text = message
        failureLabel.isHidden = message == nil
        openFileButton.isHidden = !showOpenFile
        failureStack.isHidden = false
        view.setNeedsLayout()
    }

    @objc private func saveOrOpenVideo() {
        guard downloadTask == nil, item.source.value is [String: Any] else { return }
        var config = openFileButton.configuration
        config?.showsActivityIndicator = true
        openFileButton.configuration = config
        openFileButton.isEnabled = false
        downloadTask = Task { [weak self, store, item] in
            defer {
                if let self {
                    var done = self.openFileButton.configuration
                    done?.showsActivityIndicator = false
                    self.openFileButton.configuration = done
                    self.openFileButton.isEnabled = true
                    self.downloadTask = nil
                }
            }
            guard let source = item.source.value as? [String: Any] else { return }
            do {
                let path = try await AttachmentDownload.path(core: store.core, source: source, name: item.attachment.name)
                guard !Task.isCancelled, let self, self.view.window != nil, self.presentedViewController == nil,
                      let file = store.downloadedFile(path) else { return }
                let activity = UIActivityViewController(activityItems: [file], applicationActivities: nil)
                let usePopover = self.traitCollection.horizontalSizeClass == .regular
                    && self.traitCollection.verticalSizeClass != .compact
                let container = VideoActivitySheetContainer(activity: activity, style: usePopover ? .popover : .pageSheet)
                if let sheet = container.sheetPresentationController {
                    sheet.detents = [.medium(), .large()]
                    sheet.prefersScrollingExpandsWhenScrolledToEdge = true
                }
                if let popover = container.popoverPresentationController {
                    popover.sourceView = self.openFileButton
                    popover.sourceRect = self.openFileButton.bounds
                }
                activity.completionWithItemsHandler = { [weak container] _, _, _, _ in
                    Task { @MainActor [weak container] in
                        guard let container, container.presentingViewController != nil, !container.isBeingDismissed else { return }
                        container.dismiss(animated: true)
                    }
                }
                self.present(container, animated: true)
            } catch is CancellationError {
            } catch {
                guard !Task.isCancelled, let self else { return }
                self.showFailure(message: error.localizedDescription, showOpenFile: true)
            }
        }
    }

    @objc private func readImage() {
        guard load == nil else { return }
        hideFailure()
        if imageView.image == nil { progress.startAnimating() }
        let id = UUID()
        loadID = id
        load = Task { [weak self, gallery, store, item] in
            do {
                let image = try await gallery.image(item, full: true, store: store)
                guard !Task.isCancelled, let self else { return }
                // Keep the exact thumbnail through the opening transition, then replace its pixels in place.
                if let transition = self.transitionCoordinator, transition.isAnimated {
                    await withCheckedContinuation { continuation in
                        transition.animate(alongsideTransition: nil) { _ in continuation.resume() }
                    }
                }
                guard !Task.isCancelled else { return }
                self.imageView.image = image
                self.layoutImage()
            } catch {
                if !Task.isCancelled { self?.showFailure() }
            }
            if self?.loadID == id {
                self?.progress.stopAnimating()
                self?.load = nil
            }
        }
    }

    func cancelLoad() {
        load?.cancel(); load = nil
        downloadTask?.cancel(); downloadTask = nil
        stopVideo()
    }

    func pauseVideo() {
        guard let player = videoController?.player else { return }
        shouldResumePlayback = player.timeControlStatus != .paused
        player.pause()
    }

    private func startVideo(preferDirect: Bool = true) {
        guard videoController == nil, videoPrepare == nil else { return }
        if gallery.isUnsupportedVideo(item) {
            progress.stopAnimating()
            showFailure(message: String(localized: "This video format isn’t supported on this device."),
                        showOpenFile: item.source.value is [String: Any])
            return
        }
        hideFailure()
        if imageView.image == nil { progress.startAnimating() }
        videoPrepare = Task { [weak self, gallery, store, item] in
            do {
                let resource = try await gallery.prepareVideo(item, store: store, preferDirect: preferDirect)
                guard !Task.isCancelled, let self else { resource.close(); return }
                self.videoPrepare = nil
                self.attachVideo(resource)
            } catch is CancellationError {
                self?.videoPrepare = nil
            } catch {
                guard let self else { return }
                self.videoPrepare = nil
                self.progress.stopAnimating()
                self.handleVideoFailure(error, resource: nil)
            }
        }
    }

    private func attachVideo(_ resource: ChatVideoAsset) {
        video = resource
        let playerItem = AVPlayerItem(asset: resource.asset)
        playerItem.preferredForwardBufferDuration = 5
        let player = AVPlayer(playerItem: playerItem)
        player.audiovisualBackgroundPlaybackPolicy = .pauses
        let controller = AVPlayerViewController()
        controller.player = player
        controller.delegate = self
        controller.allowsPictureInPicturePlayback = false
        controller.updatesNowPlayingInfoCenter = false
        controller.view.accessibilityIdentifier = "chatVideoPlayer"
        controller.view.alpha = 0
        controller.view.frame = view.bounds
        videoController = controller
        addChild(controller)
        view.insertSubview(controller.view, belowSubview: failureStack)
        controller.didMove(toParent: self)
        readyObservation = controller.observe(\.isReadyForDisplay, options: [.initial, .new]) { [weak self, weak resource] _, _ in
            Task { @MainActor in
                guard let self, let resource, self.video === resource, self.videoController?.isReadyForDisplay == true else { return }
                self.videoController?.view.alpha = 1
                self.hideFailure()
                self.progress.stopAnimating()
                self.backfillVideoCover(from: resource)
            }
        }
        failureObservation = playerItem.observe(\.status, options: [.initial, .new]) { [weak self, weak resource] observed, _ in
            let status = observed.status
            let error = observed.error
            Task { @MainActor in
                guard let self, let resource, self.video === resource else { return }
                if status == .failed {
                    self.handleVideoFailure(error, resource: resource)
                } else if status == .readyToPlay {
                    // A container with an unplayable video track (e.g. VP9) alongside a playable audio track (AAC)
                    // can reach `.readyToPlay` without ever becoming `isReadyForDisplay`. Fail fast instead of
                    // spinning over audio-only playback.
                    let videoTracks = (try? await resource.asset.loadTracks(withMediaType: .video)) ?? []
                    guard self.video === resource, !videoTracks.isEmpty else { return }
                    var hasDecodableVideo = false
                    for track in videoTracks {
                        if (try? await track.load(.isDecodable)) == true {
                            hasDecodableVideo = true
                            break
                        }
                    }
                    guard self.video === resource else { return }
                    if !hasDecodableVideo {
                        self.handleVideoFailure(
                            CoreError(code: "unsupported_video_format",
                                      message: String(localized: "This video format isn’t supported on this device.")),
                            resource: resource
                        )
                    }
                }
            }
        }
        if shouldResumePlayback { player.play() }
    }

    private func handleVideoFailure(_ error: (any Error)?, resource: ChatVideoAsset?) {
        if let error, ChatVideoAsset.isUnsupportedFormat(error, fromDirectURL: resource?.isDirectURL == true) {
            gallery.markUnsupportedVideo(item)
            stopVideo()
            progress.stopAnimating()
            showFailure(message: String(localized: "This video format isn’t supported on this device."),
                        showOpenFile: item.source.value is [String: Any])
            return
        }
        // If direct signed-URL playback failed for a transport/expiry reason, fall back once via Core range reads.
        if resource?.isDirectURL == true, !fellBackFromDirect {
            fellBackFromDirect = true
            stopVideo()
            startVideo(preferDirect: false)
            return
        }
        stopVideo()
        progress.stopAnimating()
        showFailure(message: String(localized: "Could not load this video."),
                    showOpenFile: item.source.value is [String: Any])
    }

    /// Reuses an existing image, the account disk cache, or the already-open playback `AVURLAsset` to populate
    /// `imageView.image` (for accurate `.zoom` dismiss geometry) and backfill `gallery` + disk cache.
    private func backfillVideoCover(from resource: ChatVideoAsset) {
        guard coverBackfill == nil else { return }
        let needsPageImage = imageView.image == nil
        let needsGalleryCover = gallery.cached(item, full: false) == nil
        guard needsPageImage || needsGalleryCover else { return }
        if needsPageImage, let cached = gallery.cached(item, full: false) {
            imageView.image = cached
            layoutImage()
            return
        }
        let boundary = store.boundaryToken
        if let existing = imageView.image, needsGalleryCover {
            coverBackfill = Task { [weak self, weak resource] in
                defer { self?.coverBackfill = nil }
                guard let self, let resource, self.video === resource, self.store.isCurrent(boundary) else { return }
                await self.gallery.storeVideoCover(existing, for: self.item, store: self.store, boundary: boundary)
            }
            return
        }
        coverBackfill = Task { [weak self, weak resource] in
            defer { self?.coverBackfill = nil }
            guard let self, let resource, self.video === resource, self.store.isCurrent(boundary) else { return }
            let diskCover: UIImage?
            if let accountID = self.store.session?.user.id, let videoCovers = self.store.videoCovers {
                diskCover = await videoCovers.load(accountID: accountID, cacheKey: self.item.cacheKey)
            } else {
                diskCover = nil
            }
            guard !Task.isCancelled, self.video === resource, self.store.isCurrent(boundary) else { return }
            let cover: UIImage
            let persistToDisk: Bool
            if let diskCover {
                cover = diskCover
                persistToDisk = false
            } else if let extracted = try? await resource.cover(maxPixel: 640, closeOnCancel: false) {
                cover = extracted
                persistToDisk = true
            } else {
                return
            }
            guard !Task.isCancelled, self.video === resource, self.store.isCurrent(boundary) else { return }
            if self.imageView.image == nil {
                self.imageView.image = cover
                self.layoutImage()
            }
            await self.gallery.storeVideoCover(cover, for: self.item, store: self.store, boundary: boundary,
                                               persistToDisk: persistToDisk)
        }
    }

    private func stopVideo() {
        videoPrepare?.cancel(); videoPrepare = nil
        coverBackfill?.cancel(); coverBackfill = nil
        readyObservation = nil; failureObservation = nil
        videoController?.player?.pause()
        videoController?.player?.replaceCurrentItem(with: nil)
        videoController?.willMove(toParent: nil)
        videoController?.view.removeFromSuperview()
        videoController?.removeFromParent()
        videoController = nil
        video?.close(); video = nil
    }

    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willBeginFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
        systemFullscreen = true
    }
    func playerViewController(_ playerViewController: AVPlayerViewController,
                              willEndFullScreenPresentationWithAnimationCoordinator coordinator: any UIViewControllerTransitionCoordinator) {
        coordinator.animate(alongsideTransition: nil) { [weak self] _ in self?.systemFullscreen = false }
    }

    private func layoutImage() {
        guard scroll.zoomScale == 1, !scroll.bounds.isEmpty else { return }
        let size: CGSize
        if let image = imageView.image {
            size = image.size
        } else if let width = item.attachment.width, let height = item.attachment.height, width > 0, height > 0 {
            size = CGSize(width: CGFloat(width), height: CGFloat(height))
        } else {
            size = item.isVideo ? scroll.bounds.size : CGSize(width: 4, height: 3)
        }
        let ratio = min(scroll.bounds.width / max(size.width, 1), scroll.bounds.height / max(size.height, 1))
        imageView.frame = CGRect(origin: .zero, size: CGSize(width: size.width * ratio, height: size.height * ratio))
        scroll.contentSize = imageView.bounds.size
        centerImage()
    }
    private func centerImage() {
        imageView.center = CGPoint(x: max(scroll.contentSize.width, scroll.bounds.width) / 2,
                                   y: max(scroll.contentSize.height, scroll.bounds.height) / 2)
    }
    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        if scroll.zoomScale > 1 { scroll.setZoomScale(1, animated: !UIAccessibility.isReduceMotionEnabled) }
        else {
            let point = gesture.location(in: imageView)
            let size = CGSize(width: scroll.bounds.width / 2, height: scroll.bounds.height / 2)
            scroll.zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                                  width: size.width, height: size.height), animated: !UIAccessibility.isReduceMotionEnabled)
        }
    }
}

/// Hosts `UIActivityViewController` inside a `.pageSheet` (compact) or `.popover` (regular) container so iOS 27 /
/// unfolded iPhone Duo honors the sheet/popover anchor instead of center-scaling a bare activity controller.
@MainActor private final class VideoActivitySheetContainer: UIViewController {
    private let activity: UIActivityViewController
    private static let popoverSize = CGSize(width: 360, height: 480)

    init(activity: UIActivityViewController, style: UIModalPresentationStyle) {
        self.activity = activity
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = style
        if style == .popover { preferredContentSize = Self.popoverSize }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        addChild(activity)
        activity.view.frame = view.bounds
        activity.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.addSubview(activity.view)
        activity.didMove(toParent: self)
    }

    override func preferredContentSizeDidChange(forChildContentContainer container: any UIContentContainer) {
        super.preferredContentSizeDidChange(forChildContentContainer: container)
        let size = container.preferredContentSize
        guard modalPresentationStyle == .popover, size.width > 0, size.height > 0 else { return }
        preferredContentSize = CGSize(width: Self.popoverSize.width, height: size.height)
    }
}
