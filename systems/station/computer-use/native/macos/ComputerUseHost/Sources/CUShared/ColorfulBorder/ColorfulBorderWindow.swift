import AppKit

/// Computed AppKit window frame and shader-local `innerRect` for `ColorfulBorderWindow`.
public struct ColorfulBorderPlacement: Equatable, Sendable {
    public let windowFrame: CGRect
    public let innerRect: CGRect

    public init(windowFrame: CGRect, innerRect: CGRect) {
        self.windowFrame = windowFrame
        self.innerRect = innerRect
    }
}

/// NSWindow that hosts a `ColorfulBorderView` and positions itself around a
/// target rectangle. Adapted from the legacy ComputerUse
/// `DimmedWorkspace/ColorfulBorderWindow.swift` implementation to preserve its
/// proven overlay ordering and visibility behavior.
final class ColorfulBorderWindow: NSWindow {
    let borderView: ColorfulBorderView

    nonisolated static let glowPadding: CGFloat = 80
    static let glowScale: CGFloat = 0.7

    init() {
        borderView = ColorfulBorderView(frame: .zero)

        super.init(
            contentRect: .zero,
            styleMask: .borderless,
            backing: .buffered,
            defer: false
        )

        isReleasedWhenClosed = false
        animationBehavior = .none
        backgroundColor = .clear
        isOpaque = false
        hasShadow = false
        ignoresMouseEvents = true
        collectionBehavior = [.transient, .canJoinAllSpaces, .ignoresCycle]
        level = .normal

        alphaValue = 0
        contentView = borderView
    }

    private var fadeInWorkItem: DispatchWorkItem?

    func fadeIn() {
        fadeInWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            NSAnimationContext.runAnimationGroup { context in
                context.duration = 0.3
                self.animator().alphaValue = 1
            }
        }
        fadeInWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: workItem)
    }

    func resetFade() {
        fadeInWorkItem?.cancel()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            self.animator().alphaValue = 0
        }
        fadeIn()
    }

    override func constrainFrameRect(_ frameRect: NSRect, to _: NSScreen?) -> NSRect {
        frameRect
    }

    /// Pure placement math: expands `appKitTargetFrame` by `glowPadding` (+2pt chrome inset)
    /// and optionally clips the resulting overlay window to `clipToAppKitBounds` so glow
    /// margins on a secondary virtual display never bleed onto adjacent physical displays,
    /// while shifting `innerRect` so the shader remains pixel-aligned with the target window.
    ///
    /// Returns `nil` when `appKitTargetFrame` is empty or when `clipToAppKitBounds` is set
    /// and the target window itself does not intersect the clipped display (> 1pt in both axes),
    /// ensuring the border is hidden instead of falling back to an unclipped physical-screen frame
    /// or painting an orphan glow sliver for an off-display window.
    nonisolated static func computePlacement(
        appKitTargetFrame: CGRect,
        glowPadding: CGFloat = ColorfulBorderWindow.glowPadding,
        clipToAppKitBounds: CGRect? = nil
    ) -> ColorfulBorderPlacement? {
        guard !appKitTargetFrame.isEmpty else { return nil }
        let extendedFrame = appKitTargetFrame.insetBy(dx: -2, dy: -2)
        let unclippedFrame = extendedFrame.insetBy(dx: -glowPadding, dy: -glowPadding)
        let windowFrame: CGRect
        if let clip = clipToAppKitBounds, !clip.isEmpty {
            let targetIntersection = appKitTargetFrame.intersection(clip)
            guard !targetIntersection.isNull,
                  targetIntersection.width > 1,
                  targetIntersection.height > 1
            else {
                return nil
            }
            let clipped = unclippedFrame.intersection(clip)
            guard !clipped.isNull, clipped.width > 1, clipped.height > 1 else {
                return nil
            }
            windowFrame = clipped
        } else {
            windowFrame = unclippedFrame
        }
        let innerRect = CGRect(
            x: extendedFrame.minX - windowFrame.minX,
            y: extendedFrame.minY - windowFrame.minY,
            width: extendedFrame.width,
            height: extendedFrame.height
        )
        return ColorfulBorderPlacement(windowFrame: windowFrame, innerRect: innerRect)
    }

    /// `focusedWindowBounds` and optional `clipToScreenBounds` are in AX (Quartz)
    /// screen space — y-down from the top-left of the primary display, matching `kCGWindowBounds`.
    /// Returns `true` when the border is visible and anchored, or `false` when hidden because
    /// the target window lies outside `clipToScreenBounds`.
    @discardableResult
    func update(
        focusedWindowBounds: CGRect,
        anchorWindowNumber: Int,
        cornerRadius: CGFloat,
        clipToScreenBounds: CGRect? = nil
    ) -> Bool {
        let appKitFrame = Self.appKitRect(fromScreenRect: focusedWindowBounds)
        let appKitClip = clipToScreenBounds.map(Self.appKitRect(fromScreenRect:))
        guard let placement = Self.computePlacement(
            appKitTargetFrame: appKitFrame,
            glowPadding: Self.glowPadding,
            clipToAppKitBounds: appKitClip
        ) else {
            orderOut(nil)
            return false
        }

        // Only opt into `.fullScreenAuxiliary` when clipped to an isolated virtual display
        // so plain background mode never floats an orphaned border onto a user's full-screen Space.
        let desiredBehavior: NSWindow.CollectionBehavior = (clipToScreenBounds != nil)
            ? [.transient, .fullScreenAuxiliary, .canJoinAllSpaces, .ignoresCycle]
            : [.transient, .canJoinAllSpaces, .ignoresCycle]
        if collectionBehavior != desiredBehavior {
            collectionBehavior = desiredBehavior
        }

        setFrame(placement.windowFrame, display: true)

        borderView.updateGeometry(.init(
            innerRect: placement.innerRect,
            cornerRadius: cornerRadius,
            glowScale: Self.glowScale
        ))

        order(.below, relativeTo: anchorWindowNumber)
        return true
    }

    /// Inlined equivalent of legacy `DesktopCoordinateSpace.appKitRect(fromScreenRect:)`.
    private static func appKitRect(fromScreenRect rect: CGRect) -> CGRect {
        let bridgeHeight = CGDisplayBounds(CGMainDisplayID()).height
        return CGRect(
            x: rect.minX,
            y: bridgeHeight - rect.maxY,
            width: rect.width,
            height: rect.height
        )
    }
}
