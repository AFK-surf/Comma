import SwiftUI
import UIKit

/// One share card to hand out: the picture of a selection, made once when the member asks for it and written as a PNG
/// file, which the share sheet names it by.
struct ShareImageRequest: Identifiable {
    let id = UUID()
    let card: ShareCardImage
    let file: URL

    @MainActor init?(_ share: SelectionShare, title: String, date: Date = .now) {
        let card = ShareCardRenderer.render(ShareCardText.plan(share), title: title, date: date)
        let name = "comma-share-\(ShareCardRenderer.dateLabel(date).replacingOccurrences(of: ".", with: "")).png"
        // In the temporary directory under its own name, replacing an earlier one of the same day.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("share-image", isDirectory: true)
        let file = directory.appendingPathComponent(name)
        guard let png = card.image.pngData(),
              (try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)) != nil,
              (try? png.write(to: file, options: .atomic)) != nil else { return nil }
        self.card = card
        self.file = file
    }
}

/// Hosts the full-screen blurred backdrop + Dynamic Island genie share-card preview synchronously with the
/// system `UIActivityViewController`, matching `ChatMediaPresentation`'s UIKit presentation anchor pattern so the
/// overlay sits cleanly above the composer, Task dock, navigation bar, and Router chrome.
struct ShareImagePresentation: UIViewControllerRepresentable {
    @Binding var request: ShareImageRequest?
    let store: CommaStore

    func makeUIViewController(context: Context) -> ShareImagePresenter {
        ShareImagePresenter(store: store) {
            request = nil
        }
    }

    func updateUIViewController(_ controller: ShareImagePresenter, context: Context) {
        controller.sync(request: request)
    }

    static func dismantleUIViewController(_ controller: ShareImagePresenter, coordinator: Void) {
        controller.teardown()
    }
}

/// Invisible anchor view controller mounted behind `ChatTranscriptView` to present and dismiss the share-image overlay.
@MainActor final class ShareImagePresenter: UIViewController {
    private let store: CommaStore
    private let boundary: Int
    private let onClear: () -> Void
    private var presentedRequestID: UUID?
    private weak var overlay: ShareImageOverlayController?

    init(store: CommaStore, onClear: @escaping () -> Void) {
        self.store = store
        self.boundary = store.boundaryToken
        self.onClear = onClear
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override func loadView() {
        view = UIView()
        view.isUserInteractionEnabled = false
    }

    func sync(request: ShareImageRequest?) {
        guard let request else {
            if let overlay, presentedRequestID != nil {
                presentedRequestID = nil
                overlay.dismissImmediately()
            }
            return
        }
        guard presentedRequestID != request.id else { return }
        guard view.window != nil, store.isCurrent(boundary), presentedViewController == nil else { return }

        presentedRequestID = request.id
        let controller = ShareImageOverlayController(request: request) { [weak self] finishedID in
            guard let self else { return }
            if self.presentedRequestID == finishedID {
                self.presentedRequestID = nil
                self.onClear()
            }
        }
        controller.modalPresentationStyle = .overFullScreen
        controller.modalPresentationCapturesStatusBarAppearance = true
        self.overlay = controller
        present(controller, animated: false)
    }

    func teardown() {
        presentedRequestID = nil
        overlay?.dismissImmediately()
        overlay = nil
    }
}

/// Pass-through container hosting the floating share card inside the main window:
/// - On iPhone compact sheets, inserted inside `UIActivityViewController`'s `presentationController.containerView`
///   immediately below the sheet's `presentedView` (above its dimming view) so:
///   1. The card stays bright and undimmed above the blurred backdrop.
///   2. Touches inside `cardFrame` scroll long cards in place without dismissing the sheet.
///   3. Touches outside `cardFrame` fall straight through to dismiss the sheet on backdrop tap.
///   4. Expanding the sheet to `.large`, secondary modals (Assign to Contact, Save to Files, Mail, Print), and
///      system alerts (Photos permission) all layer natively above the card.
/// - On iPad regular-width popovers, stays inside `ShareImageOverlayController.view` below the popover (and is
///   registered in `popover.passthroughViews`) so the popover is never occluded or blocked while long cards still
///   scroll cleanly behind it.
@MainActor private final class ShareCardHostView: UIView {
    var interactiveCardFrame: () -> CGRect? = { nil }

    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        guard let frame = interactiveCardFrame(), frame.contains(point) else { return nil }
        return super.hitTest(point, with: event)
    }
}

/// Hosts `UIActivityViewController` inside a native `.pageSheet` (`UISheetPresentationController`) on compact widths
/// (matching SwiftUI's `.sheet(item:)` container) or a native popover on regular ones. On iOS 27, presenting
/// `UIActivityViewController` directly triggers a Liquid Glass center-scale presentation
/// (`_UIActivityViewControllerPresentationController`) in the middle of the screen, over the floating card of an
/// unfolded iPhone Duo. Hosting it preserves the `.pageSheet`'s bottom-edge slide-in / slide-out transitions,
/// `.medium()` / `.large()` detents, and interactive swipe-down dismissal across iOS 18, 26, and 27, and keeps the
/// popover at its anchor beside or below the card.
@MainActor private final class ShareActivitySheetContainerController: UIViewController {
    let activity: UIActivityViewController
    var onWillAppear: ((UIViewControllerTransitionCoordinator?) -> Void)?
    var onWillDismiss: ((UIViewControllerTransitionCoordinator?) -> Void)?
    var onDidDismiss: (() -> Void)?
    var onSheetFrameChange: ((CGRect) -> Void)?

    /// The popover's size until the share sheet says its own.
    static let popoverSize = CGSize(width: 360, height: 480)

