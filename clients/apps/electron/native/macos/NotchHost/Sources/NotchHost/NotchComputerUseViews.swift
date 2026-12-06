import AppKit
import CoreGraphics
import Foundation
import QuartzCore
import SwiftUI

/// Thread-safe live preview frame store that pushes decoded `CGImage` thumbnails
/// straight to registered `CALayer`s without triggering SwiftUI layout passes or
/// `NotchController.update(scene:)` calls per frame.
final class NotchPreviewFrameStore: @unchecked Sendable {
    private final class WeakLayerBox {
        weak var layer: CALayer?
        init(_ layer: CALayer) { self.layer = layer }
    }

    private let lock = NSLock()
    private var generation: UInt64 = 0
    private var targets: [ObjectIdentifier: WeakLayerBox] = [:]
    private var latestImage: CGImage?

    func register(_ layer: CALayer) {
        let current: CGImage? = lock.withLock {
            targets[ObjectIdentifier(layer)] = WeakLayerBox(layer)
            return latestImage
        }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.contents = current
        CATransaction.commit()
    }

    func unregister(_ layer: CALayer) {
        _ = lock.withLock {
            targets.removeValue(forKey: ObjectIdentifier(layer))
        }
    }

    func setActiveGeneration(_ newGeneration: UInt64) {
        let shouldCommit: Bool = lock.withLock {
            guard newGeneration > generation else { return false }
            generation = newGeneration
            latestImage = nil
            return true
        }
        if shouldCommit {
            commitLatestToLiveLayers()
        }
    }

    func clear(forGeneration expectedGeneration: UInt64? = nil) {
        let shouldCommit: Bool = lock.withLock {
            if let expectedGeneration, generation != expectedGeneration {
                return false
            }
            latestImage = nil
            return true
        }
        if shouldCommit {
            commitLatestToLiveLayers()
        }
    }

    func deliver(_ image: CGImage, generation expectedGeneration: UInt64) {
        let shouldCommit: Bool = lock.withLock {
            guard generation == expectedGeneration else { return false }
            latestImage = image
            return true
        }
        if shouldCommit {
            commitLatestToLiveLayers()
        }
    }

    /// Snapshot for tests and offscreen rendering.
    func setPreviewImageForTesting(_ image: CGImage?) {
        lock.withLock {
            latestImage = image
        }
        commitLatestToLiveLayers()
    }

    private func collectLiveLayersLocked() -> [CALayer] {
        var live: [CALayer] = []
        var stale: [ObjectIdentifier] = []
        for (id, box) in targets {
            if let layer = box.layer {
                live.append(layer)
            } else {
                stale.append(id)
            }
        }
        for id in stale {
            targets.removeValue(forKey: id)
        }
        return live
    }

    private func commitLatestToLiveLayers() {
        if Thread.isMainThread {
            applyLatestToLiveLayersOnMain()
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.applyLatestToLiveLayersOnMain()
            }
        }
    }

    private func applyLatestToLiveLayersOnMain() {
        let (image, layers): (CGImage?, [CALayer]) = lock.withLock {
            (latestImage, collectLiveLayersLocked())
        }
        guard !layers.isEmpty else { return }
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        for layer in layers {
            layer.contents = image
        }
        CATransaction.commit()
    }
}

struct NotchComputerUsePreviewView: NSViewRepresentable {
    let store: NotchPreviewFrameStore

    func makeNSView(context: Context) -> NotchPreviewSurfaceNSView {
        let view = NotchPreviewSurfaceNSView()
        view.attach(to: store)
        return view
    }

    func updateNSView(_ nsView: NotchPreviewSurfaceNSView, context: Context) {
        nsView.attach(to: store)
    }

    static func dismantleNSView(_ nsView: NotchPreviewSurfaceNSView, coordinator: ()) {
        nsView.detach()
    }
}

