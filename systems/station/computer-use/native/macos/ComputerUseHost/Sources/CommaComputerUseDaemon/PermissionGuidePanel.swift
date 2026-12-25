import AppKit
import Combine
import CUShared
import SwiftUI

enum PermissionGuideFeedback: Equatable {
    case copiedAndRevealed
}

struct PermissionGuideCopy: Equatable {
    let title: String
    let subtitle: String
    let addAction: String
    let hoverHint: String
    let copiedHint: String
    let closeLabel: String

    static func make(appDisplayName: String, localeIdentifier: String?) -> PermissionGuideCopy {
        let preferred = localeIdentifier ?? Locale.preferredLanguages.first ?? "en"
        let lower = preferred.lowercased()
        if lower.hasPrefix("zh-hant") || lower.hasPrefix("zh-tw") || lower.hasPrefix("zh-hk") || lower.hasPrefix("zh-mo") {
            return PermissionGuideCopy(
                title: "點擊應用程式列表下方的 +",
                subtitle: "然後選擇 \(appDisplayName)",
                addAction: "加入 \(appDisplayName)",
                hoverHint: "定位並複製路徑",
                copiedHint: "已複製路徑 · ⌘⇧G",
                closeLabel: "關閉"
            )
        }
        if lower.hasPrefix("zh") {
            return PermissionGuideCopy(
                title: "点击应用列表下方的 +",
                subtitle: "然后选择 \(appDisplayName)",
                addAction: "添加 \(appDisplayName)",
                hoverHint: "定位并复制路径",
                copiedHint: "已复制路径 · ⌘⇧G",
                closeLabel: "关闭"
            )
        }
        return PermissionGuideCopy(
            title: "Click + below the list of apps",
            subtitle: "Then choose \(appDisplayName)",
            addAction: "Add \(appDisplayName)",
            hoverHint: "Reveal & copy path",
            copiedHint: "Path copied · ⌘⇧G",
            closeLabel: "Close"
        )
    }
}

@MainActor
final class PermissionGuideController: ObservableObject {
    private static var activeController: PermissionGuideController?

    @Published private(set) var currentPane: PermissionPane?
    @Published private(set) var targetAppURL: URL?
    @Published var isSettingsFrontmost = false
    @Published var guidanceSteps: [(pane: PermissionPane, granted: Bool)] = []
    @Published var actionFeedback: PermissionGuideFeedback?
    @Published private(set) var localeIdentifier: String?
    /// Where System Settings is from the panel, as the panel's arrow points.
    @Published fileprivate(set) var settingsDirection = PermissionGuideDirection.up
    /// The app may control only the apps that the user chose.
    var chosenAppsOnly = false {
        didSet { advance { $0.chosenAppsOnly = chosenAppsOnly } }
    }
    /// How far the user is in the step guide.
    @Published private(set) var progress = PermissionGuideProgress(pane: .accessibility)
    private let now: () -> TimeInterval
    let variant: PermissionGuideVariant

    private let tracker = SystemSettingsWindowTracker()
    private(set) var panel: FloatingGuidePanel?
    private var feedbackTask: Task<Void, Never>?
    private var previousFrontmostPID: pid_t?
    private var previousFrontmostBundleID: String?
    private var cancellables = Set<AnyCancellable>()

