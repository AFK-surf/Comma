import AppKit
import CUShared
import Combine
import SwiftUI

/// Single-window unified authorization UX. Lists every required pane with
/// its current TCC status and an Allow button that opens the macOS settings
/// flow only when the user clicks. Polls TCC on a timer while visible so the
/// row flips to "Granted" automatically after macOS finishes registering the
/// drop in System Settings.
@MainActor
final class PermissionAuthWindowController {
    var onClose: (() -> Void)?
    private var windowController: NSWindowController?
    private let viewModel = PermissionAuthViewModel()
    private let guide = PermissionGuideController()

    /// Snapshot of whatever application was frontmost when the user invoked
    /// `ComputerUse permissions` — typically the terminal they typed into.
    /// Captured before the daemon flips to `.regular` and steals focus so we
    /// can hand focus back on close, matching PermissionFlow's own
    /// `closePanel(returnToPreviousApp:)` behaviour for its floating panel.
    private var previousFrontmostPID: pid_t?
    private var previousFrontmostBundleID: String?

    init() {}

    func show() {
        viewModel.onRowsChanged = { [weak self] rows in
            self?.guide.guidanceSteps = rows.map { (pane: $0.pane, granted: $0.granted) }
        }
        guide.guidanceSteps = viewModel.rows.map { (pane: $0.pane, granted: $0.granted) }
        viewModel.onChosenAppsOnly = { [weak self] in self?.guide.chosenAppsOnly = $0 }
        viewModel.onChecked = { [weak self] in self?.guide.checked($0, granted: $1, start: $2) }
        viewModel.onAuthorize = { [weak self] pane in
            guard let self else { return }
            guide.authorize(
                pane: pane,
                appURL: Bundle.main.bundleURL
            )
        }
        viewModel.canAdvance = { [weak self] in self?.guide.canChangePage ?? true }
        guide.onPanelClosed = { [weak self] in
            self?.viewModel.guideDidClose()
        }
        viewModel.onAllGranted = { [weak self] in
            self?.requestClose()
        }

        if let wc = windowController, let window = wc.window {
            viewModel.startPolling()
            NSApp.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            return
        }

        rememberPreviousFrontmost()

        let rootView = PermissionAuthView(
            viewModel: viewModel,
            onGrant: { [weak self] pane in self?.grant(pane: pane) },
            onClose: { [weak self] in self?.requestClose() }
        )
        let host = NSHostingController(rootView: rootView)
        let window = NSWindow(contentViewController: host)
        window.title = "Comma Computer Use — Authorize"
        window.styleMask = [.titled, .closable, .fullSizeContentView]
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.backgroundColor = PermissionAuthWindowPalette.backgroundNSColor(for: window.effectiveAppearance)
        window.isOpaque = false
        window.isMovableByWindowBackground = true
        window.hasShadow = true
        window.isReleasedWhenClosed = false
        if let contentView = window.contentView {
            contentView.wantsLayer = true
            contentView.layer?.cornerRadius = 16
            contentView.layer?.cornerCurve = .continuous
            contentView.layer?.masksToBounds = true
        }
        window.center()
        windowDelegate.controller = self
        window.delegate = windowDelegate

        let wc = NSWindowController(window: window)
        windowController = wc

        // Accessory apps can't become .regular for a floating panel without
        // temporarily stealing focus; we switch back to .accessory when the
        // window closes so the daemon stays headless.
        _ = NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        wc.showWindow(nil)
        window.applyAuthorizationPanelBackground()
        DispatchQueue.main.async {
            window.applyAuthorizationPanelBackground()
        }
        viewModel.startPolling()
    }

    /// User-facing close trigger (the in-window Close button). Routes through
    /// AppKit so the window's `windowWillClose` delegate callback ends up
    /// being the single cleanup point for every close path (red traffic
    /// light, Close button, programmatic close) — avoiding re-entrance.
    private func requestClose() {
        windowController?.window?.performClose(nil)
    }

    /// Cleanup performed exactly once after the window has committed to
    /// closing. Called by the delegate's `windowWillClose`.
    fileprivate func didClose() {
        viewModel.stopPolling()
        windowController = nil

        // If the floating guide panel is still attached to System Settings
        // from an Allow click, tear it down too. We handle the focus
        // restoration ourselves below, so pass false.
        guide.closePanel(returnToPreviousApp: false)

        restorePreviousFrontmost()
        onClose?()

        // Defer the policy flip to the next runloop tick so AppKit finishes
        // tearing down the window on the current tick first.
        DispatchQueue.main.async {
            _ = NSApp.setActivationPolicy(.accessory)
        }
    }