    init(activity: UIActivityViewController, style: UIModalPresentationStyle) {
        self.activity = activity
        super.init(nibName: nil, bundle: nil)
        modalPresentationStyle = style
        if style == .popover {
            preferredContentSize = Self.popoverSize
        }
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

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        guard isBeingPresented else { return }
        if let coordinator = transitionCoordinator {
            coordinator.animate(alongsideTransition: { [weak self] _ in
                UIView.performWithoutAnimation {
                    self?.onWillAppear?(coordinator)
                }
            })
        } else {
            onWillAppear?(nil)
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if let presented = presentationController?.presentedView, let window = presented.window {
            let frame = presented.convert(presented.bounds, to: window)
            if frame.height > 0 {
                onSheetFrameChange?(frame)
            }
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed {
            onWillDismiss?(transitionCoordinator)
        }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        if isBeingDismissed {
            onDidDismiss?()
        }
    }
}

/// Full-screen overlay hosting the animated Gaussian blur backdrop behind `UIActivityViewController` and coordinating
/// the in-window floating share-card preview above the sheet.
@MainActor private final class ShareImageOverlayController: UIViewController,
    UISheetPresentationControllerDelegate,
    UIPopoverPresentationControllerDelegate
{
    private let request: ShareImageRequest
    private let onFinished: (UUID) -> Void

    private let blurView = UIVisualEffectView(effect: nil)
    private var blurAnimator: UIViewPropertyAnimator?
    private let dimView = UIView()
    private let cardHostView = ShareCardHostView()
    private let genieMetalView = ShareCardGenieMetalView()
    private let islandPulseView = UIView()
    private let stageModel: ShareCardStageModel
    private let stageHosting: UIHostingController<ShareCardStageView>

    private enum SheetPresentationMode: Equatable {
        case compactPageSheet
        case regularPopover
    }

    private weak var presentedSheetController: UIViewController?
    private var activePresentationMode: SheetPresentationMode?
    private var isSwitchingPresentationMode = false
    private var pendingPresentationMode: SheetPresentationMode?
    private var presentationModeSyncTask: Task<Void, Never>?
    private var divisionRect: CGRect?
    private var occlusionRect: CGRect?
    private var displayLink: CADisplayLink?
    private var activeTransitionUsesMetal = false
    private var hasStartedPresentation = false
    private var activityDismissed = false
    private var activityCompleted = false
    private var closeAnimationFinished = false
    private var finished = false
    private var foregroundObserver: NSObjectProtocol?
    private var openFallbackTask: Task<Void, Never>?

    private enum Phase {
        case idle
        case opening(start: CFTimeInterval?, lastTick: CFTimeInterval?, from: ShareCardGenieState)
        case settled
        case closing(start: CFTimeInterval?, from: ShareCardGenieState)
        case closed
    }

    private var phase: Phase = .idle
    private var currentGenie: ShareCardGenieState = .hidden

    init(request: ShareImageRequest, onFinished: @escaping (UUID) -> Void) {
        self.request = request
        self.onFinished = onFinished
        self.stageModel = ShareCardStageModel(card: request.card)
        self.stageHosting = UIHostingController(rootView: ShareCardStageView(model: stageModel))
        super.init(nibName: nil, bundle: nil)
        self.stageModel.onRegionsChange = { [weak self] regions in
            guard let self else { return }
            func moved(_ old: CGRect?, _ new: CGRect?) -> Bool {
                switch (old, new) {
                case (nil, nil): false
                case (let lhs?, let rhs?):
                    abs(lhs.minX - rhs.minX) > 1 || abs(lhs.minY - rhs.minY) > 1
                        || abs(lhs.width - rhs.width) > 1 || abs(lhs.height - rhs.height) > 1
                default: true
                }
            }
            guard moved(self.divisionRect, regions.division) || moved(self.occlusionRect, regions.occlusion) else { return }
            self.divisionRect = regions.division
            self.occlusionRect = regions.occlusion
            self.recomputeLayout()
            self.updatePopoverAnchor()
        }
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    override var prefersStatusBarHidden: Bool {
        usesDuoVerticalBar
    }

    override var preferredStatusBarUpdateAnimation: UIStatusBarAnimation {
        .fade
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .clear
        view.accessibilityIdentifier = "shareImageOverlay"

        // Progressive Gaussian blur backdrop driven by UIViewPropertyAnimator.fractionComplete paired with alpha.
        // Hidden while inactive so no material wash flashes while UIActivityViewController connects via XPC.
        blurView.frame = view.bounds
        blurView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        blurView.isUserInteractionEnabled = false
        blurView.alpha = 0
        blurView.isHidden = true
        view.addSubview(blurView)

        dimView.frame = view.bounds
        dimView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        dimView.isUserInteractionEnabled = false
        dimView.alpha = 0
        view.addSubview(dimView)
        updateDimColor()

        // Compile the runtime Metal genie shader off the main thread while UIActivityViewController sets up over XPC.
        ShareCardGenieRenderer.prewarm()

        // Host the settled SwiftUI stage and runtime-compiled Metal transition view inside an in-window pass-through
        // container. Both start hidden so nothing flashes before the share sheet begins presenting.
        cardHostView.frame = view.bounds
        cardHostView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        cardHostView.backgroundColor = .clear
        cardHostView.interactiveCardFrame = { [weak self] in
            guard let self, !self.stageModel.isAnimating,
                  self.stageModel.layout.showsPreview else { return nil }
            return self.stageModel.layout.cardFrame
        }
        addChild(stageHosting)
        stageHosting.view.frame = cardHostView.bounds
        stageHosting.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        stageHosting.view.backgroundColor = .clear
        stageHosting.view.isHidden = true
        cardHostView.addSubview(stageHosting.view)
        stageHosting.didMove(toParent: self)

        genieMetalView.frame = cardHostView.bounds
        genieMetalView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        genieMetalView.isHidden = true
        cardHostView.addSubview(genieMetalView)

        islandPulseView.backgroundColor = .black
        islandPulseView.isUserInteractionEnabled = false
        islandPulseView.layer.cornerCurve = .continuous
        islandPulseView.isHidden = true
        cardHostView.addSubview(islandPulseView)
        view.addSubview(cardHostView)

        configureBlurAnimator()
        registerForTraitChanges([
            UITraitUserInterfaceStyle.self,
            UITraitHorizontalSizeClass.self,
            UITraitVerticalSizeClass.self
        ]) { (self: ShareImageOverlayController, previousTraitCollection: UITraitCollection) in
            if previousTraitCollection.userInterfaceStyle != self.traitCollection.userInterfaceStyle {
                self.updateDimColor()
                self.rebindBlurAnimatorAfterForeground()
            }
            self.recomputeLayout()
            self.syncCardHostParent()
            self.updatePopoverAnchor()
            self.setNeedsStatusBarAppearanceUpdate()
        }
        foregroundObserver = NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.rebindBlurAnimatorAfterForeground()
            }
        }
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        recomputeLayout()
        syncCardHostParent()
        updatePopoverAnchor()
    }

    override func viewSafeAreaInsetsDidChange() {
        super.viewSafeAreaInsetsDidChange()
        recomputeLayout()
        updatePopoverAnchor()
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !hasStartedPresentation else { return }
        hasStartedPresentation = true
        recomputeLayout()
        stageModel.prepareSnapshotForTransition(scale: currentDisplayScale)
        presentSystemShareSheet()
        openFallbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(300))
            guard let self, !Task.isCancelled, case .idle = self.phase else { return }
            self.startOpenAnimation()
        }
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        if isBeingDismissed {
            cleanUpResources()
        }
    }

    // MARK: - In-Window Layer Placement

    /// Places `cardHostView` in the right z-layer of the main window:
    /// - Compact width (iPhone sheet): inside `activity.presentationController.containerView`, directly below the
    ///   sheet's container child (above its dimming view), so the card stays bright and scrollable while `.large`
    ///   expansion and secondary modals presented by the share sheet naturally cover it.
    /// - Regular width (iPad popover) or after the sheet dismisses: inside `self.view` above the blur backdrop.
    private func syncCardHostParent() {
        guard !finished else { return }
        let usesCompactSheetHost = activePresentationMode == .compactPageSheet
        if usesCompactSheetHost, !activityDismissed,
           let sheet = presentedSheetController,
           let pc = sheet.presentationController,
           let container = pc.containerView,
           let presented = pc.presentedView
        {
            var sheetChild: UIView = presented
            while let superview = sheetChild.superview, superview !== container {
                sheetChild = superview
            }
            if sheetChild.superview === container {
                if cardHostView.superview !== container {
                    cardHostView.frame = container.bounds
                    cardHostView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                    container.insertSubview(cardHostView, belowSubview: sheetChild)
                } else if let hostIdx = container.subviews.firstIndex(of: cardHostView),
                          let sheetIdx = container.subviews.firstIndex(of: sheetChild),
                          hostIdx > sheetIdx
                {
                    container.insertSubview(cardHostView, belowSubview: sheetChild)
                }
                return
            }
        }
        reattachCardToOverlay()
    }

    private func reattachCardToOverlay() {
        guard cardHostView.superview !== view else { return }
        cardHostView.frame = view.bounds
        cardHostView.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        view.insertSubview(cardHostView, aboveSubview: dimView)
    }

    // MARK: - Blur Animator

    private func configureBlurAnimator() {
        tearDownBlurAnimator()
        blurView.effect = nil
        let style: UIBlurEffect.Style = traitCollection.userInterfaceStyle == .dark
            ? .systemUltraThinMaterialDark
            : .systemUltraThinMaterialLight
        let animator = UIViewPropertyAnimator(duration: 1.0, curve: .linear) { [weak self] in
            self?.blurView.effect = UIBlurEffect(style: style)
        }
        animator.pausesOnCompletion = true
        animator.fractionComplete = 0
        blurAnimator = animator
    }

    private func rebindBlurAnimatorAfterForeground() {
        guard !finished else { return }
        configureBlurAnimator()
        applyBackdrop(currentGenie.backdrop)
    }

    private func tearDownBlurAnimator() {
        if let animator = blurAnimator {
            animator.stopAnimation(true)
            if animator.state != .inactive {
                animator.finishAnimation(at: .current)
            }
            blurAnimator = nil
        }
    }

    private func updateDimColor() {
        dimView.backgroundColor = traitCollection.userInterfaceStyle == .dark
            ? UIColor.black.withAlphaComponent(0.32)
            : UIColor.black.withAlphaComponent(0.10)
    }

    private func applyBackdrop(_ amount: CGFloat) {
        let clamped = min(max(amount, 0), 1)
        // Drive both blur radius (fractionComplete) and material opacity together: on iOS 27, systemUltraThinMaterial
        // retains its translucent grey wash down to fractionComplete ~ 0.001, so ramping alpha eliminates the hard pop
        // at the start of open and end of close.
        blurView.isHidden = clamped <= 0.001
        blurView.alpha = clamped
        blurAnimator?.fractionComplete = clamped * 0.62
        dimView.alpha = clamped
    }

    // MARK: - Layout

    private var currentDisplayScale: CGFloat {
        max(1, traitCollection.displayScale)
    }

    private var usesDuoVerticalBar: Bool {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            return traitCollection.verticalBarEdge != .unspecified
        }
        #endif
        return false
    }

    private func recomputeLayout(measuredSheetTop: CGFloat? = nil) {
        let size = view.bounds.size
        guard size.width > 0, size.height > 0 else { return }
        if abs(size.width - stageModel.containerSize.width) > 1 || abs(size.height - stageModel.containerSize.height) > 1 {
            stageModel.measuredSheetTop = nil
        }
        let isRegularWidth = traitCollection.horizontalSizeClass == .regular
        let isRegularHeight = traitCollection.verticalSizeClass != .compact
        let effectiveSheetTop = measuredSheetTop ?? stageModel.measuredSheetTop
        let insets = view.safeAreaInsets
        let layout = ShareCardPreviewLayout.compute(
            containerSize: size,
            safeAreaTop: insets.top,
            safeAreaBottom: insets.bottom,
            safeAreaLeft: insets.left,
            safeAreaRight: insets.right,
            isRegularWidth: isRegularWidth,
            isRegularHeight: isRegularHeight,
            hasVerticalBar: usesDuoVerticalBar,
            divisionRect: divisionRect,
            occlusionRect: occlusionRect,
            sheetTopY: effectiveSheetTop,
            cardSize: request.card.size
        )
        let changed = stageModel.update(containerSize: size, layout: layout, scale: currentDisplayScale)
        if changed, stageModel.isAnimating, activeTransitionUsesMetal {
            if genieMetalView.uploadSnapshot(stageModel.transitionSnapshot) {
                renderMetalFrame(currentGenie)
            } else {
                fallBackToCrossfade(state: currentGenie)
            }
        } else if case .settled = phase {
            stageHosting.view.isHidden = !layout.showsPreview
        }

        let desiredMode: SheetPresentationMode = layout.popoverPlacement == .compactSheet
            ? .compactPageSheet
            : .regularPopover
        if hasStartedPresentation,
           !activityDismissed,
           !finished,
           presentedSheetController != nil,
           activePresentationMode != desiredMode
        {
            schedulePresentationModeSync()
        } else {
            presentationModeSyncTask?.cancel()
            presentationModeSyncTask = nil
        }
    }

    /// True while a system activity modal (e.g. Save to Files, Mail, Print, Assign to Contact) is presented above the
    /// share sheet. Only the user or host teardown may end an active share action; layout-driven presentation swaps
    /// defer until the share sheet returns to its idle action list.
    private var hasActiveSecondaryModal: Bool {
        guard let current = presentedSheetController else { return false }
        if current.presentedViewController != nil || current.isBeingDismissed { return true }
        if let container = current as? ShareActivitySheetContainerController,
           container.activity.presentedViewController != nil
        {
            return true
        }
        return false
    }

    private func schedulePresentationModeSync() {
        presentationModeSyncTask?.cancel()
        presentationModeSyncTask = Task { @MainActor [weak self] in
            // Coalesce multi-trait / rotation updates delivered in back-to-back passes on the same runloop turn so
            // simultaneous horizontal+vertical size-class changes never trigger a spurious presentation swap.
            await Task.yield()
            // Never interrupt an active secondary system modal (Save to Files, Mail, Print, etc.): keep the live
            // presentation chain intact and only reconcile once the share sheet returns to its idle action list.
            var waitedForSecondaryModal = false
            while let self, !Task.isCancelled, !self.finished, !self.activityDismissed, !self.activityCompleted,
                  self.hasActiveSecondaryModal
            {
                waitedForSecondaryModal = true
                try? await Task.sleep(for: .milliseconds(150))
            }
            if waitedForSecondaryModal {
                // Allow UIKit's completion/dismissal handler to settle when a secondary activity finishes (e.g. Save
                // tapped in Save to Files) so we never re-present a share sheet for a completed action.
                try? await Task.sleep(for: .milliseconds(350))
            }
            guard let self, !Task.isCancelled,
                  !self.finished, !self.activityDismissed, !self.activityCompleted,
                  let current = self.presentedSheetController,
                  current.presentingViewController != nil,
                  !current.isBeingDismissed,
                  !self.hasActiveSecondaryModal else { return }
            self.presentationModeSyncTask = nil
            let targetMode: SheetPresentationMode = self.stageModel.layout.popoverPlacement == .compactSheet
                ? .compactPageSheet
                : .regularPopover
            guard self.activePresentationMode != targetMode else { return }
            self.switchPresentationMode(to: targetMode)
        }
    }

    // MARK: - System Share Sheet

    private func presentSystemShareSheet(mode explicitMode: SheetPresentationMode? = nil, animated: Bool = true) {
        let mode = explicitMode ?? (stageModel.layout.popoverPlacement == .compactSheet ? .compactPageSheet : .regularPopover)
        activePresentationMode = mode

        let onWillAppear: (UIViewControllerTransitionCoordinator?) -> Void = { [weak self] _ in
            guard let self else { return }
            self.syncCardHostParent()
            guard case .idle = self.phase else { return }
            self.openFallbackTask?.cancel()
            self.openFallbackTask = nil
            self.startOpenAnimation()
        }
        let onSheetFrameChange: (CGRect) -> Void = { [weak self] windowFrame in
            guard let self else { return }
            self.syncCardHostParent()
            switch self.phase {
            case .opening, .settled:
                self.recordMeasuredSheetTop(windowFrame)
            default:
                break
            }
        }
        let onWillDismiss: (UIViewControllerTransitionCoordinator?) -> Void = { [weak self] coordinator in
            guard let self, !self.isSwitchingPresentationMode else { return }
            self.handleActivityWillDismiss(coordinator: coordinator)
        }
        let onDidDismiss: () -> Void = { [weak self] in
            guard let self, !self.isSwitchingPresentationMode else { return }
            self.handleActivityDidDismiss()
        }

        // Either way `UIActivityViewController` is a child of a container this presents: presented by itself on an
        // iPhone, an unfolded iPhone Duo too, iOS 27 gives it its own presentation, which scales it up in the middle
        // of the screen whatever its style or anchor (an iPad keeps it a popover).
        // - Compact width / compact height (candybar iPhone, iPhone Duo cover screen, iPad compact Split View): a
        //   native `.pageSheet`, so it slides in and out from the bottom edge across iOS 18, 26, and 27 with detents.
        // - Regular×regular (iPhone Duo unfolded, iPad): a native popover anchored beside or below the floating card
        //   with `passthroughViews`, so both card and share controls stay visible and interactive with zero overlap.
        let activity = UIActivityViewController(activityItems: [request.file], applicationActivities: nil)
        let container = ShareActivitySheetContainerController(
            activity: activity,
            style: mode == .compactPageSheet ? .pageSheet : .popover
        )
        presentedSheetController = container

        if let sheet = container.sheetPresentationController {
            sheet.detents = [.medium(), .large()]
            sheet.prefersScrollingExpandsWhenScrolledToEdge = true
            sheet.delegate = self
        }
        if let popover = container.popoverPresentationController {
            popover.delegate = self
            updatePopoverAnchor(popover: popover)
        }
        container.onWillAppear = onWillAppear
        container.onSheetFrameChange = onSheetFrameChange
        container.onWillDismiss = onWillDismiss
        container.onDidDismiss = onDidDismiss
        activity.completionWithItemsHandler = { [weak self, weak container] _, _, _, _ in
            Task { @MainActor [weak self, weak container] in
                guard let self, !self.isSwitchingPresentationMode,
                      let container, self.presentedSheetController === container else { return }
                self.activityCompleted = true
                self.presentationModeSyncTask?.cancel()
                self.presentationModeSyncTask = nil
                if container.presentingViewController != nil, !container.isBeingDismissed {
                    container.dismiss(animated: true)
                } else if container.presentingViewController == nil {
                    self.handleActivityDidDismiss()
                }
            }
        }

        present(container, animated: animated)
    }

    /// A popover stays one in every size class: `switchPresentationMode` swaps it for the sheet when the layout asks.
    func adaptivePresentationStyle(
        for controller: UIPresentationController,
        traitCollection: UITraitCollection
    ) -> UIModalPresentationStyle {
        controller is UIPopoverPresentationController ? .none : controller.presentedViewController.modalPresentationStyle
    }

    /// Synchronizes the active UIKit share presentation (`.pageSheet` vs `.popover`) when a live resize, rotation, or
    /// iPhone Duo fold/unfold crosses between compact and regular×regular size classes while the overlay is open.
    private func switchPresentationMode(to targetMode: SheetPresentationMode) {
        if isSwitchingPresentationMode {
            pendingPresentationMode = targetMode
            return
        }
        guard let current = presentedSheetController,
              !activityCompleted,
              !hasActiveSecondaryModal,
              activePresentationMode != targetMode else { return }
        isSwitchingPresentationMode = true
        pendingPresentationMode = nil
        reattachCardToOverlay()
        current.dismiss(animated: false) { [weak self] in
            guard let self else { return }
            self.isSwitchingPresentationMode = false
            guard !self.finished, !self.activityDismissed else { return }
            let nextMode = self.pendingPresentationMode
                ?? (self.stageModel.layout.popoverPlacement == .compactSheet ? .compactPageSheet : .regularPopover)
            self.pendingPresentationMode = nil
            self.presentSystemShareSheet(mode: nextMode, animated: false)
            self.recomputeLayout()
            self.syncCardHostParent()
            self.updatePopoverAnchor()
            self.setNeedsStatusBarAppearanceUpdate()
        }
    }

    /// Keeps `UIActivityViewController`'s popover anchored beside (Duo unfolded landscape, iPad) or below (Duo
    /// unfolded portrait / laptop, Split View) the floating share card across folds, unfolds, and rotations.
    private func updatePopoverAnchor(popover explicitPopover: UIPopoverPresentationController? = nil) {
        switch stageModel.layout.popoverPlacement {
        case .sideBySide(let anchor):
            guard let popover = explicitPopover ?? presentedSheetController?.popoverPresentationController else { return }
            popover.sourceView = view
            popover.passthroughViews = [cardHostView]
            popover.sourceRect = CGRect(x: anchor.x, y: anchor.y, width: 1, height: 1)
            popover.permittedArrowDirections = [.left]
        case .stackedBelow(let anchor):
            guard let popover = explicitPopover ?? presentedSheetController?.popoverPresentationController else { return }
            popover.sourceView = view
            popover.passthroughViews = [cardHostView]
            popover.sourceRect = CGRect(x: anchor.x, y: anchor.y, width: 1, height: 1)
            popover.permittedArrowDirections = [.up]
        case .fallbackPopover(let anchor):
            guard let popover = explicitPopover ?? presentedSheetController?.popoverPresentationController else { return }
            popover.sourceView = view
            popover.passthroughViews = []
            popover.sourceRect = CGRect(x: anchor.x, y: anchor.y, width: 1, height: 1)
            popover.permittedArrowDirections = .any
        case .compactSheet:
            break
        }
    }

    func prepareForPopoverPresentation(_ popoverPresentationController: UIPopoverPresentationController) {
        recomputeLayout()
        updatePopoverAnchor(popover: popoverPresentationController)
    }

    private func recordMeasuredSheetTop(_ windowFrame: CGRect) {
        guard activePresentationMode == .compactPageSheet, let window = view.window else { return }
        let localFrame = view.convert(windowFrame, from: window)
        let ratio = localFrame.minY / max(1, view.bounds.height)
        guard ratio >= 0.35, ratio <= 0.70 else { return }
        if let existing = stageModel.measuredSheetTop, abs(existing - localFrame.minY) < 4 { return }
        if stageModel.measuredSheetTop == nil {
            let estimate = ShareCardPreviewLayout.defaultSheetTop(
                containerHeight: view.bounds.height,
                safeAreaBottom: view.safeAreaInsets.bottom
            )
            if abs(estimate - localFrame.minY) < 12 {
                stageModel.measuredSheetTop = estimate
                return
            }
        }
        stageModel.measuredSheetTop = localFrame.minY
        recomputeLayout(measuredSheetTop: localFrame.minY)
    }

    func presentationControllerWillDismiss(_ presentationController: UIPresentationController) {
        // Interactive swipe-down invokes presentationControllerWillDismiss as soon as dragging begins; defer closing
        // until transitionCoordinator.notifyWhenInteractionChanges confirms the gesture was not cancelled.
        guard !isSwitchingPresentationMode, presentedSheetController?.transitionCoordinator?.isInteractive != true else { return }
        startCloseAnimation()
    }

    private func handleActivityWillDismiss(coordinator: UIViewControllerTransitionCoordinator?) {
        if let coordinator, coordinator.isInteractive {
            coordinator.notifyWhenInteractionChanges { [weak self] context in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if !context.isCancelled {
                        self.startCloseAnimation()
                    }
                }
            }
            return
        }
        startCloseAnimation()
    }

    private func handleActivityDidDismiss() {
        activityDismissed = true
        reattachCardToOverlay()
        switch phase {
        case .idle, .opening, .settled:
            startCloseAnimation()
        case .closing:
            break
        case .closed:
            finishIfReady()
        }
    }

    /// Immediate teardown when the chat disappears or the account/workspace boundary changes.
    /// Dismisses from `presentingViewController` rather than `self` so UIKit closes BOTH this overlay and any child
    /// `UIActivityViewController` (or secondary modal) presented on top of it in one step.
    func dismissImmediately() {
        guard !finished else { return }
        finished = true
        cleanUpResources()
        let id = request.id
        if let presenter = presentingViewController {
            presenter.dismiss(animated: false) { [onFinished] in
                onFinished(id)
            }
        } else {
            onFinished(id)
        }
    }

    private func cleanUpResources() {
        openFallbackTask?.cancel()
        openFallbackTask = nil
        presentationModeSyncTask?.cancel()
        presentationModeSyncTask = nil
        stopDisplayLink()
        tearDownBlurAnimator()
        activeTransitionUsesMetal = false
        genieMetalView.isHidden = true
        genieMetalView.clearSnapshot()
        islandPulseView.isHidden = true
        cardHostView.removeFromSuperview()
        if let observer = foregroundObserver {
            NotificationCenter.default.removeObserver(observer)
            foregroundObserver = nil
        }
    }

    // MARK: - Genie Animation Driver

    private func applyIslandPulse(_ state: ShareCardGenieState) {
        guard !UIAccessibility.isReduceMotionEnabled else {
            islandPulseView.isHidden = true
            return
        }
        if let base = stageModel.layout.islandBaseRect, state.islandPulse > 0.001 {
            let pulse = state.islandPulse
            let width = base.width + 30.0 * pulse
            let height = base.height + 3.0 * pulse
            islandPulseView.frame = CGRect(
                x: base.midX - width * 0.5,
                y: base.minY,
                width: width,
                height: height
            )
            islandPulseView.layer.cornerRadius = height * 0.5
            islandPulseView.isHidden = false
        } else if let base = stageModel.layout.housingBaseRect, state.housingPulse > 0.001 {
            // Circular camera housing pulse on iPhone Duo: expands smoothly out from the resting camera circle as the
            // card emerges or retracts, then breathes slowly back to the housing silhouette.
            let expand = 12.0 * state.housingPulse
            let width = base.width + expand
            let height = base.height + expand
            islandPulseView.frame = CGRect(
                x: base.midX - width * 0.5,
                y: base.midY - height * 0.5,
                width: width,
                height: height
            )
            islandPulseView.layer.cornerRadius = min(width, height) * 0.5
            islandPulseView.isHidden = false
        } else {
            islandPulseView.isHidden = true
        }
    }

    private func renderMetalFrame(_ state: ShareCardGenieState) {
        guard stageModel.layout.showsPreview, state.opacity > 0.001 else {
            genieMetalView.isHidden = true
            return
        }
        if genieMetalView.render(
            layout: stageModel.layout,
            shadowPad: ShareCardStageModel.shadowPad,
            genie: state,
            stageSize: genieMetalView.bounds.size
        ) {
            genieMetalView.isHidden = false
        }
    }

    private func fallBackToCrossfade(state: ShareCardGenieState) {
        activeTransitionUsesMetal = false
        genieMetalView.isHidden = true
        genieMetalView.clearSnapshot()
        stageHosting.view.alpha = state.opacity
        stageHosting.view.isHidden = !stageModel.layout.showsPreview
    }

    private func startOpenAnimation(from startState: ShareCardGenieState = .hidden) {
        closeAnimationFinished = false
        let reduced = UIAccessibility.isReduceMotionEnabled
        if stageModel.transitionSnapshot == nil {
            stageModel.prepareSnapshotForTransition(scale: currentDisplayScale)
        }
        stageModel.isAnimating = true
        cardHostView.layoutIfNeeded()

        let useMetal = !reduced && genieMetalView.uploadSnapshot(stageModel.transitionSnapshot)
        activeTransitionUsesMetal = useMetal
        let useCrossfade = reduced || !useMetal
        let initial = useCrossfade
            ? ShareCardGenieState(slide: 1, pinch: 0, stretch: 0, backdrop: startState.backdrop, opacity: startState.opacity)
            : startState
        currentGenie = initial
        applyBackdrop(initial.backdrop)
        applyIslandPulse(initial)

        if useMetal {
            stageHosting.view.isHidden = true
            stageHosting.view.alpha = 1
            renderMetalFrame(initial)
        } else {
            fallBackToCrossfade(state: initial)
        }

        // Anchor the open start time after any initial XPC setup stall so every emergence frame renders smoothly.
        phase = .opening(start: nil, lastTick: nil, from: initial)
        startDisplayLink()
    }

    private func startCloseAnimation() {
        if case .closing = phase { return }
        if case .closed = phase { return }
        openFallbackTask?.cancel()
        openFallbackTask = nil
        stageModel.prepareSnapshotForTransition(scale: currentDisplayScale)
        stageModel.isAnimating = true
        cardHostView.layoutIfNeeded()

        let reduced = UIAccessibility.isReduceMotionEnabled
        let useMetal = !reduced && genieMetalView.uploadSnapshot(stageModel.transitionSnapshot)
        activeTransitionUsesMetal = useMetal
        if useMetal {
            // Render the first close frame synchronously in this CA transaction before hiding the settled card so the
            // handoff has zero flicker or gap.
            renderMetalFrame(currentGenie)
            stageHosting.view.isHidden = true
            stageHosting.view.alpha = 1
        } else {
            fallBackToCrossfade(state: currentGenie)
        }

        phase = .closing(start: nil, from: currentGenie)
        startDisplayLink()
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let link = CADisplayLink(target: self, selector: #selector(tick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    @objc private func tick(_ link: CADisplayLink) {
        let now = link.timestamp
        let reduced = UIAccessibility.isReduceMotionEnabled
        if reduced && activeTransitionUsesMetal {
            fallBackToCrossfade(state: currentGenie)
        }
        let useCrossfade = reduced || !activeTransitionUsesMetal

        switch phase {
        case .opening(let recordedStart, let lastTick, let from):
            var start = recordedStart ?? now
            if let lastTick, (lastTick - start) < 0.15, (now - lastTick) > 0.04 {
                // Absorb remote-sheet XPC launch stalls while opening so the card emerges smoothly with the sheet.
                start += (now - lastTick) - (1.0 / 60.0)
            }
            phase = .opening(start: start, lastTick: now, from: from)

            let elapsed = max(0, now - start)
            let duration = useCrossfade ? ShareCardGenieMotion.reducedDuration : ShareCardGenieMotion.openDuration
            let next = ShareCardGenieMotion.open(elapsed: elapsed, from: from, reducedMotion: useCrossfade)
            currentGenie = next
            applyBackdrop(next.backdrop)
            applyIslandPulse(next)

            if elapsed >= duration {
                phase = .settled
                currentGenie = .settled
                stageModel.isAnimating = false
                stageModel.didSettle()
                applyBackdrop(1)
                applyIslandPulse(.settled)
                stageHosting.view.alpha = 1
                stageHosting.view.isHidden = !stageModel.layout.showsPreview
                stageHosting.view.layoutIfNeeded()
                genieMetalView.isHidden = true
                genieMetalView.clearSnapshot()
                activeTransitionUsesMetal = false
                stopDisplayLink()
            } else if activeTransitionUsesMetal {
                renderMetalFrame(next)
            } else {
                stageHosting.view.alpha = next.opacity
                stageHosting.view.isHidden = !stageModel.layout.showsPreview
            }

        case .closing(let recordedStart, let from):
            let start = recordedStart ?? now
            if recordedStart == nil {
                phase = .closing(start: start, from: from)
            }
            let elapsed = max(0, now - start)
            let duration = useCrossfade ? ShareCardGenieMotion.reducedDuration : ShareCardGenieMotion.closeDuration
            let next = ShareCardGenieMotion.close(elapsed: elapsed, from: from, reducedMotion: useCrossfade)
            currentGenie = next
            applyBackdrop(next.backdrop)
            applyIslandPulse(next)

            if elapsed >= duration {
                phase = .closed
                currentGenie = .hidden
                applyBackdrop(0)
                applyIslandPulse(.hidden)
                genieMetalView.isHidden = true
                genieMetalView.clearSnapshot()
                stageHosting.view.isHidden = true
                stageHosting.view.alpha = 0
                activeTransitionUsesMetal = false
                closeAnimationFinished = true
                stopDisplayLink()
                finishIfReady()
            } else if activeTransitionUsesMetal {
                renderMetalFrame(next)
            } else {
                stageHosting.view.alpha = next.opacity
                stageHosting.view.isHidden = !stageModel.layout.showsPreview
            }

        case .idle, .settled, .closed:
            stopDisplayLink()
        }
    }

    private func finishIfReady() {
        guard !finished, activityDismissed, closeAnimationFinished else { return }
        finished = true
        cleanUpResources()
        let id = request.id
        if let presenter = presentingViewController {
            presenter.dismiss(animated: false) { [onFinished] in
                onFinished(id)
            }
        } else {
            onFinished(id)
        }
    }
}