final class NotchPreviewSurfaceNSView: NSView {
    private weak var boundStore: NotchPreviewFrameStore?
    let contentLayer = CALayer()

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        wantsLayer = true
        layer?.masksToBounds = true
        layer?.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1.0).cgColor

        contentLayer.frame = bounds
        contentLayer.autoresizingMask = [.layerWidthSizable, .layerHeightSizable]
        contentLayer.contentsGravity = .resizeAspectFill
        contentLayer.minificationFilter = .trilinear
        contentLayer.masksToBounds = true
        contentLayer.backgroundColor = NSColor(calibratedWhite: 0.08, alpha: 1.0).cgColor
        layer?.addSublayer(contentLayer)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        contentLayer.frame = bounds
        CATransaction.commit()
    }

    func attach(to store: NotchPreviewFrameStore) {
        if boundStore === store { return }
        detach()
        boundStore = store
        store.register(contentLayer)
    }

    func detach() {
        boundStore?.unregister(contentLayer)
        boundStore = nil
    }
}

enum NotchUnifiedMetrics {
    static let compactPreviewSize = CGSize(width: 28, height: 18)
    static let compactPreviewCornerRadius: CGFloat = 4
    static let compactLeadingMinimumTitleWidth: CGFloat = 36

    static let expandedWidth: CGFloat = 600
    static let expandedOnlyWidth: CGFloat = 520
    static let expandedHorizontalPadding: CGFloat = 16
    static let expandedTopInset: CGFloat = 8
    static let expandedBottomInset: CGFloat = 16

    // Hero card inside the 600pt unified expanded surface (18pt corner radius matches task cards).
    static let heroCardCornerRadius: CGFloat = 18
    static let heroCardPadding: CGFloat = 10
    static let heroPreviewSizeMerged = CGSize(width: 176, height: 110)
    static let heroPreviewSizeStandalone = CGSize(width: 216, height: 135)
    static let heroPreviewCornerRadius: CGFloat = 10
    static let heroPreviewToDetailsGap: CGFloat = 14
    static let actionRowHeight: CGFloat = 26

    static let sectionGap: CGFloat = 12
    static let tasksSectionHeaderHeight: CGFloat = 20
    static let tasksSectionHeaderGap: CGFloat = 8
    static let taskRowHeight: CGFloat = 48
    static let taskRowSpacing: CGFloat = 10
    static let maximumUnifiedExpandedHeight: CGFloat = 380

    static func computerUseOnlyExpandedSize(notchHeight: CGFloat) -> CGSize {
        let cardHeight = heroPreviewSizeStandalone.height + heroCardPadding * 2
        let height = notchHeight + expandedTopInset + cardHeight + expandedBottomInset
        return CGSize(width: expandedOnlyWidth, height: height)
    }

    static func unifiedExpandedSize(taskCount: Int, notchHeight: CGFloat) -> CGSize {
        let heroCardHeight = heroPreviewSizeMerged.height + heroCardPadding * 2
        let rowsHeight = CGFloat(taskCount) * taskRowHeight
            + CGFloat(max(0, taskCount - 1)) * taskRowSpacing
        let total = notchHeight
            + expandedTopInset
            + heroCardHeight
            + sectionGap
            + tasksSectionHeaderHeight
            + tasksSectionHeaderGap
            + rowsHeight
            + expandedBottomInset
        return CGSize(
            width: expandedWidth,
            height: min(total, maximumUnifiedExpandedHeight)
        )
    }

    /// True only when the task cards actually exceed the available scroll height
    /// in the merged expanded view, so bottom edge blur never appears needlessly.
    static func unifiedTasksOverflow(taskCount: Int, notchHeight: CGFloat) -> Bool {
        let heroCardHeight = heroPreviewSizeMerged.height + heroCardPadding * 2
        let chrome = notchHeight
            + expandedTopInset
            + heroCardHeight
            + sectionGap
            + tasksSectionHeaderHeight
            + tasksSectionHeaderGap
            + expandedBottomInset
        let availableRowsHeight = max(0, maximumUnifiedExpandedHeight - chrome)
        let neededRowsHeight = CGFloat(taskCount) * taskRowHeight
            + CGFloat(max(0, taskCount - 1)) * taskRowSpacing
        return neededRowsHeight > availableRowsHeight + 1
    }
}

