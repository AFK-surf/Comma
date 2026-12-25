import CoreGraphics
import CUShared
import Foundation

/// A window on screen, as an app without any grant can see it. Its title and content are never read.
struct GuideWindow: Equatable {
    /// The bundle identifier of its app.
    var owner: String
    var layer = 0
    var size: CGSize
}

/// The step of the macOS 27.3 guide that the user is at, from the dialogs in front of System Settings. Ported from
/// still.fail's `GuideProgress.swift`, which follows egoist/mygo #4168 and AccessGuide (both MIT). The sizes were
/// measured on macOS 27.3 (26C62).
///
/// The dialogs only say where the user is. Only the answer of a new process (`checked`) says that the grant is there.
/// An unknown window changes nothing.
struct PermissionGuideProgress: Equatable {
    enum Step: Int, Comparable {
        case remove, add, override, allow
        case answer, turnOn, later

        static func < (left: Step, right: Step) -> Bool { left.rawValue < right.rawValue }
    }

    let pane: PermissionPane
    /// The step to do now.
    private(set) var current: Step
    /// The user clicked the blue "Choose Apps", and its list of apps is open.
    private(set) var isAstray = false
    /// The app may control only the apps that the user chose, as a new process says. Such an app must be removed first.
    var chosenAppsOnly: Bool {
        didSet {
            guard chosenAppsOnly != oldValue else { return }
            isPicked = false
            if !steps.contains(current) { current = steps[0] }
        }
    }

    /// The step of the last known dialog. Only another one moves the guide, so a step picked by hand stays.
    private var seen: Step?
    /// The user picked the step, and no dialog opened since.
    private var isPicked = false
    private var granted = false
    /// Since when no dialog is open.
    private var quietSince: TimeInterval?
    private var doneSince: TimeInterval?
    /// When the last check of the grant started.
    private var checkedAt: TimeInterval = -.infinity
    private var requestedAt: TimeInterval?
    /// The height with which the open protection dialog appeared.
    private var openedHeight: CGFloat?
    private var messageCame = false

    /// Between two dialogs, none is open for up to 0.3 s.
    static let hold: TimeInterval = 0.7
    /// The system's message comes at once. After this time there is none to answer.
    static let messageWait: TimeInterval = 2
    /// How long all steps show as done before the guide goes on.
    static let doneBeat: TimeInterval = 0.8

    init(pane: PermissionPane, chosenAppsOnly: Bool = false) {
        self.pane = pane
        self.chosenAppsOnly = chosenAppsOnly
        current = pane == .screenRecording ? .answer : chosenAppsOnly ? .remove : .add
    }

    /// While the list of chosen apps is open, the way out of it is the only advice. The removal comes after it.
    var steps: [Step] {
        switch pane {
        case .screenRecording: [.answer, .turnOn, .later]
        case .accessibility: (chosenAppsOnly && !isAstray ? [.remove] : []) + [.add, .override, .allow]
        }
    }

    /// The system has the grant and no dialog is open.
    var isDone: Bool { doneSince != nil }

    /// A step that the user skipped by hand is not passed.
    func isPassed(_ step: Step) -> Bool {
        step != current && seen.map { step < $0 } == true
    }

    /// The grant is there, but the steps did not show as done for long enough.
    func isFinishing(at now: TimeInterval) -> Bool {
        granted && (doneSince.map { now - $0 < Self.doneBeat } ?? true)
    }

    mutating func pick(_ step: Step) {
        guard !isDone, steps.contains(step) else { return }
        current = step
        isPicked = true
    }

    /// The system was asked for the grant. It has its own message for that.
    mutating func requested(at now: TimeInterval) {
        requestedAt = now
    }

    /// The grant, from a check that started at `start`.
    mutating func checked(granted: Bool, start: TimeInterval) {
        self.granted = granted
        // Only the first check after the last dialog matters. A later one with the same answer changes nothing.
        if let quietSince, checkedAt <= quietSince { checkedAt = start }
        if !granted { doneSince = nil }
    }

    /// The windows on screen now, front to back.
    mutating func follow(_ windows: [GuideWindow], at now: TimeInterval) {
        // A message that was not answered can stay from the other page.
        let front = Self.front(pane == .screenRecording ? windows : windows.filter { $0.owner != Self.message })
        if front?.first == nil || front?.first?.owner == Self.message {
            quietSince = quietSince ?? now
        } else {
            quietSince = nil
        }
        defer { finish(at: now) }
        guard let front else { return }
        let dialog = front.first(where: Self.isProtection)
        openedHeight = dialog.map { openedHeight ?? $0.size.height }
        if pane == .accessibility, let first = front.first, first.layer == 0, !Self.isAlert(first) {
            isAstray = seen == .override && Self.isChosenApps(first)
        }
        guard front.isEmpty else {
            isPicked = false
            if front[0].owner == Self.message { messageCame = true }
            if let step = step(for: front) { see(step) }
            return
        }
        let rest = restStep(at: now)
        if let seen, rest < seen {
            guard let quietSince, now - quietSince >= Self.hold else { return }
            // The last dialog closed with or without the grant. A check that started after that says which.
            guard seen != steps.last || checkedAt > quietSince else { return }
        }
        see(rest)
    }