// MARK: - Stage Model & Views

@MainActor @Observable private final class ShareCardStageModel {
    /// Transparent shadow padding baked into `shadowPlate` and `transitionSnapshot` so both the 120 Hz Metal genie
    /// frames and the settled live card share the exact same pre-rendered CG shadow (zero handoff pop and zero
    /// full-screen offscreen shadow pass per frame).
    static let shadowPad: CGFloat = 56
    private static let shadowBlur: CGFloat = 34
    private static let shadowOffset = CGSize(width: 0, height: 12)
    private static let shadowOpacity: CGFloat = 0.20

    let card: ShareCardImage
    var containerSize: CGSize = .zero
    var layout = ShareCardPreviewLayout(
        cardFrame: .zero,
        contentHeight: 0,
        isScrollable: false,
        slit: ShareCardGenieSlit(edge: .top, depth: 0, center: 0),
        neckWidth: 90,
        cornerRadius: 18,
        islandBaseRect: nil,
        housingBaseRect: nil,
        popoverPlacement: .compactSheet,
        showsPreview: false
    )
    var measuredSheetTop: CGFloat?
    var isAnimating = true
    var scrollOffset: CGFloat = 0
    var maxScrollOffset: CGFloat = 0
    /// Pre-rendered drop-shadow plate shared between animated and settled states for a pixel-identical handoff.
    var shadowPlate: UIImage?
    private var shadowPlateKey: (CGSize, CGFloat, CGFloat)?
    /// Bounded viewport image (with baked drop shadow) rendered at screen scale for the 120 Hz Metal genie shader.
    var transitionSnapshot: UIImage?
    /// Incremented once the open animation lands so long cards briefly flash their native scroll indicator.
    var flashIndicatorToken = 0
    @ObservationIgnored var onRegionsChange: ((ShareCardReservedRegions) -> Void)?