/// Compact leading slot when Computer Use is active (alone or merged with Tasks).
/// Shows the live virtual desktop mini-thumbnail and progressively reveals the
/// headline when `availableWidth` allows, keeping narrow 32pt notches clear of the camera.
struct CommaNotchComputerUseCompactLeadingView: View {
    let session: NotchBridgeComputerUseState
    let previewStore: NotchPreviewFrameStore
    let availableWidth: CGFloat

    private static let previewToTitleGap: CGFloat = 8

    private var titleWidth: CGFloat {
        max(0, availableWidth - NotchUnifiedMetrics.compactPreviewSize.width - Self.previewToTitleGap)
    }

    private var showsTitle: Bool {
        titleWidth >= NotchUnifiedMetrics.compactLeadingMinimumTitleWidth
    }

    var body: some View {
        let thumbShape = RoundedRectangle(
            cornerRadius: NotchUnifiedMetrics.compactPreviewCornerRadius,
            style: .continuous
        )
        HStack(alignment: .center, spacing: Self.previewToTitleGap) {
            NotchComputerUsePreviewView(store: previewStore)
                .frame(
                    width: NotchUnifiedMetrics.compactPreviewSize.width,
                    height: NotchUnifiedMetrics.compactPreviewSize.height
                )
                .clipShape(thumbShape)
                .overlay(
                    thumbShape
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                        .allowsHitTesting(false)
                )

            if showsTitle {
                NotchComputerUseShimmerText(
                    text: session.headline,
                    font: .system(size: 12, weight: .semibold, design: .rounded),
                    base: Color.white.opacity(session.isShowingActiveSpinner ? 0.62 : 0.88),
                    highlight: Color.white.opacity(0.98),
                    animated: session.isShowingActiveSpinner
                )
                .frame(width: titleWidth, height: 18, alignment: .leading)
                .clipped()
                .transition(.opacity)
            }
        }
        .frame(width: availableWidth, alignment: .leading)
    }
}

/// Compact trailing slot when Computer Use is active.
/// Shows the live activity ring / pause glyph, plus the rolling task count when
/// Tasks are also active, adapting cleanly down to 32pt narrow widths.
struct CommaNotchComputerUseCompactTrailingView: View {
    let session: NotchBridgeComputerUseState
    let taskCount: Int
    let availableWidth: CGFloat

    private var showsGlyphBesideCount: Bool {
        guard taskCount > 0 else { return true }
        let minimumWidth: CGFloat = taskCount >= 100 ? 44 : (taskCount >= 10 ? 38 : 34)
        return availableWidth >= minimumWidth
    }

    private var glyphSize: CGFloat {
        (taskCount > 0 && availableWidth < 44) ? 11 : 13
    }

    private var itemSpacing: CGFloat {
        availableWidth < 44 ? 4 : 6
    }

    var body: some View {
        HStack(alignment: .center, spacing: itemSpacing) {
            Spacer(minLength: 0)

            if showsGlyphBesideCount {
                NotchComputerUseStatusGlyph(
                    isShowingActiveSpinner: session.isShowingActiveSpinner,
                    isPaused: session.isPaused,
                    size: glyphSize,
                    lineWidth: 1.5
                )
            }

            if taskCount > 0 {
                CommaNotchRollingNumberText(number: taskCount)
            }
        }
        .frame(width: availableWidth, alignment: .trailing)
    }
}

/// Unified expanded view when BOTH Computer Use and Tasks are active.
/// Renders the Computer Use live hero card above the scrollable Tasks list
/// inside one seamless 600pt Liquid Glass surface.
struct CommaNotchUnifiedExpandedView: View {
    let session: NotchBridgeComputerUseState
    let previewStore: NotchPreviewFrameStore
    let tasks: [CommaNotchScenePayloadTask]
    let tasksSectionTitle: String
    let openChatLabel: String
    let dismissTaskLabel: String
    let notchHeight: CGFloat
    let onCheckComputer: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onStop: () -> Void
    let onOpenTask: (String) -> Void
    let onDismissTask: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CommaNotchComputerUseCardView(
                session: session,
                previewStore: previewStore,
                previewSize: NotchUnifiedMetrics.heroPreviewSizeMerged,
                onCheckComputer: onCheckComputer,
                onPause: onPause,
                onResume: onResume,
                onStop: onStop
            )
            .padding(.top, NotchUnifiedMetrics.expandedTopInset)

