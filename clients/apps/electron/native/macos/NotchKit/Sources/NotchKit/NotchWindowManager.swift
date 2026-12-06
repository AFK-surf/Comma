import AppKit
import SwiftUI

@MainActor
final class NotchWindowManager {
    private var window: NotchWindow?
    private var hostingView: NotchPassthroughHostingView<NotchRootView>?
    private var lastPresentationState: NotchRuntimeModel.PresentationState = .collapsed
    private var glassStabilizationTask: Task<Void, Never>?

    func syncWindow(with model: NotchRuntimeModel) {
        guard model.overlayWindowFrame != .zero else { return }

        if window == nil || window?.screen?.notchDisplayID != model.selectedDisplayID {
            recreateWindow(with: model)
        }

        guard let window, let hostingView else { return }

        if hasMeaningfulFrameChange(window.frame, model.overlayWindowFrame) {
            window.setFrame(model.overlayWindowFrame, display: false)
        }
        let hostingFrame = NSRect(origin: .zero, size: model.overlayWindowFrame.size)
        if hasMeaningfulFrameChange(hostingView.frame, hostingFrame) {
            hostingView.frame = hostingFrame
        }
        hostingView.interactivePointProvider = { [weak model] point in
            model?.containsInteractivePoint(point) == true
        }

        if model.windowShouldBeVisible {
            updateMousePassthrough(for: NSEvent.mouseLocation, window: window, model: model)
            presentWindow(window, for: model)
            syncGlassStabilization(
                for: model,
                window: window,
                didEnterExpanded: lastPresentationState != .expanded
                    && model.presentationState == .expanded
            )
        } else {
            stopGlassStabilization()
            window.ignoresMouseEvents = true
            window.orderOut(nil)
        }
        lastPresentationState = model.presentationState
    }

    func updateMousePassthrough(at screenPoint: NSPoint, with model: NotchRuntimeModel) {
        guard let window, model.windowShouldBeVisible else { return }
        updateMousePassthrough(for: screenPoint, window: window, model: model)
    }

    private func updateMousePassthrough(
        for screenPoint: NSPoint,
        window: NotchWindow,
        model: NotchRuntimeModel
    ) {
        let shouldIgnore = !model.containsInteractivePoint(screenPoint)
        if window.ignoresMouseEvents != shouldIgnore {
            window.ignoresMouseEvents = shouldIgnore
        }
    }

    func close() {
        stopGlassStabilization()
        window?.close()
        hostingView = nil
        window = nil
        lastPresentationState = .collapsed
    }

    private func recreateWindow(with model: NotchRuntimeModel) {
        close()

        let window = NotchWindow(
            contentRect: model.overlayWindowFrame,
            styleMask: [.borderless, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )

        let hostingView = NotchPassthroughHostingView(
            rootView: NotchRootView(model: model)
        )
        hostingView.frame = .init(origin: .zero, size: model.overlayWindowFrame.size)
        hostingView.autoresizingMask = [.width, .height]
        hostingView.interactivePointProvider = { [weak model] point in
            model?.containsInteractivePoint(point) == true
        }
        hostingView.configureTransparentBacking()

        window.contentView = hostingView
        window.contentView?.configureTransparentBackingIfPossible()

        self.window = window
        self.hostingView = hostingView
    }

    private func presentWindow(_ window: NotchWindow, for model: NotchRuntimeModel) {
        if model.presentationState == .expanded {
            let enteringExpanded = lastPresentationState != .expanded
            if enteringExpanded && model.lastExpandWasUserInitiated {
                focusGlassWindow(window)
            } else {
                window.orderFrontRegardless()
            }
        } else {
            window.orderFrontRegardless()
        }
    }

    private func focusGlassWindow(_ window: NotchWindow) {
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()

        Task { @MainActor [weak window] in
            await Task.yield()
            guard let window, window.isVisible else { return }
            window.contentView?.configureTransparentBackingIfPossible()
            window.orderFrontRegardless()
        }
    }

    private func syncGlassStabilization(
        for model: NotchRuntimeModel,
        window: NotchWindow,
        didEnterExpanded: Bool
    ) {
        let usesExpandedGlass = model.configuration.materialStyle == .liquidGlass
            && model.presentationState == .expanded
        guard usesExpandedGlass else {
            stopGlassStabilization()
            return
        }
        guard didEnterExpanded, glassStabilizationTask == nil else { return }

        // AppKit can briefly replace the hosting view's transparent backing while
        // a newly-expanded window settles its glass effect. Reassert backing and
        // front order without re-requesting key focus (which would steal keyboard
        // focus from other apps or the Check computer viewer).
        glassStabilizationTask = Task { @MainActor [weak window] in
            let delays: [UInt64] = [120_000_000, 330_000_000, 450_000_000]
            for delay in delays {
                try? await Task.sleep(nanoseconds: delay)
                guard !Task.isCancelled, let window, window.isVisible else { return }
                window.contentView?.configureTransparentBackingIfPossible()
                window.orderFrontRegardless()
            }
        }
    }

    private func stopGlassStabilization() {
        glassStabilizationTask?.cancel()
        glassStabilizationTask = nil
    }

    private func hasMeaningfulFrameChange(_ lhs: NSRect, _ rhs: NSRect) -> Bool {
        abs(lhs.origin.x - rhs.origin.x) > 0.5
            || abs(lhs.origin.y - rhs.origin.y) > 0.5
            || abs(lhs.size.width - rhs.size.width) > 0.5
            || abs(lhs.size.height - rhs.size.height) > 0.5
    }
}

private final class NotchPassthroughHostingView<Content: View>: NSHostingView<Content> {
    var interactivePointProvider: ((NSPoint) -> Bool)?

    override var isOpaque: Bool { false }

    override var intrinsicContentSize: NSSize {
        NSSize(width: NSView.noIntrinsicMetric, height: NSView.noIntrinsicMetric)
    }

    required init(rootView: Content) {
        super.init(rootView: rootView)
        configureTransparentBacking()
    }

    @available(*, unavailable)
    required init?(coder _: NSCoder) { nil }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        configureTransparentBacking()
        window?.contentView?.configureTransparentBackingIfPossible()
    }

    override func layout() {
        super.layout()
        configureTransparentBacking()
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let window else { return nil }
        let screenPoint = window.convertPoint(toScreen: point)
        guard interactivePointProvider?(screenPoint) == true else { return nil }
        return super.hitTest(point) ?? self
    }

    override func acceptsFirstMouse(for _: NSEvent?) -> Bool {
        true
    }

    func configureTransparentBacking() {
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
    }
}

private extension NSView {
    func configureTransparentBackingIfPossible() {
        wantsLayer = true
        layer?.isOpaque = false
        layer?.backgroundColor = NSColor.clear.cgColor
        layer?.masksToBounds = false
    }
}