    init(card: ShareCardImage) {
        self.card = card
    }

    var showTopEdgeFade: Bool {
        layout.isScrollable && scrollOffset > 2
    }

    var showBottomEdgeFade: Bool {
        layout.isScrollable && (maxScrollOffset - scrollOffset) > 2
    }

    @discardableResult
    func update(containerSize: CGSize, layout: ShareCardPreviewLayout, scale: CGFloat) -> Bool {
        let sizeChanged = self.containerSize != containerSize || self.layout != layout
        self.containerSize = containerSize
        self.layout = layout
        if layout.showsPreview {
            self.maxScrollOffset = max(0, layout.contentHeight - layout.cardFrame.height)
            self.scrollOffset = min(max(0, scrollOffset), maxScrollOffset)
        } else {
            // Preserve the last visible reading offset while the preview is temporarily hidden (e.g. compact-height
            // landscape) so rotating back to portrait restores where the user left off.
            self.maxScrollOffset = 0
        }
        if sizeChanged {
            ensureShadowPlate(scale: scale)
            if isAnimating {
                prepareSnapshotForTransition(scale: scale)
            } else {
                transitionSnapshot = nil
            }
        }
        return sizeChanged
    }

    func didSettle() {
        if layout.isScrollable {
            flashIndicatorToken += 1
        }
    }

