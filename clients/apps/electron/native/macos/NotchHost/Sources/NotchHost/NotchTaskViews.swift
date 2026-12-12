import SwiftUI

private enum NotchTaskMetrics {
    static let contentHorizontalPadding: CGFloat = 16
    static let listBottomInset: CGFloat = 16
    static let listBottomEdgeBlurHeight: CGFloat = 28
    static let listHeaderHeight: CGFloat = 34
    static let listSectionSpacing: CGFloat = 10
    static let listItemSpacing: CGFloat = 10
    static let taskCardHeight: CGFloat = 48
    static let maximumListSurfaceHeight: CGFloat = 280

    static func contentHeight(taskCount: Int) -> CGFloat {
        let cardsHeight = CGFloat(taskCount) * taskCardHeight
        let spacingHeight = CGFloat(max(0, taskCount - 1)) * listItemSpacing
        return listHeaderHeight + listSectionSpacing + cardsHeight + spacingHeight + listBottomInset
    }
}

struct CommaNotchActivityLeadingSlotView: View {
    /// Narrower than this, a title shows too few letters to read; the Notch
    /// keeps its activity mark alone. The Settings preview uses the same line.
    private static let minimumTitleWidth: CGFloat = 36

    /// Task ids and the notification count change in one render when a
    /// notification adds a Task, so the rotation reads them together.
    private struct RotationInput: Equatable {
        let taskIDs: [String]
        let notificationSequence: Int
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var rotation = CommaNotchTaskRotation()
    let tasks: [CommaNotchScenePayloadTask]
    /// Changes with each notification; the newest Task then comes to the front.
    let notificationSequence: Int
    let availableWidth: CGFloat

    private var currentTask: CommaNotchScenePayloadTask? {
        tasks.first { $0.id == rotation.currentTaskID } ?? tasks.first
    }

    // Reserve the activity mark (20pt) and spacing (10pt); long titles truncate.
    private var titleWidth: CGFloat {
        max(0, availableWidth - 30)
    }

    private var showsTitle: Bool {
        titleWidth >= Self.minimumTitleWidth
    }

    var body: some View {
        HStack(spacing: 10) {
            ZStack {
                Group {
                    if currentTask?.status == .inProgress {
                        CommaNotchLogoAnimation()
                            .frame(width: 14, height: 14)
                    } else {
                        Image(systemName: currentTask?.status == .sent ? "checkmark.circle" : "exclamationmark.circle")
                            .font(.system(size: 14, weight: .medium))
                            .foregroundStyle(.white.opacity(0.58))
                    }
                }
                .id(currentTask?.status)
                .transition(reduceMotion ? .opacity : .commaStateSwap)
            }
            .frame(width: 20, height: 18)
            .animation(Self.textSwap(reduceMotion), value: currentTask?.status)

            if showsTitle {
                ZStack(alignment: .leading) {
                    if let task = currentTask {
                        Text(task.title)
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white.opacity(task.status == .inProgress ? 0.92 : 0.58))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .id(task.id)
                            .transition(reduceMotion ? .opacity : .asymmetric(
                                insertion: .offset(y: 12).combined(with: .opacity),
                                removal: .offset(y: -12).combined(with: .opacity)
                            ))
                    }
                }
                .frame(width: titleWidth, height: 18, alignment: .leading)
                .clipped()
                .animation(
                    reduceMotion
                        ? .easeOut(duration: 0.15)
                        : .timingCurve(0.23, 1, 0.32, 1, duration: 0.25),
                    value: currentTask?.id
                )
                .transition(.opacity)
            }
        }
        .frame(width: availableWidth, alignment: .leading)
        .onChange(
            of: RotationInput(taskIDs: tasks.map(\.id), notificationSequence: notificationSequence),
            initial: true
        ) { previous, input in
            rotation.update(
                taskIDs: input.taskIDs,
                showsNewest: input.notificationSequence != previous.notificationSequence
            )
        }
        // One local timer per mounted compact slot, not per task or workspace.
        // The incoming projection is capped at 100 tasks; no RPC/polling is added.
        // A notification restarts it, so the newest Task stays a full interval.
        .task(id: tasks.count > 1 ? notificationSequence : nil) {
            guard tasks.count > 1 else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: .seconds(CommaNotchTaskRotation.interval))
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                rotation.advance()
            }
        }
    }
}

extension CommaNotchActivityLeadingSlotView {
    static func textSwap(_ reduceMotion: Bool) -> Animation {
        reduceMotion ? .easeOut(duration: 0.15) : .spring(response: 0.35, dampingFraction: 1)
    }
}