    fileprivate func didBecomeKey() {
        viewModel.windowDidBecomeKey()
    }

    private func rememberPreviousFrontmost() {
        let selfBundleID = Bundle.main.bundleIdentifier
        guard
            let front = NSWorkspace.shared.frontmostApplication,
            front.bundleIdentifier != selfBundleID
        else {
            previousFrontmostPID = nil
            previousFrontmostBundleID = nil
            return
        }
        previousFrontmostPID = front.processIdentifier
        previousFrontmostBundleID = front.bundleIdentifier
    }

    private func restorePreviousFrontmost() {
        defer {
            previousFrontmostPID = nil
            previousFrontmostBundleID = nil
        }
        if
            let pid = previousFrontmostPID,
            let app = NSRunningApplication(processIdentifier: pid)
        {
            app.activate(options: [.activateIgnoringOtherApps])
            return
        }
        guard let bundleID = previousFrontmostBundleID else { return }
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first?
            .activate(options: [.activateIgnoringOtherApps])
    }

    private func grant(pane: PermissionPane) {
        viewModel.beginAuthorization(pane)
    }

    private lazy var windowDelegate = AuthWindowDelegate()
}

private final class AuthWindowDelegate: NSObject, NSWindowDelegate {
    weak var controller: PermissionAuthWindowController?

    func windowWillClose(_: Notification) {
        controller?.didClose()
    }

    func windowDidBecomeKey(_: Notification) {
        controller?.didBecomeKey()
    }
}

private enum PermissionAuthWindowPalette {
    static func backgroundColor(for colorScheme: ColorScheme) -> Color {
        Color(nsColor: backgroundNSColor(isDark: colorScheme == .dark))
    }

    static func backgroundNSColor(for appearance: NSAppearance) -> NSColor {
        let isDark = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        return backgroundNSColor(isDark: isDark)
    }

    private static func backgroundNSColor(isDark: Bool) -> NSColor {
        if isDark {
            return NSColor(deviceWhite: 40.0 / 255.0, alpha: 1)
        }
        return NSColor(deviceWhite: 242.0 / 255.0, alpha: 1)
    }
}

private extension NSWindow {
    func applyAuthorizationPanelBackground() {
        let backgroundColor = PermissionAuthWindowPalette.backgroundNSColor(for: effectiveAppearance)
        self.backgroundColor = backgroundColor

        applyAuthorizationBackground(to: contentView, backgroundColor: backgroundColor)
        applyAuthorizationBackground(to: contentView?.superview, backgroundColor: backgroundColor)

        var titlebarView = standardWindowButton(.closeButton)?.superview
        while let view = titlebarView {
            applyAuthorizationBackground(to: view, backgroundColor: backgroundColor)
            if view === contentView?.superview {
                break
            }
            titlebarView = view.superview
        }
    }

    private func applyAuthorizationBackground(to view: NSView?, backgroundColor: NSColor) {
        guard let view else { return }
        view.wantsLayer = true
        view.layer?.backgroundColor = backgroundColor.cgColor
    }
}

@MainActor
final class PermissionAuthViewModel: ObservableObject {
    struct Row: Identifiable, Equatable {
        let pane: PermissionPane
        let granted: Bool
        var id: PermissionPane {
            pane
        }
    }

    @Published var rows: [Row]
    private let permissionProbe: (PermissionPane) -> Bool
    private let freshProbe: (@Sendable () -> FreshPermissions?)?
    private let showSuccess: @Sendable () async -> Void
    private let now: () -> TimeInterval
    /// This process can keep its old answer for about this long after a change of Accessibility.
    static let ownAnswerDelay: TimeInterval = 1
    /// The last answers: this process's own, and a new process's, which counts once there is one.
    private var own: [PermissionPane: Bool]
    @Published private var fresh: [PermissionPane: Bool] = [:]
    private var chosenAppsOnly = false
    private(set) var freshCheck: Task<FreshPermissions?, Never>?
    private var needsFreshCheck = false
    /// The last two answers were the same, and `refresh` ran this often since the last question.
    private var isAnswerStable = false
    private var refreshesSinceCheck = 0
    private var isGuideOpen = false
    private var activePane: PermissionPane?
    var onAuthorize: ((PermissionPane) -> Void)?
    /// False keeps the guide on its pane and the window open for now, although that pane is granted.
    var canAdvance: () -> Bool = { true }
    var onRowsChanged: (([Row]) -> Void)?
    /// Told on every `refresh`: whether the user chose only some apps for Accessibility, as a new process says.
    var onChosenAppsOnly: ((Bool) -> Void)?
    /// Told of every check of a grant and when it started, also when the answer is the same as before.
    var onChecked: ((PermissionPane, Bool, TimeInterval) -> Void)?