    /// Renders the shared drop-shadow plate once per `(cardFrame.size, cornerRadius, scale)` in standard 8-bit sRGB so
    /// the settled SwiftUI card and the Metal `CAMetalLayer` frames match bit-for-bit on handoff.
    private func ensureShadowPlate(scale: CGFloat) {
        guard layout.showsPreview, layout.cardFrame.width > 1, layout.cardFrame.height > 1 else {
            shadowPlate = nil
            shadowPlateKey = nil
            return
        }
        let cardSize = layout.cardFrame.size
        let radius = layout.cornerRadius
        if let key = shadowPlateKey, key.0 == cardSize, key.1 == radius, key.2 == scale, shadowPlate != nil {
            return
        }
        let pad = Self.shadowPad
        let canvasSize = CGSize(width: cardSize.width + pad * 2, height: cardSize.height + pad * 2)
        let cardBounds = CGRect(origin: CGPoint(x: pad, y: pad), size: cardSize)
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        format.preferredRange = .standard
        shadowPlate = UIGraphicsImageRenderer(size: canvasSize, format: format).image { context in
            let cg = context.cgContext
            let clip = UIBezierPath(roundedRect: cardBounds, cornerRadius: radius)
            cg.setShadow(
                offset: Self.shadowOffset,
                blur: Self.shadowBlur,
                color: UIColor.black.withAlphaComponent(Self.shadowOpacity).cgColor
            )
            UIColor(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF5 / 255, alpha: 1).setFill()
            clip.fill()
        }
        shadowPlateKey = (cardSize, radius, scale)
    }