struct CommaNotchActivityTrailingSlotView: View {
    let count: Int
    let availableWidth: CGFloat

    var body: some View {
        HStack(spacing: 0) {
            Spacer(minLength: 0)
            CommaNotchRollingNumberText(number: count)
        }
        .frame(width: availableWidth, alignment: .trailing)
    }
}

struct CommaNotchRollingNumberText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let number: Int

    var body: some View {
        Text("\(number)")
            .font(.system(size: 13, weight: .semibold, design: .rounded))
            .foregroundStyle(.white.opacity(0.9))
            .monospacedDigit()
            .fixedSize()
            .id(number)
            .transition(reduceMotion ? .opacity : .asymmetric(
                insertion: .commaBlurFromBottom,
                removal: .commaBlurToTop
            ))
            .animation(
                reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.35),
                value: number
            )
    }
}

struct CommaNotchTasksView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tasks: [CommaNotchScenePayloadTask]
    let listTitle: String
    let listSubtitle: String
    let openChatLabel: String
    let dismissTaskLabel: String
    let onOpen: (String) -> Void
    let onDismiss: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: NotchTaskMetrics.listSectionSpacing) {
            VStack(alignment: .leading, spacing: 3) {
                Text(listTitle)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white.opacity(0.92))

                Text(listSubtitle)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(.white.opacity(0.5))
                    .lineLimit(1)
            }
            .frame(height: NotchTaskMetrics.listHeaderHeight, alignment: .topLeading)

            CommaNotchTaskListView(
                tasks: tasks,
                openChatLabel: openChatLabel,
                dismissTaskLabel: dismissTaskLabel,
                showsBottomBlur: tasks.count > 3,
                bottomInset: NotchTaskMetrics.listBottomInset,
                onOpen: onOpen,
                onDismiss: onDismiss
            )
        }
        .padding(.horizontal, NotchTaskMetrics.contentHorizontalPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
    }

    static func expandedSurfaceSize(taskCount: Int, notchHeight: CGFloat = 31) -> CGSize {
        let contentHeight = min(
            NotchTaskMetrics.contentHeight(taskCount: taskCount),
            NotchTaskMetrics.maximumListSurfaceHeight
        )
        return CGSize(width: 600, height: notchHeight + contentHeight)
    }
}

/// Shared scrollable Task rows used by both the Tasks-only Notch view and the
/// unified Computer Use + Tasks Notch view.
struct CommaNotchTaskListView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let tasks: [CommaNotchScenePayloadTask]
    let openChatLabel: String
    let dismissTaskLabel: String
    let showsBottomBlur: Bool
    let bottomInset: CGFloat
    let onOpen: (String) -> Void
    let onDismiss: (String) -> Void

    var body: some View {
        ScrollView(.vertical) {
            VStack(alignment: .leading, spacing: NotchTaskMetrics.listItemSpacing) {
                ForEach(tasks, id: \.id) { task in
                    CommaNotchTaskCardView(
                        task: task,
                        openChatLabel: openChatLabel,
                        dismissTaskLabel: dismissTaskLabel,
                        onOpen: { onOpen(task.id) },
                        onDismiss: { onDismiss(task.id) }
                    )
                    .transition(reduceMotion ? .opacity : .commaTaskCardMutation)
                }
            }
            .padding(.bottom, bottomInset)
            .frame(maxWidth: .infinity, alignment: .leading)
            .animation(
                reduceMotion
                    ? .easeOut(duration: 0.15)
                    : .spring(response: 0.34, dampingFraction: 0.84, blendDuration: 0.08),
                value: tasks.map(\.id)
            )
        }
        .scrollIndicators(.hidden)
        .overlay(alignment: .bottom) {
            if showsBottomBlur {
                Rectangle()
                    .fill(.clear)
                    .background(.ultraThinMaterial)
                    .mask(alignment: .bottom) {
                        LinearGradient(
                            stops: [
                                .init(color: .black.opacity(0), location: 0),
                                .init(color: .black.opacity(0.2), location: 0.38),
                                .init(color: .black.opacity(0.7), location: 0.72),
                                .init(color: .black, location: 1),
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )
                    }
                    .frame(height: NotchTaskMetrics.listBottomEdgeBlurHeight)
                    .padding(.horizontal, -NotchTaskMetrics.contentHorizontalPadding)
                    .allowsHitTesting(false)
            }
        }
    }
}