    nonisolated static let systemFreshProbe: (@Sendable () -> FreshPermissions?)? = {
        guard PermissionGuideVariant.current == .steps else { return nil }
        return { PermissionStatusProbe.freshGrants() }
    }()

    /// `freshProbe` asks a new process. macOS 27.3 offers "Later" after the screen recording switch, and this process
    /// then keeps its old answer until it ends. "Choose Apps" makes this process trusted, but for some apps only.
    /// Nil when the new process does not answer.
    /// `showSuccess` lets the granted rows and success state render for one beat.
    init(
        permissionProbe: @escaping (PermissionPane) -> Bool = { PermissionStatusProbe.check($0) },
        freshProbe: (@Sendable () -> FreshPermissions?)? = PermissionAuthViewModel.systemFreshProbe,
        showSuccess: @escaping @Sendable () async -> Void = { try? await Task.sleep(for: .milliseconds(1200)) },
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.permissionProbe = permissionProbe
        self.freshProbe = freshProbe
        self.showSuccess = showSuccess
        self.now = now
        let rows = PermissionPane.allCases.map { Row(pane: $0, granted: permissionProbe($0)) }
        self.rows = rows
        own = Dictionary(uniqueKeysWithValues: rows.map { ($0.pane, $0.granted) })
    }

    func beginAuthorization(_ pane: PermissionPane) {
        activePane = pane
        isGuideOpen = true
        onAuthorize?(pane)
    }

    /// The switch can have changed just before the guide closed, so this asks one last time. From macOS 27.3 a closed
    /// guide opens again only when the user clicks Allow.
    func guideDidClose() {
        isGuideOpen = false
        if activePane != nil { needsFreshCheck = true }
        if freshProbe != nil { activePane = nil }
    }

    var allGranted: Bool {
        rows.allSatisfy(\.granted)
    }

    /// All granted, and from macOS 27.3 a new process said so since the window opened.
    var isConfirmed: Bool {
        allGranted && (freshProbe == nil || PermissionPane.allCases.allSatisfy { fresh[$0] == true })
    }

    var onAllGranted: (() -> Void)?

    private var timer: Timer?
    private(set) var autoCloseTask: Task<Void, Never>?
    private var didScheduleAutoClose = false