    private mutating func see(_ step: Step) {
        guard step != seen else { return }
        seen = step
        isAstray = false
        // Time alone does not move the user off a step picked by hand.
        if !isPicked { current = step }
    }

    private mutating func finish(at now: TimeInterval) {
        guard granted, let quietSince, now - quietSince >= Self.hold else {
            doneSince = nil
            return
        }
        doneSince = doneSince ?? now
    }

    /// The step while no dialog is open.
    private func restStep(at now: TimeInterval) -> Step {
        guard pane == .screenRecording else { return chosenAppsOnly ? .remove : .add }
        return messageCame || requestedAt.map { now - $0 >= Self.messageWait } == true ? .turnOn : .answer
    }

    /// The step of the dialogs in front. Nil when it is not known.
    private func step(for front: [GuideWindow]) -> Step? {
        guard let first = front.first else { return nil }
        // The + menu and the file picker are above the level of ordinary windows.
        let isAdding = first.layer != 0
        switch pane {
        case .accessibility:
            if isAdding { return chosenAppsOnly ? .remove : .add }
            // The password belongs to the warnings only when it is over them.
            if Self.isProtection(first) { return isWarnings(first) ? .allow : .override }
            return Self.isAlert(first) && front.first(where: Self.isProtection).map(isWarnings) == true ? .allow : nil
        case .screenRecording:
            if first.owner == Self.message { return .answer }
            if isAdding { return .turnOn }
            // The question to quit is wider than high. A password dialog is higher.
            return Self.isAlert(first) && first.size.width > first.size.height ? .later : nil
        }
    }

    private static let settings = "com.apple.systempreferences"
    private static let privacyExtension = "com.apple.settings.PrivacySecurity.extension"
    /// The system's message that an app asks to record the screen.
    private static let message = "com.apple.accessibility.universalAccessAuthWarn"
    static let owners: Set<String> = [settings, privacyExtension, message]
    /// Something that floats and is lower than this is a hint, not the + menu (267) or the file picker (448).
    private static let hintHeight: CGFloat = 120

    /// The dialogs in front of the System Settings window, front to back. Nil when that window is not on screen.
    /// Something that floats over a known dialog is left out.
    private static func front(_ windows: [GuideWindow]) -> [GuideWindow]? {
        let windows = windows.filter {
            owners.contains($0.owner) && $0.size.width >= 80 && $0.size.height >= ($0.layer == 0 ? 24 : hintHeight)
        }
        guard let main = windows.lastIndex(where: {
            $0.owner == settings && $0.layer == 0 && $0.size.width > 600 && $0.size.height > 240
        }) else { return nil }
        let front = windows[..<main]
        let ordinary = front.drop { $0.layer != 0 }
        let isKnown = ordinary.first.map { isProtection($0) || isChosenApps($0) || isAlert($0) } ?? false
        return Array(isKnown ? ordinary : front)
    }

    /// The choice between all apps and some, or the warnings after it.
    private static func isProtection(_ window: GuideWindow) -> Bool {
        window.owner == settings && window.layer == 0 && (500 ... 580).contains(window.size.width)
    }

    /// The choice opens at its full size, 540 x 302 in Chinese and 540 x 338 in English. The same window then grows
    /// into the warnings, 540 x 651 and 540 x 622, or lower on a low screen: 540 x 390 at 1024 x 640 with the largest
    /// Dock.
    private func isWarnings(_ window: GuideWindow) -> Bool {
        window.size.height > 440 || window.size.height > (openedHeight ?? .infinity) + 24
    }

    /// The list of apps after "Choose Apps", 460 x 327 to 460 x 357.
    private static func isChosenApps(_ window: GuideWindow) -> Bool {
        window.owner == settings && window.layer == 0 && (400 ..< 500).contains(window.size.width)
    }

    private static func isAlert(_ window: GuideWindow) -> Bool {
        window.owner == settings && window.layer == 0 && window.size.width < 340
    }
}

/// The bundle identifier of each process that has windows.
struct WindowOwners {
    private let ask: (pid_t) -> String?
    private var known: [pid_t: String] = [:]

    init(ask: @escaping (pid_t) -> String?) {
        self.ask = ask
    }

    /// Nil when the system does not know it yet, as for an app that just started. The next call asks again.
    mutating func owner(of pid: pid_t) -> String? {
        if let owner = known[pid] { return owner }
        known[pid] = ask(pid)
        return known[pid]
    }
}