    /// Testable seams for clipboard copy and Finder reveal.
    var copyPathToPasteboard: (String) -> Void = { path in
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
    }
    var revealAppInFinder: (URL) -> Void = { url in
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }
    var openSettings: (PermissionPane) -> Void = { SystemSettingsNavigator.open(pane: $0) }
    var requestScreenRecording: () -> Void = {
        DispatchQueue.global(qos: .userInitiated).async {
            _ = CGRequestScreenCaptureAccess()
        }
    }
    /// Lets System Settings come forward first: the system's dialog has an ordinary window level, and opened before
    /// that it stays hidden behind System Settings.
    var waitForSettings: @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(1500)) }
    private(set) var screenRecordingRequest: Task<Void, Never>?
    var onPanelClosed: (() -> Void)?

    init(
        targetAppURL: URL? = nil, localeIdentifier: String? = nil, variant: PermissionGuideVariant = .current,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.variant = variant
        self.now = now
        self.targetAppURL = targetAppURL
        self.localeIdentifier = localeIdentifier
        updateFrontmostAppState()
        bindTrackerCallbacks()
        observeFrontmostApplication()
    }

    var resolvedAppURL: URL? {
        if let targetAppURL {
            return targetAppURL.standardizedFileURL
        }
        let bundleURL = Bundle.main.bundleURL.standardizedFileURL
        return bundleURL.pathExtension.lowercased() == "app" ? bundleURL : nil
    }

    var appDisplayName: String {
        guard let url = resolvedAppURL else { return "Comma Computer Use" }
        return Self.displayName(for: url)
    }

    static func displayName(for url: URL) -> String {
        let bundle = Bundle(url: url)
        for key in ["CFBundleDisplayName", "CFBundleName"] {
            if let name = bundle?.object(forInfoDictionaryKey: key) as? String {
                let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return url.deletingPathExtension().lastPathComponent
    }

    func authorize(pane: PermissionPane, appURL: URL? = nil) {
        closeOtherActivePanelIfNeeded()
        rememberPreviousFrontmostApplication()
        currentPane = pane
        progress = PermissionGuideProgress(pane: pane, chosenAppsOnly: chosenAppsOnly)
        if let appURL {
            targetAppURL = appURL.standardizedFileURL
        }
        actionFeedback = nil
        openSettings(pane)
        screenRecordingRequest?.cancel()
        screenRecordingRequest = nil
        if variant == .steps, pane == .screenRecording {
            // Puts the app in the list with its switch off, so nobody has to find it in the file picker.
            screenRecordingRequest = Task { @MainActor [weak self, waitForSettings] in
                await waitForSettings()
                guard let self, !Task.isCancelled else { return }
                advance { $0.requested(at: self.now()) }
                requestScreenRecording()
            }
        }
        Self.activeController = self
        showPanel()
        tracker.startTracking()
    }

    func showPanel() {
        if panel == nil {
            panel = FloatingGuidePanel(controller: self)
        }
        guard let panel else { return }

        if let settingsFrame = tracker.currentFrame {
            panel.snap(to: settingsFrame)
        } else {
            panel.center()
            panel.show()
        }
    }

    func closePanel(returnToPreviousApp: Bool = false) {
        tracker.stopTracking()
        screenRecordingRequest?.cancel()
        screenRecordingRequest = nil
        feedbackTask?.cancel()
        feedbackTask = nil
        actionFeedback = nil
        panel?.close()
        panel = nil

        if Self.activeController === self {
            Self.activeController = nil
        }

        if returnToPreviousApp {
            reactivatePreviousFrontmostApplication()
        }
        onPanelClosed?()
    }

    /// Whether the guide can go to another page of System Settings now. First all steps show as done for a moment.
    /// A closed guide shows nothing and looks at no windows, so nothing waits for it.
    var canChangePage: Bool {
        variant == .addToList || panel == nil || (!tracker.hasDialog && !progress.isFinishing(at: now()))
    }

    /// The user goes to a step by hand.
    func pick(_ step: PermissionGuideProgress.Step) {
        advance { $0.pick(step) }
    }

    func follow(_ windows: [GuideWindow]) {
        advance { $0.follow(windows, at: now()) }
    }

    /// The grant of a pane, from a check that started at `start`.
    func checked(_ pane: PermissionPane, granted: Bool, start: TimeInterval) {
        guard pane == currentPane else { return }
        advance { $0.checked(granted: granted, start: start) }
    }

    /// Publishes only a change: the windows are looked at 30 times a second. The panel's height follows its steps.
    private func advance(_ change: (inout PermissionGuideProgress) -> Void) {
        guard variant == .steps else { return }
        var next = progress
        change(&next)
        guard next != progress else { return }
        let isResized = next.steps != progress.steps
        // The copied path is for the + of this step.
        if [.add, .turnOn].contains(progress.current), next.current != progress.current { actionFeedback = nil }
        progress = next
        if isResized { panel?.placeAgain() }
    }

    func keepSettingsVisible() {
        SystemSettingsNavigator.activate()
        panel?.orderFrontRegardless()
    }

    func revealAndCopyTargetApp() {
        guard let url = resolvedAppURL else { return }
        copyPathToPasteboard(url.path)
        feedbackTask?.cancel()
        if variant == .steps {
            // The feedback says where to paste, so it stays during the step; Finder would cover System Settings.
            actionFeedback = .copiedAndRevealed
            return
        }
        revealAppInFinder(url)
        actionFeedback = .copiedAndRevealed
        feedbackTask = Task { @MainActor [weak self] in
            try? await Task.sleep(nanoseconds: 2_500_000_000)
            guard let self, !Task.isCancelled else { return }
            self.actionFeedback = nil
        }
    }

    private func bindTrackerCallbacks() {
        tracker.onFrameChange = { [weak self] frame in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.panel?.snap(to: frame)
            }
        }
        if variant == .steps {
            tracker.onWindows = { [weak self] in self?.follow($0) }
        }
        tracker.onTrackingEnded = { [weak self] in
            Task { @MainActor [weak self] in
                self?.closePanel()
            }
        }
    }

    private func observeFrontmostApplication() {
        NSWorkspace.shared.notificationCenter
            .publisher(for: NSWorkspace.didActivateApplicationNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.updateFrontmostAppState()
            }
            .store(in: &cancellables)
    }

    private func closeOtherActivePanelIfNeeded() {
        if let active = Self.activeController, active !== self {
            active.closePanel()
        }
    }

    private func rememberPreviousFrontmostApplication() {
        let front = NSWorkspace.shared.frontmostApplication
        guard front?.bundleIdentifier != SystemSettingsNavigator.bundleIdentifier else { return }
        previousFrontmostPID = front?.processIdentifier
        previousFrontmostBundleID = front?.bundleIdentifier
    }

    private func reactivatePreviousFrontmostApplication() {
        defer {
            previousFrontmostPID = nil
            previousFrontmostBundleID = nil
        }
        if let pid = previousFrontmostPID, let app = NSRunningApplication(processIdentifier: pid) {
            app.activate(options: [.activateIgnoringOtherApps])
            return
        }
        guard let bundleID = previousFrontmostBundleID else { return }
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first?
            .activate(options: [.activateIgnoringOtherApps])
    }

    private func updateFrontmostAppState() {
        isSettingsFrontmost =
            NSWorkspace.shared.frontmostApplication?.bundleIdentifier == SystemSettingsNavigator.bundleIdentifier
    }
}