struct CommaNotchTaskCardView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let task: CommaNotchScenePayloadTask
    let openChatLabel: String
    let dismissTaskLabel: String
    let onOpen: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            Button(action: onOpen) {
                HStack(alignment: .center, spacing: 10) {
                    ZStack {
                        // A settled send has no task progress to display.
                        Group {
                            if task.status != .inProgress {
                                Image(systemName: task.status == .sent ? "checkmark.circle" : "exclamationmark.circle")
                                    .font(.system(size: 14, weight: .medium))
                                    .foregroundStyle(.white.opacity(0.58))
                            } else {
                                ProgressView()
                                    .progressViewStyle(.circular)
                                    .controlSize(.small)
                                    .tint(.white)
                            }
                        }
                        .id(task.status)
                        .transition(reduceMotion ? .opacity : .commaStateSwap)
                    }
                    .frame(width: 24, height: 24)
                    .animation(CommaNotchActivityLeadingSlotView.textSwap(reduceMotion), value: task.status)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(task.title)
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(.white.opacity(task.status == .inProgress ? 0.92 : 0.58))
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(maxWidth: .infinity, alignment: .leading)

                        if !task.subtitle.isEmpty {
                            CommaNotchTaskStepText(
                                text: task.subtitle,
                                segments: CommaNotchTaskStepText.segments(for: task)
                            )
                        }
                    }
                    .layoutPriority(1)

                    Spacer(minLength: 8)
                }
                .contentShape(.rect)
            }
            .buttonStyle(.plain)
            .frame(maxWidth: .infinity, alignment: .leading)

            actionButton(title: openChatLabel, emphasized: true, action: onOpen)
            .fixedSize()

            CommaNotchDismissButton(label: dismissTaskLabel, action: onDismiss)
        }
        .padding(.init(top: 8, leading: 12, bottom: 8, trailing: 12))
        .frame(minHeight: NotchTaskMetrics.taskCardHeight, alignment: .center)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(Color(red: 31 / 255, green: 31 / 255, blue: 31 / 255))
        )
        .overlay {
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .strokeBorder(.white.opacity(0.08))
                .allowsHitTesting(false)
        }
    }

    private func actionButton(
        title: String,
        emphasized: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.92))
                .padding(.horizontal, 8)
                .frame(height: 22)
                .background(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .fill(emphasized ? .white.opacity(0.2) : .clear)
                )
                .overlay {
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(.white.opacity(0.1), lineWidth: 0.5)
                }
        }
        .buttonStyle(.plain)
    }

}

/// The × at a row's end: the row leaves the Notch. The same height as the
/// row's action button, with a circle that shows on hover.
private struct CommaNotchDismissButton: View {
    let label: String
    let action: () -> Void
    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Image(systemName: "xmark")
                .font(.system(size: 9, weight: .bold))
                .foregroundStyle(.white.opacity(hovered ? 0.95 : 0.5))
                .frame(width: 22, height: 22)
                .background(Circle().fill(.white.opacity(hovered ? 0.16 : 0)))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .onHover { hovered = $0 }
        .animation(.easeOut(duration: 0.12), value: hovered)
        .accessibilityLabel(label)
        .help(label)
    }
}

/// The Worker's latest step under a Task title. A new step rises in from
/// below as the old one leaves upward, the same direction as the compact
/// title rotation. The spring is critically damped and starts from the
/// on-screen value, so steps that change in quick succession retarget the
/// motion instead of queueing it. Only the matched progress segment shimmers;
/// workspace prefixes remain static and truncate before starving the step.
struct CommaNotchTaskStepText: View {
    struct Segments: Equatable, Sendable {
        let prefix: String
        let highlightedProgress: String?
        let suffix: String
    }

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String
    let segments: Segments

    nonisolated static func segments(for task: CommaNotchScenePayloadTask) -> Segments {
        guard task.status == .inProgress,
              !task.subtitle.isEmpty,
              let progress = task.progressText,
              !progress.isEmpty,
              let range = task.subtitle.range(of: progress, options: .backwards) else {
            return Segments(prefix: task.subtitle, highlightedProgress: nil, suffix: "")
        }
        return Segments(
            prefix: String(task.subtitle[..<range.lowerBound]),
            highlightedProgress: String(task.subtitle[range]),
            suffix: String(task.subtitle[range.upperBound...])
        )
    }

    nonisolated static func shouldHighlight(for task: CommaNotchScenePayloadTask) -> Bool {
        segments(for: task).highlightedProgress != nil
    }