    /// Renders only the currently visible rounded card viewport (with active scroll-edge fades and the shared drop
    /// shadow baked inside `shadowPad`) into a compact sRGB `UIImage` so the Metal genie shader stays fast and
    /// texture-bounded even for very long share cards.
    func prepareSnapshotForTransition(scale: CGFloat) {
        guard layout.showsPreview, layout.cardFrame.width > 1, layout.cardFrame.height > 1 else {
            transitionSnapshot = nil
            return
        }
        ensureShadowPlate(scale: scale)
        let cardSize = layout.cardFrame.size
        let pad = Self.shadowPad
        let canvasSize = CGSize(width: cardSize.width + pad * 2, height: cardSize.height + pad * 2)
        let cardBounds = CGRect(origin: CGPoint(x: pad, y: pad), size: cardSize)

        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        format.opaque = false
        format.preferredRange = .standard
        let renderer = UIGraphicsImageRenderer(size: canvasSize, format: format)
        let image = card.image
        let contentHeight = layout.isScrollable ? layout.contentHeight : cardSize.height
        let offset = min(max(0, scrollOffset), max(0, contentHeight - cardSize.height))
        let topFade = showTopEdgeFade
        let bottomFade = showBottomEdgeFade
        let radius = layout.cornerRadius
        let plate = shadowPlate

        transitionSnapshot = renderer.image { context in
            let cg = context.cgContext
            let clip = UIBezierPath(roundedRect: cardBounds, cornerRadius: radius)

            // 1. Draw the exact same drop-shadow plate used behind `settledCard`.
            plate?.draw(in: CGRect(origin: .zero, size: canvasSize))

            // 2. Draw clipped card viewport and active paper edge fades.
            cg.saveGState()
            clip.addClip()
            image.draw(in: CGRect(x: pad, y: pad - offset, width: cardSize.width, height: contentHeight))

            if topFade {
                Self.drawEdgeFade(in: cg, rect: CGRect(x: pad, y: pad, width: cardSize.width, height: 32), topToBottom: true)
            }
            if bottomFade {
                Self.drawEdgeFade(
                    in: cg,
                    rect: CGRect(x: pad, y: pad + cardSize.height - 36, width: cardSize.width, height: 36),
                    topToBottom: false
                )
            }

            // Crisp hairline matching the live card frame.
            cg.setStrokeColor(UIColor(white: 0, alpha: 0.08).cgColor)
            cg.setLineWidth(0.5)
            let strokePath = UIBezierPath(roundedRect: cardBounds.insetBy(dx: 0.25, dy: 0.25), cornerRadius: max(0, radius - 0.25))
            cg.addPath(strokePath.cgPath)
            cg.strokePath()
            cg.restoreGState()
        }
    }