    func startPolling() {
        fresh = [:]
        chosenAppsOnly = false
        isAnswerStable = false
        needsFreshCheck = true
        refresh()
        timer?.invalidate()
        // 0.8s is fast enough that the row flips within one visual beat of
        // the System Settings toggle landing, without burning CPU on AX calls.
        timer = Timer.scheduledTimer(withTimeInterval: 0.8, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// The user comes back to the window. A change that this process does not see can have happened since.
    func windowDidBecomeKey() {
        guard timer != nil, freshProbe != nil else { return }
        needsFreshCheck = true
        refresh()
    }

    func stopPolling() {
        activePane = nil
        isGuideOpen = false
        needsFreshCheck = false
        timer?.invalidate()
        timer = nil
        autoCloseTask?.cancel()
        autoCloseTask = nil
        didScheduleAutoClose = false
        freshCheck?.cancel()
        freshCheck = nil
    }

    private func checkFreshIfNeeded() {
        // Only a new process sees screen recording turn on. Accessibility turns this process's own answer first, so
        // with chosen apps a stable answer is asked for again only about every 3 seconds.
        let isPaneWaiting = isGuideOpen && (activePane == .screenRecording
            || (activePane == .accessibility && own[.accessibility] == true
                && (!isAnswerStable || refreshesSinceCheck >= 4)))
        guard needsFreshCheck || isPaneWaiting else { return }
        startFreshCheck()
    }

    /// One process at a time.
    private func startFreshCheck() {
        guard let freshProbe, freshCheck == nil else { return }
        needsFreshCheck = false
        refreshesSinceCheck = 0
        let asked = own
        let start = now()
        freshCheck = Task { @MainActor [weak self] in
            let answer = await Task.detached { freshProbe() }.value
            guard let self, !Task.isCancelled else { return nil }
            freshCheck = nil
            // An answer from before a change says nothing about it.
            guard let answer, PermissionPane.allCases.allSatisfy({ permissionProbe($0) == asked[$0] }) else {
                needsFreshCheck = true
                return nil
            }
            // Before `refresh`, which can go to the next pane.
            for (pane, granted) in answer.grants { onChecked?(pane, granted, start) }
            isAnswerStable = answer == FreshPermissions(grants: fresh, chosenAppsOnly: chosenAppsOnly)
            if !isAnswerStable {
                fresh = answer.grants
                chosenAppsOnly = answer.chosenAppsOnly
                refresh()
            }
            return answer
        }
    }

    /// Whether a process started now has every grant. True where `freshProbe` is not used.
    private func confirmGrants() async -> Bool {
        guard freshProbe != nil else { return true }
        _ = await freshCheck?.value
        guard !Task.isCancelled else { return false }
        startFreshCheck()
        return await freshCheck?.value?.grants.values.allSatisfy { $0 } == true
    }

    private func isGranted(_ pane: PermissionPane) -> Bool {
        let answer = permissionProbe(pane)
        guard freshProbe != nil else { return answer }
        if answer != own[pane] {
            own[pane] = answer
            needsFreshCheck = true
            isAnswerStable = false
            if pane == .accessibility { fresh[pane] = nil }
        }
        guard pane == .accessibility else { return fresh[pane] ?? answer }
        // It turns on for "Choose Apps" too: the row stays as it was until the new process answers.
        return answer && (fresh[pane] ?? rows.contains { $0.pane == pane && $0.granted })
    }

    func refresh() {
        refreshesSinceCheck += 1
        let next = PermissionPane.allCases.map { Row(pane: $0, granted: isGranted($0)) }
        if next != rows {
            rows = next
            onRowsChanged?(next)
        }
        onChosenAppsOnly?(chosenAppsOnly)
        // Without trust there is no access, and no new process is asked.
        if own[.accessibility] == false { onChecked?(.accessibility, false, now() - Self.ownAnswerDelay) }
        // An open guide with no pane had finished, and a new process then said that a grant is gone.
        let isPaneDone = activePane.map { pane in next.contains { $0.pane == pane && $0.granted } }
            ?? (isGuideOpen && freshProbe != nil)
        if isPaneDone {
            if let remaining = next.first(where: { !$0.granted }) {
                if canAdvance() {
                    beginAuthorization(remaining.pane)
                }
            } else {
                activePane = nil
            }
        }
        checkFreshIfNeeded()
        scheduleAutoCloseIfNeeded()
    }

    private func scheduleAutoCloseIfNeeded() {
        guard allGranted else {
            autoCloseTask?.cancel()
            autoCloseTask = nil
            didScheduleAutoClose = false
            return
        }
        guard didScheduleAutoClose == false else { return }

        didScheduleAutoClose = true
        autoCloseTask = Task { @MainActor [weak self, showSuccess] in
            // Close automatically so users do not need a final click.
            await showSuccess()
            guard let self, Task.isCancelled == false else { return }
            // A grant can be turned off again while the guide is on another pane.
            var confirmed = canAdvance()
            if confirmed { confirmed = await confirmGrants() }
            guard Task.isCancelled == false else { return }
            if confirmed, allGranted {
                onAllGranted?()
            } else {
                didScheduleAutoClose = false
                autoCloseTask = nil
            }
        }
    }
}

struct PermissionAuthView: View {
    @ObservedObject var viewModel: PermissionAuthViewModel
    let onGrant: (PermissionPane) -> Void
    let onClose: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        VStack(spacing: 18) {
            PermissionAuthIconView()
                .padding(.top, 10)

            VStack(spacing: 8) {
                Text(String(localized: "Enable Comma Computer Use"))
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(.primary)
                Text(String(localized: "Comma Computer Use needs these permissions to use apps on your Mac.\nThese permissions are only used when you ask Comma to perform tasks."))
                    .font(.system(size: 13, weight: .regular))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 480)
            }

            VStack(spacing: 10) {
                ForEach(viewModel.rows) { row in
                    PermissionRowView(row: row) {
                        onGrant(row.pane)
                    }
                }
            }
            if viewModel.isConfirmed {
                Label("Permissions enabled", systemImage: "checkmark.circle.fill")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(.green)
            }
        }
        .onExitCommand(perform: onClose)
        .padding(.top, 30)
        .padding(.horizontal, 28)
        .padding(.bottom, 28)
        .frame(width: 540)
        .background(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .fill(windowBackgroundColor)
                .shadow(color: .black.opacity(0.16), radius: 28, x: 0, y: 16)
        )
    }