    var body: some View {
        ZStack(alignment: .leading) {
            Group {
                if let progress = segments.highlightedProgress {
                    if segments.prefix.isEmpty && segments.suffix.isEmpty {
                        CommaNotchThinkingHighlightText(
                            text: progress,
                            font: .system(size: 12, weight: .regular),
                            baseColor: .white.opacity(0.46),
                            highlightColor: .white.opacity(0.92)
                        )
                    } else {
                        NotchSubtitleSplitLayout {
                            if !segments.prefix.isEmpty {
                                Text(segments.prefix)
                                    .font(.system(size: 12, weight: .regular))
                                    .foregroundStyle(.white.opacity(0.46))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutValue(key: NotchSubtitleRoleKey.self, value: .prefix)
                            }
                            CommaNotchThinkingHighlightText(
                                text: progress,
                                font: .system(size: 12, weight: .regular),
                                baseColor: .white.opacity(0.46),
                                highlightColor: .white.opacity(0.92)
                            )
                            .layoutValue(key: NotchSubtitleRoleKey.self, value: .progress)
                            if !segments.suffix.isEmpty {
                                Text(segments.suffix)
                                    .font(.system(size: 12, weight: .regular))
                                    .foregroundStyle(.white.opacity(0.46))
                                    .lineLimit(1)
                                    .truncationMode(.tail)
                                    .layoutValue(key: NotchSubtitleRoleKey.self, value: .suffix)
                            }
                        }
                    }
                } else {
                    Text(text)
                        .font(.system(size: 12, weight: .regular))
                        .foregroundStyle(.white.opacity(0.46))
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .id(text)
            .transition(reduceMotion ? .opacity : .asymmetric(
                insertion: .offset(y: 8).combined(with: .opacity),
                removal: .offset(y: -8).combined(with: .opacity)
            ))
        }
        .clipped()
        .animation(
            reduceMotion
                ? .easeOut(duration: 0.15)
                : .spring(response: 0.35, dampingFraction: 1),
            value: text
        )
    }
}

enum NotchSubtitleRole: Sendable {
    case prefix
    case progress
    case suffix
}

private struct NotchSubtitleRoleKey: LayoutValueKey {
    static let defaultValue: NotchSubtitleRole = .progress
}

/// Lays out a static workspace prefix/suffix alongside a shimmering step on one
/// line. Short prefixes hug their natural width with no gap; very long prefixes
/// cap at 38% of available width so the progress step always keeps room.
struct NotchSubtitleSplitLayout: Layout {
    static let maxStaticWidthFraction: CGFloat = 0.38

    func sizeThatFits(
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) -> CGSize {
        let sizes = subviews.map { $0.sizeThatFits(.unspecified) }
        let totalIdeal = sizes.reduce(0) { $0 + $1.width }
        let height = sizes.map(\.height).max() ?? 0
        let width = proposal.width.map { min(totalIdeal, $0) } ?? totalIdeal
        return CGSize(width: width, height: height)
    }

    func placeSubviews(
        in bounds: CGRect,
        proposal: ProposedViewSize,
        subviews: Subviews,
        cache: inout ()
    ) {
        let ideals = subviews.map { $0.sizeThatFits(.unspecified) }
        let widths = Self.allocateWidths(
            roles: subviews.map { $0[NotchSubtitleRoleKey.self] },
            idealWidths: ideals.map(\.width),
            availableWidth: bounds.width
        )
        var x = bounds.minX
        for (index, subview) in subviews.enumerated() {
            let width = widths[index]
            let height = ideals[index].height
            subview.place(
                at: CGPoint(x: x, y: bounds.midY - height / 2),
                anchor: .topLeading,
                proposal: ProposedViewSize(width: width, height: height)
            )
            x += width
        }
    }

    nonisolated static func allocateWidths(
        roles: [NotchSubtitleRole],
        idealWidths: [CGFloat],
        availableWidth: CGFloat
    ) -> [CGFloat] {
        guard availableWidth > 0 else { return Array(repeating: 0, count: idealWidths.count) }
        let total = idealWidths.reduce(0, +)
        if total <= availableWidth {
            return idealWidths
        }
        let maxStatic = floor(availableWidth * maxStaticWidthFraction)
        var result = idealWidths
        var usedStatic: CGFloat = 0
        for (i, role) in roles.enumerated() where role != .progress {
            let allowed = max(0, maxStatic - usedStatic)
            let w = min(idealWidths[i], allowed)
            result[i] = w
            usedStatic += w
        }
        let remaining = max(0, availableWidth - usedStatic)
        for (i, role) in roles.enumerated() where role == .progress {
            result[i] = min(idealWidths[i], remaining)
        }
        return result
    }
}

private struct CommaNotchBlurTransitionModifier: ViewModifier {
    let blur: CGFloat
    let offsetY: CGFloat
    let opacity: Double

    func body(content: Content) -> some View {
        content.blur(radius: blur).offset(y: offsetY).opacity(opacity)
    }
}

private struct CommaNotchTaskCardMutationTransitionModifier: ViewModifier {
    let opacity: Double
    let scaleX: CGFloat
    let scaleY: CGFloat
    let offsetY: CGFloat

    func body(content: Content) -> some View {
        content
            .opacity(opacity)
            .scaleEffect(x: scaleX, y: scaleY, anchor: .center)
            .offset(y: offsetY)
    }
}

private extension AnyTransition {
    static var commaBlurToTop: AnyTransition {
        .modifier(
            active: CommaNotchBlurTransitionModifier(blur: 4, offsetY: -12, opacity: 0),
            identity: CommaNotchBlurTransitionModifier(blur: 0, offsetY: 0, opacity: 1)
        )
    }

    static var commaBlurFromBottom: AnyTransition {
        .modifier(
            active: CommaNotchBlurTransitionModifier(blur: 4, offsetY: 12, opacity: 0),
            identity: CommaNotchBlurTransitionModifier(blur: 0, offsetY: 0, opacity: 1)
        )
    }

    /// A row's mark changing state in place: blur through, no movement.
    static var commaStateSwap: AnyTransition {
        .modifier(
            active: CommaNotchBlurTransitionModifier(blur: 3, offsetY: 0, opacity: 0),
            identity: CommaNotchBlurTransitionModifier(blur: 0, offsetY: 0, opacity: 1)
        )
    }

    static var commaTaskCardMutation: AnyTransition {
        .asymmetric(
            insertion: .modifier(
                active: CommaNotchTaskCardMutationTransitionModifier(
                    opacity: 0,
                    scaleX: 0.96,
                    scaleY: 0.94,
                    offsetY: 18
                ),
                identity: CommaNotchTaskCardMutationTransitionModifier(
                    opacity: 1,
                    scaleX: 1,
                    scaleY: 1,
                    offsetY: 0
                )
            ),
            removal: .modifier(
                active: CommaNotchTaskCardMutationTransitionModifier(
                    opacity: 0,
                    scaleX: 0.98,
                    scaleY: 0.72,
                    offsetY: 0
                ),
                identity: CommaNotchTaskCardMutationTransitionModifier(
                    opacity: 1,
                    scaleX: 1,
                    scaleY: 1,
                    offsetY: 0
                )
            )
        )
    }
}

private struct CommaNotchThinkingHighlightText: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let text: String
    let font: Font
    let baseColor: Color
    let highlightColor: Color
    @State private var phase: CGFloat = 0

    var body: some View {
        Text(text)
            .font(font)
            .foregroundStyle(baseColor)
            .lineLimit(1)
            .truncationMode(.tail)
            .overlay {
                if !reduceMotion {
                    GeometryReader { proxy in
                        Text(text)
                            .font(font)
                            .foregroundStyle(highlightColor)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .frame(width: proxy.size.width, height: proxy.size.height, alignment: .leading)
                            .mask(alignment: .leading) {
                                highlightSweep(width: proxy.size.width, height: proxy.size.height)
                            }
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                    .clipped()
                }
            }
            .onAppear(perform: startHighlightAnimation)
            .onChange(of: text) { _, _ in startHighlightAnimation() }
    }

    private func highlightSweep(width: CGFloat, height: CGFloat) -> some View {
        let sweepWidth = max(96, width * 0.72)
        let travel = width + sweepWidth * 2

        return LinearGradient(
            stops: [
                .init(color: .clear, location: 0),
                .init(color: highlightColor.opacity(0.08), location: 0.18),
                .init(color: highlightColor.opacity(0.9), location: 0.5),
                .init(color: highlightColor.opacity(0.08), location: 0.82),
                .init(color: .clear, location: 1),
            ],
            startPoint: .leading,
            endPoint: .trailing
        )
        .frame(width: sweepWidth, height: max(1, height))
        .blur(radius: 5)
        .offset(x: phase * travel - sweepWidth)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private func startHighlightAnimation() {
        guard !reduceMotion else { return }
        phase = 0
        withAnimation(.linear(duration: 1.9).repeatForever(autoreverses: false)) {
            phase = 1
        }
    }
}