            HStack(alignment: .center, spacing: 8) {
                Text(tasksSectionTitle)
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.58))
                    .lineLimit(1)

                Spacer(minLength: 0)

                Text("\(tasks.count)")
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(.white.opacity(0.68))
                    .padding(.horizontal, 7)
                    .frame(height: 18)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.white.opacity(0.10))
                    )
            }
            .frame(height: NotchUnifiedMetrics.tasksSectionHeaderHeight)
            .padding(.top, NotchUnifiedMetrics.sectionGap)

            CommaNotchTaskListView(
                tasks: tasks,
                openChatLabel: openChatLabel,
                dismissTaskLabel: dismissTaskLabel,
                showsBottomBlur: NotchUnifiedMetrics.unifiedTasksOverflow(
                    taskCount: tasks.count,
                    notchHeight: notchHeight
                ),
                bottomInset: NotchUnifiedMetrics.expandedBottomInset,
                onOpen: onOpenTask,
                onDismiss: onDismissTask
            )
            .padding(.top, NotchUnifiedMetrics.tasksSectionHeaderGap)
        }
        .padding(.horizontal, NotchUnifiedMetrics.expandedHorizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Expanded view when Computer Use is active without Tasks.
struct CommaNotchComputerUseOnlyExpandedView: View {
    let session: NotchBridgeComputerUseState
    let previewStore: NotchPreviewFrameStore
    let onCheckComputer: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            CommaNotchComputerUseCardView(
                session: session,
                previewStore: previewStore,
                previewSize: NotchUnifiedMetrics.heroPreviewSizeStandalone,
                onCheckComputer: onCheckComputer,
                onPause: onPause,
                onResume: onResume,
                onStop: onStop
            )
            .padding(.top, NotchUnifiedMetrics.expandedTopInset)
            .padding(.bottom, NotchUnifiedMetrics.expandedBottomInset)
        }
        .padding(.horizontal, NotchUnifiedMetrics.expandedHorizontalPadding)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}

/// Computer Use live preview + status + action controls card used in both
/// CU-only and CU+Tasks merged expanded surfaces.
struct CommaNotchComputerUseCardView: View {
    let session: NotchBridgeComputerUseState
    let previewStore: NotchPreviewFrameStore
    let previewSize: CGSize
    let onCheckComputer: () -> Void
    let onPause: () -> Void
    let onResume: () -> Void
    let onStop: () -> Void

    @State private var isHoveringPreview = false
    @State private var isHoveringCheck = false
    @State private var isHoveringPause = false
    @State private var isHoveringStop = false