    private var windowBackgroundColor: Color {
        PermissionAuthWindowPalette.backgroundColor(for: colorScheme)
    }
}

private struct PermissionAuthIconView: View {
    private var panelLogo: NSImage {
        if let url = Bundle.commaResources.url(forResource: "panel-logo", withExtension: "png"),
           let image = NSImage(contentsOf: url) {
            return image
        }
        return NSWorkspace.shared.icon(forFile: Bundle.main.bundlePath)
    }

    var body: some View {
        Image(nsImage: panelLogo)
            .resizable()
            .interpolation(.high)
            .frame(width: 88, height: 88)
            .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
            .shadow(color: .black.opacity(0.12), radius: 12, x: 0, y: 8)
    }
}

struct PermissionRowView: View {
    let row: PermissionAuthViewModel.Row
    let onGrant: () -> Void
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        HStack(alignment: .center, spacing: 12) {
            PermissionPaneIconView(pane: row.pane, granted: row.granted)

            VStack(alignment: .leading, spacing: 2) {
                Text(row.pane.authorizationDisplayName())
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(.primary)
                Text(row.pane.authorizationPurpose())
                    .font(.system(size: 11.5, weight: .regular))
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            if row.granted {
                Image(systemName: "checkmark")
                    .foregroundStyle(.green)
                    .font(.system(size: 14, weight: .semibold))
                    .accessibilityLabel(String(localized: "Granted"))
            } else {
                Button("Allow", action: onGrant)
                    .buttonStyle(.borderless)
                    .font(.system(size: 12, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 7)
                    .background(
                        Capsule(style: .continuous)
                            .fill(Color.accentColor)
                    )
            }
        }
        .padding(.vertical, 13)
        .padding(.leading, 14)
        .padding(.trailing, 12)
        .background(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .fill(cardBackgroundColor)
                .shadow(color: cardShadowColor, radius: 12, x: 0, y: 7)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 18, style: .continuous)
                .stroke(cardBorderColor, lineWidth: 1)
        )
    }

    private var cardBackgroundColor: Color {
        colorScheme == .dark ? .white.opacity(0.085) : .white.opacity(0.94)
    }

    private var cardBorderColor: Color {
        colorScheme == .dark ? .white.opacity(0.16) : .black.opacity(0.08)
    }

    private var cardShadowColor: Color {
        colorScheme == .dark ? .black.opacity(0.2) : .black.opacity(0.08)
    }
}

extension PermissionPane {
    /// macOS 27.3 has no Accessibility list: the grant is on the page named here.
    func authorizationDisplayName(_ variant: PermissionGuideVariant = .current) -> String {
        switch self {
        case .accessibility:
            variant == .steps
                ? String(localized: "System & App Protection Override")
                : String(localized: "Accessibility")
        case .screenRecording:
            String(localized: "Screenshots")
        }
    }

    func authorizationPurpose(_ variant: PermissionGuideVariant = .current) -> String {
        switch self {
        case .accessibility:
            variant == .steps
                ? String(localized: "Comma needs this to read and click in your apps")
                : String(localized: "Allows Comma to access app interfaces")
        case .screenRecording:
            String(localized: "Comma uses screenshots to know where to click")
        }
    }
}

private struct PermissionPaneIconView: View {
    let pane: PermissionPane
    let granted: Bool

    var body: some View {
        Image(nsImage: PermissionPaneIconAsset.image(for: pane))
            .resizable()
            .interpolation(.high)
            .opacity(granted ? 0.78 : 1)
            .frame(width: 40, height: 40)
    }
}

private enum PermissionPaneIconAsset {
    static func image(for pane: PermissionPane) -> NSImage {
        switch pane {
        case .accessibility:
            load("authorize-accessibility", fallbackSystemName: "figure.arms.open")
        case .screenRecording:
            load("authorize-screen-recording", fallbackSystemName: "camera.viewfinder")
        }
    }

    private static func load(_ name: String, fallbackSystemName: String) -> NSImage {
        if let url = Bundle.commaResources.url(forResource: name, withExtension: "svg"),
           let image = NSImage(contentsOf: url)
        {
            image.size = NSSize(width: 40, height: 40)
            return image
        }

        return NSImage(systemSymbolName: fallbackSystemName, accessibilityDescription: nil)
            ?? NSImage(size: NSSize(width: 40, height: 40))
    }
}