@MainActor
final class FloatingGuidePanel: NSPanel {
    private weak var guideController: PermissionGuideController?
    private let hostingView: NSHostingView<AnyView>
    private let sizingView: NSHostingView<AnyView>
    private var settingsFrame: CGRect?
    private let initialPanelWidth: CGFloat = 460
    private let sidebarWidth: CGFloat = 230
    private let screenInset: CGFloat = 12
    private let verticalGap: CGFloat = 8
    private let minimumPanelHeight: CGFloat = 112
    private let sizingHeightLimit: CGFloat = 2048

    init(controller: PermissionGuideController) {
        guideController = controller
        let rootView = Self.makePanelView(controller: controller)
        hostingView = NSHostingView(rootView: rootView)
        sizingView = NSHostingView(rootView: rootView)
        super.init(
            contentRect: CGRect(origin: .zero, size: CGSize(width: initialPanelWidth, height: minimumPanelHeight)),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )

        level = .floating
        isReleasedWhenClosed = false
        isOpaque = false
        backgroundColor = .clear
        hasShadow = true
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        isMovableByWindowBackground = false
        hidesOnDeactivate = false
        animationBehavior = .utilityWindow

        hostingView.translatesAutoresizingMaskIntoConstraints = false
        hostingView.sizingOptions = []
        contentView = hostingView
        setContentSize(CGSize(width: initialPanelWidth, height: measuredPanelHeight(for: initialPanelWidth)))
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func becomeKey() {
        super.becomeKey()
        guideController?.keepSettingsVisible()
    }

    override func becomeMain() {
        super.becomeMain()
        guideController?.keepSettingsVisible()
    }

    func show() {
        orderFrontRegardless()
    }

    /// For a new height at the same place of System Settings.
    func placeAgain() {
        if let settingsFrame { snap(to: settingsFrame) }
    }

    func snap(to settingsFrame: CGRect) {
        self.settingsFrame = settingsFrame
        let target = targetFrame(for: settingsFrame)
        setFrame(target, display: true)
        orderFrontRegardless()
    }

    private func targetFrame(for settingsFrame: CGRect) -> CGRect {
        let screenFrame = NSScreen.screens
            .first(where: { $0.frame.intersects(settingsFrame) })?
            .visibleFrame ?? settingsFrame
        if let guideController, guideController.variant == .steps {
            let placement = PermissionGuidePlacement.beside(settingsFrame, in: screenFrame, height: measuredPanelHeight)
            if guideController.settingsDirection != placement.settingsDirection {
                guideController.settingsDirection = placement.settingsDirection
            }
            return placement.frame
        }

        let contentMinX = settingsFrame.minX + sidebarWidth
        let availableContentWidth = max(360, settingsFrame.width - sidebarWidth)
        let width = min(availableContentWidth, screenFrame.width - (screenInset * 2))
        let height = measuredPanelHeight(for: width)

        var origin = CGPoint(
            x: contentMinX,
            y: settingsFrame.minY - height - verticalGap
        )
        origin.x = max(screenFrame.minX + screenInset, min(origin.x, screenFrame.maxX - width - screenInset))
        origin.y = max(screenFrame.minY + screenInset, min(origin.y, screenFrame.maxY - height - screenInset))

        return CGRect(origin: origin, size: CGSize(width: width, height: height))
    }

    private func measuredPanelHeight(for width: CGFloat) -> CGFloat {
        guard let guideController else { return minimumPanelHeight }
        sizingView.rootView = AnyView(
            PermissionGuidePanelView(controller: guideController)
                .frame(width: width)
        )
        sizingView.setFrameSize(NSSize(width: width, height: sizingHeightLimit))
        sizingView.layoutSubtreeIfNeeded()
        return max(minimumPanelHeight, ceil(sizingView.fittingSize.height))
    }

    private static func makePanelView(controller: PermissionGuideController) -> AnyView {
        AnyView(PermissionGuidePanelView(controller: controller))
    }
}

struct PermissionGuidePanelView: View {
    @ObservedObject var controller: PermissionGuideController
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isBarHovered = false
    @State private var isCloseHovered = false
    @State private var arrowFloatUp = false

