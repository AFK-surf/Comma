import AppKit
@preconcurrency import ApplicationServices
import CoreGraphics
import CUShared
import Foundation

@MainActor
enum SystemSettingsNavigator {
    static let bundleIdentifier = "com.apple.systempreferences"
    private static let applicationURL = URL(fileURLWithPath: "/System/Applications/System Settings.app")

    static func settingsURL(for pane: PermissionPane) -> URL {
        switch pane {
        case .accessibility:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!
        case .screenRecording:
            URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")!
        }
    }

    @discardableResult
    static func open(pane: PermissionPane) -> Bool {
        NSWorkspace.shared.openApplication(
            at: applicationURL,
            configuration: NSWorkspace.OpenConfiguration()
        ) { _, _ in }

        let didOpen = NSWorkspace.shared.open(settingsURL(for: pane))
        activate()
        return didOpen
    }

    static func activate() {
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleIdentifier)
            .first?
            .activate(options: [.activateIgnoringOtherApps])
    }
}

/// Tracks the visible System Settings window frame using CoreGraphics window-server
/// bounds (working before Accessibility is granted) and upgrades with AX notifications
/// once Accessibility trust is available.
@MainActor
final class SystemSettingsWindowTracker {
    private let pollInterval: TimeInterval = 1.0 / 30.0
    private let missingAppThreshold = 12

    var onFrameChange: ((CGRect) -> Void)?
    var onTrackingEnded: (() -> Void)?
    /// At every look: the windows that show the step of the guide, front to back.
    var onWindows: (([GuideWindow]) -> Void)?
    private(set) var currentFrame: CGRect?
    /// System Settings keeps its page while one of its dialogs is open, whatever page it is asked for.
    private(set) var hasDialog = false

    private var pollTimer: Timer?
    private var hasActiveTrackingTarget = false
    private var missingAppPollCount = 0
    private var owners = SystemSettingsWindowTracker.noOwners

    private static var noOwners: WindowOwners {
        WindowOwners { NSRunningApplication(processIdentifier: $0)?.bundleIdentifier }
    }

    func startTracking() {
        stopTracking()

        let timer = Timer(timeInterval: pollInterval, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pollWindowFrame()
            }
        }
        timer.tolerance = pollInterval * 0.25
        RunLoop.main.add(timer, forMode: .common)
        pollTimer = timer
        pollWindowFrame()
    }

    func stopTracking() {
        pollTimer?.invalidate()
        pollTimer = nil
        currentFrame = nil
        hasDialog = false
        hasActiveTrackingTarget = false
        missingAppPollCount = 0
        owners = Self.noOwners
    }

    private func pollWindowFrame() {
        let windows = windowsOnScreen()
        if let onWindows { onWindows(guideWindows(windows)) }
        guard let app = runningSettingsApplication() else {
            finishTrackingIfNeededBecauseAppExited()
            return
        }

        hasActiveTrackingTarget = true
        missingAppPollCount = 0

        guard let frame = windowServerFrame(for: app.processIdentifier, in: windows) else { return }
        if currentFrame != frame {
            currentFrame = frame
            onFrameChange?(frame)
        }
    }

    private func runningSettingsApplication() -> NSRunningApplication? {
        NSRunningApplication.runningApplications(withBundleIdentifier: SystemSettingsNavigator.bundleIdentifier)
            .max(by: { ($0.activationPolicy == .prohibited ? 0 : 1) < ($1.activationPolicy == .prohibited ? 0 : 1) })
    }

    private func windowsOnScreen() -> [[String: Any]] {
        CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
    }

    /// A window that has almost faded out is not there.
    private func guideWindows(_ windows: [[String: Any]]) -> [GuideWindow] {
        windows.compactMap { window in
            guard
                let pid = window[kCGWindowOwnerPID as String] as? pid_t,
                window[kCGWindowAlpha as String] as? Double ?? 1 > 0.1,
                let bounds = window[kCGWindowBounds as String] as? NSDictionary,
                let frame = CGRect(dictionaryRepresentation: bounds),
                let owner = owners.owner(of: pid), PermissionGuideProgress.owners.contains(owner)
            else { return nil }
            return GuideWindow(owner: owner, layer: window[kCGWindowLayer as String] as? Int ?? 0, size: frame.size)
        }
    }

    private func windowServerFrame(for pid: pid_t, in windows: [[String: Any]]) -> CGRect? {
        let frames = windows
            .filter { window in
                guard let ownerPID = window[kCGWindowOwnerPID as String] as? pid_t else { return false }
                guard ownerPID == pid else { return false }
                let layer = window[kCGWindowLayer as String] as? Int ?? 0
                let alpha = window[kCGWindowAlpha as String] as? Double ?? 1
                return layer == 0 && alpha > 0
            }
            .compactMap { window -> CGRect? in
                guard let bounds = window[kCGWindowBounds as String] as? NSDictionary else { return nil }
                guard let cgBounds = CGRect(dictionaryRepresentation: bounds) else { return nil }
                return Self.appKitFrame(fromGlobalTopLeftFrame: cgBounds)
            }
        hasDialog = frames.filter { $0.width > 100 && $0.height > 100 }.count > 1
        return frames
            .filter { $0.width > 320 && $0.height > 240 }
            .max(by: { $0.width * $0.height < $1.width * $1.height })
    }

    static func appKitFrame(fromGlobalTopLeftFrame frame: CGRect) -> CGRect {
        let screens = NSScreen.screens.compactMap { screen -> (frame: CGRect, cgBounds: CGRect)? in
            guard let number = screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber else {
                return nil
            }
            let displayID = CGDirectDisplayID(number.uint32Value)
            return (frame: screen.frame, cgBounds: CGDisplayBounds(displayID))
        }

        let matchedScreen = screens
            .filter { $0.cgBounds.intersects(frame) }
            .max { lhs, rhs in
                lhs.cgBounds.intersection(frame).width * lhs.cgBounds.intersection(frame).height
                    < rhs.cgBounds.intersection(frame).width * rhs.cgBounds.intersection(frame).height
            }

        guard let matchedScreen else { return frame }

        let localX = frame.minX - matchedScreen.cgBounds.minX
        let localY = frame.minY - matchedScreen.cgBounds.minY

        return CGRect(
            x: matchedScreen.frame.minX + localX,
            y: matchedScreen.frame.maxY - localY - frame.height - 3,
            width: frame.width,
            height: frame.height
        )
    }

    private func finishTrackingIfNeededBecauseAppExited() {
        guard hasActiveTrackingTarget || currentFrame != nil else { return }
        missingAppPollCount += 1
        guard missingAppPollCount >= missingAppThreshold else { return }
        stopTracking()
        onTrackingEnded?()
    }
}