    var body: some View {
        let cardShape = RoundedRectangle(
            cornerRadius: NotchUnifiedMetrics.heroCardCornerRadius,
            style: .continuous
        )
        let previewShape = RoundedRectangle(
            cornerRadius: NotchUnifiedMetrics.heroPreviewCornerRadius,
            style: .continuous
        )

        HStack(alignment: .center, spacing: NotchUnifiedMetrics.heroPreviewToDetailsGap) {
            Button(action: onCheckComputer) {
                NotchComputerUsePreviewView(store: previewStore)
                    .frame(width: previewSize.width, height: previewSize.height)
                    .clipShape(previewShape)
                    .overlay(
                        previewShape
                            .strokeBorder(Color.white.opacity(0.10), lineWidth: 0.5)
                            .allowsHitTesting(false)
                    )
                    .overlay(alignment: .topTrailing) {
                        if isHoveringPreview {
                            Image(systemName: "arrow.up.left.and.arrow.down.right")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(Color.white.opacity(0.95))
                                .frame(width: 22, height: 22)
                                .background(Circle().fill(Color.black.opacity(0.58)))
                                .padding(7)
                                .transition(.opacity)
                                .allowsHitTesting(false)
                        }
                    }
                    .contentShape(previewShape)
            }
            .buttonStyle(.plain)
            .disabled(!session.canCheckComputer)
            .onHover { hovering in
                withAnimation(.easeOut(duration: 0.14)) {
                    isHoveringPreview = hovering
                }
            }
            .help("Check computer")

            VStack(alignment: .leading, spacing: 0) {
                Text(session.headline)
                    .font(.system(size: 14, weight: .medium))
                    .foregroundStyle(Color.white.opacity(0.96))
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .frame(height: 18, alignment: .leading)

                HStack(alignment: .center, spacing: 7) {
                    NotchComputerUseStatusGlyph(
                        isShowingActiveSpinner: session.isShowingActiveSpinner,
                        isPaused: session.isPaused,
                        size: 13,
                        lineWidth: 1.5
                    )

                    NotchComputerUseShimmerText(
                        text: session.resolvedStatusLine,
                        font: .system(size: 12.5, weight: .regular),
                        base: Color.white.opacity(session.isPaused ? 0.84 : 0.60),
                        highlight: Color.white.opacity(0.98),
                        animated: session.isShowingActiveSpinner
                    )
                    .id(session.resolvedStatusLine)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .clipped()
                }
                .frame(height: 18)
                .padding(.top, 7)

                Spacer(minLength: 0)

                HStack(alignment: .center, spacing: 8) {
                    if session.canCheckComputer {
                        Button(action: onCheckComputer) {
                            HStack(alignment: .firstTextBaseline, spacing: 4) {
                                Text("Check computer")
                                    .font(.system(size: 12.5, weight: .medium))
                                Image(systemName: "arrow.up.right")
                                    .font(.system(size: 9.5, weight: .semibold))
                            }
                            .lineLimit(1)
                            .fixedSize()
                            .foregroundStyle(Color.white.opacity(isHoveringCheck ? 1.0 : 0.88))
                            .frame(height: NotchUnifiedMetrics.actionRowHeight)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .onHover { hovering in
                            withAnimation(.easeOut(duration: 0.12)) {
                                isHoveringCheck = hovering
                            }
                        }
                        .help("Open the agent's desktop in a window")
                    }

                    Spacer(minLength: 4)

                    HStack(alignment: .center, spacing: 6) {
                        if session.canResume {
                            capsuleButton(
                                title: "Resume",
                                hovered: isHoveringPause,
                                emphasized: true,
                                disabled: session.isStopping,
                                action: onResume
                            )
                            .onHover { isHoveringPause = $0 }
                        } else if session.canPause {
                            capsuleButton(
                                title: "Pause",
                                hovered: isHoveringPause,
                                emphasized: false,
                                disabled: session.isStopping,
                                action: onPause
                            )
                            .onHover { isHoveringPause = $0 }
                        }

                        if session.canStop {
                            capsuleButton(
                                title: "Stop",
                                hovered: isHoveringStop,
                                emphasized: false,
                                disabled: session.isStopping,
                                action: onStop
                            )
                            .onHover { isHoveringStop = $0 }
                            .help("Stop the agent and bring its windows back")
                        }
                    }
                }
                .frame(height: NotchUnifiedMetrics.actionRowHeight)
            }
            .frame(height: previewSize.height, alignment: .topLeading)
            .padding(.trailing, 4)
        }
        .padding(NotchUnifiedMetrics.heroCardPadding)
        .background(
            cardShape.fill(Color(red: 31 / 255, green: 31 / 255, blue: 31 / 255))
        )
        .overlay(
            cardShape
                .strokeBorder(Color.white.opacity(0.09), lineWidth: 0.5)
                .allowsHitTesting(false)
        )
    }

    private func capsuleButton(
        title: String,
        hovered: Bool,
        emphasized: Bool,
        disabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        let baseOpacity: Double = emphasized ? 0.24 : 0.16
        let hoverOpacity: Double = emphasized ? 0.30 : 0.22
        return Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(Color.white.opacity(disabled ? 0.5 : 0.94))
                .lineLimit(1)
                .fixedSize()
                .padding(.horizontal, 11)
                .frame(height: NotchUnifiedMetrics.actionRowHeight)
                .background(
                    Capsule(style: .continuous)
                        .fill(Color.white.opacity(hovered ? hoverOpacity : baseOpacity))
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(Color.white.opacity(0.12), lineWidth: 0.5)
                )
                .contentShape(Capsule(style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(disabled)
        .animation(.easeOut(duration: 0.12), value: hovered)
    }
}

struct NotchComputerUseStatusGlyph: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isShowingActiveSpinner: Bool
    let isPaused: Bool
    var size: CGFloat = 13
    var lineWidth: CGFloat = 1.5

    var body: some View {
        if isShowingActiveSpinner {
            NotchComputerUseActivityRing(lineWidth: lineWidth, reduceMotion: reduceMotion)
                .frame(width: size, height: size)
        } else if isPaused {
            Image(systemName: "pause.fill")
                .font(.system(size: max(8.5, size * 0.72), weight: .semibold))
                .foregroundStyle(Color.white.opacity(0.88))
                .frame(width: size, height: size)
        } else {
            Image(systemName: "checkmark.circle")
                .font(.system(size: max(10, size * 0.85), weight: .medium))
                .foregroundStyle(Color.white.opacity(0.75))
                .frame(width: size, height: size)
        }
    }
}

struct NotchComputerUseActivityRing: View {
    var lineWidth: CGFloat = 1.5
    var reduceMotion: Bool = false
    private static let period: Double = 1.1

    var body: some View {
        if reduceMotion {
            ZStack {
                Circle()
                    .stroke(Color.white.opacity(0.24), lineWidth: lineWidth)
                Circle()
                    .trim(from: 0, to: 0.34)
                    .stroke(Color.white.opacity(0.88), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                    .rotationEffect(.degrees(-90))
            }
            .padding(lineWidth / 2)
        } else {
            TimelineView(.animation) { context in
                let t = context.date.timeIntervalSinceReferenceDate
                let angle = (t.truncatingRemainder(dividingBy: Self.period) / Self.period) * 360
                ZStack {
                    Circle()
                        .stroke(Color.white.opacity(0.22), lineWidth: lineWidth)
                    Circle()
                        .trim(from: 0, to: 0.28)
                        .stroke(Color.white.opacity(0.88), style: StrokeStyle(lineWidth: lineWidth, lineCap: .round))
                        .rotationEffect(.degrees(angle - 90))
                }
                .padding(lineWidth / 2)
            }
        }
    }
}

struct NotchComputerUseShimmerText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String
    let font: Font
    let base: Color
    let highlight: Color
    var animated: Bool = true

    private static let sweep: Double = 1.9
    private static let rest: Double = 0.7
    private static let bandHalfWidth: Double = 0.22

    var body: some View {
        if !animated || reduceMotion {
            label(base)
        } else {
            TimelineView(.animation) { context in
                let center = Self.bandCenter(at: context.date)
                label(base)
                    .overlay {
                        label(highlight)
                            .mask(
                                LinearGradient(
                                    stops: [
                                        .init(color: .clear, location: 0),
                                        .init(color: .white, location: 0.5),
                                        .init(color: .clear, location: 1),
                                    ],
                                    startPoint: UnitPoint(x: center - Self.bandHalfWidth, y: 0.5),
                                    endPoint: UnitPoint(x: center + Self.bandHalfWidth, y: 0.5)
                                )
                            )
                    }
            }
        }
    }

    private func label(_ color: Color) -> some View {
        Text(text)
            .font(font)
            .foregroundStyle(color)
            .lineLimit(1)
            .truncationMode(.tail)
    }

    static func bandCenter(at date: Date) -> Double {
        let period = sweep + rest
        let phase = date.timeIntervalSinceReferenceDate.truncatingRemainder(dividingBy: period)
        let u = min(1, phase / sweep)
        let eased = u * u * (3 - 2 * u)
        let start = -bandHalfWidth
        let end = 1 + bandHalfWidth
        return start + (end - start) * eased
    }
}