    /// Draws the soft paper-colored gradient that indicates scrollable overflow past the top or bottom card edge.
    private static func drawEdgeFade(in context: CGContext, rect: CGRect, topToBottom: Bool) {
        let paper = UIColor(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF5 / 255, alpha: 0.94).cgColor
        let clear = UIColor(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF5 / 255, alpha: 0).cgColor
        let colors = (topToBottom ? [paper, clear] : [clear, paper]) as CFArray
        guard let gradient = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: colors, locations: [0, 1]) else {
            return
        }
        context.drawLinearGradient(
            gradient,
            start: CGPoint(x: rect.midX, y: rect.minY),
            end: CGPoint(x: rect.midX, y: rect.maxY),
            options: []
        )
    }
}

/// Renders the settled interactive floating share card (static or scrollable). The 120 Hz Metal genie transitions
/// render in `ShareCardGenieMetalView` above this hosting view, while Reduce Motion / non-Metal environments fade this
/// view directly.
private struct ShareCardStageView: View {
    let model: ShareCardStageModel

    private static let paperColor = Color(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF5 / 255)

    var body: some View {
        ZStack(alignment: .topLeading) {
            if model.layout.showsPreview, model.containerSize.width > 0 {
                settledCard(in: model.layout.cardFrame)
                    .allowsHitTesting(!model.isAnimating)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background { ShareCardRegionObserver { model.onRegionsChange?($0) } }
        .ignoresSafeArea()
    }

    @ViewBuilder private func settledCard(in frame: CGRect) -> some View {
        let shape = RoundedRectangle(cornerRadius: model.layout.cornerRadius, style: .continuous)
        ZStack {
            if model.layout.isScrollable {
                ShareCardScrollView(
                    image: model.card.image,
                    contentSize: CGSize(width: frame.width, height: model.layout.contentHeight),
                    initialOffset: model.scrollOffset,
                    flashIndicatorToken: model.flashIndicatorToken,
                    onScroll: { offset, maxOffset in
                        model.scrollOffset = offset
                        model.maxScrollOffset = maxOffset
                    }
                )
                .accessibilityIdentifier("shareImagePreviewScroll")
            } else {
                Image(uiImage: model.card.image)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: frame.width, height: frame.height)
            }
        }
        .frame(width: frame.width, height: frame.height)
        .overlay(alignment: .top) {
            if model.layout.isScrollable {
                LinearGradient(
                    colors: [Self.paperColor.opacity(0.94), Self.paperColor.opacity(0)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 32)
                .opacity(model.showTopEdgeFade ? 1 : 0)
                .animation(.easeOut(duration: 0.16), value: model.showTopEdgeFade)
                .allowsHitTesting(false)
            }
        }
        .overlay(alignment: .bottom) {
            if model.layout.isScrollable {
                LinearGradient(
                    colors: [Self.paperColor.opacity(0), Self.paperColor.opacity(0.94)],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .frame(height: 36)
                .opacity(model.showBottomEdgeFade ? 1 : 0)
                .animation(.easeOut(duration: 0.16), value: model.showBottomEdgeFade)
                .allowsHitTesting(false)
            }
        }
        .clipShape(shape)
        .overlay {
            shape
                .strokeBorder(Color.black.opacity(0.08), lineWidth: 0.5)
                .allowsHitTesting(false)
        }
        .background {
            if let plate = model.shadowPlate {
                let pad = ShareCardStageModel.shadowPad
                Image(uiImage: plate)
                    .resizable()
                    .frame(width: frame.width + pad * 2, height: frame.height + pad * 2)
                    .allowsHitTesting(false)
            }
        }
        .position(x: frame.midX, y: frame.midY)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(Text("Share image preview"))
        .accessibilityIdentifier("shareImagePreviewCard")
    }
}

/// What an iPhone Duo reserves of the overlay, in its coordinates.
struct ShareCardReservedRegions: Equatable {
    /// The hinge's division, active or not.
    var division: CGRect?
    /// The sensor housing, without the margins the system keeps around it.
    var occlusion: CGRect?
}

/// Observes the regions an iPhone Duo reserves on iOS 27.1+ without interfering with hit testing.
private struct ShareCardRegionObserver: View {
    let onChange: (ShareCardReservedRegions) -> Void

    var body: some View {
        #if canImport(SwiftUI, _version: 8.0.85)
        if #available(iOS 27.1, *) {
            Color.clear
                .allowsHitTesting(false)
                .onGeometryChange(for: ShareCardReservedRegions.self) { proxy in
                    // The status column around the housing is an occlusion too: the housing is the smallest.
                    let housing = proxy.reservedRegions(kind: .occlusion)
                        .min { $0.frame.width * $0.frame.height < $1.frame.width * $1.frame.height }
                    return ShareCardReservedRegions(
                        division: proxy.reservedRegions(kind: .division, options: .includeInactive).first?.frame,
                        occlusion: housing.map { region in
                            CGRect(
                                x: region.frame.minX + region.margins.leading,
                                y: region.frame.minY + region.margins.top,
                                width: region.frame.width - region.margins.leading - region.margins.trailing,
                                height: region.frame.height - region.margins.top - region.margins.bottom
                            )
                        }
                    )
                } action: { _, newValue in
                    onChange(newValue)
                }
        } else {
            Color.clear.allowsHitTesting(false)
        }
        #else
        Color.clear.allowsHitTesting(false)
        #endif
    }
}

/// Native `UIScrollView` host for long share cards, giving silky momentum scrolling, accurate offset reporting for
/// top/bottom paper edge fades, and a native indicator flash once the genie animation lands.
private struct ShareCardScrollView: UIViewRepresentable {
    let image: UIImage
    let contentSize: CGSize
    let initialOffset: CGFloat
    let flashIndicatorToken: Int
    let onScroll: (CGFloat, CGFloat) -> Void

    func makeCoordinator() -> Coordinator { Coordinator(onScroll: onScroll) }

    func makeUIView(context: Context) -> UIScrollView {
        let scroll = UIScrollView()
        scroll.backgroundColor = UIColor(red: 0xF5 / 255, green: 0xF5 / 255, blue: 0xF5 / 255, alpha: 1)
        scroll.indicatorStyle = .black
        scroll.showsHorizontalScrollIndicator = false
        scroll.showsVerticalScrollIndicator = true
        scroll.alwaysBounceVertical = true
        scroll.contentInsetAdjustmentBehavior = .never
        scroll.accessibilityIdentifier = "shareImagePreviewScroll"

        let imageView = UIImageView(image: image)
        imageView.contentMode = .scaleToFill
        imageView.frame = CGRect(origin: .zero, size: contentSize)
        scroll.addSubview(imageView)
        scroll.contentSize = contentSize
        context.coordinator.pendingInitialOffset = initialOffset
        if initialOffset > 0 {
            scroll.contentOffset = CGPoint(x: 0, y: initialOffset)
        }
        scroll.delegate = context.coordinator
        context.coordinator.imageView = imageView
        return scroll
    }

    func updateUIView(_ scroll: UIScrollView, context: Context) {
        context.coordinator.onScroll = onScroll
        if let imageView = context.coordinator.imageView {
            if imageView.image !== image { imageView.image = image }
            if imageView.frame.size != contentSize {
                imageView.frame = CGRect(origin: .zero, size: contentSize)
                scroll.contentSize = contentSize
            }
        }
        let maxOffset = max(0, scroll.contentSize.height - scroll.bounds.height)
        if !context.coordinator.didRestoreInitialOffset, scroll.bounds.height > 1 {
            context.coordinator.didRestoreInitialOffset = true
            let clamped = min(max(0, context.coordinator.pendingInitialOffset), maxOffset)
            if abs(scroll.contentOffset.y - clamped) > 0.5 {
                scroll.contentOffset = CGPoint(x: 0, y: clamped)
            }
        }
        context.coordinator.report(scroll: scroll, maxOffset: maxOffset)

        if flashIndicatorToken > context.coordinator.lastFlashToken {
            context.coordinator.lastFlashToken = flashIndicatorToken
            // Brief indicator flash once settled so the member sees immediately that long cards scroll.
            DispatchQueue.main.async {
                scroll.flashScrollIndicators()
            }
        }
    }

    @MainActor final class Coordinator: NSObject, UIScrollViewDelegate {
        var onScroll: (CGFloat, CGFloat) -> Void
        weak var imageView: UIImageView?
        var lastFlashToken = 0
        var pendingInitialOffset: CGFloat = 0
        var didRestoreInitialOffset = false
        private var lastReportedOffset: CGFloat = -1
        private var lastReportedMax: CGFloat = -1

        init(onScroll: @escaping (CGFloat, CGFloat) -> Void) {
            self.onScroll = onScroll
        }

        func scrollViewDidScroll(_ scrollView: UIScrollView) {
            let maxOffset = max(0, scrollView.contentSize.height - scrollView.bounds.height)
            report(scroll: scrollView, maxOffset: maxOffset)
        }

        func report(scroll: UIScrollView, maxOffset: CGFloat) {
            let offset = max(0, scroll.contentOffset.y)
            guard abs(offset - lastReportedOffset) > 0.5 || abs(maxOffset - lastReportedMax) > 0.5 else { return }
            lastReportedOffset = offset
            lastReportedMax = maxOffset
            onScroll(offset, maxOffset)
        }
    }
}