    private let outerRadius: CGFloat = 28
    private let cardPadding: CGFloat = 14
    private let innerRadius: CGFloat = 14

    private var isFrosted: Bool { controller.variant == .steps }

    private var arrowAccentColor: Color {
        if isFrosted { return PermissionGuideLook.brand }
        // Comma brand color (`--color-bg-brand-solid`): #205BFF light, #3B7CFF dark.
        if colorScheme == .dark {
            return Color(red: 59.0 / 255.0, green: 124.0 / 255.0, blue: 1.0)
        }
        return Color(red: 32.0 / 255.0, green: 91.0 / 255.0, blue: 1.0)
    }

    private var copy: PermissionGuideCopy {
        PermissionGuideCopy.make(
            appDisplayName: controller.appDisplayName,
            localeIdentifier: controller.localeIdentifier
        )
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            if let steps {
                header(title: steps.title, subtitle: nil)
                stepList(steps)
                copyPathBar(steps)
            } else {
                header(title: copy.title, subtitle: copy.subtitle)
                addAppBar
            }
        }
        .padding(cardPadding)
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .fixedSize(horizontal: false, vertical: true)
        .modifier(PermissionGuideSurfaceModifier(
            cornerRadius: outerRadius, colorScheme: colorScheme, isFrosted: isFrosted
        ))
    }

    private var steps: PermissionGuideSteps? {
        guard controller.variant == .steps, let pane = controller.currentPane else { return nil }
        return PermissionGuideSteps.make(
            pane: pane,
            appDisplayName: controller.appDisplayName,
            localeIdentifier: controller.localeIdentifier
        )
    }

    private func stepList(_ words: PermissionGuideSteps) -> some View {
        let progress = controller.progress
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(progress.steps.enumerated()), id: \.element) { index, step in
                let state: PermissionGuideStepRow.State = progress.isDone ? .granted
                    : step == progress.current ? .current : progress.isPassed(step) ? .done : .ahead
                Button {
                    controller.pick(step)
                } label: {
                    PermissionGuideStepRow(
                        number: index + 1,
                        words: words[step],
                        astray: step == .override ? words.astray : nil,
                        isAstray: progress.isAstray,
                        state: state
                    )
                }
                .buttonStyle(PermissionGuideRowStyle())
                .allowsHitTesting(!progress.isDone)
                .accessibilityElement(children: .combine)
                .accessibilityAddTraits(state == .current ? .isSelected : [])
                .accessibilityValue(state == .done || state == .granted ? words.done : "")
            }
        }
    }

    private func copyPathBar(_ steps: PermissionGuideSteps) -> some View {
        let copied = controller.actionFeedback == .copiedAndRevealed
        return Button {
            controller.revealAndCopyTargetApp()
        } label: {
            HStack(spacing: 8) {
                Image(systemName: copied ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(iconMutedColor)
                    .frame(width: 18, height: 18)
                Text(copied ? steps.copiedHint : steps.copyAction)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(primaryTextColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 40, maxHeight: 40, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    .fill(barFillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    .strokeBorder(barBorderColor, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .modifier(PointingHandHoverModifier(isHovered: $isBarHovered))
    }

    private func arrowOffset(_ distance: CGFloat) -> CGSize {
        switch controller.settingsDirection {
        case .up: CGSize(width: 0, height: distance)
        case .left: CGSize(width: distance, height: 0)
        case .right: CGSize(width: -distance, height: 0)
        }
    }

    private func header(title: String, subtitle: String?) -> some View {
        HStack(alignment: .top, spacing: 14) {
            Image(systemName: controller.settingsDirection.symbolName)
                .font(.system(size: 20, weight: .bold))
                .foregroundStyle(arrowAccentColor)
                .frame(width: 24, height: 24, alignment: .center)
                .padding(.leading, 11)
                .padding(.top, 2)
                .offset(arrowOffset(reduceMotion ? 0 : (arrowFloatUp ? -2.5 : 1.0)))
                .animation(
                    reduceMotion ? nil : .easeInOut(duration: 0.7).repeatForever(autoreverses: true),
                    value: arrowFloatUp
                )
                .onAppear {
                    if !reduceMotion {
                        arrowFloatUp = true
                    }
                }

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.system(size: 15.5, weight: .semibold))
                    .foregroundStyle(primaryTextColor)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle {
                    Text(subtitle)
                        .font(.system(size: 13.5, weight: .regular))
                        .foregroundStyle(secondaryTextColor)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .frame(minHeight: subtitle == nil ? 26 : nil)

            Spacer(minLength: 8)

            Button {
                controller.closePanel(returnToPreviousApp: true)
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(isCloseHovered ? primaryTextColor : iconMutedColor)
                    .frame(width: 26, height: 26)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(copy.closeLabel)
            .modifier(PointingHandHoverModifier(isHovered: $isCloseHovered))
        }
    }

    @ViewBuilder
    private var addAppBar: some View {
        let bar = Button {
            controller.revealAndCopyTargetApp()
        } label: {
            HStack(spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "plus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(iconMutedColor)
                        .frame(width: 18, height: 18)

                    Rectangle()
                        .fill(dividerColor)
                        .frame(width: 1, height: 18)

                    Image(systemName: "minus")
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(iconMutedColor.opacity(0.7))
                        .frame(width: 18, height: 18)
                }

                Text(copy.addAction)
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(primaryTextColor)
                    .lineLimit(1)
                    .truncationMode(.tail)

                Spacer(minLength: 8)

                if controller.actionFeedback == .copiedAndRevealed {
                    HStack(spacing: 4) {
                        Image(systemName: "checkmark")
                            .font(.system(size: 11, weight: .semibold))
                        Text(copy.copiedHint)
                            .font(.system(size: 11.5, weight: .medium))
                            .lineLimit(1)
                    }
                    .foregroundStyle(secondaryTextColor)
                } else if isBarHovered {
                    Text(copy.hoverHint)
                        .font(.system(size: 11.5, weight: .medium))
                        .foregroundStyle(secondaryTextColor)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 14)
            .frame(maxWidth: .infinity, minHeight: 44, maxHeight: 44, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    .fill(barFillColor)
            )
            .overlay(
                RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                    .strokeBorder(barBorderColor, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: innerRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .modifier(PointingHandHoverModifier(isHovered: $isBarHovered))

        if let appURL = controller.resolvedAppURL {
            bar.onDrag {
                NSItemProvider(object: appURL as NSURL)
            }
        } else {
            bar
        }
    }

    private var primaryTextColor: Color {
        if isFrosted { return PermissionGuideLook.textPrimary }
        return colorScheme == .dark ? .white.opacity(0.94) : .black.opacity(0.88)
    }

    private var secondaryTextColor: Color {
        colorScheme == .dark ? .white.opacity(0.72) : .black.opacity(0.72)
    }

    private var iconMutedColor: Color {
        if isFrosted { return PermissionGuideLook.textSecondary }
        return colorScheme == .dark ? .white.opacity(0.58) : .black.opacity(0.52)
    }

    private var dividerColor: Color {
        colorScheme == .dark ? .white.opacity(0.18) : .black.opacity(0.16)
    }

    private var barFillColor: Color {
        if isFrosted { return isBarHovered ? PermissionGuideLook.hover : PermissionGuideLook.well }
        if colorScheme == .dark {
            return .white.opacity(isBarHovered ? 0.12 : 0.075)
        }
        return .black.opacity(isBarHovered ? 0.08 : 0.045)
    }

    private var barBorderColor: Color {
        if colorScheme == .dark {
            return .white.opacity(isBarHovered ? 0.22 : 0.14)
        }
        return .black.opacity(isBarHovered ? 0.13 : 0.08)
    }
}

struct PointingHandHoverModifier: ViewModifier {
    @Binding var isHovered: Bool
    @State private var pushed = false

    func body(content: Content) -> some View {
        content
            .onHover { hovering in
                isHovered = hovering
                if hovering && !pushed {
                    NSCursor.pointingHand.push()
                    pushed = true
                } else if !hovering && pushed {
                    NSCursor.pop()
                    pushed = false
                }
            }
            .onDisappear {
                if pushed {
                    NSCursor.pop()
                    pushed = false
                }
                isHovered = false
            }
    }
}

private struct PermissionGuideSurfaceModifier: ViewModifier {
    let cornerRadius: CGFloat
    let colorScheme: ColorScheme
    let isFrosted: Bool

    func body(content: Content) -> some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        if isFrosted {
            content
                .background(shape.fill(.regularMaterial))
                .overlay(shape.strokeBorder(PermissionGuideLook.edge, lineWidth: 1))
        } else if #available(macOS 26.0, *) {
            content
                .glassEffect(.regular, in: shape)
                .overlay(
                    shape.strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.18) : Color.white.opacity(0.45),
                        lineWidth: 0.75
                    )
                )
        } else {
            content
                .background(
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(
                            shape.strokeBorder(
                                colorScheme == .dark ? Color.white.opacity(0.16) : Color.black.opacity(0.10),
                                lineWidth: 1
                            )
                        )
                )
        }
    }
}
